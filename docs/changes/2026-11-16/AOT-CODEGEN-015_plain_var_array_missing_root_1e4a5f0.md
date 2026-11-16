# AOT-CODEGEN-015 变更摘要：普通变量数组「缺失根建链」与追加段错误修复

**提交**: `1e4a5f0`（fix(codegen): 修复普通变量数组缺失根建链与追加段错误）
**日期**: 2026-11-16
**范围**: IR 生成器写回路径 + 运行时 vivify 原语 + 内建表 + G21 回归探针

---

## 1. 高层摘要（TL;DR）

- PHP 中「未定义变量作数组根」的写操作会自动建链；AOT 此前静默丢值，`$q[] = v`（null 根）更会 **SIGSEGV**。
- 修复：新增运行时 `php_array_vivify`（null⇒[]；数组直通不分配）+ IR `tryEmitUndefinedArrayRootWrite`，在 5 个写回点接管「本函数此前从未定义的普通变量根」。
- 读写同源：写回落全局表（与既有「未定义局部读回落 `global_get`」一致）⇒ 循环内累加不再丢值。
- 热路径零退化：参数/已赋值局部（函数侧 `var register`）与 main 已赋值变量（`global_vars`）仍走原 `array_set`。
- 验证：目标探针 **11/11** 值断言、循环/函数 3/3、G21 **24/24**（新增 d 组 6 项）；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 语义正确性 | 修复 | `$q['k']++/+=/.=`、`$q['a']['b']++`、`$q[] = v`、`$q['k'] = v` 缺失根全部建链 |
| 内存安全 | 修复 | null 根 `array_push` 的 Release UB（段错误）消除 |
| 生成码体积 | 冷路径增加 | 仅「根从未定义」形态新增约 12 条 IR（vivify 调用 + ensure + 回写） |
| 热路径 | 不变 | 已定义数组/参数/main 已赋值变量的元素写走原 `array_set`，指令零变化 |
| 作用域 | 折中 | 缺失根写回落全局表（与既有读回落同源）；PHP 为局部语义，见 §7 |
| 兼容性 | 无破坏 | 无 PHP API 变化；新运行时函数仅内部使用 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | 新增 `php_array_vivify(v, allocator) !Value`：null⇒新建数组；数组直通（retain，不分配）；标量直通 |
| `src/aot/native_linker.zig` | 内建表登记 `php_array_vivify`（`needs_allocator=true`、`may_raise=false`） |
| `src/aot/ir_generator.zig` | 新增 `tryEmitUndefinedArrayRootWrite`（结构校验 / 接管条件 / 键收集 / vivify / ensure / 写叶 / 回写 / `global_set`）；接入简单赋值、语句·表达式复合赋值、前置/后置 `++/--` 共 5 处 |
| `co_accept21_codegen_regressions.php` | 新增 d 组 6 项：main 四形态、函数循环 50 轮累加、协程循环 20 轮 |
| `docs/known-issues/AOT-CODEGEN-015-…md` | 新工单：现象表、三条根因、修复、验证、边界 |
| 014 工单/摘要 | 修正 G21 计数（a7+b4+c7=18，非 19） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 源码形态"]
        A1["$q[k]++ / += / .=（根未定义）"]
        A2["$q[a][b]++"]
        A3["$q[] = v（此前 SIGSEGV）"]
        A4["$arr[k]++（已定义，热路径）"]
    end
    subgraph IRG["ir_generator 写回分发"]
        B1["tryEmitGlobalsElementWrite（$GLOBALS 根）"]
        B2["tryEmitUndefinedArrayRootWrite（普通变量缺失根）"]
        B3["通用 array_set（已定义/属性/引用等）"]
    end
    subgraph RT["运行时"]
        C1["php_array_vivify（null⇒[]，数组直通）"]
        C2["array_ensure / array_set / array_push"]
        C3["global_set ⇄ global_get（读回落同源）"]
    end
    A1 --> B2
    A2 --> B2
    A3 --> B2
    A4 --> B3
    B2 --> C1 --> C2 --> C3
```

### 4.2 接管判定（保证热路径零退化）

```mermaid
flowchart LR
    S["数组元素写回"] --> R{"链根是普通变量?"}
    R -- 否 --> O["原通用路径（属性/静态/引用等）"]
    R -- 是 --> G{"根是 $GLOBALS?"}
    G -- 是 --> H["014 链式写回"]
    G -- 否 --> M{"函数体 or main?"}
    M -- "函数体" --> V{"var register 已存在?"}
    V -- 是 --> O
    V -- 否 --> N{"引用/静态/引用参数/已声明全局?"}
    M -- "main" --> W{"global_vars 已登记?"}
    W -- 是 --> O
    W -- 否 --> N
    N -- 是 --> O
    N -- 否 --> Y["015 建链写回"]
```

### 4.3 执行时序（修复前 vs 修复后）

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant R as 读路径 generateVariable
    participant H as 015 写回
    participant G as 全局表
    P->>R: 读 $q（未定义）
    Note over R: 函数内无 register ⇒ 回落 global_get<br/>警告 Undefined variable $q，得 null
    Note over P: 修复前：increment 后 array_set(null) 静默跳过<br/>⇒ 值丢失；$q[] 追加直接 asArray(null) ⇒ SIGSEGV
    P->>H: 写回 value（修复后）
    H->>G: php_array_vivify(null) ⇒ []
    H->>H: 逐层 array_ensure → set/push → 自内向外回写
    H->>G: global_set($q, 容器)
    Note over G: 下一轮读取命中同一存储 ⇒ 累加正确
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 运行时 | `runtime_lib_template.zig` | `php_array_vivify` 三态分支：数组 retain 直通（不分配，避免循环内空数组抖动）；null 新建 `PHPArray`；其它类型原样返回（不扩大标量转换面） |
| 链接/内建表 | `native_linker.zig` | 静态字符串表登记，`.call` 直连 `runtime.php_array_vivify`，`needs_allocator` 追加 `runtime_allocator` 实参 |
| IR 生成 | `ir_generator.zig` | ① 结构校验阶段不评估键表达式；② 接管条件：函数体 `lookupVarRegister==null`、main `!global_vars.contains`，并排除引用/`static`/引用参数/已声明全局——**不用 `symbol_table.isDefined`**（函数体未进独立 scope，跨函数泄漏，实测导致 `$n` 误判）；③ 键收集根→叶；④ vivify；⑤ 追加到叶层 ensure / 赋值到叶父层 ensure；⑥ 自内向外回写后 `global_set`，main 同步登记 `global_vars` |
| 接入点 | `ir_generator.zig` | 简单赋值 `.array_access`（键收集前）、语句形复合赋值、表达式形复合赋值、前置 `++/--`、后置 `++/--`（`$GLOBALS` 助手之后、通用 `array_set` 之前） |
| 验收 | `co_accept21_codegen_regressions.php` | d 组 6 项，覆盖 main 四形态、函数内 50 轮累加、协程内 20 轮自增+追加 |
| 文档 | 工单 015 / 014 修正 | 现象与根因、边界四项（已定义 null 根 / unset / 标量根 / 作用域折中）；G21 计数修正为 18（a7+b4+c7） |

## 6. 影响与风险评估

- **是否破坏式变更**：否。已定义数组、参数、main 已赋值变量、属性链、引用变量、静态变量全部走原路径，生成码不变。
- **变更影响范围及明细**：
  - 仅「本函数此前从未定义的普通变量根」的数组元素写；该类形态此前全部丢值（或崩溃），无「原先正确、现在改变」的行为面。
  - 写回落全局表：与 AOT 既有「未定义局部读回落 `global_get`」一致；否则循环内读写不同源会再次丢值（本批实测 `d.fn_loop` 首版即因此失败）。
- **需要特别注意的点**：
  - `symbol_table.isDefined` 在本仓库不可作为「变量已定义」判据（函数体共享 scope）；本批改用 `var_registers`/`global_vars` 运行期生成序判据。
  - 缺失根告警序列仍为 AOT 既有口径（`Undefined variable` + `Trying to access array offset on null`），与 PHP 的 `Undefined array key` 措辞不同——值语义一致，按既有豁免处理。
  - 键表达式在「读操作数」与「写回」两处各求值一次（与既有口径一致）。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 24 项全 `ok` + `G21 DONE`；
  3. 手写对拍：`$q['k']++;`、`$q['a']['b']++;`、`$q[] = 3;`、`for(...) $cnt['k']++;` ⇒ 与 `php` 值一致且无崩溃。

## 7. 遗留问题 / 潜在问题

- **已定义但值为 null 的根**（`$z = null; $z['k']++;`）仍走原路径丢值；需每次元素写前加运行期 null 检查，属热路径成本，待单独评审。
- **`unset($q)` 后再作根**：`unset` 不移除 `global_vars` 登记 ⇒ 仍走原路径。
- **标量根**（`$x = 5; $x['k']++`）维持既有静默跳过口径，未对齐 PHP 告警/转换。
- **作用域折中**：函数内缺失根写回全局表，跨函数同名可见（PHP 为局部变量）；与既有读回落同源。
- 720 语料全量未重跑（本轮按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段跑 720 全量，确认本批写回改造零漂移 | 全局回归 | 中 |
| P2 | 已定义 null 根：分支式修复（`isNull()` 才走建链，非 null 保持原路径）并基准验证热路径开销 | 语义完整性 | 中 |
| P2 | `unset($var)` 在 main 侧同步移除 `global_vars` 登记，使后续缺失根判定生效 | 语义边角 | 低 |
| P2 | 缺失根告警措辞对齐 PHP（`Undefined array key` / `Undefined variable` 序列） | 告警保真 | 低 |
| P2 | 标量根（int/string/false）的 PHP 报错/转换形态对拍 | 语义边角 | 中 |
