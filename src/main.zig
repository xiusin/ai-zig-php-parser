const std = @import("std");
const compiler = @import("compiler");
const ast = compiler.ast;
const parser = compiler.parser;
const PHPContext = compiler.PHPContext;
const aot = @import("aot/root.zig");
const config_loader = @import("config/loader.zig");
const ConfigLoader = config_loader.ConfigLoader;

/// 打印使用帮助
fn printUsage() void {
    std.debug.print(
        \\Usage: php-aot [options] <file.php>
        \\
        \\AOT Compiler Options:
        \\  --output=<file>        Output file name (default: aot_compile_<input>)
        \\  --target=<triple>      Target platform (e.g., x86_64-linux-gnu)
        \\  --optimize=<level>     Optimization level: debug, release-safe,
        \\                         release-fast, release-small (default: debug)
        \\  --static               Generate fully static linked executable
        \\  --no-static            Disable static linking
        \\  --no-preempt           Disable preemption safepoints for go programs (M3-2, default on)
        \\  --no-debug-info        Disable debug info (implies strip in non-Debug)
        \\  --no-link              Skip final link step (emits Zig code)
        \\  --dump-ir              Dump generated IR for debugging
        \\  --emit-ir[=<file>]     Emit optimized IR to file
        \\  --dump-ast             Dump parsed AST for debugging
        \\  --dump-zig             Dump generated Zig code
        \\  --dump-zig-path=<file> Path for dumped Zig code
        \\  --emit-asm[=<file>]    Emit assembly (.s) from Zig compilation
        \\  --emit-llvm-ir[=<file>] Emit LLVM IR (.ll) from Zig compilation
        \\  --emit-llvm-bc[=<file>] Emit LLVM bitcode (.bc) from Zig compilation
        \\  --mcpu=<cpu>           Pass -mcpu=<cpu> to Zig (e.g. native)
        \\  --zig-flag=<flag>      Extra flag passed to zig build-exe (repeatable)
        \\  --timing               Print per-stage AOT compilation timings
        \\  --timing-json=<file>   Write per-stage AOT timings as JSON
        \\  --verify-ir            Verify IR after each optimization pass
        \\  --no-opt-fallback      Disable conservative fallback on opt failure
        \\  --aot-disable-pass=<p> Disable specific IR pass
        \\  --aot-enable-pass=<p>  Enable specific IR pass
        \\  --aot-inline-threshold=<n> Override inlining threshold
        \\  --aot-unroll-factor=<n>    Override loop unroll factor
        \\  --aot-max-iterations=<n>   Override max optimization iterations
        \\  --verbose              Verbose output during compilation
        \\  --lowering-policy=<p>  Lowering policy for unsupported IR ops: warn, error (default: error)
        \\  --list-targets         List all supported target platforms
        \\  --help, -h             Show this help message
        \\  --version, -v          Show version information
        \\
        \\Examples:
        \\  php-aot hello.php                        Compile to native executable
        \\  php-aot --output=app hello.php           Compile with custom output name
        \\  php-aot --optimize=release-fast --static app.php
        \\
    , .{});
}

/// 打印版本信息
fn printVersion() void {
    std.debug.print("php-aot 0.1.0 (Zig PHP AOT Compiler)\n", .{});
    std.debug.print("AOT compilation: supported\n", .{});
}

/// 打印支持的目标平台列表
fn printTargets() void {
    std.debug.print("Supported target platforms:\n\n", .{});
    for (aot.supported_targets) |target| {
        std.debug.print("  {s}\n", .{target});
    }
    std.debug.print("\nUse --target=<triple> to specify a target platform.\n", .{});
}

fn applyPassToggle(overrides: *aot.PassOverrides, name: []const u8, enabled: bool) !void {
    if (std.mem.eql(u8, name, "dce") or std.mem.eql(u8, name, "dead-code-elimination")) {
        overrides.dead_code_elimination = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "constprop") or std.mem.eql(u8, name, "constant-propagation")) {
        overrides.constant_propagation = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "box-unbox") or std.mem.eql(u8, name, "box-unbox-elim")) {
        overrides.box_unbox_elim = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "inline") or std.mem.eql(u8, name, "function-inlining")) {
        overrides.function_inlining = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "typespec") or std.mem.eql(u8, name, "type-specialization")) {
        overrides.type_specialization = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "cse")) {
        overrides.cse = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "licm")) {
        overrides.licm = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "strength") or std.mem.eql(u8, name, "strength-reduction")) {
        overrides.strength_reduction = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "mem2reg")) {
        overrides.mem2reg = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "unroll") or std.mem.eql(u8, name, "loop-unroll")) {
        overrides.loop_unroll = enabled;
        return;
    }
    if (std.mem.eql(u8, name, "cfg-cleanup") or std.mem.eql(u8, name, "cfg")) {
        overrides.cfg_cleanup = enabled;
        return;
    }
    return error.UnknownPass;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer gpa_arena.deinit();
    const allocator = gpa_arena.allocator();

    var io_environ: [0:null]?[*:0]u8 = [_:null]?[*:0]u8{};
    var threaded_io = std.Io.Threaded.init(allocator, .{
        .argv0 = .init(.{ .vector = &.{} }),
        .environ = .{ .block = .{ .slice = &io_environ } },
    });
    defer threaded_io.deinit();
    const io = threaded_io.io();
    const cwd_dir = std.Io.Dir.cwd();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var context = PHPContext.init(arena_allocator);
    defer context.deinit();

    var args_iter = try std.process.Args.Iterator.initAllocator(init.args, allocator);
    defer args_iter.deinit();
    var args_list = std.array_list.AlignedManaged([]const u8, null).init(allocator);
    defer args_list.deinit();
    while (args_iter.next()) |arg| {
        try args_list.append(arg);
    }
    const args = args_list.items;

    var cli_config_file: ?[]const u8 = null;
    var php_file: ?[]const u8 = null;

    var aot_options = aot.CompileOptions{
        .input_file = "",
    };
    var aot_zig_flags = try std.ArrayList([]const u8).initCapacity(allocator, 0);
    defer aot_zig_flags.deinit(allocator);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            printVersion();
            return;
        } else if (std.mem.eql(u8, arg, "--list-targets")) {
            printTargets();
            return;
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            aot_options.output_file = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--zig-flag=")) {
            try aot_zig_flags.append(allocator, arg["--zig-flag=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            const target_str = arg[9..];
            aot_options.target = aot.Target.fromString(target_str) catch {
                std.debug.print("Error: Invalid target '{s}'\n", .{target_str});
                std.debug.print("Use --list-targets to see supported platforms.\n", .{});
                return;
            };
        } else if (std.mem.startsWith(u8, arg, "--optimize=")) {
            const opt_str = arg[11..];
            if (aot.OptimizeLevel.fromString(opt_str)) |level| {
                aot_options.optimize_level = level;
            } else {
                std.debug.print("Error: Invalid optimization level '{s}'\n", .{opt_str});
                std.debug.print("Valid levels: debug, release-safe, release-fast, release-small\n", .{});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--static")) {
            aot_options.static_link = true;
        } else if (std.mem.eql(u8, arg, "--no-static")) {
            aot_options.static_link = false;
        } else if (std.mem.eql(u8, arg, "--no-preempt")) {
            aot_options.preempt = false;
        } else if (std.mem.eql(u8, arg, "--class-static-load")) {
            aot_options.class_static_load = true;
        } else if (std.mem.eql(u8, arg, "--no-debug-info")) {
            aot_options.debug_info = false;
        } else if (std.mem.eql(u8, arg, "--no-link")) {
            aot_options.link_executable = false;
            if (!aot_options.dump_zig and aot_options.dump_zig_path == null) {
                aot_options.dump_zig = true;
            }
        } else if (std.mem.eql(u8, arg, "--dump-ir")) {
            aot_options.dump_ir = true;
        } else if (std.mem.eql(u8, arg, "--emit-ir")) {
            aot_options.emit_ir_path = "";
        } else if (std.mem.startsWith(u8, arg, "--emit-ir=")) {
            aot_options.emit_ir_path = arg["--emit-ir=".len..];
        } else if (std.mem.eql(u8, arg, "--dump-ast")) {
            aot_options.dump_ast = true;
        } else if (std.mem.eql(u8, arg, "--dump-zig")) {
            aot_options.dump_zig = true;
        } else if (std.mem.startsWith(u8, arg, "--dump-zig-path=")) {
            aot_options.dump_zig = true;
            aot_options.dump_zig_path = arg["--dump-zig-path=".len..];
        } else if (std.mem.eql(u8, arg, "--emit-asm")) {
            aot_options.emit_asm_path = "";
        } else if (std.mem.startsWith(u8, arg, "--emit-asm=")) {
            aot_options.emit_asm_path = arg["--emit-asm=".len..];
        } else if (std.mem.eql(u8, arg, "--emit-llvm-ir")) {
            aot_options.emit_llvm_ir_path = "";
        } else if (std.mem.startsWith(u8, arg, "--emit-llvm-ir=")) {
            aot_options.emit_llvm_ir_path = arg["--emit-llvm-ir=".len..];
        } else if (std.mem.eql(u8, arg, "--emit-llvm-bc")) {
            aot_options.emit_llvm_bc_path = "";
        } else if (std.mem.startsWith(u8, arg, "--emit-llvm-bc=")) {
            aot_options.emit_llvm_bc_path = arg["--emit-llvm-bc=".len..];
        } else if (std.mem.startsWith(u8, arg, "--mcpu=")) {
            aot_options.mcpu = arg["--mcpu=".len..];
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            aot_options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--timing")) {
            aot_options.timing = true;
        } else if (std.mem.startsWith(u8, arg, "--timing-json=")) {
            aot_options.timing = true;
            aot_options.timing_json_path = arg["--timing-json=".len..];
        } else if (std.mem.eql(u8, arg, "--verify-ir")) {
            aot_options.verify_ir = true;
        } else if (std.mem.eql(u8, arg, "--no-opt-fallback")) {
            aot_options.fallback_on_opt_fail = false;
        } else if (std.mem.startsWith(u8, arg, "--aot-disable-pass=")) {
            const name = arg["--aot-disable-pass=".len..];
            applyPassToggle(&aot_options.pass_overrides, name, false) catch {
                std.debug.print("Error: Unknown AOT pass '{s}'\n", .{name});
                return;
            };
        } else if (std.mem.startsWith(u8, arg, "--aot-enable-pass=")) {
            const name = arg["--aot-enable-pass=".len..];
            applyPassToggle(&aot_options.pass_overrides, name, true) catch {
                std.debug.print("Error: Unknown AOT pass '{s}'\n", .{name});
                return;
            };
        } else if (std.mem.startsWith(u8, arg, "--aot-inline-threshold=")) {
            const v = std.fmt.parseInt(u32, arg["--aot-inline-threshold=".len..], 10) catch {
                std.debug.print("Error: Invalid --aot-inline-threshold\n", .{});
                return;
            };
            aot_options.pass_overrides.inline_threshold = v;
        } else if (std.mem.startsWith(u8, arg, "--aot-unroll-factor=")) {
            const v = std.fmt.parseInt(u32, arg["--aot-unroll-factor=".len..], 10) catch {
                std.debug.print("Error: Invalid --aot-unroll-factor\n", .{});
                return;
            };
            aot_options.pass_overrides.unroll_factor = v;
        } else if (std.mem.startsWith(u8, arg, "--aot-max-iterations=")) {
            const v = std.fmt.parseInt(u32, arg["--aot-max-iterations=".len..], 10) catch {
                std.debug.print("Error: Invalid --aot-max-iterations\n", .{});
                return;
            };
            aot_options.pass_overrides.max_iterations = v;
        } else if (std.mem.startsWith(u8, arg, "--lowering-policy=")) {
            const policy_str = arg["--lowering-policy=".len..];
            if (aot.LoweringPolicy.fromString(policy_str)) |policy| {
                aot_options.lowering_policy = policy;
            } else {
                std.debug.print("Error: Invalid lowering policy '{s}'\n", .{policy_str});
                std.debug.print("Valid policies: warn, error\n", .{});
                return;
            }
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            cli_config_file = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            printUsage();
            return;
        } else {
            php_file = arg;
        }
    }

    // Load configuration from file
    var loader = ConfigLoader.init(allocator, io);
    var file_config = if (cli_config_file) |config_path|
        loader.load(config_path) catch |err| {
            std.debug.print("Error loading config file '{s}': {s}\n", .{ config_path, @errorName(err) });
            return;
        }
    else
        loader.loadDefault() catch |err| {
            std.debug.print("Error loading default config: {s}\n", .{@errorName(err)});
            return;
        };
    defer file_config.deinit(allocator);

    if (php_file == null) {
        std.debug.print("Error: No input file specified.\n", .{});
        printUsage();
        return;
    }

    const filename = php_file.?;

    // 为AOT编译创建独立的Arena
    var aot_arena = std.heap.ArenaAllocator.init(allocator);
    defer aot_arena.deinit();
    const aot_alloc = aot_arena.allocator();

    aot_options.input_file = filename;
    if (aot_zig_flags.items.len > 0) {
        const flags = try aot_alloc.alloc([]const u8, aot_zig_flags.items.len);
        for (aot_zig_flags.items, 0..) |flag, idx| {
            flags[idx] = try aot_alloc.dupe(u8, flag);
        }
        aot_options.extra_zig_flags = flags;
    }
    // AOT 仅支持 PHP 语法
    aot_options.syntax_mode = .php;

    var aot_thread_ctx = AotThreadContext{
        .allocator = aot_alloc,
        .io = io,
        .cwd_dir = cwd_dir,
        .options = aot_options,
    };
    const aot_thread = try std.Thread.spawn(
        .{ .stack_size = aot_worker_stack_size },
        runAOTCompilationInThread,
        .{ &aot_thread_ctx },
    );
    aot_thread.join();
    try aot_thread_ctx.result;
}

/// #22 AOT-CODEGEN-004 止血：native_linker 的 generateLabelDrivenBlockRange 对
/// sibling if/else 链按链长深度递归（实测 4300+ 帧 × ~3.8KB 即溢出默认主线程栈，
/// 编译进程段错误）。AOT 编译管线为单线程，改在显式大栈工作线程上执行，
/// 栈为虚拟内存惰性提交，不增加常驻内存。
const aot_worker_stack_size: usize = 512 * 1024 * 1024;

const AotThreadContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_dir: std.Io.Dir,
    options: aot.CompileOptions,
    result: anyerror!void = {},
};

fn runAOTCompilationInThread(ctx: *AotThreadContext) void {
    ctx.result = runAOTCompilation(ctx.allocator, ctx.io, ctx.cwd_dir, ctx.options);
}

/// Run AOT compilation
fn runAOTCompilation(allocator: std.mem.Allocator, io: std.Io, cwd_dir: std.Io.Dir, options: aot.CompileOptions) !void {
    if (options.verbose) {
        std.debug.print("AOT Compiler starting...\n", .{});
        std.debug.print("  Input file: {s}\n", .{options.input_file});
        if (options.output_file) |out| {
            std.debug.print("  Output file: {s}\n", .{out});
        }
        if (options.target.toTriple(allocator)) |target_triple| {
            defer allocator.free(target_triple);
            std.debug.print("  Target: {s}\n", .{target_triple});
        } else |_| {
            std.debug.print("  Target: unknown\n", .{});
        }
        std.debug.print("  Optimize: {s}\n", .{options.optimize_level.toString()});
        std.debug.print("  Static link: {}\n", .{options.static_link});
    }

    // 读取源文件
    const file = cwd_dir.openFile(io, options.input_file, .{}) catch |err| {
        std.debug.print("Error: Cannot open file '{s}': {s}\n", .{ options.input_file, @errorName(err) });
        return;
    };
    defer file.close(io);

    const st = try file.stat(io);
    const source = try allocator.allocSentinel(u8, st.size, 0);
    defer allocator.free(source);

    _ = try file.readPositionalAll(io, source, 0);

    // 检测是否需要多文件编译
    const needs_multi_file = blk: {
        const folded_source = try allocator.dupe(u8, source);
        defer allocator.free(folded_source);
        for (folded_source) |*c| c.* = std.ascii.toLower(c.*);
        const keywords = [_][]const u8{ "require_once", "include_once", "require", "include" };
        for (keywords) |kw| {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, folded_source, pos, kw)) |idx| {
                const after = idx + kw.len;
                if (after < folded_source.len) {
                    const ch = folded_source[after];
                    if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                        pos = after;
                        continue;
                    }
                }
                if (idx > 0) {
                    const prev = folded_source[idx - 1];
                    if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '$' or prev == '\'' or prev == '"' or prev == '/' or prev == '*') {
                        pos = idx + kw.len;
                        continue;
                    }
                }
                var in_comment = false;
                if (idx >= 2) {
                    var scan = idx - 1;
                    while (scan > 0) : (scan -= 1) {
                        if (folded_source[scan] == '\n') break;
                        if (scan + 1 < folded_source.len and folded_source[scan] == '/' and folded_source[scan + 1] == '/') {
                            in_comment = true;
                            break;
                        }
                        if (scan == 0) break;
                    }
                }
                if (in_comment) {
                    pos = idx + kw.len;
                    continue;
                }
                break :blk true;
            }
        }
        break :blk false;
    };

    if (needs_multi_file) {
        std.debug.print("Detected require/include statements, using multi-file compiler...\n", .{});

        const output_path = options.output_file orelse blk: {
            const input = options.input_file;
            if (std.mem.endsWith(u8, input, ".php")) {
                const dir = std.fs.path.dirname(input);
                const basename = std.fs.path.stem(input);
                if (dir) |d| {
                    break :blk try std.fmt.allocPrint(allocator, "{s}/aot_compile_{s}", .{ d, basename });
                } else {
                    break :blk try std.fmt.allocPrint(allocator, "aot_compile_{s}", .{basename});
                }
            }
            break :blk input;
        };

        var diagnostics = aot.DiagnosticEngine.init(allocator);
        defer diagnostics.deinit();

        var multi_compiler = try aot.MultiFileCompiler.init(allocator, io, cwd_dir, options, &diagnostics);
        defer multi_compiler.deinit();

        const result = multi_compiler.compile(options.input_file, output_path) catch |err| {
            std.debug.print("Error: Multi-file compilation failed: {s}\n", .{@errorName(err)});
            diagnostics.printToStderr();
            return error.CompilationFailed;
        };

        if (result.success) {
            if (result.output_path) |output| {
                std.debug.print("Success: Compiled {d} files to {s}\n", .{ result.files_compiled, output });
            }
        } else {
            std.debug.print("Error: Multi-file compilation failed\n", .{});
            if (result.error_message) |msg| {
                std.debug.print("  {s}\n", .{msg});
            }
            diagnostics.printToStderr();
            return error.CompilationFailed;
        }
        return;
    }

    // 创建 PHP 上下文和 Parser
    var context = PHPContext.init(allocator);
    defer context.deinit();

    // AOT 编译路径启用关键字大小写不敏感查表
    var p = try parser.Parser.initWithModeInsensitive(allocator, &context, source, .php);
    defer p.deinit();

    // 解析源码
    const root_index = p.parse() catch |err| {
        std.debug.print("Error: Parsing failed: {s}\n", .{@errorName(err)});
        if (context.errors.items.len > 0) {
            for (context.errors.items) |error_item| {
                if (error_item.is_deprecated) continue;
                std.debug.print("Parse error: {s}\n", .{error_item.msg});
            }
        }
        return error.CompilationFailed;
    };

    // AOT-CODEGEN-011 R-135：parse 期非致命 Deprecated 诊断
    for (context.errors.items) |error_item| {
        if (error_item.is_deprecated) {
            std.debug.print("PHP Deprecated:  {s} in {s} on line {d}\n", .{ error_item.msg, options.input_file, error_item.line });
        }
    }

    // 检查解析错误
    var first_fatal: ?@TypeOf(context.errors.items[0]) = null;
    for (context.errors.items) |error_item| {
        if (!error_item.is_deprecated) {
            first_fatal = error_item;
            break;
        }
    }
    if (first_fatal) |first_err| {
        std.debug.print("Error: Parse error: {s} on line {d}\n", .{ first_err.msg, first_err.line });
        return error.CompilationFailed;
    }

    if (options.verbose) {
        std.debug.print("  Parsing completed: root node index = {d}\n", .{root_index});
        std.debug.print("  Total nodes: {d}\n", .{context.nodes.items.len});
    }

    // 构建字符串表
    const string_table = try buildStringTable(allocator, &context.string_pool);
    defer {
        for (string_table) |s| {
            allocator.free(s);
        }
        allocator.free(string_table);
    }

    if (options.verbose) {
        std.debug.print("  String table: {d} entries\n", .{string_table.len});
    }

    // 创建 AOT 编译器实例
    var aot_compiler = try aot.AOTCompiler.init(allocator, io, options);
    defer aot_compiler.deinit();

    try aot_compiler.setSource(source);
    try aot_compiler.setAST(context.nodes.items, string_table, root_index);

    // ★F-35（R-334）：strict_types 位透传（单文件编译支；多文件支在 multi_file_compiler）
    aot_compiler.setStrictTypes(p.strict_types);

    // 执行完整的编译流程（IR生成、优化、代码生成、链接）
    const result = aot_compiler.compile() catch |err| {
        std.debug.print("Error: Compilation failed: {s}\n", .{@errorName(err)});
        if (aot_compiler.hasErrors()) {
            aot_compiler.printDiagnostics();
        }
        return;
    };

    // 检查编译结果
    if (result.success) {
        if (result.output_path) |output| {
            defer allocator.free(output);
            if (options.link_executable) {
                std.debug.print("Success: Compiled to {s}\n", .{output});
            } else {
                std.debug.print("Success: Generated Zig code to {s}\n", .{output});
            }
            if (options.verbose) {
                std.debug.print("  Errors: {d}\n", .{result.error_count});
                std.debug.print("  Warnings: {d}\n", .{result.warning_count});
            }
        } else {
            std.debug.print("Success: Compilation completed (no output file)\n", .{});
        }
    } else {
        const diagnostics = aot_compiler.getDiagnostics();
        if (diagnostics.diagnostics.items.len > 0) {
            const first_diag = diagnostics.diagnostics.items[0];
            if (std.mem.eql(u8, first_diag.message, "Can't use function return value in write context")) {
                const abs_path = cwd_dir.realPathFileAlloc(io, options.input_file, allocator) catch options.input_file;
                try generateFatalErrorBinary(
                    allocator,
                    io,
                    cwd_dir,
                    options,
                    abs_path,
                    first_diag.message,
                    first_diag.location.line,
                );
                return;
            }
        }
        std.debug.print("Error: Compilation failed with {d} errors, {d} warnings\n", .{
            result.error_count,
            result.warning_count,
        });
        aot_compiler.printDiagnostics();
        return error.CompilationFailed;
    }
}

fn generateFatalErrorBinary(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_dir: std.Io.Dir,
    options: aot.CompileOptions,
    abs_path: []const u8,
    err_msg: []const u8,
    line_num: u32,
) !void {
    const build_dir = ".zigphp_aot_build";
    cwd_dir.createDirPath(io, build_dir) catch {};

    const stdout_msg = try std.fmt.allocPrint(
        allocator,
        "\nFatal error: {s} in {s} on line {d}\n",
        .{ err_msg, abs_path, line_num },
    );
    defer allocator.free(stdout_msg);

    const stderr_msg = try std.fmt.allocPrint(
        allocator,
        "PHP Fatal error:  {s} in {s} on line {d}\n",
        .{ err_msg, abs_path, line_num },
    );
    defer allocator.free(stderr_msg);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("const std = @import(\"std\");\n");
    try w.writeAll("pub fn main() void {\n");
    try w.writeAll("    const stdout = std.fs.File{ .handle = 1 };\n");
    try w.writeAll("    const stderr = std.fs.File{ .handle = 2 };\n");
    try w.writeAll("    stderr.writeAll(\"");
    for (stderr_msg) |c| {
        switch (c) {
            '\n' => try w.writeAll("\\n"),
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\") catch {};\n");
    try w.writeAll("    stdout.writeAll(\"");
    for (stdout_msg) |c| {
        switch (c) {
            '\n' => try w.writeAll("\\n"),
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\") catch {};\n");
    try w.writeAll("    std.process.exit(255);\n");
    try w.writeAll("}\n");

    const zig_path = try std.fs.path.join(
        allocator,
        &[_][]const u8{ build_dir, "main.zig" },
    );
    defer allocator.free(zig_path);
    {
        const f = try cwd_dir.createFile(io, zig_path, .{});
        defer f.close(io);
        var out_buf: [4096]u8 = undefined;
        var writer = f.writer(io, &out_buf);
        try writer.interface.writeAll(aw.writer.buffer[0..aw.writer.end]);
        try writer.flush();
    }

    const output_path = options.output_file orelse blk: {
        const input = options.input_file;
        if (std.mem.endsWith(u8, input, ".php")) {
            break :blk input[0 .. input.len - 4];
        }
        break :blk input;
    };

    const emit_arg = try std.fmt.allocPrint(
        allocator,
        "-femit-bin={s}",
        .{output_path},
    );
    defer allocator.free(emit_arg);
    const argv = [_][]const u8{
        "zig", "build-exe", zig_path, emit_arg,
    };

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = try child.wait(io);

    std.debug.print("Success: Compiled to {s}\n", .{output_path});
}

/// Build string table from parser's string pool
fn buildStringTable(allocator: std.mem.Allocator, string_pool: *std.StringArrayHashMapUnmanaged(void)) ![][]const u8 {
    const count = string_pool.count();
    if (count == 0) {
        return try allocator.alloc([]const u8, 0);
    }

    const table = try allocator.alloc([]const u8, count);
    var i: usize = 0;
    var iter = string_pool.iterator();
    while (iter.next()) |entry| {
        table[i] = try allocator.dupe(u8, entry.key_ptr.*);
        i += 1;
    }
    return table;
}
