<?php
// 验收组20：M3-2 抢占公平性（D6=A 默认开 / D7=10ms / D8=ITIMER_VIRTUAL）
// 默认（抢占开）：断言 CPU 密集协程不再饿死 ticker；main 自旋时 worker 仍可跑。
// 以参数 starved 运行（需配 --no-preempt 编译）＝对照组：断言 ticker 确实被饿死，
// 用来证明本探针对「无抢占」状态是敏感的（防止探针本身恒绿）。
function t($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

$GLOBALS['mode_starved'] = ($argv[1] ?? 'preempt') === 'starved';

// ---- a) CPU 密集协程（time-budget while + 单层 for）vs ticker ----
// 注：单层 for 是刻意选择——「while 内嵌 for 的外层累加器」有既有 codegen 缺陷
//    （工单 AOT-CODEGEN-014 登记），与本组抢占验证无关，避免混入干扰。
function cpu_spin($ev, $budget) {
    $t0 = microtime(true);
    $s = 0;
    $rounds = 0;
    while (microtime(true) - $t0 < $budget) {
        for ($i = 0; $i < 2000; $i++) {
            $s += $i;
        }
        $rounds++;
    }
    $ev->send(["spin", $s, $rounds]);
}

function tick_probe($ev, $count, $t0) {
    $first = -1.0;
    $maxgap = 0.0;
    $prev = microtime(true);
    for ($i = 0; $i < $count; $i++) {
        usleep(1000);
        $now = microtime(true);
        if ($first < 0) {
            $first = $now - $t0;
        }
        $gap = $now - $prev;
        if ($gap > $maxgap) {
            $maxgap = $gap;
        }
        $prev = $now;
    }
    $ev->send(["tick", $first, $maxgap, $count]);
}

$t0 = microtime(true);
$ev = new Channel(8);
go('cpu_spin', $ev, 0.8);
go('tick_probe', $ev, 150, $t0);
$spin_msg = null;
$tick_msg = null;
for ($k = 0; $k < 2; $k++) {
    $m = $ev->recv();
    if (is_array($m) && $m[0] === "spin") {
        $spin_msg = $m;
    } elseif (is_array($m) && $m[0] === "tick") {
        $tick_msg = $m;
    }
}
go_wait_all();

t("a.spin_completed", is_array($spin_msg) && $spin_msg[0] === "spin");
// 抢占期间局部累加器不得被破坏：s 必须等于 rounds × sum(0..1999)
t("a.spin_checksum", is_array($spin_msg) && $spin_msg[1] === $spin_msg[2] * 1999000);
t("a.ticker_completed", is_array($tick_msg) && $tick_msg[0] === "tick" && $tick_msg[3] === 150);
if ($GLOBALS['mode_starved']) {
    // 对照组：无抢占 ⇒ ticker 必须等到 spinner 的 0.8s CPU 跑完才首次执行
    t("b.starved_first_tick_late", $tick_msg[1] >= 0.5);
} else {
    // 抢占开：首跳与最大间隔均受 10ms 时间片约束（留 10× 余量）
    t("b.first_tick_soon", $tick_msg[1] <= 0.15);
    t("b.max_gap_bounded", $tick_msg[2] <= 0.1);
}

// ---- c) 三协程定长求和：抢占点状态快照/恢复不得破坏局部状态 ----
function sum_task($ev, $n) {
    $s = 0;
    for ($i = 0; $i < $n; $i++) {
        $s += $i;
    }
    $ev->send($s);
}
$evc = new Channel(4);
go('sum_task', $evc, 40000);
go('sum_task', $evc, 40000);
go('sum_task', $evc, 40000);
$sum_expect = 39999 * 20000; // int（避免 / 产生 float 后 !== 恒假）
$sum_ok = true;
for ($k = 0; $k < 3; $k++) {
    if ($evc->recv() !== $sum_expect) {
        $sum_ok = false;
    }
}
go_wait_all();
t("c.sums_exact", $sum_ok);

// ---- d) main 自旋时 worker 仍可运行（main 亦被抢占让出）----
function tick_main($ev, $count, $t0) {
    $first = -1.0;
    for ($i = 0; $i < $count; $i++) {
        usleep(1000);
        if ($first < 0) {
            $first = microtime(true) - $t0;
        }
    }
    $ev->send($first);
}
$ev2 = new Channel(2);
$t0 = microtime(true);
go('tick_main', $ev2, 100, $t0);
$s = 0;
while (microtime(true) - $t0 < 0.6) {
    for ($i = 0; $i < 20000; $i++) {
        $s += $i;
    }
}
$first = $ev2->recv();
if ($GLOBALS['mode_starved']) {
    t("d.main_starved_worker_late", $first >= 0.5);
} else {
    t("d.main_worker_runs", $first >= 0.0 && $first <= 0.15);
}

echo "G20 DONE\n";
