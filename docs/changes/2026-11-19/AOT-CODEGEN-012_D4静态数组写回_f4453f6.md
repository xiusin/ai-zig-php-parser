# AOT-CODEGEN-012 §275.4 D-4：静态属性根的数组写回（析构日志取证闭环）

**提交**: `f4453f6`（fix(codegen): 静态属性根的数组写回）
**日期**: 2026-11-19
**范围**: `ir_generator.zig` 数组写回两条路径 + 新增协程验收探针 + 面板 51 枚；无运行时 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 老铁指令：推进已知问题，优先协程。协程 M1/M2/M3 已全部落地，剩余登记未修项中
  最贴近协程轮的是 §275.4 **D-4：对象 `__destruct` 即时性**。
- **登记时的定性被实测推翻**：`unset($o)` 的 `__destruct` **本就即时触发**
  （析构内 `echo` 可打印），并非「GC 缓冲延迟」。
- **真根因**：`Class::$arr[] = v`（静态属性根的数组**追加**）被静默丢弃 ——
  `generateAssignment` 的 append 写回只覆盖 `$var` 根，单键写回同样如此；
  用静态数组记日志的析构探针永远读到空数组。
- 修复后：`co_probe_dtor.php` PHP↔AOT 逐行一致（`after_unset=1 / after_gc=1`）；
  新增 G29 五断言；**协程面板 51/51 PASS**；`zig build test` rc=0。
- 同时证伪一条看似正确的修法：给 `.unset_var` 加无条件 `php_force_destruct_if_object`
  会让**形参 unset 提前析构**（`in_g=2` vs PHP `in_g=1`），已回退。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| `Class::$arr[] = v` | 修复 | 追加写回静态属性表（顶层/方法/析构/协程一致） |
| `Class::$arr[k] = v` | 加固 | 单键写回同步补 static 分支（rc==1 原地改时此前侥幸生效） |
| `$var[]` / `$obj->prop[]` / `$GLOBALS[...][]` | 不变 | 既有写回路径未改（仅把 `if variable` 改为 `switch`） |
| 局部/形参 `unset` 析构时机 | 不变 | 维持「release 到 0 ⇒ 同步 deinit」原路径 |
| 失控 `__destruct` 调用语义 | 不变 | `php_force_destruct_if_object` 未改 |
| 720 语料 | 零漂移（无静态数组追加；2 处索引访问为 private 访问错误样本，消息/行号一致，仅栈帧差） | 静态预判 + 双例对拍 |
| 编译耗时 | 可忽略 | 每条写回路径多一次 tag 分支 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/ir_generator.zig` | ① append 写回块 `if variable` → `switch`，新增 `.static_property_access` 分支；② 单键写回块同样新增 static 分支；③ 新增 `emitStaticPropertyArrayWriteback`（`self::` 解析、`static::` 保留 LSB） |
| `co_accept29_unset_destruct.php`（新） | 5 断言：main 即时析构 / 未 unset 存活 / 非对象 unset / 协程内 unset / 重复 unset 幂等 |
| `scripts/run_co_panel.sh` | 探针 50 → **51 枚**（追加 G29） |
| 工单 §275.4 D-4 | 根因更正 + 修法 + 禁止项 + 验证读数 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 缺陷定位链（四层收敛）

```mermaid
flowchart TB
    A["D-4 表象：co_probe_dtor after_unset=0"] --> B{"unset 是否触发 __destruct?"}
    B -- "析构内 echo 可打印 ⇒ 是" --> C["排除『未即时析构』"]
    C --> D{"析构内哪类写失效?"}
    D -- "W::\$n=7 ✅ / \$this->tag=✅" --> E["实例属性/标量静态写正常"]
    D -- "W::\$arr['k']='v' ✅" --> F["单键侥幸（rc==1 原地改）"]
    D -- "W::\$arr[]='x' ❌" --> G["追加写回缺失"]
    G --> H["generateAssignment append 写回只覆盖 \$var 根"]
    H --> I["修复：补 static_property_access 写回"]
```

### 4.2 写回路径时序

```mermaid
sequenceDiagram
    participant IG as ir_generator
    participant RT as runtime
    IG->>IG: base_array = static_property_get(Class::$arr)（副本）
    IG->>RT: array_push(base_array, v)（COW 可能克隆）
    alt base 是 $var
        IG->>RT: global_set / store（原有）
    else base 是 Class::$arr
        IG->>RT: static_property_set(Class, arr, base_array)（本次新增）
    end
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 写回层（append） | `generateAssignment` 的 `is_push_assignment` 分支 | `base_target` 由 `if tag == .variable` 改为 `switch`；新增 static 分支 |
| 写回层（单键） | `keys.len == 1` 分支 | 同上 |
| 辅助层 | `emitStaticPropertyArrayWriteback` | 解析 `self`（trait 内不替换）/`static`（保留 LSB），发射 `static_property_set` |
| 测试层 | `co_accept29_unset_destruct.php` | main/协程双上下文 + 幂等 + 非对象 |
| 面板 | `run_co_panel.sh` | 51 枚，注释同步 |

**关键判定（实测钉死）**：

| 形态 | PHP | AOT（修复前） | AOT（修复后） |
|---|---|---|---|
| 顶层 `S::$a[]` ×3 方法内 | 4 | 0 | 4 |
| `S::$b['x']['y']=9` | 9 | 9（rc==1 原地） | 9 |
| `S::$b['x']['z'][]` ×2 | 2 | 0 | 2 |
| 析构内 `L::$log[]` | 1 | 0 | 1 |
| 形参 unset（调用方仍持有） | 不析构 | 不析构 | 不析构 |

## 6. 影响与风险评估

- **是否破坏式变更**：否。写回的是 `array_push`/`array_set` 之后的同一数组值，幂等。
- **风险点**：
  1. `static::` 的 LSB 解析依赖运行时，写回与既有 `static_property_set` 同口径（未新增语义）。
  2. 多层非追加路径（`keys.len > 1`）仍无显式写回（依赖 `array_ensure` 原地改）；rc>1 时理论可丢，已登记 P2。
  3. 修复会改变「此前静默丢弃」脚本的输出 —— 这正是对齐 PHP 的预期方向。
- **复测路径**：`scripts/run_co_panel.sh`（51/51）；`co_probe_dtor.php` PHP↔AOT；`co_accept29` 5 断言；`zig build test`。

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | 多层非追加（`Class::$a[k1][k2] = v`）无显式写回 | 依赖 `array_ensure` 原地改；若外层 rc>1 触发克隆则可能丢，需专项复现 |
| P2 | `storeValueToTarget` 的 `.array_access` 忽略 append（`index == null`） | 影响 `??=` 罕见形态，未修 |
| P2 | `unset($arr[$k])` / `unset($obj->p)` 的对象析构路径未做同类审计 | 本次仅锁定变量 unset；容器元素释放走 `unsetByValue`/`php_object_unset`，未取证 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 协程面板纳入 CI（51 枚，本机约 25~35 分钟；可用 `--only` 分组冒烟） | 防回归门禁 | 低 |
| P2 | 补「多层非追加 + rc>1」专项探针，确认是否需要显式写回 | 静态容器语义完整性 | 中 |
| P2 | `unset($arr[$k])` 的对象析构时机对拍（D-4 的容器面延伸） | 对象生命周期 | 中 |

---

**关联工单**: [AOT-CODEGEN-012 §275.4 D-4](../../known-issues/AOT-CODEGEN-012-class-name-case-insensitive-lookup.md)
**取证探针**: `co_probe_dtor.php`（既有）、`co_accept29_unset_destruct.php`（新增）
