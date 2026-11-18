<?php
// 回归探针 27（AOT-CODEGEN-015 §9.6）：循环内未定义变量读
//   每次迭代都要告警（PHP 口径）；DCE/LICM 不得删除或提升读数。
//   l_loop0 的循环体一次都不执行 ⇒ 不得告警（提升到循环前会误报）。
set_error_handler(function ($no, $str) { echo "WARN|$str\n"; return true; });

function l_loop3() {
    $i = 0;
    if ($i > 100) { $u = 1; }
    while ($i < 3) {
        $i++;
        $u == 1;
    }
}
l_loop3();

function l_loop0() {
    $i = 10;
    if ($i > 100) { $u2 = 1; }
    while ($i < 3) {
        $i++;
        $u2 == 1;
    }
}
l_loop0();

echo "DONE\n";
