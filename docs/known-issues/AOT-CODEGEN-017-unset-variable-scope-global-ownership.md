# AOT-CODEGEN-017：unset 变量的作用域归属（`global` 声明 / 顶层 / `$GLOBALS` 元素）

**登记**: 2026-11-20
**状态**: 一期 + 二期 B 已修复（2026-11-20 / 2026-11-21）；残余口径见 §5.2
**范围**: AOT IR 生成 `unset($var)` 的作用域分流 + `global_stmt` 绑定模型 + `$GLOBALS` 元素 unset 的全局表同步
**基线**: AOT `793840c`（AOT-CODEGEN-016 方案 A 后）/ PHP 8.5.8

---

## 一、缺陷现象

PHP 的 `unset($v)` 语义随作用域变化：

- **顶层**：删除全局变量（`$GLOBALS` 同步消失）；
- **函数内 `global $g; unset($g)`**：只解除本函数内 `$g` 与全局变量的绑定，**全局变量保留**；
- **函数内未声明 `global` 的 `unset($g)`**：操作的是局部变量，**不得触碰同名全局**；
- **`unset($GLOBALS['k'])`**：删除全局变量。

AOT 把上述路径统一收敛到 `php_global_unset_var`（删除全局表项），导致四类语义偏差。

### 1.1 取证矩阵（`scope_unset.php`，PHP 8.5.8 ↔ AOT `793840c`）

| # | 场景 | PHP | AOT | 判定 |
|---|---|---|---|---|
| 1 | 函数内 `global $g1; unset($g1)` 后读全局 | `s1_fn_global=G1` | `s1_fn_global=MISSING` | **全局被误删** |
| 2 | 函数内 `unset($g2)`（未声明 global） | `s2_fn_plain=G2` | `s2_fn_plain=MISSING` | **跨作用域误删全局** |
| 3 | 顶层 `unset($g3)` | `MISSING` | `MISSING` | 一致 |
| 4 | `unset($GLOBALS['g4'])` | `MISSING` | `s4_globals_elem=G4` | **全局表未同步（反向）** |
| 5 | 函数内 global unset 的对象析构 | `s5_dtor=0 exists=1` | `s5_dtor=1 exists=0` | **提前析构** |
| 6 | `$r6 = &$g6;` 后函数内 global unset | `G6` | `G6` | 一致（别名仍持有） |
| 7 | 函数内 global unset 后 `isset($g7)` | `UNSET` | `UNSET` | 当前一致（AOT 因全局被删而 false，修复 §1 后会漂移，见 §五） |
| 8 | 函数内 unset 后重新赋值 `$g8 = "NEW8"` | `OLD8`（写新局部） | `NEW8`（写全局） | **绑定解除未建模** |
| 9 | 协程内 global unset（AOT 独有） | 不适用 | `s9_coro_dtor=1 exists=0` | **提前析构 + 全局消失** |

### 1.2 关键观察

- 场景 2 表明偏差不限于 `global` 声明：**任何函数内未定义局部变量的 unset 都可能误删同名全局**。
- 场景 4 是反向偏差：PHP 应删全局，AOT 只删了 `$GLOBALS` 数组元素（全局表未同步）。
- 场景 7 的「一致」是全局被删后的巧合；修复场景 1 后必须同步处理局部 `isset` 语义，否则会从一致变为不一致。
- 场景 8 暴露了更深的模型差异：PHP 的 `global $g` 是**引用绑定**，unset 后绑定解除、再赋值落回局部；AOT 直接 `global_set` 写全局，无法表达「绑定解除」。

## 二、根因

### 2.1 IR 生成（`ir_generator.zig` `unset($var)`）

```zig
if (self.getVarRegister(var_name)) |var_reg| {
    // 局部变量 / 形参：unset_var（仅解绑局部）
} else {
    // 「不在 var_registers 中」⇒ 视为全局变量
    emit .call php_global_unset_var(name);   // 删除全局表项
}
```

- `global_stmt`（`generateGlobalStmt`）只把名字加入 `self.global_vars` 集合，
  **不建立局部所有/绑定寄存器**；
- 因此函数内 `global $g; unset($g)` 的 `getVarRegister` 为 null ⇒ 落入全局删除分支；
- 函数内未声明 `global` 的同名 unset 同样为 null ⇒ 误删全局（场景 2）；
- `__main__` 顶层变量也在 `global_vars` 集合、无 var_register ⇒ 走同一分支，
  恰好符合顶层应删除的语义（场景 3），于是同一个分支承担了两种相反语义。

### 2.2 `unsetGlobalVar` 只删除全局表

`unsetGlobalVar`（`native_linker.zig` 模板）执行 `global_vars.fetchRemove(name)`；
AOT-CODEGEN-016 已删除其 force，但删除表项本身仍会让「全局变量」消失，
并让 rc 归零提前析构（场景 5/9）。

### 2.3 `$GLOBALS` 元素 unset 未回写全局表（场景 4）

`unset($GLOBALS['k'])` 走 `.array_unset`，只修改 `$GLOBALS` 数组副本；
PHP 中 `$GLOBALS` 是全局符号表的超全局视图，unset 元素即删除全局变量。
AOT 未建立「`$GLOBALS` 元素删除 → `global_vars.fetchRemove`」的同步。

### 2.4 绑定解除未建模（场景 8）

PHP `global $g` ≈ `$g = &$GLOBALS['g']` 的引用绑定：
unset 后绑定解除，后续 `$g = ...` 创建新的局部变量。
AOT 对 `global_vars` 集合内的变量读写直连全局表，没有「当前是否仍绑定」的状态。

## 三、影响面

| 维度 | 说明 |
|---|---|
| 触发面 | 函数/方法内对 `global` 声明变量或未定义局部变量的 `unset`；`unset($GLOBALS[k])`；协程内同形 |
| 后果 | ① 全局变量被误删（后续读取 `MISSING`/`null`）；② 对象提前析构（场景 5/9）；③ `$GLOBALS` 元素删除不生效于全局表（场景 4）；④ unset 后重新赋值写错目标（场景 8） |
| 不触发 | 顶层 unset（场景 3）、引用别名（场景 6，别名持有不影响删除语义） |
| 关联 | AOT-CODEGEN-016 §四（本单前置取证）；`$GLOBALS` 根链写回（AOT-CODEGEN-014） |

## 四、修复方案候选

| 方案 | 做法 | 覆盖场景 | 风险 / 成本 |
|---|---|---|---|
| **A（最小，推荐一期）** | `unset($var)` 作用域分流：`__main__` 维持删除全局；普通函数内「变量在 `global_vars` 集合」或「无 var_register」⇒ **不删全局**（no-op；已 unset 的局部走 `unset_var`） | 1 / 2 / 5 / 9 | 场景 7 将变为 `SET`（全局仍在）⇒ 需同步定义局部 `isset` 口径；场景 8 仍不一致。改动小、风险可控，但需确认 `isset` 漂移可接受或一并处理 |
| **B（完整，推荐二期）** | `global $g` 建立局部引用绑定（make_ref 到全局槽），unset 只解除绑定；读写经绑定 | 1~9 全部 | 改动 `global_stmt` / `getGlobalVar` / `global_set` / 闭包捕获 / 协程路径；成本高，需专项设计 |
| **C（独立子缺陷）** | `unset($GLOBALS[k])` 同步 `global_vars.fetchRemove(k)` | 4 | 低成本；注意 `$GLOBALS` 数组与全局表其他同步点（AOT-CODEGEN-014） |
| **D（分期）** | 一期 A + C；二期 B | 一期 1/2/4/5/9；二期 7/8 | 推荐路径 |

### 4.1 方案 A 的待确认点

1. 函数内 global unset 后 `isset($g)`：PHP `UNSET`；AOT 若 no-op 则 `getGlobalVarNoWarn` 读全局 ⇒ `SET`。
   - 需要决定：接受该残余差异（登记 P2），或引入「本函数已解绑集合」让 `isset/读` 返回未定义。
2. 函数内 unset 后重新赋值（场景 8）继续写全局：在方案 B 前无法根治，登记遗留。
3. 方案 A 不改变 `unsetGlobalVar` 的 force（已由 016 删除），只改「是否调用它」。

## 五、验收标准（方案 D 一期）

1. 场景 1 / 2 / 5 / 9：全局保留、对象不提前析构（PHP 逐行一致）。
2. 场景 3：顶层 unset 仍删全局。
3. 场景 4：`unset($GLOBALS[k])` 后 `$GLOBALS` 与全局表均不存在。
4. 场景 6：引用别名仍可用。
5. 场景 7 / 8：明确登记当前口径（一致/差异），不静默漂移。
6. `zig build test`、未初始化读 13/13、冒烟 22/22、面板 53/53、720 语料 67/0/1。
7. 新增回归探针（建议 `aot017_unset_scope.php`）纳入面板与冒烟。

### 5.1 一期修复落地（2026-11-20，方案 A + C）

- `ir_generator.zig` `unset($var)`：无局部绑定寄存器时按 `__main__` 分流——顶层删除全局；
  非 `__main__` 一律 no-op（`global $g; unset($g)` 只解绑局部；未声明 global 的未定义局部 unset 无效果）
  ⇒ 修场景 1 / 2 / 5 / 9。
- 新增 `tryEmitGlobalsElementUnset`：`unset($GLOBALS[k])` 改发 `php_globals_unset_dynamic(k)`；
  运行时函数删除 `global_vars` 表项（`$GLOBALS` 快照由 `syncGlobalsArray` 下次读取重建）
  ⇒ 修场景 4。
- 新增回归探针 `aot017_unset_scope.php`（PHP 6 断言 / AOT 7 断言含协程，失败 `exit(1)`），
  面板 **54 枚**、冒烟 **23 枚**；`Makefile` / `aot-ci.yml` 同步。
- 残余（二期 B）：场景 7（unset 后 `isset` 变 `SET`）、场景 8（重新赋值仍写全局），
  探针中保留诊断行、不纳入断言。

### 5.2 二期 B 修复落地（2026-11-21，编译期 unbound 绑定状态）

一期只解决了「不得删全局」，但 `global_vars` 仍把已解绑的名字当作全局直连。
二期 B 采用**编译期流不敏感**的绑定状态集合（不引入运行期引用绑定，风险与成本最小）：

- `IRGenerator.unbound_global_vars`：本函数内 `global $x` 绑定已被 unset 解除的名字集合。
  - `generateGlobalStmt` 重新声明 `global $x` ⇒ 从集合移除（重新绑定）；
  - 函数内 `unset($x)`（无局部绑定寄存器且名字在 `global_vars`）⇒ 加入集合；
  - 函数出口与 `global_vars` 同步清空；闭包/箭头函数保存-恢复（独立作用域）。
- 读（`generateVariable`）：解绑且有局部槽 ⇒ 读局部；无局部槽 ⇒ `const_null`
  （PHP「Undefined variable」读告警暂不发射，见残余）。
- 写：`$g = v` / 复合赋值 / `++`/`--`（前置与后置）/ `emitVariableStore` /
  数组元素根写回（`tryEmitUndefinedArrayRootWrite`）⇒ 解绑后一律新建/复用局部槽，不写全局。
- 静默读：`isset($g)`（单实参特判 + 多实参 `emitQuietIssetArg`）⇒ `false`；
  `empty($g)` ⇒ `true`。
- 覆盖场景：7 / 8，并新增 10（empty）/ 11（`++`）/ 12（重新 `global`）/
  13（数组元素写）/ 14（复合赋值）纳入探针断言。

**已知残余（登记，不纳入断言）**：

1. 解绑后的普通读（`echo $g;`）不发射 PHP 的「Undefined variable」告警（返回 null）。
2. 解绑后创建引用（`$r = &$g` / `$g = &$src`）与按引用传参（`foo($g)`）仍可能绑定/写回全局槽。
3. 编译期流不敏感：分支内 unset 会使该函数内后续所有同名读写都按解绑处理
   （与 `global_vars` 同为保守近似；如需精确需数据流分析）。

## 六、取证探针（内嵌，供修复时固化）

```php
<?php
class D17 {
    public static $log = [];
    public $name;
    public function __construct($n) { $this->name = $n; }
    public function __destruct() { D17::$log[] = $this->name; }
}
function snap() { $r = D17::$log; D17::$log = []; return $r; }
function ex($name) { return isset($GLOBALS[$name]) ? $GLOBALS[$name] : "MISSING"; }

$g1 = "G1"; function f1() { global $g1; unset($g1); } f1();
echo "s1_fn_global=" . ex("g1") . "\n";                 // PHP G1

$g2 = "G2"; function f2() { unset($g2); } f2();
echo "s2_fn_plain=" . ex("g2") . "\n";                  // PHP G2

$g3 = "G3"; unset($g3);
echo "s3_main=" . ex("g3") . "\n";                      // PHP MISSING

$g4 = "G4"; unset($GLOBALS['g4']);
echo "s4_globals_elem=" . ex("g4") . "\n";              // PHP MISSING

$g5 = new D17("G5"); function f5() { global $g5; unset($g5); } f5();
echo "s5_dtor=" . count(snap()) . " exists=" . (isset($GLOBALS['g5']) ? 1 : 0) . "\n"; // PHP 0 / 1

$g6 = "G6"; $r6 = &$g6;
function f6() { global $g6; unset($g6); } f6();
echo "s6_alias=" . (isset($r6) ? $r6 : "MISSING") . "\n"; // PHP G6

$g7 = "G7";
function f7() { global $g7; unset($g7); return isset($g7) ? "SET" : "UNSET"; }
echo "s7_local_isset=" . f7() . "\n";                   // PHP UNSET

$g8 = "OLD8";
function f8() { global $g8; unset($g8); $g8 = "NEW8"; } f8();
echo "s8_reassign=" . ex("g8") . "\n";                  // PHP OLD8

$g9 = new D17("G9");
function f9() { global $g9; unset($g9); }
if (function_exists('go')) {
    go('f9'); go_wait_all();
    echo "s9_coro_dtor=" . count(snap()) . " exists=" . (isset($GLOBALS['g9']) ? 1 : 0) . "\n"; // 期望 0 / 1
}
echo "D17 DONE\n";
```

**基线实测（`793840c`）**：

```
PHP: s1=G1 s2=G2 s3=MISSING s4=MISSING s5=0/1 s6=G6 s7=UNSET s8=OLD8
AOT: s1=MISSING s2=MISSING s3=MISSING s4=G4 s5=1/0 s6=G6 s7=UNSET s8=NEW8 s9=1/0
```

## 七、状态与后续

- [x] 取证（2026-11-20，AOT `793840c`，PHP 8.5.8）
- [x] 方案裁决（老铁 2026-11-20 批准一期 A + C）
- [x] 一期修复实施（场景 1/2/4/5/9 对齐）
- [x] 固化探针 `aot017_unset_scope.php` 到面板/冒烟
- [x] 二期 B：编译期 unbound 绑定状态（场景 7/8 对齐，新增 10~14 断言）
- [x] 二期 B 残余口径登记（读告警 / 引用绑定 / 流不敏感）
- [ ] 残余 1/2 的后续修复（读告警通道、引用绑定按作用域解绑）

---

**关联工单**: [AOT-CODEGEN-016 §四](AOT-CODEGEN-016-global-unset-force-destruct.md)（前置取证）、[AOT-CODEGEN-014](AOT-CODEGEN-014-globals-incr-writeback-and-while-nested-for-null.md)（`$GLOBALS` 写回）
**关联提交**: `793840c`（全局 unset 移除强制析构）
