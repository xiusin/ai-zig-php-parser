<?php
// 回归探针 26（AOT-CODEGEN-015 §9.6）：条件赋值变量的 __def_ 语义
//   `if (cond) $x = 1; $x == 2;` 中 $x 可能未定义，mem2reg 不得提升该 alloca
//   （提升会消灭 lowering 的 __def_ 检查 ⇒ 丢 Warning）。
set_error_handler(function ($no, $str) { echo "WARN|$no|$str\n"; return true; });

$cond = false;
if ($cond) { $c1 = 1; }
$c1 == 2;

function f_cond() {
    $cond = false;
    if ($cond) { $c2 = 1; }
    $c2 == 2;
}
f_cond();

function f_cond_use() {
    $cond = false;
    if ($cond) { $c3 = 1; }
    echo "v=" . ($c3 == 2 ? "y" : "n") . "\n";
}
f_cond_use();

// 动态变量读（$$name）：缺失必发 Undefined variable
$dn = 'g_dyn_missing';
$$dn;

function f_dyn() {
    $n = 'l_dyn_missing';
    $$n;
}
f_dyn();

echo "DONE\n";
