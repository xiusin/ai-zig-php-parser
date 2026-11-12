# AOT-CODEGEN-014 修复变更摘要（$GLOBALS 复合写回 / while 内嵌循环 NULL）

**提交**: `c98a196`（fix(codegen): 修复 $GLOBALS 复合写回丢失与 while 内嵌循环整体丢失）
**日期**: 2026-11-12
**范围**: IR 生成（`ir_generator.zig`）+ 循环发射器（`native_linker.zig`）+ 回归探针

---

## 1. 高层摘要（TL;DR）

- 修复 **014-A**：`$GLOBALS['k']` 的 `++`/`--`/`+=`/`.=` 此前落在「读时重建的派生快照」上并立即被覆盖 ⇒ 全局表恒不变（静默错值）。四个写回点统一改走 `global_set_dynamic`。
- 修复 **014-B**：`for` 位于外层循环体最后一条语句时，`generateForFromLabels` 的嵌套分支把窗口下界取成外层 cond 块（块序在 for 之前）⇒ 内层循环整段漏发射，外层累加器恒 NULL。修正 `last_be` 下界与 `walk_end` 截断。
- 新增 **G21** 回归探针（12 断言），协程面板扩至 **46 枚**。
- 验证：G21 **12/12**、面板 **46/46**、720 语料嵌套循环抽样 **29/29**、`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 生成码 | `$GLOBALS` 复合赋值 | 由 `array.get/set` 改为 `global_set_dynamic`（写回 `global_vars`） |
| 生成码 | 嵌套循环 | 块窗口扩展只在「exit 早于 body」与「end_idx ≤ body_idx」两种形态下生效 |
| 语义 | 修正 | `$GLOBALS` 与普通全局变量双向同步；嵌套循环累加器不再丢值 |
| 兼容 | 无破坏 | 普通赋值特判、`$GLOBALS` 读路径（sync-on-read）保持不变 |
| 性能 | 无回归 | `$GLOBALS` 复合写回多一次前缀补全；循环发射器仅块区间判定变化 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/ir_generator.zig` | 新增 `tryEmitGlobalsElementWrite`；前置/后置 `++/--`、语句形/表达式形复合赋值共 4 个写回点接入 |
| `src/aot/native_linker.zig` | `generateForFromLabels` 嵌套分支：`last_be = @max(exit_idx, body_idx)`；`walk_end_be` 在 `end_idx ≤ body_idx` 时取 `last_be + 1` |
| `co_accept21_codegen_regressions.php` | 新增 G21：a 组 7 断言（main/函数/协程 `++`、`+=`、`.=`、前置 `++`、双向同步）+ b 组 5 断言（while×for 双层、time-budget、while×while、协程内嵌套） |
| `scripts/run_co_panel.sh` | 面板 45 → 46 枚 |
| `docs/known-issues/AOT-CODEGEN-014-...` | 状态置「已修复」，补 §5 根因/修复/回归 |
| `docs/known-issues/AOT-CODEGEN-012-...` | §279 指针同步为「已独立立项并修复」 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 014-A 数据流

```mermaid
flowchart LR
    A["$GLOBALS['k']++"] --> B{IR 生成}
    B -- 修复前 --> C[array.get + php_increment + array.set]
    C --> D[$GLOBALS 派生快照]
    D -. 下次读重建 .-> E[global_vars 旧值]
    B -- 修复后 --> F[global.set_dynamic]
    F --> G[(global_vars)]
    G --> H[$GLOBALS 读时重建可见]
```

### 4.2 014-B 块窗口

```mermaid
flowchart TD
    W[while_cond_0 外层条件] --> FB[for_cond]
    FB --> Body[for_body<br/>body 终止符 br → 内层 for_cond]
    Body --> L[for_loop 增量]
    FB -. false .-> W
    Body --> Inner[内层 for 块]
    Inner --> L
    L --> FB
```

修复前：`exit_idx = while_cond_0(1) < body_idx(5)` ⇒ `last_be=1`、`walk_end=2` ⇒ 内层块（7/8）不在区间内，整段丢失。
修复后：`last_be=max(1,5)=5` 并按嵌套规则扩展至 8、`walk_end=9` ⇒ 内层循环完整发射。

## 5. 详细变更分析

| 层 | 文件 | 变更点 |
|---|---|---|
| IR 生成 | `ir_generator.zig` | `tryEmitGlobalsElementWrite(target, value)`：识别 `$GLOBALS[单键]` 左值 → `global_set_dynamic`；四写回点调用 |
| 代码生成 | `native_linker.zig` | 嵌套控制流 `.br` 分支窗口下界与右界修正（两处） |
| 验收 | `co_accept21_codegen_regressions.php` | 12 断言覆盖两缺陷全部形态（含协程上下文） |
| 工具 | `scripts/run_co_panel.sh` | 46 枚 + 断言面校验 |

## 6. 影响与风险评估

- **破坏式变更**：否。
- **风险**：`walk_end` 放宽理论上可能多走块，但 `processed` 精确跳过且只在 `end_idx ≤ body_idx`（原区间必然空/截断）时启用；`last_be` 的扩展规则沿用既有「目标落窗」判定。
- **复测路径**：
  1. `./scripts/run_co_panel.sh`（46 枚，含 G21）；
  2. 任意 `while` 内嵌 `for` 脚本与 PHP 对拍；
  3. `$GLOBALS['k']++` / `+=` / `.=` 在 main/函数/协程三处对拍。

## 7. 遗留问题 / 潜在问题

- 嵌套容器形态（`$GLOBALS['a']['b']++`）依赖共享数组指针，未在本批显式验证；如遇问题另立工单。
- `fuzzy_scripts_720` 全量重跑未执行（编译耗时）；本轮采用「嵌套循环抽样 29 枚」定点回归，结论 0 fail。
- M3-1 栈扩容 / M3-3 多协程期 cycle-GC 仍未动。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P0 | 将 G21 两例加入 `fuzzy_scripts_720/pass` 语料（长期门禁） | 防复发 | 低 |
| P1 | `$GLOBALS['a']['b']` 嵌套容器写回专项对拍 | 语义完整性 | 中 |
| P1 | 720 语料全量重跑（低负载时段）确认零漂移 | 全局回归 | 中（编译耗时） |
| P2 | `generateForFromLabels` 的窗口启发式收敛为显式嵌套区域分析 | 可维护性 | 大 |
