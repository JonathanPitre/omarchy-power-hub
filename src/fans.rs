//! Fan speeds and CPU temperature from hwmon, for the panel's Fans tab.
use crate::paths;
use serde_json::{Value, json};
use std::fs;
use std::path::Path;

/// CPU temperature drivers: AMD, Intel, and the out-of-tree Zen one.
const CPU_SENSORS: [&str; 3] = ["k10temp", "coretemp", "zenpower"];

fn read_int(p: &Path) -> Option<i64> {
    fs::read_to_string(p).ok()?.trim().parse().ok()
}

/// `{"rpm": [..], "cpuTemp": °C or null}`. ACPI's fan only counts when no driver reports one,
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
    json!({"rpm": rpm, "cpuTemp": cpu_temp})
}
