# Changelog

All notable changes to RAID Guardian are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [5.0.1] - 2026-12-08

### Fixed
- HPE Gen10 controllers (`smartpqi` driver) whose ESXi adapter description does not mention HPE were reported as needing `arcconf`, even with `ssacli` installed. "Hewlett Packard" descriptions are now recognised, and for a generic description either `ssacli` or `arcconf` counts as coverage.

## [5.0.0] - 2026-12-08

The "runs on any ESXi server" release. The script was rewritten around a strict parser per vendor plus a vendor-independent ESXi layer.

### Added
- **ESXi native layer (`esxcli`)**: device state, SMART health and temperature for every local disk, on any hardware, with no vendor tool installed.
- **Detection of unmonitored RAID controllers**: the storage adapter list is matched against known RAID drivers (`lsi_mr3`, `megaraid_sas`, `mpi3mr`, `nhpsa`, `hpsa`, `smartpqi`, `aacraid`). A RAID card without its vendor tool gives a WARN that names the tool to install.
- Support for more tool names and install paths: `hpssacli`, `hpacucli`, `perccli2`, `storcli2`, `/opt/lsi/perccli/perccli`, `/opt/pmc/arcconf` and a scan of `/opt`.
- HPE: every controller slot is checked (v4 only checked the first one), plus controller status, cache status and cache module temperature.
- MegaRAID: controller status, preserved cache, memory errors, foreign configuration, per-drive SMART alert and predictive failure count, drives without an enclosure (`/cX/sall`).
- Adaptec/Microchip: controller status, supercap / backup unit status, per-device SMART warnings.
- Alerts: Telegram, Discord and raw-JSON webhooks, `--test-alert`, `ALERT_ON_OK`. HTTP posts fall back from `curl` to Python to `wget`, because stock ESXi has no `curl` on older builds.
- Syslog output (`logger -t raidguardian`), so results reach vCenter and remote syslog.
- New options: `--quiet`, `--detect`, `--debug`, `--config`, `--no-color`, `--no-alert`.
- Separate temperature limits for controllers and for drives.
- `install/install.sh`: ESXi installer and uninstaller that puts the script on a datastore and keeps the cron job across reboots.
- `config/raidguardian.conf.example`, `docs/SUPPORTED-HARDWARE.md`, `docs/TROUBLESHOOTING.md`.
- MIT `LICENSE`.

### Changed
- Project layout: `src/`, `install/`, `config/`, `docs/`. The script moved from `raidguardian.sh` to `src/raidguardian.sh`.
- Status is now decided from the status column of each array and drive, not by searching the whole tool output for words.
- JSON output is richer (`tool`, `model`, `firmware`, drive counts, `issues[]`), temperatures are numbers or `null`, and all strings are escaped.
- The report lists the exact problems per controller and again in the summary.
- When both `perccli` and `storcli` are installed, `storcli` only runs if `perccli` found no controller, to avoid duplicate alerts.
- Exit code `3` is used for script errors (bad option or config), separate from WARN.
- Default drive limits are 50/60 C. The old 45/58 C limits were also applied to RAID controller chips, which normally run at 50 to 80 C. Controllers now have their own 85/100 C limits.

### Fixed
- **Healthy MegaRAID/PERC hosts always reported CRIT.** `storcli`/`perccli` print a legend under each table ("OfLn=OffLine", "UBad=Unconfigured Bad", "F=Foreign"), and v4 searched that text for "Offline", "Failed" and "Foreign".
- **Wrong drive counts on busybox.** `\s` is not supported by busybox `grep`/`awk` on ESXi, so several patterns never matched. All patterns now use POSIX classes.
- Adaptec enclosure devices were counted as disks and their temperature was reported as a drive temperature.
- A crashed or killed run left the lock directory behind and blocked every later run. Stale locks are now detected by PID and taken over.
- Webhook messages broke the JSON when the report contained quotes, backslashes or tabs.
- Battery text such as "Not Configured" or "Fully Charged" no longer raises an alarm.
- `ALERT_EMAIL` on a host without `mail`/`sendmail` now prints a clear warning and no longer fails silently.
- The README was a copy of the script header.

### Upgrade notes
- Update any cron job to the new path, or run `install/install.sh`.
- `TEMP_WARN_C` / `TEMP_CRIT_C` from a v4 config still work and now apply to drives only.

## [4.0] - earlier

- Multi-vendor edition: `ssacli`, `perccli`, `storcli`, `arcconf`.
- Controller and drive temperature thresholds, battery/cache health, drive summary.
- Optional webhook and email alerts, JSON output, log rotation, run lock.
