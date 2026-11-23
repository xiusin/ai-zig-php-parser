# AOT-CODEGEN-027 Laravel 类级静态加载（PSR-4 / classmap）

## 1. 高层摘要（TL;DR）

AOT-CODEGEN-026 打通 Composer `$files` 动态 require 后，`app/artisan` 运行期报
`Class "Illuminate\Foundation\Application" not found`：框架类文件从未进入编译图，
Composer ClassLoader 的 `include $file`（运行期路径）无法加载未编译文件。

本轮实现**类级静态加载**：

1. 编译期解析 `vendor/composer/autoload_psr4.php` + `autoload_classmap.php`；
2. 扫描已编译文件的 IR 静态类引用（`new` / 静态调用 / 静态属性 / 继承关系）；
3. 按 Composer 映射把类名解析为文件，递归并入多文件编译图（不动点）；
4. 类由各文件单元的 `class_decl` 在启动期登记，运行期无需 ClassLoader 参与。

## 2. 核心变更

| 位置 | 变更 |
|---|---|
| `multi_file_compiler.zig` | 新增 `ComposerAutoload`（PSR-4 前缀 + classmap）与 `autoload_psr4.php` / `autoload_classmap.php` 的轻量文本解析（`caParseAutoloadMap` 等）；`expandStaticIncludeCandidates` 增加类引用扩展不动点 |
| `multi_file_compiler.zig` | `collectModuleClassRefs`：收集 `new_object` / `new_alloc` / `static_method_call` / `static_property_get/set` 与 TypeDef 的 parent/interfaces/traits |
| `multi_file_compiler.zig` | 可选文件（动态候选、静态依赖、类文件）诊断降级为 warning 并记入 `failed_files`，单个不支持的文件不阻断构建 |
| `multi_file_compiler.zig` | `astDirectLowerable`：可选文件入图前用 `NativeLinker.canLowerModule` 预检 AST-direct 完整降级能力，不通过则剔除 |
| `native_linker.zig` | 新增 `canLowerModule`：仅跑块行走（产物丢弃），状态机函数按 `generateFunction` 同一门控跳过 |
| `native_linker.zig` | `emitGuardedThenArm` 支持「elseif 假边 = 仅含 PHI 的合并块 → 外层共享延续」，并返回是否已发射 |
| `native_linker.zig` | 修复臂内嵌套 cond_br 乱序块（块下标 ≥ 臂范围 end）被空区间行走丢弃的问题 |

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

（待补：artisan 编译文件数、`Application` 实例化结果、`zig build test` / `test-aot` 回归）

## 6. 遗留

- walker 仍有若干嵌套控制流形态无法降级（如 `Symfony\Component\Clock\DatePoint::__construct`
  的 `if … elseif` + `&&` 门组合），本轮以「可选文件预检剔除」兜底；
- 被剔除文件涉及的类在运行期不可用，后续应按缺口逐个修复 walker 并纳入回归语料。
