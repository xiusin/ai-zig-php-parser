# AOT-CODEGEN-015 §9.5 观测增强：DCE 新增「因告警保留」计数

**提交**: `c53d346`（feat(optimizer): DCE 统计新增「因告警保留」计数）
**日期**: 2026-11-17
**范围**: `OptimizationStats` 统计字段 + verbose 面板输出 + 单测；零运行时/生成码语义变更

---

## 1. 高层摘要（TL;DR）

- 背景：`d26e003` 已让 DCE 保留「结果未使用但缺失告警可被观测」的 `global_get_dynamic`（`$GLOBALS[k]` 读）。此前该保留动作**不可见**，无法在编译面板区分「本来就没有死指令」与「死指令因告警被保留」。
- 本次：`OptimizationStats` 新增 `dead_instructions_kept_for_warnings: u32`，DCE Phase 3 命中保留分支时累加；`OptimizationStats.print` 与 `compiler.zig --verbose` 面板同步输出。
- 验证：`zig build` / `zig build test` rc=0；含 1 条裸 `$GLOBALS['no_x'];` 的探针 `--verbose` 输出 `Dead instructions kept for warnings: 1`、`Dead instructions removed: 0`；运行输出 `OK`。
- 纯观测能力，无行为变更；为后续审计「零副作用标注」与告警语义互动提供量化抓手。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 编译产物语义 | 零影响 | 仅统计计数，不参与任何判定 |
| DCE 决策 | 零影响 | 保留判据本身未改，仅提取局部变量 `keep_for_warning` |
| 编译耗时 | 可忽略 | 每条死指令一次布尔判断结果复用，无额外遍历 |
| `--verbose` 输出 | 新增 1 行 | 紧随 `Dead instructions removed` |
| `OptimizationStats.print` | 新增 1 行 | 供调试/工具链消费 |
| 单测 | +2 断言 | 取值与 `resetStats` 归零 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/optimizer.zig` | `OptimizationStats` 新增 `dead_instructions_kept_for_warnings`；`print` 新增输出行；DCE Phase 3 提取 `keep_for_warning` 并在保留分支累加；单测 `IROptimizer.getStats and resetStats` 补充取值 3 与 reset 归零断言 |
| `src/aot/compiler.zig` | `--verbose` 优化面板新增 `Dead instructions kept for warnings` |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构（统计数据的产生与消费）

```mermaid
flowchart TB
    subgraph DCE["DCE Phase 3（optimizer.zig）"]
        A["指令结果未使用"] --> B{"hasSideEffects?"}
        B -- 是 --> KEEP["保留（不计数）"]
        B -- 否 --> C{"isRaisableArithmetic?<br/>（F-45）"}
        C -- 是 --> KEEP
        C -- 否 --> D{"isObservableGlobalRead?<br/>（§9.5 方案 A）"}
        D -- 是 --> K["keep_for_warning = true<br/>kept_for_warnings += 1"]
        D -- 否 --> DEL["orderedRemove<br/>removed += 1"]
    end
    K --> S["OptimizationStats"]
    DEL --> S
    S --> P1["OptimizationStats.print（调试/工具链）"]
    S --> P2["compiler.zig --verbose 面板"]
```

### 4.2 执行时序（一次编译的统计流）

```mermaid
sequenceDiagram
    participant C as compiler.zig
    participant O as IROptimizer
    participant S as OptimizationStats
    C->>O: optimize(module)
    O->>S: DCE 删除 → dead_instructions_removed += 1
    O->>S: 告警保留 → dead_instructions_kept_for_warnings += 1
    C->>O: getStats()
    O-->>C: stats（只读快照）
    C->>C: verbose 打印两行计数
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 数据结构层 | `OptimizationStats`（optimizer.zig 约 L232） | 新增字段，默认 0；`reset()` 走 `self.* = .{}` 自动归零，无需额外代码 |
| 统计输出层 | `OptimizationStats.print`（约 L273） | 新增 `Dead instructions kept for warnings: {d}` |
| 统计输出层 | `compiler.zig`（约 L1055） | verbose 面板同步新增一行，位于 removed 之后保持语义相邻 |
| 判定执行层 | DCE Phase 3（约 L2962） | 提取 `const keep_for_warning = self.isObservableGlobalRead(inst);` 供条件与计数复用（避免二次调用） |
| 测试层 | 单测 `IROptimizer.getStats and resetStats` | 写入 3 → `getStats` 断言 3 → `resetStats` 断言 0 |

**设计取舍**：只在 `else if (keep_for_warning)` 分支累加，天然排除「有副作用/可抛算术」的保留路径，语义严格限定为「结果未使用、仅因告警而保留」，与字段注释口径一致。

## 6. 影响与风险评估

- **是否破坏式变更**：否。新增字段与输出行，既有字段/输出顺序不变。
- **风险点**：
  1. 依赖 stdout 精确匹配的工具若按行号解析 verbose 面板，需容忍新增行（实际按前缀匹配则无影响）。
  2. `u32` 计数在极端超大模块下理论上限 42 亿条死指令，远超现实规模，无溢出风险。
- **需要特别注意**：该计数**仅统计 `global_get_dynamic`**；若未来将 `global_get` 或其他零副作用读纳入 `isObservableGlobalRead`，计数口径自动跟随，无需改统计代码。
- **复测路径**：
  1. `timeout 120 zig build`、`timeout 600 zig build test`；
  2. 构造探针 `<?php $GLOBALS['no_x']; echo "OK\n";`，`--verbose` 编译后确认两行计数为 kept=1 / removed=0，运行输出 `OK`；
  3. 可选：`co_accept21_codegen_regressions.php` 观察 `h.unused_global_read` 所在编译的 kept 计数 ≥1。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | 计数无按指令种类细分 | 当前只有总量；若后续纳入更多「零副作用但可观测」指令，建议改为小型枚举数组以便区分来源 |
| P2 | G21 未断言统计值 | 探针脚本只断言运行语义；统计值目前靠人工 `--verbose` 核对，未入自动化门禁 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 审计其他「零副作用标注」指令（`constant` 读、`type_check` 等）是否同样承载可观测告警，评估纳入 `isObservableGlobalRead` 白名单 | DCE 正确性（告警保真） | 中：需逐类对拍 PHP 行为 |
| P2 | 将 kept 计数纳入 G21 或独立统计探针的自动化断言（解析 `--verbose` 输出） | 回归防护 | 低：脚本 grep 即可 |
| P2 | verbose 面板按「removed / kept」配对展示丢弃率 | 可观测性 | 低：纯格式化 |

---

**关联工单**: [AOT-CODEGEN-015 §9.5](../../known-issues/AOT-CODEGEN-015-plain-var-array-missing-root.md)
**前置提交**: `d26e003`（DCE 保留全局读告警）、`fb9ac4c`（对应变更摘要）
