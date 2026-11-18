# AOT-CODEGEN-015 §9.6：未初始化读的告警语义（DCE + IR 生成 + mem2reg）

**提交**: `a7e3cf3`（fix(codegen): 保留未初始化读的告警语义）
**日期**: 2026-11-18
**范围**: DCE 删除判据、纯变量裸读语句 IR 生成、mem2reg 提升判据；无运行时 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 审计发现：`$x == 1;` / `!$x;` / `$x instanceof C;` 这类「消费后丢弃」的语句，其**读指令**在 PHP 侧会发
  `Warning: Undefined variable`（可被 `set_error_handler` 捕获甚至抛异常），但 AOT 有三条路径把它删掉：
  1. **DCE**：读指令（`global_get`/`load`）判无副作用，多轮 DCE 后当死代码删除；
  2. **IR 生成**：裸读 `$x;` 与消费读无法区分（修复后裸读直接不生成读，与 PHP 静默一致）；
  3. **mem2reg**：条件赋值变量的 alloca 被提升，lowering 的 `__def_` 检查消失。
- 修复：DCE 白名单扩展为 `isObservableUninitRead`；`generateStatement` 豁免纯变量裸读语句；
  mem2reg 对 PHP 变量做 must-defined 分析，可能未定义读保留 home 槽。
- 验证：4 组探针 PHP↔AOT 逐行一致（ReleaseSmall / ReleaseFast）；G21 **50/50 PASS**；
  `zig build` / `zig build test` rc=0（新增 2 个单测）。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| `$x == 1;` 等消费读 | 告警恢复 | 读指令保留，Warning 与 PHP 一致 |
| `$x;` 纯裸读语句 | 语义不变（静默） | IR 生成阶段不产读；不产生多余告警 |
| `$GLOBALS[k];` / `$$x;` | 告警保持 | 既有 §9.5 覆盖 + `global_get_dynamic` 全量保留 |
| mem2reg 优化力度 | 局部下降 | 仅「可能未定义」的 PHP 变量保留 alloca；参数/已支配赋值不受影响 |
| DCE 优化力度 | 局部下降 | 仅保留「结果被丢弃的未初始化读」，量小 |
| 运行期性能 | 可忽略 | 多保留的是读 + 告警判断；无新增数据结构 |
| 生成码体积 | 略增 | 保留的读指令与 `__def_` 标记 |
| LICM / CSE / 内联器 | 零影响 | `hasSideEffects` 本体未改 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/optimizer.zig` | ① `isObservableGlobalRead` → `isObservableUninitRead(func, inst)`：`global_get && !no_warn`、`global_get_dynamic`、`load && var_names.contains(ptr)`；② 新增 `allocaLoadsAlwaysDefined`（前向 must-defined 数据流）；③ mem2reg 在 Phi 插入前过滤「可能未定义读」的 alloca；④ 统计字段口径注释更新；⑤ 新增单测 |
| `src/aot/ir_generator.zig` | `generateStatement` 新增 `.variable => {}`：纯变量裸读语句不生成读指令（PHP 实测静默） |
| `src/aot/test_control_flow_ir.zig` | 新增「Mem2Reg keeps alloca for possibly-undefined PHP variable」单测 |
| 工单 §9.6 | 审计矩阵 + 缺陷证据 + 落地验证 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构：告警语义的载体

```mermaid
flowchart TB
    subgraph FE["IR 生成（ir_generator.zig）"]
        A["语句位纯变量 `$x;`"] --> DROP["不生成读（PHP 静默）"]
        B["消费读 `$x == 1;`"] --> READ["生成 global_get / load"]
    end
    subgraph OPT["优化器（optimizer.zig）"]
        M["mem2reg：must-defined 分析"] -->|可能未定义| KEEP_ALLOCA["保留 alloca + load（__def_ 载体）"]
        M -->|必然已定义| PROMOTE["正常提升"]
        D["DCE Phase 3"] -->|未使用 + 未初始化读| KEEP_READ["保留读 + kept_for_warnings++"]
        D -->|其余无副作用| DELETE["删除"]
    end
    subgraph LOW["lowering（native_linker.zig）"]
        KEEP_ALLOCA --> DEF["__def_{reg} 标记"]
        DEF --> WARN["Undefined variable Warning"]
        KEEP_READ --> WARN2["getGlobalVar / __def_ 告警"]
    end
```

### 4.2 DCE 删除判定（修复后）

```mermaid
flowchart LR
    A["指令结果未使用"] --> B{"hasSideEffects?"}
    B -- 是 --> KEEP["保留"]
    B -- 否 --> C{"isRaisableArithmetic?<br/>（F-45）"}
    C -- 是 --> KEEP
    C -- 否 --> D{"isObservableUninitRead?<br/>（§9.6）"}
    D -- "global_get(!no_warn)<br/>global_get_dynamic<br/>load(var_names)" --> KEEP2["保留 + 计数"]
    D -- 否 --> DEL["删除"]
```

### 4.3 mem2reg 提升前过滤（新增 3.5 步）

```mermaid
sequenceDiagram
    participant P as promoteMemoryToRegisters
    participant D as must-defined 分析
    participant I as isPromotable
    P->>I: 收集候选 alloca
    P->>P: 收集 def_blocks
    loop 每个候选（var_names 命中）
        P->>D: allocaLoadsAlwaysDefined(func, reg)
        D->>D: IN=前驱 OUT 交集（entry=未定义）<br/>块内按指令序判定 load
        D-->>P: 存在可能未定义 load?
    end
    alt 可能未定义
        P->>P: 从 reg_to_alloca 移除（保留 home 槽）
    else 必然已定义
        P->>P: 进入 Phi 插入 + 重命名
    end
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 统计层 | `OptimizationStats.dead_instructions_kept_for_warnings` | 注释改为「未初始化读命中次数」，注明跨轮累计口径 |
| DCE 判据 | `eliminateDeadCodeInFunction` Phase 3 | `keep_for_warning = isObservableUninitRead(func, inst)` |
| 判据实现 | `isObservableUninitRead` | 三分支 switch；`no_warn=true` 的全局读仍可删（合并/短路上下文） |
| mem2reg 过滤 | `promoteMemoryToRegisters` 3.5 步 | 仅对 `func.var_names` 命中的 alloca 做分析；非 PHP 变量保持原提升力度 |
| 数据流分析 | `allocaLoadsAlwaysDefined` | 块级 IN/OUT + 块内指令序；初值 top（true）从上方收敛；不可达块保守视为未定义 |
| IR 生成 | `generateStatement` `.variable` 分支 | 纯变量裸读语句不生成任何指令；`$GLOBALS[k];`/`$$x;`/`unary_expr` 不受影响 |
| 单测 | `optimizer.zig` / `test_control_flow_ir.zig` | 判据六态断言；条件赋值变量 alloca 保留断言 |

**设计依据（PHP 8.5.8 实测）**：
- `$x;` ⇒ 静默；`$x == 1;` / `!$x;` / `$x instanceof C;` / `(string)$x;` / `gettype($x)` ⇒ `Warning: Undefined variable $x`。
- `$GLOBALS['k'];` ⇒ `Warning: Undefined global variable $k`（§9.5）。
- `@$x;` ⇒ handler 仍收到告警（标准流被抑制），F-125-c 的 `.release` 锚点与本次白名单双保险。
- `global $g; $g;` / `static $s; $s;` ⇒ 不告警（已定义或默认 null）。

## 6. 影响与风险评估

- **是否破坏式变更**：否。无 ABI/运行时接口变更；仅优化器保守化与语句豁免。
- **风险点**：
  1. mem2reg 保留 alloca 会略增条件赋值变量的内存访问与代码体积 —— 仅限「可能未定义读」的真实风险场景。
  2. `generateStatement` 的 `.variable => {}` 依赖「纯变量裸读无副作用」的 PHP 语义；若未来支持 `__get` 魔术变量等非常规语义需复核。
  3. `kept_for_warnings` 为跨轮累计判定次数，ReleaseFast 下读数大于实际保留指令数（口径已在注释与工单注明）。
- **需要特别注意**：`no_warn=true` 的 `global_get`（合并/短路/byref 语境）仍允许 DCE，不要误扩白名单。
- **复测路径**：
  1. `timeout 600 zig build`、`timeout 900 zig build test`；
  2. 四组探针（消费读 / 条件赋值 / 循环未定义读 / 裸读变体）PHP↔AOT `diff`；
  3. `co_accept21_codegen_regressions.php` 50/50。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | kept 计数跨轮重复累加 | 观测口径问题，不影响语义；如需精确指令数可改为「每轮 DCE 快照覆盖」 |
| P2 | LICM 与告警次数 | 本次探针未复现（load 可能未定义的变量保留 alloca 后，`hasStoreInLoop` 通常阻止提升）；若未来出现循环内未定义读被提升，需单独审计 |
| P2 | `load` 可能被其他 pass（CSE/GVN）合并 | `hashExpression` 当前无 `load` 分支；若未来加入需同步告警语义 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 把四组探针固化进回归脚本（PHP↔AOT diff 断言 + G21） | 告警语义回归防护 | 低：脚本化即可 |
| P2 | `kept` 统计口径改为「最终模块保留数」（每函数 DCE 后覆盖写） | 可观测性准确性 | 中：需按函数聚合 |
| P2 | 审计 `no_warn=true` 的生成点是否都有明确的 PHP 静默依据（合并/短路/引用语境） | 告警保真 | 中：逐点对拍 |

---

**关联工单**: [AOT-CODEGEN-015 §9.6](../../known-issues/AOT-CODEGEN-015-plain-var-array-missing-root.md)
**前置提交**: `d26e003`（§9.5 方案 A）、`c53d346`（保留计数）、`d048ff7`（审计结论）
