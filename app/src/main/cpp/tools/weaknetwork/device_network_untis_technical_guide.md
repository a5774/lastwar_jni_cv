# Android 弱网与应用出站控制脚本技术说明

本文档对应同目录的 [`device_network_untis.sh`](./device_network_untis.sh)，说明菜单功能、函数调用关系、进程模型、终端交互、缓存、网络规则和运行文件。

## 1. 概览

这是一个运行在 Android root shell 环境中的单文件 `/system/bin/sh` 脚本。它围绕用户选定的网络接口，为应用出站流量配置弱网、总速率限制或防火墙拦截，并提供使用统计和进程调度信息显示。

脚本需要 root 权限。主要依赖 Android/Linux 自带工具及内核功能：

| 技术/工具 | 用途 |
|---|---|
| Android `sh` | 主菜单、参数校验、后台 worker 和清理逻辑 |
| `pm`、`cmd overlay` | 枚举应用及 UID、查询应用显示名 |
| `tc`（traffic control） | 配置网卡队列、HTB 分类、netem 模拟和 fw 标记过滤 |
| `iptables`、`ip6tables` | 按 UID 标记应用流量，或在 OUTPUT 链拦截应用出站流量 |
| `ip`、`/sys/class/net` | 查询默认路由和可用网卡 |
| `/proc`、cgroup v2 | 显示进程 OOM、cpuset、cgroup 和调度信息 |
| `dumpsys usagestats` | 读取最近 24 小时应用活动记录 |
| `setsid` | 将网络配置 worker 与交互终端分离 |
| `awk`、`sed`、`grep`、`sort`、`uniq` | 列表解析、UID 去重、统计整理和规则清理 |

应用级弱网和限速依赖 Linux UID 匹配；它们作用于应用 UID 对应的进程流量，不是单独针对 UI 线程。所有限速和弱网队列配置作用于选定网卡的出站流量。应用出站拦截使用 OUTPUT 链且不限制网卡，因此作用于该 UID 的 IPv4/IPv6 出站流量。

## 2. 启动与主流程

正常启动流程如下：

1. 检查有效 UID 是否为 root；非 root 时退出。
2. 如果是交互终端，注册退出/信号处理并显式启用输入回显；默认保留主屏幕缓冲区，供终端滚轮查看输出。
3. 清空本次运行的 `device_network_untis.log`，启动应用缓存刷新子进程；主 shell 不等待刷新，子进程错误追加到主日志。
4. `show_scheduling_info` 显示前台菜单进程的 `/proc` 和 cgroup 信息。
5. `select_network_interface` 枚举网卡、推断默认接口并读取用户选择。
6. 调用 `show_network_data_mode` 识别默认网络的 Wi-Fi/移动数据类型并显示 SSID/运营商代号，再由 `show_active_configurations` 汇总已启用配置，然后进入菜单循环；仅在备用屏幕启用时清屏。
7. 按菜单选项调用相应函数；输入使用 `IFS= read -r`，不通过 `eval` 执行用户输入。

脚本以内部参数 `__worker` 再次启动时，会在主菜单初始化之前进入 worker 分支，执行 `run_worker` 后退出。因此 worker 不会重新显示菜单，也不会重复启动应用缓存刷新。

### 终端显示与输入

- 默认使用主屏幕缓冲区，终端输出保留在滚动历史中，可由鼠标滚轮查看。
- 备用屏幕实现仍保留：启用时使用 `printf '\033[?1049h\033[H'`，退出时发送 `\033[?1049l`；当前 `ALT_SCREEN_ENABLED=0`，因此默认不会切换。
- 清屏并定位光标：`printf '\033[2J\033[H'`。
- 交互 TTY 启动和退出时均执行 `stty echo`，确保用户输入正常回显；命令行模式和非 TTY 调用不修改 echo 设置。
- 菜单、网卡序号、包名序号、弱网参数、限速值和确认输入均通过 `read -r` 获取。
- 使用统计页面单独用 `ESC[2J ESC[H` 刷新显示；输入 `q` 返回菜单。

## 3. 菜单功能与调用流程

| 菜单 | 功能 | 主要调用流程 |
|---|---|---|
| 1. 开启弱网（定时/持续） | 选择应用，输入丢包、延迟、抖动和时长；时长为 0 时持续运行，选择 2 关闭 | `prompt_common` → `select_app_package` → `prompt_network_params` → `normalize_duration` → `validate_params` → `start_worker` → `run_worker` |
| 2. 关闭弱网/限速 | 有状态文件时关闭当前 worker 配置；没有状态文件时执行残留清理 | `cleanup_profile` 或 `deep_cleanup` → `clear_mark_rules` → `reset_interface_qdisc` |
| 3. 交互模式 | 选择应用并配置弱网参数，持续运行直到选择 2 | `prompt_common` → `validate_params` → `start_worker` → `run_worker` |
| 4. 全局弱网 | 对选定网卡上的全部出站流量应用 netem | `prompt_network_params` → `validate_params` → `start_worker` → `run_worker` |
| 5. 非系统应用总限速 | 收集用户 0 的所有非系统应用 UID，去重后共享一个总出站速率 | `validate_rate` → `start_worker` → `run_worker` |
| 6. 清除残留 | 确认后清理弱网、应用拦截、缓存、状态和统计临时文件，然后后台重建应用缓存 | `confirm` → `deep_cleanup` → `clear_all_state` → `start_app_cache_refresh` |
| 7. 使用统计 | 显示最近 24 小时应用活动记录；回车刷新、`q` 返回 | `show_usage_stats` → `show_usage_stats_once` |
| 8. 拦截出站 | 选择应用并拦截其 IPv4/IPv6 出站流量 | `select_app_package` → UID 查询和共享 UID 检查 → 创建专用防火墙链并写入拦截状态 |
| 9. 清除规则 | 仅清除菜单 8 创建的出站拦截规则 | `disable_app_egress_block` → 清理 IPv4/IPv6 专用链及状态文件 |
| 10. 帮助 | 打印参数范围和菜单说明 | `show_help` |

菜单 2 和启动新的弱网/限速 worker 只清理弱网 MARK、队列及 worker 状态，不会删除应用缓存、主日志或应用出站拦截。菜单 9 单独清除应用拦截；菜单 6 是完整清理，会清除该拦截和缓存，随后异步重建应用缓存。

### 选项 1 命令行模式

可跳过主菜单、网卡选择和应用选择，直接通过 `-weak` 参数运行选项 1：

```sh
sh /data/local/tmp/device_network_untis.sh -weak <interface> <package> <loss_percent> <delay_ms> <jitter_ms> <duration_s>
```

参数依次为网卡名、Android 包名、丢包率、延迟、抖动和持续秒数。网卡必须存在，包名必须是具体应用包名；持续秒数 `0` 表示不自动结束。该模式会直接使用给定值并以后台 worker 启动；要停止无限运行的 worker，需重新运行脚本并选择菜单 2。命令行模式不刷新应用列表缓存。

## 4. 后台 worker 生命周期

应用弱网、全局弱网和全部非系统应用限速共用 worker 入口：

1. `start_worker` 调用 `deep_cleanup`，移除旧弱网规则并恢复旧队列。
2. 清除旧 worker 状态文件；主日志在每次脚本启动时清空，worker 的输出随后追加到该日志。
3. 用 `setsid sh "$SCRIPT_PATH" __worker ...` 启动新进程；stdin 指向 `/dev/null`，stdout/stderr 写入日志。
4. 前台最多轮询 40 次状态文件，等待 worker 报告 `active`，期间展示 worker PID 的调度信息。
5. `run_worker` 验证参数、root 权限、接口、应用 UID 和原根 qdisc。
6. 保存恢复信息，状态先写为 `starting`，安装网络配置后写为 `active`。
7. 有限时长倒计时；时长为 `infinite`（包括输入 `0`）时持续等待状态文件被移除。
8. 到时或收到清理信号时调用 `worker_cleanup` / `cleanup_profile`，恢复 qdisc、移除 MARK 和状态文件。

worker 注册 EXIT、HUP、INT、TERM 处理。保存的 worker PID 与当前进程 token 用于避免旧 worker 意外清理较新的状态。

## 5. 网络配置原理

### 5.1 per-app 弱网

1. `pm list packages --user 0 -U` 查询目标包 UID。
2. 共享 UID 的包会被拒绝处理，避免对同 UID 的其他包产生意外影响。
3. IPv4 与 IPv6 的 `mangle/OUTPUT` 分别添加 `-m owner --uid-owner UID` 规则，将包标记为 `0x40000000`。
4. 在选定网卡创建 HTB root qdisc、应用类和默认类。
5. `tc filter ... fw` 按上述 skb mark 将应用流量送入应用类。
6. 应用类挂载 netem，应用输入的随机丢包、延迟和抖动。

### 5.2 全局弱网

全局模式不查找应用 UID，也不添加 MARK。直接在所选网卡根队列挂载 netem，对该接口上的全部出站流量模拟丢包、延迟和抖动。

### 5.3 所有非系统应用聚合限速

- 使用 `pm list packages --user 0 -3 -U` 获取用户 0 的非系统应用 UID，并通过 `sort -n | uniq` 去重。
- 对每个 UID 添加 IPv4/IPv6 `mangle/OUTPUT` MARK 规则。
- 每个 UID 的流量都映射到同一个 HTB 应用类，输入速率是这些应用共享的聚合上限，不是每个应用各自的上限。
- 共享 UID 只会计入一次，但按 UID 匹配会影响该 UID 下的所有进程；如果其他包共享此 UID，也会一起进入限速类别。
- 未标记流量进入默认类；该模式将默认类 rate 设为 `1kbit`。

### 5.4 应用出站拦截

- 读取选中包的 UID；共享 UID 被拒绝。
- IPv4 和 IPv6 的 `filter` 表分别创建 `DNU_APP_BLOCK` 用户链。
- 链中通过 `owner --uid-owner UID -j REJECT` 拒绝目标 UID 的流量，并在 OUTPUT 链第一个位置插入跳转。
- 成功后将 `UID package` 写入独立拦截状态文件。
- 菜单 9 删除 OUTPUT 跳转、清空并删除专用链，再移除状态文件。
- 该功能没有 `-o` 网卡限制，所以拦截范围不是仅限于菜单启动时选择的接口。

### 5.5 队列常量与恢复

| 常量 | 当前值 | 含义 |
|---|---:|---|
| `MARK` | `0x40000000` | 应用流量标记值 |
| `TC_ROOT_HANDLE` | `1:` | HTB/netem 根句柄 |
| `TC_PARENT_CLASS` | `1:1` | HTB 父类 |
| `TC_APP_CLASS` | `1:10` | 应用流量类 |
| `TC_DEFAULT_CLASS` | `1:30` | 默认流量类 |
| `TC_DEFAULT_FLOW` | `30` | HTB 默认 flow/class |
| `TC_NETEM_HANDLE` | `10:` | 应用类 netem 句柄 |
| `TC_PARENT_RATE` | `4000mbit` | 父类上限 |

worker 只接受能够识别并恢复的根 qdisc：`mq`、`pfifo_fast`、`fq_codel`、`fq`、`noqueue`。不支持的根 qdisc 会在修改前报错。`reset_interface_qdisc` 按保存值恢复；缺失保存值时仅在识别到脚本使用的 HTB/netem root 时尝试恢复默认队列。

弱网参数范围：丢包 `0–100%`，延迟/抖动 `0–600000 ms`；定时长度 `1–86400 s`。限速范围为 `1–1000000 kbit/s`。

## 6. 应用缓存与并发行为

应用列表缓存用于快速选择包名，主 shell 不执行耗时的应用显示名查询：

1. 启动菜单时在后台调用 `refresh_app_cache`；stdout 丢弃，错误追加到 `device_network_untis.log`。
2. 子进程读取 `pm list packages --user 0 -3`，逐个调用 `get_app_display_name`。
3. 子进程先将应用显示行写到临时文件；全部完成后才生成缓存文件，首行为刷新完成时间。
4. 通过同目录临时文件 `mv` 原子替换正式缓存。刷新过程中旧缓存保持可读。
5. `select_app_package` 将当前缓存读入 shell 变量快照，展示和之后的序号解析都使用同一份快照，避免缓存刚好在用户输入期间替换导致序号映射错位。
6. 若存在旧缓存，在刷新完成前立即使用旧缓存，不等待子进程；若首次运行还没有旧缓存，则立即提示稍后重试。
7. 刷新失败时保留旧缓存；错误追加到主日志。选择功能不等待刷新，旧缓存存在时直接使用。

缓存显示格式为：

```text
# 缓存刷新完成时间：YYYY-MM-DD HH:MM:SS
1. package.name/应用显示名
2. another.package/应用显示名
```

应用名优先使用脚本内的少量包名映射；其他包通过 `cmd overlay lookup` 查询。查不到时显示“未查询到应用名”。

## 7. 函数职责索引

| 函数 | 职责 |
|---|---|
| `die` | 输出错误并退出 |
| `valid_uint`、`normalize_duration`、`validate_params`、`validate_rate` | 校验整数、将持续时间 0 转为无限时长、校验弱网参数和限速范围 |
| `select_network_interface` | 枚举网卡，推断默认接口并读取用户选择 |
| `show_network_data_mode` | 按活动默认网络 transport 显示 Wi-Fi SSID 或移动数据运营商代号 |
| `show_active_configurations` | 网卡确定后，按弱网/限速类别显示目标应用和状态；出站拦截单独显示 |
| `select_app_package` | 从缓存快照显示应用列表并返回所选包名 |
| `refresh_app_cache` | 后台构建包名/显示名缓存，完成后原子替换 |
| `get_app_display_name` | 包名映射或通过 overlay 查询应用显示名 |
| `prompt_common`、`prompt_network_params` | 组合应用选择与弱网参数输入 |
| `start_worker` | 清理旧弱网状态、以 `setsid` 启动 worker 并轮询启动状态 |
| `run_worker` | 查 UID、保存 qdisc、安装 tc/iptables 规则并管理持续时间 |
| `cleanup_profile`、`worker_cleanup`、`deep_cleanup` | 停止 worker、移除 MARK、恢复 qdisc 和清理状态 |
| `clear_mark_rules_for_tool`、`clear_mark_rules` | 分别清理 IPv4/IPv6 弱网 MARK |
| `reset_interface_qdisc` | 恢复指定网卡根 qdisc |
| `enable_app_egress_block` | 安装目标 UID 的 IPv4/IPv6 出站拒绝规则 |
| `disable_app_egress_block`、`clear_app_block_rules_for_tool` | 清除独立出站拦截链和状态 |
| `show_scheduling_info`、`print_scheduling_field` | 展示脚本/worker 的进程、OOM、cpuset、cgroup 和调度字段 |
| `show_usage_stats`、`show_usage_stats_once` | 获取、过滤并格式化最近 24 小时活动统计；不写独立统计日志 |
| `confirm` | 读取清理残留操作的确认输入 |
| `show_help` | 打印菜单和参数说明 |
| `restore_alternate_screen` | 退出时启用终端输入回显；若备用屏幕处于启用状态则返回主屏幕 |

## 8. 运行文件与用途

脚本创建的日志、状态、缓存及临时文件均放在脚本文件所在目录。启动时解析脚本路径并将该目录作为运行目录，因此从其他当前工作目录调用脚本也不会把这些文件写到调用者目录。脚本名中的 `untis` 是现有文件名的一部分，状态文件也沿用该拼写。

| 文件 | 用途与生命周期 |
|---|---|
| `device_network_untis.sh` | 主脚本；worker 通过同一路径和 `__worker` 参数重新启动 |
| `device_network_untis.state` | 弱网/限速状态：接口、UID、原 qdisc、包名、模式、worker PID；用于恢复与停止 |
| `device_network_untis.status` | worker 启动握手：`starting MODE` → `active MODE`；由前台轮询，清理 worker 配置时删除 |
| `device_network_untis.log` | 本次脚本运行的统一日志：启动时清空，随后追加 worker stdout/stderr 和后台缓存刷新错误；完整清理保留该日志 |
| `device_network_untis.block` | 独立应用拦截状态：UID 和包名；只由拦截启停流程维护 |
| `device_network_untis.app_display` | 应用显示缓存；刷新完成时间在首行，后续为序号/包名/显示名 |
| `device_network_untis.app_display.*.tmp.*` | 缓存刷新期间临时文件；成功后移入正式缓存，失败时尝试删除 |
| `device_network_untis.interfaces` | 网卡枚举临时文件；网卡选择结束后删除 |
| `raw_events` | `dumpsys usagestats` 输出及过滤后的 24 小时活动记录 |
| `raw_events.tmp` | 过滤事件时的临时输出 |
| `raw_events.apps` | 从事件中提取的去重应用包名 |
| `system` | 系统应用包名列表，用于统计过滤 |
| `labels` | 统计中包名与显示名映射 |

### `device_network_untis.log` 与 `device_network_untis.status`

- **`.log` 是诊断日志**：worker 的 stdout/stderr 和后台应用缓存刷新错误都追加到这里；每次启动主菜单时清空。新 worker 不再清空它，便于同一次脚本会话中连续排查。前台参数校验等交互错误仍直接显示在终端。
- **`.status` 是机器可读的 worker 握手状态，不是错误日志**：worker 启动时写 `starting <mode>`，完成规则配置后写 `active <mode>`；`start_worker` 轮询这个文件判断配置是否已生效。失败原因由 worker 输出到 `.log`，状态文件会在 worker 清理时删除。
- 完整清理会停止正在刷新缓存的子进程，删除缓存及其临时文件、worker 状态、应用拦截规则/状态和统计临时文件。随后重新启动静默缓存刷新；主日志保留。
- `stats.log` 和独立缓存错误文件已移除。使用统计继续显示结果，但不再生成单独统计日志；错误统一记录到主日志或显示在终端。

## 9. 进程调度信息

启动菜单时对当前脚本 PID 调用 `show_scheduling_info`；worker 报告 active 后也会显示 worker PID 信息。读取项包括：

- `/proc/<pid>/status`：Name、State、Pid、PPid、Uid、NSpid、`Cpus_allowed_list`、`Mems_allowed_list`。
- `/proc/<pid>/oom_score_adj`、`oom_score`、`oom_adj`、`cpuset`。
- `/proc/<pid>/cgroup` 和 `/proc/mounts`：cgroup v2 路径及可用的 `cpu.weight`、`cpu.max`、cpuset、memory 控制项。
- `/proc/<pid>/sched`：`policy`、`prio`、`se.load.weight`。

内核未提供或进程信息不可读时会明确显示不可用信息，而不是据此推断调度策略。

## 10. 运维注意事项

- 在 Android 上以 root 启动，并确认设备内核/工具支持 `tc` 的 HTB、netem、fw filter，以及 iptables owner、REJECT 和 IPv6 规则。
- 弱网/速率规则仅作用于启动时选定接口；入站流量不由这些 egress 队列规则限制。
- 应用弱网和应用拦截都以 UID 为边界；共享 UID 会被拒绝处理，避免误伤同 UID 的其他包。
- 应用出站拦截可由菜单 9 单独清除；菜单 6 完整清理也会移除它。
- worker 日志位于脚本所在目录下的 `device_network_untis.log`；状态文件可用于排查启动阶段或当前模式。
- 本文档和脚本副本是技术说明与交付文件；它们本身不会应用任何网络规则。
