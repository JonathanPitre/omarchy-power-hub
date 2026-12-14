//! Fan speeds and CPU temperature from hwmon, and a fixed fan duty on Framework laptops.
use crate::{charge, config, exec, kblight, paths, power, tweaks};
use serde_json::{Value, json};
use std::fs;
use std::path::{Path, PathBuf};

/// CPU temperature drivers: AMD, Intel, and the out-of-tree Zen one.
const CPU_SENSORS: [&str; 3] = ["k10temp", "coretemp", "zenpower"];

fn read_int(p: &Path) -> Option<i64> {
    fs::read_to_string(p).ok()?.trim().parse().ok()
}

/// The fixed duty in force. The run directory empties at boot, when the EC is back on its own curve.
fn duty_file() -> PathBuf {
    paths::plugin_run_dir().join("fan-duty")
}

fn saved_duty() -> Option<i64> {
    read_int(&duty_file()).filter(|n| (10..=100).contains(n))
}

fn control_available() -> bool {
    power::framework() && exec::on_path("framework_tool")
}

/// `framework_tool` with these flags: its output, or the error to show.
fn ec_out(flags: &[&str]) -> Result<String, String> {
    let tool = kblight::argv(&[&["framework_tool"], flags].concat());
    let helper = charge::helper_bin().or_else(|| Some(paths::ops_priv()).filter(|p| p.is_file()));
    let (code, out) = kblight::call(&tool, kblight::priv_argv(&tool, helper.as_deref()));
    if kblight::tool_ok(code, &out) { Ok(out) } else { Err(out.trim().to_string()) }
}

fn ec(flags: &[&str]) -> String {
    ec_out(flags).err().unwrap_or_default()
}

/// Each fan curve raises the temperatures where the fans start and reach full speed, in °C.
const CURVES: [(&str, i64); 3] = [("stock", 0), ("quiet", 6), ("silent", 12)];

/// `[sensor, fan_off, fan_max]` per `--thermalget` row that drives the fans. The battery's
/// thresholds protect the pack and stay as they are.
fn ramps(thermalget: &str) -> Vec<[i64; 3]> {
    thermalget.lines().filter(|l| !l.to_lowercase().contains("batt")).filter_map(|l| {
        let f: Vec<&str> = l.split_whitespace().collect();
        let n = |i: usize| f.get(i).and_then(|v| v.parse::<i64>().ok());
        Some([n(0)?, n(4)?, n(5)?])
    }).collect()
}

fn saved_curve(prefs: &serde_json::Value) -> &str {
    prefs["fanCurve"].as_str().filter(|c| CURVES.iter().any(|(n, _)| n == c)).unwrap_or("stock")
}

/// Shift the EC's own ramp: warn, high and halt stay as they are (`-1`). The stock ramp is read
/// once, while still stock, and kept, so every curve is set from it rather than from the last one.
pub fn set_curve(name: &str) -> String {
    let Some(&(_, shift)) = CURVES.iter().find(|(n, _)| *n == name) else { return "Fan curve is stock, quiet or silent".into() };
    if !control_available() {
        return "Fan curve cannot be set on this machine".into();
    }
    let mut prefs = config::saved_prefs();
    let stock: Vec<[i64; 3]> = match serde_json::from_value(prefs["fanBaseline"].clone()) {
        Ok(b) if !Vec::is_empty(&b) => b,
        _ if saved_curve(&prefs) != "stock" => return "The stock fan curve is unknown; power the laptop off and on".into(),
        _ => match ec_out(&["--thermalget"]).map(|t| ramps(&t)) {
            Ok(r) if !r.is_empty() => r,
            Ok(_) => return "No fan thresholds to shift".into(),
            Err(e) => return e,
        },
    };
    for [sensor, off, max] in &stock {
        let err = ec(&["--thermalset", &sensor.to_string(), "-1", "-1", "-1", &(off + shift).to_string(), &(max + shift).to_string()]);
        if !err.is_empty() {
            return err;
        }
    }
    prefs["fanBaseline"] = json!(stock);
    prefs["fanCurve"] = json!(name);
    let saved = config::save_tweaks(&prefs).and_then(|()| if name == "stock" { Ok(()) } else { tweaks::write_unit(false) });
    saved.err().map(|e| e.to_string()).unwrap_or_default()
}

/// A power-off puts the EC back on its stock ramp, so login sets the chosen curve again.
pub fn apply_saved_curve() -> String {
    match saved_curve(&config::saved_prefs()) {
        "stock" => String::new(),
        c => set_curve(c),
    }
}

/// `auto` hands the fans back to the EC; 10 to 100 holds them at that percent until auto or reboot.
pub fn set(duty: &str) -> String {
    if !control_available() {
        return "Fan speed cannot be set on this machine".into();
    }
    let err = match duty {
        "auto" => ec(&["--autofanctrl"]),
        n => match n.parse::<i64>() {
            Ok(n) if (10..=100).contains(&n) => ec(&["--fansetduty", &n.to_string()]),
            _ => return "Fan speed is auto or 10 to 100".into(),
        },
    };
    if err.is_empty() {
        let _ = match duty {
            "auto" => fs::remove_file(duty_file()),
            n => fs::create_dir_all(paths::plugin_run_dir()).and_then(|()| fs::write(duty_file(), n)),
        };
    }
    err
}

/// The EC's curve through sleep, so a fan held low never cooks a closed bag; the held duty again at wake.
pub fn sleep(off: bool) {
    if let Some(n) = saved_duty() {
        if off { ec(&["--autofanctrl"]) } else { ec(&["--fansetduty", &n.to_string()]) };
    }
}

/// `{"rpm": [..], "cpuTemp": °C or null, "control": bool, "duty": percent or null for auto, "curve": name}`. ACPI's fan only counts when no driver reports one,
/// since on laptops it repeats the embedded controller's fan 1.
pub fn status() -> Value {
    let mut hwmons: Vec<(String, std::path::PathBuf)> = fs::read_dir(paths::root("/sys/class/hwmon"))
        .map(|d| d.flatten().map(|e| e.path()).filter_map(|p| Some((fs::read_to_string(p.join("name")).ok()?.trim().to_string(), p))).collect())
        .unwrap_or_default();
    hwmons.sort_by(|a, b| a.1.cmp(&b.1));
    let rpm_of = |acpi: bool| -> Vec<i64> {
        hwmons.iter().filter(|(n, _)| (n == "acpi_fan") == acpi)
            .flat_map(|(_, p)| (1..=8).map_while(|i| read_int(&p.join(format!("fan{i}_input")))))
            .collect()
    };
    let rpm = Some(rpm_of(false)).filter(|v| !v.is_empty()).unwrap_or_else(|| rpm_of(true));
    let cpu_temp = hwmons.iter().filter(|(n, _)| CPU_SENSORS.contains(&n.as_str()))
        .find_map(|(_, p)| read_int(&p.join("temp1_input"))).map(|m| (m as f64 / 1000.0).round() as i64);
    json!({"rpm": rpm, "cpuTemp": cpu_temp, "control": control_available(), "duty": saved_duty(), "curve": saved_curve(&config::saved_prefs())})
}
