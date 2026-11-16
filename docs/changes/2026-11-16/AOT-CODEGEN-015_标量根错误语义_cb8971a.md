# AOT-CODEGEN-015 续2 变更摘要：标量根数组写的 PHP 8.5.8 错误语义对齐

**提交**: `cb8971a`（fix(codegen): 对齐标量根数组写的 PHP 8.5.8 错误语义）
**日期**: 2026-11-16
**范围**: 运行时类型卫兵 + `array_set`/`array_push` 发射分支 + 字符串偏移键校验 + G21-f 探针

---

## 1. 高层摘要（TL;DR）

- 对拍 PHP 8.5.8 后确认：int/float/true 的数组元素写是**可捕获 Error**（非 warning）；false 仍**Deprecated + 转数组**；字符串非数字键写是 **TypeError**；字符串 `[]` 追加是 **Error**。
- 修复前 AOT：上述全部静默（int/float/true 值不变）、`$x[]` 追加 **SIGSEGV**、`$s['k']=1` **静默错值**（`'1bc'`）。
- 修复：运行时双卫兵 + `array_set`/`array_push` 分支接入 + 异常路由；`php_array_vivify` 支持 false；null 根跟踪扩展 false。
- 验证：专项探针核心项全对齐；G21-f **7/7**，G21 全量 **37/37**；`zig build` / `zig build test` rc=0。
- 边界：字符串数字偏移 `++` 缺 Error、object 错误消息措辞（登记 §7.4）。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 错误语义 | 对齐 | int/float/true → `Error`；string 非数字键 → `TypeError`；string `[]` → `Error` |
| 内存安全 | 修复 | `array_push` 对非数组的 `asArray()` UB（SIGSEGV）消除 |
| false 根 | 修复 | Deprecated + 转数组（与 PHP 8.5.8 一致） |
| 热路径 | 不变 | 卫兵仅在 array_set 的 else 分支 / array_push 的非对象非数组分支 |
| 兼容性 | 无破坏 | 正常数组/对象/字符串偏移路径不走卫兵 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `runtime_lib_template.zig` | `php_array_write_type_guard`（null 静默 / false Deprecated / 其余 Error）；`php_array_push_type_guard`（string 专用 Error / null 静默 / false Deprecated / 其余 Error）；`php_array_vivify` 增加 false→[]+Deprecated；`php_string_offset_set` 非数字字符串键→TypeError |
| `native_linker.zig` | `array_set` else 分支调卫兵 + `hasException` 路由；`array_push` 拆出 `else if (!isArray())` 卫兵分支 + 路由 |
| `ir_generator.zig` | null 根跟踪扩展为 null/false 字面量 |
| `co_accept21_codegen_regressions.php` | f 组 7 项：Error/TypeError 消息精确匹配、false 转数组、数组对照 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 形态"]
        A1["$x=5; $x[k]=1 / $x[]=1"]
        A2["$x=false; $x[k]=1"]
        A3["$s='abc'; $s[k]=1"]
        A4["$a=[...]; $a[k]++（热路径）"]
    end
    subgraph IR["生成码分支"]
        B1["array_set：object / string / array / else"]
        B2["array_push：object / 非数组卫兵 / array"]
        B3["015 vivify（false ⇒ [] + Deprecated）"]
    end
    subgraph RT["运行时"]
        C1["php_array_write_type_guard"]
        C2["php_array_push_type_guard"]
        C3["php_string_offset_set（键校验）"]
        C4["throwThrowableDiscard → 可捕获"]
    end
    A1 --> B1 --> C1 --> C4
    A1 --> B2 --> C2 --> C4
    A2 --> B3
    A3 --> B1 --> C3 --> C4
    A4 --> B1
```

### 4.2 写回决策

```mermaid
flowchart LR
    S["数组元素写"] --> T{"值类型"}
    T -- 对象 --> O["offsetSet"]
    T -- 字符串 --> U{"键为数字?"}
    U -- 是 --> V["字符写 / 越界空格填充"]
    U -- 否 --> W["TypeError: Cannot access offset of type string on string"]
    T -- 数组 --> X["setByValue（热路径）"]
    T -- null --> Y["静默（015 建链接管变量根）"]
    T -- false --> Z["Deprecated（015 转数组）"]
    T -- "int/float/true" --> E["Error: Cannot use a scalar value as an array"]
```

### 4.3 执行时序（`$x = 5; $x['k'] = 1`）

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant Q as 生成码 array_set
    participant G as 运行时卫兵
    P->>Q: 写 $x['k']（x=int）
    Q->>Q: 非对象/非字符串/非数组 ⇒ else 分支
    Q->>G: php_array_write_type_guard(5)
    G-->>Q: throwThrowableDiscard("Error", "Cannot use a scalar value as an array")
    Q->>Q: hasException ⇒ cleanup + 路由到 try/catch
    Note over P: catch (Throwable) 捕获 Error 与 PHP 一致
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 运行时 | `runtime_lib_template.zig` | 卫兵只做类型分派与抛错，不写值；`throwThrowableDiscard` 统一可捕获异常；string 键校验在 `new_char` 判定后、`toInt()` 前，避免非数字键归 0 的错值 |
| 代码生成 | `native_linker.zig` | `array_set` else 分支：卫兵调用 + `hasException` + `generateCleanupCode` + handler 跳转/`return error.RuntimeError`；`array_push`：`else if (!reg.isArray())` 卫兵分支，之后才进入 COW+push（数组路径指令不变） |
| IR 生成 | `ir_generator.zig` | 简单赋值标记：`literal_null` 或 `literal_bool && k_false` ⇒ mark，其余 clear |
| 验收 | G21-f | `catch_msg` 捕获并比对 `get_class:message`；false 转数组断言；正常数组对照 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。数组/对象/字符串数字偏移路径的生成码与行为不变；仅标量/非法键形态从「静默」改为「抛 PHP 同款 Error/TypeError」。
- **变更影响范围及明细**：
  - 以前静默得到错误值的脚本（`$s['k']=1`）现在会抛 TypeError（与 PHP 一致）；依赖静默行为的非标准脚本属预期修正。
  - `$x[] = 1`（int 根）从崩溃改为可捕获 Error。
- **需要特别注意的点**：
  - 抛错前可能先出现读路径警告（`Trying to access array offset on int/false`），与 PHP 告警序列不同（值/异常语义一致）。
  - false 的 Deprecated 由 `php_array_vivify` 发出；若 015 未接管（非变量根）由卫兵兜底告警但无法转换。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 37 项全 `ok` + `G21 DONE`；
  3. 手写：`$x=5; try { $x['k']=1; } catch (Error $e) { echo $e->getMessage(); }` ⇒ `Cannot use a scalar value as an array`。

## 7. 遗留问题 / 潜在问题

- `$s[0]++`（字符串数字偏移自增）：PHP 抛 `Error: Cannot increment/decrement string offsets`，AOT 无错且不改值。
- object 作数组写：错误类一致（`Error`），消息为 `Call to undefined method X::offsetSet()`。
- 标量读路径告警措辞/序列与 PHP 不同（既有口径）。
- 720 全量未重跑（按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段 720 全量，确认 014/015 三批写回改造零漂移 | 全局回归 | 中 |
| P2 | 字符串数字偏移 `++` 类型卫兵（inc/compound 写回点检测字符串根） | 语义完整性 | 低 |
| P2 | object 作数组写消息对齐（先查 ArrayAccess，再决定 offsetSet / Error 文案） | 告警保真 | 中 |
| P2 | 标量读路径告警序列对齐（Undefined array key / Trying to access…） | 告警保真 | 中 |
