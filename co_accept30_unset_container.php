<?php
// 验收组30（AOT-CODEGEN-012 §275.4 D-4 容器面）：容器 unset 的对象析构时机
//   PHP 语义：容器移除元素/属性后，若该对象无其他持有者 ⇒ 立即 __destruct。
//   覆盖：数组元素 / 对象属性 / 仍被变量持有（不析构）/ 释放后析构 / 整数组 unset / 协程内。
//   已知遗留（P2）：嵌套数组元素 `unset($n['x']['y'])` 后对象 rc 不归零（未纳入断言）。
class D30 {
    public static $log = [];
    public $t;
    public function __construct($t) { $this->t = $t; }
    public function __destruct() { D30::$log[] = $this->t; }
}

function t30($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

// a) 数组元素唯一引用 ⇒ unset 即析构
$a = [new D30("a")];
unset($a[0]);
t30("a.arr_elem", count(D30::$log) === 1);

// b) 对象属性唯一引用 ⇒ unset 即析构
$h = new stdClass();
$h->p = new D30("b");
unset($h->p);
t30("b.prop", count(D30::$log) === 2);

// c) 元素仍被变量持有 ⇒ unset 元素不析构
$keep = new D30("c");
$bag = [$keep];
unset($bag[0]);
t30("c.still_held", count(D30::$log) === 2);

// d) 释放变量 ⇒ 析构
unset($keep);
t30("d.keep_released", count(D30::$log) === 3);

// e) 整个数组 unset ⇒ 内含对象析构
$g = [new D30("e")];
unset($g);
t30("e.bag", count(D30::$log) === 4);

// f) 协程内数组元素 unset ⇒ 同样即时析构
function w30() {
    $x = [new D30("f")];
    unset($x[0]);
    $GLOBALS['d30_coro'] = count(D30::$log);
}
go('w30');
go_wait_all();
t30("f.coro_arr_elem", $GLOBALS['d30_coro'] === 5);

echo "D30 DONE\n";
