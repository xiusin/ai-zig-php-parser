# AOT-CODEGEN-019 Laravel 静态类加载 P0 修复与最小切片验证

## 1. 高层摘要（TL;DR）

本轮针对 Laravel 静态全量类加载方案落地了 16 项 P0 编译链缺陷：多文件依赖解析悬垂指针、闭包/箭头函数作用域状态泄漏、64 类注册硬上限、多文件 `class_decl` 类型下标未重映射、包含文件入口 main 被抢占、多文件 parse error 静默、多文件匿名类/合成函数重名、AST-direct 嵌套 if / `&&` 右侧赋值 / 命名空间 trait 标识符、AST-direct 分支尾部 foreach 派发范围、短路逻辑合并块延续错位、短三元真值边中转块被优化器误删、命名空间函数导入与常量回退、引用实参 `initRef` 转发、include/require 静态闭环（表达式位置 + 顶层 return 值 + once 去重 + 条件执行）、以及 `array_unique`/`http_build_query`/`mb_split`/`getenv`/`putenv`/`iterator_to_array` 运行时行为覆盖。

验证结果：

- `zig build`、`zig build test`、`zig build test-aot` 全部通过（最终回归 exit 0）。
- Laravel `Container` 最小切片（5 个文件，多文件模式）整理为合法 PHP require 序后，AOT 与 PHP 8.5.8 逐字一致：`container=Illuminate\Container\Container`、`answer=42`。
- `Application::register` 最小复现 `r19_register_like.php` 由编译告警阻断变为编译运行输出 `done`（exit 0）。
- `Application` 全切片（31 类 + 9 个 Laravel autoload_files，共 41 个文件）编译运行成功：`app=Illuminate\Foundation\Application`、`answer=42`；`Undefined array key "LARAVEL_STORAGE_PATH"` 告警已消除（根因为短三元 `?:` 中转块被删，非 isset 通道）。
- Laravel `Collection/Str` 切片执行 `map/sort/values/implode`、`Str::studly`、`Str::camel`、`Arr::get(['a'=>['b'=>42]], 'a.b')` 均与 PHP 一致（`arr=42`）。
- include/require 探针与 PHP 逐字一致：顶层 `$config = require __DIR__ . '/value.php'`、函数内 `require` 取值、`if (false) { require ... }` 不执行、`include_once` 两次只执行一次。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT 多文件编译 | 依赖解析、入口选择、类型依赖排序、`class_decl` 登记、匿名类/合成函数编号与重定向 |
| AOT IR 生成 | 闭包/箭头函数独立作用域隔离、`use function` 导入表 |
| AOT IR 优化 | 短三元带 PHI 真值边中转块保留 |
| AOT include/require | 表达式位置解析、静态路径解析、文件单元调用、顶层 return 值、once 去重、条件执行 |
| AOT Zig 代码生成 | 类注册上限、trait 标识符/字符串转义、AST-direct 控制流/异常状态/循环派发范围、命名空间常量回退、引用实参 `initRef` 转发 |
| AOT 运行时 | `array_unique` flags、`http_build_query` 四参、`mb_split`、`getenv`/`putenv`、`iterator_to_array`（IteratorAggregate） |
| PHP 解析器 | 一元符/二元右操作数位置的赋值再关联 |
| 非 AOT 路径 | 未改动解释器执行语义；仅共享 parser 接受更多合法 PHP 语法 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/dependency_resolver.zig` | 递归 `processFile` 前重新 `getPtr`，消除哈希表扩容导致的悬垂 `value_ptr`；8/12/16 文件不再崩溃 |
| `src/aot/ir_generator.zig` | 新增 `NestedFunctionScope`，闭包/箭头函数隔离并回填 `entry_allocas`、`var_usage`、`ref_vars`、`reference_params`、`static_vars`、`goto_labels`、`pending_gotos`、`loop_stack`、`maybe_*`；补 `syncStaticVars`；新增 `namespace_function_imports` 表支持 `use function`；`anon_class_id_base` 按文件分片匿名类编号；新增 `generateIncludeExpr`（静态路径折叠、单元占位调用、动态路径 warning）、多文件模式开关；顶层显式 `return;` 落 null 值返回（与隐式落尾区分） |
| `src/aot/compiler.zig` | `CompileOptions` 新增 `anon_class_id_base` 并下发 IRGenerator |
| `src/aot/native_linker.zig` | 类注册 64 上限改动态列表；AST-direct 嵌套 if 通用回退；`current_exception_handler` 在 AST-direct 入口清零；if-without-else 返回标志修正；分支尾部 foreach/for/while 派发改用全函数范围；`||`/`&&` 的 `logical_merge_` 合并块终止符延后到 if/else 闭合后发射；trait 标识符替换非法字符并转义完整名；引用实参按源形态生成 `initRef(reg)`/`initRef(reg.*)`/`initRef(&reg.*)`；全局常量读取补命名空间 base 回退；`array_unique`/`http_build_query`/`mb_split`/`getenv` 内建参数登记并新增 `putenv` |
| `src/aot/multi_file_compiler.zig` | 非 Deprecated parse error 传播；`class_decl` 类型下标按文件起始偏移重映射；入口 main 只取根文件，其他文件 main 改名 `__aot_file_main_N`；`__arrow_`/`__closure_`/`__propdefault_` 跨文件重名改名并同步重定向 `TypeDef.properties[].default_func`、`constants[].default_func`、`methods[].param_default_funcs`、`Function.params[].default_func`；新增 `linkIncludeUnits`：include 占位调用按规范化路径改写为文件单元/once 包装、隐式落尾补 `int(1)`、仅对无真实调用点的单元保留启动期兜底执行 |
| `src/aot/optimizer.zig` | `tryRemoveTrampolineBlock` 对 `ternary_then_` 且目标含 PHI 的空中转块保留不删（短三元真值边锚点） |
| `src/aot/runtime_lib_template.zig` | `php_array_unique` 支持 flags（0/1/2）；`php_http_build_query` 支持 numeric_prefix/arg_separator/encoding_type；新增 `php_mb_split`、`php_putenv`；`php_iterator_to_array` 改用 `php_array_iter_*` 支持 IteratorAggregate；新增 `php_include_dynamic_unsupported`（动态路径运行到此处抛 Error） |
| `src/compiler/parser.zig` | `!$x = f()`、`-$x = 5` 下沉赋值；`$a && $b = 3` 等二元/三元右操作数赋值再关联；include/require 支持表达式位置（`parseIncludeExpr` 不吞分号） |

## 4. 可视化概览

### Code & Logic Map

```mermaid
flowchart TD
  A[PHP 入口 script] --> B[MultiFileCompiler 依赖解析]
  B --> C[逐文件 Parse + IR]
  C --> D[类型依赖拓扑排序]
  D --> E[合并 IR: 类型下标重映射]
  E --> F[根文件 __main__ 保留入口]
  E --> G[非根文件 __main__ 改名 __aot_file_main_N]
  F --> H[入口前置调用所有 file main]
  H --> I[registerAllClasses 启动期类登记]
  I --> J[入口业务逻辑]
```

```mermaid
sequenceDiagram
  participant U as User
  participant AOT as MultiFileCompiler
  participant IR as IRGenerator
  participant NL as NativeLinker
  U->>AOT: compile(slice.php)
  AOT->>AOT: resolveFile + parse error check
  AOT->>IR: per-file IR
  AOT->>AOT: orderFilesByTypeDependencies
  AOT->>AOT: merge + class_decl remap
  AOT->>NL: generateZigCode(merged)
  NL->>NL: 64 cap removed / AST-direct fixes
  NL-->>U: aot_compile_slice
```

## 5. 详细变更分析

### 5.1 多文件依赖解析

- 根因：`resolveFile -> processFile` 持有 `StringHashMap.getOrPut` 的 `value_ptr`，递归插入新文件触发扩容后继续写入。
- 修复：所有跨递归写入前重新 `self.files.getPtr(file_path)`；`in_progress/processed/source/includes/dependencies` 均按新指针写入。

### 5.2 闭包/箭头函数作用域

- 根因：`generateClosure`/`generateArrowFunction` 只隔离了 `var_registers/try_stack`，`entry_allocas` 等仍写父函数，导致寄存器编号冲突后被声明成 `*Value`。
- 修复：统一 `enterNestedFunctionScope/exitNestedFunctionScope`，退出时 `flushEntryAllocas` 并登记闭包自身 `global_vars`。

### 5.3 类注册扩容

- 根因：`generateClassRegistration` 使用 `[64]` 固定数组，第 65 个类起静默丢弃。
- 修复：改用 `ArrayListUnmanaged`，`emitClassLinkBody` 接收切片。合成 70 类探针由 `C64=no/C69=no` 变为全部 `yes`。

### 5.4 多文件入口与文件 main

- 根因：合并时按“首个非空 __main__”选入口，包含文件的 `class_decl` 使 main 非空，真正入口被丢弃。
- 修复：根文件 main 保留为入口；非根 main 改名并在入口前顺序调用；调用顺序按跨文件类型依赖拓扑排序，保证接口/trait 先于实现类登记。

### 5.5 AST-direct 控制流

- 根因 1：嵌套 if 的 then/else 块乱序排在 merge 之后，线性行走够不到。
- 根因 2：AST-direct 未清空上函数泄漏的 `current_exception_handler`，无 try 函数误发 `current_block = N; continue;`。
- 根因 3：if-without-else 的 merge 被当作真实 else，then 的 return 标志泄漏。
- 修复：补嵌套 if 通用回退；AST-direct 入口保存并清零异常处理器；`has_real_else` 判据修正。

### 5.6 解析器赋值再关联

- `parseUnary` 先吸收赋值目标（如 `$x`），中缀 `=` 看到 `unary_expr`/`binary_expr` 时报 write-context 错误。
- 修复：`unwrapUnaryAssignmentTarget` + `appendAssignmentAtRightmost`，把 `=` 下沉到最右可赋值叶子并重建表达式树。

### 5.7 运行时内建补齐

- `array_unique($arr, $flags)`：支持 0/1/2 比较模式。
- `http_build_query($data, $numeric_prefix, $arg_separator, $encoding_type)`：支持分隔符、数字前缀、RFC1738/RFC3986 空格编码。
- `mb_split($pattern, $string, $limit)`：补 `/.../u` 分隔符后转交 `php_preg_split`。
- `getenv($name, $local_only)` / `putenv($assignment)`：补全可选参与环境变量读写（`setenv`/`unsetenv`）。
- `iterator_to_array`：改走 `php_array_iter_init/valid/key/value/next/free`，支持 IteratorAggregate。

### 5.8 AST-direct 分支尾部循环派发范围（`foreach_cond_8`）

- 根因：`if (A) { foreach ... }` 形态下，then 臂的 merge 块常排在 foreach 头之前，arm-tail 派发传入的 `end_idx` 只是外层 if 臂范围（r19 中为 10），小于循环头块下标（12）；`generateForeachFromLabels` 在 `[13, 10)` 区间找不到 cleanup 块而提前返回，循环体被静默丢弃。
- 修复：AST-direct 派发 foreach/for/while 时统一使用 `func.blocks.items.len` 作为搜索上界（块编号在合并后单调，循环生成器本就在全函数范围查找 body/cleanup/exit）。
- 验证：`r19_register_like.php` 编译运行输出 `done`；Application 全切片通过。

```mermaid
flowchart LR
  A[if 臂 handler end_idx=10] --> B{派发循环}
  B -->|修复前 上界=10| C[搜索区间 13..10 为空]
  C --> D[cleanup 未找到 → 提前返回]
  D --> E[循环体丢弃 → foreach_cond_8]
  B -->|修复后 上界=blocks.len| F[搜索区间 13..N]
  F --> G[命中 body/cleanup/exit]
  G --> H[正常生成循环]
```

### 5.9 跨文件命名空间与合成符号

- `use function`：IRGenerator 新增 `namespace_function_imports`（仅 `use_type == 1` 登记），`generateFunctionCall` 在剥离命名空间前缀**之后**查表还原完全限定名；顺序错误会导致查表落空。
- 命名空间常量回退：`getGlobalVar`/`getGlobalVarNoWarn`/`globalVarIsDefined` 在未命中时按最后一个 `\` 取 base 名再查（`Illuminate\Filesystem\DIRECTORY_SEPARATOR` 等）。
- 匿名类编号：每文件以 `anon_class_id_base = file_idx * 100_000` 分片，消除跨文件 `anonymous_class_0` 重名。
- 合成函数重名：`__propdefault_*` 纳入改名集合，并同步重定向 `TypeDef.properties[].default_func`、`constants[].default_func`、`methods[].param_default_funcs`、`Function.params[].default_func`；只改名不重定向会留下指向已释放旧名的 `__fn_<GARBAGE>`。

### 5.10 引用实参转发

- 根因：`writeValueArgsArrayWithRefsOffset` 对引用实参一律 `initRef(&reg_N)`，但源寄存器经 `current_load_to_alloca`/`current_store_ptr_value` 回溯后可能是 `Value`、`*Value` 或 `**Value`。
- 修复：按回溯形态分别生成 `initRef(reg_N)`（源为 Zig 指针）/ `initRef(reg_N.*)`（源为 Value）/ `initRef(&reg_N.*)`（源为值槽）。

### 5.11 全局常量与内建表登记

- 内建表补充 `getenv` 2 参/`putenv` 1 参、`mb_split` 3 参默认 -1、`array_unique` 2 参默认 0、`http_build_query` 4 参默认 `null,null,1`，避免固定 arity 调用报 `expected N argument(s)`。

### 5.12 短三元 `?:` 真值边锚点保留

- 现象：`Application::storagePath` 的 `$this->storagePath ?: $_ENV['LARAVEL_STORAGE_PATH']` 返回空串，并误报 `Undefined array key "LARAVEL_STORAGE_PATH"`；`if (isset($_ENV[...]))` 分支被错误执行。
- 根因：IR 生成短三元时创建 `ternary_then_` 块（仅 `br merge`、零指令），优化器 `tryRemoveTrampolineBlock` 将其删除并把前驱改道到 merge，形成 `cond_br` 真边直落 merge（then==merge）的 elvis 形态；AST-direct 的臂尾 `.cond_br` 派发（嵌套 cond_br 与 `if_merge_` 两种）未处理该形态，把 merge 的无守卫 `ret` 直接内联进臂，条件判断与 else 臂整体丢失，merge PHI 未物化 ⇒ 寄存器为 null。
- 修复：`tryRemoveTrampolineBlock` 对 `ternary_then_` 且目标块含 PHI 的中转块保留不删；无 PHI 的纯跳转仍移除。三元回到标准「then/else/merge」三块形态，既有生成器路径可正确发射守卫与 PHI。
- 验证：`r24_isset_method`、`r26_isset_branch` 输出与 PHP 逐字一致；Application 全切片告警消失，输出 `app=...`、`answer=42`；`r27_if_return`/`r28_ternary_shapes` 回归不变。

### 5.13 短路逻辑合并块延续错位（`Arr::get` 返回空）

- 现象：`Arr::get(['a' => ['b' => 42]], 'a.b')` 返回 null；定位到 `Arr::exists` 恒返回 null。
- 根因：`Arr::exists` 在 `is_float($key) || is_null($key)` 之后执行 `array_key_exists($key, $array)`。IR 中 `||` 为 `cond_br(A, logical_merge, logical_rhs)` + merge 块 PHI + `cond_br(merge, if_then, if_merge)`。AST-direct 的 `if_merge_ + cond_br` 处理器把 `logical_merge_` 当作 then 臂，把其**终止符（即 `if (merge) { body }`）**连同后续 `array_key_exists`/`ret` 一起发射进 `A` 为真的分支：`A` 为假时求值 `B` 后直接落到函数尾 `return initNull`，键检查与返回整体丢失。
- 修复：`logical_merge_` 块的终止符是两条边汇合后的公共延续，不属于 then 臂。处理器只物化 then 边 PHI，块保持未处理，交外层行走在 if/else 闭合后按正确缩进发射；同时跳过 `[nti+1, then_end)` 的臂内子行走，避免把延续块提前吞入臂内。
- 验证：`r33_exists_single`（带前置 `instanceof` 返回链的静态方法）输出 `bool(true)/bool(true)`；`r29_arr_get` 与 PHP 逐字一致（`get=42`）；Support 切片输出 `arr=42`；`zig build test`、`zig build test-aot` 通过。

### 5.14 include/require 静态闭环

- 缺口：解析器只支持语句位置 `require 'f.php';`，`$x = require __DIR__.'/f.php';` 直接 parse error；IR 完全忽略 include 节点；多文件编译器把所有被 include 文件的顶层**无条件**在入口前预执行（条件 include 也执行、返回值丢失、once 语义缺失）。
- 解析器：新增 `parseIncludeExpr`（不吞分号），语句位由 `parseInclude` 包装调用；前缀表达式接入 `k_require/k_require_once/k_include/k_include_once`。
- IR：`generateIncludeExpr` 编译期折叠路径（字符串字面量、`__DIR__`/`__FILE__`、`. ` 拼接），生成占位单元调用 `__aot_inc_<abs>` / `__aot_inc_once_<abs>`；动态路径（`require $path`）编译期 warning + 运行时 `php_include_dynamic_unsupported` 抛 Error（不阻断含此类代码的类文件编译）。
- 多文件：`linkIncludeUnits` 按 `realPathFile` 规范化路径把占位调用改写为 `__aot_file_main_N`；`*_once` 改写为合成的 `__aot_file_once_N` 包装（全局标志去重，已包含返回 true）；文件单元隐式落尾 `ret` 补 `int(1)`（顶层显式 `return;` 在 IR 阶段落 null 值返回以区分）；仅对**没有真实调用点**的单元保留启动期兜底执行（文本扫描收录的注释/字符串伪 include）。
- 验证：include 探针（顶层/函数内取值、条件不执行、once 去重）与 PHP 逐字一致；Container/Support/Application 切片按**合法 PHP require 序**整理后 AOT 与 PHP 基线一致；`zig build test`、`zig build test-aot` 通过。

## 6. 影响与风险评估

- **破坏式变更**：无 ABI/公开接口变更；多文件编译行为由“入口前无条件预执行所有文件单元”改为“按 include 调用点的代码位置/条件执行 + 无调用点单元兜底预执行”，与 PHP `require` 语义对齐；原先依赖错误 require 顺序的探测脚本需整理为合法 PHP 顺序（PHP 本身也会 Fatal）。
- **性能**：类注册上限移除后，大项目启动期注册量线性增长；`foreach`/`for`/`while` 派发搜索范围从臂范围扩到全函数，仅影响生成期查块，运行时零开销；全量 vendor 仍受编译时长/生成码体积限制。
- **语义风险**：循环派发改全函数范围后，若同函数存在多个同形循环，生成器以块内指令形态定位 body/cleanup/exit，不以范围截断去重（已由 `r19` 与既有循环用例回归覆盖）；短三元保留空中转块仅影响生成期块形态（IR 多一个零指令块，运行时无额外分支）；`logical_merge_` 延后发射改变所有 `||`/`&&` 短路且后续有语句的代码结构，已由 `r29`/`r31`/`r33` 与全量 `test-aot` 覆盖；include 静态闭环只支持编译期可解析路径，动态路径运行到该行即抛 Error（已在全量切片中记录 warning）；被包含文件的局部变量作用域继承未实现（文件单元为独立函数，仅共享全局表）；条件类/重复类依赖文件 main 顺序；trait 标识符清洗在极端命名下可能碰撞（低概率）。
- **复测路径**：
  - `timeout 300 zig build`
  - `timeout 600 zig build test`
  - `timeout 600 zig build test-aot`
  - `aot_compile_r19_register_like` 输出 `done`
  - `aot_compile_r24_isset_method` 输出 `path=/base/storage`、`path2=/base/storage/app`
  - include 探针输出两段 `array(1){["k"]=>string(1) "v"}` 与 `done`
  - `aot_compile_slice_container` 对照 PHP 输出
  - `aot_compile_slice_support` 输出 `collection=2,4,6`、`studly=HelloWorld`、`arr=42`、`camel=fooBar`
  - `aot_compile_slice_app_full` 输出 `app=Illuminate\Foundation\Application`、`answer=42`，无告警

## 7. 遗留问题

1. `spl_autoload_register` 仍缺失，Composer autoload 直接调用会 Fatal（受宪法 spl 排除约束，需授权最小兼容层）。
2. 全量 3908 类编译的生成码约 2GB/数千万行，单进程编译不可行，需分单元并行。
3. include 动态路径（`require $path`）运行到该行抛 Error；被包含文件的局部变量作用域继承未实现（仅共享全局表）。
4. 文件单元按调用点执行后，类声明可用性严格依赖 require 顺序（与 PHP 一致）；依赖“启动期全量预执行”的旧脚本需整理为合法 require 序。

## 8. 后续建议

| 优先级 | 事项 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | 最小 `spl_autoload_register/unregister` 兼容层（需宪法授权） | Composer 启动 | 低 |
| P1 | 类级 lazy 注册表 + 条件类 guard 执行 | 全量类加载 | 高 |
| P2 | include 作用域继承（文件单元读写当前局部变量） | 配置/路由闭包内 require | 中高 |
| P2 | 按包/目录拆分 Zig 编译单元并行化 | 全量编译可行性 | 高 |
| P2 | 生成码瘦身（sourceLocation/字符串表/常量去重） | 编译时长与体积 | 中高 |
