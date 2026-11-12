<?php
// 验收组24：M3-3 压力——4 个 worker 并发造环/脱链，main 周期强制 GC
//   a) 每个 worker 的定长求和精确（对象状态在 GC 期不被破坏）
//   b) main 周期强制 gc_collect_cycles 确有回收（环候选被处理）
function t($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

class Ring {
    public $self;
    public $id = 0;
}

function churn($ev, $rounds, $per) {
    $sum = 0;
    for ($r = 0; $r < $rounds; $r++) {
        for ($i = 0; $i < $per; $i++) {
            $o = new Ring();
            $o->self = $o;
            $o->id = $i;
            $sum += $o->id;
        }
    }
    $ev->send($sum);
}

$ev = new Channel(8);
$expected = 50 * 499 * 250; // 50 轮 × sum(0..499) = 6,237,500
go('churn', $ev, 50, 500);
go('churn', $ev, 50, 500);
go('churn', $ev, 50, 500);
go('churn', $ev, 50, 500);

$forced = 0;
for ($k = 0; $k < 20; $k++) {
    usleep(2000);
    $forced += gc_collect_cycles();
}

$ok = true;
for ($k = 0; $k < 4; $k++) {
    if ($ev->recv() !== $expected) {
        $ok = false;
    }
}
go_wait_all();

t("a.sums_exact", $ok);
t("b.forced_collected", $forced > 0);

echo "G24 DONE\n";
