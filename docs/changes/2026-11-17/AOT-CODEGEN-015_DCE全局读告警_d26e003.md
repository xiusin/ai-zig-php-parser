# AOT-CODEGEN-015 §9.5 方案 A：DCE 保留未使用 `$GLOBALS[k]` 读的缺失告警

**提交**: `d26e003`（fix(codegen): DCE 保留未使用 $GLOBALS[k] 读的缺失告警）
**日期**: 2026-11-17
**范围**: `optimizer.zig` DCE 删除判据（局部放宽）；无运行时/生成码语义变更

---

## 1. 高层摘要（TL;DR）

- 问题：`global_get` / `global_get_dynamic` 在 `hasSideEffects` 中判 false ⇒ DCE 删除「结果未使用」的全局读 ⇒ 缺失告警丢失（PHP 该告警可被 `set_error_handler` 捕获甚至抛异常）。
- 修复：DCE Phase 3 增加 `isObservableGlobalRead` 判据，**仅** `global_get_dynamic`（`$GLOBALS[k]` 读）不可删；沿用 F-45「只挡语句位、不改本体」先例。
- 关键实测修正：PHP 8.5.8 对普通裸读 `$x;` **不告警**，故 `global_get` **不纳入**判据（保持可 DCE）。
- 验证：小探针 PHP/AOT 逐行一致；G21 **50/50 PASS**（新增 `h.unused_global_read`）；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| `$GLOBALS['k'];` 裸读 | 告警保留 | 语句唯一作用被执行 |
| `$x;` 裸读（普通变量） | 不变 | PHP 不告警；保持 DCE 删除 |
| LICM / CSE / 内联器 | 零影响 | `hasSideEffects` 本体未改 |
| 运行期性能 | 零影响 | 读本就执行；仅保留 1 条指令 |
| 编译时间 | +9s（G21 76→85s） | 新增断言 + 机器负载，非优化器开销 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/optimizer.zig` | 新增 `isObservableGlobalRead(inst)`（仅 `.global_get_dynamic`）；DCE Phase 3 删除条件追加 `and !...` |
| `co_accept21_codegen_regressions.php` | h 组新增 `h_unused_global_read()`（函数内裸 `$GLOBALS['h_unused_missing'];`）与断言；G21 = 50 项 |
| 工单 §9.5 | 更新为「方案 A 已落地」+ 实测数据 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 DCE 删除判定

```mermaid
flowchart LR
    A["指令结果未使用"] --> B{"hasSideEffects?"}
    B -- 是 --> KEEP["保留"]
    B -- 否 --> C{"isRaisableArithmetic?<br/>（F-45）"}
    C -- 是 --> KEEP
    C -- 否 --> D{"isObservableGlobalRead?<br/>（§9.5 方案 A）"}
    D -- 是（global_get_dynamic） --> KEEP
    D -- 否 --> DEL["删除"]
```

### 4.2 各优化 pass 与全局读

```mermaid
flowchart TB
    G["global_get_dynamic"] --> DCE["DCE：保留（本次修复）"]
    G --> LICM["LICM：areOperandsInvariant 无分支 ⇒ 不提升"]
    G --> CSE["CSE：hashExpression 无分支 ⇒ 不参与"]
    G --> INL["内联器：hasSideEffects 未改 ⇒ 决策不变"]
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 优化器 | `optimizer.zig` | 新判据与 F-45 同址生效；注释记录 PHP 实测依据与三种优化 pass 的影响判定 |
| 探针 | `co_accept21_codegen_regressions.php` | `h_unused_global_read()` 置于 h_group 内调用，handler 活跃期捕获；断言计数 = 1 |
| 文档 | 工单 §9.5 | 现状表注明「已由方案 A 兜底」；落地步骤与验证读数 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。仅 DCE 少删一类指令；生成码语义变正确（告警保留）。
- **变更影响范围及明细**：仅含「未使用 `$GLOBALS[...]` 读」的代码多保留 1 条全局读指令；运行期本就执行该读，性能无变化。
- **需要特别注意的点**：
  - 若未来把 `$x;` 裸读改为告警（PHP 版本行为变化），需把 `.global_get` 纳入判据。
  - 该判据只看 op 类型，不看是否带 via_globals；`$$var` 读同样走 `global_get_dynamic`，缺失告警为 `Undefined variable`，与 PHP 一致（同样保留）。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 小探针：`set_error_handler` + `$GLOBALS['no_x'];` ⇒ 输出 `Undefined global variable $no_x`，与 PHP 一致；
  3. G21 编译运行 ⇒ 50 个 `ok` + `G21 DONE`。

## 7. 遗留问题 / 潜在问题

- 同类审计未做：其他「仅在异常/告警时才有副作用」的零副作用标注（如 `constant` 读、`type_check`）可能同样被 DCE 删除。
- `$$name` 裸读的告警保留属预期行为，但未加入 G21 断言。
- 720 全量未重跑（静态预判零漂移：`$GLOBALS` 0 次、裸变量语句 0 条）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段 720 全量确认零漂移 | 全局回归 | 中 |
| P2 | 同类零副作用标注审计（constant 读 / type_check 等的告警可观察性） | 语义完整性 | 中 |
| P2 | G21 增 `$$name` 裸读告警断言 | 覆盖率 | 低 |
| P2 | DCE 统计输出增加「因告警保留」计数，便于长期观测 | 工程效率 | 低 |
