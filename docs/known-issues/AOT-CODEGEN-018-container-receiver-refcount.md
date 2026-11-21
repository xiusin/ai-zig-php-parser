# AOT-CODEGEN-018：容器写「接收者 / 新建容器」的引用账

**登记**: 2026-11-21
**状态**: 已修复（2026-11-21）
**范围**: AOT 运行时 `php_property_array_*_with_obj` 五个写族 + `releaseDeadOperands` 接收者释放登记
**基线**: AOT `acbae55`（AOT-CODEGEN-017 一期后）/ PHP 8.5.8

---

## 一、缺陷现象

两类症状同源：写操作涉及的**接收者/新建容器**引用未归还，导致析构滞后到帧尾/程序结束。

### 1.1 属性数组容器（`prop_container_leak.php`）

宿主对象 `unset` 后，属性数组及其内部对象均不析构：

| # | 场景 | PHP | 修复前 AOT | 修复后 AOT |
|---|---|---|---|---|
| S1 | 动态属性 + 单键 set（新建属性数组） | `[S1]` | `[]` | `[S1]` |
| S2 | 动态属性 + push | `[S2]` | `[]` | `[S2]` |
| S3 | 动态属性 + push_key（顶层 + 子数组） | `[S3]` | `[]` | `[S3]` |
| S4 | 动态属性 + key2 set（顶层 + 两层子数组） | `[S4]` | `[]` | `[S4]` |
| S5 | 已声明数组属性 + key2（子数组新建） | `[S5]` | `[]` | `[S5]` |

### 1.2 宿主对象析构时机（`prop_diag.php`）

| # | 场景 | PHP | 修复前 AOT | 修复后 AOT |
|---|---|---|---|---|
| D1 | 无属性宿主 unset | 立即 | 立即 | 立即 |
| D2 | 宿主 + 标量属性数组 | 立即 | **程序结束** | 立即 |
| D3 | 宿主 + 对象属性数组元素 | 立即 | **程序结束** | 立即 |
| D5 | 宿主 + 属性直接持对象 | 立即 | **程序结束** | 立即 |
| D4 | 普通数组变量（对照） | 立即 | 立即 | 立即 |

D2/D3/D5 说明：只要发生过属性写，宿主对象的临时接收者引用就滞留到 `__main__` 帧清理。

## 二、根因

### 2.1 `getPropertyDirect` 内部 retain 未归还

`PHPObject.getPropertyDirect`（`runtime_lib_template.zig`）返回前执行 `_ = val.retain()`；
五个写族函数把它当借用使用且从不 release ⇒ 每次属性数组写泄漏宿主属性值一份引用
（数组/对象常驻）。改为直接 `obj.properties.get(name)`（HashMap 借用读取，不 retain）。

### 2.2 新建容器本地引用未归还

五个写族在属性/子数组不存在时新建 `PHPArray`（rc=1），`setProperty`/`arr.set` 内部再
retain 一份存入容器（rc=2），本地那份从未归还 ⇒ 容器永不释放（内部对象不析构）。
修法：创建分支记录 `created_*`，存入确认后归还本地引用；
顶层属性数组仅在「属性表确实持有同一数组指针」时归还（`__set` 未存储时本地是唯一持有）。

### 2.3 写操作接收者的临时引用未登记释放

`releaseDeadOperands` 此前只登记写操作的 **value**，接收者保守不释放：
`array_set` / `array_set_nested` / `array_push` 的 `array`、`property_set` 的 `object`、
属性数组写族 `.call` 的 `obj` 实参。当接收者来自 `getGlobal`/`load`（retain 的临时）时，
该份引用滞留到帧尾 ⇒ 宿主对象析构滞后（D2/D3/D5）。
修法：登记接收者，liveness 判死即释放；alloca / `$this` / ref_ptr / ref-param 在释放循环中自动跳过。

### 2.4 `arr.get` 借用上的多余 release

子数组替换分支原实现 `sub_val.release(...)`，而 `arr.get` 返回的是借用拷贝（不 retain）
⇒ 少一份引用（可能让数组持有对象提前析构）。旧值释放由 `arr.set` 内部完成，删除该行。

## 三、修复

| 文件 | 变更 |
|---|---|
| `src/aot/runtime_lib_template.zig` | 新增 `releaseCreatedPropertyArray`（属性表同指针判定后归还）；五个写族：`properties.get` 借用读取、新建容器归还、删除借用上的多余 release |
| `src/aot/native_linker.zig` | `releaseDeadOperands`：`array_set`/`array_set_nested`/`array_push` 登记 `array`；`property_set` 登记 `object`；属性数组写族 `.call` 登记 `args[0]`（obj） |
| `aot018_container_receiver_rc.php`（新） | 8 断言（S1~S8），失败 `exit(1)`；面板 55 枚、冒烟 24 枚 |

## 四、验收标准

1. `prop_container_leak.php` S1~S5 与 PHP 逐行一致。
2. `prop_diag.php` D1~D5 宿主即时析构、元素对象随容器析构。
3. `aot018_container_receiver_rc.php` 8/8。
4. `zig build test` rc=0、未初始化读 13/13、冒烟 24/24、面板 55/55、720 语料 67/0/1。

**实测读数（2026-11-21）**：`zig build` / `zig build test` rc=0；未初始化读 13/13；
冒烟 24/24（含 A18）；面板 55/55；720 语料 67 PASS / 0 FAIL / 1 SKIP（f004 预存排除），零漂移；
A18 探针 PHP/AOT 均 8/8。

## 五、风险与注意

- 释放面扩展到「写接收者」，依赖 liveness 正确性；alloca / `$this` / ref_ptr / ref-param 已跳过。
- `array_set` 的 COW 路径会把接收者寄存器回写为新数组；释放旧临时不影响后续 store/global_set（各自 retain）。
- `__set` 魔法未存储属性值时，顶层新建数组保留本地引用（避免悬垂），属可接受边缘。

## 六、状态与后续

- [x] 取证（`prop_container_leak.php` / `prop_diag.php`）
- [x] 修复（运行时 5 函数 + 发射器接收者登记）
- [x] 回归探针 `aot018_container_receiver_rc.php` 固化入面板/冒烟
- [ ] 夜间全量观察（析构时机类探针）

---

**关联工单**: [AOT-CODEGEN-016](AOT-CODEGEN-016-global-unset-force-destruct.md)（D-4 容器面延续）、[AOT-CODEGEN-017](AOT-CODEGEN-017-unset-variable-scope-global-ownership.md)
