<?php
// AOT-CODEGEN-017 一期（方案 A + C）回归：unset 变量的作用域归属
//   覆盖（纳入断言）：
//     1) 函数内 `global $g; unset($g)` ⇒ 只解绑局部，全局保留
//     2) 函数内未声明 global 的同名 unset ⇒ 不得影响全局
//     3) 顶层 unset ⇒ 删除全局
//     4) unset($GLOBALS[k]) ⇒ 删除全局（$GLOBALS 与全局表同步）
//     5) 函数内 global unset 的对象 ⇒ 不提前析构，全局仍持有
//     6) 引用别名 ⇒ unset 后仍可用
//     9) 协程内 global unset ⇒ 全局保留、不提前析构（AOT 独有）
//   已知残余（二期 B，不纳入断言，仅诊断输出）：
//     7) 函数内 global unset 后 `isset($g)`：PHP UNSET / AOT SET
//     8) 函数内 global unset 后重新赋值：PHP 写新局部 / AOT 写全局
//   断言失败 ⇒ exit(1)，由面板按期望退出码 0 捕获。
class D17 {
    public static $log = [];
    public $name;
    public function __construct($n) { $this->name = $n; }
    public function __destruct() { D17::$log[] = $this->name; }
}
$GLOBALS['d17_fail'] = 0;
function d17_snap() { $r = D17::$log; D17::$log = []; return $r; }
function d17_ex($name) { return isset($GLOBALS[$name]) ? $GLOBALS[$name] : "MISSING"; }
function d17_check($name, $cond) {
    if ($cond) {
        echo "ok " . $name . "\n";
    } else {
        $GLOBALS['d17_fail']++;
        echo "FAIL " . $name . "\n";
    }
}

// 1) 函数内 global 声明后 unset：全局保留
$g1 = "G1";
function d17_f1() { global $g1; unset($g1); }
d17_f1();
d17_check("s1.fn_global_kept", d17_ex("g1") === "G1");

// 2) 函数内未声明 global 的同名 unset：不得影响全局
$g2 = "G2";
function d17_f2() { unset($g2); }
d17_f2();
d17_check("s2.fn_plain_no_touch", d17_ex("g2") === "G2");

// 3) 顶层 unset：删除全局
$g3 = "G3";
unset($g3);
d17_check("s3.main_removed", d17_ex("g3") === "MISSING");

// 4) unset($GLOBALS['g4'])：删除全局
$g4 = "G4";
unset($GLOBALS['g4']);
d17_check("s4.globals_elem_removed", d17_ex("g4") === "MISSING");

// 5) 函数内 global unset：对象不提前析构，全局仍持有
$g5 = new D17("G5");
function d17_f5() { global $g5; unset($g5); }
d17_f5();
d17_check("s5.no_premature_dtor", count(d17_snap()) === 0 && isset($GLOBALS['g5']));

// 6) 引用别名：global unset 后别名仍可用
$g6 = "G6";
$r6 = &$g6;
function d17_f6() { global $g6; unset($g6); }
d17_f6();
d17_check("s6.ref_alias_alive", isset($r6) && $r6 === "G6");

// 7/8) 已知残余诊断（不纳入断言）
$g7 = "G7";
function d17_f7() { global $g7; unset($g7); return isset($g7) ? "SET" : "UNSET"; }
echo "s7_local_isset=" . d17_f7() . "\n";          // PHP UNSET（二期 B 目标）
$g8 = "OLD8";
function d17_f8() { global $g8; unset($g8); $g8 = "NEW8"; }
d17_f8();
echo "s8_reassign=" . d17_ex("g8") . "\n";          // PHP OLD8（二期 B 目标）

// 9) 协程内 global unset：全局保留、不提前析构（AOT 独有）
if (function_exists('go')) {
    $g9 = new D17("G9");
    function d17_f9() { global $g9; unset($g9); }
    go('d17_f9');
    go_wait_all();
    d17_check("s9.coro_kept_no_dtor", count(d17_snap()) === 0 && isset($GLOBALS['g9']));
}

echo "D17 DONE\n";
exit($GLOBALS['d17_fail'] === 0 ? 0 : 1);
