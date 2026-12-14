//! Runs `Model.js` under `node`; every test skips with a note when `node` is missing.
use serde_json::{Value, json};
use std::process::Command;

/// The value `body` prints with `console.log(JSON.stringify(..))`, or None when `node` is not installed.
fn run(body: &str) -> Option<Value> {
    let model = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/Model.js")).unwrap().replace(".pragma library", "");
    let out = match Command::new("node").arg("-e").arg(format!("{model}\n{body}\n")).output() {
        Ok(out) => out,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            eprintln!("skipped: node is not installed");
            return None;
        }
        Err(e) => panic!("node: {e}"),
    };
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    Some(serde_json::from_slice(&out.stdout).unwrap())
}

fn expect(body: &str, want: Value) {
    if let Some(got) = run(body) {
        assert_eq!(got, want);
    }
}

#[test]
fn battery_icon_shows_full_only_at_100() {
    expect(r#"console.log(JSON.stringify({
        d95: batteryIcon(95, "Discharging") === DISCHARGE[8],
        d100: batteryIcon(100, "Discharging") === DISCHARGE[9],
        c95: batteryIcon(95, "Charging") === CHARGE[8],
        d15: batteryIcon(15, "Discharging") === DISCHARGE[0],
        d25: batteryIcon(25, "Discharging") === DISCHARGE[1],
        alert: batteryIcon(8, "Discharging") === ALERT_ICON,
        full: batteryIcon(97, "Full") === FULL_ICON,
        drain: batteryIcon(91, "Discharging", pluggedIn({ status: "Discharging", drainTo: 80, acOnline: 1 })) === CHARGE[8],
        idleAc: pluggedIn({ status: "Not charging", acOnline: 1 }),
        monitor: pluggedIn({ status: "Discharging", drainTo: 0, acOnline: 1 })
    }));"#, json!({"drain": true, "idleAc": true, "monitor": false, "d95": true, "d100": true, "c95": true, "d15": true, "d25": true, "alert": true, "full": true}));
}

#[test]
fn bar_percent_toggles_on_battery_too() {
    expect(r#"var on = { showOnBattery: true, showOnAc: false };
    console.log(JSON.stringify({
        battery: barPercentKey(true),
        ac: barPercentKey(false),
        shownOnBattery: showBarPercent(true, on),
        hiddenOnAc: showBarPercent(false, on),
        hiddenOnBattery: showBarPercent(true, { showOnBattery: false, showOnAc: false })
    }));"#, json!({"battery": "showPercentageOnBattery", "ac": "alwaysShowPercentage", "shownOnBattery": true, "hiddenOnAc": false, "hiddenOnBattery": false}));
}

#[test]
fn draw_value_discharging_charging_idle() {
    expect(r#"console.log(JSON.stringify({
        dis: drawValue({ status: "Discharging", watts: 12.3 }),
        chg: drawValue({ status: "Charging", watts: 20 }),
        idle: drawValue({ status: "Not charging", watts: 0 }),
        none: drawValue(null)
    }));"#, json!({"dis": "12.3 W", "chg": "20.0 W", "idle": "", "none": ""}));
}

#[test]
fn mode_label_carries_time() {
    expect(r#"console.log(JSON.stringify({
        bat: modeLabel({ present: true, status: "Discharging", minutes: 228, percent: 62 }),
        chg: modeLabel({ present: true, status: "Charging", minutes: 65, acOnline: 1, percent: 47 }),
        full: modeLabel({ present: true, status: "Full", acOnline: 1, percent: 100 }),
        hold: modeLabel({ present: true, status: "Not charging", acOnline: 1, percent: 80 }),
        est: modeLabel({ present: true, status: "Charging", minutes: 0, acOnline: 1, percent: 47 }),
        busPowered: modeLabel({ present: true, status: "Discharging", minutes: 294, acOnline: 1, percent: 100 })
    }));"#, json!({"bat": "DISCHARGING · 3h 48m REMAINING", "chg": "CHARGING · FULL IN 1h 05m", "full": "FULLY CHARGED", "hold": "PLUGGED IN · NOT CHARGING",
                  "est": "PLUGGED IN · CHARGING",
                  // A bus-powered USB-C monitor keeps ACAD online after the adapter is unplugged.
                  "busPowered": "DISCHARGING · 4h 54m REMAINING"}));
}

#[test]
fn mode_parts_split_state_and_time() {
    expect(r#"console.log(JSON.stringify([
        modeParts({ present: true, status: "Charging", minutes: 15, acOnline: 1, percent: 95 }),
        modeParts({ present: true, status: "Discharging", minutes: 272, percent: 92 }),
        modeParts({ present: true, status: "Full", acOnline: 1, percent: 100 })
    ]));"#, json!([{"state": "CHARGING", "time": "FULL IN 15m"}, {"state": "DISCHARGING", "time": "4h 32m REMAINING"}, {"state": "FULLY CHARGED", "time": ""}]));
}

#[test]
fn mode_parts_names_the_drain_to_the_charge_limit() {
    expect(r#"var drain = { present: true, status: "Discharging", minutes: 192, acOnline: 1, percent: 99, estimating: true, drainTo: 80 };
    console.log(JSON.stringify([
        modeParts(drain),
        modeParts(Object.assign({}, drain, { drainTo: 0 })),
        // The poll lags UPower, so a stale drainTo must not outlive the drain.
        modeParts({ present: true, status: "Not charging", acOnline: 1, percent: 80, drainTo: 80 }),
        drainTarget(drain),
        drainTarget({ status: "Not charging", drainTo: 80 })
    ]));"#, json!([{"state": "PLUGGED IN · DRAINING TO 80%", "time": ""}, {"state": "DISCHARGING", "time": "CALCULATING…"},
                  {"state": "PLUGGED IN · NOT CHARGING", "time": ""}, 80, 0]));
}

/// The EC smooths current_now (~8 s): 30 s after unplug a 28 W load first reads 9.9 W, so the first estimate was 431 min instead of ~150.
#[test]
fn mode_parts_calculating_while_reading_settles() {
    expect(r#"console.log(JSON.stringify([
        modeParts({ present: true, status: "Discharging", minutes: 431, percent: 92, estimating: true }),
        modeParts({ present: true, status: "Charging", minutes: 526, acOnline: 1, percent: 92, estimating: true }),
        modeParts({ present: true, status: "Discharging", minutes: 150, percent: 92, estimating: false })
    ]));"#, json!([{"state": "DISCHARGING", "time": "CALCULATING…"}, {"state": "CHARGING", "time": "CALCULATING…"}, {"state": "DISCHARGING", "time": "2h 30m REMAINING"}]));
}

#[test]
fn health_tier() {
    expect("console.log(JSON.stringify([healthTier(93), healthTier(80), healthTier(79), healthTier(60), healthTier(59), healthTier(0)]));",
           json!(["", "", "worn", "worn", "replace", ""]));
}

#[test]
fn charge_limit_label() {
    expect(r#"console.log(JSON.stringify({
        fw: chargeLimitLabel({ kind: "framework", tool: true, limit: 80 }, false),
        fwMissing: chargeLimitLabel({ kind: "framework", tool: false, limit: null }, false),
        boost: chargeLimitLabel({ kind: "framework", tool: true, limit: 80 }, true),
        off: chargeLimitLabel({ kind: "upower", health: false, policy: "80" }, false),
        range: chargeLimitLabel({ kind: "upower", health: true, policy: "75-80" }, false),
        auto: chargeLimitLabel({ kind: "upower", health: true, policy: "firmware" }, false),
        none: chargeLimitLabel(undefined, false)
    }));"#, json!({"fw": "80%", "fwMissing": "—", "boost": "100% (boost)", "off": "Off", "range": "80%", "auto": "Auto", "none": "—"}));
}

#[test]
fn usage_chart_without_tallies_is_unmeasured() {
    expect(r#"var u = usageChart(parseUsage("not json"), 1800000000);
    console.log(JSON.stringify({ n: u.columns.length, measured: u.measured, level: u.columns[23].level, used: u.used }));"#,
           json!({"n": 24, "measured": 0, "level": -1, "used": 0}));
}

#[test]
fn usage_chart_bridges_gaps_and_skips_used_while_plugged_in() {
    expect(r#"var now = 1800000000 - 1800000000 % 3600 + 120, h = now - now % 3600;
    var tallies = {};
    tallies[h - 3 * 3600] = { level: 80, used: 2, plugged: 0, screen: 3600 };
    tallies[h - 1 * 3600] = { level: 70, used: 9, plugged: 3600, screen: 900 };
    tallies[h] = { level: 69.5, used: 0.5, plugged: 600, screen: 5000 };
    var u = usageChart(tallies, now), c = u.columns;
    console.log(JSON.stringify({ first: c[20].level, bridged: c[21].level, bridgedMeasured: c[21].measured,
      change: c[23].change, used: u.used, screen: u.screen, measured: u.measured, plugged: c[23].plugged, start: c[23].start === h }));"#,
           json!({"first": 80, "bridged": 75, "bridgedMeasured": false, "change": -0.5, "used": 2.5, "screen": 3600 + 900 + 3600, "measured": 3, "plugged": 600, "start": true}));
}

#[test]
fn usage_hour_label_names_the_change() {
    let Some(got) = run(r#"console.log(JSON.stringify([
        usageHourLabel({ start: 0, level: 60, change: -2.04 }),
        usageHourLabel({ start: 0, level: 60, change: 12.4 }),
        usageHourLabel({ start: 0, level: -1, change: 0 })
    ]));"#) else { return };
    let got: Vec<String> = serde_json::from_value(got).unwrap();
    assert!(got[0].ends_with(" · used 2%") && got[1].ends_with(" · gained 12%") && !got[2].contains('·'), "{got:?}");
}

#[test]
fn holding_follows_the_charge_limit() {
    expect(r#"var ac = { present: true, acOnline: 1, percent: 78, watts: 0 };
    var at = function(o) { return Object.assign({}, ac, o); };
    console.log(JSON.stringify({
        pending: modeLabel(at({ status: "Not charging", limit: 80 })),
        noLimit: modeLabel(at({ status: "Not charging" })),
        fullShort: holding(at({ status: "Full", limit: 80 })),
        full: modeLabel(at({ status: "Not charging", percent: 100, limit: 80 })),
        zeroRate: holding(at({ status: "Charging", watts: 0.1, limit: 80 })),
        zeroRateNoLimit: holding(at({ status: "Charging", watts: 0.1 })),
        weakCharger: holding(at({ status: "Charging", watts: 0.1, percent: 50, limit: 80 })),
        aboveLimit: holding(at({ status: "Not charging", percent: 92, limit: 80 })),
        settling: holding(at({ status: "Charging", watts: 0, estimating: true, limit: 80 })),
        charging: holding(at({ status: "Charging", watts: 25, limit: 80 })),
        unplugged: holding(at({ status: "Not charging", acOnline: 0, limit: 80 })),
        draw: drawValue(at({ status: "Charging", watts: 0.1, limit: 80 })),
        limit: [chargeLimitPct({ kind: "framework", tool: true, limit: 80 }, false), chargeLimitPct({ kind: "framework", tool: true, limit: 80 }, true),
                chargeLimitPct({ kind: "upower", health: true, policy: "75-80" }, false), chargeLimitPct({ kind: "upower", health: true, policy: "firmware" }, false),
                chargeLimitPct({ kind: "framework", tool: true, limit: 100 }, false)]
    }));"#, json!({"pending": "HOLDING AT 80%", "noLimit": "PLUGGED IN · NOT CHARGING", "fullShort": true, "full": "FULLY CHARGED", "zeroRate": true,
                  "zeroRateNoLimit": false, "weakCharger": false, "aboveLimit": false, "settling": false,
                  "charging": false, "unplugged": false, "draw": "", "limit": [80, 0, 80, 0, 0]}));
}

#[test]
fn idle_labels_read_like_windows_and_macos() {
    expect("console.log(JSON.stringify([0, 60, 300, 150, 45, 3600, 7200, 5400].map(fmtIdleLong)));",
           json!(["Never", "1 minute", "5 minutes", "2 min 30 s", "45 seconds", "1 hour", "2 hours", "1 h 30 min"]));
}

#[test]
fn idle_saved_value_off_the_list_is_inserted_in_order() {
    expect(r#"var opts = idleOptions(IDLE_STOPS, 150);
    console.log(JSON.stringify({ values: opts.map(function(o) { return o.value; }), label: opts[3].label }));"#,
           json!({"values": ["0", "60", "120", "150", "180", "300", "600", "900", "1200", "1800"], "label": "2 min 30 s"}));
}

#[test]
fn idle_saved_stop_is_not_duplicated() {
    expect(r#"console.log(JSON.stringify({ n: idleOptions(HIBERNATE_STOPS, 3600).length, label: idleOptions(HIBERNATE_STOPS, 60)[1].label }));"#,
           json!({"n": 17, "label": "1 minute"}));
}

#[test]
fn saver_is_never_once_displays_go_off_first() {
    expect("console.log(JSON.stringify([effectiveSaver(60, 180), effectiveSaver(180, 180), effectiveSaver(300, 180), effectiveSaver(300, 0)]));", json!([60, 0, 0, 300]));
}

#[test]
fn saver_menu_offers_only_times_before_displays_off() {
    expect(r#"console.log(JSON.stringify({
        before: saverOptions(IDLE_STOPS, 300, 180).map(function(o) { return o.value; }),
        unlimited: saverOptions(IDLE_STOPS, 60, 0).length
    }));"#, json!({"before": ["0", "60", "120"], "unlimited": 9}));
}

const RESUME: &str = r#"function resumeFixture(over, installed) {
    var r = { settings: { triggers: ["wake"], awayMinutes: 30, everyHours: 4, omarchy: true, plugins: true, leanCtx: true,
        rulesync: true, skillsManager: true, t3code: "restart", restartShell: true, sessionRestore: true, script: "" },
      installed: { leanCtx: true, rulesync: true, skillsManager: true, t3code: true, hyprPersist: true },
      lastRun: null, lastError: null, needsSudo: true };
    Object.keys(over || {}).forEach(function(k) { r.settings[k] = over[k]; });
    Object.keys(installed || {}).forEach(function(k) { r.installed[k] = installed[k]; });
    return r;
  }
  function row(r, key) { return resumeRows(r).filter(function(x) { return x.key === key; })[0]; }
"#;

#[test]
fn resume_summary_text() {
    let body = format!(r#"{RESUME}console.log(JSON.stringify([
        resumeSummary(resumeFixture()),
        resumeSummary(resumeFixture({{ triggers: ["wake", "unlock"], omarchy: false, skillsManager: false }})),
        resumeSummary(resumeFixture({{ script: "/x.sh" }})),
        resumeSummary(resumeFixture({{ triggers: [] }})),
        resumeSummary(resumeFixture({{ omarchy: false, plugins: false, leanCtx: false, rulesync: false, skillsManager: false, t3code: "off" }})),
        resumeSummary(null)
    ]));"#);
    expect(&body, json!(["4 updates · on wake", "4 updates · on wake, unlock", "script · on wake", "Off", "0 updates · on wake", ""]));
}

#[test]
fn resume_rows_follow_conditions() {
    let body = format!(r#"{RESUME}
    function on(rows) {{ return rows.filter(function(x) {{ return x.enabled; }}).map(function(x) {{ return x.key; }}); }}
    var def = resumeFixture();
    var bare = resumeFixture({{}}, {{ leanCtx: false, rulesync: false, skillsManager: false, t3code: false, hyprPersist: false }});
    var noTrig = resumeRows(resumeFixture({{ triggers: [] }}));
    var script = resumeRows(resumeFixture({{ script: "/x.sh" }}));
    console.log(JSON.stringify({{
        hidden: ["leanCtx", "rulesync", "skillsManager", "t3code", "sessionRestore"].map(function(k) {{ return row(bare, k).visible; }}),
        shown: row(def, "leanCtx").visible && row(def, "sessionRestore").visible,
        awayWake: row(def, "awayMinutes").enabled,
        awayUnlock: row(resumeFixture({{ triggers: ["unlock"] }}), "awayMinutes").enabled,
        awayDisplays: row(resumeFixture({{ triggers: ["wake", "displays"] }}), "awayMinutes").enabled,
        lockedOn: [row(def, "rulesync").locked, row(def, "skillsManager").locked, row(def, "plugins").locked],
        lockedOff: [row(resumeFixture({{ omarchy: false }}), "rulesync").locked, row(resumeFixture({{ omarchy: false }}), "skillsManager").locked],
        shellOn: row(def, "restartShell").enabled,
        shellPlugins: row(resumeFixture({{ omarchy: false }}), "restartShell").enabled,
        shellOff: row(resumeFixture({{ omarchy: false, plugins: false }}), "restartShell").enabled,
        restoreRestart: row(def, "sessionRestore").enabled,
        restoreUpdate: row(resumeFixture({{ t3code: "update" }}), "sessionRestore").enabled,
        scriptOn: on(script),
        noTrigOn: on(noTrig),
        defOn: on(resumeRows(def)).length
    }}));"#);
    expect(&body, json!({
        "hidden": [false, false, false, false, false], "shown": true,
        "awayWake": false, "awayUnlock": true, "awayDisplays": true,
        "lockedOn": [true, true, false], "lockedOff": [false, false],
        "shellOn": true, "shellPlugins": true, "shellOff": false,
        "restoreRestart": true, "restoreUpdate": false,
        "scriptOn": ["wake", "displays", "unlock", "everyHours", "script"],
        "noTrigOn": ["wake", "displays", "unlock"],
        "defOn": 13
    }));
}

#[test]
fn resume_rows_carry_values_and_group_captions() {
    let body = format!(r#"{RESUME}console.log(JSON.stringify({{
        values: ["wake", "displays", "awayMinutes", "everyHours", "t3code", "script"].map(function(k) {{ return row(resumeFixture(), k).value; }}),
        kinds: resumeRows(resumeFixture()).map(function(x) {{ return x.kind; }}),
        next: [resumeTriggers(resumeFixture(), "unlock", true), resumeTriggers(resumeFixture(), "wake", false), resumeStep(row(resumeFixture(), "awayMinutes"), 1), resumeStep(row(resumeFixture(), "everyHours"), -1), resumeStep(row(resumeFixture({{ everyHours: 1 }}), "everyHours"), -1)]
    }}));"#);
    expect(&body, json!({
        "values": [true, false, 30, 4, "restart", ""],
        "kinds": ["switch", "switch", "switch", "spin", "spin", "switch", "switch", "switch", "switch", "switch", "seg", "switch", "switch", "text"],
        "next": ["wake,unlock", "", 35, 3, 1]
    }));
}

#[test]
fn resume_last_run_text() {
    let body = format!(r#"{RESUME}
    var now = Math.floor(Date.now() / 1000);
    console.log(JSON.stringify([
        resumeLast(resumeFixture()),
        resumeLast(Object.assign(resumeFixture(), {{ lastRun: now - 7200 }})),
        resumeLast(Object.assign(resumeFixture(), {{ lastRun: now - 60, lastError: "Omarchy: boom" }})),
        resumeLast(null)
    ]));"#);
    expect(&body, json!(["", "Last run 2h ago", "Last run failed · ~/.local/state/omarchy-power-hub/resume.log", ""]));
}

#[test]
fn wake_action_blanks_non_input_relights_and_wakes_real_user_returns() {
    let body = r#"console.log(JSON.stringify({
        autolockRelight: wakeAction("relight", false, true),
        autolockPulsed: wakeAction("wake", false, true),
        lockedResume: wakeAction("relight", true, true),
        unlockedSpurious: wakeAction("relight", false, false),
        lockedInput: wakeAction("wake", true, true),
        unlockedInput: wakeAction("wake", false, false),
        fingerprintUnlock: wakeAction("relight", true, false),
        unlockWithInput: wakeAction("wake", true, false)
    }));"#;
    expect(body, json!({
        "autolockRelight": "blank",
        "autolockPulsed": "blank",
        "lockedResume": "blank",
        "unlockedSpurious": "blank",
        "lockedInput": "wake",
        "unlockedInput": "wake",
        "fingerprintUnlock": "wake",
        "unlockWithInput": "wake"
    }));
}

#[test]
fn fans_tab_only_with_a_fan() {
    expect(r#"console.log(JSON.stringify([tabsFor({rpm: []}), tabsFor(undefined), tabsFor({rpm: [0]})].map(t => t.map(x => x.key).join())))"#,
        json!(["battery,power,sleep,tweaks", "battery,power,sleep,tweaks", "battery,power,sleep,fans,tweaks"]));
}
