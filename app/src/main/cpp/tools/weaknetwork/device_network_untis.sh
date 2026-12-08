#!/system/bin/sh
set -u

SCRIPT_PATH="$0"
case "$SCRIPT_PATH" in
    */*) ;;
    *)
        if [ -f "$SCRIPT_PATH" ]; then
            SCRIPT_PATH="./$SCRIPT_PATH"
        else
            SCRIPT_PATH="$(command -v "$SCRIPT_PATH" 2>/dev/null)" \
                || { echo "ERROR: Could not resolve the script path." >&2; exit 1; }
        fi
        ;;
esac
SCRIPT_DIR="$(CDPATH= cd -P "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd)" \
    || { echo "ERROR: Could not resolve the script directory." >&2; exit 1; }
SCRIPT_PATH="$SCRIPT_DIR/$(basename "$SCRIPT_PATH")"
BASE="$SCRIPT_DIR"
STATE="$BASE/device_network_untis.state"
STATUS="$BASE/device_network_untis.status"
LOG="$BASE/device_network_untis.log"
IFACE=""
MARK="0x40000000"
APP_BLOCK_CHAIN="DNU_APP_BLOCK"
APP_BLOCK_STATE="$BASE/device_network_untis.block"
APP_CACHE_FILE="$BASE/device_network_untis.app_display"
APP_CACHE_REFRESH_PID=""
MODE_TIMED="timed"
MODE_INTERACTIVE="interactive"
MODE_GLOBAL="global"
MODE_RATE_ALL="rate_all"
PACKAGE_GLOBAL="all"
PACKAGE_ALL_NON_SYSTEM="all_non_system"
TC_ROOT_HANDLE="1:"
TC_PARENT_CLASS="1:1"
TC_APP_CLASS="1:10"
TC_DEFAULT_CLASS="1:30"
TC_DEFAULT_FLOW="30"
TC_NETEM_HANDLE="10:"
TC_PARENT_RATE="4000mbit"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

print_scheduling_field() {
    printf '  %-34s | %s\n' "$1" "$2"
}

show_scheduling_info() {
    SCHED_PID="$1"
    SCHED_TITLE="$2"
    echo
    echo "===== $SCHED_TITLE (PID $SCHED_PID) ====="
    if [ ! -d "/proc/$SCHED_PID" ]; then
        echo "进程信息不可用：/proc/$SCHED_PID 不存在。"
        return 1
    fi

    printf '  %-34s | %s\n' "Field" "Value"
    printf '%s\n' '  -----------------------------------+-------------------------------------------'
    if [ -r "/proc/$SCHED_PID/status" ]; then
        for SCHED_STATUS_FIELD in Name State Pid PPid Uid NSpid; do
            SCHED_STATUS_VALUE="$(awk -F: -v field="$SCHED_STATUS_FIELD" '
                $1 == field {
                    sub(/^[[:space:]]*/, "", $2)
                    print $2
                    found=1
                    exit
                }
                END {
                    if (!found) print "不可读取/未提供"
                }
            ' "/proc/$SCHED_PID/status")"
            print_scheduling_field "$SCHED_STATUS_FIELD" "$SCHED_STATUS_VALUE"
        done
    else
        print_scheduling_field "status" "不可读取"
    fi

    for SCHED_FILE in oom_score_adj oom_score oom_adj cpuset; do
        if [ -r "/proc/$SCHED_PID/$SCHED_FILE" ]; then
            SCHED_FILE_VALUE="$(cat "/proc/$SCHED_PID/$SCHED_FILE" 2>/dev/null)"
        else
            SCHED_FILE_VALUE="不可读取/内核未提供"
        fi
        print_scheduling_field "$SCHED_FILE" "$SCHED_FILE_VALUE"
    done

    SCHED_CGROUP2_PATH=""
    if [ -r "/proc/$SCHED_PID/cgroup" ]; then
        while IFS= read -r SCHED_CGROUP_LINE; do
            print_scheduling_field "cgroup member" "$SCHED_CGROUP_LINE"
        done < "/proc/$SCHED_PID/cgroup"
        SCHED_CGROUP2_PATH="$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' "/proc/$SCHED_PID/cgroup")"
    else
        print_scheduling_field "cgroup member" "unavailable"
    fi

    SCHED_CGROUP2_MOUNT="$(awk '$3 == "cgroup2" { print $2; exit }' /proc/mounts 2>/dev/null)"
    if [ -n "$SCHED_CGROUP2_PATH" ] && [ -n "$SCHED_CGROUP2_MOUNT" ]; then
        SCHED_CGROUP2_DIR="${SCHED_CGROUP2_MOUNT}${SCHED_CGROUP2_PATH}"
        print_scheduling_field "cgroup v2 path" "$SCHED_CGROUP2_DIR"
        for SCHED_CONTROL in cpu.weight cpu.max cpuset.cpus.effective cpuset.mems.effective memory.high memory.max; do
            if [ -r "$SCHED_CGROUP2_DIR/$SCHED_CONTROL" ]; then
                SCHED_CONTROL_VALUE="$(cat "$SCHED_CGROUP2_DIR/$SCHED_CONTROL" 2>/dev/null)"
                print_scheduling_field "cgroup v2 $SCHED_CONTROL" "$SCHED_CONTROL_VALUE"
            fi
        done
    else
        print_scheduling_field "cgroup v2" "unified hierarchy or mount not found"
    fi

    for SCHED_STATUS_FIELD in Cpus_allowed_list Mems_allowed_list; do
        if [ -r "/proc/$SCHED_PID/status" ]; then
            SCHED_STATUS_VALUE="$(awk -F: -v field="$SCHED_STATUS_FIELD" '
                $1 == field {
                    sub(/^[[:space:]]*/, "", $2)
                    print $2
                    found=1
                    exit
                }
                END {
                    if (!found) print "不可读取/未提供"
                }
            ' "/proc/$SCHED_PID/status")"
        else
            SCHED_STATUS_VALUE="不可读取"
        fi
        print_scheduling_field "$SCHED_STATUS_FIELD" "$SCHED_STATUS_VALUE"
    done

    if [ -r "/proc/$SCHED_PID/sched" ]; then
        for SCHED_KEY in policy prio se.load.weight; do
            SCHED_VALUE="$(awk -F: -v key="$SCHED_KEY" '
                {
                    field=$1
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", field)
                    if (field == key) {
                        value=$2
                        sub(/^[[:space:]]*/, "", value)
                        print value
                        found=1
                        exit
                    }
                }
                END {
                    if (!found) print "不可读取/未提供"
                }
            ' "/proc/$SCHED_PID/sched")"
            print_scheduling_field "$SCHED_KEY" "$SCHED_VALUE"
        done
    else
        print_scheduling_field "policy / prio" "sched 不可读取"
    fi
    echo
}

valid_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_params() {
    PKG="$1"
    LOSS_PERCENT="$2"
    DELAY_MS="$3"
    JITTER_MS="$4"
    DURATION_SECONDS="$5"

    case "$PKG" in
        "$PACKAGE_GLOBAL"|"$PACKAGE_ALL_NON_SYSTEM") ;;
        ''|*[!a-zA-Z0-9._]*) die "Invalid Android package name." ;;
    esac
    valid_uint "$LOSS_PERCENT" && [ "${#LOSS_PERCENT}" -le 3 ] && [ "$LOSS_PERCENT" -le 100 ] \
        || die "Loss must be an integer from 0 to 100."
    valid_uint "$DELAY_MS" && [ "${#DELAY_MS}" -le 6 ] && [ "$DELAY_MS" -le 600000 ] \
        || die "Delay must be an integer from 0 to 600000 ms."
    valid_uint "$JITTER_MS" && [ "${#JITTER_MS}" -le 6 ] && [ "$JITTER_MS" -le 600000 ] \
        || die "Jitter must be an integer from 0 to 600000 ms."
    if [ "$DURATION_SECONDS" != "infinite" ]; then
        valid_uint "$DURATION_SECONDS" && [ "${#DURATION_SECONDS}" -le 5 ] \
            && [ "$DURATION_SECONDS" -ge 1 ] && [ "$DURATION_SECONDS" -le 86400 ] \
            || die "Duration must be 0 (no timeout) or an integer from 1 to 86400 seconds."
    fi
}

normalize_duration() {
    case "$1" in
        0) printf 'infinite' ;;
        ''|*[!0-9]*) return 1 ;;
        *) printf '%s' "$1" ;;
    esac
}

validate_rate() {
    RATE_KBIT="$1"
    valid_uint "$RATE_KBIT" && [ "${#RATE_KBIT}" -le 7 ] \
        && [ "$RATE_KBIT" -ge 1 ] && [ "$RATE_KBIT" -le 1000000 ] \
        || die "Rate must be an integer from 1 to 1000000 kbit/s."
}

clear_mark_rules_for_tool() {
    MARK_TOOL="$1"
    "$MARK_TOOL" -t mangle -S OUTPUT 2>/dev/null |
    while IFS= read -r RULE; do
        case "$RULE" in
            *"-A OUTPUT "*"${MARK}"*)
                ARGS="$(printf '%s\n' "$RULE" | sed 's/^-A OUTPUT //')"
                "$MARK_TOOL" -t mangle -D OUTPUT $ARGS >/dev/null 2>&1 || :
                ;;
        esac
    done
}

clear_mark_rules() {
    clear_mark_rules_for_tool iptables
    clear_mark_rules_for_tool ip6tables
}

clear_app_block_rules_for_tool() {
    BLOCK_TOOL="$1"
    command -v "$BLOCK_TOOL" >/dev/null 2>&1 || return 1
    BLOCK_RULES="$("$BLOCK_TOOL" -t filter -S 2>/dev/null)" || return 1
    printf '%s\n' "$BLOCK_RULES" | grep -F -x -- "-N $APP_BLOCK_CHAIN" >/dev/null 2>&1 || return 0
    while "$BLOCK_TOOL" -t filter -D OUTPUT -j "$APP_BLOCK_CHAIN" >/dev/null 2>&1; do
        :
    done
    "$BLOCK_TOOL" -t filter -F "$APP_BLOCK_CHAIN" >/dev/null 2>&1 || return 1
    "$BLOCK_TOOL" -t filter -X "$APP_BLOCK_CHAIN" >/dev/null 2>&1 || return 1
}

disable_app_egress_block() {
    BLOCK_CLEANUP_FAILED=0
    clear_app_block_rules_for_tool iptables || BLOCK_CLEANUP_FAILED=1
    clear_app_block_rules_for_tool ip6tables || BLOCK_CLEANUP_FAILED=1
    if [ "$BLOCK_CLEANUP_FAILED" -ne 0 ]; then
        echo "清除出站拦截规则失败；请检查 iptables/ip6tables 规则。" >&2
        return 1
    fi
    rm -f "$APP_BLOCK_STATE" || {
        echo "规则已清除，但无法删除拦截状态文件：$APP_BLOCK_STATE" >&2
        return 1
    }
    echo "已清除出站拦截规则。"
}

enable_app_egress_block() {
    select_app_package || return 1
    if [ -r "$APP_BLOCK_STATE" ]; then
        read -r BLOCKED_UID BLOCKED_PACKAGE < "$APP_BLOCK_STATE"
        echo "已有拦截配置：$BLOCKED_PACKAGE (UID $BLOCKED_UID)。请先选择「清除规则」。" >&2
        return 1
    fi

    APP_PACKAGE_UIDS="$(pm list packages --user 0 -U 2>/dev/null)" \
        || die "Could not enumerate installed app UIDs."
    APP_UID="$(printf '%s\n' "$APP_PACKAGE_UIDS" | awk -v prefix="package:${INPUT_PKG} uid:" '
        index($0, prefix) == 1 { print substr($0, length(prefix) + 1); exit }
    ')"
    case "$APP_UID" in
        ''|*[!0-9]*) die "Package is not installed for Android user 0: $INPUT_PKG" ;;
    esac
    UID_PACKAGE_COUNT="$(printf '%s\n' "$APP_PACKAGE_UIDS" | awk -v suffix=" uid:$APP_UID" '
        length($0) >= length(suffix) && substr($0, length($0) - length(suffix) + 1) == suffix { count++ }
        END { print count + 0 }
    ')"
    [ "$UID_PACKAGE_COUNT" = "1" ] || die "UID $APP_UID is shared; refusing to block other apps."

    if iptables -t filter -S "$APP_BLOCK_CHAIN" >/dev/null 2>&1 \
        || ip6tables -t filter -S "$APP_BLOCK_CHAIN" >/dev/null 2>&1; then
        die "An unexpected $APP_BLOCK_CHAIN already exists; refusing to replace it."
    fi

    if ! iptables -t filter -N "$APP_BLOCK_CHAIN" \
        || ! ip6tables -t filter -N "$APP_BLOCK_CHAIN" \
        || ! iptables -t filter -A "$APP_BLOCK_CHAIN" -m owner --uid-owner "$APP_UID" -j REJECT \
        || ! ip6tables -t filter -A "$APP_BLOCK_CHAIN" -m owner --uid-owner "$APP_UID" -j REJECT \
        || ! iptables -t filter -I OUTPUT 1 -j "$APP_BLOCK_CHAIN" \
        || ! ip6tables -t filter -I OUTPUT 1 -j "$APP_BLOCK_CHAIN"; then
        disable_app_egress_block >/dev/null 2>&1 || :
        die "Could not install IPv4/IPv6 outbound block rules for $INPUT_PKG."
    fi
    if ! printf '%s %s\n' "$APP_UID" "$INPUT_PKG" > "$APP_BLOCK_STATE"; then
        disable_app_egress_block >/dev/null 2>&1 || :
        die "Could not save outbound block state."
    fi
    echo "已拦截 $INPUT_PKG (UID $APP_UID) 的 IPv4/IPv6 出站流量；选择「清除规则」解除。"
}

reset_interface_qdisc() {
    RESET_IFACE="$1"
    SAVED_QDISC="${2-}"
    [ -d "/sys/class/net/$RESET_IFACE" ] || return 0

    case "$SAVED_QDISC" in
        mq|pfifo_fast|fq_codel|fq)
            tc qdisc replace dev "$RESET_IFACE" root "$SAVED_QDISC" >/dev/null 2>&1 || \
                die "Could not restore $SAVED_QDISC on $RESET_IFACE."
            return 0
            ;;
        noqueue)
            tc qdisc del dev "$RESET_IFACE" root >/dev/null 2>&1 || \
                die "Could not restore the default noqueue on $RESET_IFACE."
            return 0
            ;;
    esac

    ROOT_QDISC="$(tc qdisc show dev "$RESET_IFACE" 2>/dev/null | sed -n '1p')"
    case "$ROOT_QDISC" in
        "qdisc htb $TC_ROOT_HANDLE root"*|"qdisc netem $TC_ROOT_HANDLE root"*)
            tc qdisc del dev "$RESET_IFACE" root >/dev/null 2>&1 || :
            if ! tc qdisc replace dev "$RESET_IFACE" root mq >/dev/null 2>&1; then
                if ! tc qdisc replace dev "$RESET_IFACE" root pfifo_fast >/dev/null 2>&1; then
                    tc qdisc replace dev "$RESET_IFACE" root fq_codel >/dev/null 2>&1 || :
                fi
            fi
            ;;
    esac
}

clear_extra_rules() {
    clear_mark_rules
    reset_interface_qdisc "$IFACE"
}

clear_worker_state() {
    rm -f "$STATE" "$STATUS"
}

clear_stats_temp_files() {
    rm -f "$BASE/raw_events" "$BASE/raw_events.tmp" "$BASE/raw_events.apps" \
        "$BASE/system" "$BASE/labels"
}

stop_app_cache_refresh() {
    case "${APP_CACHE_REFRESH_PID-}" in
        ''|*[!0-9]*) return 0 ;;
    esac
    kill -TERM "$APP_CACHE_REFRESH_PID" >/dev/null 2>&1 || :
    wait "$APP_CACHE_REFRESH_PID" 2>/dev/null || :
    APP_CACHE_REFRESH_PID=""
}

clear_all_state() {
    stop_app_cache_refresh
    disable_app_egress_block >/dev/null || return 1
    clear_worker_state || return 1
    clear_stats_temp_files || return 1
    rm -f "$APP_CACHE_FILE" \
        "$APP_CACHE_FILE".packages.tmp.* \
        "$APP_CACHE_FILE".rows.tmp.* \
        "$APP_CACHE_FILE".tmp.* \
        "$APP_CACHE_FILE".uids.tmp.* \
        "$APP_CACHE_FILE".uids.sorted.tmp.* \
        "$BASE/device_network_untis.interfaces"
}

deep_cleanup() {
    SAVED_WORKER=""
    SAVED_IFACE=""
    SAVED_QDISC=""
    if [ -r "$STATE" ]; then
        read -r SAVED_IFACE SAVED_UID SAVED_QDISC SAVED_PKG SAVED_MODE SAVED_WORKER < "$STATE"
        case "$SAVED_WORKER" in
            ''|*[!0-9]*) SAVED_WORKER="" ;;
        esac
    fi

    if [ -n "$SAVED_WORKER" ]; then
        kill -TERM "$SAVED_WORKER" >/dev/null 2>&1 || :
        sleep 1
    fi

    clear_mark_rules
    if [ -n "$SAVED_IFACE" ]; then
        reset_interface_qdisc "$SAVED_IFACE" "$SAVED_QDISC"
    fi
    if [ -n "$IFACE" ] && [ "$IFACE" != "$SAVED_IFACE" ]; then
        reset_interface_qdisc "$IFACE"
    fi
    clear_worker_state
    echo "已清除弱网 MARK 规则，并恢复已记录及当前选择网卡的队列配置。"
}

cleanup_profile() {
    [ -r "$STATE" ] || {
        clear_extra_rules
        clear_worker_state
        echo "No active weak-network profile."
        return 0
    }

    read -r STATE_IFACE APP_UID SAVED_QDISC PKG MODE SAVED_WORKER < "$STATE"
    [ -n "$STATE_IFACE" ] || die "Invalid interface in saved state."

    clear_mark_rules
    reset_interface_qdisc "$STATE_IFACE" "$SAVED_QDISC"
    rm -f "$STATE" "$STATUS"
    echo "Disabled weak-network profile for ${PKG:-UID $APP_UID} on $STATE_IFACE; restored $SAVED_QDISC."
}

worker_cleanup() {
    if [ -n "${EXPECTED_TOKEN-}" ] && [ -r "$STATE" ]; then
        read -r STATE_IFACE APP_UID SAVED_QDISC PKG MODE SAVED_WORKER < "$STATE"
        [ "$SAVED_WORKER" = "$EXPECTED_TOKEN" ] || return 0
    fi
    cleanup_profile
}

run_worker() {
    IFACE="$1"
    MODE="$2"
    PKG="$3"
    LOSS_PERCENT="$4"
    DELAY_MS="$5"
    JITTER_MS="$6"
    DURATION_SECONDS="$7"
    RATE_KBIT="$8"
    validate_params "$PKG" "$LOSS_PERCENT" "$DELAY_MS" "$JITTER_MS" "$DURATION_SECONDS"
    if [ "$MODE" = "$MODE_RATE_ALL" ]; then
        validate_rate "$RATE_KBIT"
    fi
    WORKER_TOKEN="$$"

    [ "$(id -u)" = "0" ] || die "Worker must run as root."
    [ -d "/sys/class/net/$IFACE" ] || die "Network interface $IFACE does not exist."
    if [ "$MODE" = "$MODE_GLOBAL" ]; then
        APP_UID="$PACKAGE_GLOBAL"
    elif [ "$MODE" = "$MODE_RATE_ALL" ]; then
        APP_UID="$PACKAGE_ALL_NON_SYSTEM"
        [ -s "$APP_CACHE_FILE" ] || die "App display cache is unavailable."
        APP_UIDS_LINE="$(sed -n 's/^# 非系统应用 UID 缓存：//p' "$APP_CACHE_FILE")" \
            || die "Could not read cached non-system app UIDs."
        [ -n "$APP_UIDS_LINE" ] || die "Cached non-system app UIDs are unavailable."
        APP_UID_COUNT="$(printf '%s\n' "$APP_UIDS_LINE" | awk '
            NF == 0 { exit 1 }
            {
                for (i = 1; i <= NF; i++) {
                    if ($i !~ /^[0-9]+$/) exit 1
                }
                print NF
            }
        ')" || die "Invalid UID in cached non-system app list."
        APP_UIDS="$(printf '%s\n' "$APP_UIDS_LINE" | tr ' ' '\n')" \
            || die "Could not parse cached non-system app UIDs."
    else
        APP_UID="$(pm list packages --user 0 -U | sed -n "s/^package:${PKG} uid://p")"
        case "$APP_UID" in
            ''|*[!0-9]*) die "Package is not installed for Android user 0: $PKG" ;;
        esac
        UID_PACKAGES="$(pm list packages --user 0 -U | grep " uid:${APP_UID}$" | wc -l | tr -d ' ')"
        [ "$UID_PACKAGES" = "1" ] || die "UID $APP_UID is shared; refusing to affect other apps."
    fi

    ROOT_QDISC="$(tc qdisc show dev "$IFACE" | sed -n '1p')"
    case "$ROOT_QDISC" in
        "qdisc mq "*" root"*) ORIGINAL_QDISC="mq" ;;
        "qdisc pfifo_fast "*" root"*) ORIGINAL_QDISC="pfifo_fast" ;;
        "qdisc fq_codel "*" root"*) ORIGINAL_QDISC="fq_codel" ;;
        "qdisc fq "*" root"*) ORIGINAL_QDISC="fq" ;;
        "qdisc noqueue "*" root"*) ORIGINAL_QDISC="noqueue" ;;
        *) die "Unsupported root qdisc on $IFACE: $ROOT_QDISC" ;;
    esac

    printf '%s %s %s %s %s %s\n' "$IFACE" "$APP_UID" "$ORIGINAL_QDISC" "$PKG" "$MODE" "$WORKER_TOKEN" > "$STATE"
    printf 'starting %s\n' "$MODE" > "$STATUS"
    trap 'worker_cleanup' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [ "$MODE" = "$MODE_GLOBAL" ]; then
        if ! tc qdisc replace dev "$IFACE" root handle "$TC_ROOT_HANDLE" netem limit 1000 \
            delay "${DELAY_MS}ms" "${JITTER_MS}ms" loss random "${LOSS_PERCENT}%"; then
            worker_cleanup
            trap - EXIT HUP INT TERM
            die "Could not install global netem qdisc on $IFACE."
        fi
    elif ! tc qdisc replace dev "$IFACE" root handle "$TC_ROOT_HANDLE" htb default "$TC_DEFAULT_FLOW"; then
        worker_cleanup
        trap - EXIT HUP INT TERM
        die "Could not install the HTB root qdisc on $IFACE."
    else
        APP_CLASS_RATE="$TC_PARENT_RATE"
        DEFAULT_CLASS_RATE="$TC_PARENT_RATE"
        if [ "$MODE" = "$MODE_RATE_ALL" ]; then
            APP_CLASS_RATE="${RATE_KBIT}kbit"
            DEFAULT_CLASS_RATE="1kbit"
        fi

        if ! tc class add dev "$IFACE" parent "$TC_ROOT_HANDLE" classid "$TC_PARENT_CLASS" htb rate "$TC_PARENT_RATE" ceil "$TC_PARENT_RATE" \
            || ! tc class add dev "$IFACE" parent "$TC_PARENT_CLASS" classid "$TC_APP_CLASS" htb rate "$APP_CLASS_RATE" ceil "$APP_CLASS_RATE" \
            || ! tc class add dev "$IFACE" parent "$TC_PARENT_CLASS" classid "$TC_DEFAULT_CLASS" htb rate "$DEFAULT_CLASS_RATE" ceil "$TC_PARENT_RATE"; then
            worker_cleanup
            trap - EXIT HUP INT TERM
            die "Could not install HTB classes; attempted to restore $ORIGINAL_QDISC on $IFACE."
        fi

        if [ "$MODE" != "$MODE_RATE_ALL" ] \
            && ! tc qdisc add dev "$IFACE" parent "$TC_APP_CLASS" handle "$TC_NETEM_HANDLE" netem limit 1000 \
                delay "${DELAY_MS}ms" "${JITTER_MS}ms" loss random "${LOSS_PERCENT}%"; then
            worker_cleanup
            trap - EXIT HUP INT TERM
            die "Could not install netem qdisc; attempted to restore $ORIGINAL_QDISC on $IFACE."
        fi

        if ! tc filter add dev "$IFACE" parent "$TC_ROOT_HANDLE" protocol all prio 10 handle "$MARK/$MARK" fw flowid "$TC_APP_CLASS"; then
            worker_cleanup
            trap - EXIT HUP INT TERM
            die "Could not install tc traffic filter; attempted to restore $ORIGINAL_QDISC on $IFACE."
        fi

        if [ "$MODE" = "$MODE_RATE_ALL" ]; then
            for APP_UID_ITEM in $APP_UIDS; do
                case "$APP_UID_ITEM" in
                    ''|*[!0-9]*)
                        worker_cleanup
                        trap - EXIT HUP INT TERM
                        die "Invalid UID in non-system app list."
                        ;;
                esac
                if ! iptables -t mangle -A OUTPUT -m owner --uid-owner "$APP_UID_ITEM" -j MARK --set-xmark "$MARK/$MARK" \
                    || ! ip6tables -t mangle -A OUTPUT -m owner --uid-owner "$APP_UID_ITEM" -j MARK --set-xmark "$MARK/$MARK"; then
                    worker_cleanup
                    trap - EXIT HUP INT TERM
                    die "Could not mark non-system app UID $APP_UID_ITEM; attempted to restore $ORIGINAL_QDISC on $IFACE."
                fi
            done
        elif ! iptables -t mangle -A OUTPUT -m owner --uid-owner "$APP_UID" -j MARK --set-xmark "$MARK/$MARK" \
            || ! ip6tables -t mangle -A OUTPUT -m owner --uid-owner "$APP_UID" -j MARK --set-xmark "$MARK/$MARK"; then
            worker_cleanup
            trap - EXIT HUP INT TERM
            die "Could not install app traffic marks; attempted to restore $ORIGINAL_QDISC on $IFACE."
        fi
    fi

    printf 'active %s\n' "$MODE" > "$STATUS"
    if [ "$MODE" = "$MODE_GLOBAL" ]; then
        echo "Global weak-network simulation enabled on $IFACE."
    elif [ "$MODE" = "$MODE_RATE_ALL" ]; then
        echo "Non-system app egress aggregate rate limited to ${RATE_KBIT} kbit/s on $IFACE ($APP_UID_COUNT unique UIDs)."
    else
        echo "Enabled for $PKG (user 0, UID $APP_UID) on $IFACE."
    fi
    if [ "$MODE" = "$MODE_RATE_ALL" ]; then
        echo "Outbound only: ${RATE_KBIT} kbit/s."
    else
        echo "Outbound only: ${LOSS_PERCENT}% random loss, ${DELAY_MS} ms delay, ${JITTER_MS} ms jitter."
    fi
    if [ "$DURATION_SECONDS" = "infinite" ]; then
        echo "No timeout: remains active until option 2 is selected."
        while [ -e "$STATE" ]; do
            sleep 1
        done
    else
        echo "Timed mode: automatically ends after ${DURATION_SECONDS} seconds."
        REMAINING="$DURATION_SECONDS"
        while [ "$REMAINING" -gt 0 ] && [ -e "$STATE" ]; do
            sleep 1
            REMAINING=$((REMAINING - 1))
        done
    fi

    worker_cleanup || die "Cleanup failed; run option 2 to retry."
    trap - EXIT HUP INT TERM
    echo "Weak-network simulation is off."
}

start_worker() {
    MODE="$1"
    PKG="$2"
    LOSS_PERCENT="$3"
    DELAY_MS="$4"
    JITTER_MS="$5"
    DURATION_SECONDS="$6"
    RATE_KBIT="${7-0}"

    deep_cleanup >/dev/null
    LOG_START_LINE="$(wc -l < "$LOG" | tr -d ' ')"

    setsid sh "$SCRIPT_PATH" __worker "$IFACE" "$MODE" "$PKG" "$LOSS_PERCENT" "$DELAY_MS" "$JITTER_MS" "$DURATION_SECONDS" "$RATE_KBIT" \
        </dev/null >>"$LOG" 2>&1 &
    LAUNCH_PID=$!

    ATTEMPT=0
    while [ "$ATTEMPT" -lt 40 ]; do
        if [ -r "$STATUS" ]; then
            read -r WORKER_STATUS WORKER_MODE < "$STATUS"
            if [ "$WORKER_STATUS" = "active" ]; then
                echo "Background worker started (PID $LAUNCH_PID, mode $WORKER_MODE)."
                echo "Log: $LOG"
                if [ -r "$STATE" ]; then
                    read -r WORKER_IFACE WORKER_UID WORKER_QDISC WORKER_PKG WORKER_STATE_MODE WORKER_PID < "$STATE"
                    show_scheduling_info "$WORKER_PID" "后台 worker"
                fi
                return 0
            fi
            if [ "$WORKER_STATUS" = "starting" ] && ! kill -0 "$LAUNCH_PID" 2>/dev/null; then
                cat "$LOG"
                die "Background worker exited during setup."
            fi
        elif ! kill -0 "$LAUNCH_PID" 2>/dev/null; then
            if sed -n "$((LOG_START_LINE + 1)),\$p" "$LOG" | grep -q "Weak-network simulation is off."; then
                echo "Background worker started and completed its timer."
                cat "$LOG"
                return 0
            fi
            cat "$LOG"
            die "Background worker exited during setup."
        fi
        sleep 1
        ATTEMPT=$((ATTEMPT + 1))
    done
    echo "Worker launched (PID $LAUNCH_PID); setup is taking longer than expected."
    echo "Check $LOG or choose option 2 to stop it."
}

select_network_interface() {
    INTERFACE_FILE="$BASE/device_network_untis.interfaces"
    : > "$INTERFACE_FILE"
    for NETWORK_PATH in /sys/class/net/*; do
        [ -e "$NETWORK_PATH" ] || continue
        printf '%s\n' "${NETWORK_PATH##*/}" >> "$INTERFACE_FILE"
    done
    INTERFACE_COUNT="$(wc -l < "$INTERFACE_FILE" | tr -d ' ')"
    [ "$INTERFACE_COUNT" -gt 0 ] || die "No network interfaces found."

    DEFAULT_IFACE=""
    if [ -d /sys/class/net/wlan0 ]; then
        DEFAULT_IFACE="wlan0"
    else
        DEFAULT_IFACE="$(ip route show default 2>/dev/null |
            awk '{ for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }')"
        if [ -z "$DEFAULT_IFACE" ] || [ ! -d "/sys/class/net/$DEFAULT_IFACE" ]; then
            DEFAULT_IFACE="$(ip -6 route show default 2>/dev/null |
                awk '{ for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }')"
        fi
        if [ -z "$DEFAULT_IFACE" ] || [ ! -d "/sys/class/net/$DEFAULT_IFACE" ]; then
            DEFAULT_IFACE="$(awk '$0 != "lo" { print; exit }' "$INTERFACE_FILE")"
        fi
        if [ -z "$DEFAULT_IFACE" ]; then
            DEFAULT_IFACE="$(sed -n '1p' "$INTERFACE_FILE")"
        fi
    fi

    DEFAULT_INDEX="$(awk -v iface="$DEFAULT_IFACE" '$0 == iface { print NR; exit }' "$INTERFACE_FILE")"
    [ -n "$DEFAULT_INDEX" ] || DEFAULT_INDEX=1
    echo "可用网卡："
    INTERFACE_INDEX=0
    while IFS= read -r NETWORK_NAME; do
        [ -n "$NETWORK_NAME" ] || continue
        INTERFACE_INDEX=$((INTERFACE_INDEX + 1))
        if [ "$NETWORK_NAME" = "$DEFAULT_IFACE" ]; then
            printf '%s. %s (默认)\n' "$INTERFACE_INDEX" "$NETWORK_NAME"
        else
            printf '%s. %s\n' "$INTERFACE_INDEX" "$NETWORK_NAME"
        fi
    done < "$INTERFACE_FILE"
    printf '选择网卡序号，直接回车使用默认网卡 %s: ' "$DEFAULT_IFACE"
    IFS= read -r INTERFACE_CHOICE || die "Could not read network interface selection."
    if [ -z "$INTERFACE_CHOICE" ]; then
        INTERFACE_CHOICE="$DEFAULT_INDEX"
    fi
    if ! valid_uint "$INTERFACE_CHOICE" || [ "${#INTERFACE_CHOICE}" -gt 5 ] \
        || [ "$INTERFACE_CHOICE" -lt 1 ] || [ "$INTERFACE_CHOICE" -gt "$INTERFACE_COUNT" ]; then
        rm -f "$INTERFACE_FILE"
        die "Invalid network interface selection."
    fi
    IFACE="$(sed -n "${INTERFACE_CHOICE}p" "$INTERFACE_FILE")"
    rm -f "$INTERFACE_FILE"
    [ -n "$IFACE" ] || die "Could not resolve selected network interface."
    echo "已选择网卡：$IFACE"
}

show_network_data_mode() {
    echo "===== 当前数据模式 ====="
    CONNECTIVITY_DUMP="$(dumpsys connectivity 2>/dev/null)" || CONNECTIVITY_DUMP=""
    if [ -z "$CONNECTIVITY_DUMP" ]; then
        echo "无法读取默认网络状态。"
        echo
        return 0
    fi

    ACTIVE_NETWORK_ID="$(printf '%s\n' "$CONNECTIVITY_DUMP" |
        awk '/^Active default network:/ { print $NF; exit }')"
    if [ -z "$ACTIVE_NETWORK_ID" ]; then
        echo "当前没有活动的默认网络。"
        echo
        return 0
    fi

    ACTIVE_NETWORK_KIND="$(printf '%s\n' "$CONNECTIVITY_DUMP" |
        awk -v id="$ACTIVE_NETWORK_ID" '
            index($0, "NetworkAgentInfo{network{" id "}") {
                if (index($0, "Transports: WIFI") || index($0, "ni{WIFI CONNECTED")) {
                    print "wifi"
                    exit
                }
                if (index($0, "Transports: CELLULAR") ||
                    index($0, "ni{MOBILE CONNECTED") ||
                    index($0, "ni{CELLULAR CONNECTED")) {
                    print "cellular"
                    exit
                }
                print "other"
                exit
            }
        ')"

    case "$ACTIVE_NETWORK_KIND" in
        wifi)
            WIFI_STATUS="$(cmd wifi status 2>/dev/null)" || WIFI_STATUS=""
            WIFI_SSID="$(printf '%s\n' "$WIFI_STATUS" | awk '
                {
                    line=$0
                    if (line ~ /[Ww][Ii][Ff][Ii] is connected to "/) {
                        sub(/^.*connected to "/, "", line)
                        sub(/".*$/, "", line)
                        print line
                        exit
                    }
                    if (line ~ /SSID: "/) {
                        sub(/^.*SSID: "/, "", line)
                        sub(/".*$/, "", line)
                        if (line != "" && line != "<unknown ssid>") {
                            print line
                            exit
                        }
                    }
                }
            ')"
            if [ -n "$WIFI_SSID" ]; then
                printf '模式：Wi-Fi；SSID：%s\n\n' "$WIFI_SSID"
            else
                echo "模式：Wi-Fi；SSID：无法读取。"
                echo
            fi
            ;;
        cellular)
            OPERATOR_CODES="$(getprop gsm.operator.numeric 2>/dev/null)"
            OPERATOR_CODE="$(printf '%s\n' "$OPERATOR_CODES" |
                awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "") { print $i; exit } }')"
            if [ -z "$OPERATOR_CODE" ]; then
                echo "模式：移动数据；运营商代号：无法读取。"
                echo
            else
                printf '模式：移动数据；运营商代号：%s\n\n' "$OPERATOR_CODE"
            fi
            ;;
        other)
            printf '默认网络类型：其他（网络 ID %s），不是 Wi-Fi 或移动数据。\n\n' "$ACTIVE_NETWORK_ID"
            ;;
        *)
            printf '无法确定默认网络类型（网络 ID %s）。\n\n' "$ACTIVE_NETWORK_ID"
            ;;
    esac
}

show_active_configurations() {
    echo "===== 已启用配置（当前选择网卡：$IFACE）====="
    ACTIVE_CONFIG_COUNT=0
    if [ -r "$STATE" ]; then
        read -r ACTIVE_IFACE ACTIVE_UID ACTIVE_QDISC ACTIVE_PKG ACTIVE_MODE ACTIVE_PID < "$STATE"
        ACTIVE_STATUS="unknown"
        if [ -r "$STATUS" ]; then
            read -r ACTIVE_STATUS ACTIVE_STATUS_MODE < "$STATUS"
        fi

        case "$ACTIVE_MODE" in
            "$MODE_TIMED")
                ACTIVE_CATEGORY="应用级定时弱网"
                ACTIVE_TARGET="$ACTIVE_PKG"
                ;;
            "$MODE_INTERACTIVE")
                ACTIVE_CATEGORY="应用级交互弱网"
                ACTIVE_TARGET="$ACTIVE_PKG"
                ;;
            "$MODE_GLOBAL")
                ACTIVE_CATEGORY="全局弱网"
                ACTIVE_TARGET="全部应用"
                ;;
            "$MODE_RATE_ALL")
                ACTIVE_CATEGORY="非系统应用总限速"
                ACTIVE_TARGET="全部非系统应用"
                ;;
            *)
                ACTIVE_CATEGORY="未知配置（$ACTIVE_MODE）"
                ACTIVE_TARGET="${ACTIVE_PKG:-未知}"
                ;;
        esac
        case "${ACTIVE_STATUS-unknown}" in
            active) ACTIVE_STATUS_TEXT="已开启" ;;
            starting) ACTIVE_STATUS_TEXT="启动中" ;;
            *) ACTIVE_STATUS_TEXT="状态未知" ;;
        esac
        printf '[%s] 类别：%s；目标应用：%s；网卡：%s；UID：%s\n' \
            "$ACTIVE_STATUS_TEXT" "$ACTIVE_CATEGORY" "$ACTIVE_TARGET" "$ACTIVE_IFACE" "$ACTIVE_UID"
        ACTIVE_CONFIG_COUNT=$((ACTIVE_CONFIG_COUNT + 1))
    fi

    if [ -r "$APP_BLOCK_STATE" ]; then
        read -r ACTIVE_BLOCK_UID ACTIVE_BLOCK_PKG < "$APP_BLOCK_STATE"
        printf '[已配置] 类别：拦截出站；目标应用：%s；UID：%s；协议：IPv4/IPv6\n' \
            "$ACTIVE_BLOCK_PKG" "$ACTIVE_BLOCK_UID"
        ACTIVE_CONFIG_COUNT=$((ACTIVE_CONFIG_COUNT + 1))
    else
        echo "[未开启] 类别：拦截出站"
    fi

    if [ "$ACTIVE_CONFIG_COUNT" -eq 0 ]; then
        echo "当前没有已开启的弱网或限速配置。"
    fi
    echo
}

confirm() {
    printf '确认执行？输入 y 确认，其他键取消: '
    IFS= read -r ANSWER || exit 1
    case "$ANSWER" in
        y|Y|yes|YES) return 0 ;;
        *) echo "已取消。"; return 1 ;;
    esac
}

select_app_package() {
    if [ ! -s "$APP_CACHE_FILE" ]; then
        echo "应用缓存尚不可用；未等待后台刷新，请稍后重试。" >&2
        return 1
    fi
    APP_CACHE_SNAPSHOT="$(sed '/^# 非系统应用 UID 缓存：/d' "$APP_CACHE_FILE")" || {
        echo "读取应用显示缓存失败。" >&2
        return 1
    }
    APP_LINE_COUNT="$(printf '%s\n' "$APP_CACHE_SNAPSHOT" | wc -l | tr -d ' ')"
    APP_CACHE_HEADER="$(printf '%s\n' "$APP_CACHE_SNAPSHOT" | sed -n '1p')"
    case "$APP_CACHE_HEADER" in
        '# 缓存刷新完成时间：'*) APP_HEADER_LINES=1 ;;
        *) APP_HEADER_LINES=0 ;;
    esac
    APP_COUNT=$((APP_LINE_COUNT - APP_HEADER_LINES))
    if [ "$APP_COUNT" -le 0 ]; then
        echo "没有找到已安装的非系统应用。" >&2
        return 1
    fi

    echo "请选择已安装的非系统应用："
    printf '%s\n' "$APP_CACHE_SNAPSHOT"

    printf '输入应用序号 [1-%s]: ' "$APP_COUNT"
    IFS= read -r APP_CHOICE || {
        return 1
    }
    if ! valid_uint "$APP_CHOICE" || [ "${#APP_CHOICE}" -gt 5 ] \
        || [ "$APP_CHOICE" -lt 1 ] || [ "$APP_CHOICE" -gt "$APP_COUNT" ]; then
        echo "无效的应用序号。" >&2
        return 1
    fi

    APP_CACHE_ENTRY="$(printf '%s\n' "$APP_CACHE_SNAPSHOT" |
        sed -n "$((APP_CHOICE + APP_HEADER_LINES))p")"
    INPUT_PKG="$(printf '%s\n' "$APP_CACHE_ENTRY" | sed 's/^[0-9][0-9]*\. //; s,/.*,,' )"
    [ -n "$INPUT_PKG" ] || {
        echo "无法读取所选应用包名。" >&2
        return 1
    }
}

prompt_common() {
    select_app_package || return 1
    prompt_network_params
}

prompt_network_params() {
    printf '随机丢包百分比 (0-100): '
    IFS= read -r INPUT_LOSS || exit 1
    printf '延迟毫秒 (0-600000): '
    IFS= read -r INPUT_DELAY || exit 1
    printf '抖动毫秒 (0-600000): '
    IFS= read -r INPUT_JITTER || exit 1
}

show_help() {
    echo
    echo "使用帮助："
    echo "脚本仅作用于启动时选择的网卡；应用级仅限制目标应用的出站流量，全局模式影响该网卡全部应用。"
    echo "运行脚本需要 root 权限；请通过 su 启动。"
    echo
    echo "1. 开启弱网（后台运行，可定时或持续）"
    echo "   从已安装非系统应用列表中按序号选择，再输入参数和持续秒数；输入 0 表示持续运行，选择 2 关闭。"
    echo "2. 关闭弱网"
    echo "   关闭当前应用级或全局弱网，并恢复网卡原队列。"
    echo "3. 交互模式"
    echo "   从已安装非系统应用列表中按序号选择，再输入随机丢包率、延迟和抖动；持续运行，直到选择 2。"
    echo "4. 全局弱网"
    echo "   对所选网卡上的全部应用持续模拟弱网，参数与交互模式相同；选择 2 关闭。与应用级互斥。"
    echo "5. 非系统应用总限速"
    echo "   将所有已安装非系统应用的 UID 流量汇总后，共享一个输入的 kbps 出站上限；选择 2 关闭。"
    echo "   按 UID 标记会涵盖相应应用的全部进程，不能单独区分 UI 线程；共享 UID 的包也会一起受限。"
    echo "   UID 列表由脚本启动时生成的缓存提供；开始限速前会等待缓存刷新完成。"
    echo "6. 清除残留"
    echo "   清除弱网规则、应用出站拦截、应用缓存、状态文件及统计临时文件。"
    echo "7. 使用统计"
    echo "   显示最近 24 小时内非系统应用活动进入前台/结束记录；排除包名含 miui 的应用。"
    echo "   组件显示为主包名/组件短名；尝试查询应用名称，无法获取时明确显示未查询到。"
    echo "   回车刷新，输入 q 返回主菜单；统计过程不写独立日志文件。"
    echo "8. 拦截出站"
    echo "   选择一个已安装非系统应用，阻断其 IPv4/IPv6 出站流量；共享 UID 的应用会拒绝处理。"
    echo "   包名和应用显示名在启动后由子进程静默刷新；刷新期间优先使用旧缓存，不等待。"
    echo "9. 清除规则"
    echo "   清除选项 8 创建的出站拦截规则，不影响弱网或限速配置。"
    echo "10. 帮助"
    echo "   显示本说明。"
    echo "日志文件 device_network_untis.log 保存 worker 输出和后台缓存刷新错误。"
    echo "状态文件 device_network_untis.status 用于 worker 启动握手：starting 表示配置中，active 表示已启用；它不是错误日志。"
    echo
    echo "命令行选项 1：sh $SCRIPT_PATH -weak <网卡> <包名> <丢包率> <延迟毫秒> <抖动毫秒> <持续秒数>"
    echo "   持续秒数 0 表示持续运行；需重新运行脚本并选择 2 关闭。"
    echo "参数范围：丢包率 0-100%；延迟和抖动 0-600000 毫秒；持续秒数 0-86400（0 表示持续运行）。"
    echo "执行时可选网卡；默认 wlan0，若不存在则选择默认路由网卡。"
    echo "开启、关闭和限速不再二次确认；选项 6 清理残留仍会要求确认。"
    echo "启动时显示脚本 PID 的 cgroup、OOM、cpuset 和调度策略信息。"
    echo "示例包名：com.tencent.tmgp.supercell.clashofclans"
    echo "主菜单持续运行；按 Ctrl+C 退出。"
    echo
}

get_app_display_name() {
    APP_PACKAGE="$1"
    case "$APP_PACKAGE" in
        com.miui.home) APP_DISPLAY_NAME="系统桌面" ;;
        com.xiaomi.market) APP_DISPLAY_NAME="小米应用商店" ;;
        com.tencent.mm) APP_DISPLAY_NAME="微信" ;;
        com.tencent.mobileqq) APP_DISPLAY_NAME="QQ" ;;
        com.ztgame.bob.mi) APP_DISPLAY_NAME="球球大作战" ;;
        com.tencent.tmgp.supercell.boombeach) APP_DISPLAY_NAME="海岛奇兵" ;;
        com.tencent.tmgp.supercell.clashofclans) APP_DISPLAY_NAME="部落冲突" ;;
        *)
            APP_DISPLAY_NAME="$(cmd overlay lookup --user 0 "$APP_PACKAGE" \
                "$APP_PACKAGE:string/app_name" 2>/dev/null | head -n 1)"
            case "$APP_DISPLAY_NAME" in
                ''|Error:*|*'not found'*|*'No resource'*)
                    APP_DISPLAY_NAME=""
                    ;;
                *)
                    APP_DISPLAY_NAME="$(printf '%s' "$APP_DISPLAY_NAME" | sed 's/^"//; s/"$//')"
                    ;;
            esac
            ;;
    esac
    [ -n "$APP_DISPLAY_NAME" ] || APP_DISPLAY_NAME="未查询到应用名"
    printf '%s' "$APP_DISPLAY_NAME"
}

refresh_app_cache() {
    if ! APP_PACKAGES="$(pm list packages --user 0 -3 -U 2>/dev/null)"; then
        echo "读取用户 0 的非系统应用列表失败。" >&2
        return 1
    fi

    APP_PACKAGES_TMP="${APP_CACHE_FILE}.packages.tmp.$$"
    APP_CACHE_ROWS_TMP="${APP_CACHE_FILE}.rows.tmp.$$"
    APP_CACHE_TMP="${APP_CACHE_FILE}.tmp.$$"
    APP_UIDS_TMP="${APP_CACHE_FILE}.uids.tmp.$$"
    APP_UIDS_SORTED_TMP="${APP_CACHE_FILE}.uids.sorted.tmp.$$"
    if ! : > "$APP_PACKAGES_TMP" || ! : > "$APP_UIDS_TMP" || ! : > "$APP_CACHE_ROWS_TMP"; then
        rm -f "$APP_PACKAGES_TMP" "$APP_UIDS_TMP" "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP"
        echo "创建应用缓存临时文件失败。" >&2
        return 1
    fi

    if ! printf '%s\n' "$APP_PACKAGES" |
        while IFS= read -r APP_PACKAGE_UID_LINE; do
            case "$APP_PACKAGE_UID_LINE" in
                package:*' uid:'*) ;;
                *) exit 1 ;;
            esac
            APP_PACKAGE_UID="${APP_PACKAGE_UID_LINE#package:}"
            APP_UID="${APP_PACKAGE_UID##* uid:}"
            APP_PACKAGE="${APP_PACKAGE_UID% uid:*}"
            case "$APP_PACKAGE" in
                ''|*' '*) exit 1 ;;
            esac
            case "$APP_UID" in
                ''|*[!0-9]*) exit 1 ;;
            esac
            printf '%s\n' "$APP_PACKAGE" >> "$APP_PACKAGES_TMP" || exit 1
            printf '%s\n' "$APP_UID" >> "$APP_UIDS_TMP" || exit 1
        done; then
        rm -f "$APP_PACKAGES_TMP" "$APP_UIDS_TMP" "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP"
        echo "解析非系统应用包名和 UID 失败。" >&2
        return 1
    fi
    if [ ! -s "$APP_PACKAGES_TMP" ] || [ ! -s "$APP_UIDS_TMP" ] \
        || ! sort -n -u "$APP_UIDS_TMP" > "$APP_UIDS_SORTED_TMP"; then
        rm -f "$APP_PACKAGES_TMP" "$APP_UIDS_TMP" "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP"
        echo "生成非系统应用 UID 缓存失败。" >&2
        return 1
    fi
    rm -f "$APP_UIDS_TMP"

    APP_INDEX=0
    while IFS= read -r APP_PACKAGE; do
        [ -n "$APP_PACKAGE" ] || continue
        APP_INDEX=$((APP_INDEX + 1))
        APP_DISPLAY_NAME="$(get_app_display_name "$APP_PACKAGE")"
        if ! printf '%s. %s/%s\n' "$APP_INDEX" "$APP_PACKAGE" "$APP_DISPLAY_NAME" >> "$APP_CACHE_ROWS_TMP"; then
            rm -f "$APP_PACKAGES_TMP" "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP" "$APP_CACHE_TMP"
            echo "写入应用显示缓存失败。" >&2
            return 1
        fi
    done < "$APP_PACKAGES_TMP"
    rm -f "$APP_PACKAGES_TMP"

    APP_REFRESHED_AT="$(date '+%Y-%m-%d %H:%M:%S')" || {
        rm -f "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP" "$APP_CACHE_TMP"
        echo "获取应用缓存刷新时间失败。" >&2
        return 1
    }
    APP_UIDS_LINE="$(tr '\n' ' ' < "$APP_UIDS_SORTED_TMP" | sed 's/[[:space:]]*$//')" || {
        rm -f "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP" "$APP_CACHE_TMP"
        echo "格式化非系统应用 UID 缓存失败。" >&2
        return 1
    }
    if ! printf '# 缓存刷新完成时间：%s\n# 非系统应用 UID 缓存：%s\n' \
        "$APP_REFRESHED_AT" "$APP_UIDS_LINE" > "$APP_CACHE_TMP" \
        || ! cat "$APP_CACHE_ROWS_TMP" >> "$APP_CACHE_TMP"; then
        rm -f "$APP_UIDS_SORTED_TMP" "$APP_CACHE_ROWS_TMP" "$APP_CACHE_TMP"
        echo "生成应用显示缓存失败。" >&2
        return 1
    fi
    rm -f "$APP_CACHE_ROWS_TMP"
    rm -f "$APP_UIDS_SORTED_TMP"
    if ! mv "$APP_CACHE_TMP" "$APP_CACHE_FILE"; then
        rm -f "$APP_CACHE_TMP"
        echo "更新应用缓存失败。" >&2
        return 1
    fi
}

wait_for_app_cache_refresh() {
    if [ -n "${APP_CACHE_REFRESH_PID-}" ]; then
        wait "$APP_CACHE_REFRESH_PID" || die "Could not refresh the app UID cache; check $LOG."
        APP_CACHE_REFRESH_PID=""
    fi
    [ -s "$APP_CACHE_FILE" ] || die "Cached non-system app UIDs are unavailable; check $LOG."
}

start_app_cache_refresh() {
    refresh_app_cache </dev/null >/dev/null 2>>"$LOG" &
    APP_CACHE_REFRESH_PID=$!
}

show_usage_stats_once() {
    RAW_EVENT_FILE="$BASE/raw_events"
    FILTERED_EVENT_FILE="$BASE/raw_events.tmp"
    APP_FILE="$BASE/raw_events.apps"
    LABEL_FILE="$BASE/labels"
    SYSTEM_FILE="$BASE/system"
    : > "$LABEL_FILE"

    if ! SYSTEM_PACKAGES="$(pm list packages -s 2>/dev/null)"; then
        rm -f "$RAW_EVENT_FILE" "$FILTERED_EVENT_FILE" "$APP_FILE" "$LABEL_FILE" "$SYSTEM_FILE"
        echo "读取系统应用列表失败。"
        return 1
    fi
    printf '%s\n' "$SYSTEM_PACKAGES" | sed -n 's/^package://p' > "$SYSTEM_FILE"
    if [ ! -s "$SYSTEM_FILE" ]; then
        echo "系统应用列表为空，无法安全过滤统计结果。"
        return 1
    fi

    if ! dumpsys usagestats > "$RAW_EVENT_FILE" 2>/dev/null; then
        rm -f "$LABEL_FILE" "$SYSTEM_FILE"
        echo "读取 dumpsys usagestats 失败。"
        return 1
    fi
    if ! grep -q 'Last 24 hour events' "$RAW_EVENT_FILE"; then
        echo "dumpsys usagestats 输出中未找到 24 小时事件段。"
        return 1
    fi

    if ! awk '
        /Last 24 hour events/ { in_events=1; found_events_section=1; next }
        in_events && /^  (Broadcast events|App Time Limits|User [0-9]+)/ { exit }
        in_events && /^[[:space:]]*time=/ &&
            /type=ACTIVITY_(RESUMED|STOPPED|DESTROYED)|type=MOVE_TO_(FOREGROUND|BACKGROUND)/ {
            print
        }
        END {
            if (!found_events_section) exit 3
        }
    ' "$RAW_EVENT_FILE" > "$FILTERED_EVENT_FILE"; then
        rm -f "$FILTERED_EVENT_FILE" "$APP_FILE" "$LABEL_FILE" "$SYSTEM_FILE"
        echo "截取最近 24 小时的 time= 活动记录失败。"
        return 1
    fi
    mv "$FILTERED_EVENT_FILE" "$RAW_EVENT_FILE" || {
        rm -f "$FILTERED_EVENT_FILE" "$APP_FILE" "$LABEL_FILE" "$SYSTEM_FILE"
        echo "无法替换过滤后的 raw_events 文件。"
        return 1
    }

    if ! awk -v system_file="$SYSTEM_FILE" '
        BEGIN {
            while ((getline package < system_file) > 0) system_app[package]=1
            close(system_file)
        }
        /^[[:space:]]*time=/ {
            pkg=$0
            sub(/^.*package=/, "", pkg)
            sub(/[[:space:]].*$/, "", pkg)
            if (pkg != "" && !(pkg in system_app) && pkg !~ /miui/ && !seen[pkg]++) print pkg
        }
    ' "$RAW_EVENT_FILE" > "$APP_FILE"; then
        rm -f "$APP_FILE" "$LABEL_FILE" "$SYSTEM_FILE"
        echo "提取活动应用列表失败。"
        return 1
    fi

    while IFS= read -r APP_PACKAGE; do
        [ -n "$APP_PACKAGE" ] || continue
        APP_NAME="$(get_app_display_name "$APP_PACKAGE")"
        printf '%s|%s\n' "$APP_PACKAGE" "$APP_NAME" >> "$LABEL_FILE"
    done < "$APP_FILE"
    rm -f "$APP_FILE"

    LC_ALL=C awk -v system_file="$SYSTEM_FILE" -v label_file="$LABEL_FILE" '
        function display_width(text, i, byte, width) {
            width=0
            for (i=1; i<=length(text); i++) {
                byte=substr(text, i, 1)
                if (byte ~ /[\200-\277]/) continue
                if (byte ~ /[^\001-\177]/) width += 2
                else width++
            }
            return width
        }
        function pad(text, target, spaces) {
            spaces=target-display_width(text)
            if (spaces < 0) spaces=0
            return text sprintf("%*s", spaces, "")
        }
        function row(component, app, event_time, action) {
            printf "%s | %s | %s | %s\n", pad(component, 58), pad(app, 28), pad(event_time, 19), action
        }
        function dashes(count, result, i) {
            result=""
            for (i=0; i<count; i++) result=result "-"
            return result
        }
        BEGIN {
            while ((getline package < system_file) > 0) system_app[package]=1
            close(system_file)
            while ((getline label_line < label_file) > 0) {
                split(label_line, pair, "|")
                app_name[pair[1]]=pair[2]
            }
            close(label_file)
            row("组件名", "App 名称", "日期时间", "动作")
            row(dashes(58), dashes(28), dashes(19), dashes(4))
        }
        /^[[:space:]]*time=/ {
            line=$0
            time=line
            sub(/^.*time="/, "", time)
            sub(/".*$/, "", time)
            type=line
            sub(/^.*type=/, "", type)
            sub(/[[:space:]].*$/, "", type)
            pkg=line
            sub(/^.*package=/, "", pkg)
            sub(/[[:space:]].*$/, "", pkg)
            cls=line
            if (cls ~ /class=/) {
                sub(/^.*class=/, "", cls)
                sub(/[[:space:]].*$/, "", cls)
            } else {
                cls=pkg
            }
            action="启动"
            if (type == "ACTIVITY_STOPPED" || type == "ACTIVITY_DESTROYED" || type == "MOVE_TO_BACKGROUND") action="结束"
            if (cls ~ /^\./) cls=pkg cls
            if (pkg in system_app || pkg ~ /miui/) next
            component=cls
            sub(/^.*\./, "", component)
            row(pkg "/" component, app_name[pkg], time, action)
            event_count++
        }
        END {
            if (!event_count) print "最近 24 小时没有符合过滤条件的活动记录。"
        }
    ' "$RAW_EVENT_FILE"
}

show_usage_stats() {
    while :; do
        printf '\033[2J\033[H'
        echo "===== 最近 24 小时应用活动记录（dumpsys usagestats）====="
        show_usage_stats_once || return 1
        echo
        printf '回车刷新，输入 q 返回主菜单: '
        IFS= read -r STATS_INPUT || return 0
        case "$STATS_INPUT" in
            q|Q) return 0 ;;
        esac
    done
}

if [ "${1-}" = "__worker" ]; then
    [ "$#" -eq 9 ] || die "Invalid internal worker arguments."
    shift
    run_worker "$@"
    exit 0
fi

CLI_WEAK=0
case "${1-}" in
    -weak)
        [ "$#" -eq 7 ] || die "Usage: sh $SCRIPT_PATH -weak <interface> <package> <loss> <delay_ms> <jitter_ms> <duration_s>"
        CLI_WEAK=1
        CLI_IFACE="$2"
        CLI_PKG="$3"
        CLI_LOSS="$4"
        CLI_DELAY="$5"
        CLI_JITTER="$6"
        CLI_DURATION="$(normalize_duration "$7")" \
            || die "Duration must be 0 (no timeout) or an integer from 1 to 86400 seconds."
        case "$CLI_PKG" in
            "$PACKAGE_GLOBAL"|"$PACKAGE_ALL_NON_SYSTEM")
                die "The -weak mode requires a specific Android package name."
                ;;
        esac
        validate_params "$CLI_PKG" "$CLI_LOSS" "$CLI_DELAY" "$CLI_JITTER" "$CLI_DURATION"
        ;;
    '')
        [ "$#" -eq 0 ] || die "Unexpected command-line arguments."
        ;;
    *)
        die "Unknown command-line mode. Run without arguments for the menu, or use -weak <interface> <package> <loss> <delay_ms> <jitter_ms> <duration_s>."
        ;;
esac

[ "$(id -u)" = "0" ] || die "Run as root, for example: su -c sh $SCRIPT_PATH"
if [ "$CLI_WEAK" -eq 1 ]; then
    case "$CLI_IFACE" in
        ''|.|..|*[!a-zA-Z0-9_.-]*) die "Invalid network interface name." ;;
    esac
    [ "${#CLI_IFACE}" -le 15 ] || die "Network interface name is too long."
    [ -d "/sys/class/net/$CLI_IFACE" ] || die "Network interface $CLI_IFACE does not exist."
    IFACE="$CLI_IFACE"
fi
ALT_SCREEN_ENABLED=0
ALT_SCREEN_ACTIVE=0
restore_alternate_screen() {
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        stty echo </dev/tty 2>/dev/null || echo "无法恢复终端输入回显。" >&2
    fi
    if [ "$ALT_SCREEN_ACTIVE" -eq 1 ]; then
        printf '\033[?1049l'
        ALT_SCREEN_ACTIVE=0
    fi
}
if [ "$CLI_WEAK" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    trap 'restore_alternate_screen' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        stty echo </dev/tty 2>/dev/null || die "Could not enable terminal input echo."
    fi
    # Keep alternate-screen support available, but leave it disabled so terminal scrollback remains usable.
    if [ "$ALT_SCREEN_ENABLED" -eq 1 ]; then
        printf '\033[?1049h\033[H'
        ALT_SCREEN_ACTIVE=1
    fi
fi
: > "$LOG" || die "Could not initialize the script log."
if [ "$CLI_WEAK" -eq 0 ]; then
    start_app_cache_refresh
fi
show_scheduling_info "$$" "前台菜单脚本"
if [ "$CLI_WEAK" -eq 0 ]; then
    select_network_interface
fi
if [ "$ALT_SCREEN_ACTIVE" -eq 1 ]; then
    printf '\033[2J\033[H'
fi

if [ "$CLI_WEAK" -eq 1 ]; then
    if [ "$CLI_DURATION" = "infinite" ]; then
        echo "目标: $CLI_PKG；网卡: $IFACE；丢包: ${CLI_LOSS}%；延迟: ${CLI_DELAY} ms；抖动: ${CLI_JITTER} ms；持续运行；需重新运行脚本并选择 2 关闭"
    else
        echo "目标: $CLI_PKG；网卡: $IFACE；丢包: ${CLI_LOSS}%；延迟: ${CLI_DELAY} ms；抖动: ${CLI_JITTER} ms；时长: ${CLI_DURATION} 秒"
    fi
    start_worker "$MODE_TIMED" "$CLI_PKG" "$CLI_LOSS" "$CLI_DELAY" "$CLI_JITTER" "$CLI_DURATION"
    exit 0
fi

show_network_data_mode
show_active_configurations

while :; do
    echo "===== Network weak simulation (Interface: $IFACE) ====="
    echo "1. 开启弱网（后台运行，可定时或持续）"
    echo "2. 关闭弱网（关闭定时或交互模式）"
    echo "3. 交互模式（后台运行，直到手动关闭）"
    echo "4. 全局弱网（所选网卡上的全部应用，持续运行）"
    echo "5. 非系统应用总限速（所选网卡出站，所有非系统应用共享上限）"
    echo "6. 清除残留（网络规则、缓存、状态及统计临时文件）"
    echo "7. 使用统计（最近 24 小时；排除系统应用和含 miui 的包名）"
    echo "8. 拦截出站（选择应用并阻断其出站流量）"
    echo "9. 清除规则（移除选项 8 创建的拦截规则）"
    echo "10. 帮助"
    printf '请选择功能 [1-10]: '
    IFS= read -r CHOICE || exit 0

    case "$CHOICE" in
    1)
        prompt_common || continue
        printf '持续秒数 (0=持续运行, 1-86400): '
        IFS= read -r INPUT_DURATION || exit 1
        INPUT_DURATION="$(normalize_duration "$INPUT_DURATION")" \
            || die "Duration must be 0 (no timeout) or an integer from 1 to 86400 seconds."
        validate_params "$INPUT_PKG" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "$INPUT_DURATION"
        if [ "$INPUT_DURATION" = "infinite" ]; then
            echo "目标: $INPUT_PKG；丢包: ${INPUT_LOSS}%；延迟: ${INPUT_DELAY} ms；抖动: ${INPUT_JITTER} ms；持续运行直到选择 2 关闭"
        else
            echo "目标: $INPUT_PKG；丢包: ${INPUT_LOSS}%；延迟: ${INPUT_DELAY} ms；抖动: ${INPUT_JITTER} ms；时长: ${INPUT_DURATION} 秒"
        fi
        start_worker "$MODE_TIMED" "$INPUT_PKG" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "$INPUT_DURATION"
        ;;
    2)
        if [ ! -e "$STATE" ]; then
            echo "未发现活动弱网状态，仍执行弱网残留规则清理。"
            deep_cleanup
        else
            echo "当前活动配置: $(cat "$STATE")"
            cleanup_profile
        fi
        ;;
    3)
        prompt_common || continue
        validate_params "$INPUT_PKG" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "infinite"
        echo "目标: $INPUT_PKG；丢包: ${INPUT_LOSS}%；延迟: ${INPUT_DELAY} ms；抖动: ${INPUT_JITTER} ms；直到手动关闭"
        start_worker "$MODE_INTERACTIVE" "$INPUT_PKG" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "infinite"
        ;;
    4)
        prompt_network_params
        validate_params "$PACKAGE_GLOBAL" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "infinite"
        echo "全局目标网卡: $IFACE；丢包: ${INPUT_LOSS}%；延迟: ${INPUT_DELAY} ms；抖动: ${INPUT_JITTER} ms；直到选择 2 关闭"
        start_worker "$MODE_GLOBAL" "$PACKAGE_GLOBAL" "$INPUT_LOSS" "$INPUT_DELAY" "$INPUT_JITTER" "infinite"
        ;;
    5)
        printf '出站速率 (1-1000000 kbit/s): '
        IFS= read -r INPUT_RATE || exit 1
        validate_rate "$INPUT_RATE"
        wait_for_app_cache_refresh
        echo "范围: 用户 0 已安装的全部非系统应用；网卡: $IFACE；合计出站上限: ${INPUT_RATE} kbit/s；持续运行直到选择 2"
        start_worker "$MODE_RATE_ALL" "$PACKAGE_ALL_NON_SYSTEM" 0 0 0 infinite "$INPUT_RATE"
        ;;
    6)
        echo "将清除弱网规则、应用出站拦截、缓存、状态文件及统计临时文件。"
        if confirm; then
            deep_cleanup >/dev/null
            clear_all_state || die "Could not clear all generated state."
            start_app_cache_refresh
            echo "已清除残留配置和缓存；应用缓存正在后台重建。"
        fi
        ;;
    7)
        show_usage_stats
        ;;
    8)
        enable_app_egress_block
        ;;
    9)
        disable_app_egress_block
        ;;
    10)
        show_help
        ;;
    *)
        die "请选择 1、2、3、4、5、6、7、8、9 或 10。"
        ;;
    esac
done
# scrcpy.exe  --video-bit-rate=500k  --max-fps=15 --window-width=500 --window-height=200 --no-audio  
# ps -A | awk 'NR==1 || /(^|[[:space:]])2283([[:space:]]|$)/'