<?php
// 验收组21：AOT-CODEGEN-014 回归
//   a) `$GLOBALS['x']` 的 ++/+=/.=/前置++ 必须写回全局表（main / 普通函数 / 协程）
//   b) while 内嵌 for/while 的外层累加器不得丢失（此前返回 NULL）
function t($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

// ---- a) $GLOBALS 写回 ----
$GLOBALS['g_main'] = 0;
for ($i = 0; $i < 10; $i++) {
    $GLOBALS['g_main']++;
}
t("a.main_inc", $GLOBALS['g_main'] === 10);

$GLOBALS['g_fn'] = 0;
function fn_inc() {
    for ($i = 0; $i < 10; $i++) {
        $GLOBALS['g_fn']++;
    }
}
fn_inc();
t("a.fn_inc", $GLOBALS['g_fn'] === 10);

$GLOBALS['g_coro'] = 0;
function coro_inc() {
    for ($i = 0; $i < 10; $i++) {
        $GLOBALS['g_coro']++;
    }
}
go('coro_inc');
go_wait_all();
t("a.coro_inc", $GLOBALS['g_coro'] === 10);

$GLOBALS['g_add'] = 1;
$GLOBALS['g_add'] += 41;
t("a.add_assign", $GLOBALS['g_add'] === 42);

$GLOBALS['g_pre'] = 0;
++$GLOBALS['g_pre'];
t("a.pre_inc", $GLOBALS['g_pre'] === 1);

$GLOBALS['g_s'] = "a";
$GLOBALS['g_s'] .= "b";
t("a.dot_assign", $GLOBALS['g_s'] === "ab");

$gv = 5;
t("a.var_to_globals", $GLOBALS['gv'] === 5);

// ---- b) 循环嵌套 ----
function nested_while_for() {
    $s = 0;
    $n = 0;
    while (true) {
        $n++;
        if ($n > 100) {
            break;
        }
        for ($i = 0; $i < 300; $i++) {
            for ($j = 0; $j < 300; $j++) {
                $s += $i + $j;
            }
        }
    }
    return $s;
}
t("b.nested_sum", nested_while_for() === 2691000000);

function budget_nested() {
    $t0 = microtime(true);
    $s = 0;
    while (microtime(true) - $t0 < 0.02) {
        for ($i = 0; $i < 300; $i++) {
            for ($j = 0; $j < 300; $j++) {
                $s += 1;
            }
        }
    }
    return $s;
}
$bs = budget_nested();
t("b.budget_nested", $bs > 0 && $bs % 90000 === 0);

function while_while() {
    $s = 0;
    $a = 0;
    while ($a < 3) {
        $a++;
        $b = 0;
        while ($b < 3) {
            $b++;
            $s++;
        }
    }
    return $s;
}
t("b.while_while", while_while() === 9);

function coro_nested($ev) {
    $s = 0;
    $n = 0;
    while (true) {
        $n++;
        if ($n > 50) {
            break;
        }
        for ($i = 0; $i < 100; $i++) {
            for ($j = 0; $j < 100; $j++) {
                $s += $i + $j;
            }
        }
    }
    $ev->send($s);
}
$ev = new Channel(1);
go('coro_nested', $ev);
t("b.coro_nested", $ev->recv() === 49500000);
go_wait_all();

echo "G21 DONE\n";
