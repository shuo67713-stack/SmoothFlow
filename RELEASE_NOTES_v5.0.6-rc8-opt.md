# SmoothFlow v5.0.6-rc8-opt（底层开销优化候选版）

> **状态：仅在隔离沙箱中测试，未在 OPD2513 真机安装/回归。** 不宣称 FPS、帧时间、温度、功耗或续航改善；本版只减少模块自身的 fork/exec 开销。

基线：v5.0.6-rc7 源码。写入的调度参数值（WALT、scaling_min/max、uclamp）、档位、白名单/安全门禁、锁与 PID+starttime/回收/fail-closed 生命周期语义均未改变；没有新增任何写入目标（GPU、温控、系统分区均不涉及）。`tests/selftest.sh`、`tests/lock_stress.sh` 未作任何修改。

## 改动

### 1. 去掉库内部的 `$(...)` 子 Shell
- 新增 `_rn`（读节点到 `REPLY`），以及 `_kv_lookup`、`_snap_v`、`_npct_v`、`_trim_v`、`_expand_v`、`_pmem_v`、`_pcap_v`、`_find_node_v`、`_pstate_v`、`_pstart_v`、`_state_get_v` 等“结果写入变量”的版本。
- 原有 `read_node`、`def_of`、`applied_of`、`snap_freq`、`proc_start_time` 等函数全部保留为打印包装，`action.sh`、自测和外部脚本的 `$(...)` 用法不受影响。
- 热路径专用：`screen_state_v`、`get_profile_v`、`detect_game_cgroup_v`、`front_cgroup_file_v`、`drift_detect_v`、`game_miss_hold`；daemon 常规节拍不再产生子 Shell。
- `stop_daemon` 与 `pid_is_ours` 保持 rc7 原文不动（见“风险”）。

### 2. mksh 下的 printf
- Android `/system/bin/sh` 是 mksh，没有 printf 内建，每次 printf 都是一次 fork+exec。新增 `_say`：确认是 mksh 且 `print` 为内建时用 `print -r --`，否则用 printf。两种实现输出字节完全一致（原样文本加换行、不解释转义），写失败同样返回非 0。

### 3. 游戏包名匹配不再对工作目录做 glob
- `GAME_PATTERNS` 遍历时临时 `set -f`。rc7 中每个候选进程 × 40 个模式都会对当前工作目录做一次 glob；若工作目录里恰有与模式同名的文件，还会把模式顶替掉（rc7 潜在误判，本版修正）。正常情况下匹配结果与 rc7 相同。

### 4. 其它
- 设备身份门禁：`ro.*` 属性在本进程内首次全部匹配后缓存（开机后不可变），每次档位应用不再 fork 6 次 getprop；不匹配时每次都重读，仍 fail-closed；GPU 标识节点每次照读。
- dumpsys 兜底：输出直接管道给 awk；`grep | head -n 2 | awk` 合并为一个 awk（只处理前两条匹配行，语义相同）。
- 删除 daemon 中写了从不读取的 `last_profile` 变量。
- 新增 `tests/tick_bench.sh`：隔离环境下统计每个节拍的 fork/exec 次数，并提供 rc7 对照用的行为等价脚本场景。

## 开销对比（隔离夹具，30 个节拍；不含两版都有的 `sleep 10` 1 次 exec/节拍）

| 场景 | rc7 fork/节拍（dash / mksh） | rc8-opt fork/节拍（dash / mksh） |
|---|---|---|
| 亮屏日常、无游戏（含每 60 s 一次 dumpsys 兜底） | 28.7 / 39.0 | 1.2 / 0.9（全部来自 dumpsys 兜底） |
| 游戏中 | 27.7 / 40.5 | 0 / 0 |
| 熄屏 | 4.0 / 7.2 | 0 / 0 |
| 省电档 | 6.0 / 10.2 | 0 / 0 |

档位切换（dash / mksh 下的 fork 数）：首次 apply_on 169/443 → 25/25；apply_game 154/365 → 14/14；apply_eco 162/394 → 12/12；apply_off 78/204 → 19/19；drift_detect 19/39 → 0/1；加载 core.sh 37/89 → 2/3。剩余次数是原子文件更新必需的 mv/mkdir/rm/rmdir/date 外部命令，两版相同。

## 测试结果（沙箱，非真机）

- `sh -n` / `mksh -n` / `bash -n`：全部脚本通过。
- 自测（dash；沙箱用户、root、nobody）：116/0 或 115/0（115 即 §51 条件证据断言未触发，rc7 已记录的现象）。
- §51「并发启停」偶发 `badrc:001`：rc7 基线同样会出现（同一沙箱 nobody 下 rc7 5 次失败 4 次；单独复现 rc7 16 次失败 5 次、本版 16 次失败 3 次）。原因：stop 排在两次 start（重启约 5.5 s）后面，等 session 锁超过 4 s 超时。属测试时序问题，不是本版引入。
- mksh 作为 sh 运行自测：rc7 与本版都是同样 2 项失败（§stop_daemon 两项测试用 Shell 函数覆盖 `kill`，在 Debian mksh 下不生效），其余通过。
- 锁压力测试：dash / mksh / root 均通过。
- 行为等价：同一脚本场景（空闲 → 游戏 → cgroup 漏检/dumpsys 复核 → 熄屏/亮屏/状态未知 → 省电/日常/强制游戏 → 外部漂移与暂停自愈 → 配置热加载 → 停止标记）在 dash 与 mksh 下分别跑 rc7 与本版，全部 sysfs 节点、DEF/APPLIED/状态文件及日志（去时间戳）逐字节一致。

## 风险与未改动部分

- 原来在子 Shell 里运行的函数，现在在当前 Shell 里运行，可能互相改写全局变量。新函数都用独占前缀；已用 grep 核对没有冲突，行为等价场景也全部一致。
- `stop_daemon` / `pid_is_ours` 未优化：测试发现，这里的代码一变快，就更容易撞上 rc7 已有的一个竞态。进程收到 SIGKILL 后正在退出时，cmdline 已空但状态尚未变成 Z，会被判为“无法确认已停止”。rc7 中 fork 的延迟恰好掩盖了这个窗口，因此本版保留原文，留待单独修复。
- 锁、回收门禁中依赖 `stat`/`date` 的陈旧锁路径未改（只在异常恢复时运行）。
- 未在真机验证：需在 OPD2513 上确认 `type printf` 是否为外部命令、`print` 是否为内建（AOSP mksh 预期如此），并完成安装、重启、档位切换、恢复与卸载回归。
