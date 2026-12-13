# iSH 终端测试

在 Mac 上用 Xcode 和 XcodeGen 运行。在仓库根目录执行下列命令，`UDID` 指向一台专用的 iOS 模拟器。完整测试会经 OSC 52 修改模拟器剪贴板。

```sh
tests/terminal/run.sh "$UDID" -configuration Release
```

测试宿主编译 iSH 的 `Terminal.m`、`GhosttyBridge.swift` 和主题设置，链接项目使用的 Ghostty。测试替身只负责提供客体一侧的 TTY 和必要的内核符号。回显时持有 TTY 锁，输入字节同步写回 iSH 的驱动。测试覆盖以下场景。

- 逐字节输入中文、按序回显、重复查找同一终端。
- 主线程暂时忙碌时，连续写入超过 64 KiB 的文本。挂断后核对全部 4,000 行的顺序和内容。主动关闭时，验证正在等待空间的写入方能退出。
- 首次显示前积压输出，切换标签时继续收取标题，重新显示时保留原有滚动记录。标签正在显示时，排队中的后台初始化不能移走它。
- 回看历史期间追加输出、搜索和清屏、虚拟键盘入口与滑动手势、1337 深浅色切换、分段的 OSC 7501 查询、方向键、括号粘贴与剪贴板。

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
