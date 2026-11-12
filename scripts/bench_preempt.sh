#!/bin/bash
# M3-2 抢占安全点开销基准：同一 PHP 双编译（默认插桩 vs --no-preempt），5 次取中位。
#
# 口径：
#   - 程序含 go('noop') ⇒ 触发模块级插桩（函数入口 + 循环头安全点）；
#   - 计时体是单个 2000 万次算术循环（热点在内层 for 的循环头安全点）；
#   - 开销 = (median_on - median_off) / median_off，验收门限默认 5%（CO_PREEMPT_MAX_OVERHEAD）。
#
# 用法：scripts/bench_preempt.sh [--runs N] [--max-overhead PCT]
# 退出码：0=通过；1=超门限/运行失败；2=环境缺失。
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPILER="$ROOT/zig-out/bin/php-interpreter"
RUNS=5
MAX_OVERHEAD="${CO_PREEMPT_MAX_OVERHEAD:-5}"
COMPILE_TIMEOUT="${CO_PREEMPT_COMPILE_TIMEOUT:-900}"

while [ $# -gt 0 ]; do
    case "$1" in
        --runs) RUNS="${2:-5}"; shift 2 ;;
        --max-overhead) MAX_OVERHEAD="${2:-5}"; shift 2 ;;
        *) echo "ERROR: 未知参数 $1" >&2; exit 2 ;;
    esac
done

TIMEOUT_BIN=$(command -v timeout || command -v gtimeout || true)
[ -z "$TIMEOUT_BIN" ] && { echo "ERROR: 未找到 timeout/gtimeout" >&2; exit 2; }
[ -x "$COMPILER" ] || { echo "ERROR: 编译器不存在：$COMPILER（先 zig build）" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/preempt_bench.XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK/tmp"
mkdir -p "$WORK/tmp" "$WORK/logs"

cat >"$WORK/bench_preempt.php" <<'PHP'
<?php
function noop() {}
function cpu_work($n) {
    $s = 0;
    for ($i = 0; $i < $n; $i++) {
        $s += $i * 3 - 1;
    }
    return $s;
}
go('noop');
$t0 = microtime(true);
$r = cpu_work(20000000);
$dt = microtime(true) - $t0;
go_wait_all();
echo $dt, "\n";
PHP

compile_variant() {
    local tag="$1" extra="$2"
    local out="$WORK/aot_compile_bench_preempt_$tag"
    # shellcheck disable=SC2086
    ( cd "$ROOT" && "$TIMEOUT_BIN" "$COMPILE_TIMEOUT" "$COMPILER" --compile "$WORK/bench_preempt.php" $extra --output="$out" ) >"$WORK/logs/compile_$tag.log" 2>&1
    local rc=$?
    if [ "$rc" -ne 0 ] || [ ! -s "$out" ]; then
        echo "ERROR: 编译失败 tag=$tag rc=$rc（日志：$WORK/logs/compile_$tag.log）" >&2
        return 1
    fi
    echo "$out"
}

BIN_ON=$(compile_variant on "") || exit 1
BIN_OFF=$(compile_variant off "--no-preempt") || exit 1

run_once() {
    local bin="$1"
    "$TIMEOUT_BIN" 30 "$bin" 2>/dev/null | tail -1
}

ON_TIMES=""
OFF_TIMES=""
for i in $(seq 1 "$RUNS"); do
    on=$(run_once "$BIN_ON")
    off=$(run_once "$BIN_OFF")
    if [ -z "$on" ] || [ -z "$off" ]; then
        echo "ERROR: 第 $i 轮无有效计时输出" >&2
        exit 1
    fi
    ON_TIMES="$ON_TIMES$on\n"
    OFF_TIMES="$OFF_TIMES$off\n"
done

median() {
    printf "%b" "$1" | sort -n | awk '{a[NR]=$1} END { if (NR%2) print a[(NR+1)/2]; else printf "%.6f\n", (a[NR/2]+a[NR/2+1])/2 }'
}

MED_ON=$(median "$ON_TIMES")
MED_OFF=$(median "$OFF_TIMES")
echo "== M3-2 安全点开销（$RUNS 轮，取中位） =="
echo "preempt=on  median=${MED_ON}s"
echo "preempt=off median=${MED_OFF}s"
awk -v on="$MED_ON" -v off="$MED_OFF" -v gate="$MAX_OVERHEAD" 'BEGIN {
    if (off <= 0) { print "ERROR: off 中位为 0"; exit 1 }
    pct = (on - off) / off * 100.0
    printf "overhead = %+.2f%%（门限 ≤%.1f%%）\n", pct, gate
    if (pct > gate) { print "RESULT FAIL"; exit 1 }
    print "RESULT PASS"
}'
exit $?
