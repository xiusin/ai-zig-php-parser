# 全局变量 unset 移除强制析构（AOT-CODEGEN-016 方案 A）

**提交**: `793840c`（fix(runtime): 全局变量 unset 不再强制析构）
**日期**: 2026-11-20
**范围**: `native_linker.zig` 内嵌运行时模板 `unsetGlobalVar`（删除 1 处 force 调用 + 注释改写）
+ 新增 A16 回归探针 + 面板/冒烟/CI 计数同步；无 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 承接 D-4 系列的 P2 遗留：`unsetGlobalVar` 在 `release()` 之后**无条件**
  `php_force_destruct_if_object(saved_val)`，不看引用计数 ⇒ 任何其他持有者
  （变量/数组/属性/静态属性/闭包 use/引用别名/协程外层）都无法阻止提前析构。
- 取证矩阵（PHP 8.5.8 ↔ AOT `345b9a4`）：唯一引用一致；**B~I 九类持有形态全部提前析构**，
  且 `__destruct` 副作用（对象置 `closed`）提前执行；J（`$GLOBALS[...]`）与 K（形参）一致。
- 追加发现 **顺序缺陷**：rc==1 时 `release` 已同步 `deinit` 并 `allocator.destroy(self)`，
  随后 force 解引用 `obj.class_meta` ⇒ 潜在 UAF。
- 方案 A（老铁 2026-11-20 批准）：删除 force，依赖引用计数自然归零；程序退出路径的全量
  force 保留（脚本结束语义）。新增 16 断言回归探针并入面板。
- 读数：单测 rc=0、未初始化读 13/13、冒烟 22/22、面板 53/53、720 语料 67/0/1 零漂移。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| `unset($v)`（对象另有持有者） | 不再提前析构，对象保持 live | 变量/数组/属性/静态/闭包/引用/协程外层 |
| `unset($v)`（唯一引用） | 仍即时析构 | `release` 归零 → `deinit` → `__destruct` |
| `__destruct` 副作用 | 不再提前执行 | 资源关闭/状态置位/日志时机对齐 PHP |
| `WeakReference` | 不再提前失效 | `php_weak_mark_dead` 仍按 unset 语义执行 |
| 内存安全 | 消除 release 后 force 的 UAF 读 | 已释放对象不再被解引用 |
| 程序退出 | 不变 | `main` 收尾对 `global_vars` 全量 force 保留 |
| 运行期性能 | 略优 | 每次全局 unset 少一次 force 调用与标记查询 |
| 720 语料 | 零漂移 | 67 PASS / 0 FAIL / 1 SKIP |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | `unsetGlobalVar` 模板删除 `runtime.php_force_destruct_if_object(saved_val)`；注释改为「引用计数归零才析构」并记录 UAF 原因 |
| `aot016_force_destruct_matrix.php`（新） | 16 断言：唯一引用/变量/数组/属性/静态/闭包/引用别名/持有者可用性/函数内 global/$GLOBALS/形参/覆盖赋值/协程 P4/P5；失败 `exit(1)` |
| `scripts/run_co_panel.sh` | 面板 52 → **53 枚**（追加 A16 探针） |
| `Makefile` / `.github/workflows/aot-ci.yml` | 冒烟分组 21 → **22 枚**；全量注释 52 → 53 |
| `docs/known-issues/AOT-CODEGEN-016-...md`（新） | 取证矩阵、根因、UAF 分析、方案 A 实验与落地记录 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 引用账（修复前后）

```mermaid
flowchart LR
    subgraph Before["修复前"]
        A1["unset($v)：对象被 $w/数组/属性等持有 rc=2"] --> A2["global_vars.release ⇒ rc=1"]
        A2 --> A3["force_destruct（不看 rc）⇒ __destruct 提前"]
        A3 --> A4["对象 closed，但内存仍被其他持有者引用"]
    end
    subgraph After["修复后"]
        B1["unset($v)：rc=2"] --> B2["global_vars.release ⇒ rc=1"]
        B2 --> B3["不 force ⇒ 对象保持 live"]
        B4["最后一个持有者释放 ⇒ rc=0"] --> B5["deinit ⇒ __destruct（PHP 同口径）"]
    end
```

### 4.2 分层架构与变更点

```mermaid
flowchart TB
    subgraph Codegen["编译期（native_linker.zig 模板）"]
        C1["unset 全局变量"] --> C2["unsetGlobalVar"]
        C2 --> C3["weak_mark_dead"]
        C2 --> C4["release（归还全局表那份）"]
        C4 --> C5["删除 force（本次）"]
    end
    subgraph Runtime["运行时"]
        R1["PHPObject.release"] --> R2["rc==0 ⇒ deinit"]
        R2 --> R3["__destruct（仅一次）"]
        R2 --> R4["内存释放"]
    end
    C4 --> R1
    R5["其他持有者（变量/容器/闭包/引用/协程）"] --> R1
```

### 4.3 执行时序（`unset($v)` 且 `$w` 仍持有）

```mermaid
sequenceDiagram
    participant PHP as PHP 源码
    participant Emit as 生成码
    participant RT as AOT 运行时
    PHP->>Emit: unset($v)
    Emit->>RT: unsetGlobalVar("$v")
    RT->>RT: weak_mark_dead(obj)
    RT->>RT: global_vars 表项 release ⇒ rc=1
    Note over RT: 方案 A：不调用 force
    RT-->>PHP: 对象保持 live（$w 可用）
    PHP->>Emit: unset($w)
    Emit->>RT: 槽位 release ⇒ rc=0
    RT-->>PHP: deinit ⇒ __destruct（与 PHP 同时机）
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 运行时模板 | `unsetGlobalVar`（`native_linker.zig` 约 L2426-L2446） | 删除 force；保留 `weak_mark_dead`、`release`、`fetchRemove` 与表项释放 |
| 语义依据 | `PHPObject.release` / `deinit` | rc==0 同步 deinit；`php_is_destructed` 防重复机制仍在（退出路径 force 依赖） |
| 测试层 | `aot016_force_destruct_matrix.php` | AOT 16 断言；PHP 13 断言 + 诊断行（协程段 `function_exists('go')` 保护） |
| 门禁层 | 面板 53 / 冒烟 22 / Makefile / CI | 新探针纳入 PR 与全量门禁 |

**取证方法**：
1. 基线矩阵 `force_destruct.php` / 正例 `force_destruct_pos.php`（见工单 §一、§七）；
2. 注释 force 后重建，两组探针全绿；再跑析构探针、未初始化读、冒烟、720 全量；
3. 恢复源码后重建，确认工作区无残留。

## 6. 影响与风险评估

- **是否破坏式变更**：否。删除的是「无条件提前析构」，所有新增行为均为「保持对象存活」；
  唯一引用路径仍由 `release` 归零自然析构（A 场景实测 `[A#1]`）。
- **变更影响范围及明细**：全局变量 unset 的析构时机、`__destruct` 副作用时机、
  `WeakReference` 失效时机、潜在 UAF 消除。
- **需要特别注意的点**：
  1. 退出路径的 force 不可一并删除——脚本结束需对所有全局对象触发析构；
  2. 关联差异 `global $g; unset($g)`（AOT 删除全局表项，PHP 只解绑局部）未修，
     探针保留 `i.global_exists` 诊断行（PHP=1 / AOT=0）；
  3. 若未来出现「逻辑唯一但实现层多持」场景，析构会推迟——本次 720/面板/冒烟零漂移，
     暂无该场景证据。
- **复测路径（体验流程）**：
  1. `timeout 120 zig build` + `timeout 400 zig build test`
  2. `php aot016_force_destruct_matrix.php`（PHP 侧）+ AOT 编译产物（16 断言）
  3. `scripts/run_uninit_read_regressions.sh`（13/13）
  4. `scripts/run_co_panel.sh --only '<冒烟分组>'`（22/22）
  5. `scripts/run_co_panel.sh`（53/53）
  6. `scripts/regression_test_720.sh`（67/0/1）

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | `global $x; unset($x)` 语义 | PHP 只解绑局部引用、不删全局；AOT 删除全局表项（探针 `i.global_exists` 诊断可见）⇒ 待开 AOT-CODEGEN-017 |
| P2 | 退出路径全量 force | 仍会在 refcount 未归零时强制析构，但与脚本结束语义一致，暂保留 |
| P2 | `$GLOBALS` 数组与全局表的同步语义 | J 场景当前一致；如后续引入 `unset($GLOBALS[...])` 后读全局的用例需专项核对 |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 立 AOT-CODEGEN-017：`global $x; unset($x)` 只解绑局部引用 | 全局变量语义 | 中（需区分「局部绑定 unset」与「真删全局」两类指令） |
| P2 | 属性数组写族新建容器的本地引用归还（D-4 遗留） | 内存峰值 | 低 |
| P2 | `array_set` key / `array_unset` array 的临时释放登记 | 内存/时机 | 低 |
| P2 | 夜间全量面板 + 720（CI 已配 nightly），观察析构时机类探针漂移 | 全局回归 | 低（已自动化） |

---

**关联工单**: [AOT-CODEGEN-016](../../known-issues/AOT-CODEGEN-016-global-unset-force-destruct.md)
**前置提交**: `345b9a4`（D-4 嵌套 unset 引用账）、`ab79325`（D-4 容器面）、`f4453f6`（D-4 变量面）
