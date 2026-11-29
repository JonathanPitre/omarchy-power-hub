use crate::config::{self, truthy};
use crate::display::{awake, blanked, partly_lit, set_displays, sync_lights, with_state_lock};
use crate::monitor::py_str;
use crate::names::matches_set;
use crate::{charge, exec, hypr, paths, power};
use serde_json::Value;
use std::fs;
use std::time::{Duration, SystemTime};

/// A cursor older than this is from the last blank and would read as motion.
const CURSOR_FRESH: Duration = Duration::from_secs(5);
/// Saved monitor names outlive a slow blank or reconnect wait, so replugged heads are not misread as a wake.
const HEADS_FRESH: Duration = Duration::from_secs(30);

/// First readable `state` file under the ACPI lid directory; open when there is none.
pub fn lid_text() -> String {
    let dir = paths::root("/proc/acpi/button/lid");
    let mut names: Vec<_> = fs::read_dir(dir.as_path())
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
        .map(|e| e.path())
        .collect();
    names.sort();
    names
        .iter()
        .find_map(|p| fs::read(p.join("state")).ok())
        .map_or_else(|| "state:      open\n".into(), |b| String::from_utf8_lossy(&b).into_owned())
}

pub fn lid_is_open(text: &str) -> bool {
    let t = text.to_lowercase();
    !t.contains("closed") && t.contains("open")
}

/// The previous poll's state at cursor freshness (5 s) and head freshness (30 s); always stores the current state.
/// An empty monitor list during reconnect preserves the last non-empty head list so a slow probe does not lose it.
fn prev_poll(cursor: &str, heads: &[String]) -> (Option<Value>, Option<Value>) {
    let path = paths::plugin_run_dir().join("idle-wake.json");
    let age = fs::metadata(&path)
        .and_then(|m| m.modified())
        .ok()
        .map(|mtime| SystemTime::now().duration_since(mtime).unwrap_or_default());
    let parsed = age.and_then(|_| serde_json::from_str::<Value>(&fs::read_to_string(&path).ok()?).ok());
    let cursor_prev = parsed.as_ref().filter(|_| age.is_some_and(|a| a < CURSOR_FRESH)).cloned();
    let heads_prev = parsed.as_ref().filter(|_| age.is_some_and(|a| a < HEADS_FRESH)).cloned();
    let stored_heads = if heads.is_empty() {
        heads_prev
            .as_ref()
            .and_then(|p| p["heads"].as_array())
            .filter(|a| !a.is_empty())
            .cloned()
            .map_or_else(|| serde_json::json!(heads), Value::Array)
    } else {
        serde_json::json!(heads)
    };
    let _ = fs::create_dir_all(paths::plugin_run_dir());
    let _ = fs::write(&path, format!("{}\n", serde_json::json!({"cursor": cursor, "heads": stored_heads})));
    (cursor_prev, heads_prev)
}

fn device_names(devices: &Value, key: &str, keep: impl Fn(&str) -> bool) -> Vec<String> {
    devices[key]
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| if truthy(&row["name"]) { py_str(&row["name"]) } else { String::new() })
        .filter(|n| matches_set(n, |c| c.is_ascii_alphanumeric() || matches!(c, ':' | '.' | '_' | '-')) && keep(n))
        .collect()
}

fn set_enabled(names: &[String], enabled: bool, eval: fn(&str)) {
    for name in names {
        eval(&format!(r#"hl.device({{ name = "{name}", enabled = {enabled} }})"#));
    }
}

/// One `idle-wake-poll`: `closed`, `wake`, `relight`, `blank` or `hold`, with input devices enabled or not to match.
/// When `input_active` is `Some(false)`, monitors lighting up with no head change or cursor motion report `relight`
/// rather than `wake`, letting the service distinguish an auto-lock or lock-screen resume from a real user return.
pub fn poll(blanked: bool, input_active: Option<bool>) -> String {
    let cursor = hypr::cursor();
    let monitors = hypr::monitors();
    let devices = hypr::devices();
    let lid_text = lid_text();
    let lid_open = lid_is_open(&lid_text);
    let heads: Vec<String> = monitors.iter().map(|m| py_str(&m["name"])).collect();
    let (cursor_prev, heads_prev) = prev_poll(&cursor, &heads);
    let moved = cursor_prev.as_ref().is_some_and(|p| !p["cursor"].is_null() && p["cursor"] != Value::String(cursor));
    // A head coming or going relights the others and warps the cursor: blank again rather than wake.
    let replugged = blanked
        && !heads.is_empty()
        && heads_prev.as_ref().is_some_and(|p| p["heads"].is_array() && p["heads"] != serde_json::json!(heads));
    let result = if !lid_open {
        "closed"
    } else if !replugged && (moved || (blanked && awake(&monitors) && input_active != Some(false))) {
        "wake"
    } else if blanked && awake(&monitors) && !replugged && input_active == Some(false) {
        "relight"
    } else if blanked && (partly_lit(&monitors) || (replugged && awake(&monitors))) {
        "blank"
    } else {
        "hold"
    };
    set_inputs(&devices, result == "wake" || lid_open || !blanked, hypr::eval);
    result.into()
}

/// Enable or disable every mouse and every keyboard that is not a lid, power or video-bus switch.
pub fn set_inputs(devices: &Value, enabled: bool, eval: fn(&str)) {
    set_enabled(&device_names(devices, "mice", |_| true), enabled, eval);
    set_enabled(
        &device_names(devices, "keyboards", |n| {
            let n = n.strip_suffix('\n').unwrap_or(n);
            !(n.contains("video-bus") || n.contains("gpio-keys") || n == "power-button")
        }),
        enabled,
        eval,
    );
}

/// The active side's lid action; a config without one acts as `nothing`.
fn lid_action(cfg: &Value) -> &str {
    cfg[power::active_side(cfg)]["lid"].as_str().unwrap_or("nothing")
}

/// Lid switch closed. Inputs go off first so a bump cannot wake what is about to sleep.
/// Prints nothing and exits 0; when the display-state lock cannot be taken, `display-off` touches nothing.
pub fn lid_closed() {
    charge::helper_quiet(&["hid-wakeup", "off"]);
    set_inputs(&hypr::devices(), false, hypr::eval_slow);
    let cfg = config::load();
    let systemctl = |verb: &str| exec::run(&["systemctl", verb], Duration::from_secs(8)).0;
    crate::resume::lid_closed();
    match lid_action(&cfg) {
        "display-off" => {
            with_state_lock(|| {
                set_displays(true);
                sync_lights(true);
            });
        }
        "suspend" => {
            systemctl("suspend");
        }
        "hibernate" if systemctl("hibernate") != 0 => {
            systemctl("suspend");
        }
        _ => {}
    }
}

/// Lid switch opened. Inputs come back before the displays, so a failed display step never leaves them dead.
/// Prints nothing and exits 0; when the display-state lock cannot be taken, the displays stay as they are.
pub fn lid_opened() {
    charge::helper_quiet(&["hid-wakeup", "on"]);
    set_inputs(&hypr::devices(), true, hypr::eval_slow);
    // The lights stay in the lock, so a lid bounce cannot relight keys after a close.
    // Lit displays can still have blanked lights; this does nothing when none were saved.
    with_state_lock(|| {
        if blanked(&hypr::monitors_within(hypr::WRITE_WAIT)) {
            set_displays(false);
        }
        sync_lights(false);
    });
    crate::resume::lid_opened();
}

fn stay_awake() -> bool {
    paths::home().join(".local/state/omarchy/indicators/stay-awake").exists()
}

/// Omarchy's lock countdown honors idle inhibitors, so past one (see `saver_past_inhibitor`) the plugin keeps that
/// deadline itself. While Omarchy's own countdown runs it locks instead: `omarchy-system-lock` killing the saver
/// mid-cycle reads to Omarchy as the user returning and relights the displays.
pub fn idle_lock() {
    if stay_awake() {
        return;
    }
    let status = exec::run(&["omarchy-shell", "idle", "status"], Duration::from_secs(4)).1;
    if !serde_json::from_str::<Value>(&status).is_ok_and(|s| truthy(&s["timers"]["lock"])) {
        exec::run(&["omarchy-system-lock"], Duration::from_secs(8));
    }
}

/// Omarchy's idle timer honors Wayland idle inhibitors (a playing video in a
/// browser holds one), so it never starts the screensaver. Only step in then;
/// otherwise Omarchy launches it and a second launch would race the first.
pub fn saver_past_inhibitor() {
    let clients = hypr::request("j/clients").and_then(|r| serde_json::from_str::<Value>(&r).ok());
    let inhibited = clients.as_ref().and_then(Value::as_array).is_some_and(|c| c.iter().any(|c| truthy(&c["inhibitingIdle"])));
    if !inhibited || stay_awake() || exec::run(&["omarchy-shell", "lock", "isLocked"], Duration::from_secs(4)).1.trim() == "true" {
        return;
    }
    exec::run(&["omarchy-launch-screensaver"], Duration::from_secs(20));
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_config_without_a_lid_action_does_nothing() {
        assert_eq!(lid_action(&json!({})), "nothing");
        assert_eq!(lid_action(&json!({"ac": {"lid": 5}, "battery": {"lid": 5}})), "nothing");
    }

    #[test]
    fn lid_text_decides_open() {
        assert!(lid_is_open("state:      open\n") && !lid_is_open("state:      closed\n") && !lid_is_open("") && !lid_is_open("unknown"));
    }

    #[test]
    fn names_follow_python_str() {
        let names = [json!(5), json!(true), json!(false), json!(null), json!(""), json!(1.5), json!(["a"]), json!("a b"), json!("ok")];
        let d = json!({"mice": names.iter().map(|name| json!({ "name": name })).collect::<Vec<_>>()});
        assert_eq!(device_names(&d, "mice", |_| true), ["5", "True", "1.5", "ok"]);
    }
}
