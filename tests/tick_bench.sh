#!/bin/sh
# Per-tick overhead bench for SmoothFlow daemon loop body.
# usage: tick_bench.sh <tree> <scenario: idle|game|off|eco> [ticks]
# Counts forks via PID deltas (quiet PID namespace) and external execs via PATH wrappers.
TREE=$(cd "$1" && pwd); SCEN=$2; NT=${3:-30}
T=${TMPDIR:-/tmp}/sf-bench.$$
rm -rf "$T"; mkdir -p "$T/wrap"
trap 'rm -rf "$T"' EXIT
SYS=$T/sys; PROC=$T/proc; CG=$T/dev/cpuctl; DATA=$T/data
export SF_TEST_MODE=1 SF_SYS=$SYS SF_PROC=$PROC SF_CG=$CG SF_DATADIR=$DATA SF_TRASH=$T/trash
mkdir -p "$SYS" "$PROC" "$CG" "$DATA"
cat > "$T/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  ro.soc.model|ro.vendor.soc.model) echo SM8850P ;;
  ro.product.device|ro.product.vendor.device|ro.build.product) echo OPD2513 ;;
  ro.product.model) echo "OnePlus Pad 3 Pro" ;;
  *) echo "" ;;
esac
EOF
chmod 755 "$T/getprop"; export SF_GETPROP="$T/getprop"
for c in 0 1 2 3 4 5 6 7; do mkdir -p "$SYS/devices/system/cpu/cpu$c"; done
for c in 0 1 2 3 4 5; do printf '762\n' > "$SYS/devices/system/cpu/cpu$c/cpu_capacity"; done
for c in 6 7; do printf '1024\n' > "$SYS/devices/system/cpu/cpu$c/cpu_capacity"; done
mk_policy() {
    mkdir -p "$1/walt"
    printf '%s\n' "$2" > "$1/related_cpus"; printf '%s\n' "$3" > "$1/scaling_available_frequencies"
    printf 'walt\n' > "$1/scaling_governor"; printf '%s\n' "$4" > "$1/walt/hispeed_freq"
    printf '%s\n' "$5" > "$1/walt/hispeed_load"; printf '%s\n' "$6" > "$1/walt/rtg_boost_freq"
    printf '20000\n' > "$1/walt/down_rate_limit_us"; printf '0\n' > "$1/walt/up_rate_limit_us"
    printf '%s\n' "$7" > "$1/scaling_min_freq"; printf '%s\n' "$8" > "$1/scaling_max_freq"
}
mkdir -p "$SYS/devices/system/cpu/cpufreq"
mk_policy "$SYS/devices/system/cpu/cpufreq/policy0" "0-5" "384000 787200 1209600 1497600 1804800 1996800 2112000 2496000 2899200 3033600" 1286400 90 787200 787200 2899200
mk_policy "$SYS/devices/system/cpu/cpufreq/policy6" "6-7" "768000 883200 1497600 1747200 1804800 1996800 2496000 3360000 4396800 4512000" 2438400 88 1497600 883200 4512000
mkdir -p "$SYS/class/backlight/panel0-backlight" "$SYS/class/drm/card0-DSI-1" "$SYS/class/kgsl/kgsl-3d0"
printf 'Adreno840v254\n' > "$SYS/class/kgsl/kgsl-3d0/gpu_model"
mkdir -p "$CG/display" "$CG/top-app"
printf '10.00\n' > "$CG/display/cpu.uclamp.min"; printf '0.00\n' > "$CG/top-app/cpu.uclamp.min"
# 24 top-app pids, 12 distinct non-game processes (typical launcher/system mix)
: > "$CG/top-app/cgroup.procs"
i=200
for name in com.android.launcher3 com.android.systemui com.oplus.wallpapers com.google.android.gms \
            com.android.phone com.oplus.battery com.heytap.market com.coloros.gallery3d \
            com.tencent.mm com.android.chrome com.oplus.notificationmanager system_server; do
    for k in 1 2; do
        mkdir -p "$PROC/$i"; printf '%s\n' "$name" > "$PROC/$i/cmdline"
        printf '%s\n' "$i" >> "$CG/top-app/cgroup.procs"; i=$((i + 1))
    done
done
if [ "$SCEN" = game ]; then
    mkdir -p "$PROC/150"; printf 'com.miHoYo.Genshin\n' > "$PROC/150/cmdline"
    # game placed after the non-game pids (worst realistic case for the scan)
    printf '150\n' >> "$CG/top-app/cgroup.procs"
fi
case "$SCEN" in off) printf '0\n' ;; *) printf '100\n' ;; esac > "$SYS/class/backlight/panel0-backlight/brightness"
case "$SCEN" in off) printf 'Off\n' ;; *) printf 'On\n' ;; esac > "$SYS/class/drm/card0-DSI-1/dpms"
[ "$SCEN" = eco ] && printf 'eco\n' > "$DATA/profile.mode"

COUNTF=$T/execs
for cmd in date stat sleep cat grep awk sed head tail wc mv rm mkdir cp chmod ln touch ls tr cut sort find readlink rmdir dumpsys expr basename dirname id; do
    real=$(command -v "$cmd" 2>/dev/null) || real=/bin/false
    [ "$cmd" = dumpsys ] && real=/bin/true
    printf '#!/bin/sh\necho %s >> "%s"\nexec %s "$@"\n' "$cmd" "$COUNTF" "$real" > "$T/wrap/$cmd"
    chmod 755 "$T/wrap/$cmd"
done
export PATH="$T/wrap:$PATH"

if [ "$SCEN" = apply ]; then
    MODDIR=$TREE
    mkdir -p "$PROC/$$"; printf '%s (sh) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 424242\n' "$$" > "$PROC/$$/stat"
    p0=$(exec sh -c 'echo $$'); . "$TREE/bin/core.sh"; p1=$(exec sh -c 'echo $$')
    out="source_core=$((p1 - p0 - 1))"
    for step in device_ok apply_on apply_game apply_on apply_eco apply_off "drift_detect on" device_ok; do
        p0=$(exec sh -c 'echo $$'); $step >/dev/null 2>&1; p1=$(exec sh -c 'echo $$')
        out="$out ${step% *}=$((p1 - p0 - 1))"
    done
    printf '%s apply-path forks: %s\n' "${TREE##*/}" "$out"
    PATH=${PATH#"$T/wrap:"}
    printf '   execs: '; sort "$COUNTF" | uniq -c | awk '{printf "%s:%s ", $2, $1}'; printf '\n'
    exit 0
fi
BODY=$(awk 'f&&/^done$/{exit} f{print} /^while :; do$/{f=1}' "$TREE/bin/daemon.sh")
MODDIR=$TREE
mkdir -p "$PROC/$$"; printf '%s (sh) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 424242\n' "$$" > "$PROC/$$/stat"
. "$TREE/bin/core.sh"
sleep() { :; }
eval "tick_body() { for _sf_once in 1; do
$BODY
done; }"
# daemon prologue state (mirrors daemon.sh)
state=""; pkg=""; last_profile=""; tick=0; prev_screen=""; topo_warn_tick=0
has_cg=0; front_cgroup_file >/dev/null 2>&1 && has_cg=1
cfg_mtime=; ss_warned=0; drift_hits=0; drift_hold=0; game_misses=0
if [ "$SCEN" = script ]; then
    OUTF=$3
    cat > "$T/fakedumpsys" <<'EOF2'
#!/bin/sh
f="$SF_DATADIR/mock_dumpsys_$1"
[ -f "$f" ] && cat "$f"
exit 0
EOF2
    chmod 755 "$T/fakedumpsys"
    printf '#!/bin/sh\necho dumpsys >> "%s"\nexec %s "$@"\n' "$COUNTF" "$T/fakedumpsys" > "$T/wrap/dumpsys"
    printf '  mResumedActivity: ActivityRecord{abc u0 com.android.launcher3/.Launcher t12}\n  topResumedActivity=ActivityRecord{def u0 com.netease.onmyoji/.Main t13}\n' > "$DATA/mock_dumpsys_activity"
    printf 'junk\n  mCurrentFocus=Window{1 u0 com.supercell.clash/com.x.Main}\n  mFocusedApp=ActivityRecord{2 u0 com.supercell.clash/.Main t1}\n  mCurrentFocus=Window{3 u0 com.king.candy/.A}\n' > "$DATA/mock_dumpsys_window"
    BLF=$SYS/class/backlight/panel0-backlight/brightness
    PROCS=$CG/top-app/cgroup.procs
    mkdir -p "$PROC/150"; printf 'com.miHoYo.Genshin\n' > "$PROC/150/cmdline"
    dump() {
        printf '=== %s state=%s pkg=%s misses=%s drift_hits=%s hold=%s\n' "$1" "$state" "$pkg" "$game_misses" "$drift_hits" "$drift_hold" >> "$OUTF"
        (cd "$T" && find sys dev data -type f ! -name smoothflow.log ! -name 'mock_*' | LC_ALL=C sort | while read -r f; do
            case "$f" in data/state) grep -v '^ts=' "$f" | sed "s|^|$f: |" ;; *) sed "s|$T|<T>|g; s|^|$f: |" "$f" ;; esac
        done) >> "$OUTF"
    }
    run_ticks() { _k=0; while [ "$_k" -lt "$1" ]; do tick_body; _k=$((_k + 1)); done; }
    : > "$OUTF"
    run_ticks 7; dump idle
    printf '150\n' >> "$PROCS"; run_ticks 4; dump game_on
    grep -v '^150$' "$PROCS" > "$T/p"; cp "$T/p" "$PROCS"; run_ticks 1; dump miss1
    run_ticks 1; dump miss2_verify_dumpsys
    run_ticks 6; dump after_game
    printf '0\n' > "$BLF"; printf 'Off\n' > "$SYS/class/drm/card0-DSI-1/dpms"; run_ticks 3; dump screen_off
    printf '100\n' > "$BLF"; printf 'On\n' > "$SYS/class/drm/card0-DSI-1/dpms"; run_ticks 3; dump screen_on
    printf '0\n' > "$BLF"; printf 'Weird\n' > "$SYS/class/drm/card0-DSI-1/dpms"; run_ticks 7; dump screen_unknown
    printf '100\n' > "$BLF"; printf 'On\n' > "$SYS/class/drm/card0-DSI-1/dpms"
    printf 'eco\n' > "$DATA/profile.mode"; run_ticks 3; dump eco
    printf 'daily\n' > "$DATA/profile.mode"; run_ticks 3; dump daily
    printf 'auto\n' > "$DATA/profile.mode"; printf '1\n' > "$DATA/game.force"; run_ticks 3; dump forced
    rm -f "$DATA/game.force"; run_ticks 3; dump unforced
    printf '99\n' > "$SYS/devices/system/cpu/cpufreq/policy0/walt/hispeed_load"; run_ticks 3; dump drift1
    for i in 1 2 3 4 5; do printf '99\n' > "$SYS/devices/system/cpu/cpufreq/policy0/walt/hispeed_load"; run_ticks 3; done; dump drift_persist
    printf 'ON_HS0=2112000\nON_LOAD0=80\nGAME_PATTERNS="com.foo.*"\n' > "$DATA/config.sh"; run_ticks 10; dump config
    printf '150\n' >> "$PROCS"; run_ticks 3; dump genshin_not_in_patterns
    printf '1\n' > "$DATA/stopped"; ( tick_body ) ; printf 'exit_rc=%s\n' "$?" >> "$OUTF"
    # normalized log (timestamps stripped)
    sed 's/^\[[^]]*\] //' "$DATA/smoothflow.log" | sed "s|$T|<T>|g" > "$OUTF.log"
    PATH=${PATH#"$T/wrap:"}
    sort "$COUNTF" | uniq -c | awk '{printf "%s:%s ", $2, $1}' > "$OUTF.execs"
    exit 0
fi
if [ "$SCEN" = prof ]; then
    tick_body; tick_body; tick_body
    for fn in is_stopped screen_state_v get_profile_v game_forced detect_game_cgroup_v "drift_detect_v game" tick_body; do
        a=$(/bin/date +%s%N); i=0; while [ $i -lt 10 ]; do $fn >/dev/null; i=$((i+1)); done; b=$(/bin/date +%s%N)
        echo "$fn: $(( (b - a) / 10000 ))us"
    done
    exit 0
fi
# warm-up: let the first ticks apply the profile (state change is not steady state)
tick_body; tick_body; tick_body
: > "$COUNTF"
t0=$(/bin/date +%s%N)
p0=$(exec sh -c 'echo $$')
n=0
while [ "$n" -lt "$NT" ]; do tick_body; n=$((n + 1)); done
p1=$(exec sh -c 'echo $$')
t1=$(/bin/date +%s%N)
forks=$((p1 - p0 - 1))
execs=0; while IFS= read -r _l; do execs=$((execs + 1)); done < "$COUNTF"
cp "$COUNTF" "$T/execs.snap"; COUNTF=$T/execs.snap
PATH=${PATH#"$T/wrap:"}
printf '%s scenario=%s ticks=%s state=%s forks=%s (%s/tick) execs=%s (%s/tick) [' "${TREE##*/}" "$SCEN" "$NT" "$state" "$forks" \
    "$(awk -v a="$forks" -v b="$NT" 'BEGIN{printf "%.2f", a/b}')" "$execs" "$(awk -v a="$execs" -v b="$NT" 'BEGIN{printf "%.2f", a/b}')"
sort "$COUNTF" | uniq -c | awk '{printf "%s:%s ", $2, $1}'
printf '] loop_ms=%s (%s us/tick)\n' $(( (t1 - t0) / 1000000 )) $(( (t1 - t0) / 1000 / NT ))
