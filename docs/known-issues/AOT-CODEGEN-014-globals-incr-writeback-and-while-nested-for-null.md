# `$GLOBALS[...]++` 不回写 & `while` 内嵌 `for` 外层累加器变 NULL

**问题 ID**: AOT-CODEGEN-014
**优先级**: P0（高，静默错值）
**状态**: ✅ 已修复（2026-11-12）
**发现日期**: 2026-11-11
**发现场景**: M3-2 抢占公平性验收探针 `co_accept20_preempt.php` 设计期（`--no-preempt` 零插桩下同样复现，与 M3-2 无关）
**来源登记**: 主工单 [AOT-CODEGEN-012 §279](AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)（已抽出独立立项）

---

## 一、AOT-CODEGEN-014-A：`$GLOBALS['x']++` 不回写

### 1.1 复现代码

```php
<?php
// 上下文 1：main
$GLOBALS['c'] = 0;
for ($i = 0; $i < 10; $i++) { $GLOBALS['c']++; }
echo "main=", $GLOBALS['c'], "\n";

// 上下文 2：普通函数
$GLOBALS['d'] = 0;
function plain_inc() { for ($i = 0; $i < 10; $i++) { $GLOBALS['d']++; } }
plain_inc();
echo "fn=", $GLOBALS['d'], "\n";

// 上下文 3：协程
$GLOBALS['e'] = 0;
function coro_inc() { for ($i = 0; $i < 10; $i++) { $GLOBALS['e']++; } }
go('coro_inc');
go_wait_all();
echo "coro=", $GLOBALS['e'], "\n";
```

### 1.2 实测读数（PHP 8.5.8 vs AOT）

| 上下文 | PHP | AOT | `--no-preempt` AOT |
|---|---|---|---|
| main | 10 | **0** | 0 |
| 普通函数 | 10 | **0** | 0 |
| 协程 | 10 | **0** | 0 |

- 直接赋值 `$GLOBALS['g1'] = 7;`（含协程内）能写回（AOT=7）⇒ 仅**自增/复合赋值**路径失效。
- `$GLOBALS` 元素与普通全局变量声明的读写路径不一致。

### 1.3 疑似根因

`$GLOBALS[...]` 元素取值产生 Ref/temp 后，RMW（`++`/`+=`）的目标未落回全局表（写回点丢失或写到了临时槽）。需审计：
- `native_linker.zig` 中 `$GLOBALS` 下标读取/自增的发射路径；
- `php_increment` / 复合赋值的 by-ref 目标解析；
- `getGlobalVar` / `setGlobalVar` 与 `$GLOBALS` 数组槽的绑定关系。

### 1.4 影响面

`$GLOBALS['k']++`、`$GLOBALS['k'] += n` 是常见 PHP 写法；当前会**静默**得到未更新值（计数器、累加器、状态机全部失效），不报错、不告警。

---

## 二、AOT-CODEGEN-014-B：`while` 内嵌 `for` 时外层累加器变 NULL

### 2.1 复现代码

```php
<?php
function f() {
    $s = 0;
    $n = 0;
    while (true) {
        $n++;
        if ($n > 100) { break; }
        for ($i = 0; $i < 300; $i++) {
            for ($j = 0; $j < 300; $j++) {
                $s += $i + $j;
            }
        }
    }
    return $s;
}
var_dump(f());
// PHP：int(2691000000)；AOT：NULL
```

### 2.2 隔离读数（main 上下文，无协程）

| 变体 | 结构 | AOT 结果 |
|---|---|---|
| a | 仅双层 `for` 累加 | 26910000 ✓ |
| b | `while (true) { if(..) break; 双层 for }` + 外层累加器 | **NULL** ✗ |
| c | time-budget `while` + 单层 `for` | 9944550 ✓ |
| d | time-budget `while` + 双层 `for`（`$s += 1`） | **NULL** ✗ |

- 协程上下文同样复现（`go(...)` 内同函数 ⇒ 经 channel 送出 NULL）。
- 触发条件：**外层 `while` 的循环体含内层 `for` 循环**，且累加器声明在 `while` 之外。

### 2.3 疑似根因

外层 `while` 回边处对「被内层循环修改的活跃变量」做 PHI/回退搬运时丢值（可能落入 `generateWhileFromLabels` 与嵌套循环的寄存器清扫路径，或 i64 快路径与通用路径混用）。需审计：
- `native_linker.zig` 的 `generateWhileFromLabels` / 嵌套 `generateCondBrBlock` 的 PHI 与 cleanup；
- 回边搬运序列（`reg_x.release(); reg_x = reg_y;`）是否覆盖被内层循环改写的寄存器。

---

## 三、处置建议

| 优先级 | 内容 | 影响面 | 落地成本 |
|---|---|---|---|
| P0 | 修 014-A `$GLOBALS[...]++` 写回 | 全局状态类脚本普遍静默错值 | 中（定位 `$GLOBALS` 元素 RMW 落点） |
| P0 | 修 014-B while+嵌套 for 累加器 NULL | 静默错值、难排查 | 中（PHI/回边搬运审计） |
| P1 | 修复后把两例加入 `fuzzy_scripts_720` 语料 + 协程探针回归 | 防复发 | 低 |
| P2 | 对 `$GLOBALS` 元素的 `++/+=/-=/` 全形态补单测（main/函数/协程） | 覆盖同类路径 | 低 |

## 四、备注

- 本工单两例均为**既有**缺陷：在 M3-2 之前的编译路径上同样复现（`--no-preempt`、无协程变体均可复现）。
- M3-2 验收探针 `co_accept20_preempt.php` 已刻意绕开这两种写法（单层 `for`），不阻塞抢占验证。

---

## 五、根因与修复（2026-11-12）

### 5.1 014-A：`$GLOBALS[...]++` 不回写

**根因**：`$GLOBALS` 数组是 `global_vars` 的**派生快照**（`getGlobalVar("$GLOBALS")` 每次读都 `syncGlobalsArray()` 清空重建）。简单赋值 `$GLOBALS[k] = v` 早在 IR 生成层被特判为 `global_set_dynamic`（`ir_generator.zig` 简单赋值分支），但 `++`/`--`/`+=`/`.=` 走的是 `array.get + php_increment/add + array.set` ⇒ 写入落在随时会被重建覆盖的快照副本上，全局表 `global_vars` 从未更新（读回时重建又回到旧值，故表现为恒 0）。

**修复**（`src/aot/ir_generator.zig`）：
- 新增 `tryEmitGlobalsElementWrite(target_node, value_reg)`：识别 `$GLOBALS[<单键>]` 左值，统一发 `global_set_dynamic`（按需补 `$` 前缀写回 `global_vars`）。
- 四个写回点全部接入：前置 `++/--`、后置 `++/--`、语句形复合赋值、表达式形复合赋值。
- `$GLOBALS` 读路径保持不变（仍由 `syncGlobalsArray` 从 `global_vars` 派生）⇒ `$x = 7; $GLOBALS['x']` 与 `$GLOBALS['x'] = 9; $x` 双向一致。

**验证**：main/普通函数/协程三上下文、`++`/前置 `++`/`+=`/`.=`/双向同步共 11 项，AOT 与 PHP 逐项一致（见 `co_accept21_codegen_regressions.php` a 组）。

### 5.2 014-B：`while` 内嵌 `for` 外层累加器 NULL

**根因**：`generateForFromLabels`（`native_linker.zig`）的「body 终止符 br 到非 exit/cond/loop ⇒ 嵌套控制流」分支，把 `last_be` 初始化为 `exit_idx`。当 for 是外层循环体的最后一条语句时，其「出口」是**外层循环的条件块**（如 `while_cond_0`），在块序中排在 for **之前** ⇒ `last_be < body_idx`，随后 `walk_end = min(end_idx, last_be + 1)` 折叠到 ≤ body_idx，递归步进区间为空 ⇒ **整个内层循环块从未发射**（累加器永不更新，最终返回 NULL）。IR 层与优化器输出均正确（双循环 + add 指令俱在），缺陷纯在发射器。

**修复**（`src/aot/native_linker.zig`）：
1. `last_be` 初值改为 `@max(exit_idx, body_idx)`（出口早于 body 时以 body 为窗口下界）。
2. 当调用方 `end_idx <= body_idx`（区间连 body 都盖不住）且 `last_be` 已按嵌套规则扩展时，`walk_end_be` 改以 `last_be + 1` 为准，避免 spill 区被截断。

**验证**：`while(true)+break` × 双层 for（2691000000）、time-budget while × 双层 for（非 NULL 且为 90000 整数倍）、while×while、for×while、foreach×for、三层 for 嵌套、协程内 while×双层 for（49500000），AOT 与 PHP 全部一致（见 `co_accept21_codegen_regressions.php` b 组）。

### 5.3 回归（2026-11-12 实测）

| 项 | 结果 |
|---|---|
| `co_accept21_codegen_regressions.php`（新增 G21） | **12/12 PASS**（a 组 7 + b 组 5） |
| 协程探针面板（含 G20 抢占 / G21 本修复） | **46/46 PASS** |
| `fuzzy_scripts_720/pass` 嵌套循环抽样 | **29/29 PASS**（0 fail / 0 skip；抽样含 f061 图算法、f177 图遍历、f178 数值精度等） |
| `zig build` / `zig build test` | rc=0 / rc=0 |

---

## 六、续修：`$GLOBALS` 嵌套容器 / 追加 / 自动建链（2026-11-12 第二批）

### 6.1 复现与隔离读数

| 形态 | PHP 8.5.8 | 修复前 AOT |
|---|---|---|
| `$a = ['b'=>1]; $GLOBALS['a']['b']++;` | `$a['b']==2` | ✓ 一致（共享数组原地变更） |
| `$GLOBALS['a']['c']['d'] = 3;` | 自动建链 | ✓ 一致 |
| `$GLOBALS['a'][] = 10;` | 追加到 `$a` | ✗ **丢失**（`$a` 不变） |
| `$GLOBALS['u']['k']++;`（`$u` 未定义） | `$u == ['k'=>1]` | ✗ **`$u` 仍未定义** |
| `$GLOBALS['v'][] = 8;`（`$v` 未定义） | `$v == [8]` | ✗ **`$v` 仍未定义** |
| `$q['k']++;`（`$q` 未定义，普通变量） | `$q == ['k'=>1]` | ✗ 仍 NULL（**通用缺陷，本批未修，见 6.4**） |

### 6.2 根因

1. **追加丢失**：`array_push` 对非 alloca 数组在 `ref_count > 2` 时克隆到临时寄存器（AOT-COW-001）；`$a` 在全局表与 `$GLOBALS` 快照中各持一份 ⇒ rc≥3 ⇒ 克隆后追加到克隆，原数组不变。而简单赋值的 push 分支收尾写回的是 `global_set("$GLOBALS", …)`（错误名字），全局表从未收到克隆。
2. **嵌套无写回、缺失根无建链**：简单赋值对多层 `$GLOBALS[...]` 走 `array_ensure + array_set`，依赖「快照数组与全局数组同指针、原地变更」的巧合；根为 null 时 `array_ensure` 只告警返回 null、`array_set` 跳过 ⇒ 写值丢失且不建链。

### 6.3 修复（`src/aot/ir_generator.zig`）

- 扩展 `tryEmitGlobalsElementWrite` 为**链式写回**：
  - ① 结构校验链根为 `$GLOBALS`（不评估键表达式）；
  - ② 键按「根→叶」收集；
  - ③ 单键非追加保持原 `global_set_dynamic` 热路径（零额外指令）；
  - ④ 链式/追加：`global_get_dynamic(k0)` 读根 → `identical(null)` + `select` + `array_new` 完成**缺失根建链** → 逐层 `array_ensure` → `array_set`/`array_push` → **自内向外回写** → `global_set_dynamic(k0)` 落全局表。
- 简单赋值 `.array_access` 分支在收集键前先调用该函数（命中即返回），替换原「仅单键」特判；前置/后置 `++/--`、语句/表达式复合赋值的 4 个写回点沿用同一函数 ⇒ 全形态同口径。

### 6.4 验证与边界

- 新探针组 G21-c（7 项）：`main_append` / `nested_rmw` / `deep_set_add_dot` / `autoviv_inc` / `append_undef` / `fn_deep` / `coro_nested` 全 PASS（G21 合计 **18/18**：a 7 + b 4 + c 7）。
- 三维链对拍（缺失根 / 中间层缺失 / 已有根）5/5 与 PHP 一致。
- 边界：缺失根的告警序列仍为 AOT 既有口径（`Undefined array key X` + `Trying to access array offset on null`，PHP 为 `Undefined global variable $X`）——值语义一致，措辞差异登记为已知豁免。
- **未修**：普通变量 `$q['k']++`（`$q` 未定义）仍不建链（通用 lvalue 路径，需评估对 `$arr[$k]++` 热路径的影响后再动，避免无回归覆盖下的风险扩散）。
