# D-4 容器面：容器写值的临时引用即时释放

**提交**: `ab79325`（fix(codegen): 容器写值的临时引用即时释放）
**日期**: 2026-11-19
**范围**: `native_linker.zig` 活跃性释放表（4 类指令登记 value）+ 新增 G30 探针 + 面板 52 枚；无运行时 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 承接 D-4（`f4453f6`）的容器面延伸：`unset($arr[$k])` / `unset($obj->prop)` 后对象是否即时析构。
- 实测发现三类形态下对象析构**延后到帧清理**：`[new X()]`、`$a[] = new X()`、`$a[k] = new X()`、`$h->p = new X()`
  —— 根因是 lowering 的活跃性释放表未把容器写的 **value** 视为可释放（容器内部已 retain 一份）。
- 修复：`releaseDeadOperands` 为 `array_push` / `array_set` / `array_set_nested` / `property_set`
  登记 `value`，liveness 判死即 release（与 `global_set` / `static_property_set` 既有同款口径）。
- 效果：四作用域形态全部对齐 PHP（含协程内），新增 G30 六断言全绿；面板 51→52、冒烟 20→21，
  `make ci` 全绿。
- 遗留：**嵌套数组元素** `unset($n['x']['y'])` 后对象 rc 不归零（连父数组 unset 也不释放），
  与本次释放时机问题不同，单独登记 P2。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| `[new X()]` / `$a[] = new X()` | 析构提前到语句末 | 与 PHP 一致 |
| `$a[k] = new X()` | 同上 | array_set value 释放 |
| 嵌套字面量 `['x'=>['y'=>new X()]]` | 同上 | array_set_nested value 释放 |
| `$h->p = new X()` | 同上 | property_set value 释放 |
| 变量仍持有元素（`$bag=[$keep]; unset($bag[0])`） | 不变（不析构） | 容器只减 1 份，$keep 仍持 |
| 内存峰值 | 略降 | 临时对象引用不再滞留到帧尾 |
| 运行期性能 | 可忽略 | 仅在 liveness 判死时多一条 release |
| 720 语料 | 零漂移（4 个 unset 脚本对拍：2 SAME、1 既有 Fatal 一致、1 既有编译失败） | 含基线二进制复核 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | `releaseDeadOperands`：`array_set` / `array_push` / `array_set_nested` / `property_set` 各登记 `op.value.id`（注释说明容器已 retain、判死即放） |
| `co_accept30_unset_container.php`（新） | 六断言：数组元素 / 对象属性 / 仍被变量持有不析构 / 释放后析构 / 整数组 unset / 协程内数组元素 |
| `scripts/run_co_panel.sh` | 探针 51 → **52 枚** |
| `Makefile` / `aot-ci.yml` | 冒烟分组 20 → **21 枚**（加 `co_accept30`） |

## 4. 可视化概览（Code & Logic Map）

### 4.1 引用账目（修复前后）

```mermaid
flowchart LR
    subgraph Before["修复前"]
        N1["new X() rc=1"] --> S1["容器 set/push retain ⇒ 2"]
        S1 --> T1["临时寄存器未释放（滞留帧尾）"]
        T1 --> U1["unset 元素 ⇒ 1（不析构）"]
    end
    subgraph After["修复后"]
        N2["new X() rc=1"] --> S2["容器 set/push retain ⇒ 2"]
        S2 --> T2["liveness 判死 ⇒ release ⇒ 1"]
        T2 --> U2["unset 元素 ⇒ 0 ⇒ __destruct 即时"]
    end
```

### 4.2 释放表口径（与既有先例对齐）

```mermaid
flowchart TB
    A["releaseDeadOperands"] --> B["global_set value（批次三十先例）"]
    A --> C["static_property_set value（既有）"]
    A --> D["本次：array_set / array_push / array_set_nested / property_set value"]
    A --> E["容器自身（array/object）仍不释放"]
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 活跃性释放 | `native_linker.zig` `releaseDeadOperands` | 四类容器写登记 value；容器/键保持原保守口径 |
| 语义依据 | `PHPArray.set` / `setByValue` / `PHPObject.setProperty` | 均在写入时 `retain()` ⇒ 寄存器这份独立 |
| 测试层 | `co_accept30_unset_container.php` | AOT 侧 6 断言 + `D30 DONE` |
| 门禁层 | 面板 52 枚、冒烟 21 枚 | `make ci` 与 CI 同步 |

**取证方法**：`--dump-zig` 观察到 `setByValue(...)` 后对象寄存器无 `release`，直到 `if (!reg_x.isNull()) reg_x.release()` 的帧尾清理；
对照 `[new X()]` 与 `$a[] = new X()` 的差异定位到 `array_push`/`array_set` 两条登记缺失。

## 6. 影响与风险评估

- **是否破坏式变更**：否。释放的是容器已 retain 后的寄存器副本；liveness 判活则不释放。
- **风险点**：
  1. 释放面扩大到 4 类指令，若某条 lowering 未实际 retain value 则可能提前释放 —— 已逐一核对
     `set`/`setByValue`/`setProperty` 的 retain 语义。
  2. 720 全量未跑；已对 4 个含 `unset(` 的脚本对拍，并用**基线二进制**复核 f131 差异属既有问题（非本次引入）。
  3. `property_set` 的 `__set` 魔法分支：value 在同步调用中使用完毕，释放安全。
- **复测路径**：`make ci`（构建/单测/回归 13/13/冒烟 21/21）；`co_accept30` 单跑；`co_probe_dtor`。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P1 | 嵌套数组元素 unset 后对象 rc 不归零 | `unset($n['x']['y'])` 删除生效（isset=0）但对象永不析构；`unset($n)` 后仍为 0 ⇒ 疑似 `array_get` 子数组克隆持有且未释放。需专项取证 |
| P2 | `array_set` 的 key 临时未登记释放 | 字符串键会延后到帧尾释放（内存面，非语义） |
| P2 | `array_unset` 的 array 临时未登记 | 嵌套 unset 的子数组临时滞留，可能是上条 P1 的共因 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 专项排查 `php_array_get` 的子数组克隆/借用路径，修复嵌套 unset 的对象泄漏 | 对象生命周期/内存 | 中（需 dump 生成码 + 引用账逐点核对） |
| P2 | `array_set` key、`array_unset` array 的临时释放补登记 | 内存/时机 | 低（需先确认容器是否 retain 键） |
| P2 | 720 全量在低负载时段复跑，确认释放面扩大的零漂移 | 全局回归 | 中 |

---

**关联工单**: [AOT-CODEGEN-012 §275.4 D-4](../../known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)
**前置提交**: `f4453f6`（D-4 变量面）、`105a68a`（CI 门禁）、`1d3c9e4`（Linux CI）
