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
- **标量根**（`$x = 5; $x['k']++`）：已对齐 PHP 8.5.8 错误语义（2026-11-16 续2，见 §七）。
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

- 跟踪为 best-effort：`@null`、括号包裹的 null、经动态路径置 null 的变量可能漏标 ⇒ 退回原路径（行为回到本单修复前的该形态，不产生新错误）。

---

## 七、续2：标量根数组写的 PHP 8.5.8 错误语义（2026-11-16）

### 7.1 对拍真值（PHP 8.5.8，`set_error_handler` + `catch Throwable` 采集）

| 形态 | PHP 真值 | 修复前 AOT |
|---|---|---|
| `$x=5; $x['k']=1 / ++ / +=` | 抛 `Error: Cannot use a scalar value as an array` | 静默（值不变），部分带 `Trying to access array offset on int` |
| `$x=1.5 / true` 同上 | 同上 Error | 静默 |
| `$x=5; $x[]=1` | 同上 Error | **SIGSEGV（rc=139）** |
| `$x=false; $x['k']=1 / ++` | `Deprecated` + 转数组（`['k'=>1]`） | 静默保持 false |
| `$s="abc"; $s[0]="X"` | 写首字节（`'Xbc'`） | ✓ 已对齐 |
| `$s="abc"; $s[5]="x"` | 空格填充（`'abc  x'`） | ✓ 已对齐 |
| `$s="abc"; $s['k']=1` | 抛 `TypeError: Cannot access offset of type string on string` | **静默把 'k' 归 0 → `'1bc'`（错值）** |
| `$s="abc"; $s[]="x"` | 抛 `Error: [] operator not supported for strings` | 未测（同属 asArray UB 面） |
| `$s="abc"; $s[0]++` | 抛 `Error: Cannot increment/decrement string offsets` | `'abc'`（无错、无改值）**未对齐（边界）** |
| `$o=new stdClass(); $o['k']=1` | 抛 `Error: Cannot use object of type stdClass as array` | 抛 `Error: Call to undefined method stdClass::offsetSet()`（类相同、消息不同，**边界**） |

### 7.2 修复

| 文件 | 变更 |
|---|---|
| `runtime_lib_template.zig` | `php_array_vivify`：false ⇒ Deprecated + 新建数组；新增 `php_array_write_type_guard`（null 静默 / false Deprecated / 其余抛 Error）；新增 `php_array_push_type_guard`（string ⇒ `[] operator not supported for strings`，null 静默，false Deprecated，其余抛 Error）；`php_string_offset_set`：非数字字符串键 ⇒ `TypeError: Cannot access offset of type string on string` |
| `native_linker.zig` | `array_set` 的「非对象/非字符串/非数组」分支 ⇒ 调 `php_array_write_type_guard` + `hasException` 路由（可捕获）；`array_push` 非对象分支拆出 `else if (!isArray())` ⇒ `php_array_push_type_guard` + 路由，消除 `asArray()` UB 崩溃 |
| `ir_generator.zig` | null 根跟踪扩展为 **null/false 字面量**（`$v = false` 也允许 015 接管建链） |

### 7.3 验证

| 项 | 结果 |
|---|---|
| 标量根专项探针（int/float/true set、int append、false set/inc、str 数字偏移 set/越界、str 非数字键、object） | 核心值语义与错误类型 **全对齐**（见 7.1；str++/object 消息两项登记边界） |
| G21-f 新增（7 项：Error/TypeError 消息精确匹配、false 转数组、正常数组对照） | 7/7 PASS |
| G21-g 新增（7 项：前置/后置 `++/--`、`+=`、`.=`、正常字符写、数组对照） | 7/7 PASS |
| G21 全量 | **44/44**（a7+b4+c7+d6+e6+f7+g7），rc=0 |
| `zig build` / `zig build test` | rc=0 / rc=0 |

### 7.4 剩余边界

- **字符串数字偏移 `++/--`**：已修复（2026-11-17 续3，见 §7.5）。
- object 作数组写：可捕获类一致（`Error`），消息为 `Call to undefined method X::offsetSet()` 而非 `Cannot use object of type X as array`。
- `int_inc` 会在抛 Error 前额外打印一条 `Trying to access array offset on int` 警告（PHP 无）；`false_inc` 的 `Undefined array key "k"` 与 AOT `Trying to access array offset on false` 措辞不同——均为既有读路径告警口径，值/异常语义不受影响。

### 7.5 续3：字符串偏移 `++/--` / 复合赋值类型卫兵（2026-11-17）

PHP 8.5.8 真值：

| 形态 | PHP |
|---|---|
| `$s='abc'; $s[0]++ / ++$s[0] / $s[0]--` | `Error: Cannot increment/decrement string offsets` |
| `$s='abc'; $s[0] += 1 / $s[0] .= 'x'` | `Error: Cannot use assign-op operators with string offsets` |
| `$s='abc'; $s[0] = 'X'` | 正常字符写（不受影响） |

实现：

- 新增编译期跟踪 `maybe_string_vars`：简单赋值 RHS 为 `.literal_string` ⇒ 标记，其余 ⇒ 清除（只影响卫兵是否插入，漏标退回现状）。
- 新增 `emitStringOffsetRootGuard(target_node, is_op)`：链根为普通变量且被标记时，读根并调运行时卫兵（`.call` 自动异常路由）。
- 复合赋值在**读操作数/算术之前**插卫兵（`+=` 不会先抛 `Unsupported operand types`）；`++/--` 在写回前插卫兵。
- 运行时：`php_string_offset_inc_guard` / `php_string_offset_op_guard`（非字符串直通，字符串抛对应 Error）。

验证：专项探针对拍 PHP **9/9 全等**（含未标记字符串退回现状）；G21-g 7/7；G21 全量 44/44；`zig build` / `zig build test` rc=0。

剩余边界：仅覆盖「变量最近一次赋值为字符串字面量」；经函数返回/拼接等动态来源的字符串退回现状（不抛 Error、不改值）。

---

## 八、续4：告警 / 提醒语义对齐（2026-11-17）

### 8.1 对拍真值（PHP 8.5.8，`set_error_handler` 采集）

| 形态 | PHP 真值 | 修复前 AOT |
|---|---|---|
| 读 `$x['k']`（int/float/true/false/null） | `Trying to access array offset on <type>` | ✓ 一致（措辞本就相同） |
| 读 `$s['k']`（字符串非数字键） | `TypeError: Cannot access offset of type string on string` | ✓ 一致 |
| 读 `$a['k']`（数组缺键） | `Undefined array key "k"`（带引号） | ✓ 一致 |
| 读 `$zz`（未定义变量） | `Undefined variable $zz` | ✓ 一致 |
| 读 `$GLOBALS['gg']`（缺失） | **`Undefined global variable $gg`** | ✗ `Undefined array key "gg"` |
| `$x=5; $x['k']++` | 仅 `Error: Cannot use a scalar value as an array` | ✗ 先多一条 `Trying to access array offset on int` |
| `$x=null; $x['k']++` | `Undefined array key "k"` | ✗ `Trying to access array offset on null` |
| `$q['k']++`（`$q` 未定义） | `Undefined variable $q` + `Undefined array key "k"` | ✗ 第二条为 `Trying ... on null` |
| `$x=false; $x['k']++` | `Deprecated` + `Undefined array key "k"` | ✗ `Trying ... on false` + `Deprecated`（内容齐、顺序反） |

### 8.2 修复

| 文件 | 变更 |
|---|---|
| `ir.zig` | `global_get_dynamic` 增 `via_globals: bool = false`（`$GLOBALS[k]` 读专用告警口径） |
| `native_linker.zig` | `getGlobalVar` 重构为 `getGlobalVarImpl(name, comptime global_ctx)`，新增 `getGlobalVarGlobal` / `getGlobalVarDynamicGlobal`（缺失 ⇒ `Undefined global variable $x`）；`.global_get_dynamic` 按 `via_globals` 分派 |
| `ir_generator.zig` | `generateArrayAccess`：`$GLOBALS[k]` 读改走 `global_get_dynamic(via_globals)`（isset/coalesce 独立静默路径不受影响）；新增 `maybe_num_vars` 跟踪（int/float/true 字面量）与 `emitScalarNumRootOpGuard`（读前按运行期类型抛 Error）；新增 `generateIncReadOperand`：null/false/未定义根的 `++/复合` 读走 `php_array_read_for_inc`（`Undefined array key` 口径），其余走常规读；015 建链写回对未定义根用 `global_get(no_warn)` 静默读根，消除重复 `Undefined variable` |
| `runtime_lib_template.zig` | 新增 `php_scalar_array_op_error`（int/float/true ⇒ Error，数组/字符串/null/false 直通）、`php_array_read_for_inc`（null/false ⇒ `Undefined array key "<k>"`；其余转 `php_array_get` 常规语义，保证首轮转换后的循环累加正确） |

### 8.3 验证

| 项 | 结果 |
|---|---|
| 告警专项探针（16 个形态逐行 diff） | 与 PHP **仅剩 1 处顺序差**（false 根的 Deprecated/Warning 先后），内容全等 |
| G21-h 新增（4 项：int 无读告警 / null 缺键告警 / 未定义变量告警计数 / `$GLOBALS` 缺失措辞） | 4/4 PASS |
| G21 全量 | **48/48**（a7+b4+c7+d6+e6+f7+g7+h4），rc=0 |
| `zig build` / `zig build test` | rc=0 / rc=0 |

### 8.4 剩余边界

- **`$x=false; $x['k']++` 告警顺序**：已修复（2026-11-17 续5，见 §8.5）。
- 数字根卫兵仅对「字面量赋值标记」生效：经函数返回/动态来源的 int/float/true 根仍会先出现读告警再抛写 Error（PHP 只有 Error）。
- 未定义根的第二次 `Undefined variable` 已消除（静默读根）；跨函数同名标记不接管（避免误抛）。

### 8.5 续5：false 根告警顺序（2026-11-17）

PHP 真值：`$x=false; $x['k']++` ⇒ `Deprecated: Automatic conversion of false to array is deprecated` **先**，`Warning: Undefined array key "k"` **后**。

实现（不引入跨语句状态）：

| 位置 | 行为 |
|---|---|
| `php_array_read_for_inc` | false 根 ⇒ **静默**返回 null（不再发 Undefined array key）；null 根保持原口径 |
| `php_array_vivify` | false ⇒ 发 Deprecated + 新建数组（原有行为，时机=写回开头） |
| `php_false_inc_key_warn`（新） | false 根 ⇒ 发 `Undefined array key "<k>"`；由写回在 vivify 之后调用 |
| `tryEmitUndefinedArrayRootWrite` | 新增 `is_inc_op` 参数；`++/--` 与复合赋值的 4 个写回点传 `true`（在 vivify 后补发键告警），简单赋值传 `false` |

验证：false 专项探针 6 形态（`inc_false` / `set_false` / `append_false` / `inc_null` / `inc_undef` / `loop_false`）与 PHP **逐行 NO_DIFF**；G21-h 增 `h.false_order`（断言 Deprecated 下标 < 键告警下标）⇒ G21 **49/49**；`zig build` / `zig build test` rc=0。

剩余边界：动态来源（非字面量赋值）的 false 根不接管，告警序列退回现状（内容可能缺键告警）。

---

## 九、G21 编译耗时超时排查（2026-11-17）

### 9.1 现象与测量

| 探针 | 编译耗时（wall / user，负载 ~4.6） | 生成码 |
|---|---|---|
| 最小脚本（echo） | 15.7s / 14.1s | 44KB（1.3K 行） |
| 旧 G21（a~g，44 断言） | 151s / 136.6s | 14.4MB（302K 行），`__main__` 291,737 行 |
| h-only 独立探针 | 34.4s / 31.4s | — |
| **当前 G21（a~h，49 断言）** | **420s / 377.4s** | **19.1MB（397K 行），`__main__` 385,610 行** |

- h 组仅 52 行 PHP，却使 `__main__` 增 32%（+93,873 行），编译时间增 175%（超线性）。
- 优化级别：生成码 >200KB ⇒ 编译器自动切 `ReleaseFast`（`native_linker.zig` 37323 启发式）；巨型单函数在 ReleaseFast 下 LLVM 优化超线性。

### 9.2 根因

h 组把 `set_error_handler(closure)` ×2、`try/catch`、`$GLOBALS[...]` 建链/RMW 直接写在**主作用域** ⇒ 全部内联进 `__main__`；同时每个 `hasException` 路由都复制一份 cleanup，主函数体膨胀到 385K 行。

### 9.3 处置

- h 组整体包进 `function h_group() { ... }`，`__main__` 只保留一次调用。
- 结果：编译 **420s → 158s（-62%）**；G21 **49/49 PASS**，rc=0。
- **续（2026-11-17）：f/g 组同上函数化**（`f_group()` / `g_group()`，闭包全部移出主作用域）：
  编译 **158s → 75.9s**，生成码 15.0MB/311K 行 → **11.1MB/231K 行**，
  `__main__` 311,451 → **207,559 行**；G21 仍 **49/49 PASS**。累计较初始 420s **-82%**。
- 附带修正：h 组 `$hg = $GLOBALS['h_missing_global'];` 的读取结果改为参与断言（`$hg === null`）。
  原因：`global_get_dynamic` 在优化器中被判无副作用（`optimizer.zig` `hasSideEffects`），
  未使用的局部读取会被 DCE ⇒ 告警丢失（主作用域因写全局保留，函数内未使用局部则被删）。

### 9.4 已知边界与后续

- **未使用的全局读告警可能被 DCE**：`global_get` / `global_get_dynamic` 均判无副作用；裸语句仅 `@expr;` 有 release 锚点（F-125-c）。把读告警当副作用会抑制 DCE/LICM，需性能评审后再定。
- 主作用域 a~e 组仍贡献 `__main__` 约 20.8 万行；若后续再遇编译耗时，可按同法把各组主体函数化（当前 76s 已满足迭代需求，暂不继续）。
- 探针编写规范建议：**闭包 / try-catch / 大量 `$GLOBALS` 链式写应放入命名函数**，避免 `__main__` 巨型化。

### 9.5 评估：`global_get_dynamic` 读告警的副作用模型（2026-11-17）

**现状判定**（`optimizer.zig`）：

| 机制 | 现状 | 影响 |
|---|---|---|
| `hasSideEffects` | `global_get` / `global_get_dynamic` ⇒ **false** | DCE 删除未使用的全局读 ⇒ 告警丢失（h.globals_missing 在函数内实测失败；主作用域因写全局变量保留）——**已由下方方案 A 在 DCE 判据兜底** |
| LICM | `isLoopInvariant` 兜底 `areOperandsInvariant`，其 switch **无** `global_get*` 分支 ⇒ `else => false` | **不提升**全局读（与实测一致） |
| CSE | `hashExpression` 无 `global_get*` 分支 ⇒ `return 0` | **不参与** CSE |
| 内联器 | 使用 `hasSideEffects` 本体 | 若改本体将改变内联决策 |

**实测**（>200KB 生成码 ⇒ `ReleaseFast`，LICM/CSE/DCE 全开）：

- 循环内缺失全局读（3 次迭代）⇒ AOT 告警 **3 次**，与 PHP 一致（LICM 未提升、CSE 未合并）。
- 循环内 `$g++` + 读 `$g` ⇒ 输出 `1,2,3,4,5` 与 PHP 一致（无陈旧值提升）。

**方案对比**：

| 方案 | DCE 保留告警 | LICM/CSE 语义 | 性能影响 | 成本 | 结论 |
|---|---|---|---|---|---|
| **A. DCE 局部放宽**（仿 F-45 `isRaisableArithmetic`） | ✅ | 不变（本就未提升/未合并） | 零 | ~15 行 | **推荐** |
| B. `hasSideEffects = true` | ✅ | 不变 | 影响内联器决策 | 2 行 | 需性能评审，不推荐 |
| C. 仅探针改用读取结果 | ❌ 未修根因 | — | 零 | 0 | 仅规避 |

**方案 A 已落地（2026-11-17）**：

1. 新增 `isObservableGlobalRead(inst)`：仅 `global_get_dynamic` ⇒ true（`$GLOBALS[k]` 读缺失必发
   `Undefined global variable $k`）。**不纳入 `global_get`**：实测 PHP 8.5.8 对普通裸变量读 `$x;`
   **不告警**（无副作用），保持可 DCE 与 PHP 一致。
2. DCE Phase 3 删除条件追加 `and !self.isObservableGlobalRead(inst)`；未改 `hasSideEffects` 本体。
3. 验证：
   - 小探针 `set_error_handler` + `$GLOBALS['no_x'];` + `$undef_y;` ⇒ PHP/AOT 输出**逐行一致**
     （仅 `Undefined global variable $no_x`；`$undef_y;` 两版都不告警）。
   - G21 增 `h.unused_global_read` 断言（函数内裸 `$GLOBALS[...]` 读告警保留）⇒ **50/50 PASS**，
     编译 85s（+9s，含新增断言与机器负载）。
   - `zig build` / `zig build test` rc=0。
   - 720 语料 `$GLOBALS` 0 次、裸变量语句 0 条 ⇒ 零漂移（静态预判，未重跑全量）。

**统计观测（`c53d346`）**：`OptimizationStats` 新增 `dead_instructions_kept_for_warnings`，
DCE 命中「因告警保留」分支时累加；`OptimizationStats.print` 与 `--verbose` 面板各输出一行。
探针（1 条裸 `$GLOBALS['no_x'];`）实测 `kept = 1` / `removed = 0`，运行输出 `OK`；
单测覆盖取值与 `resetStats` 归零。纯观测，无语义/性能影响。

**结论**：方案 A 落地完成；未改 `hasSideEffects` 本体（避免经内联器影响性能）。

### 9.6 审计：其余「零副作用」标注是否承载可观测告警（2026-11-18）

**范围**：`hasSideEffects` 全部判 `false` 的指令（optimizer.zig:3467-3516），逐个对照
PHP 8.5.8 实测（`set_error_handler` 捕获）与 AOT 对拍。

**审计矩阵**（「自身可观测」＝结果被丢弃时该指令本身是否发告警/可抛）：

| 指令族 | IR 生成点 | 自身可观测 | 操作数读可告警 | 结论 |
|---|---|---|---|---|
| `add/sub/mul/div/mod/pow/neg/bit_*/shl/shr` | 有 | 可抛 TypeError / DivisionByZero | 是 | 已由 `isRaisableArithmetic` 覆盖（F-45） |
| `eq/ne/lt/le/gt/ge/identical/not_identical/spaceship` | 有 | 否（比较不抛） | **是** | 自身无需白名单；操作数读需保留（见下） |
| `and_/or_/xor_/not` | 有 | 否 | **是** | 同上 |
| `const_*` / `const_missing` | 有 | 否（`initMissing` 内部哨兵） | 否 | 无需 |
| `param/capture_get/arg_count/has_arg` | 有 | 否 | 否 | 无需 |
| `cast` | 仅 optimizer 常量折叠生成 | 常量 cast 无告警 | 源码 cast 走 `call`（有副作用） | 无需 |
| `move` | 有 | 否 | 否 | 无需 |
| `type_check` | **无生成点** | 否 | 否 | 无需 |
| `get_type` | 有 | 否 | 否 | 无需 |
| `box/unbox` | box 有；unbox 无生成点 | 否（内部表示） | 否 | 无需 |
| `phi/select/alloca/make_ref/nop` | 有 | 否 | 否 | 无需 |
| `strlen/array_count` | **无生成点**（`strlen()`/`count()` 走 call） | — | — | 无需 |
| `instanceof/implements_interface` | 有 | 否 | **是** | 自身无需；操作数读需保留 |
| `global_get`（`no_warn=false`） | 有 | **是**（`Undefined variable $x`） | — | **需纳入（新发现）** |
| `global_get_dynamic` | 有 | **是**（`Undefined global variable`） | — | 已纳入（§9.5） |
| `load`（`func.var_names` 命中） | 有 | **是**（`Undefined variable $x`，lowering:24096） | — | **需纳入（新发现）** |
| 常量读（裸常量标识符） | 走 `call`/`getGlobalVar`（内部 `php_undefined_constant`） | 可抛 Error | — | 天然有副作用，无需 |

**新发现（P0 缺陷 A：DCE 删除普通变量未定义读）**

- 触发形态：读的**结果被丢弃**（消费者是 `eq`/`not`/`instanceof` 等不抛指令），单轮 DCE 因
  Phase 1 已把被删消费者的操作数标记 used 而侥幸保留；**多轮 DCE**（ReleaseFast `max_iterations=5`）
  下一轮把读当死代码删除。
- 实测（`audit_zero_side.php`，`--optimize=release-fast`）：PHP 输出 11 条 main 告警 + 7 条函数告警，
  AOT 只剩 6 + 6；丢失 `$g_eq`/`$g_not`/`$g_inst`/`$g_cmp`/`$g_and`。ReleaseSmall 单轮下 main 正常。
- 关键判据（PHP 实测）：`$x;` 纯裸读**不告警**（该语句在 IR 生成阶段即被丢弃，`f_stmt` 函数体为空），
  而 `$x == 1;`/`!$x;`/`$x instanceof C;` 等**消费读**告警 ⇒ 白名单只保留「读指令」不会造成多告警。

**新发现（P0 缺陷 B：mem2reg 提升消灭 defined 检查）**

- 触发形态：条件赋值变量（`if (cond) $x = 1;`）的 alloca 被 mem2reg 提升 ⇒ `__def_` 检查随
  alloca/load 消失 ⇒ 告警永久丢失（与 DCE 无关）。
- 实测（`audit_cond.php`）：PHP 有 `$c1/$c2/$c3` 三条告警；AOT ReleaseSmall 仅 `$c1`；
  `--aot-disable-pass=dce` 后仍缺 `$c2/$c3` ⇒ 首因在 mem2reg，DCE 为次因。
- 伴随现象（`audit_licm.php`，ReleaseFast）：不可达分支赋值被折叠后，残留指令引用
  **无定义的寄存器**（IR `eq reg_17`，reg 17 无 def），lowering 兜底 initNull ⇒ 静默丢告警。

**新发现（P0 缺陷 C：内联器未迁移 PHP 变量名映射，回归脚本捕获）**

- 触发形态：函数经 CFG 清理（不可达 if 块删除）变**单块**后被内联；`inlineFunction` 克隆指令
  但未迁移 `callee.var_names` ⇒ 内联副本的 alloca/load 无名 ⇒ lowering 不生成 `__def_`、
  DCE 也不按「未初始化读」保留 ⇒ 告警丢失。
- 实测：`co_accept26` 的 `f_cond()` 在 `--optimize=release-fast` 下丢 `$c2` 告警
  （release-small 正常）；逐 pass 禁用以 `--aot-disable-pass=inline`/`mem2reg`/`cfg` 均恢复，
  最终定位为 inline 后 `var_names` 缺失。修复：克隆后按 `reg_map` 把 `callee.var_names`
  迁移进 `caller.var_names`。

**修复方案（P0 已落地，2026-11-18）**

| 层 | 方案 | 影响面 | 成本 |
|---|---|---|---|
| DCE | `isObservableGlobalRead` → `isObservableUninitRead(func, inst)`：`.global_get && !no_warn`、`.global_get_dynamic`、`.load && func.var_names.contains(op.ptr.id)` | 只多保留「结果被丢弃的未初始化读」，量小 | 低（~10 行 + 单测） |
| IR 生成 | `generateStatement` 新增 `.variable => {}`：纯裸读语句 `$x;` 不生成读指令（PHP 实测静默），避免白名单保留策略造成多告警 | 仅豁免「直接是变量节点」的语句；`$GLOBALS[k];`、`$$x;`、`$x == 1;` 不豁免 | 低（4 行） |
| mem2reg | 提升前对 `func.var_names` 命中的 alloca 做前向 must-defined 数据流分析（IN=前驱 OUT 交集，entry 未定义；块内按指令序判定 load），存在可能未定义的 load ⇒ 不提升 | 条件赋值变量保留 home 槽；参数 alloca 在 entry 有 store ⇒ 不受影响；非 PHP 变量不做检查，原提升力度不变 | 中（~80 行，复用既有块结构） |
| 内联器 | `inlineFunction` 克隆后按 `reg_map` 迁移 `callee.var_names` → `caller.var_names` | 内联副本的 `__def_`/DCE 判据恢复；只增名字映射条目 | 低（~10 行） |

**回归固化（`7d033ce`）**：新增 `co_accept25~28_uninit_read_*.php` 四枚探针与
`scripts/run_uninit_read_regressions.sh`（四枚探针 × **release-small / release-safe /
release-fast** 三档 PHP↔AOT 逐行 diff + G21 rc/断言校验；退出码 0/1/2；
`--only`/`--skip-g21`/`--keep`）。首次运行即捕获缺陷 C，修复后 **13/13 PASS**。

**落地验证（2026-11-18）**：

- 探针 1（零副作用消费读，ReleaseSmall / ReleaseFast）：PHP ↔ AOT **逐行一致**
  （11 条 main + 7 条函数告警全保留；裸读 `$g_stmt;`/`$l_stmt;` 不多告警）。
- 探针 2（条件赋值后读）：PHP ↔ AOT 逐行一致（`$c1/$c2/$c3` 三条告警齐全）。
- 探针 3（循环内未定义读，ReleaseFast）：3/3 条告警一致（无悬挂引用）。
- 探针 4（`@$x;` / `global $g;` / `static $s;` / `$GLOBALS[k];`）：逐行一致。
- G21：**50/50 PASS**；`zig build` / `zig build test` rc=0（新增 2 个单测：
  `isObservableUninitRead` 判据、mem2reg 保留可能未定义变量 alloca）。

**结论**：`constant`/`type_check`/`cast`/`strlen`/`array_count` 等 P1 提名项**均无需纳入白名单**
（无生成点或天然走 call）；真正的缺口是 **`global_get`（no_warn=false）与 `load`（var_names 命中）**，
且 mem2reg 是更前置的丢失路径 —— 三者已按 P0 落地修复。






