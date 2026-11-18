#!/bin/bash
# 未初始化读告警回归（AOT-CODEGEN-015 §9.6）
#
# 覆盖矩阵：
#   co_accept25_uninit_read_consumers    消费读（eq/not/instanceof/...）的 Undefined variable 保留
#   co_accept26_uninit_read_conditional  条件赋值变量（mem2reg 不得消灭 __def_ 检查）
#   co_accept27_uninit_read_loop         循环内未定义读（每轮告警；0 次迭代不告警）
#   co_accept28_uninit_read_bare_forms   裸读变体（@ / global / static / $GLOBALS）
#
# 断言方式：
#   1. 四枚探针分别以 **release-small**（单轮 DCE）、**release-safe**（mem2reg+内联+LICM，
#      3 轮迭代）与 **release-fast**（5 轮迭代 + 全部高级 pass）编译运行，
#      与 PHP 解释器输出**逐行 diff**（WARN 行数/顺序/文案全等）。
#   2. co_accept21_codegen_regressions（G21）依赖本仓协程 API，PHP 解释器不可直跑：
#      编译 + 运行，要求 rc=0 且输出无 `^FAIL` 断言行。
#
# 用法：
#   scripts/run_uninit_read_regressions.sh
#   scripts/run_uninit_read_regressions.sh --only consumer # 文件名正则过滤
#   scripts/run_uninit_read_regressions.sh --skip-g21
#   scripts/run_uninit_read_regressions.sh --keep           # 保留 temp_dir（失败取证）
#
# 退出码：0 = 全绿；1 = 有失败；2 = 环境缺失（php/timeout/编译器不可用）

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPILER="$ROOT/zig-out/bin/php-interpreter"

COMPILE_TIMEOUT="${UNINIT_COMPILE_TIMEOUT:-900}"
RUN_TIMEOUT="${UNINIT_RUN_TIMEOUT:-10}"

TIMEOUT_BIN=$(command -v timeout || command -v gtimeout || true)
if [ -z "$TIMEOUT_BIN" ]; then
    echo "ERROR: 未找到 timeout/gtimeout（禁止无超时执行，防挂死）；请安装 coreutils" >&2
    exit 2
fi
if [ ! -x "$COMPILER" ]; then
    echo "ERROR: 编译器不存在：${COMPILER}（先执行 zig build）" >&2
    exit 2
fi
if ! command -v php >/dev/null 2>&1; then
    echo "ERROR: PATH 中无 php（PHP↔AOT 对拍依赖解释器）" >&2
    exit 2
fi
if ! command -v zig >/dev/null 2>&1; then
    echo "ERROR: PATH 中无 zig（AOT 编译依赖 zig build-exe）" >&2
    exit 2
fi

ONLY=""
SKIP_G21=0
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --only) ONLY="${2:-}"; shift 2 ;;
        --skip-g21) SKIP_G21=1; shift ;;
        --keep) KEEP=1; shift ;;
        *) echo "ERROR: 未知参数 $1" >&2; exit 2 ;;
    esac
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/uninit_read.XXXXXX")" || exit 2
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

PROBES=(
    "co_accept25_uninit_read_consumers.php"
    "co_accept26_uninit_read_conditional.php"
    "co_accept27_uninit_read_loop.php"
    "co_accept28_uninit_read_bare_forms.php"
)
OPTS=("release-small" "release-safe" "release-fast")

pass=0
fail=0
skipped=0
failed_names=""

# 串行编译：0=成功；1=失败；2=超时。0 字节/异常退出重编一次
compile_one() {
    local f="$1" out="$2" opt="$3" log="$4"
    local attempt rc size
    for attempt in 1 2; do
        rm -f "$out"
        ( cd "$ROOT" && "$TIMEOUT_BIN" "$COMPILE_TIMEOUT" "$COMPILER" \
            --compile "$f" --optimize="$opt" --output="$out" ) >"$log" 2>&1
        rc=$?
        if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
            return 0
        fi
        if [ "$rc" -eq 124 ]; then
            echo "  [超时] ${f} (${opt}) > ${COMPILE_TIMEOUT}s（日志：${log}）"
            return 2
        fi
        size=$(wc -c <"$out" 2>/dev/null | tr -d ' ')
        echo "  [重试 ${attempt}] ${f} (${opt}) 编译失败 rc=$rc size=${size:-0}（日志：${log}）"
    done
    return 1
}

echo "=== 未初始化读告警回归 $(date '+%Y-%m-%d %H:%M:%S') ==="
echo "compiler=$COMPILER  temp_dir=$WORK"
echo "compile_timeout=${COMPILE_TIMEOUT}s  run_timeout=${RUN_TIMEOUT}s"
echo ""

for f in "${PROBES[@]}"; do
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

    # PHP 解释器 golden 输出（同一输入只跑一次）
    php_out="$WORK/logs/php_$name.log"
    ( cd "$ROOT" && "$TIMEOUT_BIN" "$RUN_TIMEOUT" php "$f" ) >"$php_out" 2>&1
    php_rc=$?
    if [ "$php_rc" -ne 0 ]; then
        echo "PHP_FAIL $f rc=$php_rc（日志：$php_out）"
        fail=$((fail + 1))
        failed_names="$failed_names $f(php-rc=$php_rc)"
        continue
    fi
    if ! grep -q '^DONE$' "$php_out"; then
        echo "PHP_INCOMPLETE $f 未输出 DONE（日志：$php_out）"
        fail=$((fail + 1))
        failed_names="$failed_names $f(php-incomplete)"
        continue
    fi

    for opt in "${OPTS[@]}"; do
        case "$opt" in
            release-small) opt_tag="rs" ;;
            release-safe) opt_tag="safe" ;;
            release-fast) opt_tag="rf" ;;
            *) opt_tag="$opt" ;;
        esac
        bin="$WORK/bin/aot_compile_${name}_${opt_tag}"
        clog="$WORK/logs/compile_${name}_${opt_tag}.log"
        alog="$WORK/logs/aot_${name}_${opt_tag}.log"

        compile_one "$f" "$bin" "$opt" "$clog"
        cst=$?
        if [ "$cst" -ne 0 ]; then
            echo "COMPILE_$( [ "$cst" -eq 2 ] && echo TIMEOUT || echo FAIL ) $f ($opt)"
            fail=$((fail + 1))
            failed_names="$failed_names $f($opt-compile)"
            continue
        fi

        ( cd "$ROOT" && "$TIMEOUT_BIN" "$RUN_TIMEOUT" "$bin" ) >"$alog" 2>&1
        arc=$?
        if [ "$arc" -eq 124 ]; then
            echo "RUN_TIMEOUT $f ($opt)"
            fail=$((fail + 1))
            failed_names="$failed_names $f($opt-timeout)"
            continue
        elif [ "$arc" -ne 0 ]; then
            echo "RUN_FAIL $f ($opt) rc=$arc（日志：$alog）"
            fail=$((fail + 1))
            failed_names="$failed_names $f($opt-rc=$arc)"
            continue
        fi

        if diff -u "$php_out" "$alog" >"$WORK/logs/diff_${name}_${opt_tag}.txt" 2>&1; then
            echo "PASS $f ($opt)"
            pass=$((pass + 1))
        else
            echo "DIFF_FAIL $f ($opt)（diff：$WORK/logs/diff_${name}_${opt_tag}.txt）"
            head -20 "$WORK/logs/diff_${name}_${opt_tag}.txt" | sed 's/^/    /'
            fail=$((fail + 1))
            failed_names="$failed_names $f($opt-diff)"
        fi
    done
done

# G21：协程 API 探针，只做 rc + 断言行校验（与 scripts/run_co_panel.sh 同口径）
if [ "$SKIP_G21" -eq 0 ] && { [ -z "$ONLY" ] || [[ "co_accept21_codegen_regressions.php" =~ $ONLY ]]; }; then
    g21="co_accept21_codegen_regressions.php"
    g21_name="${g21%.php}"
    g21_bin="$WORK/bin/aot_compile_${g21_name}"
    g21_clog="$WORK/logs/compile_${g21_name}.log"
    g21_alog="$WORK/logs/run_${g21_name}.log"

    if [ ! -f "$ROOT/$g21" ]; then
        echo "MISSING  $g21"
        fail=$((fail + 1))
        failed_names="$failed_names $g21(missing)"
    else
        compile_one "$g21" "$g21_bin" "release-small" "$g21_clog"
        cst=$?
        if [ "$cst" -ne 0 ]; then
            echo "COMPILE_$( [ "$cst" -eq 2 ] && echo TIMEOUT || echo FAIL ) $g21"
            fail=$((fail + 1))
            failed_names="$failed_names $g21(compile)"
        else
            ( cd "$ROOT" && "$TIMEOUT_BIN" "$RUN_TIMEOUT" "$g21_bin" ) >"$g21_alog" 2>&1
            arc=$?
            assert_fails=$(grep -c '^FAIL ' "$g21_alog" 2>/dev/null)
            [ -z "$assert_fails" ] && assert_fails=0
            if [ "$arc" -ne 0 ]; then
                echo "RUN_FAIL $g21 rc=$arc（日志：$g21_alog）"
                fail=$((fail + 1))
                failed_names="$failed_names $g21(rc=$arc)"
            elif [ "$assert_fails" -gt 0 ]; then
                echo "ASSERT_FAIL $g21 failed_assertions=${assert_fails}（日志：$g21_alog）"
                grep '^FAIL ' "$g21_alog" | head -5 | sed 's/^/    /'
                fail=$((fail + 1))
                failed_names="$failed_names $g21(assert=${assert_fails})"
            else
                echo "PASS $g21"
                pass=$((pass + 1))
            fi
        fi
    fi
fi

total=$((pass + fail))
echo ""
echo "===== SUMMARY pass=$pass fail=$fail total=$total${ONLY:+ filter=$ONLY}${skipped:+ skipped=$skipped} ====="
if [ -n "$failed_names" ]; then
    echo "FAILED:$failed_names"
    exit 1
fi
exit 0
