import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.UPower
import "Model.js" as Model

Item {
  id: root

  readonly property string hub: String(Qt.resolvedUrl("bin/power-hub")).replace(/^file:\/\//, "")
  readonly property string priv: String(Qt.resolvedUrl("bin/ops-priv")).replace(/^file:\/\//, "")
  property var state: ({})
  property bool displaysOff: false
  property int displaysTimeout: 0
  property int saverTimeout: 0
  property int lockTimeout: 0
  property int sleepTimeout: 0
  property int hibernateAfter: 0
  readonly property bool saverOn: ToplevelManager.toplevels.values.some(function(t) {
    return t.appId === "org.omarchy.screensaver"
  })
  property bool lidClosed: false
  property bool saverArmed: false
  property bool userActive: false
  property bool lockedAtBlank: false
  property string wakeKind: ""
  property double suppressInputUntil: 0


  property bool refreshAgain: false

  function refresh() {
    if (statusProc.running) {
      root.refreshAgain = true
      return
    }
    statusProc.command = [root.hub, "config"]
    statusProc.running = true
  }

  // Panel edits land here within ~a second instead of on the 30 s poll. The
  // debounce skips the truncated file between the config's truncate and write.
  FileView {
    path: Quickshell.env("HOME") + "/.config/omarchy/omarchy-power-hub.json"
    watchChanges: true
    onFileChanged: configDebounce.restart()
  }
  Timer {
    id: configDebounce
    interval: 150
    onTriggered: {
      root.refresh()
      if (!resumeProc.running) resumeProc.running = true
    }
  }

  function ingest(text) {
    var parsed
    try { parsed = JSON.parse(String(text || "")) } catch (e) { return }
    root.state = parsed
    var side = parsed.side === "battery" ? "battery" : "ac"
    // The adapter's power can settle after the plug events, so the poll catches a missed switch.
    if (root.appliedSide && side !== root.appliedSide) applyProfileDebounce.restart()
    root.appliedSide = side
    var src = (parsed.config && parsed.config[side]) || ({})
    root.displaysTimeout = Number(src.displaysOff) || 0
    root.saverTimeout = Model.effectiveSaver(src.screensaver, src.displaysOff)
    root.lockTimeout = Number(src.lock) || 0
    root.sleepTimeout = Number(src.sleep) || 0
    root.hibernateAfter = Number(src.hibernateAfter) || 0
  }

  property bool displaysIdle: false
  property string appliedSide: ""

  property real offAt: 0
  property real lockedAt: 0
  property bool unlockWatched: false

  function resumed(source, awaySecs) {
    Quickshell.execDetached([root.hub, "resume-run", "--source", source, "--away", String(Math.max(0, Math.round(awaySecs)))])
  }

  function dpms(mode) {
    var wasOff = root.displaysOff
    if (mode === "off" && !wasOff) root.offAt = Date.now()
    else if (mode === "on" && wasOff) root.resumed("displays", (Date.now() - root.offAt) / 1000)
    if (mode === "on") root.dismissScreensaver()
    root.userActive = false
    if (mode === "off" && !wasOff) {
      root.lockedAtBlank = false
      if (!blankLockProbe.running) blankLockProbe.running = true
    }
    dpmsProc.command = [root.hub, "displays", mode]
    dpmsProc.running = true
    root.displaysOff = mode === "off"
  }

  function dismissScreensaver() {
    saverCountdown.stop()
    if (!dismissProc.running) dismissProc.running = true
  }

  property var saverWindows: ({})

  function saverWindow(address, open) {
    var next = Object.assign({}, root.saverWindows)
    if (open) next[address] = true
    else delete next[address]
    root.saverWindows = next
    if (open && root.saverTimeout > 0 && root.displaysTimeout > root.saverTimeout) saverCountdown.restart()
    if (open) saverSettle.restart()
    else if (Object.keys(next).length === 0) {
      saverSettle.stop()
      root.saverArmed = false
    }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = String(event && event.name || "")
      var data = String(event && event.data || "")
      if (name === "openwindow" && data.split(",")[2] === "org.omarchy.screensaver")
        root.saverWindow(data.split(",")[0], true)
      else if (name === "closewindow" && root.saverWindows[data]) {
        // Closing the saver while blanked comes from auto-lock, not user input.
        if (root.displaysOff) root.suppressInputUntil = Math.max(root.suppressInputUntil, Date.now() + 3000)
        root.saverWindow(data, false)
      } else if (root.displaysOff && (name === "monitorremoved" || name === "monitoradded")) {
        // A hotplug pulses Wayland activity; ignore saverPointer while heads settle.
        root.suppressInputUntil = Math.max(root.suppressInputUntil, Date.now() + 3000)
        root.userActive = false
      }
    }
  }

  // Launching the screensaver hops focus across monitors, which reads as input.
  // Arm once the last window has been up long enough for that to go idle. Still
  // active then means real input, which may be continuous and never toggle again.
  Timer {
    id: saverSettle
    interval: 2000
    onTriggered: {
      if (saverPointer.isIdle) root.saverArmed = true
      else root.dismissScreensaver()
    }
  }

  Timer {
    interval: 1000
    running: root.displaysOff
    repeat: true
    onTriggered: if (!wakePoll.running && !dpmsProc.running && !wakeLockCheck.running) {
      wakePoll.command = [root.hub, "idle-wake-poll", "blanked", root.userActive ? "active" : "idle"]
      wakePoll.running = true
    }
  }

  Process {
    id: wakePoll
    command: [root.hub, "idle-wake-poll", "blanked", "idle"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var out = text.trim()
        var wasLidClosed = root.lidClosed
        if (out === "closed") root.lidClosed = true
        else root.lidClosed = false
        if (out === "wake" || out === "relight") {
          if (wasLidClosed && !root.lidClosed) {
            root.displaysIdle = false
            if (root.displaysOff) root.dpms("on")
            else root.dismissScreensaver()
            return
          }
          root.wakeKind = out
          if (!wakeLockCheck.running) wakeLockCheck.running = true
          return
        }
        if (out === "blank" && root.displaysOff && root.displaysIdle && !dpmsProc.running) root.dpms("off")
      }
    }
  }

  Process {
    id: blankLockProbe
    command: ["omarchy-shell", "lock", "isLocked"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.lockedAtBlank = text.trim() === "true"
    }
  }

  Process {
    id: wakeLockCheck
    command: ["omarchy-shell", "lock", "isLocked"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!root.displaysOff) return
        var locked = text.trim() === "true"
        var action = Model.wakeAction(root.wakeKind, root.lockedAtBlank, locked)
        root.lockedAtBlank = locked
        if (action === "blank") {
          root.userActive = false
          if (root.displaysIdle && !dpmsProc.running) root.dpms("off")
          return
        }
        root.displaysIdle = false
        root.dpms("on")
      }
    }
  }

  Process {
    id: statusProc
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.ingest(text) }
    onExited: if (root.refreshAgain) {
      root.refreshAgain = false
      root.refresh()
    }
  }
  Process {
    id: resumeProc
    command: [root.hub, "resume-status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try { root.unlockWatched = JSON.parse(text).settings.triggers.indexOf("unlock") >= 0 } catch (e) {}
      }
    }
  }
  Process { id: dpmsProc }
  Process {
    id: sleepWatch
    running: true
    command: ["gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1"]
    stdout: SplitParser { onRead: line => { if (line.indexOf("PrepareForSleep (false,)") >= 0) root.resumed("wake", 0) } }
    onExited: sleepWatchRestart.start()
  }
  Timer { id: sleepWatchRestart; interval: 5000; onTriggered: sleepWatch.running = true }
  // Airplane mode on battery starts Travel; ending it ends that Travel. One rfkill change emits a
  // burst of events, so settle before reading every radio.
  Process { id: airplaneProc; command: [root.hub, "airplane"]; onExited: root.refresh() }
  Timer { id: airplaneSettle; interval: 1000; onTriggered: if (!airplaneProc.running) airplaneProc.running = true }
  Process {
    id: rfkillWatch
    running: true
    command: ["rfkill", "event"]
    stdout: SplitParser { onRead: airplaneSettle.restart() }
    onExited: rfkillWatchRestart.start()
  }
  Timer { id: rfkillWatchRestart; interval: 5000; onTriggered: rfkillWatch.running = true }
  onUnlockWatchedChanged: if (!unlockWatched) root.lockedAt = 0
  // Neither Hyprland nor the lock plugin exposes lock state to other plugins, so poll its IPC.
  Timer { interval: 5000; repeat: true; running: root.unlockWatched; onTriggered: if (!lockPoll.running) lockPoll.running = true }
  Process {
    id: lockPoll
    command: ["omarchy-shell", "lock", "isLocked"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (text.trim() === "true") {
          if (!root.lockedAt) root.lockedAt = Date.now()
        } else if (root.lockedAt) {
          var away = (Date.now() - root.lockedAt) / 1000
          root.lockedAt = 0
          root.resumed("unlock", away)
        }
      }
    }
  }
  Process {
    id: dismissProc
    command: ["bash", "-lc", "pkill -x ttfx; pkill -f '[o]rg.omarchy.screensaver'"]
  }
  Process { id: sleepProc }
  Process { id: boostProc; command: [root.hub, "boost-check"] }
  // Past the kernel's ~10 s PPM init, so missing USB-C data means it failed.
  Process { id: ucsiProc; command: [root.hub, "recover-ucsi"] }
  Timer { interval: 60000; running: true; onTriggered: ucsiProc.running = true }
  Process {
    id: inhibitProc
    running: true
    command: ["systemd-inhibit", "--what=handle-lid-switch", "--who=omarchy-power-hub",
              "--why=managed lid action", "--mode=block", "sleep", "infinity"]
  }

  // Ignoring inhibitors makes this track real input only, so the launcher's
  // focus hops across monitors don't count as the user waking the screensaver.
  // The cursor is hidden on the screensaver and cursorpos can't be used.
  // While the displays are off, latch real input for the wake poll instead of waking directly:
  // hotplugs and auto-lock also pulse activity here, and the poll filters them out.
  IdleMonitor {
    id: saverPointer
    timeout: 1
    respectInhibitors: false
    onIsIdleChanged: {
      if (isIdle) return
      if (root.displaysOff) {
        if (Date.now() >= root.suppressInputUntil) root.userActive = true
        return
      }
      if (root.saverArmed) {
        root.saverArmed = false
        root.dismissScreensaver()
      }
    }
  }

  Process { id: saverLaunchProc; command: [root.hub, "saver-past-inhibitor"] }

  // IdleMonitor does not re-arm when its timeout or enabled state changes after
  // creation, so each new timeout gets a fresh monitor.
  Instantiator {
    model: root.saverTimeout > 0 ? [root.saverTimeout] : []
    delegate: IdleMonitor {
      timeout: modelData
      respectInhibitors: false
      onIsIdleChanged: {
        if (isIdle && !root.displaysOff && !root.saverOn && !saverLaunchProc.running)
          saverLaunchProc.running = true
      }
    }
  }

  Instantiator {
    model: root.displaysTimeout > 0 ? [root.displaysTimeout] : []
    delegate: IdleMonitor {
      timeout: modelData
      respectInhibitors: true
      // A head going away reads as activity here, so only the wake poll wakes the displays.
      onIsIdleChanged: if (isIdle && !root.displaysOff) {
        root.displaysIdle = true
        root.dpms("off")
      }
    }
  }


  // Launching the saver resets the monitors above, so its launch finishes the Displays off
  // countdown. Only the user dismissing it stops this: a lock on the same deadline closes it first.
  Timer {
    id: saverCountdown
    interval: (root.displaysTimeout - root.saverTimeout) * 1000
    onTriggered: {
      if (root.displaysOff) return
      root.displaysIdle = true
      root.dpms("off")
    }
  }

  // Holds the lock deadline across Displays off, including a tie: see idle_lock in src/idle.rs.
  Timer {
    interval: Math.max(1, (root.lockTimeout - root.displaysTimeout) * 1000)
    running: root.displaysIdle && root.lockTimeout >= root.displaysTimeout && root.lockTimeout > 0
    onTriggered: if (!idleLockProc.running) idleLockProc.running = true
  }
  Process { id: idleLockProc; command: [root.hub, "idle-lock"] }

  Instantiator {
    model: root.sleepTimeout > 0 ? [root.sleepTimeout] : []
    delegate: IdleMonitor {
      timeout: modelData
      respectInhibitors: true
      onIsIdleChanged: {
        if (!isIdle) return
        sleepProc.command = root.hibernateAfter > 0
            ? ["sh", "-c", "systemctl suspend-then-hibernate || systemctl suspend"]
            : ["systemctl", "suspend"]
        sleepProc.running = true
      }
    }
  }

  // A no-op unless the keyboard is on Auto.
  Process { id: keyboardTickProc; command: [root.hub, "lights", "auto"] }

  Timer {
    interval: 30000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: {
      root.refresh()
      if (!boostProc.running) boostProc.running = true
      if (!root.displaysOff && !keyboardTickProc.running) keyboardTickProc.running = true
    }
  }

  Process { id: applyProc; command: [root.hub, "apply"] }
  Process { id: applyProfileProc; onExited: root.refresh() }
  Timer {
    id: applyProfileDebounce
    interval: 300
    repeat: false
    onTriggered: {
      if (applyProfileProc.running) return
      applyProfileProc.command = [root.hub, "apply-profile"]
      applyProfileProc.running = true
    }
  }
  Connections {
    target: UPower
    function onOnBatteryChanged() { applyProfileDebounce.restart() }
  }

  // Plugging back in turns Travel mode off. Keyed on the battery leaving
  // Discharging, not on OnBattery: a bus-powered USB-C monitor keeps AC online
  // after unplug, so OnBattery may never change. A Travel session started while
  // already plugged in sees no such transition and stays on.
  property int lastBatteryState: -1
  Process { id: travelOffProc; command: [root.hub, "travel", "off"]; onExited: root.refresh() }
  // Framework EC firmware can leave a replugged adapter at the 800 mA floor or 0 W.
  // acOnline needs at least 15 W on UCSI, which a monitor's backfeed does not reach.
  // It repeats because plugging into that state never changes the battery state, and
  // needs two hits in a row so a plug-in or a 13-40 s EC retry does not alert.
  property int acDrainHits: 0
  property bool acDrainWarned: false
  Timer {
    id: acDrainTimer
    interval: 180000
    repeat: true
    running: UPower.displayDevice.state === UPowerDeviceState.Discharging && !root.acDrainWarned
    onTriggered: if (!acDrainProc.running) acDrainProc.running = true
  }
  Process {
    id: acDrainProc
    command: [root.hub, "data"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var b
        try { b = JSON.parse(text).battery } catch (e) { return }
        var hit = b && b.acOnline && b.status === "Discharging" && !Model.drainTarget(b)
                  && UPower.displayDevice.state === UPowerDeviceState.Discharging
        root.acDrainHits = hit ? root.acDrainHits + 1 : 0
        if (root.acDrainHits < 2) return
        root.acDrainWarned = true
        Quickshell.execDetached(["notify-send", "-a", "Power Hub", "-u", "critical", "Plugged in but discharging",
                                 "Unplug the USB-C monitor, then replug the adapter."])
      }
    }
  }
  Connections {
    target: UPower.displayDevice
    function onStateChanged() {
      var s = UPower.displayDevice.state
      // The same monitor means OnBattery may miss the switch, so re-apply the profile here too.
      if ((s === UPowerDeviceState.Discharging) !== (root.lastBatteryState === UPowerDeviceState.Discharging))
        applyProfileDebounce.restart()
      if (root.lastBatteryState === UPowerDeviceState.Discharging
          && (s === UPowerDeviceState.Charging || s === UPowerDeviceState.FullyCharged
              || s === UPowerDeviceState.PendingCharge)
          && !travelOffProc.running)
        travelOffProc.running = true
      root.acDrainHits = 0
      root.acDrainWarned = false
      root.lastBatteryState = s
    }
  }
  Process {
    id: helperNeedProc
    command: [root.hub, "helper-needed"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (text.trim() === "needed") helperPkexec.running = true
        else applyProc.running = true
      }
    }
    onRunningChanged: if (!running && !applyProc.running && !helperPkexec.running) applyProc.running = true
  }
  Process {
    id: helperPkexec
    command: ["pkexec", root.priv, "helper-install"]
    onExited: applyProc.running = true
  }
  Component.onCompleted: {
    root.refresh()
    resumeProc.running = true
    helperNeedProc.running = true
  }
}
