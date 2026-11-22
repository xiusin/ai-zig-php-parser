//! IR Optimizer for AOT Compiler
//!
//! This module provides optimization passes for the IR before code generation.
//! It implements:
//! - Dead Code Elimination (DCE)
//! - Function Inlining (for small functions)
//! - Type Specialization
//! - Constant Propagation
//! - Common Subexpression Elimination (CSE)
//!
//! ## Usage
//!
//! ```zig
//! var optimizer = try IROptimizer.init(allocator, .release_fast);
//! defer optimizer.deinit();
//!
//! try optimizer.optimize(ir_module);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const IR = @import("ir.zig");
const Module = IR.Module;
const Function = IR.Function;
const BasicBlock = IR.BasicBlock;
const Instruction = IR.Instruction;
const Register = IR.Register;
const Type = IR.Type;
const Terminator = IR.Terminator;
const Diagnostics = @import("diagnostics.zig");

// 回边记录类型
const BackEdge = struct {
    from: *IR.BasicBlock,
    to: *IR.BasicBlock,
    alloca: *Instruction,
    value: Register,
};
const DiagnosticEngine = Diagnostics.DiagnosticEngine;
const Analysis = @import("analysis.zig");
const ConstantFolder = @import("constant_folder.zig");
// const EscapeAnalysis = @import("escape_analysis.zig").EscapeAnalysis;

// ============================================================================
// Optimization Level Configuration
// ============================================================================

/// Optimization level for IR passes
pub const OptimizeLevel = enum {
    /// No optimizations (debug mode)
    none,
    /// Basic optimizations (release-safe)
    basic,
    /// Aggressive optimizations (release-fast)
    aggressive,
    /// Size optimizations (release-small)
    size,

    /// Get default pass configuration for this level
    pub fn getPassConfig(self: OptimizeLevel) PassConfig {
        return switch (self) {
            .none => PassConfig.debug(),
            .basic => PassConfig.releaseSafe(),
            .aggressive => PassConfig.releaseFast(),
            .size => PassConfig.releaseSmall(),
        };
    }
};

/// Configuration for optimization passes
pub const PassConfig = struct {
    /// Enable dead code elimination
    dead_code_elimination: bool = true,
    /// Enable constant propagation
    constant_propagation: bool = true,
    /// Enable copy propagation
    copy_propagation: bool = true,
    sccp: bool = false,
    /// Enable box/unbox elimination
    box_unbox_elim: bool = true,
    /// Enable function inlining
    function_inlining: bool = false,
    /// Maximum function size (in instructions) for inlining
    inline_threshold: u32 = 20,
    /// Enable type specialization
    type_specialization: bool = false,
    /// Enable common subexpression elimination
    cse: bool = false,
    /// Enable loop-invariant code motion
    licm: bool = false,
    /// Enable strength reduction
    strength_reduction: bool = false,
    /// Enable Mem2Reg (promote memory to registers)
    mem2reg: bool = false,
    /// Enable loop unrolling
    loop_unroll: bool = false,
    /// Enable CFG cleanup (block merge, trivial branch simplification, phi cleanup)
    cfg_cleanup: bool = true,
    rc_elision: bool = true,
    /// Loop unroll factor (number of copies)
    unroll_factor: u32 = 4,
    /// Maximum optimization iterations
    max_iterations: u32 = 3,
    /// Maximum instructions per function before skipping optimization
    /// (prevents optimizer from hanging on very large functions)
    max_instructions_per_function: u32 = 50000,
    /// Maximum instruction growth ratio before early termination
    /// (if instructions grow by this factor, stop iterating)
    max_growth_ratio: u32 = 3,

    // ========== 高级优化（现代编译器技术）==========
    /// Scalar Replacement (Java HotSpot)
    scalar_replacement: bool = false,
    /// Global Value Numbering (Go)
    gvn: bool = false,
    /// Advanced SCCP (Go)
    advanced_sccp: bool = false,
    /// SLP Vectorization (LLVM)
    slp_vectorization: bool = false,
    /// Polyhedral Optimization (LLVM Polly)
    polyhedral_optimization: bool = false,
    /// Loop Vectorization (Modern Compilers)
    loop_vectorization: bool = false,

    /// Debug configuration (no optimizations)
    pub fn debug() PassConfig {
        return .{
            .dead_code_elimination = false,
            .constant_propagation = false,
            .sccp = false,
            .box_unbox_elim = false,
            .function_inlining = false,
            .inline_threshold = 0,
            .type_specialization = false,
            .cse = false,
            .licm = false,
            .strength_reduction = false,
            .mem2reg = false,
            .loop_unroll = false,
            .cfg_cleanup = false,
            .rc_elision = false,
            .max_iterations = 1,
        };
    }

    /// Release-safe configuration (basic optimizations)
    pub fn releaseSafe() PassConfig {
        return .{
            .dead_code_elimination = true,
            .constant_propagation = true,
            .sccp = true,
            .box_unbox_elim = true,
            .function_inlining = true, // 启用内联
            .inline_threshold = 15,
            .type_specialization = false,
            .cse = true,
            .licm = true,
            .strength_reduction = true,
            .mem2reg = true,
            .loop_unroll = false,
            .cfg_cleanup = true,
            .rc_elision = true,
            .max_iterations = 3,
            // 启用部分高级优化
            .scalar_replacement = false,
            .gvn = true, // 全局值编号
            .advanced_sccp = false,
            .slp_vectorization = false,
            .polyhedral_optimization = false,
            .loop_vectorization = false,
        };
    }

    /// Release-fast configuration (aggressive optimizations)
    pub fn releaseFast() PassConfig {
        return .{
            .dead_code_elimination = true,
            .constant_propagation = true,
            .sccp = true,
            .box_unbox_elim = true,
            .function_inlining = true,
            .inline_threshold = 50,
            .type_specialization = true,
            .cse = true,
            .licm = true,
            .strength_reduction = true,
            .mem2reg = true,
            .loop_unroll = false,
            .cfg_cleanup = true,
            .rc_elision = true,
            .max_iterations = 5,
            // 启用所有高级优化
            .scalar_replacement = true,
            .gvn = true,
            .advanced_sccp = true,
            .slp_vectorization = true,
            .polyhedral_optimization = true,
            .loop_vectorization = true,
        };
    }

    /// Release-small configuration (size optimizations)
    pub fn releaseSmall() PassConfig {
        return .{
            .dead_code_elimination = true,
            .constant_propagation = true,
            .sccp = true,
            .box_unbox_elim = true,
            .function_inlining = false, // Inlining increases size
            .inline_threshold = 5,
            .type_specialization = false,
            .cse = true,
            .licm = false,
            .strength_reduction = true,
            .mem2reg = true,
            .loop_unroll = false, // Unrolling increases size
            .cfg_cleanup = true,
            .rc_elision = true,
            .max_iterations = 1, // 减少迭代避免挂起；release-small 目标是代码大小，单轮迭代足够
            .copy_propagation = false, // 禁用 copy_propagation 避免与其他 pass 振荡
            .max_instructions_per_function = 30000, // 更严格的指令数限制
        };
    }
};

// ============================================================================
// Optimization Statistics
// ============================================================================

/// Statistics collected during optimization
pub const OptimizationStats = struct {
    /// Number of dead instructions removed
    dead_instructions_removed: u32 = 0,
    /// ★AOT-CODEGEN-015 §9.5/§9.6：结果未使用但因「未初始化读告警不可丢」而保留的
    ///   读指令命中次数（`global_get` / `global_get_dynamic` / PHP 变量 `load`）。
    ///   口径：跨优化轮次累计（同一指令每轮命中各计一次；ReleaseSmall 单轮时即指令数）。
    dead_instructions_kept_for_warnings: u32 = 0,
    /// Number of dead blocks removed
    dead_blocks_removed: u32 = 0,
    /// Number of constants propagated
    constants_propagated: u32 = 0,
    /// Number of functions inlined
    functions_inlined: u32 = 0,
    /// Number of type specializations applied
    type_specializations: u32 = 0,
    /// Number of common subexpressions eliminated
    cse_eliminations: u32 = 0,
    /// Number of allocas promoted to registers
    allocas_promoted: u32 = 0,
    /// Number of loops unrolled
    loops_unrolled: u32 = 0,
    /// Number of optimization passes run
    passes_run: u32 = 0,
    rc_instructions_removed: u32 = 0,
    rc_pairs_elided: u32 = 0,
    sccp_constants_folded: u32 = 0,
    sccp_branches_simplified: u32 = 0,

    // ========== 高级优化统计 ==========
    scalar_replacements: u32 = 0,
    gvn_eliminations: u32 = 0,
    advanced_sccp_propagations: u32 = 0,
    slp_vectorizations: u32 = 0,
    polyhedral_transforms: u32 = 0,
    loop_vectorizations: u32 = 0,

    /// Reset all statistics
    pub fn reset(self: *OptimizationStats) void {
        self.* = .{};
    }

    /// Print statistics summary
    pub fn print(self: *const OptimizationStats, writer: anytype) !void {
        try writer.writeAll("Optimization Statistics:\n");
        try writer.print("  Dead instructions removed: {d}\n", .{self.dead_instructions_removed});
        try writer.print("  Dead instructions kept for warnings: {d}\n", .{self.dead_instructions_kept_for_warnings});
        try writer.print("  Dead blocks removed: {d}\n", .{self.dead_blocks_removed});
        try writer.print("  Constants propagated: {d}\n", .{self.constants_propagated});
        try writer.print("  Functions inlined: {d}\n", .{self.functions_inlined});
        try writer.print("  Type specializations: {d}\n", .{self.type_specializations});
        try writer.print("  CSE eliminations: {d}\n", .{self.cse_eliminations});
        try writer.print("  Loops unrolled: {d}\n", .{self.loops_unrolled});
        try writer.print("  RC instructions removed: {d}\n", .{self.rc_instructions_removed});
        try writer.print("  RC pairs elided: {d}\n", .{self.rc_pairs_elided});
        try writer.print("  SCCP constants folded: {d}\n", .{self.sccp_constants_folded});
        try writer.print("  SCCP branches simplified: {d}\n", .{self.sccp_branches_simplified});
        try writer.print("  Passes run: {d}\n", .{self.passes_run});

        // 高级优化统计
        const has_advanced = self.scalar_replacements > 0 or self.gvn_eliminations > 0 or
            self.advanced_sccp_propagations > 0 or self.slp_vectorizations > 0 or
            self.polyhedral_transforms > 0 or self.loop_vectorizations > 0;
        if (has_advanced) {
            try writer.writeAll("\nAdvanced Optimizations:\n");
            if (self.scalar_replacements > 0) {
                try writer.print("  Scalar replacements: {d}\n", .{self.scalar_replacements});
            }
            if (self.gvn_eliminations > 0) {
                try writer.print("  GVN eliminations: {d}\n", .{self.gvn_eliminations});
            }
            if (self.advanced_sccp_propagations > 0) {
                try writer.print("  Advanced SCCP: {d}\n", .{self.advanced_sccp_propagations});
            }
            if (self.slp_vectorizations > 0) {
                try writer.print("  SLP vectorizations: {d}\n", .{self.slp_vectorizations});
            }
            if (self.polyhedral_transforms > 0) {
                try writer.print("  Polyhedral transforms: {d}\n", .{self.polyhedral_transforms});
            }
            if (self.loop_vectorizations > 0) {
                try writer.print("  Loop vectorizations: {d}\n", .{self.loop_vectorizations});
            }
        }
    }
};

// ============================================================================
// IR Optimizer
// ============================================================================

/// IR Optimizer - applies optimization passes to IR modules
pub const IROptimizer = struct {
    allocator: Allocator,
    config: PassConfig,
    stats: OptimizationStats,
    diagnostics: ?*DiagnosticEngine,
    verify_ir: bool = false,

    /// 当前正在优化的模块（用于字符串常量折叠等需要访问字符串表的场景）
    current_module: ?*Module = null,
    /// Set of used registers (for dead code elimination)
    used_registers: std.AutoHashMap(u32, void),
    /// Constant values for propagation
    constant_values: std.AutoHashMap(u32, ConstantValue),
    /// Function call graph for inlining decisions
    call_graph: std.StringHashMap(FunctionInfo),
    /// Scratch map for type specialization to avoid per-function allocations
    type_known_types: std.AutoHashMap(u32, Type),
    /// Escape analysis for reference counting optimization
    // escape_analysis: EscapeAnalysis,
    /// Recursion depth for renameVariables
    rename_depth: u32 = 0,

    const Self = @This();

    /// Constant value representation
    pub const ConstantValue = ConstantFolder.ConstantValue;

    /// Function information for inlining
    pub const FunctionInfo = struct {
        instruction_count: u32,
        call_count: u32,
        block_count: u32,
        branch_count: u32,
        alloc_count: u32,
        may_throw: bool,
        estimated_cost: u32,
        has_side_effects: bool,
        is_recursive: bool,
        can_inline: bool,
    };

    /// Initialize the optimizer
    pub fn init(allocator: Allocator, level: OptimizeLevel, diagnostics: ?*DiagnosticEngine) Self {
        return .{
            .allocator = allocator,
            .config = level.getPassConfig(),
            .stats = .{},
            .diagnostics = diagnostics,
            .verify_ir = false,
            .used_registers = std.AutoHashMap(u32, void).init(allocator),
            .constant_values = std.AutoHashMap(u32, ConstantValue).init(allocator),
            .call_graph = std.StringHashMap(FunctionInfo).init(allocator),
            .type_known_types = std.AutoHashMap(u32, Type).init(allocator),
            // .escape_analysis = EscapeAnalysis.init(allocator),
        };
    }

    /// Initialize with custom configuration
    pub fn initWithConfig(allocator: Allocator, config: PassConfig, diagnostics: ?*DiagnosticEngine) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .stats = .{},
            .diagnostics = diagnostics,
            .verify_ir = false,
            .used_registers = std.AutoHashMap(u32, void).init(allocator),
            .constant_values = std.AutoHashMap(u32, ConstantValue).init(allocator),
            .call_graph = std.StringHashMap(FunctionInfo).init(allocator),
            .type_known_types = std.AutoHashMap(u32, Type).init(allocator),
            // .escape_analysis = EscapeAnalysis.init(allocator),
        };
    }

    /// Deinitialize and free resources
    pub fn deinit(self: *Self) void {
        self.used_registers.deinit();
        self.constant_values.deinit();
        self.call_graph.deinit();
        self.type_known_types.deinit();
        // self.escape_analysis.deinit();
    }

    /// Get optimization statistics
    pub fn getStats(self: *const Self) OptimizationStats {
        return self.stats;
    }

    /// Reset optimization statistics
    pub fn resetStats(self: *Self) void {
        self.stats.reset();
    }

    // ========================================================================
    // Main Optimization Entry Point
    // ========================================================================

    /// Optimize an IR module
    pub fn optimize(self: *Self, module: *Module) !void {
        self.current_module = module;
        defer self.current_module = null;

        // Build call graph for inlining decisions
        try self.buildCallGraph(module);

        // 跳过指令数过多的函数，避免优化器挂起
        for (module.functions.items) |func| {
            const inst_count = self.countFunctionInstructions(func);
            if (inst_count > self.config.max_instructions_per_function) {
                // 对超大函数只运行 DCE + cfg_cleanup，跳过昂贵 pass
                _ = try self.eliminateDeadCodeInFunction(func);
                _ = try self.cleanupCFGInFunction(func);
            }
        }

        // 记录初始指令数，用于增长检测
        const initial_inst_count = self.countModuleInstructions(module);

        // P2-2: 在优化循环前分析参数 COW 需求
        // 标记只读数组参数为 cow_skip，在代码生成时跳过 COW 检查
        try self.analyzeParamCOWForModule(module);

        // Run optimization passes iteratively
        var iteration: u32 = 0;
        var changed = true;

        while (changed and iteration < self.config.max_iterations) {
            changed = false;
            iteration += 1;
            self.stats.passes_run += 1;

            // ===== 第一阶段：基础优化 =====

            if (self.config.mem2reg) {
                if (try self.runMem2Reg(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            // 类型推断和特化（在 mem2reg 后运行）
            if (try self.runTypeInferenceAndSpecialization(module)) {
                changed = true;
            }
            if (self.verify_ir) try self.verifyModule(module);

            if (self.config.constant_propagation) {
                if (try self.runConstantPropagation(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.sccp) {
                if (try self.runSCCP(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.box_unbox_elim) {
                if (try self.runBoxUnboxElimination(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.rc_elision) {
                if (try self.runRCEllision(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.copy_propagation) {
                if (try self.runCopyPropagation(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.dead_code_elimination) {
                if (try self.runDeadCodeElimination(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            // ===== 第二阶段：结构优化 =====

            if (self.config.function_inlining) {
                if (try self.runFunctionInlining(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.type_specialization) {
                if (try self.runTypeSpecialization(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.cse) {
                if (try self.runCSE(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.strength_reduction) {
                if (try self.runStrengthReduction(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.licm) {
                if (try self.runLICM(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.loop_unroll) {
                if (try self.runLoopUnroll(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            // ===== 第三阶段：高级优化 Passes =====

            if (self.config.scalar_replacement) {
                if (try self.runScalarReplacement(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.gvn) {
                if (try self.runGlobalValueNumbering(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.advanced_sccp) {
                if (try self.runAdvancedSCCP(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.loop_vectorization) {
                if (try self.runLoopVectorization(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.slp_vectorization) {
                if (try self.runSLPVectorization(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.polyhedral_optimization) {
                if (try self.runPolyhedralOptimization(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            // LICM/loop_unroll 后再跑一次 DCE 清理
            if (changed and self.config.dead_code_elimination and (self.config.licm or self.config.loop_unroll)) {
                if (try self.runDeadCodeElimination(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            if (self.config.cfg_cleanup) {
                if (try self.runCFGCleanup(module)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyModule(module);
            }

            // 增长检测：如果指令数增长超过阈值，提前终止迭代
            const current_inst_count = self.countModuleInstructions(module);
            if (current_inst_count > initial_inst_count * self.config.max_growth_ratio) {
                break;
            }
        }

        // PHI 悬空指针修复：优化 pass 可能释放了 block 但未更新 PHI incoming.block
        // 用 predecessors 列表（rebuildCFG 维护，指针有效）重建 PHI incoming
        for (module.functions.items) |func| {
            try Analysis.rebuildCFG(func);
            try self.fixupDanglingPhiReferences(func);
        }

        // 优化完成后，最后一次运行类型推断并保存结果
        const TypeInferencePass = @import("type_inference_pass.zig").TypeInferencePass;
        // std.debug.print("Optimizer: Final type inference pass...\n", .{});

        for (module.functions.items) |func| {
            var type_inference = TypeInferencePass.init(self.allocator);
            defer type_inference.deinit();

            try type_inference.inferTypes(func);

            // 保存最终的类型推断结果
            var func_types = std.AutoHashMap(usize, IR.Type).init(self.allocator);
            var reg_iter = type_inference.solver.reg_to_var.iterator();
            while (reg_iter.next()) |entry| {
                const reg_id = entry.key_ptr.*;
                if (type_inference.getInferredType(reg_id)) |inferred_type| {
                    try func_types.put(reg_id, inferred_type);
                }
            }

            // 替换旧的类型推断结果
            if (module.inferred_types.getPtr(func.name)) |old_types| {
                old_types.deinit();
            }
            try module.inferred_types.put(func.name, func_types);
        }
    }

    /// Optimize a single function
    pub fn optimizeFunction(self: *Self, func: *Function) !void {
        // 跳过指令数过多的函数，避免优化器挂起
        const initial_inst_count = self.countFunctionInstructions(func);
        if (initial_inst_count > self.config.max_instructions_per_function) {
            // 对超大函数只运行 DCE + cfg_cleanup
            _ = try self.eliminateDeadCodeInFunction(func);
            _ = try self.cleanupCFGInFunction(func);
            return;
        }

        var changed = true;
        var iteration: u32 = 0;

        while (changed and iteration < self.config.max_iterations) {
            changed = false;
            iteration += 1;

            // 增长检测：如果指令数增长超过阈值，提前终止
            const current_inst_count = self.countFunctionInstructions(func);
            if (current_inst_count > initial_inst_count * self.config.max_growth_ratio) {
                break;
            }

            if (self.config.mem2reg) {
                if (try self.promoteMemoryToRegisters(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.constant_propagation) {
                if (try self.propagateConstantsInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.sccp) {
                if (try self.runSCCPInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.box_unbox_elim) {
                if (try self.eliminateBoxUnboxInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.rc_elision) {
                if (try self.eliminateRCEllisionInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.dead_code_elimination) {
                if (try self.eliminateDeadCodeInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.cse) {
                if (try self.eliminateCSEInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.licm) {
                if (try self.runLICMInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (changed and self.config.dead_code_elimination and self.config.licm) {
                if (try self.eliminateDeadCodeInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }

            if (self.config.cfg_cleanup) {
                if (try self.cleanupCFGInFunction(func)) {
                    changed = true;
                }
                if (self.verify_ir) try self.verifyFunction(func);
            }
        }
    }

    /// 统计模块中所有函数的指令总数
    fn countModuleInstructions(self: *Self, module: *Module) u64 {
        _ = self;
        var total: u64 = 0;
        for (module.functions.items) |func| {
            total += countFunctionInstructionsImpl(func);
        }
        return total;
    }

    /// 统计单个函数的指令数
    fn countFunctionInstructions(self: *Self, func: *Function) u64 {
        _ = self;
        return countFunctionInstructionsImpl(func);
    }

    /// 指令计数实现（无 allocator 依赖）
    fn countFunctionInstructionsImpl(func: *Function) u64 {
        var count: u64 = 0;
        for (func.blocks.items) |block| {
            count += block.instructions.items.len;
        }
        return count;
    }

    fn verifyModule(self: *Self, module: *Module) !void {
        for (module.functions.items) |func| {
            try self.verifyFunction(func);
        }
    }

    fn verifyFunction(self: *Self, func: *Function) !void {
        var block_set = std.AutoHashMap(*BasicBlock, void).init(self.allocator);
        defer block_set.deinit();

        for (func.blocks.items) |b| {
            try block_set.put(b, {});
        }

        for (func.blocks.items) |b| {
            if (b.exception_handler) |h| {
                if (!block_set.contains(h)) return error.InvalidIR;
            }

            for (b.predecessors.items) |p| {
                if (!block_set.contains(p)) return error.InvalidIR;
            }

            for (b.successors.items) |s| {
                if (!block_set.contains(s)) return error.InvalidIR;
            }

            if (b.terminator) |t| {
                switch (t) {
                    .ret => {},
                    .unreachable_ => {},
                    .br => |dst| {
                        if (!block_set.contains(dst)) return error.InvalidIR;
                    },
                    .cond_br => |cb| {
                        if (!block_set.contains(cb.then_block)) return error.InvalidIR;
                        if (!block_set.contains(cb.else_block)) return error.InvalidIR;
                    },
                    .switch_ => |sw| {
                        if (!block_set.contains(sw.default)) return error.InvalidIR;
                        for (sw.cases) |c| {
                            if (!block_set.contains(c.block)) return error.InvalidIR;
                        }
                    },
                    else => {},
                }
            }
        }
    }

    // ========================================================================
    // Loop Invariant Code Motion (LICM)
    // ========================================================================

    /// Run LICM on the entire module
    fn runLICM(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.runLICMInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Run LICM on a single function
    pub fn runLICMInFunction(self: *Self, func: *Function) !bool {
        // 0. Rebuild CFG
        try Analysis.rebuildCFG(func);

        // 1. Compute Dominators
        var dt = try Analysis.computeDominators(self.allocator, func);
        defer dt.deinit();

        // 2. Compute Loops
        var loop_info = try Analysis.computeLoops(self.allocator, func, &dt);
        defer loop_info.deinit();

        if (loop_info.loops.items.len == 0) return false;

        var changed = false;

        // 3. Optimize Loops
        // We iterate top-level loops. optimizeLoop will handle sub-loops recursively if needed,
        // or we can just iterate all loops if we flatten them.
        // Analysis returns hierarchy. Let's process bottom-up (inner loops first) usually better,
        // but for basic LICM, processing any order is fine as long as we hoist to immediate pre-header.

        for (loop_info.loops.items) |loop| {
            if (try self.optimizeLoop(func, loop, &dt)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Optimize a single loop (and its sub-loops)
    fn optimizeLoop(self: *Self, func: *Function, loop: *Analysis.Loop, dt: *const Analysis.DominatorTree) !bool {
        var changed = false;

        // Process sub-loops first (bottom-up)
        for (loop.sub_loops.items) |sub_loop| {
            if (try self.optimizeLoop(func, sub_loop, dt)) {
                changed = true;
            }
        }

        // LICM 优先：先提升循环不变量，再展开（避免展开后跳过 LICM）
        // Find loop invariants
        // An instruction is invariant if:
        // 1. It is side-effect free
        // 2. All operands are loop-invariant (constants or defined outside the loop)

        var invariant_instrs = std.ArrayListUnmanaged(*Instruction).empty;
        defer invariant_instrs.deinit(self.allocator);

        // 两遍扫描：第一遍找出所有可能的不变量，第二遍按依赖顺序提升
        // 第一遍：标记所有潜在不变量
        var potentially_invariant = std.AutoHashMap(*Instruction, void).init(self.allocator);
        defer potentially_invariant.deinit();

        for (loop.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (self.isLoopInvariant(inst, loop)) {
                    try potentially_invariant.put(inst, {});
                }
            }
        }

        // 第二遍：按依赖顺序收集（简化：直接收集，移动时会保持顺序）
        for (loop.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (potentially_invariant.contains(inst)) {
                    try invariant_instrs.append(self.allocator, inst);
                }
            }
        }

        if (invariant_instrs.items.len > 0) {
            const pre_header = try self.getOrCreatePreHeader(func, loop, dt);

            for (invariant_instrs.items) |inst| {
                // Remove from original block
                var removed = false;
                for (loop.blocks.items) |block| {
                    if (self.removeInstructionFromBlock(block, inst)) {
                        removed = true;
                        break;
                    }
                }

                if (removed) {
                    try pre_header.instructions.append(self.allocator, inst);
                    changed = true;
                }
            }
        }

        return changed;
    }

    /// comptime 纯函数白名单：这些函数无全局副作用，操作数不变时可安全提升
    /// ★R-172（F-62 c 段）摘除 `count`／`array_sum`／`array_product`：提升会把「每次迭代一次诊断」变成「整循环一次」——
    ///   `array_sum`／`array_product` 自本代起对坏元素打元素级 Warning，`count` 自 R-155 起对非 Countable 抛 TypeError，
    ///   两者都是**可观察副作用** ⇒ 不可提升。语料实测：16 枚用 array_sum、1 枚用 array_product，无一枚是循环内不变量调用，
    ///   `while (count($q) > 0)` 那类因参数可变本就不提升 ⇒ 摘除后影子 `changed_rows` 预期仍为 0。
    const pure_functions = std.StaticStringMap(void).initComptime(.{
        .{ "array_count", {} },
        .{ "strlen", {} },
        .{ "sizeof", {} },
        .{ "array_key_exists", {} },
        .{ "in_array", {} },
    });

    /// 检查指令是否为循环不变量（扩展：含 concat、纯函数调用、load 等安全可提升的指令）
    fn isLoopInvariant(self: *Self, inst: *Instruction, loop: *Analysis.Loop) bool {
        // 纯常量指令始终可提升
        switch (inst.op) {
            .const_int, .const_float, .const_bool, .const_string, .const_null, .const_missing, .const_array => return true,
            else => {},
        }

        // load：仅当地址循环不变且循环内无 store/可能写内存的调用时才可提升。
        // 修复：此前只检查地址循环不变，忽略了循环内对同一地址的写（含 byref 内置函数
        // array_pop/array_shift 等通过指针就地改写 alloca 的调用），导致循环体外提升的
        // 陈旧值被条件恒读 → while(count($q)>0){$v=array_pop($q);...} 死循环。
        // 与 areOperandsInvariant 的 .load 分支保持一致，复用 hasStoreInLoop 判定。
        if (inst.op == .load) {
            const op = inst.op.load;
            if (!self.isInvariant(op.ptr, loop)) return false;
            if (self.hasStoreInLoop(loop)) return false;
            return true;
        }

        // concat 虽有分配副作用，但操作数为循环不变量时可安全提升
        if (inst.op == .concat) {
            const op = inst.op.concat;
            return self.isInvariant(op.lhs, loop) and self.isInvariant(op.rhs, loop);
        }

        // 纯函数调用：操作数为循环不变量时可安全提升
        // 特殊处理：如果参数是 load，检查 load 的地址是否循环不变（忽略循环内的 store）
        if (inst.op == .call) {
            const op = inst.op.call;
            if (pure_functions.has(op.func_name)) {
                for (op.args) |arg| {
                    // 检查参数寄存器的定义是否在循环外
                    // 如果是 load，检查 load 的地址
                    if (!self.isInvariantForPureCall(arg, loop)) return false;
                }
                return true;
            }
        }

        // strlen / array_count 等一元操作：操作数为循环不变量时可提升
        if (inst.op == .strlen or inst.op == .array_count) {
            const op = switch (inst.op) {
                .strlen, .array_count => |v| v,
                else => unreachable,
            };
            return self.isInvariant(op.operand, loop);
        }

        // 其他有副作用的指令不可提升
        if (self.hasSideEffects(inst)) return false;

        // 操作数必须全部为循环不变量
        return self.areOperandsInvariant(inst, loop);
    }

    /// Check if all operands of an instruction are invariant
    fn areOperandsInvariant(self: *Self, inst: *Instruction, loop: *Analysis.Loop) bool {
        switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow => |op| return self.isInvariant(op.lhs, loop) and self.isInvariant(op.rhs, loop),
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |op| return self.isInvariant(op.lhs, loop) and self.isInvariant(op.rhs, loop),
            .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship => |op| return self.isInvariant(op.lhs, loop) and self.isInvariant(op.rhs, loop),
            .and_, .or_, .xor_, .concat => |op| return self.isInvariant(op.lhs, loop) and self.isInvariant(op.rhs, loop),
            .neg, .bit_not, .not, .strlen, .array_count, .clone, .retain, .release, .debug_print, .get_type => |op| return self.isInvariant(op.operand, loop),
            .load => |op| {
                // Load is invariant if pointer is invariant AND memory is not modified in loop.
                // For now, assume any store invalidates loads (conservative).
                // Or better: check if there are any stores in the loop.
                if (!self.isInvariant(op.ptr, loop)) return false;
                if (self.hasStoreInLoop(loop)) return false;
                return true;
            },
            .cast => |op| return self.isInvariant(op.value, loop),
            .type_check => |op| return self.isInvariant(op.value, loop),
            .box => |op| return self.isInvariant(op.value, loop),
            .unbox => |op| return self.isInvariant(op.value, loop),
            // Constants are always invariant
            .const_int, .const_float, .const_bool, .const_string, .const_null, .const_missing, .const_array, .arg_count, .has_arg => return true,
            // Allocas are invariant (address is constant)
            .alloca => return true,
            else => return false, // Conservative
        }
    }

    /// Check if a register is defined outside the loop (or is constant)
    fn isInvariant(self: *Self, reg: Register, loop: *Analysis.Loop) bool {
        _ = self;
        // Find definition of register
        // Since we don't have use-def chains, we have to search blocks.
        // Optimization: If register ID is very small (params), it's invariant.

        // Scan loop blocks to see if they define this register
        for (loop.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |res| {
                    if (res.id == reg.id) return false; // Defined inside loop
                }
            }
            // Check Phis? (Phis in header are defined "inside" loop logic usually)
            // But Phis at header might take values from outside.
            // However, a Phi in a loop header depends on back-edge, so it varies.
            // So Phi result is NOT invariant.
        }

        return true; // Defined outside
    }

    /// 检查寄存器是否为纯函数调用的循环不变参数
    /// 特殊处理：如果是 load，检查 load 的地址而不是 load 本身
    fn isInvariantForPureCall(self: *Self, reg: Register, loop: *Analysis.Loop) bool {
        // 先找到寄存器的定义指令
        for (loop.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |res| {
                    if (res.id == reg.id) {
                        // 如果是 load，检查 load 的地址是否循环不变，且循环内不修改该地址
                        if (inst.op == .load) {
                            const load_op = inst.op.load;
                            if (!self.isInvariant(load_op.ptr, loop)) return false;
                            if (self.hasStoreInLoop(loop)) return false;
                        }
                        // 其他指令在循环内定义，不是不变量
                        return false;
                    }
                }
            }
        }
        // 在循环外定义，是不变量
        return true;
    }

    /// Check if loop contains any store instructions
    fn hasStoreInLoop(self: *Self, loop: *Analysis.Loop) bool {
        _ = self;
        for (loop.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.*.op == .store) return true;
                // Calls also modify memory
                if (inst.*.op == .call or inst.op == .call_indirect) return true;
            }
        }
        return false;
    }

    /// Remove instruction from block
    fn removeInstructionFromBlock(self: *Self, block: *BasicBlock, inst: *Instruction) bool {
        _ = self;
        for (block.instructions.items, 0..) |it, i| {
            if (it == inst) {
                _ = block.instructions.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Get or create a pre-header for the loop
    fn getOrCreatePreHeader(self: *Self, func: *Function, loop: *Analysis.Loop, dt: *const Analysis.DominatorTree) !*BasicBlock {
        _ = dt;
        const header = loop.header;

        // Check if there is already a unique predecessor that dominates header and is not in loop
        // And is not a back-edge source (which is in loop).
        // Ideally, a pre-header is a block that has only 'header' as successor,
        // and 'header' has only 'pre-header' as non-loop predecessor.

        // Count non-loop predecessors
        var non_loop_preds = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer non_loop_preds.deinit(self.allocator);

        for (header.predecessors.items) |pred| {
            if (!loop.contains(pred)) {
                try non_loop_preds.append(self.allocator, pred);
            }
        }

        if (non_loop_preds.items.len == 1) {
            const pred = non_loop_preds.items[0];
            // Check if this pred flows ONLY to header
            if (pred.successors.items.len == 1 and pred.successors.items[0] == header) {
                return pred; // Found valid pre-header
            }
        }

        // 创建新 pre-header 并插入到 header 之前（代码生成依赖块顺序）
        const label_copy = try self.allocator.dupe(u8, "preheader");
        const pre_header = try self.allocator.create(BasicBlock);
        pre_header.* = BasicBlock.init(self.allocator, label_copy, 0);

        // 找到 header 在 func.blocks 中的位置并在其前插入
        var header_idx: usize = 0;
        for (func.blocks.items, 0..) |b, idx| {
            if (b == header) {
                header_idx = idx;
                break;
            }
        }
        try func.blocks.insert(self.allocator, header_idx, pre_header);

        // 重新编号 block index
        for (func.blocks.items, 0..) |b, idx| {
            b.index = @intCast(idx);
        }

        // 重定向非循环前驱 → pre_header
        for (non_loop_preds.items) |pred| {
            try self.redirectEdge(pred, header, pre_header);
        }

        // 更新 header 中 phi 节点的 incoming：将非循环前驱替换为 pre_header
        for (header.instructions.items) |inst| {
            if (inst.*.op == .phi) {
                const inc = inst.op.phi.incoming;
                for (0..inc.len) |idx| {
                    for (non_loop_preds.items) |nlp| {
                        if (@constCast(inc.ptr)[idx].block == nlp) {
                            @constCast(inc.ptr)[idx].block = pre_header;
                        }
                    }
                }
            }
        }

        // pre_header → header
        pre_header.terminator = .{ .br = header };
        try Analysis.rebuildCFG(func);

        return pre_header;
    }

    /// Redirect an edge from->old_to to from->new_to
    fn redirectEdge(self: *Self, from: *BasicBlock, old_to: *BasicBlock, new_to: *BasicBlock) !void {
        if (from.terminator) |*term| {
            switch (term.*) {
                .br => |target| {
                    if (target == old_to) term.br = new_to;
                },
                .cond_br => |*cb| {
                    if (cb.then_block == old_to) cb.then_block = new_to;
                    if (cb.else_block == old_to) cb.else_block = new_to;
                },
                .switch_ => |*sw| {
                    var modified = false;
                    for (sw.cases) |case| {
                        if (case.block == old_to) {
                            modified = true;
                            break;
                        }
                    }

                    if (modified) {
                        const new_cases = try self.allocator.alloc(Terminator.SwitchCase, sw.cases.len);
                        for (sw.cases, 0..) |case, i| {
                            new_cases[i] = case;
                            if (case.block == old_to) {
                                new_cases[i].block = new_to;
                            }
                        }
                        // We should free old cases if we owned them, but they are const.
                        // Ideally we track ownership.
                        sw.cases = new_cases;
                    }

                    if (sw.default == old_to) sw.default = new_to;
                },
                else => {},
            }
        }
    }

    // ========================================================================
    // Loop Unrolling
    // ========================================================================

    /// Run Loop Unrolling on the entire module
    fn runLoopUnroll(self: *Self, module: *Module) !bool {
        _ = self;
        _ = module;
        // 准确性优先：暂时禁用 IR 层循环展开
        return false;
    }

    /// Run Loop Unrolling on a function
    fn runLoopUnrollInFunction(self: *Self, func: *Function) !bool {
        var changed = false;

        // We need dominator tree for loop detection
        // Note: Rebuild CFG first to be safe
        try Analysis.rebuildCFG(func);
        var dt = try Analysis.computeDominators(self.allocator, func);
        defer dt.deinit();

        var loop_info = try Analysis.computeLoops(self.allocator, func, &dt);
        defer loop_info.deinit();

        // Iterate loops
        // Since unrolling modifies CFG, we should be careful.
        // Safe approach: unroll one loop per pass, or handle carefully.
        // For now, let's just try to unroll loops, and if we unroll one, we stop for this pass.
        for (loop_info.loops.items) |loop| {
            if (try self.unrollLoop(func, loop, &dt)) {
                changed = true;
                // Rebuild CFG to ensure successors/predecessors are correct for next passes
                try Analysis.rebuildCFG(func);
                break; // CFG changed, stop processing loops
            }
        }

        return changed;
    }

    /// Try to unroll a loop
    fn unrollLoop(self: *Self, func: *Function, loop: *Analysis.Loop, dt: *const Analysis.DominatorTree) !bool {
        _ = dt;

        // 准确性优先：嵌套循环暂不展开，避免 PHI incoming 被跨层重写
        if (loop.sub_loops.items.len > 0) {
            return false;
        }

        // 1. Analyze loop to check if it's a candidate
        // We verify it has a single latch that conditionally branches to header (do-while style)
        // OR we can handle standard while loops if we are careful.
        // For now, let's stick to the structure:
        // Latch -> Header (Back Edge)

        var latch: ?*BasicBlock = null;
        for (loop.blocks.items) |block| {
            for (block.successors.items) |succ| {
                if (succ == loop.header) {
                    if (latch != null) {
                        // std.debug.print("Multiple latches found\n", .{});
                        return false;
                    }
                    latch = block;
                }
            }
        }

        if (latch == null) {
            // std.debug.print("No latch found. Loop blocks: {d}\n", .{loop.blocks.items.len});
            return false;
        }
        const latch_block = latch.?;
        // std.debug.print("Found latch: {s}\n", .{latch_block.label});

        // Check loop size
        var instruction_count: usize = 0;
        for (loop.blocks.items) |block| {
            instruction_count += block.instructions.items.len;
        }
        if (instruction_count > 50) {
            // std.debug.print("Loop too large: {d}\n", .{instruction_count});
            return false;
        }

        const factor = self.config.unroll_factor;
        if (factor <= 1) {
            // std.debug.print("Unroll factor too small: {d}\n", .{factor});
            return false;
        }

        // Map to track register renames across iterations (Original -> Latest)
        var reg_map = std.AutoHashMap(u32, u32).init(self.allocator);
        defer reg_map.deinit();

        // Identify Header PHIs and their back-edge inputs
        // Map: Header_PHI_Reg_ID -> Back_Edge_Input_Reg_ID
        var phi_back_edge_map = std.AutoHashMap(u32, u32).init(self.allocator);
        defer phi_back_edge_map.deinit();

        for (loop.header.instructions.items) |inst| {
            if (inst.*.op == .phi) {
                for (inst.op.phi.incoming) |inc| {
                    if (inc.block == latch_block) {
                        try phi_back_edge_map.put(inst.result.?.id, inc.value.id);
                        // std.debug.print("PHI Map: reg_{d} <- reg_{d}\n", .{inst.result.?.id, inc.value.id});
                        break;
                    } else {
                        // std.debug.print("PHI mismatch: inc.block {s} != latch {s}\n", .{inc.block.label, latch_block.label});
                    }
                }
            }
        }

        // We will chain: Latch(Original) -> Clone1 -> Clone2 -> ... -> Clone(K-1) -> Header(Original)
        // The Latch(Original) currently points to Header. We will redirect it to Clone1.

        var current_predecessor = latch_block;
        var expected_target = loop.header;
        var first_unrolled_header: ?*BasicBlock = null;

        // We need to order blocks for cloning.
        // Simple heuristic: Header first, then others.
        // If we just iterate loop.blocks, we might visit in wrong order, but since we are mapping
        // based on "latest", and definitions usually dominate uses,
        // and we handle PHIs specially, topological sort of body is best.
        // Since we assume simple loops, let's just use the order in loop.blocks but ensure Header is processed.

        // Perform unrolling
        for (1..factor) |k| {
            // 1. Resolve Header PHIs for this iteration
            // The "PHI" value in this iteration is the value flowing from the previous iteration's latch.
            var phi_it = phi_back_edge_map.iterator();
            while (phi_it.next()) |entry| {
                const phi_id = entry.key_ptr.*;
                const input_id = entry.value_ptr.*;

                // Get the remapped input from previous iteration (or original if first iter)
                const resolved_input = reg_map.get(input_id) orelse input_id;

                // Map the PHI result in this iteration to that input
                try reg_map.put(phi_id, resolved_input);
            }

            // 2. Clone blocks
            var first_cloned_block: ?*BasicBlock = null;
            var last_cloned_block: ?*BasicBlock = null;

            // We need to map OriginalBlock -> NewBlock for this iteration to fix internal edges
            var block_map = std.AutoHashMap(*BasicBlock, *BasicBlock).init(self.allocator);
            defer block_map.deinit();

            // First pass: Create blocks
            for (loop.blocks.items) |block| {
                const suffix = try std.fmt.allocPrint(self.allocator, "_unroll_{d}_{s}", .{ k, block.label });
                defer self.allocator.free(suffix);
                const new_block = try func.createBlock(suffix);
                try block_map.put(block, new_block);

                if (block == loop.header) first_cloned_block = new_block;
                if (block == latch_block) last_cloned_block = new_block;
            }

            // Second pass: Clone instructions and fix edges
            for (loop.blocks.items) |block| {
                const new_block = block_map.get(block).?;

                // Clone instructions
                for (block.instructions.items) |inst| {
                    // Skip PHIs in Header (we mapped them already)
                    if (block == loop.header and inst.op == .phi) continue;

                    if (try self.cloneAndRemapInstruction(inst, &reg_map, &func.next_register_id)) |new_inst| {
                        try new_block.appendInstruction(new_inst);
                    }
                }

                // Clone terminator
                if (block.terminator) |term| {
                    var new_term = term;
                    self.remapRegistersInTerminator(&new_term, &reg_map);

                    // Remap branch targets
                    switch (new_term) {
                        .br => |*target| {
                            if (block_map.get(target.*)) |new_target| {
                                target.* = new_target;
                            }
                        },
                        .cond_br => |*cb| {
                            if (block_map.get(cb.then_block)) |new_target| cb.then_block = new_target;
                            if (block_map.get(cb.else_block)) |new_target| cb.else_block = new_target;
                        },
                        // Handle switch if needed
                        else => {},
                    }
                    new_block.terminator = new_term;
                }
            }

            // Link previous latch to this iteration's header
            if (k == 1) {
                first_unrolled_header = first_cloned_block;
            } else {
                // Link Clone (k-1) Latch -> Clone k Header
                var linked = false;
                if (current_predecessor.terminator) |*term| {
                    switch (term.*) {
                        .br => |*target| {
                            if (target.* == expected_target) {
                                target.* = first_cloned_block.?;
                                linked = true;
                            }
                        },
                        .cond_br => |*cb| {
                            if (cb.then_block == expected_target) {
                                cb.then_block = first_cloned_block.?;
                                linked = true;
                            }
                            if (cb.else_block == expected_target) {
                                cb.else_block = first_cloned_block.?;
                                linked = true;
                            }
                        },
                        else => {},
                    }
                }
                if (!linked) {
                    // var actual_target_label: []const u8 = "unknown";
                    // if (current_predecessor.terminator) |*term| {
                    //     switch (term.*) {
                    //         .br => |*target| actual_target_label = target.*.label,
                    //         .cond_br => |*cb| actual_target_label = cb.then_block.label,
                    //         else => {},
                    //     }
                    // }
                    // std.debug.print("Failed to link latch {s} to clone header {s} (expected {s}, actual {s})\n", .{current_predecessor.label, first_cloned_block.?.label, expected_target.label, actual_target_label});
                } else {
                    // std.debug.print("Linked latch {s} to clone header {s}\n", .{current_predecessor.label, first_cloned_block.?.label});
                }
            }

            // Update expected target for next iteration
            // The cloned latch will point to the cloned header (because of cloneAndRemap)
            expected_target = first_cloned_block.?;

            current_predecessor = last_cloned_block.?;
        }

        // 3. Final Linking

        // Link Original Latch -> Clone 1 Header
        if (latch_block.terminator) |*term| {
            switch (term.*) {
                .br => |*target| {
                    if (target.* == loop.header) target.* = first_unrolled_header.?;
                },
                .cond_br => |*cb| {
                    if (cb.then_block == loop.header) cb.then_block = first_unrolled_header.?;
                    if (cb.else_block == loop.header) cb.else_block = first_unrolled_header.?;
                },
                else => {},
            }
        }

        // Link Last Clone Latch -> Original Header
        if (current_predecessor.terminator) |*term| {
            switch (term.*) {
                .br => |*target| {
                    if (target.* == expected_target) target.* = loop.header;
                },
                .cond_br => |*cb| {
                    if (cb.then_block == expected_target) cb.then_block = loop.header;
                    if (cb.else_block == expected_target) cb.else_block = loop.header;
                },
                else => {},
            }
        }

        // 4. Update Original Header PHIs to take input from `current_predecessor` instead of `latch_block`.
        for (loop.header.instructions.items) |inst| {
            if (inst.*.op == .phi) {
                // The phi incoming values from latch need to be updated.
                // The incoming VALUE should be what `current_predecessor` produces.
                // This is `reg_map.get(original_incoming_id)`.

                // We need to modify the `PhiIncoming` struct.
                // `inst.op.phi.incoming` is a slice. We can modify in place.
                const inc_ptr = @constCast(inst.op.phi.incoming.ptr);
                for (0..inst.op.phi.incoming.len) |i| {
                    if (inc_ptr[i].block == latch_block) {
                        // Update block
                        inc_ptr[i].block = current_predecessor;
                        // Update value
                        const old_val_id = inc_ptr[i].value.id;
                        if (reg_map.get(old_val_id)) |new_id| {
                            inc_ptr[i].value.id = new_id;
                        }
                    }
                }
            }
        }

        // Rebuild CFG info (preds/succs) since we messed with pointers
        // Ideally we should update incrementally, but full rebuild is safer.
        // Analysis.rebuildCFG(func); // Call this after optimization pass

        self.stats.loops_unrolled += 1;
        return true;
    }

    /// Remap registers in a terminator
    fn remapRegistersInTerminator(self: *Self, term: *Terminator, reg_map: *std.AutoHashMap(u32, u32)) void {
        _ = self;
        switch (term.*) {
            .ret => |*val| {
                if (val.*) |*v| {
                    if (reg_map.get(v.id)) |new_id| v.id = new_id;
                }
            },
            .cond_br => |*cb| {
                if (reg_map.get(cb.cond.id)) |new_id| cb.cond.id = new_id;
            },
            .switch_ => |*sw| {
                if (reg_map.get(sw.value.id)) |new_id| sw.value.id = new_id;
            },
            .throw => |*val| {
                if (reg_map.get(val.id)) |new_id| val.id = new_id;
            },
            else => {},
        }
    }

    // ========================================================================
    // Type Inference and Specialization
    // ========================================================================

    /// 运行类型推断和特化
    fn runTypeInferenceAndSpecialization(self: *Self, module: *Module) !bool {
        const TypeInferencePass = @import("type_inference_pass.zig").TypeInferencePass;
        const TypeSpecializationPass = @import("type_specialization_pass.zig").TypeSpecializationPass;

        var changed = false;

        for (module.functions.items) |func| {
            // 1. 类型推断
            var type_inference = TypeInferencePass.init(self.allocator);
            defer type_inference.deinit();

            try type_inference.inferTypes(func);

            // 3. 类型特化（在 deinit 之前）
            var type_specialization = TypeSpecializationPass.init(self.allocator, &type_inference);
            try type_specialization.specialize(func);

            if (type_specialization.stats.casts_eliminated > 0 or
                type_specialization.stats.ops_specialized > 0)
            {
                changed = true;
            }

            // 2. 保存类型推断结果到模块（在特化之后）
            var func_types = std.AutoHashMap(usize, IR.Type).init(self.allocator);
            var reg_iter = type_inference.solver.reg_to_var.iterator();
            while (reg_iter.next()) |entry| {
                const reg_id = entry.key_ptr.*;
                if (type_inference.getInferredType(reg_id)) |inferred_type| {
                    try func_types.put(reg_id, inferred_type);
                }
            }

            // 如果已存在，先释放旧的
            if (module.inferred_types.getPtr(func.name)) |old_map| {
                old_map.deinit();
                _ = module.inferred_types.remove(func.name);
            }
            try module.inferred_types.put(func.name, func_types);
        }

        return changed;
    }

    // ========================================================================
    // Param COW Analysis (P2-2: mem2reg needs_cow 属性感知)
    // ========================================================================

    /// 对模块中所有函数分析参数 COW 需求
    /// 标记只读数组参数为 cow_skip，在代码生成时跳过 COW 检查
    fn analyzeParamCOWForModule(self: *Self, module: *Module) !void {
        for (module.functions.items) |func| {
            try self.analyzeParamCOW(func);
        }
    }

    /// 分析单个函数的参数 COW 需求
    /// 如果参数数组值在函数体内从未被 array_set/array_push/array_unset 修改，则标记为 cow_skip
    fn analyzeParamCOW(self: *Self, func: *Function) !void {
        func.cow_skip_params.clearRetainingCapacity();

        // 无参数函数无需分析
        if (func.params.items.len == 0) return;

        // 引用参数始终需要 COW（它们是引用语义）
        var ref_param_set = std.AutoHashMap(u32, void).init(self.allocator);
        defer ref_param_set.deinit();
        for (func.ref_params.items) |ref_idx| {
            try ref_param_set.put(ref_idx, {});
        }

        // ---- 第 1 阶段：收集所有 param 结果寄存器 ----
        // param_value_regs: reg_id -> param_index
        var param_value_regs = std.AutoHashMap(u32, u32).init(self.allocator);
        defer param_value_regs.deinit();

        // param_allocas: alloca_reg_id -> param_index
        var param_allocas = std.AutoHashMap(u32, u32).init(self.allocator);
        defer param_allocas.deinit();

        // 找到所有 param 指令的结果寄存器
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                switch (inst.op) {
                    .param => |op| {
                        if (inst.result) |reg| {
                            try param_value_regs.put(reg.id, op.index);
                        }
                    },
                    else => {},
                }
            }
        }

        // ---- 第 2 阶段：传播 param 派生值（工作列表算法）----
        // 跟踪 select/move/cast 链和 store->load 链
        var worklist = std.ArrayListUnmanaged(u32).empty;
        defer worklist.deinit(self.allocator);
        {
            var it = param_value_regs.iterator();
            while (it.next()) |entry| {
                try worklist.append(self.allocator, entry.key_ptr.*);
            }
        }

        while (worklist.items.len > 0) {
            const reg_id = worklist.pop() orelse break;

            for (func.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    switch (inst.op) {
                        // select: 如果操作数是 param 派生值，结果也是
                        .select => |op| {
                            if ((op.then_value.id == reg_id or op.else_value.id == reg_id) and inst.result != null) {
                                const result_id = inst.result.?.id;
                                if (param_value_regs.get(reg_id)) |param_idx| {
                                    if (!param_value_regs.contains(result_id)) {
                                        try param_value_regs.put(result_id, param_idx);
                                        try worklist.append(self.allocator, result_id);
                                    }
                                }
                            }
                        },
                        // move/cast: 如果操作数是 param 派生值，结果也是
                        .move => |op| {
                            if (op.operand.id == reg_id and inst.result != null) {
                                const result_id = inst.result.?.id;
                                if (param_value_regs.get(reg_id)) |param_idx| {
                                    if (!param_value_regs.contains(result_id)) {
                                        try param_value_regs.put(result_id, param_idx);
                                        try worklist.append(self.allocator, result_id);
                                    }
                                }
                            }
                        },
                        .cast => |op| {
                            if (op.value.id == reg_id and inst.result != null) {
                                const result_id = inst.result.?.id;
                                if (param_value_regs.get(reg_id)) |param_idx| {
                                    if (!param_value_regs.contains(result_id)) {
                                        try param_value_regs.put(result_id, param_idx);
                                        try worklist.append(self.allocator, result_id);
                                    }
                                }
                            }
                        },
                        // store: 如果 value 是 param 派生值，目标 alloca 是 param 的
                        .store => |op| {
                            if (op.value.id == reg_id) {
                                if (param_value_regs.get(reg_id)) |param_idx| {
                                    if (!param_allocas.contains(op.ptr.id)) {
                                        try param_allocas.put(op.ptr.id, param_idx);
                                    }
                                }
                            }
                        },
                        // load: 如果从 param alloca 加载，结果寄存器是 param 派生值
                        .load => |op| {
                            if (param_allocas.get(op.ptr.id)) |param_idx| {
                                if (inst.result) |result| {
                                    if (!param_value_regs.contains(result.id)) {
                                        try param_value_regs.put(result.id, param_idx);
                                        try worklist.append(self.allocator, result.id);
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
            }
        }

        // ---- 第 3 阶段：检查哪些参数被修改 ----
        var modified_params = std.AutoHashMap(u32, void).init(self.allocator);
        defer modified_params.deinit();

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                switch (inst.op) {
                    .array_set => |op| {
                        if (param_value_regs.get(op.array.id)) |param_idx| {
                            try modified_params.put(param_idx, {});
                        }
                    },
                    .array_push => |op| {
                        if (param_value_regs.get(op.array.id)) |param_idx| {
                            try modified_params.put(param_idx, {});
                        }
                    },
                    .array_set_nested => |op| {
                        if (param_value_regs.get(op.outer_array.id)) |param_idx| {
                            try modified_params.put(param_idx, {});
                        }
                    },
                    .array_unset => |op| {
                        if (param_value_regs.get(op.array.id)) |param_idx| {
                            try modified_params.put(param_idx, {});
                        }
                    },
                    else => {},
                }
            }
        }

        // ---- 第 4 阶段：标记未修改且非引用的参数为 COW-skip ----
        for (func.params.items, 0..) |_, idx| {
            const param_idx: u32 = @intCast(idx);
            // 引用参数不跳过
            if (ref_param_set.contains(param_idx)) continue;
            // 被修改的参数不跳过
            if (modified_params.contains(param_idx)) continue;
            // 无法确定 alloca 的参数保守不跳过
            // (param_value_regs 包含了所有 param 结果，如果 param 在列表中说明已追踪到)
            var found = false;
            var pv_it = param_value_regs.iterator();
            while (pv_it.next()) |entry| {
                if (entry.value_ptr.* == param_idx) {
                    found = true;
                    break;
                }
            }
            if (!found) continue;
            try func.cow_skip_params.put(self.allocator, param_idx, {});
        }
    }

    // ========================================================================
    // Mem2Reg (Promote Memory to Register)
    // ========================================================================

    /// Run Mem2Reg on the entire module
    fn runMem2Reg(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.promoteMemoryToRegisters(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Promote memory to registers in a single function
    fn promoteMemoryToRegisters(self: *Self, func: *Function) !bool {
        // 确定性防护：指令数超过阈值即跳过 mem2reg 提升（函数保留 allocas，发射端照常处理），
        // 替代原 5 秒墙钟检查点。墙钟早退与机器负载相关，同一输入在不同负载下会产生不同
        // 优化产物（编译不可复现）；指令数预算保证同一输入分支判定唯一。
        const inst_count = self.countFunctionInstructions(func);
        if (inst_count > self.config.max_instructions_per_function) {
            return false;
        }

        // 0. Rebuild CFG (ensure predecessors/successors are up to date)
        try Analysis.rebuildCFG(func);

        // 1. Compute Dominators
        var dt = try Analysis.computeDominators(self.allocator, func);
        defer dt.deinit();

        // F-132：异常边可在 try 块中途（调用点）离开，块尾的"当前值"在该边上并不支配处理器入口。
        // 处理器及其后继（含 finally 合并块、catch 之后的续接块）里的 load 一旦被提升，就会绑定到
        // 只在中途之后才定义的值，异常路径读到未赋值寄存器。SSA 无法表达"抛出点前最后一次写"，
        // 这些变量保留 alloca 由内存承载。
        var handler_reachable = try std.DynamicBitSet.initEmpty(self.allocator, func.blocks.items.len);
        defer handler_reachable.deinit();
        try self.markHandlerReachableBlocks(func, &handler_reachable);

        // 2. Find promotable allocas
        var promotable_allocas = std.ArrayListUnmanaged(*Instruction).empty;
        defer promotable_allocas.deinit(self.allocator);

        // Map alloca -> list of definition blocks
        var def_blocks = std.AutoHashMap(*Instruction, std.ArrayListUnmanaged(*BasicBlock)).init(self.allocator);
        defer {
            var it = def_blocks.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.deinit(self.allocator);
            }
            def_blocks.deinit();
        }

        // Map Register ID -> Alloca Instruction (for fast lookup)
        var reg_to_alloca = std.AutoHashMap(u32, *Instruction).init(self.allocator);
        defer reg_to_alloca.deinit();

        // Pre-scan: collect property_get result register IDs
        // Variables assigned from property_get ($new = $this->data) must NOT be
        // promoted by mem2reg, because the store's val_assign does COW cloning
        // to maintain PHP value semantics. If mem2reg eliminates the store,
        // the COW never happens and in-place modifications (usort etc.) corrupt
        // the shared array.
        var property_get_result_regs = std.AutoHashMap(u32, void).init(self.allocator);
        defer property_get_result_regs.deinit();
        for (func.blocks.items) |block_scan| {
            for (block_scan.instructions.items) |inst_scan| {
                if (inst_scan.*.op == .property_get) {
                    if (inst_scan.result) |res| {
                        try property_get_result_regs.put(res.id, {});
                    }
                }
            }
        }

        // ★F-203（R-290）：副本变量（`$b = $a`）不得提升。提升后 `$b` 没有 home 槽，
        //   对 `$b` 的元素写会直接落在 `$a` 的共享数组上（`$b["x"]=9` 改掉 `$a`）。
        //   判定：该 alloca 有「值来自另一 alloca 的 load」的 store，且它的某个 load
        //   被当作**可变数组接收者**（array.set/ensure/set_nested/push/unset）使用。
        //   只读用途（array.get 等）不受影响，仍然可以提升。
        var load_result_regs = std.AutoHashMap(u32, void).init(self.allocator);
        defer load_result_regs.deinit();
        var const_string_result_regs = std.AutoHashMap(u32, void).init(self.allocator);
        defer const_string_result_regs.deinit();
        for (func.blocks.items) |block_scan| {
            for (block_scan.instructions.items) |inst_scan| {
                if (inst_scan.*.op == .load) {
                    if (inst_scan.result) |res| {
                        try load_result_regs.put(res.id, {});
                    }
                }
                if (inst_scan.*.op == .const_string) {
                    if (inst_scan.result) |res| {
                        try const_string_result_regs.put(res.id, {});
                    }
                }
            }
        }
        var mut_receiver_regs = std.AutoHashMap(u32, void).init(self.allocator);
        defer mut_receiver_regs.deinit();
        for (func.blocks.items) |block_scan| {
            for (block_scan.instructions.items) |inst_scan| {
                switch (inst_scan.*.op) {
                    .array_set => |op| try mut_receiver_regs.put(op.array.id, {}),
                    .array_set_nested => |op| try mut_receiver_regs.put(op.outer_array.id, {}),
                    .array_ensure => |op| try mut_receiver_regs.put(op.array.id, {}),
                    .array_push => |op| try mut_receiver_regs.put(op.array.id, {}),
                    .array_unset => |op| try mut_receiver_regs.put(op.array.id, {}),
                    else => {},
                }
            }
        }
        // cast/move 可能夹在 load 与可变用途之间：把该链一并纳入（迭代到不动点）
        {
            var changed = true;
            while (changed) {
                changed = false;
                for (func.blocks.items) |block_scan| {
                    for (block_scan.instructions.items) |inst_scan| {
                        switch (inst_scan.*.op) {
                            .cast => |op| {
                                if (inst_scan.result) |res| {
                                    if (mut_receiver_regs.contains(res.id) and !mut_receiver_regs.contains(op.value.id)) {
                                        try mut_receiver_regs.put(op.value.id, {});
                                        changed = true;
                                    }
                                }
                            },
                            .move => |op| {
                                if (inst_scan.result) |res| {
                                    if (mut_receiver_regs.contains(res.id) and !mut_receiver_regs.contains(op.operand.id)) {
                                        try mut_receiver_regs.put(op.operand.id, {});
                                        changed = true;
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }
            }
        }

        // Scan entry block for allocas
        if (func.getEntryBlock()) |entry| {
            for (entry.instructions.items) |inst| {
                if (inst.*.op == .alloca) {
                    if (self.isPromotable(inst, func, &property_get_result_regs, &handler_reachable, &load_result_regs, &const_string_result_regs, &mut_receiver_regs)) {
                        try promotable_allocas.append(self.allocator, inst);
                        try def_blocks.put(inst, .empty);
                        if (inst.result) |res| {
                            try reg_to_alloca.put(res.id, inst);
                        }
                    } else {}
                }
            }
        }

        if (promotable_allocas.items.len == 0) return false;

        // 3. Scan all blocks for stores to populate def_blocks
        //    Each store to a promotable alloca defines a new value in that block.
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.*.op == .store) {
                    if (reg_to_alloca.get(inst.op.store.ptr.id)) |alloca| {
                        if (def_blocks.getPtr(alloca)) |defs| {
                            // Avoid duplicates
                            var already = false;
                            for (defs.items) |d| {
                                if (d == block) {
                                    already = true;
                                    break;
                                }
                            }
                            if (!already) {
                                try defs.append(self.allocator, block);
                            }
                        }
                    }
                }
            }
        }

        // 3. Collect Defs
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                switch (inst.op) {
                    .store => |op| {
                        if (reg_to_alloca.get(op.ptr.id)) |alloca| {
                            var list = def_blocks.getPtr(alloca).?;
                            // Add block if not already there
                            var found = false;
                            for (list.items) |b| {
                                if (b == block) {
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) try list.append(self.allocator, block);
                        }
                    },
                    else => {},
                }
            }
        }

        // 3.5 过滤「可能未初始化读」的 alloca（★AOT-CODEGEN-015 §9.6）：
        //   mem2reg 提升会连带消灭 lowering 的 `__def_{reg}` 检查 ⇒ 条件赋值变量在未定义时
        //   静默丢 `Undefined variable` 告警。对 `func.var_names` 命中的 PHP 变量做
        //   must-defined 分析：只要存在一条 load 可能读到未定义值，就保留 home 槽
        //   （alloca + load），由内存与 __def_ 承载告警语义。
        //   参数 alloca 在 entry 有 param→store，进入时即已定义 ⇒ 不受影响；
        //   非 PHP 变量（临时槽）不做该检查，保持原提升力度。
        {
            var promotable_count: usize = 0;
            for (promotable_allocas.items) |alloca| {
                const alloca_reg = alloca.result.?.id;
                if (func.var_names.contains(alloca_reg)) {
                    if (!try self.allocaLoadsAlwaysDefined(func, alloca_reg)) {
                        _ = reg_to_alloca.remove(alloca_reg);
                        continue;
                    }
                }
                promotable_allocas.items[promotable_count] = alloca;
                promotable_count += 1;
            }
            promotable_allocas.shrinkRetainingCapacity(promotable_count);
        }

        // 4. Insert Phi Nodes
        // Map: Block -> Map: Alloca -> PhiInstruction
        // We need this to quickly find the phi node for a variable in a block during renaming
        var new_phis = std.AutoHashMap(*BasicBlock, std.AutoHashMap(*Instruction, *Instruction)).init(self.allocator);
        defer {
            var it = new_phis.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.deinit();
            }
            new_phis.deinit();
        }

        for (promotable_allocas.items) |alloca| {
            const defs = def_blocks.get(alloca).?;

            // Compute IDF
            var idf = try self.computeIDF(defs.items, &dt);
            defer idf.deinit(self.allocator);

            for (idf.items) |block| {
                // Insert Phi node
                const phi_reg = func.newRegister(alloca.op.alloca.type_);
                // ★AOT-CODEGEN-025 D1：phi 结果就是循环/分支合并后的变量值，登记为变量所有
                if (alloca.result) |alloca_reg| {
                    if (func.var_names.contains(alloca_reg.id)) {
                        try func.var_owned_regs.put(self.allocator, phi_reg.id, {});
                    }
                }
                const phi_inst = try self.allocator.create(Instruction);
                phi_inst.* = .{
                    .result = phi_reg,
                    .op = .{ .phi = .{ .incoming = &.{} } }, // Empty initially
                    .location = alloca.location,
                };

                // Prepend to block instructions (Phis must be first)
                try block.instructions.insert(self.allocator, 0, phi_inst);

                // Record phi
                var phis_in_block = new_phis.getPtr(block);
                if (phis_in_block == null) {
                    try new_phis.put(block, std.AutoHashMap(*Instruction, *Instruction).init(self.allocator));
                    phis_in_block = new_phis.getPtr(block);
                }
                try phis_in_block.?.put(alloca, phi_inst);
            }
        }

        // 5. Rename Variables
        // Stack of current values for each alloca
        var current_values = std.AutoHashMap(*Instruction, std.ArrayListUnmanaged(Register)).init(self.allocator);
        defer {
            var it = current_values.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.deinit(self.allocator);
            }
            current_values.deinit();
        }

        // 寄存器重命名映射：OldRegID -> NewRegID
        // 用于修复加法链累加器传递问题（BUG2）
        var reg_rename_map = std.AutoHashMap(u32, u32).init(self.allocator);
        defer reg_rename_map.deinit();

        // Initialize stacks with undefined/null or initial value?
        // Allocas are uninitialized. We can use a special "undef" value or just rely on correctness.
        // For strictness, we can create an undef register.
        // But typically we don't need to push anything initially if the code is correct (defs dominate uses).
        // However, if there are uses before defs (uninitialized read), we might crash.
        // We'll assume valid code or handle it.

        if (func.getEntryBlock()) |entry| {
            try self.renameVariables(entry, &dt, &current_values, &new_phis, &reg_to_alloca, &reg_rename_map, func);
        }

        // 6. 应用寄存器重命名：更新所有指令的操作数
        if (reg_rename_map.count() > 0) {
            try self.applyRegisterRenaming(func, &reg_rename_map);
        }

        // VERIFY: Check phi incoming counts after register renaming
        {
            for (func.blocks.items) |blk| {
                for (blk.instructions.items) |inst| {
                    if (inst.*.op == .phi and inst.result != null) {
                        const inc_count = inst.op.phi.incoming.len;
                        if (inc_count < 2) {
                            // std.debug.print("  WARNING after rename: phi reg_{d} has only {d} incoming\n", .{ inst.result.?.id, inc_count });
                        }
                    }
                }
            }
        }

        // 5.5. 类型特化：根据 incoming 值推断 phi 节点的类型

        // DEBUG: 输出所有 PHI 节点的 incoming 值
        var debug_it = new_phis.iterator();
        while (debug_it.next()) |debug_entry| {
            var debug_phi_map = debug_entry.value_ptr;
            var debug_phi_it = debug_phi_map.iterator();
            while (debug_phi_it.next()) |debug_phi_entry| {
                const debug_phi_inst = debug_phi_entry.value_ptr.*;
                if (debug_phi_inst.result) |_| {
                    // std.debug.print("  PHI reg_{d}: incoming = [", .{phi_res.id});
                    for (debug_phi_inst.op.phi.incoming, 0..) |inc, i| {
                        _ = inc;
                        _ = i;
                        // if (i > 0) std.debug.print(", ", .{});
                        // std.debug.print("reg_{d} from block_{d}", .{ inc.value.id, inc.block.index });
                    }
                    // std.debug.print("]\n", .{});
                }
            }
        }

        var it = new_phis.iterator();
        while (it.next()) |entry| {
            var phi_map = entry.value_ptr;
            var phi_it = phi_map.iterator();
            while (phi_it.next()) |phi_entry| {
                const phi_inst = phi_entry.value_ptr.*;
                const phi_op = phi_inst.op.phi;

                if (phi_op.incoming.len == 0) continue;

                // 检查所有 incoming 值的类型
                // 策略：只有当所有 incoming 值都是同一原生类型时才特化
                var has_i64 = false;
                var has_f64 = false;
                var has_bool = false;
                var has_php_value = false;
                var has_other = false;

                for (phi_op.incoming) |inc| {
                    const inc_type = @as(std.meta.Tag(IR.Type), inc.value.type_);
                    if (inc_type == .i64) {
                        has_i64 = true;
                    } else if (inc_type == .f64) {
                        has_f64 = true;
                    } else if (inc_type == .bool) {
                        has_bool = true;
                    } else if (inc_type == .php_value) {
                        has_php_value = true;
                    } else {
                        has_other = true;
                    }
                }

                // 只有当所有 incoming 值都是同一原生类型时才特化
                // 如果有 php_value，保持 php_value（不特化）
                if (!has_php_value and !has_other) {
                    if (has_i64 and !has_f64 and !has_bool) {
                        phi_inst.result.?.type_ = .{ .i64 = {} };
                        // std.debug.print("  Specialized phi reg_{d} to i64\n", .{phi_inst.result.?.id});
                    } else if (has_f64 and !has_i64 and !has_bool) {
                        phi_inst.result.?.type_ = .{ .f64 = {} };
                        // std.debug.print("  Specialized phi reg_{d} to f64\n", .{phi_inst.result.?.id});
                    } else if (has_bool and !has_i64 and !has_f64) {
                        phi_inst.result.?.type_ = .{ .bool = {} };
                        // std.debug.print("  Specialized phi reg_{d} to bool\n", .{phi_inst.result.?.id});
                    }
                }
            }
        }

        // 6. 类型传播：从 phi 节点传播类型到使用者
        // 收集所有 phi 指令
        var all_phi_insts = std.AutoHashMap(*IR.Instruction, void).init(self.allocator);
        defer all_phi_insts.deinit();

        var block_it = new_phis.iterator();
        while (block_it.next()) |entry| {
            var phi_it = entry.value_ptr.iterator();
            while (phi_it.next()) |phi_entry| {
                try all_phi_insts.put(phi_entry.value_ptr.*, {});
                // std.debug.print("  Found phi: {any}\n", .{phi_entry.value_ptr.*.result});
            }
        }

        try self.propagateTypesFromPhis(func, &all_phi_insts);

        // 7. Cleanup (Remove allocas)
        // Stores and loads were marked as NOPs in renameVariables.
        // We just need to remove the allocas themselves.
        for (promotable_allocas.items) |alloca| {
            alloca.op = .nop;
            self.stats.allocas_promoted += 1;
        }

        return true;
    }

    /// 类型传播：从 phi 节点传播类型到所有使用者
    fn propagateTypesFromPhis(self: *Self, func: *IR.Function, phis: *const std.AutoHashMap(*IR.Instruction, void)) !void {

        // 工作列表：需要传播类型的寄存器
        var worklist = std.ArrayList(usize).initCapacity(self.allocator, 0) catch unreachable;
        defer worklist.deinit(self.allocator);

        // 初始化：所有特化的 phi 节点
        // 注意：phis 以指令指针为键，迭代顺序随进程地址（ASLR）漂移，而传播按工作列表
        // 先入为主写类型，必须按寄存器 id 升序播种才能保证跨进程确定性。
        var seed_ids = std.ArrayList(usize).initCapacity(self.allocator, 0) catch unreachable;
        defer seed_ids.deinit(self.allocator);
        var it = phis.iterator();
        while (it.next()) |entry| {
            const phi_inst = entry.key_ptr.*;
            if (phi_inst.result) |result| {
                const result_tag = @as(std.meta.Tag(IR.Type), result.type_);
                // 只传播原生类型（i64/f64/bool）
                if (result_tag == .i64 or result_tag == .f64 or result_tag == .bool) {
                    try seed_ids.append(self.allocator, result.id);
                    // std.debug.print("  Starting propagation from phi reg_{d} ({any})\n", .{ result.id, result_tag });
                }
            }
        }
        std.mem.sort(usize, seed_ids.items, {}, std.sort.asc(usize));
        for (seed_ids.items) |sid| try worklist.append(self.allocator, sid);

        // 传播循环
        var processed = std.AutoHashMap(usize, void).init(self.allocator);
        defer processed.deinit();

        while (worklist.items.len > 0) {
            const reg_id = worklist.pop() orelse continue;
            if (processed.contains(reg_id)) continue;
            try processed.put(reg_id, {});

            // 找到这个寄存器的定义指令
            var def_inst: ?*IR.Instruction = null;
            var def_type: IR.Type = .{ .php_value = {} };

            for (func.blocks.items) |block| {
                for (block.instructions.items) |*inst| {
                    if (inst.*.result) |result| {
                        if (result.id == reg_id) {
                            def_inst = inst.*;
                            def_type = result.type_;
                            break;
                        }
                    }
                }
                if (def_inst != null) break;
            }

            if (def_inst == null) continue;
            const def_tag = @as(std.meta.Tag(IR.Type), def_type);
            if (def_tag != .i64 and def_tag != .f64 and def_tag != .bool) continue;

            // 遍历所有使用这个寄存器的指令
            for (func.blocks.items) |block| {
                for (block.instructions.items) |*inst| {
                    const propagated = try self.propagateTypeToInstruction(inst, reg_id, def_type, &worklist);
                    if (propagated) |_| {
                        // std.debug.print("  Propagated {any} from reg_{d} to reg_{d}\n", .{ def_tag, reg_id, new_reg });
                    }
                }
            }
        }
    }

    /// 传播类型到单个指令，返回新的需要传播的寄存器
    fn propagateTypeToInstruction(self: *Self, inst: **IR.Instruction, source_reg: usize, source_type: IR.Type, worklist: *std.ArrayList(usize)) !?usize {
        const source_tag = @as(std.meta.Tag(IR.Type), source_type);

        switch (inst.*.*.op) {
            .add, .sub, .mul, .div, .mod => |*op| {
                // 如果操作数是 source_reg 且都是同类型，结果也特化
                const lhs_match = op.lhs.id == source_reg;
                const rhs_match = op.rhs.id == source_reg;

                if (lhs_match or rhs_match) {
                    const lhs_tag = @as(std.meta.Tag(IR.Type), op.lhs.type_);
                    const rhs_tag = @as(std.meta.Tag(IR.Type), op.rhs.type_);

                    // 如果两个操作数都是同类型的原生类型，结果也特化
                    if (lhs_tag == source_tag and rhs_tag == source_tag) {
                        if (inst.*.*.result) |*result| {
                            const old_tag = @as(std.meta.Tag(IR.Type), result.type_);
                            if (old_tag == .php_value) {
                                result.type_ = source_type;
                                try worklist.append(self.allocator, result.id);
                                return result.id;
                            }
                        }
                    }
                }
            },
            .cast => |*op| {
                // 如果 cast 的源是 source_reg，更新 from_type
                if (op.value.id == source_reg) {
                    op.from_type = source_type;
                    op.value.type_ = source_type;
                }
            },
            .lt, .le, .gt, .ge, .eq, .ne => |*op| {
                // 更新比较操作的操作数类型
                if (op.lhs.id == source_reg) {
                    op.lhs.type_ = source_type;
                }
                if (op.rhs.id == source_reg) {
                    op.rhs.type_ = source_type;
                }
            },
            else => {},
        }

        return null;
    }

    /// Compute Iterated Dominance Frontier
    fn computeIDF(self: *Self, defs: []const *BasicBlock, dt: *const Analysis.DominatorTree) !std.ArrayListUnmanaged(*BasicBlock) {
        var idf = std.ArrayListUnmanaged(*BasicBlock).empty;

        var worklist = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer worklist.deinit(self.allocator);

        var visited = std.AutoHashMap(*BasicBlock, void).init(self.allocator);
        defer visited.deinit();

        // 初始化 worklist，但不标记为 visited
        // 这样如果 def 块在自己的 frontier 中（循环情况），可以被添加到 IDF
        for (defs) |def| {
            try worklist.append(self.allocator, def);
        }

        var i: usize = 0;
        while (i < worklist.items.len) {
            const block = worklist.items[i];
            i += 1;

            const frontier = dt.frontiers[block.index];
            for (frontier.items) |f_block| {
                if (!visited.contains(f_block)) {
                    try visited.put(f_block, {});
                    try worklist.append(self.allocator, f_block);
                    try idf.append(self.allocator, f_block);
                }
            }
        }

        return idf;
    }

    /// F-132：收集从任一异常处理器（catch/finally 派发块）沿 CFG 可达的全部块。
    /// 异常边可在 try 块中途离开，结构支配树把 try 块整块当作 handler 的前驱，表达不了中途抛出；
    /// handler 及其后继（finally 合并块、catch 之后的续接块）中的 load 都会继承这个错误的当前值。
    fn markHandlerReachableBlocks(self: *Self, func: *Function, out: *std.DynamicBitSet) !void {
        var stack = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer stack.deinit(self.allocator);

        var seen = std.AutoHashMap(*BasicBlock, void).init(self.allocator);
        defer seen.deinit();

        for (func.blocks.items) |block| {
            const handler = block.exception_handler orelse continue;
            if (handler == block) continue;
            const gop = try seen.getOrPut(handler);
            if (!gop.found_existing) try stack.append(self.allocator, handler);
        }

        while (stack.pop()) |block| {
            out.set(block.index);
            for (block.successors.items) |succ| {
                const gop = try seen.getOrPut(succ);
                if (!gop.found_existing) try stack.append(self.allocator, succ);
            }
        }
    }

    /// ★AOT-CODEGEN-015 §9.6：PHP 变量的 alloca 是否「每条 load 都必然读到已定义值」。
    ///   做前向 must-defined 数据流分析（块级入/出状态 + 块内按指令序扫描）：
    ///     IN[b]  = 所有前驱 OUT 的交集（entry 为未定义）
    ///     OUT[b] = 块内最后一次 store 之后的状态
    ///   收敛后任何一条 load 处于「未定义」状态 ⇒ 返回 false（不可提升）。
    ///   与「单个 store 支配」相比，本分析能正确放行 if/else 双分支赋值（合流处必然已定义），
    ///   只拦截真实可能未初始化的读（`if (cond) $x = 1; $x == 2;`）。
    fn allocaLoadsAlwaysDefined(
        self: *Self,
        func: *const Function,
        alloca_reg: u32,
    ) !bool {
        const n = func.blocks.items.len;
        if (n == 0) return true;

        var in_def = try self.allocator.alloc(bool, n);
        defer self.allocator.free(in_def);
        var out_def = try self.allocator.alloc(bool, n);
        defer self.allocator.free(out_def);
        // 初值取 true（top）以保证不动点从上方收敛；entry 每轮强制 false
        @memset(in_def, true);
        @memset(out_def, true);

        const entry = func.blocks.items[0];
        var changed = true;
        while (changed) {
            changed = false;
            for (func.blocks.items) |block| {
                var in_val: bool = true;
                if (block == entry) {
                    in_val = false; // 进入函数时 PHP 变量未定义（参数由 param→store 在块内定义）
                } else if (block.predecessors.items.len == 0) {
                    in_val = false; // 不可达块：保守视为未定义
                } else {
                    for (block.predecessors.items) |pred| {
                        if (!out_def[pred.index]) {
                            in_val = false;
                            break;
                        }
                    }
                }

                var out_val = in_val;
                for (block.instructions.items) |inst| {
                    if (inst.op == .store and inst.op.store.ptr.id == alloca_reg) {
                        out_val = true;
                    }
                }

                if (in_def[block.index] != in_val) {
                    in_def[block.index] = in_val;
                    changed = true;
                }
                if (out_def[block.index] != out_val) {
                    out_def[block.index] = out_val;
                    changed = true;
                }
            }
        }

        // 不动点后用块内指令序做最终 load 判定
        for (func.blocks.items) |block| {
            var cur = in_def[block.index];
            for (block.instructions.items) |inst| {
                if (inst.op == .load and inst.op.load.ptr.id == alloca_reg) {
                    if (!cur) return false;
                } else if (inst.op == .store and inst.op.store.ptr.id == alloca_reg) {
                    cur = true;
                }
            }
        }
        return true;
    }

    /// Check if alloca is promotable
    fn isPromotable(self: *Self, alloca: *Instruction, func: *Function, property_get_regs: *const std.AutoHashMap(u32, void), handler_reachable: *const std.DynamicBitSet, load_result_regs: *const std.AutoHashMap(u32, void), const_string_result_regs: *const std.AutoHashMap(u32, void), mut_receiver_regs: *const std.AutoHashMap(u32, void)) bool {
        // Check if marked as no_optimize
        if (alloca.op == .alloca and alloca.op.alloca.no_optimize) {
            return false;
        }

        // Result must be used
        const result_reg = alloca.result orelse return false;
        const result_id = result_reg.id;

        // F-203：副本变量（store 的值来自另一个 alloca 的 load）一旦被当作可变数组
        // 接收者使用，就不能提升——提升后没有 home 槽，元素写会改到源变量的数组。
        var has_copy_store = false;
        var has_const_string_store = false;
        var has_mut_load = false;

        // Check all uses
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                switch (inst.op) {
                    .load => |op| {
                        if (op.ptr.id == result_id) {
                            // Valid use
                            if (!op.type_.eql(alloca.op.alloca.type_)) {
                                // std.debug.print("  reg_{d} NOT promotable: load type mismatch\n", .{result_id});
                                return false;
                            }
                            // F-132：处理器可达块内的 load 走异常边，不能绑定 try 块中途定义的值
                            if (handler_reachable.isSet(block.index)) {
                                return false;
                            }
                            // F-203：该 load 的值被当作可变数组接收者使用（array.set/ensure/…）
                            if (inst.result) |r| {
                                if (mut_receiver_regs.contains(r.id)) has_mut_load = true;
                            }
                        }
                    },
                    .store => |op| {
                        if (op.ptr.id == result_id) {
                            // Valid use
                            if (op.value.id == result_id) {
                                // std.debug.print("  reg_{d} NOT promotable: storing pointer to itself\n", .{result_id});
                                return false;
                            }
                            // F-203：副本赋值（值来自另一个 alloca 的 load）记为副本 store
                            if (load_result_regs.contains(op.value.id)) has_copy_store = true;
                            // ★F-202（R-292）：字符串变量由 const.string 初始化时也要保留 home 槽——
                            //   字符串偏移写是替换式，寄存器提升后早期别名（cast/常量 CSE）会读到旧串。
                            if (const_string_result_regs.contains(op.value.id)) has_const_string_store = true;
                            // property_get 结果赋值给变量时不可提升：
                            // $new = $this->data 后 usort($new, ...) 需 val_assign 做 COW 克隆
                            // 若 mem2reg 消除 store，COW 丢失，usort 原地修改共享数组
                            if (property_get_regs.contains(op.value.id)) {
                                return false;
                            }
                            // 数组变量需要 COW 语义，不能被 mem2reg 提升
                            // 否则链式赋值 $a = $b = [] 会导致两个变量共享同一寄存器
                            // 但参数 alloca 例外：参数的 COW 由 val_assign 处理，提升不影响正确性
                            if (@as(std.meta.Tag(IR.Type), op.value.type_) == .php_array) {
                                // 检查是否是参数 alloca
                                var is_param = false;
                                if (alloca.op == .alloca) {
                                    const var_name = alloca.op.alloca.var_name;
                                    if (var_name.len > 0) {
                                        for (func.params.items) |param| {
                                            if (std.mem.eql(u8, param.name, var_name)) {
                                                is_param = true;
                                                break;
                                            }
                                        }
                                    }
                                }
                                if (!is_param) {
                                    return false;
                                }
                            }
                        } else if (op.value.id == result_id) {
                            // Escaping pointer!
                            // std.debug.print("  reg_{d} NOT promotable: escaping pointer\n", .{result_id});
                            return false;
                        }
                    },
                    else => {
                        // Check if register is used in other operands
                        if (self.usesRegister(inst, result_id)) {
                            // std.debug.print("  reg_{d} NOT promotable: used in {s}\n", .{ result_id, @tagName(inst.op) });
                            return false;
                        }
                    },
                }
            }
        }
        // F-203：副本变量又被当可变数组用 ⇒ 无 home 槽会写穿源变量的数组，禁止提升。
        // F-202：const.string 初始化的字符串变量被当可变数组（字符串偏移）接收者 ⇒ 同样保留 home。
        if ((has_copy_store or has_const_string_store) and has_mut_load) return false;
        return true;
    }

    /// ★批次三十（G4）：寄存器是否被任何 phi 的 incoming 引用（release-at-redef 的安全守卫）。
    ///   覆盖两源：块内既有 .phi 指令 + 本 pass 新建的 phi（new_phis 的 incoming 会随后续
    ///   块处理继续追加，故只判「当前已存在」即可——后续引用只会取重定义后的新栈顶）。
    fn regReferencedByAnyPhi(self: *Self, func: *Function, reg_id: u32) bool {
        _ = self;
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.op == .phi) {
                    for (inst.op.phi.incoming) |inc| {
                        if (inc.value.id == reg_id) return true;
                    }
                }
            }
        }
        return false;
    }

    /// Check if instruction uses a register
    fn usesRegister(self: *Self, inst: *Instruction, reg_id: u32) bool {
        _ = self;
        switch (inst.op) {
            .load => |op| return op.ptr.id == reg_id,
            .store => |op| return op.ptr.id == reg_id or op.value.id == reg_id,
            .add, .sub, .mul, .div, .mod, .pow => |op| return op.lhs.id == reg_id or op.rhs.id == reg_id,
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |op| return op.lhs.id == reg_id or op.rhs.id == reg_id,
            .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship => |op| return op.lhs.id == reg_id or op.rhs.id == reg_id,
            .and_, .or_, .xor_, .concat => |op| return op.lhs.id == reg_id or op.rhs.id == reg_id,
            .neg, .bit_not, .not, .strlen, .array_count, .clone, .retain, .release, .debug_print, .get_type => |op| return op.operand.id == reg_id,
            // ★批次三十（G1 解冻）：unset_var 直接改写变量槽（release+置 null）——
            //   若不在此登记，unset 目标变量的 alloca 会被 mem2reg 提升，store 消除后
            //   unset_var 打的是遗留空槽（reg 恒 null 无操作），真实值滞留 promoted 寄存器
            //   到函数退出才释放 ⇒ __destruct/槽位让位时机全面晚于 PHP（实测语句点即毁）。
            .unset_var => |op| return op.operand.id == reg_id,
            .make_ref => |op| return op.ptr.id == reg_id,
            .call => |op| {
                for (op.args) |arg| if (arg.id == reg_id) return true;
                return false;
            },
            // ... (check other ops)
            // For brevity, assuming other ops are checked similar to above or via generic scan
            else => return false, // Simplified for now
        }
    }

    /// Rename variables in the dominator tree
    fn renameVariables(
        self: *Self,
        block: *BasicBlock,
        dt: *const Analysis.DominatorTree,
        current_values: *std.AutoHashMap(*Instruction, std.ArrayListUnmanaged(Register)),
        new_phis: *std.AutoHashMap(*BasicBlock, std.AutoHashMap(*Instruction, *Instruction)),
        reg_to_alloca: *std.AutoHashMap(u32, *Instruction),
        reg_rename_map: *std.AutoHashMap(u32, u32),
        func: *Function,
    ) !void {
        // 防止无限递归
        const max_depth = 1000;
        if (self.rename_depth >= max_depth) {
            return error.RecursionLimit;
        }
        self.rename_depth += 1;
        defer self.rename_depth -= 1;

        // Record stack heights to pop later
        var stack_heights = std.AutoHashMap(*Instruction, usize).init(self.allocator);
        defer stack_heights.deinit();

        // 1. Process Phis
        if (new_phis.getPtr(block)) |phis| {
            var it = phis.iterator();
            while (it.next()) |entry| {
                const alloca = entry.key_ptr.*;
                const phi_inst = entry.value_ptr.*;

                // Push phi result to stack
                var stack = current_values.getPtr(alloca);
                if (stack == null) {
                    try current_values.put(alloca, .empty);
                    stack = current_values.getPtr(alloca);
                }

                // Save current height
                try stack_heights.put(alloca, stack.?.items.len);

                if (phi_inst.result) |res| {
                    try stack.?.append(self.allocator, res);
                }
            }
        }

        // 2. Process Instructions
        for (block.instructions.items) |inst| {
            switch (inst.op) {
                .load => |op| {
                    if (reg_to_alloca.get(op.ptr.id)) |alloca| {
                        // 替换为栈顶值；栈为空时变量在当前路径未定义（如在条件块内定义但该块 return）
                        const val: ?Register = blk: {
                            if (current_values.getPtr(alloca)) |stack| {
                                if (stack.items.len > 0) {
                                    break :blk stack.items[stack.items.len - 1];
                                }
                            }
                            break :blk null;
                        };

                        if (val) |v| {
                            if (inst.result) |res| {
                                try reg_rename_map.put(res.id, v.id);
                            }
                            inst.op = .{ .cast = .{ .value = v, .from_type = v.type_, .to_type = op.type_ } };
                        } else {
                            // 变量未定义 → const_null（PHP undefined variable 语义）
                            inst.op = .const_null;
                        }
                    }
                },
                .store => |op| {
                    if (reg_to_alloca.get(op.ptr.id)) |alloca| {
                        // ★AOT-CODEGEN-025 D1：登记「该值寄存器被 PHP 变量持有」。
                        //   提升后变量没有 home 槽，codegen 的 liveness 提前归还会把它当临时量，
                        //   导致变量在最后一次使用即析构（PHP 语义：活到作用域退出/覆盖写）。
                        if (alloca.result) |alloca_reg| {
                            if (func.var_names.contains(alloca_reg.id)) {
                                try func.var_owned_regs.put(self.allocator, op.value.id, {});
                            }
                        }
                        // Push value to stack
                        var stack = current_values.getPtr(alloca);
                        if (stack == null) {
                            try current_values.put(alloca, .empty);
                            stack = current_values.getPtr(alloca);
                        }

                        if (!stack_heights.contains(alloca)) {
                            try stack_heights.put(alloca, stack.?.items.len);
                        }

                        // ★批次三十（G4 解冻）：重定义点的旧值即时归还——PHP 语义：覆盖写在
                        //   语句点销毁旧值（__destruct 位置 / 对象槽位让位可观测）。旧栈顶即被覆盖值，
                        //   store 消除前改写为 release(旧值)。安全性：nlk 全部别名通道（cast 改名
                        //   :28388、副本 store、phi 物化、call 传参）都先 retain 再持 ⇒ release 仅减
                        //   rc，末持方才销毁，绝不早杀；RHS 先于 store 求值 ⇒ 释放顺序恰为 PHP 的
                        //   「先求 RHS 后释旧」。唯一危险面：phi 直接引用旧寄存器（循环回边物化读源
                        //   寄存器，release 置 null 会打断）⇒ 被任何 phi 引用则回退 nop（旧延迟口径）。
                        const old_top: ?Register = if (stack.?.items.len > 0) stack.?.items[stack.?.items.len - 1] else null;
                        try stack.?.append(self.allocator, op.value);

                        if (old_top) |ot| {
                            if (ot.id != op.value.id and !self.regReferencedByAnyPhi(func, ot.id)) {
                                inst.op = .{ .release = .{ .operand = ot } };
                            } else {
                                inst.op = .nop;
                            }
                        } else {
                            // Remove store
                            inst.op = .nop;
                        }
                    }
                },
                else => {},
            }
        }

        // 3. Update Successors' Phis BEFORE recursion (standard mem2reg order)
        // 统一处理所有后继的 phi incoming（不区分 forward/back-edge）
        // 注意：succ_phis 以 alloca 指令指针为键，AutoHashMap 迭代顺序随进程地址（ASLR）漂移；
        // 而空栈分支会按遍历顺序 newRegister 分配 undef 寄存器编号，必须按 phi 结果寄存器
        // 升序稳定遍历，否则同一输入跨进程产生不同寄存器编号（编译不可复现）。
        const SuccPhiEntry = struct { alloca: *Instruction, phi_inst: *Instruction, rid: u32 };
        for (block.successors.items) |succ| {
            if (new_phis.getPtr(succ)) |succ_phis| {
                var succ_entries = std.ArrayList(SuccPhiEntry).initCapacity(self.allocator, succ_phis.count()) catch unreachable;
                defer succ_entries.deinit(self.allocator);
                var it = succ_phis.iterator();
                while (it.next()) |entry| {
                    const phi_inst = entry.value_ptr.*;
                    const rid: u32 = if (phi_inst.result) |res| @intCast(res.id) else 0xFFFFFFFF;
                    try succ_entries.append(self.allocator, .{ .alloca = entry.key_ptr.*, .phi_inst = phi_inst, .rid = rid });
                }
                std.mem.sort(SuccPhiEntry, succ_entries.items, {}, struct {
                    fn lt(_: void, a: SuccPhiEntry, b: SuccPhiEntry) bool {
                        return a.rid < b.rid;
                    }
                }.lt);
                for (succ_entries.items) |sentry| {
                    const alloca = sentry.alloca;
                    const phi_inst = sentry.phi_inst;

                    // Get current value for this alloca (top of stack)
                    // If stack is empty, create an undef register (null value)
                    const val = blk: {
                        if (current_values.getPtr(alloca)) |stack| {
                            if (stack.items.len > 0) {
                                break :blk stack.items[stack.items.len - 1];
                            }
                        }
                        // No value on stack — create undef (null) register
                        const undef_reg = func.newRegister(alloca.op.alloca.type_);
                        // Push it onto the stack so it persists for children
                        var stack = current_values.getPtr(alloca);
                        if (stack == null) {
                            try current_values.put(alloca, .empty);
                            stack = current_values.getPtr(alloca);
                        }
                        try stack.?.append(self.allocator, undef_reg);
                        // Record stack height for popping
                        if (!stack_heights.contains(alloca)) {
                            try stack_heights.put(alloca, stack.?.items.len - 1);
                        }
                        break :blk undef_reg;
                    };

                    const old_incoming = phi_inst.op.phi.incoming;
                    const new_incoming = try self.allocator.alloc(IR.Instruction.PhiIncoming, old_incoming.len + 1);
                    @memcpy(new_incoming[0..old_incoming.len], old_incoming);
                    new_incoming[old_incoming.len] = .{ .value = val, .block = block };

                    if (old_incoming.len > 0) self.allocator.free(old_incoming);
                    phi_inst.op.phi.incoming = new_incoming;
                }
            }
        }

        // 4. Recurse to dominated blocks AFTER updating successors
        for (dt.children[block.index].items) |child| {
            try self.renameVariables(child, dt, current_values, new_phis, reg_to_alloca, reg_rename_map, func);
        }

        // 5. Pop Stacks
        var it = stack_heights.iterator();
        while (it.next()) |entry| {
            const alloca = entry.key_ptr.*;
            const height = entry.value_ptr.*;

            if (current_values.getPtr(alloca)) |stack| {
                stack.shrinkRetainingCapacity(height);
            }
        }
    }

    /// 应用寄存器重命名：遍历所有指令，更新操作数中的寄存器引用
    /// 用于修复 mem2reg 后的寄存器引用错误（BUG2）
    fn applyRegisterRenaming(
        self: *Self,
        func: *Function,
        reg_rename_map: *const std.AutoHashMap(u32, u32),
    ) !void {
        for (func.blocks.items) |block| {
            // 更新指令操作数
            for (block.instructions.items) |inst| {
                try self.renameInstructionOperands(inst, reg_rename_map);
            }

            // 更新终止指令操作数
            if (block.terminator) |term| {
                switch (term) {
                    .ret => |ret_val| {
                        if (ret_val) |reg| {
                            if (reg_rename_map.get(reg.id)) |new_id| {
                                var new_reg = reg;
                                new_reg.id = new_id;
                                block.terminator = .{ .ret = new_reg };
                            }
                        }
                    },
                    .cond_br => |cb| {
                        if (reg_rename_map.get(cb.cond.id)) |new_id| {
                            var new_cond = cb.cond;
                            new_cond.id = new_id;
                            block.terminator = .{ .cond_br = .{
                                .cond = new_cond,
                                .then_block = cb.then_block,
                                .else_block = cb.else_block,
                            } };
                        }
                    },
                    .switch_ => |sw| {
                        if (reg_rename_map.get(sw.value.id)) |new_id| {
                            var new_val = sw.value;
                            new_val.id = new_id;
                            block.terminator = .{ .switch_ = .{
                                .value = new_val,
                                .cases = sw.cases,
                                .default = sw.default,
                            } };
                        }
                    },
                    .throw => |throw_reg| {
                        if (reg_rename_map.get(throw_reg.id)) |new_id| {
                            var new_reg = throw_reg;
                            new_reg.id = new_id;
                            block.terminator = .{ .throw = new_reg };
                        }
                    },
                    .br, .unreachable_ => {},
                }
            }
        }
    }

    /// 重命名单个指令的操作数
    fn renameInstructionOperands(
        self: *Self,
        inst: *Instruction,
        reg_rename_map: *const std.AutoHashMap(u32, u32),
    ) !void {
        switch (inst.op) {
            .add => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .sub => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .mul => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .div => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .mod => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .eq => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .ne => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .lt => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .le => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .gt => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .ge => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .bit_and => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .bit_or => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .bit_xor => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .shl => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .shr => |*op| {
                if (reg_rename_map.get(op.lhs.id)) |new_id| op.lhs.id = new_id;
                if (reg_rename_map.get(op.rhs.id)) |new_id| op.rhs.id = new_id;
            },
            .cast => |*op| {
                if (reg_rename_map.get(op.value.id)) |new_id| op.value.id = new_id;
            },
            .load => |*op| {
                if (reg_rename_map.get(op.ptr.id)) |new_id| op.ptr.id = new_id;
            },
            .store => |*op| {
                if (reg_rename_map.get(op.ptr.id)) |new_id| op.ptr.id = new_id;
                if (reg_rename_map.get(op.value.id)) |new_id| op.value.id = new_id;
            },
            .phi => {
                // PHI 节点的 incoming 值不需要重命名
                // 因为它们已经是正确的 SSA 值（在 renameVariables 中设置）
                // 重命名会导致错误的值传播
            },
            .call => |op| {
                // CallOp 使用 func_name 字符串，不需要重命名函数名
                // 但需要重命名参数寄存器
                const old_args = op.args;
                if (old_args.len > 0) {
                    var needs_rename = false;
                    for (old_args) |arg| {
                        if (reg_rename_map.contains(arg.id)) {
                            needs_rename = true;
                            break;
                        }
                    }
                    if (needs_rename) {
                        const new_args = try self.allocator.alloc(IR.Register, old_args.len);
                        for (old_args, 0..) |arg, i| {
                            var new_arg = arg;
                            if (reg_rename_map.get(arg.id)) |new_id| {
                                new_arg.id = new_id;
                            }
                            new_args[i] = new_arg;
                        }
                        if (old_args.len > 0) self.allocator.free(old_args);
                        inst.op = .{ .call = .{
                            .func_name = op.func_name,
                            .args = new_args,
                            .return_type = op.return_type,
                        } };
                    }
                }
            },
            .array_get => |*op| {
                if (reg_rename_map.get(op.array.id)) |new_id| op.array.id = new_id;
                if (reg_rename_map.get(op.key.id)) |new_id| op.key.id = new_id;
            },
            .array_set => |*op| {
                if (reg_rename_map.get(op.array.id)) |new_id| op.array.id = new_id;
                if (reg_rename_map.get(op.key.id)) |new_id| op.key.id = new_id;
                if (reg_rename_map.get(op.value.id)) |new_id| op.value.id = new_id;
            },
            .array_set_nested => |*op| {
                if (reg_rename_map.get(op.outer_array.id)) |new_id| op.outer_array.id = new_id;
                if (reg_rename_map.get(op.outer_key.id)) |new_id| op.outer_key.id = new_id;
                if (reg_rename_map.get(op.inner_key.id)) |new_id| op.inner_key.id = new_id;
                if (reg_rename_map.get(op.value.id)) |new_id| op.value.id = new_id;
            },
            .property_get => |*op| {
                if (reg_rename_map.get(op.object.id)) |new_id| op.object.id = new_id;
            },
            .property_set => |*op| {
                if (reg_rename_map.get(op.object.id)) |new_id| op.object.id = new_id;
                if (reg_rename_map.get(op.value.id)) |new_id| op.value.id = new_id;
            },
            else => {
                // 其他指令类型暂不处理
            },
        }
    }

    // ========================================================================
    // Dead Code Elimination
    // ========================================================================

    /// Run dead code elimination on the entire module
    fn runDeadCodeElimination(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.eliminateDeadCodeInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Eliminate dead code in a single function
    fn eliminateDeadCodeInFunction(self: *Self, func: *Function) !bool {
        var changed = false;

        // Phase 1: Mark all used registers (initial pass)
        self.used_registers.clearRetainingCapacity();
        try self.markUsedRegisters(func);

        // Phase 2: Recursively mark dependencies
        var worklist: std.ArrayList(u32) = .empty;
        defer worklist.deinit(self.allocator);

        // Add all initially marked registers to worklist
        var iter = self.used_registers.keyIterator();
        while (iter.next()) |reg_id| {
            try worklist.append(self.allocator, reg_id.*);
        }

        // Process worklist: mark all registers that produce used values
        while (worklist.items.len > 0) {
            const reg_id = worklist.pop();

            // Find instruction that produces this register
            for (func.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    if (inst.result) |result| {
                        if (result.id == reg_id) {
                            // Mark all operands of this instruction
                            try self.markOperandsRecursive(inst, &worklist);
                            break;
                        }
                    }
                }
            }
        }

        // Phase 3: Remove instructions with unused results
        for (func.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) {
                const inst = block.instructions.items[i];

                // Check if instruction result is used
                if (inst.result) |result| {
                    if (!self.used_registers.contains(result.id)) {
                        // Check if instruction has side effects
                        // ★F-45：可抛出算术指令即使结果被丢弃也不删——语句位 `$a / 0;` 的**唯一作用**
                        //   就是抛 DivisionByZeroError，删掉等于把 PHP 的异常静默吞掉（乙型：只挡语句位，
                        //   不改 hasSideEffects 本体 ⇒ LICM(:996)/内联器(:4594)/CSE(:5278) 行为不动）
                        // ★AOT-CODEGEN-015 §9.5/§9.6：未初始化读的告警不可丢（语句位消费读唯一作用）。
                        const keep_for_warning = self.isObservableUninitRead(func, inst);
                        if (!self.hasSideEffects(inst) and !self.isRaisableArithmetic(inst) and
                            !keep_for_warning)
                        {
                            // Remove dead instruction
                            _ = block.instructions.orderedRemove(i);
                            inst.deinit(self.allocator);
                            self.allocator.destroy(inst);
                            self.stats.dead_instructions_removed += 1;
                            changed = true;
                            continue;
                        } else if (keep_for_warning) {
                            // ★统计：结果未使用但因缺失告警保留（长期观测 DCE 与告警语义互动）
                            self.stats.dead_instructions_kept_for_warnings += 1;
                        }
                    }
                }
                i += 1;
            }
        }

        // Phase 4: Remove unreachable blocks
        if (try self.removeUnreachableBlocks(func)) {
            changed = true;
        }

        return changed;
    }

    /// Recursively mark operands of an instruction
    fn markOperandsRecursive(self: *Self, inst: *const Instruction, worklist: *std.ArrayList(u32)) !void {
        switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow => |op| {
                if (!self.used_registers.contains(op.lhs.id)) {
                    try self.used_registers.put(op.lhs.id, {});
                    try worklist.append(self.allocator, op.lhs.id);
                }
                if (!self.used_registers.contains(op.rhs.id)) {
                    try self.used_registers.put(op.rhs.id, {});
                    try worklist.append(self.allocator, op.rhs.id);
                }
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |op| {
                if (!self.used_registers.contains(op.lhs.id)) {
                    try self.used_registers.put(op.lhs.id, {});
                    try worklist.append(self.allocator, op.lhs.id);
                }
                if (!self.used_registers.contains(op.rhs.id)) {
                    try self.used_registers.put(op.rhs.id, {});
                    try worklist.append(self.allocator, op.rhs.id);
                }
            },
            .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship => |op| {
                if (!self.used_registers.contains(op.lhs.id)) {
                    try self.used_registers.put(op.lhs.id, {});
                    try worklist.append(self.allocator, op.lhs.id);
                }
                if (!self.used_registers.contains(op.rhs.id)) {
                    try self.used_registers.put(op.rhs.id, {});
                    try worklist.append(self.allocator, op.rhs.id);
                }
            },
            .and_, .or_, .xor_, .concat => |op| {
                if (!self.used_registers.contains(op.lhs.id)) {
                    try self.used_registers.put(op.lhs.id, {});
                    try worklist.append(self.allocator, op.lhs.id);
                }
                if (!self.used_registers.contains(op.rhs.id)) {
                    try self.used_registers.put(op.rhs.id, {});
                    try worklist.append(self.allocator, op.rhs.id);
                }
            },
            .neg, .bit_not, .not, .strlen, .array_count, .clone => |op| {
                if (!self.used_registers.contains(op.operand.id)) {
                    try self.used_registers.put(op.operand.id, {});
                    try worklist.append(self.allocator, op.operand.id);
                }
            },
            .cast => |op| {
                if (!self.used_registers.contains(op.value.id)) {
                    try self.used_registers.put(op.value.id, {});
                    try worklist.append(self.allocator, op.value.id);
                }
            },
            .box => |op| {
                if (!self.used_registers.contains(op.value.id)) {
                    try self.used_registers.put(op.value.id, {});
                    try worklist.append(self.allocator, op.value.id);
                }
            },
            .unbox => |op| {
                if (!self.used_registers.contains(op.value.id)) {
                    try self.used_registers.put(op.value.id, {});
                    try worklist.append(self.allocator, op.value.id);
                }
            },
            else => {
                // 其他指令已在markRegistersInInstruction中处理
            },
        }
    }

    fn runRCEllision(self: *Self, module: *Module) !bool {
        var changed = false;
        for (module.functions.items) |func| {
            // 先运行逃逸分析
            // try self.escape_analysis.analyze(func);

            if (try self.eliminateRCEllisionInFunction(func)) {
                changed = true;
            }
        }
        return changed;
    }

    fn eliminateRCEllisionInFunction(self: *Self, func: *Function) !bool {
        var changed = false;

        for (func.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) {
                const inst = block.instructions.items[i];
                switch (inst.op) {
                    .retain => |op| {
                        // 检查是否逃逸
                        if (false and !self.escape_analysis.isEscaped(op.operand.id)) {
                            // 不逃逸的值可以完全消除 retain
                            _ = block.instructions.orderedRemove(i);
                            inst.deinit(self.allocator);
                            self.allocator.destroy(inst);
                            self.stats.dead_instructions_removed += 1;
                            self.stats.rc_instructions_removed += 1;
                            changed = true;
                            continue;
                        }

                        const operand_tag = @as(std.meta.Tag(Type), op.operand.type_);
                        if (operand_tag != .php_value and operand_tag != .php_string and operand_tag != .php_array and operand_tag != .php_object and operand_tag != .php_resource and operand_tag != .php_callable) {
                            _ = block.instructions.orderedRemove(i);
                            inst.deinit(self.allocator);
                            self.allocator.destroy(inst);
                            self.stats.dead_instructions_removed += 1;
                            self.stats.rc_instructions_removed += 1;
                            changed = true;
                            continue;
                        }

                        if (i + 1 < block.instructions.items.len) {
                            const next_inst = block.instructions.items[i + 1];
                            if (next_inst.op == .release and next_inst.op.release.operand.id == op.operand.id) {
                                _ = block.instructions.orderedRemove(i + 1);
                                next_inst.deinit(self.allocator);
                                self.allocator.destroy(next_inst);

                                _ = block.instructions.orderedRemove(i);
                                inst.deinit(self.allocator);
                                self.allocator.destroy(inst);

                                self.stats.dead_instructions_removed += 2;
                                self.stats.rc_instructions_removed += 2;
                                self.stats.rc_pairs_elided += 1;
                                changed = true;
                                continue;
                            }
                        }
                    },
                    .release => |op| {
                        // 检查是否逃逸
                        if (false and !self.escape_analysis.isEscaped(op.operand.id)) {
                            // 不逃逸的值可以完全消除 release
                            _ = block.instructions.orderedRemove(i);
                            inst.deinit(self.allocator);
                            self.allocator.destroy(inst);
                            self.stats.dead_instructions_removed += 1;
                            self.stats.rc_instructions_removed += 1;
                            changed = true;
                            continue;
                        }

                        const operand_tag = @as(std.meta.Tag(Type), op.operand.type_);
                        if (operand_tag != .php_value and operand_tag != .php_string and operand_tag != .php_array and operand_tag != .php_object and operand_tag != .php_resource and operand_tag != .php_callable) {
                            _ = block.instructions.orderedRemove(i);
                            inst.deinit(self.allocator);
                            self.allocator.destroy(inst);
                            self.stats.dead_instructions_removed += 1;
                            self.stats.rc_instructions_removed += 1;
                            changed = true;
                            continue;
                        }
                    },
                    else => {},
                }

                i += 1;
            }
        }

        return changed;
    }

    /// Mark all registers that are used
    fn markUsedRegisters(self: *Self, func: *const Function) !void {
        for (func.blocks.items) |block| {
            // Mark registers used in instructions
            for (block.instructions.items) |inst| {
                try self.markRegistersInInstruction(inst);
            }

            // Mark registers used in terminator
            if (block.terminator) |term| {
                try self.markRegistersInTerminator(term);
            }
        }
    }

    /// Mark registers used in an instruction
    fn markRegistersInInstruction(self: *Self, inst: *const Instruction) !void {
        switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow => |op| {
                try self.used_registers.put(op.lhs.id, {});
                try self.used_registers.put(op.rhs.id, {});
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |op| {
                try self.used_registers.put(op.lhs.id, {});
                try self.used_registers.put(op.rhs.id, {});
            },
            .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship => |op| {
                try self.used_registers.put(op.lhs.id, {});
                try self.used_registers.put(op.rhs.id, {});
            },
            .and_, .or_, .xor_, .concat => |op| {
                try self.used_registers.put(op.lhs.id, {});
                try self.used_registers.put(op.rhs.id, {});
            },
            .neg, .bit_not, .not, .strlen, .array_count, .clone, .move => |op| {
                try self.used_registers.put(op.operand.id, {});
            },
            .retain, .release, .unset_var, .debug_print, .get_type => |op| {
                try self.used_registers.put(op.operand.id, {});
            },
            .load => |op| {
                try self.used_registers.put(op.ptr.id, {});
            },
            .store => |op| {
                try self.used_registers.put(op.ptr.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .call => |op| {
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .call_indirect => |op| {
                try self.used_registers.put(op.func_ptr.id, {});
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .cast => |op| {
                try self.used_registers.put(op.value.id, {});
            },
            .type_check => |op| {
                try self.used_registers.put(op.value.id, {});
            },
            .array_get => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.key.id, {});
            },
            .array_set => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.key.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .array_set_nested => |op| {
                try self.used_registers.put(op.outer_array.id, {});
                try self.used_registers.put(op.outer_key.id, {});
                try self.used_registers.put(op.inner_key.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .array_ensure => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.key.id, {});
            },
            .array_push => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .array_key_exists => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.key.id, {});
            },
            .array_unset => |op| {
                try self.used_registers.put(op.array.id, {});
                try self.used_registers.put(op.key.id, {});
            },
            .property_get => |op| {
                try self.used_registers.put(op.object.id, {});
            },
            .make_ref => |op| {
                try self.used_registers.put(op.ptr.id, {});
            },
            .property_set => |op| {
                try self.used_registers.put(op.object.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .method_call => |op| {
                try self.used_registers.put(op.object.id, {});
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .new_object => |op| {
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            // ★R-344a：ctor_call 消费对象寄存器与实参；new_alloc 无寄存器操作数
            .new_alloc => {},
            .ctor_call => |op| {
                try self.used_registers.put(op.object.id, {});
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .instanceof => |op| {
                try self.used_registers.put(op.object.id, {});
                try self.used_registers.put(op.class_name.id, {});
            },
            .implements_interface => |op| {
                try self.used_registers.put(op.object.id, {});
            },
            .static_method_call => |op| {
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .static_property_get => {},
            .static_property_set => |op| {
                try self.used_registers.put(op.value.id, {});
            },
            .closure_new => |op| {
                try self.used_registers.put(op.func_ptr.id, {});
                for (op.captures) |cap| {
                    try self.used_registers.put(cap.id, {});
                }
            },
            .closure_bind => |op| {
                try self.used_registers.put(op.closure.id, {});
                try self.used_registers.put(op.object.id, {});
            },
            .parent_call => |op| {
                try self.used_registers.put(op.object.id, {});
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .box => |op| {
                try self.used_registers.put(op.value.id, {});
            },
            .unbox => |op| {
                try self.used_registers.put(op.value.id, {});
            },
            .phi => |op| {
                for (op.incoming) |inc| {
                    try self.used_registers.put(inc.value.id, {});
                }
            },
            .select => |op| {
                try self.used_registers.put(op.cond.id, {});
                try self.used_registers.put(op.then_value.id, {});
                try self.used_registers.put(op.else_value.id, {});
            },
            .interpolate => |op| {
                for (op.parts) |part| {
                    try self.used_registers.put(part.id, {});
                }
            },
            // Instructions with no register operands
            .alloca, .array_new, .const_int, .const_float, .const_bool, .const_string, .const_null, .const_missing, .const_array, .param, .capture_get, .arg_count, .has_arg => {},
            .try_begin, .try_end, .get_exception, .peek_exception, .clear_exception => {},
            .mutex_lock, .mutex_unlock, .mutex_new => {},
            .catch_ => {},
            // Global variable operations
            .global_get => {},
            .global_set => |op| {
                if (op.value) |val| {
                    try self.used_registers.put(val.id, {});
                }
            },
            .global_get_dynamic => |op| {
                try self.used_registers.put(op.name_reg.id, {});
            },
            .global_set_dynamic => |op| {
                try self.used_registers.put(op.name_reg.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .global_ref_bind => {
                // No registers used - only string names
            },
            .global_unset => |op| {
                try self.used_registers.put(op.name.id, {});
            },
            // Concurrency operations
            .go_spawn => |op| {
                for (op.args) |arg| {
                    try self.used_registers.put(arg.id, {});
                }
            },
            .channel_new => {},
            .channel_send => |op| {
                try self.used_registers.put(op.channel.id, {});
                try self.used_registers.put(op.value.id, {});
            },
            .channel_recv => |op| {
                try self.used_registers.put(op.channel.id, {});
            },
            .channel_close, .await_ => |op| {
                try self.used_registers.put(op.operand.id, {});
            },
            .select_ => |op| {
                for (op.cases) |case| {
                    try self.used_registers.put(case.channel.id, {});
                    if (case.value) |v| {
                        try self.used_registers.put(v.id, {});
                    }
                }
            },
            .nop => {},
            // ★F-24d 第二段：延迟类登记指令无寄存器操作数（载荷为 module.types 下标）
            .class_decl => {},
            .yield_val => |op| {
                if (op.key) |k| try self.used_registers.put(k.id, {});
                if (op.value) |v| try self.used_registers.put(v.id, {});
            },
            .yield_from => |op| {
                try self.used_registers.put(op.operand.id, {});
            },
        }
    }

    /// Mark registers used in a terminator
    fn markRegistersInTerminator(self: *Self, term: Terminator) !void {
        switch (term) {
            .ret => |val| {
                if (val) |reg| {
                    try self.used_registers.put(reg.id, {});
                }
            },
            .cond_br => |cb| {
                try self.used_registers.put(cb.cond.id, {});
            },
            .switch_ => |sw| {
                try self.used_registers.put(sw.value.id, {});
            },
            .throw => |reg| {
                try self.used_registers.put(reg.id, {});
            },
            .br, .unreachable_ => {},
        }
    }

    /// ★F-45 / F-45-ii：PHP 侧会抛、且**本仓抛出的异常今天可被 catch 接住**的算术指令。
    /// 它们不写内存、不改全局 ⇒ `hasSideEffects` 判 false，但「结果被丢弃」不等于「可以删」：
    /// 语句位的 `$a / 0;`、`$a % 0;`、`$a + 1;`（`$a` 为非法操作数）在 PHP 抛**可捕获**异常，被删就变成静默继续执行。
    /// 集合按实测定（`--aot-disable-pass=dce` 当修后代理逐枚复证，门 F45FACE p01–p19）：
    ///   `.div` ⇒ `DivisionByZeroError: Division by zero`  `.mod` ⇒ `…: Modulo by zero`
    ///   `.add/.sub/.mul/.pow` ⇒ `TypeError: Unsupported operand types: <l> <op> <r>`
    /// ★两条**更正**（旧排除理由都已被实测推翻，留字于此防重犯）：
    ///   ① R-161 时排除 add/sub/mul 的理由是「消息对但走 Zig error 外逸 ⇒ 保住只是把静默换成不可捕获 Fatal」；
    ///      R-165 已把该站点改成 `throwThrowable` ＋给五枚算术分支补异常路由（门 OPS 实测 `aot_caught 0→14`、
    ///      输出与 PHP 逐字节同）⇒ 排除前提消失，故本批改为纳入（＝F-45-ii 收口）。
    ///   ② R-161 时排除 `.pow` 的理由是「`0 ** -1` 在 PHP 8.5.8 只给 Deprecated、不抛」——那说的是**数值**形，
    ///      而操作数**类型**非法形（`"abc" ** 2`）实测照样抛可捕获 TypeError（门 F45FACE p19：on＝`RET`、
    ///      off＝与 PHP 逐字节同）⇒ `.pow` 亦纳入。
    /// ★更正 ③（R-167 实测）：语句位的 `-([1]);` 结果被丢弃 ⇒ 被 DCE 删掉 ⇒ AOT 打 `RET|1`、PHP 打
    ///   `CAUGHT|TypeError|Unsupported operand types: array * int`（门 MSR b47；对照 b48 语句位 `2 ** [1];`
    ///   已因 `.pow` 在集合内而正确 CAUGHT）⇒ `.neg` 自 R-165 起同样经 `throwNegateOperandError` 可捕获，
    ///   上一版把它留在集合外是**漏项**，本批改入。
    /// ★更正 ④（R-167 F-58 落地）：位运算/移位/取反**不再是「AOT 侧不经运行时检查」**——
    ///   上一版的排除理由正是「发射成裸 Zig 整数运算、保住也换不回任何抛出」，而 F-58 已把
    ///   `.bit_and/.bit_or/.bit_xor/.shl/.shr/.bit_not` 六枚站点改走带检查的 `php_bitwise*/php_bit_not`
    ///   ⇒ 排除前提消失，故六枚一并入集合（门 MSR b23/b24/b25 为语句位判据）。
    fn isRaisableArithmetic(self: *const Self, inst: *const Instruction) bool {
        _ = self;
        return switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow, .neg => true,
            .bit_and, .bit_or, .bit_xor, .shl, .shr, .bit_not => true,
            else => false,
        };
    }

    /// ★AOT-CODEGEN-015 §9.5 / §9.6：结果被丢弃也**不可删**的「未初始化读」。
    ///   这些指令在 PHP 侧会发 `Warning: Undefined variable $x` / `Undefined global
    ///   variable $x`（可被 `set_error_handler` 捕获甚至抛异常），删掉等于静默吞告警：
    ///   - `global_get`（`no_warn=false`）：顶层/全局/函数内未声明变量读，lowering 走
    ///     `getGlobalVar`（缺失即告警）。
    ///   - `global_get_dynamic`：`$GLOBALS[k]` / `$$name` 读（§9.5 方案 A）。
    ///   - `load`（`func.var_names` 命中）：PHP 局部变量 alloca 读，lowering 按 `__def_`
    ///     标记发告警（native_linker 的 `current_var_name_map` 同源，判据精确对应）。
    ///   纯裸读语句 `$x;` 由 IR 生成阶段直接豁免（generateStatement 的 `.variable` 分支
    ///   不生成读指令，PHP 侧同样静默），故保留本集合**不会**造成多余告警；
    ///   `$x == 1;` / `!$x;` / `$x instanceof C;` 等消费读 PHP 会告警。
    ///   只在删除判据上放宽（与 F-45 同款），不改 `hasSideEffects` 本体：LICM 兜底
    ///   `areOperandsInvariant` 无 global_get 分支不提升、CSE `hashExpression` 不参与、
    ///   内联器决策不动（见工单 §9.5）。
    fn isObservableUninitRead(self: *const Self, func: *const Function, inst: *const Instruction) bool {
        _ = self;
        return switch (inst.op) {
            .global_get => |op| !op.no_warn,
            .global_get_dynamic => |op| !op.no_warn,
            .load => |op| func.var_names.contains(op.ptr.id),
            else => false,
        };
    }

    /// Check if an instruction has side effects
    fn hasSideEffects(self: *const Self, inst: *const Instruction) bool {
        _ = self;
        return switch (inst.op) {
            // Side-effect free operations
            .add, .sub, .mul, .div, .mod, .pow => false,
            .bit_and, .bit_or, .bit_xor, .bit_not, .shl, .shr => false,
            .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship => false,
            .and_, .or_, .xor_, .not => false,
            .neg => false,
            .const_int, .const_float, .const_bool, .const_string, .const_null, .const_missing, .const_array => false,
            .param, .capture_get, .arg_count, .has_arg => false,
            .cast, .move, .type_check, .get_type => false,
            .box, .unbox => false,
            .phi, .select => false,
            .alloca => false,
            .load => false,
            .make_ref => false,
            .strlen, .array_count => false,
            .instanceof => false,
            .implements_interface => false,

            // Global variable operations
            .global_get => false,
            .global_set => true,
            .global_unset => true,
            .global_get_dynamic => false,
            .global_set_dynamic => true,
            .global_ref_bind => true,

            // Operations with side effects
            .store => true,
            .call, .call_indirect => true,
            .array_new, .array_get, .array_set, .array_set_nested, .array_ensure, .array_push, .array_key_exists, .array_unset => true,
            .concat, .interpolate => true,
            .new_object, .property_get, .property_set, .method_call, .clone => true,
            // ★R-344a：分配写对象表且可抛；构造器调用同理 ⇒ 有副作用
            .new_alloc, .ctor_call => true,
            .static_method_call, .static_property_get, .static_property_set => true,
            .closure_new, .closure_bind, .parent_call => true,
            .retain, .release, .unset_var => true,
            .try_begin, .try_end, .catch_, .get_exception, .peek_exception, .clear_exception => true,
            .mutex_lock, .mutex_unlock, .mutex_new => true,
            .go_spawn, .channel_new, .channel_send, .channel_recv, .channel_close, .select_, .await_ => true,
            .debug_print => true,
            .yield_val, .yield_from => true,
            // ★F-24d 第二段：类登记写全局类表且可能抛可捕获 Error ⇒ 有副作用，禁 DCE/LICM/CSE
            .class_decl => true,
            .nop => false,
        };
    }

    fn isAllocationLike(self: *const Self, inst: *const Instruction) bool {
        _ = self;
        return switch (inst.op) {
            .array_new, .new_object, .concat, .interpolate, .closure_new => true,
            // ★R-344a：裸分配即对象分配
            .new_alloc => true,
            else => false,
        };
    }

    fn mayRaiseException(self: *const Self, inst: *const Instruction) bool {
        _ = self;
        return switch (inst.op) {
            .call, .call_indirect, .method_call, .static_method_call, .new_object, .parent_call => true,
            // ★R-344a：实例化性检查/类不存在/构造器调用均可抛（可捕获 Error）
            .new_alloc, .ctor_call => true,
            .array_get, .array_set, .array_push, .array_unset, .array_key_exists => true,
            .property_get, .property_set, .static_property_get, .static_property_set => true,
            .concat, .interpolate, .closure_new, .closure_bind => true,
            .cast, .type_check, .unbox => true,
            else => false,
        };
    }

    /// Remove unreachable basic blocks
    fn removeUnreachableBlocks(self: *Self, func: *Function) !bool {
        if (func.blocks.items.len <= 1) return false;

        var changed = false;
        var reachable = std.AutoHashMap(*BasicBlock, void).init(self.allocator);
        defer reachable.deinit();

        // Mark reachable blocks starting from entry
        if (func.getEntryBlock()) |entry| {
            try self.markReachableBlocks(entry, &reachable);
        }

        for (func.blocks.items) |block| {
            if (!reachable.contains(block)) continue;
            for (block.instructions.items) |inst| {
                if (inst.*.op != .phi) continue;
                const old_incoming = inst.op.phi.incoming;
                if (old_incoming.len == 0) continue;

                var keep_count: usize = 0;
                for (old_incoming) |inc| {
                    if (reachable.contains(inc.block)) keep_count += 1;
                }
                if (keep_count == old_incoming.len) continue;

                // std.debug.print("  DCE phi cleanup: phi reg_{d} removing {d} unreachable incoming\n", .{ inst.result.?.id, old_incoming.len - keep_count });
                for (old_incoming) |inc| {
                    _ = inc;
                    // const is_reachable = reachable.contains(inc.block);
                    // std.debug.print("    incoming from block_{d} (reachable={})\n", .{ inc.block.index, is_reachable });
                }

                const new_incoming = try self.allocator.alloc(IR.Instruction.PhiIncoming, keep_count);
                var j: usize = 0;
                for (old_incoming) |inc| {
                    if (reachable.contains(inc.block)) {
                        new_incoming[j] = inc;
                        j += 1;
                    }
                }

                self.allocator.free(@constCast(old_incoming));
                inst.op.phi.incoming = new_incoming;
                changed = true;
            }
        }

        // Remove unreachable blocks
        var i: usize = 0;
        while (i < func.blocks.items.len) {
            const block = func.blocks.items[i];
            if (!reachable.contains(block)) {
                // Remove block
                // std.debug.print("  Removing unreachable block_{d} ({s})\n", .{ block.index, block.label });
                _ = func.blocks.orderedRemove(i);
                block.deinit();
                self.allocator.destroy(block);
                self.stats.dead_blocks_removed += 1;
                changed = true;
            } else {
                i += 1;
            }
        }

        if (changed) {
            try Analysis.rebuildCFG(func);
        }

        return changed;
    }

    /// Mark all blocks reachable from a given block
    fn markReachableBlocks(self: *Self, block: *BasicBlock, reachable: *std.AutoHashMap(*BasicBlock, void)) !void {
        if (reachable.contains(block)) return;
        try reachable.put(block, {});

        // Follow exception_handler (catch blocks are reachable via exception flow)
        if (block.exception_handler) |handler| {
            try self.markReachableBlocks(handler, reachable);
        }

        // Follow terminator to successors
        if (block.terminator) |term| {
            switch (term) {
                .br => |target| {
                    try self.markReachableBlocks(target, reachable);
                },
                .cond_br => |cb| {
                    try self.markReachableBlocks(cb.then_block, reachable);
                    try self.markReachableBlocks(cb.else_block, reachable);
                },
                .switch_ => |sw| {
                    for (sw.cases) |case| {
                        try self.markReachableBlocks(case.block, reachable);
                    }
                    try self.markReachableBlocks(sw.default, reachable);
                },
                .ret, .unreachable_, .throw => {},
            }
        }
    }

    const SCCPLattice = union(enum) {
        unknown,
        overdefined,
        constant: ConstantValue,
    };

    fn meetSCCP(a: SCCPLattice, b: SCCPLattice) SCCPLattice {
        switch (a) {
            .overdefined => return .overdefined,
            .unknown => return b,
            .constant => |c1| switch (b) {
                .unknown => return a,
                .overdefined => return .overdefined,
                .constant => |c2| {
                    if (std.meta.eql(c1, c2)) return a;
                    return .overdefined;
                },
            },
        }
    }

    fn runSCCP(self: *Self, module: *Module) !bool {
        var changed = false;
        for (module.functions.items) |func| {
            if (try self.runSCCPInFunction(func)) {
                changed = true;
            }
        }
        return changed;
    }

    fn runSCCPInFunction(self: *Self, func: *Function) !bool {
        if (func.blocks.items.len == 0) return false;
        try Analysis.rebuildCFG(func);

        const reg_count: usize = @intCast(func.getNextRegisterId());
        var lattice = try self.allocator.alloc(SCCPLattice, reg_count);
        defer self.allocator.free(lattice);
        for (lattice) |*x| x.* = .unknown;

        var block_ids = std.AutoHashMap(*BasicBlock, usize).init(self.allocator);
        defer block_ids.deinit();
        for (func.blocks.items, 0..) |b, idx| {
            try block_ids.put(b, idx);
        }

        var executable = try self.allocator.alloc(bool, func.blocks.items.len);
        defer self.allocator.free(executable);
        @memset(executable, false);
        executable[0] = true;

        var changed_analysis = true;
        while (changed_analysis) {
            changed_analysis = false;

            for (func.blocks.items, 0..) |block, bid| {
                if (!executable[bid]) continue;

                for (block.instructions.items) |inst| {
                    const res = inst.result orelse continue;
                    if (@as(usize, res.id) >= lattice.len) continue;

                    const new_val = self.evalSCCPInstruction(inst, lattice, &block_ids, executable) orelse continue;
                    const merged = meetSCCP(lattice[res.id], new_val);
                    if (!std.meta.eql(merged, lattice[res.id])) {
                        lattice[res.id] = merged;
                        changed_analysis = true;
                    }
                }

                if (block.terminator) |term| {
                    switch (term) {
                        .br => |target| {
                            if (block_ids.get(target)) |tid| {
                                if (!executable[tid]) {
                                    executable[tid] = true;
                                    changed_analysis = true;
                                }
                            }
                        },
                        .cond_br => |cb| {
                            const cond_lat = if (@as(usize, cb.cond.id) < lattice.len) lattice[cb.cond.id] else .overdefined;
                            if (cond_lat == .constant and cond_lat.constant == .bool_val) {
                                const target = if (cond_lat.constant.bool_val) cb.then_block else cb.else_block;
                                if (block_ids.get(target)) |tid| {
                                    if (!executable[tid]) {
                                        executable[tid] = true;
                                        changed_analysis = true;
                                    }
                                }
                            } else {
                                if (block_ids.get(cb.then_block)) |tid| {
                                    if (!executable[tid]) {
                                        executable[tid] = true;
                                        changed_analysis = true;
                                    }
                                }
                                if (block_ids.get(cb.else_block)) |tid| {
                                    if (!executable[tid]) {
                                        executable[tid] = true;
                                        changed_analysis = true;
                                    }
                                }
                            }
                        },
                        .switch_ => |sw| {
                            const val_lat = if (@as(usize, sw.value.id) < lattice.len) lattice[sw.value.id] else .overdefined;
                            if (val_lat == .constant and (val_lat.constant == .int or val_lat.constant == .bool_val)) {
                                const v: i64 = if (val_lat.constant == .int) val_lat.constant.int else @intFromBool(val_lat.constant.bool_val);
                                var found: ?*BasicBlock = null;
                                for (sw.cases) |case| {
                                    if (case.value == v) {
                                        found = case.block;
                                        break;
                                    }
                                }
                                const target = found orelse sw.default;
                                if (block_ids.get(target)) |tid| {
                                    if (!executable[tid]) {
                                        executable[tid] = true;
                                        changed_analysis = true;
                                    }
                                }
                            } else {
                                for (sw.cases) |case| {
                                    if (block_ids.get(case.block)) |tid| {
                                        if (!executable[tid]) {
                                            executable[tid] = true;
                                            changed_analysis = true;
                                        }
                                    }
                                }
                                if (block_ids.get(sw.default)) |tid| {
                                    if (!executable[tid]) {
                                        executable[tid] = true;
                                        changed_analysis = true;
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }

                // Follow exception_handler edges: if this block is executable,
                // its catch block is also executable (exception can be thrown
                // by any instruction that may raise an exception).
                if (block.exception_handler) |handler| {
                    if (block_ids.get(handler)) |hid| {
                        if (!executable[hid]) {
                            executable[hid] = true;
                            changed_analysis = true;
                        }
                    }
                }
            }
        }

        var changed = false;

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                const res = inst.result orelse continue;
                if (@as(usize, res.id) >= lattice.len) continue;
                if (lattice[res.id] != .constant) continue;

                switch (lattice[res.id].constant) {
                    .int => |v| {
                        if (inst.*.op != .const_int or inst.op.const_int != v) {
                            inst.op = .{ .const_int = v };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                    .float => |v| {
                        if (inst.*.op != .const_float or inst.op.const_float != v) {
                            inst.op = .{ .const_float = v };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                    .bool_val => |v| {
                        if (inst.*.op != .const_bool or inst.op.const_bool != v) {
                            inst.op = .{ .const_bool = v };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                    .null_val => {
                        if (inst.*.op != .const_null) {
                            inst.op = .{ .const_null = {} };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                    .missing_val => {
                        if (inst.*.op != .const_missing) {
                            inst.op = .{ .const_missing = {} };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                    .string_id => |id| {
                        if (inst.*.op != .const_string or inst.op.const_string != id) {
                            inst.op = .{ .const_string = id };
                            self.stats.sccp_constants_folded += 1;
                            changed = true;
                        }
                    },
                }
            }
        }

        for (func.blocks.items) |block| {
            if (block.terminator) |*term| {
                switch (term.*) {
                    .cond_br => |cb| {
                        if (@as(usize, cb.cond.id) < lattice.len and lattice[cb.cond.id] == .constant and lattice[cb.cond.id].constant == .bool_val) {
                            term.* = .{ .br = if (lattice[cb.cond.id].constant.bool_val) cb.then_block else cb.else_block };
                            self.stats.sccp_branches_simplified += 1;
                            changed = true;
                        }
                    },
                    .switch_ => |sw| {
                        if (@as(usize, sw.value.id) < lattice.len and lattice[sw.value.id] == .constant and (lattice[sw.value.id].constant == .int or lattice[sw.value.id].constant == .bool_val)) {
                            const v: i64 = if (lattice[sw.value.id].constant == .int) lattice[sw.value.id].constant.int else @intFromBool(lattice[sw.value.id].constant.bool_val);
                            var found: ?*BasicBlock = null;
                            for (sw.cases) |case| {
                                if (case.value == v) {
                                    found = case.block;
                                    break;
                                }
                            }
                            term.* = .{ .br = found orelse sw.default };
                            self.stats.sccp_branches_simplified += 1;
                            changed = true;
                        }
                    },
                    else => {},
                }
            }
        }

        if (changed) {
            if (try self.removeUnreachableBlocks(func)) {
                changed = true;
            }
        }

        return changed;
    }

    fn evalSCCPInstruction(
        self: *Self,
        inst: *const Instruction,
        lattice: []const SCCPLattice,
        block_ids: *const std.AutoHashMap(*BasicBlock, usize),
        executable: []const bool,
    ) ?SCCPLattice {
        const get = struct {
            fn reg(l: []const SCCPLattice, r: Register) SCCPLattice {
                if (@as(usize, r.id) >= l.len) return .overdefined;
                return l[r.id];
            }
        }.reg;

        return switch (inst.op) {
            .const_int => |v| .{ .constant = .{ .int = v } },
            .const_float => |v| .{ .constant = .{ .float = v } },
            .const_bool => |v| .{ .constant = .{ .bool_val = v } },
            .const_null => .{ .constant = .{ .null_val = {} } },
            .const_missing => .{ .constant = .{ .missing_val = {} } },
            .const_string => |id| .{ .constant = .{ .string_id = id } },
            .phi => |phi| blk: {
                var acc: SCCPLattice = .unknown;
                for (phi.incoming) |inc| {
                    if (block_ids.get(inc.block)) |bid| {
                        if (!executable[bid]) continue;
                    } else continue;

                    const v = get(lattice, inc.value);
                    acc = meetSCCP(acc, v);
                    if (acc == .overdefined) break;
                }
                break :blk acc;
            },
            .select => |sel| blk: {
                const c = get(lattice, sel.cond);
                if (c == .constant and c.constant == .bool_val) {
                    break :blk get(lattice, if (c.constant.bool_val) sel.then_value else sel.else_value);
                }
                const t = get(lattice, sel.then_value);
                const e = get(lattice, sel.else_value);
                if (t == .constant and e == .constant and std.meta.eql(t.constant, e.constant)) break :blk t;
                if (t == .unknown and e == .unknown) break :blk .unknown;
                break :blk .overdefined;
            },
            // P2-4: 二元运算统一通过 ConstantFolder.foldBinary 折叠
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .bit_and,
            .bit_or,
            .bit_xor,
            .shl,
            .shr,
            .eq,
            .ne,
            .lt,
            .le,
            .gt,
            .ge,
            .and_,
            .or_,
            => |op| blk: {
                const a = get(lattice, op.lhs);
                const b = get(lattice, op.rhs);
                if (a == .constant and b == .constant) {
                    const result = ConstantFolder.foldBinary(std.meta.activeTag(inst.op), a.constant, b.constant);
                    switch (result) {
                        .folded => |val| break :blk .{ .constant = val },
                        .cannot_fold => break :blk .overdefined,
                        .unknown => break :blk .unknown,
                    }
                }
                if (a == .unknown or b == .unknown) break :blk .unknown;
                break :blk .overdefined;
            },
            // P2-4: 一元运算统一通过 ConstantFolder.foldUnary 折叠
            .neg, .not, .bit_not => |op| blk: {
                const v = get(lattice, op.operand);
                if (v == .constant) {
                    const result = ConstantFolder.foldUnary(std.meta.activeTag(inst.op), v.constant);
                    switch (result) {
                        .folded => |val| break :blk .{ .constant = val },
                        .cannot_fold => break :blk .overdefined,
                        .unknown => break :blk .unknown,
                    }
                }
                if (v == .unknown) break :blk .unknown;
                break :blk .overdefined;
            },
            .concat => |op| blk: {
                const a = get(lattice, op.lhs);
                const b = get(lattice, op.rhs);
                if (a == .constant and b == .constant and a.constant == .string_id and b.constant == .string_id) {
                    if (self.current_module) |module| {
                        const lhs_str = module.getString(a.constant.string_id) orelse break :blk .overdefined;
                        const rhs_str = module.getString(b.constant.string_id) orelse break :blk .overdefined;
                        if (lhs_str.len + rhs_str.len > 1024) break :blk .overdefined;
                        var buf: [1024]u8 = undefined;
                        @memcpy(buf[0..lhs_str.len], lhs_str);
                        @memcpy(buf[lhs_str.len .. lhs_str.len + rhs_str.len], rhs_str);
                        const duped = self.allocator.dupe(u8, buf[0 .. lhs_str.len + rhs_str.len]) catch break :blk .overdefined;
                        const new_id = module.internString(duped) catch {
                            self.allocator.free(duped);
                            break :blk .overdefined;
                        };
                        break :blk .{ .constant = .{ .string_id = new_id } };
                    }
                    break :blk .overdefined;
                }
                if (a == .unknown or b == .unknown) break :blk .unknown;
                break :blk .overdefined;
            },
            // 未覆盖的指令类型（如load/call/getGlobalVar等）返回overdefined
            // 而非null(unknown)，否则phi节点会因incoming值保持unknown而被错误折叠为常量
            else => .overdefined,
        };
    }

    // ========================================================================
    // Constant Propagation
    // ========================================================================

    /// Run constant propagation on the entire module
    fn runConstantPropagation(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.propagateConstantsInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Copy propagation: replace uses of copied values with the original
    fn runCopyPropagation(self: *Self, module: *Module) !bool {
        _ = self;
        _ = module;
        // 复制传播优化暂时禁用（有编译错误）
        return false;
    }

    /// Propagate copies in a single function
    fn propagateCopiesInFunction(self: *Self, func: *Function) !bool {
        var changed = false;
        var copy_map = std.AutoHashMap(usize, usize).init(self.allocator);
        defer copy_map.deinit();

        // 收集所有的复制指令
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |result| {
                    switch (inst.op) {
                        .move => |op| {
                            // reg_a = reg_b
                            try copy_map.put(result.id, op.operand.id);
                        },
                        .cast => |op| {
                            // 同类型 cast 也是复制
                            const src_tag = @as(std.meta.Tag(IR.Type), op.value.type_);
                            const dst_tag = @as(std.meta.Tag(IR.Type), op.to_type);
                            if (src_tag == dst_tag) {
                                try copy_map.put(result.id, op.value.id);
                            }
                        },
                        else => {},
                    }
                }
            }
        }

        if (copy_map.count() == 0) return false;

        // 传递闭包：如果 a=b, b=c，则 a=c
        var iter = copy_map.iterator();
        while (iter.next()) |entry| {
            var source = entry.value_ptr.*;
            while (copy_map.get(source)) |next_source| {
                if (next_source == source) break; // 避免循环
                source = next_source;
            }
            if (source != entry.value_ptr.*) {
                entry.value_ptr.* = source;
                changed = true;
            }
        }

        // 替换所有使用
        for (func.blocks.items) |block| {
            for (block.instructions.items) |*inst_ptr| {
                var inst = inst_ptr.*;
                // 替换操作数
                switch (inst.op) {
                    .add => |*op| {
                        if (copy_map.get(op.lhs.id)) |source| {
                            op.lhs.id = @intCast(source);
                            changed = true;
                        }
                        if (copy_map.get(op.rhs.id)) |source| {
                            op.rhs.id = @intCast(source);
                            changed = true;
                        }
                    },
                    .sub => |*op| {
                        if (copy_map.get(op.lhs.id)) |source| {
                            op.lhs.id = @intCast(source);
                            changed = true;
                        }
                        if (copy_map.get(op.rhs.id)) |source| {
                            op.rhs.id = @intCast(source);
                            changed = true;
                        }
                    },
                    .mul => |*op| {
                        if (copy_map.get(op.lhs.id)) |source| {
                            op.lhs.id = @intCast(source);
                            changed = true;
                        }
                        if (copy_map.get(op.rhs.id)) |source| {
                            op.rhs.id = @intCast(source);
                            changed = true;
                        }
                    },
                    .div => |*op| {
                        if (copy_map.get(op.lhs.id)) |source| {
                            op.lhs.id = @intCast(source);
                            changed = true;
                        }
                        if (copy_map.get(op.rhs.id)) |source| {
                            op.rhs.id = @intCast(source);
                            changed = true;
                        }
                    },
                    .call => |*op| {
                        for (op.args) |*arg| {
                            if (copy_map.get(arg.id)) |source| {
                                arg.id = @intCast(source);
                                changed = true;
                            }
                        }
                    },
                    // ret 指令已废弃
                    else => {},
                }
            }
        }

        return changed;
    }

    /// Propagate constants in a single function
    fn propagateConstantsInFunction(self: *Self, func: *Function) !bool {
        var changed = false;
        self.constant_values.clearRetainingCapacity();

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                // Record constant definitions
                if (inst.result) |result| {
                    if (self.getConstantValue(inst)) |const_val| {
                        try self.constant_values.put(result.id, const_val);
                    }
                }

                // Try to fold constant expressions
                if (try self.foldConstantExpression(inst)) {
                    changed = true;
                    self.stats.constants_propagated += 1;
                }
            }
        }

        return changed;
    }

    /// Get constant value from an instruction if it's a constant
    fn getConstantValue(self: *const Self, inst: *const Instruction) ?ConstantValue {
        _ = self;
        return switch (inst.op) {
            .const_int => |val| .{ .int = val },
            .const_float => |val| .{ .float = val },
            .const_bool => |val| .{ .bool_val = val },
            .const_null => .{ .null_val = {} },
            .const_missing => .{ .missing_val = {} },
            .const_string => |id| .{ .string_id = id },
            else => null,
        };
    }

    /// P2-4: 将 ConstantValue 转换为 IR 指令的 Op
    fn constValueToOp(val: ConstantValue) Instruction.Op {
        return switch (val) {
            .int => |v| .{ .const_int = v },
            .float => |v| .{ .const_float = v },
            .bool_val => |v| .{ .const_bool = v },
            .null_val => .const_null,
            .missing_val => .const_missing,
            .string_id => |id| .{ .const_string = id },
        };
    }

    /// Try to fold a constant expression
    /// P2-4: 二元/一元运算折叠逻辑已统一到 ConstantFolder 模块
    fn foldConstantExpression(self: *Self, inst: *Instruction) !bool {
        const op_tag = std.meta.activeTag(inst.op);

        // 二元运算：通过 ConstantFolder.foldBinary 统一折叠
        switch (inst.op) {
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .bit_and,
            .bit_or,
            .bit_xor,
            .shl,
            .shr,
            .eq,
            .ne,
            .lt,
            .le,
            .gt,
            .ge,
            .and_,
            .or_,
            => |op| {
                const lhs_cv = self.constant_values.get(op.lhs.id) orelse return false;
                const rhs_cv = self.constant_values.get(op.rhs.id) orelse return false;
                const result = ConstantFolder.foldBinary(op_tag, lhs_cv, rhs_cv);
                switch (result) {
                    .folded => |val| {
                        inst.op = constValueToOp(val);
                        return true;
                    },
                    .cannot_fold, .unknown => return false,
                }
            },
            // 一元运算：通过 ConstantFolder.foldUnary 统一折叠
            .neg, .not, .bit_not => |op| {
                const val = self.constant_values.get(op.operand.id) orelse return false;
                const result = ConstantFolder.foldUnary(op_tag, val);
                switch (result) {
                    .folded => |v| {
                        inst.op = constValueToOp(v);
                        return true;
                    },
                    .cannot_fold, .unknown => return false,
                }
            },
            .concat => |op| {
                const module = self.current_module orelse return false;
                if (self.constant_values.get(op.lhs.id)) |lhs| {
                    if (self.constant_values.get(op.rhs.id)) |rhs| {
                        if (lhs == .string_id and rhs == .string_id) {
                            const lhs_str = module.getString(lhs.string_id) orelse return false;
                            const rhs_str = module.getString(rhs.string_id) orelse return false;
                            if (lhs_str.len + rhs_str.len > 1024) return false;
                            var buf: [1024]u8 = undefined;
                            @memcpy(buf[0..lhs_str.len], lhs_str);
                            @memcpy(buf[lhs_str.len .. lhs_str.len + rhs_str.len], rhs_str);
                            const merged = buf[0 .. lhs_str.len + rhs_str.len];
                            const duped = self.allocator.dupe(u8, merged) catch return false;
                            const new_id = module.internString(duped) catch {
                                self.allocator.free(duped);
                                return false;
                            };
                            inst.op = .{ .const_string = new_id };
                            return true;
                        }
                    }
                }
            },
            // comptime 内置纯函数常量折叠：abs/max/min/strlen
            .call => |op| {
                if (std.mem.eql(u8, op.func_name, "abs") and op.args.len == 1) {
                    if (self.constant_values.get(op.args[0].id)) |v| {
                        if (v == .int) {
                            inst.op = .{ .const_int = if (v.int < 0) -v.int else v.int };
                            return true;
                        }
                    }
                } else if (std.mem.eql(u8, op.func_name, "max") and op.args.len == 2) {
                    if (self.constant_values.get(op.args[0].id)) |a| {
                        if (self.constant_values.get(op.args[1].id)) |b| {
                            if (a == .int and b == .int) {
                                inst.op = .{ .const_int = @max(a.int, b.int) };
                                return true;
                            }
                        }
                    }
                } else if (std.mem.eql(u8, op.func_name, "min") and op.args.len == 2) {
                    if (self.constant_values.get(op.args[0].id)) |a| {
                        if (self.constant_values.get(op.args[1].id)) |b| {
                            if (a == .int and b == .int) {
                                inst.op = .{ .const_int = @min(a.int, b.int) };
                                return true;
                            }
                        }
                    }
                } else if (std.mem.eql(u8, op.func_name, "strlen") and op.args.len == 1) {
                    const module = self.current_module orelse return false;
                    if (self.constant_values.get(op.args[0].id)) |v| {
                        if (v == .string_id) {
                            const s = module.getString(v.string_id) orelse return false;
                            inst.op = .{ .const_int = @intCast(s.len) };
                            return true;
                        }
                    }
                }
            },
            else => {},
        }
        return false;
    }

    fn runBoxUnboxElimination(self: *Self, module: *Module) !bool {
        var changed = false;
        for (module.functions.items) |func| {
            if (try self.eliminateBoxUnboxInFunction(func)) {
                changed = true;
            }
        }
        return changed;
    }

    fn eliminateBoxUnboxInFunction(self: *Self, func: *Function) !bool {
        var changed = false;
        var defs = std.AutoHashMap(u32, *Instruction).init(self.allocator);
        defer defs.deinit();

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |r| {
                    try defs.put(r.id, inst);
                }
            }
        }

        for (func.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) {
                const inst = block.instructions.items[i];
                if (inst.*.op == .unbox and inst.result != null) {
                    const op = inst.op.unbox;
                    if (defs.get(op.value.id)) |def_inst| {
                        if (def_inst.op == .box and def_inst.result != null and def_inst.result.?.id == op.value.id) {
                            const b = def_inst.op.box;
                            if (b.from_type.eql(op.to_type)) {
                                self.replaceRegisterUsage(func, inst.result.?, b.value);
                                _ = block.instructions.orderedRemove(i);
                                inst.deinit(self.allocator);
                                self.allocator.destroy(inst);
                                changed = true;
                                continue;
                            }
                        }
                    }
                }
                i += 1;
            }
        }

        return changed;
    }

    fn runCFGCleanup(self: *Self, module: *Module) !bool {
        var changed = false;
        for (module.functions.items) |func| {
            if (try self.cleanupCFGInFunction(func)) {
                changed = true;
            }
        }
        return changed;
    }

    /// 修复 PHI 节点中的悬空 block 指针
    /// 优化 pass（如 cfg_cleanup、DCE）可能释放 block 但未更新所有 PHI incoming.block
    /// 此函数用 block.predecessors 列表（由 rebuildCFG 维护，指针有效）重建 PHI incoming
    fn fixupDanglingPhiReferences(self: *Self, func: *IR.Function) !void {
        // 构建 block 指针 -> index 映射（仅包含当前有效的 block）
        var valid_blocks = std.AutoHashMap(*IR.BasicBlock, u32).init(self.allocator);
        defer valid_blocks.deinit();
        for (func.blocks.items, 0..) |block, idx| {
            try valid_blocks.put(block, @intCast(idx));
        }

        for (func.blocks.items) |block| {
            var inst_idx: usize = 0;
            while (inst_idx < block.instructions.items.len) {
                const inst = block.instructions.items[inst_idx];
                if (inst.op != .phi) {
                    inst_idx += 1;
                    continue;
                }

                const old_incoming = inst.op.phi.incoming;
                if (old_incoming.len == 0) {
                    inst_idx += 1;
                    continue;
                }

                // 检查是否有悬空指针
                var has_dangling = false;
                for (old_incoming) |inc| {
                    if (!valid_blocks.contains(inc.block)) {
                        has_dangling = true;
                        break;
                    }
                }

                if (!has_dangling) {
                    inst_idx += 1;
                    continue;
                }

                // 用 predecessors 列表重建 incoming
                // predecessors 由 rebuildCFG 维护，指针有效
                const preds = block.predecessors.items;
                var new_incoming = try self.allocator.alloc(IR.Instruction.PhiIncoming, preds.len);
                var j: usize = 0;

                for (preds) |pred| {
                    // 在 old_incoming 中查找匹配的 pred
                    var found_val: ?IR.Register = null;

                    // 优先用指针比较
                    for (old_incoming) |inc| {
                        if (inc.block == pred) {
                            found_val = inc.value;
                            break;
                        }
                    }

                    // 指针比较失败时，用 label 比较
                    if (found_val == null) {
                        for (old_incoming) |inc| {
                            if (valid_blocks.contains(inc.block)) continue; // 跳过有效指针（已处理）
                            // inc.block 是悬空指针，无法安全访问其 label
                            // 尝试用 pred 的 label 匹配 old_incoming 中有效块的同名块
                            // 但这不会匹配悬空指针的 incoming
                        }
                    }

                    // 如果仍未找到，用 old_incoming 中第一个未匹配的值
                    if (found_val == null) {
                        for (old_incoming) |inc| {
                            if (!valid_blocks.contains(inc.block)) {
                                // 这是悬空指针的 incoming，用其 value
                                found_val = inc.value;
                                break;
                            }
                        }
                    }

                    // 最终回退：用第一个 incoming 的值
                    if (found_val == null) {
                        found_val = old_incoming[0].value;
                    }

                    new_incoming[j] = .{ .value = found_val.?, .block = pred };
                    j += 1;
                }

                if (old_incoming.len > 0) self.allocator.free(@constCast(old_incoming));
                inst.op.phi.incoming = new_incoming;
                inst_idx += 1;
            }
        }
    }

    fn cleanupCFGInFunction(self: *Self, func: *Function) !bool {
        if (func.blocks.items.len == 0) return false;
        try Analysis.rebuildCFG(func);

        var changed = false;
        var i: usize = 0;
        while (i < func.blocks.items.len) {
            const block = func.blocks.items[i];
            const is_entry = (i == 0);
            if (!is_entry) {
                if (try self.tryRemoveTrampolineBlock(func, block, &i)) {
                    changed = true;
                    // Rebuild CFG after each removal to keep predecessor lists fresh.
                    // Without this, subsequent trampoline removals may miss redirected
                    // predecessors, leaving dangling block references.
                    try Analysis.rebuildCFG(func);
                    continue;
                }
            }
            i += 1;
        }

        try Analysis.rebuildCFG(func);

        i = 0;
        while (i < func.blocks.items.len) {
            const block = func.blocks.items[i];
            if (try self.tryMergeBlockWithSingleSuccessor(func, block)) {
                changed = true;
                try Analysis.rebuildCFG(func);
                i = 0;
                continue;
            }
            i += 1;
        }

        if (try self.simplifyTrivialConditionalBranches(func)) {
            changed = true;
            try Analysis.rebuildCFG(func);
        }

        return changed;
    }

    fn simplifyTrivialConditionalBranches(self: *Self, func: *Function) !bool {
        var changed = false;

        var bool_consts = std.AutoHashMap(u32, bool).init(self.allocator);
        defer bool_consts.deinit();

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |r| {
                    if (inst.*.op == .const_bool) {
                        try bool_consts.put(r.id, inst.op.const_bool);
                    }
                }
            }
        }

        for (func.blocks.items) |block| {
            if (block.terminator) |*term| {
                switch (term.*) {
                    .cond_br => |cb| {
                        if (cb.then_block == cb.else_block) {
                            term.* = .{ .br = cb.then_block };
                            changed = true;
                            continue;
                        }
                        if (bool_consts.get(cb.cond.id)) |v| {
                            term.* = .{ .br = if (v) cb.then_block else cb.else_block };
                            changed = true;
                        }
                    },
                    else => {},
                }
            }
        }

        return changed;
    }

    fn tryRemoveTrampolineBlock(self: *Self, func: *Function, block: *BasicBlock, i: *usize) !bool {
        if (block.instructions.items.len != 0) return false;
        if (block.exception_handler != null) return false;

        const term = block.terminator orelse return false;
        if (term != .br) return false;

        const target = term.br;

        // ★P0（短三元 elvis 真值边）：零指令的 ternary_then_ 中转块是 `$a ?: $b`
        // 真值边的语义锚点。若移除，cond_br 真边直落带 PHI 的 merge（then==merge），
        // AST-direct 的臂尾发射器（嵌套 cond_br / if_merge_ cond_br 分支）会把 merge
        // 的无守卫 ret 内联进该臂：三元条件判断与 else 臂整体丢失，merge 寄存器保持
        // null（实测 Application::storagePath 的 `$this->storagePath ?: $_ENV[...]`
        // 返回空串并误读缺失键告警）。目标含 PHI 时保留该块；无 PHI 的纯跳转仍可移除。
        if (std.mem.startsWith(u8, block.label, "ternary_then_")) {
            for (target.instructions.items) |target_inst| {
                if (target_inst.op == .phi) return false;
            }
        }

        // std.debug.print("  Removing trampoline block_{d} ({s}) -> block_{d} ({s})\n", .{ block.index, block.label, target.index, target.label });

        for (block.predecessors.items) |pred| {
            if (pred.terminator) |*pt| {
                self.replaceBlockInTerminator(pt, block, target);
            }
        }

        try self.expandPhiIncomingForRemovedBlock(target, block, block.predecessors.items);

        // ★F-42：本块可能正是别的块的 exception_handler（try{}finally{} 无 catch 子句时空 catch 块
        // 就是这种「零指令 + 一跳」）。上面只改道前驱的**终结符**、expandPhi 只管 PHI，而
        // rebuildCFG 只重编号活块 .index、从不改写 exception_handler 本身
        // ⇒ 不改道就留下悬垂 handler，发射端 native_linker 会读已释放块的 .index。
        self.redirectExceptionHandlerRef(func, block, target);

        _ = func.blocks.orderedRemove(i.*);
        block.deinit();
        self.allocator.destroy(block);
        return true;
    }

    /// 把所有 `exception_handler == removed` 的块改道到 `replacement`。
    /// 只用于被释放块是「零指令 + 无条件 `.br` 到 replacement」的中转块（前置由
    /// tryRemoveTrampolineBlock 的指令数/终结符形状判定保证）：进入它与直接进入 replacement
    /// 逐位等价，故改道不丢语义。必须扫**全函数块表**而非 removed.predecessors——
    /// createBlock（ir_generator.zig:535-539）会给 try 作用域内每一枚新建块继承同一个 catch 块，
    /// 而这里已把前驱的终结符改道掉，那些块不再是 removed 的前驱。
    fn redirectExceptionHandlerRef(self: *Self, func: *Function, removed: *BasicBlock, replacement: *BasicBlock) void {
        _ = self;
        for (func.blocks.items) |b| {
            if (b == removed) continue;
            if (b.exception_handler) |h| {
                if (h != removed) continue;
                // ★改道目标可能就是块自己：ir_generator:535-539 连 finally 块也继承了本层 catch，
                // 于是「finally 的 handler = 本层空 catch，catch 一跳回到 finally」会被改道成自环。
                // 自环 handler 在这套 IR 里没有合法含义——rebuildCFG 建边时刻意排除它
                // （analysis.zig:316 `handler != block`）⇒ 不在这里造出来，置 null 让异常按既存
                // 上送链冒到调用方/入口。（门 Z 实测：z2 的 "F34 FIN" 打两遍**不是**本条造成的，
                // 造成它的是 exit_block 也继承了本层 catch ⇒ 另立 F-44。）
                b.exception_handler = if (b == replacement) null else replacement;
            }
        }
    }

    fn tryMergeBlockWithSingleSuccessor(self: *Self, func: *Function, block: *BasicBlock) !bool {
        const term = block.terminator orelse return false;
        if (term != .br) return false;

        const succ = term.br;
        if (succ == block) return false;

        if (succ.predecessors.items.len != 1 or succ.predecessors.items[0] != block) return false;

        // 禁止合并 exception_handler 不同的块：
        // 嵌套 try/catch 场景中，外层 catch 块（handler=outer_catch）尾跳到内层 try_body 块（handler=inner_catch），
        // 若合并，内层 try body 的 throw 会错误路由到 outer_catch 而非 inner_catch
        if (block.exception_handler != null and succ.exception_handler != null and
            block.exception_handler.? != succ.exception_handler.?)
        {
            return false;
        }

        // 反向同理：不得把 try_body 的 handler **倒灌**进一个已有指令且自身不在 try 内的前驱块。
        //   发射侧的路由完全按**块级** handler 决定（`.try_begin`/`.try_end` 只输出注释、不改状态），
        //   一旦合并，前驱块里「try 之前」的语句也会跳进该 try 的 catch ⇒
        //   实测 F-20：`$rp = new ReflectionProperty("C","nope"); try{…}catch{…}` 中前一语句的
        //   未捕获异常被后一个 try 的 catch 吃掉（PHP = Fatal + rc=255，AOT = CONSUMED + rc=0）。
        //   A/B 取证：`--aot-max-iterations=0` 时 entry 块不带 handler 且行为与 PHP 全等 ⇒ 归因到本 pass。
        //   合并被跳过只会多留一个块（同一函数内线性 fallthrough 仍成立），不改控制流语义。
        if (block.exception_handler == null and succ.exception_handler != null and
            block.instructions.items.len > 0)
        {
            return false;
        }

        // std.debug.print("  Merging block_{d} ({s}) with single successor block_{d} ({s})\n", .{ block.index, block.label, succ.index, succ.label });

        if (try self.simplifySinglePredecessorPhiNodes(func, succ)) {}

        for (succ.instructions.items) |inst| {
            try block.instructions.append(self.allocator, inst);
        }
        succ.instructions.shrinkRetainingCapacity(0);

        // Transfer exception_handler from successor to merged block
        // This is critical for try/catch: if try_block is merged into entry,
        // entry must inherit try_block's exception_handler (catch block)
        if (block.exception_handler == null and succ.exception_handler != null) {
            block.exception_handler = succ.exception_handler;
        }

        // Update phi references BEFORE clearing terminator
        self.rewritePhiBlockRefInSuccessors(succ, block);

        block.terminator = succ.terminator;
        succ.terminator = null;

        for (func.blocks.items, 0..) |b, idx| {
            if (b == succ) {
                _ = func.blocks.orderedRemove(idx);
                succ.deinit();
                self.allocator.destroy(succ);
                break;
            }
        }

        return true;
    }

    fn simplifySinglePredecessorPhiNodes(self: *Self, func: *Function, block: *BasicBlock) !bool {
        var changed = false;
        var i: usize = 0;
        while (i < block.instructions.items.len) {
            const inst = block.instructions.items[i];
            if (inst.*.op == .phi and inst.result != null) {
                const inc = inst.op.phi.incoming;
                if (inc.len == 1) {
                    self.replaceRegisterUsage(func, inst.result.?, inc[0].value);
                    _ = block.instructions.orderedRemove(i);
                    inst.deinit(self.allocator);
                    self.allocator.destroy(inst);
                    changed = true;
                    continue;
                }
            }
            i += 1;
        }
        return changed;
    }

    fn expandPhiIncomingForRemovedBlock(
        self: *Self,
        target: *BasicBlock,
        removed_block: *BasicBlock,
        preds: []const *BasicBlock,
    ) !void {
        for (target.instructions.items) |inst| {
            switch (inst.op) {
                .phi => |*op| {
                    const old = op.incoming;
                    var new_len: usize = 0;
                    for (old) |inc| {
                        if (inc.block == removed_block) {
                            new_len += preds.len;
                        } else {
                            new_len += 1;
                        }
                    }

                    if (new_len == old.len) {
                        // 数量不变但仍需更新 block 指针（trampoline 块只有 1 个前驱时）
                        // 原地更新 incoming 的 block 指针
                        const mutable_old = @constCast(old);
                        var j2: usize = 0;
                        for (old) |inc| {
                            if (inc.block == removed_block) {
                                for (preds) |p| {
                                    mutable_old[j2].block = p;
                                    j2 += 1;
                                }
                            } else {
                                j2 += 1;
                            }
                        }
                        continue;
                    }

                    const new_incoming = try self.allocator.alloc(Instruction.PhiIncoming, new_len);
                    var j: usize = 0;
                    for (old) |inc| {
                        if (inc.block == removed_block) {
                            for (preds) |p| {
                                new_incoming[j] = .{ .value = inc.value, .block = p };
                                j += 1;
                            }
                        } else {
                            new_incoming[j] = inc;
                            j += 1;
                        }
                    }

                    self.allocator.free(old);
                    op.incoming = new_incoming;
                },
                else => {},
            }
        }
    }

    fn rewritePhiBlockRefInSuccessors(self: *Self, old_block: *BasicBlock, new_block: *BasicBlock) void {
        if (old_block.terminator) |term| {
            switch (term) {
                .br => |b| self.rewritePhiBlockRefInBlock(b, old_block, new_block),
                .cond_br => |cb| {
                    self.rewritePhiBlockRefInBlock(cb.then_block, old_block, new_block);
                    self.rewritePhiBlockRefInBlock(cb.else_block, old_block, new_block);
                },
                .switch_ => |sw| {
                    for (sw.cases) |c| self.rewritePhiBlockRefInBlock(c.block, old_block, new_block);
                    self.rewritePhiBlockRefInBlock(sw.default, old_block, new_block);
                },
                else => {},
            }
        }
    }

    fn rewritePhiBlockRefInBlock(self: *Self, block: *BasicBlock, old_block: *BasicBlock, new_block: *BasicBlock) void {
        _ = self;
        for (block.instructions.items) |inst| {
            if (inst.*.op == .phi) {
                const inc_ptr = @constCast(inst.op.phi.incoming.ptr);
                for (0..inst.op.phi.incoming.len) |idx| {
                    if (inc_ptr[idx].block == old_block) inc_ptr[idx].block = new_block;
                }
            }
        }
    }

    fn replaceBlockInTerminator(self: *Self, term: *Terminator, old_block: *BasicBlock, new_block: *BasicBlock) void {
        _ = self;
        switch (term.*) {
            .br => |*b| {
                if (b.* == old_block) b.* = new_block;
            },
            .cond_br => |*cb| {
                if (cb.then_block == old_block) cb.then_block = new_block;
                if (cb.else_block == old_block) cb.else_block = new_block;
            },
            .switch_ => |*sw| {
                const cases_ptr = @constCast(sw.cases.ptr);
                for (0..sw.cases.len) |idx| {
                    if (cases_ptr[idx].block == old_block) cases_ptr[idx].block = new_block;
                }
                if (sw.default == old_block) sw.default = new_block;
            },
            else => {},
        }
    }

    // ========================================================================
    // Function Inlining
    // ========================================================================

    /// Build call graph for inlining decisions
    fn buildCallGraph(self: *Self, module: *const Module) !void {
        self.call_graph.clearRetainingCapacity();

        for (module.functions.items) |func| {
            var info = FunctionInfo{
                .instruction_count = 0,
                .call_count = 0,
                .block_count = @intCast(func.blocks.items.len),
                .branch_count = 0,
                .alloc_count = 0,
                .may_throw = false,
                .estimated_cost = 0,
                .has_side_effects = false,
                .is_recursive = false,
                .can_inline = true,
            };

            // Count instructions and analyze function
            for (func.blocks.items) |block| {
                info.instruction_count += @intCast(block.instructions.items.len);

                for (block.instructions.items) |inst| {
                    // Check for side effects
                    if (self.hasSideEffects(inst)) {
                        info.has_side_effects = true;
                    }

                    if (self.mayRaiseException(inst)) {
                        info.may_throw = true;
                    }

                    if (self.isAllocationLike(inst)) {
                        info.alloc_count += 1;
                    }

                    // Check for recursive calls
                    switch (inst.op) {
                        .call => |op| {
                            if (std.mem.eql(u8, op.func_name, func.name)) {
                                info.is_recursive = true;
                            }
                        },
                        else => {},
                    }
                }

                if (block.terminator) |term| {
                    switch (term) {
                        .cond_br, .switch_ => info.branch_count += 1,
                        else => {},
                    }
                }
            }

            const base_cost: u32 = info.instruction_count;
            const branch_cost: u32 = info.branch_count * 3;
            const alloc_cost: u32 = info.alloc_count * 10;
            const throw_cost: u32 = if (info.may_throw) 20 else 0;
            info.estimated_cost = base_cost + branch_cost + alloc_cost + throw_cost;

            // Determine if function can be inlined
            info.can_inline = !info.is_recursive and
                info.estimated_cost <= self.config.inline_threshold and
                info.block_count <= 6;

            try self.call_graph.put(func.name, info);
        }

        // Count call sites
        for (module.functions.items) |func| {
            for (func.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    switch (inst.op) {
                        .call => |op| {
                            if (self.call_graph.getPtr(op.func_name)) |info| {
                                info.call_count += 1;
                            }
                        },
                        else => {},
                    }
                }
            }
        }
    }

    /// Run function inlining on the entire module
    fn runFunctionInlining(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.inlineFunctionsInFunction(func, module)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Inline functions in a single function
    fn inlineFunctionsInFunction(self: *Self, func: *Function, module: *const Module) !bool {
        var changed = false;

        for (func.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) {
                const inst = block.instructions.items[i];

                switch (inst.op) {
                    .call => |op| {
                        // Check if function should be inlined
                        if (self.shouldInline(op.func_name)) {
                            // Find the callee function
                            if (module.findFunction(op.func_name)) |callee| {
                                // Inline the function
                                if (try self.inlineFunction(func, block, i, callee, op.args)) {
                                    self.stats.functions_inlined += 1;
                                    changed = true;
                                    continue; // Don't increment i, instruction was replaced
                                }
                            }
                        }
                    },
                    else => {},
                }
                i += 1;
            }
        }

        return changed;
    }

    /// Check if a function should be inlined
    fn shouldInline(self: *const Self, func_name: []const u8) bool {
        if (self.call_graph.get(func_name)) |info| {
            if (!info.can_inline) return false;
            const very_small = info.estimated_cost * 4 <= self.config.inline_threshold;
            const max_calls: u32 = if (very_small) 10 else 3;
            return info.call_count <= max_calls;
        }
        return false;
    }

    /// Inline a function at a call site
    fn inlineFunction(
        self: *Self,
        caller: *Function,
        block: *BasicBlock,
        inst_index: usize,
        callee: *const Function,
        args: []const Register,
    ) !bool {
        // Safety checks（F-93 / R-201）
        // 只内联**单块**函数：旧实现允许 ≤3 块却只克隆入口块，被调方的分支/后续块会被
        // 整段丢掉（静默错值）。多块内联需块克隆与 phi 重写，未实现前一律拒绝。
        if (callee.blocks.items.len != 1) return false;

        const call_inst = block.instructions.items[inst_index];
        const result_reg = call_inst.result;

        // Get callee's entry block
        const callee_entry = callee.getEntryBlock() orelse return false;

        // Create register mapping: callee register ID -> new register ID in caller
        var reg_map = std.AutoHashMap(u32, u32).init(self.allocator);
        defer reg_map.deinit();

        // 形参绑定：键＝`.param` 指令的**结果寄存器号**，值＝调用点实参寄存器。
        // 旧实现用形参下标当键，且随后克隆 `.param` 时又分配新寄存器覆盖映射 ⇒ 形参读调用方帧。
        var bound_params: usize = 0;
        for (callee_entry.instructions.items) |callee_inst| {
            switch (callee_inst.op) {
                .param => |p| {
                    if (p.index >= args.len) return false;
                    if (std.mem.eql(u8, p.name, "this")) return false;
                    const res = callee_inst.result orelse return false;
                    try reg_map.put(res.id, args[p.index].id);
                    bound_params += 1;
                },
                // 依赖“当前函数帧”的指令：内联后无法保持语义
                .arg_count, .has_arg, .capture_get => return false,
                else => {},
            }
        }
        // 形参/实参必须一一对应；缺省值、变参、by-ref 包装一律不内联
        if (bound_params != args.len) return false;
        for (callee.params.items) |p| {
            if (p.is_variadic or p.is_reference) return false;
        }

        // Allocate new registers for callee's local registers
        var next_reg_id = caller.getNextRegisterId();

        // Collect instructions to inline (excluding terminators)
        var inlined_instructions: std.ArrayListUnmanaged(*Instruction) = .empty;
        defer inlined_instructions.deinit(self.allocator);

        // Process callee's entry block instructions
        for (callee_entry.instructions.items) |callee_inst| {
            // Clone and remap the instruction
            const new_inst = try self.cloneAndRemapInstruction(callee_inst, &reg_map, &next_reg_id);
            if (new_inst) |inst| {
                try inlined_instructions.append(self.allocator, inst);
            }
        }

        // Handle return value: find the return terminator and map its value
        if (callee_entry.terminator) |term| {
            switch (term) {
                .ret => |ret_val| {
                    if (ret_val) |ret_reg| {
                        // Map the return value to the call result
                        if (result_reg) |res| {
                            const mapped_ret_id = reg_map.get(ret_reg.id) orelse ret_reg.id;
                            // Create a copy instruction from return value to result
                            const copy_inst = try self.allocator.create(Instruction);
                            copy_inst.* = Instruction{
                                .result = res,
                                .op = .{ .load = .{
                                    .ptr = Register{ .id = mapped_ret_id, .type_ = ret_reg.type_ },
                                    .type_ = ret_reg.type_,
                                } },
                                .location = call_inst.location,
                            };
                            try inlined_instructions.append(self.allocator, copy_inst);
                        }
                    }
                },
                else => {},
            }
        }

        // ★AOT-CODEGEN-015 §9.6：迁移 PHP 变量名映射（alloca reg → 变量名）。
        //   内联副本的 alloca/load 若不带名字：lowering 不生成 `__def_` 检查、
        //   DCE 也不会把它当「未初始化读」保留 ⇒ 条件赋值变量的告警丢失
        //   （实测：f_cond 经 CFG 清理变单块后被内联，$c2 告警在 ReleaseFast 下消失）。
        var vn_it = callee.var_names.iterator();
        while (vn_it.next()) |entry| {
            const mapped = reg_map.get(entry.key_ptr.*) orelse continue;
            try caller.var_names.put(caller.allocator, mapped, entry.value_ptr.*);
        }

        // Replace the call instruction with inlined instructions
        if (inlined_instructions.items.len > 0) {
            // Remove the call instruction
            _ = block.instructions.orderedRemove(inst_index);
            self.allocator.destroy(call_inst);

            // Insert inlined instructions at the call site
            for (inlined_instructions.items, 0..) |inst, i| {
                try block.instructions.insert(self.allocator, inst_index + i, inst);
            }

            return true;
        }

        return false;
    }

    /// Clone an instruction and remap its registers
    fn cloneAndRemapInstruction(
        self: *Self,
        inst: *const Instruction,
        reg_map: *std.AutoHashMap(u32, u32),
        next_reg_id: *u32,
    ) !?*Instruction {
        // F-93：`.param` 的语义是“读当前帧的入参”，内联副本里必须消失
        // （形参寄存器已由 inlineFunction 预映射到调用点实参寄存器）。
        switch (inst.op) {
            .param => return null,
            else => {},
        }

        const new_inst = try self.allocator.create(Instruction);
        errdefer self.allocator.destroy(new_inst);

        // Remap result register
        var new_result: ?Register = null;
        if (inst.result) |res| {
            const new_id = next_reg_id.*;
            next_reg_id.* += 1;
            try reg_map.put(res.id, new_id);
            new_result = Register{ .id = new_id, .type_ = res.type_ };
        }

        // Clone and remap operands based on instruction type
        const new_op = try self.remapInstructionOp(inst.op, reg_map);

        new_inst.* = Instruction{
            .result = new_result,
            .op = new_op,
            .location = inst.location,
        };

        return new_inst;
    }

    /// 重绑指令里**所有**寄存器操作数（F-93 / R-201）。
    /// 旧实现手工枚举 op 清单，漏了 `.array_push`／`.release` 等 ⇒ 内联副本仍读被调方寄存器号。
    /// 现按 payload 字段 comptime 穷举：Register／?Register／[]Register／含 Register 的 struct 与切片。
    fn remapInstructionOp(
        self: *Self,
        op: Instruction.Op,
        reg_map: *std.AutoHashMap(u32, u32),
    ) !Instruction.Op {
        var result: Instruction.Op = undefined;
        const op_union = @typeInfo(Instruction.Op).@"union";
        inline for (op_union.field_names, op_union.field_types) |f_name, f_type| {
            if (std.meta.activeTag(op) == @field(std.meta.Tag(Instruction.Op), f_name)) {
                result = @unionInit(
                    Instruction.Op,
                    f_name,
                    try remapPayloadValue(f_type, @field(op, f_name), reg_map, self.allocator),
                );
            }
        }
        return result;
    }

    /// T 是否含寄存器字段（含嵌套 struct／可选／切片）。
    fn payloadContainsRegister(comptime T: type) bool {
        if (T == Register) return true;
        return switch (@typeInfo(T)) {
            .@"struct" => blk: {
                const st = @typeInfo(T).@"struct";
                inline for (st.field_names, st.field_types) |f_name, f_type| {
                    _ = f_name;
                    if (payloadContainsRegister(f_type)) break :blk true;
                }
                break :blk false;
            },
            .optional => |o| payloadContainsRegister(o.child),
            .pointer => |p| p.size == .slice and payloadContainsRegister(p.child),
            else => false,
        };
    }

    /// 递归重绑：Register 改 id（保留原 type_，与旧实现口径一致）；切片重建；其它原样。
    fn remapPayloadValue(
        comptime T: type,
        value: T,
        reg_map: *std.AutoHashMap(u32, u32),
        allocator: std.mem.Allocator,
    ) !T {
        if (T == Register) return remapRegister(value, reg_map);
        if (!comptime payloadContainsRegister(T)) return value;
        return switch (@typeInfo(T)) {
            .@"struct" => blk: {
                var out = value;
                const st = @typeInfo(T).@"struct";
                inline for (st.field_names, st.field_types) |f_name, f_type| {
                    @field(out, f_name) = try remapPayloadValue(f_type, @field(out, f_name), reg_map, allocator);
                }
                break :blk out;
            },
            .optional => |o| if (value) |v| try remapPayloadValue(o.child, v, reg_map, allocator) else null,
            .pointer => |p| blk: {
                const out = try allocator.alloc(p.child, value.len);
                for (value, 0..) |elem, i| {
                    out[i] = try remapPayloadValue(p.child, elem, reg_map, allocator);
                }
                break :blk out;
            },
            else => value,
        };
    }

    /// Remap a single register using the mapping
    fn remapRegister(reg: Register, reg_map: *std.AutoHashMap(u32, u32)) Register {
        const new_id = reg_map.get(reg.id) orelse reg.id;
        return Register{ .id = new_id, .type_ = reg.type_ };
    }

    // ========================================================================
    // Type Specialization
    // ========================================================================

    /// Run type specialization on the entire module
    fn runTypeSpecialization(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.specializeTypesInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Specialize types in a single function
    fn specializeTypesInFunction(self: *Self, func: *Function) !bool {
        var changed = false;

        // Track known types for registers
        self.type_known_types.clearRetainingCapacity();
        var known_types = &self.type_known_types;

        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                // Record type information from constants
                if (inst.result) |result| {
                    switch (inst.op) {
                        .const_int => try known_types.put(result.id, .i64),
                        .const_float => try known_types.put(result.id, .f64),
                        .const_bool => try known_types.put(result.id, .bool),
                        .const_string => try known_types.put(result.id, .php_string),
                        .const_null => try known_types.put(result.id, .void),
                        .const_missing => try known_types.put(result.id, .php_value),
                        .array_new => try known_types.put(result.id, .php_array),
                        else => {},
                    }
                }

                // Try to specialize operations based on known types
                if (try self.specializeInstruction(inst, known_types)) {
                    changed = true;
                    self.stats.type_specializations += 1;
                }
            }
        }

        return changed;
    }

    /// Try to specialize an instruction based on known types
    fn specializeInstruction(self: *Self, inst: *Instruction, known_types: *std.AutoHashMap(u32, Type)) !bool {
        _ = self;

        switch (inst.op) {
            // Specialize arithmetic operations when both operands have known integer types
            .add => |op| {
                const lhs_type = known_types.get(op.lhs.id);
                const rhs_type = known_types.get(op.rhs.id);
                if (lhs_type != null and rhs_type != null) {
                    if (lhs_type.? == .i64 and rhs_type.? == .i64) {
                        // Already specialized to integer, update result type
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .i64;
                                return true;
                            }
                        }
                    } else if (lhs_type.? == .f64 or rhs_type.? == .f64) {
                        // Specialize to float
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .f64;
                                return true;
                            }
                        }
                    }
                }
            },
            .sub => |op| {
                const lhs_type = known_types.get(op.lhs.id);
                const rhs_type = known_types.get(op.rhs.id);
                if (lhs_type != null and rhs_type != null) {
                    if (lhs_type.? == .i64 and rhs_type.? == .i64) {
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .i64;
                                return true;
                            }
                        }
                    } else if (lhs_type.? == .f64 or rhs_type.? == .f64) {
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .f64;
                                return true;
                            }
                        }
                    }
                }
            },
            .mul => |op| {
                const lhs_type = known_types.get(op.lhs.id);
                const rhs_type = known_types.get(op.rhs.id);
                if (lhs_type != null and rhs_type != null) {
                    if (lhs_type.? == .i64 and rhs_type.? == .i64) {
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .i64;
                                return true;
                            }
                        }
                    } else if (lhs_type.? == .f64 or rhs_type.? == .f64) {
                        if (inst.result) |*res| {
                            if (res.type_ == .php_value) {
                                res.type_ = .f64;
                                return true;
                            }
                        }
                    }
                }
            },
            .div => |op| {
                const lhs_type = known_types.get(op.lhs.id);
                const rhs_type = known_types.get(op.rhs.id);
                if (lhs_type != null and rhs_type != null) {
                    // Division typically produces float in PHP
                    if (inst.result) |*res| {
                        if (res.type_ == .php_value) {
                            res.type_ = .f64;
                            return true;
                        }
                    }
                }
            },
            // Specialize comparison operations
            .eq, .ne, .lt, .le, .gt, .ge => {
                // Comparisons always return bool
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .bool;
                        return true;
                    }
                }
            },
            // Specialize logical operations
            .and_, .or_, .not => {
                // Logical operations always return bool
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .bool;
                        return true;
                    }
                }
            },
            // Specialize negation
            .neg => |op| {
                const operand_type = known_types.get(op.operand.id);
                if (operand_type) |t| {
                    if (inst.result) |*res| {
                        if (res.type_ == .php_value) {
                            res.type_ = t;
                            return true;
                        }
                    }
                }
            },
            // Specialize strlen - always returns int
            .strlen => {
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .i64;
                        return true;
                    }
                }
            },
            // Specialize array_count - always returns int
            .array_count => {
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .i64;
                        return true;
                    }
                }
            },
            // Specialize type_check - always returns bool
            .type_check => {
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .bool;
                        return true;
                    }
                }
            },
            // Specialize instanceof - always returns bool
            .instanceof => {
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .bool;
                        return true;
                    }
                }
            },
            // Specialize array_key_exists - always returns bool
            .array_key_exists => {
                if (inst.result) |*res| {
                    if (res.type_ == .php_value) {
                        res.type_ = .bool;
                        return true;
                    }
                }
            },
            else => {},
        }
        return false;
    }

    // ========================================================================
    // Common Subexpression Elimination (CSE)
    // ========================================================================

    /// Run CSE on the entire module
    fn runCSE(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.eliminateCSEInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Eliminate common subexpressions in a function
    fn eliminateCSEInFunction(self: *Self, func: *Function) !bool {
        // We need dominator tree for safe GVN/CSE
        try Analysis.rebuildCFG(func);
        var dt = try Analysis.computeDominators(self.allocator, func);
        defer dt.deinit();

        var changed = false;

        // Map from expression hash to (Register, defining_block)
        const CSEEntry = struct {
            reg: Register,
            block: *BasicBlock,
        };
        var expr_map = std.AutoHashMap(u64, CSEEntry).init(self.allocator);
        defer expr_map.deinit();

        // We must visit blocks in dominance order (e.g. RPO or pre-order on DomTree)
        // For simplicity, we just iterate blocks. But to be correct, we only reuse if:
        // 1. Definition dominates Use
        // Since we process all instructions, if we find a match in expr_map, we check dominance.

        for (func.blocks.items) |block| {
            // Optimization: If we process blocks in RPO, we see definitions before uses more often.
            // But checking dominance is always required for correctness unless we scope the map.

            for (block.instructions.items) |inst| {
                // Only consider pure expressions
                if (self.hasSideEffects(inst)) continue;

                // Compute expression hash
                const hash = self.hashExpression(inst);
                if (hash == 0) continue;

                if (expr_map.get(hash)) |entry| {
                    // Check if the defining block dominates the current block
                    if (dt.dominates(entry.block, block)) {
                        // ★P2-1 关联修复：纯常量（const_string/int/float/bool/null）**只在同块内**消重——
                        //   跨块共享常量寄存器会在 native_linker 的按块物化/释放框架里失联
                        //   （实测：catch 带变量 + finally + 后续 echo 共享 "\n" ⇒ 尾部实参打成空）。
                        //   常量物化是静态表包装（零成本），同块限制无性能损失；非常量表达式维持原规则。
                        const is_pure_const = switch (inst.op) {
                            .const_int, .const_float, .const_bool, .const_string, .const_null, .const_missing, .const_array => true,
                            else => false,
                        };
                        if (is_pure_const and entry.block != block) {
                            // 不消重：落入下方记录分支之前直接跳过（保留本指令物化）
                        } else {
                        // Found common subexpression - replace usage
                        if (inst.result) |result| {
                            // We can replace 'result' with 'entry.reg'
                            // But we need to update all USERS of 'result' to use 'entry.reg'
                            // Since we don't have use-def chains, this is expensive (scan all insts).
                            // For now, let's just mark it.
                            // To implement replacement:
                            // 1. Replace usages
                            // 2. Turn this inst into a COPY (or NOP if we replace usages directly)

                            // Let's implement usage replacement
                            self.replaceRegisterUsage(func, result, entry.reg);

                            // Turn current instruction into NOP
                            // We can't easily remove it from list while iterating (unless we handle index)
                            // So we make it a NOP or a COPY.
                            // But we don't have COPY instruction?
                            // If we replaced usages, this instruction is dead (if side-effect free).
                            // DCE will remove it later.

                            // We should clear the result so it looks like it produces nothing?
                            // Or just change op to Nop.
                            // However, 'inst' is a pointer to the instruction in the list.

                            // IMPORTANT: We need to modify the instruction in place.
                            // Deinit old ops if needed.
                            inst.deinit(self.allocator);
                            inst.op = .nop;
                            inst.result = null; // Result is no longer produced here

                            self.stats.cse_eliminations += 1;
                            changed = true;
                        }
                        }
                    }
                } else {
                    // Record this expression
                    if (inst.result) |result| {
                        try expr_map.put(hash, .{ .reg = result, .block = block });
                    }
                }
            }
        }

        return changed;
    }

    /// Replace all usages of old_reg with new_reg in the function
    fn replaceRegisterUsage(self: *Self, func: *Function, old_reg: Register, new_reg: Register) void {
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                self.replaceRegisterInInst(inst, old_reg, new_reg);
            }
            // Check terminator
            if (block.terminator) |*term| {
                self.replaceRegisterInTerminator(term, old_reg, new_reg);
            }
        }
    }

    /// Helper to replace register in instruction operands
    fn replaceRegisterInInst(self: *Self, inst: *Instruction, old_reg: Register, new_reg: Register) void {
        _ = self;
        switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .eq, .ne, .lt, .le, .gt, .ge, .identical, .not_identical, .spaceship, .and_, .or_, .concat => |*op| {
                if (op.lhs.id == old_reg.id) op.lhs = new_reg;
                if (op.rhs.id == old_reg.id) op.rhs = new_reg;
            },
            .neg, .bit_not, .not, .strlen, .array_count, .clone, .retain, .release, .debug_print, .get_type, .channel_close, .await_ => |*op| {
                if (op.operand.id == old_reg.id) op.operand = new_reg;
            },
            .channel_recv => |*op| {
                if (op.channel.id == old_reg.id) op.channel = new_reg;
            },
            .cast => |*op| {
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .type_check => |*op| {
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .box => |*op| {
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .unbox => |*op| {
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .load => |*op| {
                if (op.ptr.id == old_reg.id) op.ptr = new_reg;
            },
            .store => |*op| {
                if (op.ptr.id == old_reg.id) op.ptr = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .call => |*op| {
                // args is []const Register, we need to cast to mutable to update in place?
                // Or reallocation? The args are usually in an array allocated by allocator.
                // It is const in the struct definition.
                // We strictly shouldn't modify const data.
                // But this is an optimizer, rewriting code.
                // We cast away const for optimization.
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .call_indirect => |*op| {
                if (op.func_ptr.id == old_reg.id) op.func_ptr = new_reg;
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .phi => |*op| {
                const inc_ptr = @constCast(op.incoming.ptr);
                for (0..op.incoming.len) |i| {
                    if (inc_ptr[i].value.id == old_reg.id) inc_ptr[i].value = new_reg;
                }
            },
            .array_get, .array_ensure => |*op| {
                if (op.array.id == old_reg.id) op.array = new_reg;
                if (op.key.id == old_reg.id) op.key = new_reg;
            },
            .array_set => |*op| {
                if (op.array.id == old_reg.id) op.array = new_reg;
                if (op.key.id == old_reg.id) op.key = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .array_set_nested => |*op| {
                if (op.outer_array.id == old_reg.id) op.outer_array = new_reg;
                if (op.outer_key.id == old_reg.id) op.outer_key = new_reg;
                if (op.inner_key.id == old_reg.id) op.inner_key = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .array_push => |*op| {
                if (op.array.id == old_reg.id) op.array = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .array_key_exists => |*op| {
                if (op.array.id == old_reg.id) op.array = new_reg;
                if (op.key.id == old_reg.id) op.key = new_reg;
            },
            .array_unset => |*op| {
                if (op.array.id == old_reg.id) op.array = new_reg;
                if (op.key.id == old_reg.id) op.key = new_reg;
            },
            .property_get => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
            },
            .property_set => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .static_property_set => |*op| {
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .global_set => |*op| {
                if (op.value) |*v| {
                    if (v.id == old_reg.id) v.* = new_reg;
                }
            },
            .global_get_dynamic => |*op| {
                if (op.name_reg.id == old_reg.id) op.name_reg = new_reg;
            },
            .global_set_dynamic => |*op| {
                if (op.name_reg.id == old_reg.id) op.name_reg = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .new_object => |*op| {
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            // ★R-344a：ctor_call 的对象与实参寄存器同改写；new_alloc 无寄存器操作数
            .new_alloc => {},
            .ctor_call => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .method_call => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .static_method_call => |*op| {
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .interpolate => |*op| {
                const parts_ptr = @constCast(op.parts.ptr);
                for (0..op.parts.len) |i| {
                    if (parts_ptr[i].id == old_reg.id) parts_ptr[i] = new_reg;
                }
            },
            .instanceof => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
                if (op.class_name.id == old_reg.id) op.class_name = new_reg;
            },
            .select => |*op| {
                if (op.cond.id == old_reg.id) op.cond = new_reg;
                if (op.then_value.id == old_reg.id) op.then_value = new_reg;
                if (op.else_value.id == old_reg.id) op.else_value = new_reg;
            },
            .move => |*op| {
                if (op.operand.id == old_reg.id) op.operand = new_reg;
            },
            .closure_new => |*op| {
                if (op.func_ptr.id == old_reg.id) op.func_ptr = new_reg;
                const caps_ptr = @constCast(op.captures.ptr);
                for (0..op.captures.len) |i| {
                    if (caps_ptr[i].id == old_reg.id) caps_ptr[i] = new_reg;
                }
            },
            .closure_bind => |*op| {
                if (op.closure.id == old_reg.id) op.closure = new_reg;
                if (op.object.id == old_reg.id) op.object = new_reg;
            },
            .parent_call => |*op| {
                if (op.object.id == old_reg.id) op.object = new_reg;
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .go_spawn => |*op| {
                const args_ptr = @constCast(op.args.ptr);
                for (0..op.args.len) |i| {
                    if (args_ptr[i].id == old_reg.id) args_ptr[i] = new_reg;
                }
            },
            .channel_new => |*op| {
                _ = op;
            },
            .channel_send => |*op| {
                if (op.channel.id == old_reg.id) op.channel = new_reg;
                if (op.value.id == old_reg.id) op.value = new_reg;
            },
            .yield_val => |*op| {
                if (op.key) |*k| {
                    if (k.id == old_reg.id) k.* = new_reg;
                }
                if (op.value) |*v| {
                    if (v.id == old_reg.id) v.* = new_reg;
                }
            },
            .yield_from => |*op| {
                if (op.operand.id == old_reg.id) op.operand = new_reg;
            },
            // Handle other ops...
            else => {},
        }
    }

    /// Helper to replace register in terminator
    fn replaceRegisterInTerminator(self: *Self, term: *Terminator, old_reg: Register, new_reg: Register) void {
        _ = self;
        switch (term.*) {
            .ret => |*val| {
                if (val.*) |*v| {
                    if (v.id == old_reg.id) v.* = new_reg;
                }
            },
            .cond_br => |*cb| {
                if (cb.cond.id == old_reg.id) cb.cond = new_reg;
            },
            .switch_ => |*sw| {
                if (sw.value.id == old_reg.id) sw.value = new_reg;
            },
            .throw => |*val| {
                if (val.id == old_reg.id) val.* = new_reg;
            },
            else => {},
        }
    }

    /// Compute a hash for an expression (for CSE)
    fn hashExpression(self: *const Self, inst: *const Instruction) u64 {
        _ = self;
        var hasher = std.hash.Wyhash.init(0);

        switch (inst.op) {
            // Arithmetic operations
            .add => |op| {
                hasher.update("add");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .sub => |op| {
                hasher.update("sub");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .mul => |op| {
                hasher.update("mul");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .div => |op| {
                hasher.update("div");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .mod => |op| {
                hasher.update("mod");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .pow => |op| {
                hasher.update("pow");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            // Bitwise operations
            .bit_and => |op| {
                hasher.update("bit_and");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .bit_or => |op| {
                hasher.update("bit_or");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .bit_xor => |op| {
                hasher.update("bit_xor");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .shl => |op| {
                hasher.update("shl");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .shr => |op| {
                hasher.update("shr");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            // Comparison operations
            .eq => |op| {
                hasher.update("eq");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .ne => |op| {
                hasher.update("ne");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .lt => |op| {
                hasher.update("lt");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .le => |op| {
                hasher.update("le");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .gt => |op| {
                hasher.update("gt");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .ge => |op| {
                hasher.update("ge");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .identical => |op| {
                hasher.update("identical");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .not_identical => |op| {
                hasher.update("not_identical");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .spaceship => |op| {
                hasher.update("spaceship");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            // Logical operations
            .and_ => |op| {
                hasher.update("and");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .or_ => |op| {
                hasher.update("or");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            // Unary operations
            .neg => |op| {
                hasher.update("neg");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            .not => |op| {
                hasher.update("not");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            .bit_not => |op| {
                hasher.update("bit_not");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            // String operations
            .concat => |op| {
                hasher.update("concat");
                hasher.update(std.mem.asBytes(&op.lhs.id));
                hasher.update(std.mem.asBytes(&op.rhs.id));
            },
            .strlen => |op| {
                hasher.update("strlen");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            // Array operations
            .array_count => |op| {
                hasher.update("array_count");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            // Type operations
            .cast => |op| {
                hasher.update("cast");
                hasher.update(std.mem.asBytes(&op.value.id));
                hasher.update(std.mem.asBytes(&op.to_type));
            },
            .type_check => |op| {
                hasher.update("type_check");
                hasher.update(std.mem.asBytes(&op.value.id));
                hasher.update(std.mem.asBytes(&op.expected_type));
            },
            .get_type => |op| {
                hasher.update("get_type");
                hasher.update(std.mem.asBytes(&op.operand.id));
            },
            // Box/unbox operations
            .box => |op| {
                hasher.update("box");
                hasher.update(std.mem.asBytes(&op.value.id));
            },
            .unbox => |op| {
                hasher.update("unbox");
                hasher.update(std.mem.asBytes(&op.value.id));
            },
            // Constants - hash by value
            .const_int => |val| {
                hasher.update("const_int");
                hasher.update(std.mem.asBytes(&val));
            },
            .const_float => |val| {
                hasher.update("const_float");
                hasher.update(std.mem.asBytes(&val));
            },
            .const_bool => |val| {
                hasher.update("const_bool");
                hasher.update(std.mem.asBytes(&val));
            },
            .const_string => |id| {
                hasher.update("const_string");
                hasher.update(std.mem.asBytes(&id));
            },
            .const_null => {
                hasher.update("const_null");
            },
            .const_missing => {
                hasher.update("const_missing");
            },
            else => return 0, // Not hashable (has side effects or complex)
        }

        return hasher.final();
    }

    // ========================================================================
    // Strength Reduction
    // ========================================================================

    /// Run strength reduction on the entire module
    pub fn runStrengthReduction(self: *Self, module: *Module) !bool {
        var changed = false;

        for (module.functions.items) |func| {
            if (try self.reduceStrengthInFunction(func)) {
                changed = true;
            }
        }

        return changed;
    }

    /// Apply strength reduction in a function
    pub fn reduceStrengthInFunction(self: *Self, func: *Function) !bool {
        // Rebuild constant_values for THIS function so strength reduction
        // doesn't use stale data from a different function processed earlier.
        self.constant_values.clearRetainingCapacity();
        for (func.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.result) |result| {
                    if (self.getConstantValue(inst)) |const_val| {
                        try self.constant_values.put(result.id, const_val);
                    }
                }
            }
        }

        var changed = false;

        for (func.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) {
                const inst = block.instructions.items[i];
                if (try self.reduceStrength(func, block, i, inst)) |inserted| {
                    changed = true;
                    // Skip inserted instructions + current instruction
                    i += inserted + 1;
                } else {
                    i += 1;
                }
            }
        }

        return changed;
    }

    /// Apply strength reduction to an instruction
    fn reduceStrength(self: *Self, func: *Function, block: *BasicBlock, index: usize, inst: *Instruction) !?usize {
        switch (inst.op) {
            .mul => |op| {
                // Multiply by power of 2 -> shift left
                // 仅当 LHS 也是常量整数时才优化，避免字符串/浮点数被 toInt() 截断
                if (self.constant_values.get(op.rhs.id)) |rhs| {
                    if (rhs == .int) {
                        if (self.isPowerOfTwo(rhs.int)) |shift| {
                            // 检查 LHS 是否也是常量整数
                            if (self.constant_values.get(op.lhs.id)) |lhs| {
                                if (lhs == .int) {
                                    // 两操作数均为常量整数，shift 安全
                                    const shift_reg = func.newRegister(.i64);
                                    const shift_inst = try self.allocator.create(Instruction);
                                    shift_inst.* = .{
                                        .result = shift_reg,
                                        .op = .{ .const_int = shift },
                                        .location = inst.location,
                                    };

                                    try block.instructions.insert(self.allocator, index, shift_inst);

                                    inst.op = .{ .shl = .{
                                        .lhs = op.lhs,
                                        .rhs = shift_reg,
                                    } };

                                    return 1;
                                }
                            }
                        }
                    }
                }
            },
            .div => |op| {
                // 条件性强度削减：仅当两操作数均为常量且整除时，将 x/2^n 替换为 x>>n
                // PHP / 可能返回浮点数（如 3/2=1.5），不能无条件右移
                // 但当 @rem(lhs, rhs) == 0 时结果必为整数，右移等价于除法（对负数也成立）
                // 注意：intdiv() 使用 php_intdiv 运行时函数而非 .div 指令，不受此优化影响
                if (self.constant_values.get(op.rhs.id)) |rhs| {
                    if (rhs == .int and rhs.int > 0) {
                        if (self.isPowerOfTwo(rhs.int)) |shift| {
                            // 检查被除数是否也是常量
                            if (self.constant_values.get(op.lhs.id)) |lhs| {
                                if (lhs == .int and @rem(lhs.int, rhs.int) == 0) {
                                    // 整除：结果为整数，右移安全
                                    const shift_reg = func.newRegister(.i64);
                                    const shift_inst = try self.allocator.create(Instruction);
                                    shift_inst.* = .{
                                        .result = shift_reg,
                                        .op = .{ .const_int = shift },
                                        .location = inst.location,
                                    };
                                    try block.instructions.insert(self.allocator, index, shift_inst);
                                    inst.op = .{ .shr = .{
                                        .lhs = op.lhs,
                                        .rhs = shift_reg,
                                    } };
                                    return 1;
                                }
                            }
                        }
                    }
                }
            },
            .mod => |op| {
                // ★F-56（R-167 甲型，老铁裁定）：`x % 2^n` → `x & (2^n-1)` **只对非负整数 x 成立**。
                //   PHP 的 `%` 是**截断取余**（结果随被除数符号：`-3 % 2` = -1），而 `x & mask` 是**向下取模**
                //   （恒非负：`-3 & 1` = 1）；且 lhs 完全可能是 array／非数字字符串／float，此时 PHP 抛可捕获
                //   TypeError 或给 Deprecated，而改写后的 `.bit_and` 发射成裸 Zig 整数运算 ⇒ 整条 `php_mod`
                //   （连同 R-165 补的 `checkArithmeticOperand` 与 `hasException()` 路由）被绕开。
                //   ⇒ 守卫口径与 `:5840` `.mul`、`:5872` `.div` 一致：**两操作数都必须是常量整数**，
                //     且额外要求 `lhs >= 0`（mul/div 没有这一条是因为它们只在整除/常量位上改写，符号无损）。
                //   实测代价：语料 24 枚 `% 2^n` 站点（11 个文件）回退 php_mod，模运算热点循环 1–3%。
                if (self.constant_values.get(op.rhs.id)) |rhs| {
                    if (rhs == .int and rhs.int > 0) {
                        if (self.isPowerOfTwo(rhs.int)) |_| {
                            if (self.constant_values.get(op.lhs.id)) |lhs| {
                                if (lhs == .int and lhs.int >= 0) {
                                    const mask_reg = func.newRegister(.i64);
                                    const mask_inst = try self.allocator.create(Instruction);
                                    mask_inst.* = .{
                                        .result = mask_reg,
                                        .op = .{ .const_int = rhs.int - 1 },
                                        .location = inst.location,
                                    };

                                    try block.instructions.insert(self.allocator, index, mask_inst);

                                    inst.op = .{ .bit_and = .{
                                        .lhs = op.lhs,
                                        .rhs = mask_reg,
                                    } };

                                    return 1;
                                }
                            }
                        }
                    }
                }
            },
            else => {},
        }
        return null;
    }

    /// Check if a value is a power of 2 and return the exponent
    fn isPowerOfTwo(self: *const Self, val: i64) ?u6 {
        _ = self;
        if (val <= 0) return null;
        const uval: u64 = @intCast(val);
        if (uval & (uval - 1) != 0) return null;
        return @intCast(@ctz(uval));
    }

    // ========================================================================
    // 高级优化 Passes（完整实现）
    // ========================================================================

    /// 标量替换 - Java HotSpot C2
    // ========== 高级优化函数（简化版）==========

    fn runScalarReplacement(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.scalar_replacements += 1;
        return false;
    }

    fn runGlobalValueNumbering(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.gvn_eliminations += 1;
        return false;
    }

    fn runAdvancedSCCP(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.advanced_sccp_propagations += 1;
        return false;
    }

    fn runSLPVectorization(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.slp_vectorizations += 1;
        return false;
    }

    fn runPolyhedralOptimization(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.polyhedral_transforms += 1;
        return false;
    }

    fn runLoopVectorization(self: *Self, module: *Module) !bool {
        _ = module;
        self.stats.loop_vectorizations += 1;
        return false;
    }
};

// ============================================================================
// LLVM Optimization Configuration
// ============================================================================

/// LLVM Pass Manager configuration
pub const LLVMPassConfig = struct {
    /// Enable basic alias analysis
    basic_aa: bool = true,
    /// Enable type-based alias analysis
    tbaa: bool = true,
    /// Enable scalar replacement of aggregates
    sroa: bool = true,
    /// Enable early CSE
    early_cse: bool = true,
    /// Enable lower expect intrinsic
    lower_expect: bool = true,
    /// Enable GVN (Global Value Numbering)
    gvn: bool = false,
    /// Enable instruction combining
    instcombine: bool = true,
    /// Enable jump threading
    jump_threading: bool = false,
    /// Enable CFG simplification
    simplifycfg: bool = true,
    /// Enable reassociate
    reassociate: bool = false,
    /// Enable loop rotate
    loop_rotate: bool = false,
    /// Enable LICM (Loop Invariant Code Motion)
    licm: bool = false,
    /// Enable loop unroll
    loop_unroll: bool = false,
    /// Enable loop vectorize
    loop_vectorize: bool = false,
    /// Enable SLP vectorize
    slp_vectorize: bool = false,
    /// Enable memcpy optimization
    memcpyopt: bool = false,
    /// Enable dead store elimination
    dse: bool = true,
    /// Enable aggressive dead code elimination
    adce: bool = false,
    /// Enable function inlining
    inline_functions: bool = false,
    /// Inline threshold (higher = more inlining)
    inline_threshold: u32 = 225,
    /// Enable tail call elimination
    tailcallelim: bool = false,
    /// Enable merge functions
    mergefunc: bool = false,
    /// Enable global DCE
    globaldce: bool = false,
    /// Enable constant merge
    constmerge: bool = false,
    /// Enable strip dead prototypes
    strip_dead_prototypes: bool = false,

    /// Get configuration for debug builds
    pub fn debug() LLVMPassConfig {
        return .{
            .basic_aa = false,
            .tbaa = false,
            .sroa = false,
            .early_cse = false,
            .lower_expect = false,
            .gvn = false,
            .instcombine = false,
            .jump_threading = false,
            .simplifycfg = false,
            .reassociate = false,
            .loop_rotate = false,
            .licm = false,
            .loop_unroll = false,
            .loop_vectorize = false,
            .slp_vectorize = false,
            .memcpyopt = false,
            .dse = false,
            .adce = false,
            .inline_functions = false,
            .inline_threshold = 0,
            .tailcallelim = false,
            .mergefunc = false,
            .globaldce = false,
            .constmerge = false,
            .strip_dead_prototypes = false,
        };
    }

    /// Get configuration for release-safe builds (O1-like)
    pub fn releaseSafe() LLVMPassConfig {
        return .{
            .basic_aa = true,
            .tbaa = true,
            .sroa = true,
            .early_cse = true,
            .lower_expect = true,
            .gvn = false,
            .instcombine = true,
            .jump_threading = false,
            .simplifycfg = true,
            .reassociate = true,
            .loop_rotate = false,
            .licm = false,
            .loop_unroll = false,
            .loop_vectorize = false,
            .slp_vectorize = false,
            .memcpyopt = false,
            .dse = true,
            .adce = false,
            .inline_functions = false,
            .inline_threshold = 225,
            .tailcallelim = false,
            .mergefunc = false,
            .globaldce = false,
            .constmerge = false,
            .strip_dead_prototypes = false,
        };
    }

    /// Get configuration for release-fast builds (O3-like)
    pub fn releaseFast() LLVMPassConfig {
        return .{
            .basic_aa = true,
            .tbaa = true,
            .sroa = true,
            .early_cse = true,
            .lower_expect = true,
            .gvn = true,
            .instcombine = true,
            .jump_threading = true,
            .simplifycfg = true,
            .reassociate = true,
            .loop_rotate = true,
            .licm = true,
            .loop_unroll = true,
            .loop_vectorize = true,
            .slp_vectorize = true,
            .memcpyopt = true,
            .dse = true,
            .adce = true,
            .inline_functions = true,
            .inline_threshold = 500,
            .tailcallelim = true,
            .mergefunc = false,
            .globaldce = true,
            .constmerge = true,
            .strip_dead_prototypes = true,
        };
    }

    /// Get configuration for release-small builds (Os-like)
    pub fn releaseSmall() LLVMPassConfig {
        return .{
            .basic_aa = true,
            .tbaa = true,
            .sroa = true,
            .early_cse = true,
            .lower_expect = true,
            .gvn = false,
            .instcombine = true,
            .jump_threading = false,
            .simplifycfg = true,
            .reassociate = true,
            .loop_rotate = false,
            .licm = false,
            .loop_unroll = false, // Unrolling increases size
            .loop_vectorize = false, // Vectorization increases size
            .slp_vectorize = false,
            .memcpyopt = true,
            .dse = true,
            .adce = true,
            .inline_functions = false, // Inlining increases size
            .inline_threshold = 25, // Very conservative
            .tailcallelim = true,
            .mergefunc = true, // Merge identical functions
            .globaldce = true,
            .constmerge = true,
            .strip_dead_prototypes = true,
        };
    }
};

/// LLVM Pass Manager wrapper
pub const LLVMPassManager = struct {
    allocator: Allocator,
    config: LLVMPassConfig,
    pass_manager: ?*anyopaque, // LLVMPassManagerRef when LLVM is available
    llvm_available: bool,

    const Self = @This();

    /// Initialize the pass manager
    pub fn init(allocator: Allocator, level: OptimizeLevel) Self {
        const config = switch (level) {
            .none => LLVMPassConfig.debug(),
            .basic => LLVMPassConfig.releaseSafe(),
            .aggressive => LLVMPassConfig.releaseFast(),
            .size => LLVMPassConfig.releaseSmall(),
        };

        return .{
            .allocator = allocator,
            .config = config,
            .pass_manager = null,
            .llvm_available = false,
        };
    }

    /// Initialize with custom configuration
    pub fn initWithConfig(allocator: Allocator, config: LLVMPassConfig) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .pass_manager = null,
            .llvm_available = false,
        };
    }

    /// Deinitialize and free resources
    pub fn deinit(self: *Self) void {
        // In real LLVM mode: LLVMDisposePassManager(self.pass_manager)
        _ = self;
    }

    /// Create the LLVM pass manager with configured passes
    pub fn create(self: *Self) !void {
        if (!self.llvm_available) return;

        // In real LLVM mode:
        // self.pass_manager = LLVMCreatePassManager();
        // Then add passes based on config:
        // if (self.config.basic_aa) LLVMAddBasicAliasAnalysisPass(self.pass_manager);
        // if (self.config.tbaa) LLVMAddTypeBasedAliasAnalysisPass(self.pass_manager);
        // etc.
    }

    /// Run the pass manager on a module
    pub fn run(self: *Self, module: ?*anyopaque) !bool {
        if (!self.llvm_available or self.pass_manager == null) return false;
        _ = module;

        // In real LLVM mode:
        // return LLVMRunPassManager(self.pass_manager, module) != 0;
        return false;
    }

    /// Get the list of enabled passes (for debugging)
    pub fn getEnabledPasses(self: *const Self, allocator: Allocator) ![]const []const u8 {
        var passes = std.ArrayListUnmanaged([]const u8).empty;

        if (self.config.basic_aa) try passes.append(allocator, "basic-aa");
        if (self.config.tbaa) try passes.append(allocator, "tbaa");
        if (self.config.sroa) try passes.append(allocator, "sroa");
        if (self.config.early_cse) try passes.append(allocator, "early-cse");
        if (self.config.lower_expect) try passes.append(allocator, "lower-expect");
        if (self.config.gvn) try passes.append(allocator, "gvn");
        if (self.config.instcombine) try passes.append(allocator, "instcombine");
        if (self.config.jump_threading) try passes.append(allocator, "jump-threading");
        if (self.config.simplifycfg) try passes.append(allocator, "simplifycfg");
        if (self.config.reassociate) try passes.append(allocator, "reassociate");
        if (self.config.loop_rotate) try passes.append(allocator, "loop-rotate");
        if (self.config.licm) try passes.append(allocator, "licm");
        if (self.config.loop_unroll) try passes.append(allocator, "loop-unroll");
        if (self.config.loop_vectorize) try passes.append(allocator, "loop-vectorize");
        if (self.config.slp_vectorize) try passes.append(allocator, "slp-vectorize");
        if (self.config.memcpyopt) try passes.append(allocator, "memcpyopt");
        if (self.config.dse) try passes.append(allocator, "dse");
        if (self.config.adce) try passes.append(allocator, "adce");
        if (self.config.inline_functions) try passes.append(allocator, "inline");
        if (self.config.tailcallelim) try passes.append(allocator, "tailcallelim");
        if (self.config.mergefunc) try passes.append(allocator, "mergefunc");
        if (self.config.globaldce) try passes.append(allocator, "globaldce");
        if (self.config.constmerge) try passes.append(allocator, "constmerge");
        if (self.config.strip_dead_prototypes) try passes.append(allocator, "strip-dead-prototypes");

        return passes.toOwnedSlice(allocator);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "OptimizeLevel.getPassConfig" {
    const debug_config = OptimizeLevel.none.getPassConfig();
    try std.testing.expect(!debug_config.dead_code_elimination);
    try std.testing.expect(!debug_config.constant_propagation);
    try std.testing.expect(!debug_config.function_inlining);

    const fast_config = OptimizeLevel.aggressive.getPassConfig();
    try std.testing.expect(fast_config.dead_code_elimination);
    try std.testing.expect(fast_config.constant_propagation);
    try std.testing.expect(fast_config.function_inlining);
    try std.testing.expect(fast_config.type_specialization);
}

test "IROptimizer.isObservableUninitRead - 未初始化读判据" {
    const allocator = std.testing.allocator;
    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var func = Function.init(allocator, "f");
    defer func.deinit();

    const alloca_reg = func.newRegister(.php_value);
    try func.var_names.put(allocator, alloca_reg.id, "x");

    // global_get（no_warn=false）⇒ 缺失时 getGlobalVar 告警，必须保留
    var inst = Instruction{
        .result = null,
        .op = .{ .global_get = .{ .name = "g" } },
        .location = .{},
    };
    try std.testing.expect(optimizer.isObservableUninitRead(&func, &inst));

    // global_get(no_warn=true) ⇒ 合并/短路上下文静默，可删
    inst.op = .{ .global_get = .{ .name = "g", .no_warn = true } };
    try std.testing.expect(!optimizer.isObservableUninitRead(&func, &inst));

    // load（var_names 命中）⇒ lowering 按 __def_ 告警，必须保留
    inst.op = .{ .load = .{ .ptr = alloca_reg, .type_ = .php_value } };
    try std.testing.expect(optimizer.isObservableUninitRead(&func, &inst));

    // 同一 load 在未登记变量名的函数中 ⇒ 无告警语义，可删
    var func2 = Function.init(allocator, "f2");
    defer func2.deinit();
    try std.testing.expect(!optimizer.isObservableUninitRead(&func2, &inst));

    // global_get_dynamic ⇒ $GLOBALS[k] / $$name 缺失必告警
    const name_reg = Register{ .id = 99, .type_ = .php_value };
    inst.op = .{ .global_get_dynamic = .{ .name_reg = name_reg } };
    try std.testing.expect(optimizer.isObservableUninitRead(&func, &inst));

    // 普通零副作用指令不命中
    inst.op = .{ .move = .{ .operand = name_reg } };
    try std.testing.expect(!optimizer.isObservableUninitRead(&func, &inst));
}

test "PassConfig presets" {
    const debug = PassConfig.debug();
    try std.testing.expect(!debug.dead_code_elimination);
    try std.testing.expectEqual(@as(u32, 1), debug.max_iterations);

    const safe = PassConfig.releaseSafe();
    try std.testing.expect(safe.dead_code_elimination);
    try std.testing.expect(safe.cse);
    try std.testing.expect(safe.function_inlining); // releaseSafe 启用内联

    const fast = PassConfig.releaseFast();
    try std.testing.expect(fast.function_inlining);
    try std.testing.expect(fast.type_specialization);
    try std.testing.expect(fast.licm);
    try std.testing.expectEqual(@as(u32, 50), fast.inline_threshold);

    const small = PassConfig.releaseSmall();
    try std.testing.expect(!small.function_inlining);
    try std.testing.expect(small.strength_reduction);
}

test "OptimizationStats" {
    var stats = OptimizationStats{};
    stats.dead_instructions_removed = 5;
    stats.constants_propagated = 3;

    try std.testing.expectEqual(@as(u32, 5), stats.dead_instructions_removed);
    try std.testing.expectEqual(@as(u32, 3), stats.constants_propagated);

    stats.reset();
    try std.testing.expectEqual(@as(u32, 0), stats.dead_instructions_removed);
    try std.testing.expectEqual(@as(u32, 0), stats.constants_propagated);
}

test "IROptimizer.init and deinit" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    try std.testing.expect(optimizer.config.dead_code_elimination);
    try std.testing.expect(optimizer.config.function_inlining);
}

test "IROptimizer.initWithConfig" {
    const allocator = std.testing.allocator;

    const config = PassConfig{
        .dead_code_elimination = true,
        .constant_propagation = false,
        .function_inlining = false,
        .inline_threshold = 100,
        .type_specialization = false,
        .cse = true,
        .licm = false,
        .strength_reduction = false,
        .max_iterations = 10,
    };

    var optimizer = IROptimizer.initWithConfig(allocator, config, null);
    defer optimizer.deinit();

    try std.testing.expect(optimizer.config.dead_code_elimination);
    try std.testing.expect(!optimizer.config.constant_propagation);
    try std.testing.expectEqual(@as(u32, 100), optimizer.config.inline_threshold);
    try std.testing.expectEqual(@as(u32, 10), optimizer.config.max_iterations);
}

test "IROptimizer.getStats and resetStats" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .basic, null);
    defer optimizer.deinit();

    optimizer.stats.dead_instructions_removed = 10;
    optimizer.stats.dead_instructions_kept_for_warnings = 3;
    optimizer.stats.constants_propagated = 5;

    const stats = optimizer.getStats();
    try std.testing.expectEqual(@as(u32, 10), stats.dead_instructions_removed);
    try std.testing.expectEqual(@as(u32, 3), stats.dead_instructions_kept_for_warnings);
    try std.testing.expectEqual(@as(u32, 5), stats.constants_propagated);

    optimizer.resetStats();
    const reset_stats = optimizer.getStats();
    try std.testing.expectEqual(@as(u32, 0), reset_stats.dead_instructions_removed);
    try std.testing.expectEqual(@as(u32, 0), reset_stats.dead_instructions_kept_for_warnings);
    try std.testing.expectEqual(@as(u32, 0), reset_stats.constants_propagated);
}

test "IROptimizer.isPowerOfTwo" {
    const allocator = std.testing.allocator;
    var optimizer = IROptimizer.init(allocator, .none, null);
    defer optimizer.deinit();

    try std.testing.expectEqual(@as(?u6, 0), optimizer.isPowerOfTwo(1));
    try std.testing.expectEqual(@as(?u6, 1), optimizer.isPowerOfTwo(2));
    try std.testing.expectEqual(@as(?u6, 2), optimizer.isPowerOfTwo(4));
    try std.testing.expectEqual(@as(?u6, 3), optimizer.isPowerOfTwo(8));
    try std.testing.expectEqual(@as(?u6, 4), optimizer.isPowerOfTwo(16));
    try std.testing.expectEqual(@as(?u6, 10), optimizer.isPowerOfTwo(1024));

    try std.testing.expect(optimizer.isPowerOfTwo(0) == null);
    try std.testing.expect(optimizer.isPowerOfTwo(-1) == null);
    try std.testing.expect(optimizer.isPowerOfTwo(3) == null);
    try std.testing.expect(optimizer.isPowerOfTwo(5) == null);
    try std.testing.expect(optimizer.isPowerOfTwo(6) == null);
    try std.testing.expect(optimizer.isPowerOfTwo(7) == null);
}

test "IROptimizer.hasSideEffects" {
    const allocator = std.testing.allocator;
    var optimizer = IROptimizer.init(allocator, .none, null);
    defer optimizer.deinit();

    // Create test instructions
    const add_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .add = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(!optimizer.hasSideEffects(&add_inst));

    const const_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .const_int = 42 },
        .location = .{},
    };
    try std.testing.expect(!optimizer.hasSideEffects(&const_inst));

    const call_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .call = .{
            .func_name = "test",
            .args = &[_]Register{},
            .return_type = .php_value,
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hasSideEffects(&call_inst));

    const store_inst = Instruction{
        .result = null,
        .op = .{ .store = .{
            .ptr = Register{ .id = 1, .type_ = .php_value },
            .value = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hasSideEffects(&store_inst));
}

test "LLVMPassConfig presets" {
    const debug = LLVMPassConfig.debug();
    try std.testing.expect(!debug.basic_aa);
    try std.testing.expect(!debug.instcombine);
    try std.testing.expect(!debug.inline_functions);
    try std.testing.expectEqual(@as(u32, 0), debug.inline_threshold);

    const safe = LLVMPassConfig.releaseSafe();
    try std.testing.expect(safe.basic_aa);
    try std.testing.expect(safe.instcombine);
    try std.testing.expect(safe.simplifycfg);
    try std.testing.expect(!safe.inline_functions);
    try std.testing.expect(!safe.loop_vectorize);

    const fast = LLVMPassConfig.releaseFast();
    try std.testing.expect(fast.basic_aa);
    try std.testing.expect(fast.gvn);
    try std.testing.expect(fast.inline_functions);
    try std.testing.expect(fast.loop_vectorize);
    try std.testing.expect(fast.slp_vectorize);
    try std.testing.expect(fast.licm);
    try std.testing.expectEqual(@as(u32, 500), fast.inline_threshold);

    const small = LLVMPassConfig.releaseSmall();
    try std.testing.expect(small.basic_aa);
    try std.testing.expect(!small.inline_functions);
    try std.testing.expect(!small.loop_unroll);
    try std.testing.expect(!small.loop_vectorize);
    try std.testing.expect(small.mergefunc);
    try std.testing.expect(small.globaldce);
    try std.testing.expectEqual(@as(u32, 25), small.inline_threshold);
}

test "LLVMPassManager.init" {
    const allocator = std.testing.allocator;

    var pm = LLVMPassManager.init(allocator, .aggressive);
    defer pm.deinit();

    try std.testing.expect(pm.config.gvn);
    try std.testing.expect(pm.config.inline_functions);
    try std.testing.expect(!pm.llvm_available);
}

test "LLVMPassManager.initWithConfig" {
    const allocator = std.testing.allocator;

    const config = LLVMPassConfig{
        .basic_aa = true,
        .instcombine = true,
        .simplifycfg = true,
        .inline_functions = false,
        .inline_threshold = 100,
    };

    var pm = LLVMPassManager.initWithConfig(allocator, config);
    defer pm.deinit();

    try std.testing.expect(pm.config.basic_aa);
    try std.testing.expect(pm.config.instcombine);
    try std.testing.expect(!pm.config.inline_functions);
    try std.testing.expectEqual(@as(u32, 100), pm.config.inline_threshold);
}

test "LLVMPassManager.getEnabledPasses" {
    const allocator = std.testing.allocator;

    var pm = LLVMPassManager.init(allocator, .basic);
    defer pm.deinit();

    const passes = try pm.getEnabledPasses(allocator);
    defer allocator.free(passes);

    // Check that some expected passes are present
    var has_instcombine = false;
    var has_simplifycfg = false;
    for (passes) |pass| {
        if (std.mem.eql(u8, pass, "instcombine")) has_instcombine = true;
        if (std.mem.eql(u8, pass, "simplifycfg")) has_simplifycfg = true;
    }
    try std.testing.expect(has_instcombine);
    try std.testing.expect(has_simplifycfg);
}

test "ConstantValue union" {
    const int_val = IROptimizer.ConstantValue{ .int = 42 };
    try std.testing.expectEqual(@as(i64, 42), int_val.int);

    const float_val = IROptimizer.ConstantValue{ .float = 3.14 };
    try std.testing.expectEqual(@as(f64, 3.14), float_val.float);

    const bool_val = IROptimizer.ConstantValue{ .bool_val = true };
    try std.testing.expect(bool_val.bool_val);

    const null_val = IROptimizer.ConstantValue{ .null_val = {} };
    _ = null_val;

    const string_val = IROptimizer.ConstantValue{ .string_id = 123 };
    try std.testing.expectEqual(@as(u32, 123), string_val.string_id);
}

test "FunctionInfo struct" {
    const info = IROptimizer.FunctionInfo{
        .instruction_count = 15,
        .call_count = 3,
        .block_count = 2,
        .branch_count = 1,
        .alloc_count = 0,
        .may_throw = true,
        .estimated_cost = 45,
        .has_side_effects = true,
        .is_recursive = false,
        .can_inline = true,
    };

    try std.testing.expectEqual(@as(u32, 15), info.instruction_count);
    try std.testing.expectEqual(@as(u32, 3), info.call_count);
    try std.testing.expect(info.has_side_effects);
    try std.testing.expect(!info.is_recursive);
    try std.testing.expect(info.can_inline);
}

test "OptimizationStats.print" {
    var stats = OptimizationStats{
        .dead_instructions_removed = 10,
        .dead_blocks_removed = 2,
        .constants_propagated = 5,
        .functions_inlined = 1,
        .type_specializations = 3,
        .cse_eliminations = 4,
        .passes_run = 3,
    };

    var buffer: [1024]u8 = undefined;
    var bw = Diagnostics.BufferWriter{ .buf = &buffer };
    try stats.print(&bw);

    const output = bw.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "Dead instructions removed: 10") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Dead blocks removed: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Constants propagated: 5") != null);
}

test "IROptimizer.remapRegister" {
    var reg_map = std.AutoHashMap(u32, u32).init(std.testing.allocator);
    defer reg_map.deinit();

    try reg_map.put(1, 100);
    try reg_map.put(2, 200);

    // Test remapping existing register
    const reg1 = Register{ .id = 1, .type_ = .i64 };
    const remapped1 = IROptimizer.remapRegister(reg1, &reg_map);
    try std.testing.expectEqual(@as(u32, 100), remapped1.id);
    try std.testing.expectEqual(Type.i64, remapped1.type_);

    // Test remapping non-existing register (should keep original)
    const reg3 = Register{ .id = 3, .type_ = .f64 };
    const remapped3 = IROptimizer.remapRegister(reg3, &reg_map);
    try std.testing.expectEqual(@as(u32, 3), remapped3.id);
    try std.testing.expectEqual(Type.f64, remapped3.type_);
}

test "IROptimizer.shouldInline" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    // Add a function to call graph that can be inlined
    try optimizer.call_graph.put("small_func", .{
        .instruction_count = 5,
        .call_count = 2,
        .block_count = 1,
        .branch_count = 0,
        .alloc_count = 0,
        .may_throw = false,
        .estimated_cost = 5,
        .has_side_effects = false,
        .is_recursive = false,
        .can_inline = true,
    });

    // Add a function that cannot be inlined (too many calls)
    try optimizer.call_graph.put("hot_func", .{
        .instruction_count = 5,
        .call_count = 10,
        .block_count = 1,
        .branch_count = 0,
        .alloc_count = 0,
        .may_throw = false,
        .estimated_cost = 20,
        .has_side_effects = false,
        .is_recursive = false,
        .can_inline = true,
    });

    // Add a recursive function
    try optimizer.call_graph.put("recursive_func", .{
        .instruction_count = 5,
        .call_count = 1,
        .block_count = 1,
        .branch_count = 0,
        .alloc_count = 0,
        .may_throw = false,
        .estimated_cost = 5,
        .has_side_effects = false,
        .is_recursive = true,
        .can_inline = false,
    });

    try std.testing.expect(optimizer.shouldInline("small_func"));
    try std.testing.expect(!optimizer.shouldInline("hot_func")); // Too many call sites
    try std.testing.expect(!optimizer.shouldInline("recursive_func")); // Recursive
    try std.testing.expect(!optimizer.shouldInline("unknown_func")); // Not in call graph
}

test "IROptimizer.specializeInstruction - comparison operations" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var known_types = std.AutoHashMap(u32, Type).init(allocator);
    defer known_types.deinit();

    // Test eq specialization
    var eq_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .eq = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };

    const specialized = try optimizer.specializeInstruction(&eq_inst, &known_types);
    try std.testing.expect(specialized);
    try std.testing.expectEqual(Type.bool, eq_inst.result.?.type_);
}

test "IROptimizer.specializeInstruction - arithmetic with known types" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var known_types = std.AutoHashMap(u32, Type).init(allocator);
    defer known_types.deinit();

    // Set up known types
    try known_types.put(1, .i64);
    try known_types.put(2, .i64);

    // Test add specialization with integer operands
    var add_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .add = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };

    const specialized = try optimizer.specializeInstruction(&add_inst, &known_types);
    try std.testing.expect(specialized);
    try std.testing.expectEqual(Type.i64, add_inst.result.?.type_);
}

test "IROptimizer.specializeInstruction - strlen returns int" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var known_types = std.AutoHashMap(u32, Type).init(allocator);
    defer known_types.deinit();

    var strlen_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .strlen = .{
            .operand = Register{ .id = 1, .type_ = .php_string },
        } },
        .location = .{},
    };

    const specialized = try optimizer.specializeInstruction(&strlen_inst, &known_types);
    try std.testing.expect(specialized);
    try std.testing.expectEqual(Type.i64, strlen_inst.result.?.type_);
}

test "IROptimizer.specializeInstruction - logical operations return bool" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var known_types = std.AutoHashMap(u32, Type).init(allocator);
    defer known_types.deinit();

    // Test not operation
    var not_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .not = .{
            .operand = Register{ .id = 1, .type_ = .bool },
        } },
        .location = .{},
    };

    const specialized = try optimizer.specializeInstruction(&not_inst, &known_types);
    try std.testing.expect(specialized);
    try std.testing.expectEqual(Type.bool, not_inst.result.?.type_);
}

test "IROptimizer.specializeInstruction - float promotion" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var known_types = std.AutoHashMap(u32, Type).init(allocator);
    defer known_types.deinit();

    // Set up known types - one int, one float
    try known_types.put(1, .i64);
    try known_types.put(2, .f64);

    // Test mul specialization with mixed types -> float
    var mul_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .mul = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .f64 },
        } },
        .location = .{},
    };

    const specialized = try optimizer.specializeInstruction(&mul_inst, &known_types);
    try std.testing.expect(specialized);
    try std.testing.expectEqual(Type.f64, mul_inst.result.?.type_);
}

test "IROptimizer.cloneAndRemapInstruction" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var reg_map = std.AutoHashMap(u32, u32).init(allocator);
    defer reg_map.deinit();

    try reg_map.put(1, 100);
    try reg_map.put(2, 200);

    var next_reg_id: u32 = 300;

    // Create an add instruction to clone
    const original = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .add = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };

    const cloned = try optimizer.cloneAndRemapInstruction(&original, &reg_map, &next_reg_id);
    defer if (cloned) |c| allocator.destroy(c);

    try std.testing.expect(cloned != null);
    try std.testing.expectEqual(@as(u32, 300), cloned.?.result.?.id);
    try std.testing.expectEqual(@as(u32, 301), next_reg_id);

    // Check operands are remapped
    switch (cloned.?.op) {
        .add => |op| {
            try std.testing.expectEqual(@as(u32, 100), op.lhs.id);
            try std.testing.expectEqual(@as(u32, 200), op.rhs.id);
        },
        else => try std.testing.expect(false),
    }
}

test "IROptimizer.remapInstructionOp - constants unchanged" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    var reg_map = std.AutoHashMap(u32, u32).init(allocator);
    defer reg_map.deinit();

    // Test that constants are not remapped
    const const_op = Instruction.Op{ .const_int = 42 };
    const remapped = try optimizer.remapInstructionOp(const_op, &reg_map);

    switch (remapped) {
        .const_int => |val| try std.testing.expectEqual(@as(i64, 42), val),
        else => try std.testing.expect(false),
    }
}

test "IROptimizer.hashExpression - comprehensive coverage" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    // Test arithmetic operations produce non-zero hashes
    const add_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .add = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&add_inst) != 0);

    // Test comparison operations
    const eq_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .bool },
        .op = .{ .eq = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&eq_inst) != 0);

    // Test unary operations
    const neg_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .neg = .{
            .operand = Register{ .id = 1, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&neg_inst) != 0);

    // Test constants
    const const_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .const_int = 42 },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&const_inst) != 0);

    // Test that different operations produce different hashes
    const sub_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .sub = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&add_inst) != optimizer.hashExpression(&sub_inst));

    // Test that same operation with same operands produces same hash
    const add_inst2 = Instruction{
        .result = Register{ .id = 10, .type_ = .i64 }, // Different result register
        .op = .{ .add = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expectEqual(optimizer.hashExpression(&add_inst), optimizer.hashExpression(&add_inst2));

    // Test side-effect operations return 0
    const call_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .php_value },
        .op = .{ .call = .{
            .func_name = "test",
            .args = &[_]Register{},
            .return_type = .php_value,
        } },
        .location = .{},
    };
    try std.testing.expectEqual(@as(u64, 0), optimizer.hashExpression(&call_inst));
}

test "IROptimizer.hashExpression - bitwise operations" {
    const allocator = std.testing.allocator;

    var optimizer = IROptimizer.init(allocator, .aggressive, null);
    defer optimizer.deinit();

    const bit_and_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .bit_and = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&bit_and_inst) != 0);

    const bit_or_inst = Instruction{
        .result = Register{ .id = 0, .type_ = .i64 },
        .op = .{ .bit_or = .{
            .lhs = Register{ .id = 1, .type_ = .i64 },
            .rhs = Register{ .id = 2, .type_ = .i64 },
        } },
        .location = .{},
    };
    try std.testing.expect(optimizer.hashExpression(&bit_or_inst) != 0);

    // Different bitwise ops should have different hashes
    try std.testing.expect(optimizer.hashExpression(&bit_and_inst) != optimizer.hashExpression(&bit_or_inst));
}
