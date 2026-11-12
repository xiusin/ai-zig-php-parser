<?php
// 验收组23：M3-3（D10=A）多协程期 cycle-GC 恢复
//   a) worker 挂起且栈上持有对象环时，main 强制 gc_collect_cycles 不得误收（UAF）
//   b) worker 结束、环脱链后，GC 应能回收（collected > 0）
//   c) 协程内自调用 gc_collect_cycles 不崩且环对象仍可用
function t($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

class Node {
    public $self;
    public $n = 0;
}

// ---- a) 挂起协程持有环，main 强制 GC ----
function holder($ev) {
    $o = new Node();
    $o->self = $o; // 真环
    $o->n = 42;
    $ev->send("ready");
    $ev->recv(); // 挂起：栈上持有 $o
    $ev->send($o->n); // 恢复后仍可读（若被误收则崩溃/错值）
}

$ev = new Channel(4);
go('holder', $ev);
t("a.worker_ready", $ev->recv() === "ready");
$collected_while_active = gc_collect_cycles(); // 关键：worker 活跃期强制 GC
$ev->send("go");
t("a.survives_gc", $ev->recv() === 42);
go_wait_all();

// ---- b) 环脱链后可回收 ----
function make_cycle() {
    $o = new Node();
    $o->self = $o;
    $o->n = 7;
}
make_cycle();
$collected = 0;
for ($i = 0; $i < 3; $i++) {
    $collected += gc_collect_cycles();
}
t("b.cycle_collected", $collected > 0);

// ---- c) 协程内自调用 GC ----
function collect_inside($ev) {
    $o = new Node();
    $o->self = $o;
    $o->n = 5;
    $r = gc_collect_cycles();
    $ev->send($r);
    $ev->send($o->n); // 自身栈上持有：仍可读
}

$ev2 = new Channel(2);
go('collect_inside', $ev2);
$r1 = $ev2->recv();
$r2 = $ev2->recv();
go_wait_all();
t("c.inside_no_crash", $r2 === 5);

// 自动 GC 路径（gcMaybeCollect）在多协程活跃期也不再被门禁拦住：
// 通过大量环分配/释放触发阈值，worker 同时在跑；只要不崩即通过。
function churn($ev, $n) {
    for ($i = 0; $i < $n; $i++) {
        $o = new Node();
        $o->self = $o;
        $o->n = $i;
    }
    $ev->send("done");
}
$ev3 = new Channel(2);
go('churn', $ev3, 20000);
$ev3->recv();
go_wait_all();
t("d.auto_gc_alive", true);

echo "G23 DONE\n";
