<?php
// AOT-CODEGEN-026 回归：Composer autoload.php 顶层控制流形态
//   外层 if → 前导简单 if → 嵌套 if（|| 短路结果直接作条件）+ elseif → 尾部 throw。
// 修复前该形态在 AST-direct 行走中遗留 if_then_/if_else_ 块，编译期报
// `[AST-DIRECT-FAIL] unprocessed blocks`。探针不依赖 headers_sent()/ini_get()，
// 只保留控制流形状，输出三段确定结果。

function composer_shape($v, $sapi, $sent, $display)
{
    if ($v < 50600) {
        if (!$sent) {
            echo "h";
        }
        $err = 'x';
        if (!$display) {
            if ($sapi === 'cli' || $sapi === 'phpdbg') {
                echo "cli";
            } elseif (!$sent) {
                echo "else";
            }
        }
        throw new RuntimeException($err);
    }
    return "ok";
}

try {
    echo composer_shape(1000, 'phpdbg', false, false), "\n";
} catch (RuntimeException $e) {
    echo ":", $e->getMessage(), "\n";
}
try {
    echo composer_shape(1000, 'fpm', false, false), "\n";
} catch (RuntimeException $e) {
    echo ":", $e->getMessage(), "\n";
}
echo composer_shape(99999, 'cli', false, false), "\n";
