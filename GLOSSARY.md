# Omarchy Power Hub

A battery, power and sleep panel for the Omarchy bar, built for Framework laptops first.

## 📖 Language

**Panel**:
The popup the bar's battery icon opens.
_Avoid_: popup, window, menu

**Tab**:
One family of settings in the **Panel**, picked from the bar under the battery summary. Each **Section** belongs to exactly one.
_Avoid_: page, category, menu

**Fan speed**:
Auto lets the laptop's firmware pick fan speed from its temperatures. Manual holds every fan at one percent until Auto, sleep or reboot.
_Avoid_: fan mode, fan profile

**Fan curve**:
The temperatures where the firmware starts the fans and runs them at full speed. Stock is the laptop's own; Quiet and Silent move both later.
_Avoid_: fan profile, fan preset

**Section**:
A titled group of related controls on a **Tab** that folds and unfolds on its title, and stays as the user left it.
_Avoid_: card, block, group

**Travel mode**:
A temporary set of battery-saving changes that restores the user's own settings when it ends.
_Avoid_: battery saver, power saving mode
