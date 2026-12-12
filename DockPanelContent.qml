import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "DockModel.js" as Model

// 4-tab Docker & Podman cockpit hosted inside KeyboardPanel:
//   1. Containers — search, aligned per-container CPU/RAM bars, clickable port pills, inline logs, 1-click shell, guarded stop/restart
//   2. Stacks     — auto-grouped Compose projects & Podman pods with rolled-up meters and guarded stack controls
//   3. Storage    — disk breakdown bars (images/containers/volumes/cache), image inventory, guarded dangling prune
//   4. Hosts      — local Docker/Podman runtimes + zero-terminal remote SSH host manager with ~/.ssh/config suggestions
Item {
  id: popup

  required property var strings
  property bool open: false
  property string activeTab: "containers"
  property bool readOnlyMode: false
  property bool showStoppedDefault: true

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
  property var sshAliases: []

  property bool loadingSnapshot: false
  property bool busyAction: false
  property bool savingHost: false
  property string lastError: ""

  property var logsContainer: null
  property bool loadingLogs: false
  property string logsText: ""
  property string logsError: ""

  property string toastText: ""
  property bool toastIsError: false

  // Local view state
  property string searchQuery: ""
  property string hostFilter: "all"
  property string statusFilter: showStoppedDefault ? "all" : "running"
  property int selectedIndex: 0
  property string armedActionKey: ""
  property bool showAddHost: false
  property string editHostId: ""
  property string editEngine: "auto"

  signal tabSelected(string tab)
  signal closeRequested()
  signal refreshRequested()
  signal openLogsRequested(var container)
  signal closeLogsRequested()
  signal openShellRequested(var container)
  signal openPortRequested(var portBinding)
  signal copyRequested(string text)
  signal containerActionRequested(var container, string action)
  signal stackActionRequested(var stack, string action)
  signal pruneRequested(string hostId)
  signal saveHostRequested(string hostId, string labelVal, string targetVal, string engineVal)
  signal removeHostRequested(string hostId, string labelVal)

  implicitWidth: Style.space(544)
  implicitHeight: mainCol.implicitHeight
  readonly property alias defaultFocusTarget: keySink

  readonly property color fg: Commons.Color.popups.text
  readonly property color muted: Commons.Color.muted
  readonly property color accent: Commons.Color.accent
  readonly property color warnCol: Commons.Color.warning
  readonly property color critCol: Commons.Color.urgent
  readonly property color okCol: "#34d399"
  readonly property color cardBg: Qt.rgba(fg.r, fg.g, fg.b, 0.04)
  readonly property color cardBorder: Qt.rgba(fg.r, fg.g, fg.b, 0.11)
  readonly property color inputBg: Qt.rgba(fg.r, fg.g, fg.b, 0.06)

  readonly property var activeHostChips: {
    var list = Model.toArray(hostsList)
    var out = []
    for (var i = 0; i < list.length; i++) {
      var h = list[i]
      if (!h) continue
      if (h.online || h.kind === "remote") out.push(h)
    }
    return out
  }
  readonly property bool multiHost: activeHostChips.length > 1
  readonly property var localHosts: {
    var list = Model.toArray(hostsList)
    var out = []
    for (var i = 0; i < list.length; i++) if (list[i] && list[i].kind === "local") out.push(list[i])
    return out
  }
  readonly property var remoteHosts: {
    var list = Model.toArray(hostsList)
    var out = []
    for (var i = 0; i < list.length; i++) if (list[i] && list[i].kind === "remote") out.push(list[i])
    return out
  }
  readonly property var filteredContainers: Model.filterContainers(containersList, searchQuery, statusFilter, hostFilter)
  readonly property var visibleSummary: Model.summarizeVisibleContainers(Model.filterByHost(containersList, hostFilter))
  readonly property var visibleStacks: Model.filterByHost(stacksList, hostFilter)
  readonly property var visibleImages: Model.filterByHost(imagesList, hostFilter)
  readonly property int issueCount: (summaryInfo && Number(summaryInfo.issueCount)) ? Number(summaryInfo.issueCount) : 0
  readonly property int offlineRemote: (summaryInfo && Number(summaryInfo.offlineRemote)) ? Number(summaryInfo.offlineRemote) : 0
  readonly property string pruneTargetHostId: {
    if (hostFilter !== "all") return hostFilter
    for (var i = 0; i < activeHostChips.length; i++) {
      if (activeHostChips[i] && activeHostChips[i].online) return String(activeHostChips[i].id || "")
    }
    return ""
  }

  function _cardRadius() {
    var cr = Style.cornerRadius
    if (cr <= 0) return Style.space(4)
    return Math.min(cr, Style.space(8))
  }

  function _usageColor(pct) {
    if (pct >= 85) return popup.critCol
    if (pct >= 70) return popup.warnCol
    return popup.accent
  }

  function _stateDotColor(c) {
    if (!c) return popup.muted
    if (c.health === "unhealthy" || (c.hasIssue && !c.running)) return popup.critCol
    if (c.state === "restarting" || c.health === "starting" || c.state === "paused") return popup.warnCol
    if (c.running) return popup.okCol
    return Qt.rgba(popup.muted.r, popup.muted.g, popup.muted.b, 0.45)
  }

  function _armAction(key, callback) {
    if (armedActionKey === key) {
      armedActionKey = ""
      armTimer.stop()
      callback()
    } else {
      armedActionKey = key
      armTimer.restart()
    }
  }

  function _clearHostForm() {
    editHostId = ""
    editEngine = "auto"
    hostLabelInput.text = ""
    hostTargetInput.text = ""
  }

  function onHostSaved() {
    showAddHost = false
    _clearHostForm()
  }

  Timer {
    id: armTimer
    interval: 4500
    onTriggered: popup.armedActionKey = ""
  }

  onOpenChanged: {
    if (open) {
      selectedIndex = 0
      keySink.forceActiveFocus()
    } else {
      armedActionKey = ""
      armTimer.stop()
    }
  }

  onActiveTabChanged: {
    armedActionKey = ""
    if (activeTab !== "containers" && logsContainer !== null) closeLogsRequested()
  }

  onFilteredContainersChanged: {
    if (selectedIndex >= filteredContainers.length) {
      selectedIndex = Math.max(0, filteredContainers.length - 1)
    }
  }

  // Keyboard navigation sink
  Item {
    id: keySink
    focus: true
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Escape) {
        if (popup.logsContainer !== null) {
          popup.closeLogsRequested()
        } else if (popup.showAddHost) {
          popup.showAddHost = false
          popup._clearHostForm()
        } else if (popup.armedActionKey) {
          popup.armedActionKey = ""
        } else {
          popup.closeRequested()
        }
        event.accepted = true
        return
      }
      if (searchInput.activeFocus || hostLabelInput.activeFocus || hostTargetInput.activeFocus) return

      if (event.key === Qt.Key_R) {
        popup.refreshRequested()
        event.accepted = true
      } else if (event.key === Qt.Key_1) {
        popup.tabSelected("containers")
        event.accepted = true
      } else if (event.key === Qt.Key_2) {
        popup.tabSelected("stacks")
        event.accepted = true
      } else if (event.key === Qt.Key_3) {
        popup.tabSelected("storage")
        event.accepted = true
      } else if (event.key === Qt.Key_4) {
        popup.tabSelected("hosts")
        event.accepted = true
      } else if (popup.activeTab === "containers" && popup.filteredContainers.length > 0) {
        if (event.key === Qt.Key_Down || event.key === Qt.Key_J) {
          popup.selectedIndex = Math.min(popup.filteredContainers.length - 1, popup.selectedIndex + 1)
          event.accepted = true
        } else if (event.key === Qt.Key_Up || event.key === Qt.Key_K) {
          popup.selectedIndex = Math.max(0, popup.selectedIndex - 1)
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          var sel = popup.filteredContainers[popup.selectedIndex]
          if (sel && sel.running) popup.openShellRequested(sel)
          event.accepted = true
        } else if (event.key === Qt.Key_L) {
          var selL = popup.filteredContainers[popup.selectedIndex]
          if (selL) popup.openLogsRequested(selL)
          event.accepted = true
        } else if (event.key === Qt.Key_Slash) {
          searchInput.forceActiveFocus()
          event.accepted = true
        }
      }
    }
  }

  Column {
    id: mainCol
    width: parent.width
    spacing: Style.space(8)

    // ===================== HEADER =====================
    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      Row {
        spacing: Style.space(7)
        Layout.alignment: Qt.AlignVCenter

        DockLensIcon {
          width: Style.space(18)
          height: Style.space(18)
          iconColor: popup.accent
          anchors.verticalCenter: parent.verticalCenter
        }

        Column {
          spacing: 1
          anchors.verticalCenter: parent.verticalCenter

          PlainText {
            text: strings.t("plugin.name")
            color: popup.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          PlainText {
            text: (Number(popup.summaryInfo.hostsOnline) || 0) > 0
              ? strings.t("header.subtitle")
                  .arg(Number(popup.summaryInfo.runningCount) || 0)
                  .arg(Number(popup.summaryInfo.totalCount) || 0)
                  .arg(Number(popup.summaryInfo.hostsOnline) || 0)
                  .arg(Number(popup.summaryInfo.hostsTotal) || 0)
              : strings.t("header.noRuntimes")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(9, Style.font.caption - 1)
          }
        }
      }

      Item { Layout.fillWidth: true }

      // 4-tab pill bar
      Rectangle {
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: tabRow.implicitWidth + Style.space(6)
        implicitHeight: Style.space(26)

        Row {
          id: tabRow
          anchors.centerIn: parent
          spacing: Style.space(2)

          Repeater {
            model: [
              { id: "containers", icon: "󰡨", label: strings.t("tab.containers"), dot: popup.issueCount > 0 ? popup.warnCol : "transparent" },
              { id: "stacks",     icon: "󰆧", label: strings.t("tab.stacks"),     dot: "transparent" },
              { id: "storage",    icon: "󰋊", label: strings.t("tab.storage"),    dot: "transparent" },
              { id: "hosts",      icon: "󰒋", label: strings.t("tab.hosts"),      dot: popup.offlineRemote > 0 ? popup.critCol : "transparent" }
            ]
            delegate: Rectangle {
              id: tBtn
              required property var modelData
              readonly property bool active: popup.activeTab === modelData.id
              radius: Math.max(2, popup._cardRadius() - 2)
              color: active
                ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24)
                : (tHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08) : "transparent")
              implicitWidth: tInner.implicitWidth + Style.space(12)
              implicitHeight: Style.space(20)

              HoverHandler { id: tHover }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup.tabSelected(tBtn.modelData.id)
              }

              Row {
                id: tInner
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText {
                  text: tBtn.modelData.icon
                  color: tBtn.active ? popup.accent : popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  anchors.verticalCenter: parent.verticalCenter
                }
                PlainText {
                  text: tBtn.modelData.label
                  color: tBtn.active ? popup.fg : popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: tBtn.active
                  anchors.verticalCenter: parent.verticalCenter
                }
                Rectangle {
                  visible: tBtn.modelData.dot !== "transparent"
                  width: 5
                  height: 5
                  radius: 3
                  color: tBtn.modelData.dot
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
            }
          }
        }
      }

      Button {
        iconText: "󰑐"
        iconSize: Style.font.bodySmall
        tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"), 48)
        horizontalPadding: Style.space(5)
        verticalPadding: Style.space(4)
        foreground: popup.loadingSnapshot ? popup.accent : popup.muted
        onClicked: popup.refreshRequested()
      }

      Button {
        iconText: "󰐕"
        iconSize: Style.font.bodySmall
        tooltipText: Model.neutralizeMarkup(strings.t("action.addHost"), 48)
        horizontalPadding: Style.space(5)
        verticalPadding: Style.space(4)
        foreground: (popup.activeTab === "hosts" && popup.showAddHost) ? popup.accent : popup.muted
        onClicked: {
          popup.tabSelected("hosts")
          popup.showAddHost = true
          Qt.callLater(function() { hostTargetInput.forceActiveFocus() })
        }
      }
    }

    // ===================== MULTI-HOST CHIP BAR =====================
    Row {
      visible: popup.multiHost
      width: parent.width
      spacing: Style.space(5)

      Rectangle {
        readonly property bool isSel: popup.hostFilter === "all"
        radius: Style.space(4)
        color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : popup.cardBg
        border.width: Style.spacing.hairline
        border.color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : popup.cardBorder
        implicitWidth: allChipLbl.implicitWidth + Style.space(14)
        implicitHeight: Style.space(22)

        PlainText {
          id: allChipLbl
          anchors.centerIn: parent
          text: strings.t("header.allHosts").arg(popup.activeHostChips.length)
          color: parent.isSel ? popup.fg : popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          font.bold: parent.isSel
        }
        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: popup.hostFilter = "all"
        }
      }

      Repeater {
        model: popup.activeHostChips
        delegate: Rectangle {
          id: hChip
          required property var modelData
          readonly property bool isSel: popup.hostFilter === modelData.id
          radius: Style.space(4)
          color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : popup.cardBg
          border.width: Style.spacing.hairline
          border.color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : popup.cardBorder
          implicitWidth: hChipRow.implicitWidth + Style.space(14)
          implicitHeight: Style.space(22)

          Row {
            id: hChipRow
            anchors.centerIn: parent
            spacing: Style.space(5)
            Rectangle {
              width: 6
              height: 6
              radius: 3
              color: !hChip.modelData.online
                ? popup.critCol
                : (hChip.modelData.issueCount > 0 ? popup.warnCol : popup.okCol)
              anchors.verticalCenter: parent.verticalCenter
            }
            PlainText {
              text: hChip.modelData.label + (hChip.modelData.online ? (" " + hChip.modelData.runningCount + "/" + hChip.modelData.totalCount) : "")
              color: hChip.isSel ? popup.fg : popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: hChip.isSel
              anchors.verticalCenter: parent.verticalCenter
            }
          }
          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: popup.hostFilter = hChip.modelData.id
          }
        }
      }
    }

    // Toast / Error Banner
    Rectangle {
      visible: popup.toastText.length > 0 || (popup.lastError.length > 0 && popup.activeTab !== "hosts")
      width: parent.width
      implicitHeight: visible ? Style.space(28) : 0
      radius: popup._cardRadius()
      color: (popup.toastText ? popup.toastIsError : true)
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.16)
        : Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.14)
      border.width: Style.spacing.hairline
      border.color: (popup.toastText ? popup.toastIsError : true)
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.45)
        : Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.40)

      PlainText {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: Style.space(10)
        anchors.rightMargin: Style.space(10)
        elide: Text.ElideRight
        text: popup.toastText || popup.lastError
        color: (popup.toastText ? popup.toastIsError : true) ? popup.critCol : popup.fg
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }

    // ===================== TAB 1: CONTAINERS =====================
    Column {
      visible: popup.activeTab === "containers"
      width: parent.width
      spacing: Style.space(7)

      // Search & status filters
      RowLayout {
        width: parent.width
        spacing: Style.space(6)

        Rectangle {
          Layout.fillWidth: true
          implicitHeight: Style.space(28)
          radius: popup._cardRadius()
          color: popup.inputBg
          border.width: Style.spacing.hairline
          border.color: searchInput.activeFocus ? popup.accent : popup.cardBorder

          RowLayout {
            anchors.fill: parent
            anchors.leftMargin: Style.space(8)
            anchors.rightMargin: Style.space(6)
            spacing: Style.space(6)

            PlainText {
              text: "󰍉"
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            TextInput {
              id: searchInput
              Layout.fillWidth: true
              color: popup.fg
              selectionColor: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.35)
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              clip: true
              onTextChanged: popup.searchQuery = text
              Keys.onEscapePressed: {
                if (text.length > 0) text = ""
                else keySink.forceActiveFocus()
              }

              PlainText {
                visible: searchInput.text.length === 0
                anchors.verticalCenter: parent.verticalCenter
                text: strings.t("containers.search")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            Button {
              visible: searchInput.text.length > 0
              iconText: "󰅖"
              iconSize: Style.font.caption
              horizontalPadding: Style.space(3)
              verticalPadding: Style.space(2)
              foreground: popup.muted
              onClicked: searchInput.text = ""
            }
          }
        }

        // Filter pills
        Rectangle {
          radius: popup._cardRadius()
          color: popup.cardBg
          border.width: Style.spacing.hairline
          border.color: popup.cardBorder
          implicitWidth: sfRow.implicitWidth + Style.space(6)
          implicitHeight: Style.space(28)

          Row {
            id: sfRow
            anchors.centerIn: parent
            spacing: Style.space(2)
            Repeater {
              model: [
                { id: "all",     label: strings.t("containers.filterAll") },
                { id: "running", label: strings.t("containers.filterRunning") },
                { id: "stopped", label: strings.t("containers.filterStopped") },
                { id: "issues",  label: strings.t("containers.filterIssues") }
              ]
              delegate: Rectangle {
                id: sfPill
                required property var modelData
                readonly property bool isSel: popup.statusFilter === modelData.id
                radius: Math.max(2, popup._cardRadius() - 2)
                color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24) : "transparent"
                implicitWidth: sfLbl.implicitWidth + Style.space(10)
                implicitHeight: Style.space(22)
                PlainText {
                  id: sfLbl
                  anchors.centerIn: parent
                  text: sfPill.modelData.label
                  color: sfPill.isSel ? popup.fg : (sfPill.modelData.id === "issues" && popup.issueCount > 0 ? popup.warnCol : popup.muted)
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: sfPill.isSel
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    popup.statusFilter = sfPill.modelData.id
                    popup.selectedIndex = 0
                  }
                }
              }
            }
          }
        }
      }

      // Whole-host / visible-containers CPU & RAM summary strip
      Rectangle {
        visible: popup.visibleSummary.runningCount > 0 && popup.visibleSummary.memLimit > 0
        width: parent.width
        implicitHeight: visible ? Style.space(28) : 0
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder

        RowLayout {
          anchors.fill: parent
          anchors.leftMargin: Style.space(9)
          anchors.rightMargin: Style.space(9)
          spacing: Style.space(10)

          PlainText {
            text: "󰡨"
            color: popup.accent
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          RowLayout {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            spacing: Style.space(6)
            PlainText {
              text: "CPU"
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
            }
            Rectangle {
              Layout.fillWidth: true
              implicitHeight: Style.space(5)
              radius: Style.space(3)
              color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
              Rectangle {
                width: popup.visibleSummary.cpuPct > 0 ? Math.max(3, parent.width * Math.min(1, popup.visibleSummary.cpuPct / 100.0)) : 0
                height: parent.height
                radius: parent.radius
                color: popup._usageColor(popup.visibleSummary.cpuPct)
              }
            }
            PlainText {
              text: popup.visibleSummary.cpuPct.toFixed(1) + "%"
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
            }
          }

          Rectangle {
            width: Style.spacing.hairline
            height: Style.space(12)
            color: popup.cardBorder
          }

          RowLayout {
            Layout.fillWidth: true
            Layout.preferredWidth: 1.55
            spacing: Style.space(6)
            PlainText {
              text: "RAM"
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
            }
            Rectangle {
              Layout.fillWidth: true
              implicitHeight: Style.space(5)
              radius: Style.space(3)
              color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
              Rectangle {
                width: popup.visibleSummary.memPct > 0 ? Math.max(3, parent.width * Math.min(1, popup.visibleSummary.memPct / 100.0)) : 0
                height: parent.height
                radius: parent.radius
                color: popup._usageColor(popup.visibleSummary.memPct)
              }
            }
            PlainText {
              text: Model.formatBytes(popup.visibleSummary.memUsed) + "/" + Model.formatBytes(popup.visibleSummary.memLimit) + " (" + Math.round(popup.visibleSummary.memPct) + "%)"
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
            }
          }
        }
      }

      // Inline Logs Drawer (opens when user clicks Logs or presses L)
      Rectangle {
        visible: popup.logsContainer !== null
        width: parent.width
        implicitHeight: visible ? Style.space(150) : 0
        radius: popup._cardRadius()
        color: Qt.rgba(Commons.Color.background.r, Commons.Color.background.g, Commons.Color.background.b, 0.72)
        border.width: Style.spacing.hairline
        border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.50)
        clip: true

        ColumnLayout {
          anchors.fill: parent
          anchors.margins: Style.space(8)
          spacing: Style.space(5)

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)

            PlainText {
              text: "󰌱"
              color: popup.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            PlainText {
              Layout.fillWidth: true
              elide: Text.ElideRight
              text: popup.logsContainer ? strings.t("logs.title").arg(popup.logsContainer.name) : ""
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }

            Button {
              iconText: "󰑐"
              iconSize: Style.font.caption
              tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"), 48)
              horizontalPadding: Style.space(4)
              verticalPadding: Style.space(2)
              foreground: popup.loadingLogs ? popup.accent : popup.muted
              onClicked: if (popup.logsContainer) popup.openLogsRequested(popup.logsContainer)
            }

            Button {
              visible: popup.logsText.length > 0
              text: strings.t("action.copyLogs")
              iconText: "󰆏"
              fontSize: Math.max(9, Style.font.caption - 1)
              iconSize: Style.font.caption
              horizontalPadding: Style.space(6)
              verticalPadding: Style.space(2)
              foreground: popup.muted
              onClicked: popup.copyRequested(popup.logsText)
            }

            Button {
              iconText: "󰅖"
              iconSize: Style.font.caption
              tooltipText: Model.neutralizeMarkup(strings.t("action.close"), 32)
              horizontalPadding: Style.space(4)
              verticalPadding: Style.space(2)
              foreground: popup.muted
              onClicked: popup.closeLogsRequested()
            }
          }

          Flickable {
            Layout.fillWidth: true
            Layout.fillHeight: true
            contentWidth: width
            contentHeight: logsBody.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            PlainText {
              id: logsBody
              width: parent.width
              wrapMode: Text.WrapAnywhere
              text: popup.loadingLogs
                ? strings.t("logs.loading")
                : (popup.logsError ? popup.logsError : (popup.logsText || strings.t("logs.empty")))
              color: popup.logsError ? popup.critCol : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.88)
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
            }
          }
        }
      }

      // Container List Card
      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(340), Math.max(Style.space(116), contCol.implicitHeight + Style.space(14)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.filteredContainers.length === 0
          anchors.centerIn: parent
          width: parent.width - Style.space(32)
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: Model.toArray(popup.containersList).length === 0
            ? strings.t("containers.emptyNone")
            : strings.t("containers.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          id: contFlick
          anchors.fill: parent
          anchors.margins: Style.space(6)
          anchors.rightMargin: contFlick.contentHeight > contFlick.height ? Style.space(11) : Style.space(6)
          contentWidth: width
          contentHeight: contCol.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: contCol
            width: contFlick.width
            spacing: Style.space(4)

            Repeater {
              model: popup.filteredContainers
              delegate: Rectangle {
                id: cCard
                required property var modelData
                required property int index

                readonly property bool isSelected: popup.selectedIndex === index
                readonly property bool isHot: cHover.hovered || isSelected
                readonly property string restKey: modelData.key + ":restart"
                readonly property string stopKey: modelData.key + ":stop"
                readonly property real cpuVal: Math.max(0, Math.min(100, Number(modelData.cpuPct) || 0))
                readonly property real memVal: Math.max(0, Math.min(100, Number(modelData.memPct) || 0))
                readonly property var firstPort: {
                  var ps = Model.toArray(modelData.ports)
                  for (var i = 0; i < ps.length; i++) if (ps[i] && ps[i].proto === "tcp") return ps[i]
                  return null
                }

                width: contCol.width
                height: modelData.running ? Style.space(50) : Style.space(44)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: isSelected
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.14)
                  : (cHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.02))
                border.width: Style.spacing.hairline
                border.color: modelData.hasIssue
                  ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.45)
                  : (isSelected ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.50) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.07))

                HoverHandler {
                  id: cHover
                  onHoveredChanged: if (hovered) popup.selectedIndex = cCard.index
                }

                MouseArea {
                  anchors.fill: parent
                  cursorShape: cCard.modelData.running ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: if (cCard.modelData.running) popup.openShellRequested(cCard.modelData)
                }

                ColumnLayout {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(9)
                  anchors.rightMargin: Style.space(6)
                  anchors.topMargin: Style.space(5)
                  anchors.bottomMargin: Style.space(5)
                  spacing: Style.space(3)

                  // Row 1: status dot, name, image/stack/port pills, hover actions + Shell/Start
                  RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(7)

                    Rectangle {
                      Layout.preferredWidth: Style.space(8)
                      Layout.preferredHeight: Style.space(8)
                      radius: Style.space(4)
                      color: popup._stateDotColor(cCard.modelData)
                      Layout.alignment: Qt.AlignVCenter
                    }

                    Item {
                      Layout.fillWidth: true
                      Layout.preferredHeight: Style.space(20)
                      clip: true

                      Row {
                        anchors.left: parent.left
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Style.space(5)

                        PlainText {
                          text: cCard.modelData.name
                          color: cCard.modelData.running ? popup.fg : popup.muted
                          font.family: Style.font.family
                          font.pixelSize: Style.font.bodySmall
                          font.bold: true
                          anchors.verticalCenter: parent.verticalCenter
                        }

                        // Engine badge (podman / docker)
                        Rectangle {
                          radius: Style.space(3)
                          color: cCard.modelData.engine === "podman"
                            ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.20)
                            : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.09)
                          implicitWidth: engLbl.implicitWidth + Style.space(7)
                          implicitHeight: Style.space(15)
                          anchors.verticalCenter: parent.verticalCenter
                          PlainText {
                            id: engLbl
                            anchors.centerIn: parent
                            text: cCard.modelData.engine === "podman" ? "POD" : "DKR"
                            color: cCard.modelData.engine === "podman" ? popup.accent : popup.muted
                            font.family: Style.font.family
                            font.pixelSize: Math.max(8, Style.font.caption - 1)
                            font.bold: true
                          }
                        }

                        // Stack pill
                        Rectangle {
                          visible: Boolean(cCard.modelData.stack)
                          radius: Style.space(3)
                          color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                          implicitWidth: stLbl.implicitWidth + Style.space(7)
                          implicitHeight: Style.space(15)
                          anchors.verticalCenter: parent.verticalCenter
                          PlainText {
                            id: stLbl
                            anchors.centerIn: parent
                            text: cCard.modelData.stack
                            color: popup.muted
                            font.family: Style.font.family
                            font.pixelSize: Math.max(8, Style.font.caption - 1)
                          }
                        }

                        // Clickable published port pill (when running)
                        Rectangle {
                          visible: cCard.modelData.running && cCard.firstPort !== null
                          radius: Style.space(3)
                          color: portPillHover.hovered
                            ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.28)
                            : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.13)
                          border.width: Style.spacing.hairline
                          border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.35)
                          implicitWidth: portLbl.implicitWidth + Style.space(8)
                          implicitHeight: Style.space(15)
                          anchors.verticalCenter: parent.verticalCenter

                          HoverHandler { id: portPillHover }
                          MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: if (cCard.firstPort) popup.openPortRequested(cCard.firstPort)
                          }
                          PlainText {
                            id: portLbl
                            anchors.centerIn: parent
                            text: cCard.firstPort ? (":" + cCard.firstPort.hostPort) : ""
                            color: popup.accent
                            font.family: Style.font.family
                            font.pixelSize: Math.max(8, Style.font.caption - 1)
                            font.bold: true
                          }
                        }

                        // Unhealthy / Restarting badge
                        Rectangle {
                          visible: cCard.modelData.health === "unhealthy" || cCard.modelData.state === "restarting"
                          radius: Style.space(3)
                          color: Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.18)
                          border.width: Style.spacing.hairline
                          border.color: Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.45)
                          implicitWidth: issLbl.implicitWidth + Style.space(7)
                          implicitHeight: Style.space(15)
                          anchors.verticalCenter: parent.verticalCenter
                          PlainText {
                            id: issLbl
                            anchors.centerIn: parent
                            text: cCard.modelData.health === "unhealthy" ? strings.t("containers.unhealthy") : strings.t("containers.restarting")
                            color: popup.critCol
                            font.family: Style.font.family
                            font.pixelSize: Math.max(8, Style.font.caption - 1)
                            font.bold: true
                          }
                        }
                      }
                    }

                    // Hover & primary actions
                    Row {
                      spacing: Style.space(2)
                      Layout.alignment: Qt.AlignVCenter

                      Button {
                        visible: cCard.isHot
                        iconText: "󰌱"
                        iconSize: Style.font.caption
                        tooltipText: Model.neutralizeMarkup(strings.t("action.logs"), 40)
                        horizontalPadding: Style.space(4)
                        verticalPadding: Style.space(2)
                        foreground: (popup.logsContainer && popup.logsContainer.key === cCard.modelData.key) ? popup.accent : popup.muted
                        onClicked: popup.openLogsRequested(cCard.modelData)
                      }

                      Button {
                        visible: cCard.isHot
                        iconText: "󰆏"
                        iconSize: Style.font.caption
                        tooltipText: Model.neutralizeMarkup(strings.t("action.copyId"), 40)
                        horizontalPadding: Style.space(4)
                        verticalPadding: Style.space(2)
                        foreground: popup.muted
                        onClicked: popup.copyRequested(cCard.modelData.id)
                      }

                      Button {
                        visible: cCard.isHot && cCard.modelData.running && !popup.readOnlyMode
                        text: popup.armedActionKey === cCard.restKey ? strings.t("action.confirm") : ""
                        iconText: "󰜉"
                        fontSize: Math.max(9, Style.font.caption - 1)
                        iconSize: Style.font.caption
                        tooltipText: Model.neutralizeMarkup(strings.t("action.restart"), 40)
                        horizontalPadding: Style.space(4)
                        verticalPadding: Style.space(2)
                        foreground: popup.armedActionKey === cCard.restKey ? popup.warnCol : popup.muted
                        onClicked: popup._armAction(cCard.restKey, function() { popup.containerActionRequested(cCard.modelData, "restart") })
                      }

                      Button {
                        visible: cCard.isHot && cCard.modelData.running && !popup.readOnlyMode
                        text: popup.armedActionKey === cCard.stopKey ? strings.t("action.confirm") : ""
                        iconText: "󰓛"
                        fontSize: Math.max(9, Style.font.caption - 1)
                        iconSize: Style.font.caption
                        tooltipText: Model.neutralizeMarkup(strings.t("action.stop"), 40)
                        horizontalPadding: Style.space(4)
                        verticalPadding: Style.space(2)
                        foreground: popup.armedActionKey === cCard.stopKey ? popup.critCol : popup.muted
                        onClicked: popup._armAction(cCard.stopKey, function() { popup.containerActionRequested(cCard.modelData, "stop") })
                      }

                      Button {
                        visible: !cCard.modelData.running && !popup.readOnlyMode
                        text: strings.t("action.start")
                        iconText: "󰐊"
                        fontSize: Style.font.caption
                        iconSize: Style.font.caption
                        bordered: true
                        horizontalPadding: Style.space(8)
                        verticalPadding: Style.space(2)
                        foreground: popup.okCol
                        accent: popup.okCol
                        onClicked: popup.containerActionRequested(cCard.modelData, "start")
                      }

                      Button {
                        visible: cCard.modelData.running
                        text: strings.t("action.shell")
                        iconText: "󰆍"
                        fontSize: Style.font.caption
                        iconSize: Style.font.caption
                        bordered: true
                        tooltipText: Model.neutralizeMarkup(strings.t("action.shell"), 40)
                        horizontalPadding: Style.space(8)
                        verticalPadding: Style.space(2)
                        foreground: popup.fg
                        accent: popup.accent
                        onClicked: popup.openShellRequested(cCard.modelData)
                      }
                    }
                  }

                  // Row 2 (running): host/image + vertically aligned CPU & RAM progress bars
                  RowLayout {
                    visible: cCard.modelData.running
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(15)
                    Layout.rightMargin: Style.space(2)
                    spacing: Style.space(8)

                    PlainText {
                      Layout.fillWidth: true
                      Layout.minimumWidth: Style.space(64)
                      elide: Text.ElideRight
                      text: (popup.multiHost ? (cCard.modelData.hostLabel + " · ") : "") + cCard.modelData.image
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                    }

                    // CPU bar + %
                    RowLayout {
                      spacing: Style.space(5)
                      Layout.alignment: Qt.AlignVCenter

                      PlainText {
                        text: "CPU"
                        color: popup.muted
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: true
                      }

                      Rectangle {
                        Layout.preferredWidth: Style.space(46)
                        Layout.preferredHeight: Style.space(6)
                        radius: Style.space(3)
                        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.11)
                        Rectangle {
                          width: cCard.cpuVal > 0 ? Math.max(3, parent.width * (cCard.cpuVal / 100.0)) : 0
                          height: parent.height
                          radius: parent.radius
                          color: popup._usageColor(cCard.cpuVal)
                        }
                      }

                      PlainText {
                        Layout.preferredWidth: Style.space(38)
                        horizontalAlignment: Text.AlignRight
                        text: cCard.cpuVal.toFixed(1) + "%"
                        color: cCard.cpuVal >= 70 ? popup._usageColor(cCard.cpuVal) : popup.fg
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    Rectangle {
                      Layout.preferredWidth: Style.spacing.hairline
                      Layout.preferredHeight: Style.space(10)
                      color: popup.cardBorder
                    }

                    // RAM bar + % + compact used/limit
                    RowLayout {
                      spacing: Style.space(5)
                      Layout.alignment: Qt.AlignVCenter

                      PlainText {
                        text: "RAM"
                        color: popup.muted
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: true
                      }

                      Rectangle {
                        Layout.preferredWidth: Style.space(52)
                        Layout.preferredHeight: Style.space(6)
                        radius: Style.space(3)
                        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.11)
                        Rectangle {
                          width: cCard.memVal > 0 ? Math.max(3, parent.width * (cCard.memVal / 100.0)) : 0
                          height: parent.height
                          radius: parent.radius
                          color: popup._usageColor(cCard.memVal)
                        }
                      }

                      PlainText {
                        Layout.preferredWidth: Style.space(30)
                        horizontalAlignment: Text.AlignRight
                        text: Math.round(cCard.memVal) + "%"
                        color: cCard.memVal >= 70 ? popup._usageColor(cCard.memVal) : popup.fg
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: true
                      }

                      PlainText {
                        Layout.preferredWidth: Style.space(56)
                        horizontalAlignment: Text.AlignRight
                        elide: Text.ElideRight
                        text: Model.formatMemRatioCompact(cCard.modelData.memUsed, cCard.modelData.memLimit)
                        color: popup.muted
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                      }
                    }
                  }

                  // Row 2 (stopped): quiet host, status & image summary
                  PlainText {
                    visible: !cCard.modelData.running
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(15)
                    elide: Text.ElideRight
                    text: (popup.multiHost ? (cCard.modelData.hostLabel + " · ") : "") + cCard.modelData.status + " · " + cCard.modelData.image
                    color: cCard.modelData.hasIssue ? popup.critCol : popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Math.max(9, Style.font.caption - 1)
                  }
                }
              }
            }
          }
        }
      }

      // Footer
      RowLayout {
        width: parent.width
        PlainText {
          text: strings.t("containers.footerHint")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          Layout.fillWidth: true
        }
        PlainText {
          text: strings.t("containers.footerCount").arg(popup.visibleSummary.runningCount).arg(popup.visibleSummary.totalCount)
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
        }
      }
    }

    // ===================== TAB 2: STACKS =====================
    Column {
      visible: popup.activeTab === "stacks"
      width: parent.width
      spacing: Style.space(6)

      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(360), Math.max(Style.space(120), stacksCol.implicitHeight + Style.space(14)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.visibleStacks.length === 0
          anchors.centerIn: parent
          width: parent.width - Style.space(32)
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: strings.t("stacks.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          anchors.fill: parent
          anchors.margins: Style.space(6)
          contentWidth: width
          contentHeight: stacksCol.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: stacksCol
            width: parent.width
            spacing: Style.space(6)

            Repeater {
              model: popup.visibleStacks
              delegate: Rectangle {
                id: sCard
                required property var modelData
                readonly property string stStartKey: modelData.key + ":start"
                readonly property string stReKey: modelData.key + ":restart"
                readonly property string stStopKey: modelData.key + ":stop"
                readonly property real cpuVal: Math.max(0, Math.min(100, Number(modelData.cpuPct) || 0))
                readonly property real memVal: Math.max(0, Math.min(100, Number(modelData.memPct) || 0))

                width: stacksCol.width
                implicitHeight: stCol.implicitHeight + Style.space(16)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.03)
                border.width: Style.spacing.hairline
                border.color: modelData.issueCount > 0
                  ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.45)
                  : popup.cardBorder

                Column {
                  id: stCol
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.margins: Style.space(8)
                  spacing: Style.space(6)

                  RowLayout {
                    width: parent.width
                    spacing: Style.space(6)

                    Rectangle {
                      Layout.preferredWidth: 8
                      Layout.preferredHeight: 8
                      radius: 4
                      color: sCard.modelData.issueCount > 0
                        ? popup.warnCol
                        : (sCard.modelData.runningCount > 0 ? popup.okCol : popup.muted)
                    }

                    PlainText {
                      text: sCard.modelData.name
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                      font.bold: true
                    }

                    PlainText {
                      text: sCard.modelData.hostLabel + " · " + strings.t("stacks.servicesCount").arg(sCard.modelData.runningCount).arg(sCard.modelData.totalCount)
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                      Layout.fillWidth: true
                      elide: Text.ElideRight
                    }

                    Button {
                      visible: !popup.readOnlyMode && sCard.modelData.runningCount < sCard.modelData.totalCount
                      text: popup.armedActionKey === sCard.stStartKey ? strings.t("action.confirm") : strings.t("action.start")
                      iconText: "󰐊"
                      fontSize: Math.max(9, Style.font.caption - 1)
                      iconSize: Style.font.caption
                      horizontalPadding: Style.space(6)
                      verticalPadding: Style.space(2)
                      foreground: popup.okCol
                      onClicked: popup._armAction(sCard.stStartKey, function() { popup.stackActionRequested(sCard.modelData, "start") })
                    }

                    Button {
                      visible: !popup.readOnlyMode && sCard.modelData.runningCount > 0
                      text: popup.armedActionKey === sCard.stReKey ? strings.t("action.confirm") : ""
                      iconText: "󰜉"
                      fontSize: Math.max(9, Style.font.caption - 1)
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(strings.t("stacks.restartStack"), 48)
                      horizontalPadding: Style.space(5)
                      verticalPadding: Style.space(2)
                      foreground: popup.armedActionKey === sCard.stReKey ? popup.warnCol : popup.muted
                      onClicked: popup._armAction(sCard.stReKey, function() { popup.stackActionRequested(sCard.modelData, "restart") })
                    }

                    Button {
                      visible: !popup.readOnlyMode && sCard.modelData.runningCount > 0
                      text: popup.armedActionKey === sCard.stStopKey ? strings.t("action.confirm") : ""
                      iconText: "󰓛"
                      fontSize: Math.max(9, Style.font.caption - 1)
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(strings.t("stacks.stopStack"), 48)
                      horizontalPadding: Style.space(5)
                      verticalPadding: Style.space(2)
                      foreground: popup.armedActionKey === sCard.stStopKey ? popup.critCol : popup.muted
                      onClicked: popup._armAction(sCard.stStopKey, function() { popup.stackActionRequested(sCard.modelData, "stop") })
                    }
                  }

                  // Rolled-up stack CPU & RAM bars
                  RowLayout {
                    width: parent.width
                    spacing: Style.space(12)

                    ColumnLayout {
                      Layout.fillWidth: true
                      Layout.preferredWidth: 1
                      spacing: Style.space(3)
                      RowLayout {
                        Layout.fillWidth: true
                        PlainText { text: "CPU"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                        Item { Layout.fillWidth: true }
                        PlainText { text: sCard.cpuVal.toFixed(1) + "%"; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                      }
                      Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: Style.space(5)
                        radius: Style.space(3)
                        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
                        Rectangle {
                          width: sCard.cpuVal > 0 ? Math.max(3, parent.width * (sCard.cpuVal / 100.0)) : 0
                          height: parent.height
                          radius: parent.radius
                          color: popup._usageColor(sCard.cpuVal)
                        }
                      }
                    }

                    ColumnLayout {
                      Layout.fillWidth: true
                      Layout.preferredWidth: 1.4
                      spacing: Style.space(3)
                      RowLayout {
                        Layout.fillWidth: true
                        PlainText { text: "RAM"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                        Item { Layout.fillWidth: true }
                        PlainText { text: Model.formatMemRatioCompact(sCard.modelData.memUsed, sCard.modelData.memLimit) + " (" + Math.round(sCard.memVal) + "%)"; color: sCard.memVal >= 70 ? popup._usageColor(sCard.memVal) : popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                      }
                      Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: Style.space(5)
                        radius: Style.space(3)
                        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
                        Rectangle {
                          width: sCard.memVal > 0 ? Math.max(3, parent.width * (sCard.memVal / 100.0)) : 0
                          height: parent.height
                          radius: parent.radius
                          color: popup._usageColor(sCard.memVal)
                        }
                      }
                    }
                  }

                  // Service chips
                  Flow {
                    width: parent.width
                    spacing: Style.space(4)
                    Repeater {
                      model: Model.toArray(sCard.modelData.services).slice(0, 8)
                      delegate: Rectangle {
                        required property string modelData
                        radius: Style.space(3)
                        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                        implicitWidth: svcLbl.implicitWidth + Style.space(8)
                        implicitHeight: Style.space(16)
                        PlainText {
                          id: svcLbl
                          anchors.centerIn: parent
                          text: modelData
                          color: popup.muted
                          font.family: Style.font.family
                          font.pixelSize: Math.max(8, Style.font.caption - 1)
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }

    // ===================== TAB 3: STORAGE =====================
    Column {
      visible: popup.activeTab === "storage"
      width: parent.width
      spacing: Style.space(7)

      // Disk footprint summary card
      Rectangle {
        width: parent.width
        implicitHeight: dfCol.implicitHeight + Style.space(16)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder

        Column {
          id: dfCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          spacing: Style.space(7)

          RowLayout {
            width: parent.width
            spacing: Style.space(8)

            PlainText {
              text: Model.formatBytes(popup.storageInfo.totalBytes)
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.subtitle
              font.bold: true
            }

            PlainText {
              text: strings.t("storage.reclaimable").arg(Model.formatBytes(popup.storageInfo.totalReclaimable))
              color: (Number(popup.storageInfo.totalReclaimable) || 0) > 0 ? popup.warnCol : popup.muted
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              Layout.fillWidth: true
            }

            Button {
              visible: !popup.readOnlyMode && popup.pruneTargetHostId.length > 0
              text: popup.armedActionKey === "prune:" + popup.pruneTargetHostId ? strings.t("action.pruneConfirm") : strings.t("action.prune")
              iconText: "󰃢"
              fontSize: Style.font.caption
              iconSize: Style.font.caption
              bordered: true
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(3)
              foreground: popup.armedActionKey === "prune:" + popup.pruneTargetHostId ? popup.warnCol : popup.fg
              accent: popup.warnCol
              onClicked: popup._armAction("prune:" + popup.pruneTargetHostId, function() { popup.pruneRequested(popup.pruneTargetHostId) })
            }
          }

          // 4-category bar grid
          RowLayout {
            width: parent.width
            spacing: Style.space(10)

            Repeater {
              model: [
                { lbl: strings.t("storage.images"),     val: Number(popup.storageInfo.imagesBytes) || 0 },
                { lbl: strings.t("storage.containers"), val: Number(popup.storageInfo.containersBytes) || 0 },
                { lbl: strings.t("storage.volumes"),    val: Number(popup.storageInfo.volumesBytes) || 0 },
                { lbl: strings.t("storage.cache"),      val: Number(popup.storageInfo.cacheBytes) || 0 }
              ]
              delegate: ColumnLayout {
                required property var modelData
                readonly property real frac: (Number(popup.storageInfo.totalBytes) || 0) > 0
                  ? Math.min(1, modelData.val / Number(popup.storageInfo.totalBytes))
                  : 0
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                spacing: Style.space(3)
                RowLayout {
                  Layout.fillWidth: true
                  PlainText { text: modelData.lbl; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                  Item { Layout.fillWidth: true }
                  PlainText { text: Model.formatBytesCompact(modelData.val); color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                }
                Rectangle {
                  Layout.fillWidth: true
                  implicitHeight: Style.space(5)
                  radius: Style.space(3)
                  color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
                  Rectangle {
                    width: parent.width * frac
                    height: parent.height
                    radius: parent.radius
                    color: popup.accent
                  }
                }
              }
            }
          }

          PlainText {
            width: parent.width
            wrapMode: Text.WordWrap
            text: strings.t("storage.pruneNote")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(9, Style.font.caption - 1)
          }
        }
      }

      // Image Inventory Card
      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(220), Math.max(Style.space(96), imgCol.implicitHeight + Style.space(14)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.visibleImages.length === 0
          anchors.centerIn: parent
          text: strings.t("storage.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          anchors.fill: parent
          anchors.margins: Style.space(6)
          contentWidth: width
          contentHeight: imgCol.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: imgCol
            width: parent.width
            spacing: Style.space(4)

            Repeater {
              model: popup.visibleImages.slice(0, 30)
              delegate: Rectangle {
                id: imRow
                required property var modelData
                width: imgCol.width
                height: Style.space(30)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.025)
                border.width: Style.spacing.hairline
                border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.07)

                RowLayout {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(9)
                  anchors.rightMargin: Style.space(9)
                  spacing: Style.space(6)

                  PlainText {
                    text: imRow.modelData.ref
                    color: imRow.modelData.dangling ? popup.muted : popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: !imRow.modelData.dangling
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Rectangle {
                    radius: Style.space(3)
                    color: imRow.modelData.dangling
                      ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.16)
                      : (imRow.modelData.inUse
                          ? Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.14)
                          : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06))
                    implicitWidth: imStateTxt.implicitWidth + Style.space(8)
                    implicitHeight: Style.space(15)
                    PlainText {
                      id: imStateTxt
                      anchors.centerIn: parent
                      text: imRow.modelData.dangling ? strings.t("storage.dangling") : (imRow.modelData.inUse ? strings.t("storage.inUse") : imRow.modelData.hostLabel)
                      color: imRow.modelData.dangling ? popup.warnCol : (imRow.modelData.inUse ? popup.okCol : popup.muted)
                      font.family: Style.font.family
                      font.pixelSize: Math.max(8, Style.font.caption - 1)
                      font.bold: imRow.modelData.dangling
                    }
                  }

                  PlainText {
                    text: Model.formatBytes(imRow.modelData.sizeBytes)
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }
              }
            }
          }
        }
      }
    }

    // ===================== TAB 4: HOSTS =====================
    Column {
      visible: popup.activeTab === "hosts"
      width: parent.width
      spacing: Style.space(7)

      // Local Runtimes card
      Rectangle {
        width: parent.width
        implicitHeight: locCol.implicitHeight + Style.space(16)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder

        Column {
          id: locCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          spacing: Style.space(5)

          PlainText {
            text: strings.t("hosts.localTitle")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(9, Style.font.caption - 1)
            font.bold: true
          }

          Repeater {
            model: popup.localHosts
            delegate: RowLayout {
              required property var modelData
              width: locCol.width
              spacing: Style.space(7)

              Rectangle {
                Layout.preferredWidth: 7
                Layout.preferredHeight: 7
                radius: 4
                color: modelData.online ? popup.okCol : (modelData.permissionDenied ? popup.warnCol : popup.muted)
              }
              PlainText {
                text: modelData.label
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }
              PlainText {
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: modelData.online
                  ? (strings.t("hosts.online") + " · " + modelData.runningCount + "/" + modelData.totalCount)
                  : (modelData.error || strings.t("hosts.offline"))
                color: modelData.online ? popup.muted : popup.warnCol
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }
            }
          }

          PlainText {
            visible: {
              var ls = popup.localHosts
              for (var i = 0; i < ls.length; i++) if (ls[i] && ls[i].permissionDenied) return true
              return false
            }
            width: parent.width
            wrapMode: Text.WordWrap
            text: strings.t("hosts.permissionHint")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(9, Style.font.caption - 1)
          }
        }
      }

      // Remote SSH Hosts card
      Rectangle {
        width: parent.width
        implicitHeight: remCol.implicitHeight + Style.space(16)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder

        Column {
          id: remCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          spacing: Style.space(6)

          RowLayout {
            width: parent.width
            PlainText {
              text: strings.t("hosts.remoteTitle")
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
              Layout.fillWidth: true
            }
            Button {
              text: strings.t("action.addHost")
              iconText: "󰐕"
              fontSize: Math.max(9, Style.font.caption - 1)
              iconSize: Style.font.caption
              bordered: true
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(2)
              foreground: popup.fg
              accent: popup.accent
              onClicked: {
                popup.showAddHost = !popup.showAddHost
                if (popup.showAddHost) Qt.callLater(function() { hostTargetInput.forceActiveFocus() })
              }
            }
          }

          PlainText {
            visible: popup.remoteHosts.length === 0 && !popup.showAddHost
            width: parent.width
            wrapMode: Text.WordWrap
            text: strings.t("hosts.remoteEmpty")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          Repeater {
            model: popup.remoteHosts
            delegate: RowLayout {
              id: rhRow
              required property var modelData
              readonly property string rmKey: "rm:" + modelData.id
              width: remCol.width
              spacing: Style.space(6)

              Rectangle {
                Layout.preferredWidth: 7
                Layout.preferredHeight: 7
                radius: 4
                color: rhRow.modelData.online ? popup.okCol : popup.critCol
              }
              PlainText {
                text: rhRow.modelData.label
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }
              PlainText {
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: rhRow.modelData.target + " · " + rhRow.modelData.engine + (rhRow.modelData.online ? (" · " + rhRow.modelData.runningCount + "/" + rhRow.modelData.totalCount) : (" · " + (rhRow.modelData.error || strings.t("hosts.offline"))))
                color: rhRow.modelData.online ? popup.muted : popup.critCol
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }
              Button {
                text: popup.armedActionKey === rhRow.rmKey ? strings.t("action.confirm") : ""
                iconText: "󰆴"
                fontSize: Math.max(9, Style.font.caption - 1)
                iconSize: Style.font.caption
                tooltipText: Model.neutralizeMarkup(strings.t("action.remove"), 32)
                horizontalPadding: Style.space(4)
                verticalPadding: Style.space(2)
                foreground: popup.armedActionKey === rhRow.rmKey ? popup.critCol : popup.muted
                onClicked: popup._armAction(rhRow.rmKey, function() { popup.removeHostRequested(rhRow.modelData.id, rhRow.modelData.label) })
              }
            }
          }

          // Add SSH Host inline form
          Rectangle {
            visible: popup.showAddHost
            width: parent.width
            implicitHeight: visible ? addFormCol.implicitHeight + Style.space(16) : 0
            radius: Math.max(2, popup._cardRadius() - 2)
            color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.03)
            border.width: Style.spacing.hairline
            border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)

            Column {
              id: addFormCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              PlainText {
                text: strings.t("hosts.addTitle")
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              // Quick ~/.ssh/config chips
              Flow {
                visible: Model.toArray(popup.sshAliases).length > 0
                width: parent.width
                spacing: Style.space(4)

                PlainText {
                  text: strings.t("hosts.sshPicks")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                }

                Repeater {
                  model: Model.toArray(popup.sshAliases).slice(0, 8)
                  delegate: Rectangle {
                    required property string modelData
                    radius: Style.space(3)
                    color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.14)
                    border.width: Style.spacing.hairline
                    border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.38)
                    implicitWidth: alLbl.implicitWidth + Style.space(10)
                    implicitHeight: Style.space(18)
                    PlainText {
                      id: alLbl
                      anchors.centerIn: parent
                      text: modelData
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                    }
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: {
                        hostTargetInput.text = modelData
                        if (!hostLabelInput.text.trim()) hostLabelInput.text = modelData
                      }
                    }
                  }
                }
              }

              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1.5
                  implicitHeight: Style.space(26)
                  radius: Style.space(4)
                  color: popup.inputBg
                  border.width: Style.spacing.hairline
                  border.color: hostTargetInput.activeFocus ? popup.accent : popup.cardBorder

                  TextInput {
                    id: hostTargetInput
                    anchors.fill: parent
                    anchors.leftMargin: Style.space(7)
                    anchors.rightMargin: Style.space(7)
                    verticalAlignment: TextInput.AlignVCenter
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    clip: true
                    PlainText {
                      visible: hostTargetInput.text.length === 0
                      anchors.verticalCenter: parent.verticalCenter
                      text: strings.t("hosts.targetPlaceholder")
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                    }
                  }
                }

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  implicitHeight: Style.space(26)
                  radius: Style.space(4)
                  color: popup.inputBg
                  border.width: Style.spacing.hairline
                  border.color: hostLabelInput.activeFocus ? popup.accent : popup.cardBorder

                  TextInput {
                    id: hostLabelInput
                    anchors.fill: parent
                    anchors.leftMargin: Style.space(7)
                    anchors.rightMargin: Style.space(7)
                    verticalAlignment: TextInput.AlignVCenter
                    color: popup.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    clip: true
                    PlainText {
                      visible: hostLabelInput.text.length === 0
                      anchors.verticalCenter: parent.verticalCenter
                      text: strings.t("hosts.labelPlaceholder")
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                    }
                  }
                }
              }

              PlainText {
                visible: popup.lastError.length > 0
                width: parent.width
                wrapMode: Text.WordWrap
                text: popup.lastError
                color: popup.critCol
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }

              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                Row {
                  spacing: Style.space(3)
                  Repeater {
                    model: [
                      { id: "auto",   label: strings.t("hosts.engineAuto") },
                      { id: "docker", label: "Docker" },
                      { id: "podman", label: "Podman" }
                    ]
                    delegate: Rectangle {
                      id: engOpt
                      required property var modelData
                      readonly property bool isSel: popup.editEngine === modelData.id
                      radius: Style.space(3)
                      color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24) : popup.cardBg
                      border.width: Style.spacing.hairline
                      border.color: isSel ? popup.accent : popup.cardBorder
                      implicitWidth: engOptLbl.implicitWidth + Style.space(10)
                      implicitHeight: Style.space(22)
                      PlainText {
                        id: engOptLbl
                        anchors.centerIn: parent
                        text: engOpt.modelData.label
                        color: engOpt.isSel ? popup.fg : popup.muted
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: engOpt.isSel
                      }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: popup.editEngine = engOpt.modelData.id
                      }
                    }
                  }
                }

                Item { Layout.fillWidth: true }

                Button {
                  text: strings.t("action.cancel")
                  fontSize: Style.font.caption
                  horizontalPadding: Style.space(8)
                  verticalPadding: Style.space(3)
                  foreground: popup.muted
                  onClicked: {
                    popup.showAddHost = false
                    popup._clearHostForm()
                  }
                }

                Button {
                  text: popup.savingHost ? strings.t("action.saving") : strings.t("action.save")
                  fontSize: Style.font.caption
                  bordered: true
                  horizontalPadding: Style.space(10)
                  verticalPadding: Style.space(3)
                  foreground: popup.fg
                  accent: popup.accent
                  onClicked: popup.saveHostRequested(popup.editHostId, hostLabelInput.text, hostTargetInput.text, popup.editEngine)
                }
              }
            }
          }
        }
      }
    }
  }
}
