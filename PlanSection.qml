import QtQuick
import QtQuick.Controls
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Column {
  id: root
  spacing: Style.space(10)

  property color fg: Commons.Color.foreground
  property color dim: Qt.darker(fg, 1.5)
  // Commons.Color drops the theme's yellow, so read it from colors.toml.
  property string themeColors: ""
  readonly property color yellow: (themeColors.match(/^\s*(?:yellow|color3)\s*=\s*["']?(#[0-9A-Fa-f]{6})/m) || [, fg])[1]
  FileView {
    id: themeColorsFile
    path: Commons.Color.currentThemePath + "/colors.toml"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.themeColors = text()
  }
  // Theme switches arrive over IPC, so re-read when the accent changes.
  readonly property color themeAccent: Commons.Color.accent
  onThemeAccentChanged: themeColorsFile.reload()
  property string fontFamily: Style.font.family
  required property var panel
  property var state: ({})
  property bool opened: false
  property int pollMs: 5000
  property bool energyPending: false
  property bool energyRestoring: false
  property string energyError: ""
  property string energyErrorAction: ""
  readonly property var travelStatus: root.state.travel || ({ phase: "off", reduceCpu: false, controls: ({}), error: "" })
  signal energyChanged()
  property var gpu: ({})
  // Clicks show at once and queue their writes; a status read that started
  // before the latest click is dropped so it cannot undo the highlight.
  property var queue: []
  property int edits: 0
  property bool reloadAgain: false

  readonly property string hub: String(Qt.resolvedUrl("bin/power-hub")).replace(/^file:\/\//, "")
  readonly property var sides: [
    { side: "ac", title: "PLUGGED IN", icon: "󰚥" },
    { side: "battery", title: "BATTERY", icon: "󰁹" }
  ]
  readonly property real colWidth: Style.space(152)
  readonly property real colGap: Style.space(6)

  function sideCfg(side) {
    var cfg = root.state.config || ({})
    return cfg[side] || ({})
  }

  function reload() {
    root.loadStatus()
    root.refreshGpu()
  }

  function refreshGpu() {
    if (!gpuProc.running) gpuProc.running = true
  }

  function loadStatus() {
    if (proc.running) {
      root.reloadAgain = true
      return
    }
    proc.startedAt = root.edits
    proc.running = true
  }

  function call(args) {
    if (args[0] === "set") {
      var cfg = Object.assign({}, root.state.config || {})
      var src = Object.assign({}, cfg[args[1]] || {})
      src[args[2]] = /^\d+$/.test(args[3]) ? Number(args[3]) : args[3]
      cfg[args[1]] = src
      root.state = Object.assign({}, root.state, { config: cfg })
      var id = args.slice(0, 3).join(" ")
      root.queue = root.queue.filter(function(q) { return q.slice(0, 3).join(" ") !== id })
    }
    if (args[0] === "travel" || args[0] === "quick-dim") {
      root.energyPending = true
      root.energyRestoring = args[1] === "off"
      root.energyErrorAction = args[0]
      root.energyError = ""
    }
    root.edits++
    root.queue = root.queue.concat([args])
    root.next()
  }

  function focusEnergy(which) {
    root.panel.openSection(which === "boost" ? "charge" : "travel", true)
    var item = which === "travel" ? energyTravelButton
      : which === "quickDim" ? energyDimButton
      : which === "boost" && chargeRow.visible && chargeRow.ready ? boostButton : null
    if (item && item.enabled) item.forceActiveFocus()
    return item && item.enabled ? item : null
  }

  function activateEnergyFocus() {
    if (energyTravelButton.activeFocus && energyTravelButton.enabled) energyTravelButton.clicked()
    else if (energyDimButton.activeFocus && energyDimButton.enabled) energyDimButton.clicked()
    else if (boostButton.activeFocus && boostButton.enabled) boostButton.clicked()
  }

  function next() {
    if (act.running) return
    if (root.queue.length === 0) {
      root.loadStatus()
      return
    }
    act.command = [root.hub].concat(root.queue[0])
    root.queue = root.queue.slice(1)
    act.energyStdout = ""
    act.energyStderr = ""
    act.running = true
  }

  Process {
    id: proc
    property int startedAt: 0
    command: [root.hub, "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed
        try { parsed = JSON.parse(text) } catch (e) { return }
        if (proc.startedAt !== root.edits) return
        root.state = parsed
      }
    }
    onExited: if (root.reloadAgain) {
      root.reloadAgain = false
      root.loadStatus()
    }
  }
  Process {
    id: gpuProc
    command: [root.hub, "gpu"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed
        try { parsed = JSON.parse(text) } catch (e) { return }
        root.gpu = parsed
      }
    }
  }
  Timer {
    interval: root.pollMs
    repeat: true
    running: root.opened && root.gpu.present !== false
    onTriggered: root.refreshGpu()
  }
  Process {
    id: act
    property string energyStdout: ""
    property string energyStderr: ""
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: act.energyStdout = text }
    stderr: StdioCollector { waitForEnd: true; onStreamFinished: act.energyStderr = text }
    onExited: function(exitCode) {
      if (act.command[1] === "travel" || act.command[1] === "quick-dim") {
        root.energyPending = false
        root.energyError = exitCode === 0 ? "" : (act.energyStderr.trim() || act.energyStdout.trim() || "Energy setting could not be changed")
        root.energyChanged()
      }
      root.next()
    }
  }

  Component.onCompleted: root.reload()

  Section {
    panel: root.panel
    key: "plan"
    tab: "power"
    title: "POWER & BATTERY"
    spacing: Style.space(10)
    trailing: Row {
      spacing: root.colGap
      Repeater {
        model: root.sides
        delegate: Row {
          required property var modelData
          readonly property bool active: root.state.side === modelData.side
          width: root.colWidth
          spacing: Style.space(4)
          Rectangle {
            id: activeDot
            visible: parent.active
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(6)
            height: width
            radius: width / 2
            color: Commons.Color.accent
          }
          Text {
            id: sideIcon
            text: modelData.icon
            color: parent.active ? root.fg : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }
          Text {
            width: Math.max(0, parent.width - sideIcon.implicitWidth
              - (activeDot.visible ? activeDot.width + parent.spacing : 0)
              - (activeTag.visible ? activeTag.implicitWidth + parent.spacing : 0)
              - parent.spacing)
            text: modelData.title
            color: parent.active ? root.fg : root.dim
            elide: Text.ElideRight
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: parent.active
          }
          Text {
            id: activeTag
            visible: parent.active
            anchors.verticalCenter: parent.verticalCenter
            text: "ACTIVE"
            color: Commons.Color.accent
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            font.letterSpacing: 1
          }
        }
      }
    }

    Repeater {
      model: [
        { key: "profile", label: "Power mode" },
        { key: "screensaver", label: "Screen saver", stops: Model.IDLE_STOPS },
        { key: "displaysOff", label: "Displays off", stops: Model.IDLE_STOPS },
        { key: "lock", label: "Auto-lock", stops: Model.IDLE_STOPS },
        { key: "sleep", label: "Sleep after", stops: Model.HIBERNATE_STOPS },
        { key: "hibernateAfter", label: "Hibernate after", stops: Model.HIBERNATE_STOPS },
        { key: "lid", label: "When lid closes" }
      ]
      delegate: Item {
        id: idleRow
        required property var modelData
        width: root.width
        implicitHeight: Style.spacing.controlHeight

        Text {
          anchors.left: parent.left
          anchors.right: idleDrops.left
          anchors.rightMargin: root.colGap
          anchors.verticalCenter: parent.verticalCenter
          text: idleRow.modelData.label
          elide: Text.ElideRight
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }
        Row {
          id: idleDrops
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: root.colGap
          Repeater {
            model: root.sides
            delegate: Dropdown {
              required property var modelData
              readonly property bool live: root.state.side === modelData.side
              readonly property var saved: root.sideCfg(modelData.side)[idleRow.modelData.key]
              width: root.colWidth
              showLabel: false
              fontFamily: root.fontFamily
              // The live source's column reads full; the other dims until it is in use.
              opacity: live || !root.state.side ? 1 : 0.55
              readonly property var displaysOff: root.sideCfg(modelData.side).displaysOff
              options: idleRow.modelData.key === "profile" ? Model.PROFILE_OPTIONS
                : idleRow.modelData.key === "lid" ? Model.LID_OPTIONS
                : idleRow.modelData.key === "screensaver" ? Model.saverOptions(idleRow.modelData.stops, saved, displaysOff)
                : Model.idleOptions(idleRow.modelData.stops, saved)
              value: idleRow.modelData.key === "profile" ? String(saved || "balanced")
                : idleRow.modelData.key === "lid" ? String(saved || "suspend")
                : idleRow.modelData.key === "screensaver" ? String(Math.round(Model.effectiveSaver(saved, displaysOff)))
                : String(Math.max(0, Math.round(Number(saved) || 0)))
              onChanged: function(v) {
                if (v !== String(saved)) root.call(["set", modelData.side, idleRow.modelData.key, v])
              }
            }
          }
        }
      }
    }

    Text {
      width: parent.width
      visible: !!(root.state.hibernate && root.state.hibernate.available === false)
      text: (root.state.hibernate && root.state.hibernate.reason) || "Hibernate is unavailable"
      color: root.dim
      wrapMode: Text.WordWrap
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
  }

  Section {
    panel: root.panel
    key: "charge"
    tab: "battery"
    separator: true
    title: (root.state.charge || {}).kind === "upower" ? "BATTERY HEALTH" : "CHARGE LIMIT"
    help: (root.state.charge || {}).kind === "framework" ? "80% for everyday use, 60% if mostly plugged in. Set the BIOS charge limit to match this value, and turn off Battery Extender, which can override it." : ""
    shown: !!(root.state.framework) || (root.state.charge || {}).kind === "upower"
    Item {
      readonly property var c: root.state.charge || ({})
      readonly property bool ready: !!c.tool && c.limit !== null && c.limit !== undefined
      readonly property bool boosting: !!root.state.boost
      readonly property real side: Style.space(40)
      width: parent.width
      height: side
      visible: (root.state.charge || {}).kind !== "upower"
      id: chargeRow

      Text {
        anchors.left: parent.left
        anchors.right: allowBtn.visible ? allowBtn.left : parent.right
        anchors.verticalCenter: parent.verticalCenter
        visible: !chargeRow.ready
        text: !chargeRow.c.tool ? (chargeRow.c.reason || "framework_tool is not installed")
          : chargeRow.c.reason === "permission" ? "Needs permission"
          : (chargeRow.c.reason || "Charge limit unavailable")
        color: root.fg
        elide: Text.ElideRight
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }
      AccentButton {
        id: allowBtn
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        visible: !chargeRow.ready && chargeRow.c.reason === "permission"
        text: "Allow"
        bordered: true
        foreground: root.fg
        fontFamily: root.fontFamily
        onClicked: root.call(["helper-install"])
      }

      Row {
        visible: chargeRow.ready
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(8)
        AccentButton {
          width: chargeRow.side
          height: chargeRow.side
          text: "−"
          bordered: true
          enabled: !chargeRow.boosting && chargeRow.c.limit > 40
          foreground: root.fg
          fontFamily: root.fontFamily
          fontSize: Style.font.title
          onClicked: root.call(["charge", String(Math.max(40, Number(chargeRow.c.limit) - 10))])
        }
        Text {
          width: Style.space(64)
          anchors.verticalCenter: parent.verticalCenter
          horizontalAlignment: Text.AlignHCenter
          text: chargeRow.c.limit + "%"
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.heading
          font.bold: true
        }
        AccentButton {
          width: chargeRow.side
          height: chargeRow.side
          text: "+"
          bordered: true
          enabled: !chargeRow.boosting && chargeRow.c.limit < 100
          foreground: root.fg
          fontFamily: root.fontFamily
          fontSize: Style.font.title
          onClicked: root.call(["charge", String(Math.min(100, Number(chargeRow.c.limit) + 10))])
        }
      }
      PanelActionButton {
        visible: chargeRow.ready
        anchors.right: boostButton.left
        anchors.rightMargin: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        iconText: ""
        tooltipText: "Charges to 100% once, then returns to your limit."
        foreground: root.dim
        hoverColor: root.fg
        fontFamily: root.fontFamily
      }
      AccentButton {
        visible: chargeRow.ready
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        width: Style.space(128)
        height: chargeRow.side
        id: boostButton
        bordered: true
        focusable: true
        selected: chargeRow.boosting
        foreground: root.fg
        fontFamily: root.fontFamily
        onClicked: root.call(["boost", chargeRow.boosting ? "off" : "on"])
        // Ui.Button tints its icon like the label; the bolt keeps the theme yellow.
        Row {
          anchors.centerIn: parent
          spacing: Style.spacing.controlGap
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: ""
            color: root.yellow
            font.family: root.fontFamily
            font.pixelSize: Style.font.icon
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: chargeRow.boosting ? "Boosting" : "Boost"
            color: boostButton.selected ? boostButton._selectedColor : root.fg
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            font.bold: boostButton.selected
          }
        }
      }
    }
    Text {
      width: parent.width
      color: root.fg
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      wrapMode: Text.Wrap
      visible: (root.state.charge || {}).kind === "upower"
      text: {
        var c = root.state.charge || ({})
        var p = String(c.policy || "")
        if (p === "firmware")
          return c.health ? "Uses firmware optimized charging" : "Use firmware optimized charging"
        if (p.indexOf("-") >= 0) {
          var parts = p.split("-")
          return (c.health ? "Starts charging at " : "Start charging at ") + parts[0] + "% and " + (c.health ? "stops" : "stop") + " at " + parts[1] + "%"
        }
        if (p)
          return (c.health ? "Stops charging at " : "Limit charging to ") + p + "%"
        return c.health ? "Battery health on" : "Charge to 100% for travel"
      }
    }
    AccentButton {
      visible: (root.state.charge || {}).kind === "upower"
      text: (root.state.charge || {}).health ? "Battery health on" : "Battery health"
      bordered: true
      selected: !!(root.state.charge && root.state.charge.health)
      foreground: root.fg
      fontFamily: root.fontFamily
      onClicked: root.call(["health", (root.state.charge || {}).health ? "off" : "on"])
    }
  }

  readonly property bool travelOwned: root.travelStatus.phase !== "off"
  readonly property bool travelRefreshActionable:
    !!(((root.travelStatus.controls || {}).refresh || {}).available)
    && ((((root.travelStatus.controls || {}).refresh || {}).detail || "").indexOf("Laptop refresh capped at ") === 0)
  readonly property bool travelCanEnable:
    !!(((root.travelStatus.controls || {}).brightness || {}).available)
    || root.travelRefreshActionable
    || !!(((root.travelStatus.controls || {}).profile || {}).available)
  readonly property var quickDimStatus: root.state.quickDim || ({ on: false, available: false, error: "" })

  // One line of what Travel mode applies: dim label left, bold value right.
  component SpecRow: Item {
    id: sr
    property string label: ""
    property string value: ""
    property bool available: true
    width: parent ? parent.width : implicitWidth
    implicitHeight: Style.space(18)
    Text {
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: sr.label
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
    }
    Text {
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: sr.available ? sr.value : "Unavailable"
      color: sr.available ? root.fg : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      font.bold: sr.available
    }
  }

  readonly property var travelControls: root.travelStatus.controls || ({})

  Section {
    panel: root.panel
    key: "travel"
    tab: "battery"
    separator: true
    title: "TRAVEL MODE"
    help: "Work longer away from an outlet. Wi-Fi, peripherals and GPU mode stay unchanged. Turning it off restores your settings."
    spacing: Style.space(3)
    trailing: Rectangle {
      width: pillLabel.implicitWidth + Style.space(16)
      height: Style.space(20)
      radius: height / 2
      color: root.travelOwned ? Commons.Color.accent : "transparent"
      border.width: 1
      border.color: root.travelOwned ? Commons.Color.accent : root.dim
      Text {
        id: pillLabel
        anchors.centerIn: parent
        text: root.travelOwned ? "ON" : "OFF"
        color: root.travelOwned ? Qt.darker(Commons.Color.accent, 4) : root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1
      }
    }
    AccentButton {
      id: energyTravelButton
      width: parent.width
      height: Style.space(40)
      iconText: "\uf072"
      text: root.energyPending ? (root.energyRestoring ? "Restoring…" : "Applying…")
        : root.travelStatus.phase === "on" ? "Turn off Travel mode"
        : root.travelStatus.phase === "incomplete" ? "Restore settings" : "Enable Travel mode"
      focusable: true
      enabled: root.travelOwned ? !root.energyPending
        : !root.energyPending && root.travelCanEnable
      selected: root.travelStatus.phase === "on"
      foreground: root.fg
      fontFamily: root.fontFamily
      Accessible.role: Accessible.Button
      Accessible.name: text
      Accessible.description: (root.energyErrorAction === "travel" ? root.energyError : "")
        || root.travelStatus.error
        || "Work longer away from an outlet; temporary settings restore when disabled."
      Accessible.checkable: true
      Accessible.checked: root.travelStatus.phase === "on"
      Accessible.onPressAction: if (enabled) clicked()
      onClicked: {
        root.call(["travel", root.travelOwned ? "off" : "on"])
      }
    }
    // Dim screen is the secondary action: a shorter button under Travel mode.
    AccentButton {
      id: energyDimButton
      width: parent.width
      height: Style.space(34)
      iconText: "\uf186"
      text: root.quickDimStatus.on ? "Restore" : "Dim screen"
      fontSize: Style.font.bodySmall
      focusable: true
      enabled: !root.energyPending && !root.travelOwned && root.quickDimStatus.available
      selected: root.quickDimStatus.on
      foreground: root.fg
      fontFamily: root.fontFamily
      Accessible.role: Accessible.Button
      Accessible.name: root.quickDimStatus.on ? "Restore brightness" : "Dim screen"
      Accessible.description: (root.energyErrorAction === "quick-dim" ? root.energyError : "")
        || root.quickDimStatus.error
        || "Temporarily cap brightness at 40%."
      Accessible.checkable: true
      Accessible.checked: root.quickDimStatus.on
      Accessible.onPressAction: if (enabled) clicked()
      onClicked: root.call(["quick-dim", root.quickDimStatus.on ? "off" : "on"])
    }
    PanelSeparator { foreground: root.fg }
    SpecRow {
      label: "Brightness cap"
      value: "40%"
      available: !!(root.travelControls.brightness || {}).available
    }
    SpecRow {
      label: "Refresh cap"
      value: ((root.travelControls.refresh || {}).detail || "60 Hz").replace("Laptop refresh capped at ", "")
      available: !!(root.travelControls.refresh || {}).available
    }
    SpecRow {
      label: "Power mode"
      value: "Power saver"
      available: !!(root.travelControls.profile || {}).available
    }
    Text {
      width: parent.width
      visible: !root.travelOwned && !root.travelCanEnable
      text: "No supported battery-saving controls"
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      wrapMode: Text.WordWrap
    }
    Text {
      width: parent.width
      visible: (root.energyErrorAction === "travel" && root.energyError !== "") || root.travelStatus.error !== ""
      text: root.energyErrorAction === "travel" && root.energyError !== "" ? root.energyError : (root.travelStatus.error || "")
      color: Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      wrapMode: Text.WordWrap
    }
    Text {
      width: parent.width
      visible: (root.energyErrorAction === "quick-dim" && root.energyError !== "") || root.quickDimStatus.error !== ""
      text: root.energyErrorAction === "quick-dim" && root.energyError !== "" ? root.energyError : root.quickDimStatus.error
      color: Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      wrapMode: Text.WordWrap
    }
  }

  Section {
    panel: root.panel
    key: "gpu"
    tab: "power"
    separator: true
    title: "GPU"
    shown: !!root.gpu.present
    spacing: Style.space(4)
    Text {
      width: parent.width
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      text: root.gpu.asleep ? "Asleep" : "Awake"
    }
  }

}
