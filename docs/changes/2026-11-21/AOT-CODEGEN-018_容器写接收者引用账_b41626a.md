# 容器写「接收者 / 新建容器」引用账（AOT-CODEGEN-018）

**提交**: `b41626a`（fix(runtime): 容器写接收者/新建容器的引用账）
**日期**: 2026-11-21
**范围**: `runtime_lib_template.zig`（5 个属性数组写族 + 借用读取修正）+
`native_linker.zig`（releaseDeadOperands 接收者登记）+ 新增 A18 探针；无 ABI 变更

---

## 1. 高层摘要（TL;DR）

- 承接 D-4 / AOT-CODEGEN-016/017 的 P2：属性数组写族的**新建容器**与写操作的
  **接收者临时引用**未归还，导致容器及其内部对象常驻到帧尾/程序结束。
- 取证两条线：
  - 容器面（S1~S5）：动态属性单键 set / push / push_key / key2 set、已声明数组 key2，
    AOT 在宿主 `unset` 后**全不析构**（PHP 全部析构）。
  - 宿主面（D1~D5）：只要发生过属性写，宿主对象析构**滞后到程序结束**（D1 无属性则正常）。
- 修复四处：
  1. `getPropertyDirect` 内部 retain 未归还 ⇒ 改用 `properties.get` 借用读取；
  2. 新建属性数组/子数组存入容器后归还本地引用；
  3. `releaseDeadOperands` 登记写接收者（array/object/obj 实参）；
  4. 删除 `arr.get` 借用拷贝上的多余 release。
- 读数：单测 rc=0、未初始化读 13/13、冒烟 24/24、面板 55/55、720 语料 67/0/1 零漂移。

## 2. 影响范围

| 维度 | 影响 | 说明 |
|---|---|---|
| 属性数组写（set/push/push_key/set_key2/push_key2） | 容器及其元素随宿主释放 | S1~S5 对齐 PHP |
| 宿主对象 `unset` | 立即析构（不再滞后到帧尾） | D2/D3/D5 对齐 PHP |
| `array_set` / `array_push` / `array_set_nested` | 接收者临时引用判死即释放 | 覆盖 `$a[...] = ...` 的 load/getGlobal 临时 |
| `property_set` | object 接收者临时引用判死即释放 | 覆盖 `$h->p = ...` |
| 普通数组变量 | 不变（对照 D4/S7 仍正确） | alloca 接收者被释放循环跳过 |
| 运行期性能 | 略优 | 每次属性数组写少一次 retain 泄漏；接收者多一次判死释放 |
| 720 语料 | 零漂移 | 67 PASS / 0 FAIL / 1 SKIP |

## 3. 核心变更

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | 新增 `releaseCreatedPropertyArray`；5 个写族 `properties.get` 借用读取 + 新建容器归还；删除借用上的多余 release |
| `src/aot/native_linker.zig` | `releaseDeadOperands`：`array_set`/`array_set_nested`/`array_push` 登记 array；`property_set` 登记 object；属性数组写族 `.call` 登记 `args[0]` |
| `aot018_container_receiver_rc.php`（新） | 8 断言（宿主即时析构 + 容器元素随容器析构 + 对照形态） |
| `scripts/run_co_panel.sh` / `Makefile` / `aot-ci.yml` | 面板 55 枚、冒烟 24 枚 |
| `docs/known-issues/AOT-CODEGEN-018-...md`（新） | 取证矩阵、根因、修复与读数 |

## 4. 可视化概览（Code & Logic Map）

### 4.1 引用账（属性数组新建）

```mermaid
flowchart LR
    subgraph Before["修复前"]
        A1["PHPArray.init rc=1"] --> A2["setProperty retain ⇒ 2"]
        A2 --> A3["本地未归还（getPropertyDirect 另 +1）"]
        A3 --> A4["宿主 unset ⇒ 数组 rc→1 永不释放"]
    end
    subgraph After["修复后"]
        B1["PHPArray.init rc=1"] --> B2["setProperty retain ⇒ 2"]
        B2 --> B3["属性表同指针 ⇒ 归还本地 ⇒ 1"]
        B3 --> B4["宿主 unset ⇒ 数组 rc=0 ⇒ 元素析构"]
    end
```

### 4.2 分层与变更点

```mermaid
flowchart TB
    subgraph Runtime["运行时（runtime_lib_template.zig）"]
        R1["properties.get（借用）"] --> R2["新建属性数组"]
        R2 --> R3["setProperty retain"]
        R3 --> R4["releaseCreatedPropertyArray 归还"]
        R5["子数组/二级子数组"] --> R6["arr.set retain 后归还本地"]
    end
    subgraph Emit["发射器（native_linker.zig）"]
        E1["releaseDeadOperands"] --> E2["array_set/push/nested：array"]
        E1 --> E3["property_set：object"]
        E1 --> E4["属性数组写族 .call：obj 实参"]
    end
    E2 --> R2
    E3 --> R2
    E4 --> R2
```

### 4.3 执行时序（`$h->arr['k'] = new X; unset($h)`）

```mermaid
sequenceDiagram
    participant PHP as PHP 源码
    participant RT as AOT 运行时
    PHP->>RT: php_property_array_set_with_obj($h, "arr", "k", X)
    RT->>RT: properties.get 借用（无 retain）
    RT->>RT: 新建数组 rc=1 → setProperty retain ⇒ 2
    RT->>RT: 属性表同指针 ⇒ 归还本地 ⇒ 1
    RT->>RT: arr.set(X) retain ⇒ X rc=1
    PHP->>RT: unset($h)（对象接收者临时引用已在语句末释放）
    RT->>RT: $h rc=0 ⇒ deinit ⇒ 属性数组 release ⇒ 0
    RT-->>PHP: X __destruct（PHP 同时机）
```

## 5. 详细变更分析

| 层 | 位置 | 变更描述 |
|---|---|---|
| 运行时-属性写族 | `php_property_array_set_with_obj` 等 5 个 | 借用读取 + 新建容器归还 + 删除用错的 release |
| 运行时-辅助 | `releaseCreatedPropertyArray` | 仅当属性表持有同一数组指针时归还（`__set` 未存储则保留） |
| 发射器 | `releaseDeadOperands` | 四类接收者登记；alloca/`$this`/ref_ptr/ref-param 自动跳过 |
| 测试 | `aot018_container_receiver_rc.php` | 8 断言，AOT 独占；PHP 侧同脚本可跑（动态属性 Deprecated 属 PHP 告警） |
| 门禁 | 面板 55 / 冒烟 24 | CI 与本地 `make ci` 同步 |

**取证方法**：`prop_container_leak.php`（S1~S5）、`prop_diag.php`（D1~D5）PHP↔AOT 对拍；
修复后逐行一致；`--dump-zig` 确认宿主对象接收者寄存器的释放点。

## 6. 影响与风险评估

- **是否破坏式变更**：否。释放的是容器已 retain 后寄存器/本地的独立引用；liveness 判活则不释放。
- **变更影响范围及明细**：属性数组写路径、数组/属性写接收者、对象析构时机、内存峰值。
- **需要特别注意的点**：
  1. 接收者释放依赖 liveness；alloca/`$this`/ref_ptr/ref-param 已在释放循环中排除；
  2. `array_set` 的 COW 会把接收者寄存器回写为新数组，释放旧临时不影响后续 store/global_set；
  3. `__set` 未存储属性值时保留顶层数组本地引用（避免悬垂），属可接受边缘；
  4. `arr.get` 是借用语义（不 retain），旧值由 `arr.set` 释放——禁止再在借用上加 release。
- **复测路径（体验流程）**：
  1. `timeout 120 zig build` + `timeout 400 zig build test`
  2. `php aot018_container_receiver_rc.php` + AOT 编译产物（8 断言）
  3. `scripts/run_uninit_read_regressions.sh`（13/13）
  4. 冒烟 24/24、全量面板 55/55
  5. `scripts/regression_test_720.sh`（67/0/1）

## 7. 遗留问题 / 潜在问题

| 级别 | 问题 | 说明 |
|---|---|---|
| P2 | `__set` 未存储属性值时的顶层数组本地引用 | 保留以防悬垂；属魔法方法边缘语义 |
| P2 | 写接收者之外的其他临时引用 | `global_set_dynamic` 的 name/value 等仍按保守口径 |
| P2 | AOT-CODEGEN-017 二期 B | `global` 局部引用绑定（场景 7/8） |

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|---|---|---|---|
| P2 | 二期 B：`global $g` 建立局部引用绑定 | global 全语义 | 高 |
| P2 | `global_set_dynamic` / 静态属性写等的接收者/名称临时账目审计 | 内存时机 | 中 |
| P2 | 夜间全量（面板 + 720）观察析构类探针漂移 | 全局回归 | 低（已自动化） |

---

**关联工单**: [AOT-CODEGEN-018](../../known-issues/AOT-CODEGEN-018-container-receiver-refcount.md)
**前置提交**: `7995b05`（AOT-CODEGEN-017 一期）、`793840c`（AOT-CODEGEN-016 方案 A）
