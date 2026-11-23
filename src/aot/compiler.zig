//! AOT Compiler Main Entry Point
//!
//! This module provides the main AOT compiler structure that orchestrates
//! the entire compilation pipeline from PHP source to native executable.
//!
//! ## Compilation Pipeline
//!
//! 1. Parse PHP source code into AST
//! 2. Perform type inference on AST
//! 3. Generate IR from typed AST
//! 4. Optimize IR (constant folding, dead code elimination)
//! 5. Generate native code via LLVM
//! 6. Link with runtime library to produce executable
//!
//! ## Usage
//!
//! ```zig
//! var compiler = try AOTCompiler.init(allocator, options);
//! defer fc.deinit();
//!
//! try fc.compile();
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

// ============================================================================
// Syntax Mode Types (local definitions for AOT module independence)
// ============================================================================

/// 语法模式枚举
/// Defines the syntax style for variable declarations and property access
pub const SyntaxMode = enum {
    /// PHP 风格: $var, $obj->prop, $obj->method()
    php,
    /// Go 风格: var, obj.prop, obj.method()
    go,

    /// Parse a syntax mode from a string
    /// Returns null if the string doesn't match any valid mode
    pub fn fromString(str: []const u8) ?SyntaxMode {
        if (std.mem.eql(u8, str, "php")) return .php;
        if (std.mem.eql(u8, str, "go")) return .go;
        return null;
    }

    /// Convert the syntax mode to its string representation
    pub fn toString(self: SyntaxMode) []const u8 {
        return switch (self) {
            .php => "php",
            .go => "go",
        };
    }
};

/// 语法模式配置
/// Configuration for syntax mode behavior
pub const SyntaxConfig = struct {
    /// The active syntax mode
    mode: SyntaxMode = .php,
    /// 是否允许混合模式（文件级别切换）
    allow_mixed_mode: bool = true,
    /// 错误消息使用的语法风格
    error_display_mode: SyntaxMode = .php,

    /// Initialize a SyntaxConfig with the specified mode
    /// Sets error_display_mode to match the specified mode
    pub fn init(mode: SyntaxMode) SyntaxConfig {
        return .{
            .mode = mode,
            .error_display_mode = mode,
        };
    }

    /// Check if the current mode is PHP
    pub fn isPhpMode(self: SyntaxConfig) bool {
        return self.mode == .php;
    }

    /// Check if the current mode is Go
    pub fn isGoMode(self: SyntaxConfig) bool {
        return self.mode == .go;
    }
};

// AOT module imports
const Diagnostics = @import("diagnostics.zig");
const DiagnosticEngine = Diagnostics.DiagnosticEngine;
const SourceLocation = Diagnostics.SourceLocation;
const IR = @import("ir.zig");
const IRGenerator = @import("ir_generator.zig").IRGenerator;
const SymbolTableMod = @import("symbol_table.zig");
const SymbolTable = SymbolTableMod.SymbolTable;
const TypeInferenceMod = @import("type_inference.zig");
const TypeInferencer = TypeInferenceMod.TypeInferencer;
const OptimizerMod = @import("optimizer.zig");
const IROptimizer = OptimizerMod.IROptimizer;
const IROptimizeLevel = OptimizerMod.OptimizeLevel;
const NativeLinkerMod = @import("native_linker.zig");
const NativeLinker = NativeLinkerMod.NativeLinker;
const NativeLinkerConfig = NativeLinkerMod.NativeLinkerConfig;

// Root module for shared types
const root = @import("root.zig");

// IR Generator types (for Node definition)
const IRGeneratorMod = @import("ir_generator.zig");

// ============================================================================
// Compile Options
// ============================================================================

pub const LoweringPolicy = enum {
    warn,
    @"error",

    pub fn fromString(str: []const u8) ?LoweringPolicy {
        if (std.mem.eql(u8, str, "warn")) return .warn;
        if (std.mem.eql(u8, str, "error")) return .@"error";
        return null;
    }

    pub fn toString(self: LoweringPolicy) []const u8 {
        return switch (self) {
            .warn => "warn",
            .@"error" => "error",
        };
    }
};

/// AOT Compiler configuration options
pub const CompileOptions = struct {
    /// Input PHP source file path
    input_file: []const u8,
    /// Output executable file path (optional, defaults to input name without .php)
    output_file: ?[]const u8 = null,
    /// Target platform triple
    target: Target = Target.native(),
    /// Optimization level (默认 ReleaseSmall 以减少编译期内存占用)
    optimize_level: OptimizeLevel = .release_small,
    /// Generate fully static linked executable
    static_link: bool = true,
    /// Generate debug information (默认关闭以减少编译期内存占用)
    debug_info: bool = false,
    /// Whether to invoke Zig to produce the final executable
    link_executable: bool = true,
    /// Dump generated IR for debugging
    dump_ir: bool = false,
    emit_ir_path: ?[]const u8 = null,
    /// Dump parsed AST for debugging
    dump_ast: bool = false,
    dump_zig: bool = false,
    dump_zig_path: ?[]const u8 = null,
    emit_asm_path: ?[]const u8 = null,
    emit_llvm_ir_path: ?[]const u8 = null,
    emit_llvm_bc_path: ?[]const u8 = null,
    mcpu: ?[]const u8 = null,
    extra_zig_flags: []const []const u8 = &.{},
    /// ★M3-2（D6=A）：是否给 go 程序插入抢占安全点（`--no-preempt` 关闭；非协程模块本就零开销）
    preempt: bool = true,
    timing: bool = false,
    timing_json_path: ?[]const u8 = null,
    /// Verbose output during compilation
    verbose: bool = false,
    /// Syntax mode for parsing (PHP or Go style)
    syntax_mode: SyntaxMode = .php,
    /// Behavior when encountering IR ops not supported by lowering
    lowering_policy: LoweringPolicy = .@"error",
    verify_ir: bool = false,
    fallback_on_opt_fail: bool = true,
    pass_overrides: PassOverrides = .{},
    /// ★P0：匿名类编号基准（多文件编译时按文件分配独立段）
    anon_class_id_base: u32 = 0,
    /// ★P0 include/require 静态闭环：多文件模式由合并期改写单元调用
    multi_file_aot: bool = false,
    /// ★AOT-CODEGEN-027：类级静态加载（解析 Composer PSR-4/classmap 并把静态类引用
    ///   的文件递归并入编译图）。默认关闭：全量传递闭包的文件数与编译耗时显著，
    ///   由 `--class-static-load` 显式开启。
    class_static_load: bool = false,

    /// Get the output file path, deriving from input if not specified
    pub fn getOutputPath(self: *const CompileOptions, allocator: Allocator) ![]const u8 {
        if (self.output_file) |out| {
            return try allocator.dupe(u8, out);
        }

        // 宪法规则：AOT 编译产物必须以 aot_compile_{filename} 命名，防止误删 PHP 源代码
        const input = self.input_file;
        if (std.mem.endsWith(u8, input, ".php") and input.len > 4) {
            const dir = std.fs.path.dirname(input);
            const basename = std.fs.path.stem(input);
            if (dir) |d| {
                return try std.fmt.allocPrint(allocator, "{s}/aot_compile_{s}", .{ d, basename });
            } else {
                return try std.fmt.allocPrint(allocator, "aot_compile_{s}", .{basename});
            }
        }

        // 如果没有.php后缀，添加默认后缀
        if (self.target.os == .windows) {
            return try std.fmt.allocPrint(allocator, "{s}.exe", .{input});
        }
        return try allocator.dupe(u8, input);
    }
};

pub const PassOverrides = struct {
    dead_code_elimination: ?bool = null,
    constant_propagation: ?bool = null,
    box_unbox_elim: ?bool = null,
    function_inlining: ?bool = null,
    type_specialization: ?bool = null,
    cse: ?bool = null,
    licm: ?bool = null,
    strength_reduction: ?bool = null,
    mem2reg: ?bool = null,
    loop_unroll: ?bool = null,
    cfg_cleanup: ?bool = null,
    inline_threshold: ?u32 = null,
    unroll_factor: ?u32 = null,
    max_iterations: ?u32 = null,
};

// ============================================================================
// Optimization Level
// ============================================================================

/// Optimization levels for AOT compilation
pub const OptimizeLevel = enum {
    /// Debug mode: no optimizations, full debug info
    debug,
    /// Release safe: optimizations with safety checks
    release_safe,
    /// Release fast: maximum performance optimizations
    release_fast,
    /// Release small: optimize for binary size
    release_small,

    pub fn toString(self: OptimizeLevel) []const u8 {
        return switch (self) {
            .debug => "debug",
            .release_safe => "release-safe",
            .release_fast => "release-fast",
            .release_small => "release-small",
        };
    }

    pub fn fromString(str: []const u8) ?OptimizeLevel {
        if (std.mem.eql(u8, str, "debug")) return .debug;
        if (std.mem.eql(u8, str, "release-safe")) return .release_safe;
        if (std.mem.eql(u8, str, "release-fast")) return .release_fast;
        if (std.mem.eql(u8, str, "release-small")) return .release_small;
        return null;
    }

    /// Convert to IR optimizer level
    pub fn toIROptimizeLevel(self: OptimizeLevel) IROptimizeLevel {
        return switch (self) {
            .debug => .none,
            .release_safe => .basic,
            .release_fast => .aggressive,
            .release_small => .size,
        };
    }
};

// ============================================================================
// Target Platform
// ============================================================================

/// Target platform specification
pub const Target = struct {
    arch: Arch,
    os: OS,
    abi: ABI,

    pub const Arch = enum {
        x86_64,
        aarch64,
        arm,

        pub fn toString(self: Arch) []const u8 {
            return switch (self) {
                .x86_64 => "x86_64",
                .aarch64 => "aarch64",
                .arm => "arm",
            };
        }
    };

    pub const OS = enum {
        linux,
        macos,
        windows,

        pub fn toString(self: OS) []const u8 {
            return switch (self) {
                .linux => "linux",
                .macos => "macos",
                .windows => "windows",
            };
        }
    };

    pub const ABI = enum {
        gnu,
        musl,
        msvc,
        none,

        pub fn toString(self: ABI) []const u8 {
            return switch (self) {
                .gnu => "gnu",
                .musl => "musl",
                .msvc => "msvc",
                .none => "none",
            };
        }
    };

    /// Get the native target for the current platform
    pub fn native() Target {
        const builtin = @import("builtin");
        return .{
            .arch = switch (builtin.cpu.arch) {
                .x86_64 => .x86_64,
                .aarch64 => .aarch64,
                .arm => .arm,
                else => .x86_64, // Default fallback
            },
            .os = switch (builtin.os.tag) {
                .linux => .linux,
                .macos => .macos,
                .windows => .windows,
                else => .linux, // Default fallback
            },
            .abi = switch (builtin.os.tag) {
                .linux => .gnu,
                .macos => .none,
                .windows => .msvc,
                else => .gnu,
            },
        };
    }

    /// Parse target from triple string (e.g., "x86_64-linux-gnu")
    pub fn fromString(triple: []const u8) !Target {
        var it = std.mem.splitScalar(u8, triple, '-');

        const arch_str = it.next() orelse return error.InvalidTarget;
        const os_str = it.next() orelse return error.InvalidTarget;
        const abi_str = it.next();

        const arch: Arch = if (std.mem.eql(u8, arch_str, "x86_64"))
            .x86_64
        else if (std.mem.eql(u8, arch_str, "aarch64"))
            .aarch64
        else if (std.mem.eql(u8, arch_str, "arm"))
            .arm
        else
            return error.InvalidTarget;

        const os: OS = if (std.mem.eql(u8, os_str, "linux"))
            .linux
        else if (std.mem.eql(u8, os_str, "macos") or std.mem.eql(u8, os_str, "darwin"))
            .macos
        else if (std.mem.eql(u8, os_str, "windows"))
            .windows
        else
            return error.InvalidTarget;

        const abi: ABI = if (abi_str) |s| blk: {
            if (std.mem.eql(u8, s, "gnu")) break :blk .gnu;
            if (std.mem.eql(u8, s, "musl")) break :blk .musl;
            if (std.mem.eql(u8, s, "msvc")) break :blk .msvc;
            break :blk .none;
        } else switch (os) {
            .linux => .gnu,
            .macos => .none,
            .windows => .msvc,
        };

        return .{ .arch = arch, .os = os, .abi = abi };
    }

    /// Convert target to triple string
    pub fn toTriple(self: Target, allocator: Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{
            self.arch.toString(),
            self.os.toString(),
            self.abi.toString(),
        });
    }

    /// Convert to CodeGen target
    pub fn toCodeGenTarget(self: Target) void {
        _ = self;
    }
};

/// List of all supported target platforms
pub const supported_targets = [_][]const u8{
    "x86_64-linux-gnu",
    "x86_64-linux-musl",
    "aarch64-linux-gnu",
    "aarch64-linux-musl",
    "x86_64-macos-none",
    "aarch64-macos-none",
    "x86_64-windows-msvc",
    "aarch64-windows-msvc",
};

/// Print list of supported targets to stdout
pub fn listTargets(writer: anytype) !void {
    try writer.writeAll("Supported target platforms:\n\n");
    for (supported_targets) |target| {
        try writer.print("  {s}\n", .{target});
    }
    try writer.writeAll("\nUse --target=<triple> to specify a target platform.\n");
}

// ============================================================================
// Compilation Result
// ============================================================================

/// Result of a compilation operation
pub const CompileResult = struct {
    /// Whether compilation succeeded
    success: bool,
    /// Output file path (if successful)
    output_path: ?[]const u8,
    /// Number of errors encountered
    error_count: u32,
    /// Number of warnings encountered
    warning_count: u32,
    /// Generated IR module (if dump_ir was requested)
    ir_module: ?*IR.Module,

    pub fn succeeded(output_path: []const u8) CompileResult {
        return .{
            .success = true,
            .output_path = output_path,
            .error_count = 0,
            .warning_count = 0,
            .ir_module = null,
        };
    }

    pub fn failed(error_count: u32, warning_count: u32) CompileResult {
        return .{
            .success = false,
            .output_path = null,
            .error_count = error_count,
            .warning_count = warning_count,
            .ir_module = null,
        };
    }
};

/// Compilation error types
pub const CompileError = error{
    FileNotFound,
    FileReadError,
    ParseError,
    TypeInferenceError,
    IRGenerationError,
    CodeGenerationError,
    LinkError,
    OutputWriteError,
    InvalidTarget,
    OutOfMemory,
};

// ============================================================================
// AOT Compiler
// ============================================================================

/// AOT Compiler - Main entry point for PHP to native compilation
pub const AOTCompiler = struct {
    allocator: Allocator,
    io: std.Io,
    options: CompileOptions,
    diagnostics: *DiagnosticEngine,
    symbol_table: ?*SymbolTable,
    type_inferencer: ?*TypeInferencer,
    ir_generator: ?*IRGenerator,
    optimizer: ?*IROptimizer,
    native_linker: ?*NativeLinker,
    syntax_config: SyntaxConfig,
    source: ?[]const u8,
    ast_nodes: ?[]const IRGeneratorMod.Node,
    root_index: u32,
    string_table: ?[]const []const u8,
    ir_module: ?*IR.Module,
    /// ★F-35（R-334）：`declare(strict_types=1)` 位（multi_file_compiler 由 Parser 读入透传，
    ///   generateIR 成功后写入 IR Module；nlk 在 ret 收口点读取分流 strict/coerce）。
    strict_types: bool = false,
    const Self = @This();

    /// Initialize a new AOT compiler
    pub fn init(allocator: Allocator, io: std.Io, options: CompileOptions) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        // Initialize diagnostics engine
        const diagnostics = try allocator.create(DiagnosticEngine);
        diagnostics.* = DiagnosticEngine.init(allocator);
        const base_dir = std.fs.path.dirname(options.input_file) orelse ".";
        try diagnostics.setPathBase(base_dir);

        // Initialize syntax config from options
        const syntax_config = SyntaxConfig.init(options.syntax_mode);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .diagnostics = diagnostics,
            .symbol_table = null,
            .type_inferencer = null,
            .ir_generator = null,
            .optimizer = null,
            .native_linker = null,
            .syntax_config = syntax_config,
            .source = null,
            .ast_nodes = null,
            .root_index = 0,
            .string_table = null,
            .ir_module = null,
        };

        return self;
    }

    /// Deinitialize and free all resources
    pub fn deinit(self: *Self) void {
        // Free IR module
        if (self.ir_module) |module| {
            module.deinit();
            self.allocator.destroy(module);
        }

        // Free IR generator
        if (self.ir_generator) |gen| {
            gen.deinit();
            self.allocator.destroy(gen);
        }

        // Free optimizer
        if (self.optimizer) |opt| {
            opt.deinit();
            self.allocator.destroy(opt);
        }

        // Free type inferencer
        if (self.type_inferencer) |ti| {
            self.allocator.destroy(ti);
        }

        // Free symbol table
        if (self.symbol_table) |st| {
            st.deinit();
            self.allocator.destroy(st);
        }

        // Free native linker
        if (self.native_linker) |nl| {
            nl.deinit();
            self.allocator.destroy(nl);
        }

        // Free AST nodes
        if (self.ast_nodes) |nodes| {
            self.allocator.free(nodes);
        }

        // Free string table
        if (self.string_table) |table| {
            for (table) |s| {
                self.allocator.free(s);
            }
            self.allocator.free(table);
        }

        // Free source
        if (self.source) |src| {
            self.allocator.free(src);
        }

        // Free diagnostics
        self.diagnostics.deinit();
        self.allocator.destroy(self.diagnostics);

        // Free self
        self.allocator.destroy(self);
    }

    /// Initialize compilation components
    fn initComponents(self: *Self) !void {
        // Initialize symbol table
        const symbol_table = try self.allocator.create(SymbolTable);
        symbol_table.* = try SymbolTable.init(self.allocator);
        self.symbol_table = symbol_table;

        // Initialize type inferencer
        const type_inferencer = try self.allocator.create(TypeInferencer);
        type_inferencer.* = TypeInferencer.init(self.allocator, symbol_table, self.diagnostics);
        self.type_inferencer = type_inferencer;

        // Initialize IR generator
        self.ir_generator = try self.allocator.create(IRGenerator);
        self.ir_generator.?.* = IRGenerator.init(
            self.allocator,
            symbol_table,
            type_inferencer,
            self.diagnostics,
        );
        self.ir_generator.?.anon_class_id_base = self.options.anon_class_id_base;
        self.ir_generator.?.multi_file_aot = self.options.multi_file_aot;

        // Initialize optimizer
        const optimizer = try self.allocator.create(IROptimizer);
        optimizer.* = IROptimizer.init(
            self.allocator,
            self.options.optimize_level.toIROptimizeLevel(),
            self.diagnostics,
        );
        optimizer.verify_ir = self.options.verify_ir;
        applyPassOverrides(&optimizer.config, self.options.pass_overrides);
        self.optimizer = optimizer;

        // Initialize native linker (for actual executable generation)
        const native_config = NativeLinkerConfig{
            .target = .{
                .arch = switch (self.options.target.arch) {
                    .x86_64 => .x86_64,
                    .aarch64 => .aarch64,
                    .arm => .arm,
                },
                .os = switch (self.options.target.os) {
                    .linux => .linux,
                    .macos => .macos,
                    .windows => .windows,
                },
                .abi = switch (self.options.target.abi) {
                    .gnu => .gnu,
                    .musl => .musl,
                    .msvc => .msvc,
                    .none => .none,
                },
            },
            .optimize_level = switch (self.options.optimize_level) {
                .debug => .debug,
                .release_safe => .release_safe,
                .release_fast => .release_fast,
                .release_small => .release_small,
            },
            .static_link = self.options.static_link,
            .debug_info = self.options.debug_info,
            .strip_symbols = self.options.optimize_level == .release_small,
            .mcpu = self.options.mcpu,
            .extra_zig_flags = self.options.extra_zig_flags,
            .preempt = self.options.preempt,
            .verbose = self.options.verbose,
            .lowering_policy = switch (self.options.lowering_policy) {
                .warn => .warn,
                .@"error" => .@"error",
            },
            .dump_zig = self.options.dump_zig,
            .dump_zig_path = self.options.dump_zig_path,
            .emit_asm_path = self.options.emit_asm_path,
            .emit_llvm_ir_path = self.options.emit_llvm_ir_path,
            .emit_llvm_bc_path = self.options.emit_llvm_bc_path,
        };
        self.native_linker = try NativeLinker.init(self.allocator, native_config, self.diagnostics);
    }

    fn applyPassOverrides(config: *OptimizerMod.PassConfig, o: PassOverrides) void {
        if (o.dead_code_elimination) |v| config.dead_code_elimination = v;
        if (o.constant_propagation) |v| config.constant_propagation = v;
        if (o.box_unbox_elim) |v| config.box_unbox_elim = v;
        if (o.function_inlining) |v| config.function_inlining = v;
        if (o.type_specialization) |v| config.type_specialization = v;
        if (o.cse) |v| config.cse = v;
        if (o.licm) |v| config.licm = v;
        if (o.strength_reduction) |v| config.strength_reduction = v;
        if (o.mem2reg) |v| config.mem2reg = v;
        if (o.loop_unroll) |v| config.loop_unroll = v;
        if (o.cfg_cleanup) |v| config.cfg_cleanup = v;
        if (o.inline_threshold) |v| config.inline_threshold = v;
        if (o.unroll_factor) |v| config.unroll_factor = v;
        if (o.max_iterations) |v| config.max_iterations = v;
    }

    /// Main compilation entry point
    pub fn compile(self: *Self) !CompileResult {
        var last_ts: std.Io.Timestamp = if (self.options.timing) std.Io.Timestamp.now(self.io, .awake) else undefined;
        var t_init: u64 = 0;
        var t_load: u64 = 0;
        var t_parse: u64 = 0;
        var t_ir: u64 = 0;
        var t_opt: u64 = 0;
        var t_codegen: u64 = 0;
        var t_link: u64 = 0;

        if (self.options.verbose) {
            self.printCompileInfo();
        }

        // Initialize all components
        try self.initComponents();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_init = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }

        // Step 1: Load and parse source file
        try self.loadSource();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_load = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        // Step 2: Parse source into AST
        try self.parseSource();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_parse = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        // Dump AST if requested
        if (self.options.dump_ast) {
            self.dumpAST();
        }

        // Step 3: Generate IR
        try self.generateIR();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_ir = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        // Step 4: Optimize IR
        try self.optimizeIR();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_opt = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        // Dump IR if requested (after optimization)
        if (self.options.dump_ir) {
            self.dumpIR();
        }
        if (self.options.emit_ir_path) |path| {
            if (path.len == 0) {
                const out = try self.options.getOutputPath(self.allocator);
                defer self.allocator.free(out);
                const derived = try std.fmt.allocPrint(self.allocator, "{s}.ir", .{out});
                defer self.allocator.free(derived);
                try self.emitIR(derived);
            } else {
                try self.emitIR(path);
            }
        }

        // Step 5: Generate native code
        try self.generateCode();
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_codegen = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        // Step 6: Link executable (or just generate Zig code)
        var output_path = try self.options.getOutputPath(self.allocator);
        try self.linkExecutable(output_path);
        if (self.options.timing) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            t_link = @intCast(last_ts.durationTo(now).nanoseconds);
            last_ts = now;
        }
        if (self.diagnostics.hasErrors()) {
            self.allocator.free(output_path);
            return CompileResult.failed(self.diagnostics.error_count, self.diagnostics.warning_count);
        }

        if (!self.options.link_executable) {
            if (self.options.dump_zig_path) |p| {
                const dup = try self.allocator.dupe(u8, p);
                self.allocator.free(output_path);
                output_path = dup;
            } else if (self.options.dump_zig) {
                const derived = try std.fmt.allocPrint(self.allocator, "{s}.zig", .{output_path});
                self.allocator.free(output_path);
                output_path = derived;
            }
        }

        if (self.options.verbose) {
            std.debug.print("Compilation successful: {s}\n", .{output_path});
        }

        if (self.options.timing) {
            try self.emitTimings(output_path, .{
                .init = t_init,
                .load = t_load,
                .parse = t_parse,
                .ir_gen = t_ir,
                .ir_opt = t_opt,
                .codegen = t_codegen,
                .link = t_link,
            });
        }

        return CompileResult.succeeded(output_path);
    }

    /// Print compilation information (verbose mode)
    fn printCompileInfo(self: *const Self) void {
        std.debug.print("AOT Compiler starting...\n", .{});
        std.debug.print("  Input file: {s}\n", .{self.options.input_file});
        if (self.options.output_file) |out| {
            std.debug.print("  Output file: {s}\n", .{out});
        }
        if (self.options.target.toTriple(self.allocator)) |target_triple| {
            defer self.allocator.free(target_triple);
            std.debug.print("  Target: {s}\n", .{target_triple});
        } else |_| {
            std.debug.print("  Target: native\n", .{});
        }
        std.debug.print("  Optimize: {s}\n", .{self.options.optimize_level.toString()});
        std.debug.print("  Static link: {}\n", .{self.options.static_link});
        std.debug.print("  Debug info: {}\n", .{self.options.debug_info});
        std.debug.print("  Syntax mode: {s}\n", .{self.options.syntax_mode.toString()});
        std.debug.print("  Lowering policy: {s}\n", .{self.options.lowering_policy.toString()});
    }

    /// Load source file
    fn loadSource(self: *Self) !void {
        // 如果源码已通过 setSource() 设置，跳过文件加载
        if (self.source != null) return;

        const file = std.Io.Dir.cwd().openFile(self.io, self.options.input_file, .{}) catch |err| {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "cannot open file: {s}",
                .{@errorName(err)},
            );
            return;
        };
        defer file.close(self.io);

        const file_stat = try file.stat(self.io);
        const file_size: usize = @intCast(file_stat.size);
        const source = try self.allocator.alloc(u8, file_size);
        errdefer self.allocator.free(source);

        _ = try file.readPositionalAll(self.io, source, 0);

        self.source = source;

        // Set source for diagnostic context
        try self.diagnostics.setSource(source);

        if (self.options.verbose) {
            std.debug.print("  Loaded {d} bytes from {s}\n", .{ file_size, self.options.input_file });
        }
    }

    /// Set source code manually
    pub fn setSource(self: *Self, source: []const u8) !void {
        if (self.source) |s| {
            self.allocator.free(s);
        }
        self.source = try self.allocator.dupe(u8, source);
        try self.diagnostics.setSource(self.source.?);
    }

    /// Set pre-parsed AST nodes and string table
    /// This is used when the parser is invoked externally (e.g., from main.zig)
    pub fn setAST(self: *Self, nodes: []const IRGeneratorMod.Node, string_table: []const []const u8, root_index: u32) !void {
        // Copy nodes to our allocator
        const owned_nodes = try self.allocator.alloc(IRGeneratorMod.Node, nodes.len);
        @memcpy(owned_nodes, nodes);
        self.ast_nodes = owned_nodes;
        self.root_index = root_index;

        // Copy string table to our allocator
        const owned_table = try self.allocator.alloc([]const u8, string_table.len);
        for (string_table, 0..) |s, i| {
            owned_table[i] = try self.allocator.dupe(u8, s);
        }
        self.string_table = owned_table;

        if (self.options.verbose) {
            std.debug.print("  AST set: {d} nodes, {d} strings, root_index = {d}\n", .{ nodes.len, string_table.len, root_index });
        }
    }

    /// Parse source into AST
    /// Integrates with the compiler module's parser
    fn parseSource(self: *Self) !void {
        if (self.source == null) {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "no source loaded",
                .{},
            );
            return;
        }

        // If AST was already set externally, skip parsing
        if (self.ast_nodes != null and self.string_table != null) {
            if (self.options.verbose) {
                std.debug.print("  Using pre-set AST: {d} nodes, {d} strings\n", .{
                    self.ast_nodes.?.len,
                    self.string_table.?.len,
                });
            }
            return;
        }

        // AOT 编译器目前需要外部提供 AST
        // 这是因为 Parser 在 compiler 模块中，而 AOT 在独立模块中
        // 为了避免循环依赖，Parser 集成需要在 main.zig 中完成
        self.diagnostics.reportError(
            .{ .file = self.options.input_file },
            "parser integration required - AOT compiler needs pre-parsed AST from main.zig",
            .{},
        );
    }

    /// Generate IR from AST
    fn generateIR(self: *Self) !void {
        if (self.ast_nodes == null or self.string_table == null) {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "no AST available for IR generation",
                .{},
            );
            return;
        }

        if (self.options.verbose) {
            std.debug.print("  Generating IR from root index {d}...\n", .{self.root_index});
        }

        const ir_gen = self.ir_generator orelse {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "IR generator not initialized",
                .{},
            );
            return;
        };

        // Generate IR module using the correct root index
        const rel_path = self.diagnostics.relativizePath(self.options.input_file);
        const abs_path = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.options.input_file, self.allocator) catch self.options.input_file;
        self.ir_module = ir_gen.generateFromRoot(
            self.ast_nodes.?,
            self.string_table.?,
            self.source.?,
            self.root_index,
            rel_path,
            abs_path,
        ) catch |err| {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "IR generation failed: {s}",
                .{@errorName(err)},
            );
            return;
        };

        if (self.options.verbose) {
            if (self.ir_module) |module| {
                std.debug.print("  IR generation completed: {d} functions\n", .{module.functions.items.len});
            }
        }
        // ★F-35（R-334）：strict_types 位写入 Module（nlk ret 收口点分流依据）
        if (self.ir_module) |module| {
            module.strict_types = self.strict_types;
        }
    }

    /// Optimize IR using configured optimization passes
    fn optimizeIR(self: *Self) !void {
        if (self.ir_module == null) {
            // No IR to optimize, skip silently
            return;
        }

        const optimizer = self.optimizer orelse {
            // No optimizer configured, skip optimization
            return;
        };

        if (self.options.verbose) {
            std.debug.print("  Optimizing IR ({s})...\n", .{self.options.optimize_level.toString()});
        }

        // Run optimization passes
        optimizer.optimize(self.ir_module.?) catch |err| {
            if (!self.options.fallback_on_opt_fail) {
                self.diagnostics.reportError(
                    .{ .file = self.options.input_file },
                    "IR optimization failed: {s}",
                    .{@errorName(err)},
                );
                return;
            }

            const original = optimizer.config;
            var fallback = original;
            fallback.function_inlining = false;
            fallback.type_specialization = false;
            fallback.licm = false;
            fallback.loop_unroll = false;
            fallback.strength_reduction = false;
            optimizer.config = fallback;
            optimizer.resetStats();

            optimizer.optimize(self.ir_module.?) catch |err2| {
                self.diagnostics.reportError(
                    .{ .file = self.options.input_file },
                    "IR optimization failed (fallback also failed): {s}",
                    .{@errorName(err2)},
                );
                return;
            };

            self.diagnostics.reportWarning(
                .{ .file = self.options.input_file },
                "IR optimization failed ({s}); fell back to conservative pass config",
                .{@errorName(err)},
            );
        };

        // Print optimization statistics in verbose mode
        if (self.options.verbose) {
            const stats = optimizer.getStats();
            std.debug.print("  Optimization completed:\n", .{});
            std.debug.print("    - Dead instructions removed: {d}\n", .{stats.dead_instructions_removed});
            std.debug.print("    - Dead instructions kept for warnings: {d}\n", .{stats.dead_instructions_kept_for_warnings});
            std.debug.print("    - Dead blocks removed: {d}\n", .{stats.dead_blocks_removed});
            std.debug.print("    - Constants propagated: {d}\n", .{stats.constants_propagated});
            std.debug.print("    - Functions inlined: {d}\n", .{stats.functions_inlined});
            std.debug.print("    - CSE eliminations: {d}\n", .{stats.cse_eliminations});
            std.debug.print("    - Passes run: {d}\n", .{stats.passes_run});
        }
    }

    /// Generate native code from IR
    fn generateCode(self: *Self) !void {
        if (self.ir_module == null) {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "no IR module available for code generation",
                .{},
            );
            return;
        }

        if (self.options.verbose) {
            std.debug.print("  Code generation phase skipped (handled by linker).\n", .{});
        }
    }

    /// Link executable
    fn linkExecutable(self: *Self, output_path: []const u8) !void {
        if (self.options.verbose) {
            if (self.options.link_executable) {
                std.debug.print("  Linking executable: {s}\n", .{output_path});
            } else {
                std.debug.print("  Generating Zig code (skip link): {s}\n", .{output_path});
            }
        }

        const native_linker = self.native_linker orelse {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "native linker not initialized",
                .{},
            );
            return;
        };

        const ir_module = self.ir_module orelse {
            self.diagnostics.reportError(
                .{ .file = self.options.input_file },
                "no IR module available for linking",
                .{},
            );
            return;
        };

        // Pass AST data to native linker for AST-direct code generation
        native_linker.ast_nodes = self.ast_nodes;
        native_linker.string_table = self.string_table;

        // 生成 Zig 代码
        const zig_code = native_linker.generateZigCode(ir_module) catch |err| {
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
            return;
        };
        defer self.allocator.free(zig_code);

        if (self.options.verbose) {
            std.debug.print("  Generated Zig code ({d} bytes)\n", .{zig_code.len});
        }

        if (self.options.dump_zig or self.options.dump_zig_path != null) {
            const dump_path = if (self.options.dump_zig_path) |p|
                p
            else
                try std.fmt.allocPrint(self.allocator, "{s}.zig", .{output_path});
            defer if (self.options.dump_zig_path == null) self.allocator.free(dump_path);

            const f = try std.Io.Dir.cwd().createFile(self.io, dump_path, .{});
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, zig_code);
        }

        if (self.options.link_executable) {
            native_linker.compileToExecutable(zig_code, output_path) catch |err| {
                self.diagnostics.reportError(
                    .{ .file = self.options.input_file },
                    "executable generation failed: {s}",
                    .{@errorName(err)},
                );
                return;
            };
        }

        if (self.options.verbose) {
            if (self.options.link_executable) {
                std.debug.print("  Linking completed.\n", .{});
            } else {
                std.debug.print("  Zig code generation completed.\n", .{});
            }
        }
    }

    /// Dump AST for debugging
    fn dumpAST(self: *const Self) void {
        std.debug.print("\n=== AST Dump ===\n", .{});

        if (self.ast_nodes) |nodes| {
            std.debug.print("Total nodes: {d}\n", .{nodes.len});

            const max_nodes = @min(nodes.len, 20);
            for (nodes[0..max_nodes], 0..) |node, i| {
                std.debug.print("  Node {d}: tag={s}\n", .{ i, @tagName(node.tag) });
            }

            if (nodes.len > 20) {
                std.debug.print("  ... and {d} more nodes\n", .{nodes.len - 20});
            }
        } else {
            std.debug.print("No AST nodes available.\n", .{});
        }

        if (self.string_table) |table| {
            std.debug.print("String table size: {d}\n", .{table.len});
        }

        std.debug.print("=== End AST ===\n\n", .{});
    }

    /// Dump IR for debugging
    fn dumpIR(self: *const Self) void {
        std.debug.print("\n=== IR Dump ===\n", .{});

        if (self.ir_module) |module| {
            // Serialize and print IR
            const ir_text = IR.serializeModule(self.allocator, module) catch |err| {
                std.debug.print("IR serialization error: {s}\n", .{@errorName(err)});
                std.debug.print("=== End IR ===\n\n", .{});
                return;
            };
            defer self.allocator.free(ir_text);

            std.debug.print("{s}", .{ir_text});
        } else {
            std.debug.print("No IR module available.\n", .{});
        }

        std.debug.print("=== End IR ===\n\n", .{});
    }

    const CompileTimings = struct {
        init: u64,
        load: u64,
        parse: u64,
        ir_gen: u64,
        ir_opt: u64,
        codegen: u64,
        link: u64,
    };

    fn emitIR(self: *const Self, path: []const u8) !void {
        const module = self.ir_module orelse return;
        const ir_text = try IR.serializeModule(self.allocator, module);
        defer self.allocator.free(ir_text);

        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{});
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, ir_text);
    }

    fn emitTimings(self: *const Self, output_path: []const u8, t: CompileTimings) !void {
        const total: u64 = t.init + t.load + t.parse + t.ir_gen + t.ir_opt + t.codegen + t.link;

        if (self.options.timing_json_path) |path| {
            const file = try std.Io.Dir.cwd().createFile(self.io, path, .{});
            defer file.close(self.io);
            const json_line = try std.fmt.allocPrint(
                self.allocator,
                "{{\"output\":\"{s}\",\"init_ns\":{d},\"load_ns\":{d},\"parse_ns\":{d},\"ir_gen_ns\":{d},\"ir_opt_ns\":{d},\"codegen_ns\":{d},\"link_ns\":{d},\"total_ns\":{d}}}\n",
                .{ output_path, t.init, t.load, t.parse, t.ir_gen, t.ir_opt, t.codegen, t.link, total },
            );
            defer self.allocator.free(json_line);
            try file.writeStreamingAll(self.io, json_line);
            return;
        }

        std.debug.print(
            "AOT timing (ms): init={d:.3} load={d:.3} parse={d:.3} ir_gen={d:.3} ir_opt={d:.3} codegen={d:.3} link={d:.3} total={d:.3}\n",
            .{
                @as(f64, @floatFromInt(t.init)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.load)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.parse)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.ir_gen)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.ir_opt)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.codegen)) / 1_000_000.0,
                @as(f64, @floatFromInt(t.link)) / 1_000_000.0,
                @as(f64, @floatFromInt(total)) / 1_000_000.0,
            },
        );
    }

    /// Compile to IR only (for testing/debugging)
    pub fn compileToIR(self: *Self) !?*IR.Module {
        try self.initComponents();
        try self.loadSource();
        if (self.diagnostics.hasErrors()) return null;

        try self.parseSource();
        if (self.diagnostics.hasErrors()) return null;

        try self.generateIR();
        if (self.diagnostics.hasErrors()) return null;

        // Optionally optimize IR
        try self.optimizeIR();
        if (self.diagnostics.hasErrors()) return null;

        return self.ir_module;
    }

    /// Get diagnostics engine
    pub fn getDiagnostics(self: *const Self) *DiagnosticEngine {
        return self.diagnostics;
    }

    /// Get syntax configuration
    pub fn getSyntaxConfig(self: *const Self) SyntaxConfig {
        return self.syntax_config;
    }

    /// Get syntax mode
    pub fn getSyntaxMode(self: *const Self) SyntaxMode {
        return self.options.syntax_mode;
    }

    /// ★F-35（R-334）：由 Parser 侧透传 `declare(strict_types=1)` 位
    pub fn setStrictTypes(self: *Self, v: bool) void {
        self.strict_types = v;
    }

    /// Check if compilation had errors
    pub fn hasErrors(self: *const Self) bool {
        return self.diagnostics.hasErrors();
    }

    /// Check if compilation had warnings
    pub fn hasWarnings(self: *const Self) bool {
        return self.diagnostics.hasWarnings();
    }

    /// Print all diagnostics to stderr
    pub fn printDiagnostics(self: *const Self) void {
        self.diagnostics.printToStderr();
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "CompileOptions.getOutputPath" {
    const allocator = std.testing.allocator;

    // Test with explicit output
    {
        const opts = CompileOptions{
            .input_file = "test.php",
            .output_file = "myapp",
        };
        const path = try opts.getOutputPath(allocator);
        defer allocator.free(path);
        try std.testing.expectEqualStrings("myapp", path);
    }

    // Test deriving from input
    {
        const opts = CompileOptions{
            .input_file = "hello.php",
        };
        const path = try opts.getOutputPath(allocator);
        defer allocator.free(path);
        // 宪法 §7.4.6：AOT 编译产物以 aot_compile_{filename} 命名（防误删 PHP 源）
        try std.testing.expectEqualStrings("aot_compile_hello", path);
    }

    // Test input without .php extension
    {
        const opts = CompileOptions{
            .input_file = "script",
        };
        const path = try opts.getOutputPath(allocator);
        defer allocator.free(path);
        try std.testing.expectEqualStrings("script", path);
    }
}

test "OptimizeLevel.fromString" {
    try std.testing.expectEqual(OptimizeLevel.debug, OptimizeLevel.fromString("debug").?);
    try std.testing.expectEqual(OptimizeLevel.release_safe, OptimizeLevel.fromString("release-safe").?);
    try std.testing.expectEqual(OptimizeLevel.release_fast, OptimizeLevel.fromString("release-fast").?);
    try std.testing.expectEqual(OptimizeLevel.release_small, OptimizeLevel.fromString("release-small").?);
    try std.testing.expect(OptimizeLevel.fromString("invalid") == null);
}

test "Target.native" {
    const target = Target.native();
    _ = target.arch.toString();
    _ = target.os.toString();
    _ = target.abi.toString();
}

test "Target.fromString" {
    const target = try Target.fromString("x86_64-linux-gnu");
    try std.testing.expectEqual(Target.Arch.x86_64, target.arch);
    try std.testing.expectEqual(Target.OS.linux, target.os);
    try std.testing.expectEqual(Target.ABI.gnu, target.abi);
}

test "Target.fromString macos" {
    const target = try Target.fromString("aarch64-macos-none");
    try std.testing.expectEqual(Target.Arch.aarch64, target.arch);
    try std.testing.expectEqual(Target.OS.macos, target.os);
    try std.testing.expectEqual(Target.ABI.none, target.abi);
}

test "Target.toTriple" {
    const allocator = std.testing.allocator;
    const target = Target{
        .arch = .x86_64,
        .os = .linux,
        .abi = .gnu,
    };
    const triple = try target.toTriple(allocator);
    defer allocator.free(triple);
    try std.testing.expectEqualStrings("x86_64-linux-gnu", triple);
}

test "CompileOptions default syntax mode is PHP" {
    const opts = CompileOptions{
        .input_file = "test.php",
    };
    try std.testing.expectEqual(SyntaxMode.php, opts.syntax_mode);
}

test "CompileOptions with Go syntax mode" {
    const opts = CompileOptions{
        .input_file = "test.php",
        .syntax_mode = .go,
    };
    try std.testing.expectEqual(SyntaxMode.go, opts.syntax_mode);
}

test "AOTCompiler initializes syntax config from options" {
    const allocator = std.testing.allocator;

    // Test with PHP mode
    {
        const opts = CompileOptions{
            .input_file = "test.php",
            .syntax_mode = .php,
        };
        var aot_compiler = try AOTCompiler.init(allocator, undefined, opts);
        defer aot_compiler.deinit();

        try std.testing.expectEqual(SyntaxMode.php, aot_compiler.getSyntaxMode());
        try std.testing.expect(aot_compiler.getSyntaxConfig().isPhpMode());
    }

    // Test with Go mode
    {
        const opts = CompileOptions{
            .input_file = "test.php",
            .syntax_mode = .go,
        };
        var aot_compiler = try AOTCompiler.init(allocator, undefined, opts);
        defer aot_compiler.deinit();

        try std.testing.expectEqual(SyntaxMode.go, aot_compiler.getSyntaxMode());
        try std.testing.expect(aot_compiler.getSyntaxConfig().isGoMode());
    }
}
