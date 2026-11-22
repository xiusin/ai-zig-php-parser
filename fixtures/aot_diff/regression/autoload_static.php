<?php
// AOT-CODEGEN-025 回归：静态 require 链 / __DIR__ / 类常量延迟绑定
// （p0_autoload + p1_container + const_lsb 的无 composer 等价形态）
$root = __DIR__;
// 两级静态链：main → child → base（base 不在此重复 require，避免类重复声明）
require __DIR__ . '/lib/child.php';

echo "dir:", basename($root), "\n";
echo "base:", Fixture\Base::VERSION, "\n";
echo "child:", Fixture\Child::VERSION, "\n";

$c = new Fixture\Child();
echo "self:", $c->selfV(), "\n";
echo "static:", $c->staticV(), "\n";
echo "isa:", ($c instanceof Fixture\Base ? "yes" : "no"), "\n";

$made = Fixture\Base::create(Fixture\Child::class);
echo "made:", $made->staticV(), "\n";
