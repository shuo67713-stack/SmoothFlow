# SmoothFlow v5.0.6-rc9（stop_daemon 退出窗口竞态修复候选版）

> **状态：仅在隔离沙箱中测试，未在 OPD2513 真机安装/回归。** 不宣称 FPS、帧时间、温度、功耗或续航改善。

基线：v5.0.6-rc8-opt（versionCode 513）。本版 versionCode 514。调度参数值（WALT、scaling_min/max、uclamp）、档位、白名单/安全门禁、锁与回收/恢复语义均未改变；没有新增任何写入目标。改动只在 `bin/core.sh` 的进程停止路径（`stop_daemon` 及新增的两个辅助函数）。

## 改动

### 1. 修复 SIGTERM/SIGKILL 后的“退出窗口”竞态
- 现象：进程收到 SIGTERM/SIGKILL 后，内核先释放其地址空间，此时 `/proc/<pid>/cmdline` 已读为空，但进程尚未变成僵尸（Z）或被回收。`pid_is_ours` 因 cmdline 为空返回“不是本模块”，等待循环立即结束；随后末尾的存活复核看到“PID 仍在、starttime 一致、状态非 Z/X”，判定“无法确认已停止”，启停流程据此失败关闭。rc8-opt 提速后更容易撞上这个窗口。
- 修复：新增 `pid_exit_pending <pid> <starttime>`，只在以下条件**全部**成立时返回真：PID 目录仍在；记录的 starttime 为纯数字，且与 `/proc/<pid>/stat` 第 22 字段逐字一致（同一进程，排除 PID 复用）；状态不是 Z/X；cmdline 为空。
- `stop_daemon` 的两个等待循环改用 `_sd_still`：`pid_is_ours` 成立，或处于退出窗口，都继续等待（每轮 0.2 s，仍为原有的 25 轮上限）。进程变成僵尸、消失或 starttime 改变后立即结束等待。
- 安全语义不变：
  - 发送 SIGTERM/SIGKILL 仍然只以 `pid_is_ours`（PID + starttime + cmdline）为准，`pid_exit_pending` 绝不用于发信号，因此不会误杀非本模块进程。
  - PID 被复用（starttime 改变）时不按退出窗口处理，也不发信号。
  - 记录的 starttime 缺失或非数字（rc7 的“未验证 PID”）时不按退出窗口放行，仍然保留记录并失败关闭。
  - 退出窗口长期不结束（例如卡在 D 状态）时，有界等待后由末尾复核失败关闭，并保留 PID 记录。

### 2. 修复 mksh 下末尾存活复核被整体跳过（rc7 起即存在）
- 测试中发现：`stop_daemon` 末尾复核用 `${_sd_pair%%|*}` 拆分 `pid|starttime|kind`。mksh（Android 的 `/system/bin/sh`）把模式中未转义的 `|` 当作“或”，结果为空串，于是四个条目全部被 `continue` 跳过。在 mksh 下，即使进程仍然存活，这段复核也会报告“停止成功”并删除 PID 文件（fail-open）。dash/bash 不受影响。
- 修复：四处展开改为 `\|` 转义；dash、bash、mksh 结果一致。
- rc7/rc8-opt 在 Debian mksh 下一直失败的 2 项（§29「stop_daemon 活进程失败语义」「stop_daemon 误杀保护」）此前被归因为“kill 覆盖不生效”。实际原因就是这个缺陷：本版这 2 项在 mksh 下已通过。
- 影响：rc9 在真机上会第一次真正执行这段复核。这正是第 1 项修复必须同时落地的原因：否则 mksh 下会开始出现退出窗口导致的失败关闭。

### 3. 测试
- 新增 §57（8 项）：退出窗口→僵尸；SIGKILL 后退出窗口→消失；退出窗口长期不结束（有界等待后失败关闭）；退出窗口中 PID 被复用；停止前 PID 已复用且 cmdline 为空；已是僵尸；未验证 PID + cmdline 为空；以及 `pid_exit_pending` 判定矩阵。假 PID 取 4194311 起，大于内核 PID_MAX_LIMIT，不可能命中真实进程。
- 新增 §58（1 项）静态守卫：运行时脚本中参数展开模式不得含未转义的 `|`。
- 判别验证：用 rc9 测试跑 rc8-opt 源码，§57 的 4 项（退出窗口→僵尸、SIGKILL→消失、卡住有界等待、判定矩阵）和 §58 失败；其余安全语义项（PID 复用、僵尸、未验证 PID）两版都通过。
- 原有断言未删除、未放宽。

## 测试结果（沙箱，非真机）

| 项目 | rc8-opt | rc9 |
|---|---|---|
| `sh -n` / `mksh -n` / `bash -n` | 通过 | 通过 |
| selftest dash 普通用户 | 116/0 | 125/0（另一轮 123/1，为 §51 偶发） |
| selftest dash root | 115/0 | 125/0 |
| selftest dash nobody | 114/1（§51）、116/0 | 125/0 |
| selftest mksh 普通用户 | 114/2（§29 两项） | 125/0 |
| selftest mksh root | 113/2（§29 两项） | 125/0 |
| selftest mksh nobody | 114/2（§29 两项） | 124/0；123/1 ×3（均为 §51） |
| lock_stress（dash / mksh / root / nobody） | 通过 | 通过 |

- 总数 125 = 116 + §57 的 8 项 + §58 的 1 项；少 1 项通常是 §51 条件证据断言未触发，属既有现象。
- §51 偶发 `badrc:001`：rc8-opt 同样存在。单独循环跑 §51（mksh、nobody）：rc8-opt 4 次失败 3 次，rc9 4 次失败 2 次。两版失败日志模式相同：stop 排在两次 start 后面，其中一次 start 的 stop_daemon 在 SIGTERM 后等满 5 s（守护进程正在前台 `sleep`），stop 等 session 锁超时。属测试时序问题，不是本版引入。

## 风险与需真机确认

- 真机 mksh 上末尾复核从本版起才真正生效。请在 OPD2513 上反复执行停止、启动、重启（面板操作和开机自启），确认不会出现“无法确认 supervisor/daemon 已停止”的误报。
- 用 `sh -c 'x="a|b"; echo "[${x%%|*}]"'` 确认设备 mksh 也把未转义的 `|` 当作“或”（预期输出 `[]`）。
- 退出窗口的实际时长取决于内核与进程内存大小。若真机日志出现“等待 5s + 5s”后失败，说明进程长时间卡在退出中，需要另行排查（本版对此仍然失败关闭）。
- Shell 无 pidfd，“核验身份→发信号”之间仍有极窄的 PID 复用残余窗口（与 rc7 相同，未改变）。
