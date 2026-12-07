# Troubleshooting

First step for any problem:

```sh
sh raidguardian.sh --detect
```

## "No supported RAID tool found"

You are not on ESXi and no vendor tool is installed, or the tool is in an unusual place. Set its path in the config file, for example `STORCLI_BIN="/custom/path/storcli64"`.

## "vmhbaX is a RAID controller but its array health cannot be read"

The host has a RAID card and the matching vendor tool is not installed. The message names the tool. See [SUPPORTED-HARDWARE.md](SUPPORTED-HARDWARE.md) for where to get it. If you accept monitoring only at the ESXi level, set `WARN_UNMONITORED_RAID=0`.

## The tool is installed but the report says it "could not query controller"

- The tool version is too old for the controller firmware, or the reverse. Install the version your server vendor lists for your ESXi release.
- On ESXi 7.0 and later, `storcli`/`perccli` need the `lsi_mr3` native driver. Check with `esxcli storage core adapter list`.
- Run the tool by hand, for example `/opt/lsi/storcli/storcli /c0 show`, and read its own error.

## Webhook or Telegram alerts do not arrive

```sh
esxcli network firewall ruleset set -e true -r httpClient
sh raidguardian.sh --test-alert
```

Also check DNS on the host (`nslookup api.telegram.org`) and any proxy between the management network and the internet.

## Email alerts do not arrive

Stock ESXi has no `mail` or `sendmail`. Use a webhook or Telegram, or run the script with `--json` from a monitoring server over SSH and let that server send the email.

## The cron job disappears after a reboot

`install/install.sh` adds a hook to `/etc/rc.local.d/local.sh`. ESXi skips that file when **UEFI Secure Boot** is enabled. In that case run the script from outside the host, for example from a monitoring server:

```sh
ssh root@esxi-host "sh /vmfs/volumes/datastore1/raidguardian/raidguardian.sh --json"
```

## A temperature shows as `n/a`

The controller or drive does not report it through that tool. `n/a` never raises an alarm.

## False alarm or wrong value

Run with `--debug`. The script saves the raw output of every command it ran in `/tmp/raidguardian-debug-<date>/`. Attach that folder to a GitHub issue (it contains serial numbers, remove them if you prefer).

## "Another RAID Guardian run is in progress"

A previous run is still working, usually because a vendor tool is hanging. Locks left by a killed run are cleaned up automatically on the next run.
