# AOT HTTP Server 能力实现 — 变更摘要

**日期**: 2026-12-20  
**模块**: AOT Socket Runtime + Web Entry  
**Hash**: aot_http_server  
**作者**: xiusin

---

## 1. 高层摘要（TL;DR）

为 AOT 编译器运行时添加了完整的 TCP Socket 服务器函数族（`socket_create`/`socket_bind`/`socket_listen`/`socket_accept`/`socket_read`/`socket_write`/`socket_set_nonblock`/`socket_set_block`/`socket_last_error`/`socket_strerror`），使得 AOT 编译产物可以作为独立的 HTTP 服务器常驻运行。同时实现了自包含的 Laravel 风格 Web 入口脚本（`web_entry.php`），集成 Container、Router、Request/Response 和 HttpServer，AOT 编译后可直接监听 TCP 端口处理 HTTP 请求。

---

## 2. 影响范围

| 层级 | 影响描述 |
|------|---------|
| 运行时层 | 新增 10 个 socket 函数的 Zig 实现 + wrapBuiltin 包装层 |
| 编译器层 | native_linker.zig builtin 表注册 10 个 socket 函数 |
| 应用层 | web_entry.php 从单次输出升级为 HTTP 服务器模式 |
| 测试层 | 验证 5 个路由的 HTTP 请求/响应闭环 |

---

## 3. 核心变更

| 文件 | 变更类型 | 变更描述 |
|------|---------|---------|
| `src/aot/runtime_lib_template.zig` | 新增 | TCP Socket 函数族实现（libc extern + php_socket_* 函数 + wrapBuiltin_* 包装） |
| `src/aot/native_linker.zig` | 新增 | builtin_map 注册 socket_create/bind/listen/accept/read/write/set_nonblock/set_block/last_error/strerror |
| `laravel_test/web_entry.php` | 重写 | 从单次输出改为 HTTP Server 模式，含 Container/Router/Request/Response/HttpServer |

---

## 4. 可视化概览

### 4.1 业务架构图

```mermaid
graph TB
    A[HTTP Client] -->|TCP 8080| B[AOT Binary]
    B --> C[HttpServer]
    C --> D[socket_accept]
    D --> E[socket_read]
    E --> F[parseRequest]
    F --> G[Application.handle]
    G --> H[Router.dispatch]
    H --> I[Route Handler]
    I --> J[Response.toHttp]
    J --> K[socket_write]
    K --> L[socket_close]
```

### 4.2 执行流程

```mermaid
sequenceDiagram
    participant Client as HTTP Client
    participant Server as AOT HttpServer
    participant Router as Router
    participant Handler as Route Handler
    participant Socket as libc socket

    Client->>Server: TCP connect
    Server->>Socket: socket_accept()
    Socket-->>Server: client_fd
    Server->>Socket: socket_read(client_fd, 65536)
    Socket-->>Server: raw HTTP request
    Server->>Server: parseRequest(raw)
    Server->>Router: dispatch(Request)
    Router->>Handler: callHandler(handler, params, request)
    Handler-->>Router: Response
    Router-->>Server: Response
    Server->>Server: Response.toHttp()
    Server->>Socket: socket_write(client_fd, http)
    Server->>Socket: socket_close(client_fd)
```

### 4.3 Socket 函数调用链

```mermaid
graph LR
    A[PHP socket_create] --> B[native_linker builtin_map]
    B --> C[php_socket_create]
    C --> D[c_socket extern libc]
    D --> E[syscall socket]
```

---

## 5. 详细变更分析

### 5.1 运行时层（runtime_lib_template.zig）

**新增内容**:

1. **libc extern 声明**（使用 `@extern` 避免命名冲突）:
   - `c_socket` → libc `socket()`
   - `c_bind` → libc `bind()`
   - `c_listen` → libc `listen()`
   - `c_accept` → libc `accept()`
   - `c_fcntl` → libc `fcntl()`
   - `c_setsockopt` → libc `setsockopt()`

2. **SockaddrIn 结构体**（extern struct，对应 C 的 `struct sockaddr_in`）

3. **php_socket_* 函数实现**:
   - `php_socket_create(domain, type, protocol)` — 创建 socket fd
   - `php_socket_bind(fd, address, port)` — 绑定 IP:Port
   - `php_socket_listen(fd, backlog)` — 开始监听
   - `php_socket_accept(fd)` — 接受连接
   - `php_socket_read(fd, length, allocator)` — 读取数据（使用 `std.c.read`）
   - `php_socket_write(fd, data, length)` — 写入数据（使用 `std.c.write`）
   - `php_socket_set_nonblock(fd)` / `php_socket_set_block(fd)` — 非阻塞/阻塞切换
   - `php_socket_last_error(fd)` — 错误码（占位实现）
   - `php_socket_strerror(errno, allocator)` — 错误描述（占位实现）

4. **wrapBuiltin_* 包装函数**（10 个，对接 `BuiltinFn` 签名）

5. **函数注册表**（`builtins` static map）新增 10 条注册

### 5.2 编译器层（native_linker.zig）

**新增内容**: `builtin_map` 中注册 10 个 socket 函数的 `BuiltinInfo`:
- `handler_params` 和 `optional_defaults` 对齐 PHP 可选参数语义
- `needs_allocator` 标记需要 allocator 注入的函数（socket_read, socket_strerror）

| 函数 | handler_params | optional_defaults | needs_allocator |
|------|:-:|:-:|:-:|
| socket_create | 0 | — | ✗ |
| socket_bind | 3 | `Int(0)` | ✗ |
| socket_listen | 2 | `Int(0)` | ✗ |
| socket_accept | 0 | — | ✗ |
| socket_read | 2 | `Int(4096)` | ✓ |
| socket_write | 3 | `Int(0)` | ✗ |
| socket_set_nonblock | 0 | — | ✗ |
| socket_set_block | 0 | — | ✗ |
| socket_last_error | 1 | `Null()` | ✗ |
| socket_strerror | 0 | — | ✓ |

### 5.3 应用层（web_entry.php）

**架构组件**:

| 组件 | 职责 |
|------|------|
| Container | 简化版 IOC 容器（singleton/instance/make） |
| Request | HTTP 请求封装（method/path/query/post/headers/body） |
| Response | HTTP 响应封装（status/content/headers + toHttp() 序列化） |
| JsonResponse | JSON 响应（自动 json_encode + Content-Type） |
| Route | 路由条目（method/path/handler） |
| Router | 路由器（GET/POST/PUT/DELETE 注册 + 正则匹配 + dispatch） |
| Application | 应用核心（路由注册 + 请求处理） |
| HttpServer | TCP HTTP 服务器（socket 生命周期管理） |

**已注册路由**:

| Method | Path | 功能 |
|--------|------|------|
| GET | `/` | 服务器状态 |
| GET | `/health` | 健康检查 |
| GET | `/api/users/{id}` | 用户信息（路由参数） |
| POST | `/api/echo` | 回显请求体 |
| GET | `/api/time` | 时间戳 |

---

## 6. 影响与风险评估

### 6.1 是否破坏式变更

**否**。所有变更均为新增，不修改已有函数的行为。

### 6.2 风险点

| 风险 | 等级 | 说明 |
|------|------|------|
| `@extern` 符号解析 | 低 | 使用 `@extern` 指定真实 libc 符号名，避免命名冲突 |
| socket_read 阻塞 | 中 | 当前为阻塞式读取，单连接串行处理。后续可加 nonblock + select |
| SO_REUSEADDR 未设置 | 低 | `socket_set_option` 未注册，用 `function_exists` 守卫 |
| 无并发处理 | 中 | 单线程串行，高并发需引入协程或 fork |

### 6.3 复测路径

```bash
# 编译
timeout 30 ./zig-out/bin/php-aot --optimize=debug --output=/tmp/aot_compile_web_entry laravel_test/web_entry.php

# 启动服务器
/tmp/aot_compile_web_entry 127.0.0.1 8080 &

# 测试路由
curl -s http://127.0.0.1:8080/
curl -s http://127.0.0.1:8080/health
curl -s http://127.0.0.1:8080/api/users/42
curl -s -X POST http://127.0.0.1:8080/api/echo -d 'hello'
curl -s http://127.0.0.1:8080/api/time
curl -s http://127.0.0.1:8080/nonexistent
```

---

## 7. 遗留问题/潜在问题

1. **`socket_set_option` 未实现**：当前用 `function_exists` 守卫跳过，不影响功能但端口释放后可能有 TIME_WAIT
2. **单线程串行**：当前 HTTP 服务器为单线程阻塞式，一个请求处理完才能处理下一个。需引入协程/fork 支持并发
3. **无超时控制**：`socket_read` 无超时，恶意客户端可通过不发送完整请求导致服务器阻塞
4. **`socket_last_error` / `socket_strerror` 为占位实现**：返回固定值，不影响核心功能

---

## 8. 后续开发/优化建议

| 优先级 | 建议 | 影响面 | 落地成本 |
|--------|------|--------|---------|
| P0 | 实现 `socket_set_option`，支持 SO_REUSEADDR/SO_RCVTIMEO | 服务器稳定性 | 低 |
| P0 | 引入协程并发处理（go 式 spawn + channel） | 并发能力 | 高 |
| P1 | 支持 `stream_socket_server`（PHP 惯用 API） | 兼容性 | 中 |
| P1 | 从 Laravel `routes/web.php` 加载路由配置 | 框架集成 | 中 |
| P1 | 添加 HTTP Keep-Alive 支持 | 性能 | 中 |
| P2 | 实现 `socket_select` 多路复用 | 并发性能 | 中 |
| P2 | 添加 HTTPS/TLS 支持 | 安全性 | 高 |
| P2 | 兜底机制性能优化（全量编译通过率提升） | 编译器健壮性 | 高 |
