//! Fan speeds and CPU temperature from hwmon, and a fixed fan duty on Framework laptops.
use crate::{charge, exec, kblight, paths, power};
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

/// `framework_tool` with these flags, or the error to show.
fn ec(flags: &[&str]) -> String {
    let tool = kblight::argv(&[&["framework_tool"], flags].concat());
    let helper = charge::helper_bin().or_else(|| Some(paths::ops_priv()).filter(|p| p.is_file()));
    let (code, out) = kblight::call(&tool, kblight::priv_argv(&tool, helper.as_deref()));
    if kblight::tool_ok(code, &out) { String::new() } else { out.trim().to_string() }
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

/// `{"rpm": [..], "cpuTemp": °C or null, "control": bool, "duty": percent or null for auto}`. ACPI's fan only counts when no driver reports one,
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
    json!({"rpm": rpm, "cpuTemp": cpu_temp, "control": control_available(), "duty": saved_duty()})
}
