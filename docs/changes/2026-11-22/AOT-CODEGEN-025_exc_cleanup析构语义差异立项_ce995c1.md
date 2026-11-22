# AOT-CODEGEN-025 exc_cleanup 析构语义差异立项：三项独立缺陷

## 1. 高层摘要（TL;DR）

`AOT-CODEGEN-024` 验收时遗留的 `exc_cleanup.php` 6 处 PHP 8.5.8 / AOT 输出差异，经逐条最小化复现后确认**不是单一「析构顺序」问题**，而是三项来源、影响面、修复方式都不同的独立缺陷：

| 编号 | 级别 | 现象（探针） | 影响 | 根因定位 |
|---|---|---|---|---|
| **D3** | **P0** | 函数内含 if/for/foreach 时，函数尾部 `throw` 的 `setException` 未发射（`t_b`/`t_c`、`ow2`） | 异常被**静默吞掉**：外层 `catch` 不执行，程序按正常路径继续；尾块寄存器也不清理 | `generateLabelDrivenBlockRange` 的块终止符 switch 只处理 `.ret/.br/.cond_br`，`.throw` 落入 `else => {}`（[native_linker.zig L10305](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L10305-L10325)、[L11571](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L11571)） |
| **D2** | **P1** | 异常展开期对象析构体只执行到第一个异常检查点（`d1` 打印、`d2` 丢失；`dtort2` 丢失） | 析构副作用（echo/日志/关资源/计数）丢失；对象内存仍被回收，非泄漏 | `PHPObject.deinit` 调用 `__destruct` 时 `hasException()` 仍为真，生成码函数体把「调用前已挂起」误判为「本次抛出」而提前 return（[runtime_lib_template.zig L32610-L32639](file:///Users/wangjianjun/products/parser/src/aot/runtime_lib_template.zig#L32610-L32639)） |
| **D1** | **P1** | 局部变量在「最后一次使用」即析构，而非作用域退出（`ctora,dtora,ctorb,...`；覆盖写 `dtornew` 先于 `dtorold`） | 析构可观测顺序与 PHP 不一致；覆盖写场景旧/新值释放次序颠倒 | 多处「按活跃性立即归还」发射点：store 后归还（[L24222-L24244](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L24222-L24244)）、指令后 liveness 归还（[L23376-L23421](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L23376-L23421)）、Pre-GC 归还（[L23426-L23471](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L23426-L23471)） |

**状态：025-A（D3）、025-B（D2）、025-C（D1）均已修复，实施记录见第 9/10/11 节；`exc_cleanup` 原有 6 处差异已全部消除。**

**执行顺序建议**：先修 D3（正确性，异常丢失），再修 D2（异常期析构语义），最后评估 D1（涉及活跃性回收策略，需同时复测 F-139/F-207 的泄漏修复收益，风险最高）。

三项均为**存量缺陷**：024 的统一清理发射点与共享异常表未改变释放集合（024 文档 8.3 已实测「release 行数 22,999 → 22,999，去守卫后生成码逐行相同」），且修改前后 AOT 二进制对 `exc_cleanup`/`exc_uncaught` 输出逐字相同；因此本工单与 024 解耦。

## 2. 探针与复现

新增 3 个最小复现探针（保留在 `/tmp/laravel-aot-probe/probes/`）：

| 探针 | 覆盖 |
|---|---|
| `exc_overwrite_order.php` | D1：覆盖写 `ow1`/`ow2` + `thrower` 构造/析构交错 |
| `exc_dtor_pending_flag.php` | D2：两语句析构体（`d1`/`d2`）+ 原 `exc_cleanup` case 2（`dtort2`） |
| `exc_tail_throw_flow.php` | D3：`t_a`（单块，正常）/`t_b`（for）/`t_c`（for+copy）/`ow2`（无控制流，正常） |

复现命令：

```bash
cd /Users/wangjianjun/products/parser
./zig-out/bin/php-interpreter --compile \
  --output=/tmp/laravel-aot-probe/bin/aot_compile_exc_cleanup \
  /tmp/laravel-aot-probe/probes/exc_cleanup.php
php /tmp/laravel-aot-probe/probes/exc_cleanup.php > /tmp/a.out
/tmp/laravel-aot-probe/bin/aot_compile_exc_cleanup > /tmp/b.out
diff /tmp/a.out /tmp/b.out
```

原始 6 处差异（PHP → AOT）：

| # | 场景 | PHP | AOT（修复前） |
|---|---|---|---|
| 1 | `thrower()` 三个局部对象 | `ctora,ctorb,ctorc,dtora,dtorb,dtorc` | `ctora,dtora,ctorb,dtorb,ctorc,dtorc` |
| 2 | 循环内异常前局部对象 | `ctort2,dtort2,caught` | `ctort2,caught`（`dtort2` 丢失） |
| 3 | 覆盖写 + 异常 | `ctornew,dtorold,overwritten,dtornew` | `ctornew,dtornew,dtorold,overwritten` |
| 4 | 嵌套调用链 | `ctorq,ctorp,dtorp,dtorq` | `ctorq,dtorq,ctorp,dtorp` |
| 5 | 数组循环 + throw | `caught:tmps` | 无 `caught:tmps`（异常丢失） |
| 6 | （同上，`after5` 前的位置差异） | — | 同 #5 连带 |

## 3. 差异分类与根因

### 3.1 D3（P0）：控制流函数的尾部 `throw` 终止符被丢弃

**现象**

`exc_tail_throw_flow.php`（PHP 8.5.8）：

```
caughta:a      ← 单块函数正常
caughtb:b      ← AOT 缺失
caughtc:c      ← AOT 缺失
after
```

AOT（修复前）：

```
caughta:a
after
```

`t_b` 的生成码尾部：

```zig
reg_11 = try runtime.php_object_alloc("Exception", runtime.runtime_allocator);
...
try runtime.php_object_call_ctor(reg_11, &[_]runtime.Value{reg_12}, runtime.runtime_allocator);
...
return runtime.Value.initNull();      // ← 没有 runtime.setException(reg_11)
```

**根因**

`generateLabelDrivenBlockRange` 先发射块内指令，再按终止符分派：

```zig
switch (term) {
    .ret => |ret_val| { ... },
    .br => { ... },
    .cond_br => { ... },
    else => {},        // ← L11571：.throw / .switch_ / .unreachable_ 全部静默丢弃
}
```

于是「函数体含结构化的 if/for/foreach + 尾部 throw 块」时：异常对象已构造，但 `setException` 从未发射，函数随后走函数级兜底 `return runtime.Value.initNull()`（同时绕过该块的 cleanup）。调用方 `hasException()` 为假 ⇒ `catch` 跳过、程序继续执行。

`t_a`（单基本块）走单块路径、`ow2`（无控制流）走直线路径，均有 `setException`，因此只有含控制流的形态必现。

**影响面**：所有「函数内含 if/循环，且 throw 是结构化尾部块的终止符」的代码。异常静默丢失比未捕获更危险（无 Fatal、无 catch、逻辑带病继续）。Laravel 切片中未触发是因为该切片没有此形态，不代表低风险。

**修复方向**

1. 在该 switch 增加 `.throw => |ex_reg| try self.writeThrowTerminator(writer, ex_reg, cleanup_regs, indent)`；`.switch_`/`.unreachable_` 明确为 `=> {}`（保留语义但显式）。
2. 同族 walker 全部自查：`generateLabelDrivenBlockRange` 内嵌套臂 switch、`generateIfFromLabels`、`generateForFromLabels`、`generateForeachFromLabels`、`generateCondBrBlock`、`generateBrChain`、`generateNestedContinueChain`、`emitSpilledNestedIfMerge`、`emitNestedIfElseInline`；已知 `.throw => {}` 预扫描点（L18342）需区分「预扫描」与「发射」。
3. 回归：`exc_tail_throw_flow.php` 逐字一致；并把该探针纳入 `zig build test-aot`。

**验收**

- `t_b`/`t_c` 输出 `caughtb:b`/`caughtc:c`；`after` 仍打印。
- 异常路径的尾块寄存器被清理（对象析构、数组/字符串释放），无新增泄漏。
- 既有 `p2_try_catch`、`p1_handler_cleanup`、`exc_uncaught` 不回退。

### 3.2 D2（P1）：异常展开期析构体被异常旗标中断

**现象**

`exc_dtor_pending_flag.php` 第一段（期望 `c,d1,d2,caught,after`）：

```
PHP:  c, d1, d2, caught, after
AOT:  c, d1,      caught, after     ← d2 丢失
```

同文件第二段（原 `exc_cleanup` case 2）：`ctort2` 后缺 `dtort2`。

**根因（已用生成码级调试确认）**

1. 抛点顺序是 `runtime.setException(ex)` → 清理 → `return error.RuntimeError`；
2. 清理中 `reg_t.release()` 使对象 rc 归零 → `PHPObject.deinit`；
3. `deinit` 条件全部满足（`class_meta != null`、`class_registry != null`、`php_is_destructed == false`、`buffered == false`、`gc_in_progress == false`），确实调用了 `__destruct`；
4. 但 `__destruct` 是普通生成函数，函数体内每个检查点都是
   `if (runtime.hasException()) { aot_cleanup_exception(...); return error.RuntimeError; }`；
   此时异常旗标仍为真 ⇒ **第一个检查点就误判为本次调用抛出**，析构体剩余语句（`d2`、插值后的 `echo`、`$dtors++`）全部跳过。

调试证据（生成码临时插桩）：`deinit` 进入时 `rc_before=1`、`rc_after=0`、`destructed=false`，但未见析构体输出；`d1/d2` 探针精确表现为「第一条语句执行、第二条不执行」。

**影响面**：任何在异常展开路径中被释放的对象（局部变量、参数、容器内元素）——析构体里除第一条语句之外的副作用都会丢。`exc_cleanup` 的 `dtort2` 即此形态。

**修复方向**（建议 A，先窄后宽）

- **A（推荐）**：运行期在调用 `__destruct` 前**保存并清除**异常旗标（同时保存异常对象指针），`defer` 恢复；覆盖 `PHPObject.deinit` 与 `php_force_destruct_if_object` 两个入口。最小、集中、可单测。
- **B（彻底但大改）**：生成码调用约定改为「进入用户函数时记录异常代数（generation）」，检查点只对新增异常生效；可一并解决回调/魔术方法在异常期被调用的同类问题，但触及全部调用点，风险高。
- 需同时对齐 **析构函数内再次 throw** 的 PHP 8.5.8 语义（实测后写用例；不要在未实测前假定）。

**验收**

- `exc_dtor_pending_flag.php` 两段与 PHP 逐字一致；
- 析构内 throw、嵌套析构、`finally` 中析构不回退；
- 既有 `exc_uncaught` 的 `BASE_NEW_IDENTICAL` 保持。

### 3.3 D1（P1）：局部变量析构时机缩短到最后使用点

**现象**

- `exc_overwrite_order.php` `ow1`（`$x` 覆盖后不再使用）：

```
PHP:  ctorold, ctornew, dtorold, overwritten, dtornew, after1
AOT:  ctorold, ctornew, dtornew, dtorold, overwritten, after1
```

- `ow2`（覆盖后读取 `$x->n`）：

```
PHP:  dtorold, read:new, overwritten, dtornew
AOT:  dtorold, read:[dtornew 插在这里]new, overwritten
```

- `thrower()`（`$a/$b/$c` 各自最后一次使用即析构）：构造/析构交错。

**根因**

IR 层（`--dump-ir`）中 `$x = new D('new')` 已被 SSA 重命名为新值寄存器，旧值只剩一条 `release`；codegen 的「按活跃性立即归还」在**新值最后一次使用之后**插入归还，而 PHP 的局部变量持有引用到作用域退出（覆盖点只释放旧值）。相关发射点：

| 机制 | 位置 | 行为 |
|---|---|---|
| store 后归还（F-139/F-207） | native_linker.zig L24222-L24244 | `single_store_value && !live_at_block_exit` ⇒ 立刻 `release + null` 源寄存器 |
| 指令后 liveness 归还 | native_linker.zig L23376-L23421 | 操作数在本指令后死亡 ⇒ 立刻 release |
| Pre-GC liveness 归还 | native_linker.zig L23426-L23471 | GC 点前释放已死临时量 |

当变量被 mem2reg/SSA 折叠进临时寄存器时，上述「临时量」与「PHP 变量」不可区分，归还点落到最后一次使用，产生本次的顺序差异；`ow2` 中甚至落在同一 echo 表达式内部。

**影响面**：所有可观测的析构副作用（echo、文件关闭、锁释放、日志、静态计数）的顺序。上述三处机制同时也是多个内存泄漏工单（F-139/F-207/Pre-GC）的修复手段，**不能直接删除**。

**修复方向（三选一，需先量化）**

1. **变量槽豁免**：`var_name_map` 命中的变量槽不参与「最后使用即归还」，统一交函数级 cleanup（最贴近 PHP；需复测 F-139 的 `$r = array(...)` 泄漏面）。
2. **真临时量白名单**：仅对「非变量槽目标、非跨语句复用」的表达式临时量保留提前归还。
3. **作用域退出点**：在 AST-direct/结构化路径显式发射 scope-exit 释放（与 try 的 cleanup 块对齐），最后使用点只释放纯临时量。

**验收**

- `exc_overwrite_order.php`、`exc_cleanup.php` case 1/3/4 与 PHP 逐字一致；
- F-139/F-207 的泄漏探针（数组/字符串 store 循环、`array_map` 闭包）内存不回退；
- `bench_hot_cleanup` 热路径基准在噪声带内（0.49~0.53s）；
- 生成码/二进制回退上限：生成码 ≤ 1%、二进制 ≤ 1%（超阈需重新评估方案）。

## 4. 影响范围

| 范围 | D3 | D2 | D1 |
|---|---|---|---|
| 触发条件 | 函数内含 if/循环 + 尾部 throw | 异常展开路径上释放对象 | 任意局部变量最后一次使用 |
| 用户可见性 | 异常丢失（无 catch、无 Fatal） | 析构副作用丢失 | 析构顺序/时机变化 |
| 内存安全 | 尾块清理被绕过（泄漏） | 无（内存正常回收） | 无（当前探针未见 UAF） |
| 涉及层 | codegen 控制流 walker | runtime `deinit` + 生成码检查点 | codegen 活跃性归还 |
| IR/优化器 | 不改 | 不改 | 不改（SSA 重命名已是现状） |

## 5. 工单拆分与依赖

| 子项 | 内容 | 依赖 | 建议顺序 |
|---|---|---|---|
| 025-A | D3：补 `.throw` 终止符发射 + 同族 walker 自查 —— **已完成，见第 9 节** | 无 | 1（P0） |
| 025-B | D2：`deinit`/`php_force_destruct_if_object` 异常旗标保存-清除-恢复 + 析构内 throw 语义实测 —— **已完成，见第 10 节** | 无 | 2（P1） |
| 025-C | D1：活跃性归还策略与 PHP 变量语义对齐 —— **已完成，见第 11 节** | 025-A/B 合并后基线 | 3（P1，风险最高） |

每项独立提交、独立探针验收；不要把 D1 与 D2/D3 混在同一提交，否则泄漏/析构回归无法二分。

## 6. 统一验收清单

1. `timeout 300 zig build` → exit 0
2. `timeout 600 zig build test` → exit 0
3. `timeout 900 zig build test-aot` → exit 0
4. 探针矩阵：`exc_cleanup`、`exc_overwrite_order`、`exc_dtor_pending_flag`、`exc_tail_throw_flow` 与 PHP 8.5.8 逐字一致
5. 既有异常探针不回退：`p2_try_catch`、`p1_handler_cleanup`、`exc_uncaught`
6. 切片 `slice_app_full.php`：PHP/AOT 输出一致；生成码与二进制回退 ≤ 1%
7. `bench_hot_cleanup`：user 0.49~0.53s 噪声带内

## 7. 风险与不做的事

| 风险 | 说明 | 缓解 |
|---|---|---|
| D2 方案 A 破坏「析构内 throw」 | 清除异常旗标后，析构内新抛的异常可能覆盖外部异常 | 先实测 PHP 8.5.8 语义，写用例后再实现；保存/恢复用 `defer`，嵌套安全 |
| D1 回退 F-139 收益 | 变量槽豁免会让 store 后归还失效，数组/字符串临时量可能回漏 | 先按「变量槽 vs 纯临时量」分类量化泄漏面；分阶段合入 |
| D3 引出双重发射 | 补 `.throw` 后可能与上层臂的 throw 处理重复 | 只在块终止符未被上层消费时发射；用 `processed`/`return_generated` 守卫；探针覆盖嵌套 if/循环 |
| 共享异常表掩盖问题 | `aot_cleanup_exception` 跳过 alloca，D2/D1 不是它引入的 | 本次不修改共享表；三项均以生成码级证据定位 |

**不做**：不改 IR 优化器、不引入 GC 行为变化、不把 `exc_cleanup` 的既有 6 处差异当作 024 的回归。

## 8. 参考

- 024 工单：`docs/changes/2026-11-22/AOT-CODEGEN-024_函数级共享异常清理_9776f9d.md`（8.3 已证明本次三项与统一清理发射点无关）
- 探针：`/tmp/laravel-aot-probe/probes/exc_cleanup.php`、`exc_overwrite_order.php`、`exc_dtor_pending_flag.php`、`exc_tail_throw_flow.php`
- 生成码证据：
  - D3：`t_b` 尾块 `php_object_alloc("Exception") → ctor → return initNull()`，无 `setException`
  - D2：`deinit` 调用 `__destruct` 时 `hasException()==true`；析构体 `d1` 后检查点返回
  - D1：`$x = new` 在 IR 转为 SSA 重命名 + `release old`；codegen 在新值最后使用点归还

## 9. 实施记录：025-A（D3）已修复

**结论**：`throw` 终止符在**5 类结构化 walker** 里被 `else => {}` 吞掉（比立项时定位的单点更宽）。全部补齐后，7 种控制流形态 + 原探针与 PHP 逐字一致，切片/回归探针/测试全绿。

### 9.1 实际修复点

| # | 生成器 | 位置（修复后行号） | 触发形态 |
|---|---|---|---|
| 1 | `generateLabelDrivenBlockRange` 顶层终止符 switch | native_linker.zig ~L12797 | 通用兜底（if 尾 throw 另有路径，此臂防漏） |
| 2 | `generateForeachFromLabels` 出口块 switch | ~L15194 | `foreach (...) {} throw ...` |
| 3 | `generateForeachFromLabels` cleanup 块 switch（无 exit 形态） | ~L15282 | 异常/cleanup 块以 throw 终止 |
| 4 | `generateForFromLabels` 出口块 switch | ~L17831 | `for (...) {} throw ...` |
| 5 | `generateWhileFromLabels` 出口块 switch | ~L19983 | `while (...) {} throw ...` |
| 6 | `generateDoWhileFromLabels` 出口块 switch | ~L21053 | `do {} while (...); throw ...` |

修复口径统一：块内指令（循环生成器已先发）+ `writeThrowTerminator(writer, ex_reg, cleanup_regs, indent)` —— setException + 全量清理（排除异常对象）+ `return error.RuntimeError`；`return_generated` 由 helper 置位，后续 block 不再发射不可达代码。顶层 walker 臂与 `.ret` 同口径 `return;` 终止行走。

### 9.2 验证结果

| 项 | 结果 |
|---|---|
| `exc_tail_throw_shapes.php`（for/while/foreach/if/continue/数组/字符串 7 形态） | **7/7 DIFF_OK**（修复前 6/7 丢失） |
| `exc_tail_throw_flow.php`（原 D3 探针） | **DIFF_OK** |
| `exc_cleanup.php` | case 5 `caught:tmps` 已恢复；剩余差异仅 D1（case 1/3/4 顺序）与 D2（case 2 `dtort2`） |
| `exc_uncaught.php` | 修复前后 AOT 二进制输出**逐字相同** |
| 功能探针 `p0_autoload`/`p1_container`/`p2_try_catch`/`p1_handler_cleanup`/`p1_spl_autoload`/`p1_dup_cond`/`const_lsb` | 全部 DIFF_OK |
| Application 切片（41 文件） | PHP/AOT 输出一致（`app=...`/`answer=42`）；生成码 126,953 → 127,009 行（+56）、6,011,874 → 6,014,707 B（+2,833，+0.047%）；二进制 7,499,920 → 7,516,336 B（+16,416，+0.22%）——均在 1% 门限内 |
| `timeout 600 zig build test` / `timeout 900 zig build test-aot` | exit 0 |

增量为每个「循环/控制流后尾 throw」站点补 1 次 `setException` + 该块清理，属必要正确性成本。

### 9.3 未做（留给后续子工单）

- ~~D2（025-B）~~：已在第 10 节修复；`exc_cleanup` case 2 的 `dtort2` 已恢复。
- ~~D1（025-C）~~：已在第 11 节修复；`exc_cleanup` case 1/3/4 顺序差异已消除。
- ~~未把新探针写入 `zig build test-aot` 门禁~~：已在第 12 节落地。

## 10. 实施记录：025-B（D2）已修复

**结论**：在运行期调用用户析构函数前保存并清除 pending 异常，析构体执行完再按 PHP 语义恢复/覆盖。`exc_dtor_pending_flag`、`exc_dtor_throws` 与 PHP 8.5.8 逐字一致；`exc_cleanup` 只剩 D1 的顺序差异。

### 10.1 实际修复点

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | 新增 `invokeDestructorCleanContext(method, this_val, obj_allocator)`：转移全局异常引用 → `has_exception=false` → 调用 `__destruct` → `defer` 中「析构体新抛则 release 外层异常；未抛则恢复外层」 |
| 同上 | `PHPObject.deinit` 与 `php_force_destruct_if_object` 两处 `lookup.method.func(...) catch {}` 统一改走该 helper（异常展开期与 unset/覆盖写强制析构两个入口） |

**PHP 8.5.8 实测语义**（`exc_dtor_throws.php`）：

```
dtorx
caught1:from-dtorx     ← 析构体新抛异常覆盖外层并使用外层 catch
dtory
caught2:from-dtory     ← 正常作用域退出的析构体抛异常同样可捕获
```

helper 的所有权配平：保存时把全局那份引用移到 `saved_ex`（不 retain/release）；新抛 ⇒ `saved_ex.release`；未抛 ⇒ 与 `has_exception=true` 一起放回全局。嵌套析构逐层保存/恢复，重入安全。

### 10.2 验证结果

| 项 | 结果 |
|---|---|
| `exc_dtor_pending_flag.php`（`d1/d2` + `dtort2`） | **DIFF_OK** |
| `exc_dtor_throws.php`（析构内 throw 覆盖外层） | **DIFF_OK** |
| `exc_cleanup.php` | 剩余差异仅 D1（case 1/3/4 顺序）；case 2 `dtort2`、case 5 `caught:tmps` 均已恢复 |
| `exc_tail_throw_flow.php` | DIFF_OK（D3 不回退） |
| `exc_uncaught.php` | D2 修复前后 AOT 二进制输出**逐字相同**（D1 顺序差异不变） |
| 功能探针 p0/p1/p2/const_lsb 等 7 个 | 全部 DIFF_OK |
| Application 切片 | 输出一致；生成码 127,009 行 / 6,014,707 B、二进制 7,516,336 B，与 025-A 后**完全相同**（运行期改动零生成码影响） |
| `zig build test` / `zig build test-aot` | exit 0 |
| `bench_hot_cleanup` | user 0.50~0.53s，同噪声带 |

### 10.3 未做（留给后续子工单）

- D1（025-C）：局部变量在最后使用点析构；`exc_cleanup` case 1/3/4 与 `exc_uncaught` 的 `dtord*` 顺序仍与 PHP 不同。

## 11. 实施记录：025-C（D1）已修复

**结论**：mem2reg 提升后的变量值寄存器被 codegen 的 liveness 归还当成了临时量，导致变量在最后一次使用即析构。现在由 mem2reg 显式登记「被 PHP 变量持有」的值寄存器（store 值 + phi 结果），codegen 的提前归还跳过这些寄存器；清理顺序固定为寄存器 id 升序。三类差异性探针全部与 PHP 8.5.8 逐字一致。

### 11.1 实际修复点

| 文件 | 变更 |
|---|---|
| `src/aot/ir.zig` | `Function` 新增 `var_owned_regs: AutoHashMapUnmanaged(u32, void)` + deinit |
| `src/aot/optimizer.zig` | mem2reg：① `renameVariables` 的 store 分支，若目标 alloca 在 `func.var_names` 中，把 `op.value.id` 登记为变量所有；② 为 PHP 变量插入的 phi，把 `phi_reg.id` 登记（循环/分支合并后的变量值） |
| `src/aot/native_linker.zig` | 新增 `current_var_owned_regs` 并在 `generateFunction` 挂载；`releaseDeadOperands` 与 `emitPreGcCleanup` 对变量所有的寄存器跳过提前归还（交函数级 cleanup） |
| 同上 | `cleanup_registers` 转为 list 后按寄存器 id 升序排序：HashMap 迭代顺序随 ASLR 漂移，会让同作用域内对象的析构顺序不稳定；升序 = IR 定义顺序（≈源码声明顺序），与 PHP 观测一致且编译可复现 |

**为什么不会回退 F-139/F-207**：

- F-139 的 store 后归还只作用于 **真实 alloca** 的 store（mem2reg 未提升）——此时值寄存器不是变量身份，仍按原路径归还；提升路径（`ptr_is_optimized`）本来就不走 F-139 tail。
- 循环内变量覆盖写由 mem2reg 在重定义点发射的 IR `.release`（旧值）负责，新值活到函数退出 ⇒ 每轮旧值都被归还，内存有界（见 11.2 守卫探针）。
- 真实 alloca 槽（未提升变量、引用参数、catch 绑定等）的清理路径完全未改。

### 11.2 验证结果

| 项 | 结果 |
|---|---|
| `exc_overwrite_order.php`（覆盖写 ow1/ow2 + thrower） | **DIFF_OK**（修复前 3 段顺序全错） |
| `exc_cleanup.php`（原 6 处差异） | **DIFF_OK —— 6/6 全部消除** |
| `exc_uncaught.php`（`dtord*` 顺序） | **DIFF_OK**（修复前 4 个对象逆序） |
| `exc_dtor_pending_flag` / `exc_dtor_throws` / `exc_tail_throw_flow` / `exc_tail_throw_shapes` | 全部 DIFF_OK（D2/D3 不回退） |
| 功能探针 p0/p1/p2/const_lsb 等 7 个 | 全部 DIFF_OK |
| 内存守卫 `d1_memory_guard.php`（20 万次循环覆盖写对象+数组） | **max RSS 37.5 MB**，无随迭代增长；输出与 PHP 一致 |
| Application 切片 | 输出一致；生成码 127,009 → **126,459 行**（−550）、6,014,707 → **5,956,246 B**（−58,461，−0.97%）；二进制 7,516,336 → **7,417,840 B**（−98,496，−1.31%） |
| 编译可复现 | 同一输入连续两次编译 `main.zig` **逐字节相同**（排序修复了原先的 ASLR 漂移） |
| `zig build test` / `zig build test-aot` | exit 0 |
| `bench_hot_cleanup` | user 0.49~0.52s，同噪声带（无退化） |

### 11.3 边界与后续

- 未被 mem2reg 提升的变量（引用参数、条件未定义、F-132 异常处理器可达等）仍由真实 alloca 槽承载，清理语义不变。
- 若未来新增「变量值寄存器」通道（例如新的 SSA 变换），需要同步登记到 `func.var_owned_regs`，否则会重现提前析构。
- 025 三项子工单至此全部关闭；024 文档遗留的 `exc_cleanup` 6 处差异不再存在。

## 12. 回归门禁：`fixtures/aot_diff/regression` 纳入 `zig build test-aot`

### 12.1 语料

| 文件 | 覆盖 |
|---|---|
| `fixtures/aot_diff/regression/exc_cleanup.php` | 025 原始 6 处差异（D1/D2/D3 综合） |
| `exc_dtor_throws.php` | D2 边界：析构体内抛异常覆盖外层 |
| `exc_dtor_pending_flag.php` | D2：异常展开期析构体完整执行 |
| `exc_tail_throw_shapes.php` | D3：for/while/foreach/if/continue 尾部 throw 矩阵 |
| `exc_overwrite_order.php` | D1：覆盖写 + 构造/析构交错 |
| `autoload_static.php` + `lib/base.php` + `lib/child.php` | p0/p1 的无 composer 等价：两级静态 require 链、`__DIR__`、`self::`/`static::` 常量、`new $class` |

### 12.2 运行器增强（`src/aot/tools/aot_diff_runner.zig`）

| 变更 | 说明 |
|---|---|
| 继承父进程环境 | 原先 `std.Io.Threaded` 用空环境启动子进程 ⇒ `zig build-exe` 报 `AppDataDirUnavailable`；改为与 `native_linker` 同口径传入 `std.c.environ` |
| golden 模式 | 存在同名 `<test>.php.expected` 时以它为准（AOT 输出逐字比对）；无 golden 时仍走「解释器 vs AOT」差分。用于树遍历解释器尚未实现 `__destruct` 的语义探针，避免门禁被解释器缺口阻塞 |

### 12.3 构建接线

`build.zig`：`aot_test_step.dependOn(&run_aot_diff.step)` ⇒ `zig build test-aot` 现在同时运行 AOT 单元测试与差分回归；`zig build test-aot-diff` 仍可单独运行。

运行器默认语料目录同步改为 `fixtures/aot_diff`（原 `test/aot_diff` 被 `.gitignore` 的 `/test*` 与 `test/aot_diff/` 规则忽略，无法入库）。

### 12.4 验证

| 项 | 结果 |
|---|---|
| `zig build test-aot-diff` | **8 Tests, 8 Passed, 0 Failed** |
| `zig build test-aot`（含差分） | exit 0，8/8 |
| `zig build test` | exit 0 |

**已知差异（非 AOT）**：树遍历解释器当前不执行 `__destruct`（golden 探针的解释器输出无 `dtor*` 行），因此这 5 个探针使用 `.expected`；AOT 侧与 PHP 8.5.8 逐字一致。解释器补齐析构后可移除对应 `.expected`，恢复纯差分。
