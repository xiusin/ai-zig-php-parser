#!/bin/bash
# 协程探针全量面板（55 枚：co_*.php + aot016/017/018）：串行编译 + 运行 + 期望退出码校验
#
# 设计约束（规避本机资源竞争导致的 0 字节产物）：
#   1. **串行**编译/运行——并行 `zig build-exe` 在负载高时会出现 0 字节可执行文件；
#   2. 每次运行独立 temp_dir（编译产物 / 日志 / TMPDIR 全在其中），退出自动清理；
#   3. 编译超时 **1800s**（`CO_PANEL_COMPILE_TIMEOUT` 可覆盖，不得低于 900：
#      本机外部负载高时单枚探针（co_accept19）实测可超 900s，900 会误杀）；
#   4. 运行超时 10s（`CO_PANEL_RUN_TIMEOUT` 可覆盖）；
#   5. 编译成功但产物为 0 字节 ⇒ 自动重编一次；编译超时不重试（避免二次空烧）。
#
# 用法：
#   scripts/run_co_panel.sh                 # 全量 52 枚
#   scripts/run_co_panel.sh --only accept19 # 仅文件名匹配该正则的探针
#   scripts/run_co_panel.sh --keep          # 保留 temp_dir（失败取证用）
#
# 退出码：0 = 全绿；1 = 有失败；2 = 环境缺失（timeout/编译器/zig 不可用）

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPILER="$ROOT/zig-out/bin/php-interpreter"

COMPILE_TIMEOUT="${CO_PANEL_COMPILE_TIMEOUT:-1800}"
RUN_TIMEOUT="${CO_PANEL_RUN_TIMEOUT:-10}"
if [ "$COMPILE_TIMEOUT" -lt 900 ]; then
    echo "ERROR: CO_PANEL_COMPILE_TIMEOUT=$COMPILE_TIMEOUT < 900（低于下限会重现 0 字节产物）" >&2
    exit 2
fi

TIMEOUT_BIN=$(command -v timeout || command -v gtimeout || true)
if [ -z "$TIMEOUT_BIN" ]; then
    echo "ERROR: 未找到 timeout/gtimeout（禁止无超时执行，防挂死）；请安装 coreutils" >&2
    exit 2
fi
if [ ! -x "$COMPILER" ]; then
    echo "ERROR: 编译器不存在：${COMPILER}（先执行 zig build）" >&2
    exit 2
fi
if ! command -v zig >/dev/null 2>&1; then
    echo "ERROR: PATH 中无 zig（AOT 编译依赖 zig build-exe）" >&2
    exit 2
fi

ONLY=""
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --only) ONLY="${2:-}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        *) echo "ERROR: 未知参数 $1" >&2; exit 2 ;;
    esac
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/co_panel.XXXXXX")" || exit 2
mkdir -p "$WORK/bin" "$WORK/logs" "$WORK/tmp"
export TMPDIR="$WORK/tmp"

cleanup() {
    if [ "$KEEP" -eq 1 ]; then
        echo "（--keep）现场保留：$WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

# 探针清单：文件名:期望退出码（255 组均为「协程内未捕获异常/死锁/栈溢出」的致命语义）
PROBES=(
    "co_accept1a_unbuffered.php:0"
    "co_accept1b_buffered.php:0"
    "co_accept2_pool.php:0"
    "co_accept3_pipeline.php:0"
    "co_accept4_select.php:0"
    "co_accept4a_min.php:0"
    "co_accept5_nested.php:0"
    "co_accept6a_uncaught.php:255"
    "co_accept6b_catch.php:0"
    "co_accept7_sleep.php:0"
    "co_accept8_stress.php:0"
    "co_accept9a_deep_ok.php:0"
    "co_accept9b_overflow.php:255"
    "co_accept10_data.php:0"
    "co_accept10a_cow.php:0"
    "co_accept10c_rc.php:0"
    "co_accept11_gc.php:0"
    "co_accept12_channel_api.php:0"
    "co_accept13_callable_matrix.php:0"
    "co_accept14_sched.php:0"
    "co_accept15_select_edge.php:0"
    "co_accept16_lifetime.php:0"
    "co_accept17_gostmt.php:0"
    "co_accept18a_join_error.php:0"
    "co_accept18b_join_fatal.php:255"
    "co_accept18c_waitall_fatal.php:255"
    "co_accept19_io_echo.php:0"
    "co_accept20_preempt.php:0"
    "co_accept21_codegen_regressions.php:0"
    "co_accept22a_deep_ok.php:0"
    "co_accept22b_overflow.php:255"
    "co_accept23_gc_multi.php:0"
    "co_accept24_gc_stress.php:0"
    "co_accept29_unset_destruct.php:0"
    "co_accept30_unset_container.php:0"
    "co_pingpong.php:0"
    "co_fanin.php:0"
    "co_join_order.php:0"
    "co_deadlock.php:255"
    "co_uncaught.php:255"
    "co_isolation.php:0"
    "co_f1_repro.php:0"
    "co_f1_gostmt_guard.php:0"
    "co_min_unreach.php:0"
    "co_probe_cbvar.php:0"
    "co_probe_mainsleep.php:0"
    "co_probe_exit.php:0"
    "co_probe_gomethod.php:0"
    "co_probe_gospread.php:0"
    "co_probe_spread.php:0"
    "co_probe_goself.php:0"
    "co_probe_dtor.php:0"
    "aot016_force_destruct_matrix.php:0"
    "aot017_unset_scope.php:0"
    "aot018_container_receiver_rc.php:0"
)

# 串行编译：0=成功；1=失败（产物已在 $WORK/bin）；2=超时
# 超时不做二次重试（重试等于把 900s+ 再烧一遍）；0 字节/异常退出才重编一次
compile_one() {
    local f="$1" name="$2"
    local out="$WORK/bin/aot_compile_$name"
    local log="$WORK/logs/compile_$name.log"
    local attempt rc size
    for attempt in 1 2; do
        rm -f "$out"
        ( cd "$ROOT" && "$TIMEOUT_BIN" "$COMPILE_TIMEOUT" "$COMPILER" --compile "$f" --output="$out" ) >"$log" 2>&1
        rc=$?
        if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
            return 0
        fi
        if [ "$rc" -eq 124 ]; then
            echo "  [超时] ${f} > ${COMPILE_TIMEOUT}s（日志：${log}）"
            return 2
        fi
        size=$(wc -c <"$out" 2>/dev/null | tr -d ' ')
        echo "  [重试 $attempt] ${f} 编译失败 rc=$rc size=${size:-0}（日志：${log}）"
    done
    return 1
}

pass=0
fail=0
skipped=0
failed_names=""

echo "=== 协程探针面板 $(date '+%Y-%m-%d %H:%M:%S') ==="
echo "compiler=$COMPILER"
echo "temp_dir=$WORK  compile_timeout=${COMPILE_TIMEOUT}s  run_timeout=${RUN_TIMEOUT}s"
echo ""

for entry in "${PROBES[@]}"; do
    f="${entry%:*}"
    expect_rc="${entry##*:}"
    name="${f%.php}"

    if [ -n "$ONLY" ] && ! [[ "$f" =~ $ONLY ]]; then
        skipped=$((skipped + 1))
        continue
    fi
    if [ ! -f "$ROOT/$f" ]; then
        echo "MISSING  $f"
        fail=$((fail + 1))
        failed_names="$failed_names $f(missing)"
        continue
    fi

    compile_one "$f" "$name"
    cst=$?
    if [ "$cst" -eq 2 ]; then
        echo "COMPILE_TIMEOUT ${f}（>${COMPILE_TIMEOUT}s）"
        fail=$((fail + 1))
        failed_names="$failed_names $f(compile-timeout)"
        continue
    elif [ "$cst" -ne 0 ]; then
        echo "COMPILE_FAIL $f"
        fail=$((fail + 1))
        failed_names="$failed_names $f(compile)"
        continue
    fi

    bin="$WORK/bin/aot_compile_$name"
    runlog="$WORK/logs/run_$name.log"
    ( cd "$ROOT" && "$TIMEOUT_BIN" "$RUN_TIMEOUT" "$bin" ) >"$runlog" 2>&1
    rc=$?
    # 断言面：探针约定「断言失败打印 FAIL <name>」——rc 正确但输出含 FAIL 同样计入失败
    assert_fails=$(grep -c '^FAIL ' "$runlog" 2>/dev/null)
    [ -z "$assert_fails" ] && assert_fails=0
    if [ "$rc" -eq 124 ]; then
        echo "RUN_TIMEOUT ${f}（>${RUN_TIMEOUT}s）"
        fail=$((fail + 1))
        failed_names="$failed_names $f(timeout)"
    elif [ "$rc" -ne "$expect_rc" ]; then
        echo "RUN_FAIL ${f} rc=$rc expect=${expect_rc}（日志：${runlog}）"
        fail=$((fail + 1))
        failed_names="$failed_names $f(rc=$rc)"
    elif [ "$assert_fails" -gt 0 ]; then
        echo "ASSERT_FAIL ${f} rc=$rc failed_assertions=${assert_fails}（日志：${runlog}）"
        grep '^FAIL ' "$runlog" | head -5 | sed 's/^/    /'
        fail=$((fail + 1))
        failed_names="$failed_names $f(assert=${assert_fails})"
    else
        pass=$((pass + 1))
        echo "PASS $f rc=$rc"
    fi
done

total=$((pass + fail))
echo ""
echo "===== SUMMARY pass=$pass fail=$fail total=$total${ONLY:+ filter=$ONLY}${skipped:+ skipped=$skipped} ====="
if [ -n "$failed_names" ]; then
    echo "FAILED:$failed_names"
    exit 1
fi
exit 0
