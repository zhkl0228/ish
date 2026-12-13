# ARM64 热点阈值与解释执行

## 设置和观察

PIC JIT 首次在第 8 次执行时编译。默认等到被回收的代码块再执行 64 次才重新编译。AOT 命中、已有翻译复用和 AOT 录制走原来的路径。新建块保存倒计时，修改设置不会让正在计数的块错过触发点。正在回收代码区时触发的编译会重新计数。

- `echo hot 8 > /proc/ish/jit` 设置首次编译阈值。`hot 0` 保持立即编译。
- `echo rehot 64 > /proc/ish/jit` 恢复默认回收记录策略，命中记录的块在第 64 次执行时重新编译。也可试 `rehot 2`。在测试前开启，只有之后回收的翻译才会写入记录。
- `echo rehot 0 > /proc/ish/jit` 释放记录表并关闭跟踪，后续新建块统一使用首次阈值。设置只影响当前宿主进程。宿主环境变量分别是 `ISH_JIT_HOT` 与 `ISH_JIT_REHOT`。
- `cat /proc/ish/jit` 查看 `after eviction` 的匹配数和其中取得原生代码的数量。对照两次读取的增量。一次命中可能对应多次创建的同一段代码，也可能在等待期间复用其他线程的翻译。

只有实际生成过原生代码的注册项会在回收时写入记录。使用翻译键的一组散列值选择 131,072 个槽之一，另一组 64 位散列值作为指纹。键包含模块、偏移和指令内容。记录表在第一次回收时分配，占 1 MiB。槽被覆盖会漏记，误命中只改变等待次数。每次都重新查找或生成代码，记录表不保存地址。

[SwiptermKit 的初始值和回收值](https://github.com/swipt-automation/SwiptermKit/blob/12384d711b95fce50da5ec43acba78e3be45c0b6/VMM/cpu/cpu_internal.h#L47-L48) 为 32 和 255，按[递减计数](https://github.com/swipt-automation/SwiptermKit/blob/12384d711b95fce50da5ec43acba78e3be45c0b6/VMM/cpu/cpu_fast_arm64.S#L141-L145)触发。iSH 以 8 次为基线，分别考察缩短等待和延长等待。两套系统的代码块、回收方式和负载不同。

## 2026-12-12 至 13 日实测

M1 Ultra，macOS 15.6.1，Alpine ARM64，Meson Release。各项计时串行运行。除 AOT 专项外均未链接镜像。数字来自 Mac CLI，未测 iPhone 上的滚屏帧间隔。

### Codex

使用 Codex 0.177.3 和本地模拟 Responses 服务。每次启动新的 iSH，依次运行版本检查、帮助、非交互任务、交互修改、滚屏、退出、恢复和追问。含终端脚本等待时间。用 64 MiB 代码区和 8 MiB 分区迫使回收。第二项提交 `14631ca7` 在这组负载中回收 19 次，耗时 20.96 秒。换成 512 MiB 后只用了约 100 MiB 代码，未发生回收，耗时 20.11 秒。工作区版在沿用 8 次且关闭记录时，64 和 512 MiB 分别测得 19.38 和 19.40 秒，回收次数仍为 19 和 0，各只跑了一次。

以下为[逐轮记录](codex-2026-12-12.csv)的中位数。每轮最长回收耗时含线程等待。每组 3 次，以同组的 8 次档为对照。第 2 轮和第 6 轮的 8 次档通过了交互断言，退出时临时插件目录仍有写入，清理失败。两次都没有完整计数，按同一设置补跑。前 3 轮使用只允许缩短阈值的实验版，后 3 轮允许双向调节，均在首次访问前预留表空间。最终构建改为首次回收时分配。

| 组别 | 回收后阈值 | 总耗时 s | 生成代码 MiB | 回收次数 | 累计回收 ms | 最长回收 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 缩短 | 8 | 20.56 | 210.3 | 19 | 192.9 | 25.5 |
| 缩短 | 4 | 20.91 | 223.9 | 21 | 215.5 | 25.6 |
| 缩短 | 2 | 19.33 | 231.5 | 22 | 241.4 | 32.8 |
| 缩短 | 1 | 20.41 | 239.8 | 23 | 251.2 | 24.4 |
| 延长 | 8 | 20.29 | 208.7 | 19 | 208.6 | 25.8 |
| 延长 | 16 | 19.82 | 186.0 | 16 | 164.1 | 23.1 |
| 延长 | 64 | 19.57 | 139.8 | 10 | 111.5 | 22.7 |

采用 64 次作为回收后的默认值。与同组 8 次相比，64 次让累计回收耗时的中位数下降 46.5%，生成的机器码减少 33.0%。三轮分别回收 10、11、10 次。第 5 轮的最长回收耗时仍有 28.2 ms。2 次档也曾缩短总耗时，但每轮都增加了代码量和回收次数。这个测试更适合判断反复编译的代价，无法从脚本耗时推算滚屏流畅度。

排查并发编译前，用默认设置再核对一次。64 MiB 下第一次又遇到同样的插件清理失败，补跑耗时 20.53 秒，回收 11 次，累计 118.4 ms，最长 24.6 ms。512 MiB 下耗时 19.34 秒，没有回收，也没有再编译匹配。两项均不计入扫阈值的样本。

缩短翻译表查询持锁时间后，64 MiB 首轮已完成交互断言，清理 `plugins-clone-*/.git` 时遇到 `Directory not empty`。同设置补跑耗时 19.13 秒，回收 10 次，累计 100.4 ms，最长 21.9 ms。512 MiB 耗时 18.86 秒，未发生回收。两项各取一次完整运行，仅作功能复核。

### 解释执行

用纯解释器编译两套程序。在同样的 256 KiB 下，一套共用 8,192 个 TLB 槽，另一套给读和写各分 4,096 个槽。两套都保留写权限、代际和页面失效检查。诊断构建只采集[次数](trace-2026-12-12.csv)，[计时](interpreter-2026-12-12.csv)另用关闭计数的 Release 构建，交替顺序各测 3 次。Node 统计宿主进程墙钟时间，Git 使用客体内的解包和暂存时间。

| 负载 | 共用读 / 写未命中 | 分开读 / 写未命中 | 共用中位数 s | 分开中位数 s |
| --- | ---: | ---: | ---: | ---: |
| Node 文本、差异与排序 | 133,530 / 59,633 | 237,057 / 72,078 | 6.47 | 6.50 |
| Git 源码解包和暂存 | 460,340 / 185,915 | 528,455 / 169,126 | 14.83 | 14.85 |

独立槽使两项负载的总未命中数都增加。保留共享 TLB，把[读写分离补丁](split-tlb.patch)放在基准目录，仅供独立的纯解释器构建复现。

Node 的 60,576,234 次调度中，块缓存未命中 288,083 次，调度循环消费唤醒标志 6 次。调度选项改成全进程初始化一次，每次进入执行循环取一次快照。无唤醒请求时只读标志，有请求时再原子交换。对同一共享 TLB 单独交错比较，Node 耗时中位数从 6.47 秒变成 6.45 秒，差值小于各轮波动，无法确认稳定提速。

### 间接跳转与块缓存

2026-12-13 在 Apple M1 Ultra 上用纯解释器（`-Djit=false`）分别测调度次数和执行时间。此前只有主循环查块缓存。[解释器](../../asbestos/guest-arm64/gadgets-aarch64/control.S)现在遇到 `BR`、`BLR` 和返回地址缓存未命中的 `RET`，会直接查同一张每线程块缓存。如果返回地址已匹配、返回点尚未链接，仍交给主循环补链接。没有新增缓存或改动原生代码生成。

| 负载 | 优化前这三类占总调度 | 这三类的块缓存命中率 | 主循环调度次数，关 → 开 | 耗时，基线 → 新版 |
| --- | ---: | ---: | ---: | ---: |
| Node | 98.85% | 99.69% | 60,576,445 → 881,798 | 6.45 → 6.20 秒 |
| Git 解包和暂存 | 78.09% | 99.86% | 11,493,603 → 2,530,683 | 14.75 → 14.77 秒 |
| Codex 执行、滚动和恢复会话 | 86.87% | 98.17% | 55,540,929 → 7,172,142 | 22.06 → 22.18 秒 |

- [诊断计数](indirect-trace-2026-12-13.csv)来自同一个 `ISH_STAGE_TRACE` 构建，开关各跑一次。按实际进入 `fiber_enter` 的原因统计。每个执行片段的首次调度归入 `entry`，`br`、`blr`、`ret_miss` 分别对应表中的三类，`ret_unlinked` 单列待补链接的返回点。其他回到主循环的路径归入 `other`。命中与未命中统计的是主循环的块缓存查询。直接链接和在汇编中已处理的跳转都不再计入调度。
- [16 次独立计时](indirect-time-2026-12-13.csv)使用关闭计数的 Release 构建。Node 取宿主耗时，Git 取客体内 `RESULT`，均为三轮中位数。Codex 0.177.3 取两轮宿主耗时均值，包括等待模拟服务、屏幕同步和退出。不同轮次的进程调度和工作量会变，未测单帧延迟或真机能耗。
- Node 三轮都更快，中位数降低 3.9%。Git 和 Codex 略慢，现有样本看不出提速。保留默认开启，依据是 Node 可复现的收益。不能用主循环次数的降幅推算 Codex 的交互延迟。

命中前检查地址空间、映射和失效代际、目标地址及块的存活状态。线程唤醒或到达定时中断边界时回主循环处理。单步、逐块跟踪、强制重新编译和原生函数接管等模式保留原路径。

[新增回归](../../tests/regress/regress_indirect.c)覆盖 `BLR X30`、不同目标映射到同一缓存槽、代码改写、原址重新映射、虚拟计时器和线程信号。纯解释器、编入 JIT 但运行时关闭、PIC JIT 三种模式均通过这项测试和现有跨线程失效、映射、分叉、进程信号、CPU 计时器测试。仅 AOT 构建也通过新增回归，并用现有 `8322e121` 的 Codex `rg` 镜像通过搜索测试，加载 1 个镜像，拒绝 0 个。

### 编译与文件基准

[初测](swipterm-2026-12-12.csv)与[排查复测](lookup-2026-12-13.csv)沿用[五项测试](../swipterm/README.md)，PIC JIT，CLI 默认 128 MiB 代码区（16 个 8 MiB 分区）。4 GiB 是可配置的上限。五项产物均通过校验。单位为秒。历史列取自[早先的测试](../swipterm/results-2026-12-12.md)，前 3 项为 3 次中位数，后 2 项为单次。其余各格为单次，空缺表示该版本未复跑这一项。中间版关闭了回收记录，尚未加入最终的 8/64 次默认策略。

| 负载 | 历史 JIT | 第二项 `14631ca7` | 中间版首次复跑 | 第三项 8/64 排查前 | 锁外遍历 8/64 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Lua | 12.63 | — | 12.84 | 12.83 | 10.94 |
| Git | 5.93 | — | 6.08 | 6.02 | 6.07 |
| Ninja | 30.21 | — | 29.51 | 29.43 | 28.58 |
| sing-box | 173.67 | 185.74 | 190.74 | 190.43 | 151.02 |
| ripgrep | 479.97 | 480.43 | 599.14 | 532.79 | 371.00 |

排查前，sing-box 比第二项慢 2.5%，中间版与第二项相邻复测为 190.49 秒。第三项生成 147,640 KiB 代码，超过 128 MiB。ripgrep 比第二项慢 10.9%，生成的代码从 11,243,697 增至 11,498,372 KiB，增加 2.3%。初测只记了累计生成量，复测同时记录回收次数。改动后 Git 比排查前多用 0.05 秒，其他四项用时缩短。单次结果不足以判断小幅差异是否稳定，详见[并发编译排查](#并发编译排查)。

另用 `-Djit_emit=false` 加载 `8322e121` 的 Codex 内置 rg 镜像，执行 `/tmp/aojit/codex/rg_train.sh`，读取 `/proc/ish/jit` 中该模块一行。第二项版本 33,309 / 33,332（99.93%），第三项排查前 33,335 / 33,383（99.86%）。锁外遍历版 33,323 / 33,359（99.89%）。三次均接受镜像，文件发现、忽略规则和搜索断言全部通过。这里测的是预编译的 rg，表里的 ripgrep 则从源码编译。

### 并发编译排查

用 macOS `sample` 以 5 ms 间隔采集完整 ripgrep 编译。关闭回收记录后，三次采样中，翻译表首次查询时的 `reg_lock` 分别占 `__psynch_mutexwait` 栈样本的 395/508、740/940、2098/4014。锁外遍历并开启默认回收记录后，三次分别为 290/385、721/973、353/923。两轮分别在启动约 22、80、205 秒时采集 4、6、6 秒。分母只含互斥锁等待样本。两次编译在相近时刻可能处于不同阶段，且回收设置不同，不能把样本数的变化直接折算成耗时。这把锁在第二项中已经存在，不能据此把两项之间的全部差距归因于它。

原来查询会持锁遍历同一散列桶中的链表。现在持锁取得链表头和再编译阈值，解锁后逐项比对两个散列值和键长度。发布只在表头插入。回收前会等所有可能读到旧表的执行线程离开当前执行循环。控制接口可以单独释放淘汰记录表，因此读者只带出阈值。新增的 PIC 回归用 8 个进程共享翻译，在 1 MiB 代码区内强制触发清空，验证每个进程的结果和退出状态。另在 1 MiB 整区清空和两个 1 MiB 分区下各重复 5 轮，10 轮均通过。

#### 六个 Rust 包

从 ripgrep 的依赖选择六个可独立编译的包，同时启动六个 rustc，要求全部成功并生成非空 rlib。按[记录](lookup-2026-12-13.csv)的顺序正向、反向、正向各测一次，表中为各列中位数。每轮均回收 5 次。宿主 CPU 时间是所有线程的总和。CSV 中 `lookups` 和 `reused` 取自客体的 `/proc/ish/jit`，`compile_ms` 取自进程退出时的 `ISH_JIT_STATS`，含各线程在翻译、查找和等锁上花费的时间。

| 构建 | 客体耗时 s | 宿主用户态 s | 宿主内核态 s |
| --- | ---: | ---: | ---: |
| 第二项 | 4.16 | 12.20 | 4.37 |
| 第三项，关闭回收记录 | 4.28 | 12.29 | 4.80 |
| 第三项，默认 8/64 | 4.28 | 12.25 | 4.81 |
| 第三项，换回原调度循环 | 4.24 | 12.42 | 4.54 |
| 第三项，三把锁分别按 128 字节对齐 | 4.23 | 12.28 | 4.57 |
| 锁外遍历，原调度循环 | 3.50 | 11.63 | 2.78 |
| 锁外遍历，当前调度循环 | 3.53 | 11.70 | 2.92 |
| 锁外遍历，三把锁分别对齐 | 3.57 | 11.72 | 2.97 |

关闭回收记录对这组短测没有明显影响。沿用 8/64，锁外遍历后客体耗时减少 17.5%，宿主内核态时间减少 39.3%。两组翻译或查找次数均约 201 万，`compile_ms` 中位数从 7,497.8 降至 4,763.9。两个版本的调度循环都有相近改善。未保留额外的锁对齐改动。原调度循环采用 `14631ca7` 的 `asbestos.c`，仅把回收期间重试的计数器清零改为 `jit_retry_hot(block)`。对齐实验单独给 `reg_lock`、`ctx_lock`、`cm_lock` 加上 `_Alignas(128)`。

#### 完整编译

两个大项目都按 [Swipterm 编译流程](../swipterm/run.sh)使用 6 路并行，独立临时构建目录，计时后运行产物检查。排查前的 `stage3` 和锁外遍历的 `lookup` 均默认首次 8 次、回收后 64 次。这次排查中每个配置各跑一次，不能从中分离调度变化与回收策略各自的贡献。

ripgrep 关闭回收记录后仍需 510.70 秒，比第二项的 480.43 秒慢。锁外遍历并保持 8/64 时为 371.00 秒，比排查前的 532.79 秒缩短 30.4%，比第二项缩短 22.8%。生成代码从 11,498,372 降到 8,505,764 KiB。所有线程在翻译和查找路径内的累计耗时从 1,787 秒降至 511 秒，包含等待和并行重叠时间。仍有 1,040 次回收，累计 43.0 秒，单次最长 87.8 ms。

sing-box 依次复跑锁外遍历、第二项和排查前版本。三次均回收 3 次。与本轮排查前版本相比，锁外遍历耗时缩短 20.5%，生成代码量只减少 0.18%，翻译或查找次数只减少 0.05%。各线程累计翻译和查找时间减少 49.8%。回收累计耗时反而增多 6.7 ms。主要收益出现在并发翻译和查找路径。

| sing-box 构建 | 客体耗时 s | 翻译或查找次数 | 累计翻译和查找 s | 累计回收 ms |
| --- | ---: | ---: | ---: | ---: |
| 第二项 | 185.84 | 54,055,478 | 359.5 | 95.5 |
| 排查前 | 189.86 | 54,073,018 | 376.9 | 73.8 |
| 锁外遍历 | 151.02 | 54,043,601 | 189.3 | 80.5 |

## 复跑

按 [AOJIT 说明](../aojit/README.md) 准备已安装 Codex、Node 和 `/tmp/aojit` 的 fakefs，另按 [Swipterm 基准说明](../swipterm/README.md) 准备编译用 fakefs。Apple Silicon Mac 上需要 Meson、Ninja、Python 3.9+ 和 GNU coreutils 的 `gtimeout`。令 `AOT_ROOT` 和 `SW_ROOT` 分别指向两个测试根。请使用新输出目录。失败样本保留为 `.log.failed`，脚本继续采集其余样本，最后以非零状态退出。

```sh
meson setup build-jit -Djit=true --buildtype=release -Dwerror=true
ninja -C build-jit ish
benchmark/jit-thresholds/run.sh build-jit/ish "$AOT_ROOT" codex-logs
ISH_JIT_STATS=1 python3 benchmark/swipterm/compare.py --root "$SW_ROOT" \
  --binary stage3 build-jit/ish jit --output five-logs --cases lua git ninja sing-box ripgrep
```

要复现排查前的 `stage3`，在独立源码副本中执行 `git apply benchmark/jit-thresholds/locked-lookup.patch` 还原[锁内遍历](locked-lookup.patch)，再按上面的步骤编译。未打补丁的当前版本对应 `lookup`。在已执行 `prefetch` 的同一个编译测试根中，可以用下面的命令复跑六包短测和两项完整编译。短测保留并发翻译压力，省去了 Cargo 调度、完整依赖和链接。长测的 `RESULT` 计时范围和之前相同，另外在同一进程中输出 JIT 计数。将 `ISH_JIT_REHOT` 改为 0 可关闭回收记录。

```sh
export ISH_JIT=1 ISH_JIT_PIC=1 ISH_JIT_STATS=1 ISH_JIT_REHOT=64
export ISH_JIT_REGION_MB=128 ISH_JIT_ARENA_MB=8 ISH_JIT_HOT=8
gtimeout 300 /usr/bin/time -l build-jit/ish -f "$SW_ROOT" /bin/sh -ec \
  '/usr/bin/time -f "RESULT probe %e" /bin/sh -ec "$1"; cat /proc/ish/jit' \
  sh "$(cat benchmark/jit-thresholds/crates.sh)"
for bench in ripgrep sing-box; do
  gtimeout 1700 /usr/bin/time -l build-jit/ish -f "$SW_ROOT" /bin/sh -ec \
    '/bin/sh /opt/swipterm-bench/run.sh "$1"; cat /proc/ish/jit' sh "$bench"
done
```

以下命令复现此前的 TLB 对照，先关闭后来增加的间接跳转优化。计时时去掉 `-Dc_args=-DISH_STAGE_TRACE`，使用另一个构建目录。读写分离试验在独立源码副本中先执行 `git apply benchmark/jit-thresholds/split-tlb.patch` 再按相同步骤构建。补丁不支持 JIT 或 AOT。两版都构建好后可给 `compare.py` 传两个 `--binary` 和 `--rounds 3`。

```sh
export ISH_NO_INDIRECT_CACHE=1
meson setup build-trace -Djit=false --buildtype=release -Dwerror=true -Dc_args=-DISH_STAGE_TRACE
ninja -C build-trace ish
/usr/bin/time -l build-trace/ish -f "$AOT_ROOT" /usr/bin/node /tmp/aojit/node/holdout.js
python3 benchmark/swipterm/compare.py --root "$SW_ROOT" \
  --binary shared build-trace/ish interpreter --output git-trace --cases git
unset ISH_NO_INDIRECT_CACHE
```

Node 的预期输出为 `225988 117 765 n0`。客体 PID 1 退出时，`Stage trace` 汇总调度与块缓存、编译、链接尝试、唤醒和定时中断。直接链接绕过调度，调度次数排除了这些跳转。`TLB trace` 统计读写慢路径、稳定填充时替换其他页的次数、全量清空和翻译失败。统计范围包括所有客体进程。

按 [JIT 回归准备说明](../../tools/jit-test-mac.sh)重新生成客体程序后运行 `bash tools/jit-test-mac.sh build-jit`。压力测试会改写部分被调用代码，首轮每个函数调用 8 次，再分别回访 2 或 8 次，核对返回值和第二轮新增的原生翻译数量。

### 复跑间接跳转测试

使用上文的 `AOT_ROOT` 和 `SW_ROOT`，在仓库根目录构建。计时基线是在 `68f785fe` 上按相同选项构建的纯解释器。新版也可以在启动前设置 `ISH_NO_INDIRECT_CACHE=1`，单独关掉汇编中的间接跳转缓存查询，主循环仍查块缓存。两者的代码布局有差异，复现计时表时应使用原提交构建基线。

```sh
meson setup build-plain -Djit=false --buildtype=release -Dwerror=true
meson setup build-dispatch -Djit=false --buildtype=release -Dwerror=true -Dc_args=-DISH_STAGE_TRACE
ninja -C build-plain ish
ninja -C build-dispatch ish

run_indirect_cases() {
    gtimeout 90 /usr/bin/time -p "$1" -f "$AOT_ROOT" /usr/bin/node /tmp/aojit/node/holdout.js &&
    gtimeout 150 /usr/bin/time -p "$1" -f "$SW_ROOT" /bin/sh /opt/swipterm-bench/run.sh git &&
    SCREEN_TIMEOUT=180 gtimeout 300 /usr/bin/time -p "$1" -f "$AOT_ROOT" /bin/sh /tmp/aojit/codex/codex_train.sh
}
ISH_NO_INDIRECT_CACHE=1 run_indirect_cases build-dispatch/ish
ISH_NO_INDIRECT_CACHE=0 run_indirect_cases build-dispatch/ish
run_indirect_cases build-plain/ish
```

诊断版只取计数。按同一负载交替运行两个计时版本，顺序见计时表。核对 Node 输出、Git 的 `RESULT git` 和 Codex 的 `Review complete`。Codex 使用本地模拟服务，两个版本的 CLI 均提示找不到模型元数据并使用默认值。
