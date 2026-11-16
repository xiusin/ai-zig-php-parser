# AOT-CODEGEN-015 续修变更摘要：已定义 null 根 / unset 后的数组元素写回

**提交**: `9b04693`（fix(codegen): 修复已定义 null 根与 unset 后的数组元素写回）
**日期**: 2026-11-16
**范围**: IR 生成器（null 根跟踪 + 015 接管条件 + 写回存储分流）+ G21 探针

---

## 1. 高层摘要（TL;DR）

- 覆盖上一批遗留的两类「缺失根」：**已定义但值为 null**（`$z = null; $z['k']++;`）与 **`unset($q)` 后再作根**，PHP 自动建链，AOT 此前丢值。
- 机制：编译期 **null 根跟踪**（`maybe_null_vars`）——`$v = null` / `unset($v)` 标记，赋非 null 或建链成功清除；仅用于选择写回路径，不改变语义。
- 015 接管条件扩展：已定义变量**带标记**时也进入建链 RMW；未标记者仍走原热路径（零额外指令）。
- 写回存储按定义形态分流（读写同源）：已定义局部 `store` 回 alloca；未定义局部 / main / 已声明全局 `global_set`。
- 验证：null 根专项 **10/10** 与 PHP 8.5.8 全等；G21 **30/30**（新增 e 组 6 项）；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 语义正确性 | 修复 | null 根 / unset 后的 `++/--/+=/.=`、深层链、追加、简单赋值全部建链 |
| 热路径 | 不变 | 未标记变量的数组元素写仍走原 `array_set`（指令零变化） |
| 冷路径 | 局部增加 | 被标记变量走 015 RMW（读根→vivify→ensure→set→回写） |
| 编译期开销 | 可忽略 | 每次变量简单赋值一次哈希查找（标记/清除） |
| 兼容性 | 无破坏 | 标记只影响路径选择；RMW 对非 null/数组值同样正确 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/ir_generator.zig` | 新增 `maybe_null_vars` 字段（init/deinit）；`markMaybeNullVar` / `clearMaybeNullVar`；简单赋值 `.variable` 分支按 RHS `.literal_null` 标记/清除；`unset($var)` 标记；015 接管条件放行「已定义 + 标记」；写回存储分流（局部 alloca / 全局表）；建链成功后清除标记 |
| `co_accept21_codegen_regressions.php` | 新增 e 组 6 项：null 根 `++/+=/.=`、深层+追加、简单赋值、百轮循环、unset 根、函数内 null+unset |
| `docs/known-issues/AOT-CODEGEN-015-…md` | 状态更新；§五边界改为已修复；新增 §六（机制 / 验证 / 剩余边界） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 源码形态"]
        A1["$v = null; $v[k]++ / += / .= / []= v"]
        A2["$v = [...]; unset($v); $v[k]++"]
        A3["$arr = [...]; $arr[k]++（热路径）"]
    end
    subgraph IRG["ir_generator"]
        B1["maybe_null_vars（标记/清除）"]
        B2["015 接管判定"]
        B3["写回存储分流"]
    end
    subgraph RT["运行时 / 存储"]
        C1["php_array_vivify / ensure / set / push"]
        C2["局部 alloca（store）"]
        C3["全局表（global_set ⇄ global_get）"]
    end
    A1 --> B1 --> B2 --> C1
    A2 --> B1
    A3 --> B2
    B3 --> C2
    B3 --> C3
```

### 4.2 接管判定（标记放行）

```mermaid
flowchart LR
    S["数组元素写回"] --> R{"链根普通变量?"}
    R -- 否 --> O["原通用路径"]
    R -- 是 --> G{"$GLOBALS?"}
    G -- 是 --> H["014 链式写回"]
    G -- 否 --> M{"已定义?"}
    M -- 否 --> Y["015 未定义根建链"]
    M -- 是 --> K{"maybe_null 标记?"}
    K -- 否 --> O
    K -- 是 --> Y2["015 建链（null 根）"]
```

### 4.3 执行时序（`$v = null; $v['k']++`）

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant T as maybe_null_vars
    participant W as 015 写回
    participant S as 变量存储
    P->>T: $v = null ⇒ 标记
    P->>P: 读 $v['k']（null，告警）
    P->>W: 写回 ++ 结果
    W->>S: 读根（null）
    W->>W: php_array_vivify ⇒ [] → ensure → set
    alt 已定义局部
        W->>S: store 回 alloca
    else main / 已声明全局
        W->>S: global_set 落表
    end
    W->>T: 清除标记（已是数组）
    Note over S: 后续读取命中同一存储 ⇒ 值正确
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 状态跟踪 | `ir_generator.zig` | `maybe_null_vars: StringHashMapUnmanaged(void)`；名字切片来自字符串表（非拥有），deinit 仅释放表 |
| 标记更新 | 同上 | 简单赋值 `.variable`：RHS `.literal_null` ⇒ 标记，否则清除；`unset($var)` ⇒ 标记（局部/全局两分支统一） |
| 接管判定 | 同上 | `marked_null` 放行已定义根（`global_vars` / `var register` 命中不再直接拒绝）；引用/静态/引用参数仍排除 |
| 写回分流 | 同上 | `!is_main && !global_vars.contains && register != null` ⇒ `store` alloca；否则 `global_set`（main 侧登记 `global_vars`） |
| 状态清理 | 同上 | 建链写回成功后 `clearMaybeNullVar`（变量此刻已是数组） |
| 验收 | G21 | e 组 6 项覆盖 main / 函数 / 循环 / unset / 深层追加 |
| 文档 | 工单 015 | §五边界状态更新；§六机制表、验证读数、剩余边界（标量根 / best-effort 跟踪） |

## 6. 影响与风险评估

- **是否破坏式变更**：否。未标记变量路径的生成码逐字不变；标记变量走 RMW（此前该形态全部丢值）。
- **变更影响范围及明细**：
  - 仅影响「最近赋值为 null / 已 unset」的普通变量根的元素写。
  - 标记是编译期 best-effort：漏标（`@null`、括号、动态路径）仅退回原路径，不产生新错误；误标（变量实际已是数组）RMW 同样正确，只多几条指令。
- **需要特别注意的点**：
  - 写回存储必须与读路径同源：已定义局部写 alloca、main/已声明全局写 global 表；否则循环累加会丢值（本批用 `d.fn_loop` 同形验证）。
  - `unset` 后局部变量的 `__def` 语义由既有 `unset_var` 处理；本批只叠加根建链，未改其存储。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 30 项全 `ok` + `G21 DONE`；
  3. 手写对拍：`$z = null; $z['k']++;`、`unset($q); $q['k'] += 3;`、百轮 `$z['k']++` ⇒ 与 `php` 值一致。

## 7. 遗留问题 / 潜在问题

- 标量根（int/string/false）仍维持静默跳过口径（未对齐 PHP 告警/转换）。
- 跟踪不覆盖 `@null`、括号包裹 null、动态变量置 null 等形态（退回原路径）。
- 跨函数同名变量共享标记（多走 RMW，安全但略慢）；main 与函数作用域的 PHP 语义差异仍在（015 既有折中）。
- 720 语料全量未重跑（本轮按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段跑 720 全量，确认 014/015 两批写回改造零漂移 | 全局回归 | 中 |
| P2 | 标量根（int/string/false）PHP 报错/转换形态对拍与实现 | 语义边角 | 中 |
| P2 | 标记跟踪补 `@null` / 括号 null（剥包装后再判 `.literal_null`） | 覆盖率 | 低 |
| P2 | 标记按函数作用域隔离（避免跨函数误标带来的 RMW 开销） | 性能细化 | 中 |
