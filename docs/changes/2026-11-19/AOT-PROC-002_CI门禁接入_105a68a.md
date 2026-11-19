# AOT-PROC-002：CI 门禁接入（构建 + 单测 + 告警回归 + 协程面板）

**提交**: `105a68a`（ci: 接入 AOT 门禁工作流与本地 make ci）
**日期**: 2026-11-19
**范围**: 新增 `.github/workflows/aot-ci.yml` + `Makefile` 门禁目标；无源码/运行时变更

---

## 1. 高层摘要（TL;DR）

- 承接 §9.6「P1：回归脚本挂到 CI/`Makefile test`」与 D-4 摘要「P1：协程面板纳入 CI」。
- 新增 GitHub Actions 工作流：`macos-14`（arm64，与开发机同架构）上跑
  **构建 → 单测 → 未初始化读告警回归（13 项）→ 协程面板冒烟（20 枚）**。
- 全量 **51 枚**协程面板走 nightly（每日 18:00 UTC）或手动 `workflow_dispatch`
  （勾选 `full_coroutine_panel`），不与 PR 门禁抢时长。
- `Makefile` 新增四个目标（`ci` / `test-uninit-read` / `test-coroutine-smoke` /
  `test-coroutine-full`），**本地可复跑与 CI 完全一致的链路**。
- 本地 `make ci` 实测全绿：回归 **13/13**、协程冒烟 **20/20**、rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 源码/运行时 | 零影响 | 仅新增 CI 配置与 Make 目标 |
| GitHub Actions | 新增 workflow | push(main) / PR / 手动 / nightly |
| PR 反馈时长 | 新增门禁 | 冒烟分组 20 枚，本机约 8~10 分钟；CI 预计 20~30 分钟 |
| nightly | 新增全量面板 | 51 枚，本机约 25~35 分钟；CI 超时上限 150 分钟 |
| 本地开发 | 新增 4 个 make 目标 | `make ci` 一条命令等价 CI |
| 编译缓存 | 复用 `.zig-cache` + `~/.cache/zig` | key 含 `build.zig`/`build.zig.zon` 哈希 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `.github/workflows/aot-ci.yml`（新） | job1 `build-and-regress`（8 步）；job2 `full-coroutine-panel`（schedule/dispatch 触发） |
| `Makefile` | `.PHONY` 追加 4 目标；新增 `COROUTINE_SMOKE_ONLY` 分组变量与四个目标本体 |

**关键设计**：

| 决策 | 取值 | 理由 |
|---|---|---|
| Runner | `macos-14`（arm64） | 协程 asm 后端/栈保护页仅在同类平台有验证意义 |
| Zig 版本 | `0.17.1`（`env.ZIG_VERSION`） | 与开发机一致；`build.zig.zon` 下限 0.17.0 |
| 系统依赖 | `brew install pcre2 coreutils`（php 缺失时补装） | `build.zig` 硬编码 `/opt/homebrew/lib`，runner 前缀一致；脚本需 `gtimeout` |
| 冒烟分组 | 20 枚（select/异常/GC/生命周期/抢占/收尾/D-4） | 覆盖各子系统主路径，排除最慢的 `co_accept19` |
| 超时 | job1 75 分钟、job2 150 分钟；编译 1800s、运行 30s | 覆盖 CI 机器慢速与 `co_accept19` 历史 >900s 的情况 |
| 并发 | `concurrency` 按 ref 取消旧跑 | 省额度、避免重复编译 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 CI 触发与作业图

```mermaid
flowchart TB
    subgraph Triggers
        P["push(main)"] --> J1
        PR["pull_request"] --> J1
        D["workflow_dispatch"] --> J1
        D -->|full_coroutine_panel=true| J2
        S["schedule 18:00 UTC"] --> J2
    end
    subgraph J1["build-and-regress（75 min）"]
        B1["brew: pcre2/coreutils/php"] --> Z1["setup-zig 0.17.1"]
        Z1 --> C1["cache .zig-cache"]
        C1 --> BD["zig build"]
        BD --> UT["zig build test"]
        UT --> UR["run_uninit_read_regressions.sh"]
        UR --> CS["run_co_panel.sh --only 冒烟 20 枚"]
    end
    subgraph J2["full-coroutine-panel（150 min）"]
        B2["依赖 + zig + cache"] --> BD2["zig build"]
        BD2 --> FP["run_co_panel.sh 全量 51 枚"]
    end
```

### 4.2 本地 ↔ CI 等价链路

```mermaid
sequenceDiagram
    participant Dev as 本地开发
    participant MK as Makefile(ci)
    participant GH as GitHub Actions
    Dev->>MK: make ci
    MK->>MK: zig build
    MK->>MK: zig build test
    MK->>MK: run_uninit_read_regressions.sh
    MK->>MK: run_co_panel.sh --only 冒烟
    Note over MK: 与 aot-ci.yml 的 job1 步骤一一对应
    GH->>GH: 同一组命令（macos-14）
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| Workflow 触发层 | `on:` | push(main) / PR / dispatch(布尔输入) / schedule(cron) |
| Workflow 依赖层 | `env:` | `ZIG_VERSION`、面板/回归超时、`COROUTINE_SMOKE_ONLY`（单一事实源，避免两处漂移） |
| Workflow 作业层 | 两个 job | PR 门禁只跑冒烟；全量单独 job 用 `if:` 前置条件 |
| Make 变量层 | `COROUTINE_SMOKE_ONLY` | 与 workflow 同值；`make ci` 引用同一变量 |
| Make 目标层 | `ci` / `test-uninit-read` / `test-coroutine-smoke` / `test-coroutine-full` | 均带 `##` 帮助注释，`make help` 可见 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。仅新增文件/目标；既有 make 目标不变。
- **风险点**：
  1. GitHub macOS runner 的 Homebrew 前缀若变（非 `/opt/homebrew`），`build.zig` 的库路径会失效 —— 目前 macos-14 arm64 固定该前缀，若切换 runner 需同步。
  2. CI 机器编译慢，冒烟 20 枚可能接近 30 分钟；若超时优先调整 `timeout-minutes` 或改用更小分组。
  3. `schedule` 的 nightly 全量面板消耗较多额度（公开仓库免费，私有仓库需评估）。
  4. `brew install` 偶发网络失败 —— 属 runner 侧问题，重跑即可；未加 `|| true`，保持失败可见。
- **复测路径**：
  1. 本地 `make ci`（本次已跑，全绿）；
  2. 推送后观察 Actions 首个 run（job1 应绿；job2 需手动勾选或等 nightly）；
  3. 单点复跑：`make test-coroutine-smoke` / `make test-uninit-read` / `make test-coroutine-full`。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | 无法在本地验证 GitHub Actions 运行时 | 已用 YAML 解析 + 关键命令本地复跑兜底；首次推送后需人工确认 |
| P2 | 失败现场（面板 temp_dir）未上传 artifact | 脚本默认清理 temp_dir；失败信息已在日志打印（diff 前 20 行/断言摘录） |
| P2 | 720 全量语料未纳入 CI | 单次耗时过长，需单独的 nightly job 与基线比对机制 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 推送后核对首个 Actions run，必要时调整超时/分组 | 门禁可用性 | 低 |
| P2 | 增加 720 语料 nightly job（带基线 diff 报告） | 全局回归 | 中 |
| P2 | 面板失败时用 `--keep` + `upload-artifact` 收集现场 | 排障效率 | 低 |

---

**关联工单**: [AOT-CODEGEN-015 §9.6（回归固化）](../../known-issues/AOT-CODEGEN-015-plain-var-array-missing-root.md)、
[AOT-CODEGEN-012 §275.4 D-4](../../known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)
**前置提交**: `7d033ce`（四探针回归）、`519785a`（三档）、`6bc5704`（内联器单测）、`f4453f6`（D-4 修复）
