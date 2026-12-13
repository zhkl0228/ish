# iSH 后续优化顺序

以 `682b7204` 的 Ghostty 和自适应 1337 主题为起点。优先改善 Codex 长回复时的阅读和输入体验。每一步保留可复跑的验证方法和实测结果。

| 顺序 | 状态 | 工作 | 如何验证 |
| --- | --- | --- | --- |
| 1 | 模拟器通过，待真机验证 | 将终端输出提交和 TTY 输入移到后台，保留主线程上的界面操作。补充滚屏与回显基准。 | 回放中文和 ANSI 长输出，记录吞吐量、回显 P95 和显示回调间隔。核对切换标签、后台积压、停止会话、粘贴和状态报告。 |
| 2 | Mac 回归通过，待真机验证 | 缩小 JIT 回收粒度，按目标区域索引跨区跳转。 | 对照 128、32、16、8 MiB 区域的最长回收时间、等待时间、再编译量和内存占用。覆盖多线程运行和代码失效。 |
| 3 | Mac 回归通过，待真机验证 | 分开设置首次编译和淘汰后的再次编译阈值。缩短 PIC 翻译表查询的持锁时间。统计无 JIT 慢路径，减少调度循环的检查和写入。 | 比较 Codex 的六档再编译阈值、Node 和 Git 的共享与独立读写 TLB。复跑[五项编译及文件基准](../benchmark/swipterm/README.md)，检查内置 rg 的 AOT 命中率。 |
| 4 | 模拟器和 Codex CLI 通过，待真机验证 | 让 Codex 支持粘贴图片和拖入文件。 | 验证中文、空格、多文件、取消、临时文件清理和纯文本粘贴。 |
| 5 | 模拟器和 Mac CLI 通过，待真机验证 | 以工作目录和启动命令保存快捷会话。 | 验证一键进入项目、目录失效、手动开标签和会话恢复。 |
| 6 | 模拟器和 Mac CLI 通过，待真机验证 | 记录前后台进程的 CPU 时间和能耗趋势。 | 核对采样开销和留存空间，区分实际测量值和估计值。 |

## 第一步进展

2026-12-12 已将每个终端的输入和输出调度移到独立串行队列。输入后优先提交下一批输出。隐藏标签页继续接收标题和通知，显示与手势仍由主线程处理。

两组交叉对照共 20 轮，模拟回显 P95 的中位数从 18.66 ms 降至 0.19 ms，持续吞吐量从 207.24 提升至 231.91 MiB/s。显示回调间隔 P95 几乎没变。输入期间的提交批次数增加约 28%，真机需核对滚动掉帧与耗电。详见[测试方法、结果及限制](../tests/terminal/README.md)。

## 第二步进展

2026-12-12 已按目标分区记录跨区直接跳转，并分开统计两段安全等待与其余回收耗时。保留设置中的代码区总容量，运行时分区从 8 MiB 起，按需翻倍，最多 64 区。当前设备的 512 MiB 对应 64 区。AOT 录制保留原来的单分区容量。

在 M1 Ultra 上用 512 MiB 代码区做了 30 轮压力对照。每轮最长回收耗时的中位数从单线程 26.1 ms 降至 6.0 ms，四线程从 31.3 ms 降至 8.2 ms。回收更频繁，累计回收耗时接近翻倍。四线程三轮中仍有一轮达到 22.4 ms。详见[分区选择、原始记录和复跑方法](../benchmark/jit-arenas/README.md)。

## 第三步进展

2026-12-12 已改用每个代码块自己的倒计时。默认首次第 8 次编译，回收后第 64 次再编译。可通过 `/proc/ish/jit` 单独调节。详见[设置方法、基准记录和复跑命令](../benchmark/jit-thresholds/README.md)。

无 JIT 时，读写各用一半槽位让 Node 和 Git 的 TLB 总未命中次数都增加，保留原来的共享缓存。新增编译时诊断选项 `ISH_STAGE_TRACE`。将诊断配置移出调度循环，唤醒标志为空时只读。纯解释器、诊断版和 JIT 版已复测跨线程映射和信号。真机验证时重点看连续长回复中触发回收的次数、最长停顿和滚动掉帧是否重合。

64 MiB 代码区下的 Codex 对照中，回收次数的中位数从 19 次降至 10 次，累计回收耗时从 208.6 ms 降至 111.5 ms。512 MiB 下这组负载没有触发回收。五项编译和文件负载都通过校验。最初复测发现 sing-box 和 ripgrep 分别比 `14631ca7` 慢 2.5% 和 10.9%。

2026-12-13 [并发编译排查](../benchmark/jit-thresholds/README.md#并发编译排查)发现多个编译进程会在 PIC 翻译表查询入口等同一把锁。改为持锁获取链表头和再编译阈值，解锁后遍历。六包 Rust 短测的三轮中位数从 4.28 秒降到 3.53 秒。沿用 8/64，完整 sing-box 从 190.43 秒降至 151.02 秒，ripgrep 从 532.79 秒降至 371.00 秒，均快于第二项。完整编译为单次对照。仍需在真机上验证 Codex 长回复与交互。

## 第四步进展

2026-12-13 终端支持粘贴图片、拖入文件。临时副本通过 `/tmp/ish-paste` 挂载到客体，按顺序逐项发送带引号的路径。Codex 可识别连续图片，Shell 可用这些路径作为参数。切换终端、前台进程组变化、取消或复制出错都会中止导入。

[终端回归与 Codex 附件测试](../tests/terminal/README.md#图片粘贴与文件拖入)已通过。iOS 模拟器共 17 项测试，另在 Mac 上用真实 Codex 0.177.3 和本地模拟服务连续验证了 3 次双图粘贴。真机仍需核对从“照片”和“文件”跨应用拖入、大文件取消、首次粘贴授权和剪贴板面板。

## 第五步进展

2026-12-13 长按标签栏的「＋」或进入 Shell → Quick Sessions，可以保存项目目录和可选的单行启动命令。打开快捷会话会新建标签。目录失效时提示，前台 Shell 进入目标目录后才发送命令。普通新标签和应用恢复都不会运行快捷会话命令。

[快捷会话验证](../tests/terminal/README.md#快捷会话)覆盖了保存和编辑、旧菜单失效、三种 Shell 的登录脚本和 Codex 项目目录。若用户已开始输入或粘贴，取消待执行的命令。修正了 BusyBox login 启动的 zsh 被误判为普通任务的问题，这也影响虚拟键盘上的 `a→`。真机还需核对长按菜单、外接键盘和恢复标签。

## 第六步进展

2026-12-13 在「⋯ → Tools → CPU & Energy」查看最近 24 小时和最近 10 天的进程统计。按 iSH 在前台或后台分开累计，点柱子查看该时段的排行。CPU 时间来自客体线程计数。进程能耗按 CPU 时间分摊应用能耗，缺失时保留 CPU 时间并提示。支持暂停和清空历史。

每两分钟采样，切换前后台时补采。退出时结算剩余 CPU 时间，包含两次采样之间就退出的短命令。把退出线程的 CPU 时间和 I/O 一起转到进程，避免和正在运行的线程重复计算。详见[统计口径、测试和开销](../tests/terminal/README.md#进程的-cpu-时间和能耗)。

## 第六步之后的性能排查顺序

2026-12-13 对照 Swipterm 和 SwiptermKit 的固定版本，优先改善 Codex 交互。

1. **分开测量跟随输出、Shell 回看和 Codex 滚动。已完成模拟器和 Mac 验证，待真机测量。** [Swipterm](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalSession.swift#L151-L169)在后台持续读取伪终端，积压时暂停提交。iSH 保留 256 KiB / 64 KiB 水位，按屏幕上限和低电量状态安排前台小批次，让完整同步重绘提前提交。隐藏标签保留原策略。模拟滚轮重绘末段到标题回调的 P95 中位数从 13.96 ms 降到 0.18 ms，每轮仍提交 48 批。连续输出的批次数有所增加。详见[72 次滚轮采样和三组对照](../tests/terminal/README.md#2026-12-13-分段重绘和提交延迟)。在 iPhone Duo 模拟器上用 [864 个画面编号](../tests/terminal/README.md#2026-12-13-从写入到图层更新)复测，模拟滚轮重绘末段到图层的 P95 中位数从 16.065 ms 降到 2.650 ms，到显示回调采到新画面从 42.080 ms 降到 28.190 ms。Shell 本地回看基本持平。[真机验证](../tests/terminal/README.md#真机验证)已加入手势和图层标记，还需核对实际呈现、掉帧和高刷耗电。
2. **减少多标签时的主线程查询。已完成模拟器对照，待真机验证。** 参考 [Swipterm 的标题和目录更新](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalExtras.swift#L39-L82)，[会话](../app/TerminalSession.m)直接接收所属终端的标题和状态事件，只更新变化的标签。虚拟键盘、右侧快捷键和实时活动复用会话状态。没有事件的目录和任务变化仍每秒在后台线程检查，关闭确认等操作实时查询。8 个标签下，同一任务连续改标题的平均耗时从 82.45 µs 降到 5.58 µs，每次省去 13 次进程查询和 7 次目录读取。见[多标签对照和真机验证项](../tests/terminal/README.md#2026-12-13-多标签标题与进程锁)。
3. **统计无 JIT 时的间接跳转。已完成 Mac 对照和 ARM64 归档，待真机验证。** 参考 [SwiptermKit 的间接跳转](https://github.com/swipt-automation/SwiptermKit/blob/12384d711b95fce50da5ec43acba78e3be45c0b6/VMM/cpu/cpu_fast_arm64.S#L1009-L1016)和 iSH 的 [JIT](../asbestos/guest-arm64/jit.c#L3191-L3219)，[解释器](../asbestos/guest-arm64/gadgets-aarch64/control.S)对 `BR`、`BLR` 和返回地址缓存未命中的 `RET` 复用每线程块缓存。Node 三轮中位数从 6.45 秒降至 6.20 秒。Codex 的主循环调度次数减少约 87%，Codex 和 Git 的总耗时均未改善。详见[调度分项、耗时和回归范围](../benchmark/jit-thresholds/README.md#间接跳转与块缓存)。
4. **按文件类型统计向量 I/O 的复制成本。已完成 Mac 测量和安全性验证，保留中转缓冲区。** [SwiptermKit 块设备](https://github.com/swipt-automation/SwiptermKit/blob/12384d711b95fce50da5ec43acba78e3be45c0b6/VMM/virtio/virtio_blk.c#L131-L153)将多个片段交给宿主 `preadv`、`pwritev`。在 [iSH 的向量读写](../kernel/fs.c#L344-L470)中，Git 暂存只复制了 28 字节的普通文件数据，Codex 每轮约 6.4–7.2 KiB。ripgrep 编译中普通文件占向量复制量的 61.2%，但相关客体内存访问累计仅 53.91 ms。短读写、并发解除映射和写时复制回归通过。详见[分项数据和直接读写的限制](../benchmark/swipterm/iov.md)。

[两种水位的 40 轮对照](../tests/terminal/README.md#2026-12-13-输出积压与滚屏)显示，移植 Swipterm 的 4 MiB / 1 MiB 水位后，iSH 在满速输出时的模拟回显 P95 中位数从 1.545 ms 增至 54.205 ms。保留 256 KiB / 64 KiB。已有 512 MiB 代码区的 Codex 样本也未触发 JIT 回收，暂不继续调回收阈值。

候选交互改进还包括[延迟短查询](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalSearch.swift#L303-L332)、搜索历史、中文组合输入和外接键盘协作。可单独测量长滚动历史中的搜索开销。

## 对照资料

- [Swipterm 终端会话](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalSession.swift)
- [Swipterm 快捷会话](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalShortcut.swift)
- [Swipterm 前后台用量记录](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Model/PowerUsageStore.swift)
- [SwiptermKit 分段回收和热点计数](https://github.com/swipt-automation/SwiptermKit/blob/12384d711b95fce50da5ec43acba78e3be45c0b6/VMM/cpu/cpu_jit.inc)
- [iSH 同机基准](../benchmark/swipterm/results-2026-12-12.md)

旧版设备 `5c1f0aa6` 的一次运行中，JIT 回收 3 次，最长 114.8 ms，包含等待时间。这个数字用于确定排查方向，尚未证明它与滚动掉帧同时发生。
