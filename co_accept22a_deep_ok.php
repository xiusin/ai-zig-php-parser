<?php
// 验收组22a：M3-1（D9=A）深递归——1MB 静态预留应容纳 400 层
// 对照：256KB 时约 120 层即保护页致命（AOT 每帧约 2KB）。
function t($name, $cond) {
    echo ($cond ? "ok " : "FAIL ") . $name . "\n";
}

function deep($n) {
    if ($n <= 0) {
        return 0;
    }
    return 1 + deep($n - 1);
}

function worker($ev) {
    $ev->send(deep(400));
}

$ev = new Channel(1);
go('worker', $ev);
$depth = $ev->recv();
go_wait_all();

t("a.deep400", $depth === 400);
t("a.main_deep200", deep(200) === 200);

echo "G22A DONE\n";
