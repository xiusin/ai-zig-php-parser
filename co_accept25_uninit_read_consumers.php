<?php
// 回归探针 25（AOT-CODEGEN-015 §9.6）：消费读的未定义变量告警
//   `$x == 1;` / `!$x;` / `$x instanceof C;` 等结果被丢弃，但 PHP 仍发
//   Warning: Undefined variable（可被 set_error_handler 捕获）⇒ AOT 不得 DCE 掉读。
//   同时验证纯裸读 `$x;` 在 PHP/AOT 两侧都静默（不多告警）。
set_error_handler(function ($no, $str) { echo "WARN|$no|$str\n"; return true; });

// ---- main 顶层（全局表路径）----
$g_stmt;
$g_eq == 1;
!$g_not;
$g_add + 1;
2 * $g_mul;
$g_inst instanceof stdClass;
$g_cmp < 5;
$g_and && true;
(string)$g_cast;
(int)$g_cast2;
gettype($g_gt);
$g_tern = $g_cond ? 1 : 2;

echo "--- func ---\n";
// ---- 函数内（alloca/load 路径）----
function f_stmt() { $l_stmt; }
function f_eq() { $l_eq == 1; }
function f_not() { !$l_not; }
function f_add() { $l_add + 1; }
function f_cmp() { $l_cmp < 5; }
function f_and() { $l_and && true; }
function f_cast() { (string)$l_cast; }
function f_inst() { $l_inst instanceof stdClass; }
f_stmt(); f_eq(); f_not(); f_add(); f_cmp(); f_and(); f_cast(); f_inst();

echo "DONE\n";
