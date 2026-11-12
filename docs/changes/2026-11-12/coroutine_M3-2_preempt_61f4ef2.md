# 协程抢占公平性 M3-2 变更摘要

**提交**: `61f4ef2`（feat(coroutine): 实现 M3-2 抢占公平性…）
**日期**: 2026-11-12
**范围**: Go 式协程运行时（M3-2 抢占）+ M2-3/M2-4 收口 + 探针面板工具链

---

## 1. 高层摘要（TL;DR）

- 落地 **M3-2 抢占公平性**（裁决 D6=A / D7=10ms / D8=A）：`SIGVTALRM` + `ITIMER_VIRTUAL` 只置原子标志，编译器在 **17 处安全点**（函数入口 1 + 循环头 16）插入 `runtime.preemptCheck()`，命中即让出。
- **零开销门禁**：只有含 `go()` 的模块才插桩，非协程程序生成码与插桩前**逐字一致**（`diff` 为空）。
- 收口 **M2-3**（`by_id` 完成即摘除，修复表增长 + 旧 id 误等复用协程）与 **M2-4**（`go_wait_all(?float $seconds): bool`）。
- 工具链：探针面板扩至 **45 枚**并新增断言面校验；新增抢占开销基准（5 轮中位 **-2.49%**，门限 5%）。
- 验收：全量协程探针 **45/45**、G20 **7/7**（`--no-preempt` 对照组 6/6 证明探针敏感）、`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| AOT 生成码 | 仅 go 程序 | 非协程模块门禁关闭，`--dump-zig` 逐字不变 |
| 运行时 | 协程活跃期 | 首次 spawn arm 信号计时器，全部 worker 结束 disarm |
| 语义 | 新增抢占 | CPU 密集协程不再饿死他者；main 亦可被抢占让出 |
| API | 增量 | `go_wait_all` 新增 `?float $seconds` 与 bool 返回；旧调用零破坏 |
| 性能 | go 程序循环 | 每安全点 ~1 load + 分支；实测噪声内（-2.49%） |
| 平台 | darwin/linux | Windows 无 setitimer/SIGVTALRM，本批不覆盖 |

## 3. 核心变更

| 层 | 文件 | 变更 |
|---|---|---|
| 运行时 | `src/aot/concurrency_runtime.zig` | `preempt_pending`/`preempt_armed`、`preemptSignalHandler`、`preemptArm`/`preemptDisarm`、`preemptCheck`/`preemptPoint`；`spawn`/`onCoroutineFinished`/`deinit` 挂钩；`by_id.remove`（M2-3） |
| 模板 | `src/aot/runtime_lib_template.zig` | `pub inline fn preemptCheck()` 转调；`php_go_wait_all` 超时解析（M2-4） |
| 代码生成 | `src/aot/native_linker.zig` | `NativeLinkerConfig.preempt`、`moduleUsesCoroutines` 门禁、`preemptSafepointsEnabled`、17 处插桩 |
| 选项 | `src/aot/compiler.zig` / `multi_file_compiler.zig` / `src/main.zig` | `preempt` 贯通 + `--no-preempt` + help |
| 探针 | `co_accept20_preempt.php`（新）/ `co_accept14_sched.php` | G20 抢占 7 断言；G14 补 M2-3/M2-4 共 11 断言 |
| 工具 | `scripts/run_co_panel.sh`（新）/ `scripts/bench_preempt.sh`（新） | 45 枚面板 + 断言面校验；抢占开销门禁 |
| 文档 | 设计稿 / 变更摘要 / 工单 012 / 新工单 014 | M3-2 追记；§278/§280；§279 抽出独立工单 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TD
    subgraph CG[代码生成层 native_linker]
        A1[moduleUsesCoroutines 门禁] --> A2[函数入口 1 处插桩]
        A1 --> A3[循环头 16 处插桩]
        A4[--no-preempt] --> A1
    end
    subgraph RT[运行时 concurrency_runtime]
        B1[SIGVTALRM handler 置 preempt_pending] --> B2[preemptCheck]
        B2 --> B3{有 pending?}
        B3 -- 否 --> B4[继续执行]
        B3 -- 是 --> B5[yieldCurrent 排 ready 队尾]
    end
    A2 --> B2
    A3 --> B2
    A1 -. 非 go 模块 .-> C1[生成码零变化]
```

### 4.2 业务流程（公平性）

```mermaid
sequenceDiagram
    participant M as main
    participant S as 调度器
    participant W1 as cpu_spin
    participant W2 as ticker
    M->>S: go(cpu_spin) / go(ticker)
    S->>S: 首次 spawn：arm ITIMER_VIRTUAL 10ms
    S-->>W1: 运行 CPU 密集循环
    Note over W1: 每 10ms SIGVTALRM 置 pending
    W1->>S: 循环头 preemptCheck 命中 ⇒ yieldCurrent
    S-->>W2: ticker 获得时间片
    W2->>S: usleep(1ms) 让出
    S-->>W1: 继续 spin
```

### 4.3 执行流程（安全点）

```mermaid
flowchart LR
    E1[进入函数] --> E2[preemptCheck]
    E2 --> L1[循环头 preemptCheck]
    L1 --> L2[循环体]
    L2 --> L1
    L1 --> E3[函数返回]
```

## 5. 详细变更分析

| 模块层 | 文件 | 变更点 |
|---|---|---|
| 调度器 | `concurrency_runtime.zig` | 信号/计时器状态机；arm 点=`spawn`，disarm 点=最后一个 worker 结束或 `deinit`；`preemptPoint` 仅在有 worker 时让出 |
| 运行时模板 | `runtime_lib_template.zig` | `preemptCheck` 单行转调；`go_wait_all` 四路超时口径（null/负值无限、0 立即、正值毫秒向上取整、NaN→0） |
| 代码生成 | `native_linker.zig` | 模块扫描（`.go_spawn` / `go` / `php_go` / `php_go_builtin`）；4 类标签循环 + 嵌套 cond_br + 2 类状态机分派 + 9 个结构化发射器循环头 |
| CLI/选项 | `compiler.zig`、`multi_file_compiler.zig`、`main.zig` | `CompileOptions.preempt` → `NativeLinkerConfig.preempt`；`--no-preempt` |
| 验收 | `co_accept20_preempt.php` | a) 局部累加校验 b) 首跳/最大间隔 c) 三协程定长求和 d) main 自旋期 worker 可跑；`starved` 对照组 |
| 工具 | `scripts/*.sh` | 面板 45 枚、`ASSERT_FAIL` 断言面；开销基准双编译 5 轮中位 |

## 6. 影响与风险评估

- **是否破坏式**：否。非 go 程序生成码逐字不变；`go_wait_all` 旧调用零破坏；`co_accept14` 仅新增断言。
- **影响明细**：go 程序循环多 1 次 load+分支；状态机回退路径每基本块 1 次；信号仅在 CPU 时间消耗时到达。
- **特别注意**：
  - 用户程序若自用 `SIGVTALRM` 会冲突 ⇒ `--no-preempt`；
  - 仅安全点可抢占（长直线表达式/单次大 runtime 调用不可抢占，Go 同口径）；
  - Windows 不覆盖。
- **复测路径**：
  1. `./scripts/run_co_panel.sh`（45 枚，含 G20 抢占断言）；
  2. `./scripts/bench_preempt.sh --runs 5`（开销 ≤5%）；
  3. `--no-preempt` 编译 G20 后以 `starved` 运行（对照组应饿死）；
  4. 任意非 go 脚本 `--dump-zig` 对比插桩前（应逐字一致）。

## 7. 遗留问题 / 潜在问题

- **AOT-CODEGEN-014-A**：`$GLOBALS['x']++` 不回写（main/函数/协程均得 0，直接赋值正常）——既有缺陷，已独立立项。
- **AOT-CODEGEN-014-B**：`while` 内嵌 `for` 时外层累加器变 NULL——既有缺陷，已独立立项。
- M3-1 栈扩容、M3-3 多协程期 cycle-GC 未动（大改，另行立项）；L-2 x86_64-linux 实机验证仍受环境限制。
- `go_wait_all` 超时等待期间每轮 `armTimer` 会留下到期自然弹出的旧条目（仅空转唤醒）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P0 | 修 AOT-CODEGEN-014-A/B 两枚静默错值缺陷 | 正确性（面广） | 中 |
| P1 | 定期跑 45 枚面板 + 开销基准作为协程回归门 | 防退化 | 低 |
| P2 | 抢占时间片可配置化（若需更低延迟） | 调度精度 | 低 |
| P2 | 状态机分派循环的安全点做块计数降频（每 N 块一次） | 复杂函数性能 | 中 |
| P2 | M3-1 栈扩容评审（倍增拷栈 vs 分段） | 深递归协程 | 大 |
