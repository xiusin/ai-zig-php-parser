# 协程 L-2：x86_64-linux 平台验证接入 CI

**提交**: `1d3c9e4`（ci: 新增 x86_64-linux 协程冒烟 job）
**日期**: 2026-11-19
**范围**: `.github/workflows/aot-ci.yml` 新增 Linux job + `build.zig` 库路径平台化；无运行时代码变更

---

## 1. 高层摘要（TL;DR）

- 设计稿 §5 的 **L-2（x86_64-linux 平台验证）**此前因「无实机」一直挂账。CI 接入后，
  使用 GitHub `ubuntu-22.04` runner 即可获得 x86_64-linux 实机验证面。
- 新增 job `linux-coroutine-smoke`：`apt 装 libpcre2-dev/pkg-config → zig build →
  协程面板冒烟 20 枚`。该平台命中 **asm 后端**（`x86_64 && linux`），覆盖
  `go_ctx_switch` x86_64 汇编、mmap 栈 + 保护页、`sigfault.addr`、poll(2)、SIGVTALRM 抢占。
- `build.zig` 的 `/opt/homebrew/lib` 改为**仅 macOS 目标**追加；Linux 走系统库路径。
- 本地验证：macOS 构建/单测通过、抽样 3 枚协程探针 PASS、YAML 三 job 解析正常。
  Linux 实跑读数以首次 CI run 为准（本地无 x86_64-linux 环境）。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 协程 asm 后端（x86_64） | 获得实机验证 | 此前仅设计稿标注「未验证」 |
| 协程 mmap/保护页/信号 | 获得实机验证 | Linux 分支代码已存在，首次运行验证 |
| CI 时长 | +1 job（约 20~30 分钟） | 与 macOS job 并行 |
| macOS 构建 | 零影响 | homebrew 路径条件仅对 macOS 生效 |
| AOT 产物 | 零影响 | Linux 目标仍按既有 `-L/usr/lib/...` + `-static` |
| 依赖 | Linux 侧需 `libpcre2-dev`、`pkg-config` | 已写入 workflow |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `.github/workflows/aot-ci.yml` | 新增 `linux-coroutine-smoke`（ubuntu-22.04，6 步） |
| `build.zig` | `addLibraryPath("/opt/homebrew/lib")` 包进 `if (target.result.os.tag == .macos)` |
| 设计稿 §5 | L-2 追加进展记录（job 名、覆盖点、读数以首次 run 为准） |

**平台矩阵对齐（`asm_supported`）**：

| 目标 | 后端 | CI 覆盖 |
|---|---|---|
| aarch64-macos | asm | `build-and-regress`（冒烟 20 枚） |
| x86_64-linux | asm | **`linux-coroutine-smoke`（本次新增）** |
| aarch64-linux | asm | 未覆盖（可选后续） |
| x86_64-macos | ucontext（回退） | 未覆盖 |
| 其他 | ucontext | 未覆盖 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 三 job 与平台矩阵

```mermaid
flowchart LR
    subgraph CI["aot-ci.yml"]
        J1["build-and-regress<br/>macos-14 (aarch64)"]
        J2["linux-coroutine-smoke<br/>ubuntu-22.04 (x86_64)"]
        J3["full-coroutine-panel<br/>nightly/dispatch"]
    end
    J1 --> A["asm 后端验证（aarch64）<br/>回归 13 项 + 冒烟 20 枚"]
    J2 --> B["asm 后端验证（x86_64）<br/>冒烟 20 枚（L-2）"]
    J3 --> C["全量 51 枚（macOS）"]
```

### 4.2 Linux job 执行链

```mermaid
sequenceDiagram
    participant R as ubuntu runner
    participant A as apt
    participant Z as zig
    participant P as co_panel
    R->>A: libpcre2-dev + pkg-config
    A-->>R: pkg-config --modversion libpcre2-8
    R->>Z: setup-zig 0.17.1 + cache
    R->>Z: zig build（native=x86_64-linux-gnu）
    Note over Z: asm_supported=true ⇒ 走 go_ctx_switch x86_64
    R->>P: run_co_panel.sh --only 冒烟 20 枚
    P->>P: 每枚 AOT 编译（zig build-exe -static）
    P-->>R: PASS/FAIL + SUMMARY
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| Workflow 作业层 | `linux-coroutine-smoke` | runs-on ubuntu-22.04、timeout 60 分钟、6 步 |
| Workflow 依赖层 | apt 步骤 | `libpcre2-dev`（动态 .so + 静态 .a）、`pkg-config`（zig 定位库）；打印版本与库文件便于排障 |
| 构建层 | `build.zig` | homebrew 路径条件化；Linux 由 zig 经 pkg-config/系统路径解析 pcre2 |
| 复用层 | `env.COROUTINE_SMOKE_ONLY` | 与 macOS job、`make ci` 共用同一分组（单一事实源） |

**为什么 Linux 走 `-static`**：`native_linker.zig` 对非 macOS 目标追加 `-static`
（既有口径），因此 `libpcre2-dev` 的静态 `.a` 是硬依赖，已在依赖步骤中显式校验。

## 6. 影响与风险评估

- **是否破坏式变更**：否。仅新增 job 与条件化库路径。
- **风险点**：
  1. **本地无法验证 Linux 实跑**（本机 macOS）：首次 CI run 可能暴露 Linux 特有差异
     （如 `-static` 下 glibc 静态库缺失、信号掩码行为差异）。缓解：依赖步骤显式检查
     `libpcre2-8.*`；失败日志可定位。
  2. 交叉编译本地探测失败属预期（macOS 无 Linux 版 pcre2），不代表 CI 会失败。
  3. Linux runner 编译较慢，20 枚探针可能接近 30 分钟（timeout 60 分钟留有余量）。
- **复测路径**：
  1. 推送后观察 `linux-coroutine-smoke` 首个 run；
  2. 若失败，优先看「安装系统依赖」与首个探针的 `COMPILE_FAIL` 日志；
  3. 本地回归：`make ci`（macOS）仍应全绿。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P0 | Linux 实跑未取证 | 待首次 CI run；若失败按日志修正依赖/静态链接 |
| P2 | aarch64-linux 未覆盖 | 可用 `ubuntu-22.04-arm`（GitHub 公开预览）后续补 |
| P2 | Linux 全量 51 枚未纳入 | 可并入 nightly（额外 30~60 分钟） |
| P2 | x86_64-macos 走 ucontext 未验证 | 可选 `macos-13` job |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P0 | 首次 run 后确认 Linux job 读数，失败则修依赖/链接 | L-2 收口 | 低 |
| P1 | nightly 追加 Linux 全量面板 | 平台覆盖 | 低 |
| P2 | 增 `macos-13`（x86_64）job 验证 ucontext 回退路径 | 后端矩阵完整性 | 中 |
| P2 | `ubuntu-22.04-arm` 覆盖 aarch64-linux | 平台覆盖 | 中 |

---

**关联工单**: [协程设计稿 §5 L-2](../../design/2026-11-08-go-style-coroutine-design.md)
**前置提交**: `105a68a`（CI 门禁接入）、`f4453f6`（D-4 修复）、`7d033ce`（回归固化）
