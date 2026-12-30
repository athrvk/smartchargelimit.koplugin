# Smart charge limit for KOReader: a battery charge limit for Kindle

[![Downloads](https://img.shields.io/github/downloads/athrvk/smartchargelimit.koplugin/total?label=downloads&color=black)](https://github.com/athrvk/smartchargelimit.koplugin/releases)

**Protect your Kindle's battery: keep it between 40 % and 80 % while it sits on a charger, instead of at 100 % all day.**

A [KOReader](https://github.com/koreader/koreader) plugin for jailbroken Kindles. Works on **USB** and on **Qi / MagSafe** wireless charging stands, while you read and while other plugins run (the [Desk clock](https://github.com/athrvk/deskclock.koplugin) uses it).

<p align="center">
  <a href="https://github.com/athrvk/smartchargelimit.koplugin/releases/latest"><b>⬇ Download the latest release</b></a>
  &nbsp;·&nbsp; <a href="#install">Install in a minute</a>
  &nbsp;·&nbsp; <a href="#for-plugin-authors">API for plugin authors</a>
</p>

- On a charger, charging **pauses at 80 %** and **switches back on at 40 %**. Both levels can be changed.
- On a **Qi stand**, the Kindle's wireless receiver is switched off, so the charger idles with its light off. When charging resumes, the charger starts again by itself; no lifting.
- **Charge to 100 % once** goes to 100 % one time (for a trip, say), then the limit comes back by itself.
- A status line shows the battery level, the charger (USB, Qi or none) and whether charging is paused.

![The Smart charge limit menu: paused on a Qi stand at 67 %](docs/menu.png)

Tested on a Kindle Paperwhite 5 Signature Edition (firmware 5.19.2, KOReader 2026.07) on USB and on a MagSafe stand. Other Kindles with the same charger chip (bd71827) should work; on other devices the menu says it isn't supported and nothing is touched.

## Install

1. Download `smartchargelimit.koplugin-vX.Y.Z.zip` from the [latest release](https://github.com/athrvk/smartchargelimit.koplugin/releases/latest).
2. Unzip it into `koreader/plugins/` on your Kindle, so you get `koreader/plugins/smartchargelimit.koplugin/`. If you download the repository instead (**Code › Download ZIP**), rename the folder from `smartchargelimit.koplugin-main` to `smartchargelimit.koplugin`.
3. Restart KOReader.
4. Turn it on: **Settings (gear) → Device → Smart charge limit → Charge limit**.

The plugin is also tagged `koreader-plugin`, so you can find and install it with the community [AppStore plugin](https://github.com/omer-faruq/appstore.koplugin).

<img src="docs/device-menu.png" width="400" alt="Smart charge limit in KOReader's Device settings">

## How it behaves

- It checks the battery about **once a minute while KOReader is awake**, and right after you plug in or unplug.
- **While KOReader itself sleeps** (screensaver), no check runs. If the battery is at least 10 points above the lower level, the pause simply **holds through the sleep**: a sleeping Kindle uses so little power that it can't get near the lower level in one sleep. Closer to the lower level, charging is switched **back on** for the sleep, and the pause carries on after waking if the battery is still above the lower level.
  - So a Kindle paused on a Qi stand stays idle (light off) while asleep. Waking it doesn't restart charging either: that happens at the lower level. Use **Charge to 100 % once** if you need charge now.
  - On Qi the battery powers the sleeping Kindle, and nothing checks it until it wakes. A normal sleep uses about 2 mA (about 10 % in 3-4 days), but a Kindle left asleep on the stand for weeks, or one with a fault that drains it faster, can run flat. On USB this can't happen: the cable powers the Kindle while charging is paused.
- The Desk clock keeps the limit working while it deep-sleeps between minutes: it asks this plugin to check at every wake.
- **Hysteresis:** once paused, charging stays off until the battery is down to the lower level, even if you unplug and plug in again. Example: paused at 80 %, unplugged, read down to 65 %, plugged in again: it won't charge until 40 %. Use **Charge to 100 % once**, or turn the limit off, if you need charge now.

## Safety

The charger switches are the same ones Amazon's own software uses. The plugin is careful with them:

- **Qi:** it only ever switches the **wireless receiver** off. It never switches off battery charging alone while on Qi: the charger would keep powering an idle receiver, which drops the link and runs the chip hot.
- **A receiver that doesn't react:** after a Qi pause it checks that the charger really went quiet. If it didn't, it switches charging back on and turns the limit off until KOReader restarts.
- **Always back on:** exiting or restarting KOReader, turning the limit off, a crash and a reboot all switch charging back on. So does KOReader's own sleep near the lower level (see above).
  - A crash: a small watchdog in `/tmp` (running only while charging is paused) notices that KOReader is gone and switches charging on.
  - A reboot or a kernel panic: a state file in KOReader's settings folder tells the next start what to switch back on.
- **Amazon's thermal protection wins:** if Amazon's thermal code has cut charging (too hot), the plugin never switches it back on over that.
- **Someone else switched it on** (Amazon's battery service, or a different charger while paused): it pauses again at the next check.
- **No fighting:** if something else (such as Amazon's own heat protection) keeps switching charging back on, more than 3 times in 10 minutes, the plugin stops pausing, switches charging on and turns the limit off until KOReader restarts.
- **No safety net, no pause:** if the state file can't be written or the watchdog can't start, it doesn't pause, and turns the limit off until KOReader restarts. If the battery level can't be read, charging goes back on.

One limit: if the Qi receiver's thermal power limit already read 0 when charging was paused, a later thermal cut by Amazon on the receiver can't be told apart, and resuming switches the receiver back on. This needs the Kindle to overheat while it isn't charging, so it's unlikely.

Nothing runs at boot, nothing is installed outside the plugin folder (apart from the watchdog script and its pid file in `/tmp` while paused), and no setting of Amazon's is changed.

## Battery impact (measured)

One 5-minute reading, Kindle Paperwhite 5 SE on USB, charging paused at 65 %, KOReader awake. The figures come from the battery gauge (`bd71827_bat`).

| | Battery drain |
|---|---|
| Paused, on USB (this plugin) | **about 2–5 mA on average**; the charge dropped 1 mAh in 5 minutes |
| For comparison: KOReader awake, unplugged | about 12–33 mA |

- **Paused doesn't mean running on battery.** The charger still powers most of the Kindle, so the battery drifts down only slowly. Going from 60 % to 55 % (about 85 mAh) takes roughly a day of the Kindle being awake.
- **The plugin's own cost is close to nothing.** The safety watchdog used 0.08 s of CPU in about 13 minutes. The once-a-minute check only reads a few files.
- **Short spikes:** the current jumped to about 11–22 mA once a minute. They may be the check or other KOReader activity; this reading didn't separate the two.
- On a Qi stand, the receiver is off while paused, so the Kindle runs fully on battery. Expect the normal unplugged drain there (not measured yet).

## Moving from the Desk clock's charge limit

Desk clock 1.3.0 and older had their own charge limit, which only worked while the clock ran. Newer Desk clock versions use this plugin instead. On its first start this plugin takes over the Desk clock's old setting (on/off and the two levels).

## Moving from USB tablet's charge limit

USB tablet 0.4.0 and older had their own charge limit, which only worked during a tablet session. From [USB tablet 0.5.0](https://github.com/athrvk/usbtablet.koplugin/releases/tag/v0.5.0) it uses this plugin instead. Its old setting is not taken over, so turn the limit on here if you want it.

Update USB tablet to 0.5.0 or newer before you turn this plugin on. An older USB tablet with its limit on and this plugin would both switch charging.

## Plugins that use it

- [Desk clock](https://github.com/athrvk/deskclock.koplugin): a clock and pomodoro timer for a Kindle on a stand. It asks this plugin to check at every wake, so the limit keeps working while the clock deep-sleeps.
- [USB tablet](https://github.com/athrvk/usbtablet.koplugin) 0.5.0 or newer: uses your Kindle as a drawing tablet over USB. It asks this plugin to check when a session starts, and its Settings screen shows this plugin's state.

## For plugin authors

Other plugins can read the status, ask for a check, or keep charging on for a while. The API is a table in KOReader's `PluginShare`:

```lua
local sc = require("pluginshare").smartcharge
if sc and sc.api == 1 then
    sc.check("myplugin")
end
```

- **Absent** (`nil`) means the plugin isn't installed or is disabled.
- **Look it up at every use**, not once at load: don't rely on the order KOReader loads plugins in, so it may not exist yet when your plugin loads.
- **`api`** is the version number (1). A change that breaks callers gets a new number.
- Every function is **pcall-safe** (it never raises; on an internal error it logs and returns the fallback) and **cheap** (a few sysfs reads; writes only when something changes).

| Call | Returns | What it does |
|---|---|---|
| `sc.supported()` | `{ usb = bool, qi = bool }` | Which switches exist: the battery charge switch (needed for any limit) and the Qi receiver switch. |
| `sc.status()` | table, see below | The current state. Reads from the last check, so call `check()` first if you need fresh values. |
| `sc.check(reason)` | `true` while paused | Runs one decision step now. `reason` is a short string for the log. **Call it on every wake if your plugin deep-sleeps the Kindle itself** (`rtcwake` etc.): KOReader's timers don't run then. |
| `sc.hold(name)` | `true` | Keeps charging **on** while any holder exists. Switches it on at once if paused. `name` is your plugin's name. |
| `sc.release(name)` | `true` | Drops your hold. The limit applies again from the next check (a second or so). |

`status()` fields:

| Field | Meaning |
|---|---|
| `api` | 1 |
| `enabled` | the user turned the limit on |
| `active` | enabled, supported, and not turned off by the receiver check |
| `broken` | why the limit turned itself off this run: `"qi"` (the receiver didn't react), `"repause"` (charging kept coming back on), `"state"` (no crash safety net); else `nil` |
| `pct` | battery %, from the last check |
| `charging` | the battery is charging (or full), from the last check |
| `paused` | this plugin has charging paused now |
| `source` | `"usb"`, `"qi"` or `"none"`. While paused on Qi the receiver is off, so it still says `"qi"`. |
| `stop`, `resume` | the two levels (%) |
| `full_once` | "Charge to full once" is pending |
| `holds` | list of the names holding charging on |
| `reason` | why the last pause or resume happened (for the log) |

**Event:** after every pause or resume, the plugin broadcasts the KOReader event `ChargeLimitChanged` with the `status()` table as its argument (on the next UI tick):

```lua
function MyPlugin:onChargeLimitChanged(status)
    -- status.paused, status.pct, ...
end
```

**Do:**
- Call `check()` after your own deep sleep wakes the Kindle.
- Use `hold()` only when your plugin really needs charge (and `release()` when done, also on exit). A hold that's never released lasts until KOReader restarts.

**Don't:**
- Write to the charger files yourself while this plugin is installed: you would fight it.

## Tests (PC)

With LuaJIT (WSL / Linux), from the plugin folder:

```sh
sh tests/check_all.sh
```

It runs `tests/test_logic.lua` (the rules and the controller, with a fake Kindle), `tests/test_plugin.lua` (main.lua with stubbed KOReader and a fake sysfs), `tests/test_watchdog.sh` (the crash watchdog) and a compile check of every `.lua` file.

## Files

- `smartcharge_logic.lua`: the rules (pure, unit-tested).
- `smartcharge_hw.lua`: every sysfs read and write, the state file and the watchdog.
- `smartcharge_ctl.lua`: the controller (one per KOReader process).
- `main.lua`: KOReader glue: menu, timer, events, the API.

## Keywords

Kindle charge limit, Kindle battery limit, Kindle stop charging at 80 %, Kindle battery health, Kindle on a charging stand, Kindle Qi / MagSafe wireless charging, Kindle Paperwhite battery, KOReader battery plugin, KOReader plugin, jailbroken Kindle.

## License

AGPL-3.0, like KOReader. Not affiliated with Amazon or the KOReader project.
