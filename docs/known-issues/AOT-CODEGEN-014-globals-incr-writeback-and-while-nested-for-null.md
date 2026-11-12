# `$GLOBALS[...]++` 不回写 & `while` 内嵌 `for` 外层累加器变 NULL

**问题 ID**: AOT-CODEGEN-014
**优先级**: P0（高，静默错值）
**状态**: 未修复（2026-11-11 登记，待排期）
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
