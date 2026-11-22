# AOT-CODEGEN-022 函数级常量池（小整数/布尔值复用）

## 1. 高层摘要（TL;DR）

实现生成码层「基本块内常量池」：同一基本块内相同的小整数/布尔常量只构造一次，后续结果寄存器直接 `reg_N = reg_M;` 复用。IR 保持完全不变（不影响优化器与控制流），池在基本块入口复位以保证 SSA 支配关系安全。

实测（Laravel Application 切片，41 文件）：生成码 15,061,193 B → 15,057,835 B（**−3,358 B / −0.022%**），产物二进制不变。收益有限的原因是 IR 优化器（CSE/常量传播）已消除绝大多数重复常量：全量生成码中 `initInt`/`initBool` 仅 142/836 行，函数级重复仅 48 处。

曾尝试 IR 层函数级复用（共享 const 寄存器）以获取更大收益，但触发现有 AST-direct 块形缺口（`laravel_cloud` 的 `logical_merge_3` 未处理），已回退；最终采用零 IR 风险的生成码层方案。

## 2. 影响范围

| 范围 | 影响描述 |
|---|---|
| AOT 代码生成 | `.const_int` / `.const_bool` 发射路径 |
| IR / 优化器 | 完全不变 |
| 运行期语义 | 不变（立即量赋值，无引用计数变化） |
| 作用域约束 | 池仅在 AST-direct 基本块内与单基本块函数中启用；块入口复位 |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/native_linker.zig` | 新增 `const_int_regs` / `const_bool_regs` 池与 `const_pool_enabled` 开关；`resetSourceLocDedup` 同步复位常量池（基本块入口）；AST-direct 入口与单基本块 IR 路径启用池；`.const_int` / `.const_bool` 命中池时发射 `reg_N = reg_M;`（跳过 `initInt/initBool` 与 release） |

## 4. 可视化概览

```mermaid
flowchart TD
  A[const_int v] --> B{池启用且非 alloca?}
  B -->|否| C[原有 initInt 发射]
  B -->|是| D{本块已发射同值?}
  D -->|是| E[reg_N = reg_M]
  D -->|否| F[登记 v→reg_N 后 initInt]
```

## 5. 详细变更分析

### 5.1 为什么放在生成码层

- IR 层共享 const 寄存器会改变优化器可见的常量使用关系，实测导致 AST-direct 对 `logical_merge_3` 的行走缺口（编译失败）。生成码层不改 IR，块形/支配关系与原来逐块一致。
- 池在 `resetSourceLocDedup`（函数入口 + 每个基本块入口）清空，因此只会跨同一线性块内的指令复用，不存在"读到未执行分支寄存器"的风险。

### 5.2 规则细节

- 仅对非 alloca 的 `.const_int` / `.const_bool` 启用；alloca 槽位保留原赋值语义。
- 命中池时跳过原 `may-heap release`（立即量无堆引用）。
- `.const_float`（8 字节值）与 `.const_string`（已有静态字符串表）不纳入。

### 5.3 收益有限的原因（基准）

| 指标（Application 切片） | 数值 |
|---|---|
| `runtime.Value.initInt(` 行 | 142 |
| `runtime.Value.initBool(` 行 | 836 |
| 函数级重复常量 | 48 |
| 生成码变化 | −3,358 B（−0.022%） |

IR 优化器的 CSE/常量传播已经把同值常量折叠为少量寄存器，因此常量池能覆盖的重复面很小；当前生成码的大头是函数/寄存器样板与指令体，而不是常量构造。

## 6. 影响与风险评估

- **破坏式变更**：无。IR、优化器、错误集、运行期语义均不变。
- **性能**：生成期新增两次哈希查表（仅常量指令）；运行期指令数不变或更少。
- **风险点**：池按块复位，跨块相同常量仍各自构造（有意为之，换取支配安全）。
- **复测路径**：
  - `timeout 120 zig build`
  - `timeout 600 zig build test`
  - `timeout 600 zig build test-aot`
  - Application 切片输出 `app=Illuminate\Foundation\Application`、`answer=42`
  - Container/Support、`r19`、`p1_spl_autoload`、`p1_class_guard` 输出不变

## 7. 遗留问题

1. 常量池收益受限于 IR 已有的 CSE；若要进一步瘦身，应针对样板代码而非常量。
2. 跨基本块常量复用未做（需入口提升或支配分析），预计收益 < 1KB。
3. 函数级寄存器声明/清理样板仍是生成码主要占比。

## 8. 后续建议

| 优先级 | 事项 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 寄存器声明按实际使用裁剪 + 清理清单压缩 | 生成码体积 | 中 |
| P2 | try/catch 状态机样板压缩（块分发表/重复清理段） | 生成码体积 | 中高 |
| P2 | 字符串表未引用条目剔除与索引重映射 | 生成码体积/启动 | 中 |
| P2 | 按包/目录拆分 Zig 编译单元并行化 | 全量编译可行性 | 高 |
