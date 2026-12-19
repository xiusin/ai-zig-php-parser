//! Multi-File Compiler for AOT Compiler
//!
//! 处理多文件 PHP 项目的编译：
//! 1. 解析文件依赖关系
//! 2. 按依赖顺序编译每个文件
//! 3. 合并所有 IR 模块
//! 4. 生成单个可执行文件

const std = @import("std");
const Allocator = std.mem.Allocator;
const IR = @import("ir.zig");
const IRGenerator = @import("ir_generator.zig").IRGenerator;
const DependencyResolverMod = @import("dependency_resolver.zig");
const DependencyResolver = DependencyResolverMod.DependencyResolver;
const DiagnosticsMod = @import("diagnostics.zig");
const DiagnosticEngine = DiagnosticsMod.DiagnosticEngine;
const CompilerMod = @import("compiler.zig");
const CompileOptions = CompilerMod.CompileOptions;
const NativeLinkerMod = @import("native_linker.zig");
const NativeLinker = NativeLinkerMod.NativeLinker;
const NativeLinkerConfig = NativeLinkerMod.NativeLinkerConfig;
const Target = NativeLinkerMod.Target;
const OptimizeLevel = NativeLinkerMod.OptimizeLevel;

// 导入共享模块
const shared = @import("shared");
const Parser = shared.Parser;
const PHPContext = shared.PHPContext;
const SyntaxMode = shared.SyntaxMode;

/// 编译结果
pub const MultiFileCompileResult = struct {
    success: bool,
    output_path: ?[]const u8,
    files_compiled: usize,
    error_message: ?[]const u8,
};

/// 单个文件的编译结果
const FileCompileResult = struct {
    path: []const u8,
    aot_compiler: *CompilerMod.AOTCompiler, // 保存编译器实例以保持 module 存活
    success: bool,
    error_message: ?[]const u8,
};

/// 多文件编译器
pub const MultiFileCompiler = struct {
    allocator: Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    options: CompileOptions,
    diagnostics: *DiagnosticEngine,
    dependency_resolver: *DependencyResolver,
    compiled_files: std.StringHashMap(FileCompileResult),
    merged_module: ?*IR.Module,
    /// ★AOT-CODEGEN-026：静态路径数组候选（原始路径串）→ 已并入编译图
    dynamic_include_paths: std.StringHashMap(void),
    /// ★AOT-CODEGEN-026：动态候选新并入的编译单元（原始路径串）
    extra_compile_order: std.ArrayListUnmanaged([]const u8),
    /// ★AOT-CODEGEN-026：传给 NativeLinker 的动态 include 分派表
    dynamic_units: std.ArrayListUnmanaged(NativeLinkerMod.IncludeUnit),
    /// ★AOT-CODEGEN-027：Composer 自动加载映射（类级静态加载；未找到 vendor 时为 null）
    composer_autoload: ?ComposerAutoload,
    /// ★AOT-CODEGEN-027：编译失败的可选文件（类级扩展候选）——避免每轮不动点重试
    failed_files: std.StringHashMap(void),

    const Self = @This();

    /// 初始化
    pub fn init(
        allocator: Allocator,
        io: std.Io,
        cwd: std.Io.Dir,
        options: CompileOptions,
        diagnostics: *DiagnosticEngine,
    ) !Self {
        return Self{
            .allocator = allocator,
            .io = io,
            .cwd = cwd,
            .options = options,
            .diagnostics = diagnostics,
            .dependency_resolver = try DependencyResolver.init(allocator, io, cwd, diagnostics),
            .compiled_files = std.StringHashMap(FileCompileResult).init(allocator),
            .merged_module = null,
            .dynamic_include_paths = std.StringHashMap(void).init(allocator),
            .extra_compile_order = .empty,
            .dynamic_units = .empty,
            .composer_autoload = null,
            .failed_files = std.StringHashMap(void).init(allocator),
        };
    }

    /// 清理
    pub fn deinit(self: *Self) void {
        self.failed_files.deinit();
        if (self.composer_autoload) |*ca| ca.deinit();
        self.dynamic_include_paths.deinit();
        self.extra_compile_order.deinit(self.allocator);
        self.dynamic_units.deinit(self.allocator);
        // 1. 清理 dependency_resolver
        self.dependency_resolver.deinit();
        self.allocator.destroy(self.dependency_resolver);

        // 2. 清理 merged_module
        if (self.merged_module) |module| {
            module.deinit();
            self.allocator.destroy(module);
        }

        // 3. 清理 compiled_files
        var it = self.compiled_files.iterator();
        while (it.next()) |entry| {
            const compiler = entry.value_ptr.aot_compiler;
            compiler.deinit();
            self.allocator.destroy(compiler);
        }
        self.compiled_files.deinit();
    }

    /// 编译多文件项目
    pub fn compile(self: *Self, entry_file: []const u8, output_path: []const u8) !MultiFileCompileResult {
        // 1. 解析依赖
        if (self.options.verbose) {
            std.debug.print("Resolving dependencies...\n", .{});
        }

        try self.dependency_resolver.resolveFile(entry_file);
        const compile_order = try self.dependency_resolver.getCompilationOrder();

        if (self.options.verbose) {
            std.debug.print("  Files to compile: {d}\n", .{compile_order.len});
            for (compile_order) |file| {
                std.debug.print("    - {s}\n", .{file});
            }
        }

        // 2. 编译每个文件
        var files_compiled: usize = 0;
        for (compile_order, 0..) |file_path, file_idx| {
            const success = try self.compileFile(file_path, file_idx, false);
            if (!success) {
                return MultiFileCompileResult{
                    .success = false,
                    .output_path = null,
                    .files_compiled = files_compiled,
                    .error_message = "compilation failed",
                };
            }
            files_compiled += 1;
        }

        // ★AOT-CODEGEN-026：静态路径数组候选（Composer `$files` 形态）并入编译图，
        //   使运行期 `require $var` 能按路径分派到已编译单元。
        try self.expandStaticIncludeCandidates();
        files_compiled += self.extra_compile_order.items.len;

        // 3. 合并模块
        if (self.options.verbose) {
            std.debug.print("Merging IR modules...\n", .{});
        }

        // 合并顺序：原拓扑序（根文件固定最后）+ 动态候选单元（插在根之前）。
        var all_files: std.ArrayListUnmanaged([]const u8) = .empty;
        defer all_files.deinit(self.allocator);
        if (compile_order.len > 0) {
            try all_files.appendSlice(self.allocator, compile_order[0 .. compile_order.len - 1]);
        }
        try all_files.appendSlice(self.allocator, self.extra_compile_order.items);
        if (compile_order.len > 0) {
            try all_files.append(self.allocator, compile_order[compile_order.len - 1]);
        }

        // ★P0：静态 include 语义下，各文件 __main__ 会在入口前按序执行以登记延迟类；
        //   仅按 require 图的拓扑序不够（无静态 require 的类文件顺序来自哈希表），
        //   必须再按跨文件 parent/interface/trait 依赖排序，否则子类先于接口登记
        //   ⇒ 运行期 "Interface ... not found"。
        const ordered_files = try self.orderFilesByTypeDependencies(all_files.items);
        defer self.allocator.free(ordered_files);

        try self.mergeModules(ordered_files);

        // 4. 生成输出
        if (self.options.verbose) {
            std.debug.print("Generating output...\n", .{});
        }

        try self.generateOutput(output_path);

        return MultiFileCompileResult{
            .success = true,
            .output_path = output_path,
            .files_compiled = files_compiled,
            .error_message = null,
        };
    }

    /// ★AOT-CODEGEN-026：把「静态属性 = 32 位十六进制键 → .php 路径数组」的候选并入编译图
    /// （Composer `autoload_static.php::$files` 形态）。
    /// 迭代到不动点（新编译的候选文件自身也可能声明候选）。
    /// 候选串保持原始形态（与 PHP 运行期 `__DIR__ . '/..' . ...` 拼接结果逐字一致），
    /// 去重/存在性判定走 realpath，避免同一文件被两种路径形态重复编译。
    fn expandStaticIncludeCandidates(self: *Self) !void {
        var canon_seen = std.StringHashMap(void).init(self.allocator);
        defer {
            var kit = canon_seen.keyIterator();
            while (kit.next()) |k| self.allocator.free(k.*);
            canon_seen.deinit();
        }
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        {
            var it = self.compiled_files.keyIterator();
            while (it.next()) |k| {
                const canon = self.canonicalPath(k.*, &path_buf) orelse k.*;
                try canon_seen.put(try self.allocator.dupe(u8, canon), {});
            }
        }

        var next_idx: usize = self.compiled_files.count();
        try self.loadComposerAutoload();
        var class_seen = std.StringHashMap(void).init(self.allocator);
        defer class_seen.deinit();
        while (true) {
            var pending: std.ArrayListUnmanaged([]const u8) = .empty;
            defer pending.deinit(self.allocator);
            var it = self.compiled_files.valueIterator();
            while (it.next()) |fr| {
                const module = fr.aot_compiler.ir_module orelse continue;
                for (module.static_include_candidates.items) |cand| {
                    if (self.dynamic_include_paths.contains(cand)) continue;
                    const canon = self.canonicalPath(cand, &path_buf) orelse continue;
                    if (canon_seen.contains(canon)) continue;
                    try canon_seen.put(try self.allocator.dupe(u8, canon), {});
                    try pending.append(self.allocator, cand);
                }
            }

            var added_any = false;
            for (pending.items) |raw| {
                if (self.compiled_files.contains(raw)) continue;
                // ★AOT-CODEGEN-027：动态 include 的静态候选可能是**目录前缀**
                //   （如 `include __DIR__ . '/data/' . $file . '.php'` 折叠出的 `.../data/`）。
                //   依赖解析器把目录当文件读会报 IsDir 硬错误 ⇒ 候选必须先验普通文件。
                if (!self.isRegularFile(raw)) continue;
                if (!try self.dependency_resolver.addExtraFile(raw)) continue;
                if (!try self.compileFile(raw, next_idx, true)) continue;
                next_idx += 1;
                added_any = true;
                try self.dynamic_include_paths.put(raw, {});
                try self.extra_compile_order.append(self.allocator, raw);
                if (self.options.verbose) {
                    std.debug.print("  Dynamic include unit: {s}\n", .{raw});
                }
            }
            // 候选文件的静态依赖（如 polyfill bootstrap.php → bootstrap80.php）也要入图，
            // 否则占位调用 `__aot_inc_<abs>` 在 linkIncludeUnits 处无单元可链。
            const dep_files = try self.dependency_resolver.getCompilationOrder();
            for (dep_files) |dep_path| {
                if (self.compiled_files.contains(dep_path)) continue;
                if (!try self.compileFile(dep_path, next_idx, true)) continue;
                next_idx += 1;
                added_any = true;
                try self.extra_compile_order.append(self.allocator, dep_path);
                if (self.options.verbose) {
                    std.debug.print("  Static dependency unit: {s}\n", .{dep_path});
                }
            }

            // ★AOT-CODEGEN-027：类级静态加载——IR 静态类引用经 Composer 映射解析为
            // 文件后递归入图；类由文件单元启动期 class_decl 登记，不依赖 ClassLoader。
            if (self.composer_autoload) |*ca| {
                var refs: std.ArrayListUnmanaged([]const u8) = .empty;
                defer refs.deinit(self.allocator);
                var cit = self.compiled_files.valueIterator();
                while (cit.next()) |fr| {
                    const module = fr.aot_compiler.ir_module orelse continue;
                    try collectModuleClassRefs(module, &refs);
                }
                for (refs.items) |cls| {
                    if (class_seen.contains(cls)) continue;
                    try class_seen.put(cls, {});
                    const file = (try ca.resolveClassFile(cls, self.cwd, self.io)) orelse continue;
                    if (self.compiled_files.contains(file)) continue;
                    const canon = self.canonicalPath(file, &path_buf) orelse continue;
                    if (canon_seen.contains(canon)) continue;
                    try canon_seen.put(try self.allocator.dupe(u8, canon), {});
                    if (!try self.dependency_resolver.addExtraFile(file)) continue;
                    if (!try self.compileFile(file, next_idx, true)) continue;
                    // ★AOT-CODEGEN-027：AST-direct 无法完整降级的类文件在入图前剔除。
                    if (self.compiled_files.get(file)) |fr_cls| {
                        if (fr_cls.aot_compiler.ir_module) |m_cls| {
                            if (!self.astDirectLowerable(m_cls)) {
                                const removed = self.compiled_files.fetchRemove(file).?;
                                removed.value.aot_compiler.deinit();
                                self.allocator.destroy(removed.value.aot_compiler);
                                try self.failed_files.put(file, {});
                                if (self.options.verbose) {
                                    std.debug.print("  Skip non-lowerable class unit: {s}\n", .{file});
                                }
                                continue;
                            }
                        }
                    }
                    next_idx += 1;
                    added_any = true;
                    try self.extra_compile_order.append(self.allocator, file);
                    if (self.options.verbose) {
                        std.debug.print("  Class unit: {s}  ({s})\n", .{ cls, file });
                    }
                }
            }
            if (!added_any) break;
        }
    }

    /// ★AOT-CODEGEN-027：普通文件探测（目录/不存在 ⇒ false）。
    fn isRegularFile(self: *Self, path: []const u8) bool {
        var f = self.cwd.openFile(self.io, path, .{}) catch return false;
        f.close(self.io);
        return true;
    }

    /// ★AOT-CODEGEN-027：读取文本文件（失败返回 null，不产生诊断）。
    fn readTextFileOrNull(self: *Self, path: []const u8) !?[]const u8 {
        const f = self.cwd.openFile(self.io, path, .{}) catch return null;
        defer f.close(self.io);
        const st = f.stat(self.io) catch return null;
        const buf = try self.allocator.alloc(u8, st.size);
        const n = f.readPositionalAll(self.io, buf, 0) catch {
            self.allocator.free(buf);
            return null;
        };
        if (n != st.size) {
            self.allocator.free(buf);
            return null;
        }
        return buf;
    }

    /// ★AOT-CODEGEN-027：加载 Composer PSR-4/classmap（入口目录优先，回退 cwd）。
    fn loadComposerAutoload(self: *Self) !void {
        if (!self.options.class_static_load) return;
        if (self.composer_autoload != null) return;
        const entry_dir = std.fs.path.dirname(self.options.input_file) orelse ".";
        const from_entry = try std.fs.path.join(self.allocator, &.{ entry_dir, "vendor", "composer" });
        defer self.allocator.free(from_entry);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var composer_dir: ?[]const u8 = null;
        if (self.canonicalPath(from_entry, &buf)) |c| composer_dir = c;
        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (composer_dir == null) {
            if (self.canonicalPath("vendor/composer", &cwd_buf)) |c| composer_dir = c;
        }
        // ★AOT-CODEGEN-027：入口不在项目根时，从已编译的 `.../vendor/autoload.php`
        //   反推 composer 目录（如 probes/ 下的探针 require ../app/vendor/autoload.php）。
        if (composer_dir == null) {
            var cit = self.compiled_files.keyIterator();
            while (cit.next()) |k| {
                if (!std.mem.endsWith(u8, k.*, "/vendor/autoload.php")) continue;
                const vendor = std.fs.path.dirname(k.*) orelse continue;
                const composer_path = try std.fs.path.join(self.allocator, &.{ vendor, "composer" });
                defer self.allocator.free(composer_path);
                var cbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                if (self.canonicalPath(composer_path, &cbuf)) |c| {
                    composer_dir = c;
                    break;
                }
            }
        }
        const dir = composer_dir orelse return;
        const dir_owned = try self.allocator.dupe(u8, dir);
        defer self.allocator.free(dir_owned);

        var ca = ComposerAutoload.init(self.allocator);
        errdefer ca.deinit();

        const psr4_path = try std.fs.path.join(self.allocator, &.{ dir_owned, "autoload_psr4.php" });
        defer self.allocator.free(psr4_path);
        if (try self.readTextFileOrNull(psr4_path)) |src| {
            defer self.allocator.free(src);
            try caParseAutoloadMap(self.allocator, src, dir_owned, &ca, true);
        }
        const cm_path = try std.fs.path.join(self.allocator, &.{ dir_owned, "autoload_classmap.php" });
        defer self.allocator.free(cm_path);
        if (try self.readTextFileOrNull(cm_path)) |src| {
            defer self.allocator.free(src);
            try caParseAutoloadMap(self.allocator, src, dir_owned, &ca, false);
        }
        if (ca.prefixes.items.len == 0 and ca.classmap.count() == 0) {
            ca.deinit();
            return;
        }
        if (self.options.verbose) {
            std.debug.print("  Composer autoload: {d} PSR-4 prefixes, {d} classmap\n", .{ ca.prefixes.items.len, ca.classmap.count() });
        }
        self.composer_autoload = ca;
    }

    /// ★AOT-CODEGEN-027：可选文件「AST-direct 可降级」预检。
    ///   单个 walker 缺口不应阻断整个 Laravel 构建：类级扩展文件若无法完整降级，
    ///   在入图前剔除（运行期该文件单元不存在；仅在真正用到其类时表现为未加载）。
    fn astDirectLowerable(self: *Self, module: *const IR.Module) bool {
        const target = Target{
            .arch = @enumFromInt(@intFromEnum(self.options.target.arch)),
            .os = @enumFromInt(@intFromEnum(self.options.target.os)),
            .abi = @enumFromInt(@intFromEnum(self.options.target.abi)),
        };
        var linker = NativeLinker.init(self.allocator, .{
            .target = target,
            .optimize_level = @as(OptimizeLevel, @enumFromInt(@intFromEnum(self.options.optimize_level))),
            .static_link = self.options.static_link,
            .preempt = self.options.preempt,
        }, self.diagnostics) catch return true;
        defer linker.deinit();
        return linker.canLowerModule(module);
    }

    /// 编译单个文件（可选文件失败仅告警并跳过，避免类级扩展被单个不支持的语法阻断）。
    fn compileFile(self: *Self, file_path: []const u8, file_idx: usize, optional: bool) !bool {
        if (self.compiled_files.contains(file_path)) return true;
        if (self.failed_files.contains(file_path)) return false;
        const ok = try self.compileFileImpl(file_path, file_idx, optional);
        if (!ok) try self.failed_files.put(file_path, {});
        return ok;
    }

    /// ★AOT-CODEGEN-027：可选文件（类级扩展）的诊断降级为 warning，避免单个不支持的文件阻断构建。
    fn reportFileDiag(self: *Self, optional: bool, file_path: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (optional) {
            self.diagnostics.reportWarning(.{ .file = file_path }, fmt, args);
        } else {
            self.reportFileDiag(optional, file_path, fmt, args);
        }
    }

    fn compileFileImpl(self: *Self, file_path: []const u8, file_idx: usize, optional: bool) !bool {
        if (self.options.verbose) {
            std.debug.print("  Compiling: {s}\n", .{file_path});
        }

        // 检查是否已编译
        if (self.compiled_files.contains(file_path)) {
            return true;
        }

        // 获取文件节点
        const file_node = self.dependency_resolver.getFileNode(file_path);
        if (file_node == null) {
            self.reportFileDiag(optional, file_path,
                "file not found in dependency graph",
                .{},
            );
            return false;
        }

        // 获取源码
        const source = file_node.?.source orelse {
            self.reportFileDiag(optional, file_path,
                "source not loaded",
                .{},
            );
            return false;
        };

        // 确保源码是 null-terminated (dupeZ removed in Zig 0.17)
        const source_z = try self.allocator.allocSentinel(u8, source.len, 0);
        @memcpy(source_z[0..source.len], source);
        defer self.allocator.free(source_z);

        // 使用共享的 Parser 解析源码
        var context = PHPContext.init(self.allocator);
        defer context.deinit();

        const syntax_mode = switch (self.options.syntax_mode) {
            .php => SyntaxMode.php,
            .go => SyntaxMode.go,
        };

        // R-2（AOT-CODEGEN-010）：多文件 AOT 编译路径同样启用关键字大小写不敏感查表
        var p = try Parser.initWithModeInsensitive(self.allocator, &context, source_z, syntax_mode);
        defer p.deinit();

        const root_index = p.parse() catch |err| {
            self.reportFileDiag(optional, file_path,
                "parsing failed: {s}",
                .{@errorName(err)},
            );
            return false;
        };

        // ★P0：parser 的语法错误可能记录在 context.errors 而不抛错。
        //   此前多文件路径未检查该列表，导致 Container.php 这类文件解析失败后
        //   仍被当作成功编译（生成空/残缺 AST，运行期类缺失）。与单文件入口对齐：非
        //   Deprecated 诊断即视为解析失败。
        var parse_error_count: usize = 0;
        for (context.errors.items) |err_item| {
            if (err_item.is_deprecated) continue;
            parse_error_count += 1;
            self.reportFileDiag(optional, file_path,
                "parse error: {s}",
                .{err_item.msg},
            );
        }
        if (parse_error_count > 0) return false;

        // 构建字符串表
        var string_table = try std.ArrayList([]const u8).initCapacity(self.allocator, 0);
        defer string_table.deinit(self.allocator); // 只释放容器，不释放内容（所有权转移给ir_module）

        for (context.string_pool.keys()) |str| {
            const str_copy = try self.allocator.dupe(u8, str);
            try string_table.append(self.allocator, str_copy);
        }

        // 使用 AOTCompiler 完整编译流程
        // 创建临时 options，设置不链接（只生成 IR）
        var temp_options = self.options;
        temp_options.link_executable = false;
        // ★P0：每个被编译文件的 IR `module.source_file` 必须是**该文件**路径。
        //   沿用入口文件会让 `__DIR__` / `__FILE__` 在所有 include 单元里都折叠到入口目录
        //   （composer 的 `require_once __DIR__ . '/composer/autoload_real.php'` 会被折叠成
        //   入口目录下的路径 ⇒ 占位调用名与依赖图 key 不匹配 ⇒ 运行期 undefined function）。
        temp_options.input_file = file_path;
        // ★P0：每个文件分配独立的匿名类编号段（每文件 10 万容量），
        //   避免 `anonymous_class_0` 跨文件重名触发运行期 redeclare Fatal。
        temp_options.anon_class_id_base = @intCast(file_idx * 100_000);
        temp_options.multi_file_aot = true;

        const aot_compiler = try CompilerMod.AOTCompiler.init(self.allocator, self.io, temp_options);

        try aot_compiler.setSource(source_z);
        try aot_compiler.setAST(context.nodes.items, string_table.items, root_index);
        // ★F-35（R-334）：strict_types 位由 Parser 透传至 IR Module
        aot_compiler.setStrictTypes(p.strict_types);

        // 只编译到 IR，不生成可执行文件
        const module_opt = aot_compiler.compileToIR() catch |err| {
            self.reportFileDiag(optional, file_path,
                "compilation failed: {s}",
                .{@errorName(err)},
            );
            aot_compiler.deinit();
            self.allocator.destroy(aot_compiler);
            return false;
        };

        if (module_opt == null) {
            self.reportFileDiag(optional, file_path,
                "compilation returned null module",
                .{},
            );
            aot_compiler.deinit();
            self.allocator.destroy(aot_compiler);
            return false;
        }

        // 保存结果（保存编译器实例以保持 module 存活）
        try self.compiled_files.put(file_path, .{
            .path = file_path,
            .aot_compiler = aot_compiler,
            .success = true,
            .error_message = null,
        });

        return true;
    }

    /// ★P0：按跨文件类型依赖（parent/interfaces/traits）对编译顺序做稳定拓扑排序。
    ///   入口文件固定放最后；无依赖文件保持 compile_order 中的相对顺序；
    ///   检测到环时按 compile_order 追加剩余文件（不让排序本身阻塞编译）。
    fn orderFilesByTypeDependencies(
        self: *Self,
        compile_order: []const []const u8,
    ) ![]const []const u8 {
        if (compile_order.len <= 2) {
            return self.allocator.dupe([]const u8, compile_order);
        }
        const root_file = compile_order[compile_order.len - 1];

        // 类名 → 定义文件
        var type_owner = std.StringHashMap([]const u8).init(self.allocator);
        defer type_owner.deinit();
        for (compile_order) |file_path| {
            const file_result = self.compiled_files.get(file_path) orelse continue;
            if (!file_result.success) continue;
            const module = file_result.aot_compiler.ir_module orelse continue;
            for (module.types.items) |td_ptr| {
                const td = td_ptr.*;
                if (td.kind != .class and td.kind != .interface and td.kind != .trait and td.kind != .@"enum") continue;
                if (!type_owner.contains(td.name)) {
                    try type_owner.put(td.name, file_path);
                }
            }
        }

        var indegree = std.StringHashMap(usize).init(self.allocator);
        defer indegree.deinit();
        var dependents = std.StringHashMap(std.ArrayListUnmanaged([]const u8)).init(self.allocator);
        defer {
            var dit = dependents.valueIterator();
            while (dit.next()) |list| list.deinit(self.allocator);
            dependents.deinit();
        }

        for (compile_order) |file_path| {
            try indegree.put(file_path, 0);
        }
        for (compile_order) |file_path| {
            const file_result = self.compiled_files.get(file_path) orelse continue;
            if (!file_result.success) continue;
            const module = file_result.aot_compiler.ir_module orelse continue;
            for (module.types.items) |td_ptr| {
                const td = td_ptr.*;
                var deps: [3][]const []const u8 = undefined;
                deps[0] = if (td.parent) |p| &[_][]const u8{p} else &[_][]const u8{};
                deps[1] = td.interfaces;
                deps[2] = td.traits;
                for (deps) |dep_names| {
                    for (dep_names) |dep_name| {
                        const owner = type_owner.get(dep_name) orelse continue;
                        if (std.mem.eql(u8, owner, file_path)) continue;
                        const gop = try dependents.getOrPut(owner);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(self.allocator, file_path);
                        const cur = indegree.get(file_path) orelse 0;
                        try indegree.put(file_path, cur + 1);
                    }
                }
            }
        }

        var queue: std.ArrayListUnmanaged([]const u8) = .empty;
        defer queue.deinit(self.allocator);
        var result: std.ArrayListUnmanaged([]const u8) = .empty;
        defer result.deinit(self.allocator);
        var in_result = std.StringHashMap(void).init(self.allocator);
        defer in_result.deinit();

        for (compile_order[0 .. compile_order.len - 1]) |file_path| {
            if ((indegree.get(file_path) orelse 0) == 0) {
                try queue.append(self.allocator, file_path);
            }
        }
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const file_path = queue.items[qi];
            if (in_result.contains(file_path)) continue;
            try in_result.put(file_path, {});
            try result.append(self.allocator, file_path);
            if (dependents.get(file_path)) |list| {
                for (list.items) |dep_file| {
                    if (std.mem.eql(u8, dep_file, root_file)) continue;
                    if (indegree.getPtr(dep_file)) |deg| {
                        if (deg.* > 0) deg.* -= 1;
                        if (deg.* == 0) try queue.append(self.allocator, dep_file);
                    }
                }
            }
        }
        // 环或遗漏：按原顺序补齐（入口最后）
        for (compile_order[0 .. compile_order.len - 1]) |file_path| {
            if (!in_result.contains(file_path)) {
                try in_result.put(file_path, {});
                try result.append(self.allocator, file_path);
            }
        }
        try result.append(self.allocator, root_file);
        return result.toOwnedSlice(self.allocator);
    }

    /// ★P0 include/require 单元：被包含文件在合并后的顶层函数与 once 语义元数据。
    const FileUnit = struct {
        path: []const u8,
        main_name: []const u8,
        once_name: []const u8,
        flag_name: []const u8,
        referenced: bool = false,
        once_used: bool = false,
    };

    /// 合并所有模块
    fn mergeModules(self: *Self, compile_order: []const []const u8) !void {
        // 创建合并后的模块
        const merged = try self.allocator.create(IR.Module);
        merged.* = IR.Module.init(self.allocator, "merged", "merged.php");
        self.merged_module = merged;

        // 维护已见函数名集合（检测多文件间的函数名冲突）
        var seen_func_names = std.StringHashMap(void).init(self.allocator);
        defer seen_func_names.deinit();

        // ★P0：多文件下每个文件顶层都会生成 __main__。原实现按“首个非空 main”
        //   选入口，包含文件的 class_decl 指令会让其 main 非空 ⇒ 真正的入口 main
        //   被当成重复丢弃（Container 切片运行无输出）。现在：
        //   - 根文件（编译序最后）的 __main__ 保留为程序入口；
        //   - 其余文件的 __main__ 改名 __aot_file_main_N，并在入口 main 前顺序调用，
        //     使被 require 文件的顶层 class_decl/常量/别名等副作用按依赖序执行。
        const root_file_path = if (compile_order.len > 0) compile_order[compile_order.len - 1] else "";
        var file_units: std.ArrayListUnmanaged(FileUnit) = .empty;
        defer file_units.deinit(self.allocator);

        // ★P2 生成码瘦身：字符串表跨文件内容去重（同名字符串/路径只保留一份，
        //   启动期静态字符串池随之减少 PHPString.init 次数与生成码体积）。
        var string_content_index = std.StringHashMap(usize).init(self.allocator);
        defer string_content_index.deinit();

        // 按依赖优先顺序合并（被 require 文件先、根文件最后），保证类型/块顺序确定。
        for (compile_order, 0..) |file_path, file_idx| {
            const file_result = self.compiled_files.get(file_path) orelse continue;
            if (!file_result.success) continue;

            const source_module = file_result.aot_compiler.ir_module orelse continue;
            const is_root_file = std.mem.eql(u8, file_path, root_file_path);

            // 创建字符串索引映射
            var string_index_map = std.AutoHashMap(usize, usize).init(self.allocator);
            defer string_index_map.deinit();

            // 该文件的函数名重命名映射（旧名→新名），解决多文件箭头函数/闭包命名冲突
            // 注意：键需要独立分配，因为原函数名会在重命名后被释放
            var rename_map = std.StringHashMap([]const u8).init(self.allocator);
            defer {
                var rit_clean = rename_map.iterator();
                while (rit_clean.next()) |rn_entry| {
                    self.allocator.free(rn_entry.key_ptr.*);
                }
                rename_map.deinit();
            }

            // 合并字符串表并记录映射（内容去重：重复串复用首个新下标）
            for (source_module.string_table.items, 0..) |str, old_idx| {
                const new_idx = string_content_index.get(str) orelse blk: {
                    const appended = merged.string_table.items.len;
                    try merged.string_table.append(self.allocator, str);
                    try string_content_index.put(str, appended);
                    break :blk appended;
                };
                try string_index_map.put(old_idx, new_idx);
            }

            // 记录此文件函数在 merged.functions 中的起始索引
            // 用于后续回溯更新 const_string 中的箭头函数/闭包名引用
            const func_start_idx = merged.functions.items.len;

            // ★P0：本文件类型定义在 merged.types 中的起始下标。
            //   `.class_decl` 指令载荷是**源模块**的 types 下标；多文件合并时各文件
            //   下标都从 0 开始，不重映射就会生成 `__classDecl_0` 而实际函数是
            //   `__classDecl_N`（N 为合并后下标），导致 Zig“undeclared identifier”。
            const type_start_idx = merged.types.items.len;

            // 合并函数并更新字符串索引（转移所有权）
            for (source_module.functions.items) |func| {
                var new_func = func;

                // ★P0：非根文件的顶层代码改名 __aot_file_main_N，由入口 main 按依赖序调用；
                //   根文件的 __main__ 保留为唯一程序入口（不再靠“首个非空 main”猜测）。
                if (std.mem.eql(u8, new_func.name, "__main__") and !is_root_file) {
                    const renamed = try std.fmt.allocPrint(self.allocator, "__aot_file_main_{d}", .{file_idx});
                    if (new_func.name_owned) self.allocator.free(new_func.name);
                    new_func.name = renamed;
                    new_func.name_owned = true;
                    const once_name = try std.fmt.allocPrint(self.allocator, "__aot_file_once_{d}", .{file_idx});
                    const flag_name = try std.fmt.allocPrint(self.allocator, "__aot_file_included_{d}", .{file_idx});
                    if (self.options.verbose) {
                        std.debug.print("  File unit {d}: {s}\n", .{ file_idx, file_path });
                    }
                    try file_units.append(self.allocator, .{
                        .path = file_path,
                        .main_name = renamed,
                        .once_name = once_name,
                        .flag_name = flag_name,
                        // ★AOT-CODEGEN-026：动态候选单元不参与启动期兜底执行
                        //（仅按运行期路径分派；否则会先执行一次、动态 require 再执行 ⇒ 重声明）。
                        .referenced = self.dynamic_include_paths.contains(file_path),
                    });
                }

                // 检测多文件间函数名冲突：对 __arrow_ 和 __closure_ 前缀的函数
                // 追加文件索引后缀以确保全局唯一
                if (seen_func_names.contains(new_func.name)) {
                    // ★AOT-CODEGEN-026：条件 polyfill 的同名函数（如 bootstrap.php 与
                    // bootstrap80.php 都声明 grapheme_*；PHP 运行期按 PHP_VERSION_ID 只
                    // 加载一份）——AOT 全量编译时保留先序声明，跳过后者，避免 Zig
                    // duplicate struct member。闭包/箭头/默认值工厂仍按下支改名去重。
                    if (!std.mem.startsWith(u8, new_func.name, "__arrow_") and
                        !std.mem.startsWith(u8, new_func.name, "__closure_") and
                        !std.mem.startsWith(u8, new_func.name, "__propdefault_"))
                    {
                        if (self.options.verbose) {
                            std.debug.print("    Skip duplicate function: {s}\n", .{new_func.name});
                        }
                        continue;
                    }
                    if (std.mem.startsWith(u8, new_func.name, "__arrow_") or
                        std.mem.startsWith(u8, new_func.name, "__closure_") or
                        std.mem.startsWith(u8, new_func.name, "__propdefault_"))
                    {
                        const renamed = std.fmt.allocPrint(self.allocator, "{s}_mf{d}", .{ new_func.name, file_idx }) catch new_func.name;
                        // 复制旧名作为 rename_map 的键，因为下方会释放原 new_func.name
                        const old_name_copy = try self.allocator.dupe(u8, new_func.name);
                        try rename_map.put(old_name_copy, renamed);
                        // ★P0：合成函数改名后，本文件 TypeDef/参数上的 default_func 仍指向
                        //   旧名；旧名随后被释放，注册期调用会读到垃圾字节
                        //   （实测 `__fn_<invalid bytes>`）。此处同步重定向所有引用。
                        for (source_module.types.items) |td_ptr| {
                            const td = td_ptr;
                            for (@constCast(td.properties)) |*prop| {
                                if (prop.default_func) |df| {
                                    if (std.mem.eql(u8, df, new_func.name)) prop.default_func = renamed;
                                }
                            }
                            for (@constCast(td.constants)) |*constant| {
                                if (constant.default_func) |df| {
                                    if (std.mem.eql(u8, df, new_func.name)) constant.default_func = renamed;
                                }
                            }
                            for (td.methods) |method| {
                                const pfuncs = @constCast(method.param_default_funcs);
                                for (pfuncs) |*pdf| {
                                    if (pdf.*) |df| {
                                        if (std.mem.eql(u8, df, new_func.name)) pdf.* = renamed;
                                    }
                                }
                            }
                        }
                        for (source_module.functions.items) |src_func| {
                            for (src_func.params.items) |*param| {
                                if (param.default_func) |df| {
                                    if (std.mem.eql(u8, df, new_func.name)) param.default_func = renamed;
                                }
                            }
                        }
                        if (self.options.verbose) {
                            std.debug.print("    Renamed: {s} -> {s} (file_idx={d})\n", .{ new_func.name, renamed, file_idx });
                        }
                        if (new_func.name_owned) {
                            self.allocator.free(new_func.name);
                        }
                        new_func.name = renamed;
                        new_func.name_owned = true;
                    }
                }
                try seen_func_names.put(new_func.name, {});

                // 更新函数中的所有 const_string 指令和 call 指令
                for (new_func.blocks.items) |block| {
                    for (block.*.instructions.items) |*inst| {
                        if (inst.*.op == .const_string) {
                            const old_idx = inst.*.op.const_string;
                            if (string_index_map.get(old_idx)) |new_idx| {
                                inst.*.op = .{ .const_string = @intCast(new_idx) };
                            }
                        }
                        // 更新 call 指令中的函数名引用（应用重命名）
                        if (inst.*.op == .call) {
                            const call_op = inst.*.op.call;
                            if (rename_map.get(call_op.func_name)) |renamed| {
                                inst.*.op = .{ .call = .{
                                    .func_name = renamed,
                                    .args = call_op.args,
                                    .return_type = call_op.return_type,
                                } };
                            }
                        }
                        // ★P0：延迟类登记指令的类型下标重映射（源模块下标 → 合并后下标）
                        if (inst.*.op == .class_decl) {
                            const old_tdi = inst.*.op.class_decl;
                            inst.*.op = .{ .class_decl = @intCast(type_start_idx + old_tdi) };
                        }
                    }
                }
                try merged.functions.append(self.allocator, new_func);
            }

            // 回溯更新 const_string 中的箭头函数/闭包名引用
            // 箭头函数/闭包的名字通过 const_string 指令存入字符串表，
            // 再传递给 php_create_closure 作为回调名。
            // 上面重命名只更新了 call 指令的 func_name，未更新 const_string 中的函数名。
            // 此处补全：扫描本文件所有函数中的 const_string 指令，
            // 若其字符串值匹配 rename_map 中的旧名，则更新为新名对应的字符串索引。
            if (rename_map.count() > 0) {
                for (merged.functions.items[func_start_idx..]) |func| {
                    for (func.blocks.items) |block| {
                        for (block.*.instructions.items) |*inst| {
                            if (inst.*.op == .const_string) {
                                const str_idx = inst.*.op.const_string;
                                if (str_idx < merged.string_table.items.len) {
                                    const str_val = merged.string_table.items[str_idx];
                                    if (rename_map.get(str_val)) |new_name| {
                                        if (self.options.verbose) {
                                            std.debug.print("    Updated const_string in func '{s}': '{s}' -> '{s}'\n", .{ func.name, str_val, new_name });
                                        }
                                        const new_name_id = try merged.internString(new_name);
                                        inst.*.op = .{ .const_string = new_name_id };
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 合并类型定义（转移所有权）
            for (source_module.types.items) |type_def| {
                try merged.types.append(self.allocator, type_def);
            }

            // 合并全局变量（转移所有权）
            for (source_module.globals.items) |global| {
                try merged.globals.append(self.allocator, global);
            }

            // 清空原始module的容器（所有权已转移，避免双重释放）
            source_module.functions.clearRetainingCapacity();
            source_module.types.clearRetainingCapacity();
            source_module.globals.clearRetainingCapacity();
            source_module.string_table.clearRetainingCapacity();
        }

        if (self.options.verbose) {
            std.debug.print("  Merged module has {d} functions\n", .{merged.functions.items.len});
            std.debug.print("  Merged string table has {d} entries\n", .{merged.string_table.items.len});
        }

        // ★AOT-CODEGEN-026：无顶层语句的编译文件（只有函数/常量声明）不会生成 __main__，
        //   include/require 仍需可调用单元——合成返回 int(1) 的桩单元（函数已全局注册）。
        //   根文件不建单元（其 __main__ 即程序入口）。
        {
            var unit_paths = std.StringHashMap(void).init(self.allocator);
            defer unit_paths.deinit();
            for (file_units.items) |u| try unit_paths.put(u.path, {});
            const root_path = if (compile_order.len > 0) compile_order[compile_order.len - 1] else "";
            var stub_seq: usize = compile_order.len;
            var cit = self.compiled_files.keyIterator();
            while (cit.next()) |p| {
                if (std.mem.eql(u8, p.*, root_path)) continue;
                if (unit_paths.contains(p.*)) continue;
                const main_name = try std.fmt.allocPrint(self.allocator, "__aot_file_main_{d}", .{stub_seq});
                const once_name = try std.fmt.allocPrint(self.allocator, "__aot_file_once_{d}", .{stub_seq});
                const flag_name = try std.fmt.allocPrint(self.allocator, "__aot_file_included_{d}", .{stub_seq});
                stub_seq += 1;
                try self.synthEmptyFileUnit(merged, main_name);
                try file_units.append(self.allocator, .{
                    .path = p.*,
                    .main_name = main_name,
                    .once_name = once_name,
                    .flag_name = flag_name,
                    .referenced = true,
                });
            }
        }

        // ★P0 include/require 静态闭环：把各文件里生成的占位调用改写为真实文件单元
        //   （普通/once），补隐式落尾的 int(1) 返回值，并为 once 形态合成包装函数。
        try self.linkIncludeUnits(merged, file_units.items);

        // ★AOT-CODEGEN-026：动态候选单元——不参与启动期兜底执行，并合成 once 包装
        //   供 `require_once $var` 分派；同时登记给 NativeLinker 生成路径分派器。
        for (file_units.items) |*unit| {
            if (!self.dynamic_include_paths.contains(unit.path)) continue;
            unit.referenced = true;
            if (!unit.once_used) {
                unit.once_used = true;
                try self.synthOnceWrapper(merged, unit.*);
            }
            try self.dynamic_units.append(self.allocator, .{
                .path = unit.path,
                .main_name = unit.main_name,
                .once_name = unit.once_name,
            });
        }

        // ★P0：仅对「没有任何真实 include 调用点」的单元保留启动期兜底执行。
        //   文本扫描可能收录注释/字符串中的伪 include（parser 不产生调用点），
        //   这些文件的 class_decl 仍需在入口前登记；被真实调用点引用的单元
        //   严格按 require/include 的代码位置与条件执行。
        var fallback_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer fallback_names.deinit(self.allocator);
        for (file_units.items) |unit| {
            if (!unit.referenced) try fallback_names.append(self.allocator, unit.main_name);
        }
        if (fallback_names.items.len > 0) {
            for (merged.functions.items) |func| {
                if (!std.mem.eql(u8, func.name, "__main__")) continue;
                if (func.blocks.items.len == 0) break;
                const entry_block = func.blocks.items[0];
                var new_insts: std.ArrayListUnmanaged(*IR.Instruction) = .empty;
                for (fallback_names.items) |name| {
                    const reg = func.newRegister(.{ .php_value = {} });
                    const call_args = try self.allocator.alloc(IR.Register, 0);
                    const call_inst = try self.allocator.create(IR.Instruction);
                    call_inst.* = .{
                        .result = reg,
                        .op = .{ .call = .{
                            .func_name = name,
                            .args = call_args,
                            .return_type = .{ .php_value = {} },
                        } },
                        .location = .{},
                    };
                    try new_insts.append(self.allocator, call_inst);
                }
                try new_insts.appendSlice(self.allocator, entry_block.instructions.items);
                entry_block.instructions.deinit(self.allocator);
                entry_block.instructions = new_insts;
                break;
            }
        }
    }

    /// 把 IR 生成的 include 占位调用改写为文件单元调用。
    /// 占位形态：`__aot_inc_<abs path>` / `__aot_inc_once_<abs path>`。
    fn linkIncludeUnits(self: *Self, merged: *IR.Module, units: []FileUnit) !void {
        if (units.len == 0) return;

        var canon_map = std.StringHashMap(usize).init(self.allocator);
        defer {
            var kit = canon_map.keyIterator();
            while (kit.next()) |k| self.allocator.free(k.*);
            canon_map.deinit();
        }
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        for (units, 0..) |unit, idx| {
            const canon = self.canonicalPath(unit.path, &path_buf) orelse unit.path;
            try canon_map.put(try self.allocator.dupe(u8, canon), idx);
        }

        for (merged.functions.items) |func| {
            for (func.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    if (inst.op != .call) continue;
                    const name = inst.op.call.func_name;
                    var is_once = false;
                    var path_part: []const u8 = undefined;
                    if (std.mem.startsWith(u8, name, "__aot_inc_once_")) {
                        is_once = true;
                        path_part = name["__aot_inc_once_".len..];
                    } else if (std.mem.startsWith(u8, name, "__aot_inc_")) {
                        path_part = name["__aot_inc_".len..];
                    } else continue;

                    const canon = self.canonicalPath(path_part, &path_buf) orelse path_part;
                    const unit_idx = canon_map.get(canon) orelse {
                        self.diagnostics.reportError(
                            .{ .file = canon },
                            "include/require target is not in the compilation graph: {s}",
                            .{canon},
                        );
                        continue;
                    };
                    units[unit_idx].referenced = true;
                    const target = if (is_once) blk: {
                        units[unit_idx].once_used = true;
                        break :blk units[unit_idx].once_name;
                    } else units[unit_idx].main_name;
                    inst.op = .{ .call = .{
                        .func_name = target,
                        .args = inst.op.call.args,
                        .return_type = inst.op.call.return_type,
                    } };
                }
            }
        }

        // 隐式落尾返回 int(1)（PHP include 语义）；顶层显式 `return;` 已在 IR 生成
        // 阶段落 null 值返回，故此处 valueless ret 仅代表"执行到文件末尾"。
        for (units) |unit| {
            for (merged.functions.items) |func| {
                if (std.mem.eql(u8, func.name, unit.main_name)) {
                    try self.patchImplicitFileReturn(func);
                    break;
                }
            }
        }

        // once 包装函数（每个单元至多一个，全局标志去重）。
        for (units) |unit| {
            if (!unit.once_used) continue;
            try self.synthOnceWrapper(merged, unit);
        }
    }

    /// 规范化路径（存在则解析符号链接，失败回退调用方原串）。
    fn canonicalPath(self: *Self, path: []const u8, buf: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
        const len = self.cwd.realPathFile(self.io, path, buf) catch return null;
        return buf[0..len];
    }

    /// 给文件单元所有 valueless `ret` 补 int(1) 返回值。
    fn patchImplicitFileReturn(self: *Self, func: *IR.Function) !void {
        for (func.blocks.items) |block| {
            if (block.terminator) |*term| {
                if (term.* != .ret or term.ret != null) continue;
                const one = func.newRegister(.{ .php_value = {} });
                const inst = try self.allocator.create(IR.Instruction);
                inst.* = .{
                    .result = one,
                    .op = .{ .const_int = 1 },
                    .location = .{},
                };
                try block.instructions.append(self.allocator, inst);
                term.ret = one;
            }
        }
    }

    /// ★AOT-CODEGEN-026：合成空文件单元（仅函数/常量声明的候选文件，include 语义返回 int(1)）。
    fn synthEmptyFileUnit(self: *Self, merged: *IR.Module, name: []const u8) !void {
        const func = try self.allocator.create(IR.Function);
        func.* = IR.Function.init(self.allocator, name);
        func.name_owned = false; // 名字归 FileUnit 所有
        func.return_type = .{ .php_value = {} };
        const entry = try func.createBlock("entry");
        const one = func.newRegister(.{ .php_value = {} });
        const inst = try self.allocator.create(IR.Instruction);
        inst.* = .{ .result = one, .op = .{ .const_int = 1 }, .location = .{} };
        try entry.instructions.append(self.allocator, inst);
        entry.terminator = .{ .ret = one };
        try merged.functions.append(self.allocator, func);
    }

    /// 合成 once 包装：首次调用执行单元并返回其值；再次调用返回 true。
    fn synthOnceWrapper(self: *Self, merged: *IR.Module, unit: FileUnit) !void {
        const func = try self.allocator.create(IR.Function);
        func.* = IR.Function.init(self.allocator, unit.once_name);
        func.name_owned = false; // once_name 归 FileUnit 所有，函数不重复释放
        func.return_type = .{ .php_value = {} };
        func.register_at_startup = false;

        const entry = try func.createBlock("entry");
        const do_block = try func.createBlock("do_include");
        const already = try func.createBlock("already_included");

        const flag_reg = func.newRegister(.{ .php_value = {} });
        const get_inst = try self.allocator.create(IR.Instruction);
        get_inst.* = .{
            .result = flag_reg,
            .op = .{ .global_get = .{ .name = unit.flag_name, .no_warn = true } },
            .location = .{},
        };
        try entry.instructions.append(self.allocator, get_inst);
        entry.terminator = .{ .cond_br = .{
            .cond = flag_reg,
            .then_block = already,
            .else_block = do_block,
        } };

        const one_reg = func.newRegister(.{ .php_value = {} });
        const one_inst = try self.allocator.create(IR.Instruction);
        one_inst.* = .{ .result = one_reg, .op = .{ .const_bool = true }, .location = .{} };
        try do_block.instructions.append(self.allocator, one_inst);
        const set_inst = try self.allocator.create(IR.Instruction);
        set_inst.* = .{
            .result = null,
            .op = .{ .global_set = .{ .name = unit.flag_name, .value = one_reg } },
            .location = .{},
        };
        try do_block.instructions.append(self.allocator, set_inst);
        const result_reg = func.newRegister(.{ .php_value = {} });
        const call_args = try self.allocator.alloc(IR.Register, 0);
        const call_inst = try self.allocator.create(IR.Instruction);
        call_inst.* = .{
            .result = result_reg,
            .op = .{ .call = .{
                .func_name = unit.main_name,
                .args = call_args,
                .return_type = .{ .php_value = {} },
            } },
            .location = .{},
        };
        try do_block.instructions.append(self.allocator, call_inst);
        do_block.terminator = .{ .ret = result_reg };

        const true_reg = func.newRegister(.{ .php_value = {} });
        const true_inst = try self.allocator.create(IR.Instruction);
        true_inst.* = .{ .result = true_reg, .op = .{ .const_bool = true }, .location = .{} };
        try already.instructions.append(self.allocator, true_inst);
        already.terminator = .{ .ret = true_reg };

        try merged.functions.append(self.allocator, func);
    }

    /// 生成输出文件
    fn generateOutput(self: *Self, output_path: []const u8) !void {
        if (self.merged_module == null) {
            return error.NoMergedModule;
        }

        // 转换 Target 类型
        const target = Target{
            .arch = @enumFromInt(@intFromEnum(self.options.target.arch)),
            .os = @enumFromInt(@intFromEnum(self.options.target.os)),
            .abi = @enumFromInt(@intFromEnum(self.options.target.abi)),
        };

        // 转换 OptimizeLevel 类型
        const optimize_level = @as(OptimizeLevel, @enumFromInt(@intFromEnum(self.options.optimize_level)));

        // 使用 NativeLinker 生成可执行文件
        var linker = try NativeLinker.init(
            self.allocator,
            .{
                .target = target,
                .optimize_level = optimize_level,
                .static_link = self.options.static_link,
                .preempt = self.options.preempt,
                // ★AOT-CODEGEN-026：动态 include 分派表
                .include_units = self.dynamic_units.items,
            },
            self.diagnostics,
        );
        defer linker.deinit();

        // 生成 Zig 代码
        const zig_code = linker.generateZigCode(self.merged_module.?) catch |err| {
            const linker_message = switch (err) {
                //error.TraitMethodConflict =>
                //    "trait method conflict: colliding methods require insteadof/as resolution",
                error.TraitPropertyConflict => "trait property conflict: imported properties are not definition-compatible",
                error.TraitConstantConflict => "trait constant conflict: imported constants are not definition-compatible",
                error.UnknownTraitMethodReference => "trait adaptation error: referenced method was not found in imported traits",
                error.AmbiguousTraitMethodReference => "trait adaptation error: referenced method is ambiguous across imported traits",
                error.TraitNotFound => "trait adaptation error: referenced trait was not found",
                else => @errorName(err),
            };
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "Zig code generation failed: {s}",
                .{linker_message},
            );
            return err;
        };
        defer self.allocator.free(zig_code);

        // [DBG-MF] 写出合并 zig 供观察
        if (self.options.dump_zig_path) |dbg| {
            const f = try self.cwd.createFile(self.io, dbg, .{});
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, zig_code);
        }

        // 编译到可执行文件
        // ★AOT-CODEGEN-027：`--no-link` 在多文件路径同样生效（只产出 Zig 码，便于不占内存地检查生成码）
        if (!self.options.link_executable) return;
        try linker.compileToExecutable(zig_code, output_path);
    }
};

// ============================================================================
// ★AOT-CODEGEN-027：Composer 自动加载映射（类级静态加载）
//   编译期解析 vendor/composer/autoload_psr4.php + autoload_classmap.php，
//   把 IR 中静态引用的类名解析为文件，递归并入多文件编译图。
//   运行期类由各文件单元的 class_decl 在启动期登记，无需 ClassLoader 参与。
// ============================================================================

/// ★AOT-CODEGEN-027：收集模块中可静态解析的类引用
/// （new / 静态调用 / 静态属性 / 继承关系）。instanceof 的类名是运行期寄存器，不参与。
fn collectModuleClassRefs(module: *const IR.Module, out: *std.ArrayListUnmanaged([]const u8)) !void {
    for (module.types.items) |td| {
        if (td.parent) |p| try out.append(module.allocator, p);
        for (td.interfaces) |i| try out.append(module.allocator, i);
        for (td.traits) |t| try out.append(module.allocator, t);
    }
    for (module.functions.items) |func| {
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                switch (inst.op) {
                    .new_object => |op| try out.append(module.allocator, op.class_name),
                    .new_alloc => |op| try out.append(module.allocator, op.class_name),
                    .static_method_call => |op| try out.append(module.allocator, op.class_name),
                    .static_property_get => |op| try out.append(module.allocator, op.class_name),
                    .static_property_set => |op| try out.append(module.allocator, op.class_name),
                    else => {},
                }
            }
        }
    }
}

const ComposerPsr4Prefix = struct {
    prefix: []const u8,
    dirs: []const []const u8,
};

const ComposerAutoload = struct {
    allocator: Allocator,
    prefixes: std.ArrayListUnmanaged(ComposerPsr4Prefix) = .empty,
    classmap: std.StringHashMap([]const u8),

    fn init(allocator: Allocator) ComposerAutoload {
        return .{ .allocator = allocator, .classmap = std.StringHashMap([]const u8).init(allocator) };
    }

    fn deinit(self: *ComposerAutoload) void {
        for (self.prefixes.items) |p| {
            self.allocator.free(p.prefix);
            for (p.dirs) |d| self.allocator.free(d);
            self.allocator.free(p.dirs);
        }
        self.prefixes.deinit(self.allocator);
        var it = self.classmap.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.classmap.deinit();
    }

    /// 类名 → 文件（classmap 优先；PSR-4 按前缀长度降序、同前缀按目录声明序，返回**存在**的候选）。
    ///   ★AOT-CODEGEN-027：`Illuminate\Support\` 这类前缀常挂多个目录
    ///   （Macroable/Collections/Conditionable/Reflection），首个目录不命中时必须继续试后续目录
    ///   与更短前缀，否则类/trait 文件会被静默漏掉（运行期 "Trait ... not found"）。
    ///   返回值归 self 所有。
    fn resolveClassFile(self: *ComposerAutoload, class_name_raw: []const u8, cwd: std.Io.Dir, io: std.Io) !?[]const u8 {
        var class_name = class_name_raw;
        while (class_name.len > 0 and class_name[0] == '\\') class_name = class_name[1..];
        if (class_name.len == 0) return null;
        if (self.classmap.get(class_name)) |p| return p;

        // 收集全部匹配前缀，按长度降序（Composer 的最长前缀优先）
        var matches: std.ArrayListUnmanaged(ComposerPsr4Prefix) = .empty;
        defer matches.deinit(self.allocator);
        for (self.prefixes.items) |p| {
            if (class_name.len < p.prefix.len) continue;
            if (!std.mem.eql(u8, class_name[0..p.prefix.len], p.prefix)) continue;
            try matches.append(self.allocator, p);
        }
        std.mem.sort(ComposerPsr4Prefix, matches.items, {}, struct {
            fn lessThan(_: void, a: ComposerPsr4Prefix, b: ComposerPsr4Prefix) bool {
                return a.prefix.len > b.prefix.len;
            }
        }.lessThan);

        for (matches.items) |bp| {
            const rel = class_name[bp.prefix.len..];
            for (bp.dirs) |dir| {
                const path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.php", .{ dir, rel });
                // `\` → `/`（PSR-4 命名空间分隔符）
                for (path[dir.len + 1 ..]) |*ch| {
                    if (ch.* == '\\') ch.* = '/';
                }
                // ★AOT-CODEGEN-027：必须按**普通文件**探测（access 对目录也成立，
                //   否则 `.../data/` 这类目录会被当成单元，编译期报 IsDir）。
                var f = cwd.openFile(io, path, .{}) catch {
                    self.allocator.free(path);
                    continue;
                };
                f.close(io);
                return path;
            }
        }
        return null;
    }
};

const CaPathCtx = struct {
    vendor_dir: []const u8,
    base_dir: []const u8,
    composer_dir: []const u8,
};

fn caSkipWs(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            ' ', '\t', '\r', '\n' => {},
            else => break,
        }
    }
    return i;
}

/// 解析 PHP 单引号字符串（处理 `\\` 与 `\'`）。
fn caParseQuoted(src: []const u8, start: usize, allocator: Allocator) !?struct { value: []const u8, next: usize } {
    if (start >= src.len or src[start] != '\'') return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i = start + 1;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (ch == '\\' and i + 1 < src.len) {
            const nxt = src[i + 1];
            if (nxt == '\\' or nxt == '\'') {
                try out.append(allocator, nxt);
                i += 1;
                continue;
            }
        }
        if (ch == '\'') {
            return .{ .value = try out.toOwnedSlice(allocator), .next = i + 1 };
        }
        try out.append(allocator, ch);
    }
    out.deinit(allocator);
    return null;
}

/// 解析 Composer 路径表达式：`$vendorDir . '/x' . '/y.php'` / `__DIR__` / 字符串字面量。
fn caEvalPathExpr(src: []const u8, start: usize, ctx: CaPathCtx, allocator: Allocator) !?struct { value: []const u8, next: usize } {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i = start;
    var expect_term = true;
    while (true) {
        i = caSkipWs(src, i);
        if (expect_term) {
            if (std.mem.startsWith(u8, src[i..], "$vendorDir")) {
                try out.appendSlice(allocator, ctx.vendor_dir);
                i += "$vendorDir".len;
            } else if (std.mem.startsWith(u8, src[i..], "$baseDir")) {
                try out.appendSlice(allocator, ctx.base_dir);
                i += "$baseDir".len;
            } else if (std.mem.startsWith(u8, src[i..], "__DIR__")) {
                try out.appendSlice(allocator, ctx.composer_dir);
                i += "__DIR__".len;
            } else if (i < src.len and src[i] == '\'') {
                const q = (try caParseQuoted(src, i, allocator)) orelse {
                    out.deinit(allocator);
                    return null;
                };
                defer allocator.free(q.value);
                try out.appendSlice(allocator, q.value);
                i = q.next;
            } else {
                out.deinit(allocator);
                return null;
            }
            expect_term = false;
        } else if (i < src.len and src[i] == '.') {
            i += 1;
            expect_term = true;
        } else break;
    }
    return .{ .value = try out.toOwnedSlice(allocator), .next = i };
}

/// 解析 `array(<path>, <path>, ...)`。
fn caParseDirArray(src: []const u8, start: usize, ctx: CaPathCtx, allocator: Allocator) !?struct { dirs: []const []const u8, next: usize } {
    var i = caSkipWs(src, start);
    if (!std.mem.startsWith(u8, src[i..], "array")) return null;
    i += "array".len;
    i = caSkipWs(src, i);
    if (i >= src.len or src[i] != '(') return null;
    i += 1;
    var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    while (true) {
        i = caSkipWs(src, i);
        if (i < src.len and src[i] == ')') {
            i += 1;
            break;
        }
        const p = (try caEvalPathExpr(src, i, ctx, allocator)) orelse {
            for (dirs.items) |d| allocator.free(d);
            dirs.deinit(allocator);
            return null;
        };
        try dirs.append(allocator, p.value);
        i = caSkipWs(src, p.next);
        if (i < src.len and src[i] == ',') i += 1;
    }
    return .{ .dirs = try dirs.toOwnedSlice(allocator), .next = i };
}

/// 解析 Composer 生成的 `return array('key' => expr, ...)` 文件。
fn caParseAutoloadMap(allocator: Allocator, src: []const u8, composer_dir: []const u8, out: *ComposerAutoload, is_psr4: bool) !void {
    const vendor_dir = std.fs.path.dirname(composer_dir) orelse composer_dir;
    const ctx = CaPathCtx{
        .vendor_dir = vendor_dir,
        .base_dir = std.fs.path.dirname(vendor_dir) orelse vendor_dir,
        .composer_dir = composer_dir,
    };
    const marker = "return array";
    const mi = std.mem.indexOf(u8, src, marker) orelse return;
    var i = caSkipWs(src, mi + marker.len);
    if (i >= src.len or src[i] != '(') return;
    i += 1;
    while (true) {
        i = caSkipWs(src, i);
        if (i >= src.len or src[i] == ')') break;
        if (src[i] == ',') {
            i += 1;
            continue;
        }
        const key = (try caParseQuoted(src, i, allocator)) orelse return;
        i = caSkipWs(src, key.next);
        if (!std.mem.startsWith(u8, src[i..], "=>")) {
            allocator.free(key.value);
            return;
        }
        i = caSkipWs(src, i + 2);
        if (is_psr4) {
            if (std.mem.startsWith(u8, src[i..], "array")) {
                const arr = (try caParseDirArray(src, i, ctx, allocator)) orelse {
                    allocator.free(key.value);
                    return;
                };
                try out.prefixes.append(allocator, .{ .prefix = key.value, .dirs = arr.dirs });
                i = arr.next;
            } else {
                const p = (try caEvalPathExpr(src, i, ctx, allocator)) orelse {
                    allocator.free(key.value);
                    return;
                };
                const dirs = try allocator.alloc([]const u8, 1);
                dirs[0] = p.value;
                try out.prefixes.append(allocator, .{ .prefix = key.value, .dirs = dirs });
                i = p.next;
            }
        } else {
            const p = (try caEvalPathExpr(src, i, ctx, allocator)) orelse {
                allocator.free(key.value);
                return;
            };
            try out.classmap.put(key.value, p.value);
            i = p.next;
        }
    }
}

