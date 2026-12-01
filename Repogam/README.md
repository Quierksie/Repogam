# Repogam

<img src="logo.svg" width="96" alt="Repogam logo">

Your own Windows setup tool: debloat, trim startup, install apps, and set your looks.

## Run it

1. Unzip the folder somewhere permanent (like `Documents\Repogam`).
2. Double-click **Run Repogam.bat** and say Yes to the admin prompt.
3. Press **Create restore point** before your first Apply.

Nothing changes until you press an Apply / Save / Install button. Every change shows up in the log (and in `repogam.log`), so you can see exactly what it touched.

## Tabs

- **Tweaks:** telemetry, ads, Copilot/Recall, Bing, Widgets, junk apps, updates, background services. *Safe* ones are fine for everyone. *ADVANCED* ones have a trade-off written under them. **Undo selected** reverses them (except removed apps: get those back from the Store).
- **Startup:** everything that launches at login. Untick and save to stop it starting.
- **Install:** tick apps, press Install. A separate window opens so you can watch winget work.
- **Customize:** Windows look settings (ticked = on right now), plus buttons that open your customization tools' config files.
- **Save / Load profile:** saves every tick on every tab to a file in `profiles\`, so you can set up a fresh PC in one go.

## What it will never touch

Even if a data file asks for it, Repogam skips Defender, the firewall, Windows Update, the Microsoft Store, winget, Xbox/Game Pass, and anti-cheat (Vanguard, Easy Anti-Cheat, BattlEye, FACEIT). The list is near the top of `Repogam.ps1`.

## Add your own stuff (no coding needed)

Put your additions in the **`my`** folder, not `data`. Updates replace `data` but never touch `my`, so your additions stay.

- `my\tweaks.json`: your tweaks. Copy a block from `data\tweaks.json`, give it a new id, and change it. Using the SAME id as a built-in tweak replaces that one with yours.
- `my\apps.json`: your apps. Use the same category name to add to an existing category. Find an app's id with `winget search <name>`.
- `my\customize.json`: your look toggles and config-file buttons.

Action types you can use in tweaks:

| type | what it does | fields |
|---|---|---|
| `registry` | sets a registry value | `path`, `name`, `kind` (DWord/String/...), `value`, optional `undoValue` |
| `service` | changes when a service starts | `name`, `startup`, `undoStartup` (Disabled / Manual / Automatic / AutomaticDelayed) |
| `task` | turns a scheduled task off (undo turns it back on) | `taskPath`, `taskName` |
| `appx` | uninstalls a built-in app | `name` |
| `command` | runs a command | `run`, optional `undo` |

Every tweak (and some looks) can also have a `breaks` line: what stops working if you apply it. The app shows it in orange under the description. Fill it in for anything you add.

Restart Repogam after editing a data file.

## Updates (no re-downloading)

Repogam can update itself from GitHub:

1. Make a **public** GitHub repo (for example `Repogam`) and upload everything in this folder to it.
2. In `update.json`, set `"repo": "yourname/Repogam"`.
3. Each new version: bump the number in **both** `version.txt` and `$Version` at the top of `Repogam.ps1`, then upload the changed files to GitHub.

When Repogam starts (or you press **Check for updates**), it checks GitHub. If there's a newer version, it asks you, downloads it, swaps in the new files and restarts itself. It never touches `my`, `profiles`, `update.json` or your log. Your friend can use the same `update.json`, so they get every update too.

## Notes

- Use it from your own account (the one that's an admin). If you type a *different* admin's password at the prompt, the look settings get applied to that account instead of yours.
- If Windows blocks the script after downloading: right-click the zip > Properties > tick **Unblock**, then unzip again.
