//! AST-to-IR lowering pass for the Kira language.
//!
//! Converts a type-checked AST into the IR representation. The lowering
//! proceeds declaration-by-declaration: each function becomes an IR Function
//! with basic blocks. Expressions are lowered into SSA instructions within
//! the current block. Control flow (if/else, match, loops) creates new blocks
//! with appropriate terminators.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast/root.zig");
const ir = @import("ir.zig");
const lexer = @import("../lexer/root.zig");
const Span = lexer.Span;

const log = std.log.scoped(.ir_lower);

const Expression = ast.Expression;
const Statement = ast.Statement;
const Declaration = ast.Declaration;
const Pattern = ast.Pattern;
const Program = ast.Program;
const Type = ast.Type;

const Module = ir.Module;
const Function = ir.Function;
const Instruction = ir.Instruction;
const Terminator = ir.Terminator;
const ValueRef = ir.ValueRef;
const BlockId = ir.BlockId;

/// Maximum nesting depth before the lowerer reports an error.
/// Set conservatively to prevent stack overflow during recursive descent.
pub const max_nesting_depth: usize = 256;

pub const LowerError = error{
    OutOfMemory,
    UnsupportedExpression,
    UnsupportedStatement,
    UnsupportedDeclaration,
    UndefinedVariable,
    NoCurrentFunction,
    NestingTooDeep,
};

/// Lowers a Kira AST Program into an IR Module.
pub const Lowerer = struct {
    allocator: Allocator,
    module: Module,
    /// Name -> ValueRef mapping for the current function scope.
    /// Pushed/popped on scope entry/exit.
    scope_stack: std.ArrayListUnmanaged(Scope),
    /// Index of the current function in module.functions (null when not lowering a function).
    /// Stored as an index rather than a pointer so that module.functions can grow
    /// (e.g. when a nested closure adds a function) without invalidating our handle.
    current_func_idx: ?u32,
    /// Current basic block where instructions are appended.
    current_block: BlockId,
    /// Target block for `break` statements (set by loop lowering).
    break_target: ?BlockId,
    /// ValueRefs known to produce float values (from param/capture type info).
    float_refs: std.AutoArrayHashMapUnmanaged(ValueRef, void),
    /// ValueRefs known to produce string values.
    string_refs: std.AutoArrayHashMapUnmanaged(ValueRef, void),
    /// ValueRefs known to produce char values (from param/capture type info).
    char_refs: std.AutoArrayHashMapUnmanaged(ValueRef, void),
    /// Diagnostic context for the most recent error (set before returning an error).
    error_context: ?ErrorContext = null,
    /// Current nesting depth for stack overflow prevention
    nesting_depth: usize = 0,

    /// Maps local function names to qualified IR names for cross-module resolution.
    /// Rebuilt for each module being lowered.
    import_map: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// Module prefix for the current module being lowered (null for entry module).
    current_module_prefix: ?[]const u8 = null,

    pub const ErrorContext = struct {
        message: []const u8,
        span: Span,
    };

    /// Info about a loaded module for multi-module lowering.
    pub const ModuleInfo = struct {
        /// Dot-separated module path (e.g., "logic.repl")
        module_path: []const u8,
        /// The parsed program for this module
        program: *const Program,
    };

    const Scope = std.StringArrayHashMapUnmanaged(ValueRef);

    pub fn init(allocator: Allocator) Lowerer {
        return .{
            .allocator = allocator,
            .module = Module.init(allocator),
            .scope_stack = .empty,
            .current_func_idx = null,
            .current_block = ir.no_block,
            .break_target = null,
            .float_refs = .empty,
            .string_refs = .empty,
            .char_refs = .empty,
        };
    }

    /// Get a mutable pointer to the current function being lowered.
    /// The pointer is derived from the index on each call, so it remains
    /// valid even after the module's function list has been reallocated.
    fn currentFunc(self: *Lowerer) ?*Function {
        const idx = self.current_func_idx orelse return null;
        return &self.module.functions.items[idx];
    }

    pub fn deinit(self: *Lowerer) void {
        for (self.scope_stack.items) |*s| s.deinit(self.allocator);
        self.scope_stack.deinit(self.allocator);
        self.float_refs.deinit(self.allocator);
        self.string_refs.deinit(self.allocator);
        self.char_refs.deinit(self.allocator);
        self.import_map.deinit(self.allocator);
        self.module.deinit();
    }

    /// Returns the arena allocator for all IR-internal allocations.
    fn irAlloc(self: *Lowerer) Allocator {
        return self.module.arena.allocator();
    }

    /// Lower an entire program (single module, no imports). Returns the IR Module (caller owns it).
    pub fn lower(self: *Lowerer, program: *const Program) LowerError!Module {
        // Register built-in type declarations so lookupVariantTag resolves correctly
        // for Option[T] and Result[T, E] even when programs don't explicitly declare them.
        try self.registerBuiltinTypes();

        // Forward-declaration pass: register all function and let-bound closure names
        // so that forward references resolve correctly regardless of declaration order.
        try self.registerForwardDeclarations(program);

        for (program.declarations) |*decl| {
            try self.lowerDeclaration(decl);
        }
        // Transfer ownership
        const result = self.module;
        self.module = Module.init(self.allocator);
        return result;
    }

    /// Lower a program with its imported modules. All modules are combined into a
    /// single IR Module. Functions from imported modules get qualified names
    /// (e.g., "logic_repl__repl_main") to avoid collisions.
    pub fn lowerWithModules(self: *Lowerer, entry: *const Program, modules: []const ModuleInfo) LowerError!Module {
        try self.registerBuiltinTypes();

        // Phase 1: Register forward declarations for ALL modules.
        // Entry module functions keep their original names.
        try self.registerForwardDeclarations(entry);
        // Imported modules get qualified names (prefix__name).
        for (modules) |mod| {
            const prefix = self.modulePathToPrefix(mod.module_path) orelse return LowerError.OutOfMemory;
            try self.registerForwardDeclarationsWithPrefix(mod.program, prefix);
        }

        // Phase 1b: Pre-register type declarations from all modules
        // so variant tag lookups work regardless of lowering order.
        for (modules) |mod| {
            try self.registerTypeDecls(mod.program);
        }
        try self.registerTypeDecls(entry);

        // Phase 1c: Pre-register compile-time constants from all modules
        // so they're available regardless of lowering order.
        for (modules) |mod| {
            const prefix = self.modulePathToPrefix(mod.module_path) orelse return LowerError.OutOfMemory;
            self.current_module_prefix = prefix;
            try self.registerConstants(mod.program);
        }
        self.current_module_prefix = null;
        try self.registerConstants(entry);

        // Phase 2: Lower all imported module declarations (dependencies before entry).
        for (modules) |mod| {
            const prefix = self.modulePathToPrefix(mod.module_path) orelse return LowerError.OutOfMemory;
            self.current_module_prefix = prefix;
            try self.buildImportMap(mod.program, mod.module_path, modules);
            for (mod.program.declarations) |*decl| {
                try self.lowerDeclaration(decl);
            }
            self.import_map.clearRetainingCapacity();
        }

        // Phase 3: Lower entry module declarations.
        self.current_module_prefix = null;
        try self.buildImportMap(entry, null, modules);
        for (entry.declarations) |*decl| {
            try self.lowerDeclaration(decl);
        }
        self.import_map.clearRetainingCapacity();

        // Transfer ownership
        const result = self.module;
        self.module = Module.init(self.allocator);
        return result;
    }

    /// Convert a dot-separated module path to an underscore-separated prefix.
    /// e.g., "logic.repl" → "logic_repl"
    fn modulePathToPrefix(self: *Lowerer, module_path: []const u8) ?[]const u8 {
        const alloc = self.irAlloc();
        var buf = std.ArrayListUnmanaged(u8).empty;
        buf.appendSlice(alloc, module_path) catch return null;
        // Replace dots with underscores
        for (buf.items) |*ch| {
            if (ch.* == '.') ch.* = '_';
        }
        return buf.toOwnedSlice(alloc) catch null;
    }

    /// Create a qualified IR name: "prefix__name"
    fn qualifiedName(self: *Lowerer, name: []const u8) []const u8 {
        const prefix = self.current_module_prefix orelse return name;
        const alloc = self.irAlloc();
        var buf = std.ArrayListUnmanaged(u8).empty;
        buf.appendSlice(alloc, prefix) catch return name;
        buf.appendSlice(alloc, "__") catch return name;
        buf.appendSlice(alloc, name) catch return name;
        return buf.toOwnedSlice(alloc) catch name;
    }

    /// Build the import map for a module. Maps local names (functions, constants)
    /// to qualified IR names for cross-module resolution.
    fn buildImportMap(self: *Lowerer, program: *const Program, self_module_path: ?[]const u8, modules: []const ModuleInfo) LowerError!void {
        self.import_map.clearRetainingCapacity();
        const alloc = self.irAlloc();

        // Process import declarations FIRST (imports get lower priority).
        for (program.imports) |imp| {
            const imp_path = joinModulePath(alloc, imp.path) orelse continue;
            const imp_prefix = blk: {
                var buf = std.ArrayListUnmanaged(u8).empty;
                buf.appendSlice(alloc, imp_path) catch continue;
                for (buf.items) |*ch| {
                    if (ch.* == '.') ch.* = '_';
                }
                break :blk buf.toOwnedSlice(alloc) catch continue;
            };

            // Find the imported module's program
            const imp_program = self.findModuleProgram(imp_path, modules) orelse continue;

            if (imp.items) |items| {
                // Selective import: map each imported item to its qualified name
                for (items) |item| {
                    const local_name = item.alias orelse item.name;
                    const qualified = self.makeQualifiedName(alloc, imp_prefix, item.name) orelse continue;
                    self.import_map.put(self.allocator, local_name, qualified) catch return LowerError.OutOfMemory;
                }
            } else {
                // Whole-module import: map all declarations (functions, lets, consts)
                for (imp_program.declarations) |*decl| {
                    const name: ?[]const u8 = switch (decl.kind) {
                        .function_decl => |*fd| if (fd.body != null) fd.name else null,
                        .let_decl => |*ld| ld.name,
                        .const_decl => |*cd| cd.name,
                        else => null,
                    };
                    if (name) |n| {
                        const qualified = self.makeQualifiedName(alloc, imp_prefix, n) orelse continue;
                        self.import_map.put(self.allocator, n, qualified) catch return LowerError.OutOfMemory;
                    }
                }
            }
        }

        // THEN add self-mappings (own declarations override imports).
        // This ensures intra-module calls resolve to the module's own functions.
        if (self_module_path != null) {
            for (program.declarations) |*decl| {
                const name: ?[]const u8 = switch (decl.kind) {
                    .function_decl => |*fd| if (fd.body != null) fd.name else null,
                    .let_decl => |*ld| ld.name,
                    .const_decl => |*cd| cd.name,
                    else => null,
                };
                if (name) |n| {
                    const qname = self.qualifiedName(n);
                    self.import_map.put(self.allocator, n, qname) catch return LowerError.OutOfMemory;
                }
            }
        }
    }

    fn findModuleProgram(self: *Lowerer, module_path: []const u8, modules: []const ModuleInfo) ?*const Program {
        _ = self;
        for (modules) |mod| {
            if (std.mem.eql(u8, mod.module_path, module_path)) {
                return mod.program;
            }
        }
        return null;
    }

    fn makeQualifiedName(self: *Lowerer, alloc: Allocator, prefix: []const u8, name: []const u8) ?[]const u8 {
        _ = self;
        var buf = std.ArrayListUnmanaged(u8).empty;
        buf.appendSlice(alloc, prefix) catch return null;
        buf.appendSlice(alloc, "__") catch return null;
        buf.appendSlice(alloc, name) catch return null;
        return buf.toOwnedSlice(alloc) catch null;
    }

    fn joinModulePath(alloc: Allocator, path: [][]const u8) ?[]const u8 {
        if (path.len == 0) return null;
        var buf = std.ArrayListUnmanaged(u8).empty;
        for (path, 0..) |segment, i| {
            if (i > 0) buf.append(alloc, '.') catch return null;
            buf.appendSlice(alloc, segment) catch return null;
        }
        return buf.toOwnedSlice(alloc) catch null;
    }

    /// Register IR type declarations for built-in generic types (Option, Result).
    /// These are registered first so that user-declared types with the same variant
    /// names (e.g. a custom type with "Ok") will shadow the built-in via first-match.
    /// User-declared Option/Result types will be added later and take precedence
    /// when scoped by type_name.
    fn registerBuiltinTypes(self: *Lowerer) LowerError!void {
        const alloc = self.irAlloc();
        // Option = | None | Some(T) — None=0, Some=1
        // None=0 means "nothing" (falsy), Some=1 means "has value" (truthy).
        _ = self.module.addTypeDecl(.{
            .name = "Option",
            .kind = .{ .sum_type = .{
                .variants = blk: {
                    var v = std.ArrayListUnmanaged(ir.VariantDecl).empty;
                    v.append(alloc, .{ .name = "None", .tag = 0, .field_count = 0 }) catch return LowerError.OutOfMemory;
                    v.append(alloc, .{ .name = "Some", .tag = 1, .field_count = 1 }) catch return LowerError.OutOfMemory;
                    break :blk v.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } },
        }) catch return LowerError.OutOfMemory;

        // Result = | Ok(T) | Err(E) — Ok=0, Err=1
        _ = self.module.addTypeDecl(.{
            .name = "Result",
            .kind = .{ .sum_type = .{
                .variants = blk: {
                    var v = std.ArrayListUnmanaged(ir.VariantDecl).empty;
                    v.append(alloc, .{ .name = "Ok", .tag = 0, .field_count = 1 }) catch return LowerError.OutOfMemory;
                    v.append(alloc, .{ .name = "Err", .tag = 1, .field_count = 1 }) catch return LowerError.OutOfMemory;
                    break :blk v.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } },
        }) catch return LowerError.OutOfMemory;

        // List = | Nil | Cons(T, List[T]) — Nil=0, Cons=1
        _ = self.module.addTypeDecl(.{
            .name = "List",
            .kind = .{ .sum_type = .{
                .variants = blk: {
                    var v = std.ArrayListUnmanaged(ir.VariantDecl).empty;
                    v.append(alloc, .{ .name = "Nil", .tag = 0, .field_count = 0 }) catch return LowerError.OutOfMemory;
                    v.append(alloc, .{ .name = "Cons", .tag = 1, .field_count = 2 }) catch return LowerError.OutOfMemory;
                    break :blk v.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } },
        }) catch return LowerError.OutOfMemory;
    }

    /// Pre-register all function names (fn decls and let-bound closures) so that
    /// forward references work regardless of declaration order. The actual function
    /// bodies are lowered later by lowerDeclaration; this pass only creates
    /// placeholder entries in the module's function_map.
    fn registerForwardDeclarations(self: *Lowerer, program: *const Program) LowerError!void {
        const alloc = self.irAlloc();
        for (program.declarations) |*decl| {
            const name: ?[]const u8 = switch (decl.kind) {
                .function_decl => |*fd| if (fd.body != null) fd.name else null,
                .let_decl => |*ld| if (ld.value.kind == .closure) ld.name else null,
                else => null,
            };
            if (name) |n| {
                // Only register if not already present (registerBuiltinTypes may have added some)
                if (self.module.function_map.get(n) == null) {
                    var func = Function.init(alloc);
                    func.name = n;
                    _ = self.module.addFunction(func) catch return LowerError.OutOfMemory;
                }
            }
        }
    }

    /// Pre-register type declarations from a program so variant tag lookups
    /// work regardless of lowering order.
    fn registerTypeDecls(self: *Lowerer, program: *const Program) LowerError!void {
        for (program.declarations) |*decl| {
            if (decl.kind == .type_decl) {
                const td = &decl.kind.type_decl;
                // Check if this type is already registered (avoid duplicates)
                var found = false;
                for (self.module.type_decls.items) |existing| {
                    if (std.mem.eql(u8, existing.name, td.name)) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try self.lowerTypeDecl(td);
                }
            }
        }
    }

    /// Pre-register compile-time constants from a program. This ensures constants
    /// are available for all modules regardless of lowering order.
    fn registerConstants(self: *Lowerer, program: *const Program) LowerError!void {
        for (program.declarations) |*decl| {
            switch (decl.kind) {
                .let_decl => |*ld| {
                    if (ld.value.kind != .closure) {
                        if (self.tryConstExpr(ld.value)) |cv| {
                            const name = self.qualifiedName(ld.name);
                            if (!self.hasConstant(name)) {
                                _ = self.module.addConstant(.{ .name = name, .value = cv }) catch return LowerError.OutOfMemory;
                            }
                        }
                    }
                },
                .const_decl => |*cd| {
                    if (self.tryConstExpr(cd.value)) |cv| {
                        const name = self.qualifiedName(cd.name);
                        if (!self.hasConstant(name)) {
                            _ = self.module.addConstant(.{ .name = name, .value = cv }) catch return LowerError.OutOfMemory;
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn hasConstant(self: *Lowerer, name: []const u8) bool {
        for (self.module.constants.items) |c| {
            if (std.mem.eql(u8, c.name, name)) return true;
        }
        return false;
    }

    /// Register forward declarations with a module prefix for qualified names.
    fn registerForwardDeclarationsWithPrefix(self: *Lowerer, program: *const Program, prefix: []const u8) LowerError!void {
        const alloc = self.irAlloc();
        for (program.declarations) |*decl| {
            const name: ?[]const u8 = switch (decl.kind) {
                .function_decl => |*fd| if (fd.body != null) fd.name else null,
                .let_decl => |*ld| if (ld.value.kind == .closure) ld.name else null,
                else => null,
            };
            if (name) |n| {
                const qname = self.makeQualifiedName(alloc, prefix, n) orelse return LowerError.OutOfMemory;
                if (self.module.function_map.get(qname) == null) {
                    var func = Function.init(alloc);
                    func.name = qname;
                    _ = self.module.addFunction(func) catch return LowerError.OutOfMemory;
                }
            }
        }
    }

    // ----------------------------------------------------------------
    // Declarations
    // ----------------------------------------------------------------

    fn lowerDeclaration(self: *Lowerer, decl: *const Declaration) LowerError!void {
        switch (decl.kind) {
            .function_decl => |*fd| try self.lowerFunctionDecl(fd),
            .const_decl => |*cd| try self.lowerConstDecl(cd),
            .type_decl => |*td| try self.lowerTypeDecl(td),
            .let_decl => |*ld| try self.lowerLetDecl(ld),
            // Only emit test/bench from the entry module (not imported modules)
            .test_decl => |*td| if (self.current_module_prefix == null) {
                try self.lowerTestDecl(td);
            },
            .bench_decl => |*bd| if (self.current_module_prefix == null) {
                try self.lowerBenchDecl(bd);
            },
            // Traits, impls, modules, imports are compile-time only — nothing to emit
            .trait_decl, .impl_block, .module_decl, .import_decl => {},
        }
    }

    fn lowerFunctionDecl(self: *Lowerer, fd: *const Declaration.FunctionDecl) LowerError!void {
        const body = fd.body orelse return; // Signature-only (trait method) — skip
        const alloc = self.irAlloc();

        // Use qualified name if lowering an imported module
        const func_name = self.qualifiedName(fd.name);

        // Reuse pre-registered placeholder if it exists (from registerForwardDeclarations),
        // otherwise create a new entry.
        const func_idx = if (self.module.function_map.get(func_name)) |idx| blk: {
            self.module.functions.items[idx] = Function.init(alloc);
            self.module.functions.items[idx].name = func_name;
            self.module.functions.items[idx].is_effect = fd.is_effect;
            self.module.functions.items[idx].is_memoized = fd.is_memoized;
            break :blk idx;
        } else blk: {
            var func = Function.init(alloc);
            func.name = func_name;
            func.is_effect = fd.is_effect;
            func.is_memoized = fd.is_memoized;
            break :blk self.module.addFunction(func) catch return LowerError.OutOfMemory;
        };
        self.current_func_idx = func_idx;
        errdefer self.current_func_idx = null;

        // Clear per-function type tracking (ValueRefs are function-local indices)
        self.float_refs.clearRetainingCapacity();
        self.string_refs.clearRetainingCapacity();
        self.char_refs.clearRetainingCapacity();

        // Create entry block (so param instructions can be emitted into it)
        self.current_block = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        // Set up params as instructions (C5 fix: params get proper ValueRefs)
        var params = std.ArrayListUnmanaged(Function.Param).empty;
        try self.pushScope();
        errdefer self.popScope();

        for (fd.parameters, 0..) |param, i| {
            const vref = try self.emit(.{ .param = @intCast(i) });
            if (isAstTypeFloat(param.param_type)) try self.markFloat(vref);
            if (isAstTypeChar(param.param_type)) try self.markChar(vref);
            params.append(alloc, .{
                .name = param.name,
                .value_ref = vref,
                .type_name = astTypeToName(param.param_type),
            }) catch return LowerError.OutOfMemory;
            try self.defineVar(param.name, vref);
        }
        self.currentFunc().?.params = params.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
        self.currentFunc().?.return_type_name = astTypeToName(fd.return_type);

        // Lower body statements
        try self.lowerStatements(body);

        // If block has no terminator yet, add implicit void return
        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            const void_ref = try self.emit(.{ .const_void = {} });
            self.setTerminator(.{ .ret = void_ref });
        }

        self.popScope();
        self.current_func_idx = null;
    }

    fn lowerConstDecl(self: *Lowerer, cd: *const Declaration.ConstDecl) LowerError!void {
        // Try to evaluate as a compile-time constant
        if (self.tryConstExpr(cd.value)) |cv| {
            const name = self.qualifiedName(cd.name);
            if (!self.hasConstant(name)) {
                _ = self.module.addConstant(.{
                    .name = name,
                    .value = cv,
                }) catch return LowerError.OutOfMemory;
            }
        }
        // If not a simple constant, it will be lowered as a global init function later
    }

    fn lowerTypeDecl(self: *Lowerer, td: *const Declaration.TypeDecl) LowerError!void {
        const alloc = self.irAlloc();
        const kind: ir.TypeDeclKind = switch (td.definition) {
            .sum_type => |st| blk: {
                var variants = std.ArrayListUnmanaged(ir.VariantDecl).empty;
                for (st.variants, 0..) |v, i| {
                    var field_decls = std.ArrayListUnmanaged(ir.FieldDecl).empty;
                    const field_count: u32 = if (v.fields) |fields| switch (fields) {
                        .tuple_fields => |tf| fc: {
                            for (tf, 0..) |ft, fi| {
                                field_decls.append(alloc, .{
                                    .name = astTupleFieldName(alloc, fi) catch return LowerError.OutOfMemory,
                                    .index = @intCast(fi),
                                    .type_name = astTypeToName(ft),
                                }) catch return LowerError.OutOfMemory;
                            }
                            break :fc @intCast(tf.len);
                        },
                        .record_fields => |rf| fc: {
                            for (rf, 0..) |f, fi| {
                                field_decls.append(alloc, .{
                                    .name = f.name,
                                    .index = @intCast(fi),
                                    .type_name = astTypeToName(f.field_type),
                                }) catch return LowerError.OutOfMemory;
                            }
                            break :fc @intCast(rf.len);
                        },
                    } else 0;
                    variants.append(alloc, .{
                        .name = v.name,
                        .tag = @intCast(i),
                        .field_count = field_count,
                        .field_types = field_decls.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
                    }) catch return LowerError.OutOfMemory;
                }
                break :blk .{ .sum_type = .{
                    .variants = variants.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
                } };
            },
            .product_type => |pt| blk: {
                var fields = std.ArrayListUnmanaged(ir.FieldDecl).empty;
                for (pt.fields, 0..) |f, i| {
                    fields.append(alloc, .{
                        .name = f.name,
                        .index = @intCast(i),
                        .type_name = astTypeToName(f.field_type),
                    }) catch return LowerError.OutOfMemory;
                }
                break :blk .{ .product_type = .{
                    .fields = fields.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
                } };
            },
            .type_alias => return, // Type aliases are erased in IR
        };

        // Skip if already registered (e.g., from pre-registration pass or another module)
        for (self.module.type_decls.items) |existing| {
            if (std.mem.eql(u8, existing.name, td.name)) return;
        }

        _ = self.module.addTypeDecl(.{
            .name = td.name,
            .kind = kind,
        }) catch return LowerError.OutOfMemory;
    }

    fn lowerLetDecl(self: *Lowerer, ld: *const Declaration.LetDecl) LowerError!void {
        // If the value is a closure, emit it as a named IR function so that
        // other functions can reference it via the module's function_map.
        if (ld.value.kind == .closure) {
            const cl = &ld.value.kind.closure;
            const alloc = self.irAlloc();

            // Use qualified name if lowering an imported module
            const let_name = self.qualifiedName(ld.name);

            // Reuse pre-registered placeholder if it exists
            const func_idx = if (self.module.function_map.get(let_name)) |idx| blk: {
                self.module.functions.items[idx] = Function.init(alloc);
                self.module.functions.items[idx].name = let_name;
                self.module.functions.items[idx].is_effect = cl.is_effect;
                break :blk idx;
            } else blk: {
                var func = Function.init(alloc);
                func.name = let_name;
                func.is_effect = cl.is_effect;
                break :blk self.module.addFunction(func) catch return LowerError.OutOfMemory;
            };
            self.current_func_idx = func_idx;
            errdefer self.current_func_idx = null;

            self.float_refs.clearRetainingCapacity();
            self.string_refs.clearRetainingCapacity();
            self.char_refs.clearRetainingCapacity();

            self.current_block = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

            var params = std.ArrayListUnmanaged(Function.Param).empty;
            try self.pushScope();
            errdefer self.popScope();

            for (cl.parameters, 0..) |param, i| {
                const vref = try self.emit(.{ .param = @intCast(i) });
                if (isAstTypeFloat(param.param_type)) try self.markFloat(vref);
                if (isAstTypeChar(param.param_type)) try self.markChar(vref);
                params.append(alloc, .{
                    .name = param.name,
                    .value_ref = vref,
                    .type_name = astTypeToName(param.param_type),
                }) catch return LowerError.OutOfMemory;
                try self.defineVar(param.name, vref);
            }
            self.currentFunc().?.params = params.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
            self.currentFunc().?.return_type_name = astTypeToName(cl.return_type);

            try self.lowerStatements(cl.body);

            if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
                const void_ref = try self.emit(.{ .const_void = {} });
                self.setTerminator(.{ .ret = void_ref });
            }

            self.popScope();
            self.current_func_idx = null;
        } else {
            // Non-closure: try to evaluate as a compile-time constant
            if (self.tryConstExpr(ld.value)) |cv| {
                const let_const_name = self.qualifiedName(ld.name);
                if (!self.hasConstant(let_const_name)) {
                    _ = self.module.addConstant(.{
                        .name = let_const_name,
                        .value = cv,
                    }) catch return LowerError.OutOfMemory;
                }
            }
        }
    }

    fn lowerTestDecl(self: *Lowerer, td: *const Declaration.TestDecl) LowerError!void {
        const alloc = self.irAlloc();

        // Lower test blocks as functions named "test:<name>"
        var func = Function.init(alloc);
        // Allocate a combined test name
        var name_buf = std.ArrayListUnmanaged(u8).empty;
        name_buf.appendSlice(alloc, "test:") catch return LowerError.OutOfMemory;
        name_buf.appendSlice(alloc, td.name) catch return LowerError.OutOfMemory;
        func.name = name_buf.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
        func.is_effect = true;

        // Add to module first, mutate through index
        const func_idx = self.module.addFunction(func) catch return LowerError.OutOfMemory;
        self.current_func_idx = func_idx;
        errdefer self.current_func_idx = null;

        try self.pushScope();
        errdefer self.popScope();
        self.current_block = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        try self.lowerStatements(td.body);

        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            const void_ref = try self.emit(.{ .const_void = {} });
            self.setTerminator(.{ .ret = void_ref });
        }

        self.popScope();
        self.current_func_idx = null;
    }

    fn lowerBenchDecl(self: *Lowerer, bd: *const Declaration.BenchDecl) LowerError!void {
        const alloc = self.irAlloc();

        // Lower bench blocks as functions named "bench:<name>"
        var func = Function.init(alloc);
        var name_buf = std.ArrayListUnmanaged(u8).empty;
        name_buf.appendSlice(alloc, "bench:") catch return LowerError.OutOfMemory;
        name_buf.appendSlice(alloc, bd.name) catch return LowerError.OutOfMemory;
        func.name = name_buf.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
        func.is_effect = true;

        const func_idx = self.module.addFunction(func) catch return LowerError.OutOfMemory;
        self.current_func_idx = func_idx;
        errdefer self.current_func_idx = null;

        try self.pushScope();
        errdefer self.popScope();
        self.current_block = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        try self.lowerStatements(bd.body);

        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            const void_ref = try self.emit(.{ .const_void = {} });
            self.setTerminator(.{ .ret = void_ref });
        }

        self.popScope();
        self.current_func_idx = null;
    }

    // ----------------------------------------------------------------
    // Statements
    // ----------------------------------------------------------------

    fn lowerStatements(self: *Lowerer, stmts: []const Statement) LowerError!void {
        for (stmts) |*stmt| {
            try self.lowerStatement(stmt);
        }
    }

    fn lowerStatement(self: *Lowerer, stmt: *const Statement) LowerError!void {
        if (self.nesting_depth >= max_nesting_depth) {
            self.error_context = .{
                .message = "nesting depth exceeds maximum; simplify the code or reduce nesting",
                .span = stmt.span,
            };
            return error.NestingTooDeep;
        }
        self.nesting_depth += 1;
        defer self.nesting_depth -= 1;

        switch (stmt.kind) {
            .let_binding => |*lb| try self.lowerLetBinding(lb),
            .var_binding => |*vb| try self.lowerVarBinding(vb),
            .assignment => |*a| try self.lowerAssignment(a, stmt.span),
            .expression_statement => |expr| {
                _ = try self.lowerExpression(expr);
            },
            .return_statement => |*rs| {
                if (rs.value) |val| {
                    const v = try self.lowerExpression(val);
                    self.setTerminator(.{ .ret = v });
                } else {
                    self.setTerminator(.{ .ret = null });
                }
            },
            .if_statement => |*ifs| try self.lowerIfStatement(ifs),
            .for_loop => |*fl| try self.lowerForLoop(fl),
            .while_loop => |*wl| try self.lowerWhileLoop(wl),
            .loop_statement => |*ls| try self.lowerLoopStatement(ls),
            .match_statement => |*ms| try self.lowerMatchStatement(ms),
            .break_statement => {
                // C3 fix: jump to loop exit block instead of returning
                if (self.break_target) |target| {
                    self.setTerminator(.{ .jump = target });
                } else {
                    self.setTerminator(.{ .ret = null });
                }
            },
            .block => |stmts| {
                try self.pushScope();
                errdefer self.popScope();
                try self.lowerStatements(stmts);
                self.popScope();
            },
        }
    }

    fn lowerLetBinding(self: *Lowerer, lb: *const Statement.LetBinding) LowerError!void {
        const val = try self.lowerExpression(lb.initializer);
        // Track type from explicit annotation
        if (isAstTypeChar(lb.explicit_type)) self.markChar(val) catch {};
        if (isAstTypeFloat(lb.explicit_type)) self.markFloat(val) catch {};
        // Simple identifier pattern — just bind the name
        switch (lb.pattern.kind) {
            .identifier => |id| try self.defineVar(id.name, val),
            .wildcard => {}, // Evaluate but don't bind
            else => {
                // Complex pattern — for now, just bind as-is
                // Full pattern lowering is in lowerMatchStatement
                try self.lowerPatternBindings(lb.pattern, val);
            },
        }
    }

    fn lowerVarBinding(self: *Lowerer, vb: *const Statement.VarBinding) LowerError!void {
        const init_val: ?ValueRef = if (vb.initializer) |init_expr| try self.lowerExpression(init_expr) else null;
        const slot = try self.emit(.{ .alloc_var = .{ .name = vb.name, .init_value = init_val } });
        // Track type from explicit annotation
        if (isAstTypeChar(vb.explicit_type)) self.markChar(slot) catch {};
        if (isAstTypeFloat(vb.explicit_type)) self.markFloat(slot) catch {};
        try self.defineVar(vb.name, slot);
    }

    fn lowerAssignment(self: *Lowerer, a: *const Statement.Assignment, span: Span) LowerError!void {
        const val = try self.lowerExpression(a.value);
        switch (a.target) {
            .identifier => |name| {
                const slot = self.lookupVar(name) orelse {
                    self.setErrorContext(name, span);
                    return LowerError.UndefinedVariable;
                };
                _ = try self.emit(.{ .store_var = .{ .target = slot, .value = val } });
            },
            .field_access => |ft| {
                const obj = try self.lowerExpression(ft.object);
                _ = try self.emit(.{ .field_set = .{ .object = obj, .field = ft.field, .value = val } });
            },
            .index_access => |it| {
                const obj = try self.lowerExpression(it.object);
                const idx = try self.lowerExpression(it.index);
                _ = try self.emit(.{ .index_set = .{ .object = obj, .index = idx, .value = val } });
            },
        }
    }

    fn lowerIfStatement(self: *Lowerer, ifs: *const Statement.IfStatement) LowerError!void {
        const alloc = self.irAlloc();
        const cond = try self.lowerExpression(ifs.condition);

        const then_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const else_blk = if (ifs.else_branch != null)
            self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory
        else
            merge_blk;

        self.setTerminator(.{ .branch = .{
            .condition = cond,
            .then_block = then_blk,
            .else_block = else_blk,
        } });

        // Then branch
        self.current_block = then_blk;
        try self.pushScope();
        errdefer self.popScope();
        try self.lowerStatements(ifs.then_branch);
        self.popScope();
        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            self.setTerminator(.{ .jump = merge_blk });
        }

        // Else branch
        if (ifs.else_branch) |eb| {
            self.current_block = else_blk;
            try self.pushScope();
            errdefer self.popScope();
            switch (eb) {
                .block => |stmts| try self.lowerStatements(stmts),
                .else_if => |elif_stmt| try self.lowerStatement(elif_stmt),
            }
            self.popScope();
            if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
                self.setTerminator(.{ .jump = merge_blk });
            }
        }

        self.current_block = merge_blk;
    }

    fn lowerWhileLoop(self: *Lowerer, wl: *const Statement.WhileLoop) LowerError!void {
        const alloc = self.irAlloc();

        const cond_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const body_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const exit_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .jump = cond_blk });

        // Condition block
        self.current_block = cond_blk;
        const cond = try self.lowerExpression(wl.condition);
        self.setTerminator(.{ .branch = .{
            .condition = cond,
            .then_block = body_blk,
            .else_block = exit_blk,
        } });

        // Body block (C3 fix: set break_target so break jumps to exit_blk)
        const saved_break = self.break_target;
        self.break_target = exit_blk;

        self.current_block = body_blk;
        try self.pushScope();
        errdefer self.popScope();
        try self.lowerStatements(wl.body);
        self.popScope();
        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            self.setTerminator(.{ .jump = cond_blk });
        }

        self.break_target = saved_break;
        self.current_block = exit_blk;
    }

    fn lowerLoopStatement(self: *Lowerer, ls: *const Statement.LoopStatement) LowerError!void {
        const alloc = self.irAlloc();

        const body_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const exit_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .jump = body_blk });

        // C3 fix: set break_target so break jumps to exit_blk
        const saved_break = self.break_target;
        self.break_target = exit_blk;

        self.current_block = body_blk;
        try self.pushScope();
        errdefer self.popScope();
        try self.lowerStatements(ls.body);
        self.popScope();
        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            self.setTerminator(.{ .jump = body_blk });
        }

        self.break_target = saved_break;
        self.current_block = exit_blk;
    }

    fn lowerForLoop(self: *Lowerer, fl: *const Statement.ForLoop) LowerError!void {
        const alloc = self.irAlloc();

        // Lower the iterable expression
        const iterable = try self.lowerExpression(fl.iterable);

        // Get the length of the iterable
        const len = try self.emit(.{ .array_len = iterable });

        // Create a mutable index variable initialized to 0
        const zero = try self.emit(.{ .const_int = .{ .value = 0 } });
        const idx_slot = try self.emit(.{ .alloc_var = .{ .name = "for$idx", .init_value = zero } });

        // Create blocks: cond, body, exit
        const cond_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const body_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const exit_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        // Jump from current block to condition
        self.setTerminator(.{ .jump = cond_blk });

        // Condition block: check idx < len
        self.current_block = cond_blk;
        const idx_val = try self.emit(.{ .load_var = idx_slot });
        const cond = try self.emit(.{ .cmp = .{ .op = .lt, .left = idx_val, .right = len } });
        self.setTerminator(.{ .branch = .{
            .condition = cond,
            .then_block = body_blk,
            .else_block = exit_blk,
        } });

        // Body block: extract element, bind pattern, execute body, increment
        const saved_break = self.break_target;
        self.break_target = exit_blk;

        self.current_block = body_blk;
        try self.pushScope();
        errdefer self.popScope();

        // Load index and get element
        const body_idx = try self.emit(.{ .load_var = idx_slot });
        const elem = try self.emit(.{ .index_get = .{ .object = iterable, .index = body_idx } });

        // Bind the loop pattern to the element
        try self.lowerPatternBindings(fl.pattern, elem);

        // Lower the loop body
        try self.lowerStatements(fl.body);

        self.popScope();

        // Increment index (only if block not terminated by return/break)
        if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
            const cur_idx = try self.emit(.{ .load_var = idx_slot });
            const one = try self.emit(.{ .const_int = .{ .value = 1 } });
            const next_idx = try self.emit(.{ .int_binop = .{ .op = .add, .left = cur_idx, .right = one } });
            _ = try self.emit(.{ .store_var = .{ .target = idx_slot, .value = next_idx } });
            self.setTerminator(.{ .jump = cond_blk });
        }

        self.break_target = saved_break;
        self.current_block = exit_blk;
    }

    fn lowerMatchStatement(self: *Lowerer, ms: *const Statement.MatchStatement) LowerError!void {
        const alloc = self.irAlloc();
        const subject = try self.lowerExpression(ms.subject);

        if (ms.arms.len == 0) return;

        // Derive context type for variant disambiguation
        const context_type = inferTypeFromArms(ms.arms) orelse self.inferTypeFromSubject(subject);

        // Optimization: if all arms are constructor patterns (with optional
        // wildcard/identifier default), emit a switch_tag instead of sequential branches.
        if (self.canUseSwitchTag(ms.arms, context_type)) {
            return self.lowerMatchStatementSwitch(ms.arms, subject, context_type);
        }

        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        // For each arm, create a block
        for (ms.arms) |*arm| {
            const arm_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
            const next_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

            // Generate condition check for this arm's pattern
            const matches = try self.lowerPatternCheck(arm.pattern, subject, context_type);

            // Apply guard if present
            const final_cond = if (arm.guard) |guard| blk: {
                const guard_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
                self.setTerminator(.{ .branch = .{
                    .condition = matches,
                    .then_block = guard_blk,
                    .else_block = next_blk,
                } });
                self.current_block = guard_blk;
                const guard_val = try self.lowerExpression(guard);
                break :blk guard_val;
            } else matches;

            self.setTerminator(.{ .branch = .{
                .condition = final_cond,
                .then_block = arm_blk,
                .else_block = next_blk,
            } });

            // Arm body
            self.current_block = arm_blk;
            try self.pushScope();
            errdefer self.popScope();
            try self.lowerPatternBindings(arm.pattern, subject);
            try self.lowerStatements(arm.body);
            self.popScope();
            if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
                self.setTerminator(.{ .jump = merge_blk });
            }

            self.current_block = next_blk;
        }

        // After all arms (default unreachable)
        self.setTerminator(.{ .jump = merge_blk });
        self.current_block = merge_blk;
    }

    /// Check if a match can be lowered to a switch_tag terminator.
    /// Requires: all arms are constructor patterns (with optional trailing wildcard/identifier),
    /// no guards, and no nested refutable sub-patterns in the constructors.
    fn canUseSwitchTag(self: *Lowerer, arms: anytype, context_type: ?[]const u8) bool {
        _ = self;
        if (arms.len < 2) return false;
        var has_constructor = false;
        for (arms) |*arm| {
            if (arm.guard != null) return false;
            switch (arm.pattern.kind) {
                .constructor => |c| {
                    has_constructor = true;
                    // Check sub-patterns are all irrefutable
                    if (c.arguments) |args| {
                        for (args) |arg| {
                            const inner = switch (arg) {
                                .positional => |p| p,
                                .named => |n| n.pattern,
                            };
                            if (!inner.isIrrefutable()) return false;
                        }
                    }
                },
                .wildcard, .identifier => {}, // allowed as default arm
                else => {
                    _ = context_type;
                    return false;
                },
            }
        }
        return has_constructor;
    }

    /// Emit a match statement using switch_tag for constructor-only patterns.
    fn lowerMatchStatementSwitch(self: *Lowerer, arms: anytype, subject: ValueRef, context_type: ?[]const u8) LowerError!void {
        const alloc = self.irAlloc();
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        const tag = try self.emit(.{ .get_tag = subject });

        var cases = std.ArrayListUnmanaged(Terminator.SwitchCase).empty;
        var default_block: ?BlockId = null;

        // Create blocks and cases for each arm
        const ArmBlock = struct { block: BlockId, arm_idx: usize };
        var arm_blocks = std.ArrayListUnmanaged(ArmBlock).empty;

        for (arms, 0..) |*arm, idx| {
            const arm_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
            arm_blocks.append(alloc, .{ .block = arm_blk, .arm_idx = idx }) catch return LowerError.OutOfMemory;

            switch (arm.pattern.kind) {
                .constructor => |c| {
                    const type_name: ?[]const u8 = if (c.type_path) |tp|
                        (if (tp.len > 0) tp[0] else null)
                    else
                        context_type;
                    const tag_value = self.lookupVariantTag(c.variant_name, type_name) orelse 0;
                    cases.append(alloc, .{ .tag = tag_value, .block = arm_blk }) catch return LowerError.OutOfMemory;
                },
                .wildcard, .identifier => {
                    default_block = arm_blk;
                },
                else => unreachable, // canUseSwitchTag already checked
            }
        }

        // If no wildcard/identifier default, use merge_blk as unreachable default
        const default = default_block orelse merge_blk;

        self.setTerminator(.{ .switch_tag = .{
            .value = tag,
            .cases = cases.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            .default = default,
        } });

        // Emit arm bodies
        for (arm_blocks.items) |ab| {
            self.current_block = ab.block;
            try self.pushScope();
            errdefer self.popScope();
            try self.lowerPatternBindings(arms[ab.arm_idx].pattern, subject);
            try self.lowerStatements(arms[ab.arm_idx].body);
            self.popScope();
            if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
                self.setTerminator(.{ .jump = merge_blk });
            }
        }

        self.current_block = merge_blk;
    }

    // ----------------------------------------------------------------
    // Expressions
    // ----------------------------------------------------------------

    fn lowerExpression(self: *Lowerer, expr: *const Expression) LowerError!ValueRef {
        if (self.nesting_depth >= max_nesting_depth) {
            self.error_context = .{
                .message = "nesting depth exceeds maximum; simplify the expression or reduce nesting",
                .span = expr.span,
            };
            return error.NestingTooDeep;
        }
        self.nesting_depth += 1;
        defer self.nesting_depth -= 1;

        return switch (expr.kind) {
            .integer_literal => |lit| self.emit(.{ .const_int = .{ .value = lit.value } }),
            .float_literal => |lit| self.emit(.{ .const_float = lit.value }),
            .string_literal => |lit| blk: {
                const ref = try self.emit(.{ .const_string = lit.value });
                try self.markString(ref);
                break :blk ref;
            },
            .char_literal => |lit| self.emit(.{ .const_char = lit.value }),
            .bool_literal => |b| self.emit(.{ .const_bool = b }),
            .identifier => |id| {
                if (self.lookupVar(id.name)) |ref| return ref;
                // Fall back to module-level function lookup
                if (self.module.function_map.get(id.name) != null) {
                    return self.emit(.{ .func_ref = id.name });
                }
                // Check import map for cross-module function references
                if (self.import_map.get(id.name)) |qualified| {
                    if (self.module.function_map.get(qualified) != null) {
                        return self.emit(.{ .func_ref = qualified });
                    }
                }
                // Fall back to module-level constant lookup
                for (self.module.constants.items) |c| {
                    if (std.mem.eql(u8, c.name, id.name)) {
                        return switch (c.value) {
                            .integer => |v| self.emit(.{ .const_int = .{ .value = v } }),
                            .float => |v| self.emit(.{ .const_float = v }),
                            .string => |v| self.emit(.{ .const_string = v }),
                            .boolean => |v| self.emit(.{ .const_bool = v }),
                            .char => |v| self.emit(.{ .const_char = v }),
                            .void_val => self.emit(.{ .const_void = {} }),
                        };
                    }
                }
                // Check import map for cross-module constant lookup
                if (self.import_map.get(id.name)) |qualified| {
                    for (self.module.constants.items) |c| {
                        if (std.mem.eql(u8, c.name, qualified)) {
                            return switch (c.value) {
                                .integer => |v| self.emit(.{ .const_int = .{ .value = v } }),
                                .float => |v| self.emit(.{ .const_float = v }),
                                .string => |v| self.emit(.{ .const_string = v }),
                                .boolean => |v| self.emit(.{ .const_bool = v }),
                                .char => |v| self.emit(.{ .const_char = v }),
                                .void_val => self.emit(.{ .const_void = {} }),
                            };
                        }
                    }
                }
                self.setErrorContext(id.name, expr.span);
                return LowerError.UndefinedVariable;
            },
            .binary => |*bin| self.lowerBinaryOp(bin),
            .unary => |*un| self.lowerUnaryOp(un),
            .function_call => |*call| self.lowerFunctionCall(call),
            .method_call => |*mc| self.lowerMethodCall(mc),
            .field_access => |*fa| self.lowerFieldAccess(fa),
            .index_access => |*ia| self.lowerIndexAccess(ia),
            .tuple_access => |*ta| self.lowerTupleAccess(ta),
            .tuple_literal => |*tl| self.lowerTupleLiteral(tl),
            .array_literal => |*al| self.lowerArrayLiteral(al),
            .record_literal => |*rl| self.lowerRecordLiteral(rl),
            .variant_constructor => |*vc| self.lowerVariantConstructor(vc),
            .closure => |*cl| self.lowerClosure(cl),
            .if_expr => |*ie| self.lowerIfExpr(ie),
            .match_expr => |*me| self.lowerMatchExpr(me),
            .interpolated_string => |*is| self.lowerInterpolatedString(is),
            .grouped => |inner| self.lowerExpression(inner),
            .try_expr => |inner| self.lowerTryExpr(inner),
            .null_coalesce => |*nc| self.lowerNullCoalesce(nc),
            .type_cast => |*tc| {
                // Type casts are mostly erased in IR; the value passes through
                return self.lowerExpression(tc.expression);
            },
            .range => return LowerError.UnsupportedExpression,
            .self_expr, .self_type_expr => return LowerError.UnsupportedExpression,
        };
    }

    fn lowerBinaryOp(self: *Lowerer, bin: *const Expression.BinaryOp) LowerError!ValueRef {
        // Short-circuit for logical operators
        switch (bin.operator) {
            .logical_and => return self.lowerLogicalAnd(bin),
            .logical_or => return self.lowerLogicalOr(bin),
            else => {},
        }

        const left = try self.lowerExpression(bin.left);
        const right = try self.lowerExpression(bin.right);

        // C1 fix: choose int_binop vs float_binop based on operand types
        const is_float = self.isFloatValue(left) or self.isFloatValue(right);
        const is_string = self.isStringValue(left) or self.isStringValue(right);

        return switch (bin.operator) {
            .add => if (is_string) blk: {
                const alloc = self.irAlloc();
                const parts = try alloc.alloc(ValueRef, 2);
                parts[0] = left;
                parts[1] = right;
                const ref = try self.emit(.{ .str_concat = .{ .parts = parts } });
                try self.markString(ref);
                break :blk ref;
            } else if (is_float)
                self.emit(.{ .float_binop = .{ .op = .add, .left = left, .right = right } })
            else
                self.emit(.{ .int_binop = .{ .op = .add, .left = left, .right = right } }),
            .subtract => if (is_float)
                self.emit(.{ .float_binop = .{ .op = .sub, .left = left, .right = right } })
            else
                self.emit(.{ .int_binop = .{ .op = .sub, .left = left, .right = right } }),
            .multiply => if (is_float)
                self.emit(.{ .float_binop = .{ .op = .mul, .left = left, .right = right } })
            else
                self.emit(.{ .int_binop = .{ .op = .mul, .left = left, .right = right } }),
            .divide => if (is_float)
                self.emit(.{ .float_binop = .{ .op = .div, .left = left, .right = right } })
            else
                self.emit(.{ .int_binop = .{ .op = .div, .left = left, .right = right } }),
            .modulo => if (is_float)
                self.emit(.{ .float_binop = .{ .op = .mod, .left = left, .right = right } })
            else
                self.emit(.{ .int_binop = .{ .op = .mod, .left = left, .right = right } }),
            .equal => self.emit(.{ .cmp = .{ .op = .eq, .left = left, .right = right } }),
            .not_equal => self.emit(.{ .cmp = .{ .op = .ne, .left = left, .right = right } }),
            .less_than => self.emit(.{ .cmp = .{ .op = .lt, .left = left, .right = right } }),
            .greater_than => self.emit(.{ .cmp = .{ .op = .gt, .left = left, .right = right } }),
            .less_equal => self.emit(.{ .cmp = .{ .op = .le, .left = left, .right = right } }),
            .greater_equal => self.emit(.{ .cmp = .{ .op = .ge, .left = left, .right = right } }),
            .logical_and, .logical_or => unreachable,
            .is, .in_op => return LowerError.UnsupportedExpression,
        };
    }

    fn lowerLogicalAnd(self: *Lowerer, bin: *const Expression.BinaryOp) LowerError!ValueRef {
        const alloc = self.irAlloc();
        const left = try self.lowerExpression(bin.left);
        // Capture AFTER evaluating left — bin.left may span multiple blocks
        // (e.g. nested &&), so current_block may have changed.
        const left_blk = self.current_block;

        const right_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .branch = .{
            .condition = left,
            .then_block = right_blk,
            .else_block = merge_blk,
        } });

        self.current_block = right_blk;
        const right = try self.lowerExpression(bin.right);
        const right_end_blk = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        // L1 fix: removed dead false_val emission
        self.current_block = merge_blk;
        const incoming = try alloc.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .block = left_blk, .value = left };
        incoming[1] = .{ .block = right_end_blk, .value = right };
        return self.emit(.{ .phi = .{ .incoming = incoming } });
    }

    fn lowerLogicalOr(self: *Lowerer, bin: *const Expression.BinaryOp) LowerError!ValueRef {
        const alloc = self.irAlloc();
        const left = try self.lowerExpression(bin.left);
        // Capture AFTER evaluating left — bin.left may span multiple blocks
        const left_blk = self.current_block;

        const right_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .branch = .{
            .condition = left,
            .then_block = merge_blk,
            .else_block = right_blk,
        } });

        self.current_block = right_blk;
        const right = try self.lowerExpression(bin.right);
        const right_end_blk = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        self.current_block = merge_blk;
        const incoming = try alloc.alloc(Instruction.PhiIncoming, 2);
        incoming[0] = .{ .block = left_blk, .value = left };
        incoming[1] = .{ .block = right_end_blk, .value = right };
        return self.emit(.{ .phi = .{ .incoming = incoming } });
    }

    fn lowerUnaryOp(self: *Lowerer, un: *const Expression.UnaryOp) LowerError!ValueRef {
        const operand = try self.lowerExpression(un.operand);
        return switch (un.operator) {
            // C2 fix: choose int_neg vs float_neg based on operand type
            .negate => if (self.isFloatValue(operand))
                self.emit(.{ .float_neg = operand })
            else
                self.emit(.{ .int_neg = operand }),
            .logical_not => self.emit(.{ .log_not = operand }),
        };
    }

    fn lowerFunctionCall(self: *Lowerer, call: *const Expression.FunctionCall) LowerError!ValueRef {
        const alloc = self.irAlloc();

        // Check for builtin calls (std.io.println, etc.)
        if (self.tryResolveBuiltin(call.callee)) |builtin_name| {
            var args = std.ArrayListUnmanaged(ValueRef).empty;
            for (call.arguments) |arg| {
                args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            return self.emit(.{ .call_builtin = .{
                .name = builtin_name,
                .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            } });
        }

        // Check for direct named function calls (avoid indirect call overhead)
        if (self.tryResolveFuncName(call.callee)) |func_name| {
            var args = std.ArrayListUnmanaged(ValueRef).empty;
            for (call.arguments) |arg| {
                args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            return self.emit(.{ .call_direct = .{
                .name = func_name,
                .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            } });
        }

        // Check for standalone runtime builtins (to_string, to_float, assert, etc.)
        if (try self.tryResolveStandaloneBuiltin(call)) |result| {
            return result;
        }

        // General case: indirect call through a value
        const callee = try self.lowerExpression(call.callee);
        var args = std.ArrayListUnmanaged(ValueRef).empty;
        for (call.arguments) |arg| {
            args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
        }
        return self.emit(.{ .call = .{
            .callee = callee,
            .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
        } });
    }

    /// Check if an expression is a known builtin like std.io.println or std.list.map.
    /// Returns the builtin name if matched.
    /// Matches 3-level field access: std.<module>.<method>
    fn tryResolveBuiltin(self: *Lowerer, expr: *const Expression) ?[]const u8 {
        _ = self;
        if (expr.kind != .field_access) return null;
        const fa = &expr.kind.field_access;
        const method = fa.field;

        // Check if object is std.<module> (another field_access)
        if (fa.object.kind != .field_access) return null;
        const fa2 = &fa.object.kind.field_access;
        const module_name = fa2.field;

        // Check if root is "std" identifier
        if (fa2.object.kind != .identifier) return null;
        if (!std.mem.eql(u8, fa2.object.kind.identifier.name, "std")) return null;

        // std.io.* builtins (function call form)
        if (std.mem.eql(u8, module_name, "io")) {
            if (std.mem.eql(u8, method, "println") or
                std.mem.eql(u8, method, "print") or
                std.mem.eql(u8, method, "eprintln"))
            {
                return method;
            }
        }

        // Delegate to the shared builtin table (covers all std.* modules)
        return resolveStdBuiltin(module_name, method);
    }

    /// Check if an expression is a direct reference to a known function.
    /// Returns the function name if it's a simple identifier referencing a module function.
    fn tryResolveFuncName(self: *Lowerer, expr: *const Expression) ?[]const u8 {
        if (expr.kind != .identifier) return null;
        const name = expr.kind.identifier.name;
        // Only match if it's a module-level function (not a local variable)
        if (self.lookupVar(name) != null) return null;
        if (self.module.function_map.get(name) != null) return name;
        // Check import map for cross-module function references
        if (self.import_map.get(name)) |qualified| {
            if (self.module.function_map.get(qualified) != null) return qualified;
        }
        return null;
    }

    /// Check if a function call targets a standalone runtime builtin (e.g., bare
    /// `to_string(x)`, `to_float(x)`, `assert(cond, msg)`). These are top-level
    /// builtins recognised by the resolver/interpreter but without a `std.*` prefix.
    /// For polymorphic builtins like `to_string`, the dispatched builtin name depends
    /// on the argument's tracked type (char → char_to_string, float → float_to_string,
    /// int → int_to_string).
    fn tryResolveStandaloneBuiltin(self: *Lowerer, call: *const Expression.FunctionCall) LowerError!?ValueRef {
        if (call.callee.kind != .identifier) return null;
        const name = call.callee.kind.identifier.name;
        // Only match if NOT already resolved as a user function or local variable
        if (self.lookupVar(name) != null) return null;
        if (self.module.function_map.get(name) != null) return null;
        if (self.import_map.get(name)) |qualified| {
            if (self.module.function_map.get(qualified) != null) return null;
        }

        const alloc = self.irAlloc();
        const eql = std.mem.eql;

        if (eql(u8, name, "to_string")) {
            if (call.arguments.len != 1) return null;
            const arg = try self.lowerExpression(call.arguments[0]);
            // Dispatch based on tracked type of argument
            const builtin_name: []const u8 = if (self.isCharValue(arg))
                "char_to_string"
            else if (self.isFloatValue(arg))
                "float_to_string"
            else
                "int_to_string";
            const ref = try self.emit(.{ .call_builtin = .{
                .name = builtin_name,
                .args = blk: {
                    var a = std.ArrayListUnmanaged(ValueRef).empty;
                    a.append(alloc, arg) catch return LowerError.OutOfMemory;
                    break :blk a.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } });
            try self.markString(ref);
            return ref;
        }

        if (eql(u8, name, "to_float")) {
            if (call.arguments.len != 1) return null;
            const arg = try self.lowerExpression(call.arguments[0]);
            const builtin_name: []const u8 = if (self.isStringValue(arg))
                "to_float_string"
            else
                "float_from_int";
            const ref = try self.emit(.{ .call_builtin = .{
                .name = builtin_name,
                .args = blk: {
                    var a = std.ArrayListUnmanaged(ValueRef).empty;
                    a.append(alloc, arg) catch return LowerError.OutOfMemory;
                    break :blk a.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } });
            try self.markFloat(ref);
            return ref;
        }

        if (eql(u8, name, "to_int")) {
            if (call.arguments.len != 1) return null;
            const arg = try self.lowerExpression(call.arguments[0]);
            const builtin_name: []const u8 = if (self.isStringValue(arg))
                "int_parse"
            else if (self.isFloatValue(arg))
                "float_to_int"
            else
                "identity";
            return try self.emit(.{ .call_builtin = .{
                .name = builtin_name,
                .args = blk: {
                    var a = std.ArrayListUnmanaged(ValueRef).empty;
                    a.append(alloc, arg) catch return LowerError.OutOfMemory;
                    break :blk a.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
                },
            } });
        }

        if (eql(u8, name, "assert")) {
            // assert(condition, message) or assert(condition)
            var args = std.ArrayListUnmanaged(ValueRef).empty;
            for (call.arguments) |arg| {
                args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            return try self.emit(.{ .call_builtin = .{
                .name = "assert",
                .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            } });
        }

        if (eql(u8, name, "print") or eql(u8, name, "println")) {
            var args = std.ArrayListUnmanaged(ValueRef).empty;
            for (call.arguments) |arg| {
                args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            return try self.emit(.{ .call_builtin = .{
                .name = name,
                .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            } });
        }

        return null;
    }

    fn lowerMethodCall(self: *Lowerer, mc: *const Expression.MethodCall) LowerError!ValueRef {
        const alloc = self.irAlloc();

        // Check for builtin method calls (std.io.println, etc.)
        if (self.tryResolveMethodBuiltin(mc.object, mc.method)) |builtin_name| {
            var args = std.ArrayListUnmanaged(ValueRef).empty;
            for (mc.arguments) |arg| {
                args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            const ref = try self.emit(.{ .call_builtin = .{
                .name = builtin_name,
                .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            } });
            // Mark string-returning builtins
            if (isStringReturningBuiltin(builtin_name)) {
                try self.markString(ref);
            }
            return ref;
        }

        // General case: lower object and emit method_call instruction
        const obj = try self.lowerExpression(mc.object);
        var args = std.ArrayListUnmanaged(ValueRef).empty;
        for (mc.arguments) |arg| {
            args.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
        }
        return self.emit(.{ .method_call = .{
            .object = obj,
            .method = mc.method,
            .args = args.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
        } });
    }

    /// Check if a method call is a builtin like std.io.println.
    /// object is the receiver expression, method is the method name.
    /// Returns a canonical builtin name if matched.
    fn tryResolveMethodBuiltin(_: *Lowerer, object: *const Expression, method: []const u8) ?[]const u8 {
        // Match std.<module>.<method>
        if (object.kind != .field_access) return null;
        const fa = &object.kind.field_access;
        const module_name = fa.field;

        if (fa.object.kind != .identifier) return null;
        if (!std.mem.eql(u8, fa.object.kind.identifier.name, "std")) return null;

        return resolveStdBuiltin(module_name, method);
    }

    /// Check if a builtin returns a string value (for codegen type tracking).
    fn isStringReturningBuiltin(name: []const u8) bool {
        const eql = std.mem.eql;
        return eql(u8, name, "int_to_string") or eql(u8, name, "float_to_string") or
            eql(u8, name, "string_trim") or eql(u8, name, "string_substring") or
            eql(u8, name, "string_to_upper") or eql(u8, name, "string_to_lower") or
            eql(u8, name, "string_replace") or eql(u8, name, "string_concat") or
            eql(u8, name, "string_from_bool") or eql(u8, name, "builder_build") or
            eql(u8, name, "read_line");
    }

    /// Unified lookup for std.<module>.<method> → canonical builtin name.
    /// Single source of truth for all std.* builtin resolution.
    fn resolveStdBuiltin(module_name: []const u8, method: []const u8) ?[]const u8 {
        const eql = std.mem.eql;
        // std.io
        if (eql(u8, module_name, "io")) {
            if (eql(u8, method, "println") or eql(u8, method, "print") or
                eql(u8, method, "eprintln") or eql(u8, method, "eprint") or
                eql(u8, method, "read_line")) return method;
        }
        // std.int
        if (eql(u8, module_name, "int")) {
            if (eql(u8, method, "to_string")) return "int_to_string";
            if (eql(u8, method, "abs")) return "int_abs";
            if (eql(u8, method, "min")) return "int_min";
            if (eql(u8, method, "max")) return "int_max";
            if (eql(u8, method, "sign")) return "int_sign";
            if (eql(u8, method, "parse")) return "int_parse";
            if (eql(u8, method, "to_i64")) return "int_to_i64";
            if (eql(u8, method, "to_i32")) return "int_to_i32";
        }
        // std.float
        if (eql(u8, module_name, "float")) {
            if (eql(u8, method, "to_string")) return "float_to_string";
            if (eql(u8, method, "abs")) return "float_abs";
            if (eql(u8, method, "floor")) return "float_floor";
            if (eql(u8, method, "ceil")) return "float_ceil";
            if (eql(u8, method, "round")) return "float_round";
            if (eql(u8, method, "sqrt")) return "float_sqrt";
            if (eql(u8, method, "min")) return "float_min";
            if (eql(u8, method, "max")) return "float_max";
            if (eql(u8, method, "is_nan")) return "float_is_nan";
            if (eql(u8, method, "is_infinite")) return "float_is_infinite";
            if (eql(u8, method, "from_int")) return "float_from_int";
            if (eql(u8, method, "parse")) return "float_parse";
        }
        // std.string
        if (eql(u8, module_name, "string")) {
            if (eql(u8, method, "length")) return "string_length";
            if (eql(u8, method, "byte_length")) return "string_byte_length";
            if (eql(u8, method, "char_at")) return "string_char_at";
            if (eql(u8, method, "split")) return "string_split";
            if (eql(u8, method, "trim")) return "string_trim";
            if (eql(u8, method, "concat")) return "string_concat";
            if (eql(u8, method, "contains")) return "string_contains";
            if (eql(u8, method, "starts_with")) return "string_starts_with";
            if (eql(u8, method, "ends_with")) return "string_ends_with";
            if (eql(u8, method, "substring")) return "string_substring";
            if (eql(u8, method, "index_of")) return "string_index_of";
            if (eql(u8, method, "equals")) return "string_equals";
            if (eql(u8, method, "to_upper")) return "string_to_upper";
            if (eql(u8, method, "to_lower")) return "string_to_lower";
            if (eql(u8, method, "replace")) return "string_replace";
            if (eql(u8, method, "parse_int")) return "string_parse_int";
            if (eql(u8, method, "parse_float")) return "string_parse_float";
            if (eql(u8, method, "is_valid_utf8")) return "string_is_valid_utf8";
            if (eql(u8, method, "chars")) return "string_chars";
            if (eql(u8, method, "from_int") or eql(u8, method, "from_i32") or
                eql(u8, method, "from_i64")) return "int_to_string";
            if (eql(u8, method, "from_float") or eql(u8, method, "from_f32") or
                eql(u8, method, "from_f64")) return "float_to_string";
            if (eql(u8, method, "from_bool")) return "string_from_bool";
        }
        // std.char
        if (eql(u8, module_name, "char")) {
            if (eql(u8, method, "to_i") or eql(u8, method, "to_i32")) return "char_to_int";
            if (eql(u8, method, "from_i32")) return "char_from_int";
        }
        // std.math
        if (eql(u8, module_name, "math")) {
            if (eql(u8, method, "trunc_to_i64")) return "math_trunc_to_i64";
        }
        // std.list
        if (eql(u8, module_name, "list")) {
            if (eql(u8, method, "empty")) return "list_empty";
            if (eql(u8, method, "singleton")) return "list_singleton";
            if (eql(u8, method, "cons")) return "list_cons";
            if (eql(u8, method, "head")) return "list_head";
            if (eql(u8, method, "tail")) return "list_tail";
            if (eql(u8, method, "length")) return "list_length";
            if (eql(u8, method, "map")) return "list_map";
            if (eql(u8, method, "filter")) return "list_filter";
            if (eql(u8, method, "fold")) return "list_fold";
            if (eql(u8, method, "fold_right")) return "list_fold_right";
            if (eql(u8, method, "foreach")) return "list_foreach";
            if (eql(u8, method, "find")) return "list_find";
            if (eql(u8, method, "any")) return "list_any";
            if (eql(u8, method, "all")) return "list_all";
            if (eql(u8, method, "reverse")) return "list_reverse";
            if (eql(u8, method, "append")) return "list_append";
            if (eql(u8, method, "concat")) return "list_concat";
            if (eql(u8, method, "flatten")) return "list_flatten";
            if (eql(u8, method, "take")) return "list_take";
            if (eql(u8, method, "drop")) return "list_drop";
            if (eql(u8, method, "zip")) return "list_zip";
            if (eql(u8, method, "parallel_map")) return "list_map";
            if (eql(u8, method, "parallel_filter")) return "list_filter";
            if (eql(u8, method, "parallel_fold")) return "list_fold";
        }
        // std.option
        if (eql(u8, module_name, "option")) {
            if (eql(u8, method, "map")) return "option_map";
            if (eql(u8, method, "and_then")) return "option_and_then";
            if (eql(u8, method, "unwrap_or")) return "option_unwrap_or";
            if (eql(u8, method, "is_some")) return "option_is_some";
            if (eql(u8, method, "is_none")) return "option_is_none";
        }
        // std.result
        if (eql(u8, module_name, "result")) {
            if (eql(u8, method, "map")) return "result_map";
            if (eql(u8, method, "map_err")) return "result_map_err";
            if (eql(u8, method, "and_then")) return "result_and_then";
            if (eql(u8, method, "unwrap_or")) return "result_unwrap_or";
            if (eql(u8, method, "is_ok")) return "result_is_ok";
            if (eql(u8, method, "is_err")) return "result_is_err";
        }
        // std.map
        if (eql(u8, module_name, "map")) {
            if (eql(u8, method, "new")) return "map_new";
            if (eql(u8, method, "put")) return "map_put";
            if (eql(u8, method, "get")) return "map_get";
            if (eql(u8, method, "contains")) return "map_contains";
            if (eql(u8, method, "remove")) return "map_remove";
            if (eql(u8, method, "keys")) return "map_keys";
            if (eql(u8, method, "values")) return "map_values";
            if (eql(u8, method, "entries")) return "map_entries";
            if (eql(u8, method, "size")) return "map_size";
            if (eql(u8, method, "is_empty")) return "map_is_empty";
        }
        // std.fs
        if (eql(u8, module_name, "fs")) {
            if (eql(u8, method, "read_file")) return "fs_read_file";
            if (eql(u8, method, "write_file")) return "fs_write_file";
            if (eql(u8, method, "exists")) return "fs_exists";
            if (eql(u8, method, "remove")) return "fs_remove";
            if (eql(u8, method, "append_file")) return "fs_append_file";
            if (eql(u8, method, "read_dir")) return "fs_read_dir";
            if (eql(u8, method, "is_file")) return "fs_is_file";
            if (eql(u8, method, "is_dir")) return "fs_is_dir";
            if (eql(u8, method, "create_dir")) return "fs_create_dir";
        }
        // std.time
        if (eql(u8, module_name, "time")) {
            if (eql(u8, method, "now")) return "time_now";
            if (eql(u8, method, "sleep")) return "time_sleep";
            if (eql(u8, method, "elapsed")) return "time_elapsed";
        }
        // std.env
        if (eql(u8, module_name, "env")) {
            if (eql(u8, method, "args")) return "env_args";
        }
        // std.assert
        if (eql(u8, module_name, "assert")) {
            if (eql(u8, method, "assert_eq")) return "assert_eq";
            if (eql(u8, method, "assert_not_eq")) return "assert_not_eq";
            if (eql(u8, method, "assert_contains")) return "assert_contains";
            if (eql(u8, method, "assert_true") or eql(u8, method, "assert")) return "assert_true";
            if (eql(u8, method, "assert_false")) return "assert_false";
            if (eql(u8, method, "fail")) return "assert_fail";
        }
        // std.convert
        if (eql(u8, module_name, "convert")) {
            if (eql(u8, method, "i32_to_i64") or eql(u8, method, "int_to_i64")) return "int_to_i64";
            if (eql(u8, method, "i64_to_i32") or eql(u8, method, "int_to_i32")) return "int_to_i32";
            if (eql(u8, method, "int_to_float") or eql(u8, method, "i64_to_f64")) return "float_from_int";
            if (eql(u8, method, "float_to_int") or eql(u8, method, "f64_to_i64")) return "math_trunc_to_i64";
            if (eql(u8, method, "int_to_string")) return "int_to_string";
            if (eql(u8, method, "float_to_string")) return "float_to_string";
        }
        // std.builder
        if (eql(u8, module_name, "builder")) {
            if (eql(u8, method, "new")) return "builder_new";
            if (eql(u8, method, "append")) return "builder_append";
            if (eql(u8, method, "append_char")) return "builder_append_char";
            if (eql(u8, method, "append_int")) return "builder_append_int";
            if (eql(u8, method, "append_float")) return "builder_append_float";
            if (eql(u8, method, "build")) return "builder_build";
            if (eql(u8, method, "clear")) return "builder_clear";
            if (eql(u8, method, "length")) return "builder_length";
        }
        // std.net
        if (eql(u8, module_name, "net")) {
            if (eql(u8, method, "tcp_listen")) return "net_tcp_listen";
            if (eql(u8, method, "accept")) return "net_accept";
            if (eql(u8, method, "read")) return "net_read";
            if (eql(u8, method, "write")) return "net_write";
            if (eql(u8, method, "close")) return "net_close";
            if (eql(u8, method, "close_listener")) return "net_close_listener";
            if (eql(u8, method, "http_request")) return "net_http_request";
        }
        return null;
    }

    fn lowerFieldAccess(self: *Lowerer, fa: *const Expression.FieldAccess) LowerError!ValueRef {
        const obj = try self.lowerExpression(fa.object);
        return self.emit(.{ .field_get = .{ .object = obj, .field = fa.field } });
    }

    fn lowerIndexAccess(self: *Lowerer, ia: *const Expression.IndexAccess) LowerError!ValueRef {
        const obj = try self.lowerExpression(ia.object);
        const idx = try self.lowerExpression(ia.index);
        return self.emit(.{ .index_get = .{ .object = obj, .index = idx } });
    }

    fn lowerTupleAccess(self: *Lowerer, ta: *const Expression.TupleAccess) LowerError!ValueRef {
        const tuple = try self.lowerExpression(ta.tuple);
        return self.emit(.{ .tuple_get = .{ .tuple = tuple, .index = ta.index } });
    }

    fn lowerTupleLiteral(self: *Lowerer, tl: *const Expression.TupleLiteral) LowerError!ValueRef {
        const alloc = self.irAlloc();
        var elems = std.ArrayListUnmanaged(ValueRef).empty;
        for (tl.elements) |elem| {
            elems.append(alloc, try self.lowerExpression(elem)) catch return LowerError.OutOfMemory;
        }
        return self.emit(.{ .make_tuple = elems.toOwnedSlice(alloc) catch return LowerError.OutOfMemory });
    }

    fn lowerArrayLiteral(self: *Lowerer, al: *const Expression.ArrayLiteral) LowerError!ValueRef {
        const alloc = self.irAlloc();
        var elems = std.ArrayListUnmanaged(ValueRef).empty;
        for (al.elements) |elem| {
            elems.append(alloc, try self.lowerExpression(elem)) catch return LowerError.OutOfMemory;
        }
        return self.emit(.{ .make_array = elems.toOwnedSlice(alloc) catch return LowerError.OutOfMemory });
    }

    fn lowerRecordLiteral(self: *Lowerer, rl: *const Expression.RecordLiteral) LowerError!ValueRef {
        const alloc = self.irAlloc();
        var names = std.ArrayListUnmanaged([]const u8).empty;
        var vals = std.ArrayListUnmanaged(ValueRef).empty;
        for (rl.fields) |field| {
            names.append(alloc, field.name) catch return LowerError.OutOfMemory;
            vals.append(alloc, try self.lowerExpression(field.value)) catch return LowerError.OutOfMemory;
        }
        const type_name: ?[]const u8 = if (rl.type_name) |tn|
            (switch (tn.kind) {
                .identifier => |id| id.name,
                else => null,
            })
        else
            null;
        return self.emit(.{ .make_record = .{
            .type_name = type_name,
            .field_names = names.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
            .field_values = vals.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
        } });
    }

    fn lowerVariantConstructor(self: *Lowerer, vc: *const Expression.VariantConstructor) LowerError!ValueRef {
        const alloc = self.irAlloc();
        const payload: ?[]const ValueRef = if (vc.arguments) |args| blk: {
            var vals = std.ArrayListUnmanaged(ValueRef).empty;
            for (args) |arg| {
                vals.append(alloc, try self.lowerExpression(arg)) catch return LowerError.OutOfMemory;
            }
            break :blk vals.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
        } else null;
        return self.emit(.{ .make_variant = .{
            .type_name = null,
            .variant_name = vc.variant_name,
            .payload = payload,
        } });
    }

    fn lowerClosure(self: *Lowerer, cl: *const Expression.Closure) LowerError!ValueRef {
        const alloc = self.irAlloc();

        // Create a new IR function for the closure body
        var func = Function.init(alloc);
        func.is_effect = cl.is_effect;

        // Add to module first, mutate through index. This is safe even if nested
        // closures cause the functions list to reallocate.
        const func_idx = self.module.addFunction(func) catch return LowerError.OutOfMemory;

        const saved_func_idx = self.current_func_idx;
        const saved_block = self.current_block;

        // H8: collect captures BEFORE switching function context, so we can
        // check outer float_refs for capture propagation.
        var capture_names = std.ArrayListUnmanaged([]const u8).empty;
        defer capture_names.deinit(self.allocator);
        var capture_refs = std.ArrayListUnmanaged(ValueRef).empty;
        defer capture_refs.deinit(self.allocator);
        try self.collectFreeVariables(cl.body, &capture_names, &capture_refs);

        // Record which captures are float/char-typed (from outer scope) before clearing
        var capture_is_float = std.ArrayListUnmanaged(bool).empty;
        defer capture_is_float.deinit(self.allocator);
        var capture_is_char = std.ArrayListUnmanaged(bool).empty;
        defer capture_is_char.deinit(self.allocator);
        for (capture_refs.items) |outer_ref| {
            capture_is_float.append(self.allocator, self.float_refs.contains(outer_ref)) catch return LowerError.OutOfMemory;
            capture_is_char.append(self.allocator, self.char_refs.contains(outer_ref)) catch return LowerError.OutOfMemory;
        }

        // Switch to closure function context with fresh float/string/char tracking.
        // Use a nested block so errdefer cleanup is scoped to closure lowering only.
        const saved_float_refs = self.float_refs;
        self.float_refs = .empty;
        const saved_string_refs = self.string_refs;
        self.string_refs = .empty;
        const saved_char_refs = self.char_refs;
        self.char_refs = .empty;

        self.current_func_idx = func_idx;

        const outer_capture_slice = closure_body: {
            errdefer {
                self.float_refs.deinit(self.allocator);
                self.float_refs = saved_float_refs;
                self.string_refs.deinit(self.allocator);
                self.string_refs = saved_string_refs;
                self.char_refs.deinit(self.allocator);
                self.char_refs = saved_char_refs;
                self.current_func_idx = saved_func_idx;
                self.current_block = saved_block;
            }

            self.current_block = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

            // C5 fix: use param instructions instead of freshValue
            var params = std.ArrayListUnmanaged(Function.Param).empty;
            try self.pushScope();
            errdefer self.popScope();

            for (cl.parameters, 0..) |param, i| {
                const vref = try self.emit(.{ .param = @intCast(i) });
                if (isAstTypeFloat(param.param_type)) try self.markFloat(vref);
                if (isAstTypeChar(param.param_type)) try self.markChar(vref);
                params.append(alloc, .{
                    .name = param.name,
                    .value_ref = vref,
                    .type_name = astTypeToName(param.param_type),
                }) catch return LowerError.OutOfMemory;
                try self.defineVar(param.name, vref);
            }
            self.currentFunc().?.params = params.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;
            self.currentFunc().?.return_type_name = astTypeToName(cl.return_type);

            // Define captures in the closure's scope, propagating float/char status
            var captures = std.ArrayListUnmanaged(Function.Capture).empty;
            for (capture_names.items, 0..) |name, i| {
                const cap_ref = try self.emit(.{ .capture = @intCast(i) });
                if (capture_is_float.items[i]) try self.markFloat(cap_ref);
                if (capture_is_char.items[i]) try self.markChar(cap_ref);
                captures.append(alloc, .{
                    .name = name,
                    .value_ref = cap_ref,
                }) catch return LowerError.OutOfMemory;
                try self.defineVar(name, cap_ref);
            }
            self.currentFunc().?.captures = captures.toOwnedSlice(alloc) catch return LowerError.OutOfMemory;

            try self.lowerStatements(cl.body);

            if (self.currentFunc().?.blocks.items[self.current_block].terminator == .unreachable_term) {
                const void_ref = try self.emit(.{ .const_void = {} });
                self.setTerminator(.{ .ret = void_ref });
            }

            // Copy capture refs into the arena for the IR. The capture_refs list
            // itself is backed by self.allocator (freed by defer above).
            const arena_captures = alloc.dupe(ValueRef, capture_refs.items) catch return LowerError.OutOfMemory;
            break :closure_body arena_captures;
        };

        // Success: restore outer function context (errdefer is out of scope here)
        self.popScope();
        self.float_refs.deinit(self.allocator);
        self.float_refs = saved_float_refs;
        self.string_refs.deinit(self.allocator);
        self.string_refs = saved_string_refs;
        self.char_refs.deinit(self.allocator);
        self.char_refs = saved_char_refs;
        self.current_func_idx = saved_func_idx;
        self.current_block = saved_block;

        // Emit make_closure into the outer function
        return self.emit(.{ .make_closure = .{
            .function_index = func_idx,
            .captures = outer_capture_slice,
        } });
    }

    fn lowerIfExpr(self: *Lowerer, ie: *const Expression.IfExpr) LowerError!ValueRef {
        const alloc = self.irAlloc();
        const cond = try self.lowerExpression(ie.condition);

        const then_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const else_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .branch = .{
            .condition = cond,
            .then_block = then_blk,
            .else_block = else_blk,
        } });

        // Then
        self.current_block = then_blk;
        const then_val = try self.lowerMatchBody(&ie.then_branch);
        const then_end = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        // Else
        self.current_block = else_blk;
        const else_val = try self.lowerMatchBody(&ie.else_branch);
        const else_end = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        // Merge with phi (arena-allocated so the slice outlives this stack frame)
        self.current_block = merge_blk;
        const incoming = alloc.alloc(Instruction.PhiIncoming, 2) catch return LowerError.OutOfMemory;
        incoming[0] = .{ .block = then_end, .value = then_val };
        incoming[1] = .{ .block = else_end, .value = else_val };
        return self.emit(.{ .phi = .{ .incoming = incoming } });
    }

    fn lowerMatchExpr(self: *Lowerer, me: *const Expression.MatchExpr) LowerError!ValueRef {
        const alloc = self.irAlloc();
        const subject = try self.lowerExpression(me.subject);

        const context_type = inferTypeFromArms(me.arms) orelse self.inferTypeFromSubject(subject);

        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        var incoming = std.ArrayListUnmanaged(Instruction.PhiIncoming).empty;

        for (me.arms) |*arm| {
            const arm_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
            const next_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

            // Generate condition check for this arm's pattern
            const matches = try self.lowerPatternCheck(arm.pattern, subject, context_type);

            // Apply guard if present
            const final_cond = if (arm.guard) |guard| blk: {
                const guard_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
                self.setTerminator(.{ .branch = .{
                    .condition = matches,
                    .then_block = guard_blk,
                    .else_block = next_blk,
                } });
                self.current_block = guard_blk;
                const guard_val = try self.lowerExpression(guard);
                break :blk guard_val;
            } else matches;

            self.setTerminator(.{ .branch = .{
                .condition = final_cond,
                .then_block = arm_blk,
                .else_block = next_blk,
            } });

            // Arm body
            self.current_block = arm_blk;
            try self.pushScope();
            errdefer self.popScope();
            try self.lowerPatternBindings(arm.pattern, subject);
            const arm_val = try self.lowerMatchBody(&arm.body);
            self.popScope();
            const arm_end = self.current_block;
            try incoming.append(alloc, .{ .block = arm_end, .value = arm_val });
            self.setTerminator(.{ .jump = merge_blk });

            self.current_block = next_blk;
        }

        // Default: void (unreachable if match is exhaustive)
        const default_val = try self.emit(.{ .const_void = {} });
        const default_end = self.current_block;
        try incoming.append(alloc, .{ .block = default_end, .value = default_val });
        self.setTerminator(.{ .jump = merge_blk });

        self.current_block = merge_blk;
        return self.emit(.{ .phi = .{
            .incoming = incoming.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
        } });
    }

    fn lowerMatchBody(self: *Lowerer, body: *const Expression.MatchBody) LowerError!ValueRef {
        return switch (body.*) {
            .expression => |expr| self.lowerExpression(expr),
            .block => |stmts| {
                // L2 fix: track last expression value in block body
                try self.pushScope();
                errdefer self.popScope();
                if (stmts.len > 0) {
                    try self.lowerStatements(stmts[0 .. stmts.len - 1]);
                    const last = &stmts[stmts.len - 1];
                    switch (last.kind) {
                        .expression_statement => |expr| {
                            const val = try self.lowerExpression(expr);
                            self.popScope();
                            return val;
                        },
                        else => try self.lowerStatement(last),
                    }
                }
                self.popScope();
                return self.emit(.{ .const_void = {} });
            },
        };
    }

    fn lowerInterpolatedString(self: *Lowerer, is: *const Expression.InterpolatedString) LowerError!ValueRef {
        const alloc = self.irAlloc();
        var parts = std.ArrayListUnmanaged(ValueRef).empty;
        for (is.parts) |part| {
            const ref = switch (part) {
                .literal => |lit| try self.emit(.{ .const_string = lit }),
                .expression => |fe| blk: {
                    const val = try self.lowerExpression(fe.expr);
                    // TODO: pass fe.format_spec through IR for C codegen
                    break :blk try self.emit(.{ .to_string = val });
                },
            };
            parts.append(alloc, ref) catch return LowerError.OutOfMemory;
        }
        const result = try self.emit(.{ .str_concat = .{
            .parts = parts.toOwnedSlice(alloc) catch return LowerError.OutOfMemory,
        } });
        try self.markString(result);
        return result;
    }

    fn lowerTryExpr(self: *Lowerer, inner: *const Expression) LowerError!ValueRef {
        const val = try self.lowerExpression(inner);
        return self.emit(.{ .unwrap = val });
    }

    fn lowerNullCoalesce(self: *Lowerer, nc: *const Expression.NullCoalesce) LowerError!ValueRef {
        // Lower as: if (left != None) unwrap(left) else default
        const alloc = self.irAlloc();
        const left = try self.lowerExpression(nc.left);

        // L4 fix: look up Some tag from type declarations, fall back to 0
        const some_tag = self.lookupVariantTag("Some", "Option") orelse blk: {
            log.warn("Option type not in IR type_decls; null-coalesce tag may be incorrect", .{});
            break :blk 0;
        };
        const tag = try self.emit(.{ .get_tag = left });
        const expected = try self.emit(.{ .const_int = .{ .value = some_tag } });
        const is_some = try self.emit(.{ .cmp = .{ .op = .eq, .left = tag, .right = expected } });

        const some_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const none_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;
        const merge_blk = self.currentFunc().?.addBlock(alloc) catch return LowerError.OutOfMemory;

        self.setTerminator(.{ .branch = .{
            .condition = is_some,
            .then_block = some_blk,
            .else_block = none_blk,
        } });

        self.current_block = some_blk;
        const unwrapped = try self.emit(.{ .unwrap = left });
        const some_end = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        self.current_block = none_blk;
        const default_val = try self.lowerExpression(nc.default);
        const none_end = self.current_block;
        self.setTerminator(.{ .jump = merge_blk });

        self.current_block = merge_blk;
        const incoming = alloc.alloc(Instruction.PhiIncoming, 2) catch return LowerError.OutOfMemory;
        incoming[0] = .{ .block = some_end, .value = unwrapped };
        incoming[1] = .{ .block = none_end, .value = default_val };
        return self.emit(.{ .phi = .{ .incoming = incoming } });
    }

    // ----------------------------------------------------------------
    // Pattern lowering helpers
    // ----------------------------------------------------------------

    /// Generate a boolean ValueRef that is true if the pattern matches the subject.
    /// `context_type` provides the expected sum type name for scoping variant lookups
    /// when the pattern itself doesn't carry a type_path.
    fn lowerPatternCheck(self: *Lowerer, pat: *const Pattern, subject: ValueRef, context_type: ?[]const u8) LowerError!ValueRef {
        return switch (pat.kind) {
            .wildcard, .identifier, .rest => self.emit(.{ .const_bool = true }),
            .bool_literal => |b| {
                const lit = try self.emit(.{ .const_bool = b });
                return self.emit(.{ .cmp = .{ .op = .eq, .left = subject, .right = lit } });
            },
            .integer_literal => |v| {
                const lit = try self.emit(.{ .const_int = .{ .value = v } });
                return self.emit(.{ .cmp = .{ .op = .eq, .left = subject, .right = lit } });
            },
            .float_literal => |v| {
                const lit = try self.emit(.{ .const_float = v });
                return self.emit(.{ .cmp = .{ .op = .eq, .left = subject, .right = lit } });
            },
            .char_literal => |v| {
                const lit = try self.emit(.{ .const_char = v });
                return self.emit(.{ .cmp = .{ .op = .eq, .left = subject, .right = lit } });
            },
            .string_literal => |s| {
                const lit = try self.emit(.{ .const_string = s });
                return self.emit(.{ .cmp = .{ .op = .eq, .left = subject, .right = lit } });
            },
            .constructor => |c| {
                // Use type_path from the pattern if available, otherwise fall back
                // to the context type derived from the match subject or sibling arms.
                const type_name: ?[]const u8 = if (c.type_path) |tp|
                    (if (tp.len > 0) tp[0] else null)
                else
                    context_type;
                const tag = try self.emit(.{ .get_tag = subject });
                const tag_value = self.lookupVariantTag(c.variant_name, type_name) orelse blk: {
                    log.warn("unknown variant '{s}' in pattern — tag lookup failed, defaulting to 0", .{c.variant_name});
                    break :blk 0;
                };
                const expected_tag = try self.emit(.{ .const_int = .{ .value = tag_value } });
                const tag_matches = try self.emit(.{ .cmp = .{ .op = .eq, .left = tag, .right = expected_tag } });

                // If the constructor has sub-patterns, check them too
                if (c.arguments) |args| {
                    var result = tag_matches;
                    for (args, 0..) |arg, i| {
                        const inner_pat = switch (arg) {
                            .positional => |p| p,
                            .named => |n| n.pattern,
                        };
                        // Skip irrefutable sub-patterns (wildcard, identifier)
                        if (inner_pat.isIrrefutable()) continue;
                        const field = try self.emit(.{ .get_payload = .{ .variant = subject, .field_index = @intCast(i) } });
                        const sub_check = try self.lowerPatternCheck(inner_pat, field, null);
                        result = try self.emitShortCircuitAnd(result, sub_check);
                    }
                    return result;
                }

                return tag_matches;
            },
            .tuple => |t| {
                var result = try self.emit(.{ .const_bool = true });
                for (t.elements, 0..) |elem, i| {
                    if (elem.isIrrefutable()) continue;
                    const extracted = try self.emit(.{ .tuple_get = .{ .tuple = subject, .index = @intCast(i) } });
                    const sub_check = try self.lowerPatternCheck(elem, extracted, null);
                    result = try self.emitShortCircuitAnd(result, sub_check);
                }
                return result;
            },
            .record => |r| {
                var result = try self.emit(.{ .const_bool = true });
                for (r.fields) |field| {
                    if (field.pattern) |inner| {
                        if (inner.isIrrefutable()) continue;
                        const val = try self.emit(.{ .field_get = .{ .object = subject, .field = field.name } });
                        const sub_check = try self.lowerPatternCheck(inner, val, null);
                        result = try self.emitShortCircuitAnd(result, sub_check);
                    }
                    // Shorthand `{ x }` is irrefutable — just binds
                }
                return result;
            },
            .range => |r| {
                // Range pattern: start..end or start..=end
                var result = try self.emit(.{ .const_bool = true });
                if (r.start) |start| {
                    const bound = switch (start) {
                        .integer => |v| try self.emit(.{ .const_int = .{ .value = v } }),
                        .char => |v| try self.emit(.{ .const_char = v }),
                    };
                    const ge = try self.emit(.{ .cmp = .{ .op = .ge, .left = subject, .right = bound } });
                    result = try self.emitShortCircuitAnd(result, ge);
                }
                if (r.end) |end| {
                    const bound = switch (end) {
                        .integer => |v| try self.emit(.{ .const_int = .{ .value = v } }),
                        .char => |v| try self.emit(.{ .const_char = v }),
                    };
                    const cmp_op: Instruction.CmpKind = if (r.inclusive) .le else .lt;
                    const le = try self.emit(.{ .cmp = .{ .op = cmp_op, .left = subject, .right = bound } });
                    result = try self.emitShortCircuitAnd(result, le);
                }
                return result;
            },
            .or_pattern => |o| {
                if (o.patterns.len == 0) return self.emit(.{ .const_bool = false });
                var result = try self.lowerPatternCheck(o.patterns[0], subject, context_type);
                for (o.patterns[1..]) |alt| {
                    const alt_check = try self.lowerPatternCheck(alt, subject, context_type);
                    result = try self.emitShortCircuitOr(result, alt_check);
                }
                return result;
            },
            .guarded => |g| {
                const pat_check = try self.lowerPatternCheck(g.pattern, subject, context_type);
                // Guard expression evaluation happens in the match arm lowering,
                // but guarded patterns nested inside other patterns need inline check
                const guard_val = try self.lowerExpression(g.guard);
                return self.emitShortCircuitAnd(pat_check, guard_val);
            },
            .typed => |t| self.lowerPatternCheck(t.pattern, subject, context_type),
        };
    }

    /// Emit a short-circuit AND: if `left` is false, result is false; otherwise result is `right`.
    /// Uses simple multiplication since both operands are 0 or 1.
    fn emitShortCircuitAnd(self: *Lowerer, left: ValueRef, right: ValueRef) LowerError!ValueRef {
        // Both are booleans (0 or 1), so multiply works as AND
        return self.emit(.{ .int_binop = .{ .op = .mul, .left = left, .right = right } });
    }

    /// Emit a short-circuit OR: result is true if either operand is true.
    /// Uses `(left + right) > 0` since both operands are 0 or 1.
    fn emitShortCircuitOr(self: *Lowerer, left: ValueRef, right: ValueRef) LowerError!ValueRef {
        const sum = try self.emit(.{ .int_binop = .{ .op = .add, .left = left, .right = right } });
        const zero = try self.emit(.{ .const_int = .{ .value = 0 } });
        return self.emit(.{ .cmp = .{ .op = .gt, .left = sum, .right = zero } });
    }

    /// Try to determine the sum type name from a set of match arms.
    /// Scans constructor patterns for any that have an explicit type_path.
    fn inferTypeFromArms(arms: anytype) ?[]const u8 {
        for (arms) |*arm| {
            if (arm.pattern.kind == .constructor) {
                const c = arm.pattern.kind.constructor;
                if (c.type_path) |tp| {
                    if (tp.len > 0) return tp[0];
                }
            }
        }
        return null;
    }

    /// Try to extract the type name from a subject's IR instruction.
    /// Works when the subject was directly constructed via make_variant.
    fn inferTypeFromSubject(self: *Lowerer, subject: ValueRef) ?[]const u8 {
        const func = self.currentFunc() orelse return null;
        if (subject >= func.instructions.items.len) return null;
        return switch (func.instructions.items[subject].op) {
            .make_variant => |v| v.type_name,
            else => null,
        };
    }

    /// Bind pattern variables to values extracted from the subject.
    fn lowerPatternBindings(self: *Lowerer, pat: *const Pattern, subject: ValueRef) LowerError!void {
        switch (pat.kind) {
            .identifier => |id| try self.defineVar(id.name, subject),
            .wildcard => {},
            .tuple => |t| {
                for (t.elements, 0..) |elem, i| {
                    const extracted = try self.emit(.{ .tuple_get = .{ .tuple = subject, .index = @intCast(i) } });
                    try self.lowerPatternBindings(elem, extracted);
                }
            },
            .constructor => |c| {
                if (c.arguments) |args| {
                    for (args, 0..) |arg, i| {
                        const field = try self.emit(.{ .get_payload = .{ .variant = subject, .field_index = @intCast(i) } });
                        const inner_pat = switch (arg) {
                            .positional => |p| p,
                            .named => |n| n.pattern,
                        };
                        try self.lowerPatternBindings(inner_pat, field);
                    }
                }
            },
            .record => |r| {
                for (r.fields) |field| {
                    const val = try self.emit(.{ .field_get = .{ .object = subject, .field = field.name } });
                    if (field.pattern) |inner| {
                        try self.lowerPatternBindings(inner, val);
                    } else {
                        try self.defineVar(field.name, val);
                    }
                }
            },
            .typed => |t| try self.lowerPatternBindings(t.pattern, subject),
            .or_pattern => |o| {
                // Or-patterns: the type checker enforces that all alternatives bind the
                // same names to the same types/positions, so extracting bindings from the
                // first alternative is correct. A more rigorous approach would emit phi
                // nodes for each alternative, but that is unnecessary given the invariant.
                if (o.patterns.len > 0) {
                    try self.lowerPatternBindings(o.patterns[0], subject);
                }
            },
            else => {},
        }
    }

    // ----------------------------------------------------------------
    // Type inspection helpers
    // ----------------------------------------------------------------

    /// Check if a ValueRef produces a float value (C1/C2 fix).
    fn isFloatValue(self: *Lowerer, ref: ValueRef) bool {
        if (self.float_refs.contains(ref)) return true;
        const func = self.currentFunc() orelse return false;
        if (ref >= func.instructions.items.len) return false;
        return switch (func.instructions.items[ref].op) {
            .const_float, .float_binop, .float_neg, .int_to_float => true,
            else => false,
        };
    }

    /// Check if an AST type is a float primitive.
    fn isAstTypeFloat(param_type: *const Type) bool {
        return switch (param_type.kind) {
            .primitive => |p| p.isFloat(),
            else => false,
        };
    }

    /// Map an AST type to its canonical name for interop.
    fn astTypeToName(ast_type: *const Type) []const u8 {
        return switch (ast_type.kind) {
            .primitive => |p| p.toString(),
            .named => |n| n.name,
            .option_type => "option",
            .result_type => "result",
            .io_type => "io",
            else => "i64",
        };
    }

    /// Generate a positional field name like "_0", "_1", etc. for tuple-style variant fields.
    fn astTupleFieldName(alloc: Allocator, index: usize) ![]const u8 {
        return std.fmt.allocPrint(alloc, "_{d}", .{index});
    }

    /// Register a ValueRef as float-typed (for params/captures with float types).
    fn markFloat(self: *Lowerer, ref: ValueRef) LowerError!void {
        self.float_refs.put(self.allocator, ref, {}) catch return LowerError.OutOfMemory;
    }

    fn isStringValue(self: *Lowerer, ref: ValueRef) bool {
        return self.string_refs.contains(ref);
    }

    fn markString(self: *Lowerer, ref: ValueRef) LowerError!void {
        self.string_refs.put(self.allocator, ref, {}) catch return LowerError.OutOfMemory;
    }

    /// Check if a ValueRef produces a char value.
    fn isCharValue(self: *Lowerer, ref: ValueRef) bool {
        if (self.char_refs.contains(ref)) return true;
        const func = self.currentFunc() orelse return false;
        if (ref >= func.instructions.items.len) return false;
        return switch (func.instructions.items[ref].op) {
            .const_char => true,
            else => false,
        };
    }

    /// Check if an AST type is a char primitive.
    fn isAstTypeChar(param_type: *const Type) bool {
        return switch (param_type.kind) {
            .primitive => |p| p == .char,
            else => false,
        };
    }

    /// Register a ValueRef as char-typed (for params/captures with char types).
    fn markChar(self: *Lowerer, ref: ValueRef) LowerError!void {
        self.char_refs.put(self.allocator, ref, {}) catch return LowerError.OutOfMemory;
    }

    /// Look up a variant's numeric tag from the module's type declarations (C6/L4 fix).
    /// When `type_name` is provided, the lookup is scoped to that specific sum type,
    /// avoiding ambiguity when multiple types define variants with the same name.
    fn lookupVariantTag(self: *Lowerer, variant_name: []const u8, type_name: ?[]const u8) ?i128 {
        var first_match: ?i128 = null;
        var match_count: u32 = 0;
        for (self.module.type_decls.items) |td| {
            if (type_name) |tn| {
                if (!std.mem.eql(u8, td.name, tn)) continue;
            }
            switch (td.kind) {
                .sum_type => |st| {
                    for (st.variants) |v| {
                        if (std.mem.eql(u8, v.name, variant_name)) {
                            if (first_match == null) first_match = @intCast(v.tag);
                            match_count += 1;
                            // If scoped by type_name, return immediately (unambiguous)
                            if (type_name != null) return first_match;
                        }
                    }
                },
                .product_type => {},
            }
        }
        if (match_count > 1) {
            log.debug("ambiguous variant '{s}' matched in {d} types — using first match", .{ variant_name, match_count });
        }
        return first_match;
    }

    /// H8: Collect free variable references in closure body statements.
    /// Walks the statements looking for identifiers that resolve in the current
    /// (outer) scope but are not parameters of the closure being built.
    fn collectFreeVariables(
        self: *Lowerer,
        stmts: []const Statement,
        names: *std.ArrayListUnmanaged([]const u8),
        refs: *std.ArrayListUnmanaged(ValueRef),
    ) LowerError!void {
        // Use the backing allocator (not the arena) because the caller owns
        // these lists and frees them with self.allocator.
        const alloc = self.allocator;
        for (stmts) |*stmt| {
            try self.collectFreeVarsInStmt(stmt, names, refs, alloc);
        }
    }

    fn collectFreeVarsInStmt(
        self: *Lowerer,
        stmt: *const Statement,
        names: *std.ArrayListUnmanaged([]const u8),
        refs: *std.ArrayListUnmanaged(ValueRef),
        alloc: Allocator,
    ) LowerError!void {
        switch (stmt.kind) {
            .expression_statement => |expr| try self.collectFreeVarsInExpr(expr, names, refs, alloc),
            .let_binding => |*lb| try self.collectFreeVarsInExpr(lb.initializer, names, refs, alloc),
            .var_binding => |*vb| {
                if (vb.initializer) |init_expr| try self.collectFreeVarsInExpr(init_expr, names, refs, alloc);
            },
            .return_statement => |*rs| {
                if (rs.value) |val| try self.collectFreeVarsInExpr(val, names, refs, alloc);
            },
            .assignment => |*a| try self.collectFreeVarsInExpr(a.value, names, refs, alloc),
            .block => |stmts| {
                for (stmts) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
            },
            .if_statement => |*ifs| {
                try self.collectFreeVarsInExpr(ifs.condition, names, refs, alloc);
                for (ifs.then_branch) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
                if (ifs.else_branch) |eb| switch (eb) {
                    .block => |stmts| {
                        for (stmts) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
                    },
                    .else_if => |elif| try self.collectFreeVarsInStmt(elif, names, refs, alloc),
                };
            },
            .for_loop => |*fl| {
                try self.collectFreeVarsInExpr(fl.iterable, names, refs, alloc);
                for (fl.body) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
            },
            .while_loop => |*wl| {
                try self.collectFreeVarsInExpr(wl.condition, names, refs, alloc);
                for (wl.body) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
            },
            .loop_statement => |*ls| {
                for (ls.body) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
            },
            .match_statement => |*ms| {
                try self.collectFreeVarsInExpr(ms.subject, names, refs, alloc);
                for (ms.arms) |*arm| {
                    if (arm.guard) |guard| try self.collectFreeVarsInExpr(guard, names, refs, alloc);
                    for (arm.body) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
                }
            },
            .break_statement => {},
        }
    }

    fn collectFreeVarsInExpr(
        self: *Lowerer,
        expr: *const Expression,
        names: *std.ArrayListUnmanaged([]const u8),
        refs: *std.ArrayListUnmanaged(ValueRef),
        alloc: Allocator,
    ) LowerError!void {
        switch (expr.kind) {
            .identifier => |id| {
                // Walk all current (outer) scopes to find captured variables.
                // At the point collectFreeVariables is called, the closure's own
                // scope has NOT been pushed yet, so all scopes on the stack belong
                // to the enclosing function/block.
                var i = self.scope_stack.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.scope_stack.items[i].get(id.name)) |ref| {
                        // Check it's not already captured
                        for (names.items) |n| {
                            if (std.mem.eql(u8, n, id.name)) return;
                        }
                        names.append(alloc, id.name) catch return LowerError.OutOfMemory;
                        refs.append(alloc, ref) catch return LowerError.OutOfMemory;
                        return;
                    }
                }
            },
            .binary => |*bin| {
                try self.collectFreeVarsInExpr(bin.left, names, refs, alloc);
                try self.collectFreeVarsInExpr(bin.right, names, refs, alloc);
            },
            .unary => |*un| try self.collectFreeVarsInExpr(un.operand, names, refs, alloc),
            .function_call => |*call| {
                try self.collectFreeVarsInExpr(call.callee, names, refs, alloc);
                for (call.arguments) |arg| try self.collectFreeVarsInExpr(arg, names, refs, alloc);
            },
            .method_call => |*mc| {
                try self.collectFreeVarsInExpr(mc.object, names, refs, alloc);
                for (mc.arguments) |arg| try self.collectFreeVarsInExpr(arg, names, refs, alloc);
            },
            .if_expr => |*ie| {
                try self.collectFreeVarsInExpr(ie.condition, names, refs, alloc);
                try self.collectFreeVarsInMatchBody(&ie.then_branch, names, refs, alloc);
                try self.collectFreeVarsInMatchBody(&ie.else_branch, names, refs, alloc);
            },
            .match_expr => |*me| {
                try self.collectFreeVarsInExpr(me.subject, names, refs, alloc);
                for (me.arms) |arm| {
                    if (arm.guard) |guard| try self.collectFreeVarsInExpr(guard, names, refs, alloc);
                    try self.collectFreeVarsInMatchBody(&arm.body, names, refs, alloc);
                }
            },
            .closure => |*cl| {
                // When recursing into a nested closure, any identifier that matches
                // the inner closure's own parameter is locally bound — not a free
                // variable of the outer closure. Record the pre-recurse count so we
                // can filter spurious captures added during the walk.
                const pre_count = names.items.len;
                for (cl.body) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
                // Remove captures that match inner closure parameters (walk backward)
                var j: usize = names.items.len;
                while (j > pre_count) {
                    j -= 1;
                    for (cl.parameters) |p| {
                        if (std.mem.eql(u8, names.items[j], p.name)) {
                            _ = names.orderedRemove(j);
                            _ = refs.orderedRemove(j);
                            break;
                        }
                    }
                }
            },
            .field_access => |*fa| try self.collectFreeVarsInExpr(fa.object, names, refs, alloc),
            .index_access => |*ia| {
                try self.collectFreeVarsInExpr(ia.object, names, refs, alloc);
                try self.collectFreeVarsInExpr(ia.index, names, refs, alloc);
            },
            .tuple_access => |*ta| try self.collectFreeVarsInExpr(ta.tuple, names, refs, alloc),
            .tuple_literal => |*tl| {
                for (tl.elements) |elem| try self.collectFreeVarsInExpr(elem, names, refs, alloc);
            },
            .array_literal => |*al| {
                for (al.elements) |elem| try self.collectFreeVarsInExpr(elem, names, refs, alloc);
            },
            .record_literal => |*rl| {
                if (rl.type_name) |tn| try self.collectFreeVarsInExpr(tn, names, refs, alloc);
                for (rl.fields) |field| try self.collectFreeVarsInExpr(field.value, names, refs, alloc);
            },
            .variant_constructor => |*vc| {
                if (vc.arguments) |args| {
                    for (args) |arg| try self.collectFreeVarsInExpr(arg, names, refs, alloc);
                }
            },
            .type_cast => |*tc| try self.collectFreeVarsInExpr(tc.expression, names, refs, alloc),
            .range => |*r| {
                if (r.start) |start| try self.collectFreeVarsInExpr(start, names, refs, alloc);
                if (r.end) |end| try self.collectFreeVarsInExpr(end, names, refs, alloc);
            },
            .grouped => |inner| try self.collectFreeVarsInExpr(inner, names, refs, alloc),
            .interpolated_string => |*is| {
                for (is.parts) |part| {
                    switch (part) {
                        .expression => |fe| try self.collectFreeVarsInExpr(fe.expr, names, refs, alloc),
                        .literal => {},
                    }
                }
            },
            .try_expr => |inner| try self.collectFreeVarsInExpr(inner, names, refs, alloc),
            .null_coalesce => |*nc| {
                try self.collectFreeVarsInExpr(nc.left, names, refs, alloc);
                try self.collectFreeVarsInExpr(nc.default, names, refs, alloc);
            },
            // Literals and self have no sub-expressions
            .integer_literal, .float_literal, .string_literal, .char_literal, .bool_literal, .self_expr, .self_type_expr => {},
        }
    }

    fn collectFreeVarsInMatchBody(
        self: *Lowerer,
        body: *const Expression.MatchBody,
        names: *std.ArrayListUnmanaged([]const u8),
        refs: *std.ArrayListUnmanaged(ValueRef),
        alloc: Allocator,
    ) LowerError!void {
        switch (body.*) {
            .expression => |e| try self.collectFreeVarsInExpr(e, names, refs, alloc),
            .block => |stmts| {
                for (stmts) |*s| try self.collectFreeVarsInStmt(s, names, refs, alloc);
            },
        }
    }

    // ----------------------------------------------------------------
    // Scope / variable management
    // ----------------------------------------------------------------

    fn pushScope(self: *Lowerer) LowerError!void {
        self.scope_stack.append(self.allocator, .{}) catch return LowerError.OutOfMemory;
    }

    fn popScope(self: *Lowerer) void {
        if (self.scope_stack.items.len > 0) {
            var scope = self.scope_stack.pop() orelse return;
            scope.deinit(self.allocator);
        }
    }

    fn defineVar(self: *Lowerer, name: []const u8, ref: ValueRef) LowerError!void {
        if (self.scope_stack.items.len == 0) return;
        var scope = &self.scope_stack.items[self.scope_stack.items.len - 1];
        scope.put(self.allocator, name, ref) catch return LowerError.OutOfMemory;
    }

    fn lookupVar(self: *Lowerer, name: []const u8) ?ValueRef {
        // Walk scopes from inner to outer
        var i = self.scope_stack.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scope_stack.items[i].get(name)) |ref| return ref;
        }
        return null;
    }

    /// Store diagnostic context before returning an error.
    fn setErrorContext(self: *Lowerer, name: []const u8, span: Span) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "undefined variable '{s}'", .{name}) catch "undefined variable";
        // Copy message into arena so it outlives the stack frame
        const owned_msg = self.irAlloc().dupe(u8, msg) catch msg;
        self.error_context = .{ .message = owned_msg, .span = span };
    }

    /// Return the error context from the most recent failure, if any.
    pub fn getErrorContext(self: *const Lowerer) ?ErrorContext {
        return self.error_context;
    }

    // ----------------------------------------------------------------
    // Instruction emission helpers
    // ----------------------------------------------------------------

    fn emit(self: *Lowerer, op: Instruction.Op) LowerError!ValueRef {
        const func = self.currentFunc() orelse return LowerError.NoCurrentFunction;
        return func.addInstruction(self.irAlloc(), self.current_block, .{ .op = op }) catch return LowerError.OutOfMemory;
    }

    fn setTerminator(self: *Lowerer, term: Terminator) void {
        const func = self.currentFunc() orelse return;
        func.setTerminator(self.current_block, term);
    }

    /// Try to evaluate an expression as a compile-time constant.
    fn tryConstExpr(self: *Lowerer, expr: *const Expression) ?ir.ConstValue {
        _ = self;
        return switch (expr.kind) {
            .integer_literal => |lit| .{ .integer = lit.value },
            .float_literal => |lit| .{ .float = lit.value },
            .string_literal => |lit| .{ .string = lit.value },
            .char_literal => |lit| .{ .char = lit.value },
            .bool_literal => |b| .{ .boolean = b },
            else => null,
        };
    }
};

// ============================================================
// Tests
// ============================================================

test "lower integer literal" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    // Set up a function context via module (same pattern as production code)
    var func = Function.init(alloc);
    func.name = "test_fn";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    // Create a fake integer literal expression
    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 3, .offset = 2 },
    };
    const expr = Expression.init(.{ .integer_literal = .{ .value = 42, .suffix = null } }, span);

    const ref = try lowerer.lowerExpression(&expr);
    try std.testing.expectEqual(@as(ValueRef, 0), ref);

    const inst = lowerer.currentFunc().?.getInstruction(ref);
    try std.testing.expect(inst.op == .const_int);
    try std.testing.expectEqual(@as(i128, 42), inst.op.const_int.value);

    lowerer.popScope();
    // No func.deinit needed — arena handles cleanup via lowerer.deinit()
}

test "lower binary operation" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_add";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 5, .offset = 4 },
    };

    // Build: 10 + 20
    var left = Expression.init(.{ .integer_literal = .{ .value = 10, .suffix = null } }, span);
    var right = Expression.init(.{ .integer_literal = .{ .value = 20, .suffix = null } }, span);
    const add_expr = Expression.init(.{
        .binary = .{
            .left = &left,
            .operator = .add,
            .right = &right,
        },
    }, span);

    const ref = try lowerer.lowerExpression(&add_expr);
    // %0 = const_int 10, %1 = const_int 20, %2 = int_add %0 %1
    try std.testing.expectEqual(@as(ValueRef, 2), ref);

    const inst = lowerer.currentFunc().?.getInstruction(ref);
    try std.testing.expect(inst.op == .int_binop);
    try std.testing.expect(inst.op.int_binop.op == .add);

    lowerer.popScope();
}

test "lower float binary operation" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_float_add";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 5, .offset = 4 },
    };

    // Build: 1.5 + 2.5
    var left = Expression.init(.{ .float_literal = .{ .value = 1.5, .suffix = null } }, span);
    var right = Expression.init(.{ .float_literal = .{ .value = 2.5, .suffix = null } }, span);
    const add_expr = Expression.init(.{
        .binary = .{
            .left = &left,
            .operator = .add,
            .right = &right,
        },
    }, span);

    const ref = try lowerer.lowerExpression(&add_expr);
    const inst = lowerer.currentFunc().?.getInstruction(ref);
    // C1 fix: should produce float_binop, not int_binop
    try std.testing.expect(inst.op == .float_binop);
    try std.testing.expect(inst.op.float_binop.op == .add);

    lowerer.popScope();
}

test "lower let binding" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_let";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 5, .offset = 4 },
    };

    // let x: i32 = 42
    var initializer = Expression.init(.{ .integer_literal = .{ .value = 42, .suffix = null } }, span);
    var pattern = Pattern.identifier("x", span);
    var type_node = ast.Type.primitive(.i32, span);
    const let_binding = Statement.LetBinding{
        .pattern = &pattern,
        .explicit_type = &type_node,
        .initializer = &initializer,
        .is_public = false,
    };

    try lowerer.lowerLetBinding(&let_binding);

    // Check that "x" is now bound
    const x_ref = lowerer.lookupVar("x");
    try std.testing.expect(x_ref != null);
    try std.testing.expectEqual(@as(ValueRef, 0), x_ref.?);

    lowerer.popScope();
}

test "lower function call" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_call";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    // Define "f" in scope
    const f_ref = lowerer.currentFunc().?.addInstruction(alloc, blk, .{
        .op = .{ .const_int = .{ .value = 0 } },
    }) catch unreachable;
    lowerer.defineVar("f", f_ref) catch unreachable;

    // f(42)
    var callee = Expression.init(.{ .identifier = .{ .name = "f", .generic_args = null } }, span);
    var arg = Expression.init(.{ .integer_literal = .{ .value = 42, .suffix = null } }, span);
    var args_arr = [_]*Expression{&arg};
    const call_expr = Expression.init(.{
        .function_call = .{
            .callee = &callee,
            .generic_args = null,
            .arguments = &args_arr,
        },
    }, span);

    const ref = try lowerer.lowerExpression(&call_expr);
    const inst = lowerer.currentFunc().?.getInstruction(ref);
    try std.testing.expect(inst.op == .call);
    try std.testing.expectEqual(@as(usize, 1), inst.op.call.args.len);

    // No manual free needed — arena handles cleanup via lowerer.deinit()

    lowerer.popScope();
}

test "lower nested expressions" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_nested";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    // (1 + 2) * 3
    var one = Expression.init(.{ .integer_literal = .{ .value = 1, .suffix = null } }, span);
    var two = Expression.init(.{ .integer_literal = .{ .value = 2, .suffix = null } }, span);
    var three = Expression.init(.{ .integer_literal = .{ .value = 3, .suffix = null } }, span);
    var add = Expression.init(.{ .binary = .{ .left = &one, .operator = .add, .right = &two } }, span);
    const mul = Expression.init(.{ .binary = .{ .left = &add, .operator = .multiply, .right = &three } }, span);

    const ref = try lowerer.lowerExpression(&mul);
    // %0=1, %1=2, %2=add, %3=3, %4=mul
    try std.testing.expectEqual(@as(ValueRef, 4), ref);

    const inst = lowerer.currentFunc().?.getInstruction(ref);
    try std.testing.expect(inst.op == .int_binop);
    try std.testing.expect(inst.op.int_binop.op == .mul);

    lowerer.popScope();
}

test "lower for loop over array" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_for";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 20, .offset = 19 },
    };

    // Build: for x in [1, 2, 3] { }
    var elem1 = Expression.init(.{ .integer_literal = .{ .value = 1, .suffix = null } }, span);
    var elem2 = Expression.init(.{ .integer_literal = .{ .value = 2, .suffix = null } }, span);
    var elem3 = Expression.init(.{ .integer_literal = .{ .value = 3, .suffix = null } }, span);
    var elements = [_]*Expression{ &elem1, &elem2, &elem3 };
    var iterable = Expression.init(.{ .array_literal = .{ .elements = &elements } }, span);

    var pattern = Pattern.identifier("x", span);

    const for_loop = Statement.ForLoop{
        .pattern = &pattern,
        .iterable = &iterable,
        .body = &.{},
    };

    const stmt = Statement.init(.{ .for_loop = for_loop }, span);
    try lowerer.lowerStatement(&stmt);

    // Verify the lowered structure:
    // bb0: init block with array, array_len, alloc_var, jump -> bb1
    // bb1: cond block with load_var, cmp_lt, branch
    // bb2: body block with load_var, index_get, increment, jump -> bb1
    // bb3: exit block
    const f = lowerer.currentFunc().?;
    try std.testing.expectEqual(@as(usize, 4), f.blocks.items.len);

    // Entry block terminates with jump to cond
    try std.testing.expect(f.blocks.items[0].terminator == .jump);

    // Cond block terminates with branch
    try std.testing.expect(f.blocks.items[1].terminator == .branch);
    try std.testing.expectEqual(@as(BlockId, 2), f.blocks.items[1].terminator.branch.then_block);
    try std.testing.expectEqual(@as(BlockId, 3), f.blocks.items[1].terminator.branch.else_block);

    // Body block terminates with jump back to cond
    try std.testing.expect(f.blocks.items[2].terminator == .jump);
    try std.testing.expectEqual(@as(BlockId, 1), f.blocks.items[2].terminator.jump);

    // Verify array_len instruction exists
    var has_array_len = false;
    for (f.instructions.items) |inst2| {
        if (inst2.op == .array_len) has_array_len = true;
    }
    try std.testing.expect(has_array_len);

    // Exit block is current
    try std.testing.expectEqual(@as(BlockId, 3), lowerer.current_block);

    lowerer.popScope();
}

test "lower for loop binds pattern variable" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_for_bind";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 20, .offset = 19 },
    };

    // Build: for item in [10] { <use item> }
    // Body: expression statement that references "item"
    var elem = Expression.init(.{ .integer_literal = .{ .value = 10, .suffix = null } }, span);
    var elements = [_]*Expression{&elem};
    var iterable = Expression.init(.{ .array_literal = .{ .elements = &elements } }, span);

    var pattern = Pattern.identifier("item", span);

    // Body: just reference "item" as an expression statement
    var item_ref = Expression.init(.{ .identifier = .{ .name = "item", .generic_args = null } }, span);
    var body = [_]Statement{
        Statement.init(.{ .expression_statement = &item_ref }, span),
    };

    const for_loop = Statement.ForLoop{
        .pattern = &pattern,
        .iterable = &iterable,
        .body = &body,
    };

    const stmt = Statement.init(.{ .for_loop = for_loop }, span);
    try lowerer.lowerStatement(&stmt);

    // Verify: the body block should contain an index_get (element extraction)
    // and use that value when referencing "item"
    const f = lowerer.currentFunc().?;
    var has_index_get = false;
    for (f.instructions.items) |inst2| {
        if (inst2.op == .index_get) has_index_get = true;
    }
    try std.testing.expect(has_index_get);

    lowerer.popScope();
}

test "lower nested for loops" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_nested_for";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 20, .offset = 19 },
    };

    // Build: for x in [1] { for y in [2] { } }
    var inner_elem = Expression.init(.{ .integer_literal = .{ .value = 2, .suffix = null } }, span);
    var inner_elements = [_]*Expression{&inner_elem};
    var inner_iterable = Expression.init(.{ .array_literal = .{ .elements = &inner_elements } }, span);
    var inner_pattern = Pattern.identifier("y", span);
    const inner_for = Statement.ForLoop{
        .pattern = &inner_pattern,
        .iterable = &inner_iterable,
        .body = &.{},
    };
    const inner_stmt = Statement.init(.{ .for_loop = inner_for }, span);

    var outer_elem = Expression.init(.{ .integer_literal = .{ .value = 1, .suffix = null } }, span);
    var outer_elements = [_]*Expression{&outer_elem};
    var outer_iterable = Expression.init(.{ .array_literal = .{ .elements = &outer_elements } }, span);
    var outer_pattern = Pattern.identifier("x", span);
    var outer_body = [_]Statement{inner_stmt};
    const outer_for = Statement.ForLoop{
        .pattern = &outer_pattern,
        .iterable = &outer_iterable,
        .body = &outer_body,
    };

    const stmt = Statement.init(.{ .for_loop = outer_for }, span);
    try lowerer.lowerStatement(&stmt);

    // Nested for loops should create 7 blocks total:
    // bb0: outer init (entry)
    // bb1: outer cond
    // bb2: outer body (contains inner loop init)
    // bb3: outer exit
    // bb4: inner cond
    // bb5: inner body
    // bb6: inner exit
    const f = lowerer.currentFunc().?;
    try std.testing.expectEqual(@as(usize, 7), f.blocks.items.len);

    // Outer entry -> outer cond
    try std.testing.expect(f.blocks.items[0].terminator == .jump);

    // Outer cond -> branch(outer body, outer exit)
    try std.testing.expect(f.blocks.items[1].terminator == .branch);

    // Inner cond -> branch(inner body, inner exit)
    try std.testing.expect(f.blocks.items[4].terminator == .branch);

    lowerer.popScope();
}

test "lookupVariantTag scoped to expected type" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    // Register two sum types that share a variant name "Red"
    _ = lowerer.module.addTypeDecl(.{
        .name = "Color",
        .kind = .{ .sum_type = .{
            .variants = &[_]ir.VariantDecl{
                .{ .name = "Red", .tag = 0, .field_count = 0 },
                .{ .name = "Blue", .tag = 1, .field_count = 0 },
            },
        } },
    }) catch unreachable;

    _ = lowerer.module.addTypeDecl(.{
        .name = "Light",
        .kind = .{ .sum_type = .{
            .variants = &[_]ir.VariantDecl{
                .{ .name = "Red", .tag = 0, .field_count = 0 },
                .{ .name = "Yellow", .tag = 1, .field_count = 0 },
                .{ .name = "Green", .tag = 2, .field_count = 0 },
            },
        } },
    }) catch unreachable;

    // Scoped lookup: "Red" in "Color" -> tag 0
    const color_red = lowerer.lookupVariantTag("Red", "Color");
    try std.testing.expect(color_red != null);
    try std.testing.expectEqual(@as(i128, 0), color_red.?);

    // Scoped lookup: "Yellow" in "Light" -> tag 1
    const light_yellow = lowerer.lookupVariantTag("Yellow", "Light");
    try std.testing.expect(light_yellow != null);
    try std.testing.expectEqual(@as(i128, 1), light_yellow.?);

    // Scoped lookup: "Yellow" in "Color" -> not found
    const color_yellow = lowerer.lookupVariantTag("Yellow", "Color");
    try std.testing.expect(color_yellow == null);

    // Unscoped: "Red" without type -> returns first match (0) but is ambiguous
    const unscoped = lowerer.lookupVariantTag("Red", null);
    try std.testing.expect(unscoped != null);
    try std.testing.expectEqual(@as(i128, 0), unscoped.?);

    // Unscoped: unique variant "Green" -> unambiguous
    const green = lowerer.lookupVariantTag("Green", null);
    try std.testing.expect(green != null);
    try std.testing.expectEqual(@as(i128, 2), green.?);

    _ = alloc;
}

test "inferTypeFromArms extracts type from constructor pattern" {
    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    // Arm with type_path set (e.g., Option.Some)
    var type_path = [_][]const u8{"Option"};
    var pat_with_path = Pattern{
        .kind = .{ .constructor = .{
            .type_path = &type_path,
            .variant_name = "Some",
            .arguments = null,
        } },
        .span = span,
    };
    var arms = [_]Statement.MatchArm{
        .{ .pattern = &pat_with_path, .guard = null, .body = &.{}, .span = span },
    };
    const result = Lowerer.inferTypeFromArms(&arms);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("Option", result.?);

    // Arm without type_path (bare variant)
    var pat_bare = Pattern{
        .kind = .{ .constructor = .{
            .type_path = null,
            .variant_name = "None",
            .arguments = null,
        } },
        .span = span,
    };
    var bare_arms = [_]Statement.MatchArm{
        .{ .pattern = &pat_bare, .guard = null, .body = &.{}, .span = span },
    };
    const bare_result = Lowerer.inferTypeFromArms(&bare_arms);
    try std.testing.expect(bare_result == null);
}

test "lowerPatternCheck uses context_type for untyped constructor" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();

    const alloc = lowerer.irAlloc();

    // Register two types with same variant "None"
    _ = lowerer.module.addTypeDecl(.{
        .name = "Option",
        .kind = .{ .sum_type = .{
            .variants = &[_]ir.VariantDecl{
                .{ .name = "Some", .tag = 0, .field_count = 1 },
                .{ .name = "None", .tag = 1, .field_count = 0 },
            },
        } },
    }) catch unreachable;

    _ = lowerer.module.addTypeDecl(.{
        .name = "Maybe",
        .kind = .{ .sum_type = .{
            .variants = &[_]ir.VariantDecl{
                .{ .name = "Just", .tag = 0, .field_count = 1 },
                .{ .name = "None", .tag = 1, .field_count = 0 },
            },
        } },
    }) catch unreachable;

    var func = Function.init(alloc);
    func.name = "test_ctx";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    // Create a subject value (some ADT value)
    const subject = try lowerer.emit(.{ .const_int = .{ .value = 0 } });

    // Pattern: bare "None" (no type_path)
    var pat = Pattern{
        .kind = .{ .constructor = .{
            .type_path = null,
            .variant_name = "None",
            .arguments = null,
        } },
        .span = span,
    };

    // With context_type "Option", should scope to Option.None (tag 1)
    const check_ref = try lowerer.lowerPatternCheck(&pat, subject, "Option");
    const f = lowerer.currentFunc().?;
    const check_inst = f.getInstruction(check_ref);
    try std.testing.expect(check_inst.op == .cmp);

    // Verify the expected tag is 1 (Option.None)
    const expected_tag_ref = check_inst.op.cmp.right;
    const tag_inst = f.getInstruction(expected_tag_ref);
    try std.testing.expect(tag_inst.op == .const_int);
    try std.testing.expectEqual(@as(i128, 1), tag_inst.op.const_int.value);

    lowerer.popScope();
}

test "lowerPatternCheck integer range pattern" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();
    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_range";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    const subject = try lowerer.emit(.{ .const_int = .{ .value = 5 } });

    // Pattern: 1..=10 (inclusive range)
    var pat = Pattern{
        .kind = .{ .range = .{
            .start = .{ .integer = 1 },
            .end = .{ .integer = 10 },
            .inclusive = true,
        } },
        .span = span,
    };

    const check_ref = try lowerer.lowerPatternCheck(&pat, subject, null);
    // Result should be a compound boolean (the AND of two comparisons)
    const f = lowerer.currentFunc().?;
    const check_inst = f.getInstruction(check_ref);
    // The final result is a mul (short-circuit AND of two comparisons)
    try std.testing.expect(check_inst.op == .int_binop);

    lowerer.popScope();
}

test "lowerPatternCheck or-pattern" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();
    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_or";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    const subject = try lowerer.emit(.{ .const_int = .{ .value = 1 } });

    // Pattern: 1 | 2 | 3
    var pat1 = Pattern{ .kind = .{ .integer_literal = 1 }, .span = span };
    var pat2 = Pattern{ .kind = .{ .integer_literal = 2 }, .span = span };
    var pat3 = Pattern{ .kind = .{ .integer_literal = 3 }, .span = span };
    const alts = [_]*Pattern{ &pat1, &pat2, &pat3 };
    var pat = Pattern{
        .kind = .{ .or_pattern = .{ .patterns = @constCast(&alts) } },
        .span = span,
    };

    const check_ref = try lowerer.lowerPatternCheck(&pat, subject, null);
    // Result should be a comparison (the OR chain produces cmp > 0)
    const f = lowerer.currentFunc().?;
    const check_inst = f.getInstruction(check_ref);
    // Final result is cmp(sum > 0) from the last OR
    try std.testing.expect(check_inst.op == .cmp);

    lowerer.popScope();
}

test "lowerPatternCheck char literal" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();
    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_char";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = ast.Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    const subject = try lowerer.emit(.{ .const_char = 'a' });

    var pat = Pattern{
        .kind = .{ .char_literal = 'a' },
        .span = span,
    };

    const check_ref = try lowerer.lowerPatternCheck(&pat, subject, null);
    const f = lowerer.currentFunc().?;
    const check_inst = f.getInstruction(check_ref);
    try std.testing.expect(check_inst.op == .cmp);
    try std.testing.expectEqual(Instruction.CmpKind.eq, check_inst.op.cmp.op);

    lowerer.popScope();
}

test "lowerMatchExpr binds pattern variables" {
    const backing = std.testing.allocator;
    var lowerer = Lowerer.init(backing);
    defer lowerer.deinit();
    const alloc = lowerer.irAlloc();

    var func = Function.init(alloc);
    func.name = "test_match_expr";
    const func_idx = lowerer.module.addFunction(func) catch unreachable;
    lowerer.current_func_idx = func_idx;
    const blk = lowerer.currentFunc().?.addBlock(alloc) catch unreachable;
    lowerer.current_block = blk;
    lowerer.pushScope() catch unreachable;

    const span = Span{
        .start = .{ .line = 1, .column = 1, .offset = 0 },
        .end = .{ .line = 1, .column = 10, .offset = 9 },
    };

    // Build: match subject { x => x }
    // subject is an integer literal 42
    var subject_expr = Expression.init(.{ .integer_literal = .{ .value = 42, .suffix = null } }, span);

    // Arm body: identifier expression "x" — uses the pattern-bound variable
    var body_expr = Expression.init(.{ .identifier = .{ .name = "x", .generic_args = null } }, span);

    // Pattern: identifier "x"
    var pat = Pattern.identifier("x", span);

    var arms = [_]Expression.MatchExprArm{
        .{
            .pattern = &pat,
            .guard = null,
            .body = .{ .expression = &body_expr },
            .span = span,
        },
    };
    var match_expr = Expression.init(.{ .match_expr = .{
        .subject = &subject_expr,
        .arms = &arms,
    } }, span);

    // This should NOT return UndefinedVariable — the pattern "x" must be
    // bound before the body "x" is evaluated.
    const result = lowerer.lowerExpression(&match_expr);
    try std.testing.expect(result != error.UndefinedVariable);

    lowerer.popScope();
}
