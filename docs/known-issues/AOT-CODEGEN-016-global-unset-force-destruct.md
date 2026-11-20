# AOT-CODEGEN-016：全局变量 unset 无条件强制析构（容器/别名仍持有时提前触发 `__destruct`）

**登记**: 2026-11-19
**状态**: 已修复（2026-11-20，方案 A：删除 `unsetGlobalVar` 的 force，依赖引用计数自然归零）
**范围**: AOT 运行时模板 `unsetGlobalVar`（`native_linker.zig` 内嵌模板）+ 关联的 `global` 声明 unset 语义
**基线**: AOT `345b9a4`（D-4 嵌套 unset 修复后）/ PHP 8.5.8

---

## 一、缺陷现象

`unsetGlobalVar` 在 `val_ptr.release()` 之后**无条件**调用 `php_force_destruct_if_object(saved_val)`。
该函数只看「是否已析构」标记、**不看引用计数** ⇒ 只要对象还有其他任何持有者，
`unset($v)` 都会提前执行 `__destruct`。

### 1.1 取证矩阵（`force_destruct.php`，PHP↔AOT 逐行对拍）

| 场景 | 持有者 | PHP 输出 | AOT 输出 | 判定 |
|---|---|---|---|---|
| A 唯一引用 | 无 | `A_unique=[A#1]` | `A_unique=[A#1]` | 一致（不应作为 force 必要性的证据，见 §2.4） |
| B 另一变量 | `$w = $v` | `B_var_holds=[]` / `B_w_state=B(live)` | `B_var_holds=[B#2]` / `B_w_state=B(closed)` | **提前析构** |
| C 数组元素 | `$arr['k'] = $v` | `C_arr_holds=[]` / `C_arr_state=C(live)` | `C_arr_holds=[C#3]` / `C_arr_state=C(closed)` | **提前析构** |
| D 对象属性 | `$h->p = $v` | `D_prop_holds=[]` / `D_prop_state=D(live)` | `D_prop_holds=[D#4]` / `D_prop_state=D(closed)` | **提前析构** |
| E 静态属性 | `SH::$s = $v` | `E_static_holds=[]` / `E_static_state=E(live)` | `E_static_holds=[E#5]` / `E_static_state=E(closed)` | **提前析构** |
| F 闭包 use | `function () use ($v)` | `F_closure_holds=[]` / `F_closure_state=F(live)` | `F_closure_holds=[F#6]` / `F_closure_state=F(closed)` | **提前析构** |
| G 引用别名 | `$r = &$v` | `G_ref_holds=[]` / `G_ref_state=G(live)` | `G_ref_holds=[G#7]` / `G_ref_state=G(closed)` | **提前析构** |
| H 析构后使用 | `$w = $v` 后 `$w->touch()` | `H_before_use=[]` / `H_use=H(live)` | `H_before_use=[H#8]` / `H_use=H(closed)` | **提前析构 + 对象半死** |
| I 函数内 `global` unset（外部持有） | `$keep = $g` | `I_fn_global_unset=[]` / `I_keep_state=I(live)` | `I_fn_global_unset=[I#9]` / `I_keep_state=I(closed)` | **提前析构** |
| J `unset($GLOBALS['j'])` | `$jk = $j` | `[]` / `J(live)` | `[]` / `J(live)` | 一致（不走该路径） |
| K 形参 unset（对照组） | 调用方持有 | `[]` / `K(live)` | `[]` / `K(live)` | 一致（局部 `.unset_var` 无 force） |

对象状态 `closed` 由 `__destruct` 内的副作用置位（模拟关闭连接/释放资源/写审计日志）：

```php
public function __destruct() {
    FD::$seq++;
    FD::$log[] = $this->name . "#" . FD::$seq;
    $this->closed = true;          // 析构副作用：对象进入「已关闭」状态
}
```

### 1.2 正例取证（`force_destruct_pos.php`）

| 场景 | PHP | AOT | 判定 |
|---|---|---|---|
| P1 `__main__` 唯一引用 unset | `[P1#1]` | `[P1#1]` | 一致 |
| P2 函数内 `global $g2; unset($g2)` | `[]` | `[P2#2]` | **不一致（见 §四）** |
| P3 覆盖赋值 `$v = null` | `[P3#2]` | `[P3#3]` | 一致（序号差来自 P2） |
| P4 协程内 unset 全局唯一引用 | 不适用（PHP 无 `go()`） | `[P4#4]` | 符合预期 |
| P5 协程内 unset 全局 + 外部持有 | 不适用 | `[P5#5]` / `P5(closed)` | **提前析构** |

## 二、根因

### 2.1 代码路径

`native_linker.zig` 内嵌运行时模板 `unsetGlobalVar`（约 L2426-L2446）：

```zig
if (global_vars.getPtr(name)) |val_ptr| {
    const saved_val = val_ptr.*;
    runtime.php_weak_mark_dead(saved_val);      // ① 弱引用提前失效
    val_ptr.release(runtime.runtime_allocator); // ② rc-1，rc==0 时同步 deinit（释放内存）
    if (global_vars.fetchRemove(name)) |kv| { runtime.runtime_allocator.free(kv.key); }
    runtime.php_force_destruct_if_object(saved_val); // ③ 无条件强制析构（不看 rc）
}
```

`php_force_destruct_if_object`（`runtime_lib_template.zig` L31924）：

```zig
pub fn php_force_destruct_if_object(val: Value) void {
    if (!Value_isObject(val)) return;
    const obj = Value_asObject(val);
    if (php_is_destructed(obj)) return;   // 只查标记，不查 ref_count
    if (obj.class_meta) |meta| {          // ← 解引用对象内存
        if (meta.findMethodLookup("__destruct")) |lookup| {
            markDestructed(obj);
            _ = lookup.method.func(this_val, &.{}, obj.allocator) catch {}; // 立即执行
        } else markDestructed(obj);
    }
}
```

`PHPObject.deinit`（L32568-L32584）对已标记对象跳过 `__destruct`（防重复），
但**内存照常释放** ⇒ 析构只发生一次，时机错误。

### 2.2 为什么「无条件」是错的

PHP 的 `unset($v)` 只移除**这个符号**对对象的引用；对象是否析构由剩余引用计数决定
（Zend GC 的 `refcount==0` 语义）。AOT 在 rc 仍 > 0 时强制执行析构，
破坏了三件事：

1. `__destruct` 时机（应延后到最后一个引用消失）；
2. `__destruct` 副作用（资源关闭、状态置位、日志）提前发生；
3. 对象进入「已析构但内存/属性仍可访问」的半死状态（H 场景 `H(closed)`）。

### 2.3 潜在 UAF（顺序缺陷）

`val_ptr.release()` 在 rc==1 时同步走 `PHPObject.deinit()` → `allocator.destroy(self)`；
之后第 ③ 步 `php_force_destruct_if_object(saved_val)` 会解引用 `obj.class_meta`
⇒ **读取已释放内存**。当前未崩溃属侥幸（分配器未复用该块 / 读到旧值）。
即使保留 force，也必须先 force 再 release（注释原意与代码顺序相反）。

### 2.4 force 的历史必要性已减弱

注释称「AOT 中寄存器可能额外持有实现层引用，导致 refcount > 0」。但：

- D-4 系列（`f4453f6` / `ab79325` / `345b9a4`）已把容器写、属性写、属性数组写、
  mixed unset、packed→mixed 转换的临时引用逐一归还；
- 局部变量 unset（`.unset_var`）在没有 force 的情况下已与 PHP 对齐（K 场景、D-4 裁决）；
- A 场景（唯一引用）说明 `release` 本身可达 0 ⇒ force 在该场景是冗余的（且带 UAF）。

⇒ 需要实验确认「移除 force 后是否仍有『逻辑唯一但 AOT 实现层多持一份』的场景」，
实验方案见 §五。

## 三、影响面

| 维度 | 说明 |
|---|---|
| 触发面 | 对全局变量的 unset：`__main__` 顶层变量、`global $x` 声明变量、builtin `php_global_unset_var` 路径 |
| 不触发面 | 局部变量 `.unset_var`、`$GLOBALS[...]` 元素 unset（J 一致）、形参 unset（K 一致） |
| 持有者种类 | 另一变量 / 数组元素 / 对象属性 / 静态属性 / 闭包 use / 引用别名 / 协程外层变量（P5） |
| 可观测后果 | `__destruct` 提前；副作用提前；对象半死仍被使用；`WeakReference` 提前失效（`php_weak_mark_dead` 同点） |
| 内存安全 | release 后 force 解引用已释放对象 ⇒ 潜在 UAF（ReleaseFast 无检测） |
| 协程 | 协程内 unset 全局 + 外部持有 ⇒ 提前析构（P5） |

## 四、关联发现（已由 AOT-CODEGEN-017 一期修复）

PHP 中 `global $g; unset($g)` **只解除当前作用域的绑定，不删除全局变量**；
AOT `unsetGlobalVar` 曾 `fetchRemove` 删除全局表项。正例 P2 取证：
PHP `P2_fn_global_unique=[]`（全局仍在），AOT `[P2#2]`（已删除并析构）。

⇒ 该差异已拆为 [AOT-CODEGEN-017](AOT-CODEGEN-017-unset-variable-scope-global-ownership.md)，
一期（方案 A + C，2026-11-20）已修复：函数内 unset 不再触碰 `global_vars`。
本单探针 `aot016_force_destruct_matrix.php` 的 `i.global_exists` 诊断行已随之对齐（PHP/AOT 均 1）。

## 五、修复方案候选

| 方案 | 做法 | 优点 | 风险 / 成本 |
|---|---|---|---|
| **A（推荐）** | 删除 `unsetGlobalVar` 的 force，仅保留 `release` 自然析构；程序退出路径（对 `global_vars` 全量 force）保留 | 语义与 PHP 一致；消除 UAF；实现最小 | 若仍有「逻辑唯一 + 实现层多持」场景 ⇒ 析构推迟；需 720/面板/协程验证 |
| B | 调整顺序：先 force 再 release；并仅当对象 `ref_count == 1` 时 force | 兼顾实现层残留；消除 UAF | rc==1 仍可能是「容器持有」⇒ 无法完全对齐（C/D 场景 rc 可能为 1） |
| C | 保留 force，但引入「寄存器引用」与「逻辑持有」分离计数，仅逻辑引用为 0 时 force | 最精确 | 改动引用模型，成本高 |
| D | force 只对「非容器/非变量持有」场景生效 + `WeakReference` 不提前失效 | 折中 | 需要可查询的持有面信息，近似方案 C |

**方案 A 的先行实验（2026-11-19 已执行）**：
1. 注释 `unsetGlobalVar` 的 force，重建编译器；
2. `force_destruct.php` 实测：**A~K 全部与 PHP 逐行一致**（B~I 不再析构、对象保持 `live`；
   A 唯一引用仍 `[A#1]` ⇒ `release` 自然归零足够，force 冗余）；
3. `force_destruct_pos.php` 实测：P1 `[P1#1]` / P3 `[P3#3]` / P4 `[P4#4]` 仍即时析构；
   **P5 `[] / P5(live)` 修正**（原 `[P5#5] / closed`）；
   P2 仍为 `[P2#2]` ⇒ 属独立 `global` 声明语义（§四），非 force 引起；
4. `co_accept29` 5/5、`co_accept30` 13/13、`co_probe_dtor` 一致；
   未初始化读 **13/13**、协程冒烟 **21/21**；
5. 720 全量实测：**67 PASS / 0 FAIL / 1 SKIP**（f004 预存排除项），零漂移
   ⇒ 未出现「应析构而未析构」场景，方案 A 可落地。

### 5.1 修复落地（2026-11-20，方案 A）

- `src/aot/native_linker.zig` `unsetGlobalVar` 模板：删除 `php_force_destruct_if_object(saved_val)`，
  注释改为「引用计数归零才析构」口径并记录原 UAF 风险。
- 程序退出路径（`main` 收尾对 `global_vars` 全量 force）**保留**——那是脚本结束语义，不属本缺陷。
- 新增回归探针 `aot016_force_destruct_matrix.php`（16 断言：A~K + 覆盖赋值 + 协程 P4/P5），
  失败 `exit(1)`；已登记入面板（53 枚）与冒烟分组（22 枚）、`Makefile` / `aot-ci.yml` 同步。
- 关联差异保留诊断行 `i.global_exists`（PHP=1 / AOT=0），不纳入断言，待 `AOT-CODEGEN-017` 裁决。

## 六、验收标准

1. 取证矩阵 A~K 与 PHP 逐行一致（B~I 不析构且对象 `live`）。
2. 正例：P1/P3/P4 即时析构；P2 与 PHP 一致（`global` unset 不删全局）。
3. `co_accept29` / `co_accept30`（13 断言）全绿；协程面板 52/52；未初始化读 13/13。
4. 720 语料零漂移（67 PASS / 0 FAIL / 1 SKIP）。
5. 唯一引用 unset 不再出现「release 后 force 解引用已释放对象」的 UAF 路径。
6. 若保留 force，必须有 `ref_count` 判定与「先 force 后 release」的顺序修正。

## 七、取证探针（内嵌，供修复时固化）

### 7.1 `force_destruct.php`（主矩阵，PHP/AOT 均可跑）

```php
<?php
class FD {
    public static $log = [];
    public static $seq = 0;
    public $name;
    public $closed = false;
    public function __construct($n) { $this->name = $n; }
    public function __destruct() {
        FD::$seq++;
        FD::$log[] = $this->name . "#" . FD::$seq;
        $this->closed = true;
    }
    public function touch() { return $this->name . ($this->closed ? "(closed)" : "(live)"); }
}
function snap($tag) { echo $tag . "=[" . implode(",", FD::$log) . "]"; FD::$log = []; }
function show($tag, $obj) { echo $tag . "=" . $obj->touch() . "\n"; }

$v = new FD("A"); unset($v); snap("A_unique");                 // [A#1]
$v = new FD("B"); $w = $v; unset($v); snap("B_var_holds");      // []
show("B_w_state", $w);                                          // B(live)
$v = new FD("C"); $arr = ['k' => $v]; unset($v); snap("C_arr_holds"); // []
show("C_arr_state", $arr['k']);                                 // C(live)
$h = new stdClass(); $v = new FD("D"); $h->p = $v; unset($v); snap("D_prop_holds"); // []
show("D_prop_state", $h->p);                                    // D(live)
class SH { public static $s = null; }
$v = new FD("E"); SH::$s = $v; unset($v); snap("E_static_holds"); // []
show("E_static_state", SH::$s);                                 // E(live)
$v = new FD("F"); $fn = function () use ($v) { return $v->touch(); }; unset($v); snap("F_closure_holds"); // []
echo "F_closure_state=" . $fn() . "\n";                         // F(live)
$v = new FD("G"); $r = &$v; unset($v); snap("G_ref_holds");     // []
show("G_ref_state", $r);                                        // G(live)
$v = new FD("H"); $w = $v; unset($v); snap("H_before_use");     // []
show("H_use", $w); echo "H_use_again=" . $w->touch() . "\n";    // H(live)
$g = new FD("I"); $keep = $g;
function unset_global_i() { global $g; unset($g); }
unset_global_i(); snap("I_fn_global_unset");                    // []
show("I_keep_state", $keep);                                    // I(live)
$j = new FD("J"); $jk = $j; unset($GLOBALS['j']); snap("J_globals_unset"); // []
show("J_keep_state", $jk);                                      // J(live)
function unset_param_k($p) { unset($p); }
$k = new FD("K"); unset_param_k($k); snap("K_param_unset");     // []
show("K_state", $k);                                            // K(live)
echo "FD DONE\n";
```

### 7.2 `force_destruct_pos.php`（正例，含协程）

```php
<?php
class FP {
    public static $log = [];
    public static $seq = 0;
    public $name;
    public $closed = false;
    public function __construct($n) { $this->name = $n; }
    public function __destruct() { FP::$seq++; FP::$log[] = $this->name . "#" . FP::$seq; $this->closed = true; }
    public function touch() { return $this->name . ($this->closed ? "(closed)" : "(live)"); }
}
function snap($tag) { echo $tag . "=[" . implode(",", FP::$log) . "]"; FP::$log = []; }

$v = new FP("P1"); unset($v); snap("P1_main_unique");           // [P1#1]
$g2 = new FP("P2");
function f2() { global $g2; unset($g2); }
f2(); snap("P2_fn_global_unique");                              // PHP: []（全局仍在）
$v = new FP("P3"); $v = null; snap("P3_overwrite");             // [P3#n]
if (function_exists('go')) {
    $g4 = new FP("P4");
    function f4() { global $g4; unset($g4); }
    go('f4'); go_wait_all(); snap("P4_coro_unique");            // [P4#n]
    $g5 = new FP("P5"); $keep5 = $g5;
    function f5() { global $g5; unset($g5); }
    go('f5'); go_wait_all(); snap("P5_coro_held");              // []
    echo "P5_state=" . $keep5->touch() . "\n";                  // P5(live)
}
echo "FP DONE\n";
```

**基线实测（`345b9a4`）**：

- `force_destruct.php`：A 一致；**B~I 全部提前析构且 `closed`**；J/K 一致。
- `force_destruct_pos.php`：P1 一致；**P2 AOT 删除全局并析构**；P4 正常；**P5 提前析构**。

## 八、状态与后续

- [x] 基线取证（2026-11-19，AOT `345b9a4`，PHP 8.5.8）
- [x] 方案 A 实验（移除 force → 矩阵/正例/析构探针/未初始化读/冒烟/720 全量全绿）
- [x] 方案裁决与实施（2026-11-20 老铁批准，已删除 force）
- [x] 固化探针到仓库并纳入面板（`aot016_force_destruct_matrix.php`，面板 53 / 冒烟 22）
- [ ] 关联差异 `global $x; unset($x)` 的归属（待开 `AOT-CODEGEN-017`）

---

**关联工单**: [AOT-CODEGEN-012 §275.4 D-4 容器面](../../known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)
**关联提交**: `345b9a4`（D-4 嵌套 unset 引用账）、`ab79325`（D-4 容器面）、`f4453f6`（D-4 变量面）
