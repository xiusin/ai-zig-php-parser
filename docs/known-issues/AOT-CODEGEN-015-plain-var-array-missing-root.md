# AOT-CODEGEN-015：普通变量数组元素「缺失根」不建链 / 追加段错误

**登记**: 2026-11-16
**状态**: 已修复（含 2026-11-16 续修：已定义 null 根 / unset 后根）
**范围**: AOT codegen（`ir_generator.zig`）+ 运行时（`runtime_lib_template.zig`）+ 内建表（`native_linker.zig`）

---

## 一、缺陷现象

PHP 对「未定义变量作数组根」的写操作会自动建链（auto-vivify）；AOT 修复前静默丢值，追加形态甚至段错误。

| 形态（`$q` 此前从未定义） | PHP 8.5.8 | 修复前 AOT |
|---|---|---|
| `$q['k']++;` | `$q === ['k'=>1]` | 仍未定义（值为 null） |
| `++$q['k'];` | `['k'=>1]` | 同上 |
| `$q['k']--;` | `['k'=>null]`（null 递减无效） | 同上 |
| `$q['k'] += 5;` | `['k'=>5]` | 同上 |
| `$q['k'] .= "ab";` | `['k'=>"ab"]` | 同上 |
| `$q['a']['b']++;` | `['a'=>['b'=>1]]` | 同上 |
| `$q[] = 3;` | `[3]` | **SIGSEGV（rc=139）** |
| `$q['k'] = 9;` | `['k'=>9]` | `$q === null` |

- 触发条件：数组链根是**普通变量**且此前从未定义；`$GLOBALS` 根由 AOT-CODEGEN-014 处理，不在本单。
- 函数内同样复现；循环内（`for(...) $cnt['k']++;`）每轮都丢，最终恒为 null。

## 二、根因

1. **写回缺失**：前置/后置 `++/--` 与复合赋值的写回仅 `array_set(root, key, value)`；根值为 null 时 `array_set` 静默跳过，且没有「新建数组 + 写回变量」的步骤。
2. **追加段错误**：`array_push` 对非数组值直接 `asArray()`（Release 下 UB）⇒ null 根追加崩。
3. **读写不同源**：`generateVariable` 对「函数内未定义局部变量」的读回落 `global_get`（既有口径），若写回落到局部 alloca，则循环内每轮读到旧值 ⇒ 累加恒为单次结果。

## 三、修复

### 3.1 运行时（`src/aot/runtime_lib_template.zig`）

```zig
pub fn php_array_vivify(v: Value, allocator: Allocator) !Value
```
- `null` ⇒ 新建空数组；
- 已是数组 ⇒ 原样 `retain` 返回（**不分配**，热路径仅一次调用）；
- 非 null 非数组 ⇒ 原样返回（后续 `array_set/push` 静默跳过，不扩大标量自动转数组行为面）。

### 3.2 内建表（`src/aot/native_linker.zig`）

注册 `php_array_vivify`（`needs_allocator=true`、`may_raise=false`），使 IR `.call` 可直连运行时。

### 3.3 IR 生成（`src/aot/ir_generator.zig`）

新增 `tryEmitUndefinedArrayRootWrite(target_node, value_reg)`：

1. **结构校验**：链根为普通变量（排除 `$GLOBALS`/`$this`/属性/静态属性）；不评估键表达式。
2. **接管条件（保证热路径零退化）**：
   - 函数体：`lookupVarRegister(root) == null`（参数/已赋值局部均有 register）；
   - main：`!global_vars.contains(root)`（main 已赋值变量已登记）；
   - 排除引用变量 / `static` / 引用参数 / 已声明全局。
   - 注：`symbol_table.isDefined` 不可用——函数体未进入独立 scope，跨函数会泄漏（实测 `$n` 被其他函数定义后本函数被误判）。
3. **写回序列**：读根（保持既有告警）→ `php_array_vivify` → 逐层 `array_ensure`（追加到叶层 / 赋值到叶父层）→ `array_set`/`array_push` 写叶 → 自内向外 `array_set` 回写 → **`global_set(root, base)`**（与读路径回落 `global_get` 同源）；main 侧同步登记 `global_vars` 使后续语句回到既有热路径。
4. **接入点（5 处）**：简单赋值 `.array_access`、语句形复合赋值、表达式形复合赋值、前置 `++/--`、后置 `++/--`。

## 四、验证（2026-11-16）

| 项 | 结果 |
|---|---|
| 修复前探针（12 项） | 6 FAIL + `$q[]` 段错误 |
| 修复后探针 | **11/11 值断言 PASS**（第 12 项为下节边界） |
| 循环/函数/深层（3 项） | 3/3 PASS（100 轮自增、50 轮深层追加、函数内 30 轮累加） |
| G21-d 新增（6 项） | 6/6 PASS（main 四形态 / 函数循环 / 协程循环） |
| G21 全量 | **24/24**（a 7 + b 4 + c 7 + d 6），rc=0 |
| 已定义数组对照 | `$arr=['n'=>1]; $arr['n']++;` / 函数内同形 均 PASS（热路径未变） |

## 五、边界与未修

- **已定义但值为 null 的根**（`$z = null; $z['k']++;`）：已修复（2026-11-16 续，见 §六）。
- **`unset($q)` 后再作根**：已修复（2026-11-16 续，见 §六）。
- **标量根**（`$x = 5; $x['k']++`）：维持既有「静默跳过」口径，未对齐 PHP 的警告/自动转换。
- **作用域取舍**：函数内缺失根的写回落全局表（与既有读回落 `global_get` 同源）⇒ 该名字在运行期作为全局可见；PHP 语义为局部变量。这是与既有读路径一致的折中，跨函数同名冲突为已知边角。

## 六、续修：已定义 null 根 / unset 后根（2026-11-16）

### 6.1 机制

新增 **null 根跟踪**（编译期生成序，best-effort）：

| 事件 | 动作 |
|---|---|
| `$v = null;`（简单赋值 RHS 为 `.literal_null`） | `markMaybeNullVar($v)` |
| `$v = <其它表达式>;` | `clearMaybeNullVar($v)` |
| `unset($v);` | `markMaybeNullVar($v)` |
| 缺失根建链写回成功后 | `clearMaybeNullVar($v)`（已是数组） |

- 标记集合 `maybe_null_vars` 仅作**写回路径选择**：漏标/误标只影响走 RMW 还是原 `array_set`（RMW 对非 null/数组值同样正确），不改变语义。
- 接管条件扩展：已定义变量（`global_vars` / `var register`）**带 null 标记时也进入 015 建链路径**；未标记者仍走原热路径（零成本）。
- 写回存储按根的实际定义形态分流（读写同源）：
  - 已定义局部（非 main、非已声明全局、有 var register）⇒ `store` 回 alloca；
  - 未定义局部 / main / 已声明全局 ⇒ `global_set`。

### 6.2 验证（2026-11-16）

| 项 | 结果 |
|---|---|
| null 根专项探针（10 项：`++`/`+=`/`.=`/深层/追加/简单赋值/函数内/`unset`/null 后再赋数组/百轮循环） | **10/10**，AOT 与 PHP 8.5.8 全等 |
| G21-e 新增（6 项） | 6/6 PASS |
| G21 全量 | **30/30**（a 7 + b 4 + c 7 + d 6 + e 6），rc=0 |
| `zig build` / `zig build test` | rc=0 / rc=0 |

### 6.3 剩余边界

- 标量根（int/string/false）仍维持静默跳过口径。
- 跟踪为 best-effort：`@null`、括号包裹的 null、经动态路径置 null 的变量可能漏标 ⇒ 退回原路径（行为回到本单修复前的该形态，不产生新错误）。

