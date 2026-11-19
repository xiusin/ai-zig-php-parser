# AOT-CODEGEN-015 §9.6：未初始化读告警回归固化（四探针 + 内联器修复）

**提交**: `7d033ce`（test(regress): 固化未初始化读告警四组探针与回归脚本）
`38b5472`（fix(optimizer): 内联器迁移 PHP 变量名映射）
**日期**: 2026-11-18
**范围**: 新增 4 枚回归探针 + 1 个回归驱动脚本；内联器 `var_names` 迁移修复

---

## 1. 高层摘要（TL;DR）

- 将 §9.6 审计用的四组临时探针固化为仓库级回归资产：
  - `co_accept25_uninit_read_consumers.php`（消费读保留）
  - `co_accept26_uninit_read_conditional.php`（条件赋值 `__def_` 语义）
  - `co_accept27_uninit_read_loop.php`（循环内每轮告警）
  - `co_accept28_uninit_read_bare_forms.php`（`@` / `global` / `static` / `$GLOBALS` 边界）
- `scripts/run_uninit_read_regressions.sh`：四枚探针 × **release-small / release-safe /
  release-fast** 三档编译运行，与 PHP 解释器输出**逐行 diff**；G21 走 rc + `^FAIL` 断言同口径校验。
- **脚本首次运行即捕获新缺陷**：`f_cond()` 经 CFG 清理变单块后被内联，内联器未迁移
  `var_names` ⇒ ReleaseFast 下丢 `$c2` 告警。已在 `inlineFunction` 中按 `reg_map` 迁移修复。
- 最终：回归脚本 **13/13 PASS**（四探针 × 三档 + G21）；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 仓库根目录 | +4 枚探针 | 命名沿用 `co_acceptNN_*` 约定 |
| `scripts/` | +1 驱动脚本 | 与 `run_co_panel.sh` 同风格（ROOT 自定位、timeout 必装、temp_dir 自清理） |
| 内联器 | 行为增强 | 仅新增 `var_names` 条目；不改变克隆/替换逻辑 |
| 运行期性能 | 零影响 | 测试资产 + 名字映射（编译期） |
| 生成码 | 内联副本恢复 `__def_` 检查 | 与 PHP 告警语义对齐 |
| 编译耗时 | 脚本约 4~5 分钟 | G21 单枚占 ~90s；12 档探针编译合计 ~2 分钟（三档：small/safe/fast） |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `co_accept25_uninit_read_consumers.php` | main + 函数双作用域的 `$x == 1;` / `!$x;` / `instanceof` / cast / gettype / 三元读 |
| `co_accept26_uninit_read_conditional.php` | `if (cond) $x = 1; $x == 2;`（$c1/$c2/$c3）+ `$$name` 动态读 |
| `co_accept27_uninit_read_loop.php` | 3 次迭代的未定义读（3 条告警）+ 0 次迭代（0 条告警） |
| `co_accept28_uninit_read_bare_forms.php` | `$x;` / `@$x;` / `global $g;` / `static $s;` / `$GLOBALS['k'];` |
| `scripts/run_uninit_read_regressions.sh` | 三档 diff（small=单轮 DCE / safe=mem2reg+内联+LICM 3 轮 / fast=5 轮全 pass）、失败片段输出、`--only`/`--skip-g21`/`--keep`、退出码 0/1/2 |
| `src/aot/optimizer.zig` | `inlineFunction` 迁移 `callee.var_names` → `caller.var_names`（按 `reg_map`） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 回归脚本执行流

```mermaid
flowchart TB
    A["run_uninit_read_regressions.sh"] --> B["环境检查<br/>timeout / php / zig / 编译器"]
    B --> C["mktemp temp_dir + trap 清理"]
    C --> D["for 探针 in accept25~28"]
    D --> E["php 跑 golden（须含 DONE）"]
    E --> F["for opt in release-small, release-safe, release-fast"]
    F --> G["php-interpreter --compile --optimize=opt"]
    G --> H["运行产物 (timeout 10s)"]
    H --> I{"diff golden vs aot"}
    I -- 相同 --> J["PASS"]
    I -- 不同 --> K["DIFF_FAIL + 前 20 行 diff"]
    D --> L["G21：编译+运行，rc=0 且无 ^FAIL"]
    J --> M["SUMMARY pass/fail"]
    K --> M
    L --> M
```

### 4.2 内联器缺陷时序（脚本捕获）

```mermaid
sequenceDiagram
    participant O as optimizer
    participant C as f_cond（原函数）
    participant M as __main__
    O->>C: CFG cleanup 删除不可达 if 块 ⇒ 单块
    O->>O: inlineFunction 克隆 alloca/load（reg_map 重编号）
    Note over O: 旧实现未迁移 callee.var_names
    O->>M: 内联副本（alloca/load 无名）
    M->>M: DCE 不按未初始化读保留；lowering 无 __def_
    Note over M: $c2 告警丢失（仅 ReleaseFast 内联路径）
    O->>M: 修复后迁移 var_names ⇒ __def_ + DCE 保留恢复
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 测试资产 | 仓库根 4 枚 `co_accept2{5,6,7,8}_*.php` | 探针内 `set_error_handler` 输出 `WARN\|级别\|文案`；末尾 `DONE` 作为完整性标记 |
| 测试驱动 | `scripts/run_uninit_read_regressions.sh` | 串行编译（0 字节重编一次）、三档 diff、失败片段、G21 同口径；`TMPDIR` 隔离 |
| IR 单测 | `test_control_flow_ir.zig` | 「Inline migrates PHP variable names to caller」：编译 PHP→IR 后只开内联，断言调用消失、`caller.var_names` 新增条目且 key 对应真实 alloca、名字来自 callee（反向验证：移除迁移逻辑时该测试失败） |
| 编译期 | `inlineFunction`（optimizer.zig） | 克隆完成后遍历 `callee.var_names`，`reg_map` 命中即 `caller.var_names.put` |
| 观测口径 | `isObservableUninitRead` / `applyPassToggle` | 无改动；脚本通过 `--aot-disable-pass` 完成缺陷定位（inline/mem2reg/cfg 三路恢复） |

**缺陷定位过程（可复现）**：默认 RF 丢失 → 禁 `inline`/`mem2reg`/`cfg` 均恢复 →
`--dump-zig` 显示 `f_cond` 本体有 `__def_4` 但 main 内联副本无 → 确认内联未迁移名字。

## 6. 影响与风险评估

- **是否破坏式变更**：否。新增测试资产；内联器只增映射条目。
- **风险点**：
  1. 回归脚本依赖 `php`（8.x）与 `zig` 在 PATH，缺失时退出码 2（环境缺失，不误报失败）。
  2. G21 编译 ~90s、其余 12 档合计 ~2 分钟；脚本总时长 4~5 分钟，纳入本地门禁需评估频率。
  3. 三档 diff 对输出中的路径/时间差异敏感 —— 探针刻意不输出时间戳与路径。
- **复测路径**：`scripts/run_uninit_read_regressions.sh`（全绿 13/13）；单探针用 `--only accept26`。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | 脚本未接入 CI/Makefile | 目前手动执行；可挂到 `Makefile test` 或发布前检查清单 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 将回归脚本挂到 CI 或 `Makefile` 的 `test` 目标 | 防回归门禁 | 低：一行目标 + 文档 |
| P2 | 四探针纳入 `scripts/run_co_panel.sh` 的可选分组（非协程面板不混入） | 面板统一 | 低 |

---

**关联工单**: [AOT-CODEGEN-015 §9.6](../../known-issues/AOT-CODEGEN-015-plain-var-array-missing-root.md)
**前置提交**: `a7e3cf3`（§9.6 主体修复）、`a3e3e34`（对应摘要）
