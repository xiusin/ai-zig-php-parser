# AOT-CODEGEN-020 P1：spl_autoload 最小兼容层与类注册语义核验

## 1. 高层摘要（TL;DR）

本轮按老铁明确授权（解除宪法第七节对 spl 的排除）实现 `spl_autoload_*` 最小兼容层：注册/注销/查询/手动触发四个调用面，以及 `class_exists`/`interface_exists`/`trait_exists`/`enum_exists` 未命中时的自动加载触发。回调身份比较覆盖 Closure/字符串/数组/`__invoke` 对象。

P1-B「类级 lazy 注册表 + 条件类 guard」经探针核验：现有 `early_bind` + 声明点 `.class_decl` 延迟机制已与 PHP 8.5.8 语义一致（声明前 `class_exists(..., false)`、条件类、函数内条件类 guard、重复声明 Fatal 及报错行号全部逐字一致），**未做无依据改造**（lazy 化早绑定类会破坏 PHP 可观测的编译期早绑定语义）。

验证：`zig build test`、`zig build test-aot` exit 0；Container/Support 切片输出不变。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT 运行时 | 新增 autoload 回调表与触发链；四个 `*_exists` 增加 autoload 分支 |
| AOT 内建表 | 新增 4 个 spl_autoload 内建映射与可选参数缺省 |
| 类注册语义 | 仅核验，无代码改动（现有 early_bind / 声明点延迟 / redeclare Fatal 保持原样） |
| 非 AOT 路径 | 未改动 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | 新增 `spl_autoload_callbacks` 注册表与 `triggerSplAutoload`（防重入、快照调用、命中即停）；`php_spl_autoload_register`（支持 prepend、无参明确抛 Error）、`php_spl_autoload_unregister`（`callableIdentical` 身份比较）、`php_spl_autoload_functions`、`php_spl_autoload_call`；`php_class_exists`/`php_interface_exists`/`php_trait_exists`/`php_enum_exists` 未命中且 autoload=true 时触发回调链 |
| `src/aot/native_linker.zig` | 内建表登记 `spl_autoload_register`（3 参，默认 `null,true,false`）、`spl_autoload_unregister`、`spl_autoload_functions`、`spl_autoload_call` |

## 4. 可视化概览

```mermaid
flowchart TD
  A[class_exists(name, autoload=true)] --> B{findClass 命中?}
  B -->|是| C[返回 true]
  B -->|否| D{已注册 autoload 回调?}
  D -->|否| E[返回 false]
  D -->|是| F[triggerSplAutoload]
  F --> G[按注册顺序逐个调用回调]
  G --> H{findClass 命中?}
  H -->|是| I[停止并返回 true]
  H -->|否| G
  G -->|全部结束| J[返回 false]
```

```mermaid
sequenceDiagram
  participant P as PHP 代码
  participant R as runtime
  participant L as 用户回调
  P->>R: spl_autoload_register($loader)
  R-->>P: true
  P->>R: class_exists('X')
  R->>R: findClass('X') 未命中
  R->>L: $loader('X')
  L-->>R: 返回
  R-->>P: false
  P->>R: spl_autoload_unregister($loader)
  R-->>P: true
```

## 5. 详细变更分析

### 5.1 autoload 注册表

- 回调以 `Value` 持有（注册 retain、注销 release），`spl_autoload_functions()` 返回副本数组（逐项 retain，键为连续整数）。
- `triggerSplAutoload` 使用快照数组，回调内注册/注销不会使迭代悬垂；`spl_autoload_running` 防重入（回调内 `class_exists` 不再递归触发）。
- 回调抛错按 `!Value` 传播；命中类后立即停止（与 PHP 链式停止一致）。

### 5.2 回调身份比较

- `callableIdentical`：Closure 比闭包指针、字符串比字节、对象比指针、数组走 `php_identical` 深比较；修复了 `php_identical` 不识别 Closure 导致 `spl_autoload_unregister` 恒 false 的问题。

### 5.3 `*_exists` 触发

- 四个函数在 `findClass` 未命中且 `autoload` 为真时调用 `triggerSplAutoload`，随后复查并返回对应类型判定（类/接口/trait/enum）。

### 5.4 P1-B 核验结论

- 探针 `p1_class_guard`：`class_exists('Tail', false)` 声明前 true、`if (false)` 内类不存在、`if (true)` 内类存在、`if (!class_exists(...)) { class ... }` 与函数内 guard 全部与 PHP 一致。
- 探针 `p1_dup_cond` / `p1_dup_top`：重复声明 Fatal 文案、先前声明行号、当前行号与 PHP 逐字一致（既有 `registerClassRedeclare` / CI 查重路径）。
- 结论：不引入 lazy 注册表。早绑定类必须在声明前可观测（PHP 编译期早绑定），延迟类已按声明点执行，继续 lazy 化会引入语义回归。

## 6. 影响与风险评估

- **破坏式变更**：无。未注册 autoload 时 `*_exists` 行为与原先完全一致。
- **性能**：`triggerSplAutoload` 仅在未命中且注册表非空时进入；快照分配与回调调用成本只发生在真实 autoload 场景。
- **语义风险**：AOT 类表为静态产物，回调无法真正新增未编译类；回调内动态 `require $path` 会得到 AOT 明确的不支持错误。无参 `spl_autoload_register()` 明确抛 Error（不静默）。
- **复测路径**：
  - `timeout 120 zig build`
  - `timeout 600 zig build test`
  - `timeout 600 zig build test-aot`
  - `p1_spl_autoload` 探针与 PHP 逐字一致
  - `p1_class_guard` / `p1_dup_cond` / `p1_dup_top` 与 PHP 一致
  - Container/Support 切片输出不变

## 7. 遗留问题

1. AOT 无解释器，autoload 回调无法加载未编译类；`new X`（未编译类）不经过 autoload 链，直接抛 Class not found。
2. 无参 `spl_autoload_register()` 抛 Error（PHP 的默认 `spl_autoload()` 依赖 include_path 动态载入）。
3. 全量 3908 类编译的生成码体积与编译时长仍未解决（需分单元并行）。
4. `spl_autoload_extensions` / `spl_autoload` 等其余 spl 面维持不实现。

## 8. 后续建议

| 优先级 | 事项 | 影响面 | 落地成本 |
|---|---|---|---|
| P1 | `new X`/静态调用未编译类时接入 autoload 链（命中编译期类表则注册） | 框架启动兼容 | 中 |
| P2 | 按包/目录拆分 Zig 编译单元并行化 | 全量编译可行性 | 高 |
| P2 | 生成码瘦身（sourceLocation/字符串表/常量去重） | 编译时长与体积 | 中高 |
| P2 | autoload 回调链缓存（按类名记录已尝试，避免重复链式调用） | 启动性能 | 低 |
