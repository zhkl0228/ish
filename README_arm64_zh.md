# iSH ARM64 — 通过原生 threaded-code 解释器在 iOS 上运行 Linux

**Fork 自 [ish-app/ish](https://github.com/ish-app/ish)** — iOS 上的用户态 Linux 模拟器。

本 fork 在上游 iSH 的 threaded-code 解释器（**Asbestos**，2024 年之前叫 *jit*，上游重命名是因为
它本来就不是真正的 JIT）之上**新增了 ARM64 guest 后端**，在 Apple Silicon 上模拟 AArch64 Linux。
当初与之并存的原版 x86 (i386) guest 后端、以及上游的 Linux 内核变体（iSH+Linux）都已删除，
guest 只支持 AArch64。结果是一个性能和兼容性大幅提升的 Linux 环境，
能在 iPhone / iPad 上直接运行 **Python、Node.js、Go、Rust 和原生 CLI 工具**。

<p align="center">
<img src="docs/screenshots/folded-unfolded.png" alt="iSH 在折叠屏 iPhone 上，折叠与展开" width="860">
</p>

> ## 🚢 生产环境使用
>
> 本引擎已在 **[OpenMinis](https://openminis.app)** 中作为 **Agent Shell Sandbox** 投入使用，
> 经过 **10,000+ 用户**在 iOS 上稳定运行 Linux 工具和 shell 负载的真实检验。README 中的性能
> 数据和稳定性声明均来自这个真实线上部署，而不仅仅是合成基准测试。

> **命名说明**：*Asbestos* 是上游项目给自家 threaded-code 解释器起的名字（见上游 commit
> [`d375656f` "Rename the JIT"](https://github.com/ish-app/ish/commit/d375656f)，2024 年 6 月）。
> Asbestos 本身不生成机器码：它为每个基本块构造一个指针数组（指向预编译的原生 gadget 函数），
> 各 gadget 通过尾调用衔接（Forth 解释器采用的技术）。本 fork 在其中**新增了 ARM64 guest 后端**：
> 新的 gadget（`asbestos/guest-arm64/gadgets-aarch64/`）把 AArch64 guest 指令映射到若干条
> ARM64 host 指令。
>
> 在 Asbestos 之上，本 fork 还有一个**原生 JIT**（`asbestos/guest-arm64/jit.c`），它确实生成机器码：
> 运行 App 链接进来的 **AOT 镜像**，并在 iOS 允许 App 执行自己写出的代码之后，于运行时翻译其余
> 代码（见[内置 JIT](#内置-jit)）。下文的 "JIT" 指的就是它，Asbestos 则称为 "gadget"。
>
> 英文版: [README_arm64.md](README_arm64.md)

---

## 为什么要做 ARM64 版本？

原始 iSH 在 ARM64 主机上翻译 **x86 (i386) 指令** — 每条 guest 指令都要跨架构解码和模拟。
这对简单工具还行，但有根本限制：

| 限制 | x86（上游 iSH） | ARM64（本 fork） |
|---|---|---|
| 架构翻译 | i386 → ARM64（跨架构） | AArch64 → AArch64（同架构） |
| 地址空间 | 32-bit (4 GB) | 48-bit (256 TB) |
| SIMD | 部分 SSE/SSE2 | 完整 NEON + Crypto |
| Node.js / V8 | 无法运行（需要 >4 GB 虚拟地址） | 支持 |
| Go / Rust | 无法运行（需要大虚拟地址） | 支持 |
| 计算开销 | 相对原生 15-100x | 相对原生 3-30x |

## 架构总览

```
+--------------------------------------------------------------+
|  iOS App (iSH ARM64)                                         |
|                                                              |
|  +--------------------------------------------------------+  |
|  |  Asbestos (threaded-code 解释器)                       |  |
|  |                                                        |  |
|  |   Decoder  -->  Gadget program  -->  Fiber Blocks      |  |
|  |   (gen.c)       builder              (block cache)     |  |
|  |                                                        |  |
|  |   原生 JIT (jit.c)：App 链接的 AOT 镜像，              |  |
|  |   以及运行时翻译进代码区的代码                         |  |
|  |                                                        |  |
|  |   --- 48-bit 虚拟内存 (4 级页表) ---                   |  |
|  |       TLB (8192 项) + CoW + 惰性预留                   |  |
|  +--------------------------------------------------------+  |
|                                                              |
|  +-------------------+    +-------------------------------+  |
|  |  Linux 内核       |    |  Agent 集成                   |  |
|  |  (syscalls,       |    |  - ISHShellExecutor           |  |
|  |   signals,        |    |  - DebugServer (JSON-RPC)     |  |
|  |   futex, epoll)   |    |  - Native Offload             |  |
|  +-------------------+    |  - Bind Mounts                |  |
|                           +-------------------------------+  |
|  +-------------------+                                       |
|  |  文件系统         |                                       |
|  |  fakefs + realfs  |                                       |
|  |  + bind mounts    |                                       |
|  +-------------------+                                       |
+--------------------------------------------------------------+
```

---

## 相对上游的主要增强

### 1. Asbestos 框架内的 ARM64 guest 后端

本 fork 的主要贡献。在上游既有的 Asbestos threaded-code 解释器里接入一个 ARM64 guest 后端，
改写了每条指令的成本模型：每个 guest 基本块被编译成一个 **gadget 程序** —— 一个
`unsigned long` 数组，交替存放预编译 ARM64 gadget 函数指针和内联操作数。执行流程是一串尾调用 ——
每个 gadget 从程序流读取下一条指针并 `br` 跳过去。**不分配可执行内存，不在运行时生成任何机器码**。
（其上的原生 JIT，`asbestos/guest-arm64/jit.c`，运行 App 链接进来的 AOT 镜像；只有被调试器挂过
才在运行时翻译，这是 iOS 的要求：Xcode，或 App 自带的 JIT 辅助扩展（见[内置 JIT](#内置-jit)）。
iOS 26 起在 A15/M2 及以后的机型上（TXM），代码区还必须由调试器分配，iSH 用 iOS 26 的 JIT 协议去要：
辅助扩展里的 StikJIT 用它的 `universal.js` 应答。`/proc/ish/jit` 会说明代码区从哪来，或者为什么没有。）
每条 guest 指令的 host 指令开销就是对应 gadget 中的几条 ARM64 指令。

**关键文件:**
- `asbestos/asbestos.c` — 块缓存、块管理、RCU 风格的 jetsam 清理
- `asbestos/guest-arm64/gen.c` — 指令解码器 + gadget 程序构建（200+ 指令）
- `asbestos/guest-arm64/gadgets-aarch64/` — 手写 ARM64 汇编 gadget:
  - `entry.S` — fiber_enter/exit、崩溃恢复 trampoline
  - `memory.S` — 内联 TLB 查找的 load/store（快路径约 12 条指令）
  - `control.S` — 分支、条件、融合 compare-and-branch
  - `math.S` — 算术、移位、位操作、NEON/SIMD
  - `crypto.S` — AES、SHA、CRC32 指令

**设计亮点:**
- **块链接**: 顺序基本块直接链接，跳过 dispatch 开销
- **持久 TLB**: 8192 项 TLB 跨 syscall 保留（不会每次进出 gadget 分派都刷）
- **崩溃恢复**: gadget 中 SIGSEGV 重定向到 trampoline 进行 CoW 处理
- **完整 NEON**: 所有 128-bit SIMD 操作，含加密扩展

### 2. 48-bit 虚拟地址空间

4 级页表（L0→L1→L2→L3，每级 9 bit = 36-bit 页号 + 12-bit 偏移 = 48-bit）。

- 支持 V8 的 128GB+ 指针笼（通过 `MAP_NORESERVE` 惰性预留）
- Go 对堆栈的大虚拟地址需求
- `0x0-0x100000` 的守护页防止 V8 compressed pointer 崩溃
- 布局保持紧凑（stack `0xffffe000`，mmap `0xefffd`）以提高 TLB 效率

**关键文件:** `kernel/memory.h`、`kernel/memory.c`、`emu/tlb.h`

### 3. Node.js / V8 支持

在用户态模拟器上跑 Node.js 需要解决多个 V8 特有问题：

- **128GB MAP_NORESERVE**: 不占物理内存的惰性地址预留
- **面向模拟器的 V8 flag**（`sys_execve`，对名为 `node` 的程序）：关掉 V8 的 JIT 层级和
  原生正则代码（`--no-sparkplug --no-maglev --no-opt --regexp-interpret-all`），减少 V8 线程，
  只用一代堆。这些 flag 只为速度和内存，不为正确性：所有层级都开着 node 也跑得对，WebAssembly
  是真的。`ISH_NODE_MODE=jitless`（或 `--jitless`）改用 jitless 那一套加 WebAssembly polyfill。
  程序自己在命令行或 `NODE_OPTIONS` 里给出的选项优先于注入的
- **退出清理**: V8 线程卡死时的 safety valve

**效果**: `npm install`、`npm exec`、`npx`、`create-next-app` 全部可用。

### 4. Agent 集成

为 iOS 上的 AI agent 编排设计的机制:

#### ISHShellExecutor（`app/ISHShellExecutor.h`）

支持流式输出的 Objective-C shell 执行 API:

```objc
[ISHShellExecutor executeCommand:@"pip install requests"
                    lineCallback:^(NSString *line, BOOL isStdErr) {
                        NSLog(@"%@", line);
                    }
                      completion:^(ISHShellExecutionResult *result) {
                          NSLog(@"Exit code: %d", result.exitCode);
                      }];
```

#### DebugServer（`app/DebugServer.c`）

HTTP 上的 JSON-RPC 服务器，用于 guest 内省:

```bash
# 列出文件
curl localhost:1234 -d '{"jsonrpc":"2.0","id":1,"method":"fs.readdir","params":{"path":"/usr/bin"}}'

# 执行命令
curl localhost:1234 -d '{"jsonrpc":"2.0","id":1,"method":"guest.exec","params":{"command":"python3 --version"}}'

# 查看进程
curl localhost:1234 -d '{"jsonrpc":"2.0","id":1,"method":"task.list"}'
```

#### Native Offload（`kernel/native_offload.c`）

完全绕过模拟，对注册的二进制直接由原生处理。guest 的 `execve()` 被拦截并路由到
原生 handler 或 host 二进制：

```c
// 注册 handler（启动时调用一次）
native_offload_add_handler("ffmpeg", ffmpeg_main);

// 现在 guest 的 `ffmpeg -i input.mp4 output.mp3` 会原生执行
// 参数中的 guest 路径自动转换为 host 路径
```

同时支持进程内 handler（iOS + macOS）和通过 `posix_spawn` 的委托（macOS CLI）。

#### Bind Mounts（`fs/fake.c`）

把 host 目录挂载到 guest 文件系统：

```c
// 只读 bind mount host 目录
fakefs_bind_mount("/host/path/to/data", "/mnt/data", /*read_only=*/true);
```

让 AI agent 能在 host app 与 Linux guest 之间共享文件而无需复制。

### 5. Rootfs 管理

- **Alpine 3.24 aarch64**，自带完整 apk 包管理器（`tools/build-rootfs.sh`），只预装日常工具，
  其中 coreutils、grep、sed、findutils、gawk、diffutils、less、tar、file 用 GNU 版，env、which、
  killall/pstree/fuser、nc、hexdump、flock、bzip2、tree、bc、lsof 也用各自的完整版，vi 是 vim，
  代替 busybox 的同名命令（busybox 仍然是 `/bin/sh`、init、login 和 gzip）；
  开发工具需要时用 `ish-install` 安装（Python、Node.js 和 Claude Code、Go、Java、C/C++、clang、
  Redis 和 MariaDB），可以全装，也可以按组装（`ish-install go python`；`ish-install -l` 列出分组）。
  App 更新带来按新版本录制的 AOT 镜像后，每个登录 shell 都会列出版本对不上、镜像只能部分命中的程序，
  `ish-install -u` 把它们装成镜像的版本（Codex、Kimi Code 装回原位置，较旧的 apk 包升级；
  `--cn` 的镜像源还没同步到的那个，改从官方 npm 源或 Alpine 官方仓库装）
- **本机逆向分析**。运行 `ish-install reverse` 安装 Zword（Mach-O、ELF）和 rust_ASC（Android APK、DEX）。
  安装时为 Kimi、Codex、agy 和 Claude Code 添加 `zword` 和 `rust_asc` 两个 MCP 服务，保留已有配置。
  已打开的客户端重启后生效。AOT 录制流程会验证新版本，登录时只比较本地版本。
  运行 `ish-install -u` 可升级已安装的工具，原先只装了 Zword 的环境也会补装 rust_ASC。
- **手动换机备份**。先暂停向主目录写入的程序，再运行 `ish-backup`。它会生成一个未加密的
  `/root/Documents/iSH-Backups/ish-home-*.tar.gz`，包含 `/root` 和 `/home` 下的项目、
  隐藏配置和密钥。跳过所有 `.ipa` 文件（扩展名不区分大小写）和有 `pom.xml` 的模块下的
  `target` 目录。每个用户主目录下还会跳过 `.cache`、`.m2/repository`、`.gradle/caches`、
  `.gradle/wrapper/dists`。在 `.codex` 下跳过 `.tmp`、`packages/app-server-daemon`、
  `plugins/cache` 和运行日志库 `logs_2.sqlite` 及其 `-wal`、`-shm` 文件。
  保留 Maven 和 Gradle 配置、插件配置、AI 会话和历史记录。Git 跟踪的文件仍可从远端取回。
  **Git 项目只备份配置信息**，包括仓库配置、当前分支、提交号和已初始化的子模块清单。
  不保存源码、对象库、其他本地分支和仅本地标签。项目和子模块中未跟踪的文件（包括
  被忽略的文件，例如 `.env`）不阻塞备份，也不会随备份恢复。
  备份时会联网核对当前分支的上游。如果当前提交已推送到远端同名分支，也可以用该分支恢复。
  工具会列出已跟踪文件有改动、有暂存改动、stash、未推送提交或无法核实的仓库。
  有问题时停止，不生成新备份。恢复需要远端仍可访问，且仍包含原来的提交。
  工具会在临时目录用 `git pull --ff-only` 拉取上游最新版本，并恢复已启用的子模块。
  同名项目目录已存在时会报错并保留原目录。
  共享目录 `/root/Documents`、其他挂载目录、系统安装目录和 `/tmp` 不在包内。
  文件名如 `ish-home-20261220-210628-8z9RxQ.tar.gz`，使用开始备份时的本地日期、时间和 6 位随机字符。
  备份先统计文件大小，再显示预计完成百分比、已处理数据量、速度和压缩包大小。保存成功后显示 100%。
  校验和恢复时分别显示压缩包的读取百分比和速度。
  通过 Finder 文件共享或“文件”App 将压缩包复制到电脑，妥善保管。新手机将文件复制到 iSH 的
  Documents 目录，运行 `ish-backup /root/Documents/文件名.tar.gz`，确认后会先校验再合并。
  同名文件会被替换，其他文件保留。打开新终端并用 `ish-install` 重装所需工具。
  可单独运行 `ish-backup verify 文件路径` 检查备份。只恢复自己信任的备份。此操作不更改 iCloud 设置。
- **设备备份**。对带版本记录的内置根文件系统，iSH 只保留 `/root`、`/home` 和文件系统元数据，
  将其他顶层项目标记为排除备份。旧安装留在 Application Support 中的内置系统也按此规则处理。
  “文件”App 生成的本地副本单独排除，主目录中的原件照常保留。
  从 iCloud 备份恢复后，首次打开 iSH 会用随 App 提供的系统重建缺失的部分。
  `ish-install`、`apk add` 装的工具需要重新安装。要保留 `/etc` 中的配置或其他主目录外的数据，请另行导出。
  手动导入和没有版本记录的旧文件系统仍按原方式完整备份。
- **RootfsPatch.bundle**: 增量 rootfs 更新的版本化 overlay 系统
- **Polyfills**: undici/llhttp 的 WebAssembly polyfill、HTTP 下载的 fetch polyfill
- 不注入任何环境变量：程序看到的就是启动它时给的环境

---

## 构建配置

| Target | Scheme | xcconfig | Guest Arch | Bundle ID 后缀 |
|--------|--------|----------|------------|------------------|
| ARM64 | iSH-ARM64 | `AppARM64.xcconfig` | aarch64 | `.arm64` |
| ARM64 + FFmpeg | iSH-ARM64-ffmpeg | `AppARM64-ffmpeg.xcconfig` | aarch64 | `.arm64` |

ARM64 target 直接链接 meson 构建目录中的库
（`libish.a`、`libish_emu.a`、`libfakefs.a`），避免 Xcode 自动发现那几个 library target。

iSH 只能在 AArch64 主机上构建和运行（Apple silicon、iPhone / iPad、arm64 Linux）。

```bash
# 构建 CLI（macOS 或 arm64 Linux，测试用）
meson setup build-arm64-release --buildtype=release
ninja -C build-arm64-release

# 运行
./build-arm64-release/ish -f ./alpine-arm64-fakefs /bin/sh
```

### 内置 JIT

iSH-ARM64 App 为此嵌入两个扩展：`iSHJITHelper-ARM64`（`app/JITHelper`），把 StikJIT 的调试器挂到
iSH 上、交给它代码区、再放开它；`iSHLoopbackTunnel-ARM64`（`app/LoopbackTunnel`），StikJIT 经由这条
回环 VPN 访问设备自身的服务，只在辅助扩展或程序需要时开着。StikJIT 用的是
[zhkl0228/StikJIT](https://github.com/zhkl0228/StikJIT)（`deps/StikJIT`）：查 DDI 和调试会话共用一条
到设备的隧道，给代码区逐页写字节时成批读回应答。它链接的 idevice（Rust）从
[zhkl0228/idevice](https://github.com/zhkl0228/idevice) 的 `stikjit` 分支（`deps/idevice`）编译，
隧道的 TLS 和 TCP 按速度优化编译。在 Xcode 里编译 App 之前先各运行一次 `app/StikJIT/build.sh`
（需要 `xcodegen` 和带 `aarch64-apple-ios` 目标的 `rustup`）和 `app/idevice/build.sh`（设备内配对
用的 idevice）；CI 会运行它们。

在 设置 → Built-in JIT 里取得设备的配对文件：iOS 27 上用 Pair This Device（iSH 把自己广播成一台
电脑；在 设置 › 隐私与安全性 › 开发者模式 里点“Pair with iSH”，输入 iSH 显示的配对码），或者导入
在电脑上用 `idevice_pair` 生成的配对文件。然后启用：立即启用，或在 iSH 启动时启用。启动时启用的
话，会在启动 3 秒后、App 自身的启动完成之后才进行，两波开销不叠在一起。iSH 启动时不等它；辅助
扩展把代码区交给 JIT 之后编译的程序以原生代码运行。代码区总大小可以设置，默认 128 MB。JIT 优先回收
最早使用的分区。每区从 8 MiB 起，按需翻倍，整个代码区最多 64 个分区。
启用 JIT 时 attach 约需 1 秒（debugserver 在等待），每 512 MB 代码区约 0.5 秒（每个 16 KB
页写一个字节）。`/proc/ish/jit` 说明代码区从哪来、或者为什么没有，以及辅助扩展上一次各步骤的
耗时。需要开发者模式、用开发描述文件签名（`get-task-allow`），以及 App 和隧道扩展的 Network
Extensions 能力。

没有可用的 AOT 或共享翻译时，JIT 默认在第 8 次执行时编译。近期回收过的代码块默认等到第 64 次再编译，
以减少反复回收。可用 `echo rehot 0 > /proc/ish/jit` 关闭跟踪，用 `echo rehot 64 > /proc/ish/jit`
恢复默认值。只影响新建的代码块，重启 App 后恢复默认。详见[阈值对照](benchmark/jit-thresholds/README.md)。

程序经同一条隧道、用同一份配对文件访问设备的服务，隧道由程序自己开关（`/proc/ish/tunnel`）；
只能在 Wi-Fi 下用，只连蜂窝网络时设备的 Remote Pairing 服务会拒绝隧道的连接。`/proc/ish/install`
安装程序签好名的 App：iSH 原生上传，按开发者 App 安装。`ish-update` 就这样把 iSH 更新到最新的
release：下载 ipa、按 release 给的 sha256 校验、用 `ipa-install login` 保存的 Apple 账号签名；装好后
iOS 会结束 iSH。打开 设置 → Built-in JIT → Device Services
for Programs 之后（默认关：这些是整台设备的，别的 App 的也在里面，不只是 iSH 的），程序还能读设备的
崩溃报告（`ish-crashlog --clean` 在导出后删除设备副本；`/proc/ish/crashlogs`、`crashlog`、
`crashlog_remove`）、系统日志（`ish-syslog`；`/proc/ish/syslog`）和整个屏幕的截图
（`ish-screenshot --screen`；`/proc/ish/screen`）。这个开关
不放在 `/proc/ish/.defaults` 能让程序改写的那份设置里。`/proc/ish/dmesg_previous` 则什么都不需要：
它是上一次运行的内核日志，写在映射的文件里，iSH 崩溃或被 iOS 杀掉后也还在。

### 测试

```bash
# 回归测试：一个个小的 guest 程序，各自钉住一个修过的 bug。用 $CC_GUEST
# （默认 aarch64-linux-musl-gcc）编译，在普通（非 fakefs）的 aarch64 rootfs 里跑。
tests/regress/run.sh -i build-arm64-release/ish -r ./alpine-arm64-plain

# 冒烟测试：python/pip、node/npm、go、git、Claude Code 在 tools/build-rootfs.sh
# 做出的 rootfs 里干真活（先用 ish-install 装上）。需要联网。
tests/smoke/run.sh -i build-arm64-release/ish -f ./alpine-arm64-fakefs
```

CI（`.github/workflows/ci.yml`）在 macOS 上 archive 给手机用的 App（不签名）并打成 ipa
（`app/package-ipa.py`），在 arm64 Linux runner 上运行 `tests/regress/ci.sh`：以 release 编译
CLI（不许有警告），再在 Alpine aarch64 minirootfs 上跑回归测试。推送 master 时，如果当前版本
（`app/AppARM64.xcconfig` 的 `MARKETING_VERSION`、`CURRENT_PROJECT_VERSION`，
各扩展的 `app/*ARM64.xcconfig` 要与之一致）还没发布过，就把 ipa 和 dSYM 发布成 Release
`ipa-<版本>-<build>`；这次推送里有提交信息带 `[ipa]`（或手动运行 workflow 并勾选 `force`）时，
用当前代码重新发布这个版本。CI 提交一组新的 AOT 镜像（`.github/workflows/aot-images.yml`）
时把 build 加 1，链接这组镜像的 App 就作为新 build 发布。只保留最新 5 个，最新的固定在
`releases/latest/download/iSH-ARM64-unsigned.ipa`。ipa 不签名，用自己的开发者账号签名后安装
（见[签名](#签名)）。

### 签名

用开发描述文件签名：内置 JIT 需要 `get-task-allow`，发布或 Ad Hoc 描述文件没有它。App 和每个
扩展都是单独的 bundle，有各自的 App ID，每个 App ID 都要开下表里的能力。用签名工具自动注册
App ID 时，也要让它给每个 App ID 都开上；漏掉的那个会在没有这些权限的情况下签名，ipa 照样能装上。

| Bundle | Bundle ID | 能力（Capabilities） |
|---|---|---|
| iSH | `app.ish.iSH.arm64` | App Groups、Network Extensions（Packet Tunnel）、Increased Memory Limit、Extended Virtual Addressing、Fonts（app usage） |
| 文件提供者 | `app.ish.iSH.arm64.FileProvider` | App Groups |
| 回环隧道 | `app.ish.iSH.arm64.LoopbackTunnel` | Network Extensions（Packet Tunnel） |
| 分享到 iSH | `app.ish.iSH.arm64.Share` | App Groups |
| JIT 助手 | `app.ish.iSH.arm64.JITHelper` | 无 |
| 实时活动 | `app.ish.iSH.arm64.LiveActivity` | 无 |

App、文件提供者和分享扩展必须在**同一个** App Group 里（本项目用的是 `group.app.ish.iSH.arm64`；
签名工具按你的团队改名时可能叫别的，只要三者相同就行）：根文件系统放在这个组的容器里，扩展要从
那里访问它。App ID 也可以和本项目的不同（每个团队有自己的），要紧的是上面开的能力。

缺了会怎样：

- **App Groups**（App）：根文件系统放在 App 自己的容器里，扩展都访问不到：「文件」App 里没有
  iSH，分享到 iSH 也存不进去。
- **App Groups**（文件提供者）：「文件」App 里没有 iSH。
- **App Groups**（分享到 iSH）：分享失败，分享面板上会说明原因。
- **Network Extensions**（App 或回环隧道）：没有隧道，内置 JIT 开不了；AOT 镜像和 Asbestos
  照样能跑所有程序。
- **Increased Memory Limit**：iOS 更早结束 App；Claude Code、Kimi Code 每个都要占 0.8 GB 以上。
- **Extended Virtual Addressing**：App 的地址空间小，很快就碎了；node 找不到 256 MB 的连续空间放
  代码区。
- **Fonts（app usage）**：外观设置的字体选择器里没有其他 App 安装的字体。

实时活动不需要能力，只要在 iOS 的「设置」→ iSH 里允许。

`uname -v`（以及 `/proc/version`）说明运行的是哪个构建：`#1 SMP iSH 2.1.0 (806) <commit>
<commit 日期>`（命令行工具里是 `iSH cli`；构建时工作区有改动则 commit 后带 `-dirty`）；
`/proc/ish/version` 给出同样的信息，外加 JIT 的 abi（AOT 镜像必须与之一致）。
`uname -r` 保持 `4.20.69-ish`：程序靠它判断内核支持哪些功能。

**AddressSanitizer。** iSH 自身的堆越界或 use-after-free 通常要过一阵才在 `malloc`、`free`
里崩，或者根本不崩。`tools/build-asan.sh` 构建 ASan 版的 `ish`，它停在出错的那次访问上，
报出位置以及那块内存在哪分配、在哪释放：

```bash
tools/build-asan.sh build-asan
tests/regress/run.sh -i build-asan/ish -r ./alpine-arm64-plain
tests/smoke/run.sh -i build-asan/ish -f ./alpine-arm64-fakefs
```

两个测试脚本都会认出 ASan 构建，有任何报告就算失败。iSH 需要的 ASan 选项编进了二进制，
`ASAN_OPTIONS` 在此基础上追加。clang 自己没带 ASan 运行时的话（Ubuntu 的 clang 就没有），
脚本改链 gcc 的 `libasan`。

---

## 性能

使用 `benchmark/run.sh` 在 macOS 26.4.1 / Apple Silicon 上测试，采用 guest 内置计时
（排除启动开销）。测量时本 fork 还同时编译上游的 x86 后端，表中 x86 一列即是它；
现在的 `benchmark/run.sh` 只比较 ARM64 与原生。完整数据见
**[benchmark/BENCHMARK_PERF.md](benchmark/BENCHMARK_PERF.md)**。

### 相对原生的开销（按负载类型）

| 类别 | x86/Native | ARM64/Native | **ARM64 vs x86** |
|---|:---:|:---:|:---:|
| C 纯计算 | 13-212x | 0.5-30x | **0.5-3.8x** |
| Shell 管道 | 2-164x | 1-127x | **1.0-4.3x** |
| Python | 5-77x | 2-77x | **1.7-3.2x** |
| Go 启动 | 2.6-6.2x | 2.4-5.5x | **1.1x** |
| Node.js | 7-25x | 5-22x | **0.5-1.3x** |

### 亮点数据（计算密集型）

- **Shell `seq+awk 100K`**: ARM64 比 x86 **快 4.2x**（828ms vs 3447ms）
- **C `int_arith_2M`**: ARM64 **快 3.8x**（62ms vs 233ms）
- **Shell `grep count`**: ARM64 **快 3.6x**（49ms vs 174ms）
- **Python `sort 100K`**: ARM64 **快 3.2x**（1570ms vs 5053ms）
- **Python `json roundtrip`**: ARM64 **快 2.5x**（1270ms vs 3149ms）
- **Crypto `md5sum`**: ARM64 借助硬件 crypto **快 2.2x**（6ms vs 13ms）

> **ARM64 为什么快**: 同架构 gadget 分派（每条 guest 指令只需对应 gadget 中的几条 host 指令）、完整 NEON + 加密扩展、
> 48-bit 地址空间支持 V8/Go/Rust，以及 Node.js 专项修复（V8 flag、
> io_uring syscall）。在少数微基准上 x86 解释器与 ARM64 持平甚至更快（Node.js `sum 1M`、
> `JSON 10K`、C `mem_seq`/`func_call`）—— 多为小分配或紧密循环，JIT 单次编译成本不划算的场景。

## 兼容性

223 项测试覆盖 18 个分类（基础 OS、文件操作、文本处理、构建、Python、Node.js、
Go/Rust/Perl/…、网络、VCS、编辑器、Shell、数据库、多媒体、加密、系统监控、调试、
包管理、信号）。两个架构在相同 fakefs 环境下安装相同软件包后测试（当时本 fork 还编译
x86 后端，现在的 `benchmark/run.sh` 只测 ARM64）。完整报告见
**[benchmark/BENCHMARK_COMPAT.md](benchmark/BENCHMARK_COMPAT.md)**。

| 架构 | 通过 | 失败 | 通过率 |
|---|:---:|:---:|:---:|
| **x86** (Jitter, threaded-code) | 221 | 2 | **99%** |
| **ARM64** (Asbestos, threaded-code) | 223 | 0 | **100%** |

**x86 的 2 项失败**为 DNS 查询测试（`nslookup localhost`、`nslookup 8.8.8.8`）——
x86 minirootfs 缺 bind-tools/解析器配置，非模拟器 bug。

---

## 支持的软件

### 完全可用

| 类别 | 示例 |
|------|------|
| **包管理器** | apk、pip、npm、npx、uv |
| **语言** | Python 3.14、Node.js 24、Go、Java（OpenJDK 25）、Perl、Ruby、Lua |
| **AI 智能体** | Claude Code、Kimi Code、Codex、Antigravity CLI（`ish-install claude kimi codex agy`） |
| **二进制分析** | `ish-install reverse` 安装 Zword（`zword`、`zword-mcp`）和 rust_ASC（`rust_ASC`、`rust_ASC mcp`） |
| **开发工具** | git、curl、wget、ssh、vim、nano |
| **构建工具** | gcc、g++、cmake、make、meson |
| **数据工具** | sqlite3、jq、yt-dlp、ffmpeg（通过 native offload） |
| **网络** | curl、wget、dig、netstat、ss |
| **Node 框架** | Express、Koa、Fastify、Axios、Socket.io |
| **npm 生态** | lodash、moment、dayjs、uuid、chalk、commander、glob、semver |

### 不支持

- **GUI 应用**（无 X11/Wayland）
- **Docker / 容器**（无内核命名空间支持）
- **内核模块**（用户态模拟器）
- **硬件访问**（无 /dev/gpu、无 USB 透传）

---

## 提交历史

主要里程碑（其余见 `git log`）:
1. **解释器基础**: fiber_enter/exit、基本块编译（到 gadget 程序）、TLB
2. **指令覆盖**: 200+ ARM64 指令含完整 NEON/Crypto
3. **48-bit 地址空间**: 4 级页表、惰性预留
4. **Node.js 支持**: V8 守护页、MAP_NORESERVE、二进制补丁、退出清理
5. **Go 支持**: 信号帧对齐、sigreturn 修复、NZCV 保留
6. **Rust/uv 支持**: FUTEX_WAIT_BITSET、PMULL、BFM、按需映射读取
7. **Agent 集成**: ISHShellExecutor、DebugServer、Native Offload、Bind Mounts
8. **稳定性**: 50+ 个 bug 修复（并发、内存泄漏、use-after-free、死锁）
9. **原生 JIT 与 AOT 镜像**: 在调试器准备好的代码区里运行时生成原生代码；zsh、Python、Node.js、
   Codex 等录制好的翻译链接进 App
10. **内置 JIT 辅助扩展**: StikJIT 经回环 VPN 工作，设备配对在设备本机完成
11. **折叠屏 iPhone**: 状态栏那一列放圆环和随程序变化的按键

---

## 工程结构

```
iSH/
├── asbestos/                    # ARM64 threaded-code 解释器
│   ├── asbestos.c/h             # 块缓存、RCU 清理
│   └── guest-arm64/
│       ├── gen.c                # 指令解码器 → gadgets
│       ├── crypto_helpers.c     # AES/SHA/CRC32 helpers
│       └── gadgets-aarch64/     # 汇编 gadgets
│           ├── entry.S          # Fiber 入口/退出、崩溃 handler
│           ├── memory.S         # Load/store、TLB 内联查找
│           ├── control.S        # 分支、条件
│           ├── math.S           # ALU、移位、NEON/SIMD
│           ├── crypto.S         # AES、SHA、PMULL、CRC32
│           ├── bits.S           # 位域操作
│           └── gadgets.h        # 寄存器映射、TLB 宏
├── emu/
│   ├── tlb.c/h                  # TLB miss 处理、跨页
│   └── arch/arm64/
│       ├── cpu.h                # CPU 状态（寄存器、NEON、flags）
│       └── decode.h             # 指令字段提取
├── kernel/
│   ├── arch/arm64/calls.c       # ARM64 syscall 表
│   ├── memory.c/h               # 页表、CoW、缺页
│   ├── mmap.c                   # mmap、惰性预留
│   ├── native_offload.c/h       # 二进制 offload 系统
│   ├── signal.c/h               # 信号投递/帧
│   ├── futex.c                  # 基于 pipe 唤醒的 futex
│   ├── exec.c                   # ELF 加载器、node 的 V8 flag
│   └── exit.c                   # 线程清理、safety valve
├── fs/
│   ├── fake.c/h                 # fakefs + bind mount
│   ├── real.c                   # Host 文件系统访问
│   ├── sock.c/h                 # Socket 模拟
│   └── poll.c                   # epoll/poll/select
├── app/
│   ├── AppARM64.xcconfig        # ARM64 构建配置
│   ├── GuestARM64.xcconfig      # Guest 架构定义
│   ├── ISHShellExecutor.h/m     # Shell 执行 API
│   ├── DebugServer.c/h          # JSON-RPC 调试服务
│   └── RootfsPatch.bundle/      # 版本化 rootfs overlay
└── benchmark/
    ├── run.sh                   # 统一入口
    ├── assets/                  # 测试脚本和预编译二进制
    ├── BENCHMARK_PERF.md        # 性能报告
    └── BENCHMARK_COMPAT.md      # 兼容性报告
```

---

## 许可

与上游 iSH 相同。见 [LICENSE](LICENSE)。
