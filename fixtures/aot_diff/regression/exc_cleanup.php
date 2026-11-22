<?php
// AOT-CODEGEN-024 异常清理专项探针：析构时机 / 二次释放 / catch 上下文
class D {
    public $n;
    public function __construct($n) { $this->n = $n; echo "ctor{$n}\n"; }
    public function __destruct() { echo "dtor{$this->n}\n"; }
}

function thrower() {
    $a = new D('a');
    $b = new D('b');
    $c = new D('c');
    throw new RuntimeException('boom');
}

// 1) 栈展开析构顺序
try {
    thrower();
} catch (RuntimeException $e) {
    echo "caught:", $e->getMessage(), "\n";
}
echo "after1\n";

// 2) 循环内异常：每轮临时值清理
function loopThrow($i) {
    $t = new D("t{$i}");
    if ($i === 2) {
        throw new LogicException("loop{$i}");
    }
    return $t->n;
}
for ($i = 0; $i < 4; $i++) {
    try {
        echo loopThrow($i), "\n";
    } catch (LogicException $e) {
        echo "caught:", $e->getMessage(), "\n";
    }
}
echo "after2\n";

// 3) 覆盖写 + 异常：旧值应在覆盖点析构
function overwrite() {
    $x = new D('old');
    $x = new D('new');
    echo "overwritten\n";
    throw new Exception('ow');
}
try { overwrite(); } catch (Exception $e) { echo "caught:", $e->getMessage(), "\n"; }
echo "after3\n";

// 4) 嵌套调用链异常传播
function inner() { $p = new D('p'); throw new Exception('deep'); }
function outer() { $q = new D('q'); inner(); echo "unreachable\n"; }
try { outer(); } catch (Exception $e) { echo "caught:", $e->getMessage(), "\n"; }
echo "after4\n";

// 5) 数组/字符串临时值 + 异常
function tmps() {
    $arr = [];
    for ($i = 0; $i < 50; $i++) { $arr[] = "s{$i}" . $i; }
    $copy = $arr;
    $copy[0] = "x";
    throw new Exception('tmps');
}
try { tmps(); } catch (Exception $e) { echo "caught:", $e->getMessage(), "\n"; }
echo "after5\n";

echo "done\n";
