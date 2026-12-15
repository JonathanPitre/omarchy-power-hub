import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root

  moduleName: "omarchy-power-hub"
  ipcTarget: moduleName
  manageIpc: false

  readonly property color fg: bar ? bar.foreground : Commons.Color.foreground
  readonly property color dim: Qt.darker(fg, 1.5)
  readonly property color faint: Qt.rgba(fg.r, fg.g, fg.b, 0.12)
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // Live battery state comes from UPower (event-driven) so the bar icon is
  // always current. The polled JSON service runs every 5 s with the panel open
  // and every 60 s otherwise, too slow for the icon.
  readonly property var dev: UPower.displayDevice
  readonly property bool batPresent: !!(dev && dev.isPresent)
  readonly property int batPct: batPresent ? Math.round(dev.percentage * 100) : 0
  readonly property string batStatus: !batPresent ? "Unknown"
    : dev.state === UPowerDeviceState.Charging ? "Charging"
    : dev.state === UPowerDeviceState.Discharging ? "Discharging"
    : dev.state === UPowerDeviceState.FullyCharged ? "Full"
    : dev.state === UPowerDeviceState.PendingCharge ? "Not charging"
    : "Unknown"
  readonly property bool charging: batStatus === "Charging"

  // Merge live UPower values with the polled extras (cycles, health).
  // Watts and minutes prefer the 5 s sysfs poll: UPower reports no rate for
  // ~90 s after unplug and then refreshes only every ~30 s.
  readonly property var b: ({
    present: root.batPresent,
    percent: root.batPct,
    status: root.batStatus,
    watts: root.batPresent ? (Number(service.battery.watts) || Math.abs(Number(dev.changeRate) || 0)) : 0,
    minutes: root.batPresent
      ? ((service.battery.status === root.batStatus && Number(service.battery.minutes))
         || Math.round((root.charging ? (Number(dev.timeToFull) || 0) : (Number(dev.timeToEmpty) || 0)) / 60))
      : 0,
    fraction: root.batPresent ? Math.max(0, Math.min(1, dev.percentage)) : 0,
    acOnline: Number(service.battery.acOnline) === 1 ? 1 : 0,
    drainTo: Number(service.battery.drainTo) || 0,
    health: Number(service.battery.health) || 0,
    whFull: Number(service.battery.whFull) || 0,
    whDesign: Number(service.battery.whDesign) || 0,
    cycles: Number(service.battery.cycles) || 0,
    limit: Model.chargeLimitPct(planSection.state.charge, !!planSection.state.boost),
    estimating: root.estimating
  })
  // The EC smooths battery current over ~8 s, so for ~25 s after a plug or unplug
  // the power reads low and the time estimate hours long. Hold the estimate back.
  property bool estimating: false
  Timer { id: settleTimer; interval: 30000; onTriggered: root.estimating = false }
  readonly property var tweaks: service.tweaks
  readonly property var sleepData: service.sleep
  readonly property var tabs: Model.tabsFor(service.fans)
  readonly property string tab: tabs.some(function(t) { return t.key === setting("tab", "") }) ? setting("tab", "") : tabs[0].key
  function showTab(key) {
    if (key !== tab) saveSetting("tab", key)
    flick.contentY = 0
  }

  // Open or closed per Section key; a key never toggled keeps its Section's default.
  readonly property var sectionsOpen: setting("sections", ({}))
  function sectionOpen(key, fallback) { return typeof sectionsOpen[key] === "boolean" ? sectionsOpen[key] : fallback }
  function toggleSection(key, fallback) {
    var next = Object.assign({}, sectionsOpen)
    next[key] = !sectionOpen(key, fallback)
    saveSetting("sections", next)
  }
  function openSection(key, fallback) { if (!sectionOpen(key, fallback)) toggleSection(key, fallback) }
  property bool editingScript: false
  readonly property var resumeData: service.resume || null
  readonly property var resumeRows: resumeData ? Model.resumeRows(resumeData) : []
  readonly property color healthColor: Model.healthTier(b.health) === "replace" ? root.urgent
    : Model.healthTier(b.health) === "worn" ? planSection.yellow : root.fg

  readonly property bool vertical: bar ? bar.vertical : false
  // "On battery" follows UPower's live state, not the polled ACAD flag: a
  // bus-powered USB-C monitor keeps ACAD online after unplug. Draining to the
  // charge limit counts as plugged in.
  readonly property bool onBattery: batStatus === "Discharging" && !Model.drainTarget(b)
  readonly property bool showBarPercent: !vertical && Model.showBarPercent(onBattery, {
    showOnBattery: setting("showPercentageOnBattery", true) === true,
    showOnAc: setting("alwaysShowPercentage", false) === true
  })

  implicitWidth: barButton.implicitWidth
  implicitHeight: barButton.implicitHeight

  function saveSetting(key, value) {
    var patch = {}
    patch[key] = value
    root.settings = Object.assign({}, root.settings, patch)
    if (bar && bar.shell && bar.shell.updateEntryInline) bar.shell.updateEntryInline(moduleName, root.settings)
  }

  // Right-click hides or shows the percentage for the current power state only.
  function togglePercentage() { saveSetting(Model.barPercentKey(root.onBattery), !root.showBarPercent) }

  // Repoll as soon as UPower sees the adapter change, so time and watts follow within a second.
  property string lastStatus: "Unknown"
  onBatStatusChanged: {
    // Not on the first known status at shell start: the reading has long settled.
    if (root.lastStatus !== "Unknown") {
      root.estimating = true
      settleTimer.restart()
    }
    root.lastStatus = root.batStatus
    service.refresh()
  }

  function focusEnergy(which) {
    showTab("battery")
    var item = planSection.focusEnergy(which)
    // The tab's Column lays out on the next frame, so scroll after it.
    if (item) Qt.callLater(scrollTo, item)
  }
  function scrollTo(item) {
    var point = item.mapToItem(contentColumn, 0, 0)
    if (point.y < flick.contentY) flick.contentY = point.y
    else if (point.y + item.height > flick.contentY + flick.height)
      flick.contentY = point.y + item.height - flick.height
  }

  onOpenedChanged: {
    service.live = opened
    if (opened && root.tweaks.keyboard === "auto") service.act("keyboard-tick")
    if (opened) {
      usageFile.reload()
      service.refresh()
      planSection.reload()
      flick.contentY = 0
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    }
  }

  // Omarchy's battery service saves its hourly tallies here on each hour, plug or screen change.
  property var usage: Model.usageChart({}, 0)
  function loadUsage() { usage = Model.usageChart(Model.parseUsage(usageFile.text()), Math.floor(Date.now() / 1000)) }
  FileView {
    id: usageFile
    path: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/omarchy/battery/usage.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.loadUsage()
    onLoadFailed: root.usage = Model.usageChart({}, 0)
  }

  Connections {
    target: service
    function onUpdated() {
      if (root.opened) planSection.loadStatus()
    }
  }

  PowerService {
    id: service
    binDir: String(Qt.resolvedUrl("bin")).replace(/^file:\/\//, "")
    pollInterval: Math.max(2000, Math.min(60000, (Number(root.setting("pollIntervalSec", 5)) || 5) * 1000))
  }

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { service.refresh(); return "ok" }
  }

  // The live power mode: the saved profile for the source in use.
  readonly property string activeProfile: {
    var side = planSection.state.side === "battery" ? "battery" : "ac"
    var cfg = (planSection.state.config || {})[side] || ({})
    return String(cfg.profile || "balanced")
  }
  readonly property string barTooltip: root.b.present
    ? ("Battery " + root.b.percent + "%"
       + (root.b.status === "Discharging" ? "  ·  " + Model.fmtWatts(root.b.watts) : "")
       + (Model.drainTarget(root.b) ? "  ·  Draining to " + root.b.drainTo + "%"
          : root.b.status === "Discharging"
          ? "  ·  " + (root.estimating ? "calculating…" : Model.fmtDuration(root.b.minutes) + " remaining") : "")
       + "  ·  " + Model.profileName(root.activeProfile))
    : "Plugged in"
  readonly property string barIcon: Model.batteryIcon(root.b.percent, root.b.status, Model.pluggedIn(root.b))
  readonly property Item barButton: root.showBarPercent ? percentButton : button

  function barPressed(btn) {
    if (btn === Qt.RightButton) root.togglePercentage()
    else root.toggle()
  }

  // Icon only: BarIconButton keeps the glyph optically centred in the standard slot.
  BarIconButton {
    id: button
    visible: !root.showBarPercent
    anchors.fill: parent
    bar: root.bar
    text: root.barIcon
    tooltipText: root.barTooltip
    onPressed: function(btn) { root.barPressed(btn) }
  }

  // With the percentage: a plain label, one space after the glyph, like the
  // bar's other battery readouts. BarIconButton would centre the whole string
  // as one oversized glyph in a fixed-width slot.
  WidgetButton {
    id: percentButton
    visible: root.showBarPercent
    anchors.fill: parent
    bar: root.bar
    text: root.barIcon + " " + root.b.percent + "%"
    tooltipText: root.barTooltip
    onPressed: function(btn) { root.barPressed(btn) }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.barButton
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(460), Style.space(500))
    contentHeight: Math.max(Style.space(160), Math.round(Math.min(
      availableCardHeight,
      Style.space(720),
      contentColumn.implicitHeight + verticalContentInset)))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.editingScript
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (dy) flick.contentY = Math.max(0, Math.min(
          Math.max(0, flick.contentHeight - flick.height),
          flick.contentY + dy * Style.space(48)))
      }
      onTextKey: function(t) {
        if (t >= "1" && t <= String(root.tabs.length)) root.showTab(root.tabs[Number(t) - 1].key)
        else if (t === "r" || t === "R") service.refresh()
        else if (t === "t" || t === "T") root.focusEnergy("travel")
        else if (t === "d" || t === "D") root.focusEnergy("quickDim")
        else if (t === "b" || t === "B") root.focusEnergy("boost")
      }
      onActivateRequested: planSection.activateEnergyFocus()

      Flickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: contentColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        // Sits in the card's right padding so it never covers content.
        ScrollBar.vertical: ScrollBar {
          id: vbar
          parent: flick.parent
          anchors.top: flick.top
          anchors.bottom: flick.bottom
          anchors.left: flick.right
          anchors.leftMargin: Math.max(0, Math.round((panel.padding - width) / 2))
          width: Style.space(4)
          padding: 0
          policy: ScrollBar.AsNeeded
          background: Item {}
          contentItem: Rectangle {
            implicitWidth: vbar.width
            radius: Style.cornerRadius > 0 ? width / 2 : 0
            color: root.fg
            opacity: vbar.pressed ? 0.6 : vbar.hovered ? 0.45 : vbar.active ? 0.3 : 0.15
            Behavior on opacity { NumberAnimation { duration: 120 } }
          }
        }

        Column {
          id: contentColumn
          width: flick.width
          spacing: Style.space(14)

          Text {
            visible: service.backendFailed
            width: parent.width
            text: "Power Hub needs an x86-64 system to run its backend."
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          // ---------- Hero ----------
          // Same geometry as qs.Ui.PanelHero, whose meta line is one dimmed plain
          // label; this one dims the state and highlights the time.
          Item {
            id: hero
            width: parent.width
            readonly property var mode: Model.modeParts(root.b)
            implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, heroPct.implicitHeight)

            Text {
              id: heroIcon
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: root.barIcon
              color: root.charging ? root.fg : (root.b.percent <= 10 ? root.urgent : root.fg)
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
              Behavior on color { ColorAnimation { duration: 200 } }
            }

            Column {
              id: heroLabels
              anchors.left: heroIcon.right
              anchors.leftMargin: Style.space(14)
              anchors.right: heroPct.left
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Row {
                spacing: Style.space(8)

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: "Battery"
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.title
                  font.bold: true
                }
                // The live power mode, readable in every tab.
                Rectangle {
                  visible: !!planSection.state.config
                  anchors.verticalCenter: parent.verticalCenter
                  width: profilePillText.implicitWidth + Style.space(16)
                  height: Style.space(20)
                  radius: height / 2
                  color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.04)
                  border.width: 1
                  border.color: root.faint
                  Text {
                    id: profilePillText
                    anchors.centerIn: parent
                    text: Model.profileOption(root.activeProfile).label
                    color: root.fg
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }
              }
              Row {
                width: parent.width
                clip: true
                Text {
                  text: hero.mode.state + (hero.mode.time ? " · " : "")
                  color: Qt.darker(root.fg, 1.4)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  font.letterSpacing: 1.2
                }
                Text {
                  visible: text !== ""
                  text: hero.mode.time.toUpperCase()
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  font.letterSpacing: 1.2
                }
              }
            }

            Text {
              id: heroPct
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              text: (root.b.percent || 0) + "%"
              color: root.fg
              font.family: root.fontFamily
              font.pixelSize: Style.font.displayLarge
              font.bold: true
            }
          }

          // ---------- Charge bar ----------
          Item {
            width: parent.width
            implicitHeight: Style.space(8)

            Rectangle {
              anchors.fill: parent
              radius: height / 2
              color: root.faint
            }
            Rectangle {
              id: chargeFill
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              height: parent.height
              radius: height / 2
              color: root.b.percent <= 10 && !root.charging ? root.urgent : root.fg
              width: Math.max(height, parent.width * Math.max(0, Math.min(1, root.b.fraction)))

              Behavior on width { NumberAnimation { duration: 320; easing.type: Easing.OutCubic } }
              Behavior on color { ColorAnimation { duration: 220 } }

              SequentialAnimation on opacity {
                running: root.charging && !Model.holding(root.b) && root.opened
                loops: Animation.Infinite
                alwaysRunToEnd: true
                NumberAnimation { from: 1.0; to: 0.5; duration: 950; easing.type: Easing.InOutSine }
                NumberAnimation { from: 0.5; to: 1.0; duration: 950; easing.type: Easing.InOutSine }
              }
            }
            // The charge limit, marked on the bar while it is on.
            Rectangle {
              visible: root.b.limit > 0
              width: 2
              height: parent.height + Style.space(4)
              radius: 1
              x: Math.round(parent.width * root.b.limit / 100) - width / 2
              anchors.verticalCenter: parent.verticalCenter
              color: root.fg
              opacity: 0.65
            }
          }

          // ---------- Live power (only while energy is flowing) ----------
          StatRow {
            visible: value !== ""
            label: root.charging ? "Charging at" : "Power draw"
            value: Model.drawValue(root.b)
          }

          // ---------- Tabs ----------
          Rectangle {
            width: parent.width
            implicitHeight: tabRow.implicitHeight
            radius: Style.cornerRadius
            color: "transparent"
            border.width: 1
            border.color: root.faint
            clip: true
            Row {
              id: tabRow
              width: parent.width
              Repeater {
                id: tabRepeater
                model: root.tabs
                Rectangle {
                  required property var modelData
                  required property int index
                  readonly property bool active: root.tab === modelData.key
                  readonly property color ink: active ? Commons.Color.accent : tabMouse.containsMouse ? root.fg : root.dim
                  width: tabRow.width / tabRepeater.count
                  implicitHeight: tabCol.implicitHeight + Style.space(12)
                  color: active ? Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.04) : "transparent"
                  Rectangle {
                    visible: index > 0
                    width: 1
                    height: parent.height
                    color: root.faint
                  }
                  Column {
                    id: tabCol
                    anchors.centerIn: parent
                    spacing: Style.space(2)
                    Text {
                      anchors.horizontalCenter: parent.horizontalCenter
                      text: modelData.icon
                      color: parent.parent.ink
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body + 2
                    }
                    Text {
                      anchors.horizontalCenter: parent.horizontalCenter
                      text: modelData.label
                      color: parent.parent.ink
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: parent.parent.active
                    }
                  }
                  MouseArea {
                    id: tabMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    Accessible.role: Accessible.PageTab
                    Accessible.name: modelData.label
                    onClicked: root.showTab(modelData.key)
                  }
                }
              }
            }
          }

          // ---------- Battery health tiles (Battery tab only) ----------
          Grid {
            visible: root.tab === "battery"
            width: parent.width
            columns: 2
            columnSpacing: Style.space(6)
            rowSpacing: Style.space(6)

            StatTile {
              label: "Capacity"
              value: root.b.whDesign > 0
                ? Number(root.b.whFull).toFixed(1) + " / " + Number(root.b.whDesign).toFixed(1) + " Wh" : "—"
              valueColor: root.healthColor
            }
            StatTile {
              label: "Charge limit"
              value: Model.chargeLimitLabel(planSection.state.charge, !!planSection.state.boost)
            }
            StatTile {
              label: "Health"
              value: root.b.health ? root.b.health + "%" : "—"
              valueColor: root.healthColor
            }
            StatTile { label: "Charge cycles"; value: root.b.cycles ? String(root.b.cycles) : "—" }
          }

          Section {
            panel: root
            key: "history"
            tab: "battery"
            title: "BATTERY HISTORY"
            shown: root.usage.measured > 0 || service.rapl.available
            trailing: Text {
              text: service.rapl.available ? Model.raplLabel(service.rapl) : ""
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
            }

            // One column per hour, oldest first: the level (dimmed where it only bridges two
            // readings) over a strip for the part of the hour on external power.
            Item {
              id: usageChart
              visible: root.usage.measured > 0
              width: parent.width
              implicitHeight: levelHeight + Style.space(3) + stripHeight
              readonly property real slot: width / 24
              readonly property int levelHeight: Style.space(36)
              readonly property int stripHeight: Style.space(3)
              readonly property int hoveredIndex: chartMouse.containsMouse
                ? Math.max(0, Math.min(23, Math.floor(chartMouse.mouseX / slot))) : -1

              Repeater {
                model: root.usage.columns

                Item {
                  id: hourColumn
                  required property var modelData
                  required property int index
                  x: Math.round(index * usageChart.slot)
                  width: Math.round((index + 1) * usageChart.slot) - x - 1
                  height: usageChart.implicitHeight

                  Rectangle {
                    visible: usageChart.hoveredIndex === hourColumn.index
                    x: -1
                    y: -Style.space(2)
                    width: parent.width + 2
                    height: parent.height + Style.space(4)
                    radius: Style.space(2)
                    color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.14)
                  }
                  Rectangle {
                    visible: hourColumn.modelData.level >= 0
                    width: parent.width
                    height: Math.max(1, Math.round(usageChart.levelHeight * hourColumn.modelData.level / 100))
                    y: usageChart.levelHeight - height
                    radius: 1
                    color: root.fg
                    opacity: hourColumn.modelData.measured ? 0.9 : 0.3
                  }
                  Rectangle {
                    y: usageChart.implicitHeight - height
                    width: parent.width
                    height: usageChart.stripHeight
                    color: root.faint
                    Rectangle {
                      width: Math.round(parent.width * hourColumn.modelData.plugged / 3600)
                      height: parent.height
                      color: Commons.Color.accent
                    }
                  }
                }
              }

              MouseArea {
                id: chartMouse
                anchors.fill: parent
                hoverEnabled: true
              }

              PanelToolTip {
                visible: usageChart.hoveredIndex >= 0
                delay: 0
                fontFamily: root.fontFamily
                x: Math.max(0, Math.min(usageChart.width - width, (usageChart.hoveredIndex + 0.5) * usageChart.slot - width / 2))
                y: -height - Style.space(6)
                text: usageChart.hoveredIndex >= 0 ? Model.usageHourLabel(root.usage.columns[usageChart.hoveredIndex]) : ""
              }
            }

            Row {
              visible: usageChart.visible
              width: parent.width
              spacing: Style.space(20)
              StatRow { width: (parent.width - parent.spacing) / 2; label: "Screen on (24h)"; value: Model.fmtHours(root.usage.screen) }
              StatRow { width: (parent.width - parent.spacing) / 2; label: "Used (24h)"; value: Math.round(root.usage.used) + "%" }
            }
          }

          PlanSection {
            id: planSection
            panel: root
            width: parent.width
            opened: root.opened
            pollMs: service.pollInterval
            fg: root.fg
            dim: root.dim
            fontFamily: root.fontFamily
            onEnergyChanged: service.refresh()
          }

          // ---------- Sleep-drain tracking ----------
          Section {
            panel: root
            key: "sleep"
            tab: "sleep"
            title: "SLEEP"
            spacing: Style.space(8)

            // Not installed yet — slim opt-in row, no TLP dependency.
            Item {
              visible: !root.sleepData.installed
              width: parent.width
              implicitHeight: Math.max(sleepOptInText.implicitHeight, sleepOptInBtn.implicitHeight)

              Text {
                id: sleepOptInText
                anchors.left: parent.left
                anchors.right: sleepOptInBtn.left
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                text: "Not tracked yet — measure real watts and %/hour drawn during sleep."
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
              }
              AccentButton {
                id: sleepOptInBtn
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: "Track sleep drain"
                bordered: true
                focusable: true
                foreground: root.fg
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                onClicked: { service.openTerminal("install-sleep-tracking"); root.close() }
              }
            }

            // Installed, but no sleep cycle recorded yet.
            Text {
              visible: root.sleepData.installed && !Model.sleepSummary(root.sleepData)
              width: parent.width
              text: "Installed — data appears after the next real sleep cycle."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            // Installed and measured.
            Grid {
              width: parent.width
              visible: root.sleepData.installed && !!Model.sleepSummary(root.sleepData)
              columns: 2
              columnSpacing: Style.space(16)
              rowSpacing: Style.spacing.sm
              readonly property var sum: Model.sleepSummary(root.sleepData) || ({})

              StatPair { label: "Last sleep"; value: parent.sum.duration || "—" }
              StatPair { label: "When"; value: parent.sum.ago || "—" }
              StatPair { label: "Last draw"; value: (parent.sum.lastWatts || "—") + "  ·  " + (parent.sum.lastRate || "") }
              StatPair {
                label: "Avg · " + (parent.sum.samples || 0) + " sleeps"
                value: (parent.sum.avgWatts || "—") + "  ·  " + (parent.sum.avgRate || "")
              }
            }
          }

          // ---------- On resume ----------
          Section {
            panel: root
            key: "resume"
            tab: "sleep"
            title: "ON RESUME"
            defaultOpen: false
            separator: true
            shown: !!root.resumeData
            spacing: Style.space(10)
            bodySpacing: Style.space(4)
            trailing: Text {
              text: Model.resumeSummary(root.resumeData)
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
            }

            // Indexed, not modelData, so a poll updates the rows in place and never rebuilds the script field mid-edit.
            Repeater {
              model: root.resumeRows.length

              Column {
                id: rr
                required property int index
                readonly property var m: root.resumeRows[index]
                visible: m.visible
                width: parent.width
                spacing: Style.space(4)

                Text {
                  visible: rr.m.first
                  topPadding: Style.space(6)
                  text: rr.m.group
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  font.letterSpacing: 1
                }

                Item {
                  width: parent.width
                  implicitHeight: Style.space(34)

                  Text {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    visible: rr.m.kind !== "text"
                    opacity: rr.m.enabled ? 1 : 0.35
                    text: rr.m.title
                    color: root.fg
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                  }
                  TextField {
                    id: scriptField
                    visible: rr.m.kind === "text"
                    enabled: rr.m.enabled
                    opacity: enabled ? 1 : 0.35
                    anchors.fill: parent
                    placeholderText: rr.m.title
                    color: root.fg
                    placeholderTextColor: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    background: Rectangle { color: "transparent"; border.width: 1; border.color: root.faint }
                    Binding on text { value: rr.m.value; when: !scriptField.activeFocus }
                    onActiveFocusChanged: root.editingScript = activeFocus
                    Keys.onEscapePressed: function(event) { keyCatcher.forceActiveFocus(); event.accepted = true }
                    Component.onDestruction: root.editingScript = false
                    onEditingFinished: if (text !== rr.m.value) service.act("resume", "script", text)
                  }
                  Text {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: rr.m.locked
                    opacity: rr.m.enabled ? 1 : 0.35
                    text: "Included in Omarchy update"
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                  }
                  AccentSwitch {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: rr.m.kind === "switch" && !rr.m.locked
                    enabled: rr.m.enabled
                    checked: rr.m.value === true
                    foreground: root.fg
                    accent: Commons.Color.accent
                    onToggled: {
                      if (rr.m.group === "WHEN") service.act("resume", "triggers", Model.resumeTriggers(root.resumeData, rr.m.key, !rr.m.value))
                      else service.act("resume", rr.m.key, rr.m.value ? "off" : "on")
                    }
                  }
                  Row {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: rr.m.kind === "spin"
                    enabled: rr.m.enabled
                    spacing: Style.space(8)
                    AccentButton {
                      width: Style.space(26)
                      height: Style.space(26)
                      text: "−"
                      bordered: true
                      foreground: root.fg
                      fontFamily: root.fontFamily
                      onClicked: service.act("resume", rr.m.key, String(Model.resumeStep(rr.m, -1)))
                    }
                    Text {
                      width: Style.space(64)
                      anchors.verticalCenter: parent.verticalCenter
                      horizontalAlignment: Text.AlignHCenter
                      text: rr.m.value + " " + rr.m.unit
                      opacity: rr.m.enabled ? 1 : 0.35
                      color: root.fg
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      font.bold: true
                    }
                    AccentButton {
                      width: Style.space(26)
                      height: Style.space(26)
                      text: "+"
                      bordered: true
                      foreground: root.fg
                      fontFamily: root.fontFamily
                      onClicked: service.act("resume", rr.m.key, String(Model.resumeStep(rr.m, 1)))
                    }
                  }
                  Row {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: rr.m.kind === "seg"
                    enabled: rr.m.enabled
                    opacity: enabled ? 1 : 0.35

                    Repeater {
                      model: [["off", "Off"], ["update", "Update"], ["restart", "+ Restart"]]

                      Rectangle {
                        required property var modelData
                        readonly property bool current: modelData[0] === rr.m.value
                        width: segLabel.implicitWidth + Style.space(20)
                        height: Style.space(26)
                        color: current ? Commons.Color.accent : segMouse.containsMouse ? root.faint : "transparent"
                        border.width: 1
                        border.color: root.faint

                        Text {
                          id: segLabel
                          anchors.centerIn: parent
                          text: parent.modelData[1]
                          color: parent.current ? Qt.darker(Commons.Color.accent, 4) : root.dim
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.caption
                          font.bold: parent.current
                        }
                        MouseArea {
                          id: segMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          cursorShape: Qt.PointingHandCursor
                          onClicked: service.act("resume", "t3code", parent.modelData[0])
                        }
                      }
                    }
                  }
                }
              }
            }

            AccentButton {
              text: "Run now"
              bordered: true
              foreground: root.fg
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              onClicked: service.act("resume-now")
            }
            Text {
              visible: text !== ""
              width: parent.width
              text: Model.resumeLast(root.resumeData)
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WrapAnywhere
            }
          }

          // ---------- Fans ----------
          Section {
            panel: root
            key: "fans"
            tab: "fans"
            title: "FANS"
            Grid {
              width: parent.width
              columns: 2
              columnSpacing: Style.space(6)
              rowSpacing: Style.space(6)
              Repeater {
                model: service.fans.rpm
                StatTile {
                  required property var modelData
                  required property int index
                  label: service.fans.rpm.length > 1 ? "Fan " + (index + 1) : "Fan"
                  value: modelData > 0 ? modelData + " RPM" : "Off"
                }
              }
              StatTile {
                visible: service.fans.cpuTemp !== null
                label: "CPU"
                value: service.fans.cpuTemp + " °C"
              }
            }

            // Manual holds every fan at one duty until Auto, sleep or reboot hands them back to the EC.
            Item {
              visible: service.fans.control === true
              width: parent.width
              implicitHeight: Style.space(34)
              readonly property var duty: service.fans.duty
              Text {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Speed"
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }
              Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(8)
                AccentButton {
                  visible: parent.parent.duty !== null
                  width: Style.space(26)
                  height: Style.space(26)
                  text: "−"
                  bordered: true
                  foreground: root.fg
                  fontFamily: root.fontFamily
                  onClicked: service.act("fan", String(Math.max(10, parent.parent.duty - 10)))
                }
                Text {
                  visible: parent.parent.duty !== null
                  width: Style.space(44)
                  anchors.verticalCenter: parent.verticalCenter
                  horizontalAlignment: Text.AlignHCenter
                  text: parent.parent.duty + "%"
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                }
                AccentButton {
                  visible: parent.parent.duty !== null
                  width: Style.space(26)
                  height: Style.space(26)
                  text: "+"
                  bordered: true
                  foreground: root.fg
                  fontFamily: root.fontFamily
                  onClicked: service.act("fan", String(Math.min(100, parent.parent.duty + 10)))
                }
                Row {
                  Repeater {
                    model: [["auto", "Auto"], ["50", "Manual"]]
                    Rectangle {
                      required property var modelData
                      readonly property bool current: (modelData[0] === "auto") === (service.fans.duty === null)
                      width: fanSegLabel.implicitWidth + Style.space(20)
                      height: Style.space(26)
                      color: current ? Commons.Color.accent : fanSegMouse.containsMouse ? root.faint : "transparent"
                      border.width: 1
                      border.color: root.faint
                      Text {
                        id: fanSegLabel
                        anchors.centerIn: parent
                        text: parent.modelData[1]
                        color: parent.current ? Qt.darker(Commons.Color.accent, 4) : root.dim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: parent.current
                      }
                      MouseArea {
                        id: fanSegMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        Accessible.role: Accessible.RadioButton
                        Accessible.name: parent.modelData[1]
                        onClicked: if (!parent.current) service.act("fan", parent.modelData[0])
                      }
                    }
                  }
                }
              }
            }

            // A curve moves where the EC starts the fans and where it runs them flat out.
            Item {
              visible: service.fans.control === true && service.fans.curve !== null
              width: parent.width
              implicitHeight: Style.space(34)
              Text {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Curve"
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }
              Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                Repeater {
                  model: [["stock", "Stock"], ["quiet", "Quiet"], ["silent", "Silent"]]
                  Rectangle {
                    required property var modelData
                    readonly property bool current: modelData[0] === service.fans.curve
                    width: curveLabel.implicitWidth + Style.space(20)
                    height: Style.space(26)
                    color: current ? Commons.Color.accent : curveMouse.containsMouse ? root.faint : "transparent"
                    border.width: 1
                    border.color: root.faint
                    Text {
                      id: curveLabel
                      anchors.centerIn: parent
                      text: parent.modelData[1]
                      color: parent.current ? Qt.darker(Commons.Color.accent, 4) : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: parent.current
                    }
                    MouseArea {
                      id: curveMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      Accessible.role: Accessible.RadioButton
                      Accessible.name: parent.modelData[1]
                      onClicked: if (!parent.current) service.act("fan-curve", parent.modelData[0])
                    }
                  }
                }
              }
            }
          }

          // ---------- Power tweaks ----------
          Section {
            panel: root
            key: "tweaks"
            tab: "tweaks"
            title: "POWER TWEAKS"
            separator: true
            spacing: Style.space(10)

            Repeater {
              model: Model.TWEAK_INFO

              TweakRow {
                required property var modelData
                visible: !modelData.optional || root.tweaks[modelData.key + "Available"] === true
                width: parent.width
                tweakKey: modelData.key
                title: modelData.title
                help: modelData.help
                on: root.tweaks[modelData.key] === true
                pinned: root.tweaks[modelData.key + "Pinned"] === true
                pinnable: !modelData.setting

                onSetOn: function(next) {
                  if (pinned) service.act("persist", tweakKey, next ? "on" : "off")
                  else service.act(tweakKey, next ? "on" : "off")
                }
                onSetPinned: function(next) {
                  if (next) service.act("persist", tweakKey, on ? "on" : "off")
                  else service.act("unpersist", tweakKey)
                }
              }
            }

          }

          Section {
            panel: root
            key: "lighting"
            tab: "tweaks"
            separator: true
            title: "LIGHTING"
            help: "Power button light on Framework laptops, keyboard light on the Framework Laptop 16. Lights this laptop lacks stay hidden."
            shown: root.tweaks.keyboardAvailable === true || root.tweaks.powerButtonAvailable === true
            spacing: Style.space(10)

            Item {
              id: keyboardRow
              readonly property var levels: ["auto", "off", "low", "medium", "high"]
              readonly property var labels: ["Auto", "Off", "Low", "Medium", "High"]
              width: parent.width
              implicitHeight: Style.space(34)
              visible: root.tweaks.keyboardAvailable === true

              Row {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(6)

                Text {
                  text: "Keyboard brightness"
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                  anchors.verticalCenter: parent.verticalCenter
                }
                PanelActionButton {
                  iconText: ""
                  tooltipText: "Auto turns the light off in daylight or when another keyboard or receiver is connected. Otherwise it picks Low, Medium or High from the room light. A change with Fn+Space holds until the displays wake."
                  foreground: root.dim
                  hoverColor: root.fg
                  fontFamily: root.fontFamily
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter

                Repeater {
                  model: keyboardRow.levels

                  Rectangle {
                    required property string modelData
                    required property int index
                    readonly property bool current: modelData === root.tweaks.keyboard
                    width: kbText.implicitWidth + Style.space(20)
                    height: Style.space(26)
                    color: current ? Commons.Color.accent : kbHit.containsMouse ? root.faint : "transparent"
                    border.width: 1
                    border.color: root.faint

                    Text {
                      id: kbText
                      anchors.centerIn: parent
                      text: keyboardRow.labels[index]
                      color: current ? Qt.darker(Commons.Color.accent, 4) : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: current
                    }
                    MouseArea {
                      id: kbHit
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: service.act("keyboard", modelData)
                    }
                  }
                }
              }
            }

            Item {
              id: powerButtonRow
              readonly property var levels: ["auto", "high", "medium", "low", "ultra-low"]
              readonly property var labels: ["Auto", "High", "Medium", "Low", "Ultra Low"]
              width: parent.width
              implicitHeight: Style.space(34)
              visible: root.tweaks.powerButtonAvailable === true

              Text {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Power button brightness"
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }
              Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter

                Repeater {
                  model: powerButtonRow.levels

                  Rectangle {
                    required property string modelData
                    required property int index
                    readonly property bool current: modelData === (root.tweaks.powerButton || "auto")
                    width: segText.implicitWidth + Style.space(20)
                    height: Style.space(26)
                    color: current ? Commons.Color.accent : segHit.containsMouse ? root.faint : "transparent"
                    border.width: 1
                    border.color: root.faint

                    Text {
                      id: segText
                      anchors.centerIn: parent
                      text: powerButtonRow.labels[index]
                      color: current ? Qt.darker(Commons.Color.accent, 4) : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: current
                    }
                    MouseArea {
                      id: segHit
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: service.act("powerbutton", modelData)
                    }
                  }
                }
              }
            }

          }

          // ---------- Footer ----------
          Text {
            width: parent.width
            text: "1–" + root.tabs.length + " tabs · R refresh · T travel · D dim · B boost · J/K scroll · Esc close"
            wrapMode: Text.WordWrap
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            horizontalAlignment: Text.AlignHCenter
          }
        }
      }
    }
  }

  // ---- inline helpers -------------------------------------------------

  component StatPair: Column {
    id: sp
    property string label: ""
    property string value: ""
    // Sized for a 2-up grid; works in any Grid parent that sets columnSpacing.
    width: parent ? (parent.width - (parent.columnSpacing || 0)) / 2 : implicitWidth
    spacing: Style.space(2)

    Text {
      width: parent.width
      text: sp.label
      color: root.dim
      elide: Text.ElideRight
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      width: parent.width
      text: sp.value
      color: root.fg
      elide: Text.ElideRight
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      font.bold: true
    }
  }

  component StatRow: Item {
    id: sr
    property string label: ""
    property string value: ""
    width: parent ? parent.width : implicitWidth
    implicitHeight: srValue.implicitHeight

    Text {
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: sr.label
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      id: srValue
      anchors.right: parent.right
      text: sr.value
      color: root.fg
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      font.bold: true
    }
  }

  component StatTile: Rectangle {
    id: tile
    property string label: ""
    property string value: ""
    property color valueColor: root.fg
    width: parent ? (parent.width - (parent.columnSpacing || 0)) / 2 : implicitWidth
    implicitHeight: tileCol.implicitHeight + Style.space(16)
    radius: Style.cornerRadius
    color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.04)

    Column {
      id: tileCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(2)
      Text {
        width: parent.width
        text: tile.label
        color: root.dim
        elide: Text.ElideRight
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }
      Text {
        width: parent.width
        text: tile.value
        color: tile.valueColor
        elide: Text.ElideRight
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }
    }
  }

  component Segmented: Row {
    id: seg
    property var options: []
    property string value: ""
    signal picked(string value)

    width: parent ? parent.width : implicitWidth
    spacing: Style.space(6)
    readonly property real cell: options.length > 0
      ? (width - spacing * (options.length - 1)) / options.length : 0

    Repeater {
      model: seg.options
      AccentButton {
        required property var modelData
        width: seg.cell
        text: modelData.label
        fontSize: Style.font.bodySmall
        foreground: root.fg
        fontFamily: root.fontFamily
        horizontalPadding: Style.spacing.sm
        bordered: true
        active: seg.value === String(modelData.value)
        onClicked: seg.picked(String(modelData.value))
      }
    }
  }

  // A device-power-saving row: label and switch, with an (i) on hover that expands
  // the full explanation and a "keep after reboot" control.
  component TweakRow: Column {
    id: tw

    property string tweakKey: ""
    property string title: ""
    property string help: ""
    property bool on: false
    property bool pinned: false
    property bool pinnable: true
    property bool expanded: false

    signal setOn(bool next)
    signal setPinned(bool next)

    width: parent ? parent.width : implicitWidth
    spacing: Style.space(4)
    opacity: enabled ? 1 : 0.35

    Item {
      width: parent.width
      implicitHeight: Style.space(34)

      HoverHandler { id: twHover }

      Column {
        id: twText
        anchors.left: parent.left
        anchors.right: twCtl.left
        anchors.rightMargin: Style.space(8)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)

        Text {
          width: parent.width
          text: tw.title
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: true
          elide: Text.ElideRight
        }
      }

      Row {
        id: twCtl
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(6)

        PanelActionButton {
          iconText: tw.expanded ? "\uf056" : "\uf05a"
          tooltipText: tw.expanded ? "Hide details" : tw.help
          opacity: twHover.hovered || tw.expanded ? 1 : 0
          foreground: tw.expanded ? Commons.Color.accent : root.dim
          hoverColor: root.fg
          fontFamily: root.fontFamily
          anchors.verticalCenter: parent.verticalCenter
          onClicked: tw.expanded = !tw.expanded
        }
        AccentSwitch {
          id: twSwitch
          checked: tw.on
          foreground: root.fg
          accent: Commons.Color.accent
          anchors.verticalCenter: parent.verticalCenter
          onToggled: tw.setOn(!tw.on)
        }
      }

      MouseArea {
        anchors.left: parent.left
        anchors.right: twCtl.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        cursorShape: Qt.PointingHandCursor
        onClicked: tw.setOn(!tw.on)
      }
    }

    Column {
      visible: tw.expanded
      width: parent.width
      leftPadding: Style.space(2)
      bottomPadding: Style.space(2)
      spacing: Style.space(6)

      Text {
        width: parent.width - parent.leftPadding
        text: tw.help
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
        lineHeight: 1.15
      }

      AccentButton {
        visible: tw.pinnable
        text: tw.pinned ? "\uf00c  Kept after reboot" : "Keep after reboot"
        fontSize: Style.font.caption
        bordered: true
        active: tw.pinned
        foreground: root.fg
        fontFamily: root.fontFamily
        horizontalPadding: Style.spacing.sm
        verticalPadding: Style.space(3)
        onClicked: tw.setPinned(!tw.pinned)
      }
    }
  }
}
