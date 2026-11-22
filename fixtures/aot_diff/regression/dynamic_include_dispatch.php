<?php
// AOT-CODEGEN-026 回归：Composer `$files` 形态
//   静态属性 = 32 位十六进制键 → .php 路径；foreach 中 `require $file` 是动态路径。
// 修复前：动态 include 直接抛 Error；或候选未入编译图 ⇒ 函数未定义。
class FixtureFileList
{
    public static $files = array(
        '6e3fae29631ef280660b3cdad06f25a8' => __DIR__ . '/lib/dyn_helper.php',
    );
}

foreach (FixtureFileList::$files as $id => $file) {
    require $file;
}

echo dyn_fixture_helper(), "\n";
