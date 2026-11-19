<?php
// 验收组29（AOT-CODEGEN-012 §275.4 D-4）：unset 立即触发 __destruct
//   PHP 语义：unset 掉对象的最后一枚引用 ⇒ 立即调用 __destruct（不是等 GC/脚本结束）。
//   覆盖：main 唯一引用 / 未 unset 存活 / 非对象 unset / 协程内 unset / 重复 unset 幂等。
class D29 {
    public static $log = [];
    public $tag;
    public function __construct($t) {
        $this->tag = $t;
    }
    public function __destruct() {
        D29::$log[] = $this->tag;
    }
}

function t29($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

// a) 唯一引用 unset ⇒ 立即析构
$o = new D29("a");
unset($o);
t29("a.unset_immediate", count(D29::$log) === 1 && D29::$log[0] === "a");

// b) 未 unset ⇒ 此刻不析构
$k = new D29("b");
t29("b.alive", count(D29::$log) === 1);

// c) unset 非对象不崩、不产生析构
$x = [1, 2, 3];
unset($x);
$s = "str";
unset($s);
t29("c.non_object", count(D29::$log) === 1);

// d) 协程内 unset 同样即时析构
function worker29() {
    $w = new D29("coro");
    unset($w);
    $GLOBALS['d29_coro'] = count(D29::$log);
}
go('worker29');
go_wait_all();
t29("d.coro_unset_immediate", $GLOBALS['d29_coro'] === 2);

// e) 重复 unset 幂等（不二次析构、不崩）
$r = new D29("e");
unset($r);
unset($r);
t29("e.double_unset", count(D29::$log) === 3);

echo "D29 DONE\n";
