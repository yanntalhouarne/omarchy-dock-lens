import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "DockModel.js" as Model

// DockLens: Unified local Docker, rootless Podman & remote SSH container cockpit.
BarWidget {
  id: root

  property bool popupOpen: false
  property string activeTab: "containers" // "containers" | "stacks" | "storage" | "hosts"
  property bool demoMode: false

  // Settings (persisted by Omarchy plugin runtime)
  readonly property int refreshIntervalSec: Math.max(8, Math.min(120, Math.round(Number(setting("refreshIntervalSec", 15)) || 15)))
  readonly property bool showBarStats: setting("showBarStats", false) === true
  readonly property bool readOnlyMode: setting("readOnlyMode", false) === true
  readonly property bool showStopped: setting("showStopped", true) !== false
  readonly property int logLines: Math.max(20, Math.min(200, Math.round(Number(setting("logLines", 80)) || 80)))

  // Live runtime state
  property var hostsList: []
  property var containersList: []
  property var stacksList: []
  property var imagesList: []
  property var storageInfo: ({
    imagesBytes: 0, imagesReclaimable: 0,
    containersBytes: 0, containersReclaimable: 0,
    volumesBytes: 0, volumesReclaimable: 0,
    cacheBytes: 0, cacheReclaimable: 0,
    totalBytes: 0, totalReclaimable: 0
  })
  property var summaryInfo: ({ hostsOnline: 0, hostsTotal: 0, runningCount: 0, totalCount: 0, issueCount: 0, offlineRemote: 0 })
  property var toolsInfo: ({ docker: false, podman: false, ssh: false, terminal: true, wlCopy: true })
  property var sshAliases: []

  property bool loadingSnapshot: false
  property bool busyAction: false
  property bool savingHost: false
  property string lastError: ""

  // Inline Logs drawer state
  property var logsContainer: null
  property bool loadingLogs: false
  property string logsText: ""
  property string logsError: ""

  // Toast feedback
  property string toastText: ""
  property bool toastIsError: false

  readonly property var demoData: demoMode ? Model.buildDemoState() : null
  readonly property var effectiveHosts: (demoMode && demoData) ? demoData.hosts : hostsList
  readonly property var effectiveContainers: (demoMode && demoData) ? demoData.containers : containersList
  readonly property var effectiveStacks: (demoMode && demoData) ? demoData.stacks : stacksList
  readonly property var effectiveImages: (demoMode && demoData) ? demoData.images : imagesList
  readonly property var effectiveStorage: (demoMode && demoData) ? demoData.storage : storageInfo
  readonly property var effectiveSummary: (demoMode && demoData) ? demoData.summary : summaryInfo
  readonly property var effectiveSshAliases: (demoMode && demoData) ? demoData.sshAliases : sshAliases

  readonly property string healthState: Model.computeHealthState(effectiveSummary, effectiveHosts)
  readonly property int runningCount: (effectiveSummary && Number(effectiveSummary.runningCount)) ? Number(effectiveSummary.runningCount) : 0
  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") === 0) u = u.slice(7)
    return u.replace(/\/+$/, "")
  }
  readonly property string helperPath: pluginDir + "/helpers/dock_helper.py"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n").toString()
  }

  function _showToast(msg, isErr) {
    toastText = String(msg || "")
    toastIsError = Boolean(isErr)
    if (toastText) toastTimer.restart()
  }

  function open(tab) {
    if (tab) activeTab = tab
    popupOpen = true
    if (!demoMode) refreshSnapshot(true)
  }

  function close() {
    popupOpen = false
    logsContainer = null
    logsText = ""
    logsError = ""
  }

  function refreshSnapshot(full) {
    if (demoMode || snapshotProc.running) return
    loadingSnapshot = true
    snapshotProc.buf = ""
    var cmd = ["python3", "-B", helperPath, "snapshot"]
    if (full) cmd.push("--full")
    snapshotProc.command = cmd
    snapshotProc.running = true
    snapshotWatchdog.restart()
  }

  function openLogs(container) {
    if (!container) return
    logsContainer = container
    logsError = ""
    if (demoMode) {
      logsText = demoData.sampleLogs
      loadingLogs = false
      return
    }
    if (logsProc.running) logsProc.running = false
    loadingLogs = true
    logsText = ""
    logsProc.buf = ""
    logsProc.command = [
      "python3", "-B", helperPath, "logs",
      "--host-id", String(container.hostId || ""),
      "--container", String(container.id || ""),
      "--tail", String(logLines)
    ]
    logsProc.running = true
  }

  function closeLogs() {
    if (logsProc.running) logsProc.running = false
    loadingLogs = false
    logsContainer = null
    logsText = ""
    logsError = ""
  }

  function openShell(container) {
    if (!container) return
    var argv = Model.buildShellArgs(container)
    if (!argv) return
    if (demoMode) {
      _showToast(strings.t("toast.shellOpened").arg(container.name), false)
      return
    }
    if (!toolsInfo.terminal) {
      _showToast(strings.t("error.noTerminal"), true)
      return
    }
    Quickshell.execDetached(argv)
    _showToast(strings.t("toast.shellOpened").arg(container.name), false)
    close()
  }

  function openPort(portBinding) {
    var url = Model.buildPortUrl(portBinding)
    if (!url) return
    if (demoMode) {
      _showToast(url, false)
      return
    }
    Quickshell.execDetached(["xdg-open", url])
  }

  function copyToClipboard(text) {
    var s = String(text || "")
    if (!s) return
    if (demoMode) {
      _showToast(strings.t("toast.copied"), false)
      return
    }
    if (wlCopyProc.running) {
      wlCopyProc.payload = ""
      wlCopyProc.stdinEnabled = false
      wlCopyProc.running = false
    }
    wlCopyProc.payload = s
    wlCopyProc.stdinEnabled = true
    wlCopyProc.command = ["wl-copy"]
    wlCopyProc.running = true
  }

  function runContainerAction(container, action) {
    if (!container || readOnlyMode) return
    if (demoMode) {
      _showToast(strings.t("toast.actionOk").arg(container.name).arg(action), false)
      return
    }
    if (actionProc.running) return
    busyAction = true
    actionProc.buf = ""
    actionProc.targetLabel = String(container.name || container.id)
    actionProc.actionLabel = String(action)
    actionProc.command = [
      "python3", "-B", helperPath, "container-action",
      "--host-id", String(container.hostId || ""),
      "--container", String(container.id || ""),
      "--action", String(action)
    ]
    actionProc.running = true
  }

  function runStackAction(stack, action) {
    if (!stack || readOnlyMode) return
    if (demoMode) {
      _showToast(strings.t("toast.actionOk").arg(stack.name).arg(action), false)
      return
    }
    if (actionProc.running) return
    busyAction = true
    actionProc.buf = ""
    actionProc.targetLabel = String(stack.name || "stack")
    actionProc.actionLabel = String(action)
    actionProc.command = [
      "python3", "-B", helperPath, "stack-action",
      "--host-id", String(stack.hostId || ""),
      "--stack", String(stack.name || ""),
      "--action", String(action)
    ]
    actionProc.running = true
  }

  function runPrune(hostId) {
    if (readOnlyMode || !hostId) return
    if (demoMode) {
      _showToast(strings.t("toast.pruned").arg("618.7 MB"), false)
      return
    }
    if (pruneProc.running) return
    busyAction = true
    pruneProc.buf = ""
    pruneProc.command = ["python3", "-B", helperPath, "prune", "--host-id", String(hostId)]
    pruneProc.running = true
  }

  function saveRemoteHost(hostId, labelVal, targetVal, engineVal) {
    var cleanTarget = Model.sanitizeSshTarget(targetVal)
    if (!cleanTarget) {
      lastError = strings.t("error.invalidTarget")
      return
    }
    if (demoMode) {
      _showToast(strings.t("toast.hostSaved").arg(labelVal || cleanTarget), false)
      return
    }
    if (saveHostProc.running) {
      saveHostProc.payload = ""
      saveHostProc.stdinEnabled = false
      saveHostProc.running = false
    }
    savingHost = true
    lastError = ""
    saveHostProc.buf = ""
    saveHostProc.payload = JSON.stringify({
      id: String(hostId || "").trim(),
      label: String(labelVal || "").trim(),
      target: cleanTarget,
      engine: String(engineVal || "auto").trim()
    })
    saveHostProc.stdinEnabled = true
    saveHostProc.command = ["python3", "-B", helperPath, "save-host"]
    saveHostProc.running = true
  }

  function removeRemoteHost(hostId, labelVal) {
    if (!hostId) return
    if (demoMode) {
      _showToast(strings.t("toast.hostRemoved").arg(labelVal || hostId), false)
      return
    }
    if (rmHostProc.running) return
    rmHostProc.buf = ""
    rmHostProc.hostLabel = String(labelVal || hostId)
    rmHostProc.command = ["python3", "-B", helperPath, "remove-host", "--id", String(hostId)]
    rmHostProc.running = true
  }

  Component.onCompleted: {
    if (!demoMode) refreshSnapshot(false)
  }

  Component.onDestruction: {
    snapshotWatchdog.stop()
    if (snapshotProc.running) snapshotProc.running = false
    if (logsProc.running) logsProc.running = false
    if (saveHostProc.running) {
      saveHostProc.payload = ""
      saveHostProc.stdinEnabled = false
      saveHostProc.running = false
    }
    if (wlCopyProc.running) {
      wlCopyProc.payload = ""
      wlCopyProc.stdinEnabled = false
      wlCopyProc.running = false
    }
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: !root.demoMode
    onTriggered: root.refreshSnapshot(root.popupOpen)
  }

  Timer {
    id: snapshotWatchdog
    interval: 16000
    onTriggered: {
      if (snapshotProc.running) {
        snapshotProc.running = false
        snapshotProc.buf = ""
        root.loadingSnapshot = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: postActionTimer
    interval: 1200
    onTriggered: root.refreshSnapshot(root.popupOpen)
  }

  Timer {
    id: toastTimer
    interval: 3200
    onTriggered: {
      root.toastText = ""
      root.toastIsError = false
    }
  }

  // ==================== HELPER PROCESSES ====================
  Process {
    id: snapshotProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { snapshotProc.buf += line } }
    onExited: function() {
      snapshotWatchdog.stop()
      root.loadingSnapshot = false
      if (!snapshotProc.buf) return
      try {
        var d = JSON.parse(snapshotProc.buf)
        if (!d) return
        root.hostsList = d.hosts || []
        root.containersList = d.containers || []
        root.stacksList = d.stacks || []
        root.imagesList = d.images || []
        if (d.storage) root.storageInfo = d.storage
        if (d.summary) root.summaryInfo = d.summary
        if (d.tools) root.toolsInfo = d.tools
        if (d.sshAliases !== undefined) root.sshAliases = d.sshAliases || []
        root.lastError = d.ok ? "" : String(d.error || strings.t("error.requestFailed"))
      } catch (e) {}
    }
  }

  Process {
    id: logsProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { logsProc.buf += line } }
    onExited: function() {
      root.loadingLogs = false
      if (!logsProc.buf) {
        root.logsError = strings.t("error.requestFailed")
        return
      }
      try {
        var d = JSON.parse(logsProc.buf)
        if (d && d.ok) {
          root.logsText = String(d.logs || "")
          root.logsError = ""
        } else {
          root.logsError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
        }
      } catch (e) {
        root.logsError = strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: actionProc
    property string buf: ""
    property string targetLabel: ""
    property string actionLabel: ""
    stdout: SplitParser { onRead: function(line) { actionProc.buf += line } }
    onExited: function() {
      root.busyAction = false
      try {
        var d = JSON.parse(actionProc.buf || "{}")
        if (d && d.ok) {
          root._showToast(strings.t("toast.actionOk").arg(actionProc.targetLabel).arg(actionProc.actionLabel), false)
          postActionTimer.restart()
        } else {
          root._showToast((d && d.error) ? String(d.error) : strings.t("error.requestFailed"), true)
        }
      } catch (e) {
        root._showToast(strings.t("error.requestFailed"), true)
      }
    }
  }

  Process {
    id: pruneProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { pruneProc.buf += line } }
    onExited: function() {
      root.busyAction = false
      try {
        var d = JSON.parse(pruneProc.buf || "{}")
        if (d && d.ok) {
          root._showToast(strings.t("toast.pruned").arg(Model.formatBytes(d.reclaimedBytes || 0)), false)
          postActionTimer.restart()
        } else {
          root._showToast((d && d.error) ? String(d.error) : strings.t("error.requestFailed"), true)
        }
      } catch (e) {
        root._showToast(strings.t("error.requestFailed"), true)
      }
    }
  }

  Process {
    id: saveHostProc
    property string buf: ""
    property string payload: ""
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: SplitParser { onRead: function(line) { saveHostProc.buf += line } }
    onExited: function() {
      root.savingHost = false
      try {
        var d = JSON.parse(saveHostProc.buf || "{}")
        if (d && d.ok) {
          root.lastError = ""
          var lbl = (d.host && d.host.label) ? d.host.label : "SSH host"
          root._showToast(strings.t("toast.hostSaved").arg(lbl), false)
          panel.onHostSaved()
          root.refreshSnapshot(true)
        } else {
          root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
        }
      } catch (e) {
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: rmHostProc
    property string buf: ""
    property string hostLabel: ""
    stdout: SplitParser { onRead: function(line) { rmHostProc.buf += line } }
    onExited: function() {
      try {
        var d = JSON.parse(rmHostProc.buf || "{}")
        if (d && d.ok) {
          root._showToast(strings.t("toast.hostRemoved").arg(rmHostProc.hostLabel), false)
          root.refreshSnapshot(true)
        } else {
          root._showToast((d && d.error) ? String(d.error) : strings.t("error.requestFailed"), true)
        }
      } catch (e) {}
    }
  }

  // Safe stdin-only clipboard copy via wl-copy (never puts copied text in argv)
  Process {
    id: wlCopyProc
    property string payload: ""
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    onExited: function(code) {
      if (code === 0) root._showToast(strings.t("toast.copied"), false)
    }
  }

  // ==================== COMPACT BAR INDICATOR ====================
  WidgetButton {
    id: button
    bar: root.bar
    text: ""
    labelVisible: false
    hasVisualContent: true
    fixedWidth: root.vertical ? -1 : Math.ceil(barRow.implicitWidth + Style.spaceReal(9))
    fixedHeight: root.vertical ? Math.ceil(barRow.implicitHeight + Style.spaceReal(7)) : -1
    tooltipText: Model.buildBarTooltip(root.effectiveSummary, root.effectiveHosts, {
      title: strings.t("plugin.name"),
      running: strings.t("tooltip.running"),
      hosts: strings.t("tooltip.hosts"),
      unhealthy: strings.t("tooltip.unhealthy"),
      offlineHosts: strings.t("tooltip.offlineHosts"),
      empty: strings.t("tooltip.empty"),
      hint: strings.t("tooltip.hint")
    })

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        root.refreshSnapshot(true)
      } else if (mouseButton === Qt.RightButton) {
        if (root.popupOpen && root.activeTab === "stacks") root.close()
        else root.open("stacks")
      } else {
        if (root.popupOpen) root.close()
        else root.open("containers")
      }
    }

    Row {
      id: barRow
      anchors.centerIn: parent
      spacing: Style.space(5)

      DockLensIcon {
        id: barIcon
        width: Math.max(15, Math.round(Style.font.body + 2))
        height: width
        anchors.verticalCenter: parent.verticalCenter
        iconColor: {
          if (root.healthState === "error") return Commons.Color.urgent
          if (root.healthState === "warn") return Commons.Color.warning
          if (root.runningCount > 0) return Commons.Color.accent
          return root.bar ? root.bar.barForeground : Commons.Color.foreground
        }
      }

      PlainText {
        visible: root.showBarStats && !root.vertical && (Number(root.effectiveSummary.hostsOnline) || 0) > 0
        text: root.runningCount + "/" + (Number(root.effectiveSummary.totalCount) || 0)
        color: root.bar ? root.bar.barForeground : Commons.Color.foreground
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
        font.bold: true
        anchors.verticalCenter: parent.verticalCenter
      }
    }
  }

  // ==================== KEYBOARD PANEL POPUP ====================
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: panel.defaultFocusTarget
    contentWidth: popup.fittedContentWidth(Style.space(544))
    contentHeight: popup.fittedContentHeight(panel.implicitHeight)

    DockPanelContent {
      id: panel
      width: parent.width
      strings: strings
      open: root.popupOpen
      activeTab: root.activeTab
      readOnlyMode: root.readOnlyMode
      showStoppedDefault: root.showStopped
      hostsList: root.effectiveHosts
      containersList: root.effectiveContainers
      stacksList: root.effectiveStacks
      imagesList: root.effectiveImages
      storageInfo: root.effectiveStorage
      summaryInfo: root.effectiveSummary
      sshAliases: root.effectiveSshAliases
      loadingSnapshot: root.loadingSnapshot
      busyAction: root.busyAction
      savingHost: root.savingHost
      lastError: root.lastError
      logsContainer: root.logsContainer
      loadingLogs: root.loadingLogs
      logsText: root.logsText
      logsError: root.logsError
      toastText: root.toastText
      toastIsError: root.toastIsError

      onTabSelected: function(tab) { root.activeTab = tab }
      onCloseRequested: root.close()
      onRefreshRequested: root.refreshSnapshot(true)
      onOpenLogsRequested: function(c) { root.openLogs(c) }
      onCloseLogsRequested: root.closeLogs()
      onOpenShellRequested: function(c) { root.openShell(c) }
      onOpenPortRequested: function(pb) { root.openPort(pb) }
      onCopyRequested: function(txt) { root.copyToClipboard(txt) }
      onContainerActionRequested: function(c, act) { root.runContainerAction(c, act) }
      onStackActionRequested: function(st, act) { root.runStackAction(st, act) }
      onPruneRequested: function(hid) { root.runPrune(hid) }
      onSaveHostRequested: function(hid, lbl, tgt, eng) { root.saveRemoteHost(hid, lbl, tgt, eng) }
      onRemoveHostRequested: function(hid, lbl) { root.removeRemoteHost(hid, lbl) }
    }
  }
}
