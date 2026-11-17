# AOT-CODEGEN-015 续4 变更摘要：数组写读路径告警/提醒语义对齐

**提交**: `8ef91a0`（fix(codegen): 对齐数组写读路径的告警/提醒语义）
**日期**: 2026-11-17
**范围**: `$GLOBALS` 读告警口径 + 数字根读前卫兵 + null/false/未定义根的 `++/复合` 读口径 + G21-h

---

## 1. 高层摘要（TL;DR）

- 逐行对拍 PHP 8.5.8 的告警序列后修复 4 类偏差：
  1. `$GLOBALS['gg']` 缺失 ⇒ PHP `Undefined global variable $gg`（原 AOT 为 `Undefined array key "gg"`）。
  2. `$x=5; $x['k']++` ⇒ PHP 仅抛 Write-Error；AOT 原多一条 `Trying to access array offset on int`。
  3. `$x=null; $x['k']++` ⇒ PHP `Undefined array key "k"`；AOT 原 `Trying ... on null`。
  4. `$q['k']++`（未定义）⇒ PHP `Undefined variable $q` + `Undefined array key "k"`；AOT 第二条原为 `Trying ... on null`，且写回再重复一次 `Undefined variable`。
- 修复后 16 形态逐行 diff：**仅剩 1 处顺序差**（false 根 Deprecated/Warning 先后，内容一致）。
- 验证：G21-h **4/4**，G21 全量 **48/48**；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 告警措辞/序列 | 对齐 | `$GLOBALS` 读、标量根 `++`、null/false/未定义根 `++` |
| 告警数量 | 修正 | 未定义根写回不再重复 `Undefined variable` |
| 热路径 | 不变 | 仅标记变量插卫兵；`$GLOBALS` 读改直读全局表（少一次快照同步） |
| 值语义 | 不变 | 所有改动只影响告警/错误时机，值路径由既有 014/015 建链保证 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `ir.zig` | `global_get_dynamic` 增 `via_globals: bool = false` |
| `native_linker.zig` | `getGlobalVar` → `getGlobalVarImpl(name, comptime global_ctx)`；新增 `getGlobalVarGlobal` / `getGlobalVarDynamicGlobal`（`Undefined global variable $x`）；`.global_get_dynamic` 按 `via_globals` 分派 |
| `ir_generator.zig` | `$GLOBALS[k]` 读走 `global_get_dynamic(via_globals)`；`maybe_num_vars` 跟踪 + `emitScalarNumRootOpGuard`（运行期类型条件抛错）；`generateIncReadOperand`（null/false/未定义根 ⇒ `Undefined array key` 口径）；015 写回对未定义根 `global_get(no_warn)` |
| `runtime_lib_template.zig` | `php_scalar_array_op_error(root)`（int/float/true ⇒ Error；数组/字符串/null/false 直通）；`php_array_read_for_inc(root,key)`（null/false ⇒ Undefined array key；其余转 `php_array_get`） |
| `co_accept21_codegen_regressions.php` | h 组 4 项：int 无读告警、null 缺键告警、未定义变量告警计数、`$GLOBALS` 缺失措辞 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 形态"]
        A1["$GLOBALS[k] 读（缺失）"]
        A2["$x=5; $x[k]++ / += "]
        A3["$x=null/false; $x[k]++"]
        A4["$q[k]++（q 未定义）"]
        A5["$arr[k]++（热路径）"]
    end
    subgraph IRG["ir_generator"]
        B1["generateArrayAccess → global_get_dynamic(via_globals)"]
        B2["emitScalarNumRootOpGuard"]
        B3["generateIncReadOperand"]
        B4["015 静默读根（no_warn）"]
    end
    subgraph RT["运行时/生成码"]
        C1["getGlobalVarDynamicGlobal ⇒ Undefined global variable"]
        C2["php_scalar_array_op_error ⇒ Error（读前）"]
        C3["php_array_read_for_inc ⇒ Undefined array key / php_array_get"]
    end
    A1 --> B1 --> C1
    A2 --> B2 --> C2
    A3 --> B3 --> C3
    A4 --> B3
    A4 --> B4
    A5 --> B2
```

### 4.2 读操作数分派（`++/复合`）

```mermaid
flowchart LR
    S["读 $x[k]（++/复合）"] --> N{"根标记数字/true?"}
    N -- 是 --> G["运行期卫兵：int/float/true ⇒ Error（无读告警）"]
    N -- 否 --> Q{"根 null/false/未定义?"}
    Q -- 是 --> R["php_array_read_for_inc ⇒ Undefined array key"]
    Q -- 否 --> P["常规 php_array_get（数组/字符串/动态值）"]
```

### 4.3 执行时序（`$q` 未定义的 `$q['k']++`）

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant R as 读路径
    participant W as 015 写回
    P->>R: 读 $q（generateExpression）
    R-->>P: Warning Undefined variable $q
    R->>R: php_array_read_for_inc(null, "k") ⇒ Warning Undefined array key "k"，返回 null
    P->>P: increment ⇒ 1
    P->>W: 写回
    W->>W: global_get(no_warn) 静默读根 ⇒ null
    W->>W: vivify ⇒ [] → set k=1 → global_set
    Note over P: 告警总数与 PHP 一致（2 条），值 $q === ['k'=>1]
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| IR 结构 | `ir.zig` | 新增字段带默认值，所有既有构造点无需改动 |
| 代码生成 | `native_linker.zig` | `getGlobalVarImpl` 的 `comptime global_ctx` 决定两条告警文案；`no_warn` 逻辑保持不变 |
| IR 生成 | `ir_generator.zig` | `$GLOBALS` 读早于通用 `array_get` 分派（isset/coalesce 仍走静默私有路径）；数字卫兵先读根再按运行期类型判定（跨函数同名标记不接管）；读操作数在 4 个入口统一为 `generateIncReadOperand` |
| 运行时 | `runtime_lib_template.zig` | `php_array_read_for_inc` 对数组/字符串/其他值委托 `php_array_get`，避免循环首轮转换后误判 |
| 验收 | G21-h | 用 `set_error_handler` 捕获并计数断言；`$GLOBALS['h_warns']` 传递避免 `use (&...)` |

## 6. 影响与风险评估

- **是否破坏式变更**：否。值语义不变；`$GLOBALS` 读改为直读全局表（结果等价，少一次快照重建）。
- **变更影响范围及明细**：
  - 告警措辞/数量变化仅在「读 `$GLOBALS` 缺失键」「标量/null/false/未定义根的 `++/复合`」形态。
  - 数字卫兵采用**运行期条件**（非无条件抛）以避免跨函数同名标记/中途变更导致误抛。
- **需要特别注意的点**：
  - `isNeverDefinedLocalRoot` 同时用于 015 接管、读口径选择与标记可信度判定，修改需同步三处语义。
  - `getGlobalVarImpl` 为生成码内函数，格式串由 comptime 分支决定。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 48 项全 `ok` + `G21 DONE`；
  3. 手写：`$x=5; $x['k']++;` 仅一条 Error；`$GLOBALS['nope']` 告警文案为 `Undefined global variable $nope`。

## 7. 遗留问题 / 潜在问题

- `$x=false; $x['k']++`：AOT `Warning` → `Deprecated`，PHP 顺序相反（内容一致）。
- 动态来源的数字根（函数返回等）仍会出现读告警后抛写 Error。
- 跨函数同名标记不接管，避免误抛但可能少一次「快速路径」。
- 720 全量未重跑（按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段 720 全量，确认 014/015 五批改造零漂移 | 全局回归 | 中 |
| P2 | false 根告警顺序：给 vivify 增「已告警」入参（读路径先发 Deprecated） | 告警保真 | 低 |
| P2 | 动态数字根：写前置类型卫兵扩展到运行期（读前读根按类型抛错） | 告警保真 | 中 |
| P2 | object 作数组写消息对齐（ArrayAccess 判定） | 告警保真 | 中 |
