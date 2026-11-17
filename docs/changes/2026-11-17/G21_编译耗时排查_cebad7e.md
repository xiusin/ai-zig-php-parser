# G21 编译耗时超时排查与处置（__main__ 巨型化）

**提交**: `cebad7e`（perf(test): G21 编译耗时 420s→158s）
**日期**: 2026-11-17
**范围**: AOT 回归探针 G21 结构 + 生成码体积/编译耗时分析（无编译器行为变更）

---

## 1. 高层摘要（TL;DR）

- 现象：G21 编译 420s（首次 `timeout 300` 被杀），而旧版（不含 h 组）151s、最小脚本 15.7s。
- 根因：h 组（`set_error_handler` 闭包 ×2 + `try/catch` + `$GLOBALS` RMW）写在主作用域，全部内联进 `__main__` ⇒ 主函数 291,737 → **385,610 行**、生成码 14.4 → **19.1MB**；生成码 >200KB 自动走 `ReleaseFast`，巨型单函数 LLVM 优化超线性。
- 处置：整组包进 `h_group()`，`__main__` 仅保留一次调用 ⇒ 编译 **158s（-62%）**，G21 **49/49 PASS**。
- 附带：`$hg = $GLOBALS['h_missing_global'];` 的读取结果改为参与断言（未使用的局部全局读会被 DCE ⇒ 告警丢失），登记为优化权衡边界。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 测试编译耗时 | 420s → 158s | 仅 G21 探针结构调整 |
| 生成码体积 | 19.1MB → 15.0MB | `__main__` 385,610 → 311,451 行 |
| 断言覆盖 | 不变 | 49/49 PASS |
| 编译器/运行时 | 零变更 | 未改阈值、未改优化策略 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `co_accept21_codegen_regressions.php` | h 组整体包入 `function h_group()`；`h_warn_count` / `h_warn_index_of` 保持顶层函数；`$hg` 参与断言 |
| `docs/known-issues/AOT-CODEGEN-015-…md` | 新增 §九：测量表、根因、处置、DCE 边界与探针规范建议 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 根因链

```mermaid
flowchart TB
    A["h 组写在主作用域<br/>闭包×2 + try/catch + $GLOBALS RMW"] --> B["全部内联进 __main__"]
    B --> C["__main__ 291,737 → 385,610 行<br/>生成码 14.4 → 19.1MB"]
    C --> D["生成码 >200KB ⇒ ReleaseFast"]
    D --> E["巨型单函数 ⇒ LLVM 优化超线性"]
    E --> F["编译 151s → 420s"]
```

### 4.2 处置流程

```mermaid
flowchart LR
    A["h 组函数化 h_group()"] --> B["__main__ 仅一次调用"]
    B --> C["main 311,451 行 / 15.0MB"]
    C --> D["编译 158s（user 139s）"]
    D --> E["G21 49/49 PASS"]
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 探针结构 | `co_accept21_codegen_regressions.php` | h 组语句整体缩进进函数；闭包、`try/catch`、两次 `set_error_handler`/`restore_error_handler` 全部移出主作用域 |
| 断言修正 | 同上 | `h.globals_missing` 增加 `$hg === null`，使 `$GLOBALS['h_missing_global']` 的读取结果被使用（避免 DCE 消除告警） |
| 文档 | 工单 §九 | 记录测量数据、根因、处置、DCE 边界与后续建议 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。仅测试脚本结构调整，断言与覆盖不变。
- **变更影响范围及明细**：G21 单次编译从 7 分钟降到 2.6 分钟，面板串行总时长下降；运行时行为不变。
- **需要特别注意的点**：
  - `global_get` / `global_get_dynamic` 在优化器中判无副作用 ⇒ **未被使用的全局读的告警可能被 DCE**。探针应使用读取结果，或把读放在有副作用的语句中。
  - 编译器 >200KB 切 `ReleaseFast` 的启发式意味着「探针体积」会非线性影响编译时间，探针应控制 `__main__` 规模。
- **复测路径（体验流程）**：
  1. `time timeout 600 ./zig-out/bin/php-interpreter --compile co_accept21_codegen_regressions.php --output=/tmp/aot_compile_g21` ⇒ ~160s；
  2. 运行产物 ⇒ 49 个 `ok` + `G21 DONE`。

## 7. 遗留问题 / 潜在问题

- f/g 组闭包仍在主作用域内联（旧版 main 已 291K 行）；如需进一步降低编译时间可按同法函数化。
- 未使用全局读的告警 DCE 属优化权衡，未改优化器（避免抑制 DCE/LICM，需性能评审）。
- 编译耗时受机器负载影响（本次负载 ~4.6、外部进程占 60% CPU），wall 时间波动大；user 时间更可比。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | f/g 组函数化，进一步压 main 规模（预期 <100s） | 开发迭代效率 | 低 |
| P2 | 探针规范：闭包 / try-catch / 大批 `$GLOBALS` 写放命名函数 | 全探针 | 低 |
| P2 | 评估 `global_get_dynamic` 的告警副作用模型（是否给「读告警」保留锚点） | 优化器/语义 | 中 |
| P2 | 面板脚本增加单探针编译耗时告警阈值（如 >300s 输出提示） | 工程效率 | 低 |
