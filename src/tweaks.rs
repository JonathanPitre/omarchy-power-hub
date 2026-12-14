use crate::config::{save_tweaks, saved_prefs, truthy};
use crate::state::{cpu_owned, energy_lock};
use crate::keyboard::LEVELS;
use crate::{charge::privileged, data::panel_power_savings, exec, hypr, paths};
use serde_json::{Map, Value, json};
use std::{fs, io, time::Duration};

const TRAVEL_OWNS_CPU: &str = "Turn off Travel mode before changing CPU settings";
const UNIT: &str = "omarchy-power-hub-tweaks.service";
/// Hyprland option and the Lua table that sets it, `{}` standing for the value.
const EFFECT_OPTIONS: [(&str, &str); 2] = [
    ("animations:enabled", "animations = { enabled = {} }"),
    ("decoration:shadow:enabled", "decoration = { shadow = { enabled = {} } }"),
];

/// The option's boolean as Hyprland prints it: text after the last `:` of the first line.
fn hypr_option(name: &str) -> Option<bool> {
    let reply = hypr::request(&format!("getoption {name}"))?;
    match reply.lines().next().unwrap_or("").rsplit(':').next()?.trim() {
        "true" | "1" => Some(true),
        "false" | "0" => Some(false),
        _ => None,
    }
}

/// Live state of a saving tweak, or None when this machine cannot do it.
pub fn tweak_on(key: &str) -> Option<bool> {
    if key == "abm" {
        return panel_power_savings();
    }
    let values: Option<Vec<bool>> = EFFECT_OPTIONS.iter().map(|(name, _)| hypr_option(name)).collect();
    values.map(|v| !v.contains(&true))
}

fn set_effects(on: bool) -> io::Result<String> {
    let mut prefs = saved_prefs();
    if on && prefs.get("effectsBefore").is_none() {
        let before: Map<String, Value> = EFFECT_OPTIONS.iter().map(|(name, _)| ((*name).into(), json!(hypr_option(name)))).collect();
        prefs["effectsBefore"] = Value::Object(before);
    }
    let before = if on { Value::Null } else { prefs.as_object_mut().and_then(|p| p.shift_remove("effectsBefore")).unwrap_or(Value::Null) };
    let mut errors = vec![];
    for (name, lua) in EFFECT_OPTIONS {
        let enabled = !on && before.get(name) != Some(&json!(false));
        if let Err(e) = hypr::eval_checked(&format!("hl.config({{ {} }})", lua.replace("{}", &enabled.to_string()))) {
            errors.push(if e.trim().is_empty() { format!("{name} could not be changed") } else { e.trim().into() });
        }
    }
    save_tweaks(&prefs)?;
    Ok(errors.join(" "))
}

/// The error to show, or an empty string. An Err is the tweaks file that could not be written.
pub fn set_tweak(key: &str, on: bool) -> io::Result<String> {
    if key == "effects" { set_effects(on) } else { Ok(privileged(&[key, if on { "on" } else { "off" }])) }
}

fn unit_dir() -> std::path::PathBuf {
    paths::home().join(".config/systemd/user")
}

fn unit_text() -> String {
    format!(
        "[Unit]\nDescription=Omarchy Power Hub device tweaks\n\n[Service]\nType=oneshot\nExecStart={} apply-tweaks\n\n[Install]\nWantedBy=default.target\n",
        paths::bin_dir().join("power-hub").display()
    )
}

/// `start` runs every pinned tweak now as well; a caller that just applied its own leaves it off.
pub(crate) fn write_unit(start: bool) -> io::Result<()> {
    if !start && fs::read(unit_dir().join(UNIT)).is_ok_and(|t| t == unit_text().as_bytes()) {
        return Ok(());
    }
    fs::create_dir_all(unit_dir())?;
    fs::write(unit_dir().join(UNIT), unit_text())?;
    let args: &[&str] = if start { &["systemctl", "--user", "enable", "--now", UNIT] } else { &["systemctl", "--user", "enable", UNIT] };
    exec::run(args, Duration::from_secs(8));
    Ok(())
}

/// Point an existing unit at this binary, as an update from an older version leaves it naming the removed ops.py.
/// Never creates a unit or enables one: a missing unit means no tweak was ever pinned.
pub fn refresh_unit() {
    let path = unit_dir().join(UNIT);
    let text = unit_text();
    if fs::read(&path).is_ok_and(|old| old != text.as_bytes()) && fs::write(&path, text).is_ok() {
        exec::run(&["systemctl", "--user", "daemon-reload"], Duration::from_secs(8));
    }
}

fn apply_unlocked(key: &str, on: bool, persist: bool) -> String {
    let err = match set_tweak(key, on) {
        Ok(err) => err,
        Err(e) => e.to_string(),
    };
    let mut prefs = saved_prefs();
    prefs[key] = json!(on);
    if persist {
        prefs[format!("{key}Pinned")] = json!(true);
    }
    let saved = save_tweaks(&prefs).and_then(|()| if persist { write_unit(true) } else { Ok(()) });
    saved.map_or_else(|e| e.to_string(), |()| err)
}

pub fn apply_tweak(key: &str, on: bool, persist: bool) -> String {
    if key != "turbo" {
        return apply_unlocked(key, on, persist);
    }
    let _lock = match energy_lock() {
        Ok(l) => l,
        Err(e) => return e.to_string(),
    };
    if cpu_owned() { TRAVEL_OWNS_CPU.into() } else { apply_unlocked(key, on, persist) }
}

pub fn apply_saved_tweaks() -> String {
    let prefs = saved_prefs();
    let owned = cpu_owned();
    let mut err = String::new();
    for key in ["wifi", "pcie", "usb", "audio", "abm", "effects", "turbo"] {
        if (key == "turbo" && owned) || !truthy(&prefs[format!("{key}Pinned")]) {
            continue;
        }
        let e = apply_tweak(key, truthy(&prefs[key]), false);
        if !e.is_empty() {
            err = e;
        }
    }
    if let Some(level) = prefs["powerButton"].as_str().filter(|_| truthy(&prefs["powerButtonPinned"])) {
        let e = crate::kblight::set_power_button(level);
        if !e.is_empty() {
            err = e;
        }
    }
    let e = crate::fans::apply_saved_curve();
    if !e.is_empty() {
        err = e;
    }
    if !owned && truthy(&prefs["eppPinned"]) && truthy(&prefs["epp"]) {
        let _lock = match energy_lock() {
            Ok(l) => l,
            Err(e) => return e.to_string(),
        };
        if let (false, Some(epp)) = (cpu_owned(), prefs["epp"].as_str()) {
            let e = privileged(&["epp", epp]);
            if !e.is_empty() {
                err = e;
            }
        }
    }
    err
}

fn save(prefs: &Value) -> String {
    save_tweaks(prefs).err().map(|e| e.to_string()).unwrap_or_default()
}

/// Forget a tweak's pin; every other key stays.
pub fn unpin(key: &str) -> String {
    let mut prefs = saved_prefs();
    if let Some(p) = prefs.as_object_mut() {
        p.shift_remove(&format!("{key}Pinned"));
    }
    save(&prefs)
}

/// The keyboard brightness mode: Auto follows the room, a level is set now and kept for the next wake.
pub fn keyboard(mode: &str) -> String {
    let level = LEVELS.iter().find(|l| l.0 == mode).map(|l| l.1);
    if (mode != "auto" && level.is_none()) || crate::keyboard::read().is_none() {
        return "The keyboard light cannot be set on this machine".into();
    }
    if level.is_some_and(|l| !crate::keyboard::write_level(l)) {
        return "The keyboard light could not be set".into();
    }
    let mut prefs = saved_prefs();
    if let Some(p) = prefs.as_object_mut() {
        p.shift_remove("daylight");
        p.shift_remove("keyboard");
    }
    match level {
        Some(l) => crate::kblight::replace_saved_level(l),
        None => prefs["keyboard"] = json!("auto"),
    }
    let err = save(&prefs);
    if level.is_none() && err.is_empty() {
        crate::keyboard::apply_auto();
    }
    err
}

/// The power button light level: applied now, saved, and reapplied at login.
pub fn power_button(level: &str) -> String {
    let err = crate::kblight::set_power_button(level);
    if !err.is_empty() {
        return err;
    }
    let mut prefs = saved_prefs();
    prefs["powerButton"] = json!(level);
    prefs["powerButtonPinned"] = json!(true);
    save_tweaks(&prefs).and_then(|()| write_unit(false)).map_or_else(|e| e.to_string(), |()| String::new())
}

pub fn cpu(which: &str, value: &str) -> String {
    let _lock = match energy_lock() {
        Ok(l) => l,
        Err(e) => return e.to_string(),
    };
    if cpu_owned() {
        return TRAVEL_OWNS_CPU.into();
    }
    let err = privileged(&[which, value]);
    if !err.is_empty() || which != "epp" {
        return err;
    }
    let mut prefs = saved_prefs();
    prefs["epp"] = json!(value);
    prefs["eppPinned"] = json!(true);
    save(&prefs)
}
