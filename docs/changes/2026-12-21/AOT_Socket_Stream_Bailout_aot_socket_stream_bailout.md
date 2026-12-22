# AOT 编译器增强 — Socket 函数族 + foreach 兜底 + stream API

**日期**: 2026-12-21  
**模块**: AOT Socket Runtime + CFG 兜底 + Stream API  
**Hash**: aot_socket_stream_bailout  
**作者**: xiusin

---

## 1. 高层摘要（TL;DR）

本轮在上一轮 HTTP Server 基础上，完成了三项关键增强：
1. **`socket_set_option`** 实现 — 支持 SO_REUSEADDR，消除端口 TIME_WAIT 问题
2. **foreach/while/do-while 兜底修复** — 在 `tryGenerateFromLabels` 的兜底遍历中加入 `foreach_`/`while_`/`do_`/`wb_do_`/`wb_cont_`/`for_` 前缀的块处理，并扩大搜索范围至函数末尾，修复了 `&&` 短路 + foreach 混用导致的 `[AST-DIRECT-FAIL] unprocessed blocks`
3. **`stream_socket_server`/`stream_socket_accept`** 实现 — PHP 惯用的 stream API，返回 stream resource（可配合 `fread`/`fwrite`/`fclose` 使用）

---

## 2. 影响范围

| 层级 | 影响描述 |
|------|---------|
| 运行时层 | 新增 `socket_set_option`、`stream_socket_server`、`stream_socket_accept` 函数 |
| 编译器层 | native_linker builtin 表注册 3 个新函数；兜底遍历扩展 foreach/while/do-while/for 前缀 |
| 编译通过率 | 修复 `Repository.php`、`helpers.php`、`Validator.php`、`ThrottleRequests.php` 等核心文件的编译失败 |

---

## 3. 核心变更

| 文件 | 变更类型 | 变更描述 |
|------|---------|---------|
| `src/aot/runtime_lib_template.zig` | 新增 | `php_socket_set_option` + `php_stream_socket_server` + `php_stream_socket_accept` 及 wrapBuiltin 包装 |
| `src/aot/native_linker.zig` | 新增 | builtin_map 注册 `socket_set_option`、`stream_socket_server`（handler_params=5）、`stream_socket_accept` |
| `src/aot/native_linker.zig` | 修复 | 兜底遍历加入 `foreach_`/`while_`/`do_`/`wb_do_`/`wb_cont_`/`for_cond_`/`for_body_`/`for_increment_`/`for_cleanup_`/`for_exit_` 前缀 |
| `src/aot/native_linker.zig` | 修复 | 兜底遍历中循环块使用 `func.blocks.items.len` 作为 end_idx，确保搜索范围覆盖所有后续块 |
| `laravel_test/web_entry.php` | 更新 | 去掉 `function_exists` 守卫，直接调用 `socket_set_option` |
| `laravel_test/stream_server_test.php` | 新增 | stream_socket_server 测试脚本 |

---

## 4. 可视化概览

### 4.1 兜底遍历修复流程

```mermaid
graph TB
    A[tryGenerateFromLabels] --> B{第一轮行走后}
    B --> C[有未处理的可达块?]
    C -->|是| D[兜底遍历 0..N]
    D --> E{块前缀匹配?}
    E -->|foreach_/while_/do_/wb_do_/for_| F[使用 func.end 作为搜索范围]
    E -->|logical_/ternary_/if_| G[使用 bi_b+1 作为搜索范围]
    F --> H[generateLabelDrivenBlockRange]
    G --> H
    H --> I{所有块已处理?}
    I -->|否| D
    I -->|是| J[all_processed = true]
```

### 4.2 stream_socket_server 调用链

```mermaid
sequenceDiagram
    participant PHP as PHP Script
    participant NL as native_linker
    participant RT as runtime_lib
    participant libc as libc

    PHP->>NL: stream_socket_server("tcp://0.0.0.0:8080")
    NL->>RT: php_stream_socket_server(addr, ec, em, flags, ctx, alloc)
    RT->>libc: c_socket(AF_INET, SOCK_STREAM, 0)
    RT->>libc: c_setsockopt(SO_REUSEADDR)
    RT->>libc: c_bind(fd, addr, len)
    RT->>libc: c_listen(fd, 128)
    RT->>RT: q4WrapSocketStream(fd)
    RT-->>PHP: stream resource
    
    PHP->>NL: stream_socket_accept(server)
    NL->>RT: php_stream_socket_accept(server, alloc)
    RT->>libc: c_accept(server_fd, null, null)
    RT->>RT: q4WrapSocketStream(client_fd)
    RT-->>PHP: stream resource (client)
```

---

## 5. 详细变更分析

### 5.1 `socket_set_option` 实现

```zig
pub fn php_socket_set_option(fd_val, level_val, name_val, value_val) !Value {
    // 支持 int 和 string 两种 value 类型
    if (value_val.isString()) {
        c_setsockopt(fd, level, name, data.ptr, data.len);
    } else {
        c_setsockopt(fd, level, name, &val, @sizeOf(c_int));
    }
}
```

- `c_setsockopt` 签名使用 `*const anyopaque` 接受任意类型指针
- 在 `web_entry.php` 中直接调用 `socket_set_option($socket, 1, 2, 1)` 设置 SO_REUSEADDR

### 5.2 foreach 兜底修复

**问题根因**：`&&` 短路求值生成的 `if_then_`/`if_else_` 块内部的 `foreach_cond_` 块，在第一轮主行走中因 `end_idx` 限制被跳过。兜底遍历中虽然检测到了 `foreach_` 前缀的块，但 `end_idx = bi_b + 1` 导致 `generateForeachFromLabels` 搜索不到 `foreach_body_`/`foreach_increment_`/`foreach_cleanup_`/`foreach_exit_` 等后续块，返回失败且不标记 `cond_idx` 为 processed。

**修复**：
1. 兜底前缀匹配加入 `foreach_`/`while_`/`do_`/`wb_do_`/`wb_cont_`/`for_cond_`/`for_body_`/`for_increment_`/`for_cleanup_`/`for_exit_`
2. 对于循环块，`end_idx` 使用 `func.blocks.items.len` 而非 `bi_b + 1`

**验证**：
- `Illuminate/Cache/Repository.php` ✓
- `Illuminate/Collections/helpers.php` ✓
- `Illuminate/Foundation/Configuration/ApplicationBuilder.php` ✓
- `Illuminate/Routing/Middleware/ThrottleRequests.php` ✓
- `Illuminate/Validation/Validator.php` ✓
- `Illuminate/Support/helpers.php` ✓

### 5.3 `stream_socket_server` / `stream_socket_accept` 实现

| 函数 | 返回类型 | 说明 |
|------|---------|------|
| `php_stream_socket_server` | `Value.initResource` | 创建 TCP socket → bind → listen → 包装为 stream resource |
| `php_stream_socket_accept` | `Value.initResource` | accept → 包装为 stream resource |

- `stream_socket_server` 接受 5 个 PHP 参数（`address, &$error_code, &$error_message, $flags, $context`），`handler_params = 5`
- 服务器 socket 使用阻塞模式（`wait_mode = .blocking`）
- 客户端 socket 使用非阻塞模式（`wait_mode = .nonblocking`），与 `stream_socket_pair` 一致

---

## 6. 影响与风险评估

### 6.1 是否破坏式变更

**否**。兜底遍历扩展是新增条件分支，不影响已有逻辑路径。

### 6.2 风险点

| 风险 | 等级 | 说明 |
|------|------|------|
| 兜底遍历范围扩大 | 低 | `func.blocks.items.len` 作为 end_idx 可能导致跨循环边界搜索，但 `generateForeachFromLabels` 内有 br 目标验证机制 |
| `stream_socket_server` 忽略引用参数 | 低 | `$error_code`/`$error_message` 是引用参数，当前忽略不写回，不影响核心功能 |

### 6.3 复测路径

```bash
# socket_set_option 测试
timeout 30 ./zig-out/bin/php-aot --optimize=debug --output=/tmp/aot_web laravel_test/web_entry.php
/tmp/aot_web 127.0.0.1 8080 &
curl -s http://127.0.0.1:8080/health

# stream_socket_server 测试
timeout 30 ./zig-out/bin/php-aot --optimize=debug --output=/tmp/aot_stream laravel_test/stream_server_test.php
/tmp/aot_stream &
curl -s http://127.0.0.1:8082/

# foreach 兜底测试
timeout 15 ./zig-out/bin/php-aot --optimize=debug --output=/tmp/aot_test laravel_test/laravel-framework/src/Illuminate/Cache/Repository.php
```

---

## 7. 遗留问题

1. **全量编译通过率**：上一轮 50.6%，本轮兜底修复后预计提升，但确切数字待全量编译完成后确认
2. **`stream_socket_server` 引用参数**：`$error_code`/`$error_message` 未写回，需后续实现引用参数支持
3. **HTTP Keep-Alive**：当前 `web_entry.php` 每个请求后关闭连接，未支持 Keep-Alive

---

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|--------|------|--------|---------|
| P0 | 实现协程并发处理（go 式 spawn + channel） | 并发能力 | 高 |
| P0 | 修复 `php_binary` 缺失导致的 `Composer.php` 编译失败 | 编译通过率 | 低 |
| P1 | 支持 `stream_socket_client`（客户端连接） | API 完整性 | 中 |
| P1 | 添加 HTTP Keep-Alive 支持 | 性能 | 中 |
| P1 | 实现 `socket_select` 多路复用 | 并发性能 | 中 |
| P2 | Blade 模板文件编译支持 | 编译覆盖 | 高 |
| P2 | `$error_code`/`$error_message` 引用参数写回 | API 兼容性 | 中 |
