#!/bin/sh
# ============================================================================
# RAID Guardian installer for VMware ESXi
#
#   sh install.sh                       install / upgrade (asks nothing)
#   sh install.sh --datastore NAME      choose the datastore to install on
#   sh install.sh --interval 15         run every 15 minutes (default 30)
#   sh install.sh --no-cron             install files only
#   sh install.sh --uninstall           remove cron job, boot hook and files
#
# ESXi keeps / in RAM, so the script lives on a datastore and a small hook in
# /etc/rc.local.d/local.sh re-creates the cron job after every reboot.
# ============================================================================

INTERVAL=30
DATASTORE=""
DO_CRON=1
UNINSTALL=0
CRONTAB="/var/spool/cron/crontabs/root"
LOCAL_SH="/etc/rc.local.d/local.sh"
MARK_BEGIN="# >>> raidguardian >>>"
MARK_END="# <<< raidguardian <<<"

die() { echo "ERROR: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --datastore) shift; DATASTORE="$1" ;;
        --interval)  shift; INTERVAL="$1" ;;
        --no-cron)   DO_CRON=0 ;;
        --uninstall) UNINSTALL=1 ;;
        --help|-h)   sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1' (see --help)" ;;
    esac
    shift
done

case "$INTERVAL" in ''|*[!0-9]*) die "--interval must be a number of minutes" ;; esac
{ [ "$INTERVAL" -ge 1 ] && [ "$INTERVAL" -le 59 ]; } || die "--interval must be between 1 and 59"

[ "$(uname -s)" = "VMkernel" ] || die "this installer is for ESXi. On Linux just copy src/raidguardian.sh and add a cron job."

SRC_DIR=$(cd "$(dirname "$0")/.." && pwd)

restart_crond() {
    [ -f /var/run/crond.pid ] && kill "$(cat /var/run/crond.pid)" 2>/dev/null
    if [ -x /usr/lib/vmware/busybox/bin/busybox ]; then
        /usr/lib/vmware/busybox/bin/busybox crond
    else
        crond
    fi
}

remove_cron() {
    [ -f "$CRONTAB" ] || return 0
    if grep -q "raidguardian.sh" "$CRONTAB"; then
        chmod +w "$CRONTAB" 2>/dev/null
        grep -v "raidguardian.sh" "$CRONTAB" > "$CRONTAB.rg.tmp"
        cat "$CRONTAB.rg.tmp" > "$CRONTAB"
        rm -f "$CRONTAB.rg.tmp"
    fi
}

remove_boot_hook() {
    [ -f "$LOCAL_SH" ] || return 0
    if grep -qF "$MARK_BEGIN" "$LOCAL_SH"; then
        sed "/^$MARK_BEGIN\$/,/^$MARK_END\$/d" "$LOCAL_SH" > "$LOCAL_SH.rg.tmp"
        cat "$LOCAL_SH.rg.tmp" > "$LOCAL_SH"
        rm -f "$LOCAL_SH.rg.tmp"
    fi
}

find_install_dir() {
    # an existing installation wins, so upgrades stay in place
    if [ -z "$DATASTORE" ]; then
        for d in /vmfs/volumes/*/raidguardian; do
            [ -f "$d/raidguardian.sh" ] && { (cd "$d" && pwd -P); return 0; }
        done
    fi
    if [ -n "$DATASTORE" ]; then
        [ -d "/vmfs/volumes/$DATASTORE" ] || die "datastore '$DATASTORE' not found under /vmfs/volumes"
        echo "$(cd "/vmfs/volumes/$DATASTORE" && pwd -P)/raidguardian"; return 0
    fi
    # first writable VMFS/NFS datastore (skip ESXi system partitions)
    for d in /vmfs/volumes/*; do
        [ -L "$d" ] || continue
        case "$(basename "$d")" in BOOTBANK*|OSDATA*|LOCKER*|store*|scratch*) continue ;; esac
        if [ -d "$d" ] && [ -w "$d" ]; then
            echo "$(cd "$d" && pwd -P)/raidguardian"; return 0
        fi
    done
    return 1
}

if [ "$UNINSTALL" -eq 1 ]; then
    remove_cron; restart_crond
    remove_boot_hook
    for d in /vmfs/volumes/*/raidguardian; do
        if [ -f "$d/raidguardian.sh" ]; then
            rm -f "$d/raidguardian.sh" "$d/raidguardian.conf.example"
            echo "Removed $d/raidguardian.sh (kept your raidguardian.conf, delete the folder if you do not need it)"
        fi
    done
    [ -x /sbin/auto-backup.sh ] && /sbin/auto-backup.sh >/dev/null 2>&1
    echo "RAID Guardian uninstalled."
    exit 0
fi

[ -f "$SRC_DIR/src/raidguardian.sh" ] || die "cannot find src/raidguardian.sh next to the installer"

DEST=$(find_install_dir) || die "no writable datastore found. Use --datastore NAME."
mkdir -p "$DEST" || die "cannot create $DEST"
cp "$SRC_DIR/src/raidguardian.sh" "$DEST/raidguardian.sh" || die "copy failed"
chmod 755 "$DEST/raidguardian.sh"
cp "$SRC_DIR/config/raidguardian.conf.example" "$DEST/raidguardian.conf.example" 2>/dev/null
if [ ! -f "$DEST/raidguardian.conf" ]; then
    cp "$SRC_DIR/config/raidguardian.conf.example" "$DEST/raidguardian.conf"
    echo "Created $DEST/raidguardian.conf"
else
    echo "Kept existing $DEST/raidguardian.conf"
fi
echo "Installed $DEST/raidguardian.sh"

if [ "$DO_CRON" -eq 1 ]; then
    CRON_LINE="*/$INTERVAL * * * * /bin/sh $DEST/raidguardian.sh --quiet"
    remove_cron
    chmod +w "$CRONTAB" 2>/dev/null
    echo "$CRON_LINE" >> "$CRONTAB" || die "cannot write $CRONTAB"
    restart_crond
    echo "Cron job added: every $INTERVAL minutes"

    # boot hook (survives reboots; note: local.sh is skipped when UEFI Secure Boot is on)
    remove_boot_hook
    if [ -f "$LOCAL_SH" ]; then
        grep -v '^exit 0' "$LOCAL_SH" > "$LOCAL_SH.rg.tmp"
        {
            cat "$LOCAL_SH.rg.tmp"
            echo "$MARK_BEGIN"
            echo "if [ -f $DEST/raidguardian.sh ] && ! grep -q raidguardian.sh $CRONTAB 2>/dev/null; then"
            echo "    chmod +w $CRONTAB 2>/dev/null"
            echo "    echo '$CRON_LINE' >> $CRONTAB"
            echo "    [ -f /var/run/crond.pid ] && kill \"\$(cat /var/run/crond.pid)\" 2>/dev/null"
            echo "    /usr/lib/vmware/busybox/bin/busybox crond 2>/dev/null || crond"
            echo "fi"
            echo "$MARK_END"
            echo "exit 0"
        } > "$LOCAL_SH"
        rm -f "$LOCAL_SH.rg.tmp"
        chmod +x "$LOCAL_SH" 2>/dev/null
        [ -x /sbin/auto-backup.sh ] && /sbin/auto-backup.sh >/dev/null 2>&1
        echo "Boot hook added to $LOCAL_SH"
    else
        echo "WARNING: $LOCAL_SH not found - the cron job will be lost at the next reboot" >&2
    fi
fi

echo ""
echo "Detected hardware:"
/bin/sh "$DEST/raidguardian.sh" --detect | sed 's/^/  /'
echo ""
echo "Next steps:"
echo "  1. Edit alerts/thresholds : vi $DEST/raidguardian.conf"
echo "  2. Run a check now        : sh $DEST/raidguardian.sh"
echo "  3. Test your alerts       : sh $DEST/raidguardian.sh --test-alert"
