//! Fan speeds and CPU temperature from hwmon, and a fixed fan duty through the Framework EC or hwmon PWM.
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

/// GPU drivers keep their own fan: Manual holds the machine's fans.
const GPU_DRIVERS: [&str; 3] = ["amdgpu", "nouveau", "radeon"];

/// The original `pwmN_enable` of each output Manual took, as `hwmonN i mode` lines, to give back.
fn modes_file() -> PathBuf {
    paths::plugin_run_dir().join("fan-modes")
}

/// Who sets fan speed: a Framework laptop's EC, the kernel's PWM outputs, or nobody.
enum Control {
    Ec,
    Pwm(Vec<(String, u32)>),
    None,
}

fn ec_available() -> bool {
    power::framework() && exec::on_path("framework_tool")
}

fn control() -> Control {
    if ec_available() {
        return Control::Ec;
    }
    let outputs: Vec<(String, u32)> = hwmons().into_iter().filter(|(n, _)| !GPU_DRIVERS.contains(&n.as_str())).flat_map(|(_, p)| {
        let dir = p.file_name().map(|f| f.to_string_lossy().into_owned()).unwrap_or_default();
        (1..=8).filter(move |i| p.join(format!("pwm{i}")).is_file() && p.join(format!("pwm{i}_enable")).is_file()).map(move |i| (dir.clone(), i))
    }).collect();
    if outputs.is_empty() { Control::None } else { Control::Pwm(outputs) }
}

/// Every output at `percent`, saving how each was driven the first time.
fn pwm_hold(outputs: &[(String, u32)], percent: i64) -> String {
    if !modes_file().exists() {
        let modes: String = outputs.iter().filter_map(|(h, i)| {
            read_int(&paths::root(&format!("/sys/class/hwmon/{h}/pwm{i}_enable"))).map(|m| format!("{h} {i} {m}\n"))
        }).collect();
        if let Err(e) = fs::create_dir_all(paths::plugin_run_dir()).and_then(|()| fs::write(modes_file(), modes)) {
            return e.to_string();
        }
    }
    outputs.iter().map(|(h, i)| charge::privileged(&["pwm", h, &i.to_string(), &percent.to_string()])).find(|e| !e.is_empty()).unwrap_or_default()
}

/// Each output back to how it was driven before Manual.
fn pwm_release() -> String {
    let modes = fs::read_to_string(modes_file()).unwrap_or_default();
    modes.lines().map(|l| charge::privileged(&[&["pwm-mode"], &l.split_whitespace().collect::<Vec<_>>()[..]].concat())).find(|e| !e.is_empty()).unwrap_or_default()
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
    if !ec_available() {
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

/// `auto` hands the fans back to the firmware; 10 to 100 holds them at that percent until auto or reboot.
pub fn set(duty: &str) -> String {
    let percent = match duty {
        "auto" => None,
        n => match n.parse::<i64>() {
            Ok(n) if (10..=100).contains(&n) => Some(n),
            _ => return "Fan speed is auto or 10 to 100".into(),
        },
    };
    let err = match (control(), percent) {
        (Control::None, _) => return "Fan speed cannot be set on this machine".into(),
        (Control::Ec, None) => ec(&["--autofanctrl"]),
        (Control::Ec, Some(n)) => ec(&["--fansetduty", &n.to_string()]),
        (Control::Pwm(_), None) => pwm_release(),
        (Control::Pwm(outputs), Some(n)) => pwm_hold(&outputs, n),
    };
    if !err.is_empty() && percent.is_some() {
        // A fan half switched to manual is worse than the firmware's own control.
        set("auto");
        return err;
    }
    if err.is_empty() {
        let _ = match percent {
            None => fs::remove_file(duty_file()).and_then(|()| fs::remove_file(modes_file()).or(Ok(()))),
            Some(n) => fs::create_dir_all(paths::plugin_run_dir()).and_then(|()| fs::write(duty_file(), n.to_string())),
        };
    }
    err
}

/// The EC's curve through sleep, so a fan held low never cooks a closed bag; the held duty again at wake.
pub fn sleep(off: bool) {
    if let Some(n) = saved_duty() {
        match (control(), off) {
            (Control::Ec, true) => ec(&["--autofanctrl"]),
            (Control::Ec, false) => ec(&["--fansetduty", &n.to_string()]),
            (Control::Pwm(_), true) => pwm_release(),
            (Control::Pwm(outputs), false) => pwm_hold(&outputs, n),
            (Control::None, _) => String::new(),
        };
    }
}

/// `{"rpm": [..], "cpuTemp": °C or null, "control": bool, "duty": percent or null for auto, "curve": name or null off the EC}`. ACPI's fan only counts when no driver reports one,
/// since on laptops it repeats the embedded controller's fan 1.
pub fn status() -> Value {
    let hwmons = hwmons();
    let rpm_of = |acpi: bool| -> Vec<i64> {
        hwmons.iter().filter(|(n, _)| (n == "acpi_fan") == acpi)
            .flat_map(|(_, p)| (1..=8).map_while(|i| read_int(&p.join(format!("fan{i}_input")))))
            .collect()
    };
    let rpm = Some(rpm_of(false)).filter(|v| !v.is_empty()).unwrap_or_else(|| rpm_of(true));
    let cpu_temp = hwmons.iter().filter(|(n, _)| CPU_SENSORS.contains(&n.as_str()))
        .find_map(|(_, p)| read_int(&p.join("temp1_input"))).map(|m| (m as f64 / 1000.0).round() as i64);
    let control = control();
    let curve = matches!(control, Control::Ec).then(|| saved_curve(&config::saved_prefs()).to_string());
    json!({"rpm": rpm, "cpuTemp": cpu_temp, "control": !matches!(control, Control::None), "duty": saved_duty(), "curve": curve})
}

/// `(driver name, dir)` of every hwmon device, in path order.
fn hwmons() -> Vec<(String, PathBuf)> {
    let mut hwmons: Vec<(String, PathBuf)> = fs::read_dir(paths::root("/sys/class/hwmon"))
        .map(|d| d.flatten().map(|e| e.path()).filter_map(|p| Some((fs::read_to_string(p.join("name")).ok()?.trim().to_string(), p))).collect())
        .unwrap_or_default();
    hwmons.sort_by(|a, b| a.1.cmp(&b.1));
    hwmons
}
