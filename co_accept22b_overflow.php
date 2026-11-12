<?php
// 验收组22b：M3-1（D9=A）栈溢出诊断——超深递归应触发保护页致命（rc=255），
// 且文案包含水位读数（peak=…KB / stack=1024KB），便于定位。
function deep($n) {
    if ($n <= 0) {
        return 0;
    }
    return 1 + deep($n - 1);
}

function worker() {
    $r = deep(2000);
    echo $r, "\n";
}

go('worker');
go_wait_all();
echo "SHOULD_NOT_REACH\n";
