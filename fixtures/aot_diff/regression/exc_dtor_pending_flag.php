<?php
// AOT-CODEGEN-025 D2：异常展开期析构体被异常旗标中断
// 期望：c, d1, d2, caught, after；AOT（修复前）：c, d1, caught, after（d2 丢失）
class E2 {
    public $pad;
    function __construct() { $this->pad = 1; echo "c\n"; }
    function __destruct() {
        echo "d1\n";
        echo "d2\n";
    }
}
function f2($i) {
    $t = new E2();
    if ($i === 1) throw new Exception("x");
    return $t->pad;
}
try { f2(1); } catch (Exception $e) { echo "caught\n"; }
echo "after\n";

// 原 exc_cleanup case 2 最小化：析构副作用整段丢失（dtort2）
class D {
    public $n;
    function __construct($n) { $this->n = $n; echo "ctor{$n}\n"; }
    function __destruct() { echo "dtor{$this->n}\n"; }
}
function loopThrow($i) {
    $t = new D("t{$i}");
    if ($i === 2) throw new LogicException("loop{$i}");
    return $t->n;
}
for ($i = 0; $i < 4; $i++) {
    try { echo loopThrow($i), "\n"; } catch (LogicException $e) { echo "caught:", $e->getMessage(), "\n"; }
}
echo "after2\n";
