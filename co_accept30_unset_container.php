<?php
// 验收组30（AOT-CODEGEN-012 §275.4 D-4 容器面）：容器 unset 的对象析构时机
//   PHP 语义：容器移除元素/属性后，若该对象无其他持有者 ⇒ 立即 __destruct。
//   覆盖：数组元素 / 对象属性 / 仍被变量持有（不析构）/ 释放后析构 / 整数组 unset / 协程内 /
//        字符串键 mixed 存储 / 嵌套字面量与嵌套写 / 对象属性数组（set 与 push）/ 三层嵌套 /
//        packed→mixed 转换后的元素。
//   注：`unset($v)` 时容器仍持有对象的形态不在此列——`unsetGlobalVar` 的
//       php_force_destruct_if_object 既有机制会提前触发 __destruct（独立 P2 工单）。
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

// g) 字符串键（mixed 存储）数组元素唯一引用 ⇒ unset 即析构
$m = ['y' => new D30("g")];
unset($m['y']);
t30("g.mixed_key", count(D30::$log) === 6);

// h) 嵌套字面量元素 unset ⇒ 内层对象析构（原 P1 遗留）
$n = ['x' => ['y' => new D30("h")]];
unset($n['x']['y']);
t30("h.nested_literal", count(D30::$log) === 7);

// i) 嵌套写入（先建空壳）后 unset ⇒ 析构
$p = ['x' => []];
$p['x']['y'] = new D30("i");
unset($p['x']['y']);
t30("i.nested_set", count(D30::$log) === 8);

// j) 对象属性的数组元素：属性数组写 + unset ⇒ 析构
$oh = new stdClass();
$oh->arr = [];
$oh->arr['y'] = new D30("j");
unset($oh->arr['y']);
t30("j.prop_arr_set", count(D30::$log) === 9);

// k) 对象属性的数组追加：push + unset ⇒ 析构
$oh->arr[] = new D30("k");
unset($oh->arr[0]);
t30("k.prop_arr_push", count(D30::$log) === 10);

// l) 三层嵌套 unset ⇒ 析构
$s = ['a' => ['b' => ['c' => new D30("l")]]];
unset($s['a']['b']['c']);
t30("l.nested3", count(D30::$log) === 11);

// m) packed→mixed 转换后元素 unset ⇒ 析构（convertToMixed 所有权转移，无额外 retain）
$mix = [new D30("m")];
$mix['k'] = 1;                 // 触发 packed → mixed
unset($mix[0]);
t30("m.packed_to_mixed", count(D30::$log) === 12);

echo "D30 DONE\n";
