# 向量 I/O 的中转复制

2026-12-13，Apple M1 Ultra，macOS 15.6.1，ARM64 客体，基线提交 `ed8e1f91` 加 `ISH_IOV_TRACE`。使用 PIC JIT，128 MiB 代码区、8 MiB 分区，首次和再次编译阈值分别为 8 和 64。[每轮分项数据](iov-2026-12-13.csv)覆盖从启动到客体 PID 1 退出的全部进程，包含准备和结果校验。计数会加锁，几项任务曾同时运行。测量用于判断复制开销的量级，不能据此比较构建速度或推断真机帧率。

## 结果

| 负载 | 轮数 | 每轮向量调用 | 每轮复制量 | 其中普通文件 | 载荷堆分配 | 普通文件复制累计耗时 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Git 暂存 | 2 | 8 | 176 B | 28 B | 0 | 未测出 |
| Codex 会话 | 3 | 407–435 | 340,107–341,802 B | 6,569–7,356 B | 9 | 1–4 µs |
| ripgrep 编译 | 1 | 579,572 | 1094.77 MiB | 669.77 MiB | 41,898 | 53.91 ms |

三项负载都没有为向量描述符分配堆内存。Codex 每轮通过套接字复制 323,485 字节，占 94.6%–95.1%，9 次载荷分配也全部来自套接字。三轮在所有类型上的复制累计耗时依次为 87、75 和 69 µs。每轮都有两次小管道写入失败，该组首次错误均为 `EPIPE`。总复制量比返回字节数分别多 256、256 和 79 字节。三轮都完成了会话恢复和结果校验。这些数据只覆盖模拟服务下的向量调用，无法代表真实长回复的终端渲染耗时。

ripgrep 的普通文件占全部向量复制量的 61.2%，占载荷分配的 27.7%（11,605 次）。管道复制 424.99 MiB，分配 30,293 次。整次宿主运行耗时 373.26 秒，所有类型的复制累计 107.66 ms。普通文件的 53.91 ms 相当于这段墙钟时间的 0.014%。多线程重叠和计时开销都包含在内，不能把这个比例当作去掉复制能获得的加速幅度。

## 是否让宿主直接读写客体内存

保留现有中转缓冲区。普通文件的复制在 Codex 和 Git 中很少。编译时虽然字节量大，计入查页和锁等待后，耗时仍然很小。直接交给宿主还有三处必须处理的约束。

- 目前 [user_read 和 user_write](../../kernel/user.c) 只在搬运数据时持有地址空间读锁。[解除映射](../../kernel/memory.c#L568-L622)可能释放最后一个引用。跨阻塞 I/O 借用裸指针可能访问已释放的内存，持锁等待则可能阻塞另一线程的 `munmap`。
- [写入客体页](../../kernel/memory.c#L1474-L1565)要处理 `fork` 后的写时复制和已翻译代码的失效。仅延长底层内存的生命周期无法保证这两点。
- 短读和 EOF 必须允许未使用的尾段不可访问。预先逐段请求可写页面可能提前报错，也可能白做写时复制。

本次验证了现有路径的耗时和这些边界行为，未实现直接读写客体页面的版本。

## 统计口径

[诊断代码](../../kernel/iov-trace.h)只在显式定义 `ISH_IOV_TRACE` 时编译。它记录 [fs.c](../../kernel/fs.c) 中成功导入向量并取得缓冲区的调用，按实际执行的 `readv`、`writev`、`preadv`、`pwritev` 分组。`preadv2` 和 `pwritev2` 按转交的路径计一次。不含普通 `read`、`write`、`sendmsg`、`recvmsg`、映射访问或文件系统内部复制。

- `kind` 区分使用宿主文件读写实现的普通文件、管道与 FIFO、套接字、终端、其他描述符以及未取得描述符的调用。分类使用当前调用的描述符，不额外查询文件属性。
- `max_bytes` 是请求大小分组的上界，依次为 0、256、4,096、16,384、65,536 和 2,147,479,552 字节。`calls` 是调用次数，`requested` 是按 Linux 单次上限截断后的总请求字节数。
- `copied` 是客体和连续缓冲区之间复制成功的载荷字节数。短读按实际读到的前缀计算。短写或写入失败前可能已复制全部输入。某次跨页复制中途出错时，无法得知该片段已复制多少，仅统计此前已完成的片段。`transferred` 汇总系统调用最终返回的正字节数。
- `segments` 是成功复制的非空片段数，`single` 是只复制了一个非空片段的调用次数。`vec_allocs` 统计超过 8 个描述符的堆分配次数，`buf_allocs` 统计载荷超过 4 KiB 的堆分配次数，两者独立。`errors` 统计最终返回负值的次数。日志中的 `IOV error` 单列该组首次失败的客体错误号。
- `copy_ns` 是每个非空片段调用 [user_read 或 user_write](../../kernel/user.c) 前后的单调时钟差之和。包括取锁、查页、写时复制、调度等待和计时开销，出错的片段也计时。排除宿主文件操作、分配和导入描述符。各线程的时间会重叠。此处宿主时钟读数按微秒变化，读数为零表示未测出差值。

## 复跑

按 [Swipterm 基准说明](README.md)准备已预取依赖的 `SW_ROOT`，按 [AOJIT 说明](../aojit/README.md)准备安装 Codex 和模拟服务的 `AOT_ROOT`。宿主需要 GNU coreutils 的 `gtimeout`。在仓库根目录执行下面的命令。Git 核对暂存树，ripgrep 从空目标目录编译并验证版本，Codex 0.177.3 使用本地模拟服务完成执行、修改项目、运行测试、滚动和恢复会话。

```sh
set -eu
meson setup build-iov -Djit=true --buildtype=release -Dwerror=true -Dc_args=-DISH_IOV_TRACE
ninja -C build-iov ish
export ISH_JIT=1 ISH_JIT_PIC=1 ISH_JIT_REGION_MB=128 ISH_JIT_ARENA_MB=8
export ISH_JIT_HOT=8 ISH_JIT_REHOT=64
out=$(mktemp -d)
for run in git-1 git-2 codex-1 codex-2 codex-3 ripgrep-1
do
    workload=${run%-*}
    round=${run#*-}
    log="$out/$run.log"
    if [ "$workload" = codex ]; then
        SCREEN_TIMEOUT=180 gtimeout 300 /usr/bin/time -p build-iov/ish -f "$AOT_ROOT" \
            /bin/sh /tmp/aojit/codex/codex_train.sh > "$log" 2>&1
        grep -F 'until:Review complete' "$log"
    else
        gtimeout 1700 /usr/bin/time -p build-iov/ish -f "$SW_ROOT" \
            /bin/sh /opt/swipterm-bench/run.sh "$workload" > "$log" 2>&1
        grep -F "RESULT $workload " "$log"
    fi
    grep -q '^IOV trace: op,' "$log"
    awk -v job="$workload" -v n="$round" '
        $1 == "IOV" && $2 == "trace:" {
            if (index($3, "op,") == 1) {
                if (job == "git" && n == 1) print "case,round," $3
            } else print job "," n "," $3
        }' "$log" >> "$out/iov.csv"
done
echo "$out/iov.csv"
```

[向量读写回归](../../tests/regress/regress_preadv2.c)在 4,096 字节和 8 个描述符的边界分别只跨过一条分配门槛，并检查短读、EOF、超过 4 GiB 的偏移和非阻塞短写。诊断构建中，三次管道读取共请求 96 字节，复制和返回均为 19 字节。两次大管道写入各复制 131,075 字节，非阻塞写入返回 65,536 字节，另一次写入在阻塞期间由读线程解除源映射，返回完整长度。具体短写长度取决于宿主管道容量。另用 `fork` 后的 `preadv` 验证子进程写入两页私有内存时父进程内容保持不变。

普通 JIT、无 JIT、AOT、带统计的 JIT 和带统计的无 JIT 均通过向量读写、进程 I/O 统计和管道回归。另在普通 JIT、无 JIT 和带统计的 JIT 上检查重映射、并发页表变化和 `fork`，合计 294 项断言通过。五种构建各重复 10 轮向量读写测试，均通过。带统计的两种构建都核对了分配边界与短读写计数。未打开统计的三个 CLI 均无统计符号。iOS ARM64 无签名归档通过。
