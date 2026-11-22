//! Intermediate Representation (IR) for AOT Compiler
//!
//! This module defines the IR data structures used as an intermediate step
//! between the AST and LLVM code generation. The IR is in SSA (Static Single
//! Assignment) form to facilitate optimization and code generation.
//!
//! ## IR Structure
//!
//! - Module: Top-level container for a compilation unit
//! - Function: A PHP function or method
//! - BasicBlock: A sequence of instructions with a single entry and exit
//! - Instruction: A single operation in SSA form
//! - Register: An SSA value (assigned exactly once)
//! - Type: IR type system mapping PHP types

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostics = @import("diagnostics.zig");
const SourceLocation = Diagnostics.SourceLocation;

/// A compilation unit containing functions, globals, and type definitions
pub const Module = struct {
    allocator: Allocator,
    /// Module name (typically the source file name)
    name: []const u8,
    /// Source file path
    source_file: []const u8,
    /// All functions in this module
    functions: std.ArrayListUnmanaged(*Function),
    /// Global variables
    globals: std.ArrayListUnmanaged(*Global),
    /// Type definitions (classes, interfaces, etc.)
    types: std.ArrayListUnmanaged(*TypeDef),
    /// String table for interned strings
    string_table: std.ArrayListUnmanaged([]const u8),
    /// 类型推断结果：函数名 -> (寄存器ID -> 推断类型)
    inferred_types: std.StringHashMap(std.AutoHashMap(usize, Type)),
    /// 匿名类计数器
    next_anon_class_id: u32 = 0,
    /// ★F-35（R-334）：源文件 `declare(strict_types=1)` 位——返回值类型校验 strict/coerce 分流依据
    ///   （PHP 语义：strict_types 只允许文件首句 ⇒ 模块级单 bit 完备；parser 记录、irg 写入、nlk 读取）。
    strict_types: bool = false,
    /// ★AOT-CODEGEN-026：静态属性数组中的 PHP 文件路径候选（Composer `$files` 形态）。
    ///   多文件编译器据此把文件并入编译图，运行期 `require $var` 按路径分派到已编译单元。
    static_include_candidates: std.ArrayListUnmanaged([]const u8) = .empty,

    const Self = @This();

    /// Initialize a new module
    pub fn init(allocator: Allocator, name: []const u8, source_file: []const u8) Self {
        return .{
            .allocator = allocator,
            .name = name,
            .source_file = source_file,
            .functions = .empty,
            .globals = .empty,
            .types = .empty,
            .string_table = .empty,
            .inferred_types = std.StringHashMap(std.AutoHashMap(usize, Type)).init(allocator),
        };
    }

    /// Deinitialize and free all resources
    pub fn deinit(self: *Self) void {
        // 释放类型推断结果
        var iter = self.inferred_types.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.inferred_types.deinit();
        // Free functions
        for (self.functions.items) |func| {
            func.deinit();
            self.allocator.destroy(func);
        }
        self.functions.deinit(self.allocator);

        // Free globals
        for (self.globals.items) |global| {
            self.allocator.destroy(global);
        }
        self.globals.deinit(self.allocator);

        // Free type definitions
        for (self.types.items) |type_def| {
            self.allocator.destroy(type_def);
        }
        self.types.deinit(self.allocator);

        // Free string table contents
        for (self.string_table.items) |str| {
            self.allocator.free(str);
        }
        self.string_table.deinit(self.allocator);

        // ★AOT-CODEGEN-026：动态 include 候选路径
        for (self.static_include_candidates.items) |cand| {
            self.allocator.free(cand);
        }
        self.static_include_candidates.deinit(self.allocator);
    }

    /// Add a function to the module (replaces existing if duplicate name)
    pub fn addFunction(self: *Self, func: *Function) !void {
        for (self.functions.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing.name, func.name)) {
                self.functions.items[i] = func;
                return;
            }
        }
        try self.functions.append(self.allocator, func);
    }

    /// Add a global variable to the module
    pub fn addGlobal(self: *Self, global: *Global) !void {
        try self.globals.append(self.allocator, global);
    }

    /// Add a type definition to the module
    pub fn addTypeDef(self: *Self, type_def: *TypeDef) !void {
        try self.types.append(self.allocator, type_def);
    }

    /// Intern a string and return its ID
    pub fn internString(self: *Self, str: []const u8) !u32 {
        // Check if string already exists
        for (self.string_table.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, str)) {
                return @intCast(i);
            }
        }
        // Add new string (must dupe to ensure lifetime)
        const duped = try self.allocator.dupe(u8, str);
        try self.string_table.append(self.allocator, duped);
        return @intCast(self.string_table.items.len - 1);
    }

    /// Get a string by its ID
    pub fn getString(self: *const Self, id: u32) ?[]const u8 {
        if (id < self.string_table.items.len) {
            return self.string_table.items[id];
        }
        return null;
    }

    /// Find a function by name
    pub fn findFunction(self: *const Self, name: []const u8) ?*Function {
        for (self.functions.items) |func| {
            if (std.mem.eql(u8, func.name, name)) {
                return func;
            }
        }
        return null;
    }
};

/// A global variable definition
pub const Global = struct {
    /// Variable name
    name: []const u8,
    /// Variable type
    type_: Type,
    /// Initial value (if any)
    initializer: ?*Instruction,
    /// Whether this is a constant
    is_constant: bool,
    /// Source location
    location: SourceLocation,
};

/// A type definition (class, interface, trait)
pub const TypeDef = struct {
    /// Type name
    name: []const u8,
    /// Kind of type
    kind: Kind,
    /// Parent type (for inheritance)
    parent: ?[]const u8,
    /// Implemented interfaces
    interfaces: []const []const u8,
    /// Used traits (for classes/traits)
    traits: []const []const u8,
    /// Trait adaptations
    trait_adaptations: []const TraitAdaptation,
    /// Properties
    properties: []const Property,
    /// Methods defined by this type
    methods: []const Method,
    /// Constants
    constants: []const Constant,
    /// Enum cases (only for kind == .@"enum")
    enum_cases: []const EnumCase = &.{},
    /// Enum backing type name (e.g. "string", "int"; null for unit enums)
    backing_type: ?[]const u8 = null,
    /// Whether the class/enum is readonly
    is_readonly: bool = false,
    /// Whether the class is abstract
    is_abstract: bool = false,
    /// Whether the class is final
    is_final: bool = false,
    /// PHP attributes (#[...]) on this type
    attributes: []const Attribute = &.{},
    /// ★F-24d 第二段：true ⇒ 启动期（registerAllClasses）登记（对齐 PHP 早绑定）；
    ///   false ⇒ 延迟到声明语句位置登记（irg 发射 .class_decl 指令）。
    ///   默认 true（匿名类等非语句来源恒早绑定）；仅语句声明的 typedef 会被 irg 降级。
    early_bind: bool = true,
    /// Source location
    location: SourceLocation,

    pub const Kind = enum {
        class,
        interface,
        trait,
        @"enum",
        @"struct",
    };

    pub const Property = struct {
        name: []const u8,
        type_: Type,
        default_value: ?*Instruction,
        is_static: bool,
        visibility: Visibility,
        /// PHP 源码中声明的类型字符串（无类型声明时为 null）
        type_name: ?[]const u8 = null,
        /// 类型是否 nullable
        type_nullable: bool = false,
        /// 是否有默认值声明
        has_default: bool = false,
        /// 是否 readonly
        is_readonly: bool = false,
        /// PHP attributes (#[...]) on this property
        attributes: []const Attribute = &.{},
        /// ★F-73b：不可编译期折叠的默认值（如全局常量）→ 合成零参函数的 IR 名；
        /// 类注册期调用该函数求值。`default_value` 与 `default_func` 至多一个非空。
        default_func: ?[]const u8 = null,
    };

    pub const Method = struct {
        name: []const u8,
        visibility: Visibility,
        is_static: bool,
        is_abstract: bool = false,
        is_final: bool = false,
        param_count: u16 = 0,
        required_params: u16 = 0,
        param_names: []const []const u8 = &.{},
        /// 参数类型字符串列表，与 param_names 一一对应（无类型声明时为空字符串）
        param_types: []const []const u8 = &.{},
        /// 参数是否允许 null（nullable 类型或无类型声明）
        param_nullable: []const bool = &.{},
        /// ★F-155：参数是否变参（与 param_names 同序）
        param_variadic: []const bool = &.{},
        /// AOT-CODEGEN-012 F-118：与 `param_names` 同序的**默认值常量指令**（折叠不出常量则为 null）。
        /// 形状照 `Property.default_value: ?*Instruction`（:205），发射期共用同一条常量序列化支。
        param_defaults: []const ?*Instruction = &.{},
        /// ★F-118b（R-246）：与 `param_defaults` 同序的合成求值函数名（仅“折叠不出”的默认值非空）；
        /// ReflectionParameter::getDefaultValue() 每次调用都重新求值（PHP 的 `new` 初始化器每人一份）。
        param_default_funcs: []const ?[]const u8 = &.{},
        /// 返回类型字符串（无返回类型声明时为 null）
        return_type: ?[]const u8 = null,
        /// 返回类型是否 nullable
        return_nullable: bool = false,
        /// PHP attributes (#[...]) on this method
        attributes: []const Attribute = &.{},
    };

    pub const Constant = struct {
        name: []const u8,
        value: ConstantValue,
        visibility: Visibility,
        /// ★F-95-c-b：初始化器不可编译期折叠（如 `const A = E_ALL;`）时，类注册期调用该合成函数求值。
        /// 非空时 `value` 仅为占位（`.null`），注册器必须走工厂。
        default_func: ?[]const u8 = null,
    };

    pub const ConstantValue = union(enum) {
        int: i64,
        float: f64,
        string: []const u8,
        bool: bool,
        null: void,
        array: []const ArrayConstElement,
    };

    pub const ArrayConstElement = struct {
        key: ?ConstantValue = null,
        value: ConstantValue,
    };

    pub const Visibility = enum {
        public,
        protected,
        private,
    };

    pub const TraitMethodRef = struct {
        trait_name: ?[]const u8 = null,
        method_name: []const u8,
    };

    /// An enum case declaration
    pub const EnumCase = struct {
        name: []const u8,
        value: ?ConstantValue = null,
    };

    /// PHP attribute (#[...]) on a class/method/property
    pub const Attribute = struct {
        name: []const u8,
        args: []const []const u8 = &.{},
    };

    pub const TraitAdaptation = union(enum) {
        insteadof: struct {
            preferred: TraitMethodRef,
            excluded_traits: []const []const u8,
        },
        alias: struct {
            original: TraitMethodRef,
            alias: ?[]const u8 = null,
            visibility: ?Visibility = null,
        },
    };
};

/// A function in the IR
pub const Function = struct {
    allocator: Allocator,
    /// Function name
    name: []const u8,
    /// Whether the name was allocated (needs to be freed)
    name_owned: bool = false,
    /// Function parameters
    params: std.ArrayListUnmanaged(Parameter),
    /// Return type
    return_type: Type,
    /// Basic blocks (first block is entry)
    blocks: std.ArrayListUnmanaged(*BasicBlock),
    /// Whether this function is exported (callable from outside)
    is_exported: bool,
    register_at_startup: bool = true,
    /// Whether this is a method
    is_method: bool,
    /// Class name if this is a method
    class_name: ?[]const u8,
    /// Source location
    location: SourceLocation,
    /// Next register ID for SSA
    next_register_id: u32,
    /// Whether this function has multi-level break/continue (requires state machine)
    has_multi_level_break: bool = false,
    /// Global variables used in this function
    global_vars: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Reference parameter indices (0-based)
    ref_params: std.ArrayListUnmanaged(u32) = .empty,
    /// 参数索引集合（0-based），这些参数的数组值不会被修改，可跳过 COW 检查
    cow_skip_params: std.AutoHashMapUnmanaged(u32, void) = .{},
    /// Whether this function is a generator (contains yield)
    is_generator: bool = false,
    /// Whether this function/method returns by reference (&getRef)
    returns_reference: bool = false,
    /// PHP variable register ID → variable name (survives optimization)
    var_names: std.AutoHashMapUnmanaged(u32, []const u8) = .{},
    /// ★AOT-CODEGEN-025 D1：mem2reg 后仍「被 PHP 变量持有」的值寄存器。
    /// 变量被提升后没有 home 槽，值寄存器与临时量无法区分；
    /// codegen 的 liveness 提前归还不得释放这些寄存器（否则变量在最后一次使用即析构，
    /// 与 PHP「活到作用域退出」不符）。由 mem2reg 在替代 load/建 phi 时登记。
    var_owned_regs: std.AutoHashMapUnmanaged(u32, void) = .{},
    /// 参数类型字符串列表（与 params 一一对应，无类型声明时为空字符串）
    param_types: []const []const u8 = &.{},
    /// 参数是否允许 null
    param_nullable: []const bool = &.{},
    /// 参数名称列表（与 params 一一对应）
    param_names: []const []const u8 = &.{},
    /// PHP 返回类型声明字符串（无返回类型声明时为 null）
    php_return_type: ?[]const u8 = null,
    /// PHP 返回类型是否 nullable
    php_return_nullable: bool = false,
    /// AST 函数体节点索引（由 ir_generator 设置，供 AST-direct 代码生成使用）
    ast_body: u32 = 0,

    const Self = @This();

    /// Initialize a new function
    pub fn init(allocator: Allocator, name: []const u8) Self {
        return .{
            .allocator = allocator,
            .name = name,
            .params = .empty,
            .return_type = .void,
            .blocks = .empty,
            .is_exported = false,
            .register_at_startup = true,
            .is_method = false,
            .class_name = null,
            .location = .{},
            .next_register_id = 0,
        };
    }

    /// Deinitialize and free resources
    pub fn deinit(self: *Self) void {
        // 释放name（如果是分配的）
        if (self.name_owned) {
            self.allocator.free(self.name);
        }

        self.params.deinit(self.allocator);
        for (self.blocks.items) |block| {
            block.deinit();
            self.allocator.destroy(block);
        }
        self.blocks.deinit(self.allocator);
        self.global_vars.deinit(self.allocator);
        self.ref_params.deinit(self.allocator);
        self.cow_skip_params.deinit(self.allocator);
        self.var_names.deinit(self.allocator);
        self.var_owned_regs.deinit(self.allocator);
    }

    /// Add a parameter
    pub fn addParam(self: *Self, param: Parameter) !void {
        try self.params.append(self.allocator, param);
    }

    /// Create a new basic block
    pub fn createBlock(self: *Self, label: []const u8) !*BasicBlock {
        const label_copy = try self.allocator.dupe(u8, label);
        const block = try self.allocator.create(BasicBlock);
        block.* = BasicBlock.init(self.allocator, label_copy, @intCast(self.blocks.items.len));
        try self.blocks.append(self.allocator, block);
        return block;
    }

    /// Get the entry block
    pub fn getEntryBlock(self: *const Self) ?*BasicBlock {
        if (self.blocks.items.len > 0) {
            return self.blocks.items[0];
        }
        return null;
    }

    /// Allocate a new register
    pub fn newRegister(self: *Self, type_: Type) Register {
        const reg = Register{
            .id = self.next_register_id,
            .type_ = type_,
        };
        self.next_register_id += 1;
        return reg;
    }

    /// Get the next available register ID (for optimizer inlining)
    pub fn getNextRegisterId(self: *const Self) u32 {
        return self.next_register_id;
    }
};

/// A function parameter
pub const Parameter = struct {
    /// Parameter name
    name: []const u8,
    /// Parameter type
    type_: Type,
    /// Whether this parameter has a default value
    has_default: bool,
    /// Whether this is a variadic parameter
    is_variadic: bool,
    /// Whether this is passed by reference
    is_reference: bool,
    /// AOT-CODEGEN-012 F-118：默认值的**常量指令**（折叠不出常量则为 null）。
    /// 带默认值 ⇒ 与 `TypeDef.Method.param_defaults` 同口径；缺失即不猜。
    default_value: ?*Instruction = null,
    /// ★F-155（R-249）：不可折叠默认值的合成求值函数名（函数级反射按次求值）。
    default_func: ?[]const u8 = null,
};

/// 循环元数据 - 为循环块提供显式的结构化引用
/// 替代基于 label 字符串匹配的隐式推断
pub const LoopMetadata = struct {
    /// 循环头块（包含条件判断）
    header: ?*BasicBlock = null,
    /// 循环体入口块
    body: ?*BasicBlock = null,
    /// 循环回边块（latch，包含递增逻辑）
    latch: ?*BasicBlock = null,
    /// 循环出口块
    exit: ?*BasicBlock = null,
    /// 循环嵌套深度（0 = 非循环，1 = 最外层）
    depth: u32 = 0,
    /// 该块在循环中的角色
    role: Role = .none,
    /// 父循环的 header（用于嵌套循环回溯）
    parent_header: ?*BasicBlock = null,

    pub const Role = enum {
        none,
        header,
        body,
        latch,
        exit,
        init,
    };

    /// 检查此块是否属于某个循环
    pub fn isInLoop(self: *const LoopMetadata) bool {
        return self.depth > 0;
    }
};

/// A basic block - a sequence of instructions with single entry/exit
pub const BasicBlock = struct {
    allocator: Allocator,
    /// Block label (for jumps)
    label: []const u8,
    /// Block index in function (for analysis)
    index: u32,
    /// Instructions in this block
    instructions: std.ArrayListUnmanaged(*Instruction),
    /// Block terminator (branch, return, etc.)
    terminator: ?Terminator,
    /// Predecessor blocks (for phi nodes)
    predecessors: std.ArrayListUnmanaged(*BasicBlock),
    /// Successor blocks
    successors: std.ArrayListUnmanaged(*BasicBlock),
    /// Exception handler block (if any)
    exception_handler: ?*BasicBlock,
    /// 循环元数据（由 analysis pass 填充）
    loop_metadata: LoopMetadata = .{},

    const Self = @This();

    /// Initialize a new basic block
    pub fn init(allocator: Allocator, label: []const u8, index: u32) Self {
        return .{
            .allocator = allocator,
            .label = label,
            .index = index,
            .instructions = .empty,
            .terminator = null,
            .predecessors = .empty,
            .successors = .empty,
            .exception_handler = null,
            .loop_metadata = .{},
        };
    }

    /// Deinitialize and free resources
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.label);
        for (self.instructions.items) |inst| {
            inst.deinit(self.allocator);
            self.allocator.destroy(inst);
        }
        self.instructions.deinit(self.allocator);
        self.predecessors.deinit(self.allocator);
        self.successors.deinit(self.allocator);
    }

    /// Append an instruction to this block
    pub fn appendInstruction(self: *Self, inst: *Instruction) !void {
        try self.instructions.append(self.allocator, inst);
    }

    /// Set the terminator for this block
    pub fn setTerminator(self: *Self, term: Terminator) void {
        self.terminator = term;
    }

    /// Check if this block is terminated
    pub fn isTerminated(self: *const Self) bool {
        return self.terminator != null;
    }

    /// Add a predecessor block
    pub fn addPredecessor(self: *Self, pred: *BasicBlock) !void {
        try self.predecessors.append(self.allocator, pred);
    }

    /// Add a successor block
    pub fn addSuccessor(self: *Self, succ: *BasicBlock) !void {
        try self.successors.append(self.allocator, succ);
    }
};

/// An SSA register (value)
pub const Register = struct {
    /// Unique register ID within a function
    id: u32,
    /// Type of the value in this register
    type_: Type,

    /// Format register for display
    pub fn format(
        self: Register,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("%{d}", .{self.id});
    }

    /// Check if two registers are equal
    pub fn eql(self: Register, other: Register) bool {
        return self.id == other.id;
    }
};

/// Block terminator - how control flow leaves a basic block
pub const Terminator = union(enum) {
    /// Return from function
    ret: ?Register,
    /// Unconditional branch
    br: *BasicBlock,
    /// Conditional branch
    cond_br: struct {
        cond: Register,
        then_block: *BasicBlock,
        else_block: *BasicBlock,
    },
    /// Switch statement
    switch_: struct {
        value: Register,
        cases: []const SwitchCase,
        default: *BasicBlock,
    },
    /// Unreachable (for dead code)
    unreachable_: void,
    /// Throw exception
    throw: Register,

    pub const SwitchCase = struct {
        value: i64,
        block: *BasicBlock,
        source_line: u32 = 0,
    };
};

/// IR Type system
pub const Type = union(enum) {
    /// Void type (no value)
    void: void,
    /// Boolean type
    bool: void,
    /// 64-bit signed integer
    i64: void,
    /// 64-bit floating point
    f64: void,
    /// Pointer to another type
    ptr: *const Type,
    /// Dynamic PHP value (tagged union)
    php_value: void,
    /// PHP string
    php_string: void,
    /// PHP array
    php_array: void,
    /// PHP object with class name
    php_object: []const u8,
    /// PHP resource
    php_resource: void,
    /// PHP callable
    php_callable: void,
    /// Function type
    function: FunctionType,
    /// Nullable type
    nullable: *const Type,

    pub const FunctionType = struct {
        params: []const Type,
        return_type: *const Type,
    };

    /// Check if two types are equal
    pub fn eql(self: Type, other: Type) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        switch (self) {
            .ptr => |inner| return inner.eql(other.ptr.*),
            .php_object => |name| return std.mem.eql(u8, name, other.php_object),
            .nullable => |inner| return inner.eql(other.nullable.*),
            .function => |func| {
                if (func.params.len != other.function.params.len) return false;
                if (!func.return_type.eql(other.function.return_type.*)) return false;
                for (func.params, 0..) |p, i| {
                    if (!p.eql(other.function.params[i])) return false;
                }
                return true;
            },
            else => return true,
        }
    }

    /// Check if this type is a PHP dynamic type
    pub fn isDynamic(self: Type) bool {
        return switch (self) {
            .php_value, .php_string, .php_array, .php_object, .php_resource, .php_callable => true,
            else => false,
        };
    }

    /// Check if this type is a primitive type
    pub fn isPrimitive(self: Type) bool {
        return switch (self) {
            .void, .bool, .i64, .f64 => true,
            else => false,
        };
    }

    /// Get the size of this type in bytes (for code generation)
    pub fn sizeOf(self: Type) usize {
        return switch (self) {
            .void => 0,
            .bool => 1,
            .i64 => 8,
            .f64 => 8,
            .ptr => 8, // 64-bit pointers
            .php_value => 24, // tag + data + refcount
            .php_string => 8, // pointer
            .php_array => 8, // pointer
            .php_object => 8, // pointer
            .php_resource => 8, // pointer
            .php_callable => 8, // pointer
            .function => 8, // function pointer
            .nullable => |inner| inner.sizeOf(),
        };
    }

    /// Format type for display
    pub fn format(
        self: Type,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            .void => try writer.writeAll("void"),
            .bool => try writer.writeAll("bool"),
            .i64 => try writer.writeAll("i64"),
            .f64 => try writer.writeAll("f64"),
            .ptr => |inner| {
                try writer.writeAll("*");
                try inner.format("", .{}, writer);
            },
            .php_value => try writer.writeAll("PHPValue"),
            .php_string => try writer.writeAll("PHPString"),
            .php_array => try writer.writeAll("PHPArray"),
            .php_object => |name| try writer.print("PHPObject<{s}>", .{name}),
            .php_resource => try writer.writeAll("PHPResource"),
            .php_callable => try writer.writeAll("PHPCallable"),
            .function => try writer.writeAll("fn(...)"),
            .nullable => |inner| {
                try writer.writeAll("?");
                try inner.format("", .{}, writer);
            },
        }
    }
};

/// An SSA instruction
pub const Instruction = struct {
    /// Result register (null for void operations)
    result: ?Register,
    /// Operation
    op: Op,
    /// Source location for debugging
    location: SourceLocation,

    /// Deinitialize instruction and free resources
    pub fn deinit(self: *Instruction, allocator: Allocator) void {
        switch (self.op) {
            .call => |op| allocator.free(op.args),
            .call_indirect => |op| allocator.free(op.args),
            .method_call => |op| allocator.free(op.args),
            .new_object => |op| allocator.free(op.args),
            // ★R-344a：ctor_call 的 args 同为堆切片；new_alloc 无堆载荷
            .ctor_call => |op| allocator.free(op.args),
            .phi => |op| allocator.free(op.incoming),
            .interpolate => |op| allocator.free(op.parts),
            .static_method_call => |op| allocator.free(op.args),
            .closure_new => |op| allocator.free(op.captures),
            .parent_call => |op| allocator.free(op.args),
            else => {},
        }
    }

    /// Instruction operations
    pub const Op = union(enum) {
        // ============ Arithmetic Operations ============
        /// Integer/float addition
        add: BinaryOp,
        /// Integer/float subtraction
        sub: BinaryOp,
        /// Integer/float multiplication
        mul: BinaryOp,
        /// Integer/float division
        div: BinaryOp,
        /// Integer modulo
        mod: BinaryOp,
        /// Negation
        neg: UnaryOp,
        /// Power (exponentiation)
        pow: BinaryOp,

        // ============ Bitwise Operations ============
        /// Bitwise AND
        bit_and: BinaryOp,
        /// Bitwise OR
        bit_or: BinaryOp,
        /// Bitwise XOR
        bit_xor: BinaryOp,
        /// Bitwise NOT
        bit_not: UnaryOp,
        /// Left shift
        shl: BinaryOp,
        /// Right shift
        shr: BinaryOp,

        // ============ Comparison Operations ============
        /// Equal
        eq: BinaryOp,
        /// Not equal
        ne: BinaryOp,
        /// Less than
        lt: BinaryOp,
        /// Less than or equal
        le: BinaryOp,
        /// Greater than
        gt: BinaryOp,
        /// Greater than or equal
        ge: BinaryOp,
        /// Identical (===)
        identical: BinaryOp,
        /// Not identical (!==)
        not_identical: BinaryOp,
        /// Spaceship operator (<=>)
        spaceship: BinaryOp,

        // ============ Logical Operations ============
        /// Logical AND
        and_: BinaryOp,
        /// Logical OR
        or_: BinaryOp,
        /// Logical XOR
        xor_: BinaryOp,
        /// Logical NOT
        not: UnaryOp,

        // ============ Memory Operations ============
        /// Allocate stack space
        alloca: AllocaOp,
        /// Load from memory
        load: LoadOp,
        /// Store to memory
        store: StoreOp,
        /// Create a reference to memory
        make_ref: MakeRefOp,

        // ============ Constants ============
        /// Integer constant
        const_int: i64,
        /// Float constant
        const_float: f64,
        /// Boolean constant
        const_bool: bool,
        /// String constant (string table ID)
        const_string: u32,
        /// Null constant
        const_null: void,
        /// Missing argument sentinel (used for named args holes)
        const_missing: void,
        /// Constant array with elements (for non-empty array property defaults)
        const_array: []const TypeDef.ArrayConstElement,

        // ============ Function Operations ============
        /// Function call
        call: CallOp,
        /// Indirect call (through function pointer)
        call_indirect: CallIndirectOp,

        // ============ Type Operations ============
        /// Type cast
        cast: CastOp,
        /// Move (copy register value, used to replace redundant casts)
        move: UnaryOp,
        /// Runtime type check
        type_check: TypeCheckOp,
        /// Get type tag of PHP value
        get_type: UnaryOp,
        /// instanceof operator
        instanceof: InstanceOfOp,

        // ============ Global Variable Operations ============
        /// Get global variable
        global_get: GlobalVarOp,
        /// Set global variable
        global_set: GlobalVarOp,
        /// Unset global variable
        global_unset: struct { name: Register },
        /// Get global variable dynamically (variable variable)
        global_get_dynamic: struct {
            name_reg: Register,
            /// ★告警语义：`via_globals=true` ⇒ 缺失时发「Undefined global variable $x」
            /// （`$GLOBALS[k]` 读），否则「Undefined variable $x」（`$$name` 等）。
            via_globals: bool = false,
            /// ★AOT-CODEGEN-026：empty/isset 语境的静默读（缺失不告警）。
            no_warn: bool = false,
        },
        /// Set global variable dynamically (variable variable)
        global_set_dynamic: struct { name_reg: Register, value: Register },
        /// Bind global variable reference: $target = &$source
        global_ref_bind: struct { target: []const u8, source: []const u8 },

        // ============ PHP Array Operations ============
        /// Create new array
        array_new: ArrayNewOp,
        /// Get array element
        array_get: ArrayGetOp,
        /// Set array element
        array_set: ArraySetOp,
        /// Set nested array element (supports auto-vivification)
        array_set_nested: ArraySetNestedOp,
        /// Ensure array element exists (auto-vivification), returns the sub-array
        array_ensure: ArrayGetOp,
        /// Push to array
        array_push: ArrayPushOp,
        /// Get array count
        array_count: UnaryOp,
        /// Check if key exists
        array_key_exists: ArrayKeyExistsOp,
        /// Unset array element
        array_unset: ArrayUnsetOp,

        // ============ PHP String Operations ============
        /// String concatenation
        concat: BinaryOp,
        /// Get string length
        strlen: UnaryOp,
        /// String interpolation
        interpolate: InterpolateOp,

        // ============ PHP Object Operations ============
        /// Create new object
        new_object: NewObjectOp,
        /// ★R-344a：`new` 三阶段拆分——裸分配（先于实参求值）
        new_alloc: NewAllocOp,
        /// ★R-344a：`new` 三阶段拆分——构造器调用（后于实参求值）
        ctor_call: CtorCallOp,
        /// Get object property
        property_get: PropertyGetOp,
        /// Set object property
        property_set: PropertySetOp,
        /// Call object method
        method_call: MethodCallOp,
        /// Clone object
        clone: UnaryOp,
        /// Static method call
        static_method_call: StaticMethodCallOp,
        /// Static property get
        static_property_get: StaticPropertyGetOp,
        /// Static property set
        static_property_set: StaticPropertySetOp,
        /// Create closure
        closure_new: ClosureNewOp,
        /// Bind closure to object ($this)
        closure_bind: ClosureBindOp,
        /// Check interface implementation
        implements_interface: ImplementsInterfaceOp,
        /// Get parent class
        parent_call: ParentCallOp,
        /// ★F-24d 第二段：延迟类登记 —— 在声明语句位置调用 per-class 登记函数
        ///   （条件/函数内声明、implements/use-trait/enum、父编译期不可解析 ⇒ 不在启动期登记）。
        ///   载荷 = module.types 下标；登记函数内部含缺父/缺接口的可捕获 Error 抛出。
        class_decl: u32,

        // ============ PHP Value Operations ============
        /// Create PHP value from primitive
        box: BoxOp,
        /// Extract primitive from PHP value
        unbox: UnboxOp,
        /// Increment reference count
        retain: UnaryOp,
        /// Decrement reference count
        release: UnaryOp,
        /// Unset variable (release and set to null)
        unset_var: UnaryOp,

        // ============ Control Flow ============
        /// Phi node (SSA)
        phi: PhiOp,
        /// Select (conditional move)
        select: SelectOp,

        // ============ Exception Handling ============
        /// Begin try block
        try_begin: void,
        /// End try block
        try_end: void,
        /// Catch exception
        catch_: CatchOp,
        /// Get current exception
        get_exception: void,
        /// Peek current exception (does not consume)
        peek_exception: void,
        /// Clear current exception
        clear_exception: void,

        // ============ Concurrency Operations ============
        /// Acquire mutex lock
        mutex_lock: void,
        /// Release mutex lock
        mutex_unlock: void,
        /// Create new mutex
        mutex_new: void,
        /// Spawn goroutine/coroutine
        go_spawn: GoSpawnOp,
        /// Create channel
        channel_new: ChannelNewOp,
        /// Send to channel
        channel_send: ChannelSendOp,
        /// Receive from channel
        channel_recv: ChannelRecvOp,
        /// Close channel
        channel_close: UnaryOp,
        /// Select on multiple channels
        select_: SelectChannelOp,
        /// Await async result
        await_: UnaryOp,

        // ============ Debugging ============
        /// Debug print
        debug_print: UnaryOp,
        /// No operation (placeholder for removed instructions)
        nop: void,
        /// Get function parameter
        param: ParamOp,
        /// Get captured variable
        capture_get: CaptureGetOp,
        /// Get argument count
        arg_count: void,
        /// Check whether argument at index is present and not missing
        has_arg: HasArgOp,

        // ============ Generator Operations ============
        /// Yield a value (key, value) from generator
        yield_val: YieldOp,
        /// Yield from another generator/iterable
        yield_from: UnaryOp,
    };

    /// Parameter operation
    pub const ParamOp = struct {
        index: u32,
        name: []const u8,
    };

    /// Capture get operation
    pub const CaptureGetOp = struct {
        index: u32,
        name: []const u8,
        by_ref: bool = false,
    };

    pub const HasArgOp = struct {
        index: u32,
    };

    /// Yield operation (generator)
    pub const YieldOp = struct {
        key: ?Register,
        value: ?Register,
    };

    /// Binary operation operands
    pub const BinaryOp = struct {
        lhs: Register,
        rhs: Register,
    };

    /// Unary operation operand
    pub const UnaryOp = struct {
        operand: Register,
    };

    /// Stack allocation
    pub const AllocaOp = struct {
        type_: Type,
        count: u32, // Number of elements (for arrays)
        no_optimize: bool = false, // Prevent mem2reg optimization
        var_name: []const u8 = "", // PHP variable name (e.g. "$v1")
    };

    /// Load from memory
    pub const LoadOp = struct {
        ptr: Register,
        type_: Type,
        no_deref: bool = false, // true 时不通过 val_deref 解引用（用于 byref 写回）
    };

    /// Store to memory
    pub const StoreOp = struct {
        ptr: Register,
        value: Register,
        through_ref: bool = false, // true 时通过 *Value 指针写入（引用参数的 array_push/array_set COW 写回）
        no_cow: bool = false, // true 时跳过 val_assign COW（引用赋值 $ref = &$this->prop 共享 PHPArray）
    };

    /// Create reference to memory
    pub const MakeRefOp = struct {
        ptr: Register,
        cow: bool = false, // true 时在 make_ref 前对共享数组执行 COW 克隆（闭包捕获场景）
    };

    /// Function call
    pub const CallOp = struct {
        /// Function name
        func_name: []const u8,
        /// Arguments
        args: []const Register,
        /// Return type
        return_type: Type,
    };

    /// Indirect function call
    pub const CallIndirectOp = struct {
        /// Function pointer
        func_ptr: Register,
        /// Arguments
        args: []const Register,
        /// Return type
        return_type: Type,
    };

    /// Type cast
    pub const CastOp = struct {
        value: Register,
        from_type: Type,
        to_type: Type,
    };

    /// Global variable operation
    pub const GlobalVarOp = struct {
        /// Variable name (with $ prefix)
        name: []const u8,
        /// Value register (for global_set)
        value: ?Register = null,
        /// ★F-146-c：按引用传参的初始化读**不发 Undefined variable**（PHP 语义：传引用创建变量）。
        ///   发射侧据此走 `getGlobalVarNoWarn`。
        no_warn: bool = false,
    };

    /// Runtime type check
    pub const TypeCheckOp = struct {
        value: Register,
        expected_type: Type,
    };

    /// instanceof operator
    pub const InstanceOfOp = struct {
        object: Register,
        class_name: Register,
    };

    /// Create new array
    pub const ArrayNewOp = struct {
        /// Initial capacity
        capacity: u32,
    };

    /// Array get operation
    pub const ArrayGetOp = struct {
        array: Register,
        key: Register,
        get_ref: bool = false,
    };

    /// Array set operation
    pub const ArraySetOp = struct {
        array: Register,
        key: Register,
        value: Register,
    };

    /// Nested array set operation (supports auto-vivification)
    /// Example: $matrix[$i][$j] = value
    pub const ArraySetNestedOp = struct {
        outer_array: Register,
        outer_key: Register,
        inner_key: Register,
        value: Register,
    };

    /// Array push operation
    pub const ArrayPushOp = struct {
        array: Register,
        value: Register,
        /// 保留 Ref 值（不解引用），用于闭包 use(&$var) 捕获
        preserve_ref: bool = false,
    };

    /// Array key exists check
    pub const ArrayKeyExistsOp = struct {
        array: Register,
        key: Register,
    };

    /// Array unset operation
    pub const ArrayUnsetOp = struct {
        array: Register,
        key: Register,
    };

    /// String interpolation
    pub const InterpolateOp = struct {
        parts: []const Register,
    };

    /// Create new object
    pub const NewObjectOp = struct {
        class_name: []const u8,
        args: []const Register,
    };

    /// ★R-344a（§269.6）：`new` 三阶段拆分（对齐 PHP 的 NEW→实参求值→DO_FCALL 顺序）。
    ///   第一阶段：类解析 + 实例化性检查（不存在/接口/trait/enum/abstract，全部可捕获 Error）
    ///   + 裸分配（对象 id 在此烧掉）——先于实参求值。
    pub const NewAllocOp = struct {
        class_name: []const u8,
    };

    /// 第三阶段：构造器调用（可见性检查 + invoke）。对象寄存器归生成码所有，
    ///   构造器抛错时**不**由运行时归还（与组合通道 php_object_new_with_constructor 不同）。
    pub const CtorCallOp = struct {
        object: Register,
        args: []const Register,
    };

    /// Property get operation
    pub const PropertyGetOp = struct {
        object: Register,
        property_name: []const u8,
    };

    /// Property set operation
    pub const PropertySetOp = struct {
        object: Register,
        property_name: []const u8,
        value: Register,
    };

    /// Method call operation
    pub const MethodCallOp = struct {
        object: Register,
        method_name: []const u8,
        args: []const Register,
    };

    /// Instanceof check
    /// Static method call
    pub const StaticMethodCallOp = struct {
        class_name: []const u8,
        method_name: []const u8,
        args: []const Register,
    };

    /// Static property get
    pub const StaticPropertyGetOp = struct {
        class_name: []const u8,
        property_name: []const u8,
    };

    /// Static property set
    pub const StaticPropertySetOp = struct {
        class_name: []const u8,
        property_name: []const u8,
        value: Register,
    };

    /// Create closure
    pub const ClosureNewOp = struct {
        func_ptr: Register,
        captures: []const Register,
        param_count: u8,
        required_params: u8 = 0,
    };

    /// Bind closure to object
    pub const ClosureBindOp = struct {
        closure: Register,
        object: Register,
    };

    /// Check interface implementation
    pub const ImplementsInterfaceOp = struct {
        object: Register,
        interface_name: []const u8,
    };

    /// Parent method call
    pub const ParentCallOp = struct {
        object: Register,
        method_name: []const u8,
        args: []const Register,
    };

    /// Box primitive to PHP value
    pub const BoxOp = struct {
        value: Register,
        from_type: Type,
    };

    /// Unbox PHP value to primitive
    pub const UnboxOp = struct {
        value: Register,
        to_type: Type,
    };

    /// Phi node for SSA
    pub const PhiOp = struct {
        /// Incoming values from predecessor blocks
        incoming: []const PhiIncoming,
    };

    pub const PhiIncoming = struct {
        value: Register,
        block: *BasicBlock,
    };

    /// Select operation (conditional move)
    pub const SelectOp = struct {
        cond: Register,
        then_value: Register,
        else_value: Register,
    };

    /// Catch exception
    pub const CatchOp = struct {
        exception_type: ?[]const u8,
    };

    /// Spawn goroutine/coroutine
    pub const GoSpawnOp = struct {
        func_name: []const u8,
        args: []const Register,
    };

    /// Create channel
    pub const ChannelNewOp = struct {
        buffer_size: u32,
        elem_type: Type,
    };

    /// Send to channel
    pub const ChannelSendOp = struct {
        channel: Register,
        value: Register,
    };

    /// Receive from channel
    pub const ChannelRecvOp = struct {
        channel: Register,
    };

    /// Select on multiple channels
    pub const SelectChannelOp = struct {
        cases: []const SelectCase,
        has_default: bool,
    };

    pub const SelectCase = struct {
        channel: Register,
        is_send: bool,
        value: ?Register,
        block: *BasicBlock,
    };
};

// ============================================================================
// IR Serialization / Pretty Printing (for --dump-ir)
// ============================================================================

/// IR Printer for debugging and --dump-ir output
pub const IRPrinter = struct {
    list: *std.ArrayListUnmanaged(u8),
    allocator: Allocator,
    indent_level: u32,

    const Self = @This();

    /// Initialize printer with an ArrayListUnmanaged and allocator
    pub fn initUnmanaged(list: *std.ArrayListUnmanaged(u8), allocator: Allocator) Self {
        return .{
            .list = list,
            .allocator = allocator,
            .indent_level = 0,
        };
    }

    /// Write bytes to the list
    fn write(self: *Self, bytes: []const u8) !void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    /// Write a formatted string
    fn print(self: *Self, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        const result = std.fmt.bufPrint(&buf, fmt, args) catch |err| switch (err) {
            error.NoSpaceLeft => {
                // For larger strings, allocate
                const str = try std.fmt.allocPrint(self.allocator, fmt, args);
                defer self.allocator.free(str);
                try self.list.appendSlice(self.allocator, str);
                return;
            },
        };
        try self.list.appendSlice(self.allocator, result);
    }

    /// Print entire module
    pub fn printModule(self: *Self, module: *const Module) !void {
        try self.print("; Module: {s}\n", .{module.name});
        try self.print("; Source: {s}\n\n", .{module.source_file});

        // Print type definitions
        if (module.types.items.len > 0) {
            try self.write("; Type Definitions\n");
            for (module.types.items) |type_def| {
                try self.printTypeDef(type_def);
            }
            try self.write("\n");
        }

        // Print globals
        if (module.globals.items.len > 0) {
            try self.write("; Global Variables\n");
            for (module.globals.items) |global| {
                try self.printGlobal(global);
            }
            try self.write("\n");
        }

        // Print functions
        for (module.functions.items) |func| {
            try self.printFunction(func);
            try self.write("\n");
        }
    }

    /// Print a type definition
    fn printTypeDef(self: *Self, type_def: *const TypeDef) !void {
        const kind_str = switch (type_def.kind) {
            .class => "class",
            .interface => "interface",
            .trait => "trait",
            .@"enum" => "enum",
            .@"struct" => "struct",
        };
        try self.print("{s} {s}", .{ kind_str, type_def.name });

        if (type_def.parent) |parent| {
            try self.print(" extends {s}", .{parent});
        }

        if (type_def.interfaces.len > 0) {
            try self.write(" implements ");
            for (type_def.interfaces, 0..) |iface, i| {
                if (i > 0) try self.write(", ");
                try self.print("{s}", .{iface});
            }
        }

        if (type_def.traits.len > 0) {
            try self.write(" uses ");
            for (type_def.traits, 0..) |tr, i| {
                if (i > 0) try self.write(", ");
                try self.print("{s}", .{tr});
            }
        }

        try self.write(" {\n");

        for (type_def.properties) |prop| {
            const vis_str = switch (prop.visibility) {
                .public => "public",
                .protected => "protected",
                .private => "private",
            };
            try self.print("  {s} ", .{vis_str});
            if (prop.is_static) try self.write("static ");
            try self.print("{s}: {any}\n", .{ prop.name, prop.type_ });
        }

        for (type_def.methods) |method| {
            const vis_str = switch (method.visibility) {
                .public => "public",
                .protected => "protected",
                .private => "private",
            };
            try self.print(
                "  method {s} {s}{s}\n",
                .{
                    vis_str,
                    if (method.is_static) "static " else "",
                    method.name,
                },
            );
        }

        try self.write("}\n");
    }

    /// Print a global variable
    fn printGlobal(self: *Self, global: *const Global) !void {
        if (global.is_constant) {
            try self.write("const ");
        } else {
            try self.write("global ");
        }
        try self.print("@{s}: {any}\n", .{ global.name, global.type_ });
    }

    /// Print a function
    fn printFunction(self: *Self, func: *const Function) !void {
        // Function signature
        try self.write("define ");
        if (func.is_exported) try self.write("export ");
        try self.print("{any} @{s}(", .{ func.return_type, func.name });

        // Parameters
        for (func.params.items, 0..) |param, i| {
            if (i > 0) try self.write(", ");
            try self.print("{any} %{s}", .{ param.type_, param.name });
            if (param.is_variadic) try self.write("...");
            if (param.is_reference) try self.write("&");
        }

        try self.write(") {\n");

        // Basic blocks
        for (func.blocks.items) |block| {
            try self.printBasicBlock(block);
        }

        try self.write("}\n");
    }

    /// Print a basic block
    fn printBasicBlock(self: *Self, block: *const BasicBlock) !void {
        try self.print("{s}:\n", .{block.label});

        // Instructions
        for (block.instructions.items) |inst| {
            try self.write("  ");
            try self.printInstruction(inst);
            try self.write("\n");
        }

        // Terminator
        if (block.terminator) |term| {
            try self.write("  ");
            try self.printTerminator(term);
            try self.write("\n");
        }
    }

    /// Print an instruction
    fn printInstruction(self: *Self, inst: *const Instruction) !void {
        // Print result register if present
        if (inst.result) |result| {
            try self.print("{any} = ", .{result});
        }

        // Print operation
        switch (inst.op) {
            // Arithmetic
            .add => |op| try self.print("add {any}, {any}", .{ op.lhs, op.rhs }),
            .sub => |op| try self.print("sub {any}, {any}", .{ op.lhs, op.rhs }),
            .mul => |op| try self.print("mul {any}, {any}", .{ op.lhs, op.rhs }),
            .div => |op| try self.print("div {any}, {any}", .{ op.lhs, op.rhs }),
            .mod => |op| try self.print("mod {any}, {any}", .{ op.lhs, op.rhs }),
            .neg => |op| try self.print("neg {any}", .{op.operand}),
            .pow => |op| try self.print("pow {any}, {any}", .{ op.lhs, op.rhs }),

            // Bitwise
            .bit_and => |op| try self.print("and {any}, {any}", .{ op.lhs, op.rhs }),
            .bit_or => |op| try self.print("or {any}, {any}", .{ op.lhs, op.rhs }),
            .bit_xor => |op| try self.print("xor {any}, {any}", .{ op.lhs, op.rhs }),
            .bit_not => |op| try self.print("not {any}", .{op.operand}),
            .shl => |op| try self.print("shl {any}, {any}", .{ op.lhs, op.rhs }),
            .shr => |op| try self.print("shr {any}, {any}", .{ op.lhs, op.rhs }),

            // Comparison
            .eq => |op| try self.print("eq {any}, {any}", .{ op.lhs, op.rhs }),
            .ne => |op| try self.print("ne {any}, {any}", .{ op.lhs, op.rhs }),
            .lt => |op| try self.print("lt {any}, {any}", .{ op.lhs, op.rhs }),
            .le => |op| try self.print("le {any}, {any}", .{ op.lhs, op.rhs }),
            .gt => |op| try self.print("gt {any}, {any}", .{ op.lhs, op.rhs }),
            .ge => |op| try self.print("ge {any}, {any}", .{ op.lhs, op.rhs }),
            .identical => |op| try self.print("identical {any}, {any}", .{ op.lhs, op.rhs }),
            .not_identical => |op| try self.print("not_identical {any}, {any}", .{ op.lhs, op.rhs }),
            .spaceship => |op| try self.print("spaceship {any}, {any}", .{ op.lhs, op.rhs }),

            // Logical
            .and_ => |op| try self.print("and {any}, {any}", .{ op.lhs, op.rhs }),
            .or_ => |op| try self.print("or {any}, {any}", .{ op.lhs, op.rhs }),
            .xor_ => |op| try self.print("xor {any}, {any}", .{ op.lhs, op.rhs }),
            .not => |op| try self.print("not {any}", .{op.operand}),

            // Memory
            .alloca => |op| try self.print("alloca {any} x {d}", .{ op.type_, op.count }),
            .load => |op| try self.print("load {any} from {any}", .{ op.type_, op.ptr }),
            .store => |op| try self.print("store {any} to {any}", .{ op.value, op.ptr }),
            .make_ref => |op| try self.print("make_ref {any}", .{op.ptr}),

            // Constants
            .const_int => |val| try self.print("const.i64 {d}", .{val}),
            .const_float => |val| try self.print("const.f64 {d}", .{val}),
            .const_bool => |val| try self.print("const.bool {any}", .{val}),
            .const_string => |id| try self.print("const.string ${d}", .{id}),
            .const_null => try self.write("const.null"),
            .const_missing => try self.write("const.missing"),
            .class_decl => |tdi| try self.print("class_decl types[{d}]", .{tdi}),
            .const_array => |elements| {
                try self.print("const.array [{} elements]", .{elements.len});
            },

            // Function calls
            .call => |op| {
                try self.print("call @{s}(", .{op.func_name});
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            .call_indirect => |op| {
                try self.print("call_indirect {any}(", .{op.func_ptr});
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },

            // Type operations
            .cast => |op| try self.print("cast {any} from {any} to {any}", .{ op.value, op.from_type, op.to_type }),
            .move => |op| try self.print("move {any}", .{op.operand}),
            .type_check => |op| try self.print("type_check {any} is {any}", .{ op.value, op.expected_type }),
            .instanceof => |op| try self.print("instanceof {any} {any}", .{ op.object, op.class_name }),
            .get_type => |op| try self.print("get_type {any}", .{op.operand}),

            // Global variable operations
            .global_get => |op| try self.print("global.get {s}", .{op.name}),
            .global_set => |op| {
                if (op.value) |val| {
                    try self.print("global.set {s} = {any}", .{ op.name, val });
                } else {
                    try self.print("global.set {s}", .{op.name});
                }
            },
            .global_get_dynamic => |op| try self.print("global.get_dynamic {any}", .{op.name_reg}),
            .global_set_dynamic => |op| try self.print("global.set_dynamic {any} = {any}", .{ op.name_reg, op.value }),
            .global_ref_bind => |op| try self.print("global.ref_bind {s} = &{s}", .{ op.target, op.source }),
            .global_unset => |op| try self.print("global.unset {any}", .{op.name}),

            // Array operations
            .array_new => |op| try self.print("array.new capacity={d}", .{op.capacity}),
            .array_get => |op| try self.print("array.get {any}[{any}]", .{ op.array, op.key }),
            .array_set => |op| try self.print("array.set {any}[{any}] = {any}", .{ op.array, op.key, op.value }),
            .array_set_nested => |op| try self.print("array.set_nested {any}[{any}][{any}] = {any}", .{ op.outer_array, op.outer_key, op.inner_key, op.value }),
            .array_ensure => |op| try self.print("array.ensure {any}[{any}]", .{ op.array, op.key }),
            .array_push => |op| try self.print("array.push {any} <- {any}", .{ op.array, op.value }),
            .array_count => |op| try self.print("array.count {any}", .{op.operand}),
            .array_key_exists => |op| try self.print("array.key_exists {any}[{any}]", .{ op.array, op.key }),
            .array_unset => |op| try self.print("array.unset {any}[{any}]", .{ op.array, op.key }),

            // String operations
            .concat => |op| try self.print("concat {any}, {any}", .{ op.lhs, op.rhs }),
            .strlen => |op| try self.print("strlen {any}", .{op.operand}),
            .interpolate => |op| {
                try self.write("interpolate ");
                for (op.parts, 0..) |part, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{part});
                }
            },

            // Object operations
            .new_object => |op| {
                try self.print("new {s}(", .{op.class_name});
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            // ★R-344a：三阶段拆分打印形
            .new_alloc => |op| try self.print("new.alloc {s}", .{op.class_name}),
            .ctor_call => |op| {
                try self.print("ctor.call {any}(", .{op.object});
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            .property_get => |op| try self.print("property.get {any}.{s}", .{ op.object, op.property_name }),
            .property_set => |op| try self.print("property.set {any}.{s} = {any}", .{ op.object, op.property_name, op.value }),
            .method_call => |op| {
                try self.print("method.call {any}.{s}(", .{ op.object, op.method_name });
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            .clone => |op| try self.print("clone {any}", .{op.operand}),
            .implements_interface => |op| try self.print("implements {any} is {s}", .{ op.object, op.interface_name }),
            .static_method_call => |op| {
                try self.print("static.call {s}::{s}(", .{ op.class_name, op.method_name });
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            .static_property_get => |op| try self.print("static.get {s}::{s}", .{ op.class_name, op.property_name }),
            .static_property_set => |op| try self.print("static.set {s}::{s} = {any}", .{ op.class_name, op.property_name, op.value }),
            .closure_new => |op| {
                try self.print("closure.new {any} params={d} captures=(", .{ op.func_ptr, op.param_count });
                for (op.captures, 0..) |cap, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{cap});
                }
                try self.write(")");
            },
            .closure_bind => |op| try self.print("closure.bind {any} to {any}", .{ op.closure, op.object }),
            .parent_call => |op| {
                try self.print("parent.call {any}.{s}(", .{ op.object, op.method_name });
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },

            // PHP value operations
            .box => |op| try self.print("box {any} from {any}", .{ op.value, op.from_type }),
            .unbox => |op| try self.print("unbox {any} to {any}", .{ op.value, op.to_type }),
            .retain => |op| try self.print("retain {any}", .{op.operand}),
            .release => |op| try self.print("release {any}", .{op.operand}),
            .unset_var => |op| try self.print("unset_var {any}", .{op.operand}),

            // Control flow
            .phi => |op| {
                try self.write("phi ");
                for (op.incoming, 0..) |inc, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("[{any}, {s}]", .{ inc.value, inc.block.label });
                }
            },
            .select => |op| try self.print("select {any}, {any}, {any}", .{ op.cond, op.then_value, op.else_value }),

            // Exception handling
            .try_begin => try self.write("try.begin"),
            .try_end => try self.write("try.end"),
            .catch_ => |op| {
                try self.write("catch");
                if (op.exception_type) |et| {
                    try self.print(" {s}", .{et});
                }
            },
            .get_exception => try self.write("get_exception"),
            .peek_exception => try self.write("peek_exception"),
            .clear_exception => try self.write("clear_exception"),

            // Concurrency
            .mutex_lock => try self.write("mutex.lock"),
            .mutex_unlock => try self.write("mutex.unlock"),
            .mutex_new => try self.write("mutex.new"),
            .go_spawn => |op| {
                try self.print("go @{s}(", .{op.func_name});
                for (op.args, 0..) |arg, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{any}", .{arg});
                }
                try self.write(")");
            },
            .channel_new => |op| try self.print("chan.new size={d}", .{op.buffer_size}),
            .channel_send => |op| try self.print("chan.send {any} <- {any}", .{ op.channel, op.value }),
            .channel_recv => |op| try self.print("chan.recv <- {any}", .{op.channel}),
            .channel_close => |op| try self.print("chan.close {any}", .{op.operand}),
            .select_ => try self.write("select ..."),
            .await_ => |op| try self.print("await {any}", .{op.operand}),

            // Debug
            .debug_print => |op| try self.print("debug.print {any}", .{op.operand}),
            .nop => try self.write("nop"),
            .param => |op| try self.print("param {d} ({s})", .{ op.index, op.name }),
            .capture_get => |op| try self.print("capture_get {d} ({s})", .{ op.index, op.name }),
            .arg_count => try self.write("arg_count"),
            .has_arg => |op| try self.print("has_arg {d}", .{op.index}),
            .yield_val => try self.write("yield"),
            .yield_from => |op| try self.print("yield_from {any}", .{op.operand}),
        }
    }

    /// Print a terminator
    fn printTerminator(self: *Self, term: Terminator) !void {
        switch (term) {
            .ret => |val| {
                try self.write("ret");
                if (val) |v| {
                    try self.print(" {any}", .{v});
                }
            },
            .br => |block| try self.print("br {s}", .{block.label}),
            .cond_br => |cb| try self.print("br {any}, {s}, {s}", .{ cb.cond, cb.then_block.label, cb.else_block.label }),
            .switch_ => |sw| {
                try self.print("switch {any} [", .{sw.value});
                for (sw.cases, 0..) |case, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{d}: {s}", .{ case.value, case.block.label });
                }
                try self.print("], default: {s}", .{sw.default.label});
            },
            .unreachable_ => try self.write("unreachable"),
            .throw => |val| try self.print("throw {any}", .{val}),
        }
    }
};

/// Serialize a module to a string
pub fn serializeModule(allocator: Allocator, module: *const Module) ![]const u8 {
    var list = std.ArrayListUnmanaged(u8).empty;
    errdefer list.deinit(allocator);

    var printer = IRPrinter.initUnmanaged(&list, allocator);
    try printer.printModule(module);

    return list.toOwnedSlice(allocator);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "Module creation and basic operations" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "test_module", "test.php");
    defer module.deinit();

    // Test string interning
    const id1 = try module.internString("hello");
    const id2 = try module.internString("world");
    const id3 = try module.internString("hello"); // Should return same ID

    try std.testing.expectEqual(@as(u32, 0), id1);
    try std.testing.expectEqual(@as(u32, 1), id2);
    try std.testing.expectEqual(@as(u32, 0), id3); // Same as id1

    try std.testing.expectEqualStrings("hello", module.getString(id1).?);
    try std.testing.expectEqualStrings("world", module.getString(id2).?);
}

test "Function creation with parameters" {
    const allocator = std.testing.allocator;

    var func = Function.init(allocator, "test_func");
    defer func.deinit();

    try func.addParam(.{
        .name = "arg1",
        .type_ = .i64,
        .has_default = false,
        .is_variadic = false,
        .is_reference = false,
    });

    try func.addParam(.{
        .name = "arg2",
        .type_ = .php_string,
        .has_default = true,
        .is_variadic = false,
        .is_reference = false,
    });

    try std.testing.expectEqual(@as(usize, 2), func.params.items.len);
    try std.testing.expectEqualStrings("arg1", func.params.items[0].name);
    try std.testing.expectEqualStrings("arg2", func.params.items[1].name);
}

test "BasicBlock creation and instructions" {
    const allocator = std.testing.allocator;

    var func = Function.init(allocator, "test_func");
    defer func.deinit();

    const entry = try func.createBlock("entry");

    // Create an instruction
    const inst = try allocator.create(Instruction);
    inst.* = .{
        .result = func.newRegister(.i64),
        .op = .{ .const_int = 42 },
        .location = .{},
    };
    try entry.appendInstruction(inst);

    // Set terminator
    entry.setTerminator(.{ .ret = inst.result });

    try std.testing.expectEqual(@as(usize, 1), entry.instructions.items.len);
    try std.testing.expect(entry.isTerminated());
}

test "Register allocation" {
    const allocator = std.testing.allocator;

    var func = Function.init(allocator, "test_func");
    defer func.deinit();

    const r0 = func.newRegister(.i64);
    const r1 = func.newRegister(.f64);
    const r2 = func.newRegister(.php_value);

    try std.testing.expectEqual(@as(u32, 0), r0.id);
    try std.testing.expectEqual(@as(u32, 1), r1.id);
    try std.testing.expectEqual(@as(u32, 2), r2.id);
}

test "Type properties" {
    // Test isDynamic
    const php_val: Type = .php_value;
    const php_str: Type = .php_string;
    const php_arr: Type = .php_array;
    const int_type: Type = .i64;
    const bool_type: Type = .bool;
    const float_type: Type = .f64;
    const void_type: Type = .void;

    try std.testing.expect(php_val.isDynamic());
    try std.testing.expect(php_str.isDynamic());
    try std.testing.expect(php_arr.isDynamic());
    try std.testing.expect(!int_type.isDynamic());
    try std.testing.expect(!bool_type.isDynamic());

    // Test isPrimitive
    try std.testing.expect(int_type.isPrimitive());
    try std.testing.expect(float_type.isPrimitive());
    try std.testing.expect(bool_type.isPrimitive());
    try std.testing.expect(!php_val.isPrimitive());

    // Test sizeOf
    try std.testing.expectEqual(@as(usize, 8), int_type.sizeOf());
    try std.testing.expectEqual(@as(usize, 8), float_type.sizeOf());
    try std.testing.expectEqual(@as(usize, 1), bool_type.sizeOf());
    try std.testing.expectEqual(@as(usize, 0), void_type.sizeOf());
    try std.testing.expectEqual(@as(usize, 24), php_val.sizeOf());
}

test "IR serialization" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "test_module", "test.php");
    defer module.deinit();

    // Create a simple function
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "main");
    try module.addFunction(func);

    // Add entry block
    const entry = try func.createBlock("entry");

    // Add constant instruction
    const const_inst = try allocator.create(Instruction);
    const_inst.* = .{
        .result = func.newRegister(.i64),
        .op = .{ .const_int = 42 },
        .location = .{},
    };
    try entry.appendInstruction(const_inst);

    // Add return
    entry.setTerminator(.{ .ret = const_inst.result });

    // Serialize
    const ir_text = try serializeModule(allocator, &module);
    defer allocator.free(ir_text);

    // Verify output contains expected elements
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "Module: test_module") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "@main") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "entry:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "const.i64 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "ret") != null);
}

test "Register equality" {
    const r1 = Register{ .id = 0, .type_ = .i64 };
    const r2 = Register{ .id = 0, .type_ = .f64 };
    const r3 = Register{ .id = 1, .type_ = .i64 };

    try std.testing.expect(r1.eql(r2)); // Same ID, different type
    try std.testing.expect(!r1.eql(r3)); // Different ID
}

test "IR serialization with binary operations" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "binary_ops", "test.php");
    defer module.deinit();

    // Create a function that adds two numbers
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "add_numbers");
    func.return_type = .i64;
    try func.addParam(.{
        .name = "a",
        .type_ = .i64,
        .has_default = false,
        .is_variadic = false,
        .is_reference = false,
    });
    try func.addParam(.{
        .name = "b",
        .type_ = .i64,
        .has_default = false,
        .is_variadic = false,
        .is_reference = false,
    });
    try module.addFunction(func);

    // Create entry block
    const entry = try func.createBlock("entry");

    // Load parameters (simulated as constants for this test)
    const r0 = func.newRegister(.i64);
    const inst0 = try allocator.create(Instruction);
    inst0.* = .{
        .result = r0,
        .op = .{ .const_int = 10 },
        .location = .{},
    };
    try entry.appendInstruction(inst0);

    const r1 = func.newRegister(.i64);
    const inst1 = try allocator.create(Instruction);
    inst1.* = .{
        .result = r1,
        .op = .{ .const_int = 20 },
        .location = .{},
    };
    try entry.appendInstruction(inst1);

    // Add operation
    const r2 = func.newRegister(.i64);
    const add_inst = try allocator.create(Instruction);
    add_inst.* = .{
        .result = r2,
        .op = .{ .add = .{ .lhs = r0, .rhs = r1 } },
        .location = .{},
    };
    try entry.appendInstruction(add_inst);

    // Return result
    entry.setTerminator(.{ .ret = r2 });

    // Serialize
    const ir_text = try serializeModule(allocator, &module);
    defer allocator.free(ir_text);

    // Verify output
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "@add_numbers") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "const.i64 10") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "const.i64 20") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "ret") != null);
}

test "IR serialization with control flow" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "control_flow", "test.php");
    defer module.deinit();

    // Create a function with conditional branch
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "conditional");
    func.return_type = .i64;
    try module.addFunction(func);

    // Create blocks
    const entry = try func.createBlock("entry");
    const then_block = try func.createBlock("then");
    const else_block = try func.createBlock("else");
    const merge_block = try func.createBlock("merge");

    // Entry: condition check
    const cond_reg = func.newRegister(.bool);
    const cond_inst = try allocator.create(Instruction);
    cond_inst.* = .{
        .result = cond_reg,
        .op = .{ .const_bool = true },
        .location = .{},
    };
    try entry.appendInstruction(cond_inst);
    entry.setTerminator(.{ .cond_br = .{
        .cond = cond_reg,
        .then_block = then_block,
        .else_block = else_block,
    } });

    // Then block
    const then_val = func.newRegister(.i64);
    const then_inst = try allocator.create(Instruction);
    then_inst.* = .{
        .result = then_val,
        .op = .{ .const_int = 1 },
        .location = .{},
    };
    try then_block.appendInstruction(then_inst);
    then_block.setTerminator(.{ .br = merge_block });

    // Else block
    const else_val = func.newRegister(.i64);
    const else_inst = try allocator.create(Instruction);
    else_inst.* = .{
        .result = else_val,
        .op = .{ .const_int = 0 },
        .location = .{},
    };
    try else_block.appendInstruction(else_inst);
    else_block.setTerminator(.{ .br = merge_block });

    // Merge block with return
    merge_block.setTerminator(.{ .ret = then_val });

    // Serialize
    const ir_text = try serializeModule(allocator, &module);
    defer allocator.free(ir_text);

    // Verify output contains all blocks
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "entry:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "then:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "else:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "merge:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "br") != null);
}

test "IR serialization with function calls" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "func_calls", "test.php");
    defer module.deinit();

    // Create a function that calls another function
    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "caller");
    func.return_type = .php_value;
    try module.addFunction(func);

    const entry = try func.createBlock("entry");

    // Create arguments
    const arg1 = func.newRegister(.i64);
    const arg1_inst = try allocator.create(Instruction);
    arg1_inst.* = .{
        .result = arg1,
        .op = .{ .const_int = 42 },
        .location = .{},
    };
    try entry.appendInstruction(arg1_inst);

    // Call instruction
    const args = try allocator.alloc(Register, 1);
    args[0] = arg1;

    const call_result = func.newRegister(.php_value);
    const call_inst = try allocator.create(Instruction);
    call_inst.* = .{
        .result = call_result,
        .op = .{ .call = .{
            .func_name = "callee",
            .args = args,
            .return_type = .php_value,
        } },
        .location = .{},
    };
    try entry.appendInstruction(call_inst);

    // Return
    entry.setTerminator(.{ .ret = call_result });

    // Serialize
    const ir_text = try serializeModule(allocator, &module);
    defer allocator.free(ir_text);

    // Verify output
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "call @callee") != null);
}

test "IR serialization with array operations" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "array_ops", "test.php");
    defer module.deinit();

    const func = try allocator.create(Function);
    func.* = Function.init(allocator, "array_test");
    func.return_type = .php_value;
    try module.addFunction(func);

    const entry = try func.createBlock("entry");

    // Create array
    const arr = func.newRegister(.php_array);
    const arr_inst = try allocator.create(Instruction);
    arr_inst.* = .{
        .result = arr,
        .op = .{ .array_new = .{ .capacity = 10 } },
        .location = .{},
    };
    try entry.appendInstruction(arr_inst);

    // Create key and value
    const key = func.newRegister(.i64);
    const key_inst = try allocator.create(Instruction);
    key_inst.* = .{
        .result = key,
        .op = .{ .const_int = 0 },
        .location = .{},
    };
    try entry.appendInstruction(key_inst);

    const val = func.newRegister(.i64);
    const val_inst = try allocator.create(Instruction);
    val_inst.* = .{
        .result = val,
        .op = .{ .const_int = 100 },
        .location = .{},
    };
    try entry.appendInstruction(val_inst);

    // Array set
    const set_inst = try allocator.create(Instruction);
    set_inst.* = .{
        .result = null,
        .op = .{ .array_set = .{ .array = arr, .key = key, .value = val } },
        .location = .{},
    };
    try entry.appendInstruction(set_inst);

    // Array get
    const get_result = func.newRegister(.php_value);
    const get_inst = try allocator.create(Instruction);
    get_inst.* = .{
        .result = get_result,
        .op = .{ .array_get = .{ .array = arr, .key = key } },
        .location = .{},
    };
    try entry.appendInstruction(get_inst);

    entry.setTerminator(.{ .ret = get_result });

    // Serialize
    const ir_text = try serializeModule(allocator, &module);
    defer allocator.free(ir_text);

    // Verify output
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "array.new") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "array.set") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_text, "array.get") != null);
}

test "Module findFunction" {
    const allocator = std.testing.allocator;

    var module = Module.init(allocator, "test", "test.php");
    defer module.deinit();

    const func1 = try allocator.create(Function);
    func1.* = Function.init(allocator, "func1");
    try module.addFunction(func1);

    const func2 = try allocator.create(Function);
    func2.* = Function.init(allocator, "func2");
    try module.addFunction(func2);

    // Test findFunction
    const found1 = module.findFunction("func1");
    try std.testing.expect(found1 != null);
    try std.testing.expectEqualStrings("func1", found1.?.name);

    const found2 = module.findFunction("func2");
    try std.testing.expect(found2 != null);
    try std.testing.expectEqualStrings("func2", found2.?.name);

    const not_found = module.findFunction("nonexistent");
    try std.testing.expect(not_found == null);
}

test "BasicBlock predecessors and successors" {
    const allocator = std.testing.allocator;

    var func = Function.init(allocator, "test_func");
    defer func.deinit();

    const block1 = try func.createBlock("block1");
    const block2 = try func.createBlock("block2");

    try block1.addSuccessor(block2);
    try block2.addPredecessor(block1);

    try std.testing.expectEqual(@as(usize, 1), block1.successors.items.len);
    try std.testing.expectEqual(@as(usize, 1), block2.predecessors.items.len);
    try std.testing.expectEqualStrings("block2", block1.successors.items[0].label);
    try std.testing.expectEqualStrings("block1", block2.predecessors.items[0].label);
}
