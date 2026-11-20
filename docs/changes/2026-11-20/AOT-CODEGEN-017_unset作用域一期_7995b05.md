# unset 变量作用域归属一期（AOT-CODEGEN-017 方案 A + C）

**提交**: `7995b05`（fix(codegen): unset 变量作用域归属一期）
**日期**: 2026-11-20
**范围**: `ir_generator.zig`（unset 分流 + `$GLOBALS[k]` 删除）+ `native_linker.zig`
（`php_globals_unset_dynamic` 模板与发射特判）+ 新增 A17 探针 + A16 断言修正；无 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 取证发现 AOT 把「顶层 unset」与「函数内 unset」统一收敛到 `php_global_unset_var`
  （删除全局表项），导致四类偏差：函数内 `global $g; unset($g)` 误删全局、
  函数内未声明 global 的同名 unset 跨作用域误删、`unset($GLOBALS[k])` 未同步全局表、
  函数内 global unset 使对象提前析构（含协程）。
- 一期落地两方案：
  - **A（作用域分流）**：`unset($var)` 无局部绑定寄存器时，`__main__` 删除全局；
    非 `__main__` 一律 no-op（`global` 声明只解绑局部；未定义局部 unset 无效果）。
  - **C（`$GLOBALS` 同步）**：`unset($GLOBALS[k])` 改发 `php_globals_unset_dynamic`
    删除 `global_vars` 表项（`$GLOBALS` 快照由 `syncGlobalsArray` 下次读取重建）。
- 结果：取证矩阵场景 1/2/3/4/5/6/9 与 PHP 逐行一致；场景 7/8 为二期 B 遗留（诊断行保留）。
- 读数：单测 rc=0、未初始化读 13/13、冒烟 23/23、面板 54/54、720 语料 67/0/1 零漂移。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 函数内 `global $g; unset($g)` | 全局保留、对象不析构 | 场景 1/5/9 |
| 函数内 `unset($g)`（未声明 global） | 不再误删同名全局 | 场景 2 |
| 顶层 `unset($g)` | 不变（删除全局） | 场景 3 |
| `unset($GLOBALS[k])` | 全局表同步删除 | 场景 4（此前仅删快照元素） |
| 引用别名 | 不变（别名仍持有） | 场景 6 |
| 函数内 unset 后 `isset($g)` | 由 `UNSET` 变 `SET`（残余） | 二期 B 目标，探针诊断行 |
| 函数内 unset 后重新赋值 | 仍写全局（残余） | 二期 B 目标 |
| 运行期性能 | 可忽略 | 函数内 unset 少一次全局表删除；`$GLOBALS` 删除多一次键转换 |
| 720 语料 | 零漂移 | 67 PASS / 0 FAIL / 1 SKIP |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/ir_generator.zig` | `unset($var)` 无局部寄存器时按 `__main__` 分流；非 `__main__` no-op |
| 同上 | 新增 `tryEmitGlobalsElementUnset`：单层 `$GLOBALS[k]` 改发 `php_globals_unset_dynamic` |
| `src/aot/native_linker.zig` | 全局助手模板新增 `php_globals_unset_dynamic`（`$` 前缀 + `unsetGlobalVar`）；builtin 登记与无返回值特判发射 |
| `aot017_unset_scope.php`（新） | PHP 6 / AOT 7 断言 + s7/s8 诊断行；失败 `exit(1)` |
| `aot016_force_destruct_matrix.php` | P4 断言按 PHP 语义修正（global unset 后全局保留、不析构） |
| `scripts/run_co_panel.sh` / `Makefile` / `aot-ci.yml` | 面板 54 枚、冒烟 23 枚 |
| `docs/known-issues/AOT-CODEGEN-017-...md` | 状态更新 + §5.1 一期落地记录 |
| `docs/known-issues/AOT-CODEGEN-016-...md` | §四 关联差异标注由 017 一期修复 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 unset 作用域分流

```mermaid
flowchart TB
    U["unset($var)"] --> R{"getVarRegister 命中？"}
    R -- 是 --> L["unset_var（局部/形参/闭包捕获）"]
    R -- 否 --> M{"当前函数是 __main__？"}
    M -- 是 --> G["php_global_unset_var（删除全局）"]
    M -- 否 --> N["no-op（一期 A）"]
    N --> N1["global 声明：只解绑局部，全局保留"]
    N --> N2["未声明 global：未定义局部 unset 无效果"]
```

### 4.2 `$GLOBALS[k]` 删除路径

```mermaid
flowchart LR
    A["unset($GLOBALS[k])"] --> B["tryEmitGlobalsElementUnset"]
    B --> C["php_globals_unset_dynamic(k)"]
    C --> D["global_vars.fetchRemove('$'+k)"]
    D --> E["下次读 $GLOBALS：syncGlobalsArray 重建快照 ⇒ 键消失"]
```

### 4.3 执行时序（函数内 global unset）

```mermaid
sequenceDiagram
    participant PHP as PHP 源码
    participant IR as IR 生成
    participant RT as AOT 运行时
    PHP->>IR: function f(){ global $g; unset($g); }
    IR->>IR: getVarRegister($g) == null
    IR->>IR: 当前函数 != __main__ ⇒ 不发指令
    Note over RT: global_vars 不变，对象引用计数不变
    PHP->>RT: 后续读 $GLOBALS['g']
    RT-->>PHP: 值保留（PHP 同口径）
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| IR 生成 | `unset($var)` 变量分支 | 无 var_register 时按 `__main__` 分流；非 `__main__` no-op |
| IR 生成 | `tryEmitGlobalsElementUnset` | 仅识别单层 `$GLOBALS[k]`；多层保持原 `array_unset` |
| 运行时模板 | `php_globals_unset_dynamic` | `key.toString` → 前缀 `$`（栈缓冲 512）→ `unsetGlobalVar` |
| 发射器 | 无返回值 builtin 分支 | 特判 `php_globals_unset_dynamic`，不带 `runtime.` 前缀（定义在 main.zig 全局助手区） |
| 测试 | A17 探针 | 7 断言 + s7/s8 诊断；AOT 独占协程场景由 `function_exists('go')` 保护 |
| 门禁 | 面板 54 / 冒烟 23 | CI 与本地 `make ci` 同步 |

**取证方法**：`scope_unset.php` 九场景矩阵（PHP↔AOT）；修复前后逐行对拍；
`--dump-zig` 定位 `php_global_unset_var` 发射点与 IR 分流位置。

## 6. 影响与风险评估

- **是否破坏式变更**：否。函数内 unset 由「删除全局」改为「不触碰全局」，方向为「少删」；
  顶层删除路径保持不变。
- **变更影响范围及明细**：全局变量生命周期、函数内对象析构时机、`$GLOBALS` 元素删除语义。
- **需要特别注意的点**：
  1. 函数内 unset 后 `isset/读` 会读到全局（场景 7 SET）——PHP 为 UNSET，二期 B 解决；
  2. 函数内 unset 后重新赋值仍写全局（场景 8）——二期 B 解决；
  3. `$GLOBALS` 多层元素删除（`unset($GLOBALS['a']['b'])`）仍走数组路径，不删全局变量本体；
  4. A16 探针 P4 断言已按 PHP 语义修正，避免旧错误行为固化。
- **复测路径（体验流程）**：
  1. `timeout 120 zig build` + `timeout 400 zig build test`
  2. `php aot017_unset_scope.php` + AOT 编译产物（7 断言）
  3. `scripts/run_uninit_read_regressions.sh`（13/13）
  4. 冒烟 23/23、全量面板 54/54
  5. `scripts/regression_test_720.sh`（67/0/1）

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | 场景 7：函数内 global unset 后 `isset($g)` | PHP UNSET / AOT SET ⇒ 二期 B（全局引用绑定） |
| P2 | 场景 8：unset 后重新赋值写全局 | PHP 写新局部 / AOT 写全局 ⇒ 二期 B |
| P2 | `$GLOBALS` 多层元素删除与全局表 | 单层已同步；多层仅删数组元素（PHP 同样只改全局变量内部结构） |
| P2 | 属性数组写族新建容器的本地引用归还 | D-4 遗留（内存面） |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 二期 B：`global $g` 建立局部引用绑定（make_ref 到全局槽），unset 只解绑 | 场景 7/8 及全部 global 语义 | 高（读写/闭包/协程路径） |
| P2 | 属性数组写族新建容器引用归还 | 内存峰值 | 低 |
| P2 | `array_set` key / `array_unset` array 临时释放登记 | 内存/时机 | 低 |
| P2 | 夜间全量面板 + 720，观察 unset/析构类探针漂移 | 全局回归 | 低（已自动化） |

---

**关联工单**: [AOT-CODEGEN-017](../../known-issues/AOT-CODEGEN-017-unset-variable-scope-global-ownership.md)
**前置提交**: `793840c`（AOT-CODEGEN-016 方案 A）、`345b9a4`（D-4 嵌套 unset 引用账）
