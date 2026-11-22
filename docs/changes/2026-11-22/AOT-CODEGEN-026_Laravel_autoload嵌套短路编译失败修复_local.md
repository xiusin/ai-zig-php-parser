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
| `zig build test-aot` | 11 Tests, 11 Passed（含新增语料） |
| `app/artisan` 多文件编译 | 51 文件（原 7 单元 + Composer `$files` 29 + 其静态依赖 15），`Success` |

## 6. 第二批阻塞处理（运行期推进）

按第 6 节工单逐项落地：

### 6.1 `headers_sent()`（P0）

- 运行时新增 `php_headers_sent`：`q4_headers_output_started` 在 stdout 首次输出
  （`q4OutputWrite` / `q4WriteFd(fd==1)`）置真，与 PHP CLI 实测一致
  （无输出 `false`，`echo "x"` 后 `true`）。by-ref 出参暂不物化（CLI 未消费）。
- 接入内建表（动态调用面）与 `builtin_map`（直调面）。

### 6.2 `$GLOBALS` 静默语义（P1）

- `global_get_dynamic` 增加 `no_warn` 字段：
  - `empty/isset($GLOBALS[k][k2])` 的内层基值经 `generateQuietBaseExpr` 走静默读
    （`getGlobalVarDynamicGlobalNoWarn`）。
  - `$GLOBALS[k][…] = v` 自动建链的 RMW 根读取改为 `via_globals + no_warn`
    （赋值语境 PHP 零诊断）。
- 优化器 `isObservableUninitRead` 同步识别 `no_warn`（可安全删除）。

### 6.3 Composer `$files` 动态 require（P0）

实现分四步：

1. **候选收集**（`ir_generator.collectStaticIncludeCandidates`）：静态属性默认值若为
   「32 位十六进制键 → 可折叠 .php 路径」的非空数组（Composer `$files` 形态），
   把绝对路径记入 `IR.Module.static_include_candidates`；
   `$classMap` 等类名键路径数组不命中。
2. **并入编译图**（`multi_file_compiler.expandStaticIncludeCandidates`）：候选迭代到
   不动点并入依赖图并编译；候选文件的静态依赖（如 `bootstrap.php → bootstrap80.php`）
   一并补齐；realpath 去重；候选串保持原始形态以便运行期逐字匹配。
3. **单元与分派**：
   - 无顶层语句的编译文件合成返回 `int(1)` 的桩单元（函数已全局注册）；
   - 动态候选单元不参与启动期兜底执行（避免先执行一次、动态 require 再执行 ⇒ 重声明）；
   - `NativeLinker` 生成 `__aotDynamicInclude(path, is_once)` 路径分派器，
     启动期挂载 `runtime.q4_dynamic_include_dispatch`；
   - 运行时 `php_include_dynamic` / `php_include_dynamic_once` 命中则调用已编译单元，
     未命中回落原 `Error`。
4. **同名去重**：条件 polyfill（`bootstrap.php` 与 `bootstrap80.php` 同声明
   `grapheme_*`）在 AOT 全量编译时保留先序声明、跳过后者，避免 Zig
   `duplicate struct member`。

同时修复 `dump.php` 暴露的 walker 缺口：if/else 的 else 臂尾 `.br` 指向循环头时，
循环派发曾以外层臂 `end_idx` 为界（`else{foreach}` 得空区间，循环整段丢失）；
改为全函数范围派发 + `defer_loop_fallthrough` 交还出口块。

### 6.4 `stream_resolve_include_path()`（P0 运行期新发现）

Composer `ClassLoader::findFileWithExtension` 依赖该函数；按「相对 cwd 解析 +
realpath」实现（AOT 产物无 php.ini include_path）。

### 6.5 验证

| 项 | 结果 |
|---|---|
| `headers_sent` 探针 | `bool(false)` / `xbool(true)` 与 PHP 逐字一致 |
| `empty/isset/赋值 $GLOBALS` 探针 | `true false false`，零告警 |
| 动态 require 多文件探针 | `dyn` 与 PHP 一致 |
| 新回归语料 `dynamic_include_dispatch.php` | 通过（`helper-ok`） |
| `zig build test` / `test-aot` | exit 0 / 11 Tests, 11 Passed |
| `app/artisan` | 编译 51 文件成功；运行越过 Composer files 循环与 ClassLoader 初始化 |

## 7. 遗留与后续建议

`app/artisan` 运行期当前阻塞：`Class "Illuminate\Foundation\Application" not found`。
根因是 **类级静态加载** 尚未打通——Composer ClassLoader 对未知类执行
`include $file`（运行期路径），而框架类文件从未进入编译图。

| 优先级 | 事项 |
|---|---|
| **P0** | 类级静态加载：解析 `autoload_static.php` 的 PSR-4/classmap，把入口可达的类文件递归并入编译图；运行期 `spl_autoload_call` 命中已编译类（未命中再走 ClassLoader） |
| **P1** | 动态 include 分派的路径规范化：目前依赖「PHP 拼接串与编译期候选串逐字一致」；补充 canonical 形式双匹配 |
| **P1** | 为该类「嵌套 cond_br 收口」「else 臂循环派发」补 IR 级单测，防 walker 回退 |
| **P2** | `headers_sent(&$file, &$line)` 出参物化；`ini_get` 常用键继续补全 |
