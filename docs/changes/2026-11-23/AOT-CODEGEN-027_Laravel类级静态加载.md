# AOT-CODEGEN-027 Laravel 类级静态加载（PSR-4 / classmap）

## 1. 高层摘要（TL;DR）

AOT-CODEGEN-026 打通 Composer `$files` 动态 require 后，`app/artisan` 运行期报
`Class "Illuminate\Foundation\Application" not found`：框架类文件从未进入编译图，
Composer ClassLoader 的 `include $file`（运行期路径）无法加载未编译文件。

本轮实现**类级静态加载**：编译期解析 Composer 的 PSR-4 / classmap 映射，扫描已编译
文件的 IR 静态类引用，把类名解析为文件后递归并入多文件编译图；类由各文件单元的
`class_decl` 在启动期登记，运行期不再依赖 ClassLoader。

该能力由 **`--class-static-load`** 显式开启（默认关闭）。原因见第 5 节：
全量传递闭包的文件量与内存开销很大，默认开启会让普通多文件编译显著变慢。

## 2. 核心变更

| 位置 | 变更 |
|---|---|
| `multi_file_compiler.zig` | 新增 `ComposerAutoload`（PSR-4 前缀 + classmap）；轻量解析 `autoload_psr4.php` / `autoload_classmap.php`（`caParseAutoloadMap` 等，支持 `$vendorDir` / `$baseDir` / `__DIR__` / 字符串拼接） |
| `multi_file_compiler.zig` | `collectModuleClassRefs`：收集 `new_object` / `new_alloc` / `static_method_call` / `static_property_get/set` 与 TypeDef 的 parent/interfaces/traits |
| `multi_file_compiler.zig` | `expandStaticIncludeCandidates` 增加类引用扩展不动点：类名 → Composer 映射 → 文件 → 编译单元（realpath 去重，失败记入 `failed_files` 避免重试） |
| `multi_file_compiler.zig` | 可选文件（动态候选 / 静态依赖 / 类文件）的诊断降级为 warning；`astDirectLowerable` 在入图前用 `NativeLinker.canLowerModule` 预检 AST-direct 完整降级能力，不通过则剔除 |
| `native_linker.zig` | 新增 `canLowerModule`：只跑块行走（产物丢弃），状态机函数按 `generateFunction` 同一门控跳过 |
| `native_linker.zig` | 修复循环上下文跨函数泄漏：`current_loop_label` / `current_loop_cond_block` 在 AST-direct 入口按函数复位（否则上一函数的循环状态会让本函数 foreach 回边误判、生成码无限增长） |
| `compiler.zig` / `main.zig` | 新增 `CompileOptions.class_static_load` 与 `--class-static-load` |

## 3. 解析规则（编译期）

- `$vendorDir = dirname(__DIR__)`、`$baseDir = dirname($vendorDir)` 按 composer 目录推算；
- 条目值支持 `$vendorDir . '/x'`、`$baseDir . '/x'`、`__DIR__ . '/x'`、字符串字面量；
- PSR-4 支持 `'Prefix\\' => array($vendorDir . '/dir1', ...)`；类名取最长前缀，
  余下命名空间分隔符转 `/` 拼 `.php`；
- classmap 优先于 PSR-4；解析结果做 realpath 存在性校验。

## 4. 运行期语义

- 类文件单元与普通编译单元一致：启动期执行 `class_decl` 完成类登记；
- 若类文件因语法不支持 / AST-direct 缺口被剔除，运行期该类不存在（仅在真正使用时暴露），
  构建期以 warning 记录，不静默修改语义。

## 5. 验收

最小 Composer 工程探针（`/tmp/c027probe`）：

| 场景 | 结果 |
|---|---|
| 不加 `--class-static-load` | 编译成功；运行报 `Class "Acme\Greeter" not found`（复现原问题） |
| 加 `--class-static-load` | `Composer autoload: 1 PSR-4 prefixes`；`Class unit: Acme\Greeter (...)`；运行输出 `hello-from-composer` |
| `zig build test` | exit 0 |
| `zig build test-aot` | 11 Tests, 11 Passed |

完整 Laravel 工程（`probes/app_probe.php`，`new Illuminate\Foundation\Application(…)`）：

```
Composer autoload: 70 PSR-4 prefixes, 108 classmap
Class unit: Illuminate\Foundation\Application
            (/private/tmp/laravel-aot-probe/fw/vendor/laravel/framework/src/Illuminate/Foundation/Application.php)
Class unit 共 558 个
```

即 `Application` 的「找不到」已消除：类名经 PSR-4 正确解析并作为编译单元入图。
但整包闭包（558 单元 / 5540 函数，生成码 ~65 MB）在 `zig build-exe` 阶段仍被两类
**与本特性无关的既有缺陷**阻断，故该开关默认关闭：

1. **内置函数 arity 不匹配**（`AOT-ARITY` 诊断）：`parse_url` / `token_get_all` /
   `stream_context_create` / `fopen` / `glob` 的运行时实现形参数与实际传参不符；
2. **个别函数生成码非法**：出现 `undeclared identifier 'reg_7955768'`（寄存器 id 取自
   未初始化值），以及块收口漏闭合（已在预检中拦截并剔除对应文件）。

本轮新增两道生成码安全闸（只影响可选类文件，不影响入口文件语义）：

- `codeBracesBalanced`：块处理齐全但漏闭合时判为不可降级 ⇒ 剔除该文件；
- `pruneDeadStatements`：无条件跳转（return/continue/break）之后同作用域的残留语句
  会被 Zig 判 `unreachable code` 硬错误，统一剪除（真值语义不变）。

## 6. 后续

| 优先级 | 事项 |
|---|---|
| **P0** | 修 `AOT-ARITY` 五处内置函数形参表（parse_url / token_get_all / stream_context_create / fopen / glob） |
| **P0** | 定位 `reg_7955768` 类非法寄存器 id 的源头（PHI 入边值未初始化） |
| **P0** | 逐个修复 walker 剩余收口缺口（DatePoint 形态等），修复后把对应文件从「预检剔除」名单恢复 |
| **P0** | 类扩展的内存/耗时优化：按需分批生成、复用 `NativeLinker` 状态、降低单模块峰值内存 |
| **P1** | 类引用收集补齐 `instanceof` 常量类名、`class_exists('X')` / `X::class` 字符串常量 |
| **P1** | 为「类级静态加载」补回归语料（最小 Composer 工程，验证 PSR-4 与 classmap 两条路径） |
