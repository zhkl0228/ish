# Swipterm 同负载对照

五项负载和版本取自 [Swipterm 的基准表](https://github.com/swipt-automation/Swipterm/blob/bf2cbe1f34ac318cd84d72fb3ef45552f42b7a13/README.md#benchmarks)。上游给出了命令摘要和成绩。这里固定了自己的源码包、工具链和计时边界，便于在同一台机器上比较不同 iSH 构建。

| 负载 | 计时区间 | 成功条件 |
| --- | --- | --- |
| Lua 5.4.9 | 在干净源码树中执行 `make -j6` | 新建的解释器运行 Lua 断言 |
| Git 2.52.0 源码 | 在空仓库中执行 `tar -xf` 解开官方 gzip 发布包，再 `git add .` | 暂存树的 SHA-1 与原生 Linux 一致 |
| Ninja 1.12.1 | CMake Release 配置和 `cmake --build build -j6`，使用 Unix Makefiles 并关闭单元测试 | 新建的 Ninja 报告 1.12.1 |
| sing-box 1.14.4 | 空 Go 编译缓存，默认构建标签，`go build -p 6 ./cmd/sing-box` | 新建的程序执行 `version` |
| ripgrep 14.1.1 | 空 Cargo 目标目录，`cargo build --release -j6 --locked` | 新建的 rg 报告 14.1.1 |

源码归档的 URL 与 SHA-256 在 [sources.tsv](sources.tsv)。Go 模块和 Cargo 依赖提前下载。每次用新的工作目录，访客中的 GNU time 记录墙钟秒数。安装工具、下载、结果检查和清理都在计时之外。宿主文件缓存随运行保留。Git 一行中的版本指被解包的源码版本，执行暂存的是访客系统安装的 Git。

五项耗时见 [2026-12-12 实测结果](results-2026-12-12.md)。[向量 I/O 专项](iov.md)对照了 Git、ripgrep 编译和 Codex 会话，按文件类型和请求大小统计缓冲区分配、复制量和耗时。

## 复跑

在 Alpine ARM64 测试根内安装工具，将本目录放在 `/opt/swipterm-bench`，然后运行以下命令。预取完成后可把同一测试根用于各个版本。需要另选工作目录时设置 `SWIPTERM_BENCH_DIR`。

```sh
apk add build-base git cmake ninja go rust cargo curl tar gzip time linux-headers
cd /opt/swipterm-bench
sh run.sh fetch
sh run.sh prefetch
sh run.sh lua
```

在宿主上运行以下命令即可对同一 fakefs 依次测量五项。每个构建都用独立的 iSH 进程启动该项测试。用不带 AOT 对象的 CLI 比较 JIT 和解释执行。

```sh
python3 benchmark/swipterm/compare.py --root /path/to/fakefs --output /tmp/ish-comparison \
    --binary baseline /path/to/old/ish jit --binary current /path/to/new/ish jit \
    --binary interpreter /path/to/new/ish interpreter
```

`--rounds 3` 可重复整组测试，每轮反转构建顺序。`--cases lua git` 可只跑指定项目。`runs.csv` 保存访客耗时、宿主总耗时、退出状态和日志名。同组有失败时，脚本会跑完其余项目并返回非零。只有命令和产物校验都成功，才会得到访客耗时。
