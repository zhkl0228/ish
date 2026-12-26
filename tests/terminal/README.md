# iSH 终端测试

在 Mac 上用 Xcode 和 XcodeGen 运行。在仓库根目录执行下列命令，`UDID` 指向一台专用的 iOS 模拟器。完整测试会经 OSC 52 修改模拟器剪贴板。

```sh
tests/terminal/run.sh "$UDID" -configuration Release
```

测试宿主编译 iSH 的 `Terminal.m`、`GhosttyBridge.swift` 和主题设置，链接项目使用的 Ghostty。测试替身只负责提供客体一侧的 TTY 和必要的内核符号。回显时持有 TTY 锁，输入字节同步写回 iSH 的驱动。测试覆盖以下场景。

- 逐字节输入中文、按序回显、重复查找同一终端。
- 主线程暂时忙碌时，连续写入超过 64 KiB 的文本。挂断后核对全部 4,000 行的顺序和内容。主动关闭时，验证正在等待空间的写入方能退出。
- 首次显示前积压输出，切换标签时继续收取标题，重新显示时保留原有滚动记录。标签正在显示时，排队中的后台初始化不能移走它。
- 恢复后台标签时，`testRestoredShellPrompt` 回放 zsh 在 45 列终端上生成的首次提示符。真机上 Ghostty 曾先按 34 列换行，再排成 48 列，第一行残留反色 `#` 和半截路径。测试核对开始交付输出时的列数、传给 TTY 的尺寸，以及重绘后只剩一行提示符、光标仍在首行。
- 应用切到后台时，`testBackgroundSnapshot` 按真机日志模拟 `48×39 → 112×38 → 48×39` 的快照布局，并按 Kimi Code 的方式只重画有变化的两行。检查旧状态没有残留、光标位置不变、TTY 没收到临时尺寸。另模拟离开期间真正展开手机，回到前台时应只通知一次新尺寸。使用 `ISH_TERMINAL_SOURCE` 对比旧实现时不编译这项依赖新布局接口的测试。
- `testSpinnerRedraw` 回放 npm 11.12.1 的进度动画。每隔约 80 ms，分三次写入回到首列、清行和新图案。检查一圈 10 个图案各交给 Ghostty 一次，光标保持在第二列。动画结束时只回到首列并清行，最后一个图案也应消失。
- 回看历史期间追加输出、搜索和清屏、虚拟键盘入口与滑动手势、1337 深浅色切换、分段的 OSC 7501 查询、方向键、括号粘贴与剪贴板。
- 在开启鼠标上报的终端和未开启鼠标上报的智能助手输入区，先点按唤起输入框，再点同一行的另一列，检查输入框仍持有焦点。真机上可分别在 Codex、agy、Kimi 和 Claude 的提示框输入几字，点到中间继续输入，确认键盘一直打开且文字插入新位置。点原光标所在格仍可收起键盘。
- `testCodexFlickScrollsFartherThanSlowDrag` 模拟 Codex 在前台接管鼠标，沿同一路径慢拖和快甩，核对快甩发出的滚轮事件更多。真机上用一段长回复验证起滑响应、慢拖精度和快甩距离。惯性期间再次触屏或切换标签应立即停止，双指回看、选字和普通 Shell 滚动应保持原样。

## Codex 的待答问题

开启「Keys Follow the Program」后，在 Codex 输入框上方出现 `shift+← to answer` 时，侧边快捷栏和键盘栏的上下键会变成空心箭头 ⇧ 和 ⇩。点任一个空心箭头展开问题，保留初始选项。展开后恢复原来的箭头，再点 ↑ 或 ↓ 切换选项，按回车确认。关闭该设置后，方向键始终按原样发送。

`testCodexQuestionHintFollowsRedraws` 检查折叠和展开时的标志变化，以及重新显示标签时能否立即读到当前提示。`testCodexQuestionsDuringConversation` 回放 Codex 0.180.0 的提问界面。队列中已有消息、消息换行、正在输入回复或进入 `!` 命令模式时，只要仍能展开问题，空心箭头就应保留。打开 `/` 菜单或发送普通消息使问题关闭后，上下键恢复原有功能，避免误编辑排队消息。

`testCodexQuestionArrows` 在 Ghostty 中回放折叠提示，核对发送给终端的按键。前台程序切换、使用 Ctrl 组合键、移动光标、提示留在旧对话中或选项已展开时，都应保持原按键。真机复测时分别使用两个快捷栏，确认问题展开时没有跳过第一项，答完后可以正常浏览输入历史。

## 后台等待输入的智能助手

iSH 根据程序发来的 OSC 7501 状态通知判断助手在做什么。标签栏和后台暂停共用这份状态。会话测试覆盖 Codex、agy、Kimi 和 Claude，分别核对上报的应用标识和终端前台进程。响铃、普通提醒和标题图标都不会触发暂停。

| 程序上报的状态 | iSH 在后台时的行为 |
| --- | --- |
| `done` 或 `idle` | 等待 1 秒后暂停，给紧接着开始的任务留出时间 |
| `blocked` | 等待授权或回答满 30 秒后暂停 |
| `working` 或清除状态 | 取消计时，恢复运行 |

从应用进入后台和程序开始等待两者中较晚的时刻起算。重复上报同一种等待状态不会延后暂停，`done` 和 `idle` 共用同一个计时。切回前台会取消计时并唤醒程序。再次进入后台时重新计时。

测试覆盖进入后台前已在等待、在后台完成、紧接着开始下一轮、重复报告、等待授权与完成之间的切换、进程替换、PID 复用、Shell 作业控制和回到前台唤醒多个线程。另用 Kimi 的 `idle` 和 `clear` 消息验证终端解析和状态通知。

真机复测时开启后台保活，在另一个标签运行每秒记一次时间的程序。分别在助手等待输入和执行任务时锁屏。让 Claude 或 agy 请求授权，在 30 秒内和超过 30 秒后分别切回前台，确认仍能回答并继续任务。检查另一个标签的时间记录连续。在用量历史中按程序比较空闲期间每小时的后台 CPU 时间，排除执行任务和前台使用的时段。

## 图片粘贴与文件拖入

在终端使用键盘栏的粘贴键、⌘V、长按菜单，或从“照片”“文件”拖入。文件复制到 iSH 的 `/tmp/ish-paste/<批次>/`，保留中文、空格，用序号区分同名项。每条路径单独通过 Ghostty 粘贴。Codex 可以将图片识别为附件，Shell 得到带引号的路径。导入不会自动按回车。正常的纯文本粘贴继续使用程序设置的括号粘贴模式。剪贴板面板的“仅复制”设置仍然有效。

复制超过半秒会显示取消按钮。取消、切换终端、前台进程组改变或批次中某项失败，整批都不会插入。成功批次的副本用于临时访问，启动或再次导入时清理超过 24 小时的批次。iOS 也可能提前回收临时目录。需要长期使用时另存文件。

模拟器测试覆盖剪贴板图片、纯文本、文件 URL、不同批次及同名文件、单引号和控制字符、图片格式转换、按序发送、取消、切换进程、部分失败和过期清理。使用真实 Ghostty 记录发送给 TTY 的字节。多文件测试在拖放委托收到数据提供者的位置注入输入。

还可在 Apple Silicon Mac 上使用[已安装 Codex 和 AOJIT 测试脚本的独立 fakefs](../../benchmark/aojit/README.md)核对附件识别。以下命令在临时宿主目录创建两份项目图标，把这个目录按应用相同的路径挂载到测试进程，使用本地模拟服务启动 Codex，检查两个图片占位符后取消输入并退出。不会提交提示词。

```sh
python3 tests/terminal/codex-paste.py build-jit/ish "$AOT_ROOT"
```

2026-12-13，iPhone 17 模拟器在 iOS 27.2 Release 下通过 10 项 Ghostty 测试、6 项 TTY 测试和 1 项手势测试。Mac CLI 使用 Codex 0.177.3。启动提示刚出现时，曾有一次粘贴的路径保留为普通文本。测试现等屏幕稳定一秒再粘贴，连续 3 轮均识别出两张图片。应用端不会人为延迟输入。

## 快捷会话

长按标签栏的「＋」，选择 Add Quick Session…，或从「⋯」进入 Shell → Quick Sessions。默认使用当前工作目录，名称取当前标签的自定义标题或目录名。用 iSH 内的绝对路径，可选填单行命令，例如 `codex`。在 Edit Quick Session… 中可以修改或删除。和 Saved Commands 一样，快捷会话保存在应用偏好设置中。

真机复测时可以用下面的步骤检查启动和恢复。

1. 在 iSH 执行 `mkdir -p "/tmp/项目 A's" && cd "/tmp/项目 A's"`，添加名为「项目」的快捷会话，命令填 `pwd -P >> ./launches`。
2. 从长按「＋」菜单打开「项目」。检查新标签的名称、`pwd -P` 和 `cat ./launches`，文件应只新增一行。编辑时清空命令，重新打开应只切换目录。
3. 点按「＋」、按 ⌘T，或选择 New Tab Here。核对前两项进入默认目录，第三项跟随原标签目录，三者都不再写入文件。
4. 恢复步骤 1 的命令。打开快捷会话后切换到其他目录，再将应用退至后台、结束并重开。恢复时标题和最后目录应保留，原来的文件行数不变。
5. 将快捷会话目录改成不存在的路径。再次打开应提示目录不可用，标签数不变。修正后重新打开，在 Shell 启动期间先输入文字或粘贴，确认没有附加命令或回车。

2026-12-13，iPhone 17 模拟器 iOS 27.2 Release 通过 10 项 Ghostty、7 项 TTY、4 项快捷会话、1 项前台进程识别和 1 项手势测试。覆盖多个窗口使用同一份记录、旧菜单失效、同名记录、目录 UTF-8 字节匹配、前台切换和输入中止。模拟器测试宿主使用模拟 TTY，未启动完整的 iSH 应用。另在 Mac 的独立 iSH 客体中运行项目的 `ish-session.sh`，ash、bash、zsh 均通过中文及特殊字符路径、普通登录、恢复目录和目录失效测试。

实际的 `/bin/login -f root` 会保留 login 进程。测试客体里，login 的 PID 和会话 ID 都是 2，前台 zsh 的 PID 和进程组都是 6。原先直接比较前台进程组和会话 ID 会漏掉这个 Shell。交互测试已验证快捷启动、普通新标签、恢复目录，另用 `sh -c 'read x'` 验证子脚本仍被识别为前台任务。真机回归时，空闲 zsh 的虚拟键盘应显示 `a→`，运行 Codex 时应显示 `/`。

Codex 复测使用独立的 [AOJIT 客体](../../benchmark/aojit/README.md)、`codex/setup.sh` 的临时项目和本地模拟服务。通过 `app/screen.py` 创建伪终端，按 `ish-session.sh` 的规则写入项目目录，执行 `/bin/login -f root`。前台 zsh 到达项目目录后等待 250 ms，再核对一次进程和路径，向该终端发送 Codex 启动命令。在出现 `Ask Codex` 时核对前台进程的 `/proc/<pid>/cwd`，不输入提示词，按两次 Ctrl+C 后核对 zsh 和项目目录。首次用固定延迟检查退出时没有等到 zsh。测试改为等待前台进程切换，最长 14 秒。随后连续三轮均确认进入项目并返回同一目录的 zsh。

## 进程的 CPU 时间和能耗

「⋯ → Tools → CPU & Energy」显示最近 24 小时的每小时用量，或最近 10 个日历日的每天用量。点一根柱子按时段筛选，点 Show All 返回全时段。蓝色表示 iSH 在前台，橙色表示应用在后台，与当前选中的标签无关。Record Usage 默认开启，可以暂停采样。Clear History 会要求确认，并重置正在运行的进程的计数起点。

- CPU 时间统计客体进程的所有线程，单位为秒。多个线程同时工作时，合计可以超过经过的时间。每次采样按 PID 和启动时间计算增量，进程退出时结算最后一段。按采样时的 Linux 进程名合并，同名进程和被内核截短后相同的名字会合在一起。不会保存命令参数或工作目录。
- Est. Energy 使用 Mach 的应用累计能耗增量，按 `进程 CPU 时间 / max(应用 CPU 时间, 客体 CPU 时间之和)` 分摊，换算为 mWh。原生界面等工作占用的 CPU 份额不分给客体。进程数字是估计值，不能用来推算整机耗电。计数器不可用、回退或没有增长时，该段只记 CPU 时间，能耗页提示缺少数据的时长。
- 约每两分钟采样，允许系统合并定时器。切换前后台时把上一段计入离开的状态，打开统计页和手动刷新也会采样。按采样结束的小时记账，跨整点的区间会有偏移。不会为采样启动后台保活。系统挂起或直接结束应用时，最后未落盘的一段可能丢失。
- 统计保存在应用本地缓存，系统可以清理。每次采样最多区分 256 个程序名，每小时保留最多 32 个名称，其余合并为 Other processes，合并后无法拆回。按本地日期保留今天和前九天，最多 241 个小时文件，给夏令时结束多留一小时。

只跑用量相关的测试可执行以下命令。

```sh
tests/terminal/run.sh "$UDID" -configuration Release \
  -only-testing:GhosttyTests/UsageTests \
  -only-testing:GestureTests/GestureTests/testUsageHistory
```

2026-12-13 在 Apple Silicon Mac 的 iPhone 17 模拟器上运行 iOS 27.2 Release，最终完整回归通过 30 项单元测试和 2 项界面测试。用量页使用合成数据，覆盖点选、时段切换、能耗缺失提示、暂停、恢复和清空。与归档同时跑的一轮曾在切换 1337 主题时等待响应超时，完整复跑和随后单独重复 3 次均通过，原因未确定。

日志中的 `USAGEBENCH` 包含 500 次扫描的平均时间。测试使用模拟进程表，每次遍历 PID 槽，对同一宿主线程执行 32 次真实 Mach 查询，包含汇总和应用计数读取，文件写入单独测试。退出测试在已持锁时重复结算同一程序 10 万次。最终一轮的单次扫描平均 44.07 微秒，单次退出记账平均 8.46 纳秒。这是模拟器上单一进程、重复查询同一线程的结果，未测真机锁竞争或能耗。240 小时各写 64 个模拟程序的前后台数据，保留的文件内容合计 555,840 字节，未计文件系统块开销。

Mac CLI 使用 ARM64 JIT 运行 `regress_rusage`、`regress_cpu_clock`、`regress_thread_stat`、`regress_init_thread_exit` 和 `regress_leaked_thread_exit`，覆盖主线程先退出、进程时钟、线程统计和 20 轮并发退出。真机验证时，分别在前台和启用保活的后台运行同一个 CPU 负载，返回后检查两种颜色、进程名和能耗可用性。再关闭保活，确认挂起期间没有按墙钟时间累计 CPU。

## 单独比较终端管线

使用同一套测试和模拟器，依次运行两个版本。基线只取旧版的三个终端源文件。不要对旧版运行依赖新行为的回归测试。

```sh
work=$(mktemp -d)
git archive 682b7204 app/Terminal.h app/Terminal.m app/GhosttyBridge.swift | tar -x -C "$work"
bench=-only-testing:GhosttyTests/TerminalIOTests/testStreamBenchmark
ISH_TERMINAL_SOURCE="$work/app" tests/terminal/run.sh "$UDID" -configuration Release \
    -derivedDataPath "$work/derived" "$bench" > "$work/before.log" 2>&1
tests/terminal/run.sh "$UDID" -configuration Release \
    -derivedDataPath "$work/derived" "$bench" > "$work/after.log" 2>&1
grep -E 'TTYBENCH|TEST (SUCCEEDED|FAILED)' "$work/before.log" "$work/after.log"
```

每次执行跑五轮，每轮包括三个阶段。

1. 突发输出。将带中文和 ANSI 颜色的 4,000 行拆成 511 字节的块，连续写八遍，共 1,431,120 字节。`burst_ms` 从发起写入计至末尾的 OSC 0 标题回调到达主线程。
2. 连续输出。每 3 毫秒写 10 行，总计 4,000 行。同时以 5 至 23 毫秒的变化间隔发送 40 次输入，避免与批处理定时器同步。`echo_p95_ms` 是从提交输入到回显触发标题回调的第 95 百分位耗时。`tick_p95_ms` 和 `tick_max_ms` 记录主线程上相邻两次 `CADisplayLink` 回调的间隔。`batches` 统计这一阶段提交给 Ghostty 的批次数，含回显和结束标记。
3. 持续吞吐。将同一份 4,000 行文本连续写入 128 遍（22,897,920 字节），`sustained_mib_s` 为有效载荷除以从发起写入到收到标题回调的时间，单位为 MiB/s。较长的写入减少了单次显示刷新对计时的影响。

回显在测试替身中完成，没有启动 Linux、Shell 或 Codex。标题回调早于实际绘制，显示回调间隔也不能直接换算成 GPU 呈现帧率。真机验证还要比较同一段 Codex 长输出下的跟随滚动、手动回看、输入和切换标签，记录掉帧及 CPU 占用。

## 2026-12-12 对照结果

Apple M4，Xcode 27.2，iPhone 17 模拟器，iOS 27.2，Release。基线为 `682b7204`，新版为在该提交上加入后台收发的工作区版本。第一组先测旧版，第二组先测新版。每组各版本各跑五轮，表中取每个版本十轮的中位数。P95 先在每轮内计算，再取十轮中位数。[查看 20 轮原始记录](runs-2026-12-12.csv)。

| 指标 | 旧版 | 新版 |
| --- | ---: | ---: |
| 连续输出期间的模拟回显 P95 | 18.66 ms | 0.19 ms |
| 主线程显示回调间隔 P95 | 18.48 ms | 18.47 ms |
| 每轮最长显示回调间隔 | 19.00 ms | 18.81 ms |
| 突发输出完成时间 | 4.70 ms | 4.38 ms |
| 持续吞吐量 | 207.24 MiB/s | 231.91 MiB/s |
| 连续输出期间的提交批次数 | 78 | 99.5 |

输入后的下一批输出会提前提交。在 40 次模拟回显的负载下，提交批次增加约 28%，回显少等了约 18 毫秒。持续吞吐量的中位数提高约 12%。显示回调间隔几乎相同，尚无法判断真机上的滚动流畅度和耗电变化。

早期只测短突发和连续输出时，五轮突发耗时的中位数曾从 7.90 ms 增至 11.80 ms。加入长写入并交换测试顺序后没有复现该方向的变化。不同负载下的短突发计时波动较大，不宜单独作为性能结论。

## 2026-12-13 输出积压与滚屏

保留 iSH 当前的 256 KiB 高水位和 64 KiB 低水位。[Swipterm 的终端会话](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/Swipterm/Terminal/TerminalSession.swift#L51-L62)采用 4 MiB 和 1 MiB，在收到积压通知时暂停向 Ghostty 送数据。这里仅替换 iSH 的两个水位，仍使用 iSH 的 TTY、批处理和唤醒逻辑。结果只说明调整 iSH 参数的影响。

Apple M4，Xcode 27.2，iPhone 17 模拟器，iOS 27.2，Release。应用代码取自 `df7c76c3`。每种负载按原值、大缓冲、大缓冲、原值的顺序独立启动四次，每次五轮。下表取每种配置十轮的中位数，P95 在每轮内先算。显示间隔是主线程 `CADisplayLink` 的回调间隔，回显计时到标题回调。两者都不能直接代表真机画面呈现时间。

| 负载 | 指标 | 256 KiB / 64 KiB | 4 MiB / 1 MiB |
| --- | --- | ---: | ---: |
| [常规测试](runs-2026-12-13.csv) | 周期输出中模拟回显 P95 | 0.105 ms | 0.180 ms |
| | 周期输出中显示回调间隔 P95 | 18.125 ms | 18.460 ms |
| | 持续吞吐量 | 236.275 MiB/s | 245.845 MiB/s |
| [满速输出并输入](backlog-2026-12-13.csv) | 模拟回显 P95 | 1.545 ms | 54.205 ms |
| | 显示回调间隔 P95 | 17.715 ms | 128.460 ms |
| | 每轮最长显示回调间隔 | 18.085 ms | 264.470 ms |
| | 同时输入时的吞吐量 | 321.950 MiB/s | 350.385 MiB/s |

`testBacklogBenchmark` 在后台不停写入十行一组的中文和 ANSI 文本，用完整行避免在多字节字符或控制序列中插入回显。主线程按常规测试的间隔发出 40 次输入，每次等回显确认后再继续。最后停止写入，用标题确认队列已排空。吞吐量按这段时间内产生的文本字节计算。两种测试的分块和运行时长不同，吞吐量只在同一行内比较。

`full` 只统计发起输入前 `acceptsOutput` 为假的次数。Ghostty 取出一批数据后才开始解析，主线程也可能延后执行，采样时未到高水位不能说明整个过程没有积压。大缓冲组十轮的回显 P95 最低为 21.92 ms，原值组最高为 2.17 ms。正序和反序的结果方向一致。常规测试的吞吐量在各轮之间波动较大。

按当前水位运行完整模拟器回归，31 项单元测试和 2 项界面测试全部通过。在仓库根目录执行以下命令复跑水位对照，测试源需要包含 `testBacklogBenchmark`。

```sh
set -eu
work=$(mktemp -d)
git archive df7c76c3 app/Terminal.h app/Terminal.m app/GhosttyBridge.swift | tar -x -C "$work"
cp -R "$work/app" "$work/large"
sed 's/private static let limit = 256 \* 1024/private static let limit = 4 * 1024 * 1024/' \
    "$work/app/GhosttyBridge.swift" > "$work/large/GhosttyBridge.swift"
grep 'let limit = 4 ' "$work/large/GhosttyBridge.swift"
for test in testStreamBenchmark testBacklogBenchmark; do
    session=0
    for variant in app large large app; do
        session=$((session + 1))
        log="$work/$test-$session-$variant.log"
        ISH_TERMINAL_SOURCE="$work/$variant" tests/terminal/run.sh "$UDID" -configuration Release \
            -derivedDataPath "$work/derived" "-only-testing:GhosttyTests/TerminalIOTests/$test" > "$log" 2>&1
        grep -E 'TTYBENCH|BACKLOGBENCH|TEST SUCCEEDED' "$log"
    done
done
```

### Codex 伪终端流量

Apple M1 Ultra，macOS 15.6.1，iSH ARM64 CLI，PIC JIT，Codex 0.177.3，120 × 40 伪终端。使用[录制用的本地模拟服务](../../benchmark/aojit/guest/llm/mock_llm.py)。表内均为伪终端读到的字节数。每个方向发送 12 次滚轮事件，间隔 50 ms，再等待一秒内没有新输出。各阶段按脚本观察到的时间划分，第一段包含启动和工具调用，最后一列还计入退出过程。

| 轮次 | 启动到读到 Tests passed | 向上滚动 | 向下滚动 | 全程 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 19,149 | 40,065 | 38,518 | 102,730 |
| 2 | 20,802 | 38,134 | 38,518 | 102,452 |
| 3 | 17,749 | 38,134 | 38,518 | 99,266 |

三次完整交互的输出都小于 256 KiB。在这组样本中，Codex 接收滚轮事件后会重绘。真机应单独测手势到客体收到滚轮、客体写回到 Ghostty 处理、处理到画面更新三个阶段，并与普通 Shell 回看历史对照。这里没有运行 UIKit，不能用流量推算实际掉帧。

在 Mac 上使用[装有 Codex 的 AOJIT 测试根目录](../../benchmark/aojit/README.md)复跑。下列命令同时复测滚动流量和分段时间。

```sh
set -eu
work=$(mktemp -d)
echo 'session,step,reads,bytes,first_us,last_us,span_us' > "$work/wheel.csv"
for run in 1 2 3; do
    ISH_JIT=1 ISH_JIT_PIC=1 gtimeout 100 build-jit/ish -f "$AOT_ROOT" /bin/sh -ec '
        . /tmp/aojit/codex/setup.sh
        "$codex" --version >&2
        SCREEN_TIMEOUT=45 python3 -c "$1" "$codex" "$2"
        grep -Fx "limit = 20" app.py >&2
    ' sh "$(cat tests/terminal/codex-scroll.py)" "$run" >> "$work/wheel.csv"
done
```

## 2026-12-13 分段重绘和提交延迟

[滚轮采样脚本](codex-scroll.py)另跑三次。[72 个滚轮事件](wheel-2026-12-13.csv)中，从发送事件到读到首批输出的中位数为 7.46 ms，到下一次输入前最后一批输出为 12.09 ms。每个事件对应 2 至 6 次读取，中位数 3 次。首末两次读取的间隔中位数为 4.64 ms。这里按输入划分观察窗口，程序可能同时发出标题或状态更新。伪终端的读取边界与应用收到的 TTY 写入边界可能不同。

Codex 0.177.3 滚动时，读到过以 `1b5b3f32303236681b5b3f32356c` 开头的 14 字节片段，随后约 1 KiB 和 2 KiB。完整重绘末尾见 `1b5b3f3235681b5b3f323032366c`，也单独读到过最后 8 字节 `1b5b3f323032366c`。旧版可能只提前提交开头，后续片段又要等一轮定时器。

新版按上次小批提交时间计算还需等待多久。可见标签积压的数据以这 8 字节结尾时，可提前提交，每个目标刷新间隔最多使用一次该提示。匹配只影响调度，字节按原顺序交给 Ghostty，不依赖后续标记才能继续。普通输入回显和满批仍可立即提交，后台沿用旧策略。目标间隔取屏幕支持的最高刷新率，最高 120 Hz，低电量模式上限 60 Hz。实际显示节奏交给系统和 Ghostty 管理。

### 模拟器对照

Apple M4，iPhone 17 模拟器，iOS 27.2，Release。按旧版、直接提交、新版、新版、直接提交、旧版的顺序测试。[重绘记录](redraw-2026-12-13.csv)每组每种场景有 6 轮，每轮 24 次。表中是每轮 P95 的中位数，从写入末段到主线程收到标题回调。计时标记放在同步更新结束序列前，未改变待提交数据的后缀。

| 场景 | 旧版 | 直接提交 | 新版 |
| --- | ---: | ---: | ---: |
| 跟随输出，每 20 ms 一次完整更新 | 18.715 ms | 0.185 ms | 0.190 ms |
| 模拟滚轮重绘，每 50 ms 一次分段更新 | 13.960 ms | 0.170 ms | 0.180 ms |
| 回看 Shell 历史期间追加文本，每 20 ms 一行 | 18.580 ms | 0.180 ms | 0.180 ms |
| 每轮滚轮重绘提交批次 | 48 | 72 | 48 |

模拟滚轮测试通过 TTY 回显首段，等待提交后写第二段，约 4 ms 后写入末段。没有把客体计算时间算进末段等待。回看测试固定在历史顶部，最后确认位置保持、回到底部能读到新增文本。新版刚进入回看时，两次首轮 P95 分别为 11.62 和 10.84 ms。滚轮测试中主线程显示回调间隔 P95 从 18.385 变为 18.320 ms。这里只能确认交给 Ghostty 的等待缩短，真实触摸到上屏的延迟仍待测量。

[连续输出记录](cadence-2026-12-13.csv)从第 3 次启动开始采集。每轮 400 次小写入和 40 次模拟回显，旧版、直接提交、新版分别测 5、5、10 轮，提交批次数中位数分别为 99、438、110。新版回显 P95 中位数 0.20 ms，与旧版相同。

第 7 至 10 次启动只在临时副本中把屏幕上限固定为 60、120、120、60 Hz。两档各 10 轮，提交批次数中位数为 110 和 186，持续吞吐量为 232.25 和 226.91 MiB/s。两档下模拟滚轮每轮仍是 48 批。强制设置只改变了输出队列的调度，未改变模拟器显示刷新率，提交批次也不能直接换算成耗电量。

复跑时，在仓库根目录使用同一套测试和同一台模拟器。

```sh
set -eu
work=$(mktemp -d)
git archive df7c76c3 app/Terminal.h app/Terminal.m app/GhosttyBridge.swift | tar -x -C "$work"
cp -R "$work/app" "$work/direct"
sed 's/BOOL urgent = _awaitingEcho/BOOL urgent = YES || _awaitingEcho/' \
    "$work/app/Terminal.m" > "$work/direct/Terminal.m"
for variant in updated force60 force120; do
    mkdir "$work/$variant"
    cp app/Terminal.[hm] app/GhosttyBridge.swift "$work/$variant/"
done
for rate in 60 120; do
    sed "s/min(limit, scene.screen.maximumFramesPerSecond)/min(limit, $rate)/" \
        app/GhosttyBridge.swift > "$work/force$rate/GhosttyBridge.swift"
done
session=0
for variant in app direct updated updated direct app force60 force120 force120 force60; do
    session=$((session + 1))
    set -- -only-testing:GhosttyTests/TerminalIOTests/testRedrawBenchmark
    if [ "$session" -ge 3 ]; then
        set -- "$@" -only-testing:GhosttyTests/TerminalIOTests/testStreamBenchmark
    fi
    log="$work/$session-$variant.log"
    ISH_TERMINAL_SOURCE="$work/$variant" tests/terminal/run.sh "$UDID" -configuration Release \
        -derivedDataPath "$work/derived" "$@" > "$log" 2>&1
    grep -E 'REDRAWBENCH|TTYBENCH|TEST SUCCEEDED' "$log"
done
```

### 真机验证

模拟器完整回归通过 33 项单元测试和 2 项界面测试，包括中途换标签和逐字节写入更新结束序列。ARM64 无签名归档通过，并在归档中验证了 [iPhone 高刷新率许可](https://developer.apple.com/documentation/bundleresources/information-property-list/cadisableminimumframedurationonphone)。

真机用 Instruments 同时采集输入事件、`app.ish` 的 `DynamicTracing` 标记和显示时间线。按终端标识分组，比较同一段 Codex 回复的自动跟随、手动上滑和普通 Shell 回看。分别记录正常与低电量模式下的帧间隔、长帧、CPU 时间和能耗。

- 在目标标签可见前开始录制。中途开始录制时，切回目标标签或开始一次滑动即可启用图层观察。停止后切换标签或开始下一次滑动会移除观察。应用没有为追踪另开刷新定时器。
- `Terminal pan` 记录 Ghostty 现有拖动手势的阶段和鼠标捕获状态。它可能包括选择等拖动，不能把每条都当成一行滚动。用手势起始时间对照输入事件和该终端的图层更新。
- `Terminal input` 记录应用向客体转发输入时的鼠标捕获状态。结合手势时间线区分滚轮、按键和终端自身应答。普通 Shell 本地滚动可没有客体输入。
- `TTY input` 是输入队列即将进入行规程的时间。`TTY output` 记录准备调度的批次字节数、是否等待回显和同步结束提示，`Ghostty submit` 表示即将提交给 Ghostty。标记中不包含输入输出内容。
- `Ghostty layer` 记录渲染图层接收新 `IOSurface` 的时间。对照前面的提交标记和后面的系统呈现时间线，分别排查提交后等待和合成显示阶段。连续输入与输出可能合并，不能按相邻两条标记假设一一对应。

## 2026-12-13 多标签标题与进程锁

在 Apple M4、Xcode 27.2、iOS 27.2 模拟器上用 Release 交错运行基线、新版、新版、基线。两版共用[同一套测试](TerminalSessionTests.m)，只替换 `TerminalSession` 和 `TabBarView`。每轮创建 1、4、8 个标签，第一个标签模拟正在工作的 Codex，其他标签为没有标题的 Shell。预热后让同一个任务交替设置两个标题 100 次。表中为两轮的平均值，[原始数据](tabs-2026-12-13.csv)按执行顺序保存。

| 标签数 | 每次更新，基线 → 新版 | 进程查询次数 | 目录读取次数 | 锁被占用时，基线 → 新版 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 21.75 µs → 5.76 µs | 6 → 0 | 0 → 0 | 12.93 ms → 18.06 µs |
| 4 | 46.54 µs → 5.67 µs | 9 → 0 | 3 → 0 | 15.16 ms → 16.65 µs |
| 8 | 82.45 µs → 5.58 µs | 13 → 0 | 7 → 0 | 15.19 ms → 9.36 µs |

- `refresh_us` 从会话刷新计到标签栏更新并读取智能体名称和状态，包含 UIKit 属性赋值。测试使用模拟的前台进程组和进程表，在真实目录描述符上调用 `F_GETPATH`。不含终端解析、后续布局绘制、快捷键刷新或系统实时活动请求。
- `pid_lookups` 和 `paths` 分别统计每次更新调用 `pid_get_task` 和 `generic_getpath` 的次数。新版只在该任务已有可用信息的连续更新中跳过查询。换任务、缺目录时仍会同步取值。静默变化由串行队列每秒检查，每个标签同时最多有一次检查。
- `busy_us` 单独计时一次标题和标签栏更新。另一个线程持有 `pids_lock`，等更新完成或信号量的 10 ms 超时到达再释放。线程调度可能让实际等待超过 10 ms。每轮只有一个样本，用于验证是否依赖这把锁，不能据此推算真机长帧比例。

### 复现多标签对照

在仓库根目录运行，`UDID` 指向专用模拟器。最后一条命令仅对新版运行会话回归测试。

```sh
work=$(mktemp -d)
git archive e880b57f app/TerminalSession.m app/TerminalSession.h app/TabBarView.m app/TabBarView.h |
    tar -x -C "$work"
for version in old new new old
do
    if [ "$version" = old ]; then
        source_dir="$work/app"
    else
        source_dir="$PWD/app"
    fi
    echo "VARIANT $version"
    ISH_SESSION_SOURCE="$source_dir" tests/terminal/run.sh "$UDID" -configuration Release \
        -derivedDataPath "$work/derived" -only-testing:GhosttyTests/TerminalSessionTests/testTabBenchmark
done
tests/terminal/run.sh "$UDID" -configuration Release -derivedDataPath "$work/derived" \
    -only-testing:GhosttyTests/TerminalSessionTests
```

模拟器完整回归通过 39 项单元测试和 2 项界面测试，ARM64 无签名归档通过。会话测试覆盖工作与等待切换、未读标记、响铃、重命名、标签重排、目录变化、管道加入分页器、进程名截断，以及后台采样返回前已切换任务或退出的情况。目录测试还验证后台线程在读取路径前已释放进程表锁和文件系统锁。真机还要核对切换标签时的虚拟键盘、关闭确认、系统通知和实时活动，并分别记录 1、4、8 个标签时的主线程等待和空闲耗电。

## 2026-12-13 从写入到图层更新

用 [testFrameBenchmark](TerminalIOTests.swift) 追踪同一画面。Apple M4，iPhone Duo 模拟器，iOS 27.2，Release。旧版取 `df7c76c3` 的终端，新版取 `86fe0c00` 加本次追踪改动。按新版、旧版、旧版、新版分别启动。每次每种场景 3 轮，每轮 24 次更新。两版共 864 次。计时运行未主动开启 Instruments 追踪。

模拟滚轮重绘时，新版更早把更新交给 Core Animation，显示回调也更早采到相应的画面。Shell 本地回看的延迟基本持平。结果支持保留 `e880b57f` 的提交调度。这一轮补充了测量，没有再改调度或滚动速度。

| 场景 | 版本 | 标题 P95 | 图层 P95 | 采样 P95 | 图层交付数 | 采到的编号数 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 自动跟随 | 旧版 | 18.715 ms | 20.840 ms | 34.900 ms | 144 | 143 |
| 自动跟随 | 新版 | 0.055 ms | 2.110 ms | 17.275 ms | 144 | 143 |
| 模拟滚轮重绘 | 旧版 | 13.755 ms | 16.065 ms | 42.080 ms | 144 | 144 |
| 模拟滚轮重绘 | 新版 | 0.190 ms | 2.650 ms | 28.190 ms | 144 | 144 |
| Shell 本地回看 | 旧版 | — | 2.460 ms | 33.350 ms | 144 | 144 |
| Shell 本地回看 | 新版 | — | 2.375 ms | 33.340 ms | 144 | 144 |

### 测量边界

测试先写入 4,000 行历史。每次更新在第一行画出 5 个黑白色块，表示本轮唯一的序号。测试宿主读取合成画面的 5 个像素。iSH 应用只记录事件，不读取像素。三种场景依次测量。

- `follow` 每 20 ms 向屏幕底部追加一行，跟随输出。计时从写入这次同步更新开始。
- `wheel` 每 50 ms 模拟一次 Codex 分段重绘。模拟 TTY 回显同步更新起始标记，首批提交后写入约 1 KiB，间隔约 4 ms 再写约 2 KiB 和结束标记。计时从写入末段开始。未包含手势识别、客体执行及生成前两段的时间。
- `history` 每 50 ms 用 Ghostty 的 `scroll_to_row` 向上移动一行。读的是预先放在历史中的序号，计时从发送本地滚动命令开始。没有客体输出和标题回调。

[原始记录](frames-2026-12-13.csv)中的时间单位均为毫秒，每列相对各自场景的起点。每轮对实际观察到的编号计算分位数，表中取 6 轮 P95 的中位数，计数列则取 6 轮总和。

- `title_p95_ms` 记录带序号的标题到达主线程的时间。历史回看没有该指标。
- `layers` 和 `layer_p95_ms` 记录通过 `CALayer.contents` 变化首次认出每个序号的数量和延迟，表示 Ghostty 已将渲染结果交给 Core Animation。
- `seen`、`p50_ms` 和 `p95_ms` 来自 `CADisplayLink` 回调中对 `presentation().contents` 的抽样。`tick_p95_ms` 单独记录回调间隔。采样相位、主线程调度、合成和测试对表面的只读锁都可能影响结果。两个回调之间的画面可能没有被采到，不能由缺少的编号推算物理掉帧数，也不能把两个 P95 相减当成其中一段的 P95。

在仓库根目录指定专用模拟器的 `UDID` 后复跑。

```sh
set -eu
work=$(mktemp -d)
git archive df7c76c3 app/Terminal.h app/Terminal.m app/GhosttyBridge.swift | tar -x -C "$work"
for variant in new1 old1 old2 new2; do
    case "$variant" in
        old*) export ISH_TERMINAL_SOURCE="$work/app" ;;
        new*) unset ISH_TERMINAL_SOURCE ;;
    esac
    log="$work/$variant.log"
    tests/terminal/run.sh "$UDID" -configuration Release -derivedDataPath "$work/derived" \
        -only-testing:GhosttyTests/TerminalIOTests/testFrameBenchmark > "$log" 2>&1
    grep -F 'FRAMEBENCH mode=' "$log"
done
```

完整回归通过 40 项单元测试和 2 项界面测试。另在临时测试宿主中强制启用图层观察，记录手势和图层回调，验证了回显、中途切换标签和滑动回看。ARM64 无签名归档通过，归档中的高刷新率许可为开启。尚未在真机上用 Instruments 核对实际呈现和掉帧。
