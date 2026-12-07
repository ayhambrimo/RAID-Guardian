# RAID Guardian

**Hardware RAID and disk health monitoring for VMware ESXi, on any server.**

RAID Guardian is a single POSIX shell script. It runs directly in the ESXi shell (busybox `ash`, no bash, no Python, no agents), checks every RAID controller and disk it can find, and tells you when something needs attention through the exit code, a log file, syslog, a webhook, Telegram or email.

Developer: **Ayham Brimo**

---

## Why it works on every server

It checks in two layers:

| Layer | What it uses | What it sees |
|-------|--------------|--------------|
| **1. Vendor RAID tools** | `ssacli`, `perccli`, `storcli`, `arcconf` (auto-detected) | Arrays / virtual drives, every physical disk behind the controller, rebuilds, predictive failures, cache battery / supercap, controller and disk temperatures |
| **2. ESXi native** | `esxcli` (built into every ESXi host) | State of every local disk and logical volume, SMART health and temperature, and RAID controllers that have **no** vendor tool installed |

So a host with the vendor tool gets the deep check, and a host without it (whitebox, HBA, AHCI, NVMe, vSAN node, unknown brand) still gets checked through `esxcli`, and you are told exactly which tool to install for full coverage.

## Supported hardware

| Vendor / family | Controllers | Tool |
|---|---|---|
| **HPE** | Smart Array P/E-series (Gen8, Gen9), SR Gen10/Gen10+/Gen11, Smart HBA | `ssacli` (also `hpssacli`, `hpacucli`) |
| **Dell** | PERC H3xx / H7xx / H8xx / H9xx, PERC 11 and 12 | `perccli`, `perccli64`, `perccli2` |
| **Broadcom / LSI / Avago** | MegaRAID 92xx, 93xx, 94xx, 95xx, 96xx | `storcli`, `storcli64`, `storcli2` |
| **Lenovo, Cisco UCS, Fujitsu, Supermicro, Intel, Inspur, Huawei** | Any MegaRAID-based OEM card (ThinkSystem RAID 530/730/930/940, UCS 12G/24G RAID, PRAID, AOC-S3xxx, RMS3 ...) | `storcli` |
| **Microchip / Adaptec / Microsemi** | Series 6/7/8, SmartRAID 31xx/32xx, SmartHBA | `arcconf` |
| **Everything else** | AHCI/SATA, NVMe, SAS HBAs in IT mode, software/vSAN hosts | `esxcli` (built in) |

Target ESXi versions: 6.5, 6.7, 7.0 and 8.0, which share the busybox `ash` shell and the `esxcli storage core` commands this script relies on. The script is verified with busybox `ash` against recorded vendor-tool output. See [docs/SUPPORTED-HARDWARE.md](docs/SUPPORTED-HARDWARE.md) for details and limits.

## Quick start

On your workstation:

```sh
git clone https://github.com/ayhambrimo/RAID-Guardian.git
scp -r RAID-Guardian root@esxi-host:/tmp/
```

On the ESXi host (SSH enabled):

```sh
cd /tmp/RAID-Guardian
sh install/install.sh
```

The installer copies the script to a datastore (ESXi keeps `/` in RAM, a datastore survives reboots), creates a config file, adds a cron job every 30 minutes and a boot hook that restores the cron job after a reboot. Then it prints what hardware it detected.

Just want to try it without installing anything?

```sh
sh src/raidguardian.sh
```

## Usage

```text
sh raidguardian.sh [options]

  (no options)      Full human-readable report
  --json            Machine-readable JSON report
  --quiet           No output; only exit code, log, syslog and alerts
  --detect          Show which tools/controllers were detected and exit
  --config FILE     Use this config file
  --no-color        Disable colors
  --no-alert        Do not send alerts this run
  --test-alert      Send a test alert to every configured channel and exit
  --debug           Save every raw tool output under /tmp for bug reports
  --version / --help
```

| Exit code | Meaning |
|---|---|
| `0` | OK, everything healthy |
| `1` | WARN: degraded but working (rebuild, predictive failure, high temperature, RAID card with no tool installed) |
| `2` | CRIT: failed or offline drive/array, failed cache battery, critical temperature |
| `3` | The script itself could not run (bad option, bad config) |

The exit codes follow the Nagios convention, so the script can be used as a check for Nagios, Icinga, Zabbix, PRTG or Checkmk as is.

### Example output

```text
==============================================================
 RAID Guardian v5.0.0
 Host       : esx01.example.local
 Date       : 2026-12-08 01:20:11
 Temp Limits: controller WARN>=85C CRIT>=100C | drive WARN>=50C CRIT>=60C
==============================================================

--- Broadcom MegaRAID MegaRAID 9460-8i - Controller 0 (storcli) ---
 Firmware       : 51.26.0-5207
 Controller     : Optimal
 Controller Temp: 52C
 Battery/CV     : Optimal
 Virtual Drives :
   VD 0/0 RAID1 Optimal [OK]
   VD 1/1 RAID5 Degraded [WARN]
 Physical Drives: 6 total, 5 healthy, 1 need attention
 Max Drive Temp : 35C
 Problems:
   - WARN: Virtual drive 1/1 (RAID5): Degraded
   - CRIT: Physical drive 252:3: Offline
 Result         : [CRIT]

==============================================================
 Overall Status: [CRIT]
   - WARN: Broadcom MegaRAID c0: Virtual drive 1/1 (RAID5): Degraded
   - CRIT: Broadcom MegaRAID c0: Physical drive 252:3: Offline
==============================================================
```

## Configuration

Everything is optional. The config file is plain `NAME=value` and is searched in this order: `--config FILE`, `$RAIDGUARDIAN_CONF`, `raidguardian.conf` next to the script, `/etc/raidguardian.conf`. See [config/raidguardian.conf.example](config/raidguardian.conf.example) for every option.

| Option | Default | Purpose |
|---|---|---|
| `CTRL_TEMP_WARN_C` / `CTRL_TEMP_CRIT_C` | 85 / 100 | RAID controller and cache module temperature limits |
| `DRIVE_TEMP_WARN_C` / `DRIVE_TEMP_CRIT_C` | 50 / 60 | Disk temperature limits |
| `ENABLE_ESXCLI` | 1 | ESXi native checks |
| `ESXCLI_SMART` | 1 | Read SMART through esxcli |
| `CHECK_REMOTE_LUNS` | 0 | Also check SAN / iSCSI / FC devices |
| `WARN_UNMONITORED_RAID` | 1 | Warn when a RAID card has no vendor tool installed |
| `ALERT_WEBHOOK_URL`, `ALERT_WEBHOOK_FORMAT` | empty, `slack` | Slack, Teams, Mattermost, Discord or raw JSON webhook |
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` | empty | Telegram alerts |
| `ALERT_EMAIL` | empty | Email, only where `mail`/`sendmail` exists (not on stock ESXi) |
| `ALERT_ON_OK` | 0 | Also send a message when everything is healthy |
| `SYSLOG` | 1 | Write results to syslog (vCenter, remote syslog) |
| `LOG_FILE`, `MAX_LOG_LINES` | `/var/log/raidguardian.log`, 2000 | Local log with automatic trimming |
| `SSACLI_BIN`, `PERCCLI_BIN`, `STORCLI_BIN`, `ARCCONF_BIN` | auto | Force a tool path, or `none` to disable it |

### Alerts from ESXi

ESXi blocks outbound HTTP by default. To let webhooks and Telegram through:

```sh
esxcli network firewall ruleset set -e true -r httpClient
```

Then run `sh raidguardian.sh --test-alert`. The script sends with `curl` when present and falls back to the Python and `wget` that ship with ESXi.

## Project layout

```text
RAID-Guardian/
├── src/raidguardian.sh               the monitor (single file, POSIX sh)
├── install/install.sh                ESXi installer / uninstaller
├── config/raidguardian.conf.example  every option, documented
├── docs/
│   ├── SUPPORTED-HARDWARE.md         controllers, tools, where to get them
│   └── TROUBLESHOOTING.md            common problems and fixes
├── CHANGELOG.md
└── README.md
```

## Uninstall

```sh
sh install/install.sh --uninstall
```

## Troubleshooting

Start with `sh raidguardian.sh --detect`. It lists every storage adapter, which tool it needs and whether that tool is installed. More in [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Changelog

See [CHANGELOG.md](CHANGELOG.md).

---

## بالعربي

**RAID Guardian** سكربت واحد يشتغل مباشرة على ESXi ويراقب صحة الـ RAID والأقراص على أي سيرفر.

- إذا أداة الشركة موجودة (`ssacli` لـ HPE، `perccli` لـ Dell، `storcli` لـ Broadcom/Lenovo/Cisco/Supermicro، `arcconf` لـ Adaptec) يعمل فحصاً كاملاً: المصفوفات، كل قرص، البطارية، الحرارة.
- إذا ما في أي أداة، يفحص عن طريق `esxcli` الموجود في كل ESXi، ويخبرك أي أداة تنزّل للفحص الكامل.

التثبيت: انسخ المجلد على السيرفر ثم `sh install/install.sh`. للتجربة بدون تثبيت: `sh src/raidguardian.sh`.
