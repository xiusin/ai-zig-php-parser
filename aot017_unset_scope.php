<?php
// AOT-CODEGEN-017 回归：unset 变量的作用域归属
//   一期（方案 A + C）：
//     1) 函数内 `global $g; unset($g)` ⇒ 只解绑局部，全局保留
//     2) 函数内未声明 global 的同名 unset ⇒ 不得影响全局
//     3) 顶层 unset ⇒ 删除全局
//     4) unset($GLOBALS[k]) ⇒ 删除全局（$GLOBALS 与全局表同步）
//     5) 函数内 global unset 的对象 ⇒ 不提前析构，全局仍持有
//     6) 引用别名 ⇒ unset 后仍可用
//     9) 协程内 global unset ⇒ 全局保留、不提前析构（AOT 独有）
//   二期 B（local unbound 绑定）：
//     7) 函数内 global unset 后 `isset($g)` ⇒ false（全局 SET 不得泄漏）
//     8) 函数内 global unset 后重新赋值 ⇒ 写新局部，全局保留旧值
//    10) 函数内 global unset 后 `empty($g)` ⇒ true
//    11) 函数内 global unset 后 `$g++` ⇒ 新建局部 1，全局保留旧值
//    12) 再次 `global $g` 声明 ⇒ 重新绑定全局
//    13) 函数内 global unset 后数组元素写 ⇒ 新建局部数组根，全局保留旧值
//    14) 函数内 global unset 后复合赋值 ⇒ 新建局部，全局保留旧值
//   已知残余（不纳入断言）：
//     - 解绑后的普通读 `echo $g;` 暂不发射 "Undefined variable" 告警（返回 null）
//     - 解绑后创建引用（`$r = &$g` / `$g = &$src`）与按引用传参仍可能绑定全局槽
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

// 7/8) 二期 B：global unset 后局部绑定解除
$g7 = "G7";
function d17_f7() { global $g7; unset($g7); return isset($g7) ? "SET" : "UNSET"; }
d17_check("s7.local_isset_unset", d17_f7() === "UNSET");

$g8 = "OLD8";
function d17_f8() { global $g8; unset($g8); $g8 = "NEW8"; return isset($g8) ? $g8 : "UNSET"; }
$s8_local = d17_f8();
d17_check("s8.reassign_local_only", d17_ex("g8") === "OLD8" && $s8_local === "NEW8");

// 10) 解绑后 empty($g) 为 true
$g10 = "G10";
function d17_f10() { global $g10; unset($g10); return empty($g10) ? "EMPTY" : "NOTEMPTY"; }
d17_check("s10.local_empty_true", d17_f10() === "EMPTY");

// 11) 解绑后 $g++ ⇒ 新建局部（全局保留旧值）
$g11 = "OLD11";
function d17_f11() { global $g11; unset($g11); $g11++; return $g11; }
$s11_local = d17_f11();
d17_check("s11.inc_local_only", d17_ex("g11") === "OLD11" && $s11_local === 1);

// 12) 重新 global 声明 ⇒ 重新绑定全局
$g12 = "OLD12";
function d17_f12() { global $g12; unset($g12); global $g12; $g12 = "R12"; }
d17_f12();
d17_check("s12.rebind_global", d17_ex("g12") === "R12");

// 13) 解绑后数组元素写 ⇒ 新建局部数组根（全局保留旧值）
$g13 = "OLD13";
function d17_f13() { global $g13; unset($g13); $g13["k"] = "V13"; }
d17_f13();
d17_check("s13.array_local_root", d17_ex("g13") === "OLD13");

// 14) 解绑后复合赋值 ⇒ 新建局部（全局保留旧值）
$g14 = "OLD14";
function d17_f14() { global $g14; unset($g14); $g14 .= "-X"; return $g14; }
$s14_local = d17_f14();
d17_check("s14.compound_local_only", d17_ex("g14") === "OLD14" && $s14_local === "-X");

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
