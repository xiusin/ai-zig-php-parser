# AOT-CODEGEN-015 续5 变更摘要：false 根 `++/复合` 告警顺序对齐

**提交**: `b052bc1`（fix(codegen): false 根 ++/复合的告警顺序对齐 PHP）
**日期**: 2026-11-17
**范围**: 运行时读/写告警时序 + 015 写回 `is_inc_op` 参数 + G21-h

---

## 1. 高层摘要（TL;DR）

- PHP 8.5.8：`$x=false; $x['k']++` ⇒ `Deprecated: Automatic conversion of false to array…` **先**，`Warning: Undefined array key "k"` **后**。
- 修复前 AOT：读路径先发 `Undefined array key`，写回 vivify 再发 `Deprecated` —— 顺序相反。
- 修复：读路径对 false 根**静默**；写回顺序为 vivify（Deprecated）→ `php_false_inc_key_warn`（Undefined array key）；以 `is_inc_op` 参数区分 `++/复合` 与简单赋值，**不引入跨语句状态**。
- 验证：false 专项探针 6 形态与 PHP **逐行 NO_DIFF**；G21 全量 **49/49**；`zig build` / `zig build test` rc=0。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 告警顺序 | 修复 | false 根 `++/复合` 与 PHP 完全一致 |
| 简单赋值 / 追加 | 不变 | `is_inc_op=false`，只发 Deprecated（与 PHP 一致） |
| null / 未定义根 | 不变 | 读路径仍发 `Undefined array key`（PHP 唯一告警） |
| 热路径 | 不变 | 仅 015 建链路径且标记根多一次运行期类型判定 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `runtime_lib_template.zig` | `php_array_read_for_inc`：false 根静默返回 null（null 分支保持发键告警）；新增 `php_false_inc_key_warn(root, key)`：false 时发 `Undefined array key "<k>"` |
| `native_linker.zig` | 内建表登记 `php_false_inc_key_warn` |
| `ir_generator.zig` | `tryEmitUndefinedArrayRootWrite(..., is_inc_op)`：vivify 之后、ensure 之前补发键告警；5 个调用点显式传参（简单赋值 false，`++/--`/复合赋值 true） |
| `co_accept21_codegen_regressions.php` | h 组增 `h.false_order`（Deprecated 下标 < 键告警下标），G21 = 49 项 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 分层架构

```mermaid
flowchart TB
    subgraph PHP["PHP 形态"]
        A1["$x=false; $x[k]++"]
        A2["$x=false; $x[k]=1 / []=1"]
        A3["$x=null; $x[k]++"]
    end
    subgraph READ["读路径"]
        B1["generateIncReadOperand → php_array_read_for_inc"]
    end
    subgraph WRITE["015 写回"]
        C1["读根 → php_array_vivify（false ⇒ Deprecated + []）"]
        C2["is_inc_op && key ⇒ php_false_inc_key_warn"]
        C3["ensure / set / 回写"]
    end
    A1 --> B1 --> C1 --> C2 --> C3
    A2 --> C1
    A3 --> B1
```

### 4.2 告警时序

```mermaid
sequenceDiagram
    participant P as PHP 代码
    participant R as 读路径
    participant W as 015 写回
    P->>R: 读 $x["k"]（x=false）
    Note over R: 静默（不发 Trying / Undefined array key）
    R-->>P: null
    P->>W: 写回 ++ 结果
    W->>W: php_array_vivify(false) ⇒ Deprecated + []
    W->>W: php_false_inc_key_warn(false, "k") ⇒ Undefined array key "k"
    W->>W: ensure/set ⇒ ["k"=>1]
    Note over P: 告警顺序 Deprecated → Warning，与 PHP 一致
```

## 5. 详细变更分析

| 层 | 文件 | 变更点描述 |
|---|---|---|
| 运行时 | `runtime_lib_template.zig` | 读路径只保留 null 分支的键告警；false 分支静默（顺序由写回控制）；补发函数独立、无状态 |
| 代码生成 | `native_linker.zig` | 一条内建表登记；异常路由沿用 `.call` 默认 |
| IR 生成 | `ir_generator.zig` | `is_inc_op` 区分语句语义：简单赋值不补发键告警，避免 `$x=false; $x['k']=1` 多告警 |
| 验收 | G21-h | `h_warn_index_of` 断言两类消息下标关系 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。只改变 false 根 `++/复合` 的告警先后；值路径与其它形态不变。
- **变更影响范围及明细**：
  - 简单赋值/追加的告警数量严格保持（仅 Deprecated）。
  - 无跨语句标志，读后未写回也不会残留状态。
- **需要特别注意的点**：
  - `is_inc_op` 必须与 5 个调用点语义严格对应（新增调用点需核对）。
  - false 根第二轮起已是数组（015 写回转换），读路径走 `php_array_get` 常规语义。
- **复测路径（体验流程）**：
  1. `zig build`；
  2. 编译运行 `co_accept21_codegen_regressions.php` ⇒ 49 项全 `ok` + `G21 DONE`；
  3. 手写：`$x=false; $x['k']++;` ⇒ 先 Deprecated 后 Warning。

## 7. 遗留问题 / 潜在问题

- 动态来源（函数返回等）的 false 根不接管，告警序列退回现状（可能缺键告警）。
- 数字根 / object 消息等既有边界不变。
- 720 全量未重跑（按老铁要求排除回归测试）。

## 8. 后续开发 / 优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 低负载时段 720 全量，确认 014/015 六批改造零漂移 | 全局回归 | 中 |
| P2 | 动态 false/int 根的运行期类型接管（读前按类型分派告警/错误） | 告警保真 | 中 |
| P2 | object 作数组写消息对齐（ArrayAccess 判定） | 告警保真 | 中 |
| P2 | G21 编译耗时跟踪（本轮首次 300s 超时，需区分机器负载与代码膨胀） | 工程效率 | 低 |
