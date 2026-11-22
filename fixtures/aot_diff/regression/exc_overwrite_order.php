<?php
// AOT-CODEGEN-025 D1：覆盖写 + 局部变量析构时机（ow1/ow2 两形态）
// PHP 期望：dtorold 在覆盖点；dtornew 在作用域退出（ow1）或 return 后（ow2）
class D {
    public $n;
    function __construct($n) { $this->n = $n; echo "ctor{$n}\n"; }
    function __destruct() { echo "dtor{$this->n}\n"; }
}

function ow1() {
    $x = new D('old');
    $x = new D('new');
    echo "overwritten\n";
}
ow1();
echo "after1\n";

function ow2() {
    $x = new D('old');
    $x = new D('new');
    echo "read:", $x->n, "\n";
    echo "overwritten\n";
}
ow2();
echo "after2\n";

// 构造/析构交错（exc_cleanup case 1 最小化）
function thrower() {
    $a = new D('a');
    $b = new D('b');
    $c = new D('c');
    throw new RuntimeException('boom');
}
try { thrower(); } catch (RuntimeException $e) { echo "caught:", $e->getMessage(), "\n"; }
echo "after3\n";
