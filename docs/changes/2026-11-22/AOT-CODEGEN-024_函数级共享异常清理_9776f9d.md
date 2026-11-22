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
| `src/aot/native_linker.zig` | +约 145 行（字段 5、收集与发射 48、分派 22、P1 `emitCatchSharedCleanup` 40、handler case 排序 10，含注释）；本轮统一发射点后净 −322 行（见 8.3） |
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
| ret 前清理已统一、未共享 | 35 处 `// Cleanup` 发射点已收敛到 `emitCleanup`（见 8.3）；共享表实测负收益（1.33 站点/函数，552/706 仅 1 站点）⇒ 保留内联 |
| 既有 PHP 差异 | `exc_cleanup.php` 中 6 处（构造顺序、循环内对象未析构、覆盖写析构时机、异常未捕获）为**修改前已存在**，与本工单无关；已单独立项 `AOT-CODEGEN-025` 并**全部修复**（D1/D2/D3，`exc_cleanup` 现与 PHP 逐字一致） |

## 8. 后续开发 / 优化建议

### 8.1 本轮「后续建议全部执行」结果

| 建议 | 结论 | 数据 |
|---|---|---|
| P0 补回 `probes/composer` 依赖，恢复 p0/p1 回归 | **完成**（改法升级为根治） | ① `multi_file_compiler`：`temp_options.input_file = file_path`，修复每个 include 单元的 IR `source_file` 误用入口文件 ⇒ `__DIR__`/`__FILE__` 正确；② `parser.parseConst` 增加 `in_class`：类常量名不再做命名空间解析（原先注册名变成 `Ns\K`，`C::K`/`self::K`/`static::K` 全部查不到）；③ p0/p1 探针改为静态 require 链（composer ClassLoader 的动态 include 无法 AOT 闭环）。结果：`p0_autoload`、`p1_container` 与 PHP **DIFF_OK**（`version=12.73.0` 走 `static::VERSION` 延迟绑定）；附验证探针 `const_lsb`：`static::V`（基类/子类）、`self::V`、`A::V`、`B::V` 全部逐字一致 |
| P1 ret 前清理（约 940 处）评估共享化 | **已评估：不回滚式保留（实测负收益）** | 函数级 ret 表 701 张，但 `writeCleanupExcludingReturn` 实际仅 20 处调用点（其余 `// Cleanup` 来自 31 个其它发射点）⇒ 生成码 127,212 → 128,740（+1.2%）、字节 +2.1%、二进制 −0.64%。已回滚；后续须先把 31 处发射点收敛到统一 helper，再按站点数门控 |
| P2 清理桩改 `@call(.never_inline)` | **实测零影响，已回滚** | 二进制前后均为 7,647,672 B（LLVM 本来就未内联该桩）；生成码反而 +78 KB（`@call` 语法更长） |
| P2 共享表仅对站点数 ≥ 2 的函数发射 | **实测负收益，已回滚** | 单站点函数回落内联后，一处内联展开（约 60 行）远大于表声明（1 行）⇒ 生成码 127,212 → 131,196（+3.1%）、字节 +2.56%、二进制不变 |

### 8.2 下一轮建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | ~~统一 31 处 `// Cleanup` 发射点到统一 helper~~ | **本轮已完成**，见 8.3 | — |
| P2 | ~~把 `p0/p1` 静态 require 链纳入 `zig build test-aot` 门禁~~ | **已完成**：`fixtures/aot_diff/regression`（静态 require 链 + 025 异常语义探针），见 `AOT-CODEGEN-025` 第 12 节 | 低 |
| P2 | ~~`exc_cleanup.php` 6 处析构顺序差异另行立项~~ → **已立项并全部修复**：`AOT-CODEGEN-025_exc_cleanup析构语义差异立项_ce995c1.md`（D3 异常丢失 P0 / D2 异常期析构 P1 / D1 析构时机 P1） | 语义对齐 | 中 |

### 8.3 本轮「统一清理发射点」结果（P1 建议落地）

| 项 | 数据 |
|---|---|
| 收敛站点 | 37 处 `emitCleanup` 调用点（覆盖 ret / 否则分支 / 无终止符 / 状态机 return）；`writeCleanupExcludingReturn`（12 处）与 `writeThrowTerminator` 共用同一 `emitCleanupBody` |
| 源码净变更 | `native_linker.zig` 净 −322 行（124 插入 / 446 删除） |
| 生成码（Application 切片 41 文件） | 127,212 → 126,953 行（−259）；6,069,772 → 6,011,874 B（−57,898，−0.95%） |
| 产物二进制 | 7,647,664 → 7,499,920 B（−147,744，−1.93%） |
| `release(...)` 行 | 22,999 → 22,999（**释放集合逐站点完全不变**） |
| 等价性 | 生成码去掉 `if (!x.isNull())` 守卫后逐行比较：非空行差异 **0**；520 行差异全部是旧注释前缀 `"\n    // Cleanup"` 带来的空行删除 |

统一口径（`CleanupOptions`，默认 = 形态 C 完整过滤）：排除返回/异常寄存器、`shouldReleaseReg == false`、`$this`、`ref_ptr`、引用参数 alloca；alloca 走 `.*.release`，普通寄存器直接 `release`。历史差异用显式选项保留：`skip_alloca`（单块 throw 只清临时量）、`skip_stored_to_alloca` + `skip_unset` + `allow_capture_bound`（单基本块族）、`pad`（站点额外缩进）。

**非 alloca 不再发 `isNull` 守卫**：`Value.release` 对 null 直接回落（`isRef`/`isString`/`isArray`/…/`hasResourceType` 全不匹配）⇒ 守卫是纯代码噪声，这是本次生成码/二进制下降的主要来源。

顺带修复的历史问题：

- `tryGenerateSimpleIfElsePattern` 的 then 返回臂曾连续发射两份相同 cleanup（`appendThisRetainIfNeeded` 前一份、返回类型分支内再一份），void 分支还有第三份 ⇒ 合并为一次。
- 单基本块 `else`/无终止符路径删除遗留 `DBG-CLEANUP` 调试打印（每寄存器一行 stderr）。

共享化评估（结论：不做）：

- 切片中 706 个函数共 941 个清理块，平均 **1.33 个/函数**，552 个函数只有 1 个站点 ⇒ 表声明开销 ≥ 单站点内联收益；与上一轮「701 张表仅 20 处实际调用 ⇒ +1.2%」一致。
- 站点 ≥ 2 才发表的门控上一轮已实测 +3.1%，不再重复。

**保留未统一的站点**（语义特化，不属 ret 前清理族）：

| 站点 | 原因 |
|---|---|
| `generateCleanupCodeExcept` 内联回落 | 已有函数级 `aot_cleanup_exception` 主路径；回落分支需按 catch 引用集过滤 |
| 状态机 `generateTerminatorSimple` 的 ret/throw | ret 只放行 alloca + 自有调用结果（带 liveness）；throw 跳过 alloca / 逃逸 throw 只清局部槽 |
| `generateReturnInBlock` | 只释放 alloca 槽（无注释头，不在本族） |
| `// Cleanup: {label}` | 标签说明，不是清理发射点 |

**验证**：

1. `timeout 240 zig build` → exit 0
2. `timeout 600 zig build test` → exit 0
3. `timeout 900 zig build test-aot` → exit 0
4. Application 切片：PHP 与 AOT 输出逐字一致（`app=Illuminate\Foundation\Application` / `answer=42`）；修改前后 AOT 二进制输出相同
5. 7 个功能探针 `p0_autoload`、`p1_container`、`p2_try_catch`、`p1_handler_cleanup`、`p1_spl_autoload`、`p1_dup_cond`、`const_lsb`：与 PHP **DIFF_OK**
6. 异常探针 `exc_cleanup` / `exc_uncaught`：HEAD 编译器 vs 新编译器产物输出**逐字相同**（6 处既有 PHP 差异不变）
7. 热路径基准 `bench_hot_cleanup`：user 0.50~0.53s，与修改前 0.49~0.52s 同噪声带，无退化
