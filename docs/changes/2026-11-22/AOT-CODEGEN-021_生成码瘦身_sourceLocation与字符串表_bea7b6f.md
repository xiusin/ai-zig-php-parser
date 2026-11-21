# AOT-CODEGEN-021 生成码瘦身：sourceLocation 与字符串表优化

## 1. 高层摘要（TL;DR）

针对 AOT 生成码体积，落地两项改造：

1. **sourceLocation 优化**：源文件路径改为文件级 `__aot_src_files` 池（调用点只传下标）；同一基本块内连续相同 `(file,line)` 的 `setSourceLocation` 调用与 `// file:line` 注释一并去重；注释中路径压缩为 `src{池下标}:行号`。
2. **字符串表跨文件内容去重**：多文件合并阶段按内容复用首个新下标，重复字符串（路径/标识符/文案）只保留一份，启动期静态字符串池的 `PHPString.init` 次数同步下降。

基准（Laravel Application 切片，41 文件）：

| 指标 | 优化前 | 优化后 | 变化 |
|---|---|---|---|
| 生成码 `main.zig` | 16,781,551 B | 15,061,193 B | **−10.25%** |
| 产物二进制 | 9,058,088 B | 8,680,520 B | **−4.17%** |
| `setSourceLocation` 调用 | 11,682 | 3,005 | **−74.3%** |
| 位置调用 + 注释字节 | 1,975,621 B | 232,244 B | **−88.2%** |
| 字符串表条目 | 3,007 | 1,928（全唯一） | **−35.9%** |

功能输出不变：`app=Illuminate\Foundation\Application`、`answer=42`；`zig build test`、`zig build test-aot` exit 0。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT 代码生成 | 源码位置发射路径、生成码注释格式 |
| AOT 多文件合并 | 字符串表合并策略（内容去重） |
| 运行期行为 | 不变（仅减少重复的位置写入与字符串池初始化） |
| 栈追踪行号 | 块内连续重复位置不再重复写入；跨块/函数边界仍复位后重发（行号信息保留） |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | 新增 `source_file_list`/`source_file_ids` 路径池与 `emitSourceLocation`（池索引 + 连续位置去重）、`resetSourceLocDedup`（函数入口/基本块入口复位）；4 个位置发射点统一走 helper；生成码注释改为 `// src{池下标}:{行号}` |
| `src/aot/multi_file_compiler.zig` | `mergeModules` 字符串表合并增加 `string_content_index`，重复内容复用首个新下标 |

## 4. 可视化概览

```mermaid
flowchart TD
  A[IR 指令] --> B[generateInstructionSimple]
  B --> C{与上次位置相同?}
  C -->|是| D[跳过注释与 setSourceLocation]
  C -->|否| E[注释: src{池下标}:行号]
  E --> F[setSourceLocation __aot_src_files[i], line]
  F --> G[指令体]
```

```mermaid
sequenceDiagram
  participant M as mergeModules
  participant T as merged.string_table
  M->>M: 读取源文件字符串 str
  M->>M: string_content_index.get(str)
  alt 已存在
    M->>T: 复用已有新下标
  else 首次出现
    M->>T: append(str) 并登记内容索引
  end
```

## 5. 详细变更分析

### 5.1 路径池

- `generateZigCode` 生成函数前扫描全部指令的 `location.file`，构建唯一路径列表并发射 `const __aot_src_files = [_][]const u8{...}`（含 `// [i] path` 映射注释）。
- 位置调用从 `runtime.setSourceLocation("/very/long/path.php", 123)` 变为 `runtime.setSourceLocation(__aot_src_files[3], 123)`。
- 路径池仅包含指令实际引用的文件（本切片 48 个），避免无谓条目。

### 5.2 连续位置去重

- `resetSourceLocDedup` 在函数入口与 `generateLabelDrivenBlockRange` 每个基本块入口复位。
- 块内线性路径上连续相同 `(file,line)` 的注释+调用整体跳过；跨块/跨函数重新发射，保证任意控制流路径上的位置状态不依赖未执行分支。
- 4 个发射点（通用指令、`mod` Deprecated 路径、未定义函数直调、switch case）统一走 `emitSourceLocation`，行为一致。

### 5.3 字符串表去重

- 合并时以字符串内容为键：首次出现 append 并登记新下标，重复出现复用该下标；所有 `const_string` 指令的索引重映射不受影响。
- 去重后 41 文件切片字符串表 3,007 → 1,928 项且全部唯一，启动期静态字符串池分配次数同比下降。

## 6. 影响与风险评估

- **破坏式变更**：无。位置写进去重仅减少重复设置，最终 runtime 位置与原先在每条线性路径上等价。
- **性能**：生成期新增一次 O(指令数) 路径扫描与哈希查表；运行期位置写入次数下降 74%，字符串池初始化次数下降 36%。
- **风险点**：生成码注释从完整路径变为 `src{下标}:行号`，需对照文件头 `__aot_src_files` 映射阅读（仅影响生成码可读性）。
- **复测路径**：
  - `timeout 120 zig build`
  - `timeout 600 zig build test`
  - `timeout 600 zig build test-aot`
  - Application 切片输出 `app=Illuminate\Foundation\Application`、`answer=42`
  - Container/Support 切片输出不变

## 7. 遗留问题

1. 字符串表仅做内容去重，未剔除"未被任何 `const_string` 引用"的条目（需安全的全量索引重映射）。
2. 常量指令（`const_int`/`const_bool`/`const_float`）仍是逐条寄存器赋值，未做函数级常量池。
3. 全量 3908 类编译体积仍大，需分单元并行与生成码进一步瘦身。

## 8. 后续建议

| 优先级 | 事项 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 字符串表引用计数 + 未引用条目剔除与索引重映射 | 生成码体积/启动 | 中 |
| P2 | 函数级常量池（小整数/布尔/null 复用寄存器） | 生成码体积 | 中 |
| P2 | 按包/目录拆分 Zig 编译单元并行化 | 全量编译可行性 | 高 |
| P2 | sourceLocation 按构建模式可裁剪（release 无栈帧需求时） | 生成码体积 | 低 |
