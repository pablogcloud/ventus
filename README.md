<p align="center">
  <img src="docs/images/hero.png" alt="Ventus — fan control and thermal monitoring for Apple Silicon Macs" width="100%">
</p>

# Ventus

A native macOS menu-bar fan controller and thermal monitor for Apple Silicon.

Ventus reads your Mac's real die sensors, shows them as a live heat map of your
actual chip, and — on Macs that have fans — drives those fans from temperature
curves you can edit directly. Fanless Macs (MacBook Air) run in monitor-only
mode: Ventus will never attempt hardware control there.

- **Menu bar** — CPU and GPU temperature at a glance, in two compact lines.
- **Authorize once** — enable fan control a single time, then switch profiles
  and edit curves freely. No confirmation dialog on every action.
- **Real die map** — the schematic is built from *your* chip: core counts and
  GPU size come from the hardware. A tile can share or average sensor readings.
- **Curve editor** — drag points, click to add, double-click to remove.
  Quiet / Balanced / Performance are all editable.
- **Safety first** — see below. It writes to your fans, so this is the part
  worth reading.

Requires **macOS 14+** on **Apple Silicon**.

---

## What it looks like

Everything below is the running interface — rendered from the app's own views
against sample telemetry, so the numbers are representative rather than one
machine's afternoon.

<p align="center">
  <img src="docs/images/menu-bar.png" alt="The Ventus menu-bar panel: profile switcher, per-fan RPM, and what is currently driving the fans" width="620">
</p>

**The menu bar.** Both fan speeds, which profile is running, and what is setting
the target — without opening anything.

<p align="center">
  <img src="docs/images/dashboard.png" alt="Dashboard: a die heat map of the detected chip, CPU and GPU gauges, package power, thermal history and fan speeds" width="820">
</p>

**The die map is built from your chip.** Core counts and GPU size come from the
hardware, so an M4 Pro draws its own layout — and every tile is a real sensor,
not a decoration. Blocks with no sensor (the Neural Engine, here) say so rather
than inventing a number.

<p align="center">
  <img src="docs/images/curves.png" alt="Curve editor: a temperature-to-RPM curve with draggable points, hysteresis band, and per-sensor input mix sliders" width="820">
</p>

**Curves are editable, including the ones you did not pick.** Drag points, click
the plot to add, double-click to remove. The shaded band is the ramp-down
hysteresis window and the marker tracks the live workload, so you can see where
your machine actually sits on the curve you are drawing.

<p align="center">
  <img src="docs/images/rules.png" alt="Profiles and rules: an Automatic mode showing the winning rule, four profile cards, and a reorderable rule list" width="820">
</p>

**Rules pick the profile for you.** Game detected, a time window, an app
running, battery or AC, lid closed, external display — first match from the top
wins. Choosing a profile by hand suspends them until you press Automatic. The
game threshold is scaled to the detected chip, since GPU watts mean nothing
without knowing how big the GPU is.

---

## Why it needs root, and why you can trust it

Fan control means writing to the System Management Controller. That requires a
privileged helper, so Ventus ships a small root daemon (`ventusd`) and a
menu-bar app that talks to it over XPC. Fan readings and settings stay on your
Mac. The app can request the latest version from iventus.app. To disable that
request, turn off **Check for updates** in the menu-bar panel.

- **Observe by default.** At startup the service checks for fans and attempts
  to release any previous forced mode. It starts in observe mode.
- **Manual control.** Choose a profile in the menu bar to enable control.
  The built-in curves use temperature. You can add a power curve in the
  configuration file. Rules can choose a profile when you select Automatic.
- **Return to Apple control.** Select **Auto** in the menu bar or run
  `ventusctl disarm`. Quitting the app leaves the background service running.
  The service checks the mode of each known fan. It reports a recovery state
  and retries if it cannot confirm the release.
- **Thermal override.** While armed, a reading of 95 °C or more or a critical
  system thermal state requests maximum speed on every known fan.
- **Watchdog.** An independent timer requests Apple control if the loop stalls.
  On a sustained stall the service attempts an emergency release and exits
  so launchd can restart it. Its clock excludes time asleep.
- **Sleep and wake.** The service blocks new commands during sleep. It requires
  fresh temperature readings before resuming control.
- **Missing readings.** A missing speed reading or sustained loss of critical
  temperature groups triggers a return to Apple control. Thermal overrides
  take priority during sensor recovery.
- **Bounded targets.** The service checks each fan's hardware minimum and maximum.

The armed control path has been through an adversarial safety audit, and
changes to it are reviewed by a second model before release. That is not a
guarantee — see the disclaimer in [LICENSE.md](LICENSE.md) — but the reasoning
is in the commit history if you want to check it.

---

## Install

### Signed build (recommended)

Visit **[iventus.app](https://iventus.app)** for the signed installer.
The optional update check shows a link when a new version is available.
You choose when to download and run the installer.

### Build it yourself

Everything you need is in this repository.

```bash
git clone https://github.com/pablogcloud/ventus.git
cd ventus
swift build -c release            # build
bash scripts/make-app.sh          # assemble Ventus.app into ./build
cp -R build/Ventus.app ~/Applications/
sudo bash scripts/install.sh      # install + start the root daemon
open ~/Applications/Ventus.app
```

To unload and remove the background service while preserving your settings, run

```bash
sudo bash scripts/uninstall.sh
```

Remove the application separately. The self-built app is ad-hoc signed, so
you may need to allow it on first launch.

### Command line

`ventusctl` is built alongside the app and is useful for scripting or checking
state:

```bash
.build/release/ventusctl status              # sensors, fans, mode
.build/release/ventusctl profile performance
.build/release/ventusctl arm                 # enable hardware control
.build/release/ventusctl disarm              # back to Apple auto
```

---

## Support development

Ventus is built and maintained by one person. If it is useful to you and you
built it from source rather than buying a licence, a contribution genuinely
helps — and is never required.

- **[Ko-fi](https://ko-fi.com/pablogv)** — one-off or monthly, no account
  needed to donate.
- **GitHub Sponsors** — use the ❤️ Sponsor button at the top of this page.

Reporting a good bug is worth just as much. Sensor layouts differ across chips,
and reports from Macs other than an M2 Max are especially valuable.

---

## Licence

Ventus is **source-available** under the
[Functional Source License 1.1 with an Apache 2.0 future licence](LICENSE.md).

In short: read it, build it, run it, modify it, use it at work — but do not
sell it or ship something that competes with it. Two years after each release,
that version becomes plain Apache 2.0. The name and logo are not licensed;
forks must use a different name.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Bug reports from unusual hardware are
the most useful thing you can send.
