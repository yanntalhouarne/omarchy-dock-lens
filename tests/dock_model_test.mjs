import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import vm from "node:vm"
import { fileURLToPath } from "node:url"

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(__dirname, "..")

function loadModel() {
  const src = fs.readFileSync(path.join(repoRoot, "DockModel.js"), "utf8").replace(/^\.pragma\s+library\s*/m, "")
  const ctx = vm.createContext({ Math, Date, Number, String, Boolean, Array, Object, JSON, encodeURIComponent, isFinite })
  vm.runInContext(src, ctx, { filename: "DockModel.js" })
  return ctx
}

const M = loadModel()

test("neutralizeMarkup escapes HTML payloads and strips control chars", () => {
  const out = M.neutralizeMarkup("<img src='x'>\n<b>dock</b> & 'ok'")
  assert.equal(out.includes("<img"), false)
  assert.equal(out.includes("<b>"), false)
  assert.equal(out.includes("&lt;img"), true)
  assert.equal(out.includes("&amp;"), true)
  assert.equal(out.includes("\n"), false)
})

test("buildPortUrl and buildShellArgs validate targets and reject flag injection", () => {
  assert.equal(M.buildPortUrl({ hostPort: 8080, proto: "tcp", urlHost: "127.0.0.1" }), "http://127.0.0.1:8080/")
  assert.equal(M.buildPortUrl({ hostPort: 443, proto: "tcp", urlHost: "10.243.10.4" }), "https://10.243.10.4:443/")
  assert.equal(M.buildPortUrl({ hostPort: 53, proto: "udp", urlHost: "127.0.0.1" }), "")
  assert.equal(M.buildPortUrl({ hostPort: 8080, proto: "tcp", urlHost: "bad host;rm" }), "")
  assert.equal(M.buildPortUrl({ hostPort: 70000, proto: "tcp", urlHost: "127.0.0.1" }), "")

  assert.deepEqual(
    [...M.buildShellArgs({ id: "a91f30c18b42", engine: "podman", hostKind: "local" })],
    ["xdg-terminal-exec", "podman", "exec", "-it", "a91f30c18b42", "sh"]
  )
  assert.deepEqual(
    [...M.buildShellArgs({ id: "a91f30c18b42", engine: "docker", hostKind: "remote", sshTarget: "yann@10.243.10.4" })],
    ["xdg-terminal-exec", "ssh", "-t", "--", "yann@10.243.10.4", "docker", "exec", "-it", "a91f30c18b42", "sh"]
  )
  assert.equal(M.buildShellArgs({ id: "-evil", engine: "docker", hostKind: "local" }), null)
  assert.equal(M.buildShellArgs({ id: "abc123", engine: "docker", hostKind: "remote", sshTarget: "-oProxyCommand=x" }), null)
  assert.equal(M.buildShellArgs({ id: "abc123", engine: "bash", hostKind: "local" }), null)
})

test("formatters, filtering, summary, and tooltip work cleanly", () => {
  assert.equal(M.formatBytes(1073741824), "1.0 GB")
  assert.equal(M.formatBytesCompact(268435456), "256M")
  assert.equal(M.formatMemRatioCompact(268435456, 1073741824), "256M/1G")
  assert.equal(M.formatMemRatioCompact(6710886400, 8589934592), "6.3/8G")

  const demo = M.buildDemoState()
  assert.equal(M.filterContainers(demo.containers, "", "all", "all").length, 6)
  assert.equal(M.filterContainers(demo.containers, "", "running", "all").length, 5)
  assert.equal(M.filterContainers(demo.containers, "", "stopped", "all").length, 1)
  assert.equal(M.filterContainers(demo.containers, "", "issues", "all").length, 1)
  assert.equal(M.filterContainers(demo.containers, ":3000", "all", "all").length, 1)
  assert.equal(M.filterContainers(demo.containers, "", "all", "local-podman").length, 2)

  const sum = M.summarizeVisibleContainers(demo.containers)
  assert.equal(sum.runningCount, 5)
  assert.ok(sum.cpuPct > 30)
  assert.ok(sum.memPct > 60 && sum.memPct < 85)

  assert.equal(M.computeHealthState({ hostsOnline: 0 }, demo.hosts), "error")
  assert.equal(M.computeHealthState({ hostsOnline: 2, issueCount: 1 }, demo.hosts), "warn")
  assert.equal(M.computeHealthState({ hostsOnline: 2, issueCount: 0, offlineRemote: 0 }, demo.hosts), "ok")
  assert.equal(M.computeHealthState({}, []), "empty")

  const tip = M.buildBarTooltip(demo.summary, demo.hosts, { title: "<b>DockLens</b>" })
  assert.equal(tip.includes("<b>"), false)
  assert.equal(tip.includes("&lt;b&gt;"), true)
})

test("static QML safety audit: PlainText, neutralized tooltips, no Array.isArray, no sh -c", () => {
  const qmlFiles = ["BarWidget.qml", "DockPanelContent.qml", "DockLensIcon.qml", "PlainText.qml"]
  for (const file of qmlFiles) {
    const content = fs.readFileSync(path.join(repoRoot, file), "utf8")
    if (file !== "PlainText.qml") {
      assert.equal(/\bText\s*\{/.test(content), false, `${file} must use PlainText instead of raw Text`)
      assert.equal(/Array\.isArray\s*\(/.test(content), false, `${file} must use Model.toArray instead of Array.isArray`)
    } else {
      assert.equal(content.includes("textFormat: Text.PlainText"), true)
    }
    for (const match of content.matchAll(/tooltipText\s*:\s*([^\n]+)/g)) {
      const expr = match[1]
      assert.equal(
        expr.includes("Model.neutralizeMarkup(") || expr.includes("Model.buildBarTooltip("),
        true,
        `${file} tooltipText must neutralize markup: ${expr}`
      )
    }
    assert.equal(/["']sh["']\s*,\s*["']-c["']/.test(content), false, `${file} must not invoke sh -c`)
  }
})

test("i18n parity audit across all 7 locales and QML strings.t keys", () => {
  const i18nDir = path.join(repoRoot, "i18n")
  const en = JSON.parse(fs.readFileSync(path.join(i18nDir, "en.json"), "utf8"))
  const enKeys = Object.keys(en).sort()

  for (const file of ["BarWidget.qml", "DockPanelContent.qml"]) {
    const content = fs.readFileSync(path.join(repoRoot, file), "utf8")
    for (const match of content.matchAll(/strings\.t\(\s*"([^"]+)"\s*\)/g)) {
      assert.equal(Object.prototype.hasOwnProperty.call(en, match[1]), true, `Missing key '${match[1]}' in en.json (${file})`)
    }
  }

  const localeFiles = fs.readdirSync(i18nDir).filter((f) => f.endsWith(".json"))
  assert.ok(localeFiles.length >= 7, "should ship at least 7 locale catalogs")
  for (const lf of localeFiles) {
    const cat = JSON.parse(fs.readFileSync(path.join(i18nDir, lf), "utf8"))
    assert.deepEqual(Object.keys(cat).sort(), enKeys, `${lf} keys must match en.json`)
  }
})
