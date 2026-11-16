# AOT-CODEGEN-014 续修：`$GLOBALS` 嵌套容器 / 追加 / 自动建链写回

**提交**: `57621b1`（fix(codegen): 修复 $GLOBALS 嵌套容器追加与缺失根建链写回）
**日期**: 2026-11-12
**范围**: IR 生成器 `$GLOBALS` 元素写回路径（简单赋值 / 复合赋值 / 前置·后置 `++/--`）+ G21 回归探针

---

## 1. 高层摘要（TL;DR）

- `$GLOBALS` 根链写入统一为**全局表 RMW 写回**：`$GLOBALS[k0][k1]… = v`、`…[] = v`、`…++/--/+=/.=` 全部经 `global_get_dynamic` → 缺失根 `array_new` 建链 → 逐层 `array_ensure` → 写叶 → 自内向外回写 → `global_set_dynamic` 落表。
- 修复两类静默数据丢失：**追加 `$GLOBALS['a'][] = v` 丢失**（`array_push` COW 克隆到临时寄存器且无正确写回）、**缺失根不建链**（`$GLOBALS['u']['k']++` 后 `$u` 仍未定义）。
- 单键非追加（`$GLOBALS['x'] = v` / `++` / `+=`）保持原 `global_set_dynamic` 热路径，零额外指令。
- 验证：G21 扩至 **18/18 PASS**（新增 c 组 7 项，覆盖 main / 函数 / 协程；a 7 + b 4 + c 7）；三维链对拍 5/5 与 PHP 8.5.8 一致；`zig build` / `zig build test` rc=0。
- 遗留：普通变量 `$q['k']++`（`$q` 未定义）的自动建链仍未修（通用 lvalue 路径，待评估热路径影响）。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 语义正确性 | 修复 | 追加 / 嵌套 / 缺失根三类 `$GLOBALS` 写入不再丢失 |
| 生成码体积 | 局部增加 | 仅嵌套/追加形态新增约 10 条 IR（读根、null 判定、select、ensure、回写） |
| 单键热路径 | 不变 | `$GLOBALS[k] = v/++/+=/.=` 仍为一条 `global_set_dynamic` |
| 运行时开销 | 可忽略 | 嵌套写通常出现在初始化/统计路径；无新增运行时函数 |
| 兼容性 | 无破坏 | 无 PHP API/语法变化；普通数组写路径未改 |
| 协程 | 同样受益 | 协程内 `$GLOBALS` 嵌套写经同一 IR 路径 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/ir_generator.zig` | 重写 `tryEmitGlobalsElementWrite`：结构校验 → 键收集 → 单键快路径 → 链式 RMW（含 null 根建链、逐层 ensure、自内向外的写回、`global_set_dynamic`）；简单赋值 `.array_access` 分支提前接入并删除原「仅单键」特判 |
| `co_accept21_codegen_regressions.php` | 新增 c 组 7 项：`main_append` / `nested_rmw` / `deep_set_add_dot` / `autoviv_inc` / `append_undef` / `fn_deep` / `coro_nested` |
| `docs/known-issues/AOT-CODEGEN-014-…md` | 新增 §六：复现读数、根因、修复、验证与边界 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构（业务模块 / 目标）

```mermaid
flowchart TB
    subgraph PHP["PHP 源码形态"]
        A1["$GLOBALS[k0] = v / ++ / +="]
        A2["$GLOBALS[k0][k1]… = v / ++"]
        A3["$GLOBALS[k0][] = v"]
    end
    subgraph IRG["ir_generator.tryEmitGlobalsElementWrite"]
        B1["① 结构校验（根 = $GLOBALS，不评估键）"]
        B2["② 键收集（根→叶）"]
        B3["③ 单键非追加 → global_set_dynamic"]
        B4["④ 链式 RMW + 顶层写回"]
    end
    subgraph RT["运行时全局表（native_linker 生成）"]
        C1["getGlobalVarDynamic / setGlobalVarDynamic"]
        C2["global_vars（权威）+ $GLOBALS 快照（读时重建）"]
    end
    A1 --> B1 --> B2 --> B3 --> C1
    A2 --> B1
    A3 --> B1
    B2 --> B4 --> C1
    C1 --> C2
```

### 4.2 业务流程（链式写回决策）

```mermaid
flowchart LR
    S["写回点：赋值 / ++ / -- / 复合赋值"] --> D{"根是 $GLOBALS?"}
    D -- 否 --> G["通用 array_set 路径（不变）"]
    D -- 是 --> E{"单键且非追加?"}
    E -- 是 --> F["global_set_dynamic（热路径）"]
    E -- 否 --> H["global_get_dynamic(k0)"]
    H --> I{"值为 null?"}
    I -- 是 --> J["array_new 建链（PHP 自动建链）"]
    I -- 否 --> K["沿用现有数组"]
    J --> L["逐层 array_ensure"]
    K --> L
    L --> M["array_set / array_push 写叶"]
    M --> N["自内向外 array_set 回写"]
    N --> O["global_set_dynamic(k0) 落全局表"]
```

### 4.3 执行时序（`$GLOBALS['a'][] = 10` 修复前后对比）

```mermaid
sequenceDiagram
    participant M as main
    participant S as $GLOBALS 快照
    participant G as global_vars
    M->>S: 读 $GLOBALS['a']（rc：全局表+快照+临时 ≥3）
    Note over M: 修复前：array_push 检测 rc>2 → 克隆到临时 → 追加进克隆<br/>写回 global_set("$GLOBALS", …)（错误名字）⇒ $a 不变
    M->>G: getGlobalVarDynamic('a')（修复后）
    M->>M: array_push（可能克隆）→ 得到最新容器
    M->>G: setGlobalVarDynamic('a', 容器)
    Note over G: 同指针 ⇒ 跳过 COW；不同指针 ⇒ 安装克隆<br/>⇒ $a[0] == 10
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| IR 生成 | `src/aot/ir_generator.zig` | 结构校验阶段的节点遍历不触发键表达式求值（避免误消费副作用）；键收集顺序与既有简单赋值一致（外层→内层评估、插入头部）；链式 RMW 的 `level` 记录 ensure 深度，回写循环从叶到根依次 `array_set(parent, key, child)` |
| IR 生成 | 同上 | 简单赋值 `.array_access` 分支：在键收集前调用链式写回，命中即 `return value_reg`；删除原 `$GLOBALS` 单键特判（已被③覆盖） |
| IR 生成 | 同上 | 4 个既有写回点（前置/后置 `++/--`、语句/表达式复合赋值）无需改动，自动获得嵌套/追加能力 |
| 运行时 | `native_linker.zig`（未改） | 复用既有 `global_get_dynamic` / `global_set_dynamic` / `array_ensure` / `array_new` / `select`，无新增运行时函数 |
| 验收 | `co_accept21_codegen_regressions.php` | c 组 7 项覆盖：追加（main）、嵌套 RMW、深层 set/`+=`/`.=`、缺失根 `++`、缺失根追加、函数上下文、协程上下文 |
| 文档 | 014 工单 §六 | 复现表（6 形态）、双根因、修复步骤、验证读数、边界与未修项 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。单键热路径生成码逐字不变；普通数组 / 对象属性写路径未改。
- **变更影响范围及明细**：
  - 仅 `$GLOBALS` 根链写入；嵌套/追加形态由「依赖共享数组原地变更」改为「显式 RMW + 顶层写回」，语义更稳。
  - COW 交互：`array_push` 克隆后由顶层 `global_set_dynamic` 安装新容器；`setGlobalVarDirect` 对同指针跳过 COW、异指针按值语义克隆，避免 UAF/双持有。
- **需要特别注意的点**：
  - 缺失根的告警措辞仍为 AOT 既有口径（`Undefined array key X` 等），与 PHP 的 `Undefined global variable $X` 不同——值语义一致，措辞差异按既有豁免处理。
  - 回写会使 `$GLOBALS` 根容器多一次 retain/release 配对；已按 `setGlobalVarDirect` 同指针分支验证无泄漏（G21-c 协程路径压力下 rc=0）。
  - 键表达式在「读操作数」与「写回」两处各求值一次（与既有 `++/+=` 写回口径一致）；含副作用键为低频边角。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 18 项全 `ok` + `G21 DONE`；
  3. 手写对拍：`$a=['b'=>1]; $GLOBALS['a'][]=10;`、`$GLOBALS['u']['k']++;`、三维缺失链 set/`++`/追加 ⇒ 与 `php` 输出一致。

## 7. 遗留问题 / 潜在问题

- 普通变量 `$q['k']++`（`$q` 未定义）仍不建链（通用 lvalue 路径未改）——需评估对 `$arr[$k]++` 热路径的指令增量后单独修。
- `$GLOBALS` 缺失根的告警措辞与 PHP 不一致（既有口径）。
- `$GLOBALS['a'][] = v` 当 `$a` 为非数组标量时未专测（PHP 抛错/告警形态），未纳入本批。
- 720 语料全量未重跑（本轮按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 普通变量数组元素 `++/+=` 的缺失根自动建链（先用编译期符号表判定「根从未定义」以避开热路径） | 通用语义完整性 | 中 |
| P1 | 低负载时段跑 720 全量，确认本批 `$GLOBALS` 写回改造零漂移 | 全局回归 | 中 |
| P2 | `$GLOBALS` 缺失根告警措辞对齐 PHP（`Undefined global variable $X`） | 告警保真 | 低 |
| P2 | `$GLOBALS['a'][] = v` 在 `$a` 为标量/字符串时的 PHP 报错形态对拍 | 边角语义 | 低 |
| P2 | 键表达式副作用形态（`$GLOBALS[$i++]++`）的求值次数专项评审 | 语义边角 | 中 |
