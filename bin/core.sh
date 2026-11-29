#!/system/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Copyright (c) 2026 硕
# SmoothFlow 5.0.6-rc9 核心库
# 只写 sysfs / procfs 下的运行时参数，不挂载、不修改任何分区。
# 所有改动在重启后失效；uninstall.sh 会把仍由本模块持有的参数还原为首次写入前采集的基线值。
#
# 4.0 设计要点：
#  1. 热路径（屏幕/前台/游戏识别）全部走 procfs + Shell 内建，不再调用 dumpsys。
#  2. 拓扑识别在每次应用前重新校验，避免一次瞬时失败导致整轮生命周期内失效。
#  3. 拓扑无效时 fail-closed：不写任何节点。
#  4. 测试路径覆盖仅由测试构建显式启用；发布包由 package.sh 固化真实路径。

MODID=smoothflow
MODDIR=${MODDIR:-/data/adb/modules/$MODID}

# 测试覆盖仅在源码测试模式显式启用；发布包构建时会移除此分支。
if [ "${SF_TEST_MODE:-0}" = 1 ]; then
    SYS=${SF_SYS:-/sys}
    PROC=${SF_PROC:-/proc}
    CG=${SF_CG:-/dev/cpuctl}
    DATADIR=${SF_DATADIR:-/data/adb/smoothflow}
    TRASH=${SF_TRASH:-/data/adb/smoothflow_trash}
else
    SYS=/sys
    PROC=/proc
    CG=/dev/cpuctl
    DATADIR=/data/adb/smoothflow
    TRASH=/data/adb/smoothflow_trash
fi

LOG=$DATADIR/smoothflow.log
DEF=$DATADIR/defaults.txt
APPLIED=$DATADIR/applied.txt
PIDF=$DATADIR/daemon.pid
SUPIDF=$DATADIR/supervisor.pid
SUPLOCK=$DATADIR/supervisor.lock
DAEMON_LOCK=$DATADIR/daemon.lock
SESSION_LOCK=$DATADIR/session.lock
STOPF=$DATADIR/stopped

CPUFREQ_ROOT=$SYS/devices/system/cpu/cpufreq
CPU_ROOT=$SYS/devices/system/cpu
BL=$SYS/class/backlight/panel0-backlight/brightness
GPU=$SYS/class/kgsl/kgsl-3d0

umask 077
mkdir -p "$DATADIR" 2>/dev/null
chmod 700 "$DATADIR" 2>/dev/null

# ---------- 输出 ----------
# Android 的 /system/bin/sh 是 mksh：它没有 printf 内建，每次 printf 都是一次
# fork+exec（toybox printf）；但有 print 内建。_say 按 Shell 选择零 fork 的输出方式，
# 两种实现输出字节完全一致："$1" 原样加一个换行，不解释反斜杠转义。
# 只有确认是 mksh 且 print 为内建时才用 print（dash/bash 等一律走 printf 内建）。
_say() { printf '%s\n' "$1"; }
case "${KSH_VERSION:-}" in
    *MIRBSD*)
        if [ "$(command -v print 2>/dev/null)" = print ]; then
            _say() { print -r -- "$1"; }
        fi
        ;;
esac

# ---------- 日志 ----------
_LOG_N=0
_LOG_READY=0
_log_rotate() {
    _log_tmp="$LOG.tmp.$$"
    if tail -n 200 "$LOG" > "$_log_tmp" 2>/dev/null; then
        mv -f "$_log_tmp" "$LOG" 2>/dev/null || rm -f "$_log_tmp" 2>/dev/null
    else
        rm -f "$_log_tmp" 2>/dev/null
    fi
}
log() {
    [ -n "$LOG" ] || return 0
    if [ "$_LOG_READY" = 0 ]; then
        _LOG_READY=1
        [ -f "$LOG" ] || : > "$LOG" 2>/dev/null
        _lz=$(wc -c < "$LOG" 2>/dev/null)
        case "$_lz" in ''|*[!0-9]*) _lz=0 ;; esac
        [ "$_lz" -gt 262144 ] && _log_rotate
    fi
    if [ $((_LOG_N % 8)) -eq 0 ] || [ -z "$_LOG_TS" ]; then
        _LOG_TS=$(date '+%m-%d %H:%M:%S')
    fi
    _say "[$_LOG_TS] $*" >> "$LOG" 2>/dev/null
    _LOG_N=$((_LOG_N + 1))
    if [ "$_LOG_N" -ge 500 ]; then
        _LOG_N=0
        _log_rotate
    fi
}

# ---------- 基础读取 ----------
# 全部使用 Shell 内建 read，不产生 cat 子进程。
# _rn 把结果放进 REPLY（失败时 REPLY 必为空），库内调用不再经过 $(...) 子 Shell；
# read_node 保留为打印包装，供外部脚本/测试以 $(read_node ...) 形式使用，语义不变。
_rn() {
    REPLY=
    [ -r "$1" ] || return 1
    IFS= read -r REPLY 2>/dev/null < "$1" || [ -n "$REPLY" ]
    [ -n "$REPLY" ]
}
read_node() {
    _rn "$1" || return 1
    _say "$REPLY"
}

# ---------- CPU 拓扑 ----------
_expand_v() {
    _EXP=
    for _ec_word in $1; do
        _ec_rest=$_ec_word
        while [ -n "$_ec_rest" ]; do
            case "$_ec_rest" in
                *,*) _ec_item=${_ec_rest%%,*}; _ec_rest=${_ec_rest#*,} ;;
                *)   _ec_item=$_ec_rest; _ec_rest= ;;
            esac
            case "$_ec_item" in
                *-*)
                    _ec_a=${_ec_item%-*}; _ec_b=${_ec_item#*-}
                    case "$_ec_a" in ''|*[!0-9]*) continue ;; esac
                    case "$_ec_b" in ''|*[!0-9]*) continue ;; esac
                    [ "$_ec_a" -le "$_ec_b" ] 2>/dev/null || continue
                    while [ "$_ec_a" -le "$_ec_b" ]; do
                        _EXP="$_EXP$_ec_a
"
                        _ec_a=$((_ec_a + 1))
                    done
                    ;;
                *)
                    case "$_ec_item" in ''|*[!0-9]*) continue ;; esac
                    _EXP="$_EXP$_ec_item
"
                    ;;
            esac
        done
    done
}
expand_cpu_list() {
    _expand_v "$1"
    printf '%s' "$_EXP"
}

cpu_list_contains() {
    _cl_n=$2
    case "$_cl_n" in ''|*[!0-9]*) return 1 ;; esac
    _expand_v "$1"
    for _cl_c in $_EXP; do
        [ "$_cl_c" = "$_cl_n" ] && return 0
    done
    return 1
}

_pmem_v() {
    _PMEM=
    _rn "$1/related_cpus" || _rn "$1/affected_cpus" || return 1
    _PMEM=$REPLY
}
policy_members() {
    _pmem_v "$1" || return 1
    _say "$_PMEM"
}

# 同一 policy 内所有 CPU 的 cpu_capacity 必须一致，否则拒绝作为可识别等级。
_pcap_v() {
    _PCAP=
    _pmem_v "$1" || return 1
    _expand_v "$_PMEM"
    _pc_cpus=$_EXP
    [ -n "$_pc_cpus" ] || return 1
    _pc_first=
    for _pc_cpu in $_pc_cpus; do
        _rn "$CPU_ROOT/cpu$_pc_cpu/cpu_capacity" || return 1
        _pc_v=$REPLY
        case "$_pc_v" in ''|*[!0-9]*) return 1 ;; esac
        if [ -z "$_pc_first" ]; then
            _pc_first=$_pc_v
        elif [ "$_pc_v" != "$_pc_first" ]; then
            return 1
        fi
    done
    [ -n "$_pc_first" ] || return 1
    _PCAP=$_pc_first
}
policy_capacity() {
    _pcap_v "$1" || return 1
    _say "$_PCAP"
}

_find_node_v() {
    _FNODE=
    for _fc_f in "$@"; do
        [ -e "$_fc_f" ] && { _FNODE=$_fc_f; return 0; }
    done
    return 1
}
find_cgroup_node() {
    _find_node_v "$@" || return 1
    _say "$_FNODE"
}

# 只认可“恰好两组、容量不同、成员互斥”的拓扑；其余一律 fail-closed。
refresh_cpu_policies() {
    _rc_total=0
    _rc_bad=0
    _rc_ok=0
    _rc_low=
    _rc_high=
    _rc_lowc=
    _rc_highc=
    for _rc_p in "$CPUFREQ_ROOT"/policy*; do
        [ -d "$_rc_p" ] || continue
        _rc_total=$((_rc_total + 1))
        _pcap_v "$_rc_p" || { _rc_bad=$((_rc_bad + 1)); continue; }
        _rc_c=$_PCAP
        case "$_rc_c" in ''|*[!0-9]*) _rc_bad=$((_rc_bad + 1)); continue ;; esac
        _rc_ok=$((_rc_ok + 1))
        if [ -z "$_rc_lowc" ] || [ "$_rc_c" -lt "$_rc_lowc" ]; then
            _rc_lowc=$_rc_c
            _rc_low=$_rc_p
        fi
        if [ -z "$_rc_highc" ] || [ "$_rc_c" -gt "$_rc_highc" ]; then
            _rc_highc=$_rc_c
            _rc_high=$_rc_p
        fi
    done

    CPU0=${_rc_low:-/nonexistent/policy_low_capacity}
    CPU6=${_rc_high:-/nonexistent/policy_high_capacity}
    CPU_LOW_SCORE=${_rc_lowc:-unknown}
    CPU_HIGH_SCORE=${_rc_highc:-unknown}
    CPU_TOPOLOGY_OK=0

    if [ "$_rc_total" -eq 2 ] && [ "$_rc_bad" -eq 0 ] && [ "$_rc_ok" -eq 2 ] \
       && [ -n "$_rc_low" ] && [ -n "$_rc_high" ] && [ "$_rc_low" != "$_rc_high" ] \
       && [ -n "$_rc_lowc" ] && [ -n "$_rc_highc" ] && [ "$_rc_lowc" -lt "$_rc_highc" ]; then
        _pmem_v "$_rc_low"; _rc_lm=$_PMEM
        _pmem_v "$_rc_high"; _rc_hm=$_PMEM
        _rc_disjoint=1
        _expand_v "$_rc_lm"
        for _rc_cpu in $_EXP; do
            cpu_list_contains "$_rc_hm" "$_rc_cpu" && { _rc_disjoint=0; break; }
        done
        [ "$_rc_disjoint" = 1 ] && CPU_TOPOLOGY_OK=1
    fi

    _pmem_v "$CPU0"; CPU_LOW_MEMBERS=$_PMEM
    _pmem_v "$CPU6"; CPU_HIGH_MEMBERS=$_PMEM
    _rn "$CPU0/scaling_governor"; CPU0_GOV=$REPLY
    _rn "$CPU6/scaling_governor"; CPU6_GOV=$REPLY

    W0=$CPU0/walt
    W6=$CPU6/walt
    WALT_OK=1
    for _wo_f in "$W0/hispeed_freq" "$W0/hispeed_load" "$W0/rtg_boost_freq" "$W0/down_rate_limit_us" \
                "$W6/hispeed_freq" "$W6/hispeed_load" "$W6/rtg_boost_freq" "$W6/down_rate_limit_us"; do
        [ -r "$_wo_f" ] && [ -w "$_wo_f" ] || WALT_OK=0
    done
    for _wo_f in "$CPU0/scaling_available_frequencies" "$CPU6/scaling_available_frequencies"; do
        [ -r "$_wo_f" ] || WALT_OK=0
    done

    _find_node_v "$CG/display/cpu.uclamp.min" "$SYS/fs/cgroup/display/cpu.uclamp.min"; DISPLAY_UCLAMP_PATH=$_FNODE
    _find_node_v "$CG/top-app/cpu.uclamp.min" "$SYS/fs/cgroup/top-app/cpu.uclamp.min"; TOP_APP_UCLAMP_PATH=$_FNODE

    PROFILE_PATHS="$W0/hispeed_freq $W0/hispeed_load $W0/rtg_boost_freq $W0/down_rate_limit_us $CPU0/scaling_min_freq $CPU0/scaling_max_freq $W6/hispeed_freq $W6/hispeed_load $W6/rtg_boost_freq $W6/down_rate_limit_us $CPU6/scaling_min_freq $CPU6/scaling_max_freq $DISPLAY_UCLAMP_PATH $TOP_APP_UCLAMP_PATH"
    [ -e "$W0/up_rate_limit_us" ] && PROFILE_PATHS="$PROFILE_PATHS $W0/up_rate_limit_us"
    [ -e "$W6/up_rate_limit_us" ] && PROFILE_PATHS="$PROFILE_PATHS $W6/up_rate_limit_us"
}

refresh_cpu_policies

# ---------- 可调参数 ----------
# 不接受调用环境注入的参数；所有参数使用模块默认值或受限配置文件。
unset ON_HS_POLICY ON_HS0 ON_LOAD0 ON_RTG0 ON_MIN0 ON_HS6 ON_LOAD6 ON_RTG6 ON_MIN6 ON_DOWN_RATE ON_MAX0 ON_UP_RATE \
      DISPLAY_UCLAMP TOP_UCLAMP GAME_UCLAMP GAME_HS0 GAME_LOAD0 GAME_RTG0 GAME_MIN0 GAME_HS6 GAME_LOAD6 GAME_RTG6 GAME_MIN6 GAME_DOWN_RATE GAME_UP_RATE \
      ECO_MAX0 ECO_MAX6 ECO_MIN0 ECO_MIN6 ECO_HS0 ECO_HS6 ECO_LOAD ECO_UCLAMP GAME_PATTERNS

# 日常档：轻量 WALT 调度，不抬高常驻最低频率
: "${ON_HS0:=1497600}"
: "${ON_LOAD0:=88}"
: "${ON_RTG0:=1209600}"
: "${ON_MIN0:=0}"
: "${ON_HS6:=1804800}"
: "${ON_LOAD6:=88}"
: "${ON_RTG6:=1497600}"
: "${ON_MIN6:=0}"
: "${ON_DOWN_RATE:=20000}"
: "${ON_UP_RATE:=0}"
: "${ON_MAX0:=0}"
: "${ON_HS_POLICY:=raise}"
: "${DISPLAY_UCLAMP:=10}"
: "${TOP_UCLAMP:=0}"
: "${GAME_UCLAMP:=20}"

# 游戏档：更快响应负载，不锁最高频、不抬最低频、不强制在线核心数
: "${GAME_HS0:=1804800}"
: "${GAME_LOAD0:=78}"
: "${GAME_RTG0:=1555200}"
: "${GAME_MIN0:=0}"
: "${GAME_HS6:=2496000}"
: "${GAME_LOAD6:=78}"
: "${GAME_RTG6:=1996800}"
: "${GAME_MIN6:=0}"
: "${GAME_DOWN_RATE:=10000}"
: "${GAME_UP_RATE:=0}"

# 省电档：仅限制 CPU 最高频率；GPU 和系统温控交给厂商
: "${ECO_MAX0:=2496000}"
: "${ECO_MAX6:=1996800}"
: "${ECO_MIN0:=787200}"
: "${ECO_MIN6:=883200}"
: "${ECO_HS0:=1555200}"
: "${ECO_HS6:=1804800}"
: "${ECO_LOAD:=92}"
: "${ECO_UCLAMP:=0}"
: "${GAME_PATTERNS:=com.tencent.tmgp.* com.tencent.ig* com.tencent.*.game* com.miHoYo.* com.mihoyo.* com.hoyoverse.* com.netease.* com.hypergryph.* com.papegames.* com.yostar.* com.bilibili.game* com.bilibili.sy* com.ztgame.* com.qookkagames.* com.supercell.* com.roblox.* com.mojang.* com.epicgames.* com.activision.* com.ea.* com.gameloft.* com.netmarble.* com.krafton.* com.pubg.* com.garena.* com.dts.freefire* com.innersloth.* com.tgc.sky.* com.sega.* com.capcom.* com.bandainamcoent.* com.square_enix.* jp.konami.* com.king.* com.zynga.* com.playdemic.* com.scopely.* com.hermes.* com.youzu.* com.eyougame.*}"

# 安全配置解析：只接受白名单 KEY=value，不执行配置文件中的 Shell 代码。
# 支持简单双引号；不支持变量展开/命令替换/行尾注释。
_trim_v() {
    _tw=$1
    while :; do
        case "$_tw" in
            ' '*|"	"*) _tw=${_tw#?} ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_tw" in
            *' '|*"	") _tw=${_tw%?} ;;
            *) break ;;
        esac
    done
}
trim_ws() {
    _trim_v "$1"
    printf '%s' "$_tw"
}

load_config() {
    _cfg="$DATADIR/config.sh"
    [ -f "$_cfg" ] && [ ! -L "$_cfg" ] || return 0
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in ''|'#'*) continue ;; esac
        case "$_line" in *=*) ;; *) continue ;; esac
        _trim_v "${_line%%=*}"; _key=$_tw
        _trim_v "${_line#*=}"; _val=$_tw
        case "$_val" in
            \"*\") _val=${_val#\"}; _val=${_val%\"} ;;
        esac
        case "$_key" in
            ON_HS0|ON_LOAD0|ON_RTG0|ON_MIN0|ON_HS6|ON_LOAD6|ON_RTG6|ON_MIN6|ON_DOWN_RATE|ON_UP_RATE|ON_MAX0|DISPLAY_UCLAMP|TOP_UCLAMP|GAME_UCLAMP|GAME_HS0|GAME_LOAD0|GAME_RTG0|GAME_MIN0|GAME_HS6|GAME_LOAD6|GAME_RTG6|GAME_MIN6|GAME_DOWN_RATE|GAME_UP_RATE|ECO_MAX0|ECO_MAX6|ECO_MIN0|ECO_MIN6|ECO_HS0|ECO_HS6|ECO_LOAD|ECO_UCLAMP)
                case "$_val" in ''|*[!0-9]*) continue ;; esac
                ;;
        esac
        case "$_key" in
            ON_HS0) ON_HS0=$_val ;; ON_LOAD0) ON_LOAD0=$_val ;; ON_RTG0) ON_RTG0=$_val ;;
            ON_MIN0) ON_MIN0=$_val ;; ON_HS6) ON_HS6=$_val ;; ON_LOAD6) ON_LOAD6=$_val ;;
            ON_RTG6) ON_RTG6=$_val ;; ON_MIN6) ON_MIN6=$_val ;; ON_DOWN_RATE) ON_DOWN_RATE=$_val ;;
            ON_UP_RATE) ON_UP_RATE=$_val ;;
            ON_MAX0) ON_MAX0=$_val ;; DISPLAY_UCLAMP) DISPLAY_UCLAMP=$_val ;; TOP_UCLAMP) TOP_UCLAMP=$_val ;;
            GAME_UCLAMP) GAME_UCLAMP=$_val ;; GAME_HS0) GAME_HS0=$_val ;; GAME_LOAD0) GAME_LOAD0=$_val ;;
            GAME_RTG0) GAME_RTG0=$_val ;; GAME_MIN0) GAME_MIN0=$_val ;; GAME_HS6) GAME_HS6=$_val ;;
            GAME_LOAD6) GAME_LOAD6=$_val ;; GAME_RTG6) GAME_RTG6=$_val ;; GAME_MIN6) GAME_MIN6=$_val ;;
            GAME_DOWN_RATE) GAME_DOWN_RATE=$_val ;; GAME_UP_RATE) GAME_UP_RATE=$_val ;;
            ECO_MAX0) ECO_MAX0=$_val ;; ECO_MAX6) ECO_MAX6=$_val ;;
            ECO_MIN0) ECO_MIN0=$_val ;; ECO_MIN6) ECO_MIN6=$_val ;; ECO_HS0) ECO_HS0=$_val ;;
            ECO_HS6) ECO_HS6=$_val ;; ECO_LOAD) ECO_LOAD=$_val ;; ECO_UCLAMP) ECO_UCLAMP=$_val ;;
            ON_HS_POLICY)
                case "$_val" in
                    raise|set) ON_HS_POLICY=$_val ;;
                    *) log "配置 ON_HS_POLICY 只接受 raise/set，忽略该项" ;;
                esac
                ;;
            GAME_PATTERNS)
                case "$_val" in
                    *[!A-Za-z0-9_.*\ -]*)
                        log "配置 GAME_PATTERNS 含非法字符，忽略该项"
                        ;;
                    *) GAME_PATTERNS=$_val ;;
                esac
                ;;
        esac
    done < "$_cfg"
}
load_config

validate_config() {
    _vc_k=
    for _vc_k in ON_LOAD0 ON_LOAD6 GAME_LOAD0 GAME_LOAD6 ECO_LOAD; do
        eval "_vc_v=\${$_vc_k}"
        case "$_vc_v" in ''|*[!0-9]*) _vc_v=80 ;; esac
        [ "$_vc_v" -ge 1 ] 2>/dev/null && [ "$_vc_v" -le 100 ] 2>/dev/null || _vc_v=80
        eval "$_vc_k=\$_vc_v"
    done
    for _vc_k in GAME_UCLAMP DISPLAY_UCLAMP TOP_UCLAMP ECO_UCLAMP; do
        eval "_vc_v=\${$_vc_k}"
        case "$_vc_v" in ''|*[!0-9]*) _vc_v=0 ;; esac
        [ "$_vc_v" -ge 0 ] 2>/dev/null && [ "$_vc_v" -le 100 ] 2>/dev/null || _vc_v=0
        eval "$_vc_k=\$_vc_v"
    done
    for _vc_k in ON_DOWN_RATE GAME_DOWN_RATE ON_UP_RATE GAME_UP_RATE; do
        eval "_vc_v=\${$_vc_k}"
        case "$_vc_v" in ''|*[!0-9]*) _vc_v=0 ;; esac
        [ "$_vc_v" -le 1000000 ] 2>/dev/null || _vc_v=0
        eval "$_vc_k=\$_vc_v"
    done
    # 频率单位 kHz；拒绝畸形或明显越界的用户覆盖值。
    for _vc_k in ON_HS0 ON_RTG0 ON_MIN0 ON_HS6 ON_RTG6 ON_MIN6 ON_MAX0 \
                 GAME_HS0 GAME_RTG0 GAME_MIN0 GAME_HS6 GAME_RTG6 GAME_MIN6 \
                 ECO_MAX0 ECO_MAX6 ECO_MIN0 ECO_MIN6 ECO_HS0 ECO_HS6; do
        eval "_vc_v=\${$_vc_k}"
        case "$_vc_v" in ''|*[!0-9]*) _vc_v=0 ;; esac
        [ "$_vc_v" -le 10000000 ] 2>/dev/null || _vc_v=0
        eval "$_vc_k=\$_vc_v"
    done
}
validate_config

# ---------- 快照记录（纯 Shell，无 awk/sed 子进程） ----------
record_applied() {
    _ra_f=$1
    _ra_v=$2
    [ -n "$_ra_f" ] && [ -n "$_ra_v" ] || return 0
    _ra_tmp="$APPLIED.tmp.$$"
    : > "$_ra_tmp" 2>/dev/null || return 1
    if [ -f "$APPLIED" ]; then
        while IFS= read -r _ra_line; do
            [ -n "$_ra_line" ] || continue
            [ "${_ra_line%% *}" = "$_ra_f" ] && continue
            _say "$_ra_line" >> "$_ra_tmp" || {
                rm -f "$_ra_tmp" 2>/dev/null
                return 1
            }
        done < "$APPLIED"
    fi
    _say "$_ra_f $_ra_v" >> "$_ra_tmp" || {
        rm -f "$_ra_tmp" 2>/dev/null
        return 1
    }
    mv -f "$_ra_tmp" "$APPLIED" 2>/dev/null || {
        rm -f "$_ra_tmp" 2>/dev/null
        return 1
    }
    { _kv_lookup "$APPLIED" "$_ra_f"; [ "$_KV" = "$_ra_v" ]; } || return 1
    return 0
}

# 键值查找（DEF/APPLIED 共用）：结果放入 _KV，未命中为空；_KV_HIT=1 表示命中。
_kv_lookup() { # file key
    _KV=
    _KV_HIT=0
    [ -n "$2" ] && [ -f "$1" ] || return 0
    while IFS= read -r _kv_line; do
        case "$_kv_line" in
            "$2 "*) _KV=${_kv_line#* }; _KV_HIT=1; return 0 ;;
        esac
    done < "$1"
}

applied_of() {
    _kv_lookup "$APPLIED" "$1"
    [ "$_KV_HIT" = 1 ] && _say "$_KV"
    return 0
}

forget_applied() {
    _fa_f=$1
    [ -n "$_fa_f" ] && [ -f "$APPLIED" ] || return 0
    _fa_tmp="$APPLIED.tmp.$$"
    : > "$_fa_tmp" 2>/dev/null || return 1
    while IFS= read -r _fa_line; do
        [ -n "$_fa_line" ] || continue
        [ "${_fa_line%% *}" = "$_fa_f" ] && continue
        _say "$_fa_line" >> "$_fa_tmp" || {
            rm -f "$_fa_tmp" 2>/dev/null
            return 1
        }
    done < "$APPLIED"
    mv -f "$_fa_tmp" "$APPLIED" 2>/dev/null || {
        rm -f "$_fa_tmp" 2>/dev/null
        return 1
    }
    { _kv_lookup "$APPLIED" "$_fa_f"; [ -z "$_KV" ]; }
}

def_of() {
    _kv_lookup "$DEF" "$1"
    [ "$_KV_HIT" = 1 ] && _say "$_KV"
    return 0
}

capture() {
    _ca_f=$1
    [ -e "$_ca_f" ] || return 0
    { _kv_lookup "$DEF" "$_ca_f"; [ -n "$_KV" ]; } && return 0

    _rn "$_ca_f" || {
        log "无法读取原始值，禁止后续写入: $_ca_f"
        return 1
    }
    _ca_v=$REPLY
    [ -n "$_ca_v" ] || {
        log "原始值为空，禁止后续写入: $_ca_f"
        return 1
    }

    _ca_tmp="$DEF.tmp.$$"
    : > "$_ca_tmp" 2>/dev/null || {
        log "无法创建原始值快照临时文件，禁止后续写入: $_ca_f"
        return 1
    }
    if [ -f "$DEF" ]; then
        while IFS= read -r _ca_line; do
            [ -n "$_ca_line" ] || continue
            # 同一路径的畸形空值行必须被替换，否则 def_of 永远只读到第一条空记录。
            [ "${_ca_line%% *}" = "$_ca_f" ] && continue
            _say "$_ca_line" >> "$_ca_tmp" || {
                rm -f "$_ca_tmp" 2>/dev/null
                log "复制已有原始值快照失败，禁止后续写入: $_ca_f"
                return 1
            }
        done < "$DEF"
    fi
    _say "$_ca_f $_ca_v" >> "$_ca_tmp" || {
        rm -f "$_ca_tmp" 2>/dev/null
        log "原始值快照写入失败，禁止后续写入: $_ca_f"
        return 1
    }
    mv -f "$_ca_tmp" "$DEF" 2>/dev/null || {
        rm -f "$_ca_tmp" 2>/dev/null
        log "原始值快照提交失败，禁止后续写入: $_ca_f"
        return 1
    }

    { _kv_lookup "$DEF" "$_ca_f"; [ "$_KV" = "$_ca_v" ]; } || {
        log "原始值快照校验失败，禁止后续写入: $_ca_f"
        return 1
    }
    return 0
}

capture_all() {
    _ca_failed=0
    for _ca_p in $PROFILE_PATHS; do
        [ -n "$_ca_p" ] || continue
        capture "$_ca_p" || _ca_failed=1
    done
    return "$_ca_failed"
}

# 只允许修改本模块明确管理的 WALT / CPU limit / uclamp 节点。
is_managed_path() {
    _imp_path=$1
    for _imp_item in $PROFILE_PATHS; do
        [ -n "$_imp_item" ] || continue
        [ "$_imp_item" = "$_imp_path" ] && return 0
    done
    return 1
}

# 每次写入前确保已保存当前启动周期的原始值。
ensure_baseline() {
    _eb_path=$1
    is_managed_path "$_eb_path" || {
        log "拒绝写入非白名单节点: $_eb_path"
        return 1
    }
    [ -e "$_eb_path" ] && [ -r "$_eb_path" ] && [ -w "$_eb_path" ] || {
        log "节点不存在、不可读或不可写，跳过: $_eb_path"
        return 1
    }
    { _kv_lookup "$DEF" "$_eb_path"; [ -n "$_KV" ]; } || capture "$_eb_path" || return 1
    { _kv_lookup "$DEF" "$_eb_path"; [ -n "$_KV" ]; } || return 1
    return 0
}

# 恢复记录无法落盘时，只在读回值仍等于本次写入值时立即回滚。
# 若读回值已被其它模块改变，则不覆盖外部值。
rollback_untracked_write() {
    _ru_path=$1
    _ru_written=$2
    _ru_original=$3
    [ -n "$_ru_written" ] && [ -n "$_ru_original" ] || {
        log "无法确认未登记写入的归属，需人工检查: $_ru_path"
        return 1
    }
    _rn "$_ru_path"; _ru_current=$REPLY
    if [ "$_ru_current" = "$_ru_written" ]; then
        if _say "$_ru_original" > "$_ru_path" 2>/dev/null \
           && { _rn "$_ru_path"; [ "$REPLY" = "$_ru_original" ]; }; then
            log "恢复记录失败后已立即回滚 $_ru_path"
            return 0
        fi
        log "恢复记录失败且立即回滚失败: $_ru_path"
        return 1
    fi
    log "恢复记录失败；当前值已变化，不覆盖外部修改: $_ru_path"
    return 1
}

# 仅接受本模块管理节点能够出现的数值格式，防止损坏的状态文件触发任意写入。
valid_managed_value() {
    _vm_path=$1
    _vm_value=$2
    [ -n "$_vm_value" ] || return 1

    case "$_vm_path" in
        */cpu.uclamp.min)
            case "$_vm_value" in
                *[!0-9.]*|.*|*.) return 1 ;;
                *.*.*) return 1 ;;
            esac
            _vm_whole=${_vm_value%%.*}
            _vm_frac=
            case "$_vm_value" in
                *.*) _vm_frac=${_vm_value#*.} ;;
            esac
            case "$_vm_whole" in ''|*[!0-9]*) return 1 ;; esac
            case "$_vm_frac" in ''|*[!0-9]*) [ -z "$_vm_frac" ] || return 1 ;; esac
            [ "$_vm_whole" -le 100 ] 2>/dev/null || return 1
            if [ "$_vm_whole" -eq 100 ] 2>/dev/null && [ -n "$_vm_frac" ]; then
                case "$_vm_frac" in *[!0]*) return 1 ;; esac
            fi
            return 0
            ;;
        *)
            case "$_vm_value" in ''|*[!0-9]*) return 1 ;; esac
            return 0
            ;;
    esac
}

# 只统计归属记录与当前值不一致的节点；该检查只读，不触发任何修复写入。
ownership_conflict_count() {
    [ -f "$APPLIED" ] || { _say 0; return 0; }
    _oc_count=0
    while IFS= read -r _oc_line; do
        [ -n "$_oc_line" ] || continue
        _oc_path=${_oc_line%% *}
        _oc_last=${_oc_line#* }
        if [ "$_oc_path" = "$_oc_line" ] || ! is_managed_path "$_oc_path"; then
            _oc_count=$((_oc_count + 1))
            continue
        fi
        _rn "$_oc_path"; _oc_current=$REPLY
        [ "$_oc_current" = "$_oc_last" ] || _oc_count=$((_oc_count + 1))
    done < "$APPLIED"
    _say "$_oc_count"
}

# ---------- 写入 ----------
# 回滚语义：只有“当前值仍等于本模块最后写入值”时才恢复，绝不覆盖外部新值。
restore_one_if_owned() {
    _rf_f=$1
    _kv_lookup "$APPLIED" "$_rf_f"; _rf_last=$_KV
    [ -n "$_rf_last" ] || return 0
    is_managed_path "$_rf_f" || {
        log "拒绝恢复非白名单节点 $_rf_f；保留恢复记录供检查"
        return 1
    }
    valid_managed_value "$_rf_f" "$_rf_last" || {
        log "恢复记录格式异常 $_rf_f；拒绝写入并保留记录"
        return 1
    }
    [ -e "$_rf_f" ] || { log "恢复节点暂不可用 $_rf_f；保留恢复记录"; return 1; }
    _rn "$_rf_f"; _rf_cur=$REPLY
    _kv_lookup "$DEF" "$_rf_f"; _rf_def=$_KV
    valid_managed_value "$_rf_f" "$_rf_def" || {
        log "原始快照格式异常 $_rf_f；拒绝恢复并保留记录"
        return 1
    }
    if [ "$_rf_cur" = "$_rf_last" ]; then
        if _say "$_rf_def" > "$_rf_f" 2>/dev/null && { _rn "$_rf_f"; [ "$REPLY" = "$_rf_def" ]; }; then
            log "恢复 $_rf_f = $_rf_def"
            forget_applied "$_rf_f"
            return 0
        fi
        log "恢复失败 $_rf_f（目标 $_rf_def），保留恢复记录"
        return 1
    elif [ -n "$_rf_cur" ] && [ "$_rf_cur" != "$_rf_last" ]; then
        log "保留外部修改 $_rf_f = $_rf_cur（模块最后写入 $_rf_last）"
        forget_applied "$_rf_f"
        return 0
    fi
    log "缺少 $_rf_f 的原始快照或当前值不可读，无法安全恢复；保留记录"
    return 1
}

restore_owned_paths() {
    for _rp_p in $1; do restore_one_if_owned "$_rp_p"; done
}

set_val() {
    _sv_f=$1
    _sv_v=$2
    [ -n "$_sv_v" ] || return 0

    is_managed_path "$_sv_f" || {
        log "拒绝写入非白名单节点: $_sv_f"
        SF_WRITE_FAILED=1
        return 1
    }
    valid_managed_value "$_sv_f" "$_sv_v" || {
        log "拒绝格式异常的目标值: $_sv_f=$_sv_v"
        SF_WRITE_FAILED=1
        return 1
    }

    _rn "$_sv_f"; _sv_cur=$REPLY
    [ -n "$_sv_cur" ] || {
        log "节点当前值不可读，跳过写入: $_sv_f"
        SF_WRITE_FAILED=1
        return 1
    }
    [ "$_sv_cur" = "$_sv_v" ] && return 0

    ensure_baseline "$_sv_f" || {
        SF_WRITE_FAILED=1
        return 1
    }
    _kv_lookup "$DEF" "$_sv_f"; _sv_def=$_KV
    _kv_lookup "$APPLIED" "$_sv_f"; _sv_last=$_KV
    if [ -n "$_sv_last" ]; then
        if [ "$_sv_cur" != "$_sv_last" ]; then
            case " $_sf_conflicted_paths " in
                *" $_sv_f "*) ;;
                *)
                    _sf_conflicted_paths="$_sf_conflicted_paths $_sv_f "
                    log "检测到外部节点占用，跳过写入 $_sv_f（当前=$_sv_cur，SmoothFlow 最后写入=$_sv_last）"
                    ;;
            esac
            SF_WRITE_CONFLICT=1
            return 0
        fi
    elif [ "$_sv_cur" != "$_sv_def" ]; then
        case " $_sf_conflicted_paths " in
            *" $_sv_f "*) ;;
            *)
                _sf_conflicted_paths="$_sf_conflicted_paths $_sv_f "
                log "节点在基线采集后发生变化，跳过写入 $_sv_f（当前=$_sv_cur，基线=$_sv_def）"
                ;;
        esac
        SF_WRITE_CONFLICT=1
        return 0
    fi

    if _say "$_sv_v" > "$_sv_f" 2>/dev/null; then
        _rn "$_sv_f"; _sv_after=$REPLY
        if [ "$_sv_after" = "$_sv_v" ]; then
            if record_applied "$_sv_f" "$_sv_v"; then
                log "写入 $_sv_f = $_sv_v (原 $_sv_cur)"
            else
                log "恢复记录写入失败：$_sv_f；尝试立即回滚"
                rollback_untracked_write "$_sv_f" "$_sv_after" "$_sv_cur" || :
                SF_WRITE_FAILED=1
            fi
        elif [ -n "$_sv_after" ] && [ "$_sv_after" != "$_sv_cur" ]; then
            if record_applied "$_sv_f" "$_sv_after"; then
                log "写入值被内核调整 $_sv_f：请求=$_sv_v 实际=$_sv_after（已记录实际值用于恢复）"
            else
                log "恢复记录写入失败：$_sv_f；尝试立即回滚"
                rollback_untracked_write "$_sv_f" "$_sv_after" "$_sv_cur" || :
            fi
            SF_WRITE_FAILED=1
        else
            log "写入后校验不一致 $_sv_f：目标=$_sv_v 实际=${_sv_after:-空值}"
            SF_WRITE_FAILED=1
        fi
    else
        log "写入失败 $_sv_f = $_sv_v (当前 $_sv_cur)"
        SF_WRITE_FAILED=1
    fi
}

# 规范化 uclamp 百分比：10、10.0、10.00 视为相等，但 10.50 不等于 10。
# 全程使用 Shell 内建，避免在守护进程热路径引入 awk/bc 子进程。
_npct_v() {
    _NPCT=
    _np_value=$1
    case "$_np_value" in
        ''|*[!0-9.]*|.*|*.) return 1 ;;
        *.*.*) return 1 ;;
    esac
    _np_whole=${_np_value%%.*}
    _np_frac=
    case "$_np_value" in
        *.*) _np_frac=${_np_value#*.} ;;
    esac
    case "$_np_whole" in ''|*[!0-9]*) return 1 ;; esac
    case "$_np_frac" in *[!0-9]*) return 1 ;; esac
    while :; do
        case "$_np_frac" in
            *0) _np_frac=${_np_frac%?} ;;
            *) break ;;
        esac
    done
    if [ -n "$_np_frac" ]; then
        _NPCT="$_np_whole.$_np_frac"
    else
        _NPCT=$_np_whole
    fi
}
normalize_pct() {
    _npct_v "$1" || return 1
    _say "$_NPCT"
}

pct_matches() {
    _npct_v "$1" || return 1
    _pm_left=$_NPCT
    _npct_v "$2" || return 1
    [ "$_pm_left" = "$_NPCT" ]
}

# uclamp 为百分比；按规范化后的完整小数值比较，避免 10.50 被误判为 10。
set_pct() {
    _sp_path=$1
    _sp_value=$2
    case "$_sp_value" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_sp_value" -le 100 ] 2>/dev/null || { log "uclamp 越界，跳过: $_sp_path=$_sp_value"; return 0; }

    is_managed_path "$_sp_path" || {
        log "拒绝写入非白名单 uclamp 节点: $_sp_path"
        SF_WRITE_FAILED=1
        return 1
    }
    _rn "$_sp_path"; _sp_cur=$REPLY
    [ -n "$_sp_cur" ] || {
        log "uclamp 当前值不可读，跳过写入: $_sp_path"
        SF_WRITE_FAILED=1
        return 1
    }
    pct_matches "$_sp_cur" "$_sp_value" && return 0

    ensure_baseline "$_sp_path" || {
        SF_WRITE_FAILED=1
        return 1
    }
    _kv_lookup "$DEF" "$_sp_path"; _sp_def=$_KV
    _kv_lookup "$APPLIED" "$_sp_path"; _sp_last=$_KV
    if [ -n "$_sp_last" ]; then
        if [ "$_sp_cur" != "$_sp_last" ]; then
            case " $_sf_conflicted_paths " in
                *" $_sp_path "*) ;;
                *)
                    _sf_conflicted_paths="$_sf_conflicted_paths $_sp_path "
                    log "检测到外部 uclamp 节点占用，跳过写入 $_sp_path（当前=$_sp_cur，SmoothFlow 最后写入=$_sp_last）"
                    ;;
            esac
            SF_WRITE_CONFLICT=1
            return 0
        fi
    elif [ "$_sp_cur" != "$_sp_def" ]; then
        case " $_sf_conflicted_paths " in
            *" $_sp_path "*) ;;
            *)
                _sf_conflicted_paths="$_sf_conflicted_paths $_sp_path "
                log "uclamp 在基线采集后发生变化，跳过写入 $_sp_path（当前=$_sp_cur，基线=$_sp_def）"
                ;;
        esac
        SF_WRITE_CONFLICT=1
        return 0
    fi

    if _say "$_sp_value.00" > "$_sp_path" 2>/dev/null; then
        _rn "$_sp_path"; _sp_after=$REPLY
        _sp_after_i=${_sp_after%%.*}
        case "$_sp_after_i" in ''|*[!0-9]*) _sp_after_i=-1 ;; esac
        if [ "$_sp_after_i" = "$_sp_value" ]; then
            if record_applied "$_sp_path" "$_sp_after"; then
                log "写入 $_sp_path = $_sp_after (原 $_sp_cur)"
            else
                log "uclamp 恢复记录写入失败，尝试立即回滚: $_sp_path"
                rollback_untracked_write "$_sp_path" "$_sp_after" "$_sp_cur" || :
                SF_WRITE_FAILED=1
            fi
        else
            log "uclamp 写入校验失败 $_sp_path：目标=$_sp_value 实际=${_sp_after:-空值}"
            SF_WRITE_FAILED=1
        fi
    else
        log "写入失败 $_sp_path = $_sp_value (当前 $_sp_cur)"
        SF_WRITE_FAILED=1
    fi
}

# 把请求频率对齐到内核实际支持的频率表：
#   up   = 不小于请求值的最小可用频率（升频目标 / 最低频率）
#   down = 不大于请求值的最大可用频率（频率上限）
# 内核频率表随 OTA / 机型批次变化，硬编码值可能整组失效；对齐后不改变调参意图。
_snap_v() {
    _SNAP=
    _rn "$1/scaling_available_frequencies" || return 1
    _sn_list=$REPLY
    _sn_val=$2
    _sn_mode=$3
    _sn_best=
    _sn_dist=
    for _sn_f in $_sn_list; do
        case "$_sn_f" in ''|*[!0-9]*) continue ;; esac
        case "$_sn_mode" in
            down)
                [ "$_sn_f" -le "$_sn_val" ] || continue
                [ -z "$_sn_best" ] || [ "$_sn_f" -gt "$_sn_best" ] && _sn_best=$_sn_f
                ;;
            up)
                [ "$_sn_f" -ge "$_sn_val" ] || continue
                [ -z "$_sn_best" ] || [ "$_sn_f" -lt "$_sn_best" ] && _sn_best=$_sn_f
                ;;
            *)
                # 绝对值最近；距离相同取更高的频率，避免削弱升频目标
                if [ "$_sn_f" -ge "$_sn_val" ]; then _sn_d=$((_sn_f - _sn_val)); else _sn_d=$((_sn_val - _sn_f)); fi
                if [ -z "$_sn_dist" ] || [ "$_sn_d" -lt "$_sn_dist" ] \
                   || { [ "$_sn_d" -eq "$_sn_dist" ] && [ "$_sn_f" -gt "$_sn_best" ]; }; then
                    _sn_dist=$_sn_d
                    _sn_best=$_sn_f
                fi
                ;;
        esac
    done
    [ -n "$_sn_best" ] || return 1
    _SNAP=$_sn_best
}
snap_freq() {
    _snap_v "$1" "$2" "$3" || return 1
    _say "$_SNAP"
}

valid_freq() {
    _rn "$1/scaling_available_frequencies"
    case " $REPLY " in
        *" $2 "*) return 0 ;;
    esac
    return 1
}

set_freq() {
    # $1 节点  $2 请求频率  $3 policy 目录  $4 near|up|down
    _sf_mode=${4:-up}
    _snap_v "$3" "$2" "$_sf_mode" && _sf_val=$_SNAP || {
        log "频率 $2 无法对齐到 $3 的支持列表，跳过"
        return 0
    }
    if [ "$_sf_val" != "$2" ]; then
        log "频率 $2 不在 $3 支持列表内，改用最接近的 $_sf_val"
    fi
    set_val "$1" "$_sf_val"
}

# ---------- 档位应用 ----------
raise_min() {
    _rm_f=$1
    _rm_v=$2
    _rm_pol=
    case "$_rm_f" in
        "$CPU0/scaling_min_freq") _rm_pol=$CPU0 ;;
        "$CPU6/scaling_min_freq") _rm_pol=$CPU6 ;;
        *) return 0 ;;
    esac
    [ "$_rm_v" -gt 0 ] 2>/dev/null || return 0
    _snap_v "$_rm_pol" "$_rm_v" up && _rm_v=$_SNAP || { log "最低频率无法对齐到 $_rm_pol 的支持列表，跳过"; return 0; }
    _rn "$_rm_pol/scaling_max_freq"; _rm_max=$REPLY
    if [ -n "$_rm_max" ] && [ "$_rm_v" -gt "$_rm_max" ] 2>/dev/null; then
        log "最低频率 $_rm_v 高于当前上限 $_rm_max，跳过"
        return 0
    fi
    _rn "$_rm_f"; _rm_cur=$REPLY
    [ -n "$_rm_cur" ] || return 0
    if [ "$_rm_cur" -lt "$_rm_v" ] 2>/dev/null; then
        set_val "$_rm_f" "$_rm_v"
    fi
}

cap_max() {
    _cm_f=$1
    _cm_v=$2
    _cm_pol=
    case "$_cm_f" in
        "$CPU0/scaling_max_freq") _cm_pol=$CPU0 ;;
        "$CPU6/scaling_max_freq") _cm_pol=$CPU6 ;;
        *) return 0 ;;
    esac
    [ "$_cm_v" -gt 0 ] 2>/dev/null || return 0
    _snap_v "$_cm_pol" "$_cm_v" down && _cm_v=$_SNAP || { log "频率上限无法对齐到 $_cm_pol 的支持列表，跳过"; return 0; }
    _rn "$_cm_f"; _cm_cur=$REPLY
    [ -n "$_cm_cur" ] || return 0
    _rn "$_cm_pol/scaling_min_freq"; _cm_min=$REPLY
    if [ -n "$_cm_min" ] && [ "$_cm_v" -lt "$_cm_min" ] 2>/dev/null; then
        log "上限 $_cm_v 低于当前最低频率 $_cm_min，跳过以避免 min/max 冲突"
        return 0
    fi
    if [ "$_cm_cur" -gt "$_cm_v" ] 2>/dev/null; then
        set_val "$_cm_f" "$_cm_v"
    fi
}

# 仅当当前值正好是游戏档写进去的值时才降回；目标为 0 时回落到原厂快照，
# 避免向 scaling_min_freq 写入非法值 0。
lower_ours() {
    _rn "$1"; _lo_cur=$REPLY
    [ -n "$_lo_cur" ] || return 0
    [ "$_lo_cur" = "$3" ] || return 0
    if [ "$2" -gt 0 ] 2>/dev/null; then
        set_val "$1" "$2"
    else
        _kv_lookup "$DEF" "$1"; _lo_def=$_KV
        [ -n "$_lo_def" ] && set_val "$1" "$_lo_def"
    fi
}

# 撤销本模块写入的省电上限：不做“当前值必须等于配置值”的精确匹配，
# 交由 restore_one_if_owned 处理内核钳位/外部改写。
restore_eco_caps() {
    # 归属记录保存的是实际写入值；配置可能在档位存续期间变化，
    # 因此不得再用当前 ECO_MAX 配置反推历史写入值。
    restore_one_if_owned "$CPU0/scaling_max_freq" || SF_WRITE_FAILED=1
    restore_one_if_owned "$CPU6/scaling_max_freq" || SF_WRITE_FAILED=1
}

# 退出游戏 / 进入省电档时，把"我们抬起来的最低频率"放回首次采集的基线值。
# 比对基准必须是 snap 后的实际写入值，不能用原始配置值。
settle_min() {
    _st_file=$1
    _st_pol=$2
    _st_target=$3
    _kv_lookup "$APPLIED" "$_st_file"; _st_last=$_KV
    [ -n "$_st_last" ] || {
        [ "$_st_target" -gt 0 ] 2>/dev/null && raise_min "$_st_file" "$_st_target"
        return 0
    }
    _rn "$_st_file"; _st_cur=$REPLY
    if [ "$_st_cur" != "$_st_last" ]; then
        # 外部值已变化：交由归属保护释放记录，不再覆盖外部管理者。
        restore_one_if_owned "$_st_file" || SF_WRITE_FAILED=1
        return 0
    fi
    restore_one_if_owned "$_st_file" || { SF_WRITE_FAILED=1; return 1; }
    # 先恢复到基线，再应用当前档位目标；配置变更不影响历史归属判定。
    if [ "$_st_target" -gt 0 ] 2>/dev/null; then
        raise_min "$_st_file" "$_st_target"
    fi
    return 0
}

apply_on() {
    if ! device_ok; then
        log "设备身份/CPU 拓扑/WALT 必需节点未通过安全检查，拒绝写入日常档"
        return 2
    fi
    lock_profile || return 1
    SF_WRITE_FAILED=0
    SF_WRITE_CONFLICT=0
    _sf_conflicted_paths=
    capture_all >/dev/null 2>&1 || log "部分节点预采集未完成；逐节点写入前仍会强制检查原始快照"
    restore_eco_caps
    reassert_on
    [ -n "$DISPLAY_UCLAMP_PATH" ] && set_pct "$DISPLAY_UCLAMP_PATH" "$DISPLAY_UCLAMP"
    if [ "$TOP_UCLAMP" != "0" ] 2>/dev/null; then
        [ -n "$TOP_APP_UCLAMP_PATH" ] && set_pct "$TOP_APP_UCLAMP_PATH" "$TOP_UCLAMP"
    else
        [ -n "$TOP_APP_UCLAMP_PATH" ] && restore_one_if_owned "$TOP_APP_UCLAMP_PATH"
    fi
    cap_max "$CPU0/scaling_max_freq" "$ON_MAX0"
    # 退出游戏后把游戏档抬起来的最低频率降回日常档（只降我们自己设过的值）
    settle_min "$CPU0/scaling_min_freq" "$CPU0" "$ON_MIN0" "$GAME_MIN0"
    settle_min "$CPU6/scaling_min_freq" "$CPU6" "$ON_MIN6" "$GAME_MIN6"
    [ "${SF_WRITE_CONFLICT:-0}" = 1 ] && log "档位已应用，但存在外部节点占用；冲突节点已跳过写入"
    unlock_profile
    [ "${SF_WRITE_FAILED:-0}" = 0 ]
}

apply_game() {
    if ! device_ok; then
        log "设备身份/CPU 拓扑/WALT 必需节点未通过安全检查，拒绝写入游戏档"
        return 2
    fi
    lock_profile || return 1
    SF_WRITE_FAILED=0
    SF_WRITE_CONFLICT=0
    _sf_conflicted_paths=
    capture_all >/dev/null 2>&1 || log "部分节点预采集未完成；逐节点写入前仍会强制检查原始快照"
    restore_eco_caps
    set_freq "$W0/hispeed_freq"  "$GAME_HS0"  "$CPU0"
    set_val  "$W0/hispeed_load"  "$GAME_LOAD0"
    set_freq "$W0/rtg_boost_freq" "$GAME_RTG0" "$CPU0"
    raise_min "$CPU0/scaling_min_freq" "$GAME_MIN0"
    set_freq "$W6/hispeed_freq"  "$GAME_HS6"  "$CPU6"
    set_val  "$W6/hispeed_load"  "$GAME_LOAD6"
    set_freq "$W6/rtg_boost_freq" "$GAME_RTG6" "$CPU6"
    set_val  "$W0/down_rate_limit_us" "$GAME_DOWN_RATE"
    set_val  "$W6/down_rate_limit_us" "$GAME_DOWN_RATE"
    if [ "$GAME_UP_RATE" -gt 0 ] 2>/dev/null; then
        if [ -e "$W0/up_rate_limit_us" ]; then set_val "$W0/up_rate_limit_us" "$GAME_UP_RATE"; else log "低簇 up_rate_limit 节点不存在，跳过可选项"; fi
        if [ -e "$W6/up_rate_limit_us" ]; then set_val "$W6/up_rate_limit_us" "$GAME_UP_RATE"; else log "高簇 up_rate_limit 节点不存在，跳过可选项"; fi
    fi
    raise_min "$CPU6/scaling_min_freq" "$GAME_MIN6"
    [ -n "$DISPLAY_UCLAMP_PATH" ] && set_pct "$DISPLAY_UCLAMP_PATH" "$DISPLAY_UCLAMP"
    if [ -n "$TOP_APP_UCLAMP_PATH" ]; then
        if [ "$TOP_UCLAMP" != "0" ] 2>/dev/null; then
            set_pct "$TOP_APP_UCLAMP_PATH" "$TOP_UCLAMP"
        else
            set_pct "$TOP_APP_UCLAMP_PATH" "$GAME_UCLAMP"
        fi
    fi
    [ "${SF_WRITE_CONFLICT:-0}" = 1 ] && log "档位已应用，但存在外部节点占用；冲突节点已跳过写入"
    unlock_profile
    [ "${SF_WRITE_FAILED:-0}" = 0 ]
}

apply_eco() {
    if ! device_ok; then
        log "设备身份/CPU 拓扑/WALT 必需节点未通过安全检查，拒绝写入省电档"
        return 2
    fi
    lock_profile || return 1
    SF_WRITE_FAILED=0
    SF_WRITE_CONFLICT=0
    _sf_conflicted_paths=
    capture_all >/dev/null 2>&1 || log "部分节点预采集未完成；逐节点写入前仍会强制检查原始快照"
    set_freq "$W0/hispeed_freq" "$ECO_HS0" "$CPU0"
    set_val "$W0/hispeed_load" "$ECO_LOAD"
    set_freq "$W0/rtg_boost_freq" "$ON_RTG0" "$CPU0"
    set_val "$W0/down_rate_limit_us" "$ON_DOWN_RATE"
    set_freq "$W6/hispeed_freq" "$ECO_HS6" "$CPU6"
    set_val "$W6/hispeed_load" "$ECO_LOAD"
    set_freq "$W6/rtg_boost_freq" "$ON_RTG6" "$CPU6"
    set_val "$W6/down_rate_limit_us" "$ON_DOWN_RATE"
    if [ "$ON_UP_RATE" -gt 0 ] 2>/dev/null; then
        [ -e "$W0/up_rate_limit_us" ] && set_val "$W0/up_rate_limit_us" "$ON_UP_RATE"
        [ -e "$W6/up_rate_limit_us" ] && set_val "$W6/up_rate_limit_us" "$ON_UP_RATE"
    else
        restore_one_if_owned "$W0/up_rate_limit_us"
        restore_one_if_owned "$W6/up_rate_limit_us"
    fi
    _kv_lookup "$DEF" "$CPU0/scaling_min_freq"
    settle_min "$CPU0/scaling_min_freq" "$CPU0" "$_KV" "$ON_MIN0" "$GAME_MIN0"
    _kv_lookup "$DEF" "$CPU6/scaling_min_freq"
    settle_min "$CPU6/scaling_min_freq" "$CPU6" "$_KV" "$ON_MIN6" "$GAME_MIN6"
    cap_max "$CPU0/scaling_max_freq" "$ECO_MAX0"
    cap_max "$CPU6/scaling_max_freq" "$ECO_MAX6"
    [ -n "$DISPLAY_UCLAMP_PATH" ] && set_pct "$DISPLAY_UCLAMP_PATH" "$ECO_UCLAMP"
    [ -n "$TOP_APP_UCLAMP_PATH" ] && set_pct "$TOP_APP_UCLAMP_PATH" 0
    [ "${SF_WRITE_CONFLICT:-0}" = 1 ] && log "档位已应用，但存在外部节点占用；冲突节点已跳过写入"
    unlock_profile
    [ "${SF_WRITE_FAILED:-0}" = 0 ]
}

# 只升不降：当前值已经高于目标（厂商/其它模块给得更高）时不动它，
# 避免日常档把设备调得比原厂更保守。ON_HS_POLICY=set 可恢复旧的绝对写入语义。
raise_freq() {
    _snap_v "$3" "$2" up && _rr_val=$_SNAP || { log "频率 $2 无法对齐到 $3 的支持列表，跳过"; return 0; }
    _rn "$1" || return 0; _rr_cur=$REPLY
    _kv_lookup "$APPLIED" "$1"; _rr_last=$_KV

    # 当前值若仍是本模块写入的游戏/省电档值，日常档必须先回到
    # max(原厂快照, 日常目标)，不能把自己的高值误当成厂商高值保留。
    if [ -n "$_rr_last" ] && [ "$_rr_cur" = "$_rr_last" ]; then
        _kv_lookup "$DEF" "$1"; _rr_base=$_KV
        case "$_rr_base" in ''|*[!0-9]*) _rr_base= ;; esac
        if [ -n "$_rr_base" ] && [ "$_rr_base" -gt "$_rr_val" ] 2>/dev/null; then
            _rr_val=$_rr_base
        fi
        [ "$_rr_cur" = "$_rr_val" ] || set_val "$1" "$_rr_val"
        return 0
    fi

    # 非本模块拥有的当前值视为厂商/其它模块状态：只在低于目标时向上补齐。
    [ "$_rr_cur" -lt "$_rr_val" ] 2>/dev/null || return 0
    set_val "$1" "$_rr_val"
}

reassert_on() {
    if [ "$ON_HS_POLICY" = set ]; then
        set_freq "$W0/hispeed_freq"  "$ON_HS0"  "$CPU0"
        set_freq "$W0/rtg_boost_freq" "$ON_RTG0" "$CPU0"
        set_freq "$W6/hispeed_freq"  "$ON_HS6"  "$CPU6"
        set_freq "$W6/rtg_boost_freq" "$ON_RTG6" "$CPU6"
    else
        raise_freq "$W0/hispeed_freq"  "$ON_HS0"  "$CPU0"
        raise_freq "$W0/rtg_boost_freq" "$ON_RTG0" "$CPU0"
        raise_freq "$W6/hispeed_freq"  "$ON_HS6"  "$CPU6"
        raise_freq "$W6/rtg_boost_freq" "$ON_RTG6" "$CPU6"
    fi
    set_val  "$W0/hispeed_load"  "$ON_LOAD0"
    set_val  "$W0/down_rate_limit_us" "$ON_DOWN_RATE"
    if [ "$ON_UP_RATE" -gt 0 ] 2>/dev/null && [ -e "$W0/up_rate_limit_us" ]; then
        set_val "$W0/up_rate_limit_us" "$ON_UP_RATE"
    else
        restore_one_if_owned "$W0/up_rate_limit_us"
    fi
    raise_min "$CPU0/scaling_min_freq" "$ON_MIN0"
    set_val  "$W6/hispeed_load"  "$ON_LOAD6"
    set_val  "$W6/down_rate_limit_us" "$ON_DOWN_RATE"
    if [ "$ON_UP_RATE" -gt 0 ] 2>/dev/null && [ -e "$W6/up_rate_limit_us" ]; then
        set_val "$W6/up_rate_limit_us" "$ON_UP_RATE"
    else
        restore_one_if_owned "$W6/up_rate_limit_us"
    fi
    raise_min "$CPU6/scaling_min_freq" "$ON_MIN6"
}

# 漂移检测：只读比较 WALT 关键项，不把偏差直接认定为模块故障。
# 后续重新应用会经过 set_val 的归属门禁；发现外部修改时不会争抢写入权。
_drift_one() { # file expected policy low|eq
    if [ "$4" = eq ]; then
        _dr_e=$2
    else
        _snap_v "$3" "$2" up && _dr_e=$_SNAP || return 0
    fi
    _rn "$1" || return 0; _dr_c=$REPLY
    if [ "$4" = eq ]; then
        [ "$_dr_c" = "$_dr_e" ] || return 1
    else
        [ "$_dr_c" -ge "$_dr_e" ] 2>/dev/null || return 1
    fi
    return 0
}

# drift_detect_v 把偏差项数放入 DRIFT_N；drift_detect 为打印包装。
drift_detect_v() { # mode
    _dd_hs0=$ON_HS0; _dd_hs6=$ON_HS6; _dd_rtg0=$ON_RTG0; _dd_rtg6=$ON_RTG6
    _dd_load0=$ON_LOAD0; _dd_load6=$ON_LOAD6; _dd_down=$ON_DOWN_RATE
    if [ "$1" = game ]; then
        _dd_hs0=$GAME_HS0; _dd_hs6=$GAME_HS6; _dd_rtg0=$GAME_RTG0; _dd_rtg6=$GAME_RTG6
        _dd_load0=$GAME_LOAD0; _dd_load6=$GAME_LOAD6; _dd_down=$GAME_DOWN_RATE
    fi
    _dd_n=0
    _drift_one "$W0/hispeed_freq"    "$_dd_hs0"   "$CPU0" low || _dd_n=$((_dd_n + 1))
    _drift_one "$W6/hispeed_freq"    "$_dd_hs6"   "$CPU6" low || _dd_n=$((_dd_n + 1))
    _drift_one "$W0/rtg_boost_freq"  "$_dd_rtg0"  "$CPU0" low || _dd_n=$((_dd_n + 1))
    _drift_one "$W6/rtg_boost_freq"  "$_dd_rtg6"  "$CPU6" low || _dd_n=$((_dd_n + 1))
    _drift_one "$W0/hispeed_load"    "$_dd_load0" "" eq || _dd_n=$((_dd_n + 1))
    _drift_one "$W6/hispeed_load"    "$_dd_load6" "" eq || _dd_n=$((_dd_n + 1))
    _drift_one "$W0/down_rate_limit_us" "$_dd_down" "" eq || _dd_n=$((_dd_n + 1))
    _drift_one "$W6/down_rate_limit_us" "$_dd_down" "" eq || _dd_n=$((_dd_n + 1))
    if [ -n "$DISPLAY_UCLAMP_PATH" ]; then
        _rn "$DISPLAY_UCLAMP_PATH"; _dd_c=$REPLY
        _dd_want=$DISPLAY_UCLAMP
        [ "$1" = eco ] && _dd_want=$ECO_UCLAMP
        pct_matches "$_dd_c" "$_dd_want" || _dd_n=$((_dd_n + 1))
    fi
    DRIFT_N=$_dd_n
}
drift_detect() { # mode
    drift_detect_v "$1"
    _say "$DRIFT_N"
}

restore_all_locked() {
    [ -f "$APPLIED" ] || return 0
    cp "$APPLIED" "$APPLIED.restore" 2>/dev/null || return 1
    _rl_failed=0
    while IFS= read -r _rl_line; do
        _rl_p=${_rl_line%% *}
        [ -n "$_rl_p" ] || continue
        restore_one_if_owned "$_rl_p" || _rl_failed=1
    done < "$APPLIED.restore"
    rm -f "$APPLIED.restore" 2>/dev/null
    return "$_rl_failed"
}

apply_off() {
    lock_profile || return 1
    restore_all_locked
    _ro_rc=$?
    unlock_profile
    return "$_ro_rc"
}

restore_all() {
    lock_profile || return 1
    restore_all_locked
    _ra_rc=$?
    unlock_profile
    return "$_ra_rc"
}

# ---------- 参数写入互斥 ----------
PROFILE_LOCK=$DATADIR/profile.lock

# 纯 Shell 解析 /proc/<pid>/stat 的第 22 字段（starttime），不产生 sed/awk 子进程。
# _pstate_v / _pstart_v 把结果放入 _PSTATE / _PSTART（失败时为空），供库内免子 Shell 调用。
_pstate_v() {
    _PSTATE=
    [ -r "$PROC/$1/stat" ] || return 1
    IFS= read -r _ps_line 2>/dev/null < "$PROC/$1/stat" || return 1
    _ps_rest=${_ps_line##*) }
    set -- $_ps_rest
    [ -n "$1" ] || return 1
    _PSTATE=$1
}
proc_state() {
    _pstate_v "$1" || return 1
    _say "$_PSTATE"
}

_pstart_v() {
    _PSTART=
    [ -r "$PROC/$1/stat" ] || return 1
    IFS= read -r _pst_line 2>/dev/null < "$PROC/$1/stat" || return 1
    _pst_rest=${_pst_line##*) }
    set -- $_pst_rest
    [ "$#" -ge 20 ] || return 1
    shift 19
    _PSTART=$1
}
proc_start_time() {
    _pstart_v "$1" || return 1
    _say "$_PSTART"
}

# 锁回收采用短时 reaper gate 串行化。所有竞争者在 mkdir 主锁后再次检查 gate，
# 防止“旧锁已判死、新实例刚建锁”时另一个回收者拆掉新锁。
# 若 reaper gate 自身被 SIGKILL 留下，等待者按 gate 内 PID/starttime 判死后回收；
# 活着的回收者仍保持 fail-closed，避免并发回收。
lock_owner_stale() {
    _los_dir=$1
    _rn "$_los_dir/pid"; _los_line=$REPLY
    _los_pid=${_los_line%% *}
    _los_start=${_los_line#* }
    [ "$_los_start" = "$_los_line" ] && _los_start=
    case "$_los_pid" in
        ''|*[!0-9]*)
            _los_mtime=$(stat -c %Y "$_los_dir" 2>/dev/null)
            _los_now=$(date +%s 2>/dev/null)
            case "$_los_mtime:$_los_now" in *[!0-9:]*|:*) return 1 ;; esac
            [ "$_los_mtime" -gt 0 ] && [ $((_los_now - _los_mtime)) -gt 30 ] 2>/dev/null
            return
            ;;
    esac
    [ "$_los_pid" -gt 0 ] 2>/dev/null || return 1
    [ -d "$PROC/$_los_pid" ] || return 0
    # /proc 项存在但状态为僵尸/已退出时，死亡证明优先于 starttime 记录格式。
    _pstate_v "$_los_pid"; _los_state=$_PSTATE
    case "$_los_state" in Z|X) return 0 ;; esac
    # 其余活 PID：启动时间不可读/记录为空/非数字（记录损坏）时不冒险回收。
    [ -n "$_los_start" ] || return 1
    case "$_los_start" in *[!0-9]*) return 1 ;; esac
    _pstart_v "$_los_pid"; _los_live=$_PSTART
    [ -n "$_los_live" ] || return 1
    [ "$_los_live" != "$_los_start" ]
}

reap_gate_stale() {
    _rgs_gate=$1
    [ -d "$_rgs_gate" ] || return 0
    # 在判死前后绑定目录 inode 与 owner 记录，避免把检查期间被替换的新 gate 当成旧 gate。
    _rgs_inode=$(stat -c '%d:%i' "$_rgs_gate" 2>/dev/null) || return 1
    [ -n "$_rgs_inode" ] || return 1
    _rn "$_rgs_gate/pid"; _rgs_owner=$REPLY
    lock_owner_stale "$_rgs_gate" || return 1
    _rgs_inode_now=$(stat -c '%d:%i' "$_rgs_gate" 2>/dev/null) || return 1
    [ "$_rgs_inode_now" = "$_rgs_inode" ] || return 1
    _rn "$_rgs_gate/pid"; _rgs_owner_now=$REPLY
    [ "$_rgs_owner_now" = "$_rgs_owner" ] || return 1

    # 原子改名到本进程专属隔离路径；不直接 rm 公共 gate 路径。
    _pstart_v $$ && _rgs_start=$_PSTART || _rgs_start=unknown
    _rgs_quarantine="$_rgs_gate.stale.$$.$_rgs_start"
    [ ! -e "$_rgs_quarantine" ] || return 1
    mv "$_rgs_gate" "$_rgs_quarantine" 2>/dev/null || return 1

    # 防止检查后 gate 被替换：只清理 inode 与最初观察一致的目录。
    _rgs_moved_inode=$(stat -c '%d:%i' "$_rgs_quarantine" 2>/dev/null) || _rgs_moved_inode=
    _rn "$_rgs_quarantine/pid"; _rgs_moved_owner=$REPLY
    if [ "$_rgs_moved_inode" != "$_rgs_inode" ] || [ "$_rgs_moved_owner" != "$_rgs_owner" ]; then
        # 异常替换：尽可能恢复原路径；绝不删除身份不明的目录。
        if [ ! -e "$_rgs_gate" ]; then
            if mv "$_rgs_quarantine" "$_rgs_gate" 2>/dev/null; then
                _rgs_restored_inode=$(stat -c '%d:%i' "$_rgs_gate" 2>/dev/null) || _rgs_restored_inode=
                [ "$_rgs_restored_inode" = "$_rgs_moved_inode" ] || log "回收门禁隔离副本还原后 inode 复验失败，隔离路径保留/状态不确定：$_rgs_quarantine"
            else
                log "回收门禁隔离副本还原失败：$_rgs_quarantine"
            fi
        else
            log "原回收门禁路径已重建，跳过隔离副本还原：$_rgs_quarantine"
        fi
        return 1
    fi
    rm -rf "$_rgs_quarantine" 2>/dev/null
    [ ! -e "$_rgs_quarantine" ]
}

reap_lock_dir() {
    _rld_dir=$1
    _rld_gate="$_rld_dir.reap"
    mkdir "$_rld_gate" 2>/dev/null || return 1
    _pstart_v $$; _rld_start=$_PSTART
    # 启动时间读不到时不发布残缺记录（"$$ " 会让后续身份判定面对空 starttime）。
    [ -n "$_rld_start" ] || { rmdir "$_rld_gate" 2>/dev/null; return 1; }
    _rld_tmp="$_rld_gate/pid.tmp.$$"
    if ! _say "$$ $_rld_start" > "$_rld_tmp" 2>/dev/null || ! mv -f "$_rld_tmp" "$_rld_gate/pid" 2>/dev/null; then
        rm -f "$_rld_tmp" 2>/dev/null
        rmdir "$_rld_gate" 2>/dev/null
        return 1
    fi
    if [ -d "$_rld_dir" ] && lock_owner_stale "$_rld_dir"; then
        _rld_quarantine="$_rld_dir.stale.$$.$(date +%s)"
        if mv "$_rld_dir" "$_rld_quarantine" 2>/dev/null; then
            rm -rf "$_rld_quarantine" 2>/dev/null
            log "已隔离并清理失效锁目录: $_rld_dir"
        fi
    fi
    _rn "$_rld_gate/pid"; _rld_now=$REPLY
    [ "$_rld_now" = "$$ $_rld_start" ] && rm -rf "$_rld_gate" 2>/dev/null
    return 0
}

lock_profile() {
    _lp_tries=0
    while [ "$_lp_tries" -lt 20 ]; do
        if [ -d "$PROFILE_LOCK.reap" ]; then
            reap_gate_stale "$PROFILE_LOCK.reap" || { sleep 0.2; _lp_tries=$((_lp_tries + 1)); continue; }
        fi
        if mkdir "$PROFILE_LOCK" 2>/dev/null; then
            # reaper 可能在本进程检查后启动；gate 存在时不发布 PID，主动让出空目录。
            if [ -d "$PROFILE_LOCK.reap" ]; then
                rmdir "$PROFILE_LOCK" 2>/dev/null
                sleep 0.2
                _lp_tries=$((_lp_tries + 1))
                continue
            fi
            _pstart_v $$; _lp_self_start=$_PSTART
            [ -n "$_lp_self_start" ] || {
                rmdir "$PROFILE_LOCK" 2>/dev/null
                log "无法读取参数锁属主启动时间，拒绝本轮写入"
                return 1
            }
            _lp_tmp="$PROFILE_LOCK/pid.tmp.$$"
            if ! _say "$$ $_lp_self_start" > "$_lp_tmp" 2>/dev/null || ! mv -f "$_lp_tmp" "$PROFILE_LOCK/pid" 2>/dev/null; then
                rm -f "$_lp_tmp" "$PROFILE_LOCK/pid" 2>/dev/null
                rmdir "$PROFILE_LOCK" 2>/dev/null
                log "参数锁 PID 记录失败，拒绝本轮写入"
                return 1
            fi
            _rn "$PROFILE_LOCK/pid"; _lp_saved=$REPLY
            [ "$_lp_saved" = "$$ $_lp_self_start" ] || {
                rm -f "$PROFILE_LOCK/pid" 2>/dev/null
                rmdir "$PROFILE_LOCK" 2>/dev/null
                log "参数锁归属校验失败，拒绝本轮写入"
                return 1
            }
            return 0
        fi
        if [ ! -d "$PROFILE_LOCK.reap" ]; then reap_lock_dir "$PROFILE_LOCK" || :; fi
        sleep 0.2
        _lp_tries=$((_lp_tries + 1))
    done
    log "参数锁等待超时或回收门禁占用，跳过本轮档位写入"
    return 1
}

unlock_profile() {
    _rn "$PROFILE_LOCK/pid"; _up_line=$REPLY
    _pstart_v $$; _up_start=$_PSTART
    if [ -n "$_up_start" ] && [ "$_up_line" = "$$ $_up_start" ]; then
        rm -f "$PROFILE_LOCK/pid" 2>/dev/null
        rmdir "$PROFILE_LOCK" 2>/dev/null
    fi
}

# ---------- 进程 ----------
pid_is_alive() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "$PROC/$1" ]
}

pid_is_ours() {
    _po_p=$1
    _po_kind=$2
    _po_expected_start=${3:-}
    pid_is_alive "$_po_p" || return 1
    if [ -n "$_po_expected_start" ]; then
        _po_live_start=$(proc_start_time "$_po_p" 2>/dev/null) || return 1
        [ "$_po_live_start" = "$_po_expected_start" ] || return 1
    fi
    _po_cmd=
    { IFS= read -r _po_cmd < "$PROC/$_po_p/cmdline"; } 2>/dev/null
    case "$_po_kind:$_po_cmd" in
        daemon:*smoothflow/bin/daemon.sh*|supervisor:*smoothflow/bin/supervisor.sh*) return 0 ;;
    esac
    return 1
}

# 退出窗口：进程收到 SIGTERM/SIGKILL 后，内核已释放其地址空间（cmdline 读为空），
# 但尚未变成僵尸（Z）或被回收。此时 pid_is_ours 因 cmdline 为空返回失败，
# 而 stop_daemon 末尾的存活复核又看到“PID 在、starttime 一致、状态非 Z/X”，导致误判失败。
# 仅当 PID 仍在、记录的 starttime 为数字且与现值逐字一致（同一进程，非 PID 复用）、
# 状态非 Z/X、cmdline 为空时返回 0。只用于“继续等待其消亡”，绝不作为发送信号的依据。
pid_exit_pending() {
    _pe_p=$1
    _pe_start=$2
    case "$_pe_p" in ''|*[!0-9]*) return 1 ;; esac
    case "$_pe_start" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "$PROC/$_pe_p" ] || return 1
    _pstart_v "$_pe_p" || return 1
    [ "$_PSTART" = "$_pe_start" ] || return 1
    _pstate_v "$_pe_p" || return 1
    case "$_PSTATE" in Z|X|x) return 1 ;; esac
    _pe_cmd=
    { IFS= read -r _pe_cmd < "$PROC/$_pe_p/cmdline"; } 2>/dev/null
    [ -z "$_pe_cmd" ]
}

daemon_alive() {
    [ -f "$PIDF" ] || return 1
    _rn "$PIDF" || return 1; _da_line=$REPLY
    _da_p=${_da_line%% *}
    _da_start=${_da_line#* }
    [ "$_da_start" = "$_da_line" ] && _da_start=
    pid_is_ours "$_da_p" daemon "$_da_start"
}

supervisor_alive() {
    [ -f "$SUPIDF" ] || return 1
    _rn "$SUPIDF" || return 1; _sa_line=$REPLY
    _sa_p=${_sa_line%% *}
    _sa_start=${_sa_line#* }
    [ "$_sa_start" = "$_sa_line" ] && _sa_start=
    pid_is_ours "$_sa_p" supervisor "$_sa_start"
}

# daemon 独立原子锁：将“检查实例→发布 PID”纳入同一 mkdir 锁区间。
acquire_daemon_lock() {
    _adl_tries=0
    while [ "$_adl_tries" -lt 20 ]; do
        if [ -d "$DAEMON_LOCK.reap" ]; then
            reap_gate_stale "$DAEMON_LOCK.reap" || { sleep 0.2; _adl_tries=$((_adl_tries + 1)); continue; }
        fi
        if mkdir "$DAEMON_LOCK" 2>/dev/null; then
            if [ -d "$DAEMON_LOCK.reap" ]; then
                rmdir "$DAEMON_LOCK" 2>/dev/null
                sleep 0.2
                _adl_tries=$((_adl_tries + 1))
                continue
            fi
            _pstart_v $$; _adl_start=$_PSTART
            [ -n "$_adl_start" ] || {
                rmdir "$DAEMON_LOCK" 2>/dev/null
                log "无法读取 daemon 锁属主启动时间，拒绝启动"
                return 1
            }
            _adl_tmp="$DAEMON_LOCK/pid.tmp.$$"
            if ! _say "$$ $_adl_start" > "$_adl_tmp" 2>/dev/null || ! mv -f "$_adl_tmp" "$DAEMON_LOCK/pid" 2>/dev/null; then
                rm -f "$_adl_tmp" 2>/dev/null
                rmdir "$DAEMON_LOCK" 2>/dev/null
                log "daemon 锁记录失败，拒绝启动"
                return 1
            fi
            _rn "$DAEMON_LOCK/pid"; _adl_saved=$REPLY
            [ "$_adl_saved" = "$$ $_adl_start" ] || {
                rm -f "$DAEMON_LOCK/pid" 2>/dev/null
                rmdir "$DAEMON_LOCK" 2>/dev/null
                log "daemon 锁归属校验失败，拒绝启动"
                return 1
            }
            return 0
        fi
        [ -d "$DAEMON_LOCK.reap" ] || reap_lock_dir "$DAEMON_LOCK" || :
        sleep 0.2
        _adl_tries=$((_adl_tries + 1))
    done
    log "daemon 锁被占用或回收门禁异常，拒绝重复启动"
    return 1
}
release_daemon_lock() {
    _rn "$DAEMON_LOCK/pid"; _rdl_line=$REPLY
    _pstart_v $$ && _rdl_start=$_PSTART || _rdl_start=${_adl_start:-}
    if [ "$_rdl_line" = "$$ $_rdl_start" ]; then
        rm -f "$DAEMON_LOCK/pid" 2>/dev/null
        rmdir "$DAEMON_LOCK" 2>/dev/null
    fi
}

# Supervisor 退避状态机：运行满 60 秒视为稳定；短命崩溃指数退避，8 次熔断。
supervisor_backoff_update() {
    _sbu_runtime=$1; _sbu_failures=$2; _sbu_backoff=$3
    case "$_sbu_runtime" in ''|*[!0-9]*) return 1 ;; esac
    case "$_sbu_failures" in ''|*[!0-9]*) return 1 ;; esac
    case "$_sbu_backoff" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$_sbu_runtime" -ge 60 ]; then
        _sbu_failures=0
        _sbu_backoff=10
    else
        _sbu_failures=$((_sbu_failures + 1))
        if [ "$_sbu_failures" -gt 1 ] && [ "$_sbu_backoff" -lt 300 ]; then
            _sbu_backoff=$((_sbu_backoff * 2))
            [ "$_sbu_backoff" -le 300 ] || _sbu_backoff=300
        fi
    fi
    _sbu_trip=0
    [ "$_sbu_failures" -ge 8 ] && _sbu_trip=1
    _say "$_sbu_failures $_sbu_backoff $_sbu_trip"
}

# 启动阶段专用：只恢复能以 PID+starttime 确认属主已死亡的遗留 .reap。
# 缺失/损坏属主记录、活 PID、无法读取启动时间均 fail-closed。
reap_gate_owner_stale() {
    _rgos_dir=$1
    _rn "$_rgos_dir/pid" || return 1; _rgos_line=$REPLY
    _rgos_pid=${_rgos_line%% *}
    _rgos_start=${_rgos_line#* }
    case "$_rgos_pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_rgos_pid" -gt 0 ] 2>/dev/null || return 1
    [ -n "$_rgos_start" ] && [ "$_rgos_start" != "$_rgos_line" ] || return 1
    [ -d "$PROC/$_rgos_pid" ] || return 0
    _pstate_v "$_rgos_pid"; _rgos_state=$_PSTATE
    case "$_rgos_state" in Z|X) return 0 ;; esac
    # PID 存活才需要比对 starttime：非数字即记录损坏，无法比对，一律不判
    # 陈旧（与本函数头注的 fail-closed 承诺一致），不得以字符串不等冒充
    # 死亡证明。PID 已不存在/僵尸时死亡由缺席本身证明，与 starttime 无关。
    case "$_rgos_start" in *[!0-9]*) return 1 ;; esac
    _pstart_v "$_rgos_pid" || return 1; _rgos_live=$_PSTART
    [ -n "$_rgos_live" ] || return 1
    [ "$_rgos_live" != "$_rgos_start" ]
}
gate_has_owner_record() {
    _rn "$1/pid" || return 1; _ghor_line=$REPLY
    _ghor_pid=${_ghor_line%% *}
    _ghor_start=${_ghor_line#* }
    case "$_ghor_pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_ghor_pid" -gt 0 ] 2>/dev/null || return 1
    [ -n "$_ghor_start" ] && [ "$_ghor_start" != "$_ghor_line" ]
}

# 无属主记录 gate 的时限恢复协议：仅处理 pid 记录缺失/为空/不可解析的 gate
# （持锁者或回收者在 mkdir 后、发布 pid 记录前被杀的残留）。有命名属主的
# gate 一律不归本协议处理。安全边界：年龄须超过 30 秒（与 lock_owner_stale
# 的无记录规则一致）；两次观察之间 inode、mtime、记录内容必须完全不变；
# 删除只针对原子改名后的本进程隔离副本，绝不直接删除公共 gate 路径。
recover_unproven_reap_gate() {
    _rug_gate=$1
    [ -d "$_rug_gate" ] || return 0
    gate_has_owner_record "$_rug_gate" && return 1
    _rug_inode=$(stat -c '%d:%i' "$_rug_gate" 2>/dev/null) || return 1
    [ -n "$_rug_inode" ] || return 1
    _rug_mtime=$(stat -c %Y "$_rug_gate" 2>/dev/null) || return 1
    _rug_now=$(date +%s 2>/dev/null) || return 1
    case "$_rug_mtime:$_rug_now" in *[!0-9:]*|:*) return 1 ;; esac
    [ "$_rug_mtime" -gt 0 ] 2>/dev/null || return 1
    [ $((_rug_now - _rug_mtime)) -gt 30 ] 2>/dev/null || return 1
    _rn "$_rug_gate/pid"; _rug_line=$REPLY
    sleep 1
    [ -d "$_rug_gate" ] || return 1
    [ "$(stat -c '%d:%i' "$_rug_gate" 2>/dev/null)" = "$_rug_inode" ] || return 1
    [ "$(stat -c %Y "$_rug_gate" 2>/dev/null)" = "$_rug_mtime" ] || return 1
    _rn "$_rug_gate/pid"; _rug_line_now=$REPLY
    [ "$_rug_line_now" = "$_rug_line" ] || return 1
    gate_has_owner_record "$_rug_gate" && return 1
    _pstart_v $$ && _rug_start=$_PSTART || _rug_start=unknown
    _rug_quarantine="$_rug_gate.stale.$$.$_rug_start"
    [ ! -e "$_rug_quarantine" ] || return 1
    mv "$_rug_gate" "$_rug_quarantine" 2>/dev/null || return 1
    _rug_quarantine_inode=$(stat -c '%d:%i' "$_rug_quarantine" 2>/dev/null) || _rug_quarantine_inode=
    if [ "$_rug_quarantine_inode" != "$_rug_inode" ]; then
        if [ ! -e "$_rug_gate" ]; then
            if mv "$_rug_quarantine" "$_rug_gate" 2>/dev/null; then
                _rug_restored_inode=$(stat -c '%d:%i' "$_rug_gate" 2>/dev/null) || _rug_restored_inode=
                [ "$_rug_restored_inode" = "$_rug_quarantine_inode" ] || log "无属主回收门禁隔离副本还原后 inode 复验失败：$_rug_quarantine"
            else
                log "无属主回收门禁隔离副本还原失败：$_rug_quarantine"
            fi
        else
            log "原回收门禁路径已重建，跳过无属主隔离副本还原：$_rug_quarantine"
        fi
        return 1
    fi
    # 与严格证明路径对齐：改名后再读隔离副本的属主记录。末次观察到改名之间
    # 若迟到的属主刚发布记录（内容变化，或出现可解析的属主记录），一律
    # 还原不删——双重观察只能证明观察期内无变化，不能证明改名瞬间无变化。
    _rn "$_rug_quarantine/pid"; _rug_moved_line=$REPLY
    if [ "$_rug_moved_line" != "$_rug_line" ] || gate_has_owner_record "$_rug_quarantine"; then
        if [ ! -e "$_rug_gate" ]; then
            if mv "$_rug_quarantine" "$_rug_gate" 2>/dev/null; then
                _rug_restored_inode=$(stat -c '%d:%i' "$_rug_gate" 2>/dev/null) || _rug_restored_inode=
                [ "$_rug_restored_inode" = "$_rug_quarantine_inode" ] || log "无属主回收门禁隔离副本还原后 inode 复验失败：$_rug_quarantine"
            else
                log "无属主回收门禁隔离副本还原失败：$_rug_quarantine"
            fi
        else
            log "原回收门禁路径已重建，跳过无属主隔离副本还原：$_rug_quarantine"
        fi
        return 1
    fi
    rm -rf "$_rug_quarantine" 2>/dev/null || return 1
    [ ! -e "$_rug_quarantine" ] || return 1
    log "已按无属主记录时限协议恢复遗留回收门禁：$_rug_gate"
    return 0
}

recover_stale_reap_gate() {
    _rsrg_gate=$1
    [ -d "$_rsrg_gate" ] || return 0
    if ! reap_gate_owner_stale "$_rsrg_gate"; then
        # 严格证明失败：有命名属主的 gate 一律保留（fail-closed）；
        # 仅无属主记录的残留 gate 允许走时限协议恢复。
        if gate_has_owner_record "$_rsrg_gate"; then
            log "保留非陈旧或身份不确定的回收门禁：$_rsrg_gate"
            return 1
        fi
        recover_unproven_reap_gate "$_rsrg_gate" && return 0
        log "保留非陈旧或身份不确定的回收门禁：$_rsrg_gate"
        return 1
    fi
    # 判定后再次复核，随后原子隔离；绝不直接删除公共 gate 路径。
    _rsrg_inode=$(stat -c '%d:%i' "$_rsrg_gate" 2>/dev/null) || return 1
    _rn "$_rsrg_gate/pid" || return 1; _rsrg_owner=$REPLY
    reap_gate_owner_stale "$_rsrg_gate" || return 1
    [ "$(stat -c '%d:%i' "$_rsrg_gate" 2>/dev/null)" = "$_rsrg_inode" ] || return 1
    { _rn "$_rsrg_gate/pid"; [ "$REPLY" = "$_rsrg_owner" ]; } || return 1
    _pstart_v $$ && _rsrg_start=$_PSTART || _rsrg_start=unknown
    _rsrg_quarantine="$_rsrg_gate.stale.$$.$_rsrg_start"
    [ ! -e "$_rsrg_quarantine" ] || return 1
    mv "$_rsrg_gate" "$_rsrg_quarantine" 2>/dev/null || return 1
    _rsrg_moved_inode=$(stat -c '%d:%i' "$_rsrg_quarantine" 2>/dev/null) || _rsrg_moved_inode=
    if [ "$_rsrg_moved_inode" != "$_rsrg_inode" ]; then
        if [ ! -e "$_rsrg_gate" ]; then
            if mv "$_rsrg_quarantine" "$_rsrg_gate" 2>/dev/null; then
                _rsrg_restored_inode=$(stat -c '%d:%i' "$_rsrg_gate" 2>/dev/null) || _rsrg_restored_inode=
                [ "$_rsrg_restored_inode" = "$_rsrg_moved_inode" ] || log "严格回收门禁隔离副本还原后 inode 复验失败：$_rsrg_quarantine"
            else
                log "严格回收门禁隔离副本还原失败：$_rsrg_quarantine"
            fi
        else
            log "原回收门禁路径已重建，跳过严格隔离副本还原：$_rsrg_quarantine"
        fi
        return 1
    fi
    if { _rn "$_rsrg_quarantine/pid"; [ "$REPLY" != "$_rsrg_owner" ]; }; then
        if [ ! -e "$_rsrg_gate" ]; then
            if mv "$_rsrg_quarantine" "$_rsrg_gate" 2>/dev/null; then
                _rsrg_restored_inode=$(stat -c '%d:%i' "$_rsrg_gate" 2>/dev/null) || _rsrg_restored_inode=
                [ "$_rsrg_restored_inode" = "$_rsrg_moved_inode" ] || log "严格回收门禁隔离副本还原后 inode 复验失败：$_rsrg_quarantine"
            else
                log "严格回收门禁隔离副本还原失败：$_rsrg_quarantine"
            fi
        else
            log "原回收门禁路径已重建，跳过严格隔离副本还原：$_rsrg_quarantine"
        fi
        return 1
    fi
    rm -rf "$_rsrg_quarantine" 2>/dev/null || return 1
    [ ! -e "$_rsrg_quarantine" ] || return 1
    log "已安全恢复遗留回收门禁：$_rsrg_gate"
    return 0
}
recover_stale_reap_gates() {
    daemon_alive && { log "daemon 仍运行，拒绝恢复回收门禁"; return 1; }
    supervisor_alive && { log "supervisor 仍运行，拒绝恢复回收门禁"; return 1; }
    _rsrg_rc=0
    for _rsrg_path in "$PROFILE_LOCK.reap" "$SUPLOCK.reap" "$DAEMON_LOCK.reap" "$SESSION_LOCK.reap"; do
        recover_stale_reap_gate "$_rsrg_path" || _rsrg_rc=1
    done
    return "$_rsrg_rc"
}

# supervisor 使用独立目录锁，避免 service.sh 和手动 start 并发拉起多个实例。
acquire_supervisor_lock() {
    _asl_tries=0
    while [ "$_asl_tries" -lt 20 ]; do
        if [ -d "$SUPLOCK.reap" ]; then
            reap_gate_stale "$SUPLOCK.reap" || { sleep 0.2; _asl_tries=$((_asl_tries + 1)); continue; }
        fi
        if mkdir "$SUPLOCK" 2>/dev/null; then
            if [ -d "$SUPLOCK.reap" ]; then
                rmdir "$SUPLOCK" 2>/dev/null
                sleep 0.2
                _asl_tries=$((_asl_tries + 1))
                continue
            fi
            _pstart_v $$; _asl_start=$_PSTART
            [ -n "$_asl_start" ] || {
                rmdir "$SUPLOCK" 2>/dev/null
                log "无法读取 supervisor 锁属主启动时间，拒绝启动"
                return 1
            }
            _asl_tmp="$SUPLOCK/pid.tmp.$$"
            if ! _say "$$ $_asl_start" > "$_asl_tmp" 2>/dev/null || ! mv -f "$_asl_tmp" "$SUPLOCK/pid" 2>/dev/null; then
                rm -f "$_asl_tmp" "$SUPLOCK/pid" 2>/dev/null
                rmdir "$SUPLOCK" 2>/dev/null
                log "supervisor 锁记录失败，拒绝启动"
                return 1
            fi
            _rn "$SUPLOCK/pid"; _asl_saved=$REPLY
            [ "$_asl_saved" = "$$ $_asl_start" ] || {
                rm -f "$SUPLOCK/pid" 2>/dev/null
                rmdir "$SUPLOCK" 2>/dev/null
                log "supervisor 锁归属校验失败，拒绝启动"
                return 1
            }
            return 0
        fi
        if [ ! -d "$SUPLOCK.reap" ]; then reap_lock_dir "$SUPLOCK" || :; fi
        sleep 0.2
        _asl_tries=$((_asl_tries + 1))
    done
    log "supervisor 锁被占用或回收门禁异常，拒绝重复启动"
    return 1
}

release_supervisor_lock() {
    _rn "$SUPLOCK/pid"; _rsl_line=$REPLY
    _pstart_v $$ && _rsl_start=$_PSTART || _rsl_start=${_asl_start:-}
    if [ "$_rsl_line" = "$$ $_rsl_start" ]; then
        rm -f "$SUPLOCK/pid" 2>/dev/null
        rmdir "$SUPLOCK" 2>/dev/null
    fi
}

trash_path() {
    [ -e "$1" ] || return 0
    mkdir -p "$TRASH" 2>/dev/null
    _tp_dst="$TRASH/$(basename "$1").$(date +%s)"
    if mv "$1" "$_tp_dst" 2>/dev/null; then
        log "已移动到临时目录: $_tp_dst"
        return 0
    fi
    log "归档失败: $1 -> $_tp_dst"
    return 1
}

set_stopped() { _say "$1" > "$STOPF" 2>/dev/null; }
is_stopped()  { _rn "$STOPF"; [ "$REPLY" = "1" ]; }

# 仅当 PID 文件仍保留本次 stop_daemon 捕获的内容时才删除。
# 避免停止旧实例时误删并发启动的新实例 PID 文件。
remove_pidfile_if_unchanged() {
    _rpi_path=$1
    _rpi_expected=$2
    _rpi_existed=$3
    [ "$_rpi_existed" = 1 ] && [ -f "$_rpi_path" ] || return 0
    _rpi_current=
    { IFS= read -r _rpi_current < "$_rpi_path"; } 2>/dev/null || :
    [ "$_rpi_current" = "$_rpi_expected" ] || return 0
    rm -f "$_rpi_path" 2>/dev/null
}

# 等待循环的“仍需等待”判定：本模块实例仍可确认，或处于 SIGKILL/SIGTERM 后的退出窗口。
# 信号发送仍只以 pid_is_ours 为准；退出窗口最多等满原有的有界轮次，随后由末尾复核 fail-closed。
_sd_still() {
    pid_is_ours "$1" "$2" "$3" && return 0
    pid_exit_pending "$1" "$3"
}

stop_daemon() {
    set_stopped 1 || { log "无法写入停止标记，拒绝终止/恢复守护进程"; return 1; }
    [ "$(read_node "$STOPF" 2>/dev/null)" = 1 ] || { log "停止标记读回校验失败"; return 1; }
    _sd_sp_existed=0; [ -f "$SUPIDF" ] && _sd_sp_existed=1
    _sd_dp_existed=0; [ -f "$PIDF" ] && _sd_dp_existed=1
    _sd_sp_line=$(read_node "$SUPIDF" 2>/dev/null) || _sd_sp_line=
    _sd_dp_line=$(read_node "$PIDF" 2>/dev/null) || _sd_dp_line=
    _sd_sp=${_sd_sp_line%% *}
    _sd_sp_start=${_sd_sp_line#* }
    [ "$_sd_sp_start" = "$_sd_sp_line" ] && _sd_sp_start=
    _sd_dp=${_sd_dp_line%% *}
    _sd_dp_start=${_sd_dp_line#* }
    [ "$_sd_dp_start" = "$_sd_dp_line" ] && _sd_dp_start=
    # PID 文件可能在进程取得锁后、发布 PID 前遭遇 SIGKILL，或残留旧实例记录；
    # 缺失、格式无效、属主已死亡或 PID 已复用时，回退读取锁目录的 PID+starttime。
    # PID 仍存在但身份/启动时间无法确认时，保留原记录并在后续检查中 fail-closed。
    _sd_sp_fallback=0
    _sd_sp_unverified_pid=
    case "$_sd_sp" in ''|*[!0-9]*) _sd_sp_fallback=1 ;; esac
    case "$_sd_sp_start" in ''|*[!0-9]*) _sd_sp_fallback=1 ;; esac
    if [ "$_sd_sp_fallback" = 0 ] && ! pid_is_ours "$_sd_sp" supervisor "$_sd_sp_start"; then
        if [ ! -d "$PROC/$_sd_sp" ]; then
            _sd_sp_fallback=1
        else
            _sd_sp_live=$(proc_start_time "$_sd_sp" 2>/dev/null) || _sd_sp_live=
            # PID 仍存在但身份/启动时间无法确认时，保留原记录并在后续检查中 fail-closed。
            [ -n "$_sd_sp_live" ] && [ "$_sd_sp_live" != "$_sd_sp_start" ] && _sd_sp_fallback=1
        fi
    fi
    if [ "$_sd_sp_fallback" = 1 ]; then
        case "$_sd_sp_start" in *[!0-9]*)
            case "$_sd_sp" in ''|*[!0-9]*) ;; *) [ -d "$PROC/$_sd_sp" ] && _sd_sp_unverified_pid=$_sd_sp ;; esac
        esac
        _sd_sp_lock_line=$(read_node "$SUPLOCK/pid" 2>/dev/null) || _sd_sp_lock_line=
        _sd_sp=${_sd_sp_lock_line%% *}
        _sd_sp_start=${_sd_sp_lock_line#* }
        [ "$_sd_sp_start" = "$_sd_sp_lock_line" ] && _sd_sp_start=
        [ -n "$_sd_sp" ] || _sd_sp_start=
        [ -n "$_sd_sp" ] && _sd_sp_unverified_pid=
    fi
    _sd_dp_fallback=0
    _sd_dp_unverified_pid=
    case "$_sd_dp" in ''|*[!0-9]*) _sd_dp_fallback=1 ;; esac
    case "$_sd_dp_start" in ''|*[!0-9]*) _sd_dp_fallback=1 ;; esac
    if [ "$_sd_dp_fallback" = 0 ] && ! pid_is_ours "$_sd_dp" daemon "$_sd_dp_start"; then
        if [ ! -d "$PROC/$_sd_dp" ]; then
            _sd_dp_fallback=1
        else
            _sd_dp_live=$(proc_start_time "$_sd_dp" 2>/dev/null) || _sd_dp_live=
            [ -n "$_sd_dp_live" ] && [ "$_sd_dp_live" != "$_sd_dp_start" ] && _sd_dp_fallback=1
        fi
    fi
    if [ "$_sd_dp_fallback" = 1 ]; then
        case "$_sd_dp_start" in *[!0-9]*)
            case "$_sd_dp" in ''|*[!0-9]*) ;; *) [ -d "$PROC/$_sd_dp" ] && _sd_dp_unverified_pid=$_sd_dp ;; esac
        esac
        _sd_dp_lock_line=$(read_node "$DAEMON_LOCK/pid" 2>/dev/null) || _sd_dp_lock_line=
        _sd_dp=${_sd_dp_lock_line%% *}
        _sd_dp_start=${_sd_dp_lock_line#* }
        [ "$_sd_dp_start" = "$_sd_dp_lock_line" ] && _sd_dp_start=
        [ -n "$_sd_dp" ] || _sd_dp_start=
        [ -n "$_sd_dp" ] && _sd_dp_unverified_pid=
    fi

    pid_is_ours "$_sd_sp" supervisor "$_sd_sp_start" && kill "$_sd_sp" 2>/dev/null
    pid_is_ours "$_sd_dp" daemon "$_sd_dp_start" && kill "$_sd_dp" 2>/dev/null
    _sd_wait=0
    while [ "$_sd_wait" -lt 25 ]; do
        _sd_alive=0
        _sd_still "$_sd_sp" supervisor "$_sd_sp_start" && _sd_alive=1
        _sd_still "$_sd_dp" daemon "$_sd_dp_start" && _sd_alive=1
        [ "$_sd_alive" = 0 ] && break
        sleep 0.2
        _sd_wait=$((_sd_wait + 1))
    done
    # 升级 SIGKILL 前紧贴信号再次核验身份；Shell 无法提供原子 pidfd 语义，仍有极窄残余窗口。
    pid_is_ours "$_sd_sp" supervisor "$_sd_sp_start" && kill -9 "$_sd_sp" 2>/dev/null
    pid_is_ours "$_sd_dp" daemon "$_sd_dp_start" && kill -9 "$_sd_dp" 2>/dev/null

    # SIGKILL 后再等待并复核；若 PID 仍存在且身份不确定，不宣称停止成功。
    _sd_wait2=0
    while [ "$_sd_wait2" -lt 25 ]; do
        _sd_alive=0
        _sd_still "$_sd_sp" supervisor "$_sd_sp_start" && _sd_alive=1
        _sd_still "$_sd_dp" daemon "$_sd_dp_start" && _sd_alive=1
        [ "$_sd_alive" = 0 ] && break
        sleep 0.2
        _sd_wait2=$((_sd_wait2 + 1))
    done
    _sd_failed=0
    for _sd_pair in "$_sd_sp|$_sd_sp_start|supervisor" "$_sd_dp|$_sd_dp_start|daemon" "$_sd_sp_unverified_pid||supervisor" "$_sd_dp_unverified_pid||daemon"; do
        # 模式中的 | 必须转义：mksh（Android /system/bin/sh）把未转义的 | 当作模式“或”，
        # 未转义时“去掉第一个 | 之后”的展开会得到空串，导致整个存活复核被跳过（rc7/rc8-opt 在 mksh 下的 fail-open）。
        _sd_p=${_sd_pair%%\|*}; _sd_rest=${_sd_pair#*\|}
        _sd_st=${_sd_rest%%\|*}; _sd_kind=${_sd_rest#*\|}
        case "$_sd_p" in ''|*[!0-9]*) continue ;; esac
        if [ -d "$PROC/$_sd_p" ]; then
            _sd_state=$(proc_state "$_sd_p" 2>/dev/null) || _sd_state=
            case "$_sd_state" in Z|X) continue ;; esac
            _sd_live_start=$(proc_start_time "$_sd_p" 2>/dev/null) || _sd_live_start=
            if [ -z "$_sd_st" ] || [ -z "$_sd_live_start" ] || [ "$_sd_live_start" = "$_sd_st" ]; then
                # 进程仍存在且无法确认不是本模块实例：保留 PID 记录并报失败。
                _sd_failed=1
                log "无法确认 $_sd_kind（PID $_sd_p）已停止；保留进程记录"
            fi
        fi
    done
    [ "$_sd_failed" = 0 ] || return 1
    remove_pidfile_if_unchanged "$PIDF" "$_sd_dp_line" "$_sd_dp_existed"
    remove_pidfile_if_unchanged "$SUPIDF" "$_sd_sp_line" "$_sd_sp_existed"
    log "守护进程停止已确认（等待 $((_sd_wait / 5))s + $((_sd_wait2 / 5))s）"
    return 0
}

# 生命周期锁独立于 profile/supervisor/daemon 锁，覆盖完整启停事务。
# 使用 PID+starttime；陈旧锁按既有 reaper 协议回收，身份不确定时拒绝操作。
acquire_session_lock() {
    _acl_tries=0
    while [ "$_acl_tries" -lt 20 ]; do
        if [ -d "$SESSION_LOCK.reap" ]; then
            recover_stale_reap_gate "$SESSION_LOCK.reap" || { sleep 0.2; _acl_tries=$((_acl_tries + 1)); continue; }
        fi
        if mkdir "$SESSION_LOCK" 2>/dev/null; then
            if [ -d "$SESSION_LOCK.reap" ]; then
                rmdir "$SESSION_LOCK" 2>/dev/null
                sleep 0.2
                _acl_tries=$((_acl_tries + 1))
                continue
            fi
            _pstart_v $$; _session_lock_start=$_PSTART
            [ -n "$_session_lock_start" ] || {
                rmdir "$SESSION_LOCK" 2>/dev/null
                log "无法读取生命周期锁属主启动时间，拒绝启停操作"
                return 1
            }
            _acl_tmp="$SESSION_LOCK/pid.tmp.$$"
            if ! _say "$$ $_session_lock_start" > "$_acl_tmp" 2>/dev/null || ! mv -f "$_acl_tmp" "$SESSION_LOCK/pid" 2>/dev/null; then
                rm -f "$_acl_tmp" 2>/dev/null
                rmdir "$SESSION_LOCK" 2>/dev/null
                log "生命周期锁记录失败，拒绝启停操作"
                return 1
            fi
            { _rn "$SESSION_LOCK/pid"; [ "$REPLY" = "$$ $_session_lock_start" ]; } || {
                rm -f "$SESSION_LOCK/pid" 2>/dev/null
                rmdir "$SESSION_LOCK" 2>/dev/null
                log "生命周期锁归属校验失败，拒绝启停操作"
                return 1
            }
            return 0
        fi
        [ -d "$SESSION_LOCK.reap" ] || reap_lock_dir "$SESSION_LOCK" || :
        sleep 0.2
        _acl_tries=$((_acl_tries + 1))
    done
    log "生命周期操作正在执行或锁状态不明确；本次操作拒绝执行"
    return 1
}
release_session_lock() {
    _rn "$SESSION_LOCK/pid"; _rcl_line=$REPLY
    _pstart_v $$ && _rcl_start=$_PSTART || _rcl_start=${_session_lock_start:-}
    if [ "$_rcl_line" = "$$ $_rcl_start" ]; then
        rm -f "$SESSION_LOCK/pid" 2>/dev/null
        rmdir "$SESSION_LOCK" 2>/dev/null
    fi
}

# ---------- 会话生命周期（手动启停 / 重新初始化） ----------
# 适配 KernelSU Next 临时注入 Root：模块可能在系统运行中才被手动拉起，
# 不依赖开机阶段的 post-fs-data/service 脚本执行过。手动与开机共用同一套
# 启停路径（sf_start / sf_stop / sf_reinit），保证两种入口行为一致。

# 每次启动先重新初始化会话状态，原始参数一律重新读取，绝不沿用上个会话
# 遗留的快照作为本会话基线：
# - 上个会话若留下未恢复的应用记录（异常退出），先按其快照把仍归本模块的
#   节点恢复到记录中的原始值——遗留数据只作这一次恢复的依据；
# - 随后清空 DEF/APPLIED，本会话的原始值由 capture_all 从当前节点重读。
# 恢复不完整时 fail-closed：拒绝启动，避免把已修改的值当作原始值采集。
reinit_session() {
    if [ -s "$APPLIED" ]; then
        log "检测到上个会话未恢复的应用记录，先按遗留快照恢复"
        restore_all || {
            log "遗留恢复未完成，保留状态文件供排查，拒绝启动"
            return 1
        }
    fi
    : > "$APPLIED" 2>/dev/null || { log "无法清空已恢复的应用记录"; return 1; }
    [ ! -s "$APPLIED" ] || { log "应用记录清空校验失败"; return 1; }
    : > "$DEF" 2>/dev/null || { log "无法清空旧基线快照"; return 1; }
    [ ! -s "$DEF" ] || { log "基线快照清空校验失败"; return 1; }
    return 0
}

# 内部实现仅由持有 SESSION_LOCK 的公共入口调用，避免 reinit 嵌套加锁。
_sf_start_locked() {
    _ss_ready=${1:-}
    if [ -z "$_ss_ready" ]; then
        _ss_ready=0
        _ss_n=0
        while [ "$_ss_n" -lt 15 ]; do
            device_ok && { _ss_ready=1; break; }
            sleep 1
            _ss_n=$((_ss_n + 1))
        done
    fi
    case "$_ss_ready" in 0|1) ;; *) log "启动就绪参数非法，拒绝启动"; return 1 ;; esac

    # 先停旧守护；然后仅在没有活动守护时恢复可证明已死亡属主的 reap gate。
    if [ -f "$PIDF" ] || [ -f "$SUPIDF" ] || daemon_alive || supervisor_alive; then
        stop_daemon || { log "旧守护进程未能确认停止，拒绝启动新实例"; return 1; }
    fi
    recover_stale_reap_gates || { log "遗留回收门禁未能安全恢复，拒绝启动"; return 1; }
    reinit_session || { log "会话重新初始化失败，拒绝启动"; return 1; }

    if [ "$_ss_ready" = 1 ]; then
        capture_all || { log "原始参数快照不完整，未写入调度节点，拒绝启动"; return 1; }
        screen_state_v
        if [ "$SCREEN_V" = 1 ]; then
            apply_on || {
                log "初始日常档应用失败，开始回滚本次已登记写入"
                restore_all || log "启动失败回滚未完成；保留 DEF/APPLIED 供 stop 重试"
                return 1
            }
            log "已应用日常档"
        else
            apply_off || {
                log "初始熄屏恢复失败，拒绝启动"
                return 1
            }
        fi
    else
        if ! device_identity_ok; then
            log "设备身份不匹配或 GPU 标识节点不可用；拒绝启动调度守护"
            return 1
        fi
        log "CPU 拓扑/WALT 节点未就绪；不写入参数，交给守护进程安全重试"
        write_state off "" || { log "初始状态文件写入失败，拒绝启动"; return 1; }
    fi

    [ -f "$PROFILEF" ] || set_profile auto || { log "默认档位写入失败，拒绝启动"; restore_all || :; return 1; }
    set_stopped 0 || {
        log "无法清除停止标记，拒绝启动"
        restore_all || :
        return 1
    }
    { _rn "$STOPF"; [ "$REPLY" = 0 ]; } || {
        log "停止标记读回校验失败，拒绝启动"
        restore_all || :
        return 1
    }

    _ss_launcher=
    _ss_launcher_start=
    if ! supervisor_alive; then
        if command -v setsid >/dev/null 2>&1; then
            setsid sh "$MODDIR/bin/supervisor.sh" >/dev/null 2>&1 &
        else
            sh "$MODDIR/bin/supervisor.sh" >/dev/null 2>&1 &
        fi
        _ss_launcher=$!
        _pstart_v "$_ss_launcher"; _ss_launcher_start=$_PSTART
    fi

    _ss_w=0
    while [ "$_ss_w" -lt 10 ]; do
        supervisor_alive && break
        sleep 0.2
        _ss_w=$((_ss_w + 1))
    done
    if supervisor_alive; then
        log "启动完成（supervisor 已确认运行）"
        return 0
    fi

    log "启动后 supervisor 未确认运行；停止可能已启动的子进程并回滚"
    set_stopped 1 || log "启动失败后停止标记写入失败"
    stop_daemon || {
        log "启动失败后仍无法确认守护进程停止；保留快照，不执行可能与守护竞争的恢复"
        return 1
    }
    # 若 launcher 仍是本模块 supervisor，按 PID+starttime+cmdline 再次核验后终止。
    if [ -n "$_ss_launcher" ] && [ -n "$_ss_launcher_start" ] \
       && pid_is_ours "$_ss_launcher" supervisor "$_ss_launcher_start"; then
        kill -TERM "$_ss_launcher" 2>/dev/null || :
        sleep 0.2
        pid_is_ours "$_ss_launcher" supervisor "$_ss_launcher_start" && kill -9 "$_ss_launcher" 2>/dev/null || :
    fi
    restore_all || { log "启动失败回滚未完成；保留快照供 stop 重试"; return 1; }
    return 1
}

_sf_stop_locked() {
    stop_daemon || { log "守护进程未确认停止，保留快照并拒绝恢复"; return 1; }
    restore_all || { log "停止时恢复未完成，保留状态文件供重试"; return 1; }
    : > "$APPLIED" 2>/dev/null || { log "无法清空 APPLIED，停止未完成"; return 1; }
    [ ! -s "$APPLIED" ] || { log "APPLIED 清空校验失败"; return 1; }
    : > "$DEF" 2>/dev/null || { log "无法清空 DEF，停止未完成"; return 1; }
    [ ! -s "$DEF" ] || { log "DEF 清空校验失败"; return 1; }
    set_stopped 1 || { log "停止标记写入失败"; return 1; }
    { _rn "$STOPF"; [ "$REPLY" = 1 ]; } || { log "停止标记读回校验失败"; return 1; }
    log "已停止并恢复原始调度参数"
    return 0
}

sf_start() {
    acquire_session_lock || return 1
    _sf_start_locked "${1:-}"
    _sf_rc=$?
    release_session_lock
    return "$_sf_rc"
}

sf_stop() {
    acquire_session_lock || return 1
    _sf_stop_locked
    _sf_rc=$?
    release_session_lock
    return "$_sf_rc"
}

sf_reinit() {
    acquire_session_lock || return 1
    log "重新初始化：先停止并恢复，再以全新基线启动"
    _sf_stop_locked
    _sf_rc=$?
    if [ "$_sf_rc" = 0 ]; then
        _sf_start_locked
        _sf_rc=$?
    fi
    release_session_lock
    return "$_sf_rc"
}

# ---------- 屏幕状态（零 dumpsys 快路径） ----------
# 返回 1 亮屏 / 0 熄屏 / 空字符串未知（未知由调用方限频复核）。
# screen_state_v 把结果放入 SCREEN_V，daemon 热路径直接调用，不经 $(...) 子 Shell。
screen_state_v() {
    SCREEN_V=
    _rn "$BL"; _ss_b=$REPLY
    case "$_ss_b" in
        ''|*[!0-9]*) ;;
        *) [ "$_ss_b" -gt 0 ] 2>/dev/null && { SCREEN_V=1; return 0; } ;;
    esac
    for _ss_d in "$SYS"/class/drm/card0-DSI-*/dpms; do
        [ -r "$_ss_d" ] || continue
        _rn "$_ss_d"
        case "$REPLY" in
            On|on|ON) SCREEN_V=1; return 0 ;;
            Off|off|OFF) SCREEN_V=0; return 0 ;;
        esac
    done
    return 0
}
screen_state() {
    screen_state_v
    _say "$SCREEN_V"
}

# 仅在快路径无法判定时调用，且调用方必须限频（PowerManager 是重量级 binder）。
screen_state_power() {
    _spw=$(dumpsys power 2>/dev/null)
    case "$_spw" in
        *mWakefulness=Awake*|*"Display Power: state=ON"*|*mInteractive=true*|*mScreenOn=true*) _say 1 ;;
        *mWakefulness=Asleep*|*mWakefulness=Dozing*|*mInteractive=false*|*mScreenOn=false*) _say 0 ;;
        *) _say "" ;;
    esac
}

# ---------- 游戏识别 ----------
STATEF=$DATADIR/state
FORCEF=$DATADIR/game.force
game_forced() { _rn "$FORCEF"; [ "$REPLY" = "1" ]; }
set_game_force() { _say "$1" > "$FORCEF" 2>/dev/null; }

# _match_game_q 只返回是否命中（命中值即入参本身），供循环内免子 Shell 调用。
# 遍历 GAME_PATTERNS 时临时关闭路径名展开（set -f）：否则每个含 * 的模式都会对
# 当前工作目录做一次 glob（每个候选进程 ×40 个模式次 readdir），且工作目录里恰好
# 同名的文件会顶替模式本身。模式仍按 case 通配语义匹配；调用前的 -f 状态会被恢复。
_match_game_q() {
    case "$1" in *.*) ;; *) return 1 ;; esac
    case $- in *f*) _mg_noglob=1 ;; *) _mg_noglob=0; set -f ;; esac
    _mg_rc=1
    for _mg_pat in $GAME_PATTERNS; do
        case "$1" in $_mg_pat) _mg_rc=0; break ;; esac
    done
    [ "$_mg_noglob" = 1 ] || set +f
    return "$_mg_rc"
}
match_game_package() {
    _match_game_q "$1" || return 1
    _say "$1"
}

# 连续漏检策略：已有游戏态时容忍一次 cgroup 短暂漏报，第二次要求兜底核验。
game_miss_hold() { # state consecutive_misses；0=hold 1=verify
    [ "$1" = game ] && [ "$2" -lt 2 ] 2>/dev/null
}
game_miss_policy() { # state consecutive_misses
    game_miss_hold "$1" "$2" && { _say hold; return 0; }
    _say verify
}

# 快路径：top-app cgroup 的进程 cmdline 直接给出前台包名。
# 纯 procfs 读取，实测约 1–2 ms，不触发 system_server binder dump。
front_cgroup_file_v() {
    FG_FILE=
    for _fg_f in "$CG/top-app/cgroup.procs" "$CG/foreground/cgroup.procs" "$SYS/fs/cgroup/top-app/cgroup.procs"; do
        [ -r "$_fg_f" ] && { FG_FILE=$_fg_f; return 0; }
    done
    return 1
}
front_cgroup_file() {
    front_cgroup_file_v || return 1
    _say "$FG_FILE"
}

# detect_game_cgroup_v 把命中的包名放入 GAME_V（未命中为空、返回 1）；
# 每个候选进程只做一次 Shell 内建匹配，不再为每个 PID 产生子 Shell。
detect_game_cgroup_v() {
    GAME_V=
    front_cgroup_file_v || return 1
    _dgc_file=$FG_FILE
    _dgc_seen=
    while IFS= read -r _dgc_pid; do
        case "$_dgc_pid" in ''|*[!0-9]*) continue ;; esac
        _dgc_cmd=
        { IFS= read -r _dgc_cmd < "$PROC/$_dgc_pid/cmdline"; } 2>/dev/null
        [ -n "$_dgc_cmd" ] || continue
        case "$_dgc_cmd" in
            */*) _dgc_cmd=${_dgc_cmd##*/} ;;
        esac
        case "$_dgc_cmd" in *' '*) _dgc_cmd=${_dgc_cmd%% *} ;; esac
        case "$_dgc_seen" in
            *" $_dgc_cmd "*) continue ;;
        esac
        _dgc_seen="$_dgc_seen $_dgc_cmd "
        _match_game_q "$_dgc_cmd" || continue
        GAME_V=$_dgc_cmd
        return 0
    done < "$_dgc_file"
    return 1
}
detect_game_cgroup() {
    detect_game_cgroup_v || return 1
    _say "$GAME_V"
}

# 兜底路径：cgroup 不可用或需要低频复核时才走 dumpsys（约 15 ms / 次）。
detect_game_dumpsys() {
    # dumpsys 输出直接管道给 awk：不把整份 activity dump 存进 Shell 变量再 printf 回去。
    _dgd_pkgs=$(dumpsys activity activities 2>/dev/null | awk '
        /topResumedActivity|mResumedActivity|ResumedActivity/ {
            for (i=1; i<=NF; i++) {
                if ($i ~ /^u[0-9]+$/ && i < NF) {
                    v=$(i+1); sub(/\/.*/, "", v); sub(/[},;].*$/, "", v)
                    if (v ~ /^[A-Za-z0-9_]+([.][A-Za-z0-9_]+)+$/) print v
                }
                if ($i ~ /^[A-Za-z0-9_]+([.][A-Za-z0-9_]+)+\//) {
                    v=$i; sub(/\/.*/, "", v); print v
                }
            }
        }')
    for _dgd_c in $_dgd_pkgs; do
        _match_game_q "$_dgd_c" && { _say "$_dgd_c"; return 0; }
    done

    # 原 grep -E | head -n 2 | awk 三段合并为一个 awk：只处理前两条 mCurrentFocus/mFocusedApp 行。
    _dgd_pkgs=$(dumpsys window windows 2>/dev/null | awk '
        /mCurrentFocus|mFocusedApp/ {
            if (++n > 2) exit
            for (i=1; i<=NF; i++) {
                if ($i ~ /^u[0-9]+$/ && i < NF) {
                    v=$(i+1); sub(/\/.*/, "", v); sub(/[},;].*$/, "", v)
                    if (v ~ /^[A-Za-z0-9_]+([.][A-Za-z0-9_]+)+$/) print v
                }
                if ($i ~ /^[A-Za-z0-9_]+([.][A-Za-z0-9_]+)+\//) {
                    v=$i; sub(/\/.*/, "", v); print v
                }
            }
        }')
    for _dgd_c in $_dgd_pkgs; do
        _match_game_q "$_dgd_c" && { _say "$_dgd_c"; return 0; }
    done
    return 1
}

# 默认入口：有 cgroup 就用快路径，否则退回 dumpsys。
detect_game_pkg() {
    if front_cgroup_file_v; then
        detect_game_cgroup
    else
        detect_game_dumpsys
    fi
}

# ---------- 模式与状态 ----------
PROFILEF=$DATADIR/profile.mode
get_profile_v() {
    _rn "$PROFILEF"
    case "$REPLY" in auto|daily|eco) PROFILE_V=$REPLY ;; *) PROFILE_V=auto ;; esac
}
get_profile() {
    get_profile_v
    _say "$PROFILE_V"
}

set_profile() {
    case "$1" in
        auto|daily|eco)
            _spf_tmp="$PROFILEF.tmp.$$"
            _say "$1" > "$_spf_tmp" 2>/dev/null || { rm -f "$_spf_tmp" 2>/dev/null; return 1; }
            mv -f "$_spf_tmp" "$PROFILEF" 2>/dev/null || { rm -f "$_spf_tmp" 2>/dev/null; return 1; }
            log "profile mode=$1"
            ;;
        *) return 1 ;;
    esac
}

write_state() {
    _ws_tmp="$STATEF.tmp.$$"
    {
        _say "mode=$1"
        _say "pkg=$2"
        _say "ts=$(date +%s)"
    } > "$_ws_tmp" 2>/dev/null || { rm -f "$_ws_tmp" 2>/dev/null; return 1; }
    mv -f "$_ws_tmp" "$STATEF" 2>/dev/null || { rm -f "$_ws_tmp" 2>/dev/null; return 1; }
    _state_get_v mode; [ "$_SGV" = "$1" ] || return 1
    _state_get_v pkg; [ "$_SGV" = "$2" ]
}

_state_get_v() {
    _SGV=
    [ -f "$STATEF" ] || return 1
    while IFS= read -r _sg_line; do
        case "$_sg_line" in
            "$1="*) _SGV=${_sg_line#*=}; return 0 ;;
        esac
    done < "$STATEF"
    return 1
}
state_get() {
    _state_get_v "$1" || return 1
    _say "$_SGV"
}

gpu_busy_value() {
    _rn "$GPU/gpu_busy_percentage" || return 1; _gb=$REPLY
    _gb=${_gb%\%}
    _trim_v "$_gb"; _gb=$_tw
    case "$_gb" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_gb" -le 100 ] 2>/dev/null || return 1
    _say "$_gb"
}

# ---------- 机型保护 ----------
# 目标设备必须匹配 SoC / GPU / 产品标识，且实际只暴露两组可区分的 CPU policy。
if [ "${SF_TEST_MODE:-0}" = 1 ]; then GETPROP=${SF_GETPROP:-getprop}; else GETPROP=getprop; fi
# ro.* 只读属性在一次开机内不可变（init 一次性设置）：本进程内首次全部匹配后
# 记住结果，后续档位应用不再重复 fork 6 次 getprop；未匹配时每次都重新读取（仍 fail-closed）。
# GPU 标识节点每次照常读取。
_DK_PROPS_OK=0
device_identity_ok() {
    if [ "$_DK_PROPS_OK" != 1 ]; then
        _dk_soc="$($GETPROP ro.soc.model 2>/dev/null) $($GETPROP ro.vendor.soc.model 2>/dev/null)"
        case "$_dk_soc" in *SM8850*) ;; *) return 1 ;; esac
        _dk_id="$($GETPROP ro.product.device 2>/dev/null) $($GETPROP ro.product.vendor.device 2>/dev/null) $($GETPROP ro.build.product 2>/dev/null) $($GETPROP ro.product.model 2>/dev/null)"
        case "$_dk_id" in *OPD2513*|*"OnePlus Pad 3 Pro"*) ;; *) return 1 ;; esac
        _DK_PROPS_OK=1
    fi
    _rn "$GPU/gpu_model"; _dk_gpu=$REPLY
    case "$_dk_gpu" in *Adreno*840*|*adreno*840*) return 0 ;; esac
    return 1
}

# Profile 写入前的统一硬件门禁。service.sh 的开机检测不是唯一防线：
# daemon 会在启动后独立运行，因此每次档位应用都必须重新确认目标设备和节点。
device_ok() {
    refresh_cpu_policies
    device_identity_ok || return 1
    [ "$CPU_TOPOLOGY_OK" = 1 ] || return 1
    [ "$WALT_OK" = 1 ] || return 1
    for _dk_f in "$CPU0/scaling_min_freq" "$CPU0/scaling_max_freq" \
                "$CPU6/scaling_min_freq" "$CPU6/scaling_max_freq"; do
        [ -r "$_dk_f" ] && [ -w "$_dk_f" ] || return 1
    done
    return 0
}
