# AOT-CODEGEN-024 函数级共享异常清理：release 样板合并（含 P1 状态机 handler 表）

## 1. 高层摘要（TL;DR）

**原计划（IR 级 release 指令对合并）实测 0 收益**：Container.php 48 个、Application.php 34 个 IR `.release` 指令中，同块重复 release 与「release 后紧跟同寄存器重定义」均为 **0 个**——IR 层释放全是必要的一次性归还。真正的样板在 codegen：`generateCleanupCodeExcept` 在 **2,895 个异常检查点各自内联展开同一份函数级 cleanup 集合**（平均 32.7 项 × 2 行）。

本工单把这份内联展开合并为**函数级共享清理表**：函数入口构造一次 `__aot_exc_cleanup_regs` 指针表，全部异常站点共用一次 `runtime.aot_cleanup_exception()` 遍历调用。

**P1 阶段**：状态机 try/catch 的 handler 清理 case 也改用共享表——每 handler 一张「排除该 handler catch 引用集」的 `__aot_exc_cleanup_regs_h{N}`，在 case 内构造（仅异常路径执行），内联块 15 → 5。

基准（Laravel Application 切片，41 文件）：

| 指标 | 优化前 | P0 后 | P1 后 | 累计变化 |
|---|---|---|---|---|
| 生成码 `main.zig` 行数 | 303,893 | 127,942 | 127,136 | **−176,757 行（−58.2%）** |
| 生成码字节数 | 14,162,698 B | 6,075,240 B | 6,041,779 B | **−8,120,919 B（−57.3%）** |
| `release(...)` 行 | 112,434 | 23,407 | 23,407 | −79.2% |
| 内联清理块（`// Cleanup on exception`） | 2,895 | 15 | 5 | −99.8% |
| 共享清理调用（函数级表） | 0 | 2,880（123 处带 skip） | 2,880 | 新增 |
| handler 清理表 | 0 | 0 | 10 张 | 新增 |
| 产物二进制 | 8,483,528 B | 7,646,424 B | 7,646,424 B | **−837,104 B（−9.9%）** |

功能验证：切片 PHP/AOT 输出逐字一致；异常析构专项探针与修改前二进制**逐字相同**；多 handler/重抛/嵌套/finally 探针 `diff=0`；`zig build test`、`zig build test-aot` exit 0；热路径基准无退化（0.49~0.52s 噪声内）。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT codegen（`native_linker.zig`） | 函数入口新增共享清理表；`generateCleanupCodeExcept` 非 catch 上下文改发单次调用 |
| 运行期（`runtime_lib_template.zig`） | 新增 `aot_cleanup_exception(regs, skip)` 遍历归还 helper |
| IR / 优化器 | **不变**（本工单未改优化器；IR 级 release 合并在实测后确认无收益） |
| 状态机 try/catch 路径 | handler 清理 case 改为「每 handler 一张表 + 单次调用」；表在 case 内构造（仅异常路径执行），catch 引用集过滤不变 |
| 单块 / AST-direct 函数 | 主要受益面：每站点从平均 65 行清理降为 1 行调用 |
| 正常执行路径 | 语义不变；仅函数入口多一张栈上指针表（LLVM 可下沉至错误路径）；handler 表在异常分支内构造 ⇒ 正常路径零开销 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | ① 新增字段 `current_exc_cleanup_ids: ?[]const usize`；② `generateFunction` 在寄存器声明/`regMayHeap`/`capture_bound_slots` 就绪后收集可清理寄存器（排除 alloca、引用参数 alloca、`ref_ptr`、非 alloca 引用参数、`$this`），按 id 升序发射 `const __aot_exc_cleanup_regs = [_]*runtime.Value{...};`；③ `generateCleanupCodeExcept` 在 `current_catch_used_regs == null` 时改发 `runtime.aot_cleanup_exception(&__aot_exc_cleanup_regs, skip)`，catch 上下文回落原内联展开；④ **P1**：新增 `emitCatchSharedCleanup`，handler 清理 case 发射「排除 catch 引用集」的 `__aot_exc_cleanup_regs_h{N}` 表 + 单次调用；handler case 按 hidx 升序发射（生成码可复现） |
| `src/aot/runtime_lib_template.zig` | 新增 `pub fn aot_cleanup_exception(regs: []const *Value, skip: ?*const Value) void`：逐项 `if (!r.isNull()) { r.release(runtime_allocator); r.* = Value.initNull(); }`，`skip` 指针用于 catch 异常对象 |

## 4. 可视化概览

```mermaid
flowchart TD
  A[generateFunction] --> B[寄存器声明就绪]
  B --> C{cleanup_registers 非空?}
  C -->|否| D[不发表·走原路径]
  C -->|是| E[过滤 alloca/ref_ptr/this/引用参数]
  E --> F[升序发射 __aot_exc_cleanup_regs 指针表]
  F --> G[生成函数体]
  G --> H[异常检查点 generateCleanupCodeExcept]
  H --> I{catch_used_regs == null?}
  I -->|是| J[runtime.aot_cleanup_exception 一行调用]
  I -->|否| K[原内联 release 展开]
  G --> P[状态机 handler 清理 case]
  P --> Q[emitCatchSharedCleanup: 排除 catch 引用集]
  Q --> R[case 内构造 __aot_exc_cleanup_regs_hN + 单次调用]
```

```mermaid
flowchart LR
  subgraph 修改前
    A1[检查点 1: 32项 × release+initNull] --- A2[检查点 2: 32项 × release+initNull] --- A3[... 2895 处]
  end
  subgraph 修改后
    B0[入口: 1 张指针表] --> B1[检查点 1: 1 行调用] --> B2[检查点 2: 1 行调用] --> B3[... 2880 处]
    B1 -.-> R[runtime 单次遍历]
    B2 -.-> R
  end
```

```mermaid
sequenceDiagram
  participant F as 函数入口
  participant C as 异常检查点
  participant RT as aot_cleanup_exception
  participant H as 调用方/栈展开
  F->>F: 构造 __aot_exc_cleanup_regs
  C->>C: runtime.hasException()
  alt 有异常
    C->>RT: aot_cleanup_exception(&表, skip)
    RT->>RT: 逐项非 null 则 release + 置 null
    C->>H: return error.RuntimeError
  else 无异常
    C->>C: 继续下一条指令
  end
```

```mermaid
flowchart TD
  subgraph 分层
    L1[IR 层: .release 指令] -->|实测 0 可合并| X[不修改优化器]
    L2[codegen 层: cleanup 内联展开] --> Y[本工单改造点]
    L3[运行期: Value.release] --> Z[新增遍历 helper]
  end
```

## 5. 详细变更分析

### 5.1 模块层

| 端/模块 | 变更点 | 说明 |
|---|---|---|
| AOT 编译期（IR 优化器） | 无变更 | IR `.release` 指令：Container 48 / Application 34，同块重复 0、release 后紧跟重定义 0 ⇒ 合并收益为 0，不做无意义规则 |
| AOT codegen | `generateFunction` 共享表发射 | 表项过滤与内联路径同口径：`regMayHeap` 或捕获绑定槽放行；alloca / `ref_param_alloca` / `ref_ptr` / 非 alloca 引用参数 / `$this` 排除（避免对 `*Value`/`**Value` 取地址） |
| AOT codegen | `generateCleanupCodeExcept` 分派 | `current_catch_used_regs == null` ⇒ 单行共享调用；否则回落内联 |
| AOT codegen | `emitCatchSharedCleanup`（P1） | handler 清理 case：基于函数级表再排除 `catch_used_regs`，在 case 内构造 `__aot_exc_cleanup_regs_h{N}` 并单次调用；无函数级表时回落内联 |
| AOT 运行期 | `aot_cleanup_exception` | 遍历指针表；保留 `isNull` 守卫与置空语义（防二次释放）；`skip` 指针比较用于 catch 异常对象 |

### 5.2 行为等价性

- **释放集合**：内联路径与共享表使用同一函数级输入（`cleanup_registers`、`alloca_registers`、`ref_param_alloca_map`、`ref_ptr_regs`、`this_regs`、`capture_bound_slots`、`regMayHeap`），过滤条件逐项对应；handler 表额外排除该 handler 的 `catch_used_regs`（与内联逐项一致）。
- **释放顺序**：由 `cleanup_registers` 的 HashMap 迭代顺序改为 **id 升序**；handler 清理 case 亦按 hidx 升序发射。原顺序随 ASLR 漂移不可复现，新顺序稳定；修改前后二进制的析构顺序探针逐字相同。
- **正常路径**：不进入清理分支，仅函数入口多一张 `const` 指针表；handler 表在 case 内构造 ⇒ 正常路径零开销。热路径基准 0.49~0.52s（修改前后同噪声带），探针二进制 1,601,832 → 1,601,112 B。
- **skip 语义**：`except_reg` 为普通 `Value` 声明 ⇒ 传 `&reg_N`；为 alloca/ref_ptr/引用参数（不在表内）⇒ 传 `null`（等价于无需跳过）。
- **抑制计数**：handler 共享路径与原内联一致，先发 `php_error_suppress_reset()` 再清理。

### 5.3 涉及文件

| 文件 | 行数级别变更 |
|---|---|
| `src/aot/native_linker.zig` | +约 145 行（字段 5、收集与发射 48、分派 22、P1 `emitCatchSharedCleanup` 40、handler case 排序 10，含注释） |
| `src/aot/runtime_lib_template.zig` | +17 行（helper 与文档注释） |

## 6. 影响与风险评估

**是否破坏式变更**：否。IR 未变，运行期仅新增 helper；生成码结构变化但语义等价。

| 风险项 | 评估 | 缓解 |
|---|---|---|
| 二次释放 | 低 | helper 保留 `isNull` 守卫 + 置空，与原内联一致 |
| catch 异常对象被误释放 | 低 | `skip` 指针比较；handler case 排除该 handler 的 catch 引用集 |
| 析构顺序变化 | 低 | 原顺序本身不可复现；修改前后二进制探针逐字相同 |
| 热路径数组构造开销 | 低 | 基准无退化；LLVM 可将表构造下沉到错误路径；handler 表在异常分支内构造 |
| 状态机 try/catch | 低 | handler case 换表后过滤集合不变；多 handler/重抛/嵌套/finally 探针 `diff=0` |

**复测路径**：

1. `timeout 120 zig build` → 通过
2. `timeout 600 zig build test` → exit 0
3. `timeout 900 zig build test-aot` → exit 0
4. Application 切片（41 文件）：PHP 与 AOT 输出逐字一致（`app=...` / `answer=42`）
5. 异常专项探针（`exc_cleanup.php`）：修改前后 AOT 二进制输出逐字相同（6 处既有 PHP 差异不变）
6. 未捕获/抑制符/递归探针（`exc_uncaught.php`）：`BASE_NEW_IDENTICAL`
7. 多 handler 探针（`p1_handler_cleanup.php`：4 种 catch 类型/重抛/嵌套/finally）：`diff=0`
8. 既有探针 `p2_try_catch`、`p1_spl_autoload`、`p1_dup_cond`：DIFF_OK

## 7. 遗留问题 / 潜在问题

| 问题 | 说明 |
|---|---|
| 5 处内联清理未共享 | `cleanup_registers` 非空但过滤后无堆寄存器（全为 alloca/this/ref_ptr/标量）⇒ 无表可建，回落到注释 + 空循环；无实际收益空间 |
| ret 前清理未共享 | `// Cleanup` / `// Cleanup: release allocated values (except return value)` 共约 700 处，每函数/分支一次，非重复样板主体；后续可评估合并 |
| 既有 PHP 差异 | `exc_cleanup.php` 中 6 处（构造顺序、循环内对象未析构、覆盖写析构时机、异常未捕获）为**修改前已存在**，与本工单无关，另行立项 |

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P0 | 把 `p0_autoload` / `p1_container` 探针缺失的 `probes/composer` 依赖补回，恢复多文件 autoload 回归 | 回归覆盖 | 低 |
| P1 | ret 前清理（约 700 处）评估共享化 | 生成码再降 2~4% | 中 |
| P2 | 共享表仅对「站点数 ≥ 2」的函数发射，进一步减少 1 站点函数的表开销 | 生成码微降、热路径微升 | 低 |
| P2 | 将 `__aot_exc_cleanup_regs` 改为函数末尾 `@call(.never_inline)` 清理桩，减少 I-cache 占用 | 二进制再降 | 中 |
