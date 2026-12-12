.pragma library

var CID_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$/
var SSH_TARGET_RE = /^[A-Za-z0-9][A-Za-z0-9._:@-]{0,127}$/
var URL_HOST_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/

function isList(v) {
  return Array.isArray(v) || Boolean(v && typeof v === "object" && typeof v.length === "number")
}

function toArray(v) {
  if (!isList(v)) return []
  var out = []
  for (var i = 0; i < v.length; i++) out.push(v[i])
  return out
}

function truncateText(raw, maxLen) {
  var limit = maxLen > 0 ? maxLen : 120
  var s = String(raw === undefined || raw === null ? "" : raw)
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .trim()
  if (s.length <= limit) return s
  return s.slice(0, Math.max(1, limit - 1)) + "…"
}

function neutralizeMarkup(raw, maxLen) {
  var clean = truncateText(raw, maxLen || 160)
  return clean
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
}

function sanitizeContainerId(raw) {
  var s = String(raw || "").trim()
  if (!s || s.charAt(0) === "-" || s.length > 128) return ""
  return CID_RE.test(s) ? s : ""
}

function sanitizeSshTarget(raw) {
  var s = String(raw || "").trim()
  if (!s || s.charAt(0) === "-" || s.length > 128) return ""
  return SSH_TARGET_RE.test(s) ? s : ""
}

function buildPortUrl(portBinding) {
  if (!portBinding) return ""
  var hp = Math.floor(Number(portBinding.hostPort) || 0)
  if (hp < 1 || hp > 65535) return ""
  if (String(portBinding.proto || "tcp").toLowerCase() !== "tcp") return ""
  var host = String(portBinding.urlHost || "127.0.0.1").trim()
  if (!host || host === "0.0.0.0" || host === "::" || host === "*") host = "127.0.0.1"
  if (!URL_HOST_RE.test(host) || host.charAt(0) === "-") return ""
  var scheme = (hp === 443 || hp === 8443 || hp === 8006 || hp === 9443) ? "https" : "http"
  return scheme + "://" + host + ":" + hp + "/"
}

function buildShellArgs(container) {
  if (!container) return null
  var cid = sanitizeContainerId(container.id || container.fullId)
  var eng = String(container.engine || "").trim().toLowerCase()
  if (!cid || (eng !== "docker" && eng !== "podman")) return null
  if (container.hostKind === "remote") {
    var target = sanitizeSshTarget(container.sshTarget)
    if (!target) return null
    return ["xdg-terminal-exec", "ssh", "-t", "--", target, eng, "exec", "-it", cid, "sh"]
  }
  return ["xdg-terminal-exec", eng, "exec", "-it", cid, "sh"]
}

function formatBytes(bytes) {
  var b = Number(bytes) || 0
  if (b <= 0) return "0 B"
  var units = ["B", "KB", "MB", "GB", "TB", "PB"]
  var idx = 0
  var val = b
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024
    idx++
  }
  return (val >= 100 || idx === 0 ? Math.round(val) : val.toFixed(1)) + " " + units[idx]
}

function formatBytesCompact(bytes) {
  var b = Number(bytes) || 0
  if (b <= 0) return "0B"
  var units = ["B", "K", "M", "G", "T", "P"]
  var idx = 0
  var val = b
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024
    idx++
  }
  var num = (val >= 100 || idx === 0) ? String(Math.round(val)) : val.toFixed(1).replace(/\.0$/, "")
  return num + units[idx]
}

function formatMemRatioCompact(usedBytes, limitBytes) {
  var u = formatBytesCompact(usedBytes)
  var l = Number(limitBytes) || 0
  if (l <= 0) return u
  var t = formatBytesCompact(l)
  var uUnit = u.slice(-1)
  var tUnit = t.slice(-1)
  if (uUnit === tUnit) return u.slice(0, -1) + "/" + t
  return u + "/" + t
}

function filterByHost(items, hostFilter) {
  var list = toArray(items)
  var hf = String(hostFilter || "all")
  if (hf === "all") return list
  var out = []
  for (var i = 0; i < list.length; i++) {
    if (list[i] && String(list[i].hostId || "") === hf) out.push(list[i])
  }
  return out
}

function filterContainers(containers, query, statusFilter, hostFilter) {
  var list = filterByHost(containers, hostFilter)
  var q = String(query || "").trim().toLowerCase()
  var sf = String(statusFilter || "all")
  var out = []
  for (var i = 0; i < list.length; i++) {
    var c = list[i]
    if (!c) continue
    if (sf === "running" && !c.running) continue
    if (sf === "stopped" && c.running) continue
    if (sf === "issues" && !c.hasIssue) continue
    if (q) {
      var portsTxt = ""
      var ps = toArray(c.ports)
      for (var p = 0; p < ps.length; p++) portsTxt += " :" + ps[p].hostPort + " " + ps[p].containerPort
      var hay = (
        String(c.name || "") + " " +
        String(c.id || "") + " " +
        String(c.image || "") + " " +
        String(c.stack || "") + " " +
        String(c.hostLabel || "") + " " +
        String(c.state || "") + " " +
        portsTxt
      ).toLowerCase()
      if (hay.indexOf(q) === -1) continue
    }
    out.push(c)
  }
  return out
}

function summarizeVisibleContainers(containers) {
  var list = toArray(containers)
  var running = 0
  var cpuSum = 0
  var memUsed = 0
  var perHostLimit = {}
  for (var i = 0; i < list.length; i++) {
    var c = list[i]
    if (!c || !c.running) continue
    running++
    cpuSum += Math.max(0, Number(c.cpuPct) || 0)
    memUsed += Math.max(0, Number(c.memUsed) || 0)
    var lim = Math.max(0, Number(c.memLimit) || 0)
    var hid = String(c.hostId || "local")
    if (!perHostLimit[hid] || lim > perHostLimit[hid]) perHostLimit[hid] = lim
  }
  var memLimit = 0
  var hkeys = Object.keys(perHostLimit)
  for (var k = 0; k < hkeys.length; k++) memLimit += perHostLimit[hkeys[k]]
  var memPct = memLimit > 0 ? Math.min(100, (memUsed / memLimit) * 100.0) : 0
  return {
    runningCount: running,
    totalCount: list.length,
    cpuPct: Math.min(100, cpuSum),
    memUsed: memUsed,
    memLimit: memLimit,
    memPct: memPct
  }
}

function computeHealthState(summary, hosts) {
  var s = summary || {}
  var hs = toArray(hosts)
  if (hs.length === 0) return "empty"
  if ((Number(s.hostsOnline) || 0) === 0) return "error"
  if ((Number(s.offlineRemote) || 0) > 0 || (Number(s.issueCount) || 0) > 0) return "warn"
  return "ok"
}

function buildBarTooltip(summary, hosts, labels) {
  var s = summary || {}
  var L = labels || {}
  var lines = [neutralizeMarkup(L.title || "DockLens", 48)]
  var hs = toArray(hosts)
  if (hs.length === 0 || (Number(s.hostsOnline) || 0) === 0) {
    lines.push(neutralizeMarkup(L.empty || "No active container runtime", 120))
  } else {
    var runLine = String(L.running || "%1/%2 containers running")
      .replace("%1", String(Number(s.runningCount) || 0))
      .replace("%2", String(Number(s.totalCount) || 0))
    lines.push(neutralizeMarkup(runLine, 96))
    var hostLine = String(L.hosts || "%1/%2 hosts online")
      .replace("%1", String(Number(s.hostsOnline) || 0))
      .replace("%2", String(Number(s.hostsTotal) || 0))
    lines.push(neutralizeMarkup(hostLine, 96))
    if ((Number(s.issueCount) || 0) > 0) {
      lines.push(neutralizeMarkup(String(L.unhealthy || "%1 unhealthy or restarting").replace("%1", String(s.issueCount)), 96))
    }
    if ((Number(s.offlineRemote) || 0) > 0) {
      lines.push(neutralizeMarkup(String(L.offlineHosts || "%1 host(s) unreachable").replace("%1", String(s.offlineRemote)), 96))
    }
  }
  if (L.hint) lines.push(neutralizeMarkup(L.hint, 120))
  return lines.join("\n")
}

function buildDemoState() {
  var hosts = [
    {
      id: "local-podman", label: "Local Podman", kind: "local", target: "", engine: "podman",
      online: true, permissionDenied: false, error: "", runningCount: 2, totalCount: 2, issueCount: 0
    },
    {
      id: "ssh-docker-prod", label: "docker-prod", kind: "remote", target: "yann@10.243.10.4", engine: "docker",
      online: true, permissionDenied: false, error: "", runningCount: 3, totalCount: 4, issueCount: 1
    }
  ]

  var containers = [
    {
      key: "ssh-docker-prod:a91f30c18b42", id: "a91f30c18b42", fullId: "a91f30c18b429900",
      name: "caddy-edge", image: "caddy:2.9-alpine", state: "running", status: "Up 14 days (healthy)",
      health: "healthy", running: true, hasIssue: false, hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      hostKind: "remote", sshTarget: "yann@10.243.10.4", engine: "docker", stack: "homelab-edge", service: "caddy",
      ports: [{ hostPort: 443, containerPort: 443, proto: "tcp", hostIp: "0.0.0.0", urlHost: "10.243.10.4" }],
      cpuPct: 1.4, memUsed: 94371840, memLimit: 1073741824, memPct: 8.8
    },
    {
      key: "ssh-docker-prod:f40c11b209aa", id: "f40c11b209aa", fullId: "f40c11b209aa8811",
      name: "postgres-main", image: "postgres:17-alpine", state: "running", status: "Up 14 days (healthy)",
      health: "healthy", running: true, hasIssue: false, hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      hostKind: "remote", sshTarget: "yann@10.243.10.4", engine: "docker", stack: "homelab-edge", service: "postgres",
      ports: [{ hostPort: 5432, containerPort: 5432, proto: "tcp", hostIp: "127.0.0.1", urlHost: "127.0.0.1" }],
      cpuPct: 18.6, memUsed: 6710886400, memLimit: 8589934592, memPct: 78.1
    },
    {
      key: "ssh-docker-prod:7e8b21a501de", id: "7e8b21a501de", fullId: "7e8b21a501de7722",
      name: "grafana-metrics", image: "grafana/grafana:11.4", state: "running", status: "Up 6 days (unhealthy)",
      health: "unhealthy", running: true, hasIssue: true, hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      hostKind: "remote", sshTarget: "yann@10.243.10.4", engine: "docker", stack: "observability", service: "grafana",
      ports: [{ hostPort: 3000, containerPort: 3000, proto: "tcp", hostIp: "0.0.0.0", urlHost: "10.243.10.4" }],
      cpuPct: 6.2, memUsed: 805306368, memLimit: 2147483648, memPct: 37.5
    },
    {
      key: "local-podman:3c19a0d47f10", id: "3c19a0d47f10", fullId: "3c19a0d47f106633",
      name: "redis-cache", image: "redis:7.4-alpine", state: "running", status: "Up 4 hours",
      health: "", running: true, hasIssue: false, hostId: "local-podman", hostLabel: "Local Podman",
      hostKind: "local", sshTarget: "", engine: "podman", stack: "dev-stack", service: "redis",
      ports: [{ hostPort: 6379, containerPort: 6379, proto: "tcp", hostIp: "127.0.0.1", urlHost: "127.0.0.1" }],
      cpuPct: 0.8, memUsed: 52428800, memLimit: 1073741824, memPct: 4.9
    },
    {
      key: "local-podman:91de04f22c88", id: "91de04f22c88", fullId: "91de04f22c885544",
      name: "api-sandbox", image: "node:22-slim", state: "running", status: "Up 2 hours",
      health: "", running: true, hasIssue: false, hostId: "local-podman", hostLabel: "Local Podman",
      hostKind: "local", sshTarget: "", engine: "podman", stack: "dev-stack", service: "api",
      ports: [{ hostPort: 8080, containerPort: 8080, proto: "tcp", hostIp: "127.0.0.1", urlHost: "127.0.0.1" }],
      cpuPct: 11.5, memUsed: 419430400, memLimit: 2147483648, memPct: 19.5
    },
    {
      key: "ssh-docker-prod:114b88e90f01", id: "114b88e90f01", fullId: "114b88e90f014455",
      name: "backup-runner", image: "restic/restic:0.17", state: "exited", status: "Exited (0) 3 hours ago",
      health: "", running: false, hasIssue: false, hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      hostKind: "remote", sshTarget: "yann@10.243.10.4", engine: "docker", stack: "homelab-edge", service: "backup",
      ports: [], cpuPct: 0.0, memUsed: 0, memLimit: 0, memPct: 0.0
    }
  ]

  var stacks = [
    {
      key: "ssh-docker-prod:homelab-edge", name: "homelab-edge", hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      engine: "docker", runningCount: 2, totalCount: 3, issueCount: 0, cpuPct: 20.0, memUsed: 6805258240, memLimit: 8589934592, memPct: 79.2,
      services: ["caddy", "postgres", "backup"], containerIds: ["a91f30c18b42", "f40c11b209aa", "114b88e90f01"]
    },
    {
      key: "ssh-docker-prod:observability", name: "observability", hostId: "ssh-docker-prod", hostLabel: "docker-prod",
      engine: "docker", runningCount: 1, totalCount: 1, issueCount: 1, cpuPct: 6.2, memUsed: 805306368, memLimit: 2147483648, memPct: 37.5,
      services: ["grafana"], containerIds: ["7e8b21a501de"]
    },
    {
      key: "local-podman:dev-stack", name: "dev-stack", hostId: "local-podman", hostLabel: "Local Podman",
      engine: "podman", runningCount: 2, totalCount: 2, issueCount: 0, cpuPct: 12.3, memUsed: 471859200, memLimit: 2147483648, memPct: 22.0,
      services: ["redis", "api"], containerIds: ["3c19a0d47f10", "91de04f22c88"]
    }
  ]

  var images = [
    { key: "ssh-docker-prod:4", id: "9d10b44e0a44", repository: "<none>", tag: "<none>", ref: "9d10b44e0a44", sizeBytes: 618659840, dangling: true, inUse: false, hostId: "ssh-docker-prod", hostLabel: "docker-prod", engine: "docker" },
    { key: "ssh-docker-prod:2", id: "5a77c01f9d22", repository: "grafana/grafana", tag: "11.4", ref: "grafana/grafana:11.4", sizeBytes: 446693376, dangling: false, inUse: true, hostId: "ssh-docker-prod", hostLabel: "docker-prod", engine: "docker" },
    { key: "ssh-docker-prod:1", id: "8b12a90c4e11", repository: "postgres", tag: "17-alpine", ref: "postgres:17-alpine", sizeBytes: 274726912, dangling: false, inUse: true, hostId: "ssh-docker-prod", hostLabel: "docker-prod", engine: "docker" },
    { key: "local-podman:3", id: "2f44e88a1c33", repository: "node", tag: "22-slim", ref: "node:22-slim", sizeBytes: 224395264, dangling: false, inUse: true, hostId: "local-podman", hostLabel: "Local Podman", engine: "podman" }
  ]

  var storage = {
    imagesBytes: 4820000000,
    imagesReclaimable: 1240000000,
    containersBytes: 340000000,
    containersReclaimable: 120000000,
    volumesBytes: 6250000000,
    volumesReclaimable: 0,
    cacheBytes: 1890000000,
    cacheReclaimable: 940000000,
    totalBytes: 13300000000,
    totalReclaimable: 2300000000
  }

  return {
    hosts: hosts,
    containers: containers,
    stacks: stacks,
    images: images,
    storage: storage,
    summary: { hostsOnline: 2, hostsTotal: 2, runningCount: 5, totalCount: 6, issueCount: 1, offlineRemote: 0 },
    sshAliases: ["docker-prod", "pve-condo", "homelab"],
    sampleLogs: "2026-12-12T03:45:10Z level=info msg=\"HTTP Server Listen\" address=[::]:3000\n2026-12-12T03:48:22Z level=warn msg=\"datasource health probe slow\" latency=1.42s\n2026-12-12T03:50:01Z level=error msg=\"upstream prometheus unreachable\" retry=3"
  }
}
