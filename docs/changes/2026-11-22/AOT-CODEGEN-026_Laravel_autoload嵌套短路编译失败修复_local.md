# AOT-CODEGEN-026 Laravel Composer autoload 嵌套短路编译失败修复

## 1. 高层摘要（TL;DR）

`app/artisan` 的 AOT 编译在 `vendor/autoload.php` 处中断：

```
[AST-DIRECT-FAIL] function=__aot_file_main_4 unprocessed blocks: 9:if_then_8 10:if_else_9 11:if_then_11
Error: Multi-file compilation failed: AstDirectGenerationFailed
```

根因不是死分支可达性，而是 AST-direct 行走器的**三条嵌套 `cond_br` 收口路径**在「短路门 / elseif 链」形态下把嵌套 `cond_br` 终止符静默丢弃，只把块标记 `processed` 而不发射其真臂，最终留下未处理块。

| 编号 | 级别 | 形态 | 旧行为 |
|---|---|---|---|
| **D1** | **P0** | `if (A \|\| B) { … }` 作为外层 if 臂内语句（短路 merge 自身以 `cond_br` 终止） | gate 的 then/else 边已物化，但 merge 的 `cond_br` 两臂静默丢弃 |
| **D2** | **P0** | 上述短路门后接 `elseif`（merge 的 else 边是真实 `if_else_` 链头） | 只发 `if (gate)` 骨架，merge 真臂与 elseif 链全部丢失 |
| **D3** | **P1** | if 臂尾 `/ else` 块以 `cond_br` 终止（`elseif`、`else { if … }`） | 终止符 switch 落 `else => {}`，真臂块永不标 `processed` |

顺带修复验收口径：`tryGenerateFromLabels` 的未处理块检查改为**只统计从入口 CFG 可达的块**，避免常量折叠后的死分支（Composer 的 `if (PHP_VERSION_ID < 50600)`）误报失败。

**状态**：D1/D2/D3 已修复；`app/artisan` 完成 7 文件编译并产出可执行文件。

## 2. 探针与最小复现

探针保留在 `/tmp/laravel-aot-probe/probes/`：

| 探针 | 覆盖 | 修复前 |
|---|---|---|
| `v1.php`～`v4.php` | 逐项削减 Composer 顶层形态（无首个 if / 改 elseif / 单条件 / throw 改 echo） | 通过（对照组） |
| `v5.php` | 前导简单 if + `if (A \|\| B) { … }` + 尾部 throw（D1） | `9:if_then_8` |
| `v6.php` | 前导简单 if + `if (A) { … } elseif (…) { … }` + 尾部 throw（D3） | `9:if_then_9` |
| `v7.php` | 短路门 + elseif（D1+D2+D3 组合） | `9/10/11` |
| `autoload_dead_branch{,2}.php` | Composer autoload.php 的真实片段（`PHP_VERSION_ID < 50600` 死分支） | 同 v7 |

v5 的 IR 关键形态（块索引）：

```
entry: cond_br if_then_0 / if_merge_1
...
if_merge_3: cond_br if_then_4 / if_merge_5      ← 外层 if
if_then_4:  br cond → logical_merge_7 / logical_rhs_6
logical_rhs_6: br logical_merge_7
logical_merge_7: phi; cond_br if_then_8 / if_merge_5   ← 短路结果直接作条件
if_then_8: fwrite; br if_merge_5
if_merge_5: throw                                ← 外层共享延续
```

复现命令：

```bash
cd /Users/wangjianjun/products/parser
./zig-out/bin/php-interpreter --compile --output=/tmp/v5.aot \
  /tmp/laravel-aot-probe/probes/v5.php
# 修复前：
# [AST-DIRECT-FAIL] function=__main__ unprocessed blocks: 9:if_then_8
```

`--dump-ir` 可确认这些块在 CFG 上**可达**（`PHP_VERSION_ID` 未在 IR 层折叠），因此不能用「死分支豁免」掩盖。

## 3. 根因

三处代码都位于 `generateLabelDrivenBlockRange` 的 `if_merge_` 专用处理（块终止符 `cond_br` 的内联 if/else 展开）内：

1. **D1**：`g_hop_ok`（短路 gate 形态）只接受 merge 块的 `.br` 终止符；
   merge 以 `.cond_br` 终止时判定失败，落入通用回退。回退只把 merge/rhs 标
   `processed` 并发射 phi，不处理 merge 的 `cond_br` ⇒ `if_then_8` 永不发射。

2. **D2**：即使在 `g_hop_ok` 中放行 `.cond_br`，原实现也只在「假边 == 外层共享
   延续」时正确闭合；假边是真实 `if_else_` 链头（`elseif`）时需要继续内联 else 臂。

3. **D3**：通用回退的 then/else 块终止符 switch 只有 `.ret/.throw/.br`，
   `cond_br => else => {}`；`elseif (!headers_sent()) { … }` 的
   `if_else_7 : cond_br if_then_9 / if_merge_5` 因此只发指令不发守卫。

## 4. 修改

| 文件 | 修改 |
|---|---|
| [native_linker.zig](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L8171-L8221) | 未处理块检查改为 CFG 可达性过滤（BFS，沿 `.br/.cond_br/.switch_`），失败信息只列可达块 |
| [native_linker.zig](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L8864-L8899) | 新增 `emitGuardedThenArm`：`if (cond) { <then 单块行走> }`，仅收口「假边=外层共享延续」形态 |
| [native_linker.zig](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L9810-L9970) | `g_hop_ok` 放行 merge `.cond_br`：gate 闭合后物化 merge 非 phi 指令，补发 `if (merge_phi) { then }`；假边是真实 else 臂时继续内联其指令与终止符链（`.cond_br` 交 `emitGuardedThenArm`） |
| [native_linker.zig](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L10166-L10199) | 通用回退的 then/else 终止符 switch 增加 `.cond_br` 收口（elseif 链真臂） |
| [native_linker.zig](file:///Users/wangjianjun/products/parser/src/aot/native_linker.zig#L11125-L11135) | `nested_is_shortcircuit` 排除「merge 以 `cond_br` 终止」形态（该形态需要继续发射两臂，不能按纯值合并内联） |
| [multi_file_compiler.zig](file:///Users/wangjianjun/products/parser/src/aot/multi_file_compiler.zig#L495-L500) | `--verbose` 打印 `File unit N: path`，便于定位多文件失败所属单元 |
| `fixtures/aot_diff/regression/composer_autoload_shape.php` | 新增回归语料：不依赖 `headers_sent()/ini_get()`，保留「短路门 + elseif + 尾部 throw」控制流形状，输出三段确定结果 |

## 5. 验收

| 项 | 结果 |
|---|---|
| `v1`～`v7`、`autoload_dead_branch{,2}` 编译 | 全部通过 |
| 探针 AOT/PHP 输出 | `ok` 逐字一致（死分支场景） |
| Composer 形状回归语料 | `hcli:x` / `helse:x` / `ok` 与 PHP 逐字一致 |
| `zig build` | exit 0 |
| `zig build test` | exit 0 |
| `zig build test-aot` | 9 Tests, 9 Passed（含新增语料） |
| `app/artisan` 多文件编译 | 7 文件（autoload_static / platform_check / ClassLoader / autoload_real / autoload / bootstrap/app + artisan），`Success` |

## 6. 遗留（编译已通，运行期尚未打通）

`app/artisan` 运行期的下一批阻塞（与本次编译修复解耦）：

1. **P0**：`headers_sent()` 未实现 ⇒ `Call to undefined function headers_sent()`。
   CLI 语义可先按 `false` 实现（Laravel/Composer 的常见路径）。
2. **P0**：Composer `$files` 自动加载循环中的 `require $file` 是动态路径，
   AOT 运行期按设计抛 `Error`。需要「静态常量数组 → 多文件单元」的解析/分派机制
   （Composer 的 `ComposerStaticInit…::$files` 值是编译期常量）。
3. **P1**：`empty($GLOBALS['__composer_autoload_files'][$id])` 在 AOT 下发出
   `Undefined global variable $__composer_autoload_files` 警告（PHP 的
   `empty/isset` 语境应静默）。
4. **P1**：`spl_autoload_register` / `spl_autoload_unregister` 运行期语义
   （类自动加载回调）仍需按 020 的方向继续验证。

## 7. 后续建议

| 优先级 | 事项 |
|---|---|
| **P0** | 实现 `headers_sent()`（CLI 恒 `false`，或跟踪输出状态）；补齐 `ini_get` 常用键的确定性返回值 |
| **P0** | Composer `$files` 静态化：识别 `$files` 常量数组 → 把每个文件纳入多文件编译单元 → 运行期 `require $file` 按路径分派到已编译单元（找不到再抛 Error） |
| **P1** | `$GLOBALS[...]` 在 `empty/isset` 语境下静默（与 `markIssetQuietChain` 同口径） |
| **P1** | 为该类「嵌套 cond_br 收口」补一组 IR 级单测（不依赖外部探针目录），防止后续 walker 改动回退 |
| **P2** | 将 `/tmp/laravel-aot-probe/probes/v5-v7` 的控制流形状并入 `fixtures/aot_diff/regression`（当前已并入 `composer_autoload_shape.php`） |
