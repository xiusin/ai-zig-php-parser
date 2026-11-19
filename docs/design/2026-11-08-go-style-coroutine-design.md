# Go 式协程系统设计稿（仅设计，不含运行时代码）

- 日期：2026-11-08
- 依据：老铁永久裁决（工单 §272；AGENTS.md §七.1/§七.9）——「放弃 Fiber 和 yield，协程能力走 Go 风格（AOT 运行时自有调度栈）」
- 状态：**待老铁过目**；落地另开专项会话（避免与模板热区改动撞车）
- 参考资产：docs/knowledge/2026-07-18 索引 §4.8（`preemptive_scheduler`/`sync`/`select`/`io_integration`/`vm_scheduler_integration`——旧 types.Value 体系，**只可参考不可直接搬**）；AOT 现存资产见 §2

---

## 1. 目标与边界

| 项 | 口径 |
|---|---|
| 语义模型 | **Go 式**：go 式 spawn、channel（阻塞式 send/recv、容量、close）、共享内存、协作让出（M1）→ 定时抢占（M3） |
| 明确不做 | PHP Fiber 类、yield/yield from 语法（永久排除，AGENTS.md §七.1）；不与 PHP Fiber API 兼容 |
| 调用面 | **复用现存 PHP 面**（`go()`/`go_join()`/`go_wait_all()`/`Channel` 类——已全部存在且与 PHP 内建零冲突，见 §2）；新增面必须过「PHP 内建名冲突检查」 |
| 线程模型 | M1：**N:1 单 OS 线程协作式**（零数据竞争面，与 PHP 单线程语义天然兼容）；M3：可选 M:N 工作线程池（以全局态审计为放行闸） |

## 2. 现存资产盘点（不得重复造轮子）

| 资产 | 现状 | 设计处置 |
|---|---|---|
| `go($callable, ...$args): int` | PHP 面已在（php_go :47343）→ 调度器**存根**（spawn 入队永不执行） | 面保留；核心换真调度 |
| `go_join(?int)` / `go_wait_all(?float $seconds = null): bool` | 已在（:47369/:47377）→ 存根 drain 假返回 | 面保留；换真 join；**M2-4 已补超时面（2026-11-10）**：省略/null/负值 ⇒ 无限等，0 ⇒ 立即检查，>0 ⇒ 至多等该秒数（超时 false） |
| `Channel` 类（`new Channel(cap)` + send/recv/close/trySend/tryRecv/len/isClosed/getCapacity） | 已在（channel_new :47636；承载=对象 `_ptr` 属性指向 `concurrency.Channel(Value)`） | 面保留；缓冲语义换**阻塞式**（现存根 send 永不阻塞、recv 空即错） |
| `src/aot/concurrency_runtime.zig`（217 行） | 全存根（Scheduler.spawn 仅入队、join 空、selectChannels 恒返回 0） | **整体替换**为本设计的调度器 |
| IR 算子 | `go_spawn`/`channel_new`/`channel_send`/`channel_recv`/`channel_close`/`select_`/`await_`/`yield_val`/`yield_from` 已在 IR/nlk 接线 | `go_spawn`/channel 系保留；`select_`/`await_`/`yield_*` 随 M2/M3 逐枚启用或注销 |
| 知识库索引 §4.8 五枚 | 旧 types.Value 体系 | 设计参考：preemptive_scheduler（时间片）、io_integration（NetPoller）、select（多路）、sync（WaitGroup 语义） |

## 3. 运行时架构

```mermaid
flowchart TD
    subgraph PHP面
        A["go(callable, args...)"] --> B["php_go → Scheduler.spawn"]
        C["ch->send/recv"] --> D["Channel(Value) 阻塞语义"]
        E["go_join / go_wait_all"] --> B
    end
    subgraph 调度器["Scheduler（N:1，单 OS 线程）"]
        F["ready 队列（FIFO）"] --> G["run 循环：取协程→切入"]
        H["blocked 集（channel/timer/join 等待）"] -->|就绪| F
        G -->|让出/阻塞/结束| H
    end
    subgraph 协程体["Coroutine Control Block（每协程）"]
        I["机器上下文 x19-x28/fp/sp/pc"]
        J["独立栈（M1 定长 64KB + 保护页）"]
        K["PHP 全局态快照<br/>异常旗/抑制深度/作用域/调用栈链/src位置/q4 FIFO"]
        L["状态 ready/running/blocked/done + join 等待者"]
    end
    G <-->|go_ctx_switch| I
```

### 3.1 栈切换落地（Zig）

- **首选：手写 aarch64/x86_64 上下文切换**（约 60 行内联汇编，零依赖、~20ns）：
  - `Context = extern struct { callee-saved regs…, fp, sp, pc }`；`go_ctx_switch(save: *Context, restore: *Context) void`
  - 入口跳板 `go_ctx_trampoline`：从 Context 取 callable+args → 调用协程体 → 返回时置 `done`、唤醒 join 等待者、**切回调度器**（跳板自身永不 return）
  - 平台矩阵：`aarch64-macos`、`aarch64-linux`、`x86_64-linux` 三份 asm；`x86_64-macos` 不做（开发机 aarch64 优先）
- **备选：ucontext**（makecontext/swapcontext）：M1 原型期可用（macOS 仍可用，~200ns），正式路径走汇编；comptime 开关 `coroutine_backend = .asm | .ucontext`
- **栈分配**：`mmap` 64KB + 末尾 1 页 `mprotect(PROT_NONE)` 保护页（越界即 SIGSEGV→可读致命错）；M3 换「水位标记 + 倍增扩容（拷栈）或分段栈」决策点见 §6
- **禁止**依赖 Zig 的 async/await（与本设计无关，且会引入第二套调度）

### 3.2 调度器（M1：N:1 协作式）

- 单 OS 线程；`ready` FIFO；让出点仅：**channel send（满）/recv（空）、go_join、go_wait_all、sleep/usleep、go_select**——普通函数调用**不**让出（协作式，避免无处不在的重入）
- `Scheduler.run`：主协程（main）也是一枚协程；`go()` 首次调用时把 main 注册为 #0 并启动 run 循环；进程退出前 `waitAll` 未完成 ⇒ 报错并列出未结束协程 id（Go 的 "all goroutines are asleep - deadlock!" 对应物：ready 空 ∧ blocked 非空 ⇒ **死锁检测致命错**）
- 死锁检测：ready 空 ∧（blocked 全在等 channel/join/timer 且无 timer 将醒）⇒ `Fatal error: all coroutines are asleep - deadlock!`（逐字风格对齐 Go）
- 公平性（M1）：FIFO + 让出点即调度；CPU 密集协程会饿死他者——**M1 接受并在文档标注**，M3 上定时抢占

### 3.3 Channel 语义（Go 对齐）

- 容量 cap≥0（cap=0 无缓冲：send 必等 recv 对接）；send 满⇒阻塞让出；recv 空⇒阻塞让出；close 后 send⇒**可捕获 Error**「send on closed channel」；recv 自 closed⇒立即返回 null（PHP 无 ok-idiom，返 null；`isClosed()` 可判）
- 语义与 PHP 既有面差异**只修存根错**（recv 空返 null 已在存根口径内，close 后 recv 仍可取完残余再返 null——Go 口径）

### 3.4 全局态边界（每协程快照 vs 共享）

| 全局态 | 处置 | 理由 |
|---|---|---|
| `current_exception`/`has_exception`/`last_throw_frame` | **每协程私有**（切换时 save/restore） | 异常是控制流，跨协程串旗会错路由 catch |
| 错误抑制栈（`@` 深度） | 每协程私有 | 同上 |
| 作用域/called class（ExecutionContext） | 每协程私有（存根已有该结构） | 协程体可能是任意类方法 |
| `src_file`/`src_line`、调用实参链、q4_undef FIFO、P2-3 missing 态 | 每协程私有 | 诊断归属 |
| profiler/flamegraph 栈 | M1 仅采 main；协程帧挂 `coroutine#N` 伪帧（M3 再全量） | 防跨协程栈错位 |
| `runtime_allocator`（GPA）、class_registry、内建形参表 | **全局共享**（N:1 无竞争；M3 需审计加锁） | Go 共享内存模型 |
| 对象 id 计数器/空闲栈 | 全局共享（已 atomic） | — |
| RC 与 cycle-GC | **共享堆，RC 即活证**；挂起协程栈上的 alloca 槽值由 RC 钉活，无泄漏；cycle-GC 的 root 集 M1 只扫 main 栈，**多协程活跃期禁用 cycle 收集**（文档标注；M3 扩展 root 到各协程栈） | 防 GC 误扫/漏扫 |
| fiber 化 IO | M1：channel/timer 之外**一律真阻塞**（含文件/网络 IO——文档标注）；M2：kqueue NetPoller（参考 io_integration.zig） | 边界清晰；**M2-2 已落地 poll(2) NetPoller（2026-11-09）**：流族读写/echo 在协程活跃期让出 |

### 3.5 异常语义（Go 对齐 + PHP 可读）

- 协程内**未捕获异常**（逃逸出协程体）：Go 口径=整个程序致命错——`Fatal error: uncaught {Class}: {msg} in coroutine #{id}` + 协程内栈帧（§七.5 行号豁免适用）+ exit 255
- `go_join` **不**传播对端异常（M1 与 Go 一致）；M2 增设可选 `go_join_error($id): ?Throwable` 面（不破坏 M1 口径）
  - **M2-1 已实现（2026-11-09）**：`go_join_error(?int $id): ?Throwable`——等待目标结束并**收取**其未捕获 Throwable（取后清除，二次调用返 null）；正常结束/未知 id ⇒ null。
  - 实现口径：协程异常总是先捕获记录；D1=A 前移到**同步点门禁**——`go_join($id)`、`go_wait_all()`、进程收尾三处，未被 `go_join_error` 收取的异常按原文案致命（rc=255）。非 PHP 错误（OOM 等）仍立即致命。
- 协程体内的 try/catch/finally 全在协程栈内自洽（既有异常机制零改动——只是栈换了）

### 3.6 PHP 调用面与命名冲突

| 面 | 冲突检查 | 结论 |
|---|---|---|
| `go()`/`go_join()`/`go_wait_all()` | PHP 无内建同名函数 | 安全（已在线） |
| `Channel` 类 | PHP 无内建同名类 | 安全（已在线） |
| M2 候选：`go_select(array $cases, ?float $timeout): ?int`、`go_sleep(float $seconds)`、`go_join_error($id)` | PHP 无 `go_*` 内建族 | 安全；**`sleep()`/`usleep()` 不改语义**（协程内自动让出、main 内真阻塞——面不变，行为分派在运行时按「当前是否在协程内」分流） |
| 禁止占用 | `Fiber`、`Generator`、`select()`（无内建但易误读）、`async()`/`await()`（PHP 生态关键字联想） | 面命名一律 `go*` 前缀 + `Channel` 类 |

## 4. 与编译器（IR/nlk）的接线

- M1 **零编译器改动**：`go()` 等走既有 builtin 通道（php_go 已在）；channel_* 的 IR 算子已在 nlk 发射（:28718 区）；M1 仅需 runtime 层换核
- M2 启用 `select_` 算子（现 handleUnsupportedOp）+ `go_select` builtin
- 生成码让出点插桩**不需要**（协作点全在运行时函数内）

## 5. 里程碑切分与验收探针

### M1 最小可跑（N:1 协作栈式）

- 内容：asm 上下文切换 + 定长栈 + ready/blocked 队列 + channel 阻塞语义 + go/go_join/go_wait_all 换真 + 每协程全局态快照 + 死锁检测 + 未捕获异常致命形
- 验收探针（每枚≤10s，PHP 侧无法用解释器对参 ⇒ 以**断言式探针**自验）：
  1. `co_pingpong.php`：2 协程经 2 channel 往返 1000 次，终值断言
  2. `co_fanin.php`：8 生产者→1 channel→消费者求和，断言总数与无丢失
  3. `co_join_order.php`：spawn 3 枚不同时长协程，按 id join，断言完成顺序与 join 返回时机
  4. `co_deadlock.php`：单协程自发自收无缓冲 channel ⇒ 断言死锁致命错文案
  5. `co_uncaught.php`：协程内 throw 未捕获 ⇒ 断言致命错形态 rc=255
  6. `co_isolation.php`：协程内 `throw`+自捕获、异常旗/抑制深度/`$this` 作用域与 main 互不串扰
  7. 回归：720 里程碑 + 31 探针面板 + 事故五族 + `zig build test`（防运行时热区漂移）

### M2 阻塞让出面（sleep/select/IO）

- 内容：timer 堆（sleep/usleep 在协程内让出）；`go_select`（多 channel 就绪多路 + timeout，参考 select.zig）；`go_join_error`；stream/socket IO 经 kqueue 挂 NetPoller（参考 io_integration.zig）非阻塞让出
- 探针：`co_sleep_interleave.php`（两协程异速 sleep 输出交错断言）、`co_select.php`（就绪随机性归一化断言）、`co_io_echo.php`（socket pair 双协程 echo）
- **实施追记（2026-11-09，M2-2）**：NetPoller **落地为 poll(2) 便携实现**（darwin/linux 同一路径，免 kqueue/epoll 双实现分叉）。
  - 调度器空转改为 `poll(fds, timeout)`：fd 就绪与最近定时器截止统一等待；HUP/ERR/NVAL 按就绪唤醒（由 syscall 自报 0/错误）。
  - 流族出入口：新增 `concurrency.waitFd(fd, IO_READABLE|IO_WRITABLE)`；模板侧按资源 fd 分类——
    普通文件恒就绪（零 poll）、管道/终端/stdio 先 poll 再 syscall、socket 对 `O_NONBLOCK` 先试写读 EAGAIN 再让出。
  - `fileWriteAll`（echo/stdout）在协程活跃期分块 + POLLOUT 让出（stdout 背压不再卡死调度器）；无协程程序保持原一次 write。
  - 新增 PHP 面 `stream_socket_pair($domain,$type,$protocol)`（socketpair(2) + 流资源包装；meta 对齐 PHP 8.5.8：
    `generic_socket`/`r+`/`seekable=false`，7 键无 wrapper_type/uri）作为协程 IO 的标准探针通道。
  - 探针落地为 [co_accept19_io_echo.php](../../co_accept19_io_echo.php)：资源/meta 形状、短读 EOF 口径、双协程 echo、
    定时器与 IO 混排、对端关闭边界、多协程并发写、跨协程分片写拼行、协程内普通文件 IO、stream_set_timeout 全口径、
    stream_set_blocking 非阻塞口径（83 断言）。
  - **M2-2-b 已落地（2026-11-09）**：`stream_set_timeout` 对 socket 流建模——读超时经 NetPoller 截止（与定时器共用 poll 超时）：
    fread/fscanf/fgetcsv/stream_get_line 超时 ⇒ false；fgets ⇒ 已读部分；stream_get_contents ⇒ 已收内容；fpassthru ⇒ -1；
    meta `timed_out` 置位、成功读（含 EOF 0 字节）复位；`(0,0)` ⇒ 非阻塞读（空串、timed_out 不置位）；负值 ⇒ 无限等；
    socket 流默认 60000ms（PHP `default_socket_timeout` 默认值）。普通文件/php://memory/input 仍恒 false（PHP 实测）。
  - **M2-2-c 已落地（2026-11-10）**：`stream_set_blocking($sock, false)` 复用非阻塞口径（与 `(0,0)` 同一实现）：
    读侧 poll(0)/试读，无数据置 `would_block`（不算 EOF、不置 timed_out）——fread/stream_get_contents ⇒ ""，
    fgets/fgetc/fscanf/fgetcsv/stream_get_line ⇒ false，fpassthru ⇒ 已转发字节数（0）；写侧单次试写，EAGAIN ⇒ 0、部分写 ⇒ 实际字节数。
    socket 的 fd 保持 O_NONBLOCK（NetPoller 承载），阻塞/非阻塞由资源标志逻辑分流；普通文件恒就绪语义不变。
    已知边界：非阻塞 `stream_get_line` 未命中断言分隔符时 PHP 靠用户态缓冲返 false（下次调用续读），AOT 无用户态缓冲 ⇒ 返回已读部分（不丢数据）。
  - **M2-2-h 已落地（2026-11-10）**：流层**用户态读缓冲**（仅管道/终端/socket；普通文件直读以保 ftell/fseek 语义）。
    已读入未消费区间 `read_buf[read_pos..]`，作用三处：
    1) 非阻塞 `stream_get_line` 未命中分隔符 ⇒ 已读字节（含部分匹配前缀）放回缓冲、返回 false，下次调用续读拼接（PHP 口径，**撤销上条「返回已读部分」的边界**）；
    2) `fscanf` 未消耗后缀回推缓冲（不可 seek 流不再丢数据，PHP 因 seek 失败会丢）；
    3) `fgets`/`fgetc`/`csv` 由「每字节一次 syscall」降为「每 8KB 一次」。
    meta `unread_bytes` 如实报缓冲未读量（PHP 同口径：回推后 3、消费后 0）。
    回推安全阀：单次 > 8MB 不回推（与 PHP seek 失败丢数据同径，防内存爆）。
  - **M2-2-h 缓冲结构基线（2026-11-10，实测后定）**：`appendSlice` + `read_pos` 游标 **0.33 ns/B**，固定 8KB ring **0.66 ns/B**（64MB 逐字节消费、两遍交叉、等量 8KB 填充 memcpy）；realloc 只在首次发生（消费完 `clearRetainingCapacity` 保容量），8KB 填充 memcpy 摊薄 ≈0.02 ns/B。ring 无收益且回推前缀需额外环绕处理 ⇒ **维持 appendSlice，不引入 ring**。
  - **M2-3 已落地（2026-11-10）**：`by_id` 生命周期收口——协程结束即摘除映射（此前只入 free_list 不摘表 ⇒ 表随 spawn 单调增长，且**结构复用后 `go_join(旧 id)` 会命中复用者、误等新协程**）。`join` 对「已完成/未知 id」统一为立即返回；id 计数器保持单调不回卷（避免旧 id 与后续 spawn 撞号）。
  - **M2-4 已落地（2026-11-10）**：`go_wait_all(?float $seconds = null): bool`——实参此前被整体忽略。口径：省略/null/负值 ⇒ 无限等（原行为）；0 ⇒ 不阻塞立即检查；>0 ⇒ 至多等该秒数（毫秒向上取整，超时返 false，全部结束返 true）。既有调用点均无视返回值 ⇒ 零破坏。
  - 未纳入本批：FIFO 的阻塞 open 不在让出范围（open 本身不 fiber 化）。

### M3 栈与调度

- 内容：栈水位上报 + 扩容策略（倍增拷栈 vs 分段——**评审时二选一**）；可选 M:N 工作线程池（构建旗 `-Dcoroutine_mt`，放行闸=全局态审计表逐项加锁：class_registry/profiler/allocator）；定时抢占（setitimer 10ms → 安全点让出，参考 preemptive_scheduler.zig；安全点=函数入口与循环回边插桩——编译器侧改动，单独评审）
- 探针：`co_deep_recursion.php`（协程内 10 万帧递归，栈扩容成活）、`co_spawn_100k.php`（10 万协程创建/回收速率基线）、`co_fairness.php`（CPU 密集协程在抢占开启前后对他者的饿死对比）

#### M3-2 抢占公平性（2026-11-11 已裁决并落地：D6=A / D7=10ms / D8=ITIMER_VIRTUAL）

**目标**：CPU 密集协程不再饿死他者。验收口径：任一就绪协程的最坏等待 ≤ **2×时间片**，探针留 10× 余量（时间片 10ms ⇒ ticker 最大间隔 ≤100ms）。

**选型**

| 方案 | 机制 | 结论 |
|---|---|---|
| **A 信号标记 + 安全点让出（推荐）** | `SIGVTALRM`（`ITIMER_VIRTUAL` 10ms）handler **只置 volatile 标志**；编译器在函数入口/循环头插 `runtime.preemptCheck()`；命中 ⇒ `yieldCurrent()` 排 ready 队尾 | **采纳** |
| B 信号内直接切栈（Go async preempt） | handler 捕获任意 PC 上下文并切调度器 | 否：需手写 sigreturn 跳板 + 任意点 RC/GC 正确性证明，风险与收益不匹配 |
| C 纯时间戳轮询（无信号） | 每 N 次回边 `clock_gettime` 比较 | 否：单次 ~20–30ns，是 A 的 10–20 倍；N 放大则延迟不可控 |

**运行时（concurrency_runtime.zig）**

- `preempt_pending: i32`（`@atomicLoad/@atomicRmw(.monotonic)`）；handler 仅 `@atomicStore(1)`（async-signal-safe）。
- `sigaction(SIGVTALRM, handler, flags = SA_RESTART)`；syscall 自动续跑，避免 EINTR 扩散。
- `setitimer(ITIMER_VIRTUAL, 10ms/10ms)`：首次 `spawn` arm；`worker_alive == 0` disarm（同时清 pending）。
- `pub inline fn preemptCheck()`：comptime `enabled` 关 ⇒ 空函数；否则一次 relaxed load + 极不常跳分支。
- 命中路径 `preemptPoint()`：清 pending ⇒ `scheduler.running ∧ worker_alive > 0` 时 `yieldCurrent()`（FIFO 队尾；main 同样可让）。
- 防御：`q4ReadFh` 的 `.nonblocking` 分支补 `error.Interrupted => continue`（当前未覆盖；`std.posix.poll` 内部已续等 EINTR）。

**代码生成（native_linker.zig）**

- **模块级门禁**：IR 含 `.go_spawn` 或调用 `php_go/php_go_builtin` 才插桩 ⇒ 非协程程序生成码**逐字不变（零开销）**。
- 插桩点 6 处：函数入口 1 处（`generateFunction` 签名行后，含 `__fn_*`/`__gen_body_*`/`__main__`）+ 循环头 5 处（`__for_N`/`__foreach_N`/`__while_N`/`__do_while_N` 的 `: while (true) {` 之后 + 嵌套无标签 `while (true)`）。
- 开关：`NativeLinkerConfig.preempt: bool = true` + CLI `--no-preempt`。

**成本（预估 → 待实测）**

- 每安全点 ≈ 1 次 relaxed load + 1 个可预测分支（~1–2 cycles）；2000 万次算术循环预计 **+1–3%**。
- 验收门限：**≤5%**（`scripts/bench_preempt.sh`：同脚本双编译 `--no-preempt`/默认，5 次取中位）。
- 非 go 程序：0。

**语义边界**

- 仅在安全点让出（函数入口/循环头）；长直线表达式、单次大 runtime 调用不可抢占（与 Go 安全点语义一致）。
- 让出复用现有协作让出路径（state hooks 快照/恢复；RC 局部值在协程栈上），无新生命周期假设。
- main 也可被抢占让出（否则 main 自旋仍会饿死 worker）。

**验收**

- 新增 `co_accept20_preempt.php`：a) spinner（≥1.5s CPU）+ ticker(1ms)，ticker 最大间隔 ≤100ms；b) 双方工作结果校验无丢/无乱；c) 双层嵌套循环可抢占；d) main 自旋时 worker ticker 仍可跑；e) 关闭项二进制可编可跑（对照组）。
- 对照：`--no-preempt` 同脚本 ticker 间隔 ≥1s ⇒ 证明探针能捕获饿死。
- 回归：44 探针 + `zig build test` + 720 语料（非 go 程序码不变，应零漂移）。

**风险与对策**

| 风险 | 对策 |
|---|---|
| 信号打断 syscall | `SA_RESTART`（自动续跑）；`std.posix.poll`/`read` 在 0.17 内部已续等 EINTR；写路径 `q4WriteFd` 自有 `Interrupted => continue` |
| 用户程序自用 SIGVTALRM | AOT 无 pcntl；撞用即 `--no-preempt` 关闭 |
| 让出时持 runtime 内部锁 | 安全点只插在生成码（runtime 函数不插桩），runtime 临界区不可抢占 |
| 抢占点扰动 Zig 寄存器分配 | 仅 go 程序插桩；门限 ≤5%，超限回退 `--no-preempt` |
| 平台差异 | setitimer/SIGVTALRM 在 darwin/linux 均可用；Windows 本批不支持 |

**实施追记（2026-11-11，老铁裁决 D6=A / D7=10ms / D8=A 后落地）**

- 运行时（`concurrency_runtime.zig`）：`preempt_pending`（i32，monotonic 原子）+ SIGVTALRM handler 只置位；首次 `spawn` arm、`worker_alive==0` disarm；`preemptCheck()` 热路径 1 次 atomic load + 可预测分支；`SA.RESTART` 下 syscall 自动续跑（`std.posix.read` 0.17 内部亦已续等 EINTR，无需额外分支）。
- 代码生成（`native_linker.zig`）：模块级门禁 `moduleUsesCoroutines`（`.go_spawn` 或 `go/php_go/php_go_builtin` 调用）；插桩点 **17 处**——函数入口 1 + 标签循环 4（`__for_`/`__foreach_`/`__while_`/`__do_while_`）+ 嵌套 cond_br 循环 1 + 状态机分派循环 2 + 结构化/遗留循环发射器 9；`--no-preempt` 关闭。
- 零开销证明：非 go 程序 `--dump-zig` 与插桩前**逐字一致**（`diff` 为空）。
- 实测：`co_accept20_preempt.php` 7/7 PASS（ticker 首跳 ≤0.15s、最大间隔 ≤0.1s、三协程定长求和无损、main 自旋期 worker 可跑）；`--no-preempt` 对照组 ticker 首跳 ≥0.5s（证明探针敏感）。
- 开销：`scripts/bench_preempt.sh` 5 轮中位 **-2.49%**（2000 万次算术循环；在噪声内，门限 ≤5%）。
- 过程中发现两枚**既有**（与本批无关、`--no-preempt` 下同样复现）codegen 缺陷：`$GLOBALS['x']++` 不回写、`while` 内嵌 `for` 的外层累加器变 NULL——已登记工单 §279 待裁决。

#### M3-1 / M3-3 技术测绘与落地（2026-11-12 已裁决：D9=A / D10=A）

**M3-1 栈扩容**

事实（代码测绘）：
- 现状：`STACK_SIZE = 256KB` + 低址 1 保护页；AOT 每帧约 2KB ⇒ 约 120 层；越界由 guard SIGSEGV 转可读 fatal（含协程 id）。
- **倍增拷栈不可行**：生成码的 by-ref 形参/`&$var` 在调用期把原始 `*Value`（指向**调用者栈槽**）存进被调者栈帧；拷栈时无法枚举并修正这些裸栈指针（Zig 无栈图）。`make_ref` 只是把栈槽内容改成指向堆 cell 的 Ref，并不消除调用期的临时栈指针。
- **分段栈（Go pre-1.3）**：需在每个生成函数序言插栈检查 + morestack 跳板 + 返回地址重写；与 Zig 帧布局/尾调用耦合，需汇编级验证，工作量大。
- **静态预留放大**：`mmap` 按需驻留，RSS 只计触碰页。256KB→1MB 虚拟占用 ×4（1 万协程 ≈10GB 虚拟，RSS 基本不变），可容纳 ~500 层。
- 设计稿要求的「栈水位上报」可低成本落地：`machineCtxSwitch` 保存 SP 时记录 `usable_top - sp` 峰值（每协程 1 个 usize，切换时 1 次比较）。

建议（D9）：
- **A（推荐）**：静态预留 1MB + 栈水位上报 + 可配置（编译期常量）；溢出仍 fatal 并附水位提示；>500 层需求出现后再评审分段栈。
- B：分段栈（大工程、汇编跳板、全函数序言插桩）。
- C：维持 256KB，仅补水位上报与文档。

**M3-3 多协程期 cycle-GC**

事实（代码测绘）：
- GC 是 **trial-deletion**（`cycle_roots` 候选集：MarkGray → Scan → CollectWhite），**不扫描栈 roots**；栈上引用通过 ref_count 计入，理论前提是「每个栈引用都已 retain」。
- 当前仅 2 处门禁：自动触发（`gcMaybeCollect`）与显式 `gc_collect_cycles`，均以 `multiActive()`（`worker_alive > 0`）整体停用。
- 风险：若生成码存在「借用未 retain」的栈引用，CollectWhite 会提前释放（UAF）；Ref cell / by-ref 实参生命周期需专项审计。

建议（D10）：
- **A（推荐）**：先补「GC 期跨协程挂起引用」压力探针（worker 挂起且持有环时由 main 强制 `gc_collect_cycles`），确认无 UAF/无泄漏后移除 2 处门禁；保留开关可回退。
- B：维持 D4=A（禁用），仅登记为已知限制。

**L-2 平台验证**：x86_64-linux 需实机跑面板（环境限制，未纳入本轮）。
**L-2 进展（2026-11-19，`1d3c9e4`）**：已接入 CI `ubuntu-22.04` job（`linux-coroutine-smoke`）——
apt 装 `libpcre2-dev`/`pkg-config` → `zig build` → 协程冒烟 20 枚；x86_64-linux 命中
**asm 后端**（`asm_supported` 矩阵），覆盖 mmap 保护页、`sigfault.addr`、poll(2) 与抢占信号。
`build.zig` 的 `/opt/homebrew/lib` 改为仅 macOS 目标追加（Linux 走系统库路径）。
实际读数以首次 CI run 为准；本地 macOS 侧构建/单测/抽样探针已验证不受影响。

**实施追记（2026-11-12）**

- **M3-1（D9=A）**：`STACK_SIZE` 256KB→**1MB**（≈500 层）；新增 `Coroutine.stack_peak`，在 `parkToDispatcher` 恢复后用保存的 SP 计算 `usable_top - sp` 取峰值（仅 asm 后端；ucontext 不采集）；保护页 fatal 文案改为 `peak_suspend=XKB / stack=1024KB`。
  验证：`co_accept22a_deep_ok.php` 协程内 `deep(400)` 成功（256KB 时 ~120 层即崩）、main `deep(200)` 成功；`co_accept22b_overflow.php` 2000 层触发 guard，rc=255 且文案含 `stack=1024KB`。
- **M3-3（D10=A）**：移除 `gcMaybeCollect` 与 `gcCollectCycles` 两处 `multiActive()` 门禁；`multiActive()` 保留作调度观测。
  验证：`co_accept23_gc_multi.php` 5/5——挂起 worker 持环时 main 强制 GC 不误收、环脱链后 `collected>0`、协程内自调用 GC 不崩、2 万次环分配/释放触发自动 GC 阈值不崩。
  回退：若未来引入「借用未 retain」的栈引用，恢复两处门禁即可。
- **M3-1 后续增强（2026-11-12 续）**：水位接入调试输出——环境变量 `Q4_STACK_DEBUG=1`（或 `true`）时，协程收尾向 stderr 打印 `[q4-stack] coro #<id>[ (main)] peak=<X>KB / stack=<Y>KB`；环境探测结果缓存于 `stack_debug_state`（0=未探测 / 1=开 / 2=关），默认路径仅一次分支，无输出开销。
- **M3-3 压力补强（2026-11-12 续）**：新增 `co_accept24_gc_stress.php`——4 worker × 50 轮 × 500 个自引用环（每 worker 25,000 个环），main 20 轮 `usleep(2ms)` + 强制 `gc_collect_cycles()`；断言各 worker 求和精确（6,237,500 = 50×499×250）且 `$forced>0`。实测 `ok a.sums_exact` / `ok b.forced_collected` / rc=0。
- **分段栈评审结论（2026-11-12，Q4 建议项）**：**暂不实施**。触发条件：出现 >500 层真实 PHP 调用深度需求（1MB ÷ ~2KB/帧）。实施要点留档：① 生成函数序言插「栈余量检查」（`sp - usable_base < 阈值` ⇒ morestack）；② morestack 需保留已入栈局部值的搬迁语义（帧内偏移不可全部静态重写）；③ by-ref 原始栈指针（`&$x` / by-ref 实参）会跨栈段悬空——须先把「调用期裸栈指针」改为堆 cell 或引入栈图，否则与倍增拷栈同因否决；④ 与 M3-2 抢占安全点共存需复核（morestack 分支亦是安全点候选）。


## 6. 待评审决策点（交给老铁拍板）

| # | 决策点 | 备选 | 倾向 |
|---|---|---|---|
| D1 | 协程内未捕获异常 | A 整程序致命（Go 原教旨）/ B join 可收 | M1 取 A；M2 加 B 可选面（**M2-1 已实现 `go_join_error`，2026-11-09**） |
| D2 | M3 栈扩容 | A 倍增拷栈（实现重）/ B 分段栈（遍历重）/ C 提上限 1MB 不扩容 | 倾向 C→A |
| D3 | M:N 线程池 | A 永不做（N:1 终态）/ B 构建旗可选 | 倾向 B 但默认关 |
| D4 | cycle-GC | A 多协程期禁用（M1）/ B root 扩展每协程栈（M3） | A→B |
| D5 | `sleep()` 在协程内自动让出 | A 自动分流 / B 新增 `go_sleep` 显式面 | 倾向 A（面零增） |
| D6 | M3-2 抢占默认开关 | A 默认开（仅 go 程序插桩，带 `--no-preempt` 逃生口）/ B 默认关（需 `--preempt` 显式开） | 倾向 A（Go 式默认公平） |
| D7 | M3-2 时间片 | 10ms（Go 同值）/ 5ms / 20ms | 倾向 10ms |
| D8 | M3-2 计时器 | A `ITIMER_VIRTUAL`（CPU 时间，只计用户态运算）/ B `ITIMER_REAL`（墙钟） | 倾向 A（不打断阻塞等待，信号只在跑代码时来） |

> **实施修订（2026-11-09，G-2）**：D5=A 落地时 main 侧走「真阻塞」，实测 `go('w'); usleep(100ms);`
> 期间就绪 worker 一步不跑（违背 Go 式直觉，且 `go` 后直接 sleep 的用法会饿死 worker）。
> 现统一为：`sleep()/usleep()` 一律经 `concurrency.sleepNs`——协程内挂定时器让出；main 侧
> 同样挂定时器让出（睡眠窗口内调度 worker）；调度器不存在（从未 `go()`）时内部退化为
> `nanosleep`，墙钟语义不变。PHP 调用面零变化。
> **老铁 2026-11-09 已追认本修订为正式口径**（D-5 裁决）。

## 7. 风险与回退

- **asm 切换正确性**：寄存器保存不全 ⇒ 间歇性寄存器污染——M1 用「全 callee-saved + 探针矩阵 + 长随机交错压测」兜底；ucontext 备份路径保编译期可切
- **栈保护页误判**：生成码深度递归 PHP 函数在 64KB 内爆栈 ⇒ 保护页转可读致命错（不误判合法程序）；M3 根治
- **回退**：`go*` 面保留存根语义构建旗 `-Dcoroutine=off`（M1 起即提供），任一里程碑不过可整体退回存根
