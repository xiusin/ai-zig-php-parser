<?php
// 回归探针 28（AOT-CODEGEN-015 §9.6）：裸读语句变体的告警边界
//   `$x;`                ⇒ PHP 静默（AOT 不得多告警）
//   `@$x;`               ⇒ 标准流被抑制，但 handler 仍收到告警
//   `global $g; $g;`     ⇒ 已声明全局，静默
//   `static $s; $s;`     ⇒ 静态变量默认 null，静默
//   `$GLOBALS['k'];`     ⇒ 缺失发 Undefined global variable
set_error_handler(function ($no, $str) { echo "WARN|$no|$str\n"; return true; });

$u1;
@$u2;
$u3;
$u3 = 5;
$u3;

function f() {
    global $ug;
    $ug;
    $ug = 7;
    $ug;
    static $s1;
    $s1;
    $GLOBALS['u4'];
}
f();

echo "DONE\n";
