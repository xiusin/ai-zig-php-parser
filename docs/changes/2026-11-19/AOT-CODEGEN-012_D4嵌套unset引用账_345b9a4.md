# D-4 嵌套面：数组元素 unset 的引用账归零

**提交**: `345b9a4`（fix(codegen): 数组元素 unset 的引用账归零）
**日期**: 2026-11-19
**范围**: `runtime_lib_template.zig`（`PHPArray.unset` mixed 分支 + `convertToMixed`）+ `native_linker.zig`
（属性数组写 `.call` 的 value 释放登记）+ push 族运行时去重 retain + G30 扩写；无 ABI / 生成码形状变更

---

## 1. 高层摘要（TL;DR）

- 承接 `ab79325` 的遗留 P1：`unset($n['x']['y'])` 删除生效（`isset=0`）但对象 `rc` 不归零，
  连父数组 `unset` 后仍不析构 ⇒ 纯泄漏。
- 收缩实验（8 形态）定位出**三个独立根因**，同一症状「数组元素 unset 后对象引用不归零」：
  1. `PHPArray.unset` 的 mixed（字符串键）分支：`retain() → orderedRemove → release()`
     而 `orderedRemove` **不释放**槽位 ⇒ 两次操作互相抵消，数组自身那份引用永久滞留；
     键字符串同漏。packed（整数键）分支正确 ⇒ 解释「整数键正常、字符串键全漏」。
  2. `convertToMixed`（packed→mixed 迁移）：每个元素多 `retain()` 一次
     （所有权本应随条目移交）⇒ 转换后的元素永不归零。
  3. `$obj->prop[k] = v` 以 `.call php_property_array_*_with_obj` 发射，
     `releaseDeadOperands` 对 `.call` 一律不释放实参 ⇒ value 临时引用滞留到帧清理。
     配套：push 族运行时 `value.retain()` 与 `push/set` 内部 retain 重复。
- 修复后 9 类形态 PHP↔AOT 逐行一致；G30 扩写至 **13 断言**；面板 **52/52**、冒烟 **21/21**、
  未初始化读 **13/13**、720 语料 **67 PASS / 0 FAIL / 1 SKIP** 零漂移。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 字符串键数组元素 `unset` | 对象即时析构；键字符串即时回收 | mixed 分支引用账归零 |
| 整数键数组元素 `unset` | 不变（本就正确） | packed 分支未改 |
| `$a = [obj]; $a['k'] = 1; unset($a[0])` | 转换后元素可析构 | `convertToMixed` 所有权移交 |
| `$obj->prop[k] = new X()` | 临时对象语句末可析构 | `.call` value 登记释放 |
| `$obj->prop[] = new X()` / `[k][]` / `[k0][k1]` | 同上（去掉重复 retain + 登记释放） | push 族四函数 |
| 变量仍持有元素（`$bag=[$keep]; unset($bag[0])`） | 不变（不析构） | 容器只减 1 份 |
| 运行期性能 | 略优 | 移除 mixed unset 的一对 retain/release、push 族一次多余 retain |
| 720 语料 | 零漂移 | 67 PASS / 0 FAIL / 1 SKIP |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | `PHPArray.unset` mixed 分支：删除移除前 `retain`，保留移除后 `release`（先摘除再析构，顺序合 PHP） |
| 同上 | `Elements.convertToMixed`：删除逐元素 `retain`（所有权从 packed 槽移交 map） |
| 同上 | `php_property_array_push_with_obj` / `push_key` / `push_key2` / `set_key2`：删除显式 `value.retain()`（`push`/`set` 内部已 retain） |
| `src/aot/native_linker.zig` | 新增 `propertyArrayWriteValueArg`（前缀快判 + 五族 value 实参下标）；`releaseDeadOperands` 的 `.call` 分支登记该实参 |
| `co_accept30_unset_container.php` | 六断言 → **13 断言**（字符串键 mixed / 嵌套字面量 / 嵌套写 / 属性数组 set+push / 三层 / packed→mixed） |
| `Makefile` / `aot-ci.yml` | 修正注释计数（冒烟 21、全量 52） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 引用账（修复前后）

```mermaid
flowchart LR
    subgraph Before["修复前（字符串键 mixed unset）"]
        A1["new X() rc=1"] --> A2["set retain ⇒ 2"]
        A2 --> A3["语句末 release ⇒ 1（数组持有）"]
        A3 --> A4["unset: retain ⇒ 2"]
        A4 --> A5["orderedRemove（不释放）"]
        A5 --> A6["release ⇒ 1（泄漏）"]
    end
    subgraph After["修复后"]
        B1["new X() rc=1"] --> B2["set retain ⇒ 2"]
        B2 --> B3["语句末 release ⇒ 1（数组持有）"]
        B3 --> B4["unset: orderedRemove（不释放）"]
        B4 --> B5["release ⇒ 0 ⇒ __destruct 即时"]
    end
```

### 4.2 分层架构与变更点

```mermaid
flowchart TB
    subgraph Codegen["编译期（native_linker.zig）"]
        C1["generateAssignment: obj->prop[k]=v"] --> C2[".call php_property_array_*_with_obj"]
        C2 --> C3["releaseDeadOperands"]
        C3 --> C4["propertyArrayWriteValueArg: value 登记释放"]
    end
    subgraph Runtime["运行时（runtime_lib_template.zig）"]
        R1["PHPArray.set/push: retain 一份"] --> R2["PHPArray.unset: mixed 先摘除再 release"]
        R3["Elements.convertToMixed: 所有权移交"] --> R4["元素引用不再翻倍"]
    end
    C4 --> R1
    R2 --> R5["rc==0 ⇒ deinit ⇒ __destruct"]
    R3 --> R5
```

### 4.3 执行时序（`unset($n['x']['y'])`）

```mermaid
sequenceDiagram
    participant PHP as PHP 源码
    participant IR as IR 生成
    participant Emit as native_linker
    participant RT as AOT 运行时
    PHP->>IR: unset($n['x']['y'])
    IR->>Emit: array.get $n['x'] → array_unset
    Emit->>RT: php_array_get（retain 子数组）
    Emit->>RT: unsetByValue(内层数组, 'y')
    RT->>RT: orderedRemove（摘槽位）
    RT->>RT: stored_value.release(allocator)
    alt rc == 0
        RT-->>PHP: __destruct 即时（PHP 同口径）
    else 其他持有者仍存活
        RT-->>PHP: 仅减 1 份（不析构）
    end
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 运行时-数组 | `PHPArray.unset`（mixed 分支） | 移除前 `retain` 与移除后 `release` 抵消 ⇒ 删除 retain；`orderedRemove` 只摘槽位不释放，保留 release 归还数组所有权 |
| 运行时-数组 | `Elements.convertToMixed` | packed 槽 → map 条目为所有权移交，删除逐元素 `retain`（原实现每个元素多一份永久引用） |
| 运行时-属性数组 | `php_property_array_push_with_obj` / `push_key_with_obj` / `push_key2_with_obj` / `set_key2_with_obj` | 删除显式 `value.retain()`：`PHPArray.push` / `set` 内部已 retain；调用方寄存器引用由代码生成侧释放 |
| 代码生成 | `native_linker.zig` `propertyArrayWriteValueArg` | 五族 `.call` 的 value 实参下标：set=3、push=2、push_key=3、set_key2=4、push_key2=4；前缀快判避免逐名比较 |
| 代码生成 | `native_linker.zig` `releaseDeadOperands` | `.call` 分支：命中写族时登记 value，liveness 判死即 `release`（与 `array_set`/`property_set` 同口径） |
| 测试 | `co_accept30_unset_container.php` | 13 断言；AOT 独占（`go()` 为 AOT 协程 API），由面板校验输出 |
| 门禁 | `Makefile` / `aot-ci.yml` | 计数注释对齐（21 / 52） |

**取证方法**：
1. `--dump-zig` 观察 mixed unset 前存在 `retain`/`release` 成对抵消；
2. `convertToMixed` 探针：`$a=[new X]; $a['k']=1; unset($a[0])` 前后计数；
3. 属性数组写探针：`$o->arr['y']=new X` 的调用点无 `release`，帧尾才清理；
4. 逐形态对拍（A~H / I~K / M）与 PHP 输出逐行一致。

## 6. 影响与风险评估

- **是否破坏式变更**：否。均为「应释放而漏释放」的归零，未引入新的释放点；
  `releaseDeadOperands` 仅在 liveness 判死后释放，alloca / ref_ptr / `$this` / ref-param 均跳过。
- **变更影响范围及明细**：
  - 字符串键数组元素 unset（含嵌套、属性数组、`$GLOBALS` 元素）析构时机提前到语句点 —— 与 PHP 一致；
  - packed→mixed 转换后的元素引用账归零；
  - 属性数组写族的 value 临时对象在语句末释放。
- **需要特别注意的点**：
  1. `.call` 登记仅限五个写族；其余 `call` 参数所有权仍按保守口径（可能被消费）不释放。
  2. 若某写族未来新增（如 key3 变体），须同步 `propertyArrayWriteValueArg` 的下标表。
  3. `unsetGlobalVar` 的 `php_force_destruct_if_object` 仍会在「容器仍持有」时提前析构（独立 P2）。
- **复测路径（体验流程）**：
  1. `timeout 120 zig build` + `timeout 400 zig build test`
  2. `scripts/run_uninit_read_regressions.sh`（13/13）
  3. `scripts/run_co_panel.sh --only '...'`（冒烟 21/21）
  4. `scripts/run_co_panel.sh`（全量 52/52）
  5. `scripts/regression_test_720.sh`（67 PASS / 0 FAIL / 1 SKIP）

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | `unsetGlobalVar` 无条件 `php_force_destruct_if_object` | `$v=new X; $arr['k']=$v; unset($v)` 时容器仍持有却提前 `__destruct`（PHP 不析构）。该 hack 用于抵偿 AOT 实现层残留引用，收缩需专项评估 |
| P2 | 属性数组写族创建的容器多持有一份 | `prop_val`/`sub_val`/`sub2_val` 新建数组经 `setProperty`/`set` retain 后，本地副本未 release（纯内存滞留，无语义） |
| P2 | `array_set` 的 key 临时、`array_unset` 的 array 临时未登记释放 | 字符串键 / 子数组容器延后到帧尾释放（内存面） |
| P2 | 排序写回路径（`q4WritebackSorted` / `initMixed`）的容器引用账 | 本次 `convertToMixed` 修复已顺带消除其元素引用翻倍；容器本体旧账另行审计 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 收缩 `php_force_destruct_if_object`：引入「寄存器引用」与「逻辑持有」分离计数，或仅在 rc==0 路径析构 | 对象生命周期正确性 | 高（涉及 unset/cleanup/弱引用多面） |
| P2 | 属性数组写族新建容器的本地引用归还 | 内存峰值 | 低 |
| P2 | `array_set` key / `array_unset` array 的临时释放登记 | 内存/时机 | 低 |
| P2 | 夜间跑 720 + 全量面板（CI 已配 nightly），关注新增引用账修复的漂移 | 全局回归 | 低（已自动化） |

---

**关联工单**: [AOT-CODEGEN-012 §275.4 D-4](../../known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)
**前置提交**: `ab79325`（D-4 容器面）、`f4453f6`（D-4 变量面）
