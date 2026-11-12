# 协程 M3-1 栈扩容 & M3-3 多协程期 cycle-GC 变更摘要

**提交**: `be86ce6`（feat(coroutine): 落地 M3-1 栈扩容与 M3-3 多协程期 cycle-GC）
**日期**: 2026-11-12
**范围**: 协程栈（容量/水位/诊断）+ cycle-GC 门禁 + 回归探针

---

## 1. 高层摘要（TL;DR）

- **M3-1（D9=A）**：协程栈 256KB → **1MB**（≈500 层），mmap 按需驻留；新增栈水位 `stack_peak`（挂起点采样）；溢出 fatal 文案附 `peak_suspend`/`stack`。
- **M3-3（D10=A）**：移除多协程活跃期 cycle-GC 的两处门禁（自动 + 显式）；trial-deletion 不依赖栈 root，挂起协程持有的环按 ref_count 判活。
- 新增探针 **G22a / G22b / G23**，面板扩至 **49 枚**。
- 验证：新探针 3/3、全量面板 **49/49**、`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 协程栈 | 容量 ×4 | 1 万协程 ≈10GB 虚拟，RSS 只计触碰页 |
| 递归深度 | 120 层 → ≈500 层 | 超过仍由 guard page 致命（附水位读数） |
| cycle-GC | 多协程期恢复 | 不再整体停用；收集逻辑本身未改 |
| 性能 | 可忽略 | 水位：每次挂起 1 次比较；GC：算法未变 |
| 兼容 | 无破坏 | 无新 PHP API；`multiActive()` 保留 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/concurrency_runtime.zig` | `STACK_SIZE=1MB`；`Coroutine.stack_peak`；`ctxSp`/`recordStackPeak`；`parkToDispatcher` 记录峰值；guard fatal 文案扩展；`multiActive` 注释更新 |
| `src/aot/runtime_lib_template.zig` | 移除 `gcMaybeCollect`、`gcCollectCycles` 两处 `multiActive()` 门禁 |
| `co_accept22a_deep_ok.php` | 协程 `deep(400)` + main `deep(200)` |
| `co_accept22b_overflow.php` | 2000 层触发 guard（期望 rc=255，文案含 `stack=1024KB`） |
| `co_accept23_gc_multi.php` | 挂起持环 / 强制 GC / 环回收 / 协程内 GC / 2 万次 churn |
| `scripts/run_co_panel.sh` | 46 → 49 枚 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 栈水位采集

```mermaid
sequenceDiagram
    participant C as 协程
    participant S as 调度器
    C->>C: 执行业务（栈向下生长）
    C->>S: parkToDispatcher（保存 ctx：sp 落盘）
    S-->>C: 恢复（recordStackPeak: used = usable_top - sp）
    Note over C: stack_peak = max(peak, used)
    C->>C: 递归触底 → guard page SIGSEGV
    Note over C: fatal 文案带 peak_suspend / stack=1024KB
```

### 4.2 M3-3 门禁移除

```mermaid
flowchart LR
    A[对象 release / 环脱链] --> B{gcMaybeCollect}
    B -- 修复前 --> X[multiActive? 有 worker ⇒ 直接返回]
    B -- 修复后 --> C{阈值到?}
    C -- 是 --> D[gcCollectCycles]
    D --> E[MarkGray → Scan → CollectWhite]
    E --> F[挂起协程栈引用的环: ref_count>0 ⇒ 判黑存活]
```

## 5. 详细变更分析

| 层 | 变更点 |
|---|---|
| 栈分配 | `StackAlloc.alloc` 不变（mapping + guard），仅 `STACK_SIZE` 改 1MB |
| 上下文切换 | 保存路径 `parkToDispatcher` 增加 1 次 SP 读取与比较（asm 后端） |
| 诊断 | `guardSegvHandler` 文案：`peak_suspend=XKB / stack=1024KB` |
| GC | 仅移除 2 个早退分支；`multiActive()` 与其调用面语义注释更新 |
| 验收 | G22a（能力）/ G22b（诊断）/ G23（安全性） |

## 6. 影响与风险评估

- **是否破坏式**：否。栈更大只增虚拟地址占用；GC 恢复本质是放开既有算法。
- **特别注意**：
  - 水位只在挂起点采样：无挂起的长递归溢出时 `peak_suspend=0` 属预期，以 `stack=` 为准；
  - `ucontext` 后端不采集水位；
  - GC 恢复的安全前提是「栈引用均已 retain」；未来若引入借用式栈引用需回退门禁。
- **复测路径**：
  1. `./scripts/run_co_panel.sh`（49 枚）；
  2. 协程内深递归 400 层应成功、2000 层应 rc=255 且文案含 `stack=1024KB`；
  3. worker 挂起持环时 main `gc_collect_cycles()` 后对象仍可读。

## 7. 遗留问题 / 潜在问题

- >500 层深递归仍需分段栈（拷栈已否决：by-ref 原始栈指针无栈图可修）。
- 水位不覆盖「无挂起」路径，无法给出溢出前的精确深度。
- D-4（对象 `__destruct` 即时性）仍开放，与 M3-3 无直接关系。
- 720 语料全量未重跑（GC 改动影响面在环收集；建议低负载时段补跑）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 720 语料全量重跑（低负载时段）确认 GC 改动零漂移 | 全局回归 | 中 |
| P1 | 栈水位接入调试输出（如 `Q4_STACK_DEBUG=1` 时协程退出打印峰值） | 可观测性 | 低 |
| P2 | 分段栈评审（仅当出现 >500 层真实需求） | 深递归能力 | 大 |
| P2 | GC 压力探针加入 720 语料（环 + 协程组合） | 长期门禁 | 低 |
