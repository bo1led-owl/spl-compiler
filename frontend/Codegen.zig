const Self = @This();

const std = @import("std");
const llvm = @import("llvm");

const Source = @import("Source.zig");
const Ast = @import("Ast.zig");
const lex = @import("lex.zig");

pub const Options = struct {
    emit_llvm: bool = false,
};

pub const Error = error{
    FailedToGetTarget,
    FailedToEmitObjectFile,
    FailedToDumpIr,
};

gpa: std.mem.Allocator,

source: Source,
tokens: lex.TokenList.Slice,
ast: *const Ast,

context: llvm.LLVMContextRef,
module: llvm.LLVMModuleRef,
builder: llvm.LLVMBuilderRef,
function: llvm.LLVMValueRef,

declarations: std.StringHashMapUnmanaged(llvm.LLVMValueRef),

loop_stack: std.ArrayList(struct {
    header: llvm.LLVMBasicBlockRef,
    exit_block: llvm.LLVMBasicBlockRef,
}),

pub fn init(
    gpa: std.mem.Allocator,
    source: Source,
    tokens: lex.TokenList.Slice,
    ast: *const Ast,
) Self {
    const context = llvm.LLVMContextCreate();
    const module = llvm.LLVMModuleCreateWithName("spl"); // "spl" may be replaced with actual filename
    const builder = llvm.LLVMCreateBuilderInContext(context);

    return .{
        .gpa = gpa,

        .source = source,
        .tokens = tokens,
        .ast = ast,

        .context = context,
        .module = module,
        .builder = builder,
        .function = null,

        .declarations = .empty,
        .loop_stack = .empty,
    };
}

pub fn deinit(self: *Self) void {
    llvm.LLVMDisposeBuilder(self.builder);
    llvm.LLVMDisposeModule(self.module);
    llvm.LLVMContextDispose(self.context);
    self.declarations.deinit(self.gpa);
    self.loop_stack.deinit(self.gpa);
    self.* = undefined;
}

pub fn run(self: *Self, output_file: [:0]const u8, options: Options) !void {
    _ = llvm.LLVMInitializeX86TargetInfo();
    _ = llvm.LLVMInitializeX86Target();
    _ = llvm.LLVMInitializeX86TargetMC();
    _ = llvm.LLVMInitializeX86AsmPrinter();

    const triple = "x86_64-unknown-linux-gnu";
    llvm.LLVMSetTarget(self.module, triple);

    var target: llvm.LLVMTargetRef = undefined;
    try checkLlvmBool(
        llvm.LLVMGetTargetFromTriple,
        .{ triple, &target },
        Error.FailedToGetTarget,
    );

    const target_machine = llvm.LLVMCreateTargetMachine(
        target,
        triple,
        "x86-64",
        "",
        llvm.LLVMCodeGenLevelDefault,
        llvm.LLVMRelocPIC,
        llvm.LLVMCodeModelDefault,
    );
    defer llvm.LLVMDisposeTargetMachine(target_machine);

    const data_layout = llvm.LLVMCreateTargetDataLayout(target_machine);
    llvm.LLVMSetModuleDataLayout(self.module, data_layout);

    _ = try self.gen(.root);

    if (options.emit_llvm) {
        try checkLlvmBool(
            llvm.LLVMPrintModuleToFile,
            .{ self.module, output_file },
            Error.FailedToDumpIr,
        );
    } else {
        try checkLlvmBool(
            llvm.LLVMTargetMachineEmitToFile,
            .{ target_machine, self.module, output_file, llvm.LLVMObjectFile },
            Error.FailedToEmitObjectFile,
        );
    }
}

fn checkLlvmBool(comptime function: anytype, args: anytype, err: anyerror) !void {
    var err_msg: [*c]u8 = undefined;
    const result: llvm.LLVMBool = @call(.auto, function, args ++ .{&err_msg});
    if (result != 0) {
        std.log.warn("LLVM error message: {s}", .{err_msg});
        llvm.LLVMDisposeMessage(@ptrCast(err_msg));
        return err;
    }
}

fn getCurrentBlock(self: Self) llvm.LLVMBasicBlockRef {
    return llvm.LLVMGetInsertBlock(self.builder);
}

fn newBasicBlock(self: *Self, name: [*:0]const u8) llvm.LLVMBasicBlockRef {
    return llvm.LLVMAppendBasicBlock(self.function, name);
}

fn positionBuilderAtEnd(self: *Self, bb: llvm.LLVMBasicBlockRef) void {
    llvm.LLVMPositionBuilderAtEnd(self.builder, bb);
}

fn translateType(self: *Self, ast_ty: Ast.Type) !llvm.LLVMTypeRef {
    return switch (ast_ty.tag) {
        .bool => llvm.LLVMInt1TypeInContext(self.context),
        .int8 => llvm.LLVMInt8TypeInContext(self.context),
        .int16 => llvm.LLVMInt16TypeInContext(self.context),
        .int32 => llvm.LLVMInt32TypeInContext(self.context),
        .int64 => llvm.LLVMInt64TypeInContext(self.context),
        .void => llvm.LLVMVoidTypeInContext(self.context),
        .string => llvm.LLVMPointerTypeInContext(self.context, 0),
        .array => array: {
            const item_ty, const len = self.ast.extractAggr(ast_ty.aggr).array;
            break :array llvm.LLVMArrayType(try self.translateType(item_ty), len);
        },
        .@"struct" => struct_ty: {
            const fields: []const Ast.Type = @ptrCast(self.ast.extractExtras(self.ast.extractAggr(ast_ty.aggr).@"struct"));
            const element_types = try self.gpa.alloc(llvm.LLVMTypeRef, fields.len);
            defer self.gpa.free(element_types);

            for (fields, element_types) |field, *elem_type| {
                elem_type.* = try self.translateType(field);
            }

            break :struct_ty llvm.LLVMStructTypeInContext(self.context, element_types.ptr, @intCast(element_types.len), @intFromBool(false));
        },
        .invalid => unreachable,
    };
}

const GenResult = struct {
    value: llvm.LLVMValueRef = null,
    terminator: ?Terminator = null,

    pub fn isTerminator(res: GenResult) bool {
        return res.terminator != null;
    }

    pub const Terminator = enum { regular, @"return" };

    pub const regular_terminator: GenResult = .{ .terminator = .regular };
    pub const @"return": GenResult = .{ .terminator = .@"return" };
};

fn gen(self: *Self, node_index: Ast.Node.Index) std.mem.Allocator.Error!GenResult {
    switch (self.ast.nodeKind(node_index)) {
        .recovery => unreachable,
        .root => {
            const body: []const Ast.Node.Index =
                @ptrCast(self.ast.extractExtras(self.ast.nodeData(node_index).extra_range));

            for (body) |func| {
                const proto = switch (self.ast.nodeKind(func)) {
                    .fn_proto => func,
                    .fn_decl => self.ast.nodeData(func).node_and_node.@"0",
                    .struct_decl => continue,
                    else => unreachable,
                };
                _ = try self.gen(proto);
            }

            for (body) |func| {
                if (self.ast.nodeKind(func) != .fn_decl) {
                    continue;
                }

                _ = try self.gen(func);
            }

            return .{};
        },
        .fn_param => unreachable,
        .field_decl => unreachable,
        .struct_decl => unreachable,
        .array_type => unreachable,
        .member_ref_name => unreachable, // should be eliminated during semantic analysis
        .member_ref_index => return .{
            .value = llvm.LLVMBuildLoad2(
                self.builder,
                try self.translateType(self.ast.nodeType(node_index)),
                try self.genPtr(node_index),
                "",
            ),
        },
        .subscript => return .{
            .value = llvm.LLVMBuildLoad2(
                self.builder,
                try self.translateType(self.ast.nodeType(node_index)),
                try self.genPtr(node_index),
                "",
            ),
        },
        .fn_proto => {
            const info = Ast.info.fnProto(self.ast, self.tokens, node_index);

            const ret_type = try self.translateType(self.ast.nodeType(node_index));

            const param_types = try self.gpa.alloc(llvm.LLVMTypeRef, info.params.len);
            defer self.gpa.free(param_types);

            for (info.params, 0..) |param, i| {
                param_types[i] = try self.translateType(self.ast.nodeType(param));
            }

            const name = self.source.tokenLiteral(self.tokens.get(info.name_token));
            const null_terminated_name = try self.gpa.dupeSentinel(u8, name, 0);
            defer self.gpa.free(null_terminated_name);

            const function = llvm.LLVMAddFunction(
                self.module,
                null_terminated_name,
                llvm.LLVMFunctionType(ret_type, @ptrCast(param_types), @intCast(info.params.len), @intFromBool(false)),
            );

            try self.declarations.put(self.gpa, name, function);

            return .{};
        },
        .fn_decl => {
            const proto, const body = self.ast.nodeData(node_index).node_and_node;
            const proto_info = Ast.info.fnProto(self.ast, self.tokens, proto);

            const fn_name = self.source.tokenLiteral(self.tokens.get(proto_info.name_token));
            self.function = self.declarations.get(fn_name).?;

            if (!std.mem.eql(u8, fn_name, "main")) {
                _ = llvm.LLVMSetLinkage(self.function, llvm.LLVMPrivateLinkage);
            }

            const entry = self.newBasicBlock("entry");
            self.positionBuilderAtEnd(entry);

            for (proto_info.params, 0..) |param, i| {
                const name = self.source.tokenLiteral(self.tokens.get(self.ast.nodeToken(param)));

                const ty = try self.translateType(self.ast.nodeType(param));

                const alloca = llvm.LLVMBuildAlloca(self.builder, ty, "");
                try self.declarations.put(self.gpa, name, alloca);

                _ = llvm.LLVMBuildStore(self.builder, llvm.LLVMGetParam(self.function, @intCast(i)), alloca);

                try self.declarations.put(self.gpa, name, alloca);
            }

            const body_res = try self.gen(body);
            if (self.ast.nodeType(node_index).tag == .void and body_res.terminator != .@"return") {
                _ = llvm.LLVMBuildRetVoid(self.builder);
            }

            return .{};
        },
        .block => {
            var terminator_kind: ?GenResult.Terminator = null;
            for (self.ast.extractExtras(self.ast.nodeData(node_index).extra_range)) |i| {
                const info = try self.gen(@fromBackingInt(i));
                terminator_kind = info.terminator;
            }

            return .{ .terminator = terminator_kind };
        },
        .if_simple, .if_full => {
            const then_block = self.newBasicBlock("");

            const info = Ast.info.ifAny(self.ast, node_index);
            const cond = (try self.gen(info.cond)).value;
            const header = self.getCurrentBlock();

            self.positionBuilderAtEnd(then_block);
            const then_info = try self.gen(info.then_node);

            var meet_block: llvm.LLVMBasicBlockRef = null;
            if (!then_info.isTerminator()) {
                if (meet_block == null) {
                    meet_block = self.newBasicBlock("");
                }
                _ = llvm.LLVMBuildBr(self.builder, meet_block);
            }

            const else_block = if (info.else_node.toIndex()) |else_node| else_present: {
                const else_block = self.newBasicBlock("");
                self.positionBuilderAtEnd(else_block);
                const else_info = try self.gen(else_node);
                if (!else_info.isTerminator()) {
                    _ = llvm.LLVMBuildBr(self.builder, meet_block);
                }
                break :else_present else_block;
            } else null;

            self.positionBuilderAtEnd(header);

            _ = llvm.LLVMBuildCondBr(
                self.builder,
                cond,
                then_block,
                else_block orelse meet: {
                    if (meet_block == null) {
                        meet_block = self.newBasicBlock("");
                    }
                    break :meet meet_block;
                },
            );

            self.positionBuilderAtEnd(meet_block);
            return .{};
        },
        .@"while" => {
            const cond_node, const body_node = self.ast.nodeData(node_index).node_and_node;

            const header = self.newBasicBlock("");
            const body = self.newBasicBlock("");
            const exit_block = self.newBasicBlock("");

            // link current block to header
            _ = llvm.LLVMBuildBr(self.builder, header);

            self.positionBuilderAtEnd(header);
            const cond = (try self.gen(cond_node)).value;
            _ = llvm.LLVMBuildCondBr(self.builder, cond, body, exit_block);

            try self.loop_stack.append(self.gpa, .{
                .header = header,
                .exit_block = exit_block,
            });

            self.positionBuilderAtEnd(body);
            const body_info = try self.gen(body_node);
            if (!body_info.isTerminator()) {
                _ = llvm.LLVMBuildBr(self.builder, header);
            }

            _ = self.loop_stack.pop();

            self.positionBuilderAtEnd(exit_block);
            return .{};
        },
        .@"continue" => {
            const header = self.loop_stack.last().?.header;
            _ = llvm.LLVMBuildBr(self.builder, header);
            return .regular_terminator;
        },
        .@"break" => {
            const exit_block = self.loop_stack.last().?.exit_block;
            _ = llvm.LLVMBuildBr(self.builder, exit_block);
            return .regular_terminator;
        },
        .var_decl => {
            const info = Ast.info.varDecl(self.ast, node_index);
            const name = self.source.tokenLiteral(self.tokens.get(info.name_token));
            const ty = try self.translateType(self.ast.nodeType(node_index));

            const alloca = llvm.LLVMBuildAlloca(self.builder, ty, "");
            try self.declarations.put(self.gpa, name, alloca);

            const value = if (info.init_expr.toIndex()) |init_expr|
                (try self.gen(init_expr)).value
            else
                llvm.LLVMConstNull(ty);

            _ = llvm.LLVMBuildStore(self.builder, value, alloca);

            return .{};
        },
        .cast_explicit, .cast_implicit => |c| {
            const child = if (c == .cast_explicit)
                self.ast.nodeData(node_index).node_and_node.@"1"
            else
                self.ast.nodeData(node_index).node;

            const child_value = (try self.gen(child)).value;

            const to = self.ast.nodeType(node_index);
            const from = self.ast.nodeType(child);

            const trivial_cast = (to == from);
            const int_to_bool = (to.tag == .bool and from.isInt());
            const bool_to_int = (to.isInt() and from.tag == .bool);
            const int_trunc = (to.isInt() and from.isInt() and @backingInt(to.tag) < @backingInt(from.tag));
            const int_ext = (to.isInt() and from.isInt() and @backingInt(to.tag) > @backingInt(from.tag));

            const res =
                if (trivial_cast)
                    child_value
                else if (int_to_bool or int_trunc)
                    llvm.LLVMBuildTrunc(self.builder, child_value, try self.translateType(to), "")
                else if (bool_to_int)
                    llvm.LLVMBuildZExt(self.builder, child_value, try self.translateType(to), "")
                else if (int_ext)
                    llvm.LLVMBuildSExt(self.builder, child_value, try self.translateType(to), "")
                else
                    unreachable;

            return .{ .value = res };
        },
        .call => {
            const info = Ast.info.call(self.ast, node_index);

            var args = try self.gpa.alloc(llvm.LLVMValueRef, info.args.len);
            defer self.gpa.free(args);

            for (info.args, 0..) |arg, i| {
                args[i] = (try self.gen(arg)).value;
            }

            const callee = (try self.gen(info.callee)).value;
            return .{ .value = llvm.LLVMBuildCall2(
                self.builder,
                llvm.LLVMGlobalGetValueType(callee),
                callee,
                @ptrCast(args),
                @intCast(info.args.len),
                "",
            ) };
        },
        .name_ref => {
            const name = self.source.tokenLiteral(self.tokens.get(self.ast.nodeToken(node_index)));
            const declaration = self.declarations.get(name).?;

            const is_alloca = llvm.LLVMIsAAllocaInst(declaration) != null;
            if (is_alloca) {
                return .{ .value = llvm.LLVMBuildLoad2(
                    self.builder,
                    try self.translateType(self.ast.nodeType(node_index)),
                    declaration,
                    "",
                ) };
            } else {
                std.debug.assert(llvm.LLVMIsAFunction(declaration) != null);
                return .{ .value = declaration };
            }
        },
        .literal => {
            const token = self.tokens.get(self.ast.nodeToken(node_index));
            switch (token.kind) {
                .kw_false, .kw_true => |k| {
                    const value = k == .kw_true;
                    return .{ .value = llvm.LLVMConstInt(
                        try self.translateType(.bool),
                        @intFromBool(value),
                        @intFromBool(false),
                    ) };
                },
                .number => {
                    const literal = self.source.tokenLiteral(self.tokens.get(self.ast.nodeToken(node_index)));
                    const value = std.fmt.parseUnsigned(u64, literal, 10) catch unreachable;
                    return .{ .value = llvm.LLVMConstInt(
                        try self.translateType(self.ast.nodeType(node_index)),
                        value,
                        @intFromBool(false),
                    ) };
                },
                .string_literal => {
                    var string: std.ArrayList(u8) = .empty;
                    defer string.deinit(self.gpa);

                    var iter = lex.StringLiteralIterator{
                        .offset = self.tokens.items(.offset)[self.ast.nodeToken(node_index)],
                    };
                    while (iter.next(self.source.text) catch unreachable) |c| {
                        try string.append(self.gpa, c);
                    }
                    try string.append(self.gpa, 0);

                    const ptr = llvm.LLVMBuildGlobalStringPtr(
                        self.builder,
                        string.items.ptr,
                        "",
                    );

                    return .{ .value = ptr };
                },
                else => unreachable,
            }
        },
        .@"return" => {
            if (self.ast.nodeData(node_index).opt_node.toIndex()) |ret_expr| {
                const value = (try self.gen(ret_expr)).value;
                _ = llvm.LLVMBuildRet(self.builder, value);
            } else {
                _ = llvm.LLVMBuildRetVoid(self.builder);
            }

            return .@"return";
        },
        .unary => {
            const value = (try self.gen(self.ast.nodeData(node_index).node)).value;

            const token_kind = self.tokens.items(.kind)[self.ast.nodeToken(node_index)];
            return .{ .value = switch (token_kind) {
                .minus => llvm.LLVMBuildNeg(self.builder, value, ""),
                .bang => llvm.LLVMBuildNot(self.builder, value, ""),
                else => unreachable,
            } };
        },
        .binary => {
            const lhs_index, const rhs_index = self.ast.nodeData(node_index).node_and_node;
            const lhs = (try self.gen(lhs_index)).value;

            const token_kind = self.tokens.items(.kind)[self.ast.nodeToken(node_index)];
            switch (token_kind) {
                .plus, .minus, .asterisk, .slash => {
                    const rhs = (try self.gen(rhs_index)).value;
                    return .{ .value = switch (token_kind) {
                        .plus => llvm.LLVMBuildAdd(self.builder, lhs, rhs, ""),
                        .minus => llvm.LLVMBuildSub(self.builder, lhs, rhs, ""),
                        .asterisk => llvm.LLVMBuildMul(self.builder, lhs, rhs, ""),
                        .slash => llvm.LLVMBuildSDiv(self.builder, lhs, rhs, ""),
                        else => unreachable,
                    } };
                },
                .eq, .ne => {
                    const rhs = (try self.gen(rhs_index)).value;
                    const operand_type = self.ast.nodeType(lhs_index);
                    std.debug.assert(operand_type == self.ast.nodeType(rhs_index));

                    const pred: llvm.LLVMIntPredicate =
                        if (token_kind == .eq) llvm.LLVMIntEQ else llvm.LLVMIntNE;

                    if (operand_type.tag != .string) {
                        return .{ .value = llvm.LLVMBuildICmp(self.builder, pred, lhs, rhs, "") };
                    } else {
                        const strcmp = self.declarations.get("strcmp") orelse put: {
                            const ptr_ty = llvm.LLVMPointerTypeInContext(self.context, 0);
                            const strcmp = llvm.LLVMAddFunction(
                                self.module,
                                "strcmp",
                                llvm.LLVMFunctionType(
                                    llvm.LLVMInt64TypeInContext(self.context),
                                    @ptrCast(@constCast(&[2]llvm.LLVMTypeRef{ ptr_ty, ptr_ty })),
                                    2,
                                    @intFromBool(false),
                                ),
                            );

                            try self.declarations.put(self.gpa, "strcmp", strcmp);
                            break :put strcmp;
                        };

                        const strcmp_res = llvm.LLVMBuildCall2(
                            self.builder,
                            llvm.LLVMGlobalGetValueType(strcmp),
                            strcmp,
                            @ptrCast(@constCast(&[2]llvm.LLVMValueRef{ lhs, rhs })),
                            2,
                            "",
                        );

                        return .{ .value = llvm.LLVMBuildICmp(
                            self.builder,
                            pred,
                            strcmp_res,
                            llvm.LLVMConstInt(llvm.LLVMInt32TypeInContext(self.context), 0, @intFromBool(false)),
                            "",
                        ) };
                    }
                },
                .lt, .gt, .le, .ge => {
                    const rhs = (try self.gen(rhs_index)).value;
                    const pred: llvm.LLVMIntPredicate = switch (token_kind) {
                        .lt => llvm.LLVMIntSLT,
                        .le => llvm.LLVMIntSLE,
                        .gt => llvm.LLVMIntSGT,
                        .ge => llvm.LLVMIntSGE,
                        else => unreachable,
                    };
                    return .{ .value = llvm.LLVMBuildICmp(self.builder, pred, lhs, rhs, "") };
                },
                .logical_and, .logical_or => {
                    const lhs_block = self.getCurrentBlock();

                    const rhs_block = self.newBasicBlock("");
                    const next_block = self.newBasicBlock("");

                    _ = llvm.LLVMBuildCondBr(self.builder, lhs, next_block, rhs_block);

                    self.positionBuilderAtEnd(rhs_block);
                    const rhs = (try self.gen(rhs_index)).value;
                    _ = llvm.LLVMBuildBr(self.builder, next_block);

                    self.positionBuilderAtEnd(next_block);
                    const res = llvm.LLVMBuildPhi(self.builder, try self.translateType(.bool), "");

                    var incoming_values: [2]llvm.LLVMValueRef = .{
                        llvm.LLVMConstInt(
                            try self.translateType(.bool),
                            @intFromBool(token_kind == .logical_or),
                            @intFromBool(false),
                        ),
                        rhs,
                    };
                    var incoming_blocks: [2]llvm.LLVMBasicBlockRef = .{ lhs_block, rhs_block };
                    llvm.LLVMAddIncoming(res, @ptrCast(&incoming_values), @ptrCast(&incoming_blocks), 2);

                    return .{ .value = res };
                },
                else => unreachable,
            }
        },
        .assign => {
            const dest_index, const src_index = self.ast.nodeData(node_index).node_and_node;
            const dest = try self.genPtr(dest_index);
            const src = (try self.gen(src_index)).value;
            _ = llvm.LLVMBuildStore(self.builder, src, dest);
            return .{};
        },
    }
}

fn genPtr(self: *Self, node_index: Ast.Node.Index) !llvm.LLVMValueRef {
    switch (self.ast.nodeKind(node_index)) {
        .name_ref => {
            const name = self.source.tokenLiteral(self.tokens.get(self.ast.nodeToken(node_index)));
            return self.declarations.get(name).?;
        },
        .member_ref_index => {
            const target_expr, const field_index = self.ast.nodeData(node_index).node_and_u32;
            const target = try self.genPtr(target_expr);
            return llvm.LLVMBuildStructGEP2(
                self.builder,
                try self.translateType(self.ast.nodeType(target_expr)),
                target,
                field_index,
                "",
            );
        },
        .subscript => {
            const arr_expr, const index_expr = self.ast.nodeData(node_index).node_and_node;
            const arr = try self.genPtr(arr_expr);

            var indices = [2]llvm.LLVMValueRef{
                llvm.LLVMConstInt(llvm.LLVMInt32TypeInContext(self.context), 0, @intFromBool(false)),
                (try self.gen(index_expr)).value,
            };

            return llvm.LLVMBuildGEP2(
                self.builder,
                try self.translateType(self.ast.nodeType(arr_expr)),
                arr,
                &indices,
                indices.len,
                "",
            );
        },
        .array_type,
        .field_decl,
        .member_ref_name,
        .struct_decl,
        .recovery,
        .root,
        .var_decl,
        .@"return",
        .literal,
        .unary,
        .binary,
        .assign,
        .@"break",
        .@"continue",
        .@"while",
        .block,
        .if_full,
        .if_simple,
        .call,
        .fn_decl,
        .fn_proto,
        .fn_param,
        .cast_implicit,
        .cast_explicit,
        => unreachable,
    }
}
