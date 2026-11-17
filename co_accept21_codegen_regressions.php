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

// ---- c) $GLOBALS 嵌套容器 / 追加 / 自动建链（★AOT-CODEGEN-014 续）----
$GLOBALS['c_arr'] = ['b' => 1];
$GLOBALS['c_arr'][] = 10;
t("c.main_append", $GLOBALS['c_arr'][0] === 10 && $c_arr[0] === 10);

$GLOBALS['c_g'] = ['x' => 1];
$GLOBALS['c_g']['x']++;
$GLOBALS['c_g']['x'] += 5;
t("c.nested_rmw", $c_g['x'] === 7);

$GLOBALS['c_deep'] = [];
$GLOBALS['c_deep']['a']['b'] = 3;
$GLOBALS['c_deep']['a']['n'] = 1;
$GLOBALS['c_deep']['a']['n'] += 2;
$GLOBALS['c_deep']['a']['s'] = "x";
$GLOBALS['c_deep']['a']['s'] .= "y";
t("c.deep_set_add_dot", $c_deep['a']['b'] === 3 && $c_deep['a']['n'] === 3 && $c_deep['a']['s'] === "xy");

$GLOBALS['c_auto']['k']++;
t("c.autoviv_inc", isset($c_auto) && $c_auto['k'] === 1);

$GLOBALS['c_append_undef'][] = 8;
t("c.append_undef", isset($c_append_undef) && $c_append_undef[0] === 8);

function fn_globals_deep() {
    $GLOBALS['c_fn']['a']['b'] = 4;
    $GLOBALS['c_fn']['a']['b']++;
    $GLOBALS['c_fn']['list'][] = "z";
    return $GLOBALS['c_fn']['a']['b'];
}
$r = fn_globals_deep();
t("c.fn_deep", $r === 5 && $c_fn['a']['b'] === 5 && $c_fn['list'][0] === "z");

function coro_globals_nested() {
    for ($i = 0; $i < 4; $i++) {
        $GLOBALS['c_coro']['n'] += 2;
        $GLOBALS['c_coro']['list'][] = $i;
    }
}
go('coro_globals_nested');
go_wait_all();
t("c.coro_nested", $GLOBALS['c_coro']['n'] === 8 && count($c_coro['list']) === 4);

// ---- d) 普通变量数组元素缺失根建链（★AOT-CODEGEN-015）----
$d1['k']++;
$d1['k'] += 4;
$d1['s'] .= "ab";
t("d.main_inc_add_dot", $d1['k'] === 5 && $d1['s'] === "ab");

$d2['a']['b']++;
$d2['a']['list'][] = 7;
t("d.deep_inc_append", $d2['a']['b'] === 1 && $d2['a']['list'][0] === 7);

$d3[] = 3;
t("d.append_root", $d3[0] === 3);

$d4['k'] = 9;
t("d.simple_set", $d4['k'] === 9);

function fn_undef_root() {
    for ($i = 0; $i < 50; $i++) {
        $m['k'] += 2;
    }
    $m['a']['b'][] = 1;
    return $m;
}
$rm = fn_undef_root();
t("d.fn_loop", $rm['k'] === 100 && $rm['a']['b'][0] === 1);

function coro_undef_root() {
    for ($i = 0; $i < 20; $i++) {
        $n['k']++;
        $rows['a'][] = $i;
    }
    $GLOBALS['d_coro_ok'] = ($n['k'] === 20 && count($rows['a']) === 20);
}
go('coro_undef_root');
go_wait_all();
t("d.coro", $GLOBALS['d_coro_ok'] === true);

// ---- e) 已定义 null 根 / unset 后的数组元素写（★AOT-CODEGEN-015 续）----
$e1 = null;
$e1['k']++;
$e1['k'] += 4;
$e1['s'] .= "ab";
t("e.null_inc_add_dot", $e1['k'] === 5 && $e1['s'] === "ab");

$e2 = null;
$e2['a']['b']++;
$e2['a']['list'][] = 7;
t("e.null_deep_append", $e2['a']['b'] === 1 && $e2['a']['list'][0] === 7);

$e3 = null;
$e3['k'] = 9;
t("e.null_set", $e3['k'] === 9);

$e4 = null;
for ($i = 0; $i < 100; $i++) {
    $e4['k']++;
}
t("e.null_loop", $e4['k'] === 100);

$e5 = ['k' => 1];
unset($e5);
$e5['k'] += 3;
t("e.unset_root", isset($e5) && $e5['k'] === 3);

function fn_null_unset() {
    $x = null;
    $x['k']++;
    unset($x);
    $x['k'] += 2;
    return $x;
}
$re = fn_null_unset();
t("e.fn_null_unset", $re['k'] === 2);

// ---- f) 标量根数组写：PHP 8.5.8 错误语义（★AOT-CODEGEN-015 续2）----
function catch_msg($fn) {
    try {
        $fn();
        return "NO_THROW";
    } catch (Throwable $e) {
        return get_class($e) . ":" . $e->getMessage();
    }
}

// ★编译耗时：整组包进函数，避免闭包在 __main__ 内联导致生成码膨胀。
function f_group() {
    t("f.int_set", catch_msg(function () {
        $x = 5;
        $x['k'] = 1;
    }) === "Error:Cannot use a scalar value as an array");
    t("f.float_set", catch_msg(function () {
        $x = 1.5;
        $x['k'] = 1;
    }) === "Error:Cannot use a scalar value as an array");
    t("f.true_set", catch_msg(function () {
        $x = true;
        $x['k'] = 1;
    }) === "Error:Cannot use a scalar value as an array");
    t("f.int_append", catch_msg(function () {
        $x = 5;
        $x[] = 1;
    }) === "Error:Cannot use a scalar value as an array");
    t("f.str_key", catch_msg(function () {
        $s = "abc";
        $s['k'] = 1;
    }) === "TypeError:Cannot access offset of type string on string");

    $fb = false;
    $fb['k'] = 1;
    t("f.false_convert", is_array($fb) && $fb['k'] === 1);
    t("f.array_ok", f_array_ok() === 2);
}

function f_array_ok() {
    $a = ['n' => 1];
    $a['n']++;
    return $a['n'];
}

// ---- g) 字符串数字偏移 ++/--/复合赋值 ⇒ Error（★AOT-CODEGEN-015 续3）----
// ★编译耗时：整组包进函数（同 f 组）。
function g_group() {
    t("g.post_inc", catch_msg(function () {
        $s = "abc";
        $s[0]++;
    }) === "Error:Cannot increment/decrement string offsets");
    t("g.pre_inc", catch_msg(function () {
        $s = "abc";
        ++$s[0];
    }) === "Error:Cannot increment/decrement string offsets");
    t("g.post_dec", catch_msg(function () {
        $s = "abc";
        $s[0]--;
    }) === "Error:Cannot increment/decrement string offsets");
    t("g.add_assign", catch_msg(function () {
        $s = "abc";
        $s[0] += 1;
    }) === "Error:Cannot use assign-op operators with string offsets");
    t("g.dot_assign", catch_msg(function () {
        $s = "abc";
        $s[0] .= "x";
    }) === "Error:Cannot use assign-op operators with string offsets");
    t("g.string_set_ok", g_str_set_ok() === "aYc");
    t("g.array_inc_ok", g_array_inc_ok() === 2);
}

function g_str_set_ok() {
    $s = "abc";
    $s[1] = "Y";
    return $s;
}

function g_array_inc_ok() {
    $a = ['n' => 1];
    $a['n']++;
    return $a['n'];
}

// ---- h) 告警/提醒语义（★告警语义对齐）----
// ★编译耗时：整组包进函数，避免闭包/try-catch 在 __main__ 内联导致生成码膨胀。
function h_group() {
    $GLOBALS['h_warns'] = [];
    set_error_handler(function ($no, $str) {
        $GLOBALS['h_warns'][] = $str;
        return true;
    });
    $hx = 5;
    try {
        $hx['k']++;
    } catch (Throwable $e) {
    }
    $hn = null;
    $hn['k']++;
    $hq['k']++;
    $hg = $GLOBALS['h_missing_global'];
    h_unused_global_read();
    restore_error_handler();

    t("h.inc_int_no_read_warn", h_warn_count("Trying to access array offset on int") === 0);
    t("h.inc_null_key_warn", h_warn_count('Undefined array key "k"') >= 2);
    t("h.inc_undef_var_warn", h_warn_count('Undefined variable $hq') === 1);
    t("h.globals_missing", h_warn_count('Undefined global variable $h_missing_global') === 1 && $hg === null);
    // ★AOT-CODEGEN-015 §9.5：裸全局读的告警不可被 DCE 丢弃（语句唯一作用）
    t("h.unused_global_read", h_warn_count('Undefined global variable $h_unused_missing') === 1);

    // ★告警顺序：false 根 ++ ⇒ Deprecated 在 Undefined array key 之前（PHP 8.5.8）
    $GLOBALS['h_warns'] = [];
    set_error_handler(function ($no, $str) {
        $GLOBALS['h_warns'][] = $str;
        return true;
    });
    $hf = false;
    $hf['k']++;
    restore_error_handler();
    $h_dep_i = h_warn_index_of("Automatic conversion of false to array");
    $h_key_i = h_warn_index_of('Undefined array key "k"');
    t("h.false_order", $h_dep_i >= 0 && $h_key_i > $h_dep_i);
}

// ★AOT-CODEGEN-015 §9.5：裸全局读（结果未使用）——缺失告警不可被 DCE 丢弃。
function h_unused_global_read() {
    $GLOBALS['h_unused_missing'];
}

function h_warn_count($needle) {
    $n = 0;
    foreach ($GLOBALS['h_warns'] as $m) {
        if (strpos($m, $needle) !== false) {
            $n++;
        }
    }
    return $n;
}

function h_warn_index_of($needle) {
    foreach ($GLOBALS['h_warns'] as $i => $m) {
        if (strpos($m, $needle) !== false) {
            return $i;
        }
    }
    return -1;
}

f_group();
g_group();
h_group();

echo "G21 DONE\n";
