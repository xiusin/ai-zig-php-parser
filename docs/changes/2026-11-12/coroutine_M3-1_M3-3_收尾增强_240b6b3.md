# 协程 M3-1/M3-3 收尾增强（水位调试输出 + GC 压力探针 G24）变更摘要

**提交**: `240b6b3`（feat(coroutine): 栈水位接入 Q4_STACK_DEBUG 调试输出并补 GC 压力探针 G24）
**日期**: 2026-11-12
**范围**: 协程栈水位可观测性 + cycle-GC 多协程压力门禁 + 面板扩至 50 枚 + 分段栈评审结论

---

## 1. 高层摘要（TL;DR）

- **栈水位调试输出**：`Q4_STACK_DEBUG=1`（或 `true`）时，协程收尾向 stderr 打印 `[q4-stack] coro #<id>[ (main)] peak=<X>KB / stack=<Y>KB`；环境探测结果缓存（`stack_debug_state` 0/1/2），默认路径仅一次状态分支、零输出。
- **GC+协程压力探针 G24**（`co_accept24_gc_stress.php`）：4 worker × 50 轮 × 500 自引用环 + main 20 轮 `usleep(2ms)` + 强制 `gc_collect_cycles()`；断言各 worker 求和精确（6,237,500）与 `$forced>0`。
- **面板 49 → 50 枚**；全量面板 **50/50 PASS**（fail=0 / skipped=0）。
- **分段栈评审结论**：暂不实施（触发条件 >500 层真实需求；by-ref 裸栈指针需先消除），要点留档于设计稿 §5 实施追记。
- 验证：`zig build` / `zig build test` rc=0；G22a 下 `Q4_STACK_DEBUG=1` 输出 `[q4-stack] coro #1 peak=0KB / stack=1024KB`，默认运行 stderr 无该行。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 协程可观测性 | 新增 | 环境变量开启后每个协程收尾打印一条水位；默认关闭 |
| 运行时开销 | 可忽略 | 默认路径：一次 `stack_debug_state` 分支；开启后每条协程一次 `getenv`（结果缓存）|
| cycle-GC | 能力补强（门禁不变） | 新增多协程 + 高频环 + 强制 GC 的长期压力例 |
| 面板 | 49 → 50 枚 | `co_accept24_gc_stress.php` 入列，期望 rc=0 |
| PHP 调用面 | 无变化 | 不改任何内建函数/语法 |
| 兼容性 | 无破坏 | 无新增必选参数、无行为变更 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/concurrency_runtime.zig` | 新增 `stack_debug_state` / `stackDebugEnabled()`（`std.c.getenv("Q4_STACK_DEBUG")`，`"1"`/`"true"` 判定，结果缓存）；`onCoroutineFinished` 内按开关打印 `[q4-stack] coro #<id>[ (main)] peak=<X>KB / stack=<Y>KB` |
| `co_accept24_gc_stress.php`（新） | 4 worker × `churn(50, 500)` 造自引用环；main 20 轮 `usleep(2000)` + `gc_collect_cycles()`；断言 `a.sums_exact`、`b.forced_collected`；收尾输出 `G24 DONE` |
| `scripts/run_co_panel.sh` | 面板 49 → **50 枚**（G24 入列，期望 rc=0） |
| `docs/design/2026-11-08-go-style-coroutine-design.md` | 实施追记补「Q4_STACK_DEBUG 输出」「G24 压力补强」「分段栈评审结论（暂不实施 + 实施要点）」 |
| `docs/changes/2026-11-08/AOT-CODEGEN-012_..._uncommitted.md` | 新增 §17.4 后续增强（读数 + 面板 50/50） |
| `docs/known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md` | 新增 §281.5 后续增强（读数 + 面板 50/50） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构（业务模块 / 业务目标）

```mermaid
flowchart TB
    subgraph PHP["PHP 探针层"]
        G24["co_accept24_gc_stress.php<br/>4 worker × 50 轮 × 500 环 + main 强制 GC"]
    end
    subgraph PANEL["门禁层"]
        P["scripts/run_co_panel.sh<br/>50 枚串行：编译/运行/期望 rc 校验"]
    end
    subgraph RT["AOT 协程运行时"]
        S["Scheduler（N:1）"]
        F["onCoroutineFinished<br/>收尾：回收/水位输出钩子"]
        W["stack_peak（M3-1 水位）"]
        D["stackDebugEnabled()<br/>Q4_STACK_DEBUG 缓存判定"]
    end
    subgraph GC["运行时 GC"]
        C["gcCollectCycles（trial-deletion）"]
    end
    G24 --> P
    P --> S
    S --> F
    F --> D
    D --> W
    G24 --> C
```

### 4.2 业务流程（Q4_STACK_DEBUG 判定）

```mermaid
flowchart LR
    A["协程结束 onCoroutineFinished"] --> B{"stack_debug_state"}
    B -- "0=未探测" --> C["std.c.getenv('Q4_STACK_DEBUG')"]
    C --> D{"值 == '1' 或 'true'?"}
    D -- 是 --> E["state=1（开）"]
    D -- 否 --> F["state=2（关）"]
    B -- "1（开）" --> G["打印 [q4-stack] 读数（stderr）"]
    B -- "2（关）" --> H["无输出，零开销"]
    E --> G
    F --> H
```

### 4.3 执行流程（G24 压力时序）

```mermaid
sequenceDiagram
    participant M as main
    participant S as 调度器
    participant W1 as worker×4
    participant GC as cycle-GC
    M->>S: go('churn', $ev, 50, 500) ×4
    loop 20 轮
        M->>S: usleep(2000)（挂定时器让出）
        S->>W1: 运行 churn（造环 + 求和）
        W1-->>M: 期间环持续脱链（ref_count 归零）
        M->>GC: gc_collect_cycles()
        GC-->>M: 返回回收数（$forced 累加）
    end
    W1->>M: Channel send(sum=6,237,500)
    M->>M: recv ×4 精确比对
    M->>S: go_wait_all()
    Note over M: ok a.sums_exact / ok b.forced_collected / G24 DONE
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 运行时 | `src/aot/concurrency_runtime.zig` | `stackDebugEnabled()`：环境探测一次后缓存（N:1 单线程，无需原子）；`onCoroutineFinished` 在 `preemptDisarm` 之后、入自由链之前打印，读 `coro.stack_peak` 与 `STACK_SIZE`，全部经 `std.debug.print` 走 stderr，不影响 stdout 断言面 |
| 验收 | `co_accept24_gc_stress.php` | 每 worker 求和期望 `50 × (0+…+499) = 50 × 499 × 250 = 6,237,500`；`$forced > 0` 证明强制收集确有候选被处理；`$ev` 容量 8 避免 worker 提前阻塞 |
| 门禁 | `scripts/run_co_panel.sh` | PROBES 追加 `co_accept24_gc_stress.php:0`；头注/用法计数 49→50 |
| 文档 | 设计稿实施追记 | Q4_STACK_DEBUG 语义与零成本依据；G24 结构/读数；分段栈评审：触发条件 >500 层、四项实施要点（序言检查/morestack 搬迁/裸 by-ref 指针/与抢占安全点共存） |
| 文档 | 变更摘要 §17.4 / 工单 §281.5 | 读数回填：默认无输出、开启输出原文、G24 断言、面板 50/50 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。环境变量默认未设置 ⇒ 行为与 `be86ce6` 完全一致（仅多一次静态状态分支）。
- **变更影响范围及明细**：
  - 仅影响 AOT 协程运行时收尾路径的可观测性；不触碰 GC 算法、调度、上下文切换。
  - 面板新增 1 枚探针，串行执行模式与超时约束不变。
- **需要特别注意的点**：
  - `peak=0KB` 在「协程从未挂起」时属预期（水位只在挂起点采样），不可据此判断栈未使用；溢出诊断仍以 `stack=` 为准。
  - 调试输出走 stderr，不与 PHP 程序的 stdout 对拍面混淆。
  - `std.c.getenv` 返回的指针由进程环境持有，仅 `span` 只读，不释放。
- **复测路径（体验流程）**：
  1. `timeout 120 zig build`；
  2. 编译 G22a 后：默认运行 `2>err.log` 应无 `q4-stack`；`Q4_STACK_DEBUG=1` 运行应见 `[q4-stack] coro #1 peak=0KB / stack=1024KB`；
  3. 编译运行 G24：应输出 `ok a.sums_exact`、`ok b.forced_collected`、`G24 DONE`，rc=0；
  4. `scripts/run_co_panel.sh` ⇒ `SUMMARY pass=50 fail=0 total=50 skipped=0`。

## 7. 遗留问题 / 潜在问题

- 水位不覆盖「无挂起」路径（长递归溢出时 `peak_suspend` 可能为 0），暂以 `stack=` 佐证容量生效。
- ucontext 后端不采集水位（帧布局因平台而异）。
- `Q4_STACK_DEBUG` 仅支持 `1`/`true` 两值，其余值一律视为关闭（有意保守）。
- 720 语料全量未重跑（本轮范围外；GC 门禁移除的全局漂移仍待低负载时段确认）。
- 工作树仍留有 11-10 的 `fuzzy_scripts_720/regression_failures.tsv` / `regression_report.md` 未提交改动（待老铁裁决）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段跑 720 全量，确认 M3-1/M3-3 零漂移 | 全局回归 | 中 |
| P1 | 把 G21 两例（`$GLOBALS++` / while 嵌套 for）并入 `fuzzy_scripts_720/pass` 长期门禁 | 防复发 | 低 |
| P2 | `$GLOBALS['a']['b']++` 嵌套容器形态专项对拍 | 语义完整性 | 中 |
| P2 | 水位从「挂起点采样」升级为「收尾时读最低 SP」（需在 asm 切换处补记，收益有限） | 可观测性 | 中 |
| P2 | 分段栈（仅当出现 >500 层真实需求；实施要点已留档） | 深递归能力 | 大 |
