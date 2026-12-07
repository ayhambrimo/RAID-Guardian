#!/bin/sh
# ============================================================================
# RAID Guardian - hardware RAID & disk health monitor for VMware ESXi
# Developer: Ayham Brimo
# https://github.com/ayhambrimo/RAID-Guardian
#
# Two layers of checks, so every server gets monitored:
#
#   1. Vendor RAID CLIs (deep checks: arrays, drives, cache/battery, temps)
#        HPE Smart Array / SR / Smart HBA ..... ssacli / hpssacli / hpacucli
#        Dell PERC ............................ perccli / perccli64 / perccli2
#        Broadcom/LSI/Avago MegaRAID .......... storcli / storcli64 / storcli2
#          (also Lenovo ThinkSystem RAID, Cisco UCS, Fujitsu, Supermicro,
#           Intel RAID and every other MegaRAID-based OEM card)
#        Microchip/Adaptec/Microsemi SmartRAID  arcconf
#
#   2. ESXi native layer (works on ANY server, no extra software needed)
#        esxcli storage core device list .... device state (on/off/dead)
#        esxcli storage core device smart ... SMART health + temperature
#        esxcli storage core adapter list ... detects RAID controllers that
#                                             have no vendor CLI installed
#
# Written for POSIX sh (busybox ash) so it runs unmodified on ESXi's
# built-in shell. Also runs on Linux (bash/dash/ash) with the vendor CLIs.
# ============================================================================

VERSION="5.0.1"

# cron on ESXi starts with a very small PATH
PATH="$PATH:/bin:/sbin:/usr/bin:/usr/sbin"
export PATH

STATE_OK=0
STATE_WARN=1
STATE_CRIT=2

NL='
'

# ----------------------------------------------------------------------------
# Defaults - override any of these in the config file (see --help)
# ----------------------------------------------------------------------------
LOG_FILE="/var/log/raidguardian.log"
LOCK_DIR="/var/run/raidguardian.lock"
MAX_LOG_LINES=2000

CTRL_TEMP_WARN_C=85     # RAID controller (ROC) / cache module temperature
CTRL_TEMP_CRIT_C=100
DRIVE_TEMP_WARN_C=""    # disk temperature; empty = use TEMP_WARN_C (v4 name)
DRIVE_TEMP_CRIT_C=""
TEMP_WARN_C=50          # kept for v4 compatibility (now applies to drives)
TEMP_CRIT_C=60

ENABLE_ESXCLI=1           # 1 = run the ESXi native checks when on ESXi
ESXCLI_SMART=1            # 1 = read SMART data through esxcli
CHECK_REMOTE_LUNS=0       # 1 = also check SAN/iSCSI/NFS-backed devices
WARN_UNMONITORED_RAID=1   # 1 = WARN when a RAID controller has no vendor CLI

SYSLOG=1                  # 1 = write summary + problems to syslog (logger)
ALERT_ON_OK=0             # 1 = also send alerts when everything is OK
ALERT_WEBHOOK_URL=""      # Slack / Teams / Mattermost / Discord / generic
ALERT_WEBHOOK_FORMAT="slack"   # slack | discord | json
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
ALERT_EMAIL=""            # needs mail/sendmail (not present on stock ESXi)

# Force or disable a tool: set to a full path, or to "none" to skip it.
SSACLI_BIN=""
PERCCLI_BIN=""
STORCLI_BIN=""
ARCCONF_BIN=""
ESXCLI_BIN=""

# ----------------------------------------------------------------------------
# Command line
# ----------------------------------------------------------------------------
MODE="report"
USE_COLOR="auto"
SEND_ALERTS=1
TEST_ALERT=0
DEBUG=0
CONFIG_FILE=""

usage() {
    cat <<EOF
RAID Guardian v$VERSION - RAID & disk health monitor for VMware ESXi

Usage: sh raidguardian.sh [options]

  (no options)      Full human-readable report
  --json            Machine-readable JSON report
  --quiet           No output; only exit code, log, syslog and alerts
  --detect          Show which tools/controllers were detected and exit
  --config FILE     Use this config file
  --no-color        Disable colors
  --no-alert        Do not send webhook/Telegram/email alerts this run
  --test-alert      Send a test alert to every configured channel and exit
  --debug           Save every raw tool output under /tmp for bug reports
  --version         Print version and exit
  --help            Show this help

Exit codes: 0=OK 1=WARN 2=CRIT 3=internal error

Config file search order (first found wins):
  --config FILE, \$RAIDGUARDIAN_CONF, <script dir>/raidguardian.conf,
  /etc/raidguardian.conf
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --json)       MODE="json" ;;
        --quiet|-q)   MODE="quiet" ;;
        --detect)     MODE="detect" ;;
        --no-color)   USE_COLOR="never" ;;
        --no-alert)   SEND_ALERTS=0 ;;
        --test-alert) TEST_ALERT=1 ;;
        --debug)      DEBUG=1 ;;
        --config|-c)
            shift
            [ -n "$1" ] || { echo "ERROR: --config needs a file name" >&2; exit 3; }
            CONFIG_FILE="$1" ;;
        --config=*)   CONFIG_FILE="${1#--config=}" ;;
        --version|-V)
            echo "RAID Guardian v$VERSION | Dev: Ayham Brimo"; exit 0 ;;
        --help|-h)    usage; exit 0 ;;
        *)
            echo "ERROR: unknown option '$1' (see --help)" >&2; exit 3 ;;
    esac
    shift
done

# ----------------------------------------------------------------------------
# Config file
# ----------------------------------------------------------------------------
SCRIPT_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
if [ -z "$CONFIG_FILE" ]; then
    for c in "$RAIDGUARDIAN_CONF" "$SCRIPT_DIR/raidguardian.conf" "/etc/raidguardian.conf"; do
        if [ -n "$c" ] && [ -f "$c" ]; then CONFIG_FILE="$c"; break; fi
    done
fi
if [ -n "$CONFIG_FILE" ]; then
    if [ ! -r "$CONFIG_FILE" ]; then
        echo "ERROR: cannot read config file '$CONFIG_FILE'" >&2; exit 3
    fi
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
fi

[ -n "$DRIVE_TEMP_WARN_C" ] || DRIVE_TEMP_WARN_C="$TEMP_WARN_C"
[ -n "$DRIVE_TEMP_CRIT_C" ] || DRIVE_TEMP_CRIT_C="$TEMP_CRIT_C"

for v in CTRL_TEMP_WARN_C CTRL_TEMP_CRIT_C DRIVE_TEMP_WARN_C DRIVE_TEMP_CRIT_C MAX_LOG_LINES; do
    val=""
    eval "val=\$$v"
    case "$val" in
        ''|*[!0-9]*) echo "ERROR: config value $v='$val' must be a whole number" >&2; exit 3 ;;
    esac
done

if [ "$USE_COLOR" = "auto" ]; then
    if [ -t 1 ] && [ "$MODE" = "report" ]; then USE_COLOR="always"; else USE_COLOR="never"; fi
fi

HOSTNAME=$(hostname 2>/dev/null || uname -n)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

DEBUG_DIR=""
if [ "$DEBUG" -eq 1 ]; then
    DEBUG_DIR="/tmp/raidguardian-debug-$(date '+%Y%m%d-%H%M%S')"
    mkdir -p "$DEBUG_DIR" 2>/dev/null || DEBUG_DIR=""
fi

# ----------------------------------------------------------------------------
# Global state
# ----------------------------------------------------------------------------
WORST_STATE=$STATE_OK
REPORT=""
JSON_ITEMS=""
ISSUES=""        # one "LEVEL|source|message" per line
MR_CTRLS=0       # MegaRAID controllers already handled (perccli/storcli overlap)
CHECKED=0        # number of controllers/devices actually checked

# per-controller state (set by ctrl_begin)
C_VENDOR=""; C_TOOL=""; C_ID=""; C_MODEL=""; C_FW=""; C_RC=0
C_CTEMP=""; C_DTEMP=""; C_BATT=""; C_PD_TOTAL=0; C_PD_BAD=0; C_LD_TOTAL=0; C_LD_BAD=0
C_ISSUES=""

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
out() { REPORT="$REPORT$1$NL"; }

dbg_save() {   # dbg_save <name> <text>
    [ -n "$DEBUG_DIR" ] || return 0
    printf '%s\n' "$2" > "$DEBUG_DIR/$(echo "$1" | tr -c 'A-Za-z0-9._-' '_').txt" 2>/dev/null
}

# run_tool <debug-name> <cmd> [args...] -> stdout of the command (stderr dropped)
run_tool() {
    rt_name="$1"; shift
    rt_out=$("$@" 2>/dev/null)
    dbg_save "$rt_name" "$rt_out"
    printf '%s\n' "$rt_out"
}

state_word() {
    case "$1" in
        0) echo "OK" ;;
        1) echo "WARN" ;;
        2) echo "CRIT" ;;
        *) echo "UNKNOWN" ;;
    esac
}

max_state() { if [ "$1" -gt "$2" ]; then echo "$1"; else echo "$2"; fi; }

raise_state() { [ "$1" -gt "$WORST_STATE" ] && WORST_STATE=$1; return 0; }

trim() { printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

first_int() { printf '%s' "$1" | grep -oE '[0-9]+' | head -n 1; }

# find_binary <name|path> ... -> first executable found (also scans /opt/*)
find_binary() {
    for fb in "$@"; do
        case "$fb" in
            */*) [ -x "$fb" ] && { echo "$fb"; return 0; } ;;
        esac
    done
    for fb in "$@"; do
        case "$fb" in
            */*) : ;;
            *)
                fb_found=$(command -v "$fb" 2>/dev/null)
                [ -n "$fb_found" ] && [ -x "$fb_found" ] && { echo "$fb_found"; return 0; }
                for fb_p in /opt/*/"$fb" /opt/*/*/"$fb" /opt/*/bin/"$fb" /opt/*/*/bin/"$fb"; do
                    [ -x "$fb_p" ] && [ ! -d "$fb_p" ] && { echo "$fb_p"; return 0; }
                done
                ;;
        esac
    done
    echo ""
}

# resolve_tool <preset value> <candidates...>
resolve_tool() {
    rtl_preset="$1"; shift
    case "$rtl_preset" in
        none|off|0) echo ""; return 0 ;;
        "") find_binary "$@" ;;
        *)
            if [ -x "$rtl_preset" ]; then echo "$rtl_preset"
            else echo "WARNING: configured tool '$rtl_preset' is not executable - ignoring" >&2; echo ""; fi ;;
    esac
}

# temp_eval <raw> <warn> <crit> -> sets T_VAL (number or empty), T_RC, T_TXT
temp_eval() {
    T_VAL=$(first_int "$1"); T_RC=$STATE_OK
    if [ -z "$T_VAL" ] || [ "$T_VAL" -eq 0 ] || [ "$T_VAL" -gt 200 ]; then
        T_VAL=""; T_TXT="n/a"; return 0
    fi
    if [ "$T_VAL" -ge "$3" ]; then T_RC=$STATE_CRIT; T_TXT="${T_VAL}C [CRIT]"
    elif [ "$T_VAL" -ge "$2" ]; then T_RC=$STATE_WARN; T_TXT="${T_VAL}C [WARN]"
    else T_TXT="${T_VAL}C"; fi
}

# json_esc <text> -> JSON-safe string body (no surrounding quotes)
json_esc() {
    printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' | tr '\t\r' '  ' \
        | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
        | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
}

json_num_or_null() { case "$1" in ''|*[!0-9]*) printf 'null' ;; *) printf '%s' "$1" ;; esac; }

# ----------------------------------------------------------------------------
# Per-controller bookkeeping
# ----------------------------------------------------------------------------
ctrl_begin() {   # ctrl_begin <vendor> <tool path> <controller id>
    C_VENDOR="$1"; C_TOOL="${2##*/}"; C_ID="$3"; C_MODEL=""; C_FW=""; C_RC=$STATE_OK
    C_CTEMP=""; C_DTEMP=""; C_BATT=""; C_PD_TOTAL=0; C_PD_BAD=0; C_LD_TOTAL=0; C_LD_BAD=0
    C_ISSUES=""
}

# issue <state> <message> - records a problem for the current controller
issue() {
    [ "$1" -gt "$C_RC" ] && C_RC=$1
    [ "$1" -eq "$STATE_OK" ] && return 0
    iw=$(state_word "$1")
    C_ISSUES="$C_ISSUES$iw: $2$NL"
    ISSUES="$ISSUES$iw|$C_VENDOR $C_ID|$2$NL"
}

ctrl_end() {
    CHECKED=$((CHECKED + 1))
    raise_state "$C_RC"
    ce_word=$(state_word "$C_RC")
    if [ -n "$C_ISSUES" ]; then
        out " Problems:"
        out "$(printf '%s' "$C_ISSUES" | sed 's/^/   - /')"
    fi
    out " Result         : [$ce_word]"

    ce_issues_json=""
    if [ -n "$C_ISSUES" ]; then
        ce_issues_json=$(printf '%s' "$C_ISSUES" | while IFS= read -r l; do
            [ -n "$l" ] && printf '"%s",' "$(json_esc "$l")"
        done)
        ce_issues_json="${ce_issues_json%,}"
    fi
    ce_item="{\"vendor\":\"$(json_esc "$C_VENDOR")\",\"tool\":\"$(json_esc "$C_TOOL")\",\"controller\":\"$(json_esc "$C_ID")\",\"model\":\"$(json_esc "$C_MODEL")\",\"firmware\":\"$(json_esc "$C_FW")\",\"status\":\"$ce_word\",\"controller_temp_c\":$(json_num_or_null "$C_CTEMP"),\"max_drive_temp_c\":$(json_num_or_null "$C_DTEMP"),\"battery_status\":\"$(json_esc "${C_BATT:-n/a}")\",\"logical_drives\":{\"total\":$C_LD_TOTAL,\"not_ok\":$C_LD_BAD},\"physical_drives\":{\"total\":$C_PD_TOTAL,\"not_ok\":$C_PD_BAD},\"issues\":[$ce_issues_json]}"
    if [ -z "$JSON_ITEMS" ]; then JSON_ITEMS="$ce_item"; else JSON_ITEMS="$JSON_ITEMS,$ce_item"; fi
}

# battery_state <text> -> state code for a battery / supercap / cache-backup status
battery_state() {
    bs=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$bs" in
        ''|n/a|*"not present"*|*absent*|*"not installed"*|*"no battery"*|*"not configured"*) echo 0 ;;
        *fail*|*missing*|*bad*|*replace*|*dead*|*permanently*) echo 2 ;;
        *"fully charged"*|charged|optimal|ok|ready) echo 0 ;;
        *degrad*|*charg*|*learn*|*low*|*weak*|*temporarily*|*disabled*) echo 1 ;;
        *) echo 0 ;;   # Optimal/OK/Ready/... and unknown wording: never raise a false alarm
    esac
}

# ----------------------------------------------------------------------------
# HPE Smart Array (ssacli / hpssacli / hpacucli)
# ----------------------------------------------------------------------------
# hpe_status_state <text in parentheses> -> state
hpe_status_state() {
    case "$1" in
        *Failed*|*FAILED*|*Offline*|*Missing*) echo 2 ;;
        *"Predictive Failure"*|*Rebuild*|*Recover*|*Interim*|*Erasing*|*Queued*|*Expanding*|*Transforming*|*Wait*|*"Not Configured"*) echo 1 ;;
        *OK*) echo 0 ;;
        *) echo 1 ;;
    esac
}

check_ssacli() {
    bin="$1"
    ctrls=$(run_tool ssacli_ctrl_all_show "$bin" ctrl all show)
    slots=$(printf '%s\n' "$ctrls" | sed -n 's/.* in Slot \([0-9A-Za-z]*\).*/\1/p')

    if [ -z "$slots" ]; then
        ctrl_begin "HPE" "$bin" "?"
        out ""
        out "--- HPE Smart Array (${bin##*/}) ---"
        if printf '%s' "$ctrls" | grep -qi "no controllers detected"; then
            out " No HPE Smart Array controllers detected."
            CHECKED=$((CHECKED + 1))   # tool ran fine, just nothing to check
            return 0
        fi
        issue $STATE_WARN "${bin##*/} returned no controller list - is the HPE driver (nhpsa/smartpqi) loaded?"
        ctrl_end
        return 0
    fi

    for slot in $slots; do
        ctrl_begin "HPE" "$bin" "slot$slot"
        C_MODEL=$(printf '%s\n' "$ctrls" | grep " in Slot ${slot}[ (]" | head -n 1 | sed 's/ in Slot.*//' | sed 's/^[[:space:]]*//')
        [ -n "$C_MODEL" ] || C_MODEL=$(printf '%s\n' "$ctrls" | grep " in Slot $slot\$" | head -n 1 | sed 's/ in Slot.*//' | sed 's/^[[:space:]]*//')
        out ""
        out "--- HPE ${C_MODEL:-Smart Array} - Slot $slot (${bin##*/}) ---"

        detail=$(run_tool "ssacli_slot${slot}_detail" "$bin" ctrl slot="$slot" show detail)
        config=$(run_tool "ssacli_slot${slot}_config" "$bin" ctrl slot="$slot" show config)
        pdd=$(run_tool "ssacli_slot${slot}_pd_detail" "$bin" ctrl slot="$slot" physicaldrive all show detail)

        getf() { printf '%s\n' "$detail" | grep -i "^[[:space:]]*$1[[:space:]]*:" | head -n 1 | sed 's/^[^:]*:[[:space:]]*//'; }
        C_FW=$(getf "Firmware Version")
        cstat=$(getf "Controller Status")
        cache=$(getf "Cache Status")
        C_BATT=$(getf "Battery/Capacitor Status")
        ctemp_raw=$(getf "Controller Temperature (C)")
        cache_temp_raw=$(getf "Cache Module Temperature (C)")

        out " Firmware       : ${C_FW:-unknown}"

        if [ -n "$cstat" ]; then
            out " Controller     : $cstat"
            [ "$cstat" = "OK" ] || issue $STATE_CRIT "Controller status: $cstat"
        fi
        if [ -n "$cache" ]; then
            out " Cache          : $cache"
            case "$cache" in
                OK|"Not Configured") : ;;
                *) issue $STATE_WARN "Cache status: $cache" ;;
            esac
        fi
        out " Battery/Cap    : ${C_BATT:-n/a}"
        bst=$(battery_state "$C_BATT")
        [ "$bst" -gt 0 ] && issue "$bst" "Battery/capacitor status: $C_BATT"

        temp_eval "$ctemp_raw" "$CTRL_TEMP_WARN_C" "$CTRL_TEMP_CRIT_C"
        C_CTEMP="$T_VAL"
        out " Controller Temp: $T_TXT"
        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Controller temperature ${T_VAL}C"

        temp_eval "$cache_temp_raw" "$CTRL_TEMP_WARN_C" "$CTRL_TEMP_CRIT_C"
        [ -n "$T_VAL" ] && out " Cache Temp     : $T_TXT"
        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Cache module temperature ${T_VAL}C"

        # Logical drives:  logicaldrive 1 (279.37 GB, RAID 1, OK)
        out " Logical Drives :"
        lds=$(printf '%s\n' "$config" | grep -iE '^[[:space:]]*logicaldrive[[:space:]]')
        if [ -z "$lds" ]; then
            out "   none (HBA / pass-through mode)"
        else
            while IFS= read -r l; do
                [ -n "$l" ] || continue
                name=$(printf '%s' "$l" | awk '{print $1" "$2}')
                st=$(printf '%s' "$l" | sed 's/^[^(]*(\(.*\)).*$/\1/')
                s=$(hpe_status_state "$st")
                C_LD_TOTAL=$((C_LD_TOTAL + 1))
                out "   $name ($st) [$(state_word "$s")]"
                if [ "$s" -gt 0 ]; then C_LD_BAD=$((C_LD_BAD + 1)); issue "$s" "$name: $st"; fi
            done <<EOF
$lds
EOF
        fi

        # Physical drives: physicaldrive 1I:1:1 (port 1I:box 1:bay 1, SAS HDD, 300 GB, OK)
        pds=$(printf '%s\n' "$config" | grep -iE '^[[:space:]]*physicaldrive[[:space:]]')
        if [ -n "$pds" ]; then
            while IFS= read -r l; do
                [ -n "$l" ] || continue
                name=$(printf '%s' "$l" | awk '{print $2}')
                st=$(printf '%s' "$l" | sed 's/^[^(]*(\(.*\)).*$/\1/' | awk -F', ' '{ s=$4; for (i=5;i<=NF;i++) s=s", "$i; print s }')
                s=$(hpe_status_state "$st")
                C_PD_TOTAL=$((C_PD_TOTAL + 1))
                if [ "$s" -gt 0 ]; then C_PD_BAD=$((C_PD_BAD + 1)); issue "$s" "Physical drive $name: $st"; fi
            done <<EOF
$pds
EOF
        fi

        # Per-drive temperature from "physicaldrive all show detail"
        drive_temps=$(printf '%s\n' "$pdd" | awk '
            /^[[:space:]]*physicaldrive[[:space:]]/ { d=$2 }
            /Current Temperature \(C\)/ { t=$0; sub(/.*:[[:space:]]*/, "", t); if (d != "") print d " " t }')
        hot=""
        if [ -n "$drive_temps" ]; then
            while read -r dname dt; do
                [ -n "$dname" ] || continue
                temp_eval "$dt" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
                [ -n "$T_VAL" ] || continue
                if [ -z "$C_DTEMP" ] || [ "$T_VAL" -gt "$C_DTEMP" ]; then C_DTEMP="$T_VAL"; fi
                [ "$T_RC" -gt 0 ] && { issue "$T_RC" "Drive $dname temperature ${T_VAL}C"; hot="$hot $dname"; }
            done <<EOF
$drive_temps
EOF
        fi
        temp_eval "$C_DTEMP" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
        out " Physical Drives: $C_PD_TOTAL total, $((C_PD_TOTAL - C_PD_BAD)) healthy, $C_PD_BAD need attention"
        out " Max Drive Temp : $T_TXT"
        ctrl_end
    done
}

# ----------------------------------------------------------------------------
# Broadcom MegaRAID family: storcli / perccli (and *2 variants for 95xx/96xx)
# ----------------------------------------------------------------------------
megaraid_vd_state() {
    case "$1" in
        Optl|Optimal) echo 0 ;;
        OfLn|Offline|Failed|Fld) echo 2 ;;
        *) echo 1 ;;           # Dgrd, Pdgd, Rec, unknown
    esac
}

megaraid_pd_state() {
    case "$1" in
        Onln|Online|GHS|DHS|JBOD|UGood|UCGood|UConf|UConfGood|Conf|Cfg|Optl) echo 0 ;;
        Offln|Offline|Failed|Fld|UBad|UBUnsp|Msng|Missing|UCBad|UConfBad) echo 2 ;;
        *) echo 1 ;;           # Rbld, Cpybck, UGUnsp, unknown
    esac
}

megaraid_pd_state_name() {
    case "$1" in
        Onln) echo "Online" ;; Offln) echo "Offline" ;; UBad|UCBad) echo "Unconfigured Bad" ;;
        UBUnsp) echo "Unconfigured Bad (unsupported)" ;; UGUnsp) echo "Unsupported drive" ;;
        Msng) echo "Missing" ;; Rbld) echo "Rebuilding" ;; Cpybck) echo "Copyback" ;;
        *) echo "$1" ;;
    esac
}

megaraid_vd_state_name() {
    case "$1" in
        Optl) echo "Optimal" ;; OfLn) echo "Offline" ;; Dgrd) echo "Degraded" ;;
        Pdgd) echo "Partially Degraded" ;; Rec) echo "Recovery" ;; *) echo "$1" ;;
    esac
}

# kv <text> <key regex> -> value of "Key = Value"
kv() { printf '%s\n' "$1" | grep -iE "^[[:space:]]*$2[[:space:]]*=" | head -n 1 | sed 's/^[^=]*=[[:space:]]*//' | sed 's/[[:space:]]*$//'; }

check_megaraid_cli() {
    vendor="$1"   # e.g. "Dell PERC" or "Broadcom MegaRAID"
    bin="$2"
    tool="${bin##*/}"

    cnt_out=$(run_tool "${tool}_ctrlcount" "$bin" show ctrlcount)
    ctrl_count=$(kv "$cnt_out" "Controller Count" | grep -oE '^[0-9]+')
    if [ -z "$ctrl_count" ]; then
        show_out=$(run_tool "${tool}_show" "$bin" show)
        ctrl_count=$(kv "$show_out" "Number of Controllers" | grep -oE '^[0-9]+')
    fi
    [ -n "$ctrl_count" ] || ctrl_count=1

    MR_CTRLS=$((MR_CTRLS + ctrl_count))
    if [ "$ctrl_count" -eq 0 ]; then
        out ""
        out "--- $vendor ($tool) ---"
        out " No controllers detected by $tool."
        CHECKED=$((CHECKED + 1))
        return 0
    fi

    i=0
    while [ "$i" -lt "$ctrl_count" ]; do
        cid="/c$i"
        ctrl_begin "$vendor" "$bin" "c$i"
        ctrl_all=$(run_tool "${tool}_c${i}_show_all" "$bin" "$cid" show all)
        C_MODEL=$(kv "$ctrl_all" "Product Name")
        C_FW=$(kv "$ctrl_all" "FW Package Build")
        [ -n "$C_FW" ] || C_FW=$(kv "$ctrl_all" "Firmware Package Build|Firmware Version|FW Version")
        out ""
        out "--- $vendor ${C_MODEL:+$C_MODEL }- Controller $i ($tool) ---"

        if [ -z "$ctrl_all" ] || { printf '%s\n' "$ctrl_all" | grep -qiE '^[[:space:]]*Status[[:space:]]*=[[:space:]]*Failure' \
                                   && [ -z "$C_MODEL" ]; }; then
            desc=$(kv "$ctrl_all" "Description")
            issue $STATE_WARN "$tool could not query controller $i${desc:+ ($desc)} - check driver/tool version"
            ctrl_end
            i=$((i + 1)); continue
        fi

        out " Firmware       : ${C_FW:-unknown}"
        cstat=$(kv "$ctrl_all" "Controller Status")
        if [ -n "$cstat" ]; then
            out " Controller     : $cstat"
            case "$cstat" in Optimal|OK|Optl) : ;; *) issue $STATE_CRIT "Controller status: $cstat" ;; esac
        fi
        pinned=$(kv "$ctrl_all" "Any Offline VD Cache Preserved")
        [ "$pinned" = "Yes" ] && issue $STATE_CRIT "Preserved (pinned) cache for an offline virtual drive"
        mue=$(first_int "$(kv "$ctrl_all" "Memory Uncorrectable Errors")")
        [ -n "$mue" ] && [ "$mue" -gt 0 ] && issue $STATE_WARN "Controller memory uncorrectable errors: $mue"

        # Temperature
        ctemp_raw=$(printf '%s\n' "$ctrl_all" | grep -iE "ROC temperature|Controller temperature|Ctrl temperature" | head -n 1 | sed 's/^[^=]*=//')
        temp_eval "$ctemp_raw" "$CTRL_TEMP_WARN_C" "$CTRL_TEMP_CRIT_C"
        C_CTEMP="$T_VAL"
        out " Controller Temp: $T_TXT"
        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Controller temperature ${T_VAL}C"

        # CacheVault / BBU
        cv=$(run_tool "${tool}_c${i}_cv" "$bin" "$cid/cv" show)
        if printf '%s\n' "$cv" | grep -qiE '^[[:space:]]*Status[[:space:]]*=[[:space:]]*Success'; then
            C_BATT=$(printf '%s\n' "$cv" | awk 'tolower($1)=="state" { $1=""; sub(/^ +/, ""); print; exit }')
            [ -n "$C_BATT" ] || C_BATT=$(printf '%s\n' "$cv" | awk '/^CVPM|^CV[A-Z0-9]/ { print $2; exit }')
        fi
        if [ -z "$C_BATT" ]; then
            bbu=$(run_tool "${tool}_c${i}_bbu" "$bin" "$cid/bbu" show status)
            if printf '%s\n' "$bbu" | grep -qiE '^[[:space:]]*Status[[:space:]]*=[[:space:]]*Success'; then
                C_BATT=$(printf '%s\n' "$bbu" | awk 'tolower($1)=="battery" && tolower($2)=="state" { $1=""; $2=""; sub(/^ +/, ""); print; exit }')
                [ -n "$C_BATT" ] || C_BATT=$(printf '%s\n' "$bbu" | awk 'tolower($1)=="state" { $1=""; sub(/^ +/, ""); print; exit }')
            fi
        fi
        out " Battery/CV     : ${C_BATT:-n/a}"
        bst=$(battery_state "$C_BATT")
        [ "$bst" -gt 0 ] && issue "$bst" "Battery/CacheVault state: $C_BATT"

        # Virtual drives - only parse table rows ("DG/VD TYPE State ..."), never the legend
        vd=$(run_tool "${tool}_c${i}_vall" "$bin" "$cid/vall" show)
        vrows=$(printf '%s\n' "$vd" | awk '$1 ~ /^[0-9]+\/[0-9]+$/ { print $1, $2, $3 }')
        out " Virtual Drives :"
        if [ -z "$vrows" ]; then
            out "   none (JBOD / HBA mode)"
        else
            while read -r dgvd vtype vstate; do
                [ -n "$dgvd" ] || continue
                s=$(megaraid_vd_state "$vstate")
                C_LD_TOTAL=$((C_LD_TOTAL + 1))
                vname=$(megaraid_vd_state_name "$vstate")
                out "   VD $dgvd $vtype $vname [$(state_word "$s")]"
                if [ "$s" -gt 0 ]; then C_LD_BAD=$((C_LD_BAD + 1)); issue "$s" "Virtual drive $dgvd ($vtype): $vname"; fi
            done <<EOF
$vrows
EOF
        fi

        # Physical drives (with and without enclosure)
        pd=$(run_tool "${tool}_c${i}_eall_sall" "$bin" "$cid/eall/sall" show)
        prows=$(printf '%s\n' "$pd" | awk '$1 ~ /^[0-9]*:[0-9]+$/ { print $1, $3, $4 }')
        pd_all_src="$cid/eall/sall"
        if [ -z "$prows" ]; then
            pd=$(run_tool "${tool}_c${i}_sall" "$bin" "$cid/sall" show)
            prows=$(printf '%s\n' "$pd" | awk '$1 ~ /^[0-9]*:[0-9]+$/ { print $1, $3, $4 }')
            pd_all_src="$cid/sall"
        fi
        if [ -n "$prows" ]; then
            while read -r slot pstate pdg; do
                [ -n "$slot" ] || continue
                s=$(megaraid_pd_state "$pstate")
                C_PD_TOTAL=$((C_PD_TOTAL + 1))
                if [ "$s" -gt 0 ]; then
                    C_PD_BAD=$((C_PD_BAD + 1))
                    issue "$s" "Physical drive $slot: $(megaraid_pd_state_name "$pstate")"
                elif [ "$pdg" = "F" ]; then
                    issue $STATE_WARN "Physical drive $slot has a foreign configuration"
                fi
            done <<EOF
$prows
EOF
        fi

        # Per-drive details: temperature, SMART alerts, predictive failures
        pd_all=$(run_tool "${tool}_c${i}_pd_show_all" "$bin" "$pd_all_src" show all)
        drive_info=$(printf '%s\n' "$pd_all" | awk '
            /^Drive \/c[0-9]+/ { d=$2; sub(/^\/c[0-9]+\//, "", d); sub(/:?$/, "", d) }
            /Drive Temperature/ { t=$0; sub(/^[^=]*=[[:space:]]*/, "", t); split(t, a, "C"); temp[d]=a[1]+0 }
            /Predictive Failure Count/ { v=$0; sub(/^[^=]*=[[:space:]]*/, "", v); pf[d]=v+0 }
            /S\.M\.A\.R\.T alert flagged by drive/ { v=$0; sub(/^[^=]*=[[:space:]]*/, "", v); sm[d]=v }
            /Drive \/c[0-9]+.* :$/ || /^Drive \/c[0-9]+ - Detailed/ { seen[d]=1 }
            END { for (k in seen) if (k != "") print k, (k in temp ? temp[k] : "-"), (k in pf ? pf[k] : 0), (k in sm ? sm[k] : "No") }')
        if [ -n "$drive_info" ]; then
            while read -r dname dt dpf dsm; do
                [ -n "$dname" ] || continue
                if [ "$dt" != "-" ]; then
                    temp_eval "$dt" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
                    if [ -n "$T_VAL" ]; then
                        if [ -z "$C_DTEMP" ] || [ "$T_VAL" -gt "$C_DTEMP" ]; then C_DTEMP="$T_VAL"; fi
                        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Drive $dname temperature ${T_VAL}C"
                    fi
                fi
                [ "$dpf" -gt 0 ] 2>/dev/null && issue $STATE_WARN "Drive $dname predictive failure count: $dpf"
                [ "$dsm" = "Yes" ] && issue $STATE_WARN "Drive $dname reports a S.M.A.R.T. alert"
            done <<EOF
$drive_info
EOF
        fi

        temp_eval "$C_DTEMP" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
        out " Physical Drives: $C_PD_TOTAL total, $((C_PD_TOTAL - C_PD_BAD)) healthy, $C_PD_BAD need attention"
        out " Max Drive Temp : $T_TXT"
        ctrl_end
        i=$((i + 1))
    done
}

# ----------------------------------------------------------------------------
# Microchip / Adaptec / Microsemi SmartRAID (arcconf)
# ----------------------------------------------------------------------------
arc_ld_state() {
    case "$1" in
        Optimal|Okay|OK) echo 0 ;;
        *Fail*|*Offline*|*Missing*) echo 2 ;;
        *) echo 1 ;;
    esac
}

arc_pd_state() {
    case "$1" in
        Online|Ready|"Hot Spare"*|*"Hot-Spare"*|"Raw"*|*"Pass Through"*|Optimal|Unconfigured|"Not Applicable") echo 0 ;;
        *Fail*|*Offline*|*Missing*|*Defunct*) echo 2 ;;
        *) echo 1 ;;
    esac
}

check_arcconf() {
    bin="$1"
    # arcconf writes UcliEvt.log into the current directory - keep it out of datastores
    cd /tmp 2>/dev/null || true

    list=$(run_tool arcconf_list "$bin" LIST)
    ctrl_count=$(printf '%s\n' "$list" | grep -i "Controllers found" | head -n 1 | grep -oE '[0-9]+' | head -n 1)
    if [ -z "$ctrl_count" ]; then
        ver=$(run_tool arcconf_getversion "$bin" GETVERSION)
        ctrl_count=$(printf '%s\n' "$ver" | grep -i "Controllers found" | head -n 1 | grep -oE '[0-9]+' | head -n 1)
        [ -n "$ctrl_count" ] || ctrl_count=$(printf '%s\n' "$ver" | grep -ci "Controller #")
    fi
    [ -n "$ctrl_count" ] || ctrl_count=1

    if [ "$ctrl_count" -eq 0 ]; then
        out ""
        out "--- Microchip/Adaptec (${bin##*/}) ---"
        out " No controllers detected by arcconf."
        CHECKED=$((CHECKED + 1))
        return 0
    fi

    i=1
    while [ "$i" -le "$ctrl_count" ]; do
        ctrl_begin "Microchip/Adaptec" "$bin" "$i"
        ad=$(run_tool "arcconf_${i}_ad" "$bin" GETCONFIG "$i" AD)
        getf() { printf '%s\n' "$ad" | grep -iE "^[[:space:]]*$1[[:space:]]*:" | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | sed 's/[[:space:]]*$//'; }
        C_MODEL=$(getf "Controller Model")
        C_FW=$(getf "Firmware")
        cstat=$(getf "Controller Status")
        out ""
        out "--- Microchip/Adaptec ${C_MODEL:+$C_MODEL }- Controller $i (${bin##*/}) ---"

        if [ -z "$ad" ]; then
            issue $STATE_WARN "arcconf returned no data for controller $i"
            ctrl_end; i=$((i + 1)); continue
        fi

        out " Firmware       : ${C_FW:-unknown}"
        if [ -n "$cstat" ]; then
            out " Controller     : $cstat"
            case "$cstat" in Optimal|OK|Okay) : ;; *) issue $STATE_CRIT "Controller status: $cstat" ;; esac
        fi

        temp_eval "$(getf "Temperature")" "$CTRL_TEMP_WARN_C" "$CTRL_TEMP_CRIT_C"
        C_CTEMP="$T_VAL"
        out " Controller Temp: $T_TXT"
        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Controller temperature ${T_VAL}C"

        C_BATT=$(printf '%s\n' "$ad" | awk '
            /Battery Information|Cache Backup|Supercap|Backup Power|Capacitor/ { f=1 }
            f && /^[[:space:]]*Status[[:space:]]*:/ { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); print v; exit }')
        out " Battery/Cap    : ${C_BATT:-n/a}"
        bst=$(battery_state "$C_BATT")
        [ "$bst" -gt 0 ] && issue "$bst" "Battery/supercap status: $C_BATT"

        # Logical devices
        ldo=$(run_tool "arcconf_${i}_ld" "$bin" GETCONFIG "$i" LD)
        lds=$(printf '%s\n' "$ldo" | awk '
            /^[[:space:]]*Logical [Dd]evice number/ { n=$NF }
            /^[[:space:]]*Logical [Dd]evice [Nn]ame/ { nm=$0; sub(/^[^:]*:[[:space:]]*/, "", nm) }
            /^[[:space:]]*Status of [Ll]ogical [Dd]evice/ { s=$0; sub(/^[^:]*:[[:space:]]*/, "", s); print n "|" nm "|" s; nm="" }')
        out " Logical Devices:"
        if [ -z "$lds" ]; then
            out "   none (HBA / pass-through mode)"
        else
            while IFS='|' read -r lnum lname lst; do
                [ -n "$lnum$lst" ] || continue
                s=$(arc_ld_state "$lst")
                C_LD_TOTAL=$((C_LD_TOTAL + 1))
                out "   LD $lnum ${lname:+($lname) }$lst [$(state_word "$s")]"
                if [ "$s" -gt 0 ]; then C_LD_BAD=$((C_LD_BAD + 1)); issue "$s" "Logical device $lnum${lname:+ ($lname)}: $lst"; fi
            done <<EOF
$lds
EOF
        fi

        # Physical devices
        pdo=$(run_tool "arcconf_${i}_pd" "$bin" GETCONFIG "$i" PD)
        pds=$(printf '%s\n' "$pdo" | awk '
            function flush() { if (d != "" && !enc && st != "") print d "|" st "|" t "|" sw; d=""; st=""; t=""; sw="0"; enc=0 }
            /^[[:space:]]*Device #[0-9]+/ { flush(); d=$0; sub(/^[[:space:]]*Device /, "", d); sub(/[[:space:]]*$/, "", d) }
            /[Ee]nclosure [Ss]ervices [Dd]evice|Device is an Enclosure/ { enc=1 }
            /^[[:space:]]*State[[:space:]]*:/ { st=$0; sub(/^[^:]*:[[:space:]]*/, "", st); sub(/[[:space:]]*$/, "", st) }
            /Temperature[^:]*:/ && t == "" { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); if (v ~ /^[0-9]/) { split(v, a, /[^0-9]/); t=a[1] } }
            /S\.M\.A\.R\.T\. warnings/ { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); sw=v+0 }
            END { flush() }')
        if [ -n "$pds" ]; then
            while IFS='|' read -r dname dst dt dsw; do
                [ -n "$dname" ] || continue
                s=$(arc_pd_state "$dst")
                C_PD_TOTAL=$((C_PD_TOTAL + 1))
                if [ "$s" -gt 0 ]; then C_PD_BAD=$((C_PD_BAD + 1)); issue "$s" "Physical device $dname: $dst"; fi
                [ "${dsw:-0}" -gt 0 ] 2>/dev/null && issue $STATE_WARN "Physical device $dname has $dsw S.M.A.R.T. warning(s)"
                if [ -n "$dt" ]; then
                    temp_eval "$dt" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
                    if [ -n "$T_VAL" ]; then
                        if [ -z "$C_DTEMP" ] || [ "$T_VAL" -gt "$C_DTEMP" ]; then C_DTEMP="$T_VAL"; fi
                        [ "$T_RC" -gt 0 ] && issue "$T_RC" "Physical device $dname temperature ${T_VAL}C"
                    fi
                fi
            done <<EOF
$pds
EOF
        fi

        temp_eval "$C_DTEMP" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
        out " Physical Drives: $C_PD_TOTAL total, $((C_PD_TOTAL - C_PD_BAD)) healthy, $C_PD_BAD need attention"
        out " Max Drive Temp : $T_TXT"
        ctrl_end
        i=$((i + 1))
    done
}

# ----------------------------------------------------------------------------
# ESXi native layer (esxcli) - works on every server, no vendor tools needed
# ----------------------------------------------------------------------------
# adapter_tool <driver> <description> -> which vendor CLI would monitor it ("" = none needed)
adapter_tool() {
    case "$1" in
        lsi_mr3*|megaraid*|mpi3mr)
            case "$2" in *PERC*|*Dell*|*DELL*) echo "perccli" ;; *) echo "storcli" ;; esac ;;
        nhpsa|hpsa*|hpvsa|hpdsa)
            echo "ssacli" ;;
        smartpqi*)
            # HPE Gen10+ and Microchip SmartRAID share this driver. Some ESXi builds
            # show a generic description, so then either tool counts as coverage.
            case "$2" in
                *HP*|*Hewlett*|*"Smart Array"*|*" SR "*|*Gen1[0-9]*) echo "ssacli" ;;
                *Adaptec*|*SmartRAID*|*SmartHBA*) echo "arcconf" ;;
                *) echo "ssacli/arcconf" ;;
            esac ;;
        aacraid*|adp94xx)
            echo "arcconf" ;;
        arcmsr)
            echo "areca" ;;
        *) echo "" ;;
    esac
}

tool_installed() {
    case "$1" in
        perccli) [ -n "$PERCCLI_BIN" ] || [ -n "$STORCLI_BIN" ] ;;
        storcli) [ -n "$STORCLI_BIN" ] || [ -n "$PERCCLI_BIN" ] ;;
        ssacli)  [ -n "$SSACLI_BIN" ] ;;
        arcconf) [ -n "$ARCCONF_BIN" ] ;;
        ssacli/arcconf) [ -n "$SSACLI_BIN" ] || [ -n "$ARCCONF_BIN" ] ;;
        *) return 1 ;;
    esac
}

tool_hint() {
    case "$1" in
        perccli) echo "install Dell PERCCLI for ESXi (perccli VIB from dell.com/support)" ;;
        storcli) echo "install Broadcom StorCLI for ESXi (storcli VIB from broadcom.com or your server vendor)" ;;
        ssacli)  echo "install HPE SSACLI for ESXi (ssacli VIB / HPE 'Custom Image' or 'Management Bundle')" ;;
        arcconf) echo "install Microchip ARCCONF for ESXi (arcconf VIB from microchip.com/adaptec)" ;;
        ssacli/arcconf) echo "install HPE SSACLI (HPE servers) or Microchip ARCCONF (other brands) for ESXi" ;;
        areca)   echo "Areca controllers are not supported yet - monitor them with the Areca web UI" ;;
    esac
}

check_esxcli() {
    ex="$ESXCLI_BIN"
    ctrl_begin "ESXi" "$ex" "storage"
    C_MODEL="esxcli native checks"
    out ""
    out "--- ESXi native storage checks (${ex##*/}) ---"

    # 1. Adapters -> find RAID controllers that have no vendor CLI
    adapters=$(run_tool esxcli_adapter_list "$ex" storage core adapter list)
    arows=$(printf '%s\n' "$adapters" | awk 'NR > 2 && $1 ~ /^vmhba[0-9]+$/ { d=$0; i=index(d, "("); desc=(i ? substr(d, i) : ""); print $1 "|" $2 "|" desc }')
    if [ -n "$arows" ]; then
        out " Storage Adapters:"
        while IFS='|' read -r hba drv desc; do
            [ -n "$hba" ] || continue
            need=$(adapter_tool "$drv" "$desc")
            if [ -z "$need" ]; then
                out "   $hba  $drv  $desc"
            elif tool_installed "$need"; then
                out "   $hba  $drv  $desc  [monitored by $need]"
            else
                out "   $hba  $drv  $desc  [NO VENDOR TOOL]"
                [ "$WARN_UNMONITORED_RAID" = "1" ] && \
                    issue $STATE_WARN "$hba ($drv) is a RAID controller but its array health cannot be read: $(tool_hint "$need")"
            fi
        done <<EOF
$arows
EOF
    else
        out " Storage Adapters: (esxcli returned no adapter list)"
    fi

    # 2. Devices -> state of every local disk / logical volume
    devlist=$(run_tool esxcli_device_list "$ex" storage core device list)
    devs=$(printf '%s\n' "$devlist" | awk '
        function flush() { if (id != "") print id "|" st "|" ((loc == "true" || sas) ? "true" : "false") "|" off "|" typ "|" name; id=""; st=""; loc=""; off=""; typ=""; name=""; sas=0; usb=0 }
        /^[^[:space:]]/ { flush(); id=$0; sub(/[[:space:]]*$/, "", id); next }
        /^[[:space:]]+Display Name:/ { name=$0; sub(/^[^:]*:[[:space:]]*/, "", name) }
        /^[[:space:]]+Status:/ { st=$2 }
        /^[[:space:]]+Is Local:/ { loc=$3 }
        /^[[:space:]]+Is SAS:/ { if ($3 == "true") sas=1 }
        /^[[:space:]]+Is USB:/ { if ($3 == "true") usb=1 }
        /^[[:space:]]+Is Offline:/ { off=$3 }
        /^[[:space:]]+Device Type:/ { typ=$0; sub(/^[^:]*:[[:space:]]*/, "", typ) }
        END { flush() }')

    n_dev=0
    if [ -z "$devs" ]; then
        issue $STATE_WARN "esxcli returned no storage devices"
    else
        out " Devices:"
        while IFS='|' read -r did dst dloc doff dtyp dname; do
            [ -n "$did" ] || continue
            [ "$dtyp" = "Direct-Access" ] || [ -z "$dtyp" ] || continue
            [ "$dloc" = "true" ] || [ "$CHECK_REMOTE_LUNS" = "1" ] || continue
            n_dev=$((n_dev + 1)); C_PD_TOTAL=$((C_PD_TOTAL + 1))
            s=$STATE_OK
            case "$dst" in
                on) : ;;
                off) s=$STATE_WARN ;;
                *) s=$STATE_CRIT ;;
            esac
            [ "$doff" = "true" ] && s=$STATE_CRIT
            extra=""

            if [ "$ESXCLI_SMART" = "1" ] && [ "$dloc" = "true" ]; then
                smart=$(run_tool "esxcli_smart_$did" "$ex" storage core device smart get -d "$did")
                health=$(printf '%s\n' "$smart" | awk '/^Health Status/ { print $3; exit }')
                dtemp=$(printf '%s\n' "$smart" | awk '/^Drive Temperature/ { print $3; exit }')
                case "$health" in
                    ""|N/A|OK) : ;;
                    *FAIL*|*Fail*) s=$(max_state "$s" $STATE_CRIT) ;;
                    *) s=$(max_state "$s" $STATE_WARN) ;;
                esac
                [ -n "$health" ] && [ "$health" != "N/A" ] && extra="$extra SMART=$health"
                temp_eval "$dtemp" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
                if [ -n "$T_VAL" ]; then
                    extra="$extra temp=$T_TXT"
                    if [ -z "$C_DTEMP" ] || [ "$T_VAL" -gt "$C_DTEMP" ]; then C_DTEMP="$T_VAL"; fi
                    [ "$T_RC" -gt 0 ] && issue "$T_RC" "$dname temperature ${T_VAL}C"
                fi
            fi

            out "   [$(state_word "$s")] $dname - state=$dst$extra"
            if [ "$s" -gt 0 ]; then
                C_PD_BAD=$((C_PD_BAD + 1))
                if [ "$dst" != "on" ] || [ "$doff" = "true" ]; then
                    issue "$s" "$dname is '$dst'${doff:+ (offline=$doff)}"
                else
                    issue "$s" "$dname SMART health: $health"
                fi
            fi
        done <<EOF
$devs
EOF
        [ "$n_dev" -eq 0 ] && out "   (no local disks - boot from SAN/USB/PXE?)"
    fi

    temp_eval "$C_DTEMP" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C"
    out " Devices Checked: $C_PD_TOTAL total, $((C_PD_TOTAL - C_PD_BAD)) healthy, $C_PD_BAD need attention"
    out " Max Drive Temp : $T_TXT"
    ctrl_end
}

# ----------------------------------------------------------------------------
# Alerting
# ----------------------------------------------------------------------------
# http_post <url> <content-type> <body> - curl, then python, then wget
http_post() {
    hp_url="$1"; hp_type="$2"; hp_body="$3"
    if command -v curl >/dev/null 2>&1; then
        printf '%s' "$hp_body" | curl -s -f -m 15 -X POST -H "Content-Type: $hp_type" --data-binary @- "$hp_url" >/dev/null 2>&1 && return 0
    fi
    for py in python3 python; do
        if command -v "$py" >/dev/null 2>&1; then
            printf '%s' "$hp_body" | "$py" -c '
import sys
try:
    import urllib.request as u
except ImportError:
    import urllib2 as u
data = sys.stdin.read()
if not isinstance(data, bytes):
    data = data.encode("utf-8")
u.urlopen(u.Request(sys.argv[1], data, {"Content-Type": sys.argv[2]}), timeout=15).read()
' "$hp_url" "$hp_type" >/dev/null 2>&1 && return 0
            break
        fi
    done
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 15 -O /dev/null --header="Content-Type: $hp_type" --post-data="$hp_body" "$hp_url" >/dev/null 2>&1 && return 0
    fi
    return 1
}

alert_text() {
    at="RAID Guardian [$FINAL_WORD] on $HOSTNAME ($TIMESTAMP)"
    if [ -n "$ISSUES" ]; then
        at="$at$NL$(printf '%s' "$ISSUES" | awk -F'|' 'NF >= 3 { m=$3; for (i=4;i<=NF;i++) m=m"|"$i; print "- [" $1 "] " $2 ": " m }')"
    else
        at="$at${NL}All RAID arrays and disks are healthy."
    fi
    printf '%s' "$at"
}

send_alerts() {
    if [ "$TEST_ALERT" -ne 1 ]; then
        [ "$SEND_ALERTS" -eq 1 ] || return 0
        [ "$WORST_STATE" -eq "$STATE_OK" ] && [ "$ALERT_ON_OK" != "1" ] && return 0
    fi
    sa_text=$(alert_text)
    sa_fail=0

    if [ -n "$ALERT_WEBHOOK_URL" ]; then
        case "$ALERT_WEBHOOK_FORMAT" in
            discord) sa_body="{\"content\":\"$(json_esc "$sa_text")\"}" ;;
            json)    sa_body="$(build_json)" ;;
            *)       sa_body="{\"text\":\"$(json_esc "$sa_text")\"}" ;;
        esac
        if ! http_post "$ALERT_WEBHOOK_URL" "application/json" "$sa_body"; then
            echo "WARNING: webhook alert failed (on ESXi enable outbound HTTP: esxcli network firewall ruleset set -e true -r httpClient)" >&2
            sa_fail=1
        fi
    fi

    if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        sa_body="{\"chat_id\":\"$(json_esc "$TELEGRAM_CHAT_ID")\",\"text\":\"$(json_esc "$sa_text")\",\"disable_web_page_preview\":true}"
        if ! http_post "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage" "application/json" "$sa_body"; then
            echo "WARNING: Telegram alert failed (check token/chat id and outbound HTTPS)" >&2
            sa_fail=1
        fi
    fi

    if [ -n "$ALERT_EMAIL" ]; then
        sa_subject="RAID Guardian [$FINAL_WORD] - $HOSTNAME"
        if command -v mail >/dev/null 2>&1; then
            printf '%s\n\n%s\n' "$sa_text" "$(plain_report)" | mail -s "$sa_subject" "$ALERT_EMAIL" 2>/dev/null || sa_fail=1
        elif command -v sendmail >/dev/null 2>&1; then
            { printf 'Subject: %s\nTo: %s\n\n' "$sa_subject" "$ALERT_EMAIL"; printf '%s\n\n%s\n' "$sa_text" "$(plain_report)"; } | sendmail -t 2>/dev/null || sa_fail=1
        else
            echo "WARNING: ALERT_EMAIL is set but neither 'mail' nor 'sendmail' exists on this host (stock ESXi has none - use a webhook or Telegram)" >&2
            sa_fail=1
        fi
    fi
    return $sa_fail
}

to_syslog() {
    [ "$SYSLOG" = "1" ] || return 0
    command -v logger >/dev/null 2>&1 || return 0
    case "$WORST_STATE" in 0) pri="daemon.info" ;; 1) pri="daemon.warning" ;; *) pri="daemon.crit" ;; esac
    logger -t raidguardian -p "$pri" "Status: $FINAL_WORD ($CHECKED checked)" 2>/dev/null
    printf '%s' "$ISSUES" | while IFS='|' read -r lvl src msg; do
        [ -n "$lvl" ] && logger -t raidguardian -p "$pri" "[$lvl] $src: $msg" 2>/dev/null
    done
}

# ----------------------------------------------------------------------------
# Output
# ----------------------------------------------------------------------------
plain_report() { printf '%s' "$REPORT"; }

colorize() {
    if [ "$USE_COLOR" = "always" ]; then
        esc=$(printf '\033')
        sed -e "s/\[CRIT\]/${esc}[0;31m[CRIT]${esc}[0m/g" \
            -e "s/\[WARN\]/${esc}[1;33m[WARN]${esc}[0m/g" \
            -e "s/\[OK\]/${esc}[0;32m[OK]${esc}[0m/g" \
            -e "s/^\(---.*---\)\$/${esc}[0;34m\1${esc}[0m/" \
            -e "s/^\(   - CRIT:.*\)\$/${esc}[0;31m\1${esc}[0m/" \
            -e "s/^\(   - WARN:.*\)\$/${esc}[1;33m\1${esc}[0m/"
    else
        cat
    fi
}

build_json() {
    printf '{"tool":"raidguardian","version":"%s","host":"%s","timestamp":"%s","status":"%s","checked":%s,"temp_thresholds":{"controller_warn_c":%s,"controller_crit_c":%s,"drive_warn_c":%s,"drive_crit_c":%s},"controllers":[%s]}\n' \
        "$VERSION" "$(json_esc "$HOSTNAME")" "$TIMESTAMP" "$FINAL_WORD" "$CHECKED" \
        "$CTRL_TEMP_WARN_C" "$CTRL_TEMP_CRIT_C" "$DRIVE_TEMP_WARN_C" "$DRIVE_TEMP_CRIT_C" "$JSON_ITEMS"
}

print_report() {
    line="=============================================================="
    {
        echo "$line"
        echo " RAID Guardian v$VERSION"
        echo " Host       : $HOSTNAME"
        echo " Date       : $TIMESTAMP"
        echo " Temp Limits: controller WARN>=${CTRL_TEMP_WARN_C}C CRIT>=${CTRL_TEMP_CRIT_C}C | drive WARN>=${DRIVE_TEMP_WARN_C}C CRIT>=${DRIVE_TEMP_CRIT_C}C"
        echo "$line"
        printf '%s' "$REPORT"
        echo ""
        echo "$line"
        echo " Overall Status: [$FINAL_WORD]"
        if [ -n "$ISSUES" ]; then
            printf '%s' "$ISSUES" | awk -F'|' 'NF >= 3 { m=$3; for (i=4;i<=NF;i++) m=m"|"$i; print "   - " $1 ": " $2 ": " m }'
        fi
        echo "$line"
    } | colorize
}

# ----------------------------------------------------------------------------
# Log rotation & locking
# ----------------------------------------------------------------------------
rotate_log() {
    [ -f "$LOG_FILE" ] || return 0
    lines=$(wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' ')
    [ -n "$lines" ] && [ "$lines" -gt "$MAX_LOG_LINES" ] || return 0
    tail -n "$((MAX_LOG_LINES / 2))" "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null \
        && mv "${LOG_FILE}.tmp" "$LOG_FILE"
}

write_log() {
    lw_dir=$(dirname "$LOG_FILE")
    [ -d "$lw_dir" ] || mkdir -p "$lw_dir" 2>/dev/null
    {
        echo "$TIMESTAMP | $HOSTNAME | Status: $FINAL_WORD | checked: $CHECKED"
        printf '%s' "$ISSUES" | awk -F'|' -v ts="$TIMESTAMP" -v h="$HOSTNAME" 'NF >= 3 { m=$3; for (i=4;i<=NF;i++) m=m"|"$i; print ts " | " h " |   " $1 " " $2 ": " m }'
    } >> "$LOG_FILE" 2>/dev/null || echo "WARNING: cannot write log file $LOG_FILE" >&2
}

release_lock() {
    [ -n "$LOCK_DIR" ] || return 0
    rm -f "$LOCK_DIR/pid" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
}

acquire_lock() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        echo $$ > "$LOCK_DIR/pid" 2>/dev/null
    else
        old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
            echo "Another RAID Guardian run is in progress (pid $old_pid). Exiting." >&2
            exit $STATE_WARN
        fi
        # stale lock left by a killed run - take it over
        release_lock
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            echo "Cannot create lock $LOCK_DIR. Exiting." >&2
            exit 3
        fi
        echo $$ > "$LOCK_DIR/pid" 2>/dev/null
    fi
    trap 'release_lock' EXIT
    trap 'release_lock; exit 3' INT TERM HUP
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
SSACLI_BIN=$(resolve_tool "$SSACLI_BIN" \
    /opt/smartstorageadmin/ssacli/bin/ssacli /opt/hp/hpssacli/bin/hpssacli \
    /opt/hp/hpacucli/bin/hpacucli /usr/sbin/ssacli ssacli hpssacli hpacucli)
PERCCLI_BIN=$(resolve_tool "$PERCCLI_BIN" \
    /opt/lsi/perccli/perccli /opt/lsi/perccli/perccli64 /opt/lsi/perccli64/perccli64 \
    /opt/lsi/perccli2/perccli2 /opt/dell/perccli/perccli64 /opt/dell/perccli/perccli \
    /opt/MegaRAID/perccli/perccli64 perccli64 perccli perccli2)
STORCLI_BIN=$(resolve_tool "$STORCLI_BIN" \
    /opt/lsi/storcli/storcli /opt/lsi/storcli/storcli64 /opt/lsi/storcli64/storcli64 \
    /opt/lsi/storcli2/storcli2 /opt/MegaRAID/storcli/storcli64 /opt/MegaRAID/storcli/storcli \
    storcli64 storcli storcli2)
ARCCONF_BIN=$(resolve_tool "$ARCCONF_BIN" \
    /opt/pmc/arcconf /opt/pmc/bin/arcconf /opt/microsemi/arcconf /opt/adaptec/arcconf \
    /usr/StorMan/arcconf /opt/StorMan/arcconf /usr/Arcconf/arcconf arcconf)
case "$ESXCLI_BIN" in
    none|off|0) ESXCLI_BIN="" ;;
    "") if [ "$(uname -s 2>/dev/null)" = "VMkernel" ]; then
            ESXCLI_BIN=$(find_binary /bin/esxcli /sbin/esxcli /bin/localcli /sbin/localcli esxcli localcli)
        fi ;;
esac
[ "$ENABLE_ESXCLI" = "1" ] || ESXCLI_BIN=""

if [ "$MODE" = "detect" ]; then
    echo "RAID Guardian v$VERSION - detection on $HOSTNAME"
    echo "  Platform : $(uname -s 2>/dev/null) $(uname -r 2>/dev/null)"
    echo "  Config   : ${CONFIG_FILE:-none (defaults)}"
    echo "  ssacli   : ${SSACLI_BIN:-not found}"
    echo "  perccli  : ${PERCCLI_BIN:-not found}"
    echo "  storcli  : ${STORCLI_BIN:-not found}"
    echo "  arcconf  : ${ARCCONF_BIN:-not found}"
    echo "  esxcli   : ${ESXCLI_BIN:-not found / not ESXi}"
    if [ -n "$ESXCLI_BIN" ]; then
        echo ""
        echo "  Storage adapters (and the tool each one needs):"
        "$ESXCLI_BIN" storage core adapter list 2>/dev/null | awk 'NR > 2 && $1 ~ /^vmhba/ { d=$0; i=index(d, "("); print $1 "|" $2 "|" (i ? substr(d, i) : "") }' \
        | while IFS='|' read -r hba drv desc; do
            need=$(adapter_tool "$drv" "$desc")
            if [ -z "$need" ]; then st="no RAID tool needed (covered by esxcli)"
            elif tool_installed "$need"; then st="OK - $need installed"
            else st="MISSING - $(tool_hint "$need")"; fi
            echo "    $hba $drv $desc"
            echo "        -> $st"
        done
    fi
    exit 0
fi

if [ "$TEST_ALERT" -eq 1 ]; then
    FINAL_WORD="TEST"
    ISSUES="OK|test|This is a test alert from RAID Guardian v$VERSION$NL"
    if [ -z "$ALERT_WEBHOOK_URL$TELEGRAM_BOT_TOKEN$ALERT_EMAIL" ]; then
        echo "No alert channel configured (ALERT_WEBHOOK_URL, TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID, ALERT_EMAIL)." >&2
        exit 3
    fi
    if send_alerts; then echo "Test alert sent."; exit 0; else echo "Test alert FAILED (see warnings above)." >&2; exit 3; fi
fi

acquire_lock

[ -n "$SSACLI_BIN" ]  && check_ssacli "$SSACLI_BIN"
[ -n "$PERCCLI_BIN" ] && check_megaraid_cli "Dell PERC" "$PERCCLI_BIN"
# perccli and storcli talk to the same MegaRAID controllers. When both are
# installed, storcli only runs if perccli found nothing (avoids double alerts).
if [ -n "$STORCLI_BIN" ] && [ "$MR_CTRLS" -eq 0 ]; then
    check_megaraid_cli "Broadcom MegaRAID" "$STORCLI_BIN"
fi
[ -n "$ARCCONF_BIN" ] && check_arcconf "$ARCCONF_BIN"
[ -n "$ESXCLI_BIN" ]  && check_esxcli

if [ "$CHECKED" -eq 0 ]; then
    raise_state $STATE_WARN
    ISSUES="${ISSUES}WARN|$HOSTNAME|No supported RAID tool found and this is not an ESXi host (ssacli/perccli/storcli/arcconf/esxcli)$NL"
    out ""
    out "No supported RAID tool found (ssacli / perccli / storcli / arcconf) and esxcli is not available."
    out "Run with --detect to see what was searched, or set *_BIN in the config file."
fi

FINAL_WORD=$(state_word "$WORST_STATE")

case "$MODE" in
    json)   build_json ;;
    report) print_report ;;
    quiet)  : ;;
esac

send_alerts
to_syslog
write_log
rotate_log
[ -n "$DEBUG_DIR" ] && echo "Debug output saved in $DEBUG_DIR" >&2

exit "$WORST_STATE"
