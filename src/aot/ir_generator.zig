//! IR Generator for AOT Compiler
//!
//! This module converts PHP AST nodes into SSA-form Intermediate Representation (IR).
//! The generated IR is suitable for optimization passes and LLVM code generation.
//!
//! ## Features
//!
//! - SSA (Static Single Assignment) form generation
//! - Basic block management with control flow
//! - Source location preservation for debugging
//! - Constant folding during IR generation
//! - Support for all PHP language constructs
//!
//! ## Usage
//!
//! ```zig
//! var generator = try IRGenerator.init(allocator, diagnostics);
//! defer generator.deinit();
//!
//! const module = try generator.generate(ast_nodes, string_table, "module_name", "source.php");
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
const Parameter = IR.Parameter;
const Global = IR.Global;
const TypeDef = IR.TypeDef;
const Diagnostics = @import("diagnostics.zig");
const DiagnosticEngine = Diagnostics.DiagnosticEngine;
const SourceLocation = Diagnostics.SourceLocation;
const SymbolTableMod = @import("symbol_table.zig");
const SymbolTable = SymbolTableMod.SymbolTable;
const NativeLinker = @import("native_linker.zig").NativeLinker;
const ConstantFolder = @import("constant_folder.zig");
const InferredType = SymbolTableMod.InferredType;
const ConcreteType = SymbolTableMod.ConcreteType;
const TypeInferenceMod = @import("type_inference.zig");
const TypeInferencer = TypeInferenceMod.TypeInferencer;
const compiler = @import("compiler");
const ast = compiler.ast;
// ★批次十九①：内建形参名表（反射导出生成）——Q3 命名通道 by-ref 形参的编译期判定数据源
const builtin_param_table = @import("builtin_param_table_generated.zig");
pub const Node = ast.Node;
pub const Token = compiler.token.Token;
pub const TokenTag = compiler.token.Token.Tag;
const QuoteType = ast.QuoteType;
const MagicConstantKind = ast.MagicConstantKind;
// CastType in ast.zig is Token.Tag, so we alias it here for compatibility,
// but we will need to update usages to use Token.Tag values.
const CastType = TokenTag;

/// ArrayList辅助结构
const VarRegisterEntry = struct {
    name: []const u8,
    register: Register,
};

const VarUsageEntry = struct {
    name: []const u8,
    is_used: bool,
    location: SourceLocation,
};


/// IR Generator - converts AST to SSA-form IR
/// F-69／F-76：编译期把 float 求值成 i64 的**值型**规则（与模板 `floatToIntPHP` 同一条 PHP 语义；
/// 规格与逐位等价证明＝工单 §56 ＋ 资产 `c069_float_to_int_equiv_tmp.zig`：430 枚真值 bad_val=0）。
///   ★原先 `generateSwitchStmt` 对 float 型 case 标签直接 `@intFromFloat(val)` **无范围守卫** ⇒ 越界／NAN 标签
///     在编译期就是 Zig 非法行为；实测 `switch ($v) { case 1e19: … }` 令**编译器自身 Abort trap: 6**（工单 §63.4）。
///   ★三条区制：界内 `[-2^63, 2^63)` 向零截断；界外取该 double 整数值的 mod 2^64 补码回绕（**没有**"≥2^64 归零"
///     这条区制，`2^65`/`1e308` 给 0 只是"恰为 2^64 整数倍"的自然结果）；用 IEEE 位型算，全程不碰越界 `@intFromFloat`。
///   ★这里**绝不**发 PHP 诊断——告警属执行期，编译期只借值型规则。
fn phpFloatToInt(f: f64) i64 {
    const two_pow_63: f64 = @floatFromInt(std.math.maxInt(i64));
    if (f >= -two_pow_63 and f < two_pow_63) return @intFromFloat(f);
    const bits: u64 = @bitCast(f);
    const exp11: u32 = @intCast((bits >> 52) & 0x7FF);
    if (exp11 == 0) return 0; // 次正规到不了这里（必在界内），防御性归零
    const m: u128 = @as(u128, (1 << 52) | (bits & ((@as(u64, 1) << 52) - 1)));
    const s: i32 = @as(i32, @intCast(exp11)) - 1075; // = (exp11 - 1023) - 52
    if (s >= 64) return 0; // m << s 的低 64 位必为 0 ⇒ INF／NAN（exp11＝2047）自然落到这里
    const low: u64 = if (s <= 0) @truncate(m) else @truncate(m << @intCast(s));
    const wrapped: u64 = if (bits >> 63 == 1) (~low) +% 1 else low;
    return @bitCast(wrapped);
}

/// ★F-24d 第二段：启动期内建类名单（早绑定判定的编译期权威表）——
///   对应 runtime_lib_template.zig initRuntime（:545-556）与
///   ClassMeta.registerExceptionClass（:20065-20346，含其级联的 Closure/WeakReference/WeakMap/Generator/Reflection/Fiber）。
///   判错代价双向安全：漏列 ⇒ 父解析降级为声明点登记（findClass 仍命中内建，行为正确，
///   仅 class_exists 时序与 PHP 差一行）；多列 ⇒ 父必在登记点存在。新增内建类须同步本表。
const STARTUP_BUILTIN_CLASSES = [_][]const u8{
    "stdClass",
    "ArrayIterator", "ArrayObject", "InternalIterator", "IteratorIterator", "CachingIterator",
    "SplFixedArray", "SplStack", "SplQueue",
    "DateTimeInterface", "DateTime", "DateTimeImmutable", "DateTimeZone", "DateInterval", "DatePeriod",
    "Exception", "ReflectionException", "ErrorException", "JsonException",
    "RuntimeException", "LogicException", "BadFunctionCallException", "BadMethodCallException",
    "DomainException", "InvalidArgumentException", "LengthException", "OutOfRangeException",
    "OutOfBoundsException", "OverflowException", "RangeException", "UnderflowException",
    "UnexpectedValueException",
    "Error", "TypeError", "ArgumentCountError", "ValueError", "UnhandledMatchError",
    "ArithmeticError", "DivisionByZeroError",
    "Closure", "WeakReference", "WeakMap", "WeakMapIterator", "Generator", "Fiber",
    "ReflectionAttribute", "ReflectionClass", "ReflectionEnum", "ReflectionClassConstant",
    "ReflectionNamedType", "ReflectionUnionType", "ReflectionIntersectionType",
    "ReflectionMethod", "ReflectionParameter", "ReflectionProperty", "ReflectionFunction",
};

/// 父类可用性判定之一：启动期内建类（PHP 编译期可用 ⇒ 早绑定不被打断，t11/t18 实测）
fn isStartupBuiltinClass(name: []const u8) bool {
    for (STARTUP_BUILTIN_CLASSES) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return true;
    }
    return false;
}

pub const IRGenerator = struct {
    allocator: Allocator,
    /// ★P0：匿名类编号基准——多文件编译时每个文件分配独立段，避免跨文件
    ///   `anonymous_class_0` 重名触发运行期 Cannot redeclare class。
    anon_class_id_base: u32 = 0,
    /// ★P0 include/require 静态闭环：多文件模式才把 include 表达式生成为
    ///   文件单元调用（占位名由合并期改写）。单文件模式无改写阶段 ⇒ 明确报错。
    multi_file_aot: bool = false,
    /// Current IR module being generated
    module: ?*Module,
    /// Current function being generated
    current_function: ?*Function,
    /// Current function's PHP return type name (e.g. "never", "string", null)
    current_php_return_type: ?[]const u8 = null,
    /// Current class being generated (for resolving self/static/parent)
    current_class: ?[]const u8,
    /// 标志：当前正在生成 trait 方法体（self:: 应保留运行时解析）
    is_in_trait: bool = false,
    /// Current basic block being generated
    current_block: ?*BasicBlock,
    /// Symbol table for variable tracking
    symbol_table: *SymbolTable,
    /// Type inferencer for type information
    type_inferencer: *TypeInferencer,
    /// Diagnostic engine for error reporting
    diagnostics: *DiagnosticEngine,
    /// AST nodes array
    nodes: ?[]const Node,
    /// String table for string lookups
    string_table: ?[]const []const u8,
    /// Source code buffer for token text lookup
    source_buffer: ?[]const u8,
    /// Current source location
    current_location: SourceLocation,
    /// Variable to register mapping for current function
    var_registers: std.ArrayListUnmanaged(VarRegisterEntry),
    /// Track by-reference variables (foreach &$v)
    ref_vars: std.ArrayListUnmanaged([]const u8),
    /// 暂存全局引用源名（$ref = &$orig 中的 $orig），供 target 处理使用
    ref_source_name: ?[]const u8,
    /// Track variable usage for unused variable detection
    var_usage: std.ArrayListUnmanaged(VarUsageEntry),
    entry_allocas: std.ArrayListUnmanaged(*Instruction),
    /// Block counter for unique labels
    block_counter: u32,
    /// Loop context stack for break/continue
    loop_stack: std.ArrayListUnmanaged(LoopContext),
    /// Try-catch context stack
    try_stack: std.ArrayListUnmanaged(TryContext),
    /// Finally context stack (tracks active finally blocks for throw/return redirection)
    finally_stack: std.ArrayListUnmanaged(FinallyContext),
    /// 常量缓存：class_name::const_name -> ConstantValue
    constant_cache: std.StringHashMapUnmanaged(TypeDef.ConstantValue),
    /// 全局变量集合（在函数中通过 global 声明的变量）
    global_vars: std.StringHashMapUnmanaged(void),
    /// ★AOT-CODEGEN-017 二期 B：本函数内 `global $x` 绑定已被 unset 解除的变量集合。
    ///   PHP 语义：`global $x; unset($x)` 只解除当前作用域的引用绑定，全局槽保留；
    ///   此后本函数对 `$x` 的读（无局部槽）= 未定义 ⇒ null，写 ⇒ 新建局部变量，isset ⇒ false。
    ///   编译期流不敏感：分支内 unset 同样标记（与 global_vars 同为保守近似）。
    ///   `global $x` 重新声明 ⇒ 重新绑定（移出集合）；函数出口清空。
    unbound_global_vars: std.StringHashMapUnmanaged(void),
    /// 静态变量集合（在函数中通过 static 声明的变量）
    static_vars: std.StringHashMapUnmanaged(void),
    /// ★015-续：最近一次赋值为 null（或 unset）的变量集合。
    ///   仅作「缺失根建链」写回路径的接管判据；漏标/误标只影响走哪条写回路径
    ///   （RMW 对非 null 值同样正确），不改变语义。
    maybe_null_vars: std.StringHashMapUnmanaged(void),
    /// ★015-续3：最近一次赋值是字符串字面量的变量集合。
    ///   仅作「字符串偏移 ++/-- / 复合赋值」类型卫兵的插入判据（PHP 8.5.8 抛 Error）；
    ///   漏标只退回现状（无 Error），不产生新错误。
    maybe_string_vars: std.StringHashMapUnmanaged(void),
    /// ★告警语义：最近一次赋值为数字/true 字面量的变量集合。
    ///   用于在 `++/--/复合赋值` 读操作数之前直接抛 Write-Error（PHP 不产生读告警）。
    maybe_num_vars: std.StringHashMapUnmanaged(void),
    /// 当前函数是否有 this 参数（用于方法）
    current_has_this_param: bool = false,
    /// 引用参数集合（参数名 -> void）
    reference_params: std.StringHashMapUnmanaged(void),
    /// 预扫描阶段收集的函数签名引用参数信息（函数名 -> 引用参数索引列表）。
    /// 这是 symbol_table 的稳定替代（symbol_table.functions 存储 getPtr 返回的指针，
    /// 在 HashMap 扩容时会失效），用于在调用方查询被调用方的引用参数。
    function_ref_params: std.StringHashMapUnmanaged([]const u32),

    // ✅ 命名空间支持
    /// 当前命名空间（如 "App\\Utils"）
    current_namespace: ?[]const u8 = null,
    /// 命名空间别名表：别名 -> 完整类名（use App\Service as S）
    namespace_aliases: std.StringHashMapUnmanaged([]const u8),
    /// 命名空间导入表：短名 -> 完整类名（use App\Service）
    namespace_imports: std.StringHashMapUnmanaged([]const u8),
    /// ★P0：函数导入表：短名/别名 -> 完整函数名（use function Foo\bar）
    namespace_function_imports: std.StringHashMapUnmanaged([]const u8),
    /// Trait 方法映射：trait_name::method_name -> 方法实现
    trait_methods: std.StringHashMapUnmanaged(*Function),
    /// Goto 标签映射：label_name -> BasicBlock
    goto_labels: std.StringHashMapUnmanaged(*BasicBlock),
    /// 待处理的 goto 跳转：{当前块, 目标标签名}（用于前向引用）
    pending_gotos: std.ArrayListUnmanaged(PendingGoto),
    /// ★F-24d 第二段：声明节点 → 其 TypeDef（pass 1 记录，pass 2/指令发射查用）
    decl_typedef_map: std.AutoHashMapUnmanaged(Node.Index, *TypeDef),
    /// ★F-24d 第二段：当前 generate*Decl 刚产出的 typedef（generateTypeDeclStatement 交接用）
    last_decl_typedef: ?*TypeDef = null,

    const PendingGoto = struct {
        from_block: *BasicBlock,
        label_name: []const u8,
    };

    /// by-ref 实参写回登记（原 generateFunctionCall 局部；Q3 提升到容器级供 emitTempVarRef 复用）
    const RefWriteback = struct {
        var_name: []const u8,
        temp_reg: Register,
        // 数组元素写回信息：当参数是 $arr[$key] 时使用
        array_base: ?[]const u8 = null,
        array_key: ?Register = null,
        // 对象属性写回信息：当参数是 $obj->prop 时使用
        prop_obj: ?Register = null,
        prop_name: ?[]const u8 = null,
    };

    /// ★Q3：纯变量的 Ref 化（temp 单元 + ref_writebacks 登记，调用方负责调用后写回）。
    ///   引用形参直传其指针（不二次 make_ref）；全局/顶层静默读当前值（F-146-c）；
    ///   未声明变量静默 null 起（批十五 by-ref 语境 vivify 口径）。从 generateFunctionCall 的
    ///   引用参数形制抽出，供 `$f($v)` 变量调用面与命名通道 by-ref 面复用（DRY）。
    /// ★P2-3：`undef_to_missing=true`（仅变量调用面 :8520）：未定义实参 ⇒ temp 填 missing +
    ///   FIFO 注名（运行时按被调签名分流：by-value 告警+null、by-ref 静默 vivify）。
    ///   main/顶层面经 `php_q4_undef_temp`（全局表存在性运行时判别）；
    ///   函数内编译期确知未声明 ⇒ `const_missing` + `php_q4_undef_note` 直注。
    fn emitTempVarRef(self: *Self, var_name: []const u8, ref_writebacks: *std.ArrayListUnmanaged(RefWriteback), undef_to_missing: bool) !Register {
        // 变量本身是引用形参 ⇒ 直传其指针
        if (self.reference_params.contains(var_name)) {
            if (self.getVarRegister(var_name)) |var_reg| return var_reg;
        }
        const func = self.current_function orelse return error.NoCurrentFunction;
        const alloca_type = Type{ .php_value = {} };
        const type_ptr = try self.allocator.create(Type);
        type_ptr.* = alloca_type;
        const ptr_type = Type{ .ptr = type_ptr };
        const temp_reg = func.newRegister(ptr_type);
        const alloca_inst = try self.allocator.create(Instruction);
        alloca_inst.* = .{
            .result = temp_reg,
            .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
            .location = self.current_location,
        };
        try self.entry_allocas.append(self.allocator, alloca_inst);
        const is_global_wb = self.global_vars.contains(var_name) or std.mem.eql(u8, func.name, "__main__");
        if (is_global_wb) {
            if (undef_to_missing) {
                // main/全局：运行时查存在性（存在 ⇒ 现值；不存在 ⇒ missing + 注名）
                const name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(var_name) }, .php_value);
                const note_args = try self.allocator.alloc(Register, 1);
                note_args[0] = name_reg;
                const temp_val = try self.emitWithResult(.{ .call = .{ .func_name = "php_q4_undef_temp", .args = note_args, .return_type = .php_value } }, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = temp_val } }, null);
            } else {
                const current_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = current_val } }, null);
            }
        } else if (self.getVarRegister(var_name)) |var_reg| {
            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = var_reg } }, null);
        } else {
            if (undef_to_missing) {
                // 函数内编译期确知未声明 ⇒ missing + 注名（名字 intern 静态存活）
                const miss_val = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = miss_val } }, null);
                const name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(var_name) }, .php_value);
                const note_args = try self.allocator.alloc(Register, 1);
                note_args[0] = name_reg;
                _ = try self.emitWithResult(.{ .call = .{ .func_name = "php_q4_undef_note", .args = note_args, .return_type = .php_value } }, .php_value);
            } else {
                const null_val = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = null_val } }, null);
            }
        }
        const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
        try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
        return ref_reg;
    }

    /// ★Q3：纯变量写回（emitTempVarRef 登记的配套；数组/属性形不在此列）。
    ///   供两条早退支路复用：变量调用 `call_indirect`（:8936 区）与命名数组通道早退。
    /// ★P2-3：missing（未定义变量 by-value 吸收）⇒ 跳过写回（不 vivify）——条件块分流。
    fn emitPlainVarWritebacks(self: *Self, ref_writebacks: []const RefWriteback) !void {
        for (ref_writebacks) |wb| {
            const wb_is_global = self.global_vars.contains(wb.var_name) or
                (if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false);
            const new_val = try self.emitWithResult(.{ .load = .{ .ptr = wb.temp_reg, .type_ = .php_value, .no_deref = wb_is_global } }, .php_value);
            // missing 守卫：missing ⇒ 跳过；否则写回——条件块分流。
            // 形状取「无 else 的 if」（then=do, else=cont，do br cont ⇒ else 即 merge）：
            // 与 generateIfStmt 无 else 分支同构，nlk 边界算法的已验证路径；
            // 三块（含空 skip）会被 optimizer 合并成 else 物理先于 then 的两块形，越出其支持面。
            const is_miss_args = try self.allocator.alloc(Register, 1);
            is_miss_args[0] = new_val;
            const is_miss = try self.emitWithResult(.{ .call = .{ .func_name = "php_q4_is_missing", .args = is_miss_args, .return_type = .bool } }, .bool);
            const can_write = try self.emitWithResult(.{ .not = .{ .operand = is_miss } }, .bool);
            const do_block = try self.createBlock("wb_do");
            const cont_block = try self.createBlock("wb_cont");
            self.setTerminator(.{ .cond_br = .{ .cond = can_write, .then_block = do_block, .else_block = cont_block } });
            self.setCurrentBlock(do_block);
            try self.emitRefWritebackTarget(wb.var_name, new_val);
            self.setTerminator(.{ .br = cont_block });
            self.setCurrentBlock(cont_block);
        }
    }

    const Self = @This();

    /// Context for loop statements (for break/continue)
    pub const LoopContext = struct {
        /// Block to jump to on break
        break_block: *BasicBlock,
        /// Block to jump to on continue
        continue_block: *BasicBlock,
    };

    /// Context for try-catch statements
    pub const TryContext = struct {
        /// Catch block
        catch_block: *BasicBlock,
        /// Finally block (if any)
        finally_block: ?*BasicBlock,
    };

    /// Context for finally blocks (independent of exception handler stack)
    pub const FinallyContext = struct {
        /// Finally clause node index (for code duplication)
        finally_clause: Node.Index,
        /// F-211：push 时的循环栈深度。break/continue 只有跳出「包含该 finally 的循环」
        /// （目标循环下标 < loop_depth）时才需要先执行 finally 体。
        loop_depth: usize = 0,
    };

    /// Initialize a new IR generator
    pub fn init(
        allocator: Allocator,
        symbol_table: *SymbolTable,
        type_inferencer: *TypeInferencer,
        diagnostics: *DiagnosticEngine,
    ) Self {
        return .{
            .allocator = allocator,
            .module = null,
            .current_function = null,
            .current_php_return_type = null,
            .current_class = null,
            .current_block = null,
            .symbol_table = symbol_table,
            .type_inferencer = type_inferencer,
            .diagnostics = diagnostics,
            .nodes = null,
            .string_table = null,
            .source_buffer = null,
            .current_location = .{},
            .var_registers = .empty,
            .ref_vars = .empty,
            .ref_source_name = null,
            .var_usage = .empty,
            .entry_allocas = .empty,
            .block_counter = 0,
            .loop_stack = .empty,
            .try_stack = .empty,
            .finally_stack = .empty,
            .constant_cache = .{},
            .global_vars = .{},
            .unbound_global_vars = .{},
            .static_vars = .{},
            .maybe_null_vars = .{},
            .maybe_string_vars = .{},
            .maybe_num_vars = .{},
            .reference_params = .{},
            .function_ref_params = .{},
            .namespace_aliases = .{},
            .namespace_imports = .{},
            .namespace_function_imports = .{},
            .trait_methods = .{},
            .goto_labels = .{},
            .pending_gotos = .empty,
            .decl_typedef_map = .{},
            .last_decl_typedef = null,
        };
    }

    /// Deinitialize and free resources
    // ArrayList辅助函数
    fn getVarRegister(self: *Self, name: []const u8) ?Register {
        for (self.var_registers.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.register;
        }
        return null;
    }

    fn putVarRegister(self: *Self, name: []const u8, reg: Register) !void {
        // 检查是否已存在，更新
        for (self.var_registers.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                entry.register = reg;
                return;
            }
        }
        // 不存在，添加
        try self.var_registers.append(self.allocator, .{ .name = name, .register = reg });
    }

    fn removeVarRegister(self: *Self, name: []const u8) void {
        for (self.var_registers.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.name, name)) {
                _ = self.var_registers.swapRemove(i);
                return;
            }
        }
    }

    fn isRefVar(self: *Self, name: []const u8) bool {
        for (self.ref_vars.items) |ref_name| {
            if (std.mem.eql(u8, ref_name, name)) return true;
        }
        return false;
    }

    /// ★015-续：标记「该变量最近一次赋值结果为 null / 已 unset」。
    fn markMaybeNullVar(self: *Self, name: []const u8) void {
        self.maybe_null_vars.put(self.allocator, name, {}) catch {};
    }

    /// ★015-续：清除 null 标记（变量被赋非 null 值 / 已建链为数组）。
    fn clearMaybeNullVar(self: *Self, name: []const u8) void {
        _ = self.maybe_null_vars.remove(name);
    }

    /// ★015-续3：标记「该变量最近一次赋值是字符串字面量」。
    fn markMaybeStringVar(self: *Self, name: []const u8) void {
        self.maybe_string_vars.put(self.allocator, name, {}) catch {};
    }

    /// ★015-续3：清除字符串标记（变量被赋非字符串值）。
    fn clearMaybeStringVar(self: *Self, name: []const u8) void {
        _ = self.maybe_string_vars.remove(name);
    }

    /// ★告警语义：标记「该变量最近一次赋值为数字/true 字面量」。
    fn markMaybeNumVar(self: *Self, name: []const u8) void {
        self.maybe_num_vars.put(self.allocator, name, {}) catch {};
    }

    /// ★告警语义：清除数字标记（变量被赋其他值）。
    fn clearMaybeNumVar(self: *Self, name: []const u8) void {
        _ = self.maybe_num_vars.remove(name);
    }

    /// ★告警语义：本函数此前从未定义的普通变量根（与 015 接管判据一致）。
    fn isNeverDefinedLocalRoot(self: *Self, name: []const u8) bool {
        const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
        if (self.global_vars.contains(name)) return false;
        if (is_main) return true;
        if (self.lookupVarRegister(name) != null) return false;
        if (self.isRefVar(name)) return false;
        if (self.static_vars.contains(name)) return false;
        if (self.reference_params.contains(name)) return false;
        return true;
    }

    /// ★告警语义：`++/--/复合赋值` 的操作数读。
    ///   根为 null/false 标记（或本函数从未定义）的 `$x[k]` ⇒ 用 PHP 读口径
    ///   `Undefined array key "k"`（替代 `Trying to access array offset on null`）。
    fn generateIncReadOperand(self: *Self, expr_idx: Node.Index) !Register {
        const node = self.getNode(expr_idx) orelse return self.generateExpression(expr_idx);
        if (node.tag == .array_access) {
            const access = node.data.array_access;
            if (access.index) |idx| {
                if (self.getNode(access.target)) |base_node| {
                    if (base_node.tag == .variable) {
                        const name = self.getString(base_node.data.variable.name);
                        const special = !std.mem.eql(u8, name, "$GLOBALS") and
                            !std.mem.eql(u8, name, "$this") and
                            (self.maybe_null_vars.contains(name) or self.isNeverDefinedLocalRoot(name));
                        if (special) {
                            const root_reg = try self.generateExpression(access.target);
                            const key_reg = try self.generateExpression(idx);
                            const args = try self.allocator.alloc(Register, 2);
                            args[0] = root_reg;
                            args[1] = key_reg;
                            return self.emitWithResult(.{ .call = .{
                                .func_name = "php_array_read_for_inc",
                                .args = args,
                                .return_type = .php_value,
                            } }, .php_value);
                        }
                    }
                }
            }
        }
        return self.generateExpression(expr_idx);
    }

    /// ★告警语义：已知「数字/true 字面量根」的数组元素 `++/--/复合赋值` ⇒ 读前直接抛
    ///   Error("Cannot use a scalar value as an array")，避免 PHP 不存在的
    ///   「Trying to access array offset on int」读告警。
    fn emitScalarNumRootOpGuard(self: *Self, expr_idx: Node.Index) !void {
        const node = self.getNode(expr_idx) orelse return;
        if (node.tag != .array_access) return;
        var probe = node;
        var root_idx: Node.Index = 0;
        var root_name: []const u8 = "";
        while (true) {
            if (probe.tag != .array_access) return;
            const t_idx = probe.data.array_access.target;
            const t = self.getNode(t_idx) orelse return;
            if (t.tag == .variable) {
                root_idx = t_idx;
                root_name = self.getString(t.data.variable.name);
                break;
            }
            if (t.tag != .array_access) return;
            probe = t;
        }
        if (root_name.len == 0) return;
        if (std.mem.eql(u8, root_name, "$GLOBALS") or std.mem.eql(u8, root_name, "$this")) return;
        if (!self.maybe_num_vars.contains(root_name)) return;
        // 跨函数同名标记不可信：本函数从未定义的根不接管（避免误抛）。
        if (self.isNeverDefinedLocalRoot(root_name)) return;
        const root_reg = try self.generateExpression(root_idx);
        const args = try self.allocator.alloc(Register, 1);
        args[0] = root_reg;
        _ = try self.emitWithResult(.{ .call = .{
            .func_name = "php_scalar_array_op_error",
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// ★015-续3：字符串根偏移写的类型卫兵（`++/--` 或复合赋值）。
    ///   仅当链根为普通变量且编译期标记为「最近赋值是字符串字面量」时插入；
    ///   运行期若根确为字符串 ⇒ 抛 PHP 同款 Error（异常路由由 .call 发射自动处理）。
    ///   `is_op=false` ⇒ `Cannot increment/decrement string offsets`；
    ///   `is_op=true`  ⇒ `Cannot use assign-op operators with string offsets`。
    fn emitStringOffsetRootGuard(self: *Self, target_node: *const Node, is_op: bool) !void {
        if (target_node.tag != .array_access) return;
        var root_idx: Node.Index = 0;
        var root_name: []const u8 = "";
        {
            var probe = target_node;
            while (true) {
                if (probe.tag != .array_access) return;
                const t_idx = probe.data.array_access.target;
                const t = self.getNode(t_idx) orelse return;
                if (t.tag == .variable) {
                    root_idx = t_idx;
                    root_name = self.getString(t.data.variable.name);
                    break;
                }
                if (t.tag != .array_access) return;
                probe = t;
            }
        }
        if (root_name.len == 0) return;
        if (std.mem.eql(u8, root_name, "$GLOBALS") or std.mem.eql(u8, root_name, "$this")) return;
        if (!self.maybe_string_vars.contains(root_name)) return;
        // 跨函数同名标记不可信：本函数从未定义的根不接管（避免重复告警/误判）。
        if (self.isNeverDefinedLocalRoot(root_name)) return;

        const root_val = try self.generateExpression(root_idx);
        const args = try self.allocator.alloc(Register, 1);
        args[0] = root_val;
        _ = try self.emitWithResult(.{ .call = .{
            .func_name = if (is_op) "php_string_offset_op_guard" else "php_string_offset_inc_guard",
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    fn putRefVar(self: *Self, name: []const u8) !void {
        if (!self.isRefVar(name)) {
            try self.ref_vars.append(self.allocator, name);
        }
    }

    fn getVarUsage(self: *Self, name: []const u8) ?*VarUsageEntry {
        for (self.var_usage.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    fn putVarUsage(self: *Self, name: []const u8, is_used: bool, location: SourceLocation) !void {
        if (self.getVarUsage(name)) |entry| {
            entry.is_used = is_used;
            entry.location = location;
        } else {
            try self.var_usage.append(self.allocator, .{ .name = name, .is_used = is_used, .location = location });
        }
    }

    pub fn deinit(self: *Self) void {
        self.var_registers.deinit(self.allocator);
        self.ref_vars.deinit(self.allocator);
        self.var_usage.deinit(self.allocator);
        self.entry_allocas.deinit(self.allocator);
        self.loop_stack.deinit(self.allocator);
        self.try_stack.deinit(self.allocator);
        self.finally_stack.deinit(self.allocator);
        self.reference_params.deinit(self.allocator);

        // 释放 function_ref_params 中的 key（dup 的函数名）和 value（分配的 u32 slice）
        var fref_it = self.function_ref_params.iterator();
        while (fref_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.function_ref_params.deinit(self.allocator);

        // 释放constant_cache的key
        var it = self.constant_cache.keyIterator();
        while (it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.constant_cache.deinit(self.allocator);

        self.global_vars.deinit(self.allocator);
        self.unbound_global_vars.deinit(self.allocator);
        self.maybe_null_vars.deinit(self.allocator);
        self.maybe_string_vars.deinit(self.allocator);
        self.maybe_num_vars.deinit(self.allocator);
        self.decl_typedef_map.deinit(self.allocator);
    }

    fn flushEntryAllocas(self: *Self, entry_block: *BasicBlock) !void {
        if (self.entry_allocas.items.len == 0) return;

        var new_insts: std.ArrayListUnmanaged(*Instruction) = .empty;
        try new_insts.appendSlice(self.allocator, self.entry_allocas.items);
        try new_insts.appendSlice(self.allocator, entry_block.instructions.items);

        entry_block.instructions.deinit(self.allocator);
        entry_block.instructions = new_insts;

        self.entry_allocas.clearRetainingCapacity();
    }

    /// 闭包/箭头函数进入独立函数作用域时需要隔离的函数级状态快照。
    /// ★P0：此前只隔离了 var_registers/try_stack 等，entry_allocas 未隔离 ⇒
    ///   闭包参数与局部变量的 alloca 被追加进父函数入口块，寄存器编号与父函数
    ///   临时量冲突后被声明成 *Value，生成码出现 `expected '*Value', found 'Value'`。
    const NestedFunctionScope = struct {
        entry_allocas: std.ArrayListUnmanaged(*Instruction),
        var_usage: std.ArrayListUnmanaged(VarUsageEntry),
        ref_vars: std.ArrayListUnmanaged([]const u8),
        ref_source_name: ?[]const u8,
        reference_params: std.StringHashMapUnmanaged(void),
        static_vars: std.StringHashMapUnmanaged(void),
        goto_labels: std.StringHashMapUnmanaged(*BasicBlock),
        pending_gotos: std.ArrayListUnmanaged(PendingGoto),
        loop_stack: std.ArrayListUnmanaged(LoopContext),
        maybe_null_vars: std.StringHashMapUnmanaged(void),
        maybe_string_vars: std.StringHashMapUnmanaged(void),
        maybe_num_vars: std.StringHashMapUnmanaged(void),
    };

    /// 进入闭包/箭头函数的独立作用域：保存父作用域状态并清空函数级容器。
    fn enterNestedFunctionScope(self: *Self) NestedFunctionScope {
        const snap = NestedFunctionScope{
            .entry_allocas = self.entry_allocas,
            .var_usage = self.var_usage,
            .ref_vars = self.ref_vars,
            .ref_source_name = self.ref_source_name,
            .reference_params = self.reference_params,
            .static_vars = self.static_vars,
            .goto_labels = self.goto_labels,
            .pending_gotos = self.pending_gotos,
            .loop_stack = self.loop_stack,
            .maybe_null_vars = self.maybe_null_vars,
            .maybe_string_vars = self.maybe_string_vars,
            .maybe_num_vars = self.maybe_num_vars,
        };

        self.entry_allocas = .empty;
        self.var_usage = .empty;
        self.ref_vars = .empty;
        self.ref_source_name = null;
        self.reference_params = .{};
        self.static_vars = .{};
        self.goto_labels = .{};
        self.pending_gotos = .empty;
        self.loop_stack = .empty;
        self.maybe_null_vars = .{};
        self.maybe_string_vars = .{};
        self.maybe_num_vars = .{};
        return snap;
    }

    /// 退出闭包/箭头函数作用域：先把本函数 alloca 回填入口块、登记 global 列表，
    /// 再释放临时容器并恢复父作用域状态。
    fn exitNestedFunctionScope(
        self: *Self,
        snap: NestedFunctionScope,
        func: *Function,
        entry_block: *BasicBlock,
    ) !void {
        try self.flushEntryAllocas(entry_block);

        var global_it = self.global_vars.keyIterator();
        while (global_it.next()) |name| {
            try func.global_vars.append(self.allocator, name.*);
        }

        self.entry_allocas.deinit(self.allocator);
        self.var_usage.deinit(self.allocator);
        self.ref_vars.deinit(self.allocator);
        self.reference_params.deinit(self.allocator);
        self.static_vars.deinit(self.allocator);
        self.goto_labels.deinit(self.allocator);
        self.pending_gotos.deinit(self.allocator);
        self.loop_stack.deinit(self.allocator);
        self.maybe_null_vars.deinit(self.allocator);
        self.maybe_string_vars.deinit(self.allocator);
        self.maybe_num_vars.deinit(self.allocator);

        self.entry_allocas = snap.entry_allocas;
        self.var_usage = snap.var_usage;
        self.ref_vars = snap.ref_vars;
        self.ref_source_name = snap.ref_source_name;
        self.reference_params = snap.reference_params;
        self.static_vars = snap.static_vars;
        self.goto_labels = snap.goto_labels;
        self.pending_gotos = snap.pending_gotos;
        self.loop_stack = snap.loop_stack;
        self.maybe_null_vars = snap.maybe_null_vars;
        self.maybe_string_vars = snap.maybe_string_vars;
        self.maybe_num_vars = snap.maybe_num_vars;
    }

    /// Generate IR module from AST (assumes root node at index 0)
    pub fn generate(
        self: *Self,
        nodes: []const Node,
        string_table: []const []const u8,
        source_buffer: []const u8,
        module_name: []const u8,
        source_file: []const u8,
    ) !*Module {
        return self.generateFromRoot(nodes, string_table, source_buffer, 0, module_name, source_file);
    }

    /// Generate IR module from AST with explicit root node index
    pub fn generateFromRoot(
        self: *Self,
        nodes: []const Node,
        string_table: []const []const u8,
        source_buffer: []const u8,
        root_index: u32,
        module_name: []const u8,
        source_file: []const u8,
    ) !*Module {
        self.nodes = nodes;
        self.string_table = string_table;
        self.source_buffer = source_buffer;

        // 预注册超全局变量，避免undefined warning
        const superglobal_names = [_][]const u8{ "$_GET", "$_POST", "$_REQUEST", "$_COOKIE", "$_SESSION", "$_SERVER", "$_ENV", "$_FILES", "$GLOBALS" };
        for (superglobal_names) |name| {
            try self.global_vars.put(self.allocator, name, {});
        }

        // Create module
        const module = try self.allocator.create(Module);
        module.* = Module.init(self.allocator, module_name, source_file);
        module.next_anon_class_id = self.anon_class_id_base;
        self.module = module;

        // Copy string table from Parser to Module
        // This ensures that StringId from AST nodes matches StringId in IR Module
        // 必须 dupe，因为 Module.deinit 会释放 string_table 条目，
        // 而原始 string_table 由 compiler.deinit 单独释放
        for (string_table) |str| {
            const duped = try self.allocator.dupe(u8, str);
            try module.string_table.append(self.allocator, duped);
        }

        // Process root node at the specified index
        if (root_index < nodes.len and nodes[root_index].tag == .root) {
            const root_data = nodes[root_index].data.root;

            // 预扫描：先将所有顶层函数声明注册到 symbol_table，
            // 以便后处理函数体时能通过 symbol_table 查到前向引用的函数签名（包括 is_reference 标记）
            try self.preRegisterFunctions(root_data.stmts);

            // Separate function declarations from top-level statements
            var top_level_stmts = std.ArrayListUnmanaged(Node.Index).empty;
            defer top_level_stmts.deinit(self.allocator);

            for (root_data.stmts) |stmt_idx| {
                const stmt_node = self.getNode(stmt_idx) orelse continue;

                if (stmt_node.tag == .namespace_stmt) {
                    // 大括号命名空间：设置 current_namespace，展开 body 中的声明
                    const ns_data = stmt_node.data.namespace_stmt;
                    const ns_name = self.getString(ns_data.name);
                    const prev_ns = self.current_namespace;
                    if (ns_name.len == 0) {
                        self.current_namespace = null;
                    } else {
                        self.current_namespace = ns_name;
                    }
                    // 处理无 body 的命名空间（namespace Foo;）：仅设置 current_namespace
                    if (ns_data.body) |body_idx| {
                        const body_node = self.getNode(body_idx) orelse continue;
                        if (body_node.tag == .block) {
                            const block_data = body_node.data.block;
                            for (block_data.stmts) |inner_idx| {
                                const inner_node = self.getNode(inner_idx) orelse continue;
                                if (inner_node.tag == .function_decl or inner_node.tag == .use_stmt) {
                                    try self.generateStatement(inner_idx);
                                } else if (inner_node.tag == .class_decl or inner_node.tag == .interface_decl or
                                    inner_node.tag == .trait_decl or inner_node.tag == .enum_decl)
                                {
                                    // ★F-24d 第二段：pass 1 编译期建表；节点同时保留进 __main__ 语句流，
                                    // pass 2 按 early_bind 判定结果在语句位补发射登记指令（时序对齐 PHP）
                                    try self.generateStatement(inner_idx);
                                    try top_level_stmts.append(self.allocator, inner_idx);
                                } else {
                                    try top_level_stmts.append(self.allocator, inner_idx);
                                }
                            }
                        }
                        self.current_namespace = prev_ns;
                    } else {
                        // AOT-CODEGEN-010 §8 #5：无 body（namespace Foo;）作用于文件其余部分 ——
                        // 保持 current_namespace 不恢复，并把节点本身按源顺序追加进 __main__ 语句流，
                        // 使 __NAMESPACE__ 魔术常量（含多段无括号 namespace）在生成期取到正确名字。
                        // 原先设完立即恢复 ⇒ __NAMESPACE__ 恒为空串（d5a 红）。
                        try top_level_stmts.append(self.allocator, stmt_idx);
                    }
                } else if (stmt_node.tag == .function_decl or stmt_node.tag == .use_stmt) {
                    // Process declarations and use statements directly
                    try self.generateStatement(stmt_idx);
                } else if (stmt_node.tag == .class_decl or stmt_node.tag == .interface_decl or
                    stmt_node.tag == .trait_decl or stmt_node.tag == .enum_decl)
                {
                    // ★F-24d 第二段：pass 1 编译期建表；节点同时保留进 __main__ 语句流（同上）
                    try self.generateStatement(stmt_idx);
                    try top_level_stmts.append(self.allocator, stmt_idx);
                } else {
                    // Collect top-level statements for __main__
                    try top_level_stmts.append(self.allocator, stmt_idx);
                }
            }

            // ★F-24d 第二段：全部 typedef 就绪后一次性判定早绑定集合（ Zend 编译期绑定规则）
            self.computeEarlyBindFlags();

            // Create __main__ function for top-level statements if any
            if (top_level_stmts.items.len > 0) {
                try self.generateMainFunction(top_level_stmts.items);
            }
        } else {
            // Root node not found or invalid tag
        }

        return module;
    }

    /// Generate the __main__ function for top-level statements
    fn generateMainFunction(self: *Self, stmts: []const Node.Index) !void {
        // Create __main__ function
        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, "__main__");
        func.is_exported = true;
        func.location = self.current_location;

        // Add to module
        if (self.module) |module| {
            try module.addFunction(func);
        }

        const prev_function = self.current_function;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_var_usage = self.var_usage;
        const prev_entry_allocas = self.entry_allocas;
        const prev_ref_vars = self.ref_vars;
        const prev_ref_source_name = self.ref_source_name;
        const prev_reference_params = self.reference_params;

        self.current_function = func;
        self.current_block = null;
        self.var_registers = .empty;
        self.var_usage = .empty;
        self.ref_vars = .empty; // 新建引用变量集合
        self.ref_source_name = null;
        self.reference_params = .{}; // 新建引用参数集合
        self.entry_allocas = .empty;
        self.block_counter = 0;

        // Create entry block
        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        // Generate all top-level statements（§8 #3：语句层后向 goto 降级，见
        // generateStatementListGotoAware——顶层与 generateBlock 共用同一配对机制）
        try self.generateStatementListGotoAware(stmts);

        // Add implicit return if not terminated
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .ret = null });
        }

        try self.flushEntryAllocas(entry);

        self.var_registers.deinit(self.allocator);
        self.var_usage.deinit(self.allocator);
        self.entry_allocas.deinit(self.allocator);
        self.ref_vars.deinit(self.allocator);
        self.reference_params.deinit(self.allocator);
        self.var_registers = prev_var_registers;
        self.var_usage = prev_var_usage;
        self.entry_allocas = prev_entry_allocas;
        self.ref_vars = prev_ref_vars;
        self.ref_source_name = prev_ref_source_name;
        self.reference_params = prev_reference_params;
        self.current_function = prev_function;
        self.current_block = prev_block;
    }

    // ========================================================================
    // Core IR Generation Helpers
    // ========================================================================

    /// Get a node by index
    fn getNode(self: *const Self, index: Node.Index) ?*const Node {
        if (self.nodes) |nodes| {
            if (index < nodes.len) {
                return &nodes[index];
            }
        }
        return null;
    }

    /// Get a string from the string table
    fn getString(self: *const Self, id: Node.StringId) []const u8 {
        if (self.string_table) |table| {
            if (id < table.len) {
                return table[id];
            }
        }
        return "";
    }

    /// Create a new basic block with a unique label
    fn createBlock(self: *Self, prefix: []const u8) !*BasicBlock {
        const func = self.current_function orelse return error.NoCurrentFunction;
        var buf: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{s}_{d}", .{ prefix, self.block_counter }) catch prefix;
        self.block_counter += 1;

        const block = try func.createBlock(label);

        // 设置异常处理器
        if (self.try_stack.items.len > 0) {
            const context = self.try_stack.items[self.try_stack.items.len - 1];
            block.exception_handler = context.catch_block;
        }

        return block;
    }

    /// Set the current block
    fn setCurrentBlock(self: *Self, block: *BasicBlock) void {
        self.current_block = block;
    }

    /// Allocate a new SSA register
    fn newRegister(self: *Self, type_: Type) !Register {
        const func = self.current_function orelse return error.NoCurrentFunction;
        return func.newRegister(type_);
    }

    /// Emit an instruction to the current block
    fn emit(self: *Self, op: Instruction.Op, result_type: ?Type) !?Register {
        const block = self.current_block orelse {
            std.debug.print("\n=== NoCurrentBlock Error ===\n", .{});
            std.debug.print("Operation: {s}\n", .{@tagName(op)});
            std.debug.print("Current function: {s}\n", .{if (self.current_function) |f| f.name else "none"});
            std.debug.print("Last location: {any}\n", .{self.current_location});
            return error.NoCurrentBlock;
        };

        const result = if (result_type) |t| try self.newRegister(t) else null;

        const inst = try self.allocator.create(Instruction);
        inst.* = .{
            .result = result,
            .op = op,
            .location = self.current_location,
        };
        try block.appendInstruction(inst);

        return result;
    }

    /// Emit an instruction and return the result register (asserts result exists)
    fn emitWithResult(self: *Self, op: Instruction.Op, result_type: Type) !Register {
        const result = try self.emit(op, result_type);
        return result orelse error.ExpectedResult;
    }

    /// Set the terminator for the current block
    fn setTerminator(self: *Self, term: Terminator) void {
        if (self.current_block) |block| {
            if (!block.isTerminated()) {
                block.setTerminator(term);
            }
        }
    }

    /// Check if current block is terminated
    fn isBlockTerminated(self: *const Self) bool {
        if (self.current_block) |block| {
            return block.isTerminated();
        }
        return true;
    }

    /// Update source location from a token
    fn updateLocation(self: *Self, token: Token) void {
        const loc = self.diagnostics.getLocation(token.loc.start);
        self.current_location = .{
            .file = if (self.module) |m| m.source_file else "<unknown>",
            .line = loc.line,
            .column = loc.column,
        };
    }

    /// Get or create a register for a variable
    fn getOrCreateVarRegister(self: *Self, name: []const u8, type_: Type) !Register {
        if (self.getVarRegister(name)) |reg| {
            return reg;
        }

        // Allocate stack space for the variable
        // 统一使用 php_value 类型，避免类型不匹配
        _ = type_; // 忽略传入的类型
        const alloca_type = Type{ .php_value = {} };

        // 必须在堆上分配Type，因为指针需要在函数返回后仍然有效
        const type_ptr = try self.allocator.create(Type);
        type_ptr.* = alloca_type;
        const ptr_type = Type{ .ptr = type_ptr };

        // Always create alloca in the entry block to ensure dominance
        const func = self.current_function orelse return error.NoCurrentFunction;

        const result = func.newRegister(ptr_type);

        // 检查变量是否是引用变量，如果是则设置 no_optimize 防止 mem2reg 优化
        const is_ref_var = self.isRefVar(name);

        const inst = try self.allocator.create(Instruction);
        inst.* = .{
            .result = result,
            .op = .{
                .alloca = .{
                    .type_ = alloca_type,
                    .count = 1,
                    .var_name = name,
                    .no_optimize = is_ref_var, // 引用变量禁止优化
                },
            },
            .location = self.current_location,
        };

        // Prepend to entry block to ensure it's before any potential use
        try self.entry_allocas.append(self.allocator, inst);

        // 记录变量名到 Function（在优化后仍可用）
        try func.var_names.put(func.allocator, result.id, name);

        try self.putVarRegister(name, result);
        // Mark variable as defined but not used yet, store definition location
        try self.putVarUsage(name, false, self.current_location);
        return result;
    }

    /// Generate IR for variable access
    fn generateVariable(self: *Self, node: *const Node) !Register {
        const var_name = self.getString(node.data.variable.name);

        // Mark variable as used
        if (self.getVarUsage(var_name)) |usage_info| {
            try self.putVarUsage(var_name, true, usage_info.location);
        }

        // 检查是否是全局变量（通过 global 声明或在 __main__ 中赋值过）
        // 在 __main__ 中赋值的变量会同时 global_set + store 到 alloca
        // 读取时应使用 global_get 而非 load，
        // 否则 mem2reg 会用初始值替换 load，导致循环条件被错误折叠
        // ★017-B：`global $x; unset($x)` 后绑定已解除 —— 不得再读全局槽（全局仍保留旧值）。
        //   有局部槽（unset 后重新赋值建出）⇒ 读局部；无局部槽 ⇒ 按未定义变量返回 null
        //   （PHP 的「Undefined variable」读告警暂不发射，登记为工单残余）。
        const is_unbound_global = self.unbound_global_vars.contains(var_name);
        const is_global = self.global_vars.contains(var_name) and !is_unbound_global;

        if (is_global) {
            return self.emitWithResult(.{ .global_get = .{ .name = var_name } }, .php_value);
        }

        // Look up variable register
        if (self.lookupVarRegister(var_name)) |ptr_reg| {
            // 从指针类型中提取指向的类型
            // Extract the pointed-to type from the pointer type
            const ptr_type = ptr_reg.type_;
            const pointed_type = if (ptr_type == .ptr) ptr_type.ptr.* else .php_value;

            // Load the value from the variable
            return self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = pointed_type } }, pointed_type);
        }

        if (is_unbound_global) {
            return self.emitWithResult(.{ .const_null = {} }, .php_value);
        }

        // 如果变量不在局部作用域，尝试从全局表读取
        // 这处理了在 __main__ 中直接使用未声明变量的情况
        return self.emitWithResult(.{ .global_get = .{ .name = var_name } }, .php_value);
    }

    /// Look up a variable's register
    fn lookupVarRegister(self: *Self, name: []const u8) ?Register {
        return self.getVarRegister(name);
    }

    fn generateVariableVariable(self: *Self, node: *const Node) !Register {
        // $$var: 先求值内层变量得到变量名，再查找该变量
        const inner_expr = node.data.variable_variable.expr;

        // 求值内层表达式得到变量名
        const name_reg = try self.generateExpression(inner_expr);

        // 调用运行时函数获取动态变量
        // 使用 global_get_dynamic 指令，传入变量名寄存器
        return self.emitWithResult(.{ .global_get_dynamic = .{ .name_reg = name_reg } }, .php_value);
    }

    // ========================================================================
    // Statement Generation
    // ========================================================================

    /// Generate IR for a statement
    fn generateStatement(self: *Self, index: Node.Index) anyerror!void {
        const node = self.getNode(index) orelse return;
        self.updateLocation(node.main_token);

        switch (node.tag) {
            .function_decl => try self.generateFunctionDecl(node),
            // ★F-24d 第二段：类族声明统一走两趟分流（pass1 建表 / pass2 语句位补发射登记指令）
            .class_decl, .interface_decl, .trait_decl, .enum_decl => try self.generateTypeDeclStatement(index, node),
            .if_stmt => try self.generateIfStmt(node),
            .while_stmt => try self.generateWhileStmt(node),
            .do_while_stmt => try self.generateDoWhileStmt(node),
            .for_stmt => try self.generateForStmt(node),
            .for_range_stmt => try self.generateForRangeStmt(node),
            .foreach_stmt => try self.generateForeachStmt(node),
            .switch_stmt => try self.generateSwitchStmt(node),
            .try_stmt => try self.generateTryStmt(node),
            .throw_stmt => try self.generateThrowStmt(node),
            .return_stmt => try self.generateReturnStmt(node),
            .include_stmt, .require_stmt => {
                _ = try self.generateIncludeExpr(node);
            },
            .break_stmt => try self.generateBreakStmt(node),
            .continue_stmt => try self.generateContinueStmt(node),
            .echo_stmt => try self.generateEchoStmt(node),
            .lock_stmt => try self.generateLockStmt(node),
            .go_stmt => try self.generateGoStmt(node),
            .goto_stmt => try self.generateGotoStmt(node),
            .goto_label => try self.generateGotoLabel(node),
            // ✅ 处理 namespace 和 use 语句
            .namespace_stmt => try self.generateNamespaceStatement(node),
            .use_stmt => try self.generateUseStatement(node),
            .expression_stmt => {
                // Expression statement - just evaluate the expression
                _ = try self.generateExpression(index);
            },
            .assignment => {
                _ = try self.generateAssignment(node);
            },
            .compound_assignment => try self.generateCompoundAssignment(node),
            .list_assignment => try self.generateListAssignment(node),
            .list_empty => {},
            .block => try self.generateBlock(node),
            .const_decl => try self.generateConstDecl(node),
            .global_stmt => try self.generateGlobalStmt(node),
            .static_stmt => try self.generateStaticStmt(node),
            .expr_list => {
                // 表达式列表作为语句：顺序执行所有表达式
                const exprs = node.data.expr_list.exprs;
                for (exprs) |expr_idx| {
                    _ = try self.generateExpression(expr_idx);
                }
            },
            // ★AOT-CODEGEN-015 §9.6：纯变量裸读语句 `$x;` 在 PHP 侧**不告警**、无副作用
            //   （实测 PHP 8.5.8：`$x;` 静默，而 `$x == 1;` / `!$x;` / `$x instanceof C;`
            //   会发 Undefined variable）。这里不生成读指令，使 DCE 的「未初始化读不可删」
            //   保留策略只作用于**消费读**，避免裸读语句多出告警。
            //   注意：`$GLOBALS['k'];`（array_access）、`$$x;`（variable_variable）不豁免。
            .variable => {},
            // ★F-125-c：裸 `@expr;` 语句——PHP 会**求值**（未定义变量会调 set_error_handler，
            //   只是标准流被抑制）；而本优化器把 `.global_get` 判为无副作用（optimizer.zig
            //   `hasSideEffects: .global_get => false`）⇒ 结果未使用即整条 DCE。
            //   在 `@` 语句的结果上挂一条 `.release`（副作用指令）作锚点，使内侧读取得以保留；
            //   非 `@` 的一元语句维持原行为（PHP 对裸 `$var;` 也不告警）。
            .unary_expr => {
                const un = node.data.unary_expr;
                const r = try self.generateExpression(index);
                if (un.op == .at_sign) {
                    _ = try self.emit(.{ .release = .{ .operand = r } }, null);
                }
            },
            else => {
                _ = try self.generateExpression(index);
            },
        }
    }

    /// Generate IR for a block of statements
    fn generateBlock(self: *Self, node: *const Node) !void {
        const block_data = node.data.block;
        // AOT-CODEGEN-010 §8 #3（R-126 下沉）：块内语句走查与顶层共用 label→closer 配对
        //（函数体/花括号块内的规范后向 goto 同样降级为 do-while IR）；配对失败按原序生成。
        try self.generateStatementListGotoAware(block_data.stmts);
    }

    /// AOT-CODEGEN-010 §8 #3：语句层后向 goto 降级走查（顶层 generateMainFunction 与
    /// generateBlock 共用）——规范模式（`L: S…; if (C) { goto L; }` / `L: S…; goto L;`）
    /// 降级为 do-while IR（形状镜像 generateDoWhileStmt，块名 do_while_* ⇒ 发射器既有
    /// 机制原生出码）；配对失败（多标签/双 goto/带 else 等非规范形态）按原序生成（现状行为）。
    /// 语料 goto 0 处 ⇒ 零漂移。
    fn generateStatementListGotoAware(self: *Self, stmts: []const Node.Index) anyerror!void {
        var gl_label: ?[]const u8 = null;
        var gl_label_idx: Node.Index = 0;
        var gl_body = std.ArrayListUnmanaged(Node.Index).empty;
        defer gl_body.deinit(self.allocator);

        for (stmts) |stmt_idx| {
            const stmt_node = self.getNode(stmt_idx);

            if (gl_label) |label| {
                if (stmt_node) |sn| {
                    if (sn.tag == .goto_label) {
                        // 另一标签 ⇒ 当前标签无从闭合：按原序 flush 后以其为新起点
                        try self.flushGotoLoopBuffer(gl_label_idx, gl_body.items);
                        gl_label = self.getString(sn.data.goto_label.label);
                        gl_label_idx = stmt_idx;
                        gl_body.clearRetainingCapacity();
                        continue;
                    }
                    if (sn.tag == .goto_stmt) {
                        const g_label = self.getString(sn.data.goto_stmt.label);
                        if (std.ascii.eqlIgnoreCase(g_label, label)) {
                            // 无条件闭合：do { S…; } while (true);
                            try self.generateGotoLoopLowering(label, gl_body.items, null);
                            gl_label = null;
                            gl_body.clearRetainingCapacity();
                            if (self.isBlockTerminated()) break;
                            continue;
                        }
                    }
                    if (sn.tag == .if_stmt) {
                        if (try self.gotoLoopCloserInspect(stmt_idx, label)) |closer| {
                            // 条件闭合：then 位 ⇒ do { S…; } while (C)；
                            // else 位（R-130）⇒ do { S…; if (C) { X…; break; } } while (true);
                            try self.generateGotoLoopLowering(label, gl_body.items, closer);
                            gl_label = null;
                            gl_body.clearRetainingCapacity();
                            if (self.isBlockTerminated()) break;
                            continue;
                        }
                    }
                }
                // 非闭合语句 ⇒ 缓冲（延迟生成）
                try gl_body.append(self.allocator, stmt_idx);
                continue;
            }

            // 无 pending：等待标签起点
            if (stmt_node) |sn| {
                if (sn.tag == .goto_label) {
                    gl_label = self.getString(sn.data.goto_label.label);
                    gl_label_idx = stmt_idx;
                    gl_body.clearRetainingCapacity();
                    continue;
                }
            }
            try self.generateStatement(stmt_idx);
            if (self.isBlockTerminated()) break;
        }
        // 尾部未闭合 ⇒ 按原序生成（含标签标记），保持无循环标签的现状行为
        if (gl_label != null) {
            try self.flushGotoLoopBuffer(gl_label_idx, gl_body.items);
        }
    }

    /// 预扫描所有顶层函数声明，将签名注册到 symbol_table。
    /// 解决前向引用场景下，调用方无法获取被调用方 is_reference 元数据的问题。
    /// 不生成函数体，也不 dup 任何资源；symbol_table 仅存储字符串切片的引用。
    fn preRegisterFunctions(self: *Self, stmts: []const Node.Index) !void {
        for (stmts) |stmt_idx| {
            const stmt_node = self.getNode(stmt_idx) orelse continue;
            if (stmt_node.tag == .function_decl) {
                const func_data = stmt_node.data.function_decl;
                const func_name = self.getString(func_data.name);
                if (func_name.len == 0) continue;
                // 收集引用参数索引
                var ref_indices = std.ArrayListUnmanaged(u32).empty;
                defer ref_indices.deinit(self.allocator);
                for (func_data.params, 0..) |param_idx, i| {
                    if (self.getNode(param_idx)) |pnode| {
                        if (pnode.tag == .parameter and pnode.data.parameter.is_reference) {
                            try ref_indices.append(self.allocator, @intCast(i));
                        }
                    }
                }

                // 存储到 function_ref_params（使用稳定的 key 拷贝）
                const gop = try self.function_ref_params.getOrPut(self.allocator, func_name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.allocator.dupe(u8, func_name);
                    gop.value_ptr.* = try ref_indices.toOwnedSlice(self.allocator);
                }
            } else if (stmt_node.tag == .class_decl) {
                // 预扫描类方法的引用参数
                const class_data = stmt_node.data.container_decl;
                const class_name = self.getString(class_data.name);
                if (class_name.len == 0) continue;
                for (class_data.members) |method_idx| {
                    const method_node = self.getNode(method_idx) orelse continue;
                    if (method_node.tag != .method_decl) continue;
                    const method_data = method_node.data.method_decl;
                    const method_name = self.getString(method_data.name);
                    if (method_name.len == 0) continue;

                    var ref_indices = std.ArrayListUnmanaged(u32).empty;
                    defer ref_indices.deinit(self.allocator);
                    // 实例方法索引 0 是 $this，用户参数从索引 1 开始；静态方法无 $this，用户参数从索引 0 开始
                    const offset: u32 = if (method_data.modifiers.is_static) 0 else 1;
                    for (method_data.params, 0..) |param_idx, i| {
                        if (self.getNode(param_idx)) |pnode| {
                            if (pnode.tag == .parameter and pnode.data.parameter.is_reference) {
                                try ref_indices.append(self.allocator, @intCast(i + offset));
                            }
                        }
                    }

                    // 存储为 ClassName::methodName
                    const full_name = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ class_name, method_name });
                    const gop2 = try self.function_ref_params.getOrPut(self.allocator, full_name);
                    if (!gop2.found_existing) {
                        gop2.key_ptr.* = full_name;
                        gop2.value_ptr.* = try ref_indices.toOwnedSlice(self.allocator);
                    } else {
                        self.allocator.free(full_name);
                    }
                }
            } else if (stmt_node.tag == .namespace_stmt) {
                // 递归处理大括号命名空间块内的声明
                const ns_data = stmt_node.data.namespace_stmt;
                if (ns_data.body) |body_idx| {
                    const body_node = self.getNode(body_idx) orelse continue;
                    if (body_node.tag == .block) {
                        const ns_name = self.getString(ns_data.name);
                        const prev_ns = self.current_namespace;
                        if (ns_name.len == 0) {
                            self.current_namespace = null;
                        } else {
                            self.current_namespace = ns_name;
                        }
                        try self.preRegisterFunctions(body_node.data.block.stmts);
                        self.current_namespace = prev_ns;
                    }
                }
            }
        }
    }

    /// Generate IR for function declaration
    fn generateFunctionDecl(self: *Self, node: *const Node) !void {
        const func_data = node.data.function_decl;
        const func_name = self.getString(func_data.name);
        const runtime_decl = self.current_function != null;

        const params_info = try self.allocator.alloc(SymbolTableMod.Symbol.ParameterInfo, func_data.params.len);
        for (func_data.params, 0..) |param_idx, i| {
            params_info[i] = .{
                .name = "",
                .type_ = .dynamic,
                .has_default = false,
                .is_reference = false,
            };
            if (self.getNode(param_idx)) |pnode| {
                if (pnode.tag == .parameter) {
                    const pdata = pnode.data.parameter;
                    params_info[i] = .{
                        .name = self.getString(pdata.name),
                        .type_ = .dynamic,
                        .has_default = pdata.default_value != null,
                        .is_reference = pdata.is_reference,
                    };
                }
            }
        }
        try self.symbol_table.defineFunction(func_name, params_info, .dynamic, self.current_location);

        // Create function
        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, func_name);
        func.is_exported = true;
        func.register_at_startup = !runtime_decl;
        func.location = self.current_location;
        func.returns_reference = func_data.returns_reference;

        // Add to module
        if (self.module) |module| {
            try module.addFunction(func);
        }

        // Save previous context
        const prev_function = self.current_function;
        const prev_php_return_type = self.current_php_return_type;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_entry_allocas = self.entry_allocas;
        const prev_ref_vars = self.ref_vars;
        const prev_ref_source_name = self.ref_source_name;
        const prev_reference_params = self.reference_params;
        const prev_try_stack = self.try_stack;
        const prev_finally_stack = self.finally_stack;

        // Set up new context
        self.current_function = func;
        // 提取返回类型声明
        self.current_php_return_type = null;
        if (func_data.return_type) |rt_idx| {
            const rt_info = self.resolveTypeNodeToString(rt_idx);
            const rt_norm = self.normalizeClassTypeName(rt_info.name) catch rt_info.name;
            if (rt_norm.len > 0) {
                func.php_return_type = rt_norm;
                func.php_return_nullable = rt_info.nullable;
                self.current_php_return_type = rt_norm;
            }
        }
        self.var_registers = .empty;
        self.var_usage = .empty; // 初始化变量使用跟踪
        self.entry_allocas = .empty;
        self.ref_vars = .empty; // 新建引用变量集合
        self.ref_source_name = null;
        self.reference_params = .{}; // 新建引用参数集合
        self.block_counter = 0;
        self.static_vars.clearRetainingCapacity(); // 清空静态变量集合
        self.goto_labels.clearRetainingCapacity(); // 清空 goto 标签映射
        self.pending_gotos.clearRetainingCapacity(); // 清空待处理 goto
        // 函数是独立作用域：清除父作用域的 try/catch 上下文，
        // 防止函数内 block 继承父作用域异常处理器
        self.try_stack = .empty;
        self.finally_stack = .empty;

        // Create entry block
        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        // Process parameters with unified control flow
        try self.generateParameters(func_data.params);

        // 提取参数 PHP 类型声明（用于运行时类型检查）
        if (func_data.params.len > 0) {
            var ptype_list = std.ArrayListUnmanaged([]const u8).empty;
            defer ptype_list.deinit(self.allocator);
            var pnullable_list = std.ArrayListUnmanaged(bool).empty;
            defer pnullable_list.deinit(self.allocator);
            var pname_list = std.ArrayListUnmanaged([]const u8).empty;
            defer pname_list.deinit(self.allocator);
            for (func_data.params) |pidx| {
                const pnode = self.getNode(pidx) orelse {
                    ptype_list.append(self.allocator, "") catch {};
                    pnullable_list.append(self.allocator, true) catch {};
                    pname_list.append(self.allocator, "") catch {};
                    continue;
                };
                if (pnode.tag != .parameter) {
                    ptype_list.append(self.allocator, "") catch {};
                    pnullable_list.append(self.allocator, true) catch {};
                    pname_list.append(self.allocator, "") catch {};
                    continue;
                }
                const pdata = pnode.data.parameter;
                pname_list.append(self.allocator, self.getString(pdata.name)) catch {};
                if (pdata.type) |type_idx| {
                    const ti = self.resolveTypeNodeToString(type_idx);
                    const norm = self.normalizeClassTypeName(ti.name) catch ti.name;
                    ptype_list.append(self.allocator, norm) catch {};
                    pnullable_list.append(self.allocator, ti.nullable) catch {};
                } else {
                    ptype_list.append(self.allocator, "") catch {};
                    pnullable_list.append(self.allocator, true) catch {};
                }
            }
            func.param_types = self.allocator.dupe([]const u8, ptype_list.items) catch &.{};
            func.param_nullable = self.allocator.dupe(bool, pnullable_list.items) catch &.{};
            func.param_names = self.allocator.dupe([]const u8, pname_list.items) catch &.{};
        }

        // Store AST body node index for AST-direct code generation
        self.current_function.?.ast_body = func_data.body;

        // Generate function body
        try self.generateStatement(func_data.body);

        // Add implicit return if not terminated
        if (!self.isBlockTerminated()) {
            // 在隐式返回前同步静态变量
            try self.syncStaticVars();
            // never 返回类型：函数不应正常返回
            if (self.current_php_return_type) |rt| {
                if (std.mem.eql(u8, rt, "never")) {
                    const fn_name = self.current_function.?.name;
                    const fn_name_id = self.module.?.internString(fn_name) catch 0;
                    const fn_name_reg = try self.emitWithResult(.{ .const_string = fn_name_id }, .php_value);
                    _ = try self.emit(.{ .call = .{ .func_name = "php_never_return", .args = &.{fn_name_reg}, .return_type = .php_value } }, null);
                }
            }
            self.setTerminator(.{ .ret = null });
        }

        try self.flushEntryAllocas(entry);

        // 将全局变量列表添加到函数
        var global_it = self.global_vars.keyIterator();
        while (global_it.next()) |var_name| {
            try func.global_vars.append(self.allocator, var_name.*);
        }
        // 清空全局变量集合，为下一个函数准备
        self.global_vars.clearRetainingCapacity();
        // ★017-B：unbound 绑定是函数内状态，同样不得跨函数泄漏
        self.unbound_global_vars.clearRetainingCapacity();

        // Restore previous context
        self.var_registers.deinit(self.allocator);
        self.var_usage.deinit(self.allocator);
        self.entry_allocas.deinit(self.allocator);
        self.ref_vars.deinit(self.allocator);
        self.reference_params.deinit(self.allocator);
        self.try_stack.deinit(self.allocator);
        self.try_stack = prev_try_stack;
        self.finally_stack.deinit(self.allocator);
        self.finally_stack = prev_finally_stack;
        self.var_registers = prev_var_registers;
        self.var_usage = .empty;
        self.entry_allocas = prev_entry_allocas;
        self.ref_vars = prev_ref_vars;
        self.ref_source_name = prev_ref_source_name;
        self.reference_params = prev_reference_params;
        self.current_function = prev_function;
        self.current_php_return_type = prev_php_return_type;
        self.current_block = prev_block;

        if (runtime_decl) {
            const declare_name = try std.fmt.allocPrint(self.allocator, "__declare_function__::{s}", .{func_name});
            const empty_args = try self.allocator.alloc(Register, 0);
            _ = try self.emit(.{ .call = .{
                .func_name = declare_name,
                .args = empty_args,
                .return_type = .void,
            } }, null);
        }
    }

    const ParamInfo = struct {
        name: []const u8,
        type_: Type,
        alloca_reg: Register,
        has_default: bool,
        default_expr: ?Node.Index,
    };

    /// Generate IR for all function parameters with unified control flow
    fn generateParameters(self: *Self, param_indices: []const Node.Index) !void {
        if (param_indices.len == 0) return;

        const func = self.current_function.?;

        // 收集参数信息
        var params = try std.ArrayList(ParamInfo).initCapacity(self.allocator, param_indices.len);
        defer params.deinit(self.allocator);

        for (param_indices) |param_idx| {
            const node = self.getNode(param_idx) orelse continue;
            if (node.tag != .parameter) continue;

            const param_data = node.data.parameter;
            const param_name = self.getString(param_data.name);

            var param_type: Type = .php_value;
            if (param_data.type) |type_idx| {
                param_type = try self.resolveTypeNode(type_idx);
            }
            if (param_data.is_variadic) {
                param_type = .php_value;
            }

            const param_index: u32 = @intCast(func.params.items.len);

            // AOT-CODEGEN-012 F-118：与属性侧同一个 helper 折叠默认值（发射期由 `addMethod` 落成
            //   `param_default_values/param_default_known` 两条**平行数组**，见 §99.5 的形状说明）。
            // ★F-155：顶层函数的不可折叠默认值再合成求值函数（函数级反射按次求值）。
            var pf_default_value: ?*Instruction = null;
            var pf_default_func: ?[]const u8 = null;
            if (param_data.default_value) |dv| {
                pf_default_value = try self.tryMakeConstInstruction(dv);
                // ★F-155-b：闭包也合成工厂（反射路径按次求值）；类内闭包保留类上下文供 self:: 常量解析
                if (pf_default_value == null and !func.is_method) {
                    pf_default_func = try self.generatePropertyDefaultFunc(dv, self.current_class orelse "");
                }
            }

            try func.addParam(.{
                .name = param_name,
                .type_ = param_type,
                .has_default = param_data.default_value != null,
                .is_variadic = param_data.is_variadic,
                .is_reference = param_data.is_reference,
                .default_value = pf_default_value,
                .default_func = pf_default_func,
            });

            // 记录引用参数索引
            if (param_data.is_reference) {
                try func.ref_params.append(self.allocator, param_index);
                try self.reference_params.put(self.allocator, param_name, {});
            }

            // 为引用参数创建no_optimize alloca
            const alloca_reg = if (param_data.is_reference) blk: {
                // 引用参数：alloca存储的是指针，所以alloca_type应该是指针类型
                const ptr_base = try self.allocator.create(Type);
                ptr_base.* = param_type;
                const alloca_type = Type{ .ptr = ptr_base }; // alloca存储*Value

                const type_ptr = try self.allocator.create(Type);
                type_ptr.* = alloca_type;
                const ptr_type = Type{ .ptr = type_ptr }; // alloca返回**Value
                const reg = func.newRegister(ptr_type);

                const alloca_inst = try self.allocator.create(Instruction);
                alloca_inst.* = .{
                    .result = reg,
                    .op = .{
                        .alloca = .{
                            .type_ = alloca_type,
                            .count = 1,
                            .no_optimize = true, // 防止mem2reg优化
                        },
                    },
                    .location = self.current_location,
                };
                try self.entry_allocas.append(self.allocator, alloca_inst);
                try self.putVarRegister(param_name, reg);
                break :blk reg;
            } else try self.getOrCreateVarRegister(param_name, param_type);

            try params.append(self.allocator, .{
                .name = param_name,
                .type_ = param_type,
                .alloca_reg = alloca_reg,
                .has_default = param_data.default_value != null,
                .default_expr = param_data.default_value,
            });
        }

        // 检查是否有默认参数
        var has_defaults = false;
        for (params.items) |p| {
            if (p.has_default) {
                has_defaults = true;
                break;
            }
        }

        if (!has_defaults) {
            // 简单情况：无默认参数
            // 如果有 this 参数，其他参数索引从 1 开始
            const param_offset: usize = if (self.current_has_this_param) 1 else 0;
            for (params.items, 0..) |p, i| {
                const param_index = i + param_offset;
                // 检查是否是引用参数
                const param_node = self.getNode(param_indices[i]) orelse continue;
                const is_ref = param_node.tag == .parameter and param_node.data.parameter.is_reference;
                // 引用参数：param返回指针类型
                const param_type = if (is_ref) blk: {
                    const base_type = try self.allocator.create(Type);
                    base_type.* = p.type_;
                    break :blk Type{ .ptr = base_type };
                } else p.type_;
                const param_reg = try self.emitWithResult(.{ .param = .{ .index = @intCast(param_index), .name = p.name } }, param_type);
                _ = try self.emit(.{ .store = .{ .ptr = p.alloca_reg, .value = param_reg } }, null);
            }
            return;
        }

        // 复杂情况：有默认参数，需要统一控制流
        // 为每个参数创建 present/missing 值
        var present_regs = try std.ArrayList(Register).initCapacity(self.allocator, params.items.len);
        defer present_regs.deinit(self.allocator);
        var missing_regs = try std.ArrayList(Register).initCapacity(self.allocator, params.items.len);
        defer missing_regs.deinit(self.allocator);

        // 创建块
        const all_present_block = try func.createBlock("params_all_present");
        const has_missing_block = try func.createBlock("params_has_missing");
        const merge_block = try func.createBlock("params_merge");

        // 如果有 this 参数，其他参数索引从 1 开始
        const param_offset: usize = if (self.current_has_this_param) 1 else 0;

        // 检查是否所有参数都提供
        var all_present_cond: ?Register = null;
        for (params.items, 0..) |p, i| {
            if (!p.has_default) continue;

            const param_index = i + param_offset;
            const has_arg = try self.emitWithResult(.{ .has_arg = .{ .index = @intCast(param_index) } }, .bool);
            if (all_present_cond) |prev| {
                all_present_cond = try self.emitWithResult(.{ .and_ = .{ .lhs = prev, .rhs = has_arg } }, .bool);
            } else {
                all_present_cond = has_arg;
            }
        }

        if (all_present_cond) |cond| {
            self.current_block.?.setTerminator(.{ .cond_br = .{ .cond = cond, .then_block = all_present_block, .else_block = has_missing_block } });
        } else {
            self.current_block.?.setTerminator(.{ .br = all_present_block });
        }

        // all_present 块：所有参数都从 args 读取
        self.setCurrentBlock(all_present_block);
        for (params.items, 0..) |p, i| {
            const param_index = i + param_offset;
            // 检查是否是引用参数
            const param_node = self.getNode(param_indices[i]) orelse continue;
            const is_ref = param_node.tag == .parameter and param_node.data.parameter.is_reference;
            // 引用参数：param返回指针类型
            const param_type = if (is_ref) blk: {
                const base_type = try self.allocator.create(Type);
                base_type.* = p.type_;
                break :blk Type{ .ptr = base_type };
            } else p.type_;
            const param_reg = try self.emitWithResult(.{ .param = .{ .index = @intCast(param_index), .name = p.name } }, param_type);
            try present_regs.append(self.allocator, param_reg);
        }
        self.current_block.?.setTerminator(.{ .br = merge_block });

        // has_missing 块：使用默认值
        self.setCurrentBlock(has_missing_block);
        for (params.items, 0..) |p, i| {
            const param_index = i + param_offset;
            // 检查是否是引用参数
            const param_node = self.getNode(param_indices[i]) orelse continue;
            const is_ref = param_node.tag == .parameter and param_node.data.parameter.is_reference;

            if (p.default_expr) |default_idx| {
                // 有默认值：检查是否提供
                const has_arg = try self.emitWithResult(.{ .has_arg = .{ .index = @intCast(param_index) } }, .bool);

                if (is_ref) {
                    // 引用参数：param返回指针，默认值需要创建临时alloca
                    const param_type = blk: {
                        const base_type = try self.allocator.create(Type);
                        base_type.* = p.type_;
                        break :blk Type{ .ptr = base_type };
                    };
                    const param_reg = try self.emitWithResult(.{ .param = .{ .index = @intCast(param_index), .name = p.name } }, param_type);

                    // 创建临时alloca存储默认值
                    const default_reg = try self.generateExpression(default_idx);
                    const temp_ptr_type = try self.allocator.create(Type);
                    temp_ptr_type.* = p.type_;
                    const temp_alloca = try self.emitWithResult(.{ .alloca = .{ .type_ = p.type_, .count = 1, .no_optimize = true } }, Type{ .ptr = temp_ptr_type });
                    _ = try self.emit(.{ .store = .{ .ptr = temp_alloca, .value = default_reg } }, null);

                    // select在指针之间选择
                    const selected = try self.emitWithResult(.{ .select = .{ .cond = has_arg, .then_value = param_reg, .else_value = temp_alloca } }, param_type);
                    try missing_regs.append(self.allocator, selected);
                } else {
                    // 普通参数
                    const param_reg = try self.emitWithResult(.{ .param = .{ .index = @intCast(param_index), .name = p.name } }, p.type_);
                    const default_reg = try self.generateExpression(default_idx);
                    const selected = try self.emitWithResult(.{ .select = .{ .cond = has_arg, .then_value = param_reg, .else_value = default_reg } }, p.type_);
                    try missing_regs.append(self.allocator, selected);
                }
            } else {
                // 无默认值：直接读取
                const param_type = if (is_ref) blk: {
                    const base_type = try self.allocator.create(Type);
                    base_type.* = p.type_;
                    break :blk Type{ .ptr = base_type };
                } else p.type_;
                const param_reg = try self.emitWithResult(.{ .param = .{ .index = @intCast(param_index), .name = p.name } }, param_type);
                try missing_regs.append(self.allocator, param_reg);
            }
        }
        self.current_block.?.setTerminator(.{ .br = merge_block });

        // merge 块：使用 phi 合并
        self.setCurrentBlock(merge_block);
        for (params.items, 0..) |p, i| {
            const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
            incoming[0] = .{ .value = present_regs.items[i], .block = all_present_block };
            incoming[1] = .{ .value = missing_regs.items[i], .block = has_missing_block };
            // phi的类型应该与incoming值的类型一致
            const phi_type = present_regs.items[i].type_;
            const phi_reg = try self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, phi_type);
            _ = try self.emit(.{ .store = .{ .ptr = p.alloca_reg, .value = phi_reg } }, null);
        }
    }

    /// Resolve a type node to IR Type
    fn resolveTypeNode(self: *Self, index: Node.Index) !Type {
        const node = self.getNode(index) orelse return .php_value;

        switch (node.tag) {
            .named_type => {
                const type_name = self.getString(node.data.named_type.name);
                // mixed类型应该使用php_value
                if (std.mem.eql(u8, type_name, "mixed")) {
                    return .php_value;
                }
                if (ConcreteType.fromString(type_name)) |ct| {
                    return ct.toIRType();
                }
                // Class type
                return Type{ .php_object = type_name };
            },
            .union_type => return .php_value, // Union types use dynamic value
            .intersection_type => return .php_value,
            else => return .php_value,
        }
    }

    /// 递归解析 AST 表达式为 ConstantValue（用于非空数组属性默认值）
    fn tryMakeConstValue(self: *Self, expr_idx: Node.Index) !?IR.TypeDef.ConstantValue {
        const expr_node = self.getNode(expr_idx) orelse return null;

        switch (expr_node.tag) {
            .literal_int => return .{ .int = expr_node.data.literal_int.value },
            .literal_float => return .{ .float = expr_node.data.literal_float.value },
            .literal_null => return .{ .null = {} },
            .literal_bool => return .{ .bool = expr_node.main_token.tag == .k_true },
            .literal_string => {
                // ★F-89：属性/类常量默认值的字面串同样回原文重解（`"\x41"` ⇒ `A`）。
                const s = try self.literalStringText(expr_node);
                const dup = try self.allocator.dupe(u8, s);
                return .{ .string = dup };
            },
            .array_init => {
                const array_data = expr_node.data.array_init;
                if (array_data.elements.len == 0) {
                    return .{ .array = &.{} };
                }
                var elements = try self.allocator.alloc(IR.TypeDef.ArrayConstElement, array_data.elements.len);
                for (array_data.elements, 0..) |elem_idx, i| {
                    const elem_node = self.getNode(elem_idx) orelse return null;
                    if (elem_node.tag == .array_pair) {
                        const pair = elem_node.data.array_pair;
                        const key_val = try self.tryMakeConstValue(pair.key) orelse return null;
                        const val = try self.tryMakeConstValue(pair.value) orelse return null;
                        elements[i] = .{ .key = key_val, .value = val };
                    } else {
                        const val = try self.tryMakeConstValue(elem_idx) orelse return null;
                        elements[i] = .{ .key = null, .value = val };
                    }
                }
                return .{ .array = elements };
            },
            else => {
                // ★F-73 甲型（数组元素形，门 PD2 `p8`＝`[1+1, 2*2]`）：元素是常量表达式时过去整枚数组折不出
                //   ⇒ 默认值静默变 NULL。这里同样复用 `getConstantValue`（一元/二元/类常量已覆盖），
                //   保持"全仓只有一套常量折叠逻辑"，不另写第二份算式。
                const cv = self.getConstantValue(expr_node) orelse return null;
                if (cv.int_val) |v| return .{ .int = v };
                if (cv.float_val) |v| return .{ .float = v };
                if (cv.bool_val) |v| return .{ .bool = v };
                if (cv.is_null) return .{ .null = {} };
                if (cv.string_val) |s| {
                    const dup = try self.allocator.dupe(u8, s);
                    return .{ .string = dup };
                }
                return null;
            },
        }
    }

    fn tryMakeConstInstruction(self: *Self, expr_idx: Node.Index) !?*Instruction {
        const expr_node = self.getNode(expr_idx) orelse return null;
        const module = self.module orelse return null;

        const inst = try self.allocator.create(Instruction);
        errdefer self.allocator.destroy(inst);
        inst.* = .{
            .op = .const_null,
            .result = null,
            .location = self.current_location,
        };

        switch (expr_node.tag) {
            .literal_int => inst.op = .{ .const_int = expr_node.data.literal_int.value },
            .literal_float => inst.op = .{ .const_float = expr_node.data.literal_float.value },
            .literal_null => inst.op = .const_null,
            .literal_bool => inst.op = .{ .const_bool = expr_node.main_token.tag == .k_true },
            .literal_string => {
                // ★F-89：属性默认值的字面串同样回原文重解（`public $p = "\x41";` ⇒ `A`，探针 c096 的 PA/PC 形）
                const s = try self.literalStringText(expr_node);
                const id = try module.internString(s);
                inst.op = .{ .const_string = id };
            },
            .array_init => {
                // 空数组可以作为编译时常量（在类注册时初始化）
                const array_data = expr_node.data.array_init;
                if (array_data.elements.len == 0) {
                    inst.op = .{ .array_new = .{ .capacity = 0 } };
                } else {
                    // 非空数组：递归解析为 const_array 常量
                    const const_val = try self.tryMakeConstValue(expr_idx) orelse {
                        self.allocator.destroy(inst);
                        return null;
                    };
                    switch (const_val) {
                        .array => |elements| {
                            inst.op = .{ .const_array = elements };
                        },
                        else => {
                            self.allocator.destroy(inst);
                            return null;
                        },
                    }
                }
            },
            .class_constant_access => {
                // self::CONSTANT / ClassName::CONSTANT 作为属性默认值
                const const_val = self.evalConstantExprToTypeDef(expr_node) orelse {
                    self.allocator.destroy(inst);
                    return null;
                };
                switch (const_val) {
                    .int => |v| inst.op = .{ .const_int = v },
                    .float => |v| inst.op = .{ .const_float = v },
                    .string => |s| {
                        const id = try module.internString(s);
                        inst.op = .{ .const_string = id };
                    },
                    .bool => |v| inst.op = .{ .const_bool = v },
                    .null => inst.op = .const_null,
                    .array => {
                        self.allocator.destroy(inst);
                        return null;
                    },
                }
            },
            // ★F-73 甲型（工单 §70.1）：一元／二元常量表达式形（`-5.0`、`-5`、`5*2`、`+1.0`、`~5`、`-0.0`、`1+2*3`、
            //   以及静态属性上的同些形）过去直落下面的 `else => null` ⇒ `default_value=null` 而 `has_default` 仍 true
            //   ⇒ 发射器三叉的第三支 `initNull()` 被误命中＝**合法 PHP 静默得到 NULL**（反射还声称"有默认值"）。
            //   本支只复用**已存在**的 `getConstantValue`（`:9629`，它已覆盖 `.unary_expr/.binary_expr/.class_constant_access`，
            //   且 `self::K`/外部类常量实测本来就好）⇒ 不新增第二套折叠逻辑。
            .unary_expr, .binary_expr => {
                const cv = self.getConstantValue(expr_node) orelse {
                    self.allocator.destroy(inst);
                    return null;
                };
                if (cv.int_val) |v| {
                    inst.op = .{ .const_int = v };
                } else if (cv.float_val) |v| {
                    // ★`-0.0` 的符号靠这条路径保到发射（R-174 的可回读字面量 helper 负责文本），门 PD2 `p6` 是它的守卫
                    inst.op = .{ .const_float = v };
                } else if (cv.bool_val) |v| {
                    inst.op = .{ .const_bool = v };
                } else if (cv.string_val) |s| {
                    const id = try module.internString(s);
                    inst.op = .{ .const_string = id };
                } else if (cv.is_null) {
                    inst.op = .const_null;
                } else {
                    self.allocator.destroy(inst);
                    return null;
                }
            },
            else => {
                // ★刻意**不**在此折叠"全局常量"（`PHP_INT_MIN`／`-PHP_INT_MIN`＝门 PD2 的 `p12/p13`）：
                //   AOT 的内置常量表活在**运行期**（`runtime_lib_template.zig:8583` 的 `{ .name = "PHP_INT_MIN", … }`），
                //   编译期折叠就要求编译器里复制一份同值常量表＝宪法「禁止硬编码本应动态计算的值」的正面对撞，
                //   且两份表会漂移。⇒ 该形改走"构造期求值"（属性默认值发射成真实表达式），另案报批（工单 §71）。
                self.allocator.destroy(inst);
                return null;
            },
        }

        return inst;
    }

    /// ★AOT-CODEGEN-026：收集「静态属性 = 32 位十六进制键 → .php 路径」数组的候选
    /// （Composer `autoload_static.php::$files` 的 fileIdentifier 形态）。
    /// 仅收录所有元素都满足该形状的非空数组，避免把 `$classMap` 等普通路径数组误并入编译图。
    /// 候选由多文件编译器并入编译图，运行期 `require $var` 按路径分派到已编译单元。
    fn collectStaticIncludeCandidates(self: *Self, expr_idx: Node.Index) !void {
        const module = self.module orelse return;
        const node = self.getNode(expr_idx) orelse return;
        if (node.tag != .array_init) return;
        const elems = node.data.array_init.elements;
        if (elems.len == 0) return;

        const module_dir = std.fs.path.dirname(module.source_file) orelse ".";
        var paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer paths.deinit(self.allocator);

        for (elems) |elem_idx| {
            const elem = self.getNode(elem_idx) orelse return;
            if (elem.tag != .array_pair) return;
            // 键必须是 32 位十六进制串（Composer `$files` 的 fileIdentifier 形态）。
            // 同类"路径数组"如 `$classMap`（类名 → 文件）键为类名，不会误命中。
            const key_node = self.getNode(elem.data.array_pair.key) orelse return;
            if (key_node.tag != .literal_string) return;
            const key = self.getString(key_node.data.literal_string.value);
            if (key.len != 32) return;
            for (key) |ch| {
                if (!std.ascii.isHex(ch)) return;
            }
            const folded = (try self.foldStaticIncludePath(elem.data.array_pair.value)) orelse return;
            if (!std.mem.endsWith(u8, folded, ".php")) return;
            const abs = if (std.fs.path.isAbsolute(folded))
                try self.allocator.dupe(u8, folded)
            else
                try std.fs.path.join(self.allocator, &.{ module_dir, folded });
            try paths.append(self.allocator, abs);
        }
        for (paths.items) |p| {
            var exists = false;
            for (module.static_include_candidates.items) |c| {
                if (std.mem.eql(u8, c, p)) {
                    exists = true;
                    break;
                }
            }
            if (exists) {
                self.allocator.free(p);
            } else {
                try module.static_include_candidates.append(self.allocator, p);
            }
        }
    }

    /// ★F-73b（R-245）：为不可编译期折叠的属性默认值合成零参求值函数，类注册期调用。
    /// 默认值只允许常量表达式，因此不注入 `$this`/捕获；但匿名类可能在被调函数内声明，
    /// 必须清空 try/finally 上下文，避免常量读取的致命错误被外层 catch 误接。
    fn generatePropertyDefaultFunc(self: *Self, expr_idx: Node.Index, class_name: []const u8) !?[]const u8 {
        const module = self.module orelse return null;
        const func_name = try std.fmt.allocPrint(self.allocator, "__propdefault_{d}", .{module.functions.items.len});
        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, func_name);
        func.name_owned = true;
        func.location = self.current_location;
        try module.addFunction(func);

        const prev_function = self.current_function;
        const prev_class = self.current_class;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_entry_allocas = self.entry_allocas;
        const prev_block_counter = self.block_counter;
        const prev_has_this = self.current_has_this_param;
        const prev_try_stack = self.try_stack;
        const prev_finally_stack = self.finally_stack;

        self.current_function = func;
        self.current_class = class_name;
        self.var_registers = .empty;
        self.entry_allocas = .empty;
        self.block_counter = 0;
        self.current_has_this_param = false;
        self.try_stack = .empty;
        self.finally_stack = .empty;
        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        const value = try self.generateExpression(expr_idx);
        if (!self.isBlockTerminated()) self.setTerminator(.{ .ret = value });

        self.var_registers.deinit(self.allocator);
        self.var_registers = prev_var_registers;
        self.entry_allocas = prev_entry_allocas;
        self.block_counter = prev_block_counter;
        self.current_has_this_param = prev_has_this;
        self.try_stack = prev_try_stack;
        self.finally_stack = prev_finally_stack;
        self.current_function = prev_function;
        self.current_class = prev_class;
        self.current_block = prev_block;
        return func_name;
    }

    /// ★F-156（R-247）：接口/抽象方法没有函数体，但方法元数据必须携带可调用指针。
    /// 生成“抛 Error: Cannot call abstract method X::m()”的函数（与 PHP 直接调用口径一致）；
    /// 反射 invoke 会在调用前拦截并抛 ReflectionException（模板侧）。
    fn generateAbstractMethodFunction(self: *Self, class_name: []const u8, method_name: []const u8) !void {
        const module = self.module orelse return;
        const full_name = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ class_name, method_name });
        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, full_name);
        func.name_owned = true;
        func.is_method = true;
        func.class_name = class_name;
        func.location = self.current_location;
        try module.addFunction(func);

        const prev_function = self.current_function;
        const prev_class = self.current_class;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_entry_allocas = self.entry_allocas;
        const prev_block_counter = self.block_counter;
        const prev_has_this = self.current_has_this_param;
        const prev_try_stack = self.try_stack;
        const prev_finally_stack = self.finally_stack;

        self.current_function = func;
        self.current_class = class_name;
        self.var_registers = .empty;
        self.entry_allocas = .empty;
        self.block_counter = 0;
        self.current_has_this_param = false;
        self.try_stack = .empty;
        self.finally_stack = .empty;
        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        const error_class_id = try module.internString("Error");
        const error_class_reg = try self.emitWithResult(.{ .const_string = error_class_id }, .php_value);
        const msg = try std.fmt.allocPrint(self.allocator, "Cannot call abstract method {s}::{s}()", .{ class_name, method_name });
        const error_msg_id = try module.internString(msg);
        const error_msg_reg = try self.emitWithResult(.{ .const_string = error_msg_id }, .php_value);
        const call_args = try self.allocator.alloc(Register, 2);
        call_args[0] = error_class_reg;
        call_args[1] = error_msg_reg;
        const exception_reg = try self.emitWithResult(.{ .call = .{
            .func_name = "throwThrowable",
            .args = call_args,
            .return_type = .php_value,
        } }, .php_value);
        self.setTerminator(.{ .throw = exception_reg });

        self.var_registers.deinit(self.allocator);
        self.var_registers = prev_var_registers;
        self.entry_allocas = prev_entry_allocas;
        self.block_counter = prev_block_counter;
        self.current_has_this_param = prev_has_this;
        self.try_stack = prev_try_stack;
        self.finally_stack = prev_finally_stack;
        self.current_function = prev_function;
        self.current_class = prev_class;
        self.current_block = prev_block;
    }

    /// ★F-24d 第二段：类族声明语句的两趟分流。
    ///   pass 1（声明处理点）：编译期构建 TypeDef（原有 generate*Decl 路径，方法体照常编译）；
    ///     若处于可执行上下文（函数体/条件块，current_function != null）⇒ PHP 从不早绑定
    ///     ⇒ early_bind=false 并立即在声明点发射 .class_decl 运行时登记指令。
    ///   pass 2（__main__ 语句位重放）：顶层声明节点已在 pass 1 建表 ⇒ 不再重建，
    ///     仅当早绑定不动点判定延迟（early_bind=false）时在语句位补发射登记指令。
    fn generateTypeDeclStatement(self: *Self, index: Node.Index, node: *const Node) !void {
        if (self.decl_typedef_map.get(index)) |td| {
            if (!td.early_bind) try self.emitClassDeclInstr(td);
            return;
        }
        self.last_decl_typedef = null;
        switch (node.tag) {
            .class_decl => try self.generateClassDecl(node),
            .interface_decl => try self.generateInterfaceDecl(node),
            .trait_decl => try self.generateTraitDecl(node),
            .enum_decl => try self.generateEnumDecl(node),
            else => unreachable,
        }
        // 内建接口重声明等跳过路径不产生 typedef（last_decl_typedef 为 null）
        const td = self.last_decl_typedef orelse return;
        try self.decl_typedef_map.put(self.allocator, index, td);
        if (self.current_function != null) {
            // 条件/函数内声明：一律延迟到声明点登记（t2/t6 实测：执行前 class_exists 为 false）
            td.early_bind = false;
            try self.emitClassDeclInstr(td);
        }
    }

    /// 发射 .class_decl 运行时登记指令（载荷＝module.types 下标；nlk 生成 __classDecl_N 调用）
    fn emitClassDeclInstr(self: *Self, td: *TypeDef) !void {
        const module = self.module orelse return;
        for (module.types.items, 0..) |item, i| {
            if (item == td) {
                _ = try self.emit(.{ .class_decl = @intCast(i) }, null);
                return;
            }
        }
        return error.TypeDefNotInModule;
    }

    /// ★F-24d 第二段：早绑定不动点 —— 对齐 Zend 编译期绑定规则（PHP 8.5.8 t11-t18 实测）：
    ///   早绑定 ⇔ 顶层无条件声明（嵌套/条件声明在 build 时已标 false）
    ///     ∧ kind ≠ enum（enum 隐式 implements UnitEnum ⇒ 恒延迟，t17）
    ///     ∧ interfaces 为空（implements / interface extends 恒延迟，t12/t14）
    ///     ∧ traits 为空（use-trait 恒延迟，t15/t17）
    ///     ∧ (无父 ∨ 父为启动期内建类 ∨ 父为源序更早的早绑定 typedef)（t4/t11/t13）
    ///   顺序敏感：单趟源序扫描即不动点（父在后 ⇒ 子延迟，与 Zend 一致）。
    fn computeEarlyBindFlags(self: *Self) void {
        const module = self.module orelse return;
        // 仅语句声明的 typedef 参与降级（匿名类等非语句来源恒保持早绑定）
        var stmt_decls = std.AutoHashMapUnmanaged(*TypeDef, void){};
        defer stmt_decls.deinit(self.allocator);
        var vit = self.decl_typedef_map.valueIterator();
        while (vit.next()) |td_ptr| {
            stmt_decls.put(self.allocator, td_ptr.*, {}) catch return;
        }
        for (module.types.items) |td| {
            if (!td.early_bind) continue;
            if (!stmt_decls.contains(td)) continue;
            if (td.kind == .@"enum" or td.interfaces.len > 0 or td.traits.len > 0) {
                td.early_bind = false;
                continue;
            }
            if (td.parent) |p| {
                if (!isStartupBuiltinClass(p) and !hasEarlierEarlyTypedef(module, td, p)) {
                    td.early_bind = false;
                }
            }
        }
    }

    /// 父类可用性：源序更早且早绑定的同名（CI）typedef
    fn hasEarlierEarlyTypedef(module: *const Module, td: *TypeDef, name: []const u8) bool {
        for (module.types.items) |cand| {
            if (cand == td) return false; // 只查更早的
            if (cand.early_bind and std.ascii.eqlIgnoreCase(cand.name, name)) return true;
        }
        return false;
    }

    /// Generate IR for class declaration
    fn generateClassDecl(self: *Self, node: *const Node) !void {
        // 安全检查：class_decl应该使用container_decl数据
        if (node.tag != .class_decl) return;

        // 使用@field安全获取，如果失败则返回
        const class_data = node.data.container_decl;
        const short_class_name = self.getString(class_data.name);

        // ✅ 获取完整的类名（包含命名空间）
        const class_name = try self.getFullClassName(short_class_name);

        var methods = std.ArrayListUnmanaged(TypeDef.Method).empty;
        var properties = std.ArrayListUnmanaged(TypeDef.Property).empty;
        var constants = std.ArrayListUnmanaged(TypeDef.Constant).empty;
        var traits = std.ArrayListUnmanaged([]const u8).empty;
        var trait_adaptations = std.ArrayListUnmanaged(TypeDef.TraitAdaptation).empty;
        defer traits.deinit(self.allocator);

        // 收集接口名称
        var interfaces = try std.ArrayList([]const u8).initCapacity(self.allocator, class_data.implements.len);
        defer interfaces.deinit(self.allocator);
        for (class_data.implements) |impl_idx| {
            const impl_node = self.getNode(impl_idx) orelse continue;
            const full_iface_name = try self.containerTypeRefName(impl_node) orelse continue;
            try interfaces.append(self.allocator, full_iface_name);
        }

        const interfaces_slice = try interfaces.toOwnedSlice(self.allocator);

        // Create type definition
        const type_def = try self.allocator.create(TypeDef);

        // ✅ 解析父类名称（可能有命名空间）
        const parent_name = if (class_data.extends) |ext_idx| blk: {
            const ext_node = self.getNode(ext_idx) orelse break :blk null;
            break :blk try self.containerTypeRefName(ext_node);
        } else null;

        type_def.* = .{
            .name = class_name,
            .kind = .class,
            .parent = parent_name,
            .interfaces = interfaces_slice,
            .traits = &.{},
            .trait_adaptations = &.{},
            .properties = &.{},
            .methods = &.{},
            .constants = &.{},
            .is_abstract = class_data.modifiers.is_abstract,
            .is_final = class_data.modifiers.is_final,
            .location = self.current_location,
        };

        if (self.module) |module| {
            try module.addTypeDef(type_def);
        }

        // Register class in symbol table
        try self.symbol_table.defineClass(class_name, type_def.parent, type_def.interfaces, self.current_location);

        // Enter class scope
        _ = try self.symbol_table.enterScope(.class, class_name);

        // 设置 current_class，使常量表达式中 self::CONSTANT 可正确解析
        const prev_class_context = self.current_class;
        self.current_class = class_name;

        // Process class members
        for (class_data.members) |member_idx| {
            const member = self.getNode(member_idx) orelse continue;
            switch (member.tag) {
                .method_decl => {
                    try methods.append(self.allocator, try self.getMethodMeta(member, class_name));
                    // Constructor promotion: promoted params become properties
                    const md = member.data.method_decl;
                    if (std.mem.eql(u8, self.getString(md.name), "__construct")) {
                        for (md.params) |param_idx| {
                            const pnode = self.getNode(param_idx) orelse continue;
                            if (pnode.tag != .parameter) continue;
                            const pd = pnode.data.parameter;
                            if (!pd.is_promoted) continue;
                            const pname_raw = self.getString(pd.name);
                            // Strip '$' prefix: param "$x" -> property "x"
                            const pname = if (pname_raw.len > 0 and pname_raw[0] == '$')
                                pname_raw[1..]
                            else
                                pname_raw;
                            const ptype = if (pd.type) |t| try self.resolveTypeNode(t) else .php_value;
                            const vis: TypeDef.Visibility = if (pd.modifiers.is_private)
                                .private
                            else if (pd.modifiers.is_protected)
                                .protected
                            else
                                .public;
                            // 解析参数提升属性的类型信息
                            var promoted_type_name: ?[]const u8 = null;
                            var promoted_type_nullable: bool = false;
                            if (pd.type) |type_idx| {
                                const tsi = self.resolveTypeNodeToString(type_idx);
                                if (tsi.name.len > 0) {
                                    promoted_type_name = tsi.name;
                                    promoted_type_nullable = tsi.nullable;
                                }
                            }
                            try properties.append(self.allocator, .{
                                .name = pname,
                                .type_ = ptype,
                                .default_value = null,
                                .is_static = false,
                                .visibility = vis,
                                .is_readonly = pd.modifiers.is_readonly,
                                .type_name = promoted_type_name,
                                .type_nullable = promoted_type_nullable,
                                .has_default = pd.default_value != null,
                                .attributes = try self.collectAttributes(pd.attributes),
                            });
                        }
                    }
                    try self.generateMethodDecl(member, class_name);
                },
                .expr_list => {
                    // Handle multiple property declarations (e.g., private $a, $b;)
                    const expr_list = member.data.expr_list;
                    for (expr_list.exprs) |prop_idx| {
                        const prop_node = self.getNode(prop_idx) orelse continue;
                        if (prop_node.tag == .property_decl) {
                            const prop_data = prop_node.data.property_decl;
                            const prop_name = self.getString(prop_data.name);
                            const prop_type = if (prop_data.type) |t| try self.resolveTypeNode(t) else .php_value;
                            const default_inst = if (prop_data.default_value) |dv| try self.tryMakeConstInstruction(dv) else null;

                            const visibility: TypeDef.Visibility = if (prop_data.modifiers.is_private)
                                .private
                            else if (prop_data.modifiers.is_protected)
                                .protected
                            else
                                .public;

                            var el_type_name: ?[]const u8 = null;
                            var el_type_nullable: bool = false;
                            var prop_default_func: ?[]const u8 = null;
                            if (prop_data.default_value) |dv| {
                                if (default_inst == null) prop_default_func = try self.generatePropertyDefaultFunc(dv, class_name);
                                // ★AOT-CODEGEN-026：静态路径数组（Composer `$files`）候选收集
                                if (prop_data.modifiers.is_static) try self.collectStaticIncludeCandidates(dv);
                            }
                            if (prop_data.type) |type_idx| {
                                const tsi = self.resolveTypeNodeToString(type_idx);
                                if (tsi.name.len > 0) {
                                    el_type_name = tsi.name;
                                    el_type_nullable = tsi.nullable;
                                }
                            }

                            try properties.append(self.allocator, .{
                                .name = prop_name,
                                .type_ = prop_type,
                                .default_value = default_inst,
                                .default_func = prop_default_func,
                                .is_static = prop_data.modifiers.is_static,
                                .visibility = visibility,
                                .type_name = el_type_name,
                                .type_nullable = el_type_nullable,
                                .has_default = prop_data.default_value != null,
                                .is_readonly = prop_data.modifiers.is_readonly,
                                .attributes = try self.collectAttributes(prop_data.attributes),
                            });

                            try self.generatePropertyDecl(prop_node, class_name);
                        }
                    }
                },
                .property_decl => {
                    const prop_data = member.data.property_decl;
                    const prop_name = self.getString(prop_data.name);
                    const prop_type = if (prop_data.type) |t| try self.resolveTypeNode(t) else .php_value;
                    const default_inst = if (prop_data.default_value) |dv| try self.tryMakeConstInstruction(dv) else null;

                    const visibility: TypeDef.Visibility = if (prop_data.modifiers.is_private)
                        .private
                    else if (prop_data.modifiers.is_protected)
                        .protected
                    else
                        .public;

                    var pd_type_name: ?[]const u8 = null;
                    var pd_type_nullable: bool = false;
                    var prop_default_func: ?[]const u8 = null;
                    if (prop_data.default_value) |dv| {
                        if (default_inst == null) prop_default_func = try self.generatePropertyDefaultFunc(dv, class_name);
                        // ★AOT-CODEGEN-026：静态路径数组（Composer `$files`）候选收集
                        if (prop_data.modifiers.is_static) try self.collectStaticIncludeCandidates(dv);
                    }
                    if (prop_data.type) |type_idx| {
                        const tsi = self.resolveTypeNodeToString(type_idx);
                        if (tsi.name.len > 0) {
                            pd_type_name = tsi.name;
                            pd_type_nullable = tsi.nullable;
                        }
                    }

                    try properties.append(self.allocator, .{
                        .name = prop_name,
                        .type_ = prop_type,
                        .default_value = default_inst,
                        .default_func = prop_default_func,
                        .is_static = prop_data.modifiers.is_static,
                        .visibility = visibility,
                        .type_name = pd_type_name,
                        .type_nullable = pd_type_nullable,
                        .has_default = prop_data.default_value != null,
                        .is_readonly = prop_data.modifiers.is_readonly,
                        .attributes = try self.collectAttributes(prop_data.attributes),
                    });

                    try self.generatePropertyDecl(member, class_name);

                    // Generate hook methods for properties with hooks
                    for (prop_data.hooks) |hook_idx| {
                        const hook_node = self.getNode(hook_idx) orelse continue;
                        if (hook_node.tag != .property_hook) continue;
                        const hook_data = hook_node.data.property_hook;
                        const hook_name = self.getString(hook_data.name);
                        // Generate synthetic method: __prop_get_<name> or __prop_set_<name>
                        var method_buf: [256]u8 = undefined;
                        const method_name_str = std.fmt.bufPrint(&method_buf, "__prop_{s}_{s}", .{ hook_name, prop_name }) catch continue;
                        const method_full_name = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ class_name, method_name_str });
                        const hook_func = try self.allocator.create(Function);
                        hook_func.* = Function.init(self.allocator, method_full_name);
                        hook_func.name_owned = true;
                        hook_func.is_method = true;
                        hook_func.class_name = class_name;
                        hook_func.location = self.current_location;
                        if (self.module) |module| {
                            try module.addFunction(hook_func);
                        }
                        try methods.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, method_name_str),
                            .visibility = .public,
                            .is_static = false,
                            .is_abstract = false,
                        });
                        // Generate hook method body
                        const prev_function = self.current_function;
                        const prev_class = self.current_class;
                        const prev_block = self.current_block;
                        const prev_var_registers = self.var_registers;
                        self.current_function = hook_func;
                        self.current_class = class_name;
                        self.var_registers = .empty;
                        self.block_counter = 0;
                        const entry = try hook_func.createBlock("entry");
                        self.setCurrentBlock(entry);
                        // Add $this param
                        try hook_func.addParam(.{ .name = "this", .type_ = Type{ .php_object = class_name }, .has_default = false, .is_variadic = false, .is_reference = false });
                        self.current_has_this_param = true;
                        const param_reg = try self.emitWithResult(.{ .param = .{ .index = 0, .name = "this" } }, Type{ .php_object = class_name });
                        const this_reg = try self.getOrCreateVarRegister("this", .php_value);
                        _ = try self.emit(.{ .store = .{ .ptr = this_reg, .value = param_reg } }, null);
                        try self.putVarRegister("$this", this_reg);
                        // For set hooks, add $value param
                        if (std.mem.eql(u8, hook_name, "set")) {
                            try hook_func.addParam(.{ .name = "$value", .type_ = .php_value, .has_default = false, .is_variadic = false, .is_reference = false });
                            const value_param = try self.emitWithResult(.{ .param = .{ .index = 1, .name = "$value" } }, .php_value);
                            const value_reg = try self.getOrCreateVarRegister("$value", .php_value);
                            _ = try self.emit(.{ .store = .{ .ptr = value_reg, .value = value_param } }, null);
                        }
                        // Generate hook body
                        const body_result = try self.generateExpression(hook_data.body);
                        if (!self.isBlockTerminated()) {
                            self.setTerminator(.{ .ret = body_result });
                        }
                        self.current_has_this_param = false;
                        self.var_registers.deinit(self.allocator);
                        self.var_registers = prev_var_registers;
                        self.current_function = prev_function;
                        self.current_class = prev_class;
                        self.current_block = prev_block;
                    }
                },
                .const_decl => {
                    // 收集常量信息
                    const const_data = member.data.const_decl;
                    const const_name = self.getString(const_data.name);

                    // 提取常量值（支持简单字面量和常量表达式求值）
                    const value_node = self.getNode(const_data.value) orelse continue;
                    const const_value = self.evalConstantExprToTypeDef(value_node);

                    if (const_value) |cv| {
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = cv,
                            .visibility = self.getVisibility(const_data.modifiers),
                        });

                        // 即时写入 constant_cache，使后续常量表达式可引用已定义的常量
                        // （如 TOTAL_TIMEOUT = self::MAX_RETRIES * self::TIMEOUT_MS）
                        // ★F-163（R-324）：仅 public 常量进编译期内联缓存——非 public 常量
                        // 若在编译期内联，其直读会绕过运行期可见性门禁。
                        if (self.getVisibility(const_data.modifiers) == .public) {
                            var key_buf: [256]u8 = undefined;
                            const key = std.fmt.bufPrint(&key_buf, "{s}::{s}", .{ class_name, const_name }) catch {
                                try self.generateClassConstDecl(member, class_name);
                                continue;
                            };
                            const key_owned = try self.allocator.dupe(u8, key);
                            try self.constant_cache.put(self.allocator, key_owned, cv);
                        }
                    } else {
                        // ★F-95-c-b：不可折叠初始化器（E_ALL 等运行期常量）⇒ 类注册期求值
                        const cfunc = try self.generatePropertyDefaultFunc(const_data.value, class_name);
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = .{ .null = {} },
                            .visibility = self.getVisibility(const_data.modifiers),
                            .default_func = cfunc,
                        });
                    }

                    try self.generateClassConstDecl(member, class_name);
                },
                .trait_use => {
                    const tu = member.data.trait_use;
                    for (tu.traits) |tidx| {
                        const tnode = self.getNode(tidx) orelse continue;
                        switch (tnode.tag) {
                            .named_type => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(tnode.data.named_type.name),
                                ),
                            ),
                            .variable => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(tnode.data.variable.name),
                                ),
                            ),
                            .literal_string => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(
                                        tnode.data.literal_string.value,
                                    ),
                                ),
                            ),
                            else => {},
                        }
                    }
                    for (tu.adaptations) |adaptation| {
                        try trait_adaptations.append(
                            self.allocator,
                            try self.lowerTraitAdaptation(adaptation),
                        );
                    }
                },
                else => {},
            }
        }

        // 恢复 current_class
        self.current_class = prev_class_context;

        type_def.methods = try methods.toOwnedSlice(self.allocator);

        // readonly class (PHP 8.2): 所有属性自动 readonly
        if (class_data.modifiers.is_readonly) {
            for (properties.items) |*prop| {
                prop.is_readonly = true;
            }
        }

        type_def.properties = try properties.toOwnedSlice(self.allocator);
        type_def.constants = try constants.toOwnedSlice(self.allocator);
        type_def.traits = try traits.toOwnedSlice(self.allocator);
        type_def.trait_adaptations = try trait_adaptations.toOwnedSlice(
            self.allocator,
        );

        // 收集类上的 PHP attributes (#[...])
        type_def.attributes = try self.collectAttributes(class_data.attributes);

        // 构建常量缓存：O(1) 查找
        for (type_def.constants) |const_info| {
            // ★F-95-c-b：运行期求值的常量不得进编译期缓存（占位值会把读取折叠成 null）
            if (const_info.default_func != null) continue;
            // ★F-163（R-324）：仅 public 进编译期内联缓存（非 public 直读须走运行期门禁）
            if (const_info.visibility != .public) continue;
            var key_buf: [256]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}::{s}", .{ class_name, const_info.name }) catch continue;
            const key_owned = try self.allocator.dupe(u8, key);
            try self.constant_cache.put(self.allocator, key_owned, const_info.value);
        }

        // ★F-24d 第二段：声明交接（须为嵌套声明处理完之后，外层 typedef 才落笔）
        self.last_decl_typedef = type_def;

        // Leave class scope
        self.symbol_table.leaveScope();
    }

    /// Generate IR for interface declaration
    fn generateInterfaceDecl(self: *Self, node: *const Node) !void {
        const iface_data = node.data.container_decl;
        const iface_name = self.getString(iface_data.name);

        // 检查是否与PHP内置接口冲突
        const builtin_interfaces = [_][]const u8{
            "Traversable",
            "Iterator",
            "IteratorAggregate",
            "Throwable",
            "ArrayAccess",
            "Serializable",
            "Closure",
            "Generator",
            "DateTimeInterface",
            "JsonSerializable",
            "Countable",
            "Stringable",
        };

        for (builtin_interfaces) |builtin| {
            if (std.mem.eql(u8, iface_name, builtin)) {
                self.diagnostics.reportWarning(
                    self.current_location,
                    "Skipping redeclaration of built-in interface '{s}'",
                    .{iface_name},
                );
                return;
            }
        }

        // 收集接口继承的其他接口（PHP接口用 extends 继承多个接口）
        // 注意：PHP中接口的extends字段存储的是父接口列表，而implements为空
        var parent_interfaces: std.ArrayList([]const u8) = .empty;
        defer parent_interfaces.deinit(self.allocator);

        // 接口继承：interface C extends A, B { }
        // 在AST中，extends字段可能包含多个父接口（用expr_list）
        if (iface_data.extends) |ext_idx| {
            const ext_node = self.getNode(ext_idx) orelse null;
            if (ext_node) |en| {
                switch (en.tag) {
                    .named_type => {
                        // 单个父接口
                        const parent_name = self.getString(en.data.named_type.name);
                        try parent_interfaces.append(self.allocator, parent_name);
                    },
                    .variable => {
                        // 可能为变量形式
                        const parent_name = self.getString(en.data.variable.name);
                        try parent_interfaces.append(self.allocator, parent_name);
                    },
                    .expr_list => {
                        // 多个父接口：interface C extends A, B { }
                        const list = en.data.expr_list;
                        for (list.exprs) |parent_idx| {
                            const parent_node = self.getNode(parent_idx) orelse continue;
                            const parent_name = switch (parent_node.tag) {
                                .named_type => self.getString(parent_node.data.named_type.name),
                                .variable => self.getString(parent_node.data.variable.name),
                                .literal_string => self.getString(parent_node.data.literal_string.value),
                                else => continue,
                            };
                            try parent_interfaces.append(self.allocator, parent_name);
                        }
                    },
                    .binary_expr => {
                        // 多个父接口被解析为 binary comma: A, B
                        try self.collectCommaNames(ext_idx, &parent_interfaces);
                    },
                    else => {},
                }
            }
        }

        const interfaces_slice = try parent_interfaces.toOwnedSlice(self.allocator);

        // 收集接口常量（接口方法是抽象的，不生成函数体）
        var constants = std.ArrayListUnmanaged(TypeDef.Constant).empty;
        // ★F-156：接口方法也要进入类型元数据（反射可查）；函数体为“调用即抛 Error”的合成函数。
        var methods = std.ArrayListUnmanaged(TypeDef.Method).empty;
        for (iface_data.members) |member_idx| {
            const member = self.getNode(member_idx) orelse continue;
            if (member.tag == .method_decl) {
                var method_meta = try self.getMethodMeta(member, iface_name);
                method_meta.is_abstract = true;
                try methods.append(self.allocator, method_meta);
                try self.generateAbstractMethodFunction(iface_name, method_meta.name);
            }
            if (member.tag == .const_decl) {
                const const_data = member.data.const_decl;
                const const_name = self.getString(const_data.name);
                const value_node = self.getNode(const_data.value) orelse continue;
                const const_value = self.evalConstantExprToTypeDef(value_node);
                if (const_value) |cv| {
                    try constants.append(self.allocator, .{
                        .name = const_name,
                        .value = cv,
                        .visibility = .public,
                    });
                } else {
                    // ★F-95-c-b：接口常量的运行期初始化器
                    const cfunc = try self.generatePropertyDefaultFunc(const_data.value, iface_name);
                    try constants.append(self.allocator, .{
                        .name = const_name,
                        .value = .{ .null = {} },
                        .visibility = .public,
                        .default_func = cfunc,
                    });
                }
            }
        }

        const type_def = try self.allocator.create(TypeDef);
        type_def.* = .{
            .name = iface_name,
            .kind = .interface,
            .parent = null,
            .interfaces = interfaces_slice,
            .traits = &.{},
            .trait_adaptations = &.{},
            .properties = &.{},
            .methods = try self.allocator.dupe(TypeDef.Method, methods.items),
            .constants = try self.allocator.dupe(TypeDef.Constant, constants.items),
            .location = self.current_location,
        };

        if (self.module) |module| {
            try module.addTypeDef(type_def);
        }
        // ★F-24d 第二段：声明交接
        self.last_decl_typedef = type_def;
    }

    /// 递归收集逗号分隔的名称（处理 binary comma 表达式树）
    fn collectCommaNames(self: *Self, idx: Node.Index, list: *std.ArrayList([]const u8)) !void {
        const node = self.getNode(idx) orelse return;
        switch (node.tag) {
            .binary_expr => {
                const bin = node.data.binary_expr;
                if (bin.op == .comma) {
                    try self.collectCommaNames(bin.lhs, list);
                    try self.collectCommaNames(bin.rhs, list);
                } else {
                    try self.appendNameFromNode(node, list);
                }
            },
            else => try self.appendNameFromNode(node, list),
        }
    }

    fn appendNameFromNode(self: *Self, node: *const Node, list: *std.ArrayList([]const u8)) !void {
        const name: ?[]const u8 = switch (node.tag) {
            .named_type => self.getString(node.data.named_type.name),
            .variable => self.getString(node.data.variable.name),
            .literal_string => self.getString(node.data.literal_string.value),
            else => null,
        };
        if (name) |n| try list.append(self.allocator, n);
    }

    /// Generate IR for enum declaration
    fn generateEnumDecl(self: *Self, node: *const Node) !void {
        if (node.tag != .enum_decl) return;
        const enum_data = node.data.container_decl;
        const short_name = self.getString(enum_data.name);
        const enum_name = try self.getFullClassName(short_name);

        var methods = std.ArrayListUnmanaged(TypeDef.Method).empty;
        var constants = std.ArrayListUnmanaged(TypeDef.Constant).empty;
        var enum_cases = std.ArrayListUnmanaged(TypeDef.EnumCase).empty;

        // Resolve backing type from extends field
        var backing_type: ?[]const u8 = null;
        if (enum_data.extends) |ext_idx| {
            const ext_node = self.getNode(ext_idx) orelse null;
            if (ext_node) |en| {
                backing_type = switch (en.tag) {
                    .named_type => self.getString(en.data.named_type.name),
                    else => null,
                };
            }
        }

        // Collect interfaces
        var interfaces = try std.ArrayList([]const u8).initCapacity(
            self.allocator,
            enum_data.implements.len,
        );
        defer interfaces.deinit(self.allocator);
        for (enum_data.implements) |impl_idx| {
            const impl_node = self.getNode(impl_idx) orelse continue;
            const iface_name = switch (impl_node.tag) {
                .named_type => self.getString(impl_node.data.named_type.name),
                .variable => self.getString(impl_node.data.variable.name),
                .literal_string => self.getString(impl_node.data.literal_string.value),
                else => continue,
            };
            const full_iface = try self.resolveClassName(iface_name);
            try interfaces.append(self.allocator, full_iface);
        }
        const interfaces_slice = try interfaces.toOwnedSlice(self.allocator);

        // Create type definition early so methods can reference it
        const type_def = try self.allocator.create(TypeDef);
        type_def.* = .{
            .name = enum_name,
            .kind = .@"enum",
            .parent = null,
            .interfaces = interfaces_slice,
            .traits = &.{},
            .trait_adaptations = &.{},
            .properties = &.{},
            .methods = &.{},
            .constants = &.{},
            .backing_type = backing_type,
            .location = self.current_location,
        };

        if (self.module) |module| {
            try module.addTypeDef(type_def);
        }

        // Register enum in symbol table as a class
        try self.symbol_table.defineClass(
            enum_name,
            null,
            interfaces_slice,
            self.current_location,
        );

        _ = try self.symbol_table.enterScope(.class, enum_name);

        // Process enum members
        for (enum_data.members) |member_idx| {
            const member = self.getNode(member_idx) orelse continue;
            switch (member.tag) {
                .enum_case => {
                    const case_data = member.data.enum_case;
                    const case_name = self.getString(case_data.name);
                    // Extract case value if present
                    // ★F-218（R-325）：改用 evalConstantExprToTypeDef（与枚举内常量同一套折叠器）——
                    //   原白名单只接 literal_*，`-3`（unary_expr）等合法常量表达式静默丢值。
                    var case_value: ?TypeDef.ConstantValue = null;
                    if (case_data.value) |val_idx| {
                        const vn = self.getNode(val_idx);
                        if (vn) |value_node| {
                            case_value = self.evalConstantExprToTypeDef(value_node);
                        }
                    }
                    try enum_cases.append(self.allocator, .{
                        .name = case_name,
                        .value = case_value,
                    });
                },
                .method_decl => {
                    try methods.append(self.allocator, try self.getMethodMeta(member, enum_name));
                    try self.generateMethodDecl(member, enum_name);
                },
                .const_decl => {
                    const const_data = member.data.const_decl;
                    const const_name = self.getString(const_data.name);
                    const value_node = self.getNode(const_data.value) orelse continue;
                    const const_value = self.evalConstantExprToTypeDef(value_node);
                    if (const_value) |cv| {
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = cv,
                            .visibility = self.getVisibility(const_data.modifiers),
                        });
                    } else {
                        // ★F-95-c-b：枚举内常量的运行期初始化器
                        const cfunc = try self.generatePropertyDefaultFunc(const_data.value, enum_name);
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = .{ .null = {} },
                            .visibility = self.getVisibility(const_data.modifiers),
                            .default_func = cfunc,
                        });
                    }
                    try self.generateClassConstDecl(member, enum_name);
                },
                else => {},
            }
        }

        self.symbol_table.leaveScope();

        // Finalize type_def with collected data
        type_def.enum_cases = try self.allocator.dupe(
            TypeDef.EnumCase,
            enum_cases.items,
        );
        type_def.methods = try self.allocator.dupe(
            TypeDef.Method,
            methods.items,
        );
        type_def.constants = try self.allocator.dupe(
            TypeDef.Constant,
            constants.items,
        );
        // ★F-24d 第二段：声明交接
        self.last_decl_typedef = type_def;
    }

    /// Generate IR for trait declaration
    fn generateTraitDecl(self: *Self, node: *const Node) !void {
        const trait_data = node.data.container_decl;
        const short_trait_name = self.getString(trait_data.name);
        const trait_name = try self.getFullClassName(short_trait_name);

        var methods = std.ArrayListUnmanaged(TypeDef.Method).empty;
        var properties = std.ArrayListUnmanaged(TypeDef.Property).empty;
        var constants = std.ArrayListUnmanaged(TypeDef.Constant).empty;
        var traits = std.ArrayListUnmanaged([]const u8).empty;
        var trait_adaptations = std.ArrayListUnmanaged(TypeDef.TraitAdaptation).empty;

        const type_def = try self.allocator.create(TypeDef);
        type_def.* = .{
            .name = trait_name,
            .kind = .trait,
            .parent = null,
            .interfaces = &.{},
            .traits = &.{},
            .trait_adaptations = &.{},
            .properties = &.{},
            .methods = &.{},
            .constants = &.{},
            .location = self.current_location,
        };

        if (self.module) |module| {
            try module.addTypeDef(type_def);
        }

        _ = try self.symbol_table.enterScope(.class, trait_name);
        defer self.symbol_table.leaveScope();

        for (trait_data.members) |member_idx| {
            const member = self.getNode(member_idx) orelse continue;
            switch (member.tag) {
                .method_decl => {
                    try methods.append(self.allocator, try self.getMethodMeta(member, trait_name));
                    const prev_in_trait = self.is_in_trait;
                    self.is_in_trait = true;
                    defer self.is_in_trait = prev_in_trait;
                    try self.generateMethodDecl(member, trait_name);
                },
                .property_decl => {
                    const prop_data = member.data.property_decl;
                    const prop_name = self.getString(prop_data.name);
                    const prop_type = if (prop_data.type) |t| try self.resolveTypeNode(t) else .php_value;
                    const default_inst = if (prop_data.default_value) |dv| try self.tryMakeConstInstruction(dv) else null;

                    const visibility: TypeDef.Visibility = if (prop_data.modifiers.is_private)
                        .private
                    else if (prop_data.modifiers.is_protected)
                        .protected
                    else
                        .public;

                    var tp_type_name: ?[]const u8 = null;
                    var tp_type_nullable: bool = false;
                    var prop_default_func: ?[]const u8 = null;
                    if (prop_data.default_value) |dv| {
                        if (default_inst == null) prop_default_func = try self.generatePropertyDefaultFunc(dv, trait_name);
                    }
                    if (prop_data.type) |type_idx| {
                        const tsi = self.resolveTypeNodeToString(type_idx);
                        if (tsi.name.len > 0) {
                            tp_type_name = tsi.name;
                            tp_type_nullable = tsi.nullable;
                        }
                    }

                    try properties.append(self.allocator, .{
                        .name = prop_name,
                        .type_ = prop_type,
                        .default_value = default_inst,
                        .default_func = prop_default_func,
                        .is_static = prop_data.modifiers.is_static,
                        .visibility = visibility,
                        .type_name = tp_type_name,
                        .type_nullable = tp_type_nullable,
                        .has_default = prop_data.default_value != null,
                        .is_readonly = prop_data.modifiers.is_readonly,
                    });

                    try self.generatePropertyDecl(member, trait_name);
                },
                .const_decl => {
                    const const_data = member.data.const_decl;
                    const const_name = self.getString(const_data.name);
                    const value_node = self.getNode(const_data.value) orelse continue;
                    const const_value = self.evalConstantExprToTypeDef(value_node);

                    if (const_value) |cv| {
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = cv,
                            .visibility = self.getVisibility(const_data.modifiers),
                        });
                    } else {
                        // ★F-95-c-b：trait 常量的运行期初始化器（组合进类时由类注册点求值）
                        const cfunc = try self.generatePropertyDefaultFunc(const_data.value, trait_name);
                        try constants.append(self.allocator, .{
                            .name = const_name,
                            .value = .{ .null = {} },
                            .visibility = self.getVisibility(const_data.modifiers),
                            .default_func = cfunc,
                        });
                    }

                    try self.generateClassConstDecl(member, trait_name);
                },
                .trait_use => {
                    const tu = member.data.trait_use;
                    for (tu.traits) |tidx| {
                        const tnode = self.getNode(tidx) orelse continue;
                        switch (tnode.tag) {
                            .named_type => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(tnode.data.named_type.name),
                                ),
                            ),
                            .variable => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(tnode.data.variable.name),
                                ),
                            ),
                            .literal_string => try traits.append(
                                self.allocator,
                                try self.resolveClassName(
                                    self.getString(
                                        tnode.data.literal_string.value,
                                    ),
                                ),
                            ),
                            else => {},
                        }
                    }
                    for (tu.adaptations) |adaptation| {
                        try trait_adaptations.append(
                            self.allocator,
                            try self.lowerTraitAdaptation(adaptation),
                        );
                    }
                },
                else => {},
            }
        }

        type_def.methods = try methods.toOwnedSlice(self.allocator);
        type_def.properties = try properties.toOwnedSlice(self.allocator);
        type_def.constants = try constants.toOwnedSlice(self.allocator);
        type_def.traits = try traits.toOwnedSlice(self.allocator);
        type_def.trait_adaptations = try trait_adaptations.toOwnedSlice(
            self.allocator,
        );
        // ★F-24d 第二段：声明交接
        self.last_decl_typedef = type_def;
    }

    /// 将 AST 类型节点转换为 PHP 类型字符串表示（用于 Reflection API 元数据）
    /// 返回值: (类型字符串, 是否nullable)
    fn resolveTypeNodeToString(self: *const Self, type_index: Node.Index) struct { name: []const u8, nullable: bool } {
        const type_node = self.getNode(type_index) orelse return .{ .name = "", .nullable = false };
        switch (type_node.tag) {
            .named_type => {
                return .{ .name = self.getString(type_node.data.named_type.name), .nullable = false };
            },
            .nullable_type => {
                const inner = self.resolveTypeNodeToString(type_node.data.nullable_type.inner);
                return .{ .name = inner.name, .nullable = true };
            },
            .union_type => {
                // 拼接 union type: "int|string"
                var buf = std.ArrayListUnmanaged(u8).empty;
                for (type_node.data.union_type.types, 0..) |t, i| {
                    if (i > 0) buf.append(self.allocator, '|') catch {};
                    const sub = self.resolveTypeNodeToString(t);
                    buf.appendSlice(self.allocator, sub.name) catch {};
                }
                const result = self.allocator.dupe(u8, buf.items) catch "";
                buf.deinit(self.allocator);
                // union 包含 null 时视为 nullable
                const has_null = for (type_node.data.union_type.types) |t| {
                    const sub = self.resolveTypeNodeToString(t);
                    if (std.mem.eql(u8, sub.name, "null")) break true;
                } else false;
                return .{ .name = result, .nullable = has_null };
            },
            .intersection_type => {
                // 拼接 intersection type: "Countable&Traversable"
                var buf = std.ArrayListUnmanaged(u8).empty;
                for (type_node.data.intersection_type.types, 0..) |t, i| {
                    if (i > 0) buf.append(self.allocator, '&') catch {};
                    const sub = self.resolveTypeNodeToString(t);
                    buf.appendSlice(self.allocator, sub.name) catch {};
                }
                const result = self.allocator.dupe(u8, buf.items) catch "";
                buf.deinit(self.allocator);
                return .{ .name = result, .nullable = false };
            },
            else => return .{ .name = "", .nullable = false },
        }
    }

    /// 从 AST 属性节点索引数组收集 TypeDef.Attribute 数组
    fn collectAttributes(self: *Self, attr_indices: []const ast.Node.Index) ![]const TypeDef.Attribute {
        if (attr_indices.len == 0) return &.{};
        var attrs = std.ArrayListUnmanaged(TypeDef.Attribute).empty;
        for (attr_indices) |attr_idx| {
            const attr_node = self.getNode(attr_idx) orelse continue;
            if (attr_node.tag != .attribute) continue;
            const attr_data = attr_node.data.attribute;
            const attr_name = self.getString(attr_data.name);
            var arg_strs = std.ArrayListUnmanaged([]const u8).empty;
            for (attr_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                const val = self.getConstantValue(arg_node);
                if (val) |cv| {
                    if (cv.string_val) |s| {
                        try arg_strs.append(self.allocator, s);
                    } else if (cv.int_val) |iv| {
                        const s = try std.fmt.allocPrint(self.allocator, "{d}", .{iv});
                        try arg_strs.append(self.allocator, s);
                    } else if (cv.float_val) |fv| {
                        const s = try std.fmt.allocPrint(self.allocator, "{d}", .{fv});
                        try arg_strs.append(self.allocator, s);
                    } else if (cv.bool_val) |bv| {
                        const s = if (bv) "true" else "false";
                        try arg_strs.append(self.allocator, s);
                    } else if (cv.is_null) {
                        try arg_strs.append(self.allocator, "null");
                    }
                }
            }
            try attrs.append(self.allocator, .{
                .name = attr_name,
                .args = try arg_strs.toOwnedSlice(self.allocator),
            });
        }
        return try attrs.toOwnedSlice(self.allocator);
    }

    fn getMethodMeta(self: *Self, node: *const Node, class_name: []const u8) !TypeDef.Method {
        const method_data = node.data.method_decl;
        // 统计参数信息
        var param_count: u16 = 0;
        var required_params: u16 = 0;
        var param_name_list = std.ArrayListUnmanaged([]const u8).empty;
        var param_type_list = std.ArrayListUnmanaged([]const u8).empty;
        var param_nullable_list = std.ArrayListUnmanaged(bool).empty;
        // ★F-155：变参位（与 param_names 同序；反射 isVariadic 与 has_default 均依赖它）
        var param_variadic_list = std.ArrayListUnmanaged(bool).empty;
        // AOT-CODEGEN-012 F-118：与 param_names 同序收集默认值常量指令（折叠不出 ⇒ null）
        var param_default_list = std.ArrayListUnmanaged(?*Instruction).empty;
        var param_default_funcs = std.ArrayListUnmanaged(?[]const u8).empty;
        for (method_data.params) |param_idx| {
            if (self.getNode(param_idx)) |param_node| {
                if (param_node.tag == .parameter) {
                    param_count += 1;
                    if (param_node.data.parameter.default_value == null and !param_node.data.parameter.is_variadic) {
                        required_params += 1;
                    }
                    const raw_pname = self.getString(param_node.data.parameter.name);
                    // PHP ReflectionParameter::getName() 返回不带 $ 的参数名
                    const pname = if (raw_pname.len > 0 and raw_pname[0] == '$') raw_pname[1..] else raw_pname;
                    param_name_list.append(self.allocator, pname) catch {};
                    // AOT-CODEGEN-012 F-118：默认值复用属性侧同一个 helper（`tryMakeConstInstruction`，
                    //   含一元／二元常量表达式与数组字面量），禁在此另写第二套折叠逻辑。
                    const pdefault_inst: ?*Instruction = if (param_node.data.parameter.default_value) |dv|
                        (self.tryMakeConstInstruction(dv) catch null)
                    else
                        null;
                    param_default_list.append(self.allocator, pdefault_inst) catch {};
                    // ★F-118b：折叠不出的默认值（`new` 初始化器等）合成零参函数；反射每次取值时重新求值。
                    var pdefault_func: ?[]const u8 = null;
                    if (pdefault_inst == null) {
                        if (param_node.data.parameter.default_value) |dv| {
                            pdefault_func = try self.generatePropertyDefaultFunc(dv, class_name);
                        }
                    }
                    param_default_funcs.append(self.allocator, pdefault_func) catch {};
                    param_variadic_list.append(self.allocator, param_node.data.parameter.is_variadic) catch {};
                    // 提取参数类型信息
                    if (param_node.data.parameter.type) |type_idx| {
                        const type_info = self.resolveTypeNodeToString(type_idx);
                        const norm_pt = self.normalizeClassTypeName(type_info.name) catch type_info.name;
                        param_type_list.append(self.allocator, norm_pt) catch {};
                        // nullable: 显式 ?Type 或无默认值时由类型决定
                        param_nullable_list.append(self.allocator, type_info.nullable) catch {};
                    } else {
                        // 无类型声明
                        param_type_list.append(self.allocator, "") catch {};
                        param_nullable_list.append(self.allocator, true) catch {}; // 无类型声明时允许 null
                    }
                }
            }
        }
        // 提取返回类型
        var ret_type: ?[]const u8 = null;
        var ret_nullable: bool = false;
        if (method_data.return_type) |rt_idx| {
            const rt_info = self.resolveTypeNodeToString(rt_idx);
            const rt_mn = self.normalizeClassTypeName(rt_info.name) catch rt_info.name;
            if (rt_mn.len > 0) {
                ret_type = rt_mn;
                ret_nullable = rt_info.nullable;
            }
        }
        return .{
            .name = self.getString(method_data.name),
            .visibility = self.getVisibility(method_data.modifiers),
            .is_static = method_data.modifiers.is_static,
            .is_abstract = method_data.modifiers.is_abstract,
            .is_final = method_data.modifiers.is_final,
            .param_count = param_count,
            .required_params = required_params,
            .param_names = self.allocator.dupe([]const u8, param_name_list.items) catch &.{},
            .param_types = self.allocator.dupe([]const u8, param_type_list.items) catch &.{},
            .param_nullable = self.allocator.dupe(bool, param_nullable_list.items) catch &.{},
            .param_variadic = self.allocator.dupe(bool, param_variadic_list.items) catch &.{},
            .param_defaults = self.allocator.dupe(?*Instruction, param_default_list.items) catch &.{},
            .param_default_funcs = self.allocator.dupe(?[]const u8, param_default_funcs.items) catch &.{},
            .return_type = ret_type,
            .return_nullable = ret_nullable,
            .attributes = try self.collectAttributes(method_data.attributes),
        };
    }

    fn getVisibility(
        self: *Self,
        modifiers: Node.Modifier,
    ) TypeDef.Visibility {
        _ = self;
        if (modifiers.is_private) return .private;
        if (modifiers.is_protected) return .protected;
        return .public;
    }

    fn lowerTraitAdaptation(
        self: *Self,
        adaptation: ast.TraitAdaptation,
    ) !TypeDef.TraitAdaptation {
        return switch (adaptation) {
            .insteadof => |data| blk: {
                var excluded_traits = std.ArrayListUnmanaged([]const u8).empty;
                for (data.excluded_traits) |excluded_trait_id| {
                    try excluded_traits.append(
                        self.allocator,
                        try self.resolveClassName(
                            self.getString(excluded_trait_id),
                        ),
                    );
                }
                break :blk .{
                    .insteadof = .{
                        .preferred = try self.lowerTraitMethodRef(
                            data.preferred,
                        ),
                        .excluded_traits = try excluded_traits.toOwnedSlice(
                            self.allocator,
                        ),
                    },
                };
            },
            .alias => |data| .{
                .alias = .{
                    .original = try self.lowerTraitMethodRef(data.original),
                    .alias = if (data.alias) |alias_id|
                        self.getString(alias_id)
                    else
                        null,
                    .visibility = if (data.visibility) |visibility|
                        self.lowerTraitVisibility(visibility)
                    else
                        null,
                },
            },
        };
    }

    fn lowerTraitMethodRef(
        self: *Self,
        method_ref: ast.TraitMethodReference,
    ) !TypeDef.TraitMethodRef {
        return .{
            .trait_name = if (method_ref.trait_name) |trait_name|
                try self.resolveClassName(self.getString(trait_name))
            else
                null,
            .method_name = self.getString(method_ref.method_name),
        };
    }

    fn lowerTraitVisibility(
        self: *Self,
        visibility: ast.TraitVisibility,
    ) TypeDef.Visibility {
        _ = self;
        return switch (visibility) {
            .public => .public,
            .protected => .protected,
            .private => .private,
        };
    }

    /// Generate IR for method declaration
    fn generateMethodDecl(self: *Self, node: *const Node, class_name: []const u8) !void {
        const method_data = node.data.method_decl;
        const method_name = self.getString(method_data.name);

        // ★F-156-c：抽象类方法（无 body）也必须“调用即抛 Error”，不能生成静默返回 null 的函数体。
        if (method_data.modifiers.is_abstract and method_data.body == null) {
            try self.generateAbstractMethodFunction(class_name, method_name);
            return;
        }

        // Create function with mangled name
        var buf: [256]u8 = undefined;
        const full_name = std.fmt.bufPrint(&buf, "{s}::{s}", .{ class_name, method_name }) catch method_name;
        const name_copy = try self.allocator.dupe(u8, full_name);

        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, name_copy);
        func.name_owned = true; // 标记name需要释放
        func.is_method = true;
        func.class_name = class_name;
        func.returns_reference = method_data.returns_reference;
        func.location = self.current_location;

        if (self.module) |module| {
            try module.addFunction(func);
        }

        // Generate method body if present
        if (method_data.body) |body_idx| {
            const prev_function = self.current_function;
            const prev_php_return_type = self.current_php_return_type;
            const prev_class = self.current_class;
            const prev_block = self.current_block;
            const prev_var_registers = self.var_registers;
            const prev_entry_allocas = self.entry_allocas;
            const prev_ref_vars = self.ref_vars;
            const prev_ref_source_name = self.ref_source_name;
            const prev_reference_params = self.reference_params;
            const prev_try_stack = self.try_stack;
            const prev_finally_stack = self.finally_stack;

            self.current_function = func;
            // Resolve PHP return type name
            self.current_php_return_type = null;
            if (method_data.return_type) |rt_idx| {
                const rt_info = self.resolveTypeNodeToString(rt_idx);
                const rt_mv = self.normalizeClassTypeName(rt_info.name) catch rt_info.name;
                if (rt_mv.len > 0) {
                    func.php_return_type = rt_mv;
                    func.php_return_nullable = rt_info.nullable;
                    self.current_php_return_type = rt_mv;
                }
            }
            self.current_class = class_name;
            self.var_registers = .empty;
            self.ref_vars = .empty;
            self.ref_source_name = null;
            self.reference_params = .{};
            self.entry_allocas = .empty;
            self.block_counter = 0;
            // 方法是独立作用域：清除父作用域的 try/catch 上下文
            self.try_stack = .empty;
            self.finally_stack = .empty;

            const entry = try func.createBlock("entry");
            self.setCurrentBlock(entry);

            // Add $this parameter for non-static methods
            if (!method_data.modifiers.is_static) {
                try func.addParam(.{
                    .name = "this",
                    .type_ = Type{ .php_object = class_name },
                    .has_default = false,
                    .is_variadic = false,
                    .is_reference = false,
                });

                self.current_has_this_param = true; // 设置标志

                // Emit param instruction
                const param_reg = try self.emitWithResult(.{ .param = .{ .index = 0, .name = "this" } }, Type{ .php_object = class_name });

                // 同时注册$this变量，以便在方法体中通过$this访问
                const this_reg = try self.getOrCreateVarRegister("this", .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = this_reg, .value = param_reg } }, null);

                try self.putVarRegister("$this", this_reg);
            }

            // Process parameters
            try self.generateParameters(method_data.params);

            // Constructor promotion: emit $this->prop = $param for promoted params
            if (std.mem.eql(u8, method_name, "__construct") and !method_data.modifiers.is_static) {
                for (method_data.params) |param_idx| {
                    const pn = self.getNode(param_idx) orelse continue;
                    if (pn.tag != .parameter) continue;
                    const pd = pn.data.parameter;
                    if (!pd.is_promoted) continue;
                    const pname_raw = self.getString(pd.name);
                    // Strip '$' prefix: param is "$x" but property is "x"
                    const prop_name = if (pname_raw.len > 0 and pname_raw[0] == '$')
                        pname_raw[1..]
                    else
                        pname_raw;
                    // Load parameter value (param register uses "$x" key)
                    const param_val = blk: {
                        if (self.getVarRegister(pname_raw)) |reg| {
                            break :blk try self.emitWithResult(.{ .load = .{ .ptr = reg, .type_ = .php_value } }, .php_value);
                        }
                        break :blk try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    };
                    // Load $this
                    const this_val = blk: {
                        if (self.getVarRegister("this")) |reg| {
                            break :blk try self.emitWithResult(.{ .load = .{ .ptr = reg, .type_ = .php_value } }, .php_value);
                        }
                        break :blk try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    };
                    // Set property on $this (without '$' prefix)
                    _ = try self.emit(.{ .property_set = .{ .object = this_val, .property_name = prop_name, .value = param_val } }, null);
                }
            }

            // Generate body
            try self.generateStatement(body_idx);

            if (!self.isBlockTerminated()) {
                // never 返回类型：方法不应正常返回
                if (self.current_php_return_type) |rt| {
                    if (std.mem.eql(u8, rt, "never")) {
                        const fn_name = self.current_function.?.name;
                        const fn_name_id = self.module.?.internString(fn_name) catch 0;
                        const fn_name_reg = try self.emitWithResult(.{ .const_string = fn_name_id }, .php_value);
                        _ = try self.emit(.{ .call = .{ .func_name = "php_never_return", .args = &.{fn_name_reg}, .return_type = .php_value } }, null);
                    }
                }
                self.setTerminator(.{ .ret = null });
            }

            try self.flushEntryAllocas(entry);

            self.current_has_this_param = false; // 重置标志
            self.var_registers.deinit(self.allocator);
            self.entry_allocas.deinit(self.allocator);
            self.ref_vars.deinit(self.allocator);
            self.reference_params.deinit(self.allocator);
            self.try_stack.deinit(self.allocator);
            self.try_stack = prev_try_stack;
            self.finally_stack.deinit(self.allocator);
            self.finally_stack = prev_finally_stack;
            self.var_registers = prev_var_registers;
            self.entry_allocas = prev_entry_allocas;
            self.ref_vars = prev_ref_vars;
            self.ref_source_name = prev_ref_source_name;
            self.reference_params = prev_reference_params;
            self.current_function = prev_function;
            self.current_php_return_type = prev_php_return_type;
            self.current_class = prev_class;
            self.current_block = prev_block;
        }
    }

    /// Generate IR for property declaration
    /// 注意：属性的 TypeDef.Property 已在 generateClassDecl/generateTraitDecl 的调用方通过
    /// properties.append 添加，此函数仅负责符号表注册。
    fn generatePropertyDecl(self: *Self, node: *const Node, class_name: []const u8) !void {
        _ = class_name;
        const prop_data = node.data.property_decl;
        const prop_name = self.getString(prop_data.name);

        // Register property in symbol table
        var prop_type: InferredType = .dynamic;
        if (prop_data.type) |type_idx| {
            const ir_type = try self.resolveTypeNode(type_idx);
            prop_type = .{ .concrete = irTypeToConcreteType(ir_type) };
        }

        try self.symbol_table.defineVariable(prop_name, prop_type, self.current_location);
    }

    /// Generate IR for class constant declaration
    fn generateClassConstDecl(self: *Self, node: *const Node, class_name: []const u8) !void {
        _ = class_name;
        const const_data = node.data.const_decl;
        const const_name = self.getString(const_data.name);

        // 类常量在 AOT 模式下作为静态属性处理，不需要生成 IR
        // 值会在代码生成阶段直接内联
        _ = const_data.value;

        // Register constant in symbol table
        try self.symbol_table.defineConstant(const_name, .dynamic, self.current_location);
    }

    /// Generate IR for if statement
    fn generateIfStmt(self: *Self, node: *const Node) !void {
        const if_data = node.data.if_stmt;

        // Generate condition
        const cond_reg = try self.generateExpression(if_data.condition);

        // Create blocks
        const then_block = try self.createBlock("if_then");
        const else_block = if (if_data.else_branch != null)
            try self.createBlock("if_else")
        else
            null;
        const merge_block = try self.createBlock("if_merge");
        self.setTerminator(.{ .cond_br = .{
            .cond = cond_reg,
            .then_block = then_block,
            .else_block = else_block orelse merge_block,
        } });

        // Generate then branch
        self.setCurrentBlock(then_block);
        try self.generateStatement(if_data.then_branch);
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = merge_block });
        }

        // Generate else branch if present
        if (if_data.else_branch) |else_idx| {
            self.setCurrentBlock(else_block.?);
            try self.generateStatement(else_idx);
            if (!self.isBlockTerminated()) {
                self.setTerminator(.{ .br = merge_block });
            }
        }

        // Continue in merge block
        self.setCurrentBlock(merge_block);
    }

    /// Generate IR for while statement
    fn generateWhileStmt(self: *Self, node: *const Node) !void {
        const while_data = node.data.while_stmt;

        // Create blocks
        const cond_block = try self.createBlock("while_cond");
        const body_block = try self.createBlock("while_body");
        const exit_block = try self.createBlock("while_exit");

        // Jump to condition
        self.setTerminator(.{ .br = cond_block });

        // Push loop context
        try self.loop_stack.append(self.allocator, .{
            .break_block = exit_block,
            .continue_block = cond_block,
        });

        // Generate condition
        self.setCurrentBlock(cond_block);
        const cond_reg = try self.generateExpression(while_data.condition);
        self.setTerminator(.{ .cond_br = .{
            .cond = cond_reg,
            .then_block = body_block,
            .else_block = exit_block,
        } });

        // Generate body
        self.setCurrentBlock(body_block);
        try self.generateStatement(while_data.body);
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = cond_block });
        }

        // Pop loop context
        _ = self.loop_stack.pop();

        // Continue in exit block
        self.setCurrentBlock(exit_block);
    }

    fn generateDoWhileStmt(self: *Self, node: *const Node) !void {
        const do_while_data = node.data.do_while_stmt;

        const body_block = try self.createBlock("do_while_body");
        const cond_block = try self.createBlock("do_while_cond");
        const exit_block = try self.createBlock("do_while_exit");

        // Jump to body first (do-while always executes once)
        self.setTerminator(.{ .br = body_block });

        try self.loop_stack.append(self.allocator, .{
            .break_block = exit_block,
            .continue_block = cond_block,
        });

        // Generate body
        self.setCurrentBlock(body_block);
        try self.generateStatement(do_while_data.body);
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = cond_block });
        }

        // Generate condition
        self.setCurrentBlock(cond_block);
        const cond_reg = try self.generateExpression(do_while_data.condition);
        self.setTerminator(.{ .cond_br = .{
            .cond = cond_reg,
            .then_block = body_block,
            .else_block = exit_block,
        } });

        _ = self.loop_stack.pop();
        self.setCurrentBlock(exit_block);
    }

    /// Generate IR for for statement
    fn generateForStmt(self: *Self, node: *const Node) !void {
        const for_data = node.data.for_stmt;

        // 如果当前块已有指令，创建新块用于 init
        const need_init_block = if (self.current_block) |block|
            block.instructions.items.len > 0
        else
            false;

        var init_block: ?*BasicBlock = null;
        if (need_init_block) {
            init_block = try self.createBlock("for_init");
            self.setTerminator(.{ .br = init_block.? });
            self.setCurrentBlock(init_block.?);
        }

        // Generate init in current block (or new init block)
        if (for_data.init) |init_idx| {
            try self.generateStatement(init_idx);
        }

        // Create blocks
        const cond_block = try self.createBlock("for_cond");
        const body_block = try self.createBlock("for_body");
        const loop_block = try self.createBlock("for_loop");
        const exit_block = try self.createBlock("for_exit");

        // Jump to condition from current block
        self.setTerminator(.{ .br = cond_block });

        // Push loop context
        try self.loop_stack.append(self.allocator, .{
            .break_block = exit_block,
            .continue_block = loop_block,
        });

        // Generate condition
        self.setCurrentBlock(cond_block);
        if (for_data.condition) |cond_idx| {
            const cond_reg = try self.generateExpression(cond_idx);
            // 条件可能生成了新块（如短路逻辑），使用当前块设置终止符
            self.setTerminator(.{ .cond_br = .{
                .cond = cond_reg,
                .then_block = body_block,
                .else_block = exit_block,
            } });
        } else {
            // Infinite loop if no condition
            self.setTerminator(.{ .br = body_block });
        }

        // Generate body
        self.setCurrentBlock(body_block);
        try self.generateStatement(for_data.body);

        // 检查 body_block 是否已终止
        const body_terminated = body_block.terminator != null;

        if (!body_terminated) {
            self.setCurrentBlock(body_block);
            self.setTerminator(.{ .br = loop_block });
        } else {
            self.setTerminator(.{ .br = loop_block });
        }

        // Generate loop expression
        self.setCurrentBlock(loop_block);
        if (for_data.loop) |loop_idx| {
            _ = try self.generateExpression(loop_idx);
        }
        self.setTerminator(.{ .br = cond_block });

        // Pop loop context
        _ = self.loop_stack.pop();

        // Continue in exit block
        self.setCurrentBlock(exit_block);
    }

    /// Generate IR for for-range statement
    fn generateForRangeStmt(self: *Self, node: *const Node) !void {
        const range_data = node.data.for_range_stmt;

        // Get count
        const count_reg = try self.generateExpression(range_data.count);

        // Create counter variable
        const counter_reg = try self.emitWithResult(.{ .const_int = 0 }, .i64);

        // Create blocks
        const cond_block = try self.createBlock("range_cond");
        const body_block = try self.createBlock("range_body");
        const exit_block = try self.createBlock("range_exit");

        self.setTerminator(.{ .br = cond_block });

        try self.loop_stack.append(self.allocator, .{
            .break_block = exit_block,
            .continue_block = cond_block,
        });

        // Condition: counter < count
        self.setCurrentBlock(cond_block);
        const cond_reg = try self.emitWithResult(.{ .lt = .{ .lhs = counter_reg, .rhs = count_reg } }, .php_value);
        self.setTerminator(.{ .cond_br = .{
            .cond = cond_reg,
            .then_block = body_block,
            .else_block = exit_block,
        } });

        // Body
        self.setCurrentBlock(body_block);
        if (range_data.variable) |var_idx| {
            const var_node = self.getNode(var_idx);
            if (var_node != null and var_node.?.tag == .variable) {
                const var_name = self.getString(var_node.?.data.variable.name);
                const var_reg = try self.getOrCreateVarRegister(var_name, .i64);
                _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = counter_reg } }, null);
            }
        }
        try self.generateStatement(range_data.body);
        if (!self.isBlockTerminated()) {
            // Increment counter
            const one_reg = try self.emitWithResult(.{ .const_int = 1 }, .i64);
            _ = try self.emitWithResult(.{ .add = .{ .lhs = counter_reg, .rhs = one_reg } }, .i64);
            self.setTerminator(.{ .br = cond_block });
        }

        _ = self.loop_stack.pop();
        self.setCurrentBlock(exit_block);
    }

    /// Generate IR for foreach statement
    fn generateForeachStmt(self: *Self, node: *const Node) !void {
        const foreach_data = node.data.foreach_stmt;

        // Get iterable
        const iterable_reg = try self.generateExpression(foreach_data.iterable);

        // Create blocks - 添加cleanup块确保迭代器总是被释放
        const cond_block = try self.createBlock("foreach_cond");
        const body_block = try self.createBlock("foreach_body");
        const increment_block = try self.createBlock("foreach_increment");
        const cleanup_block = try self.createBlock("foreach_cleanup");
        const exit_block = try self.createBlock("foreach_exit");

        // Initialize iterator
        const iter_args = try self.allocator.alloc(Register, 1);
        iter_args[0] = iterable_reg;

        // 对于引用迭代器，额外retain数组确保生命周期
        var array_backup: ?Register = null;
        if (foreach_data.value_by_ref) {
            // 保存数组引用
            array_backup = iterable_reg;
        }

        // 根据是否引用选择不同的初始化函数
        // by-value foreach 使用 php_array_iter_init_snapshot（快照），保证 PHP 语义正确：
        // foreach ($arr as $val) 在 PHP 中操作数组副本，迭代期间修改原数组不影响遍历
        const init_func = if (foreach_data.value_by_ref) "php_array_iter_init_ref" else "php_array_iter_init_snapshot";
        const iter_addr = try self.emitWithResult(.{
            .call = .{
                .func_name = init_func,
                .args = iter_args,
                .return_type = .php_value,
            },
        }, .php_value);

        // Alloc iterator storage (to update it in increment)
        const php_value_type_ptr = try self.allocator.create(Type);
        php_value_type_ptr.* = Type{ .php_value = {} };
        const iter_ptr_type = Type{ .ptr = php_value_type_ptr };
        const iter_ptr = try self.emitWithResult(.{ .alloca = .{ .type_ = .php_value, .count = 1 } }, iter_ptr_type);

        _ = try self.emit(.{ .store = .{ .ptr = iter_ptr, .value = iter_addr } }, null);

        // Jump to condition check
        self.setTerminator(.{ .br = cond_block });

        // Push loop context for break/continue - break和continue都跳转到cleanup
        try self.loop_stack.append(self.allocator, .{
            .break_block = cleanup_block,
            .continue_block = increment_block,
        });

        // Condition check: php_array_iter_valid(iter)
        self.setCurrentBlock(cond_block);
        const curr_iter = try self.emitWithResult(.{ .load = .{ .ptr = iter_ptr, .type_ = .php_value } }, .php_value);

        const valid_args = try self.allocator.alloc(Register, 1);
        valid_args[0] = curr_iter;

        const valid_val = try self.emitWithResult(.{ .call = .{
            .func_name = "php_array_iter_valid",
            .args = valid_args,
            .return_type = .php_value,
        } }, .php_value);

        // 循环结束时跳转到cleanup，而不是直接跳转到exit
        self.setTerminator(.{ .cond_br = .{
            .cond = valid_val,
            .then_block = body_block,
            .else_block = cleanup_block,
        } });

        // Body
        self.setCurrentBlock(body_block);
        // Load iter again (SSA)
        const body_iter = try self.emitWithResult(.{ .load = .{ .ptr = iter_ptr, .type_ = .php_value } }, .php_value);

        // Get key if needed
        if (foreach_data.key) |key_idx| {
            const key_node = self.getNode(key_idx);
            if (key_node != null and key_node.?.tag == .variable) {
                const key_name = self.getString(key_node.?.data.variable.name);

                const key_args = try self.allocator.alloc(Register, 1);
                key_args[0] = body_iter;

                const key_val = try self.emitWithResult(.{ .call = .{
                    .func_name = "php_array_iter_key",
                    .args = key_args,
                    .return_type = .php_value,
                } }, .php_value);

                try self.emitVariableStore(key_name, key_val);
            }
        }

        // Get value
        const value_node = self.getNode(foreach_data.value);
        if (value_node != null and value_node.?.tag == .variable) {
            const value_name = self.getString(value_node.?.data.variable.name);

            // 如果是引用，先标记变量为引用变量（在创建 alloca 之前）
            if (foreach_data.value_by_ref) {
                try self.putRefVar(value_name);
            }

            const val_args = try self.allocator.alloc(Register, 1);
            val_args[0] = body_iter;

            // 根据是否是引用选择不同的函数
            const func_name = if (foreach_data.value_by_ref) "php_array_iter_value_ref" else "php_array_iter_value";

            const val_val = try self.emitWithResult(.{ .call = .{
                .func_name = func_name,
                .args = val_args,
                .return_type = .php_value,
            } }, .php_value);

            try self.emitVariableStore(value_name, val_val);
        } else if (value_node != null and (value_node.?.tag == .array_init or value_node.?.tag == .list_assignment)) {
            // List destructuring: foreach ($arr as [$x, $y])
            const val_args = try self.allocator.alloc(Register, 1);
            val_args[0] = body_iter;
            const val_val = try self.emitWithResult(.{ .call = .{
                .func_name = "php_array_iter_value",
                .args = val_args,
                .return_type = .php_value,
            } }, .php_value);
            // 解构赋值
            try self.generateForeachListDestructure(val_val, foreach_data.value);
        }

        // Generate loop body
        try self.generateStatement(foreach_data.body);

        // Jump to increment block if not terminated
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = increment_block });
        }

        // Increment block: increment iterator
        self.setCurrentBlock(increment_block);
        const inc_iter = try self.emitWithResult(.{ .load = .{ .ptr = iter_ptr, .type_ = .php_value } }, .php_value);

        const next_args = try self.allocator.alloc(Register, 1);
        next_args[0] = inc_iter;

        const next_iter = try self.emitWithResult(.{ .call = .{
            .func_name = "php_array_iter_next",
            .args = next_args,
            .return_type = .php_value,
        } }, .php_value);
        _ = try self.emit(.{ .store = .{ .ptr = iter_ptr, .value = next_iter } }, null);

        self.setTerminator(.{ .br = cond_block });

        // Cleanup block - 所有退出路径都经过这里
        _ = self.loop_stack.pop();
        self.setCurrentBlock(cleanup_block);

        // Cleanup iterator
        const cleanup_iter = try self.emitWithResult(.{ .load = .{ .ptr = iter_ptr, .type_ = .php_value } }, .php_value);

        const free_args = try self.allocator.alloc(Register, 1);
        free_args[0] = cleanup_iter;

        _ = try self.emit(.{ .call = .{
            .func_name = "php_array_iter_free",
            .args = free_args,
            .return_type = .void,
        } }, null);

        // 清理引用变量标记
        if (foreach_data.value_by_ref) {
            const val_node = self.getNode(foreach_data.value);
            if (val_node != null and val_node.?.tag == .variable) {
                const val_name = self.getString(val_node.?.data.variable.name);
                // 从引用变量集合中移除
                for (self.ref_vars.items, 0..) |ref_name, i| {
                    if (std.mem.eql(u8, ref_name, val_name)) {
                        _ = self.ref_vars.swapRemove(i);
                        break;
                    }
                }
            }
        }

        // 跳转到真正的exit
        self.setTerminator(.{ .br = exit_block });

        // Exit block - 清理完成后继续执行
        self.setCurrentBlock(exit_block);

        // 注意：不再在exit_block中重复free迭代器
        // cleanup_block已经负责释放迭代器，exit_block只是正常退出点
        // 之前的双重free会导致Zig编译器在ReleaseFast/ReleaseSmall优化模式下
        // 对@ptrFromInt创建的指针做错误的优化假设，从而导致foreach无限循环
    }

    /// Generate IR for switch statement
    fn generateSwitchStmt(self: *Self, node: *const Node) !void {
        const switch_data = node.data.switch_stmt;

        // 生成switch表达式
        const value_reg = try self.generateExpression(switch_data.expression);

        // 创建merge块（switch之后继续执行的地方）
        const merge_block = try self.createBlock("switch.merge");

        // 创建default块（如果有default case）
        const default_block = if (switch_data.default) |_|
            try self.createBlock("switch.default")
        else
            merge_block;

        // 为每个case创建基本块
        var case_blocks = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer case_blocks.deinit(self.allocator);

        for (switch_data.cases, 0..) |_, i| {
            const label = try std.fmt.allocPrint(self.allocator, "switch.case.{d}", .{i});
            defer self.allocator.free(label);
            const block = try self.createBlock(label);
            try case_blocks.append(self.allocator, block);
        }

        // 构建switch cases数组
        var ir_cases = std.ArrayListUnmanaged(Terminator.SwitchCase).empty;
        defer ir_cases.deinit(self.allocator);
        var use_compare_chain = false;

        for (switch_data.cases, 0..) |case_idx, i| {
            const case_node = self.getNode(case_idx).?;
            const case_data = case_node.data.case;

            // 计算case值（必须是常量）
            const case_value_node = self.getNode(case_data.condition).?;
            const case_const = self.getConstantValue(case_value_node);

            if (case_const == null or case_const.?.string_val != null or case_const.?.is_null) {
                use_compare_chain = true;
            }

            const case_value: i64 = if (case_const) |c| blk: {
                if (c.int_val) |val| {
                    break :blk val;
                } else if (c.float_val) |val| {
                    break :blk phpFloatToInt(val); // ★F-76：原先此处 `@intFromFloat(val)` 无守卫 ⇒ 越界标签令编译器 Abort trap
                } else if (c.bool_val) |val| {
                    break :blk if (val) 1 else 0;
                } else {
                    break :blk 0;
                }
            } else 0;

            const case_loc = self.diagnostics.getLocation(case_value_node.main_token.loc.start);
            try ir_cases.append(self.allocator, .{
                .value = case_value,
                .block = case_blocks.items[i],
                .source_line = case_loc.line,
            });
        }

        if (use_compare_chain) {
            var check_blocks = std.ArrayListUnmanaged(*BasicBlock).empty;
            defer check_blocks.deinit(self.allocator);

            for (switch_data.cases, 0..) |_, i| {
                if (i == 0) {
                    try check_blocks.append(self.allocator, self.current_block.?);
                } else {
                    const label = try std.fmt.allocPrint(self.allocator, "switch.check.{d}", .{i});
                    defer self.allocator.free(label);
                    const block = try self.createBlock(label);
                    try check_blocks.append(self.allocator, block);
                }
            }

            for (switch_data.cases, 0..) |case_idx, i| {
                self.setCurrentBlock(check_blocks.items[i]);
                const case_node = self.getNode(case_idx).?;
                const case_data = case_node.data.case;
                const case_reg = try self.generateExpression(case_data.condition);
                const match_reg = try self.emitWithResult(.{ .eq = .{ .lhs = value_reg, .rhs = case_reg } }, .php_value);
                const else_block = if (i + 1 < check_blocks.items.len) check_blocks.items[i + 1] else default_block;
                self.setTerminator(.{ .cond_br = .{
                    .cond = match_reg,
                    .then_block = case_blocks.items[i],
                    .else_block = else_block,
                } });
            }
        } else {
            const cases_slice = try self.allocator.dupe(Terminator.SwitchCase, ir_cases.items);
            self.setTerminator(.{ .switch_ = .{
                .value = value_reg,
                .cases = cases_slice,
                .default = default_block,
            } });
        }

        // Push loop context for break (switch可以使用break)
        try self.loop_stack.append(self.allocator, .{
            .break_block = merge_block,
            .continue_block = merge_block, // switch中的continue无意义，指向merge
        });

        // R-C1/R-C2（CODEGEN-011 面C，D-2 甲裁决）：臂体生成按**源码序**——
        // default 依 default_slot 插入臂链（此前 default 独立生成于末位 ⇒
        // c_default_first 丢臂尾 / c_lastcase 假执行 / c_middle_default 搬末臂）。
        // 分发侧（switch_/比较链，:3156-3191 区）语义与位次无关，不变。
        const ArmEntry = struct { block: *BasicBlock, stmts: []const Node.Index, is_default: bool };
        var arms = std.ArrayListUnmanaged(ArmEntry).empty;
        defer arms.deinit(self.allocator);

        var default_stmts: []const Node.Index = &.{};
        if (switch_data.default) |default_idx| {
            const default_node = self.getNode(default_idx).?;
            default_stmts = default_node.data.default.body;
        }
        const slot: usize = if (switch_data.default_slot) |ds| @min(@as(usize, ds), switch_data.cases.len) else switch_data.cases.len;

        for (switch_data.cases, 0..) |case_idx, i| {
            if (i == slot) {
                if (switch_data.default != null) {
                    try arms.append(self.allocator, .{ .block = default_block, .stmts = default_stmts, .is_default = true });
                }
            }
            const case_node = self.getNode(case_idx).?;
            try arms.append(self.allocator, .{ .block = case_blocks.items[i], .stmts = case_node.data.case.body, .is_default = false });
        }
        if (slot >= switch_data.cases.len) {
            if (switch_data.default != null) {
                try arms.append(self.allocator, .{ .block = default_block, .stmts = default_stmts, .is_default = true });
            }
        }

        for (arms.items, 0..) |arm, ai| {
            self.current_block = arm.block;

            for (arm.stmts) |stmt_idx| {
                try self.generateStatement(stmt_idx);
                if (self.isBlockTerminated()) break;
            }

            // 没有 break ⇒ fall through 到**源码序**的下一臂；末臂 ⇒ merge
            if (!self.isBlockTerminated()) {
                if (ai + 1 < arms.items.len) {
                    self.setTerminator(.{ .br = arms.items[ai + 1].block });
                } else {
                    self.setTerminator(.{ .br = merge_block });
                }
            }
        }

        // Pop loop context
        _ = self.loop_stack.pop();

        // 继续在merge块
        self.current_block = merge_block;
    }

    /// Generate IR for try-catch-finally statement
    fn generateTryStmt(self: *Self, node: *const Node) !void {
        const try_data = node.data.try_stmt;

        // 检测嵌套try-catch（可能存在执行顺序差异）
        if (self.try_stack.items.len > 0) {
            self.diagnostics.reportWarning(
                self.current_location,
                "Nested try-catch detected: exception handling order may differ from PHP interpreter",
                .{},
            );
        }

        // Create blocks
        const try_block = try self.createBlock("try_body");
        const catch_block = try self.createBlock("catch");
        const finally_block = if (try_data.finally_clause != null)
            try self.createBlock("finally")
        else
            null;
        const exit_block = try self.createBlock("try_exit");

        // Push try context
        try self.try_stack.append(self.allocator, .{
            .catch_block = catch_block,
            .finally_block = finally_block,
        });

        // Push finally context (for throw/return redirection)
        if (try_data.finally_clause) |finally_idx| {
            try self.finally_stack.append(self.allocator, .{
                .finally_clause = finally_idx,
                .loop_depth = self.loop_stack.items.len,
            });
        }

        // Fix up try_block handler (it was created before push)
        try_block.exception_handler = catch_block;

        // Jump to try block
        self.setTerminator(.{ .br = try_block });

        // Generate try body
        self.setCurrentBlock(try_block);
        _ = try self.emit(.try_begin, null);
        try self.generateStatement(try_data.body);
        _ = try self.emit(.try_end, null);
        if (!self.isBlockTerminated()) {
            if (finally_block) |fb| {
                self.setTerminator(.{ .br = fb });
            } else {
                self.setTerminator(.{ .br = exit_block });
            }
        }

        _ = self.try_stack.pop();

        // Generate catch clauses — 每个 catch 子句一个独立块，dispatcher 链式类型匹配
        const target_after_catch = finally_block orelse exit_block;
        // ★F-21 修复一：取消 `catch_clauses.len == 1` 的短路支。
        //   旧写法让单臂 catch 直接在 catch_block 里生成臂体，派发块（peek_exception + instanceof + cond_br）
        //   只在 >1 支构造 ⇒ 单臂**完全没有类型过滤**（实测 f17/f19/f15/f23：
        //   `catch (OutOfRangeException)` 收 `LogicException` 照样进臂，PHP 给 Uncaught Fatal）。
        // ★F-21 修复二：末臂不匹配时的落点。旧落点 `target_after_catch` 是本层退出块，
        //   异常仍 pending 却不再路由 ⇒ 有外层 try 时外层永不接管（f20），顶层则继续执行后续语句（f21 多打 TAIL）。
        //   新建 unmatched_block 于本层 try 上下文弹出之后 ⇒ 按 createBlock 规则（:534-537）
        //   继承**外层** handler，块内 `get_exception` + `.throw` 即把同一异常重新交回路由：
        //   外层派发器命中外层臂；无外层时 `.throw` 的无 handler 支 `return Value.initNull()`，
        //   由调用方的 hasException() 逐层上送，最终入口上报为 Fatal + rc=255（R-145 那条腿）。
        //   本层带 finally 时**不改落点**（仍走 target_after_catch），否则会跳过 finally 语句块；
        //   该交互面单独登记为红，不在本批强修。
        var unmatched_target: ?*BasicBlock = null;
        if (finally_block == null and try_data.catch_clauses.len > 0) {
            const ub = try self.createBlock("catch_unmatched");
            self.setCurrentBlock(ub);
            const pending = try self.emitWithResult(.{ .get_exception = {} }, .php_value);
            self.setTerminator(.{ .throw = pending });
            unmatched_target = ub;
        }
        const propagate_target = unmatched_target orelse target_after_catch;
        if (try_data.catch_clauses.len >= 1) {
            // 单臂与多臂同路：为每个子句创建独立块，dispatcher 用 instanceof 分支
            var catch_blocks_list = std.ArrayListUnmanaged(*BasicBlock).empty;
            defer catch_blocks_list.deinit(self.allocator);
            for (try_data.catch_clauses, 0..) |_, ci| {
                var buf2: [64]u8 = undefined;
                const blk_name = std.fmt.bufPrint(&buf2, "catch_{d}", .{ci}) catch "catch_n";
                const blk = try self.createBlock(blk_name);
                try catch_blocks_list.append(self.allocator, blk);
            }
            // dispatcher：在 catch_block 中查看异常类型（不消费）并分支
            self.setCurrentBlock(catch_block);
            const exc_reg = try self.emitWithResult(.{ .peek_exception = {} }, .php_value);
            for (try_data.catch_clauses, 0..) |catch_idx, ci| {
                const cnode = self.getNode(catch_idx) orelse continue;
                if (cnode.tag != .catch_clause) continue;
                const cdata = cnode.data.catch_clause;
                var exc_types: std.ArrayListUnmanaged([]const u8) = .empty;
                defer exc_types.deinit(self.allocator);

                if (cdata.exception_type) |type_idx| {
                    const tnode = self.getNode(type_idx);
                    if (tnode != null) {
                        switch (tnode.?.tag) {
                            .named_type => {
                                const type_name = self.getString(tnode.?.data.named_type.name);
                                try exc_types.append(self.allocator, try self.resolveClassName(type_name));
                            },
                            .union_type => {
                                // 多重捕获: catch (A | B $e)
                                const types = tnode.?.data.union_type.types;
                                for (types) |t| {
                                    const tn = self.getNode(t) orelse continue;
                                    if (tn.tag == .named_type) {
                                        const type_name = self.getString(tn.data.named_type.name);
                                        try exc_types.append(self.allocator, try self.resolveClassName(type_name));
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }

                if (exc_types.items.len > 0) {
                    // 有类型限定：检查 instanceof（对于多重捕获，任意一个匹配即可）
                    var match_reg: ?Register = null;
                    for (exc_types.items) |etype| {
                        const class_name_id = try self.module.?.internString(etype);
                        const class_name_reg = try self.emitWithResult(.{ .const_string = class_name_id }, .php_value);
                        const current_match = try self.emitWithResult(.{ .instanceof = .{ .object = exc_reg, .class_name = class_name_reg } }, .bool);
                        if (match_reg) |mr| {
                            // 使用 OR 组合多个匹配条件
                            const args = try self.allocator.alloc(Register, 2);
                            args[0] = mr;
                            args[1] = current_match;
                            match_reg = try self.emitWithResult(.{ .call = .{ .func_name = "php_bool_or", .args = args, .return_type = .bool } }, .bool);
                        } else {
                            match_reg = current_match;
                        }
                    }

                    const next_check = if (ci + 1 < catch_blocks_list.items.len) catch_blocks_list.items[ci + 1] else propagate_target;
                    self.setTerminator(.{ .cond_br = .{
                        .cond = match_reg.?,
                        .then_block = catch_blocks_list.items[ci],
                        .else_block = next_check,
                    } });
                    // 后续分支需要新块
                    if (ci + 1 < try_data.catch_clauses.len) {
                        const cont_blk = try self.createBlock("catch_dispatch");
                        // 实际不需要新块，else_block 直接指向下一个 catch 块或 next_check
                        _ = cont_blk;
                    }
                } else {
                    // 无类型（catch all）：直接跳转
                    self.setTerminator(.{ .br = catch_blocks_list.items[ci] });
                }
                // 如果已设置 terminator，后续 emit 会到新块
                // 在 else_block 是下一个 catch_block 的情况下，需要在那个块继续 dispatch
                // 但 cond_br 的 else_block 直接指向下一个 catch_blocks_list[ci+1]
                // 所以不需要额外的 dispatch 块
                break; // dispatcher 只处理第一个，后续由 cond_br 链式跳转
            }
            // 为后续 catch 生成 dispatcher 入口（每个 catch block 入口检查自己的类型）
            for (try_data.catch_clauses, 0..) |catch_idx, ci| {
                self.setCurrentBlock(catch_blocks_list.items[ci]);
                const cnode2 = self.getNode(catch_idx) orelse continue;
                if (cnode2.tag != .catch_clause) continue;
                const cdata2 = cnode2.data.catch_clause;
                // 如果不是最后一个 catch 且有类型，需要在块入口也检查类型
                // （因为可能从上一个 catch 的 else_block 直接跳过来）
                var exc_types2: std.ArrayListUnmanaged([]const u8) = .empty;
                defer exc_types2.deinit(self.allocator);

                if (cdata2.exception_type) |type_idx2| {
                    const tnode2 = self.getNode(type_idx2);
                    if (tnode2 != null) {
                        switch (tnode2.?.tag) {
                            .named_type => {
                                const type_name = self.getString(tnode2.?.data.named_type.name);
                                try exc_types2.append(self.allocator, try self.resolveClassName(type_name));
                            },
                            .union_type => {
                                const types = tnode2.?.data.union_type.types;
                                for (types) |t| {
                                    const tn = self.getNode(t) orelse continue;
                                    if (tn.tag == .named_type) {
                                        const type_name = self.getString(tn.data.named_type.name);
                                        try exc_types2.append(self.allocator, try self.resolveClassName(type_name));
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }

                if (ci > 0 and exc_types2.items.len > 0) {
                    // 非第一个有类型的 catch：需要在入口检查类型（不消费异常）
                    const exc_reg2 = try self.emitWithResult(.{ .peek_exception = {} }, .php_value);

                    var match_reg2: ?Register = null;
                    for (exc_types2.items) |etype| {
                        const class_name_id2 = try self.module.?.internString(etype);
                        const class_name_reg2 = try self.emitWithResult(.{ .const_string = class_name_id2 }, .php_value);
                        const current_match = try self.emitWithResult(.{ .instanceof = .{ .object = exc_reg2, .class_name = class_name_reg2 } }, .bool);
                        if (match_reg2) |mr| {
                            const args = try self.allocator.alloc(Register, 2);
                            args[0] = mr;
                            args[1] = current_match;
                            match_reg2 = try self.emitWithResult(.{ .call = .{ .func_name = "php_bool_or", .args = args, .return_type = .bool } }, .bool);
                        } else {
                            match_reg2 = current_match;
                        }
                    }

                    const next_target = if (ci + 1 < catch_blocks_list.items.len) catch_blocks_list.items[ci + 1] else propagate_target;
                    const body_block = try self.createBlock("catch_body");
                    self.setTerminator(.{ .cond_br = .{
                        .cond = match_reg2.?,
                        .then_block = body_block,
                        .else_block = next_target,
                    } });
                    self.setCurrentBlock(body_block);
                }
                try self.generateCatchClause(catch_idx, target_after_catch);
                if (!self.isBlockTerminated()) {
                    self.setTerminator(.{ .br = target_after_catch });
                }
            }
        } else {
            // 无 catch 子句
            self.setCurrentBlock(catch_block);
            if (!self.isBlockTerminated()) {
                self.setTerminator(.{ .br = target_after_catch });
            }
        }

        // Generate finally clause if present
        if (try_data.finally_clause) |finally_idx| {
            self.setCurrentBlock(finally_block.?);
            // ★AOT-CODEGEN-012 F-22：进入 finally 前摘走 pending 异常（peek_exception 自带 retain），
            //   块尾交还。不摘的话，体内第一条语句的后置 hasException() 路由会把「try 里已抛的异常」
            //   当成本体新抛 ⇒ finally 只跑第一条语句就跳走（PHP 是整块跑完再传播）。
            const saved_ex_reg = try self.emitWithResult(.{ .peek_exception = {} }, .php_value);
            _ = try self.emit(.clear_exception, null);
            const finally_node = self.getNode(finally_idx);
            if (finally_node != null and finally_node.?.tag == .finally_clause) {
                try self.generateStatement(finally_node.?.data.finally_clause.body);
            }
            if (!self.isBlockTerminated()) {
                // 能走到这里说明体内没有新抛（新抛会在抛出点路由出去）⇒ 交还是安全的：
                // php_restoreException 自己分三分支（null 无操作 / 已有新异常则释放 saved / 否则 setException）
                const restore_args = try self.allocator.alloc(Register, 1);
                restore_args[0] = saved_ex_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_restoreException",
                    .args = restore_args,
                    .return_type = .void,
                } }, null);
                self.setTerminator(.{ .br = exit_block });
            }
        }

        // Continue in exit block
        self.setCurrentBlock(exit_block);

        // Pop finally context
        if (try_data.finally_clause != null) {
            _ = self.finally_stack.pop();
        }
    }

    /// Generate IR for catch clause
    fn generateCatchClause(self: *Self, index: Node.Index, next_block: *BasicBlock) !void {
        const node = self.getNode(index) orelse return;
        if (node.tag != .catch_clause) return;

        const catch_data = node.data.catch_clause;

        // Get exception type
        var exception_type: ?[]const u8 = null;
        if (catch_data.exception_type) |type_idx| {
            const type_node = self.getNode(type_idx);
            if (type_node != null and type_node.?.tag == .named_type) {
                exception_type = self.getString(type_node.?.data.named_type.name);
            }
        }

        // Emit catch instruction (returns exception object)
        // ★批次二十八（G3 续）：无绑定变量的 catch（`catch (MyEx)`）不取结果寄存器——
        //   PHP 真值：无绑定 ⇒ 异常对象在 catch 入点即毁（nlk 无结果支生成
        //   getException+立即 release）；旧路径恒取结果 ⇒ 白白滞留到函数退出。
        const catch_reg = if (catch_data.variable != null)
            try self.emitWithResult(.{ .catch_ = .{ .exception_type = exception_type } }, .php_value)
        else
            blk: {
                _ = try self.emit(.{ .catch_ = .{ .exception_type = exception_type } }, null);
                break :blk null;
            };

        // Set up exception variable if present
        if (catch_data.variable) |var_idx| {
            const var_node = self.getNode(var_idx);
            if (var_node != null and var_node.?.tag == .variable) {
                const var_name = self.getString(var_node.?.data.variable.name);

                // ★P2-1 修复（PHP 8.5.8 实测语义）：catch 变量＝**普通赋值重绑**，无块作用域——
                //   catch 后变量保持异常对象（嵌套同名内层值外溢亦为 PHP 真值）。
                //   旧实现「unique 名 alloca + putVarRegister + 块后恢复旧映射」双错：
                //   ①main/全局变量读走 global_get 不看 SSA 映射 ⇒ 体内读到旧值（不重绑事故）；
                //   ②块后恢复旧映射 ⇒ 与 PHP「catch 后保持」语义相反。
                const cur_fname = if (self.current_function) |f| f.name else "__main__";
                const is_global_wb = self.global_vars.contains(var_name) or std.mem.eql(u8, cur_fname, "__main__");
                if (is_global_wb) {
                    _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = catch_reg.? } }, null);
                } else {
                    const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
                    // ★批次二十八（G3 续）：catch 绑定变量的 alloca 禁止 mem2reg 提升——
                    //   PHP 语义 $e 是函数级局部（catch 后可读、销毁时机可观测：__destruct
                    //   位置 / 槽位让位复用）；提升为纯寄存器后，块出口 liveness 死释放
                    //   会把异常提前销毁（finally 前 / 重绑旧值滞留）。与引用变量同例（:802）。
                    for (self.entry_allocas.items) |alloca_inst| {
                        if (alloca_inst.result) |r| {
                            if (r.id == var_reg.id) {
                                alloca_inst.op.alloca.no_optimize = true;
                                break;
                            }
                        }
                    }
                    _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = catch_reg.? } }, null);
                }

                // Generate catch body
                try self.generateStatement(catch_data.body);

                if (!self.isBlockTerminated()) {
                    self.setTerminator(.{ .br = next_block });
                }
                return;
            }
        }

        // Generate catch body (no exception variable)
        try self.generateStatement(catch_data.body);
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = next_block });
        }
    }

    /// Generate IR for lock statement (mutex syntax sugar)
    /// lock { ... } is equivalent to:
    ///   mutex_lock();
    ///   try { ... } finally { mutex_unlock(); }
    fn generateLockStmt(self: *Self, node: *const Node) !void {
        const lock_data = node.data.lock_stmt;

        // Create blocks for lock structure
        const lock_body_block = try self.createBlock("lock_body");
        const unlock_block = try self.createBlock("lock_unlock");
        const exit_block = try self.createBlock("lock_exit");

        // Emit mutex_lock instruction
        _ = try self.emit(.mutex_lock, null);

        // Jump to lock body
        self.setTerminator(.{ .br = lock_body_block });

        // Generate lock body
        self.setCurrentBlock(lock_body_block);
        try self.generateStatement(lock_data.body);

        // After body, jump to unlock block
        if (!self.isBlockTerminated()) {
            self.setTerminator(.{ .br = unlock_block });
        }

        // Generate unlock block (always executed, like finally)
        self.setCurrentBlock(unlock_block);
        _ = try self.emit(.mutex_unlock, null);
        self.setTerminator(.{ .br = exit_block });

        // Continue in exit block
        self.setCurrentBlock(exit_block);
    }

    /// Generate IR for go statement (goroutine/coroutine spawn)
    fn generateGoStmt(self: *Self, node: *const Node) !void {
        const go_data = node.data.go_stmt;

        // go语句的调用表达式
        const call_node = self.getNode(go_data.call) orelse return;

        // ★F-1-b（多协程能力加固）：Go 语句形必须 **spawn**，不得把 callee 同步调用掉。
        //   旧实现只对 `literal_string` 名走 go_spawn，其余一律 `generateExpression(go_data.call)`
        //   ——那会把 `go worker($a,$b)`（以及 `go $o->m(...)`）编译成「先同步执行调用，
        //   再把返回值当 callable spawn」：函数确实跑了（输出看似正确），但协程语义完全丢失。
        //   现在按 callee 形态分派：
        //   1) 裸函数名标识符 ⇒ go_spawn(func_name, args...)（快路径，无数组构造）；
        //   2) 方法/静态方法 callee ⇒ 构造 PHP 可调用数组 [obj|class, 'method'] + 实参数组；
        //   3) 闭包字面量 / $var(...) / 动态名 ⇒ callee 求值（不调用）+ 实参数组；
        //   2/3 统一走 php_go_args_array_builtin（实参数组，天然支持 `...` 展开）。
        if (call_node.tag == .function_call) {
            const call_data = call_node.data.function_call;
            const name_node = self.getNode(call_data.name) orelse return;
            const is_plain_func_name = name_node.tag == .variable and name_node.main_token.tag != .t_variable;
            if (is_plain_func_name) {
                const func_name = self.getString(name_node.data.variable.name);
                // 无 `...`：快路径 go_spawn（不构造实参数组）
                if (!hasUnpackingArg(self, call_data.args)) {
                    const args = try self.allocator.alloc(Register, call_data.args.len);
                    for (call_data.args, 0..) |arg_idx, i| {
                        args[i] = try self.generateExpression(arg_idx);
                    }
                    _ = try self.emit(.{ .go_spawn = .{
                        .func_name = func_name,
                        .args = args,
                    } }, null);
                    return;
                }
                // `...` 展开无法静态摊平进 go_spawn 的定长实参切片 ⇒ 走实参数组面。
                // ★注意：裸函数名必须**取字符串常量**（emitPropertyNameValue），
                //   不能 generateExpression(callee)——后者把 `gs` 当全局变量读（Undefined constant "gs"）。
                const callee_reg = try self.emitPropertyNameValue(func_name);
                try self.emitGoSpawnArgsArray(callee_reg, call_data.args);
                return;
            }
            const callee_reg = try self.generateExpression(call_data.name);
            try self.emitGoSpawnArgsArray(callee_reg, call_data.args);
            return;
        }

        if (call_node.tag == .method_call) {
            const md = call_node.data.method_call;
            const obj_reg = try self.generateExpression(md.target);
            const mname_reg = try self.emitPropertyNameValue(self.getString(md.method_name));
            const cb_reg = try self.emitCallableArray(obj_reg, mname_reg);
            try self.emitGoSpawnArgsArray(cb_reg, md.args);
            return;
        }

        if (call_node.tag == .static_method_call) {
            const sd = call_node.data.static_method_call;
            const cls_reg = try self.emitPropertyNameValue(self.getString(sd.class_name));
            const mname_reg = try self.emitPropertyNameValue(self.getString(sd.method_name));
            const cb_reg = try self.emitCallableArray(cls_reg, mname_reg);
            try self.emitGoSpawnArgsArray(cb_reg, sd.args);
            return;
        }

        if (call_node.tag == .dynamic_static_method_call) {
            const dd = call_node.data.dynamic_static_method_call;
            const cls_reg = try self.generateExpression(dd.class_expr);
            const mname_reg = try self.emitPropertyNameValue(self.getString(dd.method_name));
            const cb_reg = try self.emitCallableArray(cls_reg, mname_reg);
            try self.emitGoSpawnArgsArray(cb_reg, dd.args);
            return;
        }

        // Fallback：非调用形（解释器/旧语法兜底）——按可调用表达式 spawn
        const expr_reg = try self.generateExpression(go_data.call);
        const args = try self.allocator.alloc(Register, 1);
        args[0] = expr_reg;
        _ = try self.emit(.{ .call = .{
            .func_name = "php_go_builtin",
            .args = args,
            .return_type = .php_value,
        } }, null);
    }

    /// go 语句形实参里是否含 `...` 展开（展开须运行时摊平，不能进定长切片）。
    fn hasUnpackingArg(self: *Self, arg_nodes: []const Node.Index) bool {
        for (arg_nodes) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .unpacking_expr) return true;
        }
        return false;
    }

    /// 构造 PHP 可调用数组 `[callee_a, callee_b]`（`[$obj,'m']` / `['C','m']` 同构）。
    fn emitCallableArray(self: *Self, first: Register, second: Register) !Register {
        const arr = try self.emitWithResult(.{ .array_new = .{ .capacity = 2 } }, .php_array);
        _ = try self.emit(.{ .array_push = .{ .array = arr, .value = first } }, null);
        _ = try self.emit(.{ .array_push = .{ .array = arr, .value = second } }, null);
        return arr;
    }

    /// go 语句形：callee + 实参数组 ⇒ php_go_args_array_builtin（支持 `...` 展开）。
    fn emitGoSpawnArgsArray(self: *Self, callee_reg: Register, arg_nodes: []const Node.Index) !void {
        const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(arg_nodes.len) } }, .php_array);
        for (arg_nodes) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .unpacking_expr) {
                const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                const spread_args = try self.allocator.alloc(Register, 2);
                spread_args[0] = args_arr;
                spread_args[1] = spread_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_args_append_spread",
                    .args = spread_args,
                    .return_type = .php_value,
                } }, null);
                continue;
            }
            const expr_idx = if (arg_node.tag == .named_arg) arg_node.data.named_arg.value else arg_idx;
            const val_reg = try self.generateExpression(expr_idx);
            _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
        }
        const call_args = try self.allocator.alloc(Register, 2);
        call_args[0] = callee_reg;
        call_args[1] = args_arr;
        _ = try self.emit(.{ .call = .{
            .func_name = "php_go_args_array_builtin",
            .args = call_args,
            .return_type = .php_value,
        } }, null);
    }

    /// Redirect throw/return through finally block by duplicating finally body.
    /// Returns true if finally body was generated (caller should set terminator
    /// only if the block is not already terminated by the finally body itself).
    fn redirectThroughFinally(self: *Self, is_throw: bool) !bool {
        return try self.redirectChainThroughFinally(is_throw, null);
    }

    /// F-211：break/continue 跳出「包含该 finally 的循环」时，先执行 finally 体。
    /// 判据：push finally 时的循环深度 > 目标循环栈下标 ⇒ try 在目标循环体内侧。
    /// （`try { while(){ break; } } finally{}` 深度相等 ⇒ 不重定向，正确。）
    fn redirectLoopJumpThroughFinally(self: *Self, target_loop_idx: usize) !bool {
        return try self.redirectChainThroughFinally(false, target_loop_idx);
    }

    /// F-211/F-211-b/F-211-c：把当前跳转（return/throw/break/continue）经过的 finally 层
    /// **一次性**收集后逐层复制（内层先执行）。`loop_target == null` 表示跳出全部作用域
    /// （return/throw）；否则只收集 `loop_depth > target` 的层（try 在目标循环内侧）。
    fn redirectChainThroughFinally(self: *Self, is_throw: bool, loop_target: ?usize) !bool {
        if (self.finally_stack.items.len == 0) return false;
        // For throw: skip if inside try body (throw goes to catch via runtime,
        // catch dispatcher enters finally if exception is uncaught).
        // For return: always redirect (return must execute finally before leaving).
        if (is_throw and self.try_stack.items.len > 0) return false;
        var n: usize = 0;
        while (n < self.finally_stack.items.len) {
            const ctx = self.finally_stack.items[self.finally_stack.items.len - 1 - n];
            if (loop_target) |lt| {
                if (ctx.loop_depth <= lt) break;
            }
            n += 1;
        }
        if (n == 0) return false;
        var saved: [8]FinallyContext = undefined;
        if (n > saved.len) n = saved.len;
        for (0..n) |k| saved[k] = self.finally_stack.items[self.finally_stack.items.len - 1 - k];
        var popped: usize = 0;
        while (popped < n) : (popped += 1) _ = self.finally_stack.pop();
        defer {
            var r: usize = n;
            while (r > 0) : (r -= 1) {
                self.finally_stack.append(self.allocator, saved[r - 1]) catch {};
            }
        }
        // 逐层复制 finally 体（内层先执行，与 PHP 一致）
        for (0..n) |idx| {
            const ctx = saved[idx];
            var buf: [64]u8 = undefined;
            const blk_name = std.fmt.bufPrint(&buf, "finally_dup_{d}", .{self.block_counter}) catch "finally_dup";
            const dup_block = try self.createBlock(blk_name);
            self.setTerminator(.{ .br = dup_block });
            self.setCurrentBlock(dup_block);
            const finally_node = self.getNode(ctx.finally_clause);
            if (finally_node != null and finally_node.?.tag == .finally_clause) {
                try self.generateStatement(finally_node.?.data.finally_clause.body);
            }
            // finally 体自身终止（return/throw/break）⇒ 后续外层不再执行
            if (self.isBlockTerminated()) return true;
        }
        return true;
    }

    /// Generate IR for throw statement
    fn generateThrowStmt(self: *Self, node: *const Node) !void {
        const throw_data = node.data.throw_stmt;
        const exception_reg = try self.generateExpression(throw_data.expression);

        // Redirect through finally block if active
        if (try self.redirectThroughFinally(true)) {
            if (!self.isBlockTerminated()) {
                self.setTerminator(.{ .throw = exception_reg });
            }
            return;
        }

        self.setTerminator(.{ .throw = exception_reg });
    }

    /// Set return terminator with finally redirection
    fn setRetTerminatorWithFinally(self: *Self, value: ?Register) !void {
        if (try self.redirectThroughFinally(false)) {
            if (!self.isBlockTerminated()) {
                self.setTerminator(.{ .ret = value });
            }
            return;
        }
        self.setTerminator(.{ .ret = value });
    }

    /// Generate IR for return statement
    fn generateReturnStmt(self: *Self, node: *const Node) !void {
        const return_data = node.data.return_stmt;

        // never 返回类型：函数不应正常返回，显式 return 也触发错误
        if (self.current_php_return_type) |rt| {
            if (std.mem.eql(u8, rt, "never")) {
                const fn_name = self.current_function.?.name;
                const fn_name_id = self.module.?.internString(fn_name) catch 0;
                const fn_name_reg = try self.emitWithResult(.{ .const_string = fn_name_id }, .php_value);
                _ = try self.emit(.{ .call = .{ .func_name = "php_never_return", .args = &.{fn_name_reg}, .return_type = .php_value } }, null);
                self.setTerminator(.{ .ret = null });
                return;
            }
        }

        // 在返回前同步所有静态变量
        try self.syncStaticVars();

        if (return_data.expr) |expr_idx| {
            // ★F-35（R-334）：void 函数带值 return ⇒ PHP 编译期 Fatal 对齐
            //   （「A void function must not return a value」——整个脚本拒跑 ⇒ AOT 对应编译失败）。
            if (self.current_php_return_type) |rt| {
                if (std.mem.eql(u8, rt, "void")) {
                    self.diagnostics.reportError(self.current_location, "A void function must not return a value", .{});
                    return error.InvalidReturnValue;
                }
            }
            // 检查当前函数是否返回引用（&getRef）
            const returns_ref = if (self.current_function) |func| func.returns_reference else false;

            if (returns_ref) {
                // 引用返回：需要返回指向实际存储的引用
                // 对 $this->data[$key] 等表达式，先用正常表达式求值获取目标，
                // 然后根据表达式类型生成对应的 ref 获取
                const expr_node = self.getNode(expr_idx) orelse {
                    const value_reg = try self.generateExpression(expr_idx);
                    try self.setRetTerminatorWithFinally(value_reg);
                    return;
                };

                if (expr_node.tag == .array_access) {
                    // $arr[$key]：使用 array_get 指令并设置 get_ref 标记，
                    // native_linker 会根据标记生成 php_array_get_ref 而非 php_array_get
                    const access_data = expr_node.data.array_access;
                    if (access_data.index) |idx| {
                        const arr_reg = try self.generateExpression(access_data.target);
                        const key_reg = try self.generateExpression(idx);
                        const ref_result = try self.emitWithResult(.{ .array_get = .{
                            .array = arr_reg,
                            .key = key_reg,
                            .get_ref = true,
                        } }, .php_value);
                        try self.setRetTerminatorWithFinally(ref_result);
                    } else {
                        const value_reg = try self.generateExpression(expr_idx);
                        try self.setRetTerminatorWithFinally(value_reg);
                    }
                } else if (expr_node.tag == .variable) {
                    // return $var：创建引用
                    const var_name = self.getString(expr_node.data.variable.name);
                    if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        const ref_result = try self.emitWithResult(.{ .make_ref = .{ .ptr = ptr_reg } }, .php_value);
                        try self.setRetTerminatorWithFinally(ref_result);
                    } else {
                        const value_reg = try self.generateExpression(expr_idx);
                        try self.setRetTerminatorWithFinally(value_reg);
                    }
                } else if (expr_node.tag == .property_access or expr_node.tag == .safe_property_access) {
                    // return $obj->prop：使用 php_object_get_ref 获取属性引用
                    const prop_data = expr_node.data.property_access;
                    const obj_reg = try self.generateExpression(prop_data.target);
                    const prop_name = self.getString(prop_data.property_name);
                    const prop_name_id = self.module.?.internString(prop_name) catch {
                        const value_reg = try self.generateExpression(expr_idx);
                        try self.setRetTerminatorWithFinally(value_reg);
                        return;
                    };
                    const prop_name_reg = try self.emitWithResult(.{ .const_string = prop_name_id }, .php_value);
                    const ref_args = try self.allocator.alloc(Register, 2);
                    ref_args[0] = obj_reg;
                    ref_args[1] = prop_name_reg;
                    const ref_result = try self.emitWithResult(.{ .call = .{
                        .func_name = "php_object_get_ref",
                        .args = ref_args,
                        .return_type = .php_value,
                    } }, .php_value);
                    try self.setRetTerminatorWithFinally(ref_result);
                } else {
                    // 其他表达式：直接返回值
                    const value_reg = try self.generateExpression(expr_idx);
                    try self.setRetTerminatorWithFinally(value_reg);
                }
            } else {
                const value_reg = try self.generateExpression(expr_idx);
                try self.setRetTerminatorWithFinally(value_reg);
            }
        } else {
            // ★P0 include 值语义：顶层显式 `return;` 与"执行到文件末尾"必须可区分——
            //   前者被包含时值为 null，后者为 int(1)（多文件合并期给 valueless ret 补 1）。
            //   仅对文件顶层 __main__ 落 null 值返回；普通函数的 `return;` 保持原样。
            if (self.current_function) |f| {
                if (std.mem.eql(u8, f.name, "__main__")) {
                    const null_reg = try self.emitWithResult(.const_null, .php_value);
                    try self.setRetTerminatorWithFinally(null_reg);
                    return;
                }
            }
            try self.setRetTerminatorWithFinally(null);
        }
    }

    /// 同步所有静态变量到全局表
    fn syncStaticVars(self: *Self) !void {
        if (self.static_vars.count() == 0) return;

        const func_name = if (self.current_function) |f| f.name else "global";
        const func_name_id = try self.module.?.internString(func_name);
        const func_name_reg = try self.emitWithResult(.{ .const_string = func_name_id }, .php_value);

        var iter = self.static_vars.iterator();
        while (iter.next()) |entry| {
            const var_name = entry.key_ptr.*;
            const var_name_id = try self.module.?.internString(var_name);
            const var_name_reg = try self.emitWithResult(.{ .const_string = var_name_id }, .php_value);

            // 读取局部变量
            if (self.getVarRegister(var_name)) |var_reg| {
                const value_reg = try self.emitWithResult(.{ .load = .{ .ptr = var_reg, .type_ = .php_value } }, .php_value);

                // 保存到静态变量表
                const args = try self.allocator.alloc(Register, 3);
                args[0] = func_name_reg;
                args[1] = var_name_reg;
                args[2] = value_reg;
                _ = try self.emitWithResult(.{ .call = .{ .func_name = "setStaticVar", .args = args, .return_type = .php_value } }, .php_value);
            }
        }
    }

    /// Generate IR for break statement
    fn generateBreakStmt(self: *Self, node: *const Node) !void {
        const break_data = node.data.break_stmt;

        // 获取 break 层级（默认 1）
        var level: usize = 1;
        if (break_data.level) |level_node_idx| {
            const level_node = self.getNode(level_node_idx) orelse return error.InvalidNode;
            if (level_node.tag == .literal_int) {
                const lit_data = level_node.data.literal_int;
                level = @intCast(lit_data.value);
            }
        }

        // 标记函数有多层 break
        if (level > 1) {
            if (self.current_function) |func| {
                func.has_multi_level_break = true;
            }
        }

        // 从循环栈中获取目标循环
        if (self.loop_stack.items.len >= level) {
            const target_idx = self.loop_stack.items.len - level;
            const ctx = self.loop_stack.items[target_idx];
            _ = try self.redirectLoopJumpThroughFinally(target_idx);
            if (!self.isBlockTerminated()) self.setTerminator(.{ .br = ctx.break_block });
        }
    }

    /// Generate IR for continue statement
    fn generateContinueStmt(self: *Self, node: *const Node) !void {
        const continue_data = node.data.continue_stmt;

        // 获取 continue 层级（默认 1）
        var level: usize = 1;
        if (continue_data.level) |level_node_idx| {
            const level_node = self.getNode(level_node_idx) orelse return error.InvalidNode;
            if (level_node.tag == .literal_int) {
                const lit_data = level_node.data.literal_int;
                level = @intCast(lit_data.value);
            }
        }

        // 标记函数有多层 continue
        if (level > 1) {
            if (self.current_function) |func| {
                func.has_multi_level_break = true;
            }
        }

        // 从循环栈中获取目标循环
        if (self.loop_stack.items.len >= level) {
            const target_idx = self.loop_stack.items.len - level;
            const ctx = self.loop_stack.items[target_idx];
            _ = try self.redirectLoopJumpThroughFinally(target_idx);
            if (!self.isBlockTerminated()) self.setTerminator(.{ .br = ctx.continue_block });
        }
    }

    /// Generate IR for goto statement
    fn generateGotoStmt(self: *Self, node: *const Node) !void {
        const goto_data = node.data.goto_stmt;
        const label_name = self.getString(goto_data.label);

        // 检查标签是否已定义
        if (self.goto_labels.get(label_name)) |target_block| {
            // 标签已定义，直接跳转
            self.setTerminator(.{ .br = target_block });
        } else {
            // 标签尚未定义，记录待处理的 goto
            const current = self.current_block orelse return error.NoCurrentBlock;
            try self.pending_gotos.append(self.allocator, .{
                .from_block = current,
                .label_name = label_name,
            });
            // 暂时设置为 unreachable，稍后修复
            self.setTerminator(.{ .unreachable_ = {} });
        }

        // 创建一个新的基本块用于 goto 之后的代码（可能是死代码）
        const func = self.current_function orelse return error.NoCurrentFunction;
        const after_block = try func.createBlock("goto_after");
        self.current_block = after_block;
    }

    /// Generate IR for goto label
    fn generateGotoLabel(self: *Self, node: *const Node) !void {
        const label_data = node.data.goto_label;
        const label_name = self.getString(label_data.label);

        // 创建标签对应的基本块
        const func = self.current_function orelse return error.NoCurrentFunction;
        const label_block = try func.createBlock(label_name);

        // 注册标签
        try self.goto_labels.put(self.allocator, label_name, label_block);

        // 如果当前块没有终止器，添加跳转到标签块
        if (self.current_block) |current| {
            if (!current.isTerminated()) {
                self.setTerminator(.{ .br = label_block });
            }
        }

        // 切换到标签块
        self.current_block = label_block;

        // 处理待处理的 goto（前向引用）
        var i: usize = 0;
        while (i < self.pending_gotos.items.len) {
            const pending = self.pending_gotos.items[i];
            if (std.mem.eql(u8, pending.label_name, label_name)) {
                // 修复前向引用
                pending.from_block.setTerminator(.{ .br = label_block });
                _ = self.pending_gotos.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// AOT-CODEGEN-010 §8 #3：closer 形态（R-130 扩展 else 位）
    const GotoLoopCloser = struct {
        cond_idx: Node.Index,
        /// else 位 closer：then 位的真实语句（循环体内 closer-if 的 then 路径）
        then_stmts: []const Node.Index = &.{},
        /// true = goto 在 else 位（`if (C) { X…; } else { goto L; }`）；
        /// false = goto 在 then 位（`if (C) { goto L; }`，现行形态）
        in_else: bool = false,
    };

    /// 检查 if 节点是否为「goto L 的唯一载体」：
    /// - then 位：无 else 且 then 块首语句为 goto L（尾随语句 PHP 语义下不可达 ⇒ 丢弃；g4 类）
    /// - else 位（R-130）：else 块首语句为 goto L（尾随死语句同丢弃）⇒ then 位为循环体内的真实路径
    fn gotoLoopCloserInspect(self: *Self, if_idx: Node.Index, label_name: []const u8) anyerror!?GotoLoopCloser {
        const node = self.getNode(if_idx) orelse return null;
        if (node.tag != .if_stmt) return null;
        const if_data = node.data.if_stmt;

        if (if_data.else_branch == null) {
            // then 位（现行形态）
            const then_node = self.getNode(if_data.then_branch) orelse return null;
            if (then_node.tag != .block) return null;
            if (then_node.data.block.stmts.len == 0) return null;
            const g_node = self.getNode(then_node.data.block.stmts[0]) orelse return null;
            if (g_node.tag != .goto_stmt) return null;
            const g_label = self.getString(g_node.data.goto_stmt.label);
            if (!std.ascii.eqlIgnoreCase(g_label, label_name)) return null;
            return .{ .cond_idx = if_data.condition, .then_stmts = &.{}, .in_else = false };
        }

        // else 位（R-130）：else 块首语句为 goto L（尾随死语句丢弃）
        const else_node = self.getNode(if_data.else_branch.?) orelse return null;
        if (else_node.tag != .block) return null;
        if (else_node.data.block.stmts.len == 0) return null;
        const g_node = self.getNode(else_node.data.block.stmts[0]) orelse return null;
        if (g_node.tag != .goto_stmt) return null;
        const g_label = self.getString(g_node.data.goto_stmt.label);
        if (!std.ascii.eqlIgnoreCase(g_label, label_name)) return null;
        // then 位 = 循环体内的真实路径（块或单语句）
        const then_node = self.getNode(if_data.then_branch);
        var then_stmts: []const Node.Index = &.{};
        if (then_node) |tn| {
            if (tn.tag == .block) {
                then_stmts = tn.data.block.stmts;
            } else {
                const one = try self.allocator.dupe(Node.Index, &.{if_data.then_branch});
                then_stmts = one;
            }
        }
        return .{ .cond_idx = if_data.condition, .then_stmts = then_stmts, .in_else = true };
    }

    /// AOT-CODEGEN-010 §8 #3：把缓冲的 label→closer 语句序列降级为 do-while IR。
    /// 形状镜像 generateDoWhileStmt（do_while_body_/do_while_cond_/do_while_exit_ 命名），
    /// 发射器按既有 do-while 机制原生出码；goto L 的回边 = body 块（goto 语义 = 重跑 S）。
    /// cond_idx = null ⇒ while (true)（无条件闭合，rest 不可达 = PHP 语义）。
    fn generateGotoLoopLowering(self: *Self, label_name: []const u8, body_stmts: []const Node.Index, closer: ?GotoLoopCloser) anyerror!void {
        const body_block = try self.createBlock("do_while_body");
        const cond_block = try self.createBlock("do_while_cond");
        const exit_block = try self.createBlock("do_while_exit");

        // 跳入循环体（do-while 恒先执行一次）
        self.setTerminator(.{ .br = body_block });

        try self.loop_stack.append(self.allocator, .{
            .break_block = exit_block,
            .continue_block = cond_block,
        });

        // 标签落点 = 循环体起点：体内嵌套 goto L 由 goto_labels 解析为重跑边
        try self.goto_labels.put(self.allocator, label_name, body_block);

        // 循环条件：then 位 closer = closer 的 C（`do {S} while (C)`）；
        // else 位 closer 与无条件闭合 = 恒真（closer-if 在体内尾部）
        self.setCurrentBlock(cond_block);
        const head_cond_reg = if (closer) |cl|
            if (!cl.in_else) try self.generateExpression(cl.cond_idx) else try self.emitWithResult(.{ .const_bool = true }, .bool)
        else
            try self.emitWithResult(.{ .const_bool = true }, .bool);
        self.setTerminator(.{ .cond_br = .{
            .cond = head_cond_reg,
            .then_block = body_block,
            .else_block = exit_block,
        } });

        self.setCurrentBlock(body_block);
        for (body_stmts) |stmt_idx| {
            try self.generateStatement(stmt_idx);
            if (self.isBlockTerminated()) break;
        }
        if (!self.isBlockTerminated()) {
            if (closer) |cl| {
                if (cl.in_else) {
                    // else 位 closer（R-130）：`if (C) { X…; break; } else { continue; }`
                    // goto L = continue（br 回循环头）；C 真路径 = break（br 出口）。
                    // 形态族已由 w2/w3 探针证实为 do-while 渲染路径原生支持。
                    const c_reg = try self.generateExpression(cl.cond_idx);
                    const then_blk = try self.createBlock("if_then");
                    const else_blk = try self.createBlock("if_else");
                    self.setTerminator(.{ .cond_br = .{
                        .cond = c_reg,
                        .then_block = then_blk,
                        .else_block = else_blk,
                    } });
                    self.setCurrentBlock(then_blk);
                    for (cl.then_stmts) |stmt_idx| {
                        try self.generateStatement(stmt_idx);
                        if (self.isBlockTerminated()) break;
                    }
                    if (!self.isBlockTerminated()) {
                        self.setTerminator(.{ .br = exit_block });
                    }
                    self.setCurrentBlock(else_blk);
                    self.setTerminator(.{ .br = cond_block });
                    self.setCurrentBlock(exit_block);
                } else {
                    // then 位 closer 的 C 已在循环头消费 ⇒ 体尾 latch 回头
                    self.setTerminator(.{ .br = cond_block });
                }
            } else {
                self.setTerminator(.{ .br = cond_block });
            }
        }

        _ = self.loop_stack.pop();
        self.setCurrentBlock(exit_block);
    }

    /// AOT-CODEGEN-010 §8 #3：配对失败的缓冲序列按原序生成（标签标记 + 逐条语句），
    /// 保持无循环标签的现状行为。
    fn flushGotoLoopBuffer(self: *Self, label_idx: Node.Index, body_stmts: []const Node.Index) anyerror!void {
        if (self.getNode(label_idx)) |label_node| {
            try self.generateGotoLabel(label_node);
        }
        for (body_stmts) |stmt_idx| {
            try self.generateStatement(stmt_idx);
            if (self.isBlockTerminated()) break;
        }
    }

    /// Generate IR for echo statement
    fn generateEchoStmt(self: *Self, node: *const Node) !void {
        const echo_data = node.data.echo_stmt;

        for (echo_data.exprs) |expr_idx| {
            const value_reg = try self.generateExpression(expr_idx);
            // Call runtime echo function
            const args = try self.allocator.alloc(Register, 1);
            args[0] = value_reg;
            _ = try self.emit(.{ .call = .{
                .func_name = "php_echo",
                .args = args,
                .return_type = .void,
            } }, null);
        }
    }

    /// Generate IR for assignment
    fn generateAssignment(self: *Self, node: *const Node) !Register {
        const assign_data = node.data.assignment;

        // 引用赋值：$b = &$a
        if (assign_data.is_reference) {
            try self.generateRefAssignment(assign_data.target, assign_data.value);
            return self.emitWithResult(.{ .const_null = {} }, .php_value);
        }

        // Generate value
        // ★F-107（工单 §79.4）：`@` 包住赋值目标时，抑制的作用范围覆盖**整条赋值表达式**
        //   （实测：带 `@` 的赋值其右值告警一条都不打印，去掉 `@` 就打印；处理器仍照收＝PHP 契约 C2）
        //   ⇒ 先探出包装，再把**右值求值**整体包进 push/pop；解析器侧已放行该形状（同批改动）。
        var lvalue_suppressed = false;
        {
            var probe = self.getNode(assign_data.target);
            while (probe) |nd| {
                if (nd.tag != .unary_expr) break;
                const probe_unary = nd.data.unary_expr;
                if (probe_unary.op != .at_sign) break;
                lvalue_suppressed = true;
                probe = self.getNode(probe_unary.expr);
            }
        }
        if (lvalue_suppressed) {
            _ = try self.emit(.{ .call = .{
                .func_name = "php_error_suppress_push",
                .args = &.{},
                .return_type = .void,
            } }, null);
        }
        const value_reg = try self.generateExpression(assign_data.value);
        if (lvalue_suppressed) {
            _ = try self.emit(.{ .call = .{
                .func_name = "php_error_suppress_pop",
                .args = &.{},
                .return_type = .void,
            } }, null);
        }

        // Generate target
        // ★F-107：剥掉 `@` 包装后再判 tag——写回目标仍是内层真实左值；`:4283` 的文案与 `else` 支**一字未动**
        //   （那句只该给 `f() = 2` 这类真不可写目标，放宽它就是过接受）。
        var target_node = self.getNode(assign_data.target) orelse return value_reg;
        while (target_node.tag == .unary_expr) {
            const target_unary = target_node.data.unary_expr;
            if (target_unary.op != .at_sign) break;
            target_node = self.getNode(target_unary.expr) orelse return value_reg;
        }

        switch (target_node.tag) {
            .variable, .variable_variable, .array_access, .property_access, .variable_property_access, .static_property_access, .function_call => {},
            else => {
                self.diagnostics.reportError(self.current_location, "Can't use function return value in write context", .{});
                return value_reg;
            },
        }

        switch (target_node.tag) {
            .variable => {
                const var_name = self.getString(target_node.data.variable.name);

                // ★015-续：null/false 根跟踪——RHS 为 null 或 false 字面量 ⇒ 标记；其余 ⇒ 清除。
                //   仅影响后续「数组元素缺失根」写回走 RMW 还是原路径，不改变语义。
                if (self.getNode(assign_data.value)) |rhs_node| {
                    const rhs_null_or_false = rhs_node.tag == .literal_null or
                        (rhs_node.tag == .literal_bool and rhs_node.main_token.tag == .k_false);
                    if (rhs_null_or_false) {
                        self.markMaybeNullVar(var_name);
                    } else {
                        self.clearMaybeNullVar(var_name);
                    }
                    if (rhs_node.tag == .literal_string) {
                        self.markMaybeStringVar(var_name);
                    } else {
                        self.clearMaybeStringVar(var_name);
                    }
                    const rhs_num = rhs_node.tag == .literal_int or rhs_node.tag == .literal_float or
                        (rhs_node.tag == .literal_bool and rhs_node.main_token.tag == .k_true);
                    if (rhs_num) {
                        self.markMaybeNumVar(var_name);
                    } else {
                        self.clearMaybeNumVar(var_name);
                    }
                } else {
                    self.clearMaybeNullVar(var_name);
                    self.clearMaybeStringVar(var_name);
                    self.clearMaybeNumVar(var_name);
                }

                // 检查是否是引用变量（foreach引用 / $ref = &$orig）
                if (self.isRefVar(var_name)) {
                    // 引用变量：使用 ref-aware 写入
                    if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        // 局部变量（alloca）：使用 php_ref_assign_ptr 写穿引用
                        const assign_args = try self.allocator.alloc(Register, 2);
                        assign_args[0] = ptr_reg; // alloca指针
                        assign_args[1] = value_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_ref_assign_ptr",
                            .args = assign_args,
                            .return_type = .void,
                        } }, null);
                    } else {
                        // 全局变量（__main__ 中）：使用普通 global_set
                        // setGlobalVar 已内置引用链解析和传播
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = value_reg } }, null);
                    }
                    return value_reg;
                }

                // 检查是否是引用参数
                const is_ref_param = self.reference_params.contains(var_name);

                if (is_ref_param) {
                    // 引用参数：写入引用
                    const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
                    _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = value_reg } }, null);
                } else {
                    // 检查是否是全局变量或在 __main__ 函数中
                    // ★017-B：`global $x; unset($x)` 后绑定已解除 ⇒ 本函数内的赋值新建局部变量，
                    //   不得写穿全局槽（全局保留 unset 前的旧值）。
                    const is_global = self.global_vars.contains(var_name) and
                        !self.unbound_global_vars.contains(var_name);
                    const is_static = self.static_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

                    if (is_static) {
                        // 静态变量：同时更新局部和全局静态表
                        const var_reg = try self.getOrCreateVarRegister(var_name, value_reg.type_);
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = value_reg } }, null);

                        // 同步到静态变量表
                        const func_name = if (self.current_function) |f| f.name else "global";
                        const func_name_id = try self.module.?.internString(func_name);
                        const func_name_reg = try self.emitWithResult(.{ .const_string = func_name_id }, .php_value);
                        const var_name_id = try self.module.?.internString(var_name);
                        const var_name_reg = try self.emitWithResult(.{ .const_string = var_name_id }, .php_value);

                        const args = try self.allocator.alloc(Register, 3);
                        args[0] = func_name_reg;
                        args[1] = var_name_reg;
                        args[2] = value_reg;
                        _ = try self.emitWithResult(.{ .call = .{ .func_name = "setStaticVar", .args = args, .return_type = .php_value } }, .php_value);
                    } else if (is_global or is_main) {
                        // 写入全局表
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = value_reg } }, null);

                        // 如果变量有本地 alloca（闭包引用捕获预创建），
                        // 也 store 到 alloca 以更新引用槽
                        if (self.lookupVarRegister(var_name)) |ptr_reg| {
                            _ = try self.emit(.{ .store = .{ .ptr = ptr_reg, .value = value_reg } }, null);
                        }

                        // 如果在 __main__ 中，也标记为全局变量
                        if (is_main and !is_global) {
                            try self.global_vars.put(self.allocator, var_name, {});
                        }
                    } else {
                        // 普通局部变量
                        const var_reg = try self.getOrCreateVarRegister(var_name, value_reg.type_);
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = value_reg } }, null);
                    }
                }

                // Update symbol table
                try self.symbol_table.defineVariable(var_name, .dynamic, self.current_location);
            },
            .variable_variable => {
                // $$var = value: 动态变量赋值
                const inner_expr = target_node.data.variable_variable.expr;
                const name_reg = try self.generateExpression(inner_expr);
                _ = try self.emit(.{ .global_set_dynamic = .{ .name_reg = name_reg, .value = value_reg } }, null);
            },
            .array_access => {
                // ★AOT-CODEGEN-014（续）：$GLOBALS 根链（单键/嵌套/追加/自动建链）统一写回全局表。
                if (try self.tryEmitGlobalsElementWrite(target_node, value_reg)) {
                    return value_reg;
                }
                // ★AOT-CODEGEN-015：普通变量根缺失时的数组建链写回（仅编译期从未定义根）。
                if (try self.tryEmitUndefinedArrayRootWrite(target_node, value_reg, false)) {
                    return value_reg;
                }
                // 递归收集所有嵌套的键
                var keys: std.ArrayList(Register) = .empty;
                defer keys.deinit(self.allocator);
                var is_push_assignment = false;

                var current = target_node;
                while (current.tag == .array_access) {
                    if (current.data.array_access.index) |idx| {
                        const key_reg = try self.generateExpression(idx);
                        try keys.insert(self.allocator, 0, key_reg); // 插入到开头，保持顺序
                    } else {
                        is_push_assignment = true;
                    }

                    const target_expr = self.getNode(current.data.array_access.target);
                    if (target_expr == null or target_expr.?.tag != .array_access) break;
                    current = target_expr.?;
                }

                const base_target = self.getNode(current.data.array_access.target);

                // 特殊处理: $obj->prop[] = value 或 $obj->prop[key] = value
                // 需要使用 php_property_array_push/php_property_array_set 来正确处理COW
                if (base_target != null and base_target.?.tag == .property_access) {
                    const prop_access = base_target.?.data.property_access;
                    const obj_reg = try self.generateExpression(prop_access.target);
                    const prop_name = self.getString(prop_access.property_name);
                    const prop_name_id = try self.module.?.internString(prop_name);
                    const prop_name_reg = try self.emitWithResult(.{ .const_string = prop_name_id }, .php_value);

                    if (is_push_assignment and keys.items.len == 0) {
                        // $obj->prop[] = value
                        const args = try self.allocator.alloc(Register, 4);
                        args[0] = obj_reg;
                        args[1] = prop_name_reg;
                        args[2] = value_reg;
                        args[3] = try self.emitWithResult(.{ .const_null = {} }, .php_value); // allocator placeholder
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_property_array_push_with_obj",
                            .args = args,
                            .return_type = .void,
                        } }, null);
                    } else if (is_push_assignment and keys.items.len == 1) {
                        // $obj->prop[key][] = value — push to sub-array
                        const args = try self.allocator.alloc(Register, 5);
                        args[0] = obj_reg;
                        args[1] = prop_name_reg;
                        args[2] = keys.items[0];
                        args[3] = value_reg;
                        args[4] = try self.emitWithResult(.{ .const_null = {} }, .php_value); // allocator placeholder
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_property_array_push_key_with_obj",
                            .args = args,
                            .return_type = .void,
                        } }, null);
                    } else if (!is_push_assignment and keys.items.len == 1) {
                        // $obj->prop[key] = value
                        const args = try self.allocator.alloc(Register, 5);
                        args[0] = obj_reg;
                        args[1] = prop_name_reg;
                        args[2] = keys.items[0];
                        args[3] = value_reg;
                        args[4] = try self.emitWithResult(.{ .const_null = {} }, .php_value); // allocator placeholder
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_property_array_set_with_obj",
                            .args = args,
                            .return_type = .void,
                        } }, null);
                    } else {
                        // 复杂情况：$obj->prop[k0][k1]... = value
                        if (is_push_assignment and keys.items.len == 2) {
                            // $obj->prop[k0][k1][] = value — 使用专用运行时函数
                            const args = try self.allocator.alloc(Register, 6);
                            args[0] = obj_reg;
                            args[1] = prop_name_reg;
                            args[2] = keys.items[0];
                            args[3] = keys.items[1];
                            args[4] = value_reg;
                            args[5] = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                            _ = try self.emit(.{ .call = .{
                                .func_name = "php_property_array_push_key2_with_obj",
                                .args = args,
                                .return_type = .void,
                            } }, null);
                        } else if (!is_push_assignment and keys.items.len == 2) {
                            // $obj->prop[k0][k1] = value — 使用专用运行时函数
                            const args = try self.allocator.alloc(Register, 6);
                            args[0] = obj_reg;
                            args[1] = prop_name_reg;
                            args[2] = keys.items[0];
                            args[3] = keys.items[1];
                            args[4] = value_reg;
                            args[5] = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                            _ = try self.emit(.{ .call = .{
                                .func_name = "php_property_array_set_key2_with_obj",
                                .args = args,
                                .return_type = .void,
                            } }, null);
                        } else {
                            // 更深层嵌套：回退到 array_ensure + push/set + 写回
                            const base_array = try self.emitWithResult(.{ .property_get = .{
                                .object = obj_reg,
                                .property_name = prop_name,
                            } }, .php_value);

                            if (is_push_assignment) {
                                var current_array = base_array;
                                var i: usize = 0;
                                while (i < keys.items.len) : (i += 1) {
                                    current_array = try self.emitWithResult(.{ .array_ensure = .{
                                        .array = current_array,
                                        .key = keys.items[i],
                                    } }, .php_value);
                                }
                                _ = try self.emit(.{ .array_push = .{
                                    .array = current_array,
                                    .value = value_reg,
                                } }, null);
                            } else {
                                var current_array = base_array;
                                var i: usize = 0;
                                while (i + 1 < keys.items.len) : (i += 1) {
                                    current_array = try self.emitWithResult(.{ .array_ensure = .{
                                        .array = current_array,
                                        .key = keys.items[i],
                                    } }, .php_value);
                                }
                                _ = try self.emit(.{ .array_set = .{
                                    .array = current_array,
                                    .key = keys.items[keys.items.len - 1],
                                    .value = value_reg,
                                } }, null);
                            }
                        }
                    }
                    return value_reg;
                }

                // 生成基础数组
                const base_array = try self.generateExpression(current.data.array_access.target);

                if (is_push_assignment) {
                    var current_array = base_array;
                    // 保存中间层 array_ensure 结果，用于逐层写回
                    var intermediate_arrays = std.ArrayListUnmanaged(Register).empty;
                    defer intermediate_arrays.deinit(self.allocator);
                    var i: usize = 0;
                    while (i < keys.items.len) : (i += 1) {
                        current_array = try self.emitWithResult(.{ .array_ensure = .{
                            .array = current_array,
                            .key = keys.items[i],
                        } }, .php_value);
                        try intermediate_arrays.append(self.allocator, current_array);
                    }
                    _ = try self.emit(.{ .array_push = .{
                        .array = current_array,
                        .value = value_reg,
                    } }, null);
                    // 嵌套数组写回：array_push 可能因 COW 克隆最内层数组（ref_count > 1），
                    // 需从最内层开始逐层写回到父数组
                    if (keys.items.len > 0) {
                        var wb_val = current_array;
                        var wb_i: usize = keys.items.len;
                        while (wb_i > 0) {
                            wb_i -= 1;
                            if (wb_i == 0) {
                                // 最外层：写回 base_array
                                _ = try self.emit(.{ .array_set = .{
                                    .array = base_array,
                                    .key = keys.items[0],
                                    .value = wb_val,
                                } }, null);
                            } else {
                                // 中间层：写回到上一层 array_ensure 的结果
                                _ = try self.emit(.{ .array_set = .{
                                    .array = intermediate_arrays.items[wb_i - 1],
                                    .key = keys.items[wb_i],
                                    .value = wb_val,
                                } }, null);
                                wb_val = intermediate_arrays.items[wb_i - 1];
                            }
                        }
                    }
                    // 写回变量：array_push 可能因 COW 克隆数组，需将修改后的数组写回变量存储
                    if (base_target) |bt| {
                        switch (bt.tag) {
                            .variable => {
                                const var_name_for_writeback = self.getString(bt.data.variable.name);
                                // 引用变量（$ref = &$this->prop / 闭包 use(&$var)）：
                                //   - ref_capture_allocas 中的走 php_ref_assign_ptr（step 4，no_cow 不影响）
                                //   - 不在 ref_capture_allocas 中的走 no_cow 直接赋值（避免 val_assign 写穿旧 Ref）
                                const is_ref_var = self.isRefVar(var_name_for_writeback);
                                const is_ref_param = self.reference_params.contains(var_name_for_writeback);
                                if (is_ref_param) {
                                    // 引用参数：通过 *Value 指针写回（val_assign 写穿到 cell）
                                    const var_reg_wb = try self.getOrCreateVarRegister(var_name_for_writeback, base_array.type_);
                                    _ = try self.emit(.{ .store = .{ .ptr = var_reg_wb, .value = base_array, .through_ref = true } }, null);
                                } else {
                                    const is_global_wb = self.global_vars.contains(var_name_for_writeback);
                                    const is_main_wb = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                                    if (is_global_wb or is_main_wb) {
                                        _ = try self.emit(.{ .global_set = .{ .name = var_name_for_writeback, .value = base_array } }, null);
                                    } else {
                                        const var_reg_wb = try self.getOrCreateVarRegister(var_name_for_writeback, base_array.type_);
                                        _ = try self.emit(.{ .store = .{ .ptr = var_reg_wb, .value = base_array, .no_cow = is_ref_var } }, null);
                                    }
                                }
                            },
                            // ★静态属性根：`Class::$arr[] = v` 的 array_push 可能 COW 克隆
                            //   ⇒ 必须把修改后的数组写回静态属性表（此前只在 variable 根写回，
                            //   静态属性根的追加被静默丢弃；AOT-CODEGEN-012 §275.4 D-4 取证时发现）。
                            .static_property_access => {
                                try self.emitStaticPropertyArrayWriteback(bt, base_array);
                            },
                            else => {},
                        }
                    }
                    return value_reg;
                }

                if (keys.items.len == 1) {
                    // 单层：$arr[$key] = value
                    _ = try self.emit(.{ .array_set = .{ .array = base_array, .key = keys.items[0], .value = value_reg } }, null);
                    // 写回：array_set 可能因 COW 克隆数组，需将修改后的数组写回变量存储
                    if (base_target) |bt| {
                        switch (bt.tag) {
                            .variable => {
                                const var_name_for_writeback = self.getString(bt.data.variable.name);
                                // 引用变量（$ref = &$this->prop / 闭包 use(&$var)）：
                                //   - ref_capture_allocas 中的走 php_ref_assign_ptr（step 4，no_cow 不影响）
                                //   - 不在 ref_capture_allocas 中的走 no_cow 直接赋值（避免 val_assign 写穿旧 Ref）
                                const is_ref_var = self.isRefVar(var_name_for_writeback);
                                const is_ref_param = self.reference_params.contains(var_name_for_writeback);
                                if (is_ref_param) {
                                    // 引用参数：通过 *Value 指针写回（val_assign 写穿到 cell）
                                    const var_reg_wb = try self.getOrCreateVarRegister(var_name_for_writeback, base_array.type_);
                                    _ = try self.emit(.{ .store = .{ .ptr = var_reg_wb, .value = base_array, .through_ref = true } }, null);
                                } else {
                                    const is_global_wb = self.global_vars.contains(var_name_for_writeback);
                                    const is_main_wb = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                                    if (is_global_wb or is_main_wb) {
                                        _ = try self.emit(.{ .global_set = .{ .name = var_name_for_writeback, .value = base_array } }, null);
                                    } else {
                                        const var_reg_wb = try self.getOrCreateVarRegister(var_name_for_writeback, base_array.type_);
                                        _ = try self.emit(.{ .store = .{ .ptr = var_reg_wb, .value = base_array, .no_cow = is_ref_var } }, null);
                                    }
                                }
                            },
                            // ★静态属性根：`Class::$arr[k] = v` 同样可能 COW 克隆（与追加同因）。
                            .static_property_access => {
                                try self.emitStaticPropertyArrayWriteback(bt, base_array);
                            },
                            else => {},
                        }
                    }
                } else {
                    // 多层：逐层使用 array_ensure 获取子数组
                    // 对于 $arr[k0][k1][k2] = value:
                    // temp1 = array_ensure(arr, k0)
                    // temp2 = array_ensure(temp1, k1)
                    // array_set(temp2, k2, value)

                    var current_array = base_array;
                    var i: usize = 0;
                    while (i + 1 < keys.items.len) : (i += 1) {
                        // 获取或创建子数组
                        current_array = try self.emitWithResult(.{ .array_ensure = .{
                            .array = current_array,
                            .key = keys.items[i],
                        } }, .php_value);
                    }

                    // 最后一层：设置实际值
                    _ = try self.emit(.{ .array_set = .{
                        .array = current_array,
                        .key = keys.items[keys.items.len - 1],
                        .value = value_reg,
                    } }, null);
                }
            },
            .property_access => {
                const target_idx = target_node.data.property_access.target;
                const target_ptr = &(self.nodes.?[target_idx]);
                const obj_reg = try self.generateExpression(target_idx);
                const prop_name = self.getString(target_node.data.property_access.property_name);
                _ = try self.emit(.{ .property_set = .{
                    .object = obj_reg,
                    .property_name = prop_name,
                    .value = value_reg,
                } }, null);
                // 只在obj_reg不是变量时release（变量的生命周期由作用域管理）
                const target_is_variable = target_ptr.tag == .variable;
                if (!target_is_variable) {
                    _ = try self.emit(.{ .release = .{ .operand = obj_reg } }, null);
                }
                // 不在此处释放 value_reg：value_reg 可能是变量 load 的结果，
                // 后续表达式可能重用同一寄存器（mem2reg 优化后）。
                // 由函数级清理负责释放。
                return value_reg;
            },
            .variable_property_access => {
                const target_idx = target_node.data.variable_property_access.target;
                const target_ptr = &(self.nodes.?[target_idx]);
                const obj_reg = try self.generateExpression(target_idx);
                const prop_reg = try self.generateExpression(target_node.data.variable_property_access.prop_variable);
                const args = try self.allocator.alloc(Register, 3);
                args[0] = obj_reg;
                args[1] = prop_reg;
                args[2] = value_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_object_set_dynamic",
                    .args = args,
                    .return_type = .php_value,
                } }, null);
                // 只在obj_reg不是变量时release
                const target_is_variable = target_ptr.tag == .variable;
                if (!target_is_variable) {
                    _ = try self.emit(.{ .release = .{ .operand = obj_reg } }, null);
                }
                // 不在此处释放 value_reg：value_reg 可能被后续表达式重用
                return value_reg;
            },
            .static_property_access => {
                var class_name = self.getString(target_node.data.static_property_access.class_name);
                const prop_name = self.getString(target_node.data.static_property_access.property_name);

                // 解析特殊类名 (self/static/parent)
                if (std.mem.eql(u8, class_name, "self")) {
                    if (!self.is_in_trait) {
                        if (self.current_class) |cls| class_name = cls;
                    }
                } else if (std.mem.eql(u8, class_name, "static")) {
                    // static:: 保留运行时 LSB 解析
                }

                _ = try self.emit(.{ .static_property_set = .{
                    .class_name = class_name,
                    .property_name = prop_name,
                    .value = value_reg,
                } }, null);
            },
            .function_call => {
                // 引用返回赋值: func() = value
                // 生成函数调用获取引用指针，然后通过引用赋值
                const ref_reg = try self.generateExpression(assign_data.target);
                // 使用 php_ref_assign_ptr 将值写入引用
                const ref_assign_args = try self.allocator.alloc(Register, 2);
                ref_assign_args[0] = ref_reg; // 引用指针
                ref_assign_args[1] = value_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_ref_assign_ptr",
                    .args = ref_assign_args,
                    .return_type = .void,
                } }, null);
            },
            .array_init => {
                // 短语法解构: [$a, $b] = $arr 或嵌套 [[$a,$b],[$c,$d]] = $nested
                const inner_elements = target_node.data.array_init.elements;
                var inner_targets = std.ArrayListUnmanaged(Node.Index).empty;
                defer inner_targets.deinit(self.allocator);
                for (inner_elements) |elem_idx| {
                    const elem_node = self.getNode(elem_idx) orelse continue;
                    if (elem_node.tag == .array_pair) {
                        try inner_targets.append(self.allocator, elem_node.data.array_pair.value);
                    } else {
                        try inner_targets.append(self.allocator, elem_idx);
                    }
                }
                try self.generateListDestructure(inner_targets.items, value_reg);
            },
            else => {},
        }

        // 注意：对于对象实例化赋值给变量，不应该release
        // 因为变量（全局变量表或局部alloca）会持有这个引用
        // 只有property_access和variable_property_access这些临时对象才需要release
        // 这些情况已经在上面的switch分支中处理了
        return value_reg;
    }

    /// foreach list destructuring: foreach ($arr as [$x, $y]) or foreach ($arr as ['key' => $x])
    fn generateForeachListDestructure(self: *Self, arr_reg: Register, node_idx: u32) !void {
        const node = self.getNode(node_idx) orelse return;
        const elements = switch (node.tag) {
            .array_init => node.data.array_init.elements,
            .list_assignment => node.data.list_assignment.targets,
            else => return,
        };
        for (elements, 0..) |elem_idx, i| {
            const elem_node = self.getNode(elem_idx) orelse continue;

            // Check if this is keyed destructuring (array_pair with key)
            var use_key = false;
            var key_node_idx: Node.Index = 0;
            var var_node: ?*const Node = null;

            if (elem_node.tag == .array_pair) {
                key_node_idx = elem_node.data.array_pair.key;
                if (self.getNode(key_node_idx) != null) {
                    use_key = true;
                }
                var_node = self.getNode(elem_node.data.array_pair.value);
            } else {
                var_node = elem_node;
            }

            if (var_node == null or var_node.?.tag != .variable) continue;
            const var_name = self.getString(var_node.?.data.variable.name);

            // Extract element using key or index
            const elem_val = blk: {
                if (use_key) {
                    const key_reg = try self.generateExpression(key_node_idx);
                    break :blk try self.emitWithResult(.{ .array_get = .{ .array = arr_reg, .key = key_reg } }, .php_value);
                } else {
                    const key_reg = try self.emitWithResult(.{ .const_int = @intCast(i) }, .i64);
                    break :blk try self.emitWithResult(.{ .array_get = .{ .array = arr_reg, .key = key_reg } }, .php_value);
                }
            };

            try self.emitVariableStore(var_name, elem_val);
        }
    }

    /// 引用赋值：$b = &$a（支持变量、数组元素等目标）
    fn generateRefAssignment(self: *Self, target_idx: u32, source_idx: u32) !void {
        const target_node = self.getNode(target_idx) orelse return;
        const source_node = self.getNode(source_idx) orelse return;

        // 获取源引用
        var source_ref: ?Register = null;
        // property_access/static_property_access 源：引用赋值共享 PHPArray，store 不做 COW
        var no_cow_store: bool = false;

        // 源是变量
        if (source_node.tag == .variable) {
            const src_name = self.getString(source_node.data.variable.name);
            const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

            // 检查源是否是引用变量（如foreach引用）
            if (self.isRefVar(src_name)) {
                // 源已经是引用，直接传递引用
                if (self.lookupVarRegister(src_name)) |ptr_reg| {
                    // 获取引用变量存储的引用值
                    source_ref = try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
                } else {
                    // 引用变量但无 alloca（全局引用变量）：走 global_ref_bind 路径
                    source_ref = null;
                    self.ref_source_name = src_name;
                }
            } else if (is_main or self.global_vars.contains(src_name)) {
                // 全局变量：使用 bindGlobalRef 创建引用绑定
                // bindGlobalVar 会在 runtime 中建立 target→source 的引用链，
                // setGlobalVar 会自动解析引用链并同步所有绑定变量的值
                // 不需要创建 Ref 单元，直接在 IR 层面记录绑定关系
                // target 在下面的 switch 中处理
                source_ref = null; // 标记：全局变量引用，需要在 target 中用 global_ref_bind
                self.ref_source_name = src_name; // 暂存源名，供 target 处理使用
            } else {
                // 局部变量：创建引用
                const src_reg = try self.getOrCreateVarRegister(src_name, .php_value);
                source_ref = try self.emitWithResult(.{ .make_ref = .{ .ptr = src_reg } }, .php_value);
            }
        } else if (source_node.tag == .function_call) {
            // 源是函数调用：$ref = &find_ref($arr, 'key')
            // 函数声明了 returns_reference，返回值为引用
            const call_result = try self.generateExpression(source_idx);
            source_ref = call_result;
        } else if (source_node.tag == .method_call) {
            // 源是方法调用：$ref = &$obj->getRef('a')
            // 生成方法调用，返回值可能是 Ref（若方法有 returns_reference）
            const call_result = try self.generateExpression(source_idx);
            // 方法返回值即为引用值（php_array_get_ref 等）
            source_ref = call_result;
        } else if (source_node.tag == .array_access) {
            // 源是数组访问：$ref = &$arr[$key]
            // 生成 php_array_get_ref(array, key) 获取数组元素的引用
            const arr_reg = try self.generateExpression(source_node.data.array_access.target);
            const key_reg = if (source_node.data.array_access.index) |key_idx|
                try self.generateExpression(key_idx)
            else
                try self.emitWithResult(.{ .const_null = {} }, .php_value);
            const ref_args = try self.allocator.alloc(Register, 2);
            ref_args[0] = arr_reg;
            ref_args[1] = key_reg;
            source_ref = try self.emitWithResult(.{ .call = .{
                .func_name = "php_array_get_ref",
                .args = ref_args,
                .return_type = .php_value,
            } }, .php_value);
        } else if (source_node.tag == .static_property_access) {
            // 源是静态属性：$ref = &self::$items 或 $ref = &ClassName::$prop
            // 生成 static_property_get 获取静态属性值
            // 对于数组类型的静态属性，由于 runtime.Value 数组是引用计数的，
            // 获取的值与静态属性共享底层 PHPArray，修改会同步传播
            no_cow_store = true;
            const sp_data = source_node.data.static_property_access;
            var class_name = self.getString(sp_data.class_name);
            const prop_name = self.getString(sp_data.property_name);

            // 解析特殊类名 (self/static/parent)
            if (std.mem.eql(u8, class_name, "self") or std.mem.eql(u8, class_name, "static")) {
                if (self.current_class) |cls| {
                    class_name = cls;
                }
            }

            source_ref = try self.emitWithResult(.{ .static_property_get = .{
                .class_name = class_name,
                .property_name = prop_name,
            } }, .php_value);
        } else if (source_node.tag == .property_access) {
            // 源是对象属性：$current = &$this->data
            // 生成属性访问表达式获取值（PHPArray 是引用计数的，修改会传播）
            // 标记 no_cow：引用赋值共享 PHPArray，store 不做 val_assign COW 克隆
            no_cow_store = true;
            source_ref = try self.generateExpression(source_idx);
        } else {
            // 其他非变量源不支持引用赋值
            return;
        }

        // 处理目标
        // 对于全局变量引用（source_ref == null），直接进入 target 处理
        // 对于局部变量引用（source_ref != null），使用 ref_val
        const ref_val = source_ref orelse blk: {
            // 全局引用路径：source_ref 为 null
            const src_name_g = self.ref_source_name orelse return;
            self.ref_source_name = null;
            switch (target_node.tag) {
                .variable => {
                    const tgt_name = self.getString(target_node.data.variable.name);
                    _ = try self.emit(.{ .global_ref_bind = .{ .target = tgt_name, .source = src_name_g } }, null);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                    if (is_main and !self.global_vars.contains(tgt_name)) {
                        try self.global_vars.put(self.allocator, tgt_name, {});
                    }
                    try self.putRefVar(tgt_name);
                    return;
                },
                .array_access => {
                    // ★R-339（§264 数组元素引用）：全局源 × 数组元素目标——名级绑定表
                    // （global_ref_bind target/source 皆变量名）挂不进元素槽。经
                    // php_global_make_ref 把全局槽位 Ref 化（make_ref 语义：槽重定向为 Ref，
                    // 后续 global.get 读自动 deref、global.set 写穿 cell），产出 ref_val
                    // 后落入下方正常 array_access 目标分支（keep_ref 存储）。
                    const name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(src_name_g) }, .php_value);
                    const gr_args = try self.allocator.alloc(Register, 1);
                    gr_args[0] = name_reg;
                    break :blk try self.emitWithResult(.{ .call = .{
                        .func_name = "php_global_make_ref",
                        .args = gr_args,
                        .return_type = .php_value,
                    } }, .php_value);
                },
                else => return,
            }
        };

        switch (target_node.tag) {
            .variable => {
                const tgt_name = self.getString(target_node.data.variable.name);
                // 检查是否是全局变量引用（source_ref 为 null 表示全局引用路径）
                if (source_ref == null) {
                    // 全局变量引用：使用 global_ref_bind 指令
                    const src_name = self.ref_source_name orelse return;
                    _ = try self.emit(.{ .global_ref_bind = .{ .target = tgt_name, .source = src_name } }, null);
                    self.ref_source_name = null;
                    // 同时也需要标记目标为全局变量
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                    if (is_main and !self.global_vars.contains(tgt_name)) {
                        try self.global_vars.put(self.allocator, tgt_name, {});
                    }
                    // 标记目标为 ref var（使用 global_set 路径时 setGlobalVar 会自动处理引用传播）
                    try self.putRefVar(tgt_name);
                } else {
                    // 局部变量引用
                    // no_cow=true：引用赋值直接替换变量值，不做 val_assign COW 也不写穿旧 Ref
                    const tgt_reg = try self.getOrCreateVarRegister(tgt_name, .php_value);
                    _ = try self.emit(.{ .store = .{ .ptr = tgt_reg, .value = ref_val, .no_cow = true } }, null);
                    try self.putRefVar(tgt_name);
                }
            },
            .array_access => {
                // $arr[] = &$var 或 $arr[$key] = &$var
                // 收集键
                var keys: std.ArrayList(Register) = .empty;
                defer keys.deinit(self.allocator);
                var is_push = false;

                var current = target_node;
                while (current.tag == .array_access) {
                    if (current.data.array_access.index) |idx| {
                        const key_reg = try self.generateExpression(idx);
                        try keys.insert(self.allocator, 0, key_reg);
                    } else {
                        is_push = true;
                    }
                    const target_expr = self.getNode(current.data.array_access.target);
                    if (target_expr == null or target_expr.?.tag != .array_access) break;
                    current = target_expr.?;
                }

                // 生成基础数组
                const base_array = try self.generateExpression(current.data.array_access.target);

                if (is_push and keys.items.len == 0) {
                    // $arr[] = &$var - 追加引用到数组
                    // ★R-339（§264）：改接批二十一已验收的 keep_ref 原语——原 php_array_push_ref
                    // 依赖从未实现的 PHPArray.pushRef，是 Zig 惰性编译掩盖下的死路。
                    const args = try self.allocator.alloc(Register, 2);
                    args[0] = base_array;
                    args[1] = ref_val;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_array_push_keep_ref",
                        .args = args,
                        .return_type = .php_value,
                    } }, null);
                } else if (is_push and keys.items.len >= 1) {
                    // ★R-339（§264）：内层 push `$a['x'][] =& $m`——keys 全部下钻
                    // vivify + ensure 中间层数组化（null ⇒ 静默 []，非标量 ⇒ 警告断链），
                    // 末层 push_keep_ref。
                    var cur = base_array;
                    for (keys.items) |kreg| {
                        const v_args = try self.allocator.alloc(Register, 2);
                        v_args[0] = cur;
                        v_args[1] = kreg;
                        const vref = try self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_elem_ref_vivify",
                            .args = v_args,
                            .return_type = .php_value,
                        } }, .php_value);
                        const e_args = try self.allocator.alloc(Register, 1);
                        e_args[0] = vref;
                        cur = try self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_ref_vivify_middle",
                            .args = e_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                    const p_args = try self.allocator.alloc(Register, 2);
                    p_args[0] = cur;
                    p_args[1] = ref_val;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_array_push_keep_ref",
                        .args = p_args,
                        .return_type = .php_value,
                    } }, null);
                } else if (keys.items.len == 1) {
                    // $arr[$key] = &$var - 设置引用到数组（同 R-339 改接 keep_ref 原语）
                    const args = try self.allocator.alloc(Register, 3);
                    args[0] = base_array;
                    args[1] = keys.items[0];
                    args[2] = ref_val;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_array_set_keep_ref",
                        .args = args,
                        .return_type = .php_value,
                    } }, null);
                } else if (keys.items.len >= 2) {
                    // ★R-339（§264）：多维下钻 `$a['x']['y'] =& $m`——前 n-1 层逐层
                    // vivify + ensure 中间层数组化（同内层 push 支），末层 set_keep_ref。
                    var cur = base_array;
                    for (keys.items[0 .. keys.items.len - 1]) |kreg| {
                        const v_args = try self.allocator.alloc(Register, 2);
                        v_args[0] = cur;
                        v_args[1] = kreg;
                        const vref = try self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_elem_ref_vivify",
                            .args = v_args,
                            .return_type = .php_value,
                        } }, .php_value);
                        const e_args = try self.allocator.alloc(Register, 1);
                        e_args[0] = vref;
                        cur = try self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_ref_vivify_middle",
                            .args = e_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                    const s_args = try self.allocator.alloc(Register, 3);
                    s_args[0] = cur;
                    s_args[1] = keys.items[keys.items.len - 1];
                    s_args[2] = ref_val;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_array_set_keep_ref",
                        .args = s_args,
                        .return_type = .php_value,
                    } }, null);
                }
            },
            else => {
                // 其他目标类型暂不支持
            },
        }
    }

    /// Generate null coalescing assignment (??=) with short-circuit evaluation.
    /// Only evaluates RHS and stores when target is null.
    fn generateNullCoalesceAssign(self: *Self, target_idx: Node.Index, rhs_idx: Node.Index) !Register {
        const target_node = self.getNode(target_idx) orelse return try self.emitWithResult(.const_null, .php_value);
        // 1. Read target value
        const current_value = try self.generateExpression(target_idx);

        // 2. Null check: current_value === null
        const null_reg = try self.emitWithResult(.{ .const_null = {} }, .php_value);
        const is_null = try self.emitWithResult(.{ .identical = .{ .lhs = current_value, .rhs = null_reg } }, .php_value);

        const rhs_block = try self.createBlock("coalesce_assign_rhs");
        const merge_block = try self.createBlock("coalesce_assign_merge");

        self.setTerminator(.{ .cond_br = .{
            .cond = is_null,
            .then_block = rhs_block,
            .else_block = merge_block,
        } });
        const lhs_end_block = self.current_block.?;

        // 3. RHS block: evaluate RHS, store to target, branch to merge
        self.setCurrentBlock(rhs_block);
        const rhs_value = try self.generateExpression(rhs_idx);

        // Store rhs_value back to target
        try self.storeValueToTarget(target_node, rhs_value);

        self.setTerminator(.{ .br = merge_block });
        const rhs_end_block = self.current_block.?;

        // 4. Merge: phi(current_value, rhs_value)
        self.setCurrentBlock(merge_block);
        const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .value = current_value, .block = lhs_end_block };
        incoming[1] = .{ .value = rhs_value, .block = rhs_end_block };
        return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
    }

    /// ★静态属性数组写回：`Class::$arr[...] = v` / `Class::$arr[] = v` 经 COW 克隆后，
    ///   必须把修改后的数组写回静态属性表。此前数组写回只覆盖 `$var` 根，
    ///   静态属性根的追加/键写被静默丢弃（AOT-CODEGEN-012 §275.4 D-4 取证时发现：
    ///   `DD::$log[] = $this->tag` 在 __destruct 内不生效，实为静态根写回缺失）。
    fn emitStaticPropertyArrayWriteback(self: *Self, target_node: *const Node, value_reg: Register) !void {
        var class_name = self.getString(target_node.data.static_property_access.class_name);
        const prop_name = self.getString(target_node.data.static_property_access.property_name);
        // 解析特殊类名（与 static_property_access 赋值同口径）
        if (std.mem.eql(u8, class_name, "self")) {
            if (!self.is_in_trait) {
                if (self.current_class) |cls| class_name = cls;
            }
        } else if (std.mem.eql(u8, class_name, "static")) {
            // static:: 保留运行时 LSB 解析
        }
        _ = try self.emit(.{ .static_property_set = .{
            .class_name = class_name,
            .property_name = prop_name,
            .value = value_reg,
        } }, null);
    }

    /// Store a value back to an assignment target (variable, property, static property, array element)
    fn storeValueToTarget(self: *Self, target_node: *const Node, value_reg: Register) !void {
        switch (target_node.tag) {
            .variable => {
                const var_name = self.getString(target_node.data.variable.name);
                if (self.isRefVar(var_name)) {
                    if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        const assign_args = try self.allocator.alloc(Register, 2);
                        assign_args[0] = ptr_reg;
                        assign_args[1] = value_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_ref_assign_ptr",
                            .args = assign_args,
                            .return_type = .void,
                        } }, null);
                    }
                } else {
                    // ★017-B：解绑后的 `global` 名按普通局部变量存储（`$g ??= v` 同口径）
                    const is_global = self.global_vars.contains(var_name) and
                        !self.unbound_global_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                    if (is_global or is_main) {
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = value_reg } }, null);
                    } else {
                        const var_reg = try self.getOrCreateVarRegister(var_name, value_reg.type_);
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = value_reg } }, null);
                    }
                }
                try self.symbol_table.defineVariable(var_name, .dynamic, self.current_location);
            },
            .static_property_access => {
                var class_name = self.getString(target_node.data.static_property_access.class_name);
                const prop_name = self.getString(target_node.data.static_property_access.property_name);
                if (std.mem.eql(u8, class_name, "self")) {
                    if (!self.is_in_trait) {
                        if (self.current_class) |cls| class_name = cls;
                    }
                } else if (std.mem.eql(u8, class_name, "static")) {
                    // static:: 保留运行时 LSB 解析
                }
                _ = try self.emit(.{ .static_property_set = .{
                    .class_name = class_name,
                    .property_name = prop_name,
                    .value = value_reg,
                } }, null);
            },
            .property_access => {
                const obj_reg = try self.generateExpression(target_node.data.property_access.target);
                const prop_name = self.getString(target_node.data.property_access.property_name);
                _ = try self.emit(.{ .property_set = .{
                    .object = obj_reg,
                    .property_name = prop_name,
                    .value = value_reg,
                } }, null);
            },
            .array_access => {
                const array_reg = try self.generateExpression(target_node.data.array_access.target);
                if (target_node.data.array_access.index) |idx| {
                    const key_reg = try self.generateExpression(idx);
                    _ = try self.emit(.{ .array_set = .{
                        .array = array_reg,
                        .key = key_reg,
                        .value = value_reg,
                    } }, null);
                }
            },
            else => {},
        }
    }

    /// Generate IR for compound assignment (+=, -=, *=, /=, %=, .=)
    /// Compound assignment: $a += $b is equivalent to $a = $a + $b
    fn generateCompoundAssignment(self: *Self, node: *const Node) !void {
        const compound_data = node.data.compound_assignment;
        const op_tag = compound_data.op;

        // Get target node
        const target_node = self.getNode(compound_data.target) orelse return;

        // ??= 需短路求值：仅在 target 为 null 时才求值 RHS 并存储
        if (op_tag == .double_question_equal) {
            _ = try self.generateNullCoalesceAssign(compound_data.target, compound_data.value);
            return;
        }

        // ★015-续3：字符串根偏移复合赋值 ⇒ 在算术/拼接前抛 PHP 同款 Error
        try self.emitStringOffsetRootGuard(target_node, true);
        // ★告警语义：已知数字/true 根 ⇒ 读前直接抛 Write-Error（PHP 无读告警）
        try self.emitScalarNumRootOpGuard(compound_data.target);

        // 检查是否是引用变量
        var is_ref = false;
        var ref_ptr_reg: ?Register = null; // 指针寄存器
        var current_value: Register = undefined;

        if (target_node.tag == .variable) {
            const var_name = self.getString(target_node.data.variable.name);
            if (self.isRefVar(var_name)) {
                // 保存指针寄存器
                if (self.lookupVarRegister(var_name)) |ptr_reg| {
                    is_ref = true;
                    ref_ptr_reg = ptr_reg;
                    // 解引用获取当前值
                    current_value = try self.generateExpression(compound_data.target);
                } else {
                    // 在 __main__ 中引用变量可能没有 alloca 寄存器（通过 global_set 存储）
                    // 回退为普通变量处理
                    current_value = try self.generateExpression(compound_data.target);
                }
            } else {
                // 普通变量，正常生成
                current_value = try self.generateExpression(compound_data.target);
            }
        } else {
            // 非变量目标（如数组元素）——★告警语义：null/false/未定义根走 PHP 读口径
            current_value = try self.generateIncReadOperand(compound_data.target);
        }

        // Generate right-hand side value
        const rhs_value = try self.generateExpression(compound_data.value);

        // Perform the operation based on the operator
        const result_reg = switch (op_tag) {
            .plus_equal => try self.emitWithResult(.{ .add = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
            .minus_equal => try self.emitWithResult(.{ .sub = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
            .asterisk_equal => try self.emitWithResult(.{ .mul = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
            .slash_equal => try self.emitWithResult(.{ .div = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
            .percent_equal => try self.emitWithResult(.{ .mod = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .dot_equal => try self.emitWithResult(.{ .concat = .{ .lhs = current_value, .rhs = rhs_value } }, .php_string),
            .star_star_equal => try self.emitWithResult(.{ .pow = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
            .caret_equal => try self.emitWithResult(.{ .bit_xor = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .and_equal => try self.emitWithResult(.{ .bit_and = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .or_equal => try self.emitWithResult(.{ .bit_or = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .less_less_equal => try self.emitWithResult(.{ .shl = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .greater_greater_equal => try self.emitWithResult(.{ .shr = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
            .double_question_equal => try self.generateNullCoalesce(current_value, rhs_value),
            else => return error.UnsupportedCompoundOperator,
        };

        // Store the result back to the target (write)
        switch (target_node.tag) {
            .variable => {
                const var_name = self.getString(target_node.data.variable.name);

                if (is_ref) {
                    // 如果是引用，直接传递指针寄存器（不load）
                    const assign_args = try self.allocator.alloc(Register, 2);
                    assign_args[0] = ref_ptr_reg.?; // 传递alloca指针
                    assign_args[1] = result_reg;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_ref_assign_ptr",
                        .args = assign_args,
                        .return_type = .void,
                    } }, null);
                } else {
                    // 检查是否是全局变量或在 __main__ 函数中
                    // ★017-B：`global $x; unset($x)` 后绑定已解除 ⇒ 本函数内的赋值新建局部变量，
                    //   不得写穿全局槽（全局保留 unset 前的旧值）。
                    const is_global = self.global_vars.contains(var_name) and
                        !self.unbound_global_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

                    if (is_global or is_main) {
                        // 写入全局表
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = result_reg } }, null);
                    } else {
                        // 普通变量，直接存储
                        const var_reg = try self.getOrCreateVarRegister(var_name, result_reg.type_);
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = result_reg } }, null);
                    }
                }

                // Update symbol table
                try self.symbol_table.defineVariable(var_name, .dynamic, self.current_location);
            },
            .array_access => {
                if (try self.tryEmitGlobalsElementWrite(target_node, result_reg)) {
                    // ★014-A：$GLOBALS['k'] += ... 已写回全局表
                } else if (try self.tryEmitUndefinedArrayRootWrite(target_node, result_reg, true)) {
                    // ★015：普通变量缺失根已建链并写回
                } else {
                    const array_reg = try self.generateExpression(target_node.data.array_access.target);
                    if (target_node.data.array_access.index) |idx| {
                        const key_reg = try self.generateExpression(idx);
                        _ = try self.emit(.{ .array_set = .{
                            .array = array_reg,
                            .key = key_reg,
                            .value = result_reg,
                        } }, null);
                    } else {
                        // $arr[] += value - not supported, would need to read last element
                        return error.UnsupportedCompoundOperator;
                    }
                }
            },
            .property_access => {
                const obj_reg = try self.generateExpression(target_node.data.property_access.target);
                const prop_name = self.getString(target_node.data.property_access.property_name);
                _ = try self.emit(.{ .property_set = .{
                    .object = obj_reg,
                    .property_name = prop_name,
                    .value = result_reg,
                } }, null);
            },
            .variable_property_access => {
                const obj_reg = try self.generateExpression(target_node.data.variable_property_access.target);
                const prop_reg = try self.generateExpression(target_node.data.variable_property_access.prop_variable);
                const args = try self.allocator.alloc(Register, 3);
                args[0] = obj_reg;
                args[1] = prop_reg;
                args[2] = result_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_object_set_dynamic",
                    .args = args,
                    .return_type = .php_value,
                } }, null);
            },
            .static_property_access => {
                var class_name = self.getString(target_node.data.static_property_access.class_name);
                const prop_name = self.getString(target_node.data.static_property_access.property_name);

                // 解析特殊类名 (self/static/parent)
                if (std.mem.eql(u8, class_name, "self")) {
                    if (!self.is_in_trait) {
                        if (self.current_class) |cls| class_name = cls;
                    }
                } else if (std.mem.eql(u8, class_name, "static")) {
                    // static:: 保留运行时 LSB 解析
                }

                _ = try self.emit(.{ .static_property_set = .{
                    .class_name = class_name,
                    .property_name = prop_name,
                    .value = result_reg,
                } }, null);
            },
            else => {},
        }
    }

    /// Generate IR for list() destructuring assignment
    fn generateListAssignment(self: *Self, node: *const Node) !void {
        const list_data = node.data.list_assignment;

        // Generate the array value
        const array_reg = try self.generateExpression(list_data.value);

        // Generate assignment for each target
        try self.generateListDestructure(list_data.targets, array_reg);
    }

    /// 统一的变量存储：全局变量用 global.set，局部变量用 store
    fn emitVariableStore(self: *Self, var_name: []const u8, value_reg: Register) !void {
        // ★017-B：解绑后的 `global` 名按普通局部变量存储（不写穿全局槽）
        const is_global = self.global_vars.contains(var_name) and
            !self.unbound_global_vars.contains(var_name);
        const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

        if (is_global or is_main) {
            _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = value_reg } }, null);
            // 如果变量有本地 alloca（闭包引用捕获预创建），也 store 到 alloca
            if (self.lookupVarRegister(var_name)) |ptr_reg| {
                _ = try self.emit(.{ .store = .{ .ptr = ptr_reg, .value = value_reg } }, null);
            }
            if (is_main and !is_global) {
                try self.global_vars.put(self.allocator, var_name, {});
            }
        } else {
            const var_reg = try self.getOrCreateVarRegister(var_name, value_reg.type_);
            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = value_reg } }, null);
        }
    }

    /// 递归处理 list/短数组解构赋值
    fn generateListDestructure(self: *Self, targets: []const Node.Index, array_reg: Register) !void {
        for (targets, 0..) |target_idx, i| {
            const target_node = self.getNode(target_idx) orelse continue;

            // 跳过空位（list(,$b) 中的逗号）
            if (target_node.tag == .list_empty) continue;

            // 检查是否是 array_pair（带键的解构）
            var actual_target_node = target_node;
            var use_key: bool = false;
            var key_node_idx: Node.Index = 0;

            if (target_node.tag == .array_pair) {
                // 带键解构: ['id' => $userId]
                key_node_idx = target_node.data.array_pair.key;
                const key_node = self.getNode(key_node_idx);
                if (key_node != null) {
                    use_key = true;
                }
                // 获取实际的目标节点
                const value_node = self.getNode(target_node.data.array_pair.value) orelse continue;
                actual_target_node = value_node;
            }

            // Extract element: 使用键或索引
            const elem_reg = blk: {
                if (use_key) {
                    const key_reg = try self.generateExpression(key_node_idx);
                    break :blk try self.emitWithResult(.{ .array_get = .{
                        .array = array_reg,
                        .key = key_reg,
                    } }, .php_value);
                } else {
                    const index_reg = try self.emitWithResult(.{ .const_int = @as(i64, @intCast(i)) }, .i64);
                    break :blk try self.emitWithResult(.{ .array_get = .{
                        .array = array_reg,
                        .key = index_reg,
                    } }, .php_value);
                }
            };

            if (actual_target_node.tag == .variable) {
                const var_name = self.getString(actual_target_node.data.variable.name);
                try self.emitVariableStore(var_name, elem_reg);
                try self.symbol_table.defineVariable(var_name, .dynamic, self.current_location);
            } else if (actual_target_node.tag == .array_init) {
                // 嵌套解构: [[$a, $b], [$c, $d]] = $nested
                const inner_elements = actual_target_node.data.array_init.elements;
                try self.generateListDestructure(inner_elements, elem_reg);
            } else if (actual_target_node.tag == .list_assignment) {
                // 嵌套 list() 解构: list($x, list($a, $b)) = $arr
                const inner_targets = actual_target_node.data.list_assignment.targets;
                try self.generateListDestructure(inner_targets, elem_reg);
            } else if (actual_target_node.tag == .property_access) {
                const obj_reg = try self.generateExpression(actual_target_node.data.property_access.target);
                const prop_name = self.getString(actual_target_node.data.property_access.property_name);
                _ = try self.emit(.{ .property_set = .{
                    .object = obj_reg,
                    .property_name = prop_name,
                    .value = elem_reg,
                } }, null);
            } else if (actual_target_node.tag == .array_access) {
                const arr_reg = try self.generateExpression(actual_target_node.data.array_access.target);
                if (actual_target_node.data.array_access.index) |key_idx| {
                    const key_reg = try self.generateExpression(key_idx);
                    _ = try self.emit(.{ .array_set = .{
                        .array = arr_reg,
                        .key = key_reg,
                        .value = elem_reg,
                    } }, null);
                }
            }
        }
    }

    /// Generate IR for constant declaration
    fn generateConstDecl(self: *Self, node: *const Node) !void {
        const const_data = node.data.const_decl;
        const const_name = self.getString(const_data.name);

        // Evaluate constant value (with constant folding)
        const value_reg = try self.generateExpression(const_data.value);

        // Emit call to php_define(name, value)
        const name_id = const_data.name;
        const name_reg = try self.emitWithResult(.{ .const_string = name_id }, .php_value);

        const args = try self.allocator.alloc(Register, 2);
        args[0] = name_reg;
        args[1] = value_reg;

        _ = try self.emitWithResult(.{ .call = .{
            .func_name = "php_define",
            .args = args,
            .return_type = .php_value,
        } }, .php_value);

        try self.symbol_table.defineConstant(const_name, .dynamic, self.current_location);
    }

    /// Generate IR for global statement
    fn generateGlobalStmt(self: *Self, node: *const Node) !void {
        // 安全检查：确保data字段有效
        if (node.tag != .global_stmt) return;

        const global_data = node.data.global_stmt;
        if (global_data.vars.len == 0) return;

        for (global_data.vars) |var_idx| {
            const var_node = self.getNode(var_idx) orelse continue;
            if (var_node.tag == .variable) {
                const var_name = self.getString(var_node.data.variable.name);
                // 标记为全局变量
                try self.global_vars.put(self.allocator, var_name, {});
                // ★017-B：重新 `global $x` 声明 ⇒ 重新建立局部绑定，清除此前的解绑状态
                _ = self.unbound_global_vars.remove(var_name);
            }
        }
    }

    /// Generate IR for static statement
    fn generateStaticStmt(self: *Self, node: *const Node) !void {
        const static_data = node.data.static_stmt;

        for (static_data.vars) |var_idx| {
            const var_node = self.getNode(var_idx) orelse continue;

            // 处理 static $var = value 形式
            if (var_node.tag == .assignment) {
                const lhs_idx = var_node.data.assignment.target;
                const rhs_idx = var_node.data.assignment.value;

                const lhs_node = self.getNode(lhs_idx) orelse continue;
                if (lhs_node.tag != .variable) continue;

                const var_name = self.getString(lhs_node.data.variable.name);

                // 记录为静态变量
                try self.static_vars.put(self.allocator, var_name, {});

                // 生成静态变量访问：先检查是否已初始化
                const func_name = if (self.current_function) |f| f.name else "global";
                const func_name_id = try self.module.?.internString(func_name);
                const func_name_reg = try self.emitWithResult(.{ .const_string = func_name_id }, .php_value);
                const var_name_id = try self.module.?.internString(var_name);
                const var_name_reg = try self.emitWithResult(.{ .const_string = var_name_id }, .php_value);

                // 调用 getStaticVar
                const get_args = try self.allocator.alloc(Register, 2);
                get_args[0] = func_name_reg;
                get_args[1] = var_name_reg;
                const current_val = try self.emitWithResult(.{ .call = .{ .func_name = "getStaticVar", .args = get_args, .return_type = .php_value } }, .php_value);

                // 如果是null（未初始化），则初始化
                const null_reg = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                const is_null = try self.emitWithResult(.{ .identical = .{ .lhs = current_val, .rhs = null_reg } }, .php_value);
                const then_block = try self.createBlock("static_init");
                const end_block = try self.createBlock("static_end");

                self.setTerminator(.{ .cond_br = .{ .cond = is_null, .then_block = then_block, .else_block = end_block } });

                // then块：初始化静态变量
                self.current_block = then_block;
                const init_val = try self.generateExpression(rhs_idx);
                const set_args = try self.allocator.alloc(Register, 3);
                set_args[0] = func_name_reg;
                set_args[1] = var_name_reg;
                set_args[2] = init_val;
                _ = try self.emitWithResult(.{ .call = .{ .func_name = "setStaticVar", .args = set_args, .return_type = .php_value } }, .php_value);
                self.setTerminator(.{ .br = end_block });

                // 继续执行
                self.current_block = end_block;

                // 创建局部变量指向静态变量
                const get_args2 = try self.allocator.alloc(Register, 2);
                get_args2[0] = func_name_reg;
                get_args2[1] = var_name_reg;
                const final_val = try self.emitWithResult(.{ .call = .{ .func_name = "getStaticVar", .args = get_args2, .return_type = .php_value } }, .php_value);
                const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = final_val } }, null);
            } else if (var_node.tag == .variable) {
                // 处理 static $var 形式（无初始值，默认null）
                const var_name = self.getString(var_node.data.variable.name);

                // 记录为静态变量
                try self.static_vars.put(self.allocator, var_name, {});

                const func_name = if (self.current_function) |f| f.name else "global";
                const func_name_id = try self.module.?.internString(func_name);
                const func_name_reg = try self.emitWithResult(.{ .const_string = func_name_id }, .php_value);
                const var_name_id = try self.module.?.internString(var_name);
                const var_name_reg = try self.emitWithResult(.{ .const_string = var_name_id }, .php_value);

                const get_args = try self.allocator.alloc(Register, 2);
                get_args[0] = func_name_reg;
                get_args[1] = var_name_reg;
                const current_val = try self.emitWithResult(.{ .call = .{ .func_name = "getStaticVar", .args = get_args, .return_type = .php_value } }, .php_value);

                const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
                _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = current_val } }, null);
            }
        }
    }

    // ========================================================================
    // Expression Generation
    // ========================================================================

    /// Generate IR for an expression, returning the result register
    pub fn generateExpression(self: *Self, index: Node.Index) anyerror!Register {
        const node = self.getNode(index) orelse {
            return self.emitWithResult(.const_null, .php_value);
        };
        self.updateLocation(node.main_token);

        return switch (node.tag) {
            // Literals
            .literal_int => self.generateLiteralInt(node),
            .literal_float => self.generateLiteralFloat(node),
            .literal_string => self.generateLiteralString(node),
            .literal_bool => self.generateLiteralBool(node),
            .literal_null => self.emitWithResult(.const_null, .php_value),
            .magic_constant => self.generateMagicConstant(node),

            // include/require 表达式（PHP 语义：值 = 被包含文件顶层 return）
            .include_stmt, .require_stmt => self.generateIncludeExpr(node),

            // Variables
            .variable => self.generateVariable(node),
            .variable_variable => self.generateVariableVariable(node),

            // Expressions
            .binary_expr => self.generateBinaryExpr(node),
            .unary_expr => self.generateUnaryExpr(node),
            .postfix_expr => self.generatePostfixExpr(node),
            .ternary_expr => self.generateTernaryExpr(node),

            // Function calls
            .function_call => self.generateFunctionCall(node),
            .method_call => self.generateMethodCall(node),
            .static_method_call => self.generateStaticMethodCall(node),
            .dynamic_static_method_call => self.generateDynamicStaticMethodCall(node),
            .dynamic_static_property_access => self.generateDynamicStaticPropertyAccess(node),
            .dynamic_class_constant_access => self.generateDynamicClassConstantAccess(node),
            .dynamic_class_const_name_access => self.generateDynamicClassConstNameAccess(node),

            // Array operations
            .array_init => self.generateArrayInit(node),
            .array_access => self.generateArrayAccess(node),

            // Object operations
            .object_instantiation => self.generateObjectInstantiation(node),
            .anonymous_class => self.generateAnonymousClass(node),
            .property_access => self.generatePropertyAccess(node),
            .safe_property_access => self.generateSafePropertyAccess(node),
            .variable_property_access => self.generateVariablePropertyAccess(node),
            .static_property_access => self.generateStaticPropertyAccess(node),
            .class_constant_access => self.generateClassConstantAccess(node),

            // Closures
            .closure => self.generateClosure(node),
            .arrow_function => self.generateArrowFunction(node),

            // Generator expressions
            .yield_expr => self.generateYieldExpr(node),
            .yield_from_expr => self.generateYieldFromExpr(node),

            // Special expressions
            .match_expr => self.generateMatchExpr(node),
            .clone_with_expr => self.generateCloneWithExpr(node),
            .named_arg => self.generateNamedArg(node),
            .cast_expr => self.generateCastExpr(node),
            .expr_list => blk: {
                // 表达式列表：顺序执行所有表达式，返回最后一个的值
                const exprs = node.data.expr_list.exprs;
                var last_reg: Register = try self.emitWithResult(.const_null, .php_value);
                for (exprs) |expr_idx| {
                    last_reg = try self.generateExpression(expr_idx);
                }
                break :blk last_reg;
            },

            // $this 表达式 - 返回this参数寄存器
            .self_expr => blk: {
                if (self.lookupVarRegister("this")) |ptr_reg| {
                    break :blk self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
                }
                break :blk self.emitWithResult(.const_null, .php_value);
            },

            // Assignment as expression — 返回已赋值的寄存器，不重新求值
            .assignment => try self.generateAssignment(node),

            // Compound assignment as expression
            .compound_assignment => blk: {
                const compound_data = node.data.compound_assignment;

                // Get target node
                const target_node = self.getNode(compound_data.target) orelse {
                    break :blk try self.emitWithResult(.const_null, .php_value);
                };

                // ??= 需短路求值：仅在 target 为 null 时才求值 RHS 并存储
                if (compound_data.op == .double_question_equal) {
                    break :blk try self.generateNullCoalesceAssign(compound_data.target, compound_data.value);
                }

                // ★015-续3：字符串根偏移复合赋值 ⇒ 在算术/拼接前抛 PHP 同款 Error
                try self.emitStringOffsetRootGuard(target_node, true);
                // ★告警语义：已知数字/true 根 ⇒ 读前直接抛 Write-Error（PHP 无读告警）
                try self.emitScalarNumRootOpGuard(compound_data.target);

                // Generate current value of target (read)
                // ★告警语义：null/false/未定义根走 PHP 读口径（Undefined array key）
                const current_value = try self.generateIncReadOperand(compound_data.target);

                // Generate right-hand side value
                const rhs_value = try self.generateExpression(compound_data.value);

                // Perform the operation based on the operator
                const result_reg = switch (compound_data.op) {
                    .plus_equal => try self.emitWithResult(.{ .add = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
                    .minus_equal => try self.emitWithResult(.{ .sub = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
                    .asterisk_equal => try self.emitWithResult(.{ .mul = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
                    .slash_equal => try self.emitWithResult(.{ .div = .{ .lhs = current_value, .rhs = rhs_value } }, current_value.type_),
                    .percent_equal => try self.emitWithResult(.{ .mod = .{ .lhs = current_value, .rhs = rhs_value } }, .i64),
                    .dot_equal => try self.emitWithResult(.{ .concat = .{ .lhs = current_value, .rhs = rhs_value } }, .php_string),
                    .double_question_equal => try self.generateNullCoalesce(current_value, rhs_value),
                    else => try self.emitWithResult(.const_null, .php_value),
                };

                // Store the result back to the target (write)
                switch (target_node.tag) {
                    .variable => {
                        const var_name = self.getString(target_node.data.variable.name);

                        if (self.isRefVar(var_name)) {
                            if (self.lookupVarRegister(var_name)) |ptr_reg| {
                                const assign_args = try self.allocator.alloc(Register, 2);
                                assign_args[0] = ptr_reg;
                                assign_args[1] = result_reg;
                                _ = try self.emit(.{ .call = .{
                                    .func_name = "php_ref_assign_ptr",
                                    .args = assign_args,
                                    .return_type = .void,
                                } }, null);
                            }
                        } else {
                            // ★017-B：解绑后的 `global` 名按普通局部变量处理（与赋值主路径同口径）
                            const is_global = self.global_vars.contains(var_name) and
                                !self.unbound_global_vars.contains(var_name);
                            const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                            if (is_global or is_main) {
                                _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = result_reg } }, null);
                            } else {
                                const var_reg = try self.getOrCreateVarRegister(var_name, result_reg.type_);
                                _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = result_reg } }, null);
                            }
                        }
                        try self.symbol_table.defineVariable(var_name, .dynamic, self.current_location);
                    },
                    .array_access => {
                        if (try self.tryEmitGlobalsElementWrite(target_node, result_reg)) {
                            // ★014-A：$GLOBALS['k'] += ... 已写回全局表
                        } else if (try self.tryEmitUndefinedArrayRootWrite(target_node, result_reg, true)) {
                            // ★015：普通变量缺失根已建链并写回
                        } else {
                            const array_reg = try self.generateExpression(target_node.data.array_access.target);
                            if (target_node.data.array_access.index) |idx| {
                                const key_reg = try self.generateExpression(idx);
                                _ = try self.emit(.{ .array_set = .{
                                    .array = array_reg,
                                    .key = key_reg,
                                    .value = result_reg,
                                } }, null);
                            } else {
                                // $arr[] += value - not supported
                                return error.UnsupportedCompoundOperator;
                            }
                        }
                    },
                    .property_access => {
                        const obj_reg = try self.generateExpression(target_node.data.property_access.target);
                        const prop_name = self.getString(target_node.data.property_access.property_name);
                        _ = try self.emit(.{ .property_set = .{
                            .object = obj_reg,
                            .property_name = prop_name,
                            .value = result_reg,
                        } }, null);
                    },
                    .variable_property_access => {
                        const obj_reg = try self.generateExpression(target_node.data.variable_property_access.target);
                        const prop_reg = try self.generateExpression(target_node.data.variable_property_access.prop_variable);
                        const args = try self.allocator.alloc(Register, 3);
                        args[0] = obj_reg;
                        args[1] = prop_reg;
                        args[2] = result_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_object_set_dynamic",
                            .args = args,
                            .return_type = .php_value,
                        } }, null);
                    },
                    .static_property_access => {
                        var class_name = self.getString(target_node.data.static_property_access.class_name);
                        const prop_name = self.getString(target_node.data.static_property_access.property_name);

                        // 解析特殊类名 (self/static/parent)
                        if (std.mem.eql(u8, class_name, "self") or std.mem.eql(u8, class_name, "static")) {
                            if (self.current_class) |cls| {
                                class_name = cls;
                            }
                        }

                        _ = try self.emit(.{ .static_property_set = .{
                            .class_name = class_name,
                            .property_name = prop_name,
                            .value = result_reg,
                        } }, null);
                    },
                    else => {},
                }

                // Return the result value
                break :blk result_reg;
            },

            // PHP 8.0: throw as expression (e.g., $a ?: throw new Ex())
            .throw_stmt => blk: {
                const throw_data = node.data.throw_stmt;
                const exception_reg = try self.generateExpression(throw_data.expression);
                self.setTerminator(.{ .throw = exception_reg });
                // 创建不可达块，让后续代码生成继续（运行时永远不会执行到这里）
                const unreachable_block = try self.createBlock("throw_unreachable");
                self.setCurrentBlock(unreachable_block);
                break :blk try self.emitWithResult(.const_null, .php_value);
            },

            else => self.emitWithResult(.const_null, .php_value),
        };
    }

    /// Generate IR for integer literal
    fn generateLiteralInt(self: *Self, node: *const Node) !Register {
        const value = node.data.literal_int.value;

        // Constant folding: just emit the constant
        return self.emitWithResult(.{ .const_int = value }, .i64);
    }

    /// Generate IR for float literal
    fn generateLiteralFloat(self: *Self, node: *const Node) !Register {
        const value = node.data.literal_float.value;
        return self.emitWithResult(.{ .const_float = value }, .f64);
    }

    /// F-89：双引号串的 **原文** 解码（★AOT-only；共享层 `src/compiler/parser.zig:134 unescapeDoubleQuoted` 一字未动）。
    /// ★为什么必须回到 token 原文重解、不能在 parser 已产出的值上"再解一遍"：
    ///   `"\x41"` 与 `"\\\x41"` 经 parser 后**逐字相同**（都是 4 字符 `\x41`），而 PHP 的正解分别是 `A` 与 `\A`
    ///   ⇒ 二次解码必然把后者解错（工单 §71.5 已实测该形）。⇒ 只有原文能区分两者。
    /// ★覆盖判定（刻意**不**碰单引号/反引号，那两支配法与 parser 现行为一致）：
    ///   ① 整枚双引号字面量＝原文以 `"` 开头且以 `"` 结尾 ⇒ 去引号后解；
    ///   ② 插值串的文本片段（含 heredoc 片段）＝`main_token.tag == .t_encapsed_and_whitespace` ⇒ 原文即片段内容，直接解
    ///      （实测：`"{$a}\x41"` 与 `<<<EOT … \x41 … EOT` 都走这条，片段本身不带引号）。
    ///   其余 ⇒ 返回 null，沿用 parser 的值。
    /// ★解码集＝PHP 8.5.8 逐臂实测（工单 §71.5，期望值一律 chr() 构造防自证）：
    ///   `\n \r \t \v(0x0B) \f(0x0C) \e(0x1B) \\ \$ \"` ＋ 八进制 `\ooo`（**1~3 位取满即止** ⇒ `\1000`＝`chr(64)."0"`；
    ///   值按 256 取模 ⇒ `\777`＝`0xFF`；PHP 那句 overflow Warning 属**编译期**诊断，不在本支）＋
    ///   十六进制 `\xHH`/`\xH`（★**大写 X 同解**；无有效位⇒原样保留 ⇒ `"\x"`＝2 字符、`"\xg1"`＝4 字符）＋
    ///   `\u{…}`（★**必须有花括号**：`"\u41"` 原样；越界/代理位⇒原样，PHP 那形是 Parse error＝已登记另案）。
    /// ★内存：返回的切片由 `self.allocator` 拥有（编译期生命周期）；调用方 intern 后不释放＝与既有
    ///   `tryMakeConstValue` 的 `dupe` 同一口径，长度上限＝原文长度，无额外放大。
    fn doubleQuotedTextFromSource(self: *const Self, node: *const Node) !?[]const u8 {
        const src = self.source_buffer orelse return null;
        const start = node.main_token.loc.start;
        const end = node.main_token.loc.end;
        if (end <= start or end > src.len) return null;
        if (node.data.literal_string.quote_type != .double) return null;

        var raw = src[start..end];
        const wrapped = raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"';
        if (!wrapped and node.main_token.tag != .t_encapsed_and_whitespace) return null;
        if (wrapped) raw = raw[1 .. raw.len - 1];

        var out = try std.ArrayList(u8).initCapacity(self.allocator, raw.len);
        errdefer out.deinit(self.allocator);
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c != '\\' or i + 1 >= raw.len) { // ★末位落单的反斜杠：PHP 也原样保留
                try out.append(self.allocator, c);
                i += 1;
                continue;
            }
            const n = raw[i + 1];
            switch (n) {
                'n' => {
                    try out.append(self.allocator, '\n');
                    i += 2;
                },
                'r' => {
                    try out.append(self.allocator, '\r');
                    i += 2;
                },
                't' => {
                    try out.append(self.allocator, '\t');
                    i += 2;
                },
                'v' => {
                    try out.append(self.allocator, 0x0B);
                    i += 2;
                },
                'f' => {
                    try out.append(self.allocator, 0x0C);
                    i += 2;
                },
                'e' => {
                    try out.append(self.allocator, 0x1B);
                    i += 2;
                },
                '\\' => {
                    try out.append(self.allocator, '\\');
                    i += 2;
                },
                '$' => {
                    try out.append(self.allocator, '$');
                    i += 2;
                },
                '"' => {
                    try out.append(self.allocator, '"');
                    i += 2;
                },
                '0'...'7' => {
                    var val: u32 = 0;
                    var j: usize = i + 1;
                    while (j < raw.len and j <= i + 3 and raw[j] >= '0' and raw[j] <= '7') : (j += 1) {
                        val = val * 8 + (raw[j] - '0');
                    }
                    try out.append(self.allocator, @truncate(val)); // ★按 256 取模＝PHP 口径（`\777`⇒0xFF）
                    i = j;
                },
                'x', 'X' => {
                    var val: u32 = 0;
                    var j: usize = i + 2;
                    while (j < raw.len and j <= i + 3 and std.ascii.isHex(raw[j])) : (j += 1) {
                        const hd = std.fmt.charToDigit(raw[j], 16) catch break; // ★先落局部再累加：`x + f() catch break` 会把 break 的值硬塞进 error union（实测编译错）
                        val = val * 16 + hd;
                    }
                    if (j == i + 2) { // 无有效十六进制位 ⇒ 原样 `\x`
                        try out.append(self.allocator, '\\');
                        try out.append(self.allocator, n);
                        i += 2;
                    } else {
                        try out.append(self.allocator, @truncate(val));
                        i = j;
                    }
                },
                'u' => {
                    var handled = false;
                    if (i + 2 < raw.len and raw[i + 2] == '{') {
                        var k: usize = i + 3;
                        var cp: u32 = 0;
                        var ndig: usize = 0;
                        while (k < raw.len and raw[k] != '}') {
                            if (!std.ascii.isHex(raw[k])) break;
                            const ud = std.fmt.charToDigit(raw[k], 16) catch break;
                            cp = cp * 16 + ud;
                            k += 1;
                            ndig += 1;
                        }
                        const closed = k < raw.len and raw[k] == '}';
                        if (closed and ndig > 0 and ndig <= 6 and cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) {
                            var buf: [4]u8 = undefined;
                            const enc = std.unicode.utf8Encode(@intCast(cp), &buf) catch 0;
                            if (enc > 0) {
                                try out.appendSlice(self.allocator, buf[0..enc]);
                                i = k + 1;
                                handled = true;
                            }
                        }
                    }
                    if (!handled) { // ★无花括号／越界／代理位 ⇒ 只吐反斜杠，其后文本逐字保留
                        try out.append(self.allocator, '\\');
                        i += 1;
                    }
                },
                else => { // 未识别转义 ⇒ 反斜杠＋原字符（PHP 与 parser 同口径，禁过解）
                    try out.append(self.allocator, '\\');
                    try out.append(self.allocator, n);
                    i += 2;
                },
            }
        }
        return try out.toOwnedSlice(self.allocator);
    }

    /// F-89 统一 intake：双引号形回原文重解，单引号/反引号/无源文可用时沿用 parser 的值。
    fn literalStringText(self: *const Self, node: *const Node) ![]const u8 {
        if (try self.doubleQuotedTextFromSource(node)) |decoded| return decoded;
        return self.getString(node.data.literal_string.value);
    }

    /// 非外抛版本：给**签名不可外抛**的折叠函数（`getConstantValue`／`evalConstantExprToTypeDef`）用。
    /// ★解码只在分配失败时回退 parser 值——编译期分配失败本身就会让整次编译在后一步终止，
    ///   这里不外抛是为了**不动那两个函数的签名**（13 个调用点牵连），不是吞错续跑。
    fn literalStringTextOrParser(self: *const Self, node: *const Node) []const u8 {
        return self.literalStringText(node) catch self.getString(node.data.literal_string.value);
    }

    /// Generate IR for string literal
    fn generateLiteralString(self: *Self, node: *const Node) !Register {
        const string_id = node.data.literal_string.value;

        // Intern string in module
        if (self.module) |module| {
            // ★F-89：走 `literalStringText`（双引号原文重解）。★下面的 `无 module` 兜底分支**刻意不解**：
            //   那条只能拿 AST 字符串表的 id，不建新 id 就无处登记解码后的串（实测仅在单测路径命中）。
            const str = try self.literalStringText(node);
            const interned_id = try module.internString(str);
            return self.emitWithResult(.{ .const_string = interned_id }, .php_string);
        }

        return self.emitWithResult(.{ .const_string = string_id }, .php_string);
    }

    /// Generate IR for boolean literal
    fn generateLiteralBool(self: *Self, node: *const Node) !Register {
        // Boolean value is determined by the token
        const is_true = node.main_token.tag == .k_true;
        return self.emitWithResult(.{ .const_bool = is_true }, .bool);
    }

    fn generateMagicConstant(self: *Self, node: *const Node) !Register {
        const kind = node.data.magic_constant.kind;
        const module = self.module orelse return self.emitWithResult(.const_null, .php_value);

        return switch (kind) {
            .line => self.emitWithResult(.{ .const_int = @as(i64, @intCast(self.current_location.line)) }, .php_value),
            .file => blk: {
                const s = module.source_file;
                const id = try module.internString(s);
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
            .dir => blk: {
                const dir = std.fs.path.dirname(module.source_file) orelse "";
                const id = try module.internString(dir);
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
            .function => blk: {
                const raw_name = if (self.current_function) |f| f.name else "";
                // 剥离 "Class::" 前缀，__FUNCTION__ 只返回方法名
                const name = if (std.mem.lastIndexOf(u8, raw_name, "::")) |idx|
                    raw_name[idx + 2 ..]
                else
                    raw_name;
                const id = try module.internString(name);
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
            .class => blk: {
                const name = self.lookupCurrentClassName() orelse "";
                const id = try module.internString(name);
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
            .method => blk: {
                const class_name = self.lookupCurrentClassName() orelse "";
                const raw_name = if (self.current_function) |f| f.name else "";
                // func_name 可能已经是 "Class::method" 形式，取最后一段作为方法名
                const method_part = if (std.mem.lastIndexOf(u8, raw_name, "::")) |idx|
                    raw_name[idx + 2 ..]
                else
                    raw_name;
                var buf: [256]u8 = undefined;
                const full = if (class_name.len > 0)
                    std.fmt.bufPrint(&buf, "{s}::{s}", .{ class_name, method_part }) catch method_part
                else
                    method_part;
                const id = try module.internString(full);
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
            .namespace => blk: {
                // AOT-CODEGEN-010 §8 #5：__NAMESPACE__ 取生成期已维护的命名空间状态
                //（generateNamespaceStatement 随 namespace 语句更新，含大括号块的 prev_ns 保存/恢复）。
                // 原先硬编码 internString("") ⇒ `namespace Foo;` 后恒取空串。
                const id = try module.internString(self.current_namespace orelse "");
                break :blk self.emitWithResult(.{ .const_string = id }, .php_value);
            },
        };
    }

    /// ★P0 include/require 静态闭环：
    ///   - 路径只接受编译期可求值形态：字符串字面量、`__DIR__`/`__FILE__`、及其 `.` 拼接；
    ///     动态路径（变量/函数调用等）明确报错，不静默产出 null。
    ///   - 生成对占位单元名的调用：普通 `__aot_inc_<abs>`、once `__aot_inc_once_<abs>`；
    ///     多文件合并期改写为 `__aot_file_main_N` / once 包装函数，并按真实 require
    ///     位置与条件执行（不再启动期无条件预执行）。
    ///   - 返回值：被包含文件顶层显式 `return` 的值；无 return 的文件由合并期补
    ///     `int(1)`（PHP include 语义）。
    fn generateIncludeExpr(self: *Self, node: *const Node) !Register {
        const data = node.data.include_stmt;
        const raw_path = (try self.foldStaticIncludePath(data.path)) orelse {
            // 动态路径（`require $path` 等）：AOT 产物无解释器，无法按运行时字符串
            // 载入文件。编译期只发 warning，不阻断整文件编译（Laravel 的
            // ServiceProvider/Env 等方法里存在此类写法，未必会被执行）；真正
            // 运行到该 include 时由运行时助手抛 Error。
            self.diagnostics.reportWarning(
                self.current_location,
                "AOT: dynamic include/require path cannot be resolved at compile time; only statically collected file units can be dispatched at runtime, otherwise Error is thrown",
                .{},
            );
            const path_reg = try self.generateExpression(data.path);
            const call_args = try self.allocator.alloc(Register, 1);
            call_args[0] = path_reg;
            return self.emitWithResult(.{ .call = .{
                .func_name = if (data.is_once) "php_include_dynamic_once" else "php_include_dynamic",
                .args = call_args,
                .return_type = .php_value,
            } }, .php_value);
        };
        if (!self.multi_file_aot) {
            self.diagnostics.reportError(
                self.current_location,
                "AOT: include/require expression requires multi-file compilation",
                .{},
            );
            return self.emitWithResult(.const_null, .php_value);
        }
        const abs_path = try std.fs.path.resolve(self.allocator, &[_][]const u8{raw_path});
        const unit_name = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{
            if (data.is_once) "__aot_inc_once_" else "__aot_inc_",
            abs_path,
        });
        const args = try self.allocator.alloc(Register, 0);
        return self.emitWithResult(.{ .call = .{
            .func_name = unit_name,
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// include/require 路径的编译期折叠（字面量 / __DIR__ / __FILE__ / 字符串拼接）。
    fn foldStaticIncludePath(self: *Self, index: Node.Index) anyerror!?[]const u8 {
        const node = self.getNode(index) orelse return null;
        switch (node.tag) {
            .literal_string => return self.getString(node.data.literal_string.value),
            .magic_constant => {
                const module = self.module orelse return null;
                return switch (node.data.magic_constant.kind) {
                    .dir => std.fs.path.dirname(module.source_file) orelse "",
                    .file => module.source_file,
                    else => null,
                };
            },
            .binary_expr => {
                const b = node.data.binary_expr;
                if (b.op != .dot) return null;
                const lhs = (try self.foldStaticIncludePath(b.lhs)) orelse return null;
                const rhs = (try self.foldStaticIncludePath(b.rhs)) orelse return null;
                return try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lhs, rhs });
            },
            else => return null,
        }
    }

    fn lookupCurrentClassName(self: *Self) ?[]const u8 {
        var i: usize = self.symbol_table.scope_stack.items.len;
        while (i > 0) {
            i -= 1;
            const scope = self.symbol_table.scope_stack.items[i];
            if (scope.kind == .class) {
                return scope.name;
            }
        }
        return null;
    }

    /// 解析类名：处理命名空间、别名、导入
    /// @param class_name 原始类名（可能是短名、别名、完全限定名）
    /// @return 完整的类名（包含命名空间）
    fn resolveClassName(self: *Self, class_name: []const u8) ![]const u8 {
        // 1. 空类名
        if (class_name.len == 0) return class_name;

        // 1.5 特殊关键字
        // self → 编译时解析为定义类（不需要 LSB）
        // static → 保留，运行时通过 getCurrentCalledClass() 解析（LSB）
        // parent → 保留，运行时解析
        if (std.mem.eql(u8, class_name, "self")) {
            if (self.current_class) |cls| return cls;
            return class_name;
        }
        if (std.mem.eql(u8, class_name, "parent") or std.mem.eql(u8, class_name, "static")) {
            return class_name;
        }

        // 2. 完全限定名（以 \ 开头）
        if (class_name[0] == '\\') {
            return class_name[1..]; // 去掉前导 \
        }

        // 3. 检查是否包含命名空间分隔符（已经是完整名）
        if (std.mem.indexOf(u8, class_name, "\\")) |_| {
            return class_name;
        }

        // 4. 检查别名表（use App\Service as S）
        if (self.namespace_aliases.get(class_name)) |full_name| {
            return full_name;
        }

        // 5. 检查导入表（use App\Service）
        if (self.namespace_imports.get(class_name)) |full_name| {
            return full_name;
        }

        // 6. 加上当前命名空间
        if (self.current_namespace) |ns| {
            return try std.fmt.allocPrint(self.allocator, "{s}\\{s}", .{ ns, class_name });
        }

        return class_name;
    }

    /// 获取完整的类名（包含命名空间）
    /// @param class_name 类的短名
    /// @return 完整的类名
    fn getFullClassName(self: *Self, class_name: []const u8) ![]const u8 {
        if (std.mem.indexOfScalar(u8, class_name, '\\') != null) {
            return class_name;
        }
        if (self.current_namespace) |ns| {
            return try std.fmt.allocPrint(self.allocator, "{s}\\{s}", .{ ns, class_name });
        }
        return class_name;
    }

    /// 类型位点（参数/返回）名字的归一口径（F-24b）：
    ///   这些名字来自 `parseType`（parser.zig:4317-4333）保存的**原文切片**，parser 的
    ///   `resolveName` **没有**经过它们 ⇒ `\Throwable`（完全限定）与 `RE`（`use ... as RE` 别名）
    ///   都会原样进 `php_coerce_value(..., "<name>", ...)`，运行期按**字面名**查类 ⇒ 合法实参被
    ///   判成 TypeError（门 T 实测 t2/t6；同一名字里的裸反斜杠还会让生成码编译失败，见 t1/t4/t5/t14）。
    ///   只对「类类型」做归一：标量/混配类型必须原样，否则 `namespace App` 下的 `int` 会被加前缀成
    ///   `App\int`（语料 826 处标量参数即炸）；self/parent/static 交给运行期 LSB 语义，不得提前展开。
    fn normalizeClassTypeName(self: *Self, raw: []const u8) ![]const u8 {
        if (raw.len == 0) return raw;
        if (std.mem.indexOfScalar(u8, raw, '|') != null or std.mem.indexOfScalar(u8, raw, '&') != null) return raw;
        if (std.mem.eql(u8, raw, "mixed")) return raw;
        if (ConcreteType.fromString(raw) != null) return raw;
        if (std.mem.eql(u8, raw, "self") or std.mem.eql(u8, raw, "parent") or std.mem.eql(u8, raw, "static")) return raw;
        return try self.resolveClassName(raw);
    }

    /// 父类 / 接口位点的类名取值口径（F-24c）：
    ///   `.variable`（`extends X` / `implements X` 走 parseExpression ⇒ parser 主名分支）
    ///   在 parser 侧已经过 `PHPContext.resolveName`（src/compiler/root.zig:152-176）解析
    ///   —— 前导 `\` 已剥、`use` 别名与当前命名空间前缀都已施加 ⇒ **AOT 禁止二次解析**；
    ///   否则 `namespace App; class E extends \Exception` 会被再加前缀成 `App\Exception`
    ///   （门 T 实测 t7/t8/t12/t13：内建基类整族方法丢失、`get_parent_class` 失真、
    ///   `implements \JsonSerializable` 变空对象；t11 反向：`\Base` 被错认同命名空间同名类）。
    ///   `.named_type`（参数/返回/catch 类型位点走 parseType，:4317-4333 存**原文切片**，
    ///   含前导 `\`）未经解析 ⇒ 仍须走 resolveClassName，两种来源不可混用同一口径。
    fn containerTypeRefName(self: *Self, node: *const Node) !?[]const u8 {
        switch (node.tag) {
            .variable => return self.getString(node.data.variable.name),
            .named_type => return try self.resolveClassName(self.getString(node.data.named_type.name)),
            .literal_string => return try self.resolveClassName(self.getString(node.data.literal_string.value)),
            else => return null,
        }
    }

    /// 处理 use 语句
    /// @param use_node use 语句节点
    fn generateUseStatement(self: *Self, use_node: *const Node) !void {
        if (use_node.tag != .use_stmt) return;

        const use_data = use_node.data.use_stmt;
        const full_name = self.getString(use_data.namespace);

        // ★P0：`use function Foo\bar;` 必须按函数导入解析，不能混入类导入表；
        //   调用点 `bar()` 需解析到 `Foo\bar`（Laravel 大量使用该形态）。
        if (use_data.use_type == 1) {
            if (use_data.alias) |alias_id| {
                try self.namespace_function_imports.put(self.allocator, self.getString(alias_id), full_name);
            } else {
                try self.namespace_function_imports.put(self.allocator, getLastPart(full_name), full_name);
            }
            return;
        }

        if (use_data.alias) |alias_id| {
            // use App\Service as S
            const alias = self.getString(alias_id);
            try self.namespace_aliases.put(self.allocator, alias, full_name);
        } else {
            // use App\Service
            const short_name = getLastPart(full_name);
            try self.namespace_imports.put(self.allocator, short_name, full_name);
        }
    }

    /// 获取完整名称的最后一部分
    /// @param full_name 完整名称（如 "App\\Utils\\Helper"）
    /// @return 最后一部分（如 "Helper"）
    fn getLastPart(full_name: []const u8) []const u8 {
        var i: usize = full_name.len;
        while (i > 0) {
            i -= 1;
            if (full_name[i] == '\\') {
                return full_name[i + 1 ..];
            }
        }
        return full_name;
    }

    /// 处理 namespace 语句（仅设置 current_namespace，body 已在顶层循环中展开）
    /// @param namespace_node namespace 语句节点
    fn generateNamespaceStatement(self: *Self, namespace_node: *const Node) !void {
        if (namespace_node.tag != .namespace_stmt) return;

        const ns_data = namespace_node.data.namespace_stmt;
        const ns_name = self.getString(ns_data.name);
        // 空名表示全局命名空间
        if (ns_name.len == 0) {
            self.current_namespace = null;
        } else {
            self.current_namespace = ns_name;
        }
    }

    /// Generate IR for binary expression
    fn generateBinaryExpr(self: *Self, node: *const Node) !Register {
        const bin_data = node.data.binary_expr;

        // 常量字符串折叠
        if (bin_data.op == .dot) {
            const lhs_node = self.getNode(bin_data.lhs);
            const rhs_node = self.getNode(bin_data.rhs);

            if (lhs_node != null and rhs_node != null and
                lhs_node.?.tag == .literal_string and rhs_node.?.tag == .literal_string)
            {
                // ★F-89：这里**不能**用 `getString(id)`——那是 parser 的半成品值（`"\x41"` 仍是 4 字符），
                //   折叠出来的就是错串。⇒ 两个操作数都改走 `literalStringText`（双引号回原文重解，单引号沿用）。
                const lhs_str = try self.literalStringText(lhs_node.?);
                const rhs_str = try self.literalStringText(rhs_node.?);
                const folded = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lhs_str, rhs_str });
                const folded_id = try self.module.?.internString(folded);
                return try self.emitWithResult(.{ .const_string = folded_id }, .php_string);
            }
        }

        // Try constant folding first
        if (try self.tryConstantFold(node)) |folded_reg| {
            return folded_reg;
        }

        // 短路求值：&&, ||, ??
        if (bin_data.op == .k_and or bin_data.op == .double_ampersand or
            bin_data.op == .k_or or bin_data.op == .double_pipe or
            bin_data.op == .double_question)
        {
            if (bin_data.op == .double_question) {
                return try self.generateNullCoalesceShortCircuit(bin_data.lhs, bin_data.rhs);
            }
            return try self.generateShortCircuitLogical(bin_data.lhs, bin_data.rhs, bin_data.op);
        }

        // Generate operands
        var lhs_reg: Register = undefined;
        var rhs_reg: Register = undefined;
        lhs_reg = try self.generateExpression(bin_data.lhs);
        rhs_reg = try self.generateExpression(bin_data.rhs);

        // 推断算术运算的结果类型
        // 如果任一操作数是php_value，结果就是php_value
        // 否则使用左操作数的类型
        const arith_result_type = blk: {
            const lhs_tag = @as(std.meta.Tag(Type), lhs_reg.type_);
            const rhs_tag = @as(std.meta.Tag(Type), rhs_reg.type_);
            if (lhs_tag == .php_value or rhs_tag == .php_value) {
                break :blk Type{ .php_value = {} };
            }
            break :blk lhs_reg.type_;
        };

        // Map operator to IR operation
        const op = bin_data.op;
        return switch (op) {
            // Arithmetic
            .plus => self.emitWithResult(.{ .add = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, arith_result_type),
            .minus => self.emitWithResult(.{ .sub = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, arith_result_type),
            .asterisk => self.emitWithResult(.{ .mul = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, arith_result_type),
            .slash => self.emitWithResult(.{ .div = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, arith_result_type),
            .percent => self.emitWithResult(.{ .mod = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .i64),
            .star_star => self.emitWithResult(.{ .pow = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, arith_result_type),

            // Comparison - 返回 php_value，不是 bool
            .equal_equal => self.emitWithResult(.{ .eq = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .bang_equal => self.emitWithResult(.{ .ne = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .equal_equal_equal => self.emitWithResult(.{ .identical = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .bang_equal_equal => self.emitWithResult(.{ .not_identical = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .less => self.emitWithResult(.{ .lt = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .less_equal => self.emitWithResult(.{ .le = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .greater => self.emitWithResult(.{ .gt = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .greater_equal => self.emitWithResult(.{ .ge = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .spaceship => self.emitWithResult(.{ .spaceship = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .i64),

            // Bitwise
            .ampersand => self.emitWithResult(.{ .bit_and = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .pipe => self.emitWithResult(.{ .bit_or = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .caret => self.emitWithResult(.{ .bit_xor = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .less_less => self.emitWithResult(.{ .shl = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
            .greater_greater => self.emitWithResult(.{ .shr = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),

            // String concatenation
            .dot => self.emitWithResult(.{ .concat = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_string),

            // Null coalescing (handled above as short-circuit)
            .double_question => unreachable,

            // instanceof operator
            .k_instanceof => try self.generateInstanceOf(lhs_reg, bin_data.rhs),

            // Logical XOR (low-precedence): returns bool based on truthiness of both operands
            .k_xor => self.emitWithResult(.{ .xor_ = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),

            // Comma operator: evaluate both, return right
            .comma => rhs_reg,

            else => self.emitWithResult(.{ .add = .{ .lhs = lhs_reg, .rhs = rhs_reg } }, .php_value),
        };
    }

    /// Generate instanceof operator
    fn generateInstanceOf(self: *Self, obj_reg: Register, class_name_idx: Node.Index) !Register {
        // Get class name from AST node
        const class_node = self.getNode(class_name_idx) orelse return error.InvalidNode;

        // For static class names (named_type, literal_string), extract the string directly
        const class_name_reg = switch (class_node.tag) {
            .named_type => blk: {
                var class_name = self.getString(class_node.data.named_type.name);
                // 解析 self/static/parent 为实际类名
                class_name = self.resolveSelfStaticParent(class_name);
                // F-24e：右侧操作数走 parseType ⇒ 存的是**原文切片**（`\Throwable` 连前导反斜杠一起），
                //   而 `php_instanceof` → `findClass` 只折大小写、不剥 `\` ⇒ 实测 t19 单变量：
                //   `instanceof Throwable` = true，`instanceof \Throwable` / `instanceof \RuntimeException` = false。
                //   与参数/返回位点共用同一枚 normalizeClassTypeName（规则 32：同语义只留一个口径）。
                class_name = try self.normalizeClassTypeName(class_name);
                const class_name_id = try self.module.?.internString(class_name);
                break :blk try self.emitWithResult(.{ .const_string = class_name_id }, .php_string);
            },
            .literal_string => blk: {
                var class_name = self.getString(class_node.data.literal_string.value);
                // 解析 self/static/parent 为实际类名
                class_name = self.resolveSelfStaticParent(class_name);
                // 字符串形态（`instanceof "Throwable"`）同表位：PHP 允许前导 `\`，AOT 查表同样不剥
                class_name = try self.normalizeClassTypeName(class_name);
                const class_name_id = try self.module.?.internString(class_name);
                break :blk try self.emitWithResult(.{ .const_string = class_name_id }, .php_string);
            },
            // For dynamic class names ($var, $this->prop, etc.), generate the expression
            // and use the runtime value as the class name
            else => try self.generateExpression(class_name_idx),
        };

        // Generate instanceof check
        return self.emitWithResult(.{ .instanceof = .{ .object = obj_reg, .class_name = class_name_reg } }, .php_value);
    }

    /// Resolve self/static/parent keywords to actual class name
    fn resolveSelfStaticParent(self: *const Self, class_name: []const u8) []const u8 {
        if (std.mem.eql(u8, class_name, "self") or std.mem.eql(u8, class_name, "static")) {
            if (self.current_class) |cls| return cls;
        } else if (std.mem.eql(u8, class_name, "parent")) {
            if (self.current_class) |cls| {
                if (self.module) |module| {
                    for (module.types.items) |type_def| {
                        if (std.mem.eql(u8, type_def.name, cls)) {
                            if (type_def.parent) |parent_name| return parent_name;
                            break;
                        }
                    }
                }
            }
        }
        return class_name;
    }

    /// Generate null coalescing operator with short-circuit evaluation
    fn generateNullCoalesceShortCircuit(self: *Self, lhs_idx: Node.Index, rhs_idx: Node.Index) !Register {
        // Generate left operand
        const lhs_reg = try self.generateExpression(lhs_idx);

        // Create blocks for null check
        const rhs_block = try self.createBlock("coalesce_rhs");
        const merge_block = try self.createBlock("coalesce_merge");

        // Check if lhs is null: lhs === null
        const null_reg = try self.emitWithResult(.{ .const_null = {} }, .php_value);
        const is_null = try self.emitWithResult(.{ .identical = .{ .lhs = lhs_reg, .rhs = null_reg } }, .php_value);

        // if (is_null) goto rhs_block else goto merge_block
        self.setTerminator(.{ .cond_br = .{
            .cond = is_null,
            .then_block = rhs_block,
            .else_block = merge_block,
        } });
        const lhs_end_block = self.current_block.?;

        // RHS block: evaluate rhs only if lhs is null
        self.setCurrentBlock(rhs_block);
        const rhs_reg = try self.generateExpression(rhs_idx);
        self.setTerminator(.{ .br = merge_block });
        const rhs_end_block = self.current_block.?;

        // Merge with phi
        self.setCurrentBlock(merge_block);
        const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .value = lhs_reg, .block = lhs_end_block }; // not null: use lhs
        incoming[1] = .{ .value = rhs_reg, .block = rhs_end_block }; // null: use rhs

        return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
    }

    /// ★AOT-CODEGEN-017 方案 C：`unset($GLOBALS[k])` 同步删除全局表项。
    ///   PHP 的 `$GLOBALS` 是全局符号表视图 ⇒ 删除元素即删除全局变量；
    ///   AOT 的 `$GLOBALS` 是 global_vars 的派生快照（`syncGlobalsArray` 每次读取重建），
    ///   故只需删 `global_vars` 表项，下次读取自然不含该键。
    ///   仅接管单层 `$GLOBALS[k]`；多层 `unset($GLOBALS['a']['b'])` 仍是数组元素删除（原路径）。
    ///   返回 true 表示已发出删除（调用方不得再发 array_unset）。
    fn tryEmitGlobalsElementUnset(self: *Self, target_idx: Node.Index, key_idx: Node.Index) !bool {
        const target = self.getNode(target_idx) orelse return false;
        if (target.tag != .variable) return false;
        if (!std.mem.eql(u8, self.getString(target.data.variable.name), "$GLOBALS")) return false;

        const key_reg = try self.generateExpression(key_idx);
        const args = try self.allocator.alloc(Register, 1);
        args[0] = key_reg;
        _ = try self.emit(.{ .call = .{
            .func_name = "php_globals_unset_dynamic",
            .args = args,
            .return_type = .void,
        } }, null);
        return true;
    }

    /// ★AOT-CODEGEN-014（A/续）：`$GLOBALS` 根链写回统一走全局表。
    ///   背景：$GLOBALS 数组是 global_vars 的派生快照（读时重建），直接 array_set 会
    ///   写进快照副本并丢失；`array_push` 在共享数组（rc>2）上还会克隆到临时寄存器。
    ///   形态分派：
    ///     ① `$GLOBALS[k0]` 单键非追加 → global_set_dynamic（既有热路径，自带建键）；
    ///     ② `$GLOBALS[k0][k1]... = v` / `...[] = v` → RMW：读根（缺失则新建数组）→
    ///        逐层 array_ensure → array_set/array_push → 自内向外回写 → global_set_dynamic(k0)。
    ///   返回 true 表示已发出写入（调用方不得再发 array_set / 变量写回）。
    fn tryEmitGlobalsElementWrite(self: *Self, target_node: *const Node, value_reg: Register) !bool {
        if (target_node.tag != .array_access) return false;

        // ① 结构校验：链根必须是变量 $GLOBALS；此阶段不评估键表达式（避免误消费副作用）。
        var depth: usize = 0;
        var has_push = false;
        {
            var probe = target_node;
            while (true) {
                if (probe.tag != .array_access) return false;
                depth += 1;
                if (probe.data.array_access.index == null) has_push = true;
                const t = self.getNode(probe.data.array_access.target) orelse return false;
                if (t.tag == .variable) {
                    if (!std.mem.eql(u8, self.getString(t.data.variable.name), "$GLOBALS")) return false;
                    break;
                }
                if (t.tag != .array_access) return false;
                probe = t;
            }
        }
        if (depth == 0) return false;

        // ② 收集键：外层→内层评估、插入头部 ⇒ 得「根→叶」顺序（与简单赋值既有口径一致）。
        var keys: std.ArrayList(Register) = .empty;
        defer keys.deinit(self.allocator);
        {
            var probe = target_node;
            while (probe.tag == .array_access) {
                if (probe.data.array_access.index) |idx| {
                    const key_reg = try self.generateExpression(idx);
                    try keys.insert(self.allocator, 0, key_reg);
                }
                const t = self.getNode(probe.data.array_access.target) orelse break;
                if (t.tag != .array_access) break;
                probe = t;
            }
        }
        if (keys.items.len == 0) return false;
        const k0 = keys.items[0];

        // ③ 单键非追加：保持原有最简路径（global_set_dynamic 自带建键，无额外指令）。
        if (keys.items.len == 1 and !has_push) {
            _ = try self.emit(.{ .global_set_dynamic = .{ .name_reg = k0, .value = value_reg } }, null);
            return true;
        }

        // ④ 链式/追加：读根值；缺失（null）⇒ 新建数组按 PHP 自动建链语义补位。
        //   PHP 的 `$GLOBALS[k][…] = v` 是赋值语境：根缺失静默自动建链，零诊断。
        const base_raw = try self.emitWithResult(.{ .global_get_dynamic = .{
            .name_reg = k0,
            .via_globals = true,
            .no_warn = true,
        } }, .php_value);
        const null_reg = try self.emitWithResult(.{ .const_null = {} }, .php_value);
        const is_null = try self.emitWithResult(.{ .identical = .{ .lhs = base_raw, .rhs = null_reg } }, .php_value);
        const fresh = try self.emitWithResult(.{ .array_new = .{ .capacity = 8 } }, .php_value);
        const base = try self.emitWithResult(.{ .select = .{
            .cond = is_null,
            .then_value = fresh,
            .else_value = base_raw,
        } }, .php_value);

        // ⑤ 逐层 ensure（追加到叶层；赋值到叶的父层）后写叶。
        var intermediates: std.ArrayListUnmanaged(Register) = .empty;
        defer intermediates.deinit(self.allocator);
        var cur = base;
        var level: usize = 0; // 已 ensure 的层数（cur 在链中的深度）
        if (has_push) {
            var i: usize = 1;
            while (i < keys.items.len) : (i += 1) {
                cur = try self.emitWithResult(.{ .array_ensure = .{ .array = cur, .key = keys.items[i] } }, .php_value);
                try intermediates.append(self.allocator, cur);
                level += 1;
            }
            _ = try self.emit(.{ .array_push = .{ .array = cur, .value = value_reg } }, null);
        } else {
            var i: usize = 1;
            while (i + 1 < keys.items.len) : (i += 1) {
                cur = try self.emitWithResult(.{ .array_ensure = .{ .array = cur, .key = keys.items[i] } }, .php_value);
                try intermediates.append(self.allocator, cur);
                level += 1;
            }
            _ = try self.emit(.{ .array_set = .{
                .array = cur,
                .key = keys.items[keys.items.len - 1],
                .value = value_reg,
            } }, null);
        }

        // ⑥ 自内向外回写（子数组可能因 COW 被克隆到新寄存器），最后落全局表。
        var wb = cur;
        var lvl = level;
        while (lvl >= 1) : (lvl -= 1) {
            const parent = if (lvl == 1) base else intermediates.items[lvl - 2];
            _ = try self.emit(.{ .array_set = .{
                .array = parent,
                .key = keys.items[lvl],
                .value = wb,
            } }, null);
            wb = parent;
        }
        _ = try self.emit(.{ .global_set_dynamic = .{ .name_reg = k0, .value = base } }, null);
        return true;
    }

    /// ★AOT-CODEGEN-015：普通变量数组元素写入的「缺失根建链」。
    ///   只接管**编译期从未定义**的普通变量根（symbol_table 无定义、非引用/静态/引用参数、
    ///   非 `$GLOBALS`/`$this`）⇒ 已定义数组的热路径仍走原 array_set（零额外指令）。
    ///   形态：`$q[k]… = v` / `$q[k]…[] = v` / `$q[k]…++/--/+=…`。
    ///   序列：读根（保持既有告警口径）→ `php_array_vivify`（null⇒[]，数组直通不分配）→
    ///   逐层 `array_ensure` → 写叶 → 自内向外回写 → 写回根变量（alloca store / global_set）。
    ///   返回 true 表示已发出写入（调用方不得再走通用 array_set）。
    fn tryEmitUndefinedArrayRootWrite(self: *Self, target_node: *const Node, value_reg: Register, is_inc_op: bool) !bool {
        if (target_node.tag != .array_access) return false;

        // ① 结构校验 + 定位根变量下标（不评估键表达式）。
        var depth: usize = 0;
        var has_push = false;
        var root_idx: Node.Index = 0;
        var root_name: []const u8 = "";
        {
            var probe = target_node;
            while (true) {
                if (probe.tag != .array_access) return false;
                depth += 1;
                if (probe.data.array_access.index == null) has_push = true;
                const t_idx = probe.data.array_access.target;
                const t = self.getNode(t_idx) orelse return false;
                if (t.tag == .variable) {
                    root_idx = t_idx;
                    root_name = self.getString(t.data.variable.name);
                    break;
                }
                if (t.tag != .array_access) return false;
                probe = t;
            }
        }
        if (depth == 0 or root_name.len == 0) return false;
        if (std.mem.eql(u8, root_name, "$GLOBALS") or std.mem.eql(u8, root_name, "$this")) return false;

        // ② 只接管「本函数此前从未定义」或「最近赋值为 null / 已 unset」的普通变量根：
        //   函数体：参数/已赋值局部都已有 var register；main：已赋值变量已进 global_vars。
        //   注意 symbol_table 的函数体未进入独立 scope（跨函数会泄漏），不能作判据。
        //   引用/静态/引用参数一律走原路径（null 根不接管，避免引用链歧义）。
        const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
        const marked_null = self.maybe_null_vars.contains(root_name);
        if (self.global_vars.contains(root_name) and !marked_null) return false;
        if (!is_main and self.lookupVarRegister(root_name) != null and !marked_null) return false;
        if (self.isRefVar(root_name)) return false;
        if (self.static_vars.contains(root_name)) return false;
        if (self.reference_params.contains(root_name)) return false;

        // ③ 键收集（根→叶；外层→内层评估、插入头部，与既有口径一致）。
        var keys: std.ArrayList(Register) = .empty;
        defer keys.deinit(self.allocator);
        {
            var probe = target_node;
            while (probe.tag == .array_access) {
                if (probe.data.array_access.index) |idx| {
                    const key_reg = try self.generateExpression(idx);
                    try keys.insert(self.allocator, 0, key_reg);
                }
                const t = self.getNode(probe.data.array_access.target) orelse break;
                if (t.tag != .array_access) break;
                probe = t;
            }
        }

        // ④ 读根 → 缺失建链（null ⇒ []；已数组直通，不分配）。
        //   从未定义的根：静默读（操作数读已发过 Undefined variable，避免重复告警）。
        const root_val = if (self.isNeverDefinedLocalRoot(root_name))
            try self.emitWithResult(.{ .global_get = .{ .name = root_name, .no_warn = true } }, .php_value)
        else
            try self.generateExpression(root_idx);
        const viv_args = try self.allocator.alloc(Register, 1);
        viv_args[0] = root_val;
        const base = try self.emitWithResult(.{ .call = .{
            .func_name = "php_array_vivify",
            .args = viv_args,
            .return_type = .php_value,
        } }, .php_value);

        // ④b ★告警顺序：false 根 `++/复合` ⇒ vivify 的 Deprecated 之后补发
        //     `Undefined array key "<k>"`（读路径已对 false 静默，见 php_array_read_for_inc）。
        if (is_inc_op and keys.items.len > 0) {
            const fw_args = try self.allocator.alloc(Register, 2);
            fw_args[0] = root_val;
            fw_args[1] = keys.items[keys.items.len - 1];
            _ = try self.emitWithResult(.{ .call = .{
                .func_name = "php_false_inc_key_warn",
                .args = fw_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // ⑤ 逐层 ensure（追加到叶层；赋值到叶的父层）后写叶。
        var intermediates: std.ArrayListUnmanaged(Register) = .empty;
        defer intermediates.deinit(self.allocator);
        var cur = base;
        var level: usize = 0; // 已 ensure 的层数（cur 在链中的深度）
        if (has_push) {
            var i: usize = 0;
            while (i < keys.items.len) : (i += 1) {
                cur = try self.emitWithResult(.{ .array_ensure = .{ .array = cur, .key = keys.items[i] } }, .php_value);
                try intermediates.append(self.allocator, cur);
                level += 1;
            }
            _ = try self.emit(.{ .array_push = .{ .array = cur, .value = value_reg } }, null);
        } else {
            var i: usize = 0;
            while (i + 1 < keys.items.len) : (i += 1) {
                cur = try self.emitWithResult(.{ .array_ensure = .{ .array = cur, .key = keys.items[i] } }, .php_value);
                try intermediates.append(self.allocator, cur);
                level += 1;
            }
            _ = try self.emit(.{ .array_set = .{
                .array = cur,
                .key = keys.items[keys.items.len - 1],
                .value = value_reg,
            } }, null);
        }

        // ⑥ 自内向外回写（子数组可能因 COW 被克隆），最后写回根变量存储。
        var wb = cur;
        var lvl = level;
        while (lvl >= 1) : (lvl -= 1) {
            const parent = if (lvl == 1) base else intermediates.items[lvl - 2];
            _ = try self.emit(.{ .array_set = .{
                .array = parent,
                .key = keys.items[lvl - 1],
                .value = wb,
            } }, null);
            wb = parent;
        }
        // 写回根变量存储（读写必须同源，否则循环内累加丢值）：
        //   已定义局部（有 var register，且非 main）⇒ store 回 alloca；
        //   未定义局部 / main / 已声明全局 ⇒ global_set（读路径未定义局部亦回落 global_get）。
        // ★017-B：解绑后的 `global` 名读路径不再回落全局槽（generateVariable 返回 null），
        //   故写回必须新建局部根，保持读写同源。
        if (!is_main and self.unbound_global_vars.contains(root_name)) {
            const var_reg = try self.getOrCreateVarRegister(root_name, base.type_);
            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = base } }, null);
        } else if (!is_main and !self.global_vars.contains(root_name) and self.lookupVarRegister(root_name) != null) {
            const var_reg = try self.getOrCreateVarRegister(root_name, base.type_);
            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = base } }, null);
        } else {
            _ = try self.emit(.{ .global_set = .{ .name = root_name, .value = base } }, null);
            if (is_main) {
                try self.global_vars.put(self.allocator, root_name, {});
            }
        }
        self.clearMaybeNullVar(root_name);
        try self.symbol_table.defineVariable(root_name, .dynamic, self.current_location);
        return true;
    }

    /// Generate null coalescing operator (deprecated, use generateNullCoalesceShortCircuit)
    fn generateNullCoalesce(self: *Self, lhs_reg: Register, rhs_reg: Register) !Register {
        // Create blocks for null check
        const rhs_block = try self.createBlock("coalesce_rhs");
        const merge_block = try self.createBlock("coalesce_merge");

        // Check if lhs is null: lhs === null
        const null_reg = try self.emitWithResult(.{ .const_null = {} }, .php_value);
        const is_null = try self.emitWithResult(.{ .identical = .{ .lhs = lhs_reg, .rhs = null_reg } }, .php_value);

        // if (is_null) goto rhs_block else goto merge_block
        self.setTerminator(.{ .cond_br = .{
            .cond = is_null,
            .then_block = rhs_block,
            .else_block = merge_block,
        } });
        const lhs_end_block = self.current_block.?;

        // RHS block: use rhs value
        self.setCurrentBlock(rhs_block);
        self.setTerminator(.{ .br = merge_block });
        const rhs_end_block = self.current_block.?;

        // Merge with phi
        self.setCurrentBlock(merge_block);
        const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .value = lhs_reg, .block = lhs_end_block }; // not null: use lhs
        incoming[1] = .{ .value = rhs_reg, .block = rhs_end_block }; // null: use rhs

        return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
    }

    /// Generate IR for unary expression
    fn generateUnaryExpr(self: *Self, node: *const Node) !Register {
        const unary_data = node.data.unary_expr;

        // Try constant folding
        if (try self.tryConstantFold(node)) |folded_reg| {
            return folded_reg;
        }

        // 处理前置递增递减运算符
        if (unary_data.op == .plus_plus or unary_data.op == .minus_minus) {
            // ★告警语义：已知数字/true 根 ⇒ 读前直接抛 Write-Error（PHP 无读告警）
            try self.emitScalarNumRootOpGuard(unary_data.expr);
            // 生成表达式（获取变量的值）
            // ★告警语义：null/false/未定义根走 PHP 读口径（Undefined array key）
            const operand_reg = try self.generateIncReadOperand(unary_data.expr);

            // 生成递增/递减操作（使用运行时函数，正确处理字符串 Perl 风格递增）
            const inc_args = try self.allocator.alloc(Register, 1);
            inc_args[0] = operand_reg;
            const new_value = switch (unary_data.op) {
                .plus_plus => try self.emitWithResult(.{ .call = .{
                    .func_name = "php_increment",
                    .args = inc_args,
                    .return_type = .php_value,
                } }, .php_value),
                .minus_minus => try self.emitWithResult(.{ .call = .{
                    .func_name = "php_decrement",
                    .args = inc_args,
                    .return_type = .php_value,
                } }, .php_value),
                else => unreachable,
            };

            // 存储回变量
            const expr_node = self.getNode(unary_data.expr);
            if (expr_node != null and expr_node.?.tag == .variable) {
                const var_name = self.getString(expr_node.?.data.variable.name);

                // 检查是否是引用变量（foreach引用）
                if (self.isRefVar(var_name)) {
                    // 引用变量：使用php_ref_assign_ptr
                    if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        const assign_args = try self.allocator.alloc(Register, 2);
                        assign_args[0] = ptr_reg;
                        assign_args[1] = new_value;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_ref_assign_ptr",
                            .args = assign_args,
                            .return_type = .void,
                        } }, null);
                    } else {
                        // __main__ 中的引用变量无 alloca：走 global_set（setGlobalVar 内置 Ref 写穿逻辑）
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = new_value } }, null);
                    }
                } else if (self.static_vars.contains(var_name)) {
                    // Static变量：使用setStaticVar
                    const func_name = if (self.current_function) |f| f.name else "global";
                    const func_name_id = try self.module.?.internString(func_name);
                    const func_name_reg = try self.emitWithResult(.{ .const_string = func_name_id }, .php_value);
                    const var_name_id = try self.module.?.internString(var_name);
                    const var_name_reg = try self.emitWithResult(.{ .const_string = var_name_id }, .php_value);

                    const set_args = try self.allocator.alloc(Register, 3);
                    set_args[0] = func_name_reg;
                    set_args[1] = var_name_reg;
                    set_args[2] = new_value;
                    _ = try self.emitWithResult(.{ .call = .{ .func_name = "setStaticVar", .args = set_args, .return_type = .php_value } }, .php_value);

                    // 同时更新局部变量指针
                    if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        _ = try self.emit(.{ .store = .{ .ptr = ptr_reg, .value = new_value } }, null);
                    }
                } else {
                    // 检查是否是全局变量或在 __main__ 函数中
                    // ★017-B：`global $x; unset($x)` 后绑定已解除 ⇒ 本函数内的赋值新建局部变量，
                    //   不得写穿全局槽（全局保留 unset 前的旧值）。
                    const is_global = self.global_vars.contains(var_name) and
                        !self.unbound_global_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

                    if (is_global or is_main) {
                        // 写入全局表
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = new_value } }, null);
                    } else if (self.lookupVarRegister(var_name)) |ptr_reg| {
                        _ = try self.emit(.{ .store = .{ .ptr = ptr_reg, .value = new_value } }, null);
                    } else {
                        // ★017-B：`global $x; unset($x); ++$x` ⇒ 新建局部变量（PHP 未定义变量自增 = 1）
                        const var_reg = try self.getOrCreateVarRegister(var_name, new_value.type_);
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = new_value } }, null);
                    }
                }
            } else if (expr_node) |en| {
                // 处理属性访问和数组访问
                switch (en.tag) {
                    .static_property_access => {
                        var class_name = self.getString(en.data.static_property_access.class_name);
                        const prop_name = self.getString(en.data.static_property_access.property_name);

                        // 解析特殊类名
                        if (std.mem.eql(u8, class_name, "self")) {
                            if (!self.is_in_trait) {
                                if (self.current_class) |cls| class_name = cls;
                            }
                        } else if (std.mem.eql(u8, class_name, "static")) {
                            // static:: 保留运行时 LSB 解析
                        }

                        _ = try self.emit(.{ .static_property_set = .{
                            .class_name = class_name,
                            .property_name = prop_name,
                            .value = new_value,
                        } }, null);
                    },
                    .property_access => {
                        const obj_reg = try self.generateExpression(en.data.property_access.target);
                        const prop_name = self.getString(en.data.property_access.property_name);
                        _ = try self.emit(.{ .property_set = .{
                            .object = obj_reg,
                            .property_name = prop_name,
                            .value = new_value,
                        } }, null);
                    },
                    .array_access => {
                        if (try self.tryEmitGlobalsElementWrite(en, new_value)) {
                            // ★014-A：$GLOBALS['k'] 的 ++/-- 已写回全局表
                        } else if (try self.tryEmitUndefinedArrayRootWrite(en, new_value, true)) {
                            // ★015：普通变量缺失根已建链并写回
                        } else {
                            // ★015-续3：字符串根 ⇒ 运行期类型卫兵（++/-- Error）
                            try self.emitStringOffsetRootGuard(en, false);
                            const array_reg = try self.generateExpression(en.data.array_access.target);
                            if (en.data.array_access.index) |idx| {
                                const key_reg = try self.generateExpression(idx);
                                _ = try self.emit(.{ .array_set = .{
                                    .array = array_reg,
                                    .key = key_reg,
                                    .value = new_value,
                                } }, null);
                            }
                        }
                    },
                    else => {},
                }
            }

            // 前置运算符返回新值
            return new_value;
        }

        // @ 错误抑制运算符：设置运行时标志，表达式求值后清除
        // 当标志置位时，php_object_get 等函数返回 null 而非抛错
        if (unary_data.op == .at_sign) {
            _ = try self.emit(.{ .call = .{
                .func_name = "php_error_suppress_push",
                .args = &.{},
                .return_type = .void,
            } }, null);
            const inner_reg = try self.generateExpression(unary_data.expr);
            _ = try self.emit(.{ .call = .{
                .func_name = "php_error_suppress_pop",
                .args = &.{},
                .return_type = .void,
            } }, null);
            return inner_reg;
        }

        const operand_reg = try self.generateExpression(unary_data.expr);

        return switch (unary_data.op) {
            .minus => self.emitWithResult(.{ .neg = .{ .operand = operand_reg } }, operand_reg.type_),
            .bang => self.emitWithResult(.{ .not = .{ .operand = operand_reg } }, .php_value), // 返回 Value，不是 bool
            .tilde => self.emitWithResult(.{ .bit_not = .{ .operand = operand_reg } }, .i64),
            .plus => operand_reg, // Unary plus is a no-op
            .k_clone => self.emitWithResult(.{ .clone = .{ .operand = operand_reg } }, .php_value),
            else => operand_reg,
        };
    }

    /// Generate IR for postfix expression (++, --)
    fn generatePostfixExpr(self: *Self, node: *const Node) !Register {
        const postfix_data = node.data.postfix_expr;

        // ★告警语义：已知数字/true 根 ⇒ 读前直接抛 Write-Error（PHP 无读告警）
        try self.emitScalarNumRootOpGuard(postfix_data.expr);
        // ★告警语义：null/false/未定义根走 PHP 读口径（Undefined array key）
        const operand_reg = try self.generateIncReadOperand(postfix_data.expr);

        // 在SSA形式中，operand_reg是不可变的，所以它就是原始值
        // 我们可以直接使用它作为返回值

        // 生成递增/递减操作（使用运行时函数，正确处理字符串 Perl 风格递增）
        const inc_args = try self.allocator.alloc(Register, 1);
        inc_args[0] = operand_reg;
        const new_value = switch (postfix_data.op) {
            .plus_plus => try self.emitWithResult(.{ .call = .{
                .func_name = "php_increment",
                .args = inc_args,
                .return_type = .php_value,
            } }, .php_value),
            .minus_minus => try self.emitWithResult(.{ .call = .{
                .func_name = "php_decrement",
                .args = inc_args,
                .return_type = .php_value,
            } }, .php_value),
            else => operand_reg,
        };

        // 存储回变量
        const expr_node = self.getNode(postfix_data.expr);
        if (expr_node) |en| {
            switch (en.tag) {
                .variable => {
                    const var_name = self.getString(en.data.variable.name);

                    // 检查是否是引用变量（foreach引用）
                    if (self.isRefVar(var_name)) {
                        // 引用变量：使用php_ref_assign_ptr
                        if (self.lookupVarRegister(var_name)) |ptr_reg| {
                            const assign_args = try self.allocator.alloc(Register, 2);
                            assign_args[0] = ptr_reg;
                            assign_args[1] = new_value;
                            _ = try self.emit(.{ .call = .{
                                .func_name = "php_ref_assign_ptr",
                                .args = assign_args,
                                .return_type = .void,
                            } }, null);
                        }
                    } else {
                        // 检查是否是全局变量或在 __main__ 函数中
                        // ★017-B：`global $x; unset($x)` 后绑定已解除 ⇒ 本函数内新建局部变量
                        const is_global = self.global_vars.contains(var_name) and
                            !self.unbound_global_vars.contains(var_name);
                        const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

                        if (is_global or is_main) {
                            // 写入全局表
                            _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = new_value } }, null);
                        } else if (self.lookupVarRegister(var_name)) |ptr_reg| {
                            _ = try self.emit(.{ .store = .{ .ptr = ptr_reg, .value = new_value } }, null);
                        } else {
                            // 未定义变量自增/自减 ⇒ 新建局部变量（PHP：null++ = 1）
                            const var_reg = try self.getOrCreateVarRegister(var_name, new_value.type_);
                            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = new_value } }, null);
                        }
                    }
                },
                .static_property_access => {
                    var class_name = self.getString(en.data.static_property_access.class_name);
                    const prop_name = self.getString(en.data.static_property_access.property_name);

                    // 解析特殊类名
                    // self:: 在 trait 中保留，运行时通过 getCurrentScopeClass() 解析到使用类
                    // static:: 保留运行时 LSB 解析
                    if (std.mem.eql(u8, class_name, "self")) {
                        if (!self.is_in_trait) {
                            if (self.current_class) |cls| {
                                class_name = cls;
                            }
                        }
                    } else if (std.mem.eql(u8, class_name, "static")) {
                        // static:: 保留运行时 LSB 解析
                    }

                    _ = try self.emit(.{ .static_property_set = .{
                        .class_name = class_name,
                        .property_name = prop_name,
                        .value = new_value,
                    } }, null);
                },
                .property_access => {
                    const obj_reg = try self.generateExpression(en.data.property_access.target);
                    const prop_name = self.getString(en.data.property_access.property_name);
                    _ = try self.emit(.{ .property_set = .{
                        .object = obj_reg,
                        .property_name = prop_name,
                        .value = new_value,
                    } }, null);
                },
                .array_access => {
                    if (try self.tryEmitGlobalsElementWrite(en, new_value)) {
                        // ★014-A：$GLOBALS['k'] 的 ++/-- 已写回全局表
                    } else if (try self.tryEmitUndefinedArrayRootWrite(en, new_value, true)) {
                        // ★015：普通变量缺失根已建链并写回
                    } else {
                        // ★015-续3：字符串根 ⇒ 运行期类型卫兵（++/-- Error）
                        try self.emitStringOffsetRootGuard(en, false);
                        const array_reg = try self.generateExpression(en.data.array_access.target);
                        if (en.data.array_access.index) |idx| {
                            const key_reg = try self.generateExpression(idx);
                            _ = try self.emit(.{ .array_set = .{
                                .array = array_reg,
                                .key = key_reg,
                                .value = new_value,
                            } }, null);
                        }
                    }
                },
                else => {},
            }
        }

        // 后置运算符返回原始值（operand_reg在SSA中是不可变的）
        return operand_reg;
    }

    /// Generate IR for ternary expression
    /// Generate short-circuit logical operation (&& and ||)
    fn generateShortCircuitLogical(self: *Self, lhs_idx: Node.Index, rhs_idx: Node.Index, op: TokenTag) !Register {
        // Generate left operand
        const lhs_reg = try self.generateExpression(lhs_idx);

        const is_and = (op == .k_and or op == .double_ampersand);

        // &&: 需要在分支前创建 false 常量，确保 phi 节点的值在 lhs_end_block 可用
        // 使用 const_bool=false 而非 const_int=0，保证 (string)false === "" 而非 "0"
        const false_val = if (is_and) try self.emitWithResult(.{ .const_bool = false }, .php_value) else undefined;

        // Create blocks
        const rhs_block = try self.createBlock("logical_rhs");
        const merge_block = try self.createBlock("logical_merge");

        // For &&: if lhs is false, skip rhs and return false
        // For ||: if lhs is true, skip rhs and return true
        if (is_and) {
            // if (!lhs) goto merge else goto rhs
            self.setTerminator(.{ .cond_br = .{
                .cond = lhs_reg,
                .then_block = rhs_block,
                .else_block = merge_block,
            } });
        } else {
            // if (lhs) goto merge else goto rhs
            self.setTerminator(.{ .cond_br = .{
                .cond = lhs_reg,
                .then_block = merge_block,
                .else_block = rhs_block,
            } });
        }

        const lhs_end_block = self.current_block.?;

        // Generate right operand
        self.setCurrentBlock(rhs_block);
        const rhs_reg = try self.generateExpression(rhs_idx);
        const rhs_end_block = self.current_block.?;
        self.setTerminator(.{ .br = merge_block });

        // Merge with phi node
        self.setCurrentBlock(merge_block);

        const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
        if (is_and) {
            // &&: [false from lhs_end, rhs from rhs_end]
            incoming[0] = .{ .value = false_val, .block = lhs_end_block };
            incoming[1] = .{ .value = rhs_reg, .block = rhs_end_block };
        } else {
            // ||: [lhs from lhs_end, rhs from rhs_end]
            incoming[0] = .{ .value = lhs_reg, .block = lhs_end_block };
            incoming[1] = .{ .value = rhs_reg, .block = rhs_end_block };
        }

        return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
    }

    /// F-142-c：多实参 isset 的静默求值链（从左到右短路）。
    /// 逐参用与单实参 isset 相同的静默 helper，再按 && 的左结合块形合并：
    /// 复用 logical_rhs_/logical_merge_ 标签，AST-direct 标签发射器只识别该形状。
    fn generateMultiArgIsset(self: *Self, args: []const Node.Index) !Register {
        var acc = try self.emitQuietIssetArg(args[0]);
        for (args[1..]) |arg_idx| {
            const false_val = try self.emitWithResult(.{ .const_bool = false }, .php_value);
            const rhs_block = try self.createBlock("logical_rhs");
            const merge_block = try self.createBlock("logical_merge");
            self.setTerminator(.{ .cond_br = .{
                .cond = acc,
                .then_block = rhs_block,
                .else_block = merge_block,
            } });
            const lhs_end_block = self.current_block.?;

            self.setCurrentBlock(rhs_block);
            const next_reg = try self.emitQuietIssetArg(arg_idx);
            const rhs_end_block = self.current_block.?;
            self.setTerminator(.{ .br = merge_block });

            self.setCurrentBlock(merge_block);
            const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
            incoming[0] = .{ .value = false_val, .block = lhs_end_block };
            incoming[1] = .{ .value = next_reg, .block = rhs_end_block };
            acc = try self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
        }
        return acc;
    }

    /// 单个 isset 左值的静默求值（等价于单实参 isset 的既有特判，供多实参链复用）。
    fn emitQuietIssetArg(self: *Self, arg_idx: Node.Index) !Register {
        const node = self.getNode(arg_idx) orelse
            return try self.emitWithResult(.{ .const_bool = false }, .php_value);
        switch (node.tag) {
            .variable => {
                const var_name = self.getString(node.data.variable.name);
                if (self.getVarRegister(var_name)) |ptr_reg| {
                    // 局部变量读的是值本身，isset 的返回值必须是 bool（否则末参值会漏进 phi）。
                    const loaded = try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
                    const is_null_args = try self.allocator.alloc(Register, 1);
                    is_null_args[0] = loaded;
                    const is_null_reg = try self.emitWithResult(.{ .call = .{
                        .func_name = "php_is_null",
                        .args = is_null_args,
                        .return_type = .php_value,
                    } }, .php_value);
                    const false_reg = try self.emitWithResult(.{ .const_bool = false }, .php_value);
                    return self.emitWithResult(.{ .eq = .{ .lhs = is_null_reg, .rhs = false_reg } }, .php_value);
                }
                // ★017-B：`global $x; unset($x)` 后无局部槽 ⇒ isset 为 false（PHP 不告警）
                if (self.unbound_global_vars.contains(var_name)) {
                    return self.emitWithResult(.{ .const_bool = false }, .php_value);
                }
                const name_reg = try self.emitPropertyNameValue(var_name);
                const call_args = try self.allocator.alloc(Register, 1);
                call_args[0] = name_reg;
                return self.emitWithResult(.{ .call = .{
                    .func_name = "php_isset_var",
                    .args = call_args,
                    .return_type = .php_value,
                } }, .php_value);
            },
            .array_access => {
                const access = node.data.array_access;
                if (access.index) |key_idx| {
                    const array_reg = try self.generateQuietBaseExpr(access.target);
                    const key_reg = try self.generateExpression(key_idx);
                    const call_args = try self.allocator.alloc(Register, 2);
                    call_args[0] = array_reg;
                    call_args[1] = key_reg;
                    return self.emitWithResult(.{ .call = .{
                        .func_name = "php_array_isset",
                        .args = call_args,
                        .return_type = .php_value,
                    } }, .php_value);
                }
            },
            .property_access => {
                const pa = node.data.property_access;
                const object_reg = try self.generateQuietBaseExpr(pa.target);
                const prop_reg = try self.emitPropertyNameValue(self.getString(pa.property_name));
                const call_args = try self.allocator.alloc(Register, 2);
                call_args[0] = object_reg;
                call_args[1] = prop_reg;
                return self.emitWithResult(.{ .call = .{
                    .func_name = "php_object_isset",
                    .args = call_args,
                    .return_type = .php_value,
                } }, .php_value);
            },
            .static_property_access => return self.emitStaticPropertyQuietCall(node, "php_isset_static_property"),
            else => {},
        }
        // 调用点已按四种左值 tag 预筛，此支不可达；保留通用求值以免未来扩形时崩溃。
        return try self.generateExpression(arg_idx);
    }

    /// isset/empty 链的基座读取（F-151）：未声明变量的基座必须静默（PHP 对 `$undef->p`/`$undef['k']` 零诊断）。
    /// 仅收敛到变量基座；更深的缺失键/属性链仍属 F-151-b。
    fn generateQuietBaseExpr(self: *Self, node_idx: Node.Index) !Register {
        const node = self.getNode(node_idx) orelse return self.generateExpression(node_idx);
        if (node.tag == .variable) {
            const var_name = self.getString(node.data.variable.name);
            if (self.getVarRegister(var_name) == null) {
                // ★017-B：`global $x; unset($x)` 后绑定解除 ⇒ 静默基值为 null，
                //   不得读回全局槽的旧值（isset/empty 链据此自然为 false/true）。
                if (self.unbound_global_vars.contains(var_name)) {
                    return self.emitWithResult(.{ .const_null = {} }, .php_value);
                }
                return self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
            }
        }
        // ★AOT-CODEGEN-026：`empty($GLOBALS[k][k2])` / `isset($GLOBALS[k][k2])` 的
        //   内层基值——走静默动态全局读，缺失键不告警（PHP 在 empty/isset 语境静默）。
        if (node.tag == .array_access) {
            const access = node.data.array_access;
            if (access.index) |idx| {
                if (self.getNode(access.target)) |base| {
                    if (base.tag == .variable) {
                        const base_name = self.getString(base.data.variable.name);
                        if (std.mem.eql(u8, base_name, "$GLOBALS")) {
                            const key_reg = try self.generateExpression(idx);
                            return self.emitWithResult(.{ .global_get_dynamic = .{
                                .name_reg = key_reg,
                                .via_globals = true,
                                .no_warn = true,
                            } }, .php_value);
                        }
                    }
                }
            }
        }
        return self.generateExpression(node_idx);
    }

    fn generateTernaryExpr(self: *Self, node: *const Node) !Register {
        const ternary_data = node.data.ternary_expr;

        // Generate condition
        const cond_reg = try self.generateExpression(ternary_data.cond);

        // Create blocks
        const then_block = try self.createBlock("ternary_then");
        const else_block = try self.createBlock("ternary_else");
        const merge_block = try self.createBlock("ternary_merge");

        // Conditional branch
        self.setTerminator(.{ .cond_br = .{
            .cond = cond_reg,
            .then_block = then_block,
            .else_block = else_block,
        } });

        // Generate then expression
        self.setCurrentBlock(then_block);
        var then_reg = if (ternary_data.then_expr) |then_idx|
            try self.generateExpression(then_idx)
        else
            cond_reg; // Elvis operator: $a ?: $b

        // 转换为php_value以统一类型
        if (then_reg.type_ != .php_value) {
            then_reg = try self.emitWithResult(.{ .box = .{ .value = then_reg, .from_type = then_reg.type_ } }, .php_value);
        }

        const then_end_block = self.current_block.?;
        self.setTerminator(.{ .br = merge_block });

        // Generate else expression
        self.setCurrentBlock(else_block);
        var else_reg = try self.generateExpression(ternary_data.else_expr);

        // 转换为php_value以统一类型
        if (else_reg.type_ != .php_value) {
            else_reg = try self.emitWithResult(.{ .box = .{ .value = else_reg, .from_type = else_reg.type_ } }, .php_value);
        }

        const else_end_block = self.current_block.?;
        self.setTerminator(.{ .br = merge_block });

        // Merge with phi node
        self.setCurrentBlock(merge_block);

        const incoming = try self.allocator.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .value = then_reg, .block = then_end_block };
        incoming[1] = .{ .value = else_reg, .block = else_end_block };

        return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
    }

    /// Generate IR for function call
    /// 生成函数调用的 IR（包含对部分语言结构/内建的最小特判）
    fn generateFunctionCall(self: *Self, node: *const Node) !Register {
        const call_data = node.data.function_call;

        // Get function name
        const name_node = self.getNode(call_data.name) orelse {
            return self.emitWithResult(.const_null, .php_value);
        };

        // If callee is not a direct identifier, treat it as a runtime callable and use call_indirect.
        // This covers patterns like: ($arr[$k])($x), ($obj->prop)($x), ("strlen")($x), etc.
        var func_name: []const u8 = "";
        var indirect_callee: ?Register = null;

        if (name_node.tag == .variable) {
            const is_variable_token = name_node.main_token.tag == .t_variable;
            if (is_variable_token) {
                const var_name = self.getString(name_node.data.variable.name);
                if (self.getVarRegister(var_name)) |reg| {
                    indirect_callee = try self.emitWithResult(.{ .load = .{ .ptr = reg, .type_ = .php_value } }, .php_value);
                } else {
                    // 从全局变量读取
                    indirect_callee = try self.emitWithResult(.{ .global_get = .{ .name = var_name } }, .php_value);
                }
            } else {
                func_name = self.getString(name_node.data.variable.name);
            }
        } else if (name_node.tag == .literal_string) {
            func_name = self.getString(name_node.data.literal_string.value);
        } else if (name_node.tag == .variable_property_access) {
            // Dynamic method call $obj->$method(): handled below
        } else {
            indirect_callee = try self.generateExpression(call_data.name);
        }

        // 命名空间函数回退：PHP 规定命名空间内调用函数时，先查命名空间内函数，
        // 未找到则回退到全局函数。parser 的 resolveName 已为所有函数名添加命名空间前缀，
        // 此处对非用户定义函数剥离前缀，恢复全局函数名。
        if (func_name.len > 0 and indirect_callee == null) {
            if (std.mem.lastIndexOfScalar(u8, func_name, '\\')) |sep_pos| {
                const base_name = func_name[sep_pos + 1 ..];
                // 检查是否是用户定义的命名空间函数
                var is_user_func = false;
                if (self.module) |mod| {
                    for (mod.functions.items) |f| {
                        if (std.mem.eql(u8, f.name, func_name)) {
                            is_user_func = true;
                            break;
                        }
                    }
                }
                // 非用户定义函数：回退到全局名
                // ★修复：如果 base_name 以 php_ 开头，保留完整命名空间名，
                //   避免 native_linker 的 isBuiltinFunction 仅凭 php_ 前缀
                //   误判为内置函数（如 Illuminate\Support\php_binary）。
                if (!is_user_func) {
                    if (std.mem.startsWith(u8, base_name, "php_")) {
                        // 保留完整命名空间名，让 native_linker 走未定义函数路径
                    } else {
                        func_name = base_name;
                    }
                }
            }
        }

        // ★P0：命名空间前缀剥离后再套 `use function` 导入
        //   （parser 的 resolveName 可能先把 join_paths 前缀成本命名空间名）。
        if (func_name.len > 0 and indirect_callee == null) {
            if (self.namespace_function_imports.get(func_name)) |full_name| {
                func_name = full_name;
            }
        }

        // PHP 8.1 first-class callable: Closure::fromCallable(func_name)
        // The parser rewrites strlen(...) to Closure::fromCallable(strlen)
        if (std.mem.eql(u8, func_name, "Closure::fromCallable") and call_data.args.len == 1) {
            const arg_node = self.getNode(call_data.args[0]) orelse {
                return self.emitWithResult(.{ .const_null = {} }, .php_value);
            };
            // For literal strings (function names), emit as const_string
            if (arg_node.tag == .literal_string) {
                const callable_name = self.getString(arg_node.data.literal_string.value);
                const sid = try self.module.?.internString(callable_name);
                return self.emitWithResult(.{ .const_string = sid }, .php_string);
            }
            // For all other expressions (closures, variables, etc.),
            // generate the expression directly — the runtime's
            // Closure::fromCallable returns closures as-is
            return self.generateExpression(call_data.args[0]);
        }

        if (name_node.tag == .safe_property_access) {
            const access = name_node.data.safe_property_access;
            const object_reg = try self.generateExpression(access.target);
            const method_name_reg = try self.emitPropertyNameValue(self.getString(access.property_name));

            // ★F-134b（R-328）：`?->` 短路守卫——空接收者 ⇒ 解包空转、调用短路 NULL；
            // 对象接收者 ⇒ 先做方法解析检查（未定义方法 Error 先于解包 TypeError，PHP 顺序）。
            var has_spread_safe: bool = false;
            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    has_spread_safe = true;
                    break;
                }
            }
            if (has_spread_safe) {
                const precheck_args = try self.allocator.alloc(Register, 3);
                precheck_args[0] = object_reg;
                precheck_args[1] = method_name_reg;
                precheck_args[2] = try self.emitWithResult(.{ .const_bool = true }, .bool);
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_method_call_precheck",
                    .args = precheck_args,
                    .return_type = .php_value,
                } }, null);
            }

            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);

            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 3);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    spread_args[2] = object_reg;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_args_append_spread_safe",
                        .args = spread_args,
                        .return_type = .php_value,
                    } }, null);
                    continue;
                }

                const expr_idx = if (arg_node.tag == .named_arg) arg_node.data.named_arg.value else arg_idx;
                const val_reg = try self.generateExpression(expr_idx);
                // ★批次十八②：方法调用展开/命名实参必须以字符串键入包（与函数面 :7542 同口径）——
                //   原 array_push 丢键 ⇒ 命名退化为位置错填。键名剥 `$` 前缀。
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                } else {
                    _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
                }
            }

            const safe_call_args = try self.allocator.alloc(Register, 3);
            safe_call_args[0] = object_reg;
            safe_call_args[1] = method_name_reg;
            safe_call_args[2] = args_arr;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_safe_args_array",
                .args = safe_call_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // 动态方法调用: $obj->$method(args)
        if (name_node.tag == .variable_property_access) {
            const vp_access = name_node.data.variable_property_access;
            const object_reg = try self.generateExpression(vp_access.target);
            const method_name_reg = try self.generateExpression(vp_access.prop_variable);

            // ★F-134b（R-328）：含解包实参时先发解析守卫（PHP 顺序：解析先于解包）。
            var has_spread_dyn: bool = false;
            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    has_spread_dyn = true;
                    break;
                }
            }
            if (has_spread_dyn) {
                const precheck_args = try self.allocator.alloc(Register, 3);
                precheck_args[0] = object_reg;
                precheck_args[1] = method_name_reg;
                precheck_args[2] = try self.emitWithResult(.{ .const_bool = false }, .bool);
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_method_call_precheck",
                    .args = precheck_args,
                    .return_type = .php_value,
                } }, null);
            }

            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);

            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 2);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_args_append_spread",
                        .args = spread_args,
                        .return_type = .php_value,
                    } }, null);
                    continue;
                }

                const expr_idx = if (arg_node.tag == .named_arg) arg_node.data.named_arg.value else arg_idx;
                const val_reg = try self.generateExpression(expr_idx);
                // ★批次十八②：方法调用展开/命名实参必须以字符串键入包（与函数面 :7542 同口径）——
                //   原 array_push 丢键 ⇒ 命名退化为位置错填。键名剥 `$` 前缀。
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                } else {
                    _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
                }
            }

            const dyn_call_args = try self.allocator.alloc(Register, 3);
            dyn_call_args[0] = object_reg;
            dyn_call_args[1] = method_name_reg;
            dyn_call_args[2] = args_arr;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_args_array",
                .args = dyn_call_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        if (func_name.len != 0 and indirect_callee == null and std.mem.eql(u8, func_name, "compact")) {
            var can_lower_compact = true;
            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse {
                    can_lower_compact = false;
                    break;
                };
                if (arg_node.tag != .literal_string) {
                    can_lower_compact = false;
                    break;
                }
            }

            if (can_lower_compact) {
                const result_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);
                const module = self.module orelse return result_arr;

                for (call_data.args) |arg_idx| {
                    const arg_node = self.getNode(arg_idx).?;
                    const compact_name = self.getString(arg_node.data.literal_string.value);
                    const key_id = try module.internString(compact_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_string);

                    const lookup_name = if (compact_name.len > 0 and compact_name[0] == '$')
                        compact_name
                    else
                        try std.fmt.allocPrint(self.allocator, "${s}", .{compact_name});
                    defer if (lookup_name.ptr != compact_name.ptr) self.allocator.free(lookup_name);

                    const value_reg = if (self.lookupVarRegister(lookup_name)) |ptr_reg| blk: {
                        const ptr_type = ptr_reg.type_;
                        const pointed_type = if (ptr_type == .ptr) ptr_type.ptr.* else .php_value;
                        break :blk try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = pointed_type } }, pointed_type);
                    } else blk: {
                        break :blk try self.emitWithResult(.{ .global_get = .{ .name = lookup_name } }, .php_value);
                    };

                    _ = try self.emit(.{ .array_set = .{
                        .array = result_arr,
                        .key = key_reg,
                        .value = value_reg,
                    } }, null);
                }

                return result_arr;
            }
        }

        var has_unpacking: bool = false;
        for (call_data.args) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .unpacking_expr) {
                has_unpacking = true;
                break;
            }
        }
        if (has_unpacking) {
            const callback_reg = if (indirect_callee) |r| r else blk: {
                if (func_name.len == 0) {
                    break :blk try self.emitWithResult(.{ .const_null = {} }, .php_value);
                }
                const sid = try self.module.?.internString(func_name);
                break :blk try self.emitWithResult(.{ .const_string = sid }, .php_value);
            };

            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);

            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 2);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    _ = try self.emit(.{ .call = .{ .func_name = "php_args_append_spread", .args = spread_args, .return_type = .php_value } }, null);
                    continue;
                }

                const expr_idx = if (arg_node.tag == .named_arg) arg_node.data.named_arg.value else arg_idx;
                const val_reg = try self.generateExpression(expr_idx);
                // ★批次十七②：展开调用里混写的显式命名实参（`f(...$a, c: 9)`）必须以字符串键入包——
                //   原 array_push 丢键 ⇒ 命名退化为位置错填。键名剥 `$` 前缀（与 :7869 同口径）。
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                } else {
                    _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
                }
            }

            const invoke_args = try self.allocator.alloc(Register, 2);
            invoke_args[0] = callback_reg;
            invoke_args[1] = args_arr;
            return self.emitWithResult(.{ .call = .{ .func_name = "php_invoke_callable_args_array", .args = invoke_args, .return_type = .php_value } }, .php_value);
        }

        // isset($obj->prop)：需要调用 php_object_isset 以触发 __isset 魔法方法
        if (func_name.len != 0 and indirect_callee == null and std.mem.eql(u8, func_name, "isset")) {
            // F-142-c：多实参 isset 逐参静默 + 左到右短路（PHP 语义）。
            // 仅当全部实参都是 isset 合法左值形时接管；其余形维持原有通用路径。
            if (call_data.args.len > 1) {
                var all_quiet_shapes = true;
                for (call_data.args) |multi_arg_idx| {
                    const multi_node = self.getNode(multi_arg_idx) orelse {
                        all_quiet_shapes = false;
                        break;
                    };
                    switch (multi_node.tag) {
                        .variable, .property_access, .static_property_access => {},
                        .array_access => {
                            if (multi_node.data.array_access.index == null) all_quiet_shapes = false;
                        },
                        else => all_quiet_shapes = false,
                    }
                    if (!all_quiet_shapes) break;
                }
                if (all_quiet_shapes) return try self.generateMultiArgIsset(call_data.args);
            }
            if (call_data.args.len >= 1) {
                const arg_idx = call_data.args[0];
                const arg_node = self.getNode(arg_idx);
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .property_access) {
                    const object_reg = try self.generateQuietBaseExpr(arg_node.?.data.property_access.target);
                    const property_name_reg = try self.emitPropertyNameValue(self.getString(arg_node.?.data.property_access.property_name));
                    const isset_args = try self.allocator.alloc(Register, 2);
                    isset_args[0] = object_reg;
                    isset_args[1] = property_name_reg;
                    return self.emitWithResult(.{ .call = .{
                        .func_name = "php_object_isset",
                        .args = isset_args,
                        .return_type = .php_value,
                    } }, .php_value);
                }
                // isset($var): 简单变量，避免未定义变量警告
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .variable) {
                    const var_name = self.getString(arg_node.?.data.variable.name);
                    // 仅全局变量需要特殊处理（避免 getGlobalVar 的未定义变量警告）
                    // 局部变量走原有路径（直接读寄存器，无警告问题）
                    if (self.getVarRegister(var_name) == null) {
                        // ★017-B：`global $x; unset($x)` 后绑定解除且无局部槽 ⇒ isset 为 false
                        // （不得回落 php_isset_var 读全局槽，全局仍保留旧值）。
                        if (self.unbound_global_vars.contains(var_name)) {
                            return self.emitWithResult(.{ .const_bool = false }, .php_value);
                        }
                        // 全局变量：使用 getGlobalVarNoWarn 避免警告
                        const name_reg = try self.emitPropertyNameValue(var_name);
                        const isset_args = try self.allocator.alloc(Register, 1);
                        isset_args[0] = name_reg;
                        return self.emitWithResult(.{ .call = .{
                            .func_name = "php_isset_var",
                            .args = isset_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                    // 局部变量：继续走通用 isset 路径
                }
                // isset($arr[$key]): 使用 php_array_isset 避免对非数组值产生警告
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .array_access) {
                    const access = arg_node.?.data.array_access;
                    if (access.index) |key_idx| {
                        const array_reg = try self.generateQuietBaseExpr(access.target);
                        const key_reg = try self.generateExpression(key_idx);
                        const isset_args = try self.allocator.alloc(Register, 2);
                        isset_args[0] = array_reg;
                        isset_args[1] = key_reg;
                        return self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_isset",
                            .args = isset_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                }
                // isset(G::$p)（F-142）：缺失/不可见/null 都返回 false，不抛未捕获 fatal
                // 仅单实参走本支：多实参 isset 需全部求值（PHP `isset($a,$b)`），留给通用路径。
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .static_property_access) {
                    return self.emitStaticPropertyQuietCall(arg_node.?, "php_isset_static_property");
                }
            }
        }

        // empty($obj->prop)：需要调用 php_object_empty 以触发 __isset 魔术方法
        if (func_name.len != 0 and indirect_callee == null and std.mem.eql(u8, func_name, "empty")) {
            if (call_data.args.len >= 1) {
                const arg_idx = call_data.args[0];
                const arg_node = self.getNode(arg_idx);
                if (arg_node != null and arg_node.?.tag == .property_access) {
                    const object_reg = try self.generateQuietBaseExpr(arg_node.?.data.property_access.target);
                    const property_name_reg = try self.emitPropertyNameValue(self.getString(arg_node.?.data.property_access.property_name));
                    const empty_args = try self.allocator.alloc(Register, 2);
                    empty_args[0] = object_reg;
                    empty_args[1] = property_name_reg;
                    return self.emitWithResult(.{ .call = .{
                        .func_name = "php_object_empty",
                        .args = empty_args,
                        .return_type = .php_value,
                    } }, .php_value);
                }
                // empty(G::$p)（F-142）：缺失/不可见按 empty 语义返回 true，不抛未捕获 fatal
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .static_property_access) {
                    return self.emitStaticPropertyQuietCall(arg_node.?, "php_empty_static_property");
                }
                // empty($var)（F-142-b）：全局未定义变量静默（PHP empty 对未定义变量为 true、零诊断）
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .variable) {
                    const var_name = self.getString(arg_node.?.data.variable.name);
                    if (self.getVarRegister(var_name) == null) {
                        // ★017-B：`global $x; unset($x)` 后 empty($x) 为 true（同 isset 口径）
                        if (self.unbound_global_vars.contains(var_name)) {
                            return self.emitWithResult(.{ .const_bool = true }, .php_value);
                        }
                        const name_reg = try self.emitPropertyNameValue(var_name);
                        const var_args = try self.allocator.alloc(Register, 1);
                        var_args[0] = name_reg;
                        return self.emitWithResult(.{ .call = .{
                            .func_name = "php_empty_var",
                            .args = var_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                }
                // empty($arr[$key])（F-142-b）：缺失键静默（PHP empty 对缺失键为 true、零诊断）
                if (call_data.args.len == 1 and arg_node != null and arg_node.?.tag == .array_access) {
                    const access = arg_node.?.data.array_access;
                    if (access.index) |key_idx| {
                        const arr_reg = try self.generateQuietBaseExpr(access.target);
                        const key_reg = try self.generateExpression(key_idx);
                        const arr_args = try self.allocator.alloc(Register, 2);
                        arr_args[0] = arr_reg;
                        arr_args[1] = key_reg;
                        return self.emitWithResult(.{ .call = .{
                            .func_name = "php_array_empty",
                            .args = arr_args,
                            .return_type = .php_value,
                        } }, .php_value);
                    }
                }
            }
        }

        // unset($arr[$key])：这是语言结构而非真实函数，AOT 需要生成 array_unset 指令
        // 这里只做最小覆盖：单参数且为 array_access，并且带 index。
        // §8 #6：函数名不区分大小写 ⇒ `Unset($a[0])` 同样走本特判（原先精确匹配漏掉
        // Title 拼写 ⇒ 数组元素按值传入 php_unset 拷贝 ⇒ 元素未被删除）。
        if (func_name.len != 0 and indirect_callee == null and std.ascii.eqlIgnoreCase(func_name, "unset")) {
            var unset_handled = false;
            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx);
                if (arg_node != null) {
                    if (arg_node.?.tag == .array_access) {
                        const access = arg_node.?.data.array_access;
                        if (access.index) |key_idx| {
                            // ★AOT-CODEGEN-017 方案 C：unset($GLOBALS[k]) ⇒ 同步删除全局表项
                            if (try self.tryEmitGlobalsElementUnset(access.target, key_idx)) {
                                unset_handled = true;
                                continue;
                            }
                            const array_reg = try self.generateExpression(access.target);
                            const key_reg = try self.generateExpression(key_idx);
                            _ = try self.emit(.{ .array_unset = .{ .array = array_reg, .key = key_reg } }, null);
                            unset_handled = true;
                            continue;
                        }
                    } else if (arg_node.?.tag == .property_access) {
                        const object_reg = try self.generateExpression(arg_node.?.data.property_access.target);
                        const property_name_reg = try self.emitPropertyNameValue(self.getString(arg_node.?.data.property_access.property_name));
                        const unset_args = try self.allocator.alloc(Register, 2);
                        unset_args[0] = object_reg;
                        unset_args[1] = property_name_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_object_unset",
                            .args = unset_args,
                            .return_type = .php_value,
                        } }, null);
                        unset_handled = true;
                        continue;
                    } else if (arg_node.?.tag == .variable_property_access) {
                        const object_reg = try self.generateExpression(arg_node.?.data.variable_property_access.target);
                        const property_name_reg = try self.generateExpression(arg_node.?.data.variable_property_access.prop_variable);
                        const unset_args = try self.allocator.alloc(Register, 2);
                        unset_args[0] = object_reg;
                        unset_args[1] = property_name_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_object_unset",
                            .args = unset_args,
                            .return_type = .php_value,
                        } }, null);
                        unset_handled = true;
                        continue;
                    } else if (arg_node.?.tag == .variable) {
                        // unset($var)
                        const var_name = self.getString(arg_node.?.data.variable.name);

                        // ★015-续：unset 后该名字视为「可能为 null 的根」⇒ 后续元素写走建链路径。
                        self.markMaybeNullVar(var_name);

                        // 优先检查是否在var_registers中（局部变量）
                        if (self.getVarRegister(var_name)) |var_reg| {
                            if (self.isRefVar(var_name)) {
                                // 引用变量：移除引用
                                // 从ref_vars中移除
                                for (self.ref_vars.items, 0..) |ref_name, i| {
                                    if (std.mem.eql(u8, ref_name, var_name)) {
                                        _ = self.ref_vars.swapRemove(i);
                                        break;
                                    }
                                }
                                self.removeVarRegister(var_name);
                            } else {
                                // 局部变量：使用unset_var指令
                                // 生成unset_var指令，它会：
                                // 1. release变量两次（抵消store的retain + 真正的unset）
                                // 2. 设置变量为null
                                _ = try self.emit(.{ .unset_var = .{ .operand = var_reg } }, null);
                            }
                        } else {
                            // ★AOT-CODEGEN-017 方案 A：作用域分流。
                            //   PHP 顶层 unset ＝ 删除全局变量；函数内没有局部绑定寄存器
                            //   （未声明 local / 未 `global` 绑定）时：未定义局部 unset 无效果，
                            //   `global $g; unset($g)` 只解除本函数绑定、全局必须保留
                            //   ⇒ 非 __main__ 一律不得触碰 global_vars。
                            const is_main = if (self.current_function) |func|
                                std.mem.eql(u8, func.name, "__main__")
                            else
                                false;
                            if (is_main) {
                                // 顶层：删除全局变量
                                const str_id = try self.module.?.internString(var_name);
                                const var_name_str = try self.emitWithResult(.{ .const_string = str_id }, .php_string);
                                const unset_args = try self.allocator.alloc(Register, 1);
                                unset_args[0] = var_name_str;
                                _ = try self.emitWithResult(.{ .call = .{
                                    .func_name = "php_global_unset_var",
                                    .args = unset_args,
                                    .return_type = .php_value,
                                } }, .php_value);
                            } else if (self.global_vars.contains(var_name)) {
                                // ★017-B：`global $x; unset($x)` ⇒ 只解除本函数绑定，全局槽保留。
                                //   此后本函数：读 $x = 未定义（null）、写 $x = 新建局部、isset = false。
                                try self.unbound_global_vars.put(self.allocator, var_name, {});
                            }
                        }

                        unset_handled = true;
                        continue;
                    }
                }
            }
            if (unset_handled) {
                return try self.emitWithResult(.{ .const_null = {} }, .php_value);
            }
        }

        // Generate arguments (positional + named)
        var has_named: bool = false;
        var positional_args = std.ArrayListUnmanaged(Node.Index).empty;
        defer positional_args.deinit(self.allocator);
        // ★批次十七②：StringArrayHashMap 保插入序——未消耗命名项进变参包时 PHP 按书写序收集
        var named_args = std.StringArrayHashMapUnmanaged(Node.Index){};
        defer named_args.deinit(self.allocator);

        for (call_data.args) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .named_arg) {
                has_named = true;
                const arg_name = self.getString(arg_node.data.named_arg.name);
                try named_args.put(self.allocator, arg_name, arg_node.data.named_arg.value);
            } else {
                try positional_args.append(self.allocator, arg_idx);
            }
        }

        var args: []Register = &[_]Register{};

        // 记录需要写回的全局变量（用于引用参数）
        var ref_writebacks = std.ArrayListUnmanaged(RefWriteback).empty;
        defer ref_writebacks.deinit(self.allocator);

        const func_symbol = if (func_name.len > 0) self.symbol_table.lookupFunction(func_name) else null;
        // 命名参数重排序：优先使用 symbol_table，回退到 IR module 中的函数参数信息
        const module_func_params: ?[]const IR.Parameter = blk: {
            if (func_symbol != null and func_symbol.?.metadata == .function) break :blk null; // symbol_table 已有
            if (self.module) |mod| {
                for (mod.functions.items) |f| {
                    // §8 #6：函数名不区分大小写 ⇒ 跨大小写调用的命名参数元数据同样可解析
                    if (std.ascii.eqlIgnoreCase(f.name, func_name)) {
                        break :blk f.params.items;
                    }
                }
            }
            break :blk null;
        };
        if (has_named and indirect_callee == null and
            ((func_symbol != null and func_symbol.?.metadata == .function) or module_func_params != null))
        {
            // 使用 symbol_table 或 module 中的参数信息
            const use_symbol = func_symbol != null and func_symbol.?.metadata == .function;
            const param_count = if (use_symbol) func_symbol.?.metadata.function.params.len else module_func_params.?.len;
            var final_args = std.ArrayListUnmanaged(Register).empty;
            defer final_args.deinit(self.allocator);
            try final_args.ensureTotalCapacity(self.allocator, param_count + positional_args.items.len);

            // ★批次十八①：命名绑定按 PHP 8.5.8 实测口径重写——
            //   · 位置参按形参下标直占前 N 槽（旧「跳过命名已占槽」消耗 ⇒ 覆盖错误漏检、槽位漂移）；
            //   · 命名命中位置已占槽 ⇒ Error「Named parameter $x overwrites previous argument」；
            //   · 命名命中变参名本身 ⇒ 以该名作字符串键入包（E4 真值）；
            //   · 位置溢出（含变参位上的位置源 chosen）⇒ 普通尾随位置参（整数键入 $rest、进 func_get_args）；
            //   · 未被声明形参消耗的命名项 ⇒ 变参包（保书写序）；无变参出口 ⇒ Error「Unknown named parameter $x」；
            //   · 信标包永远最后追加（保「位置在前、命名在后」序）；命名错误在实参全求值后、调用前抛（实测副作用先行）。
            var consumed_named = std.StringHashMapUnmanaged(void){};
            defer consumed_named.deinit(self.allocator);
            var pending_pack_reg: ?Register = null;
            var pending_named_err: ?[]const u8 = null;
            var pending_err_is_overwrite = false;
            var variadic_seen = false;
            var overflow_from: usize = param_count;
            // ★Q2-c：命名跳必填的编译期洞检追踪（PHP 分流：洞位后有已填 ⇒ Argument #i not passed；
            //   纯尾部短 ⇒ Too few arguments）
            var last_filled: i64 = -1;
            var first_missing_req: ?struct { idx: usize, name: []const u8 } = null;
            var required_count: usize = 0;
            var total_nv: usize = 0;
            var has_variadic_ct = false;
            for (0..param_count) |pi| {
                // 从 symbol_table 或 module 获取参数名和引用标志
                const raw_name: []const u8 = if (use_symbol) func_symbol.?.metadata.function.params[pi].name else module_func_params.?[pi].name;
                const p_is_ref: bool = if (use_symbol) func_symbol.?.metadata.function.params[pi].is_reference else blk: {
                    if (self.module) |mod| {
                        for (mod.functions.items) |f| {
                            if (std.ascii.eqlIgnoreCase(f.name, func_name)) {
                                for (f.ref_params.items) |rp| {
                                    if (rp == pi) break :blk true;
                                }
                                break;
                            }
                        }
                    }
                    break :blk false;
                };

                // 检查是否是 variadic 参数（symbol_table 不跟踪 is_variadic，需要从 module 获取）
                const p_is_variadic: bool = blk: {
                    if (module_func_params) |mfp| {
                        if (pi < mfp.len) break :blk mfp[pi].is_variadic;
                    }
                    if (self.module) |mod| {
                        for (mod.functions.items) |f| {
                            if (std.ascii.eqlIgnoreCase(f.name, func_name) and pi < f.params.items.len) {
                                break :blk f.params.items[pi].is_variadic;
                            }
                        }
                    }
                    break :blk false;
                };

                var chosen: ?Node.Index = null;
                var chosen_named = false;
                const p_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                if (named_args.get(p_name)) |named_idx| {
                    chosen = named_idx;
                    chosen_named = true;
                    try consumed_named.put(self.allocator, p_name, {});
                    // 位置参先占前 N 槽 ⇒ 命名命中已占槽＝重复填充（实测可捕获 Error；仅记首枚）
                    if (pi < positional_args.items.len and pending_named_err == null) {
                        pending_named_err = p_name;
                        pending_err_is_overwrite = true;
                    }
                } else if (pi < positional_args.items.len) {
                    chosen = positional_args.items[pi];
                }

                // ★Q2-c：必填洞追踪（变参非必填；命名命中/位置占槽 ⇒ 已填）
                {
                    if (p_is_variadic) has_variadic_ct = true else total_nv += 1;
                    const p_has_default = if (use_symbol) func_symbol.?.metadata.function.params[pi].has_default else module_func_params.?[pi].has_default;
                    if (!p_is_variadic and !p_has_default) {
                        required_count += 1;
                        if (chosen == null and first_missing_req == null) {
                            first_missing_req = .{ .idx = pi, .name = p_name };
                        }
                    }
                    if (chosen != null) last_filled = @intCast(pi);
                }

                // ★批次十八①：变参收集（PHP 8.5.8 实测口径）
                if (p_is_variadic and (chosen != null or named_args.count() > consumed_named.count())) {
                    variadic_seen = true;
                    // 位置溢出（含位置源 chosen）⇒ 普通尾随位置参
                    if (pi < positional_args.items.len) {
                        for (positional_args.items[pi..]) |overflow_idx| {
                            const ov_reg = try self.generateExpression(overflow_idx);
                            try final_args.append(self.allocator, ov_reg);
                        }
                        overflow_from = positional_args.items.len;
                    }
                    const arr_reg = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(named_args.count()) } }, .php_value);
                    var pack_has = false;
                    // 命名命中变参名本身（E4 真值：f(r:7) ⇒ $r["r"]=7）
                    if (chosen != null and chosen_named) {
                        const val_reg = try self.generateExpression(chosen.?);
                        const key_id = try self.module.?.internString(p_name);
                        const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                        _ = try self.emit(.{ .array_set = .{ .array = arr_reg, .key = key_reg, .value = val_reg } }, null);
                        pack_has = true;
                    }
                    // 未被声明形参消耗的命名项按书写序收包（E1 真值：已消耗的不重复进包）
                    var named_it = named_args.iterator();
                    while (named_it.next()) |entry| {
                        if (consumed_named.contains(entry.key_ptr.*)) continue;
                        const other_val = try self.generateExpression(entry.value_ptr.*);
                        const other_key_id = try self.module.?.internString(entry.key_ptr.*);
                        const other_key_reg = try self.emitWithResult(.{ .const_string = other_key_id }, .php_value);
                        _ = try self.emit(.{ .array_set = .{ .array = arr_reg, .key = other_key_reg, .value = other_val } }, null);
                        pack_has = true;
                    }
                    // 信标包装延后到位置余量尾随之后追加（保「位置在前、命名在后」序）
                    if (pack_has) pending_pack_reg = arr_reg;
                    break; // variadic 是最后一个参数，终止循环
                }

                if (chosen) |expr_idx| {
                    if (p_is_ref) {
                        const chosen_node = self.getNode(expr_idx);
                        if (chosen_node != null and chosen_node.?.tag == .variable) {
                            const var_name = self.getString(chosen_node.?.data.variable.name);

                            // 检查是否是全局变量或main函数中的变量
                            const is_global = self.global_vars.contains(var_name);
                            const is_main = if (self.current_function) |func|
                                std.mem.eql(u8, func.name, "__main__")
                            else
                                false;

                            if (is_global or is_main) {
                                // 创建临时volatile alloca
                                const temp_var_name = try std.fmt.allocPrint(self.allocator, "__ref_temp_{s}", .{var_name});

                                const func = self.current_function orelse return error.NoCurrentFunction;
                                const alloca_type = Type{ .php_value = {} };
                                const type_ptr = try self.allocator.create(Type);
                                type_ptr.* = alloca_type;
                                const ptr_type = Type{ .ptr = type_ptr };
                                const temp_reg = func.newRegister(ptr_type);

                                // 创建no_optimize alloca
                                const alloca_inst = try self.allocator.create(Instruction);
                                alloca_inst.* = .{
                                    .result = temp_reg,
                                    .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                    .location = self.current_location,
                                };
                                try self.entry_allocas.append(self.allocator, alloca_inst);
                                try self.putVarRegister(temp_var_name, temp_reg);

                                // Load全局变量并store到临时变量（F-146-c：按引用传参不告警）
                                const load_reg = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = load_reg } }, null);

                                // ★F-148：命名实参的 byref 也要登记写回（此前只传引用、不回填 ⇒ 值丢失）
                                try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });

                                // 创建引用
                                const r = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                                try final_args.append(self.allocator, r);
                                continue;
                            } else {
                                // 局部变量：直接使用alloca
                                const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
                                const r = try self.emitWithResult(.{ .make_ref = .{ .ptr = var_reg } }, .php_value);
                                try final_args.append(self.allocator, r);
                                continue;
                            }
                        }
                    }
                    const r = try self.generateExpression(expr_idx);
                    try final_args.append(self.allocator, r);
                } else {
                    const r = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    try final_args.append(self.allocator, r);
                }
            }

            // ★批次十八①：位置余量尾随（变参分支已消费则空）；信标永远最后追加
            for (positional_args.items[@min(overflow_from, positional_args.items.len)..]) |overflow_idx| {
                const r = try self.generateExpression(overflow_idx);
                try final_args.append(self.allocator, r);
            }
            if (pending_pack_reg) |pack_reg| {
                // 裸关联数组经信标对象包装（runtime.php_named_pack）——
                //   变参收集器只拆信标，不再误吞「位置参单关联数组」。
                const pack_args = try self.allocator.alloc(Register, 1);
                pack_args[0] = pack_reg;
                const marked_reg = try self.emitWithResult(.{ .call = .{
                    .func_name = "php_named_pack",
                    .args = pack_args,
                    .return_type = .php_value,
                } }, .php_value);
                try final_args.append(self.allocator, marked_reg);
            }
            // 无变参出口的未消耗命名 ⇒ Unknown named parameter（E2 真值；仅记首枚）
            if (!variadic_seen and pending_named_err == null and named_args.count() > consumed_named.count()) {
                var unk_it = named_args.iterator();
                while (unk_it.next()) |entry| {
                    if (consumed_named.contains(entry.key_ptr.*)) continue;
                    pending_named_err = entry.key_ptr.*;
                    pending_err_is_overwrite = false;
                    break;
                }
            }
            // 命名错误统一在实参全部求值后、调用前抛（实测：实参副作用先于 Error 可见）
            if (pending_named_err) |bad_name| {
                const err_key = try self.module.?.internString(bad_name);
                const err_name_reg = try self.emitWithResult(.{ .const_string = err_key }, .php_value);
                const err_args = try self.allocator.alloc(Register, 1);
                err_args[0] = err_name_reg;
                _ = try self.emitWithResult(.{ .call = .{
                    .func_name = if (pending_err_is_overwrite) "php_throw_named_overwrite" else "php_throw_unknown_named",
                    .args = err_args,
                    .return_type = .php_value,
                } }, .php_value);
            }

            // ★Q2-c：命名跳必填 ⇒ 编译期拦（绑定错误优先于 arity；发射点＝实参全求值后、调用前）
            if (pending_named_err == null) {
                if (first_missing_req) |fm| {
                    const name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(func_name) }, .php_value);
                    if (last_filled > @as(i64, @intCast(fm.idx))) {
                        // 洞位后有已填 ⇒ `{f}(): Argument #i ($x) not passed`
                        const idx_reg = try self.emitWithResult(.{ .const_int = @intCast(fm.idx + 1) }, .i64);
                        const pn_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(fm.name) }, .php_value);
                        const np_args = try self.allocator.alloc(Register, 3);
                        np_args[0] = name_reg;
                        np_args[1] = idx_reg;
                        np_args[2] = pn_reg;
                        _ = try self.emitWithResult(.{ .call = .{ .func_name = "php_arity_not_passed_v", .args = np_args, .return_type = .php_value } }, .php_value);
                    } else {
                        // 纯尾部短 ⇒ `Too few arguments to function {f}(), N passed ... and exactly|at least R expected`
                        const given_reg = try self.emitWithResult(.{ .const_int = @intCast(positional_args.items.len + named_args.count()) }, .i64);
                        const req_reg = try self.emitWithResult(.{ .const_int = @intCast(required_count) }, .i64);
                        const tot_reg = try self.emitWithResult(.{ .const_int = @intCast(total_nv) }, .i64);
                        const var_reg = try self.emitWithResult(.{ .const_bool = has_variadic_ct }, .bool);
                        const tf_args = try self.allocator.alloc(Register, 5);
                        tf_args[0] = name_reg;
                        tf_args[1] = given_reg;
                        tf_args[2] = req_reg;
                        tf_args[3] = tot_reg;
                        tf_args[4] = var_reg;
                        _ = try self.emitWithResult(.{ .call = .{ .func_name = "php_arity_too_few_v", .args = tf_args, .return_type = .php_value } }, .php_value);
                    }
                }
            }

            args = try final_args.toOwnedSlice(self.allocator);
        } else if (has_named) {
            // ★批次十九①：编译期不可解析（内建/前向引用/动态名）或间接回调 + 命名实参 ⇒
            //   运行时表绑定通道（原路径剥名按位置填 ⇒ 乱序即错填：str_repeat(times:3, string:"ab") 变 [3,"ab"]）。
            //   运行时顺序：用户函数注册表 → 闭包元数据 → 内建形参名表 → 登记边界。
            const callback_reg = if (indirect_callee) |r| r else blk: {
                if (func_name.len == 0) {
                    break :blk try self.emitWithResult(.{ .const_null = {} }, .php_value);
                }
                const sid = try self.module.?.internString(func_name);
                break :blk try self.emitWithResult(.{ .const_string = sid }, .php_value);
            };
            const named_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);
            // ★Q3：目标内建的 by-ref 形参表（编译期查反射表）——命中位的纯变量实参做成 Ref
            //   （temp 单元 + 写回），PHP R5 真值：命名直调 by-ref 写回成立。
            const bpt: ?[]const builtin_param_table.Param = if (indirect_callee == null and func_name.len > 0) blk: {
                if (builtin_param_table.table.get(func_name)) |ps| break :blk ps;
                if (func_name.len <= 64) {
                    var lbuf: [64]u8 = undefined;
                    break :blk builtin_param_table.table.get(std.ascii.lowerString(&lbuf, func_name));
                }
                break :blk null;
            } else null;
            var b19_named_pos: usize = 0; // 位置参序（与 PHP 位次一致：命名不占位次）
            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                const is_named = arg_node.tag == .named_arg;
                const val_idx = if (is_named) arg_node.data.named_arg.value else arg_idx;
                // 目标位次的 by-ref 判定
                var byref_hit = false;
                if (bpt) |ps| {
                    if (is_named) {
                        const raw_name = self.getString(arg_node.data.named_arg.name);
                        const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                        for (ps) |p| {
                            if (std.mem.eql(u8, p.name, arg_name)) {
                                byref_hit = p.by_ref;
                                break;
                            }
                        }
                    } else if (b19_named_pos < ps.len) {
                        byref_hit = ps[b19_named_pos].by_ref;
                    }
                }
                if (!is_named) b19_named_pos += 1;

                const val_node = self.getNode(val_idx);
                if (byref_hit and val_node != null and val_node.?.tag == .variable) {
                    const var_name = self.getString(val_node.?.data.variable.name);
                    if (!std.mem.eql(u8, var_name, "this")) {
                        const ref_reg = try self.emitTempVarRef(var_name, &ref_writebacks, false);
                        if (is_named) {
                            const raw_name = self.getString(arg_node.data.named_arg.name);
                            const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                            const key_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(arg_name) }, .php_value);
                            const ks_args = try self.allocator.alloc(Register, 3);
                            ks_args[0] = named_arr;
                            ks_args[1] = key_reg;
                            ks_args[2] = ref_reg;
                            _ = try self.emit(.{ .call = .{ .func_name = "php_array_set_keep_ref", .args = ks_args, .return_type = .php_value } }, null);
                        } else {
                            const kp_args = try self.allocator.alloc(Register, 2);
                            kp_args[0] = named_arr;
                            kp_args[1] = ref_reg;
                            _ = try self.emit(.{ .call = .{ .func_name = "php_array_push_keep_ref", .args = kp_args, .return_type = .php_value } }, null);
                        }
                        continue;
                    }
                }
                if (is_named) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    const val_reg = try self.generateExpression(val_idx);
                    _ = try self.emit(.{ .array_set = .{ .array = named_arr, .key = key_reg, .value = val_reg } }, null);
                } else {
                    const val_reg = try self.generateExpression(val_idx);
                    _ = try self.emit(.{ .array_push = .{ .array = named_arr, .value = val_reg } }, null);
                }
            }
            const invoke_args = try self.allocator.alloc(Register, 2);
            invoke_args[0] = callback_reg;
            invoke_args[1] = named_arr;
            // Q3：本支自带 by-ref 写回（ref_writebacks 仅纯变量形）——先出结果、写回、再返回
            const named_result = try self.emitWithResult(.{ .call = .{ .func_name = "php_invoke_callable_args_array", .args = invoke_args, .return_type = .php_value } }, .php_value);
            try self.emitPlainVarWritebacks(ref_writebacks.items);
            return named_result;
        } else {
            // 查找函数的引用参数信息
            const target_func = if (func_name.len > 0 and self.module != null)
                self.module.?.findFunction(func_name)
            else
                null;

            // 回退到预扫描收集的引用参数信息（处理前向引用：调用者在被调用者之前处理时，
            // module.findFunction 返回 null）
            const prescan_ref_params: []const u32 = if (func_name.len > 0)
                (self.function_ref_params.get(func_name) orelse &[_]u32{})
            else
                &[_]u32{};

            // 获取内建函数的引用参数信息
            const builtin_ref_params = if (func_name.len > 0) NativeLinker.getBuiltinRefParams(func_name) else &[_]u8{};
            // ★P2-4：变参 by-ref（fscanf `&...$vars`）——该下标起所有位按 Ref 处理
            const builtin_ref_variadic_from = if (func_name.len > 0) NativeLinker.getBuiltinRefVariadicFrom(func_name) else null;

            args = try self.allocator.alloc(Register, call_data.args.len);
            for (call_data.args, 0..) |arg_idx, i| {
                const arg_node = self.getNode(arg_idx);
                const expr_idx = if (arg_node != null and arg_node.?.tag == .named_arg) arg_node.?.data.named_arg.value else arg_idx;

                // 检查是否是引用参数（用户定义函数或内建函数）
                const is_ref_param = blk: {
                    // 先检查用户定义函数（module）
                    if (target_func) |func| {
                        for (func.ref_params.items) |ref_idx| {
                            if (ref_idx == i) break :blk true;
                        }
                    }
                    // 回退到预扫描收集的引用参数信息（前向引用场景）
                    for (prescan_ref_params) |ref_idx| {
                        if (ref_idx == i) break :blk true;
                    }
                    // 再检查内建函数引用参数
                    for (builtin_ref_params) |ref_idx| {
                        if (ref_idx == i) break :blk true;
                    }
                    // 变参 by-ref：下标 >= ref_variadic_from 全按 Ref
                    if (builtin_ref_variadic_from) |from| {
                        if (i >= from) break :blk true;
                    }
                    break :blk false;
                };

                if (is_ref_param) {
                    // 引用参数：需要传递变量的地址
                    const expr_node = self.getNode(expr_idx);
                    if (expr_node != null and expr_node.?.tag == .variable) {
                        const var_name = self.getString(expr_node.?.data.variable.name);

                        // 检查是否是全局变量
                        const is_global = self.global_vars.contains(var_name);
                        const is_main = if (self.current_function) |func|
                            std.mem.eql(u8, func.name, "__main__")
                        else
                            false;

                        if (is_global or is_main) {
                            // 全局变量：创建临时alloca
                            const func = self.current_function orelse return error.NoCurrentFunction;
                            const alloca_type = Type.php_value;
                            const type_ptr = try self.allocator.create(Type);
                            type_ptr.* = alloca_type;
                            const ptr_type = Type{ .ptr = type_ptr };
                            const temp_reg = func.newRegister(ptr_type);

                            // 创建no_optimize alloca
                            const alloca_inst = try self.allocator.create(Instruction);
                            alloca_inst.* = .{
                                .result = temp_reg,
                                .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                .location = self.current_location,
                            };
                            try self.entry_allocas.append(self.allocator, alloca_inst);

                            // Store当前值到temp（F-146-c：按引用传参不告警 ⇒ 静默读全局）
                            const current_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = current_val } }, null);

                            // 传递make_ref
                            const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                            args[i] = ref_reg;

                            // 记录需要写回
                            try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
                            continue;
                        }

                        // 局部变量：检查是否是引用参数
                        if (self.getVarRegister(var_name)) |var_reg| {
                            // 如果变量本身是引用参数，直接传递（不创建临时alloca）
                            if (self.reference_params.contains(var_name)) {
                                // 直接透传引用参数对应的指针，避免二次 make_ref 嵌套引用
                                args[i] = var_reg;
                                // 不需要写回，因为修改会直接反映到原始引用
                                continue;
                            }

                            const func = self.current_function orelse return error.NoCurrentFunction;

                            // 普通局部变量：创建临时alloca
                            const alloca_type = Type{ .php_value = {} };
                            const type_ptr = try self.allocator.create(Type);
                            type_ptr.* = alloca_type;
                            const ptr_type = Type{ .ptr = type_ptr };
                            const temp_reg = func.newRegister(ptr_type);

                            const alloca_inst = try self.allocator.create(Instruction);
                            alloca_inst.* = .{
                                .result = temp_reg,
                                .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                .location = self.current_location,
                            };
                            try self.entry_allocas.append(self.allocator, alloca_inst);

                            // Store当前值到temp
                            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = var_reg } }, null);

                            // 传递make_ref
                            const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                            args[i] = ref_reg;

                            // 记录需要写回
                            try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
                            continue;
                        }

                        // 函数/闭包内的未声明变量：以引用传参在 PHP 中**创建局部变量**（null 起始，
                        // 不读同名全局、不告警）。旧行为落到下方按值传参 ⇒ 引用丢失且读全局多打 Warning。
                        {
                            const func = self.current_function orelse return error.NoCurrentFunction;
                            const alloca_type = Type{ .php_value = {} };
                            const type_ptr = try self.allocator.create(Type);
                            type_ptr.* = alloca_type;
                            const ptr_type = Type{ .ptr = type_ptr };
                            const temp_reg = func.newRegister(ptr_type);

                            const alloca_inst = try self.allocator.create(Instruction);
                            alloca_inst.* = .{
                                .result = temp_reg,
                                .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                .location = self.current_location,
                            };
                            try self.entry_allocas.append(self.allocator, alloca_inst);

                            const null_val = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = null_val } }, null);

                            const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                            args[i] = ref_reg;

                            try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
                            continue;
                        }
                    }
                    // ★批次十五：by-ref 对象属性 ⇒ php_object_get_ref 直传（Ref 直指属性槽，
                    //   未声明属性静默建槽 + 模板侧 Deprecated 与 php_object_set 同口径）——
                    //   旧支「generateExpression 带 Warning 读 + temp_reg + php_object_set 写回」
                    //   对未定义属性误发 `Undefined property`（PHP 是 Deprecated『Creation of
                    //   dynamic property』），且 read→temp→write 链路两次触碰属性表。
                    if (expr_node != null and (expr_node.?.tag == .property_access or expr_node.?.tag == .safe_property_access)) {
                        const pa = expr_node.?.data.property_access;
                        const obj_reg = try self.generateExpression(pa.target);
                        const prop_name = self.getString(pa.property_name);
                        const prop_name_id = self.module.?.internString(prop_name) catch {
                            args[i] = try self.generateExpression(expr_idx);
                            continue;
                        };
                        const prop_name_reg = try self.emitWithResult(.{ .const_string = prop_name_id }, .php_value);
                        const ref_args = try self.allocator.alloc(Register, 2);
                        ref_args[0] = obj_reg;
                        ref_args[1] = prop_name_reg;
                        args[i] = try self.emitWithResult(.{ .call = .{
                            .func_name = "php_object_get_ref",
                            .args = ref_args,
                            .return_type = .php_value,
                        } }, .php_value);
                        continue;
                    }

                    // 数组元素引用参数：modifyContainer($arr['key'], ...)
                    // ★批次十五：静默 auto-vivify 元素引用链（PHP 契约：by-ref 语境未定义元素
                    //   不告警、逐层 vivify）——旧支「generateExpression 带 Warning 读 + temp_reg
                    //   + copy-out 写回」对未定义元素误发 `Undefined array key`，且只认单层 variable
                    //   基座（嵌套 $b['new']['deep'] 落回按值传参，引用整体丢失）。
                    //   新支：Ref 直指容器槽（模板 vivify helper 装槽），调用后**无需 copy-out**。
                    if (expr_node != null and expr_node.?.tag == .array_access) {
                        // 展平嵌套链：$b['new']['deep'] ⇒ keys=['deep','new']（外向里收集，调用时反转）；
                        // aa.target 本身是节点 idx ⇒ 沿链走到底即基座 idx
                        var key_nodes = std.ArrayListUnmanaged(Node.Index).empty;
                        defer key_nodes.deinit(self.allocator);
                        var flatten_ok = true;
                        var cur_idx = expr_idx;
                        var base_idx = expr_idx;
                        while (self.getNode(cur_idx)) |n| {
                            if (n.tag != .array_access) break;
                            const aa = n.data.array_access;
                            if (aa.index == null) {
                                // $arr[] 追加形无下钻键（append 语义的 by-ref 边界）⇒ 回退旧路径
                                flatten_ok = false;
                                break;
                            }
                            try key_nodes.append(self.allocator, aa.index.?);
                            cur_idx = aa.target;
                            base_idx = cur_idx;
                        }
                        if (flatten_ok and key_nodes.items.len > 0) {
                            const base_reg = try self.generateExpression(base_idx);
                            // 逐层下钻：第一层起全部经 vivify helper（首层基座是数组值 ⇒ 普通建槽；
                            // 后续层基座是上一层返回的 Ref ⇒ 槽值非数组时原地 vivify 为 []）
                            var elem_ref = base_reg;
                            var ki = key_nodes.items.len;
                            while (ki > 0) {
                                ki -= 1;
                                const key_reg = try self.generateExpression(key_nodes.items[ki]);
                                const vargs = try self.allocator.alloc(Register, 2);
                                vargs[0] = elem_ref;
                                vargs[1] = key_reg;
                                elem_ref = try self.emitWithResult(.{ .call = .{
                                    .func_name = "php_array_elem_ref_vivify",
                                    .args = vargs,
                                    .return_type = .php_value,
                                } }, .php_value);
                            }
                            args[i] = elem_ref;
                            continue;
                        }
                    }

                    // ★Q3：直调面右值传 by-ref 形参 ⇒ PHP 8.5.8 实测可捕获 Error
                    //   `f(): Argument #i ($x) could not be passed by reference`（变量调用面是 Warning，不同形）。
                    //   发射点＝调用前（hasException 路由 ⇒ 被调不进）。
                    {
                        var pname: []const u8 = "param";
                        if (target_func) |tf| {
                            if (i < tf.params.items.len) pname = tf.params.items[i].name;
                        } else if (self.module) |mod| {
                            if (mod.findFunction(func_name)) |ff| {
                                if (i < ff.params.items.len) pname = ff.params.items[i].name;
                            }
                        }
                        if (pname.len > 0 and pname[0] == '$') pname = pname[1..];
                        const fn_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(func_name) }, .php_value);
                        const idx_reg = try self.emitWithResult(.{ .const_int = @intCast(i + 1) }, .i64);
                        const pn_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(pname) }, .php_value);
                        const br_args = try self.allocator.alloc(Register, 3);
                        br_args[0] = fn_reg;
                        br_args[1] = idx_reg;
                        br_args[2] = pn_reg;
                        _ = try self.emitWithResult(.{ .call = .{ .func_name = "php_throw_could_not_pass_byref", .args = br_args, .return_type = .php_value } }, .php_value);
                        args[i] = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                        continue;
                    }
                }

                // 特殊处理：preg_match/preg_match_all的第3个参数（引用参数）
                // 跳过生成，避免对未定义变量的global_get警告
                if (i == 2 and (std.mem.eql(u8, func_name, "preg_match") or std.mem.eql(u8, func_name, "preg_match_all"))) {
                    // 用null占位，后续特殊处理会替换
                    args[i] = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    continue;
                }

                // ★Q3（R3 真值）：变量调用 `$f($v)`——PHP 运行期按被调签名绑定 by-ref 并写回
                //  （`$f='byref_probe'; $f($v)` ⇒ $v 变）。编译期不知目标 ⇒ 纯变量实参做成 Ref
                //  （emitTempVarRef：temp 单元 + ref_writebacks 调用后写回）；by-value 被调
                //   收到 Ref 取现值即可（引用透明，probe_q3_refsafe 实测零副作用）。
                if (indirect_callee != null and arg_node != null and arg_node.?.tag == .variable) {
                    const var_name = self.getString(arg_node.?.data.variable.name);
                    if (!std.mem.eql(u8, var_name, "this")) {
                        args[i] = try self.emitTempVarRef(var_name, &ref_writebacks, true);
                        continue;
                    }
                }

                args[i] = try self.generateExpression(expr_idx);
            }
        }

        // Builtins with optional boolean flag: print_r($v[, $return]) / var_export($v[, $return])
        if (func_name.len != 0 and (std.mem.eql(u8, func_name, "print_r") or std.mem.eql(u8, func_name, "var_export"))) {
            if (args.len == 1) {
                const padded = try self.allocator.alloc(Register, 2);
                padded[0] = args[0];
                padded[1] = try self.emitWithResult(.{ .const_bool = false }, .bool);
                args = padded;
            }
        }

        if (func_name.len != 0 and indirect_callee == null) {
            if (std.mem.eql(u8, func_name, "strpos") or std.mem.eql(u8, func_name, "stripos") or std.mem.eql(u8, func_name, "strrpos") or std.mem.eql(u8, func_name, "strripos")) {
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "substr")) {
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "trim") or std.mem.eql(u8, func_name, "ltrim") or std.mem.eql(u8, func_name, "rtrim")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "preg_match")) {
                // preg_match的第3个参数是引用参数matches，实参 ≥3 个时都要装填（原判断只认
                // args.len == 3 ⇒ 一旦写了 flags/offset（4、5 个实参），args[2] 就停留在
                // 上面 :7231 的 const_null 占位符，发射侧退化成 `blk: { var tmp = …; &tmp }`
                // 的临时副本 ⇒ 引用整体丢失。实测：三实参能回填、四/五实参恒为原值不动。）
                if (args.len >= 3) {
                    // 第3个参数需要转换为引用
                    // 获取原始参数表达式
                    const matches_arg_idx = positional_args.items[2];
                    const matches_node = self.getNode(matches_arg_idx);

                    // ★F-13b（批次十二）：数组下标 by-ref（同 preg_match_all 支，口径互锁）
                    if (matches_node != null and matches_node.?.tag == .array_access) {
                        const aa = matches_node.?.data.array_access;
                        if (aa.index != null) {
                            const base_node = self.getNode(aa.target);
                            if (base_node != null and base_node.?.tag == .variable) {
                                const base_var = self.getString(base_node.?.data.variable.name);
                                const func = self.current_function orelse return error.NoCurrentFunction;
                                const alloca_type = Type{ .php_value = {} };
                                const type_ptr = try self.allocator.create(Type);
                                type_ptr.* = alloca_type;
                                const ptr_type = Type{ .ptr = type_ptr };
                                const temp_reg = func.newRegister(ptr_type);
                                const alloca_inst = try self.allocator.create(Instruction);
                                alloca_inst.* = .{
                                    .result = temp_reg,
                                    .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                    .location = self.current_location,
                                };
                                try self.entry_allocas.append(self.allocator, alloca_inst);
                                // copy-in：静默读（同 preg_match_all 支，口径互锁）
                                const is_global_wb = self.global_vars.contains(base_var) or
                                    (if (self.current_function) |f2| std.mem.eql(u8, f2.name, "__main__") else false);
                                const base_reg = if (is_global_wb)
                                    try self.emitWithResult(.{ .global_get = .{ .name = base_var, .no_warn = true } }, .php_value)
                                else blk: {
                                    const var_reg = try self.getOrCreateVarRegister(base_var, .php_value);
                                    break :blk try self.emitWithResult(.{ .load = .{ .ptr = var_reg, .type_ = .php_value } }, .php_value);
                                };
                                const key_reg = try self.generateExpression(aa.index.?);
                                const coalesce_args = try self.allocator.alloc(Register, 2);
                                coalesce_args[0] = base_reg;
                                coalesce_args[1] = key_reg;
                                const cur_val = try self.emitWithResult(.{ .call = .{ .func_name = "php_array_get_coalesce", .args = coalesce_args, .return_type = .php_value } }, .php_value);
                                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = cur_val } }, null);
                                args[2] = temp_reg;
                                try ref_writebacks.append(self.allocator, .{
                                    .var_name = base_var,
                                    .temp_reg = temp_reg,
                                    .array_base = base_var,
                                    .array_key = key_reg,
                                });
                            }
                        }
                    } else if (matches_node != null and matches_node.?.tag == .variable) {
                        const var_name = self.getString(matches_node.?.data.variable.name);

                        // 检查是否是局部变量（在var_registers中）
                        const is_local = self.getVarRegister(var_name) != null;

                        if (!is_local) {
                            // 全局变量或未声明变量：创建临时alloca
                            const func = self.current_function orelse return error.NoCurrentFunction;
                            const alloca_type = Type{ .php_value = {} };
                            const type_ptr = try self.allocator.create(Type);
                            type_ptr.* = alloca_type;
                            const ptr_type = Type{ .ptr = type_ptr };
                            const temp_reg = func.newRegister(ptr_type);

                            const alloca_inst = try self.allocator.create(Instruction);
                            alloca_inst.* = .{
                                .result = temp_reg,
                                .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                .location = self.current_location,
                            };
                            try self.entry_allocas.append(self.allocator, alloca_inst);

                            // ★F-53（R-331）：copy-in 装载调用方当前值（no_warn＝按引用传参对未定义变量
                            // 不告警，缺省得 null 即 PHP 的 auto-vivify）。旧口径置 null ⇒ 编译前失败路径
                            // 「不写即保留」退化成「不写即 null」，预置值全丢。
                            const cur_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = cur_val } }, null);

                            // 直接使用alloca指针
                            args[2] = temp_reg;

                            // 记录需要写回
                            try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
                        } else {
                            // 局部变量：获取或创建alloca
                            const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);

                            // 直接使用alloca指针（preg_match_with_matches需要*Value）
                            args[2] = var_reg;
                        }
                    }

                    // 修改函数名：仅三实参时走 preg_match_with_matches（该发射分支硬编码
                    // flags=0/offset=0，实参更多时必须留在 preg_match 入口，由 :22065 分支
                    // 把 flags/offset 位置传下去）
                    if (args.len == 3) func_name = "preg_match_with_matches";
                }
            } else if (std.mem.eql(u8, func_name, "preg_match_all")) {
                // preg_match_all有3个参数时，第3个是引用参数matches
                if (args.len >= 3) {
                    // 第3个参数需要转换为引用（与preg_match相同逻辑）
                    const matches_arg_idx = positional_args.items[2];
                    const matches_node = self.getNode(matches_arg_idx);

                    // ★F-13b（批次十二）：数组下标 by-ref（$m[0]/$m2['k']）——temp_reg +
                    //   copy-in（读当前元素，不存在 ⇒ null 的 auto-vivify 语义）+
                    //   ref_writebacks（array_base/array_key ⇒ array_set + global_set 写回）。
                    //   旧支只认 .variable ⇒ 数组下标停在 :8196 的 const_null 占位 ⇒ 引用丢失。
                    if (matches_node != null and matches_node.?.tag == .array_access) {
                        const aa = matches_node.?.data.array_access;
                        if (aa.index != null) {
                            const base_node = self.getNode(aa.target);
                            if (base_node != null and base_node.?.tag == .variable) {
                                const base_var = self.getString(base_node.?.data.variable.name);
                                const func = self.current_function orelse return error.NoCurrentFunction;
                                const alloca_type = Type{ .php_value = {} };
                                const type_ptr = try self.allocator.create(Type);
                                type_ptr.* = alloca_type;
                                const ptr_type = Type{ .ptr = type_ptr };
                                const temp_reg = func.newRegister(ptr_type);
                                const alloca_inst = try self.allocator.create(Instruction);
                                alloca_inst.* = .{
                                    .result = temp_reg,
                                    .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                    .location = self.current_location,
                                };
                                try self.entry_allocas.append(self.allocator, alloca_inst);
                                // copy-in：静默读（php_array_get_coalesce——不存在 ⇒ null
                                // 不告警，PHP by-ref auto-vivify 对未定义元素不告警）；
                                // 基座与 :8704 写回同口径（global/__main__ ⇒ global_get；局部 ⇒ load var_reg）。
                                const is_global_wb = self.global_vars.contains(base_var) or
                                    (if (self.current_function) |f2| std.mem.eql(u8, f2.name, "__main__") else false);
                                const base_reg = if (is_global_wb)
                                    try self.emitWithResult(.{ .global_get = .{ .name = base_var, .no_warn = true } }, .php_value)
                                else blk: {
                                    const var_reg = try self.getOrCreateVarRegister(base_var, .php_value);
                                    break :blk try self.emitWithResult(.{ .load = .{ .ptr = var_reg, .type_ = .php_value } }, .php_value);
                                };
                                const key_reg = try self.generateExpression(aa.index.?);
                                const coalesce_args = try self.allocator.alloc(Register, 2);
                                coalesce_args[0] = base_reg;
                                coalesce_args[1] = key_reg;
                                const cur_val = try self.emitWithResult(.{ .call = .{ .func_name = "php_array_get_coalesce", .args = coalesce_args, .return_type = .php_value } }, .php_value);
                                _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = cur_val } }, null);
                                args[2] = temp_reg;
                                try ref_writebacks.append(self.allocator, .{
                                    .var_name = base_var,
                                    .temp_reg = temp_reg,
                                    .array_base = base_var,
                                    .array_key = key_reg,
                                });
                            }
                        }
                    } else if (matches_node != null and matches_node.?.tag == .variable) {
                        const var_name = self.getString(matches_node.?.data.variable.name);

                        // 与 preg_match 相同的逻辑：检查变量是否在局部寄存器中
                        const is_local = self.getVarRegister(var_name) != null;

                        if (!is_local) {
                            // 全局变量或 __main__ 中的变量：创建临时alloca，调用后写回
                            const func = self.current_function orelse return error.NoCurrentFunction;
                            const alloca_type = Type{ .php_value = {} };
                            const type_ptr = try self.allocator.create(Type);
                            type_ptr.* = alloca_type;
                            const ptr_type = Type{ .ptr = type_ptr };
                            const temp_reg = func.newRegister(ptr_type);

                            const alloca_inst = try self.allocator.create(Instruction);
                            alloca_inst.* = .{
                                .result = temp_reg,
                                .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                                .location = self.current_location,
                            };
                            try self.entry_allocas.append(self.allocator, alloca_inst);

                            // ★F-53（R-331）：copy-in 装载调用方当前值（no_warn＝按引用传参对未定义变量
                            // 不告警，缺省得 null 即 PHP 的 auto-vivify）。旧口径置 null ⇒ 编译前失败路径
                            // 「不写即保留」退化成「不写即 null」，预置值全丢。
                            const cur_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                            _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = cur_val } }, null);

                            // 直接使用alloca指针
                            args[2] = temp_reg;

                            // 记录需要写回
                            try ref_writebacks.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg });
                        } else {
                            // 局部变量：获取或创建alloca
                            const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);

                            // 直接使用alloca指针
                            args[2] = var_reg;
                        }
                    }
                }
            } else if (std.mem.eql(u8, func_name, "preg_grep")) {
                // preg_grep($pattern, $array, $flags = 0)
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "preg_quote")) {
                // preg_quote($str, $delimiter = null)
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "explode")) {
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "str_replace") or std.mem.eql(u8, func_name, "str_ireplace")) {
                if (args.len == 3) {
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = args[2];
                    padded[3] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "strtr")) {
                // strtr($str, $from, $to) 或 strtr($str, $replace_pairs)
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "mb_strpos")) {
                // mb_strpos($haystack, $needle, $offset = 0, $encoding = null)
                // php_mb_strpos 签名: (haystack, needle, offset, encoding, allocator)
                // native linker 自动追加 allocator，故填充到 4 个用户参数
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    padded[3] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                } else if (args.len == 3) {
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = args[2];
                    padded[3] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "ucwords")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "str_split") or std.mem.eql(u8, func_name, "mb_str_split")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_int = 1 }, .i64);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "str_pad")) {
                if (args.len == 2) {
                    const sid_space = try self.module.?.internString(" ");
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_string = sid_space }, .php_value);
                    padded[3] = try self.emitWithResult(.{ .const_int = 1 }, .i64);
                    args = padded;
                } else if (args.len == 3) {
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = args[2];
                    padded[3] = try self.emitWithResult(.{ .const_int = 1 }, .i64);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "chunk_split")) {
                if (args.len < 3) {
                    const sid_end = try self.module.?.internString("\r\n");
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_string = try self.module.?.internString("") }, .php_value);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_int = 76 }, .i64);
                    padded[2] = if (args.len >= 3) args[2] else try self.emitWithResult(.{ .const_string = sid_end }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "wordwrap")) {
                if (args.len < 4) {
                    const sid_break = try self.module.?.internString("\n");
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_string = try self.module.?.internString("") }, .php_value);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_int = 75 }, .i64);
                    padded[2] = if (args.len >= 3) args[2] else try self.emitWithResult(.{ .const_string = sid_break }, .php_value);
                    padded[3] = if (args.len >= 4) args[3] else try self.emitWithResult(.{ .const_bool = false }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "nl2br")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_bool = true }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "strip_tags")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "htmlspecialchars") or std.mem.eql(u8, func_name, "htmlentities")) {
                if (args.len < 4) {
                    const sid_utf8 = try self.module.?.internString("UTF-8");
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_string = try self.module.?.internString("") }, .php_value);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    padded[2] = if (args.len >= 3) args[2] else try self.emitWithResult(.{ .const_string = sid_utf8 }, .php_value);
                    padded[3] = if (args.len >= 4) args[3] else try self.emitWithResult(.{ .const_bool = true }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "htmlspecialchars_decode")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "number_format")) {
                if (args.len < 4) {
                    const sid_dot = try self.module.?.internString(".");
                    const sid_comma = try self.module.?.internString(",");
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    padded[2] = if (args.len >= 3) args[2] else try self.emitWithResult(.{ .const_string = sid_dot }, .php_value);
                    padded[3] = if (args.len >= 4) args[3] else try self.emitWithResult(.{ .const_string = sid_comma }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "md5") or std.mem.eql(u8, func_name, "sha1") or std.mem.eql(u8, func_name, "base64_decode")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_bool = false }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "uniqid")) {
                if (args.len < 2) {
                    const sid_empty = try self.module.?.internString("");
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_string = sid_empty }, .php_value);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_bool = false }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "json_decode")) {
                if (args.len == 1) {
                    const padded = try self.allocator.alloc(Register, 2);
                    padded[0] = args[0];
                    padded[1] = try self.emitWithResult(.{ .const_bool = false }, .bool);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "array_walk") or std.mem.eql(u8, func_name, "array_walk_recursive")) {
                // @enhancement AOT超越PHP: 首参数允许数组字面量(php报Fatal Error by-ref)
                if (args.len == 2) {
                    const padded = try self.allocator.alloc(Register, 3);
                    padded[0] = args[0];
                    padded[1] = args[1];
                    padded[2] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
                    args = padded;
                }
            } else if (std.mem.eql(u8, func_name, "array_splice")) {
                // array_splice(array &$array, int $offset, ?int $length = null, mixed $replacement = []): array
                if (args.len < 4) {
                    const padded = try self.allocator.alloc(Register, 4);
                    padded[0] = if (args.len >= 1) args[0] else try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    padded[1] = if (args.len >= 2) args[1] else try self.emitWithResult(.{ .const_int = 0 }, .i64);
                    padded[2] = if (args.len >= 3) args[2] else try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    padded[3] = if (args.len >= 4) args[3] else try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    args = padded;
                }
            }
        }

        // 特殊处理：iterator_to_array 第二个参数可选，默认为true
        if (std.mem.eql(u8, func_name, "iterator_to_array") and args.len == 1) {
            const padded = try self.allocator.alloc(Register, 2);
            padded[0] = args[0];
            padded[1] = try self.emitWithResult(.{ .const_missing = {} }, .php_value);
            args = padded;
        }

        if (indirect_callee) |callee_reg| {
            const call_result = try self.emitWithResult(.{ .call_indirect = .{
                .func_ptr = callee_reg,
                .args = args,
                .return_type = .php_value,
            } }, .php_value);
            // ★Q3：变量调用 by-ref 写回（R3 真值；emitTempVarRef 登记在尾部总循环够不着的早退支）
            try self.emitPlainVarWritebacks(ref_writebacks.items);
            return call_result;
        }

        const result = try self.emitWithResult(.{ .call = .{
            .func_name = func_name,
            .args = args,
            .return_type = .php_value,
        } }, .php_value);

        // ★R-334-b（f164 回归红修复）：排序族 by-ref 契约＝原地排序。nlk 的 AOT-COW-002 克隆
        //   把参数从共享数组分离后，克隆体必须写回来源——简单变量/全局/直接属性由 nlk 写回
        //   （本批恢复，写 arg0 而非 result）；嵌套表达式（$this->prop[$key] / $arr[$key]）
        //   在 IR 层补 array_set/property_set 写回 arg0（运行时该寄存器持的是克隆且已排序的数组）。
        const is_inplace_sort = std.mem.eql(u8, func_name, "usort") or
            std.mem.eql(u8, func_name, "uasort") or
            std.mem.eql(u8, func_name, "uksort") or
            std.mem.eql(u8, func_name, "shuffle") or
            std.mem.eql(u8, func_name, "sort") or
            std.mem.eql(u8, func_name, "rsort") or
            std.mem.eql(u8, func_name, "asort") or
            std.mem.eql(u8, func_name, "arsort") or
            std.mem.eql(u8, func_name, "ksort") or
            std.mem.eql(u8, func_name, "krsort") or
            std.mem.eql(u8, func_name, "natsort") or
            std.mem.eql(u8, func_name, "natcasesort");
        if (is_inplace_sort and positional_args.items.len > 0) {
            const arg0_node = self.getNode(positional_args.items[0]);
            if (arg0_node != null and arg0_node.?.tag == .array_access) {
                const aa = arg0_node.?.data.array_access;
                if (aa.index != null) {
                    const aa_target = self.getNode(aa.target);
                    if (aa_target != null and aa_target.?.tag == .property_access) {
                        // $obj->prop[$key] = arg0（排序后克隆体）
                        const pa = aa_target.?.data.property_access;
                        const prop_name_wb = self.getString(pa.property_name);
                        const obj_reg_wb = try self.generateExpression(pa.target);
                        const prop_arr = try self.emitWithResult(.{ .property_get = .{
                            .object = obj_reg_wb,
                            .property_name = prop_name_wb,
                        } }, .php_value);
                        const key_reg_wb = try self.generateExpression(aa.index.?);
                        _ = try self.emit(.{ .array_set = .{
                            .array = prop_arr,
                            .key = key_reg_wb,
                            .value = args[0],
                        } }, null);
                        _ = try self.emit(.{ .property_set = .{
                            .object = obj_reg_wb,
                            .property_name = prop_name_wb,
                            .value = prop_arr,
                        } }, null);
                        _ = try self.emit(.{ .release = .{ .operand = obj_reg_wb } }, null);
                        _ = try self.emit(.{ .release = .{ .operand = prop_arr } }, null);
                    } else if (aa_target != null and aa_target.?.tag == .variable) {
                        // $arr[$key] = arg0（排序后克隆体）
                        const var_name_wb = self.getString(aa_target.?.data.variable.name);
                        const is_global_wb = self.global_vars.contains(var_name_wb);
                        const is_main_wb = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                        const base_arr = if (is_global_wb or is_main_wb)
                            try self.emitWithResult(.{ .global_get = .{ .name = var_name_wb } }, .php_value)
                        else blk: {
                            const var_reg = try self.getOrCreateVarRegister(var_name_wb, .php_value);
                            break :blk try self.emitWithResult(.{ .load = .{ .ptr = var_reg, .type_ = .php_value } }, .php_value);
                        };
                        const key_reg_wb = try self.generateExpression(aa.index.?);
                        _ = try self.emit(.{ .array_set = .{
                            .array = base_arr,
                            .key = key_reg_wb,
                            .value = args[0],
                        } }, null);
                        if (is_global_wb or is_main_wb) {
                            _ = try self.emit(.{ .global_set = .{ .name = var_name_wb, .value = base_arr } }, null);
                        } else {
                            const var_reg = try self.getOrCreateVarRegister(var_name_wb, base_arr.type_);
                            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = base_arr } }, null);
                        }
                        _ = try self.emit(.{ .release = .{ .operand = base_arr } }, null);
                    }
                }
            } else if (arg0_node != null and arg0_node.?.tag == .variable) {
                // ★R-334-b：global 别名变量（函数内 `global $g`）——其 alloca 是全局表的种子副本，
                //   nlk 的 COW 克隆写回 alloca 后全局表仍持原数组 ⇒ 补 global_set 写回 arg0。
                //   （__main__ 顶层变量走 nlk 的 global_get 写回，不在此列。）
                const var_name_wb = self.getString(arg0_node.?.data.variable.name);
                if (self.global_vars.contains(var_name_wb)) {
                    _ = try self.emit(.{ .global_set = .{ .name = var_name_wb, .value = args[0] } }, null);
                }
            }
        }

        // 引用参数写回
        for (ref_writebacks.items) |wb| {
            // no_deref 仅用于全局变量写回：存储 Ref 而非数组值，
            // 避免 setGlobalVarDirect 对不同指针的数组执行二次 COW。
            // 局部变量写回需存储数组值（byref 修改需传播回调用者）。
            const wb_is_global = blk: {
                const vn = wb.var_name;
                break :blk self.global_vars.contains(vn) or
                    (if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false);
            };
            const new_val = try self.emitWithResult(.{ .load = .{ .ptr = wb.temp_reg, .type_ = .php_value, .no_deref = wb_is_global } }, .php_value);

            // 检查是否是数组元素写回
            if (wb.array_base != null and wb.array_key != null) {
                // 数组元素写回：$arr[$key] = new_val
                const base_var = wb.array_base.?;
                const is_global = self.global_vars.contains(base_var);
                const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;

                // 获取基础数组
                const base_arr = if (is_global or is_main)
                    try self.emitWithResult(.{ .global_get = .{ .name = base_var } }, .php_value)
                else blk: {
                    const var_reg = try self.getOrCreateVarRegister(base_var, .php_value);
                    break :blk try self.emitWithResult(.{ .load = .{ .ptr = var_reg, .type_ = .php_value } }, .php_value);
                };

                // array_set 写回元素
                _ = try self.emit(.{ .array_set = .{
                    .array = base_arr,
                    .key = wb.array_key.?,
                    .value = new_val,
                } }, null);

                // 写回变量（数组是值类型，需要更新变量指向新数组）
                if (is_global or is_main) {
                    _ = try self.emit(.{ .global_set = .{ .name = base_var, .value = base_arr } }, null);
                } else {
                    if (self.getVarRegister(base_var)) |var_reg| {
                        _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = base_arr } }, null);
                    }
                }
            } else if (wb.prop_obj != null and wb.prop_name != null) {
                // 对象属性写回：$obj->prop = new_val
                _ = try self.emit(.{ .property_set = .{
                    .object = wb.prop_obj.?,
                    .property_name = wb.prop_name.?,
                    .value = new_val,
                } }, null);
            } else {
                try self.emitRefWritebackTarget(wb.var_name, new_val);
            }
        }

        return result;
    }

    /// F-146：byref 参数的写回目标。
    /// 局部变量 ⇒ 原地 store 到 alloca（与普通赋值 :5684 同口径）；函数/闭包内未声明的
    /// 非 global 变量 ⇒ 按 PHP 语义建立局部变量；只有 __main__ 或显式 `global` 名才写回全局。
    /// ★Q3-reg（f047/f152/f164 回归修复）：原实现对已持有 alloca 的局部变量走
    ///   `putVarRegister` 纯 SSA 换绑（零指令）——换绑把变量引到新值寄存器，而循环体内
    ///   先前烘焙的读点位仍指旧寄存器 ⇒ 回边后变量被重置回进入循环前的快照
    ///   （闭包内 `$v = $f($v)`：第一次迭代算出的新值在第二次迭代开头丢失）。
    ///   alloca 变量必须原地 store 保住「同一寄存器跨迭代持久」的编译器循环约定；
    ///   引用变量与已换绑为值型的寄存器维持原换绑路径（边界不扩）。
    fn emitRefWritebackTarget(self: *Self, var_name: []const u8, new_val: Register) !void {
        if (self.getVarRegister(var_name)) |var_reg| {
            if (var_reg.type_ == .ptr and !self.isRefVar(var_name)) {
                _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = new_val } }, null);
            } else {
                try self.putVarRegister(var_name, new_val);
            }
            return;
        }
        const is_main = if (self.current_function) |f|
            std.mem.eql(u8, f.name, "__main__")
        else
            true;
        if (!is_main and !self.global_vars.contains(var_name)) {
            const var_reg = try self.getOrCreateVarRegister(var_name, .php_value);
            _ = try self.emit(.{ .store = .{ .ptr = var_reg, .value = new_val } }, null);
            return;
        }
        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = new_val } }, null);
    }

    /// Generate IR for method call
    fn generateMethodCall(self: *Self, node: *const Node) !Register {
        const call_data = node.data.method_call;

        // Generate target object
        const obj_reg = try self.generateExpression(call_data.target);
        const method_name = self.getString(call_data.method_name);

        // 检查是否有 unpacking_expr
        var has_unpacking: bool = false;
        for (call_data.args) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .unpacking_expr) {
                has_unpacking = true;
                break;
            }
        }

        if (has_unpacking) {
            // 使用数组展开方式
            const method_name_reg = try self.emitPropertyNameValue(method_name);

            // ★F-134b（R-328）：PHP 顺序「方法解析先于实参解包」——未定义方法 Error
            // 必须先于解包 TypeError 抛出（门 c254 r12）。
            {
                const precheck_args = try self.allocator.alloc(Register, 3);
                precheck_args[0] = obj_reg;
                precheck_args[1] = method_name_reg;
                precheck_args[2] = try self.emitWithResult(.{ .const_bool = false }, .bool);
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_method_call_precheck",
                    .args = precheck_args,
                    .return_type = .php_value,
                } }, null);
            }

            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);

            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 2);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    _ = try self.emit(.{ .call = .{
                        .func_name = "php_args_append_spread",
                        .args = spread_args,
                        .return_type = .php_value,
                    } }, null);
                    continue;
                }

                const expr_idx = if (arg_node.tag == .named_arg) arg_node.data.named_arg.value else arg_idx;
                const val_reg = try self.generateExpression(expr_idx);
                // ★批次十八②：方法调用展开/命名实参必须以字符串键入包（与函数面 :7542 同口径）——
                //   原 array_push 丢键 ⇒ 命名退化为位置错填。键名剥 `$` 前缀。
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                } else {
                    _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
                }
            }

            const call_args = try self.allocator.alloc(Register, 3);
            call_args[0] = obj_reg;
            call_args[1] = method_name_reg;
            call_args[2] = args_arr;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_args_array",
                .args = call_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // 普通方法调用（无 unpacking）
        // 检查是否有命名参数
        var has_named: bool = false;
        for (call_data.args) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .named_arg) {
                has_named = true;
                break;
            }
        }

        if (has_named) {
            // 需要对命名参数进行重排序
            // 收集位置参数和命名参数
            var positional_args = std.ArrayListUnmanaged(Node.Index).empty;
            defer positional_args.deinit(self.allocator);
            var named_args = std.StringHashMapUnmanaged(Node.Index){};
            defer named_args.deinit(self.allocator);

            for (call_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .named_arg) {
                    const arg_name = self.getString(arg_node.data.named_arg.name);
                    try named_args.put(self.allocator, arg_name, arg_node.data.named_arg.value);
                } else {
                    try positional_args.append(self.allocator, arg_idx);
                }
            }

            // 生成参数数组，让运行时处理命名参数
            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(call_data.args.len) } }, .php_array);

            // 首先添加位置参数
            for (positional_args.items) |arg_idx| {
                const val_reg = try self.generateExpression(arg_idx);
                _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
            }

            // 添加命名参数作为关联数组元素
            var named_it = named_args.iterator();
            while (named_it.next()) |entry| {
                const val_reg = try self.generateExpression(entry.value_ptr.*);
                const key_id = try self.module.?.internString(entry.key_ptr.*);
                const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
            }

            const method_name_reg = try self.emitPropertyNameValue(method_name);
            const call_args = try self.allocator.alloc(Register, 3);
            call_args[0] = obj_reg;
            call_args[1] = method_name_reg;
            call_args[2] = args_arr;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_named_args",
                .args = call_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // 查找方法的引用参数信息
        const ref_params = blk: {
            if (self.current_class) |cls| {
                const full_name = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ cls, method_name });
                defer self.allocator.free(full_name);
                if (self.module) |mod| {
                    if (mod.findFunction(full_name)) |func| {
                        break :blk func.ref_params.items;
                    }
                }
                if (self.function_ref_params.get(full_name)) |rp| {
                    break :blk rp;
                }
            }
            if (self.module) |mod| {
                for (mod.functions.items) |f| {
                    if (std.mem.endsWith(u8, f.name, method_name) and
                        f.name.len > method_name.len + 2 and
                        f.name[f.name.len - method_name.len - 2] == ':' and
                        f.name[f.name.len - method_name.len - 1] == ':')
                    {
                        if (f.ref_params.items.len > 0) {
                            break :blk f.ref_params.items;
                        }
                    }
                }
            }
            break :blk &[_]u32{};
        };

        // 引用参数写回信息
        const RefWb = struct { var_name: []const u8, temp_reg: ?u32 = null };
        var ref_wbs: std.ArrayListUnmanaged(RefWb) = .empty;
        defer ref_wbs.deinit(self.allocator);

        const args = try self.allocator.alloc(Register, call_data.args.len);
        for (call_data.args, 0..) |arg_idx, i| {
            // 方法的 ref_params 索引包含 $this（索引 0），用户参数从索引 1 开始
            const param_idx = i + 1;
            var is_ref = false;
            for (ref_params) |ref_idx| {
                if (ref_idx == param_idx) {
                    is_ref = true;
                    break;
                }
            }

            if (is_ref) {
                const expr_node = self.getNode(arg_idx);
                if (expr_node != null and expr_node.?.tag == .variable) {
                    const var_name = self.getString(expr_node.?.data.variable.name);
                    // 引用参数本身：直接透传
                    if (self.reference_params.contains(var_name)) {
                        if (self.getVarRegister(var_name)) |var_reg| {
                            args[i] = var_reg;
                            continue;
                        }
                    }
                    // 局部变量：make_ref
                    if (self.getVarRegister(var_name)) |var_reg| {
                        const r = try self.emitWithResult(.{ .make_ref = .{ .ptr = var_reg } }, .php_value);
                        args[i] = r;
                        continue;
                    }
                    // 全局变量或 __main__ 中的变量：创建临时 alloca
                    const is_global = self.global_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                    if (is_global or is_main) {
                        const func = self.current_function orelse return error.NoCurrentFunction;
                        const alloca_type = Type.php_value;
                        const type_ptr = try self.allocator.create(Type);
                        type_ptr.* = alloca_type;
                        const ptr_type = Type{ .ptr = type_ptr };
                        const temp_reg = func.newRegister(ptr_type);
                        const alloca_inst = try self.allocator.create(Instruction);
                        alloca_inst.* = .{
                            .result = temp_reg,
                            .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                            .location = self.current_location,
                        };
                        try self.entry_allocas.append(self.allocator, alloca_inst);
                        // F-146-c：按引用传参不告警 ⇒ 静默读全局
                        const current_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                        _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = current_val } }, null);
                        const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                        args[i] = ref_reg;
                        // 记录写回（方法调用后执行）
                        try ref_wbs.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg.id });
                        continue;
                    }

                    // 函数/闭包内未声明变量：以引用传参在 PHP 中创建局部变量（null 起始，不读全局）
                    {
                        const func = self.current_function orelse return error.NoCurrentFunction;
                        const alloca_type = Type.php_value;
                        const type_ptr = try self.allocator.create(Type);
                        type_ptr.* = alloca_type;
                        const ptr_type = Type{ .ptr = type_ptr };
                        const temp_reg = func.newRegister(ptr_type);
                        const alloca_inst = try self.allocator.create(Instruction);
                        alloca_inst.* = .{
                            .result = temp_reg,
                            .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                            .location = self.current_location,
                        };
                        try self.entry_allocas.append(self.allocator, alloca_inst);
                        const null_val = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                        _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = null_val } }, null);
                        const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                        args[i] = ref_reg;
                        try ref_wbs.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg.id });
                        continue;
                    }
                }
            }

            args[i] = try self.generateExpression(arg_idx);
        }

        const call_result = try self.emitWithResult(.{ .method_call = .{
            .object = obj_reg,
            .method_name = method_name,
            .args = args,
        } }, .php_value);

        // 引用参数写回（方法调用后）
        for (ref_wbs.items) |wb| {
            if (wb.temp_reg) |tr| {
                const new_val = try self.emitWithResult(.{ .load = .{ .ptr = .{ .id = tr, .type_ = .php_value }, .type_ = .php_value } }, .php_value);
                try self.emitRefWritebackTarget(wb.var_name, new_val);
            }
        }

        return call_result;
    }

    /// ★批次十八②：实参是否含命名/展开（方法/静态多路共用判定）
    fn argsContainNamedOrUnpacking(self: *Self, arg_nodes: []const Node.Index) bool {
        for (arg_nodes) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .named_arg or arg_node.tag == .unpacking_expr) return true;
        }
        return false;
    }

    /// ★批次十八②：静态调用（含动态类名 `$var::m()`/`($expr)::m()`）的命名/展开实参数组通道——
    ///   位置 push、命名保键 array_set、展开经 php_args_append_spread（保字符串键），
    ///   末尾 php_call_static_args_array 分流（纯位置→既有切片通道；含键→ClassMethod 绑定；
    ///   魔术 __callStatic→原始关联包）。此前该面对 named_arg/unpacking_expr 节点直接
    ///   generateExpression ⇒ 实参变 null（深层缺口），按真值钉死后补全。
    fn emitStaticCallArrayRoute(self: *Self, class_val_reg: Register, method_name_reg: Register, arg_nodes: []const Node.Index) !Register {
        const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(arg_nodes.len) } }, .php_array);
        for (arg_nodes) |arg_idx| {
            const arg_node = self.getNode(arg_idx) orelse continue;
            if (arg_node.tag == .unpacking_expr) {
                const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                const spread_args = try self.allocator.alloc(Register, 2);
                spread_args[0] = args_arr;
                spread_args[1] = spread_reg;
                _ = try self.emit(.{ .call = .{ .func_name = "php_args_append_spread", .args = spread_args, .return_type = .php_value } }, null);
                continue;
            }
            if (arg_node.tag == .named_arg) {
                const raw_name = self.getString(arg_node.data.named_arg.name);
                const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                const key_id = try self.module.?.internString(arg_name);
                const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                const val_reg = try self.generateExpression(arg_node.data.named_arg.value);
                _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                continue;
            }
            const val_reg = try self.generateExpression(arg_idx);
            _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
        }
        const sc_args = try self.allocator.alloc(Register, 3);
        sc_args[0] = class_val_reg;
        sc_args[1] = method_name_reg;
        sc_args[2] = args_arr;
        return self.emitWithResult(.{ .call = .{
            .func_name = "php_call_static_args_array",
            .args = sc_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    fn generateStaticMethodCall(self: *Self, node: *const Node) !Register {
        const call_data = node.data.static_method_call;
        const short_class_name = self.getString(call_data.class_name);
        const method_name = self.getString(call_data.method_name);

        // ✅ 特殊处理: Closure::fromCallable
        if (std.mem.eql(u8, short_class_name, "Closure") and std.mem.eql(u8, method_name, "fromCallable") and call_data.args.len == 1) {
            const arg_node = self.getNode(call_data.args[0]) orelse {
                return self.emitWithResult(.{ .const_null = {} }, .php_value);
            };
            // For literal strings (function names), emit as const_string
            if (arg_node.tag == .literal_string) {
                const callable_name = self.getString(arg_node.data.literal_string.value);
                const sid = try self.module.?.internString(callable_name);
                return self.emitWithResult(.{ .const_string = sid }, .php_string);
            }
            // For all other expressions (closures, variables, etc.),
            // generate the expression directly — the runtime's
            // Closure::fromCallable returns closures as-is
            return self.generateExpression(call_data.args[0]);
        }

        // ✅ 特殊处理: Closure::bind($closure, $newThis[, $scope])
        if (std.mem.eql(u8, short_class_name, "Closure") and std.mem.eql(u8, method_name, "bind") and call_data.args.len >= 2) {
            const closure_reg = try self.generateExpression(call_data.args[0]);
            const new_this_reg = try self.generateExpression(call_data.args[1]);
            const scope_reg = if (call_data.args.len >= 3)
                try self.generateExpression(call_data.args[2])
            else
                try self.emitWithResult(.{ .const_null = {} }, .php_value);
            const bind_args = try self.allocator.alloc(Register, 3);
            bind_args[0] = closure_reg;
            bind_args[1] = new_this_reg;
            bind_args[2] = scope_reg;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_closure_bind",
                .args = bind_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // ✅ 解析类名（处理命名空间、别名）
        var class_name = try self.resolveClassName(short_class_name);
        // static:: → 保留，运行时通过 getCurrentCalledClass() 解析（LSB）
        if (std.mem.eql(u8, short_class_name, "static")) {
            class_name = "static";
        }

        // 动态类名：$var::method() — 读取变量值，使用 php_call_static_dynamic
        if (short_class_name.len > 0 and short_class_name[0] == '$') {
            const class_val_reg = if (self.getVarRegister(short_class_name)) |ptr_reg|
                try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value)
            else
                try self.emitWithResult(.{ .global_get = .{ .name = short_class_name } }, .php_value);
            const method_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(method_name) }, .php_string);
            // ★批次十八②：命名/展开 ⇒ 数组通道（实参保键/展开保序）
            if (self.argsContainNamedOrUnpacking(call_data.args)) {
                return self.emitStaticCallArrayRoute(class_val_reg, method_name_reg, call_data.args);
            }
            const dyn_args = try self.allocator.alloc(Register, call_data.args.len + 2);
            dyn_args[0] = class_val_reg;
            dyn_args[1] = method_name_reg;
            for (call_data.args, 0..) |arg_idx, i| {
                dyn_args[i + 2] = try self.generateExpression(arg_idx);
            }
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_call_static_dynamic",
                .args = dyn_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // ★批次十八②：编译期类名的命名/展开实参 ⇒ 数组通道（不经 .static_method_call 直调）
        if (self.argsContainNamedOrUnpacking(call_data.args)) {
            const class_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(class_name) }, .php_string);
            const method_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(method_name) }, .php_string);
            return self.emitStaticCallArrayRoute(class_name_reg, method_name_reg, call_data.args);
        }

        // 查找静态方法的引用参数信息（与 generateMethodCall 逻辑一致）
        const ref_params = blk: {
            // 先精确匹配 ClassName::methodName
            const full_name = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ class_name, method_name });
            defer self.allocator.free(full_name);
            if (self.module) |mod| {
                if (mod.findFunction(full_name)) |func| {
                    break :blk func.ref_params.items;
                }
            }
            if (self.function_ref_params.get(full_name)) |rp| {
                break :blk rp;
            }
            // 回退：搜索所有 module 函数中以 ::methodName 结尾的（处理 trait/父类继承）
            if (self.module) |mod| {
                for (mod.functions.items) |f| {
                    if (std.mem.endsWith(u8, f.name, method_name) and
                        f.name.len > method_name.len + 2 and
                        f.name[f.name.len - method_name.len - 2] == ':' and
                        f.name[f.name.len - method_name.len - 1] == ':')
                    {
                        if (f.ref_params.items.len > 0) {
                            break :blk f.ref_params.items;
                        }
                    }
                }
            }
            break :blk &[_]u32{};
        };

        // 引用参数写回信息
        const RefWb = struct { var_name: []const u8, temp_reg: ?u32 = null };
        var ref_wbs: std.ArrayListUnmanaged(RefWb) = .empty;
        defer ref_wbs.deinit(self.allocator);

        // Generate arguments（含引用参数处理）
        const args = try self.allocator.alloc(Register, call_data.args.len);
        for (call_data.args, 0..) |arg_idx, i| {
            // 静态方法无 $this，用户参数从索引 0 开始
            const param_idx = i;
            var is_ref = false;
            for (ref_params) |ref_idx| {
                if (ref_idx == param_idx) {
                    is_ref = true;
                    break;
                }
            }

            if (is_ref) {
                const expr_node = self.getNode(arg_idx);
                if (expr_node != null and expr_node.?.tag == .variable) {
                    const var_name = self.getString(expr_node.?.data.variable.name);
                    // 引用参数本身：直接透传
                    if (self.reference_params.contains(var_name)) {
                        if (self.getVarRegister(var_name)) |var_reg| {
                            args[i] = var_reg;
                            continue;
                        }
                    }
                    // 局部变量：make_ref
                    if (self.getVarRegister(var_name)) |var_reg| {
                        const r = try self.emitWithResult(.{ .make_ref = .{ .ptr = var_reg } }, .php_value);
                        args[i] = r;
                        continue;
                    }
                    // 全局变量或 __main__ 中的变量：创建临时 alloca
                    const is_global = self.global_vars.contains(var_name);
                    const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                    if (is_global or is_main) {
                        const func = self.current_function orelse return error.NoCurrentFunction;
                        const alloca_type = Type.php_value;
                        const type_ptr = try self.allocator.create(Type);
                        type_ptr.* = alloca_type;
                        const ptr_type = Type{ .ptr = type_ptr };
                        const temp_reg = func.newRegister(ptr_type);
                        const alloca_inst = try self.allocator.create(Instruction);
                        alloca_inst.* = .{
                            .result = temp_reg,
                            .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                            .location = self.current_location,
                        };
                        try self.entry_allocas.append(self.allocator, alloca_inst);
                        // F-146-c：按引用传参不告警 ⇒ 静默读全局
                        const current_val = try self.emitWithResult(.{ .global_get = .{ .name = var_name, .no_warn = true } }, .php_value);
                        _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = current_val } }, null);
                        const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                        args[i] = ref_reg;
                        // 记录写回（静态方法调用后执行）
                        try ref_wbs.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg.id });
                        continue;
                    }

                    // 函数/闭包内未声明变量：以引用传参在 PHP 中创建局部变量（null 起始，不读全局）
                    {
                        const func = self.current_function orelse return error.NoCurrentFunction;
                        const alloca_type = Type.php_value;
                        const type_ptr = try self.allocator.create(Type);
                        type_ptr.* = alloca_type;
                        const ptr_type = Type{ .ptr = type_ptr };
                        const temp_reg = func.newRegister(ptr_type);
                        const alloca_inst = try self.allocator.create(Instruction);
                        alloca_inst.* = .{
                            .result = temp_reg,
                            .op = .{ .alloca = .{ .type_ = alloca_type, .count = 1, .no_optimize = true } },
                            .location = self.current_location,
                        };
                        try self.entry_allocas.append(self.allocator, alloca_inst);
                        const null_val = try self.emitWithResult(.{ .const_null = {} }, .php_value);
                        _ = try self.emit(.{ .store = .{ .ptr = temp_reg, .value = null_val } }, null);
                        const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = temp_reg } }, .php_value);
                        args[i] = ref_reg;
                        try ref_wbs.append(self.allocator, .{ .var_name = var_name, .temp_reg = temp_reg.id });
                        continue;
                    }
                }
            }

            args[i] = try self.generateExpression(arg_idx);
        }

        const call_result = try self.emitWithResult(.{ .static_method_call = .{
            .class_name = class_name,
            .method_name = method_name,
            .args = args,
        } }, .php_value);

        // 引用参数写回（静态方法调用后）
        for (ref_wbs.items) |wb| {
            if (wb.temp_reg) |tr| {
                const new_val = try self.emitWithResult(.{ .load = .{ .ptr = .{ .id = tr, .type_ = .php_value }, .type_ = .php_value } }, .php_value);
                try self.emitRefWritebackTarget(wb.var_name, new_val);
            }
        }

        return call_result;
    }

    /// ★R-339（§264 数组元素引用）：`[&$src]` / `['k' => &$src]` 的 `&` 源 Ref 化。
    ///   源形态口径与 generateRefAssignment 源侧（:5346+）逐条对齐：
    ///   局部变量 ⇒ make_ref(alloca)；main/全局变量 ⇒ php_global_make_ref（名级绑定表
    ///   挂不进元素槽，全局槽直接 Ref 化）；已 Ref 变量 ⇒ load 复用 cell；数组元素源
    ///   ⇒ php_array_get_ref；其余源（`&f()` 等）⇒ null 回退普通值存储（PHP 对该形
    ///   fatal「Cannot use temporary expression in write context」，罕见，按值登记）。
    fn emitAmpersandElemRef(self: *Self, src_idx: Node.Index) !?Register {
        const src_node = self.getNode(src_idx) orelse return null;
        switch (src_node.tag) {
            .variable => {
                const src_name = self.getString(src_node.data.variable.name);
                if (std.mem.eql(u8, src_name, "this")) return null;
                const is_main = if (self.current_function) |func| std.mem.eql(u8, func.name, "__main__") else false;
                if (self.isRefVar(src_name)) {
                    if (self.lookupVarRegister(src_name)) |ptr_reg| {
                        return try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
                    }
                }
                if (is_main or self.global_vars.contains(src_name) or (self.isRefVar(src_name) and self.lookupVarRegister(src_name) == null)) {
                    const name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(src_name) }, .php_value);
                    const gr_args = try self.allocator.alloc(Register, 1);
                    gr_args[0] = name_reg;
                    return try self.emitWithResult(.{ .call = .{
                        .func_name = "php_global_make_ref",
                        .args = gr_args,
                        .return_type = .php_value,
                    } }, .php_value);
                }
                const src_reg = try self.getOrCreateVarRegister(src_name, .php_value);
                return try self.emitWithResult(.{ .make_ref = .{ .ptr = src_reg } }, .php_value);
            },
            .array_access => {
                const arr_reg = try self.generateExpression(src_node.data.array_access.target);
                const key_reg = if (src_node.data.array_access.index) |key_idx|
                    try self.generateExpression(key_idx)
                else
                    try self.emitWithResult(.{ .const_null = {} }, .php_value);
                const ref_args = try self.allocator.alloc(Register, 2);
                ref_args[0] = arr_reg;
                ref_args[1] = key_reg;
                return try self.emitWithResult(.{ .call = .{
                    .func_name = "php_array_get_ref",
                    .args = ref_args,
                    .return_type = .php_value,
                } }, .php_value);
            },
            else => return null,
        }
    }

    /// 元素节点是否为 `&$src` 形（parser：parseUnary 把 `&` 包成 unary_expr{ampersand}）
    fn ampersandSrcOf(_: *Self, elem_node: *const Node) ?Node.Index {
        if (elem_node.tag != .unary_expr) return null;
        const u = elem_node.data.unary_expr;
        if (u.op != .ampersand) return null;
        return u.expr;
    }

    /// Generate IR for array initialization
    fn generateArrayInit(self: *Self, node: *const Node) !Register {
        const array_data = node.data.array_init;

        // Create new array
        const capacity: u32 = @intCast(array_data.elements.len);
        const arr_reg = try self.emitWithResult(.{ .array_new = .{ .capacity = capacity } }, .php_array);

        // Add elements
        for (array_data.elements) |elem_idx| {
            const elem_node = self.getNode(elem_idx) orelse continue;

            if (elem_node.tag == .unpacking_expr) {
                // Spread operator: [...$arr]
                const spread_arr_reg = try self.generateExpression(elem_node.data.unpacking_expr.expr);
                const args = try self.allocator.alloc(Register, 2);
                args[0] = arr_reg;
                args[1] = spread_arr_reg;
                _ = try self.emit(.{ .call = .{
                    .func_name = "php_array_merge_into",
                    .args = args,
                    .return_type = .php_value,
                } }, null);
            } else if (elem_node.tag == .array_pair) {
                // Key-value pair
                const key_reg = try self.generateExpression(elem_node.data.array_pair.key);
                const val_node = self.getNode(elem_node.data.array_pair.value);
                // ★R-339：['k' => &$src] 保 Ref 存储（普通 array_set 存值前解引用会丢链）
                if (val_node != null and self.ampersandSrcOf(val_node.?) != null) {
                    if (try self.emitAmpersandElemRef(self.ampersandSrcOf(val_node.?).?)) |ref_reg| {
                        const ks_args = try self.allocator.alloc(Register, 3);
                        ks_args[0] = arr_reg;
                        ks_args[1] = key_reg;
                        ks_args[2] = ref_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_array_set_keep_ref",
                            .args = ks_args,
                            .return_type = .php_value,
                        } }, null);
                        continue;
                    }
                }
                const val_reg = try self.generateExpression(elem_node.data.array_pair.value);
                _ = try self.emit(.{ .array_set = .{
                    .array = arr_reg,
                    .key = key_reg,
                    .value = val_reg,
                } }, null);
            } else {
                // ★R-339：[&$src] 保 Ref 推送
                if (self.ampersandSrcOf(elem_node)) |src_idx| {
                    if (try self.emitAmpersandElemRef(src_idx)) |ref_reg| {
                        const kp_args = try self.allocator.alloc(Register, 2);
                        kp_args[0] = arr_reg;
                        kp_args[1] = ref_reg;
                        _ = try self.emit(.{ .call = .{
                            .func_name = "php_array_push_keep_ref",
                            .args = kp_args,
                            .return_type = .php_value,
                        } }, null);
                        continue;
                    }
                }
                // Value only - push to array
                const val_reg = try self.generateExpression(elem_idx);
                _ = try self.emit(.{ .array_push = .{
                    .array = arr_reg,
                    .value = val_reg,
                } }, null);
            }
        }

        return arr_reg;
    }

    /// Generate IR for array access
    fn generateArrayAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.array_access;

        // ★告警语义：`$GLOBALS[k]` 读走全局表直读（缺失 ⇒ PHP「Undefined global variable $k」，
        //   而非快照数组的「Undefined array key」）；isset/coalesce 走独立静默路径，不受影响。
        if (access_data.index) |idx| {
            if (self.getNode(access_data.target)) |base_node| {
                if (base_node.tag == .variable) {
                    const base_name = self.getString(base_node.data.variable.name);
                    if (std.mem.eql(u8, base_name, "$GLOBALS")) {
                        const key_reg = try self.generateExpression(idx);
                        return self.emitWithResult(.{ .global_get_dynamic = .{
                            .name_reg = key_reg,
                            .via_globals = true,
                        } }, .php_value);
                    }
                }
            }
        }

        const arr_reg = try self.generateExpression(access_data.target);

        if (access_data.index) |idx| {
            const key_reg = try self.generateExpression(idx);
            return self.emitWithResult(.{ .array_get = .{
                .array = arr_reg,
                .key = key_reg,
            } }, .php_value);
        }

        // No index - return array itself (for $arr[] = value)
        return arr_reg;
    }

    /// Generate IR for anonymous class
    fn generateAnonymousClass(self: *Self, node: *const Node) !Register {
        const anon_data = node.data.anonymous_class;

        // 生成唯一类名
        const anon_class_name_temp = try std.fmt.allocPrint(self.allocator, "anonymous_class_{d}", .{self.module.?.next_anon_class_id});
        defer self.allocator.free(anon_class_name_temp);
        self.module.?.next_anon_class_id += 1;

        // Intern字符串以确保生命周期
        const anon_class_name_sid = try self.module.?.internString(anon_class_name_temp);
        const anon_class_name = self.module.?.getString(anon_class_name_sid) orelse return error.StringNotFound;

        // 收集成员元数据
        var methods = std.ArrayListUnmanaged(TypeDef.Method).empty;
        var properties = std.ArrayListUnmanaged(TypeDef.Property).empty;

        // 解析父类名称
        const parent_name: ?[]const u8 = if (anon_data.extends) |ext_idx| blk: {
            const ext_node = self.getNode(ext_idx) orelse break :blk null;
            const parent_short = switch (ext_node.tag) {
                .named_type => self.getString(ext_node.data.named_type.name),
                .variable => self.getString(ext_node.data.variable.name),
                else => break :blk null,
            };
            break :blk try self.resolveClassName(parent_short);
        } else null;

        // 解析接口名称
        var iface_list = std.ArrayListUnmanaged([]const u8).empty;
        defer iface_list.deinit(self.allocator);
        for (anon_data.implements) |impl_idx| {
            const impl_node = self.getNode(impl_idx) orelse continue;
            const iname: ?[]const u8 = switch (impl_node.tag) {
                .named_type => self.getString(impl_node.data.named_type.name),
                .variable => self.getString(impl_node.data.variable.name),
                else => null,
            };
            if (iname) |name| {
                try iface_list.append(self.allocator, try self.resolveClassName(name));
            }
        }
        const interfaces_slice = try iface_list.toOwnedSlice(self.allocator);

        // 创建类型定义
        const type_def = try self.allocator.create(TypeDef);
        type_def.* = .{
            .name = anon_class_name,
            .kind = .class,
            .parent = parent_name,
            .interfaces = interfaces_slice,
            .traits = &.{},
            .trait_adaptations = &.{},
            .properties = &.{},
            .methods = &.{},
            .constants = &.{},
            .location = self.current_location,
        };

        // 注册类
        if (self.module) |module| {
            try module.addTypeDef(type_def);
        }
        try self.symbol_table.defineClass(anon_class_name, type_def.parent, interfaces_slice, self.current_location);

        // 进入类作用域，设置 current_class 使 parent:: 可用
        const prev_class = self.current_class;
        self.current_class = anon_class_name;
        _ = try self.symbol_table.enterScope(.class, anon_class_name);
        defer {
            self.symbol_table.leaveScope();
            self.current_class = prev_class;
        }

        // 处理成员：收集元数据并生成IR
        for (anon_data.members) |member_idx| {
            const member = self.getNode(member_idx) orelse continue;
            switch (member.tag) {
                .method_decl => {
                    try methods.append(self.allocator, try self.getMethodMeta(member, anon_class_name));
                    try self.generateMethodDecl(member, anon_class_name);
                },
                .property_decl => {
                    const prop_data = member.data.property_decl;
                    const prop_name = self.getString(prop_data.name);
                    const prop_type = if (prop_data.type) |t| try self.resolveTypeNode(t) else .php_value;
                    const default_inst = if (prop_data.default_value) |dv| try self.tryMakeConstInstruction(dv) else null;
                    const visibility: TypeDef.Visibility = if (prop_data.modifiers.is_private)
                        .private
                    else if (prop_data.modifiers.is_protected)
                        .protected
                    else
                        .public;
                    var ac_type_name: ?[]const u8 = null;
                    var ac_type_nullable: bool = false;
                    var prop_default_func: ?[]const u8 = null;
                    if (prop_data.default_value) |dv| {
                        if (default_inst == null) prop_default_func = try self.generatePropertyDefaultFunc(dv, anon_class_name);
                    }
                    if (prop_data.type) |type_idx| {
                        const tsi = self.resolveTypeNodeToString(type_idx);
                        if (tsi.name.len > 0) {
                            ac_type_name = tsi.name;
                            ac_type_nullable = tsi.nullable;
                        }
                    }
                    try properties.append(self.allocator, .{
                        .name = prop_name,
                        .type_ = prop_type,
                        .default_value = default_inst,
                        .default_func = prop_default_func,
                        .is_static = prop_data.modifiers.is_static,
                        .visibility = visibility,
                        .type_name = ac_type_name,
                        .type_nullable = ac_type_nullable,
                        .has_default = prop_data.default_value != null,
                        .is_readonly = prop_data.modifiers.is_readonly,
                    });
                    try self.generatePropertyDecl(member, anon_class_name);
                },
                else => {},
            }
        }

        // 更新TypeDef的方法和属性
        type_def.methods = try methods.toOwnedSlice(self.allocator);
        type_def.properties = try properties.toOwnedSlice(self.allocator);

        // 生成构造函数参数
        var ctor_args = std.ArrayListUnmanaged(Register).empty;
        defer ctor_args.deinit(self.allocator);

        // ★批次十九②：匿名类命名/展开实参 ⇒ 同一运行时绑定通道（类名编译期已定）
        // ★R-344a：三阶段——裸分配（类名编译期已定）先于建组与实参求值
        if (self.argsContainNamedOrUnpacking(anon_data.args)) {
            const class_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(anon_class_name) }, .php_value);
            const anon_alloc_args = try self.allocator.dupe(Register, &.{class_reg});
            const obj_reg = try self.emitWithResult(.{ .call = .{
                .func_name = "php_object_alloc_dynamic",
                .args = anon_alloc_args,
                .return_type = .php_value,
            } }, .{ .php_object = anon_class_name });
            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(anon_data.args.len) } }, .php_array);
            for (anon_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 2);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    _ = try self.emit(.{ .call = .{ .func_name = "php_args_append_spread", .args = spread_args, .return_type = .php_value } }, null);
                    continue;
                }
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    const val_reg = try self.generateExpression(arg_node.data.named_arg.value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                    continue;
                }
                const val_reg = try self.generateExpression(arg_idx);
                _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
            }
            const na_args = try self.allocator.alloc(Register, 2);
            na_args[0] = obj_reg;
            na_args[1] = args_arr;
            _ = try self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_ctor_named",
                .args = na_args,
                .return_type = .php_value,
            } }, .php_value);
            return obj_reg;
        }

        // ★R-344a（§269.6）：匿名类同三阶段——裸分配先于实参求值
        const obj_reg = try self.emitWithResult(.{ .new_alloc = .{ .class_name = anon_class_name } }, .{ .php_object = anon_class_name });
        for (anon_data.args) |arg_idx| {
            const arg_reg = try self.generateExpression(arg_idx);
            try ctor_args.append(self.allocator, arg_reg);
        }
        const args_slice = try self.allocator.dupe(Register, ctor_args.items);
        _ = try self.emit(.{ .ctor_call = .{ .object = obj_reg, .args = args_slice } }, null);
        return obj_reg;
    }

    /// Generate IR for object instantiation
    fn generateObjectInstantiation(self: *Self, node: *const Node) !Register {
        const inst_data = node.data.object_instantiation;

        // Get class name
        const class_node = self.getNode(inst_data.class_name) orelse {
            return self.emitWithResult(.const_null, .php_value);
        };

        var class_name: []const u8 = "";
        var is_dynamic_class = false;
        if (class_node.tag == .named_type) {
            class_name = self.getString(class_node.data.named_type.name);
        } else if (class_node.tag == .variable) {
            // 动态类名: new $className()
            // 只有变量名以 $ 开头才是真正的动态类名
            // 完全限定名 \Test\Namespace\MyClass 也被 Parser 解析为 variable 节点，但无 $ 前缀
            const var_name = self.getString(class_node.data.variable.name);
            if (var_name.len > 0 and var_name[0] == '$') {
                is_dynamic_class = true;
            }
            class_name = var_name;
        } else if (class_node.tag == .self_expr) {
            // new self() — 解析为当前类名
            if (self.current_class) |cls| {
                class_name = cls;
            } else {
                class_name = self.getString(class_node.data.variable.name);
            }
        } else if (class_node.tag == .parent_expr) {
            // new parent() — 解析为父类名
            if (self.current_class) |cls| {
                if (self.module) |module| {
                    var found_parent: ?[]const u8 = null;
                    for (module.types.items) |type_def| {
                        if (std.mem.eql(u8, type_def.name, cls)) {
                            if (type_def.parent) |parent_name| {
                                found_parent = parent_name;
                            }
                            break;
                        }
                    }
                    if (found_parent) |p| {
                        class_name = p;
                    } else {
                        class_name = self.getString(class_node.data.variable.name);
                    }
                } else {
                    class_name = self.getString(class_node.data.variable.name);
                }
            } else {
                class_name = self.getString(class_node.data.variable.name);
            }
        } else if (class_node.tag == .static_expr) {
            // new static() — 运行时延迟静态绑定
            // 使用 php_get_called_class_name() 获取运行时类名，然后动态创建对象
            is_dynamic_class = true;
            class_name = "static";
        }

        // ★批次十九②：命名/展开实参 ⇒ 统一运行时绑定通道（php_new_object_named：
        //   继承构造器沿父链解析、变参收命名、overwrites/Unknown 两 Error 与函数面同口径——
        //   原编译期 skip-消耗块绑错继承构造器槽位、静默丢变参命名、漏报两 Error，已拆除）。
        // ★R-344a（§269.6）：三阶段拆分——先解析类名并**裸分配**（实例化性检查+对象 id 烧掉，
        //   先于一切实参求值），再建实参数组，最后绑定构造。
        if (self.argsContainNamedOrUnpacking(inst_data.args)) {
            // 类名通道：动态（$var / static / 表达式）求值；静态名 ⇒ 常量串
            const class_reg = if (is_dynamic_class and class_node.tag == .static_expr)
                try self.emitWithResult(.{ .call = .{
                    .func_name = "php_get_called_class_name",
                    .args = &.{},
                    .return_type = .php_value,
                } }, .php_value)
            else if (is_dynamic_class or class_name.len == 0)
                try self.generateExpression(inst_data.class_name)
            else
                try self.emitWithResult(.{ .const_string = try self.module.?.internString(class_name) }, .php_value);
            const obj_result_type = if (is_dynamic_class or class_name.len == 0) Type.php_value else Type{ .php_object = class_name };
            const alloc_args = try self.allocator.dupe(Register, &.{class_reg});
            const obj_reg = try self.emitWithResult(.{ .call = .{
                .func_name = "php_object_alloc_dynamic",
                .args = alloc_args,
                .return_type = .php_value,
            } }, obj_result_type);
            const args_arr = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(inst_data.args.len) } }, .php_array);
            for (inst_data.args) |arg_idx| {
                const arg_node = self.getNode(arg_idx) orelse continue;
                if (arg_node.tag == .unpacking_expr) {
                    const spread_reg = try self.generateExpression(arg_node.data.unpacking_expr.expr);
                    const spread_args = try self.allocator.alloc(Register, 2);
                    spread_args[0] = args_arr;
                    spread_args[1] = spread_reg;
                    _ = try self.emit(.{ .call = .{ .func_name = "php_args_append_spread", .args = spread_args, .return_type = .php_value } }, null);
                    continue;
                }
                if (arg_node.tag == .named_arg) {
                    const raw_name = self.getString(arg_node.data.named_arg.name);
                    const arg_name = if (raw_name.len > 0 and raw_name[0] == '$') raw_name[1..] else raw_name;
                    const key_id = try self.module.?.internString(arg_name);
                    const key_reg = try self.emitWithResult(.{ .const_string = key_id }, .php_value);
                    const val_reg = try self.generateExpression(arg_node.data.named_arg.value);
                    _ = try self.emit(.{ .array_set = .{ .array = args_arr, .key = key_reg, .value = val_reg } }, null);
                    continue;
                }
                const val_reg = try self.generateExpression(arg_idx);
                _ = try self.emit(.{ .array_push = .{ .array = args_arr, .value = val_reg } }, null);
            }
            const na_args = try self.allocator.alloc(Register, 2);
            na_args[0] = obj_reg;
            na_args[1] = args_arr;
            _ = try self.emitWithResult(.{ .call = .{
                .func_name = "php_object_call_ctor_named",
                .args = na_args,
                .return_type = .php_value,
            } }, .php_value);
            return obj_reg;
        }

        // 动态类名实例化: new $var() 或 new static()
        if (is_dynamic_class) {
            // ★R-344a（§269.6）：类名求值 → 裸分配（检查+id）→ 实参求值 → 构造器。
            //   顺带销账旧形**实参双求值**：args 数组在动态分支下被 generateExpression 两遍
            //   （`new $dyn(f())` 旧发射 f() 调用两次）。
            const class_name_reg = if (class_node.tag == .static_expr)
                // static:: 延迟绑定 — 运行时获取调用类名
                try self.emitWithResult(.{ .call = .{
                    .func_name = "php_get_called_class_name",
                    .args = &.{},
                    .return_type = .php_value,
                } }, .php_value)
            else
                // 变量类名: new $var()
                try self.generateExpression(inst_data.class_name);
            const dyn_alloc_args = try self.allocator.dupe(Register, &.{class_name_reg});
            const obj_reg = try self.emitWithResult(.{ .call = .{
                .func_name = "php_object_alloc_dynamic",
                .args = dyn_alloc_args,
                .return_type = .php_value,
            } }, .php_value);
            const dyn_args = try self.allocator.alloc(Register, inst_data.args.len);
            for (inst_data.args, 0..) |arg_idx, i| {
                dyn_args[i] = try self.generateExpression(arg_idx);
            }
            _ = try self.emit(.{ .ctor_call = .{ .object = obj_reg, .args = dyn_args } }, null);
            return obj_reg;
        }

        // ★R-344a（§269.6）：静态路径三阶段拆分——裸分配先于实参求值
        //   （PHP 的 NEW→实参求值→DO_FCALL 顺序；对象 id 在分配点烧掉，嵌套 new 的 id 顺序对齐）。
        const obj_reg = try self.emitWithResult(.{ .new_alloc = .{ .class_name = class_name } }, Type{ .php_object = class_name });
        const args = try self.allocator.alloc(Register, inst_data.args.len);
        for (inst_data.args, 0..) |arg_idx, i| {
            args[i] = try self.generateExpression(arg_idx);
        }
        _ = try self.emit(.{ .ctor_call = .{ .object = obj_reg, .args = args } }, null);
        return obj_reg;
    }

    /// Generate IR for property access
    fn generatePropertyAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.property_access;

        const obj_reg = try self.generateExpression(access_data.target);
        const prop_name = self.getString(access_data.property_name);

        return self.emitWithResult(.{ .property_get = .{
            .object = obj_reg,
            .property_name = prop_name,
        } }, .php_value);
    }

    fn emitPropertyNameValue(self: *Self, property_name: []const u8) !Register {
        const module = self.module orelse return self.emitWithResult(.const_null, .php_value);
        const id = try module.internString(property_name);
        return self.emitWithResult(.{ .const_string = id }, .php_string);
    }

    fn generateSafePropertyAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.safe_property_access;
        const obj_reg = try self.generateExpression(access_data.target);
        const prop_val_reg = try self.emitPropertyNameValue(self.getString(access_data.property_name));
        const args = try self.allocator.alloc(Register, 2);
        args[0] = obj_reg;
        args[1] = prop_val_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = "php_object_get_safe_value",
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    fn generateVariablePropertyAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.variable_property_access;
        const obj_reg = try self.generateExpression(access_data.target);
        const prop_reg = try self.generateExpression(access_data.prop_variable);
        const args = try self.allocator.alloc(Register, 2);
        args[0] = obj_reg;
        args[1] = prop_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = "php_object_get_dynamic",
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    fn generateNamedArg(self: *Self, node: *const Node) !Register {
        return self.generateExpression(node.data.named_arg.value);
    }

    fn generateCastExpr(self: *Self, node: *const Node) !Register {
        const cast_data = node.data.cast_expr;
        const value_reg = try self.generateExpression(cast_data.expr);

        const func_name = switch (cast_data.cast_type) {
            .cast_int => "php_cast_int",
            .cast_float => "php_cast_float",
            .cast_string => "php_cast_string",
            .cast_bool => "php_cast_bool",
            .k_array => "php_cast_array",
            .k_object => "php_cast_object",
            else => return value_reg,
        };

        const args = try self.allocator.alloc(Register, 1);
        args[0] = value_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = func_name,
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// Generate IR for dynamic static method call: ($expr)::method()
    /// 运行时通过 php_call_static_dynamic 分发，类名由表达式求值得到
    fn generateDynamicStaticMethodCall(self: *Self, node: *const Node) !Register {
        const call_data = node.data.dynamic_static_method_call;
        const method_name = self.getString(call_data.method_name);

        // 求值类名表达式，得到 runtime.Value（字符串类型）
        const class_val_reg = try self.generateExpression(call_data.class_expr);

        // 构造方法名常量
        const method_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(method_name) }, .php_string);

        // ★批次十八②：命名/展开 ⇒ 数组通道（实参保键/展开保序）
        if (self.argsContainNamedOrUnpacking(call_data.args)) {
            return self.emitStaticCallArrayRoute(class_val_reg, method_name_reg, call_data.args);
        }

        // 构造参数：[class_val, method_name, ...args]
        const dyn_args = try self.allocator.alloc(Register, call_data.args.len + 2);
        dyn_args[0] = class_val_reg;
        dyn_args[1] = method_name_reg;
        for (call_data.args, 0..) |arg_idx, i| {
            dyn_args[i + 2] = try self.generateExpression(arg_idx);
        }

        return self.emitWithResult(.{ .call = .{
            .func_name = "php_call_static_dynamic",
            .args = dyn_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// 动态静态属性访问：($expr)::$prop
    fn generateDynamicStaticPropertyAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.dynamic_static_property_access;
        const prop_name = self.getString(access_data.property_name);

        // 求值类名表达式
        const class_val_reg = try self.generateExpression(access_data.class_expr);

        // 构造属性名常量
        const prop_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(prop_name) }, .php_string);

        // 调用 php_get_static_property_dynamic([class_val, prop_name])
        const dyn_args = try self.allocator.alloc(Register, 2);
        dyn_args[0] = class_val_reg;
        dyn_args[1] = prop_name_reg;

        return self.emitWithResult(.{ .call = .{
            .func_name = "php_get_static_property_dynamic",
            .args = dyn_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// 动态类常量访问：($expr)::CONSTANT
    fn generateDynamicClassConstantAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.dynamic_class_constant_access;
        const const_name = self.getString(access_data.constant_name);

        // 求值类名表达式
        const class_val_reg = try self.generateExpression(access_data.class_expr);

        // 构造常量名常量
        const const_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(const_name) }, .php_string);

        // 调用 php_get_class_constant_dynamic([class_val, const_name])
        const dyn_args = try self.allocator.alloc(Register, 2);
        dyn_args[0] = class_val_reg;
        dyn_args[1] = const_name_reg;

        return self.emitWithResult(.{ .call = .{
            .func_name = "php_get_class_constant_dynamic",
            .args = dyn_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// ★F-164（PHP 8.3）：`C::{$expr}` 固定类名 + 动态常量名访问。
    /// 降到 php_class_constant_read（带可见性门禁 + PHP 口径未命中措辞）；
    /// 类名按串传入（self/parent/static 由运行期作用域解析），常量名表达式求值。
    fn generateDynamicClassConstNameAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.dynamic_class_const_name_access;
        const class_name = self.getString(access_data.class_name);
        const class_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(class_name) }, .php_string);
        const name_reg = try self.generateExpression(access_data.name_expr);
        const dc_args = try self.allocator.alloc(Register, 2);
        dc_args[0] = class_reg;
        dc_args[1] = name_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = "php_class_constant_read",
            .args = dc_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// Generate IR for static property access
    /// ★F-142：isset/empty 的静态属性静默调用（单实参）。动态类名先求值类名变量。
    fn emitStaticPropertyQuietCall(self: *Self, node: *const Node, func_name: []const u8) !Register {
        const sp = node.data.static_property_access;
        const class_name = self.getString(sp.class_name);
        const class_reg = if (class_name.len > 0 and class_name[0] == '$') blk: {
            if (self.getVarRegister(class_name)) |ptr_reg| {
                break :blk try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
            }
            break :blk try self.emitWithResult(.{ .global_get = .{ .name = class_name } }, .php_value);
        } else try self.emitPropertyNameValue(class_name);
        const prop_reg = try self.emitPropertyNameValue(self.getString(sp.property_name));
        const args = try self.allocator.alloc(Register, 2);
        args[0] = class_reg;
        args[1] = prop_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = func_name,
            .args = args,
            .return_type = .php_value,
        } }, .php_value);
    }

    fn generateStaticPropertyAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.static_property_access;
        var class_name = self.getString(access_data.class_name);
        const prop_name = self.getString(access_data.property_name);

        // 动态类名：$var::$prop — 读取变量值，使用 php_get_static_property_dynamic
        if (class_name.len > 0 and class_name[0] == '$') {
            const class_val_reg = if (self.getVarRegister(class_name)) |ptr_reg|
                try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value)
            else
                try self.emitWithResult(.{ .global_get = .{ .name = class_name } }, .php_value);
            const prop_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(prop_name) }, .php_string);
            const dyn_args = try self.allocator.alloc(Register, 2);
            dyn_args[0] = class_val_reg;
            dyn_args[1] = prop_name_reg;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_get_static_property_dynamic",
                .args = dyn_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // 解析特殊类名
        // self:: → 编译时解析为定义类（不需要 LSB）
        //   但在 trait 方法中，self:: 应保留运行时解析（LSB 到使用类）
        // static:: → 保留，运行时通过 getCurrentCalledClass() 解析（LSB）
        // parent:: → 保留，运行时解析
        if (std.mem.eql(u8, class_name, "self")) {
            if (self.is_in_trait) {
                // trait 中 self:: 保留，运行时通过 getCurrentScopeClass() 解析
            } else if (self.current_class) |cls| {
                class_name = cls;
            }
        }

        return self.emitWithResult(.{ .static_property_get = .{
            .class_name = class_name,
            .property_name = prop_name,
        } }, .php_value);
    }

    /// Generate IR for class constant access
    fn generateClassConstantAccess(self: *Self, node: *const Node) !Register {
        const access_data = node.data.class_constant_access;
        const class_name_id = access_data.class_name;
        const const_name_id = access_data.constant_name;

        const class_name = self.getString(class_name_id);
        const const_name = self.getString(const_name_id);

        // 动态类名：$var::CONSTANT — 读取变量值，使用 php_get_class_constant_dynamic
        if (class_name.len > 0 and class_name[0] == '$') {
            const class_val_reg = if (self.getVarRegister(class_name)) |ptr_reg|
                try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value)
            else
                try self.emitWithResult(.{ .global_get = .{ .name = class_name } }, .php_value);
            const const_name_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(const_name) }, .php_string);
            const dyn_args = try self.allocator.alloc(Register, 2);
            dyn_args[0] = class_val_reg;
            dyn_args[1] = const_name_reg;
            return self.emitWithResult(.{ .call = .{
                .func_name = "php_get_class_constant_dynamic",
                .args = dyn_args,
                .return_type = .php_value,
            } }, .php_value);
        }

        // 特殊处理 ClassName::class → 返回类名字符串
        if (std.mem.eql(u8, const_name, "class")) {
            // static::class → 运行时 LSB 解析
            if (std.mem.eql(u8, class_name, "static")) {
                return self.emitWithResult(.{ .call = .{
                    .func_name = "php_get_called_class_name",
                    .args = &.{},
                    .return_type = .php_value,
                } }, .php_value);
            }
            const resolved = try self.resolveClassName(class_name);
            const str_id = try self.module.?.internString(resolved);
            return self.emitWithResult(.{ .const_string = str_id }, .php_string);
        }

        // 解析特殊类名：parent, self, static
        var resolved_class_name: []const u8 = class_name;
        if (std.mem.eql(u8, class_name, "parent")) {
            // parent::CONSTANT -> 需要查找父类的常量
            if (self.current_class) |cls| {
                if (self.module) |module| {
                    // 遍历 types 查找匹配的类定义
                    for (module.types.items) |type_def| {
                        if (std.mem.eql(u8, type_def.name, cls)) {
                            if (type_def.parent) |parent_name| {
                                resolved_class_name = parent_name;
                            }
                            break;
                        }
                    }
                }
            }
            // 如果无法解析，保留 parent 运行时处理
        } else if (std.mem.eql(u8, class_name, "self")) {
            // self::CONSTANT -> 当前类
            if (self.current_class) |cls| {
                resolved_class_name = cls;
            }
        } else if (std.mem.eql(u8, class_name, "static")) {
            // static::CONSTANT -> 运行时 LSB 解析（php_class_constant_read 内含 static 作用域）
            return self.emitClassConstantReadRuntime(class_name, const_name);
        }

        // 优化：O(1) 哈希表查找 + 编译时内联
        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}::{s}", .{ resolved_class_name, const_name }) catch {
            // 回退：运行时查找
            return self.emitClassConstantReadRuntime(class_name, const_name);
        };

        if (self.constant_cache.get(key)) |const_value| {
            // 直接内联常量值，零运行时开销
            return switch (const_value) {
                .int => |v| self.emitWithResult(.{ .const_int = v }, .i64),
                .float => |v| self.emitWithResult(.{ .const_float = v }, .f64),
                .string => |s| blk: {
                    const str_id = try self.module.?.internString(s);
                    break :blk self.emitWithResult(.{ .const_string = str_id }, .php_string);
                },
                .bool => |b| self.emitWithResult(.{ .const_bool = b }, .bool),
                .null => self.emitWithResult(.{ .const_null = {} }, .php_value),
                .array => {
                    // 数组常量不能内联，回退到运行时类常量读取（★F-217：值在 class_constants，不在静态属性表）
                    return self.emitClassConstantReadRuntime(class_name, const_name);
                },
            };
        }

        // 回退：运行时查找（用于动态类或未找到的常量）
        // F-95-d（残余面）：改接 php_class_constant_read——类存在但常量子虚时按
        // PHP 口径抛可捕获 Error `Undefined constant C::K`，不再走静态属性路径的
        // 「Access to undeclared static property」措辞；命中语义不变
        //（★F-217：findClassConstant 读 class_constants 独立表，含父/接口链）。
        return self.emitClassConstantReadRuntime(class_name, const_name);
    }

    /// ★F-217（R-325）：类常量直读的统一运行时回退——php_class_constant_read
    ///（含 self/parent/static 作用域解析、可见性门禁、PHP 口径措辞）。
    fn emitClassConstantReadRuntime(self: *Self, class_name: []const u8, const_name: []const u8) !Register {
        const cls_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(class_name) }, .php_string);
        const kn_reg = try self.emitWithResult(.{ .const_string = try self.module.?.internString(const_name) }, .php_string);
        const rd_args = try self.allocator.alloc(Register, 2);
        rd_args[0] = cls_reg;
        rd_args[1] = kn_reg;
        return self.emitWithResult(.{ .call = .{
            .func_name = "php_class_constant_read",
            .args = rd_args,
            .return_type = .php_value,
        } }, .php_value);
    }

    /// 递归展开 use() 中逗号分隔的捕获节点（binary_expr → 叶子节点）
    fn flattenCaptureNode(self: *Self, idx: Node.Index, out: *std.ArrayListUnmanaged(Node.Index)) !void {
        const n = self.getNode(idx) orelse return;
        if (n.tag == .binary_expr) {
            try self.flattenCaptureNode(n.data.binary_expr.lhs, out);
            try self.flattenCaptureNode(n.data.binary_expr.rhs, out);
        } else {
            try out.append(self.allocator, idx);
        }
    }

    /// Generate IR for closure
    fn generateClosure(self: *Self, node: *const Node) !Register {
        const closure_data = node.data.closure;

        // 1. Capture variables from parent scope (keep indices dense, handle &capture)
        var cap_names = std.ArrayListUnmanaged([]const u8).empty;
        defer cap_names.deinit(self.allocator);
        var captures = std.ArrayListUnmanaged(Register).empty;
        defer captures.deinit(self.allocator);
        var cap_by_ref = std.ArrayListUnmanaged(bool).empty;
        defer cap_by_ref.deinit(self.allocator);

        if (self.current_has_this_param) {
            if (self.getVarRegister("$this")) |this_ptr_reg| {
                const this_val = try self.emitWithResult(.{ .load = .{ .ptr = this_ptr_reg, .type_ = .php_value } }, .php_value);
                try captures.append(self.allocator, this_val);
                try cap_names.append(self.allocator, "$this");
                try cap_by_ref.append(self.allocator, false);
            }
        }

        // 收集所有捕获节点索引（展开逗号分隔的 binary_expr）
        var flat_cap_indices = std.ArrayListUnmanaged(Node.Index).empty;
        defer flat_cap_indices.deinit(self.allocator);
        for (closure_data.captures) |cap_idx| {
            try self.flattenCaptureNode(cap_idx, &flat_cap_indices);
        }

        for (flat_cap_indices.items) |cap_idx| {
            const cap_node = self.getNode(cap_idx) orelse continue;

            var var_name: []const u8 = undefined;
            var by_ref: bool = false;

            switch (cap_node.tag) {
                .variable => {
                    var_name = self.getString(cap_node.data.variable.name);
                },
                .unary_expr => {
                    if (cap_node.data.unary_expr.op == .ampersand) {
                        const inner = self.getNode(cap_node.data.unary_expr.expr) orelse continue;
                        if (inner.tag == .variable) {
                            var_name = self.getString(inner.data.variable.name);
                            by_ref = true;
                        } else {
                            continue;
                        }
                    } else {
                        continue;
                    }
                },
                else => continue,
            }

            // Get from parent scope
            if (by_ref) {
                if (self.getVarRegister(var_name)) |ptr_reg| {
                    const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = ptr_reg, .cow = true } }, .php_value);
                    try captures.append(self.allocator, ref_reg);
                    try cap_names.append(self.allocator, var_name);
                    try cap_by_ref.append(self.allocator, true);
                } else {
                    // 局部作用域中变量尚不存在（如闭包自引用 use(&$factorial)）时，
                    // 预创建 alloca + null；若该名字已在 __main__/global 集合中，
                    // 则先从全局表读取当前值，确保 use(&$globalVar) 绑定到正确初值。
                    const pre_ptr = try self.getOrCreateVarRegister(var_name, .php_value);
                    const init_reg = if (self.global_vars.contains(var_name))
                        try self.emitWithResult(.{ .global_get = .{ .name = var_name } }, .php_value)
                    else
                        try self.emitWithResult(.{ .const_null = {} }, .php_value);
                    _ = try self.emit(.{ .store = .{ .ptr = pre_ptr, .value = init_reg } }, null);
                    const ref_reg = try self.emitWithResult(.{ .make_ref = .{ .ptr = pre_ptr, .cow = true } }, .php_value);
                    // 将 Ref 同步回全局变量，使闭包修改通过引用传播到 __main__ 中的变量
                    if (self.global_vars.contains(var_name)) {
                        _ = try self.emit(.{ .global_set = .{ .name = var_name, .value = ref_reg } }, null);
                    }
                    try captures.append(self.allocator, ref_reg);
                    try cap_names.append(self.allocator, var_name);
                    try cap_by_ref.append(self.allocator, true);
                }
            } else {
                var val_reg: Register = undefined;
                if (self.getVarRegister(var_name)) |ptr_reg| {
                    val_reg = try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
                } else {
                    // 变量可能是 __main__ 中的全局变量，从全局表读取
                    val_reg = try self.emitWithResult(.{ .global_get = .{ .name = var_name } }, .php_value);
                }
                try captures.append(self.allocator, val_reg);
                try cap_names.append(self.allocator, var_name);
                try cap_by_ref.append(self.allocator, false);
            }
        }

        // Create anonymous function (must be globally unique within the generated Zig compilation unit)
        const unique_id: usize = if (self.module) |m| m.functions.items.len else 0;
        var buf: [64]u8 = undefined;
        const func_name = std.fmt.bufPrint(&buf, "__closure_{d}", .{unique_id}) catch "__closure";
        const name_copy = try self.allocator.dupe(u8, func_name);

        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, name_copy);
        func.name_owned = true; // 标记name需要释放
        func.location = self.current_location;

        if (self.module) |module| {
            try module.addFunction(func);
        }

        // Generate closure body in new context
        const prev_function = self.current_function;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_global_vars = self.global_vars;
        const prev_unbound_global_vars = self.unbound_global_vars;
        const prev_has_this = self.current_has_this_param;
        const prev_try_stack = self.try_stack;
        const prev_finally_stack = self.finally_stack;
        // ★F-35（R-334）：闭包是独立函数作用域——返回类型声明也必须重置，
        //   否则外层 `: void` 方法的声明会污染闭包体（f164 回归红：`function($h) use($m){ return $m; }`
        //   在 `: void` 方法内被 void 拦截误伤）。闭包自己的 `function(): T` 声明正常生效。
        const prev_php_return_type = self.current_php_return_type;
        self.current_php_return_type = null;
        if (closure_data.return_type) |rt_idx| {
            const rt_info = self.resolveTypeNodeToString(rt_idx);
            const rt_norm = self.normalizeClassTypeName(rt_info.name) catch rt_info.name;
            if (rt_norm.len > 0) {
                func.php_return_type = rt_norm;
                func.php_return_nullable = rt_info.nullable;
                self.current_php_return_type = rt_norm;
            }
        }

        self.current_function = func;
        self.var_registers = .empty;
        const nested_scope = self.enterNestedFunctionScope();
        self.global_vars = .{};
        self.unbound_global_vars = .{};
        self.current_has_this_param = false;
        // 闭包是独立函数：清除父函数的 try/catch 上下文，
        // 防止闭包内 block 继承父函数异常处理器（导致 throw 跳转到不存在的 block）
        self.try_stack = .empty;
        self.finally_stack = .empty;

        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        // Process parameters
        try self.generateParameters(closure_data.params);

        // Process captures (inject into local scope)
        for (cap_names.items, 0..) |var_name, i| {
            const is_ref = if (i < cap_by_ref.items.len) cap_by_ref.items[i] else false;
            const capture_val = try self.emitWithResult(.{ .capture_get = .{ .index = @intCast(i), .name = var_name, .by_ref = is_ref } }, .php_value);
            const local_ptr = try self.getOrCreateVarRegister(var_name, .php_value);
            _ = try self.emit(.{ .store = .{ .ptr = local_ptr, .value = capture_val } }, null);
            // 标记 by-ref 捕获的变量为引用变量，使修改操作走 php_ref_assign_ptr 写穿引用
            if (is_ref) {
                try self.putRefVar(var_name);
            }
        }

        // Generate body
        try self.generateStatement(closure_data.body);

        if (!self.isBlockTerminated()) {
            try self.syncStaticVars();
            self.setTerminator(.{ .ret = null });
        }

        try self.exitNestedFunctionScope(nested_scope, func, entry);

        self.var_registers.deinit(self.allocator);
        self.var_registers = prev_var_registers;
        self.global_vars.deinit(self.allocator);
        self.global_vars = prev_global_vars;
        self.unbound_global_vars.deinit(self.allocator);
        self.unbound_global_vars = prev_unbound_global_vars;
        self.try_stack.deinit(self.allocator);
        self.try_stack = prev_try_stack;
        self.finally_stack.deinit(self.allocator);
        self.finally_stack = prev_finally_stack;
        self.current_function = prev_function;
        self.current_block = prev_block;
        self.current_has_this_param = prev_has_this;
        self.current_php_return_type = prev_php_return_type;

        // Return callable reference
        // Create array for captures
        const caps_arr_reg = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(captures.items.len) } }, .php_array);

        for (captures.items) |cap_reg| {
            _ = try self.emit(.{ .array_push = .{ .array = caps_arr_reg, .value = cap_reg, .preserve_ref = true } }, null);
        }

        // Closure name
        const name_id = try self.module.?.internString(name_copy);
        const name_reg = try self.emitWithResult(.{ .const_string = name_id }, .php_string);

        // Call php_create_closure
        const is_static_reg = try self.emitWithResult(.{ .const_bool = closure_data.is_static }, .bool);
        const args = try self.allocator.alloc(Register, 3);
        args[0] = name_reg;
        args[1] = caps_arr_reg;
        args[2] = is_static_reg;

        const closure_reg = try self.emitWithResult(.{ .call = .{
            .func_name = "php_create_closure",
            .args = args,
            .return_type = .php_callable,
        } }, .php_callable);

        // 捕获数组是一次性临时量：闭包已逐元素 retain ⇒ 创建后即可释放（F-136b）。
        // 该调用点此前不释放（.call 参数一律按"可能被消费"跳过）⇒ 每建一枚闭包漏一枚数组。
        _ = try self.emit(.{ .release = .{ .operand = caps_arr_reg } }, null);
        return closure_reg;
    }

    /// Generate IR for arrow function
    fn generateArrowFunction(self: *Self, node: *const Node) !Register {
        const arrow_data = node.data.arrow_function;

        // Arrow functions are similar to closures but with implicit return and auto-capture.
        // For parity with the interpreter implementation, capture all visible locals from the parent scope.
        var cap_names = std.ArrayListUnmanaged([]const u8).empty;
        defer cap_names.deinit(self.allocator);
        var captures = std.ArrayListUnmanaged(Register).empty;
        defer captures.deinit(self.allocator);

        for (self.var_registers.items) |entry| {
            const var_name = entry.name;
            const ptr_reg = entry.register;
            const val_reg = try self.emitWithResult(.{ .load = .{ .ptr = ptr_reg, .type_ = .php_value } }, .php_value);
            try captures.append(self.allocator, val_reg);
            try cap_names.append(self.allocator, var_name);
        }

        const unique_id: usize = if (self.module) |m| m.functions.items.len else 0;
        var buf: [64]u8 = undefined;
        const func_name = std.fmt.bufPrint(&buf, "__arrow_{d}", .{unique_id}) catch "__arrow";
        const name_copy = try self.allocator.dupe(u8, func_name);

        const func = try self.allocator.create(Function);
        func.* = Function.init(self.allocator, name_copy);
        func.name_owned = true; // 标记name需要释放
        func.location = self.current_location;

        if (self.module) |module| {
            try module.addFunction(func);
        }

        const prev_function = self.current_function;
        const prev_block = self.current_block;
        const prev_var_registers = self.var_registers;
        const prev_global_vars = self.global_vars;
        const prev_unbound_global_vars = self.unbound_global_vars;
        const prev_has_this = self.current_has_this_param;
        const prev_try_stack = self.try_stack;
        const prev_finally_stack = self.finally_stack;
        // ★F-35（R-334）：箭头函数同属独立函数作用域（同 generateClosure 口径）——
        //   外层 `: void`/声明型函数的返回类型不得污染本函数体；`fn(): T =>` 自声明正常生效。
        const prev_php_return_type = self.current_php_return_type;
        self.current_php_return_type = null;
        if (arrow_data.return_type) |rt_idx| {
            const rt_info = self.resolveTypeNodeToString(rt_idx);
            const rt_norm = self.normalizeClassTypeName(rt_info.name) catch rt_info.name;
            if (rt_norm.len > 0) {
                func.php_return_type = rt_norm;
                func.php_return_nullable = rt_info.nullable;
                self.current_php_return_type = rt_norm;
            }
        }

        self.current_function = func;
        self.var_registers = .empty;
        const nested_scope = self.enterNestedFunctionScope();
        self.global_vars = .{};
        self.unbound_global_vars = .{};
        self.current_has_this_param = false;
        // 箭头函数是独立函数：清除父函数的 try/catch 上下文
        self.try_stack = .empty;
        self.finally_stack = .empty;

        const entry = try func.createBlock("entry");
        self.setCurrentBlock(entry);

        for (arrow_data.params) |_| {}
        try self.generateParameters(arrow_data.params);

        // Inject captures into local scope
        for (cap_names.items, 0..) |cap_name, i| {
            const capture_val = try self.emitWithResult(.{ .capture_get = .{ .index = @intCast(i), .name = cap_name } }, .php_value);
            const local_ptr = try self.getOrCreateVarRegister(cap_name, .php_value);
            _ = try self.emit(.{ .store = .{ .ptr = local_ptr, .value = capture_val } }, null);
        }

        // Arrow function body is an expression that's implicitly returned
        const result_reg = try self.generateExpression(arrow_data.body);
        self.setTerminator(.{ .ret = result_reg });

        try self.exitNestedFunctionScope(nested_scope, func, entry);

        self.var_registers.deinit(self.allocator);
        self.var_registers = prev_var_registers;
        self.global_vars.deinit(self.allocator);
        self.global_vars = prev_global_vars;
        self.unbound_global_vars.deinit(self.allocator);
        self.unbound_global_vars = prev_unbound_global_vars;
        self.try_stack.deinit(self.allocator);
        self.try_stack = prev_try_stack;
        self.finally_stack.deinit(self.allocator);
        self.finally_stack = prev_finally_stack;
        self.current_function = prev_function;
        self.current_block = prev_block;
        self.current_has_this_param = prev_has_this;
        self.current_php_return_type = prev_php_return_type;

        // Create array for captures
        const caps_arr_reg = try self.emitWithResult(.{ .array_new = .{ .capacity = @intCast(captures.items.len) } }, .php_array);
        for (captures.items) |cap_reg| {
            _ = try self.emit(.{ .array_push = .{ .array = caps_arr_reg, .value = cap_reg } }, null);
        }

        // Closure name
        const name_id = try self.module.?.internString(name_copy);
        const name_reg = try self.emitWithResult(.{ .const_string = name_id }, .php_string);

        const is_static_reg = try self.emitWithResult(.{ .const_bool = arrow_data.is_static }, .bool);
        const args = try self.allocator.alloc(Register, 3);
        args[0] = name_reg;
        args[1] = caps_arr_reg;
        args[2] = is_static_reg;

        const closure_reg = try self.emitWithResult(.{ .call = .{
            .func_name = "php_create_closure",
            .args = args,
            .return_type = .php_callable,
        } }, .php_callable);

        // 捕获数组是一次性临时量：闭包已逐元素 retain ⇒ 创建后即可释放（F-136b），理由同 generateClosure。
        _ = try self.emit(.{ .release = .{ .operand = caps_arr_reg } }, null);
        return closure_reg;
    }

    /// Generate IR for yield expression
    fn generateYieldExpr(self: *Self, node: *const Node) !Register {
        const yield_data = node.data.yield_expr;

        // Mark current function as generator
        if (self.current_function) |func| {
            func.is_generator = true;
        }

        // Generate key and value registers
        var key_reg: ?Register = null;
        var value_reg: ?Register = null;

        if (yield_data.value) |val_idx| {
            value_reg = try self.generateExpression(val_idx);
        }
        if (yield_data.key) |key_idx| {
            key_reg = try self.generateExpression(key_idx);
        }

        // Emit yield instruction; result = sent value
        return self.emitWithResult(.{ .yield_val = .{
            .key = key_reg,
            .value = value_reg,
        } }, .php_value);
    }

    /// Generate IR for yield from expression
    fn generateYieldFromExpr(self: *Self, node: *const Node) !Register {
        const expr_idx = node.data.yield_from_expr.expr;

        // Mark current function as generator
        if (self.current_function) |func| {
            func.is_generator = true;
        }

        const iterable_reg = try self.generateExpression(expr_idx);
        return self.emitWithResult(.{ .yield_from = .{
            .operand = iterable_reg,
        } }, .php_value);
    }

    /// Generate IR for match expression
    fn generateMatchExpr(self: *Self, node: *const Node) !Register {
        const match_data = node.data.match_expr;

        const subject_reg = try self.generateExpression(match_data.expression);
        const merge_block = try self.createBlock("match_merge");

        var phi_incoming = std.ArrayListUnmanaged(Instruction.PhiIncoming).empty;
        defer phi_incoming.deinit(self.allocator);

        // 创建检查块和 arm 块
        var check_blocks = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer check_blocks.deinit(self.allocator);
        var arm_blocks = std.ArrayListUnmanaged(*BasicBlock).empty;
        defer arm_blocks.deinit(self.allocator);

        for (0..match_data.arms.len) |_| {
            try check_blocks.append(self.allocator, try self.createBlock("match_check"));
            try arm_blocks.append(self.allocator, try self.createBlock("match_arm"));
        }

        // default arm 块或 unhandled 块
        var default_block: ?*BasicBlock = null;
        var unhandled_block: ?*BasicBlock = null;

        if (match_data.default) |_| {
            default_block = try self.createBlock("match_default");
        } else {
            // 没有default分支时，创建unhandled块用于抛出UnhandledMatchError
            unhandled_block = try self.createBlock("match_unhandled");
        }

        // 跳转到第一个检查
        self.setTerminator(.{ .br = check_blocks.items[0] });

        // 生成条件检查链
        for (match_data.arms, 0..) |arm_idx, i| {
            const arm_node = self.getNode(arm_idx) orelse continue;
            if (arm_node.tag != .match_arm) continue;
            const arm_data = arm_node.data.match_arm;

            const check_block = check_blocks.items[i];
            const arm_block = arm_blocks.items[i];

            // 在检查块中生成条件（支持多值：1, 2, 3 => ...）
            self.setCurrentBlock(check_block);

            // 下一个检查或 default 或 unhandled
            const next_block = if (i + 1 < check_blocks.items.len)
                check_blocks.items[i + 1]
            else if (default_block) |db|
                db
            else if (unhandled_block) |ub|
                ub
            else
                unreachable; // 不应该到这里

            if (arm_data.conditions.len == 1) {
                // 单值：直接比较
                const cond_reg = try self.generateExpression(arm_data.conditions[0]);
                const match_reg = try self.emitWithResult(.{ .identical = .{
                    .lhs = subject_reg,
                    .rhs = cond_reg,
                } }, .php_value);
                self.setTerminator(.{ .cond_br = .{
                    .cond = match_reg,
                    .then_block = arm_block,
                    .else_block = next_block,
                } });
            } else {
                // 多值：生成链式检查块
                // ci=0: 当前块是 check_block（由调用方设置）
                // ci>0: 当前块是上一轮的 fail_block（在循环末尾设置）
                for (arm_data.conditions, 0..) |cond_idx, ci| {
                    const cond_reg = try self.generateExpression(cond_idx);
                    const match_reg = try self.emitWithResult(.{ .identical = .{
                        .lhs = subject_reg,
                        .rhs = cond_reg,
                    } }, .php_value);
                    const fail_block = if (ci + 1 < arm_data.conditions.len)
                        try self.createBlock("match_multi_check")
                    else
                        next_block;
                    self.setTerminator(.{ .cond_br = .{
                        .cond = match_reg,
                        .then_block = arm_block,
                        .else_block = fail_block,
                    } });
                    if (ci + 1 < arm_data.conditions.len) {
                        self.setCurrentBlock(fail_block);
                    }
                }
            }

            // 生成 arm 体
            self.setCurrentBlock(arm_block);
            const result_reg = try self.generateExpression(arm_data.body);
            // 注意：generateExpression 可能改变 current_block（如三元运算符创建的 merge 块）
            // phi incoming 必须使用实际的跳出块，而非 arm_block
            try phi_incoming.append(self.allocator, .{ .value = result_reg, .block = self.current_block orelse arm_block });
            self.setTerminator(.{ .br = merge_block });
        }

        // 生成 default arm
        if (match_data.default) |default_idx| {
            const default_node = self.getNode(default_idx) orelse return error.InvalidNode;
            if (default_node.tag != .match_arm) return error.InvalidNode;
            const default_data = default_node.data.match_arm;

            self.setCurrentBlock(default_block.?);
            const result_reg = try self.generateExpression(default_data.body);
            try phi_incoming.append(self.allocator, .{ .value = result_reg, .block = self.current_block orelse default_block.? });
            self.setTerminator(.{ .br = merge_block });
        } else if (unhandled_block) |ub| {
            // 没有default分支：生成UnhandledMatchError
            self.setCurrentBlock(ub);

            // 调用 throwThrowable("UnhandledMatchError", "Unhandled match case", runtime_allocator)
            const error_class_id = try self.module.?.internString("UnhandledMatchError");
            const error_class_reg = try self.emitWithResult(.{ .const_string = error_class_id }, .php_value);

            const error_msg_id = try self.module.?.internString("Unhandled match case");
            const error_msg_reg = try self.emitWithResult(.{ .const_string = error_msg_id }, .php_value);

            // throwThrowable接受3个参数：class_name, message, allocator
            // 在codegen时会生成：throwThrowable(class_name, message, runtime_allocator)
            const call_args = try self.allocator.alloc(Register, 2);
            call_args[0] = error_class_reg;
            call_args[1] = error_msg_reg;

            const exception_reg = try self.emitWithResult(.{ .call = .{
                .func_name = "throwThrowable",
                .args = call_args,
                .return_type = .php_value,
            } }, .php_value);

            // 抛出异常
            self.setTerminator(.{ .throw = exception_reg });
        }

        // Merge
        self.setCurrentBlock(merge_block);
        if (phi_incoming.items.len > 0) {
            const incoming = try self.allocator.dupe(Instruction.PhiIncoming, phi_incoming.items);
            return self.emitWithResult(.{ .phi = .{ .incoming = incoming } }, .php_value);
        }

        return self.emitWithResult(.const_null, .php_value);
    }

    /// Generate IR for clone with expression
    fn generateCloneWithExpr(self: *Self, node: *const Node) !Register {
        const clone_data = node.data.clone_with_expr;

        // Clone the object
        const obj_reg = try self.generateExpression(clone_data.object);
        const cloned_reg = try self.emitWithResult(.{ .clone = .{ .operand = obj_reg } }, .php_value);

        // Apply property modifications
        const props_node = self.getNode(clone_data.properties);
        if (props_node != null and props_node.?.tag == .array_init) {
            for (props_node.?.data.array_init.elements) |elem_idx| {
                const elem = self.getNode(elem_idx) orelse continue;
                if (elem.tag == .array_pair) {
                    const key_node = self.getNode(elem.data.array_pair.key);
                    if (key_node != null and key_node.?.tag == .literal_string) {
                        const prop_name = self.getString(key_node.?.data.literal_string.value);
                        const val_reg = try self.generateExpression(elem.data.array_pair.value);
                        _ = try self.emit(.{ .property_set = .{
                            .object = cloned_reg,
                            .property_name = prop_name,
                            .value = val_reg,
                        } }, null);
                    }
                }
            }
        }

        return cloned_reg;
    }

    // ========================================================================
    // Constant Folding
    // ========================================================================

    /// Try to constant fold an expression
    /// Returns the folded constant register if successful, null otherwise
    fn tryConstantFold(self: *Self, node: *const Node) !?Register {
        switch (node.tag) {
            .binary_expr => return self.tryFoldBinaryExpr(node),
            .unary_expr => return self.tryFoldUnaryExpr(node),
            else => return null,
        }
    }

    /// Try to fold a binary expression
    /// P1 重构：使用 ConstantFolder 模块统一折叠逻辑，消除重复代码
    pub fn tryFoldBinaryExpr(self: *Self, node: *const Node) !?Register {
        const bin_data = node.data.binary_expr;

        // Get operand nodes
        const lhs_node = self.getNode(bin_data.lhs) orelse return null;
        const rhs_node = self.getNode(bin_data.rhs) orelse return null;

        // Check if both operands are constants
        const lhs_const = self.getConstantValue(lhs_node);
        const rhs_const = self.getConstantValue(rhs_node);

        if (lhs_const == null or rhs_const == null) return null;

        const op = bin_data.op;

        // 字符串连接：ConstantFolder 不处理，单独保留
        if (lhs_const.?.string_val != null and rhs_const.?.string_val != null and op == .dot) {
            const lhs_str = lhs_const.?.string_val.?;
            const rhs_str = rhs_const.?.string_val.?;
            const concat_str = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lhs_str, rhs_str });
            defer self.allocator.free(concat_str);

            if (self.module) |module| {
                const str_id = try module.internString(concat_str);
                const reg = try self.emitWithResult(.{ .const_string = str_id }, .php_string);
                return reg;
            }
        }

        // 将 AST 操作符映射到 IR 指令 op tag
        const ir_op = astOpToIROp(op) orelse return null;

        // 将 ir_generator.ConstantValue 转换为 ConstantFolder.ConstantValue
        const lhs_cv = constValToFolderVal(lhs_const.?) orelse return null;
        const rhs_cv = constValToFolderVal(rhs_const.?) orelse return null;

        // 调用 ConstantFolder 统一折叠
        const fold_result = ConstantFolder.foldBinary(ir_op, lhs_cv, rhs_cv);
        return try self.emitFoldResult(fold_result);
    }

    /// Try to fold a unary expression
    /// P1 重构：使用 ConstantFolder 模块统一折叠逻辑
    pub fn tryFoldUnaryExpr(self: *Self, node: *const Node) !?Register {
        const unary_data = node.data.unary_expr;

        const operand_node = self.getNode(unary_data.expr) orelse return null;
        const operand_const = self.getConstantValue(operand_node) orelse return null;

        // 一元加：直接返回原值（ConstantFolder 不处理）
        if (unary_data.op == .plus) {
            if (operand_const.int_val) |val| {
                return try self.emitWithResult(.{ .const_int = val }, .i64);
            }
            if (operand_const.float_val) |val| {
                return try self.emitWithResult(.{ .const_float = val }, .f64);
            }
            return null;
        }

        // 映射 AST 一元操作符到 IR op tag
        const ir_op: std.meta.Tag(IR.Instruction.Op) = switch (unary_data.op) {
            .minus => .neg,
            .bang => .not,
            .tilde => .bit_not,
            else => return null,
        };

        const operand_cv = constValToFolderVal(operand_const) orelse return null;
        const fold_result = ConstantFolder.foldUnary(ir_op, operand_cv);
        return try self.emitFoldResult(fold_result);
    }

    /// AST 二元操作符 → IR 指令 op tag
    fn astOpToIROp(op: TokenTag) ?std.meta.Tag(IR.Instruction.Op) {
        return switch (op) {
            // 算术
            .plus => .add,
            .minus => .sub,
            .asterisk => .mul,
            .slash => .div,
            .percent => .mod,
            // 位运算
            .ampersand => .bit_and,
            .pipe => .bit_or,
            .caret => .bit_xor,
            .less_less => .shl,
            .greater_greater => .shr,
            // 比较（=== 和 == 在常量折叠中语义相同，!== 和 != 同理）
            .equal_equal, .equal_equal_equal => .eq,
            .bang_equal, .bang_equal_equal => .ne,
            .less => .lt,
            .less_equal => .le,
            .greater => .gt,
            .greater_equal => .ge,
            // 逻辑
            .k_and, .double_ampersand => .and_,
            .k_or, .double_pipe => .or_,
            else => null,
        };
    }

    /// ir_generator.ConstantValue → ConstantFolder.ConstantValue
    fn constValToFolderVal(cv: ConstantValue) ?ConstantFolder.ConstantValue {
        if (cv.int_val) |v| return .{ .int = v };
        if (cv.float_val) |v| return .{ .float = v };
        if (cv.bool_val) |v| return .{ .bool_val = v };
        if (cv.is_null) return .{ .null_val = {} };
        return null;
    }

    /// 将 ConstantFolder.FoldResult 转换为 IR 寄存器
    fn emitFoldResult(self: *Self, result: ConstantFolder.FoldResult) !?Register {
        return switch (result) {
            .folded => |val| switch (val) {
                .int => |v| try self.emitWithResult(.{ .const_int = v }, .i64),
                .float => |v| try self.emitWithResult(.{ .const_float = v }, .f64),
                .bool_val => |v| try self.emitWithResult(.{ .const_bool = v }, .bool),
                .null_val => try self.emitWithResult(.{ .const_null = {} }, .php_value),
                .string_id => null, // AST 级折叠不产生 string_id
                .missing_val => null,
            },
            .cannot_fold, .unknown => null,
        };
    }

    /// 将 AST 节点求值为 TypeDef.ConstantValue（支持常量表达式如 1+2+3）
    fn evalConstantExprToTypeDef(self: *const Self, node: *const Node) ?TypeDef.ConstantValue {
        // 先尝试简单字面量
        switch (node.tag) {
            .literal_int => return .{ .int = node.data.literal_int.value },
            .literal_float => return .{ .float = node.data.literal_float.value },
            .literal_string => return .{ .string = self.literalStringTextOrParser(node) }, // ★F-89
            .literal_bool => return .{ .bool = node.main_token.tag == .k_true },
            .literal_null => return .{ .null = {} },
            .array_init => {
                // 处理数组常量
                const elements = node.data.array_init.elements;
                var arr_elements = self.allocator.alloc(TypeDef.ArrayConstElement, elements.len) catch return null;
                for (elements, 0..) |elem_idx, i| {
                    const elem_node = self.getNode(elem_idx) orelse return null;
                    if (elem_node.tag == .array_pair) {
                        const key_node = self.getNode(elem_node.data.array_pair.key) orelse return null;
                        const val_node = self.getNode(elem_node.data.array_pair.value) orelse return null;
                        const key = self.evalConstantExprToTypeDef(key_node) orelse return null;
                        const val = self.evalConstantExprToTypeDef(val_node) orelse return null;
                        arr_elements[i] = .{ .key = key, .value = val };
                    } else {
                        // 无key的元素
                        const val = self.evalConstantExprToTypeDef(elem_node) orelse return null;
                        arr_elements[i] = .{ .key = null, .value = val };
                    }
                }
                return .{ .array = arr_elements };
            },
            else => {},
        }
        // 尝试常量折叠（支持 1+2+3, "a"."b", true && false 等）
        const cv = self.getConstantValue(node) orelse return null;
        if (cv.int_val) |v| return .{ .int = v };
        if (cv.float_val) |v| return .{ .float = v };
        if (cv.string_val) |v| return .{ .string = v };
        if (cv.bool_val) |v| return .{ .bool = v };
        if (cv.is_null) return .{ .null = {} };
        return null;
    }

    /// Constant value representation for folding
    const ConstantValue = struct {
        int_val: ?i64 = null,
        float_val: ?f64 = null,
        bool_val: ?bool = null,
        string_val: ?[]const u8 = null,
        is_null: bool = false,
    };

    /// Extract constant value from a node
    fn getConstantValue(self: *const Self, node: *const Node) ?ConstantValue {
        return switch (node.tag) {
            .literal_int => .{ .int_val = node.data.literal_int.value },
            .literal_float => .{ .float_val = node.data.literal_float.value },
            .literal_bool => .{ .bool_val = node.main_token.tag == .k_true },
            .literal_null => .{ .is_null = true },
            .literal_string => .{ .string_val = self.literalStringTextOrParser(node) }, // ★F-89
            .class_constant_access => blk: {
                // 支持类常量折叠
                const access_data = node.data.class_constant_access;
                var class_name = self.getString(access_data.class_name);
                const const_name = self.getString(access_data.constant_name);

                // 解析特殊类名：parent, self
                if (std.mem.eql(u8, class_name, "parent")) {
                    // parent::CONSTANT -> 获取父类名
                    if (self.current_class) |cls| {
                        // 查找当前类的父类
                        if (self.module) |module| {
                            var found = false;
                            for (module.types.items) |type_def| {
                                if (std.mem.eql(u8, type_def.name, cls)) {
                                    if (type_def.parent) |parent_name| {
                                        class_name = parent_name;
                                    } else {
                                        // 没有父类，无法解析
                                        break :blk null;
                                    }
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) break :blk null;
                        }
                    } else {
                        break :blk null;
                    }
                } else if (std.mem.eql(u8, class_name, "self")) {
                    // self::CONSTANT -> 当前类
                    if (self.current_class) |cls| {
                        class_name = cls;
                    } else {
                        break :blk null;
                    }
                }

                var key_buf: [256]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buf, "{s}::{s}", .{ class_name, const_name }) catch break :blk null;

                if (self.constant_cache.get(key)) |const_value| {
                    break :blk switch (const_value) {
                        .int => |v| ConstantValue{ .int_val = v },
                        .float => |v| ConstantValue{ .float_val = v },
                        .string => |s| ConstantValue{ .string_val = s },
                        .bool => |b| ConstantValue{ .bool_val = b },
                        .null => ConstantValue{ .is_null = true },
                        .array => null, // 数组常量不能折叠
                    };
                }
                break :blk null;
            },
            .binary_expr => blk_bin: {
                const bin = node.data.binary_expr;
                const lhs_node = self.getNode(bin.lhs) orelse break :blk_bin null;
                const rhs_node = self.getNode(bin.rhs) orelse break :blk_bin null;
                const lhs = self.getConstantValue(lhs_node) orelse break :blk_bin null;
                const rhs = self.getConstantValue(rhs_node) orelse break :blk_bin null;

                // 整数运算
                if (lhs.int_val != null and rhs.int_val != null) {
                    const l = lhs.int_val.?;
                    const r = rhs.int_val.?;
                    break :blk_bin switch (bin.op) {
                        .plus => ConstantValue{ .int_val = l +% r },
                        .minus => ConstantValue{ .int_val = l -% r },
                        .asterisk => ConstantValue{ .int_val = l *% r },
                        .slash => if (r != 0) (if (@mod(l, r) == 0) ConstantValue{ .int_val = @divTrunc(l, r) } else ConstantValue{ .float_val = @as(f64, @floatFromInt(l)) / @as(f64, @floatFromInt(r)) }) else null,
                        .percent => if (r != 0) ConstantValue{ .int_val = @rem(l, r) } else null,
                        .star_star => ConstantValue{ .int_val = std.math.powi(i64, l, r) catch 0 },
                        .ampersand => ConstantValue{ .int_val = l & r },
                        .pipe => ConstantValue{ .int_val = l | r },
                        .caret => ConstantValue{ .int_val = l ^ r },
                        .less_less => ConstantValue{ .int_val = l << @intCast(@min(r, 63)) },
                        .greater_greater => ConstantValue{ .int_val = l >> @intCast(@min(r, 63)) },
                        .less => ConstantValue{ .bool_val = l < r },
                        .greater => ConstantValue{ .bool_val = l > r },
                        .less_equal => ConstantValue{ .bool_val = l <= r },
                        .greater_equal => ConstantValue{ .bool_val = l >= r },
                        .equal_equal, .equal_equal_equal => ConstantValue{ .bool_val = l == r },
                        .bang_equal, .bang_equal_equal => ConstantValue{ .bool_val = l != r },
                        .spaceship => ConstantValue{ .int_val = if (l < r) @as(i64, -1) else if (l > r) @as(i64, 1) else 0 },
                        else => null,
                    };
                }
                // 浮点运算
                if ((lhs.int_val != null or lhs.float_val != null) and (rhs.int_val != null or rhs.float_val != null)) {
                    const l: f64 = if (lhs.float_val) |f| f else @floatFromInt(lhs.int_val.?);
                    const r: f64 = if (rhs.float_val) |f| f else @floatFromInt(rhs.int_val.?);
                    break :blk_bin switch (bin.op) {
                        .plus => ConstantValue{ .float_val = l + r },
                        .minus => ConstantValue{ .float_val = l - r },
                        .asterisk => ConstantValue{ .float_val = l * r },
                        .slash => if (r != 0) ConstantValue{ .float_val = l / r } else null,
                        .star_star => ConstantValue{ .float_val = std.math.pow(f64, l, r) },
                        else => null,
                    };
                }
                // 字符串连接
                if (lhs.string_val != null and rhs.string_val != null and bin.op == .dot) {
                    const result = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lhs.string_val.?, rhs.string_val.? }) catch break :blk_bin null;
                    break :blk_bin ConstantValue{ .string_val = result };
                }
                // 布尔运算
                if (lhs.bool_val != null and rhs.bool_val != null) {
                    break :blk_bin switch (bin.op) {
                        .double_ampersand, .k_and => ConstantValue{ .bool_val = lhs.bool_val.? and rhs.bool_val.? },
                        .double_pipe, .k_or => ConstantValue{ .bool_val = lhs.bool_val.? or rhs.bool_val.? },
                        else => null,
                    };
                }
                break :blk_bin null;
            },
            .unary_expr => blk_un: {
                const un = node.data.unary_expr;
                const operand_node = self.getNode(un.expr) orelse break :blk_un null;
                const operand = self.getConstantValue(operand_node) orelse break :blk_un null;
                break :blk_un switch (un.op) {
                    .minus => if (operand.int_val) |v| ConstantValue{ .int_val = -%v } else if (operand.float_val) |v| ConstantValue{ .float_val = -v } else null,
                    // ★F-73 甲型补的第二形：一元 `+`（`public $p = +1.0;`）。运行期支 `:6320` 早就是
                    //   "unary plus is a no-op"，折叠支此前**没写** ⇒ 整条默认值折不出来而静默变 NULL。
                    //   ★刻意只做恒等：串操作数（`+"5"`）的类型转换是**表达式求值**那条路的既有范围，
                    //   不在本支扩大语义（要改就连 `.variable` 一起改，另案）。
                    .plus => operand,
                    .bang => if (operand.bool_val) |v| ConstantValue{ .bool_val = !v } else null,
                    .tilde => if (operand.int_val) |v| ConstantValue{ .int_val = ~v } else null,
                    else => null,
                };
            },
            .variable => blk_var: {
                // 支持全局预定义常量 (不带 $ 前缀的变量被当作常量处理)
                const var_name = self.getString(node.data.variable.name);
                if (var_name.len > 0 and var_name[0] != '$') {
                    // 可能是预定义常量
                    if (std.mem.eql(u8, var_name, "true")) break :blk_var ConstantValue{ .bool_val = true };
                    if (std.mem.eql(u8, var_name, "false")) break :blk_var ConstantValue{ .bool_val = false };
                    if (std.mem.eql(u8, var_name, "null")) break :blk_var ConstantValue{ .is_null = true };
                }
                break :blk_var null;
            },
            else => null,
        };
    }

    // ========================================================================
    // Helper Functions
    // ========================================================================

    /// Convert IR Type to ConcreteType
    fn irTypeToConcreteType(ir_type: Type) ConcreteType {
        return switch (ir_type) {
            .void => .void,
            .bool => .bool,
            .i64 => .int,
            .f64 => .float,
            .php_string => .string,
            .php_array => .array,
            .php_object => .object,
            .php_callable => .callable,
            .php_resource => .resource,
            else => .object,
        };
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "IRGenerator initialization" {
    const allocator = std.testing.allocator;

    var symbol_table = try SymbolTable.init(allocator);
    defer symbol_table.deinit();

    var diagnostics = DiagnosticEngine.init(allocator);
    defer diagnostics.deinit();

    var type_inferencer = TypeInferencer.init(allocator, &symbol_table, &diagnostics);

    var generator = IRGenerator.init(allocator, &symbol_table, &type_inferencer, &diagnostics);
    defer generator.deinit();

    try std.testing.expect(generator.module == null);
    try std.testing.expect(generator.current_function == null);
    try std.testing.expect(generator.current_block == null);
}

test "IRGenerator simple module generation" {
    const allocator = std.testing.allocator;

    var symbol_table = try SymbolTable.init(allocator);
    defer symbol_table.deinit();

    var diagnostics = DiagnosticEngine.init(allocator);
    defer diagnostics.deinit();

    var type_inferencer = TypeInferencer.init(allocator, &symbol_table, &diagnostics);

    var generator = IRGenerator.init(allocator, &symbol_table, &type_inferencer, &diagnostics);
    defer generator.deinit();

    // Create a simple AST with just a root node
    const nodes = [_]Node{
        .{
            .tag = .root,
            .main_token = .{ .tag = .eof, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .root = .{ .stmts = &.{} } },
        },
    };

    const string_table = [_][]const u8{};
    const source_buffer = "";

    const module = try generator.generate(&nodes, &string_table, source_buffer, "test_module", "test.php");
    defer {
        module.deinit();
        allocator.destroy(module);
    }

    try std.testing.expectEqualStrings("test_module", module.name);
    try std.testing.expectEqualStrings("test.php", module.source_file);
}

test "IRGenerator constant folding - integer addition" {
    const allocator = std.testing.allocator;

    var symbol_table = try SymbolTable.init(allocator);
    defer symbol_table.deinit();

    var diagnostics = DiagnosticEngine.init(allocator);
    defer diagnostics.deinit();

    var type_inferencer = TypeInferencer.init(allocator, &symbol_table, &diagnostics);

    var generator = IRGenerator.init(allocator, &symbol_table, &type_inferencer, &diagnostics);
    defer generator.deinit();

    // Create module for emitting instructions
    const module = try allocator.create(Module);
    module.* = Module.init(allocator, "test", "test.php");
    defer {
        module.deinit();
        allocator.destroy(module);
    }
    generator.module = module;

    // Create a dummy function and block for emitting instructions
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "test_func");
    defer {
        func.deinit();
        allocator.destroy(func);
    }
    generator.current_function = func;

    const block = try func.createBlock("entry");
    generator.current_block = block;

    // Create AST for: 2 + 3
    const nodes = [_]Node{
        // 0: root
        .{
            .tag = .root,
            .main_token = .{ .tag = .eof, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .root = .{ .stmts = &[_]Node.Index{1} } },
        },
        // 1: binary_expr (2 + 3)
        .{
            .tag = .binary_expr,
            .main_token = .{ .tag = .plus, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .binary_expr = .{ .lhs = 2, .op = .plus, .rhs = 3 } },
        },
        // 2: literal_int (2)
        .{
            .tag = .literal_int,
            .main_token = .{ .tag = .t_lnumber, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .literal_int = .{ .value = 2 } },
        },
        // 3: literal_int (3)
        .{
            .tag = .literal_int,
            .main_token = .{ .tag = .t_lnumber, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .literal_int = .{ .value = 3 } },
        },
    };

    const string_table = [_][]const u8{};

    // Set up generator with nodes
    generator.nodes = &nodes;
    generator.string_table = &string_table;

    // Test constant folding
    const folded = try generator.tryFoldBinaryExpr(&nodes[1]);
    try std.testing.expect(folded != null);
}

test "IRGenerator constant folding - string concatenation" {
    const allocator = std.testing.allocator;

    var symbol_table = try SymbolTable.init(allocator);
    defer symbol_table.deinit();

    var diagnostics = DiagnosticEngine.init(allocator);
    defer diagnostics.deinit();

    var type_inferencer = TypeInferencer.init(allocator, &symbol_table, &diagnostics);

    var generator = IRGenerator.init(allocator, &symbol_table, &type_inferencer, &diagnostics);
    defer generator.deinit();

    // Create module for string interning
    const module = try allocator.create(Module);
    module.* = Module.init(allocator, "test", "test.php");
    defer {
        module.deinit();
        allocator.destroy(module);
    }
    generator.module = module;

    // Create a dummy function and block for emitting instructions
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "test_func");
    defer {
        func.deinit();
        allocator.destroy(func);
    }
    generator.current_function = func;

    const block = try func.createBlock("entry");
    generator.current_block = block;

    // Create AST for: "hello" . " world"
    const string_table = [_][]const u8{ "hello", " world" };

    const nodes = [_]Node{
        // 0: binary_expr ("hello" . " world")
        .{
            .tag = .binary_expr,
            .main_token = .{ .tag = .dot, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .binary_expr = .{ .lhs = 1, .op = .dot, .rhs = 2 } },
        },
        // 1: literal_string ("hello")
        .{
            .tag = .literal_string,
            .main_token = .{ .tag = .t_string, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .literal_string = .{ .value = 0, .quote_type = .double } },
        },
        // 2: literal_string (" world")
        .{
            .tag = .literal_string,
            .main_token = .{ .tag = .t_string, .loc = .{ .start = 0, .end = 0 } },
            .data = .{ .literal_string = .{ .value = 1, .quote_type = .double } },
        },
    };

    generator.nodes = &nodes;
    generator.string_table = &string_table;

    // Test constant folding
    const folded = try generator.tryFoldBinaryExpr(&nodes[0]);
    try std.testing.expect(folded != null);
}

test "IRGenerator getConstantValue" {
    const allocator = std.testing.allocator;

    var symbol_table = try SymbolTable.init(allocator);
    defer symbol_table.deinit();

    var diagnostics = DiagnosticEngine.init(allocator);
    defer diagnostics.deinit();

    var type_inferencer = TypeInferencer.init(allocator, &symbol_table, &diagnostics);

    var generator = IRGenerator.init(allocator, &symbol_table, &type_inferencer, &diagnostics);
    defer generator.deinit();

    const string_table = [_][]const u8{"test"};
    generator.string_table = &string_table;

    // Test integer constant
    const int_node = Node{
        .tag = .literal_int,
        .main_token = .{ .tag = .t_lnumber, .loc = .{ .start = 0, .end = 0 } },
        .data = .{ .literal_int = .{ .value = 42 } },
    };
    const int_const = generator.getConstantValue(&int_node);
    try std.testing.expect(int_const != null);
    try std.testing.expectEqual(@as(i64, 42), int_const.?.int_val.?);

    // Test float constant
    const float_node = Node{
        .tag = .literal_float,
        .main_token = .{ .tag = .t_dnumber, .loc = .{ .start = 0, .end = 0 } },
        .data = .{ .literal_float = .{ .value = 3.14 } },
    };
    const float_const = generator.getConstantValue(&float_node);
    try std.testing.expect(float_const != null);
    try std.testing.expectEqual(@as(f64, 3.14), float_const.?.float_val.?);

    // Test null constant
    const null_node = Node{
        .tag = .literal_null,
        .main_token = .{ .tag = .k_null, .loc = .{ .start = 0, .end = 0 } },
        .data = .{ .none = {} },
    };
    const null_const = generator.getConstantValue(&null_node);
    try std.testing.expect(null_const != null);
    try std.testing.expect(null_const.?.is_null);
}
