# AOT-CODEGEN-023 try/catch 状态机样板压缩：按 handler 共享异常清理

## 1. 高层摘要（TL;DR）

把状态机函数中「每个异常抛点内联整段清理」改为「抛点两行跳转 + 每个 handler 一段共享清理 case」：抛点从平均 44 行清理缩减为 4 行路由，清理逻辑由合成 case 执行一次后再跳转 handler。

基准（Laravel Application 切片，41 文件）：

| 指标 | 优化前 | 优化后 | 变化 |
|---|---|---|---|
| 生成码 `main.zig` | 15,057,835 B | 14,162,698 B | **−895,137 B（−5.94%）** |
| 产物二进制 | 8,680,520 B | 8,483,528 B | **−196,992 B（−2.27%）** |
| 异常路由站点 | 864 处（内含清理） | 864 处 × 4 行 + 25 段共享清理 | 路由样板大幅下降 |

功能验证：`try/catch/finally`、嵌套 try、重新抛出、内建调用异常路径探针与 PHP 8.5.8 逐字一致；`zig build test`、`zig build test-aot` exit 0。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT 状态机代码生成 | 异常路由发射形态、switch 新增合成清理 case |
| 单块/AST-direct 路径 | 保持旧形（站内清理），行为不变 |
| 运行期语义 | 不变（清理集合与跳转目标等价；仅执行位置从抛点移至共享 case） |
| IR / 优化器 | 不变 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | 新增 `current_shared_cleanup_id` 与 `emitExceptionRoute`（状态机下有共享清理则只发跳转，否则保持旧形）；状态机按 handler 预分配清理 case 编号（`block_count + i`），未捕获用单独 case；生成 `__aot_cleanup_handler_N` / `__aot_cleanup_uncaught` 合成 case；AST-direct 入口显式关闭共享清理；27 处同构路由块统一走 helper（脚本化替换并逐组校验命中数），12 处特殊站点（异常变量释放、自定义返回路径）保持原样 |

## 4. 可视化概览

```mermaid
flowchart TD
  A[抛点: runtime.hasException] --> B{状态机且有共享清理?}
  B -->|是| C[current_block = 清理case; continue]
  C --> D[__aot_cleanup_handler_N]
  D --> E[统一 release/null 清理]
  E --> F[current_block = handler_N; continue]
  B -->|否| G[站内 generateCleanupCode + 跳转/上抛]
```

```mermaid
sequenceDiagram
  participant Try as try 块
  participant SM as 状态机
  participant CL as 共享清理 case
  participant H as catch 块
  Try->>SM: 调用抛异常
  SM->>SM: hasException ⇒ current_block = cleanup_id
  SM->>CL: switch 进入清理 case
  CL->>CL: 释放 may-heap 临时值（跳过 catch 引用集）
  CL->>H: current_block = handler_idx
```

## 5. 详细变更分析

### 5.1 为什么可以共享

清理集合只依赖：函数级 `cleanup_regs`/`alloca_regs`/`ref_ptr_regs`/`$this`/引用参数表、函数级抑制标志，以及**该 handler 的 catch 子图引用寄存器集**（`catch_used_regs_map`）。同一 handler 覆盖的所有块这些输入完全一致，因此清理文本一致；原先逐站点内联只是发射位置不同。

### 5.2 合成 case 编号

- 真实块编号 `0..block_count-1`；
- 每个出现过的 handler 分配 `block_count + i`；
- 未捕获路径分配 `block_count + handlers.count`，case 内执行清理后 `return error.RuntimeError`（与旧形一致）。
- 抛点只设置 `current_block`，不触碰 `prev_block`，与旧路由对 catch 块 PHI 的行为逐字节一致。

### 5.3 覆盖面

- 统一转换 27 处发射点（`emitThrowSiteRouting`、`generatePostCallExceptionCheck`、`emitBuiltinCallCatchSuffix` 与 24 处同构内联块），按缩进/`continue` 写法/是否清理分组替换，组命中数：14/5/1/1/2/2。
- 保留 12 处特殊站点：异常变量定向释放（`generateCleanupCodeExcept(reg.id)`）、`return runtime.Value.initNull()` + `return_generated` 分支、非路由的 `hasException` 检查（如 preg 写回）。

### 5.4 行为等价性

- 异常路径：清理集合与旧形相同（同一 handler 的 catch 引用集、函数级 alloca/ref/this 过滤），顺序按 `cleanup_regs` 原序。
- 无异常路径：只多一次 `switch` 跳转到清理 case 的可能编号，实际不会进入；正常执行流生成码除缩进外不变。
- 单块/AST-direct：`current_shared_cleanup_id` 为 null，发射旧形。

## 6. 影响与风险评估

- **破坏式变更**：无公开接口/IR 变更。
- **性能**：异常路径多一次 switch 分派（可忽略）；生成码与二进制体积下降。
- **风险点**：共享清理依赖「同一 handler 的清理集合一致」这一不变量；未来若引入按块差异化清理（例如块级所有权分析），需同步拆分共享 case。代码中以注释标注该不变量。
- **复测路径**：
  - `timeout 120 zig build`
  - `timeout 600 zig build test`
  - `timeout 600 zig build test-aot`
  - `p2_try_catch` 探针与 PHP 逐字一致
  - Application 切片输出 `app=Illuminate\Foundation\Application`、`answer=42`
  - Container/Support、`r19`、`p1_spl_autoload` 输出不变

## 7. 遗留问题

1. 生成码最大的剩余样板是 **IR 级 `.release` 指令对**（Application 切片统计：8 空格缩进的 `release + initNull` 共 163,442 行 / 7.69MB，约占生成码 54%）。
2. 12 处特殊异常站点仍内联清理（低频，收益小）。
3. try/catch 状态机的 `prev_block` 赋值仅在目标块含 PHI 时才必要，目前全部边都赋值（约 13KB）。

## 8. 后续建议

| 优先级 | 事项 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | IR release 指令对合并/下沉（同值 release+null 成对压缩或惰性释放） | 生成码体积（最大头） | 高 |
| P2 | `prev_block` 仅在目标块含 PHI 的边发射 | 生成码体积 | 低 |
| P2 | 寄存器声明按实际使用裁剪 + 清理清单压缩 | 生成码体积 | 中 |
| P2 | 按包/目录拆分 Zig 编译单元并行化 | 全量编译可行性 | 高 |
