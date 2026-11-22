<?php
// AOT-CODEGEN-025 D2 边界：析构体内抛异常覆盖外层异常（PHP 8.5.8 实测语义）
class DThrow {
    public $n;
    function __construct($n) { $this->n = $n; echo "ctor{$n}\n"; }
    function __destruct() { echo "dtor{$this->n}\n"; throw new Exception("from-dtor{$this->n}"); }
}
function f1() { $d = new DThrow('x'); throw new Exception('outer'); }
try { f1(); } catch (Exception $e) { echo "caught1:", $e->getMessage(), "\n"; }
echo "after1\n";

function f2() { $d = new DThrow('y'); }
try { f2(); } catch (Exception $e) { echo "caught2:", $e->getMessage(), "\n"; }
echo "after2\n";
