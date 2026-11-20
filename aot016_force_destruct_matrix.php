<?php
// AOT-CODEGEN-016 回归：全局变量 unset 不强制析构（AOT-CODEGEN-016 方案 A）
//   PHP 语义：unset($v) 只移除该符号对对象的引用，__destruct 由剩余引用计数归零触发。
//   覆盖：唯一引用（应析构）/ 另一变量 / 数组元素 / 对象属性 / 静态属性 / 闭包 use /
//        引用别名 / 持有者仍可安全使用 / 函数内 global unset / $GLOBALS 元素 / 形参 /
//        覆盖赋值 / 协程内 global unset（全局保留、不析构）。
//   断言失败 ⇒ exit(1)，由面板按期望退出码 0 捕获。
//   注：`global $g; unset($g)` 只解绑局部（PHP 语义）由 AOT-CODEGEN-017 一期修复，
//       本探针不再保留「删除全局表项」的旧诊断。
class A16 {
    public static $log = [];
    public $name;
    public $closed = false;
    public function __construct($n) { $this->name = $n; }
    public function __destruct() { A16::$log[] = $this->name; $this->closed = true; }
    public function touch() { return $this->name . ($this->closed ? "(closed)" : "(live)"); }
}
$GLOBALS['a16_fail'] = 0;
function a16_snap() {
    $r = A16::$log;
    A16::$log = [];
    return $r;
}
function a16_check($name, $cond) {
    if ($cond) {
        echo "ok " . $name . "\n";
    } else {
        $GLOBALS['a16_fail']++;
        echo "FAIL " . $name . "\n";
    }
}

// A) 唯一引用 ⇒ unset 即时析构
$v = new A16("A");
unset($v);
a16_check("a.unique_dtor", count(a16_snap()) === 1);

// B) 另一变量持有 ⇒ 不析构
$v = new A16("B");
$w = $v;
unset($v);
a16_check("b.var_holds", count(a16_snap()) === 0 && $w->touch() === "B(live)");

// C) 数组元素持有 ⇒ 不析构
$v = new A16("C");
$arr = ['k' => $v];
unset($v);
a16_check("c.arr_holds", count(a16_snap()) === 0 && $arr['k']->touch() === "C(live)");

// D) 对象属性持有 ⇒ 不析构
$h = new stdClass();
$v = new A16("D");
$h->p = $v;
unset($v);
a16_check("d.prop_holds", count(a16_snap()) === 0 && $h->p->touch() === "D(live)");

// E) 静态属性持有 ⇒ 不析构
class A16S { public static $s = null; }
$v = new A16("E");
A16S::$s = $v;
unset($v);
a16_check("e.static_holds", count(a16_snap()) === 0 && A16S::$s->touch() === "E(live)");

// F) 闭包 use 捕获持有 ⇒ 不析构
$v = new A16("F");
$fn = function () use ($v) { return $v->touch(); };
unset($v);
a16_check("f.closure_holds", count(a16_snap()) === 0 && $fn() === "F(live)");

// G) 引用别名持有 ⇒ 不析构
$v = new A16("G");
$r = &$v;
unset($v);
a16_check("g.ref_holds", count(a16_snap()) === 0 && $r->touch() === "G(live)");

// H) 提前析构会污染对象状态：unset 后仍应 live 且可重复使用
unset($r);   // 先释放 G 的引用别名（否则下方 $v 重新赋值会写穿 &$r 触发 G 析构）
a16_snap();  // 清掉 G 的析构记录
$v = new A16("H");
$hw = $v;
unset($v);
$h1 = $hw->touch();
$h2 = $hw->touch();
a16_check("h.use_after_unset", count(a16_snap()) === 0 && $h1 === "H(live)" && $h2 === "H(live)");

// I) 函数内 global 声明后 unset（外部仍持有）⇒ 不析构
$g = new A16("I");
$keep = $g;
function a16_unset_global_i() { global $g; unset($g); }
a16_unset_global_i();
a16_check("i.fn_global_held", count(a16_snap()) === 0 && $keep->touch() === "I(live)");
echo "i.global_exists=" . (isset($GLOBALS['g']) ? 1 : 0) . "\n"; // 关联差异诊断（PHP=1）

// J) $GLOBALS 元素 unset（外部持有）⇒ 不析构
$j = new A16("J");
$jk = $j;
unset($GLOBALS['j']);
a16_check("j.globals_elem_held", count(a16_snap()) === 0 && $jk->touch() === "J(live)");

// K) 形参 unset（局部路径对照）⇒ 不析构
function a16_unset_param_k($p) { unset($p); }
$k = new A16("K");
a16_unset_param_k($k);
a16_check("k.param_held", count(a16_snap()) === 0 && $k->touch() === "K(live)");

// P1) 覆盖赋值 ⇒ 旧值即时析构
$p3 = new A16("P3");
$p3 = null;
a16_check("p3.overwrite_dtor", count(a16_snap()) === 1);

// P4/P5) 协程内 unset 全局：global 声明只解绑局部 ⇒ 全局保留、均不析构
if (function_exists('go')) {
    $g4 = new A16("P4");
    function a16_coro_unset4() { global $g4; unset($g4); }
    go('a16_coro_unset4');
    go_wait_all();
    // AOT-CODEGEN-017 一期：global unset 不删全局 ⇒ 对象仍被全局持有，不析构
    a16_check("p4.coro_global_kept", count(a16_snap()) === 0 && isset($GLOBALS['g4']));

    $g5 = new A16("P5");
    $keep5 = $g5;
    function a16_coro_unset5() { global $g5; unset($g5); }
    go('a16_coro_unset5');
    go_wait_all();
    a16_check("p5.coro_held", count(a16_snap()) === 0 && $keep5->touch() === "P5(live)");
}

echo "A16 DONE\n";
exit($GLOBALS['a16_fail'] === 0 ? 0 : 1);
