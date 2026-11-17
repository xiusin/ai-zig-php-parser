# AOT-CODEGEN-015 续3 变更摘要：字符串数字偏移 `++/--` / 复合赋值错误语义

**提交**: `2e638d3`（fix(codegen): 字符串数字偏移 ++/-- 与复合赋值的 PHP 8.5.8 错误语义）
**日期**: 2026-11-17
**范围**: 运行时字符串偏移卫兵 + IR 字符串根跟踪/卫兵插入 + G21-g 探针

---

## 1. 高层摘要（TL;DR）

- PHP 8.5.8：`$s[0]++ / ++$s[0] / $s[0]--` ⇒ `Error: Cannot increment/decrement string offsets`；`$s[0] += 1 / $s[0] .= 'x'` ⇒ `Error: Cannot use assign-op operators with string offsets`；普通 `$s[0] = 'X'` 不受影响（正常字符写）。
- 修复前 AOT：`++/--` 无错且不改值；`+=` 先抛错类不符的 `TypeError: Unsupported operand types`；`.=` 无错。
- 机制：编译期 `maybe_string_vars` 跟踪（`$v = "字面量"`）+ `emitStringOffsetRootGuard`，仅在标记根上插入运行期卫兵；复合赋值卫兵放在读操作数/算术之前。
- 验证：专项探针 **9/9** 与 PHP 全等；G21-g **7/7**，G21 全量 **44/44**；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 错误语义 | 对齐 | 字符串根偏移 `++/--` / 复合赋值抛 PHP 同款可捕获 Error |
| 热路径 | 不变 | 未标记变量的数组/字符串元素写不插入卫兵 |
| 冷路径 | 局部增加 | 标记变量在写回（或复合赋值算术前）多一次读根 + 卫兵调用 |
| 正常字符写 | 不变 | `$s[0] = 'X'` 仍走既有 `php_string_offset_set` |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `runtime_lib_template.zig` | `php_string_offset_inc_guard` / `php_string_offset_op_guard`：非字符串直通（返回 null），字符串抛对应 `Error` |
| `native_linker.zig` | 内建表登记两个卫兵（`needs_allocator`） |
| `ir_generator.zig` | `maybe_string_vars` 字段（init/deinit/mark/clear）；简单赋值 RHS `.literal_string` 标记；`emitStringOffsetRootGuard(target_node, is_op)`：链根普通变量且标记 ⇒ 读根 + `.call` 卫兵；接入复合赋值（算术前，2 处）与前置/后置 `++/--`（写回前，2 处） |
| `co_accept21_codegen_regressions.php` | g 组 7 项：前置/后置 `++/--`、`+=`、`.=`、正常字符写、数组自增对照 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 形态"]
        A1["$s='abc'; $s[0]++ / ++$s[0] / $s[0]--"]
        A2["$s='abc'; $s[0] += 1 / .= 'x'"]
        A3["$s='abc'; $s[0] = 'X'（正常）"]
        A4["$a=[...]; $a[k]++（数组热路径）"]
    end
    subgraph IRG["ir_generator"]
        B1["maybe_string_vars（$v = '字面量' 标记）"]
        B2["emitStringOffsetRootGuard"]
        B3["复合赋值：算术前插卫兵"]
        B4["++/--：写回前插卫兵"]
    end
    subgraph RT["运行时"]
        C1["php_string_offset_inc_guard ⇒ Error"]
        C2["php_string_offset_op_guard ⇒ Error"]
        C3["php_string_offset_set（普通字符写）"]
    end
    A1 --> B1 --> B4 --> C1
    A2 --> B1 --> B3 --> C2
    A3 --> C3
    A4 --> B4
```

### 4.2 卫兵插入判定

```mermaid
flowchart LR
    S["复合赋值 / ++/-- 写回"] --> R{"链根普通变量?"}
    R -- 否 --> O["原路径（零成本）"]
    R -- 是 --> M{"maybe_string 标记?"}
    M -- 否 --> O
    M -- 是 --> G["读根 → 运行期卫兵"]
    G --> T{"根是字符串?"}
    T -- 是 --> E["throw Error（路由到 catch）"]
    T -- 否 --> O
```

### 4.3 执行时序（`$s='abc'; $s[0] += 1`）

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant I as 生成码
    participant G as 卫兵
    P->>I: $s = 'abc' ⇒ 标记 maybe_string
    I->>G: 复合赋值开始：php_string_offset_op_guard($s)
    G-->>I: 字符串 ⇒ throwThrowableDiscard("Error", "Cannot use assign-op operators with string offsets")
    I->>I: hasException ⇒ cleanup + 路由到 catch
    Note over P: catch (Throwable) 捕获 Error，与 PHP 一致
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 运行时 | `runtime_lib_template.zig` | 卫兵只做 `isString()` 判定，避免字符串根的写回被静默跳过；异常由 `throwThrowableDiscard` 统一 |
| 内建表 | `native_linker.zig` | 两条登记使 IR `.call` 可直连运行时；`may_raise` 默认 ⇒ 自动异常路由 |
| IR 生成 | `ir_generator.zig` | `emitStringOffsetRootGuard` 结构遍历不评估键表达式；只读链根变量；`is_op` 选择错误消息 |
| 接入点 | `ir_generator.zig` | 复合赋值：语句形/表达式形均在 `??=` 短路之后、读操作数之前；`++/--`：前置/后置在写回 else 分支开头（`$GLOBALS`/015 建链分支不插入） |
| 验收 | G21-g | `catch_msg` 精确比对 `Error:message`；正常字符写与数组自增对照组确保不误伤 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。非标记变量路径生成码不变；字符串根从「无错/错类异常」改为 PHP 同款 Error（预期修正）。
- **变更影响范围及明细**：
  - 标记集合为编译期 best-effort：动态来源（函数返回、拼接结果）的字符串不标记 ⇒ 退回现状（无 Error，但不产生错值）。
  - 复合赋值卫兵前置，避免 `+=` 先抛 `Unsupported operand types`；`.=` 行为保持一致。
- **需要特别注意的点**：
  - 卫兵读根会额外触发一次变量读取（标记路径），无告警差异（字符串已定义）。
  - `??=` 不插卫兵（其短路语义由 `generateNullCoalesceAssign` 处理）。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 44 项全 `ok` + `G21 DONE`；
  3. 手写：`$s='abc'; try { $s[0]++; } catch (Error $e) { echo $e->getMessage(); }` ⇒ `Cannot increment/decrement string offsets`。

## 7. 遗留问题 / 潜在问题

- 仅覆盖「变量最近一次赋值为字符串字面量」；动态来源字符串退回现状。
- object 作数组写错误消息仍为 `Call to undefined method X::offsetSet()`（类一致、措辞不同）。
- 标量读路径告警序列与 PHP 不同（既有口径）。
- 720 全量未重跑（按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段 720 全量，确认 014/015 四批写回改造零漂移 | 全局回归 | 中 |
| P2 | 字符串标记扩展（拼接结果/函数返回的窄范围推断），提升卫兵覆盖率 | 语义完整性 | 中 |
| P2 | object 作数组写消息对齐（先查 ArrayAccess 再决定文案） | 告警保真 | 中 |
| P2 | 标量读路径告警序列对齐 | 告警保真 | 中 |
