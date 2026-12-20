const Sema = @This();

const std = @import("std");
const lex = @import("lex.zig");
const Source = @import("Source.zig");
const Ast = @import("Ast.zig");
const ErrorBundle = @import("ErrorBundle.zig");
const Type = Ast.Type;
const Node = Ast.Node;

gpa: std.mem.Allocator,
source: Source,
tokens: lex.TokenList.Slice,
ast: *Ast,
errors: *ErrorBundle,

scope_tops: std.ArrayList(u32),
declared_values: std.StringArrayHashMapUnmanaged(Node.Index),
declared_types: std.StringHashMapUnmanaged(Type),
struct_decl_by_aggr: std.AutoHashMapUnmanaged(u32, Node.Index),

cur_fn_proto: ?Node.Index,
inside_loop: bool,

pub fn init(
    gpa: std.mem.Allocator,
    source: Source,
    tokens: lex.TokenList.Slice,
    ast: *Ast,
    errors: *ErrorBundle,
) std.mem.Allocator.Error!Sema {
    var res: Sema = .{
        .gpa = gpa,
        .source = source,
        .tokens = tokens,
        .ast = ast,
        .errors = errors,
        .declared_values = .empty,
        .declared_types = .empty,
        .struct_decl_by_aggr = .empty,
        .scope_tops = .empty,
        .inside_loop = false,
        .cur_fn_proto = null,
    };

    const builtin_types: []const struct { []const u8, Type } = &.{
        .{ "Void", .void },
        .{ "Bool", .bool },
        .{ "Int16", .int16 },
        .{ "Int8", .int8 },
        .{ "Int32", .int32 },
        .{ "Int64", .int64 },
        .{ "String", .string },
    };

    try res.declared_types.ensureTotalCapacity(gpa, builtin_types.len);

    inline for (builtin_types) |builtin_ty| {
        const name, const ty = builtin_ty;
        res.declared_types.putAssumeCapacity(name, ty);
    }

    return res;
}

pub fn deinit(self: *Sema) void {
    defer self.* = undefined;

    self.scope_tops.deinit(self.gpa);
    self.declared_values.deinit(self.gpa);
    self.declared_types.deinit(self.gpa);
    self.struct_decl_by_aggr.deinit(self.gpa);
}

pub fn run(self: *Sema) !void {
    if (self.ast.nodeKind(.root) == .recovery) {
        return;
    }

    std.debug.assert(self.ast.nodeKind(.root) == .root);

    const body: []const Node.Index =
        @ptrCast(self.ast.extractExtras(self.ast.nodeData(.root).extra_range));

    for (body) |decl| {
        if (self.ast.nodeKind(decl) != .struct_decl) {
            continue;
        }

        try self.visitStructDecl(decl, .shallow);
    }

    for (body) |decl| {
        if (self.ast.nodeKind(decl) != .struct_decl) {
            continue;
        }

        try self.visitStructDecl(decl, .deep);
    }

    for (body) |decl| {
        switch (self.ast.nodeKind(decl)) {
            .fn_proto => try self.visitFnProto(decl),
            .fn_decl => {
                const proto = self.ast.nodeData(decl).node_and_node.@"0";
                try self.visitFnProto(proto);
                self.ast.nodeTypePtr(decl).* = self.ast.nodeType(proto);
            },
            .struct_decl => {}, // already visited
            .recovery => {},
            else => unreachable, // must be caught by parser
        }
    }

    for (body) |func| {
        if (self.ast.nodeKind(func) != .fn_decl) {
            continue;
        }

        _ = try self.visitFnDecl(func);
    }

    const seen_main = self.declared_values.contains("main");
    if (!seen_main) {
        try self.errors.addMessage(self.spanByNode(.root), "no \"main\" function in the file", .{});
    }
}

fn visitStructDecl(self: *Sema, node_index: Node.Index, mode: enum { shallow, deep }) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .struct_decl);

    const name_token = self.tokenByNode(node_index);
    const name = self.source.tokenLiteral(name_token);

    switch (mode) {
        .shallow => {
            const field_count = self.ast.nodeData(node_index).extra_range.len;
            const fields_start = self.ast.extras.items.len;
            const aggr_start = self.ast.extras.items.len + field_count;
            const aggr = Type.Aggr{ .@"struct" = .{ .begin = .fromU32(@intCast(fields_start)), .len = field_count } };

            try self.ast.extras.ensureUnusedCapacity(self.gpa, field_count + Type.Aggr.size_in_u32);
            _ = self.ast.extras.addManyAsSliceAssumeCapacity(field_count);
            self.ast.extras.addManyAsArrayAssumeCapacity(Type.Aggr.size_in_u32).* = aggr.toParts();

            const gop_res = try self.declared_types.getOrPut(self.gpa, name);
            if (gop_res.found_existing) {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "declaration of struct \"{s}\" shadows type \"{f}\"",
                    .{ name, self.fmtType(gop_res.value_ptr.*) },
                );
            } else {
                gop_res.value_ptr.* = .{ .tag = .@"struct", .aggr = @intCast(aggr_start) };
                try self.struct_decl_by_aggr.put(self.gpa, @intCast(aggr_start), node_index);
            }
        },
        .deep => {
            const fields_decls: []const Node.Index =
                @ptrCast(self.ast.extractExtras(self.ast.nodeData(node_index).extra_range));

            const declared_ty = self.declared_types.get(name).?;

            const aggr_start = declared_ty.aggr;
            const aggr: Type.Aggr = .fromPartsPtr(@ptrCast(self.ast.extras.items[aggr_start..]));
            const aggr_fields: []u32 = self.ast.extractExtras(aggr.@"struct");

            for (fields_decls, 0..) |field_decl, i| {
                if (self.ast.nodeKind(field_decl) == .recovery) {
                    aggr_fields[i] = @backingInt(Type.invalid);
                    continue;
                }

                std.debug.assert(self.ast.nodeKind(field_decl) == .field_decl);

                const ty_node = self.ast.nodeData(field_decl).node;
                const ty = try self.typeFromAst(ty_node);
                if (ty == declared_ty) {
                    try self.errors.reportSingleMessage(self.spanByNode(field_decl), "struct cannot contain itself", .{});
                }
                self.ast.nodeTypePtr(field_decl).* = ty;
                aggr_fields[i] = @backingInt(ty);
            }
        },
    }
}

fn visitFnProto(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .fn_proto);

    const info = Ast.info.fnProto(self.ast, self.tokens, node_index);
    const name = self.source.tokenLiteral(self.tokens.get(info.name_token));

    const gop_res = try self.declared_values.getOrPut(self.gpa, name);
    if (gop_res.found_existing) {
        try self.reportRedeclaration(gop_res.index, self.tokens.get(info.name_token), gop_res.value_ptr.*);
    } else {
        gop_res.value_ptr.* = node_index;
    }

    for (info.params) |param_index| {
        std.debug.assert(self.ast.nodeKind(param_index) == .fn_param);
        self.ast.nodeTypePtr(param_index).* = try self.typeFromAst(self.ast.nodeData(param_index).node);
    }

    self.ast.nodeTypePtr(node_index).* = try self.typeFromAst(info.ret_type);
}

fn visitFnDecl(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .fn_decl);

    const proto, const body = self.ast.nodeData(node_index).node_and_node;

    self.cur_fn_proto = proto;
    defer self.cur_fn_proto = null;

    const ret_type = self.ast.nodeType(node_index);

    try self.enterScope();
    defer self.leaveScope();

    const params = Ast.info.fnProto(self.ast, self.tokens, proto).params;
    for (params) |param| {
        const name_token = self.tokenByNode(param);
        const name = self.source.tokenLiteral(name_token);
        const gop_res = try self.declared_values.getOrPut(self.gpa, name);
        if (gop_res.found_existing) {
            try self.reportRedeclaration(gop_res.index, name_token, gop_res.value_ptr.*);
        } else {
            gop_res.value_ptr.* = param;
        }
    }

    const body_info = try self.visitStmtOrExpr(body);
    if (ret_type.tag != .void and body_info != .@"return") {
        try self.errors.reportSingleMessage(
            self.spanByNode(body),
            "function with non-void return type implicitly returns",
            .{},
        );
    }
}

const TerminatorInfo = enum(u2) {
    not_a_terminator = 0,
    terminator = 1,
    @"return" = 2,

    pub fn meet(a: TerminatorInfo, b: TerminatorInfo) TerminatorInfo {
        return @fromBackingInt(@min(@backingInt(a), @backingInt(b)));
    }

    pub fn isTerminator(self: TerminatorInfo) bool {
        return self != .not_a_terminator;
    }
};

fn visitStmtOrExpr(self: *Sema, node_index: Node.Index) ErrorBundle.ReportError!TerminatorInfo {
    switch (self.ast.nodeKind(node_index)) {
        .cast_implicit, .member_ref_index => unreachable, // inserted nodes should not be visited
        .root => unreachable,
        .fn_param => unreachable,
        .fn_proto => unreachable,
        .fn_decl => unreachable,
        .struct_decl => unreachable,
        .field_decl => unreachable,
        .array_type => unreachable,

        .recovery => return .not_a_terminator,
        .block => {
            const body: []const Node.Index = @ptrCast(self.ast.extractExtras(self.ast.nodeData(node_index).extra_range));

            try self.enterScope();
            defer self.leaveScope();

            var terminator_body_index_opt: ?usize = null;
            var terminator_info: TerminatorInfo = .not_a_terminator;
            for (body, 0..) |child_node_index, i| {
                const info = try self.visitStmtOrExpr(child_node_index);
                if (terminator_body_index_opt == null and info.isTerminator()) {
                    terminator_body_index_opt = i;
                    terminator_info = info;
                }
            }

            if (terminator_body_index_opt) |terminator_body_index| {
                const tail = body[terminator_body_index + 1 ..];
                if (tail.len != 0) {
                    const terminator_index: Node.Index = body[terminator_body_index];
                    const span: Source.Span = .fromRange(
                        self.spanByNode(tail[0]).begin,
                        self.spanByNode(tail[tail.len - 1]).end(),
                    );

                    try self.errors.addMessage(span, "unreachable code", .{});
                    try self.errors.addMessage(
                        self.spanByNode(terminator_index),
                        "control flow was diverted here",
                        .{},
                    );
                    try self.errors.finishReport();
                }
            }

            return if (terminator_body_index_opt != null) terminator_info else .not_a_terminator;
        },
        .if_full, .if_simple => {
            const info = Ast.info.ifAny(self.ast, node_index);

            _ = try self.visitStmtOrExpr(info.cond);

            const cond_ty = self.ast.nodeType(info.cond);
            if (cond_ty.tag != .bool and cond_ty.tag != .invalid) {
                try self.reportTypeMismatch("condition", self.spanByNode(info.cond), .bool, cond_ty, null);
            }

            try self.enterScope();
            const then_info = then: {
                defer self.leaveScope(); // to be safe if `visitNode` returns an error
                break :then try self.visitStmtOrExpr(info.then_node);
            };

            if (info.else_node.toIndex()) |else_node| {
                try self.enterScope();
                defer self.leaveScope();

                const else_info = try self.visitStmtOrExpr(else_node);

                return TerminatorInfo.meet(then_info, else_info);
            } else {
                return .not_a_terminator;
            }
        },
        .@"while" => {
            const cond, const body = self.ast.nodeData(node_index).node_and_node;
            _ = try self.visitStmtOrExpr(cond);

            const cond_ty = self.ast.nodeType(cond);
            if (cond_ty.tag != .bool and cond_ty.tag != .invalid) {
                try self.reportTypeMismatch("condition", self.spanByNode(cond), .bool, cond_ty, null);
            }

            self.inside_loop = true;
            defer self.inside_loop = false;

            try self.enterScope();
            defer self.leaveScope();

            const body_info = try self.visitStmtOrExpr(body);
            if (body_info == .terminator) {
                return body_info;
            }

            return .not_a_terminator;
        },
        .@"continue" => {
            if (!self.inside_loop) {
                try self.errors.reportSingleMessage(self.spanByNode(node_index), "`continue` outside of a loop", .{});
            }
            return .terminator;
        },
        .@"break" => {
            if (!self.inside_loop) {
                try self.errors.reportSingleMessage(self.spanByNode(node_index), "`break` outside of a loop", .{});
            }
            return .terminator;
        },
        .var_decl => {
            try self.visitVarDecl(node_index);
            return .not_a_terminator;
        },
        .name_ref => {
            _ = try self.visitNameRef(node_index);
            return .not_a_terminator;
        },
        .call => {
            try self.visitCall(node_index);
            return .not_a_terminator;
        },
        .cast_explicit => {
            const cast_to, const child = self.ast.nodeData(node_index).node_and_node;

            const res_ty = try self.typeFromAst(cast_to);

            _ = try self.visitStmtOrExpr(child);
            const child_ty = self.ast.nodeType(child);

            const cast_allowed =
                child_ty.tag == .invalid or res_ty.tag == .invalid or
                (child_ty == res_ty) or
                (child_ty.isInt() and res_ty.isInt()) or
                (child_ty.tag == .bool and res_ty.isInt());

            if (!cast_allowed) {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "cast from `{f}` to `{f}` is not allowed",
                    .{ self.fmtType(child_ty), self.fmtType(res_ty) },
                );
            }
            self.ast.nodeTypePtr(node_index).* = if (cast_allowed) res_ty else Type.invalid;

            return .not_a_terminator;
        },
        .literal => {
            try self.visitLiteral(node_index);
            return .not_a_terminator;
        },
        .@"return" => {
            const ret_expr_idx_opt = self.ast.nodeData(node_index).opt_node.toIndex();

            const ret_expr_ty = if (ret_expr_idx_opt) |ret_expr_idx| value: {
                _ = try self.visitStmtOrExpr(ret_expr_idx);
                break :value self.ast.nodeType(ret_expr_idx);
            } else Type.void;

            const cur_ret_type = self.ast.nodeType(self.cur_fn_proto.?);

            if (self.unifyTypes(ret_expr_ty, cur_ret_type)) |unify_res| {
                const common, const unification = unify_res;
                switch (unification) {
                    .trivial => {},
                    .a_to_b => try self.insertImplicitCast(ret_expr_idx_opt.?, common),
                    .b_to_a => try self.reportNarrowing(
                        self.spanByNode(ret_expr_idx_opt.?),
                        ret_expr_ty,
                        cur_ret_type,
                    ),
                }
            } else {
                try self.reportTypeMismatch(
                    "return value",
                    if (ret_expr_idx_opt) |ret_expr_idx|
                        self.spanByNode(ret_expr_idx)
                    else
                        self.spanByNode(node_index),
                    cur_ret_type,
                    ret_expr_ty,
                    Ast.info.fnProto(self.ast, self.tokens, self.cur_fn_proto.?).ret_type,
                );
            }
            return .@"return";
        },
        .unary => {
            const child_idx = self.ast.nodeData(node_index).node;
            _ = try self.visitStmtOrExpr(child_idx);
            const child_ty = self.ast.nodeType(child_idx);

            const op = self.tokenKindByNode(node_index);

            const res_ty: Type = switch (op) {
                .minus => if (child_ty.isInt() or child_ty.tag == .invalid) child_ty else Type.invalid,
                .bang => if (child_ty.tag == .bool) Type.bool else Type.invalid,
                else => unreachable,
            };

            self.ast.nodeTypePtr(node_index).* = res_ty;

            if (child_ty.tag != .invalid and res_ty.tag == .invalid) {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "operator {s} not allowed on `{f}`",
                    .{ op.toString(), self.fmtType(child_ty) },
                );
            }

            return .not_a_terminator;
        },
        .binary => {
            const lhs, const rhs = self.ast.nodeData(node_index).node_and_node;
            _ = try self.visitStmtOrExpr(lhs);
            _ = try self.visitStmtOrExpr(rhs);

            const op = self.tokenKindByNode(node_index);

            const lhs_ty = self.ast.nodeType(lhs);
            const rhs_ty = self.ast.nodeType(rhs);
            if (self.unifyTypes(lhs_ty, rhs_ty)) |unify_res| {
                const common, const unification = unify_res;
                switch (unification) {
                    .trivial => {},
                    .a_to_b => try self.insertImplicitCast(lhs, common),
                    .b_to_a => try self.insertImplicitCast(rhs, common),
                }

                var res_ty: Type = .invalid;
                var op_allowed = false;
                switch (op) {
                    .plus, .minus, .asterisk, .slash => {
                        if (common.isInt()) {
                            res_ty = common;
                        }
                        op_allowed = common.tag == .invalid or common.isInt();
                    },
                    .logical_or, .logical_and => {
                        res_ty = Type.bool;
                        op_allowed = (common.tag == .invalid) or (common.tag == .bool);
                    },
                    .eq, .ne => {
                        res_ty = Type.bool;
                        op_allowed = (common.tag == .invalid) or (common.tag == .bool) or common.isInt() or (common.tag == .string);
                    },
                    .lt, .gt, .le, .ge => {
                        res_ty = Type.bool;
                        op_allowed = (common.tag == .invalid) or common.isInt();
                    },
                    else => unreachable,
                }
                self.ast.nodeTypePtr(node_index).* = res_ty;

                if (!op_allowed) {
                    try self.errors.reportSingleMessage(
                        self.spanByNode(node_index),
                        "operator {s} not allowed on `{f}`",
                        .{ op.toString(), self.fmtType(common) },
                    );
                }
            } else {
                self.ast.nodeTypePtr(node_index).* = .invalid;

                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "operand types mismatch: lhs is `{f}`, rhs is `{f}`",
                    .{ self.fmtType(lhs_ty), self.fmtType(rhs_ty) },
                );
            }

            return .not_a_terminator;
        },
        .assign => {
            try self.visitAssignment(node_index);
            return .not_a_terminator;
        },
        .subscript => {
            const array_expr, const index_expr = self.ast.nodeData(node_index).node_and_node;
            _ = try self.visitStmtOrExpr(array_expr);
            _ = try self.visitStmtOrExpr(index_expr);

            const array_ty = self.ast.nodeType(array_expr);
            const index_ty = self.ast.nodeType(index_expr);
            const res_ty = self.ast.nodeTypePtr(node_index);

            if (array_ty.tag != .invalid and array_ty.tag != .array) {
                try self.errors.reportSingleMessage(self.spanByNode(array_expr), "expression is not subscriptable", .{});
                res_ty.* = .invalid;
            } else if (array_ty.tag == .invalid) {
                res_ty.* = .invalid;
            } else {
                res_ty.* = self.ast.extractAggr(array_ty.aggr).array.@"0";
            }

            if (index_ty.tag != .invalid and !index_ty.isInt()) {
                try self.errors.reportSingleMessage(self.spanByNode(index_expr), "index must be of integer type", .{});
            }

            return .not_a_terminator;
        },
        .member_ref_name => {
            const target_expr = self.ast.nodeData(node_index).node;
            _ = try self.visitStmtOrExpr(target_expr);

            const target_ty = self.ast.nodeType(target_expr);
            const res_ty = self.ast.nodeTypePtr(node_index);

            if (target_ty.tag == .invalid) {
                res_ty.* = Type.invalid;
                return .not_a_terminator;
            }

            const fields: []const Node.Index =
                if (target_ty.tag == .@"struct") members: {
                    const range = self.ast.nodeData(self.struct_decl_by_aggr.get(target_ty.aggr).?).extra_range;
                    break :members @ptrCast(self.ast.extractExtras(range));
                } else &.{};

            const member_name_token = self.tokenByNode(node_index);
            const member_name = self.source.tokenLiteral(member_name_token);

            var field_index_opt: ?u32 = null;
            for (fields, 0..) |field, i| {
                std.debug.assert(self.ast.nodeKind(field) == .field_decl);

                const field_name = self.source.tokenLiteral(self.tokenByNode(field));
                if (std.mem.eql(u8, member_name, field_name)) {
                    field_index_opt = @intCast(i);
                    break;
                }
            }

            if (field_index_opt) |field_index| {
                const node_ptr = &self.ast.nodes.items[node_index.toU32()];

                node_ptr.kind = .member_ref_index;
                node_ptr.ty = self.ast.nodeType(fields[field_index]);
                node_ptr.data = .{ .node_and_u32 = .{ target_expr, field_index } };
            } else {
                try self.errors.reportSingleMessage(
                    self.source.spanByToken(member_name_token),
                    "`{f}` has no member \"{s}\"",
                    .{ self.fmtType(target_ty), member_name },
                );
                res_ty.* = Type.invalid;
            }

            return .not_a_terminator;
        },
    }
}

fn visitNameRef(self: *Sema, node_index: Node.Index) !?Node.Index {
    std.debug.assert(self.ast.nodeKind(node_index) == .name_ref);

    const name_token = self.tokens.get(self.ast.nodeToken(node_index));
    const name = self.source.tokenLiteral(name_token);

    const ty_ptr = self.ast.nodeTypePtr(node_index);

    const decl_opt = self.declared_values.get(name);
    if (decl_opt) |decl| {
        ty_ptr.* = self.ast.nodeType(decl);
    } else {
        try self.errors.reportSingleMessage(
            self.source.spanByToken(name_token),
            "reference to undefined name \"{s}\"",
            .{name},
        );
        ty_ptr.* = .invalid;
    }

    return decl_opt;
}

fn visitCall(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .call);

    const call_info = Ast.info.call(self.ast, node_index);
    for (call_info.args) |arg| {
        _ = try self.visitStmtOrExpr(arg);
    }

    if (self.ast.nodeKind(call_info.callee) != .name_ref) {
        return;
    }

    const callee = try self.visitNameRef(call_info.callee) orelse return;

    if (self.ast.nodeKind(callee) != .fn_proto) {
        try self.errors.reportSingleMessage(
            self.spanByNode(call_info.callee),
            "expression is not callable",
            .{},
        );
        return;
    }

    self.ast.nodeTypePtr(node_index).* = self.ast.nodeType(callee);

    const callee_info: Ast.info.FnProto = Ast.info.fnProto(self.ast, self.tokens, callee);
    if (callee_info.params.len != call_info.args.len) {
        try self.errors.addMessage(
            self.spanByNode(node_index),
            "invalid argument count: expected {d}, but got {d}",
            .{ callee_info.params.len, call_info.args.len },
        );
        try self.errors.addMessage(
            self.spanByNode(callee),
            "function defined here",
            .{},
        );
        try self.errors.finishReport();
    }

    for (call_info.args, 0..) |arg, i| {
        if (i >= callee_info.params.len) {
            continue;
        }

        const arg_ty = self.ast.nodeType(arg);
        const param_ty = self.ast.nodeType(callee_info.params[i]);

        if (self.unifyTypes(arg_ty, param_ty)) |unify_res| {
            const common, const unification = unify_res;
            switch (unification) {
                .trivial => {},
                .a_to_b => try self.insertImplicitCast(arg, common),
                .b_to_a => try self.reportNarrowing(self.spanByNode(arg), arg_ty, param_ty),
            }
        } else {
            try self.reportTypeMismatch(
                "argument",
                self.spanByNode(arg),
                param_ty,
                arg_ty,
                callee_info.params[i],
            );
        }
    }
}

fn visitAssignment(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .assign);

    const dest_index, const source_index = self.ast.nodeData(node_index).node_and_node;

    const dest_info = try self.visitLValue(dest_index);
    _ = try self.visitStmtOrExpr(source_index);

    const dest_ty = self.ast.nodeType(dest_index);
    const source_ty = self.ast.nodeType(source_index);

    if (dest_info == .assignable or dest_info == .constant) {
        // check types

        if (self.unifyTypes(source_ty, dest_ty)) |unify_res| {
            const common, const unification = unify_res;

            switch (unification) {
                .trivial => {},
                .a_to_b => try self.insertImplicitCast(source_index, common),
                .b_to_a => try self.reportNarrowing(self.spanByNode(source_index), source_ty, dest_ty),
            }
        } else {
            try self.reportTypeMismatch(
                "assignment",
                self.spanByNode(node_index),
                dest_ty,
                source_ty,
                null,
            );
        }
    }

    // check assignment validity
    switch (dest_info) {
        .not_assignable => try self.errors.reportSingleMessage(
            self.spanByNode(dest_index),
            "expression is not assignable",
            .{},
        ),
        .constant => {
            const declaration_span = switch (self.ast.nodeKind(dest_index)) {
                .name_ref => name_ref: {
                    const name_token = self.tokens.get(self.ast.nodeToken(dest_index));
                    const decl = self.declared_values.get(self.source.tokenLiteral(name_token)).?;
                    break :name_ref self.spanByNode(decl);
                },
                else => unreachable,
            };

            try self.errors.addMessage(self.spanByNode(dest_index), "cannot assign to constant", .{});
            try self.errors.addMessage(declaration_span, "declared as constant here", .{});
            try self.errors.finishReport();
        },
        .assignable => {}, // explicitly do nothing
    }
}

const LValueInfo = enum {
    not_assignable,
    constant,
    assignable,
};

fn visitLValue(self: *Sema, node_index: Node.Index) !LValueInfo {
    switch (self.ast.nodeKind(node_index)) {
        .recovery => return .assignable,
        .name_ref => {
            const decl = (try self.visitNameRef(node_index)) orelse return .assignable;

            switch (self.ast.nodeKind(decl)) {
                .var_decl => {
                    const mutability_token = self.tokenKindByNode(decl);
                    const is_mutable = mutability_token == .kw_var;

                    return if (is_mutable) .assignable else .constant;
                },
                .fn_param => return .assignable,
                else => return .not_assignable,
            }
        },
        .subscript => {
            _ = try self.visitStmtOrExpr(node_index);
            const arr_expr = self.ast.nodeData(node_index).node_and_node.@"0";
            return try self.visitLValue(arr_expr);
        },
        .member_ref_name => {
            _ = try self.visitStmtOrExpr(node_index);
            const target = self.ast.nodeData(node_index).node_and_u32.@"0";
            return try self.visitLValue(target);
        },
        .member_ref_index => {
            // node is already visited
            const target = self.ast.nodeData(node_index).node_and_u32.@"0";
            return try self.visitLValue(target);
        },
        else => {
            _ = try self.visitStmtOrExpr(node_index);
            return .not_assignable;
        },
    }
}

fn visitLiteral(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .literal);

    const token = self.tokens.get(self.ast.nodeToken(node_index));
    switch (token.kind) {
        .kw_true, .kw_false => {
            self.ast.nodeTypePtr(node_index).* = .bool;
        },
        .number => {
            const value = std.fmt.parseUnsigned(u64, self.source.tokenLiteral(token), 10) catch
                std.math.maxInt(u64); // greater than both |minInt(i64)| and maxInt(i64)

            const ty: Type = if (value <= std.math.maxInt(i8))
                .int8
            else if (value <= std.math.maxInt(i16))
                .int16
            else if (value <= std.math.maxInt(i32))
                .int32
            else if (value <= std.math.maxInt(i64))
                .int64
            else invalid: {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "integer literal is too large to fit in any type",
                    .{},
                );
                break :invalid .invalid;
            };

            self.ast.nodeTypePtr(node_index).* = ty;
        },
        .string_literal => {
            var iter = lex.StringLiteralIterator{ .offset = self.tokenOffsetByNode(node_index) };

            while (true) {
                if (iter.next(self.source.text)) |c| {
                    if (c == null) {
                        break;
                    }
                } else |err| switch (err) {
                    error.UnknownEscapeSequence => {
                        try self.errors.reportSingleMessage(
                            .{ .begin = iter.offset - 1, .len = 2 },
                            "unknown escape sequence \"{s}\"",
                            .{self.source.text[iter.offset - 1 ..][0..2]},
                        );
                        iter.offset += 2;
                    },
                }
            }

            self.ast.nodeTypePtr(node_index).* = .string;
        },
        else => unreachable,
    }
}

fn visitVarDecl(self: *Sema, node_index: Node.Index) !void {
    std.debug.assert(self.ast.nodeKind(node_index) == .var_decl);

    const info = Ast.info.varDecl(self.ast, node_index);
    const name = self.source.tokenLiteral(self.tokens.get(info.name_token));

    const gop_res = try self.declared_values.getOrPut(self.gpa, name);
    if (gop_res.found_existing) {
        try self.reportRedeclaration(gop_res.index, self.tokens.get(info.name_token), gop_res.value_ptr.*);
    } else {
        gop_res.value_ptr.* = node_index;
    }

    const declared_ty_node_opt: ?Node.Index = info.ty.toIndex();
    const declared_ty_opt: ?Type = if (declared_ty_node_opt) |ty|
        try self.typeFromAst(ty)
    else
        null;

    const init_expr_opt = info.init_expr.toIndex();
    const init_expr_ty_opt: ?Type = if (info.init_expr.toIndex()) |init_expr| init_expr_ty: {
        _ = try self.visitStmtOrExpr(init_expr);
        break :init_expr_ty self.ast.nodeType(init_expr);
    } else null;

    const actual_ty: Type =
        if (declared_ty_opt != null and init_expr_ty_opt != null) unify: {
            const declared_ty = declared_ty_opt.?;
            const declared_ty_node = declared_ty_node_opt.?;
            const init_expr_ty = init_expr_ty_opt.?;
            const init_expr = init_expr_opt.?;

            if (self.unifyTypes(init_expr_ty, declared_ty)) |unify_res| {
                switch (unify_res.@"1") {
                    .trivial => break :unify declared_ty,
                    .a_to_b => {
                        try self.insertImplicitCast(init_expr, declared_ty);
                        break :unify declared_ty;
                    },
                    .b_to_a => {
                        try self.reportNarrowing(self.spanByNode(init_expr), init_expr_ty, declared_ty);
                        break :unify Type.invalid;
                    },
                }
            } else {
                try self.reportTypeMismatch(
                    "initializer",
                    self.spanByNode(init_expr),
                    declared_ty,
                    init_expr_ty,
                    declared_ty_node,
                );
                break :unify Type.invalid;
            }
        } else if (declared_ty_opt) |declared_ty|
            declared_ty
        else if (init_expr_ty_opt) |init_expr_ty|
            init_expr_ty
        else unknown: {
            try self.errors.reportSingleMessage(
                self.spanByNode(node_index),
                "variable type is not specified (neither a type specifier nor an initialization expression provided)",
                .{},
            );
            break :unknown .invalid;
        };

    if (actual_ty != Type.void) {
        self.ast.nodeTypePtr(node_index).* = actual_ty;
    } else {
        try self.errors.reportSingleMessage(
            self.spanByNode(node_index),
            "type `{f}` is not allowed for variables",
            .{self.fmtType(actual_ty)},
        );
        self.ast.nodeTypePtr(node_index).* = .invalid;
    }
}

fn fmtType(self: *const Sema, ty: Type) FmtType {
    return .{ .ty = ty, .ctx = self };
}

const FmtType = struct {
    ctx: *const Sema,
    ty: Type,

    pub fn format(self: FmtType, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.ty.tag) {
            .invalid => unreachable,
            .void => try w.writeAll("void"),
            .bool => try w.writeAll("bool"),
            .int8 => try w.writeAll("int8"),
            .int16 => try w.writeAll("int16"),
            .int32 => try w.writeAll("int32"),
            .int64 => try w.writeAll("int64"),
            .string => try w.writeAll("string"),
            .@"struct" => {
                const decl = self.ctx.struct_decl_by_aggr.get(self.ty.aggr).?;
                const name = self.ctx.source.tokenLiteral(self.ctx.tokenByNode(decl));
                try w.writeAll(name);
            },
            .array => {
                const item_ty, const len = self.ctx.ast.extractAggr(self.ty.aggr).array;
                try w.print("[{d}]{f}", .{ len, FmtType{ .ctx = self.ctx, .ty = item_ty } });
            },
        }
    }
};

fn enterScope(self: *Sema) !void {
    try self.scope_tops.append(self.gpa, @intCast(self.declared_values.entries.len));
}

fn leaveScope(self: *Sema) void {
    const top = self.scope_tops.pop().?;
    self.declared_values.shrinkRetainingCapacity(@intCast(top));
}

fn getDeclarationKind(self: Sema, decl: Node.Index) []const u8 {
    switch (self.ast.nodeKind(decl)) {
        .var_decl => {
            const mutability_token = self.tokenKindByNode(decl);
            const is_mutable = mutability_token == .kw_var;
            return if (is_mutable) "variable" else "constant";
        },
        .fn_proto => {
            const is_extern = Ast.info.fnProto(self.ast, self.tokens, decl).is_extern;
            return if (is_extern) "extern function" else "function";
        },
        .fn_param => return "function parameter",
        else => unreachable, // TODO: extend when more entity kinds are added
    }
}

fn reportRedeclaration(self: *Sema, entry_index: usize, name_token: lex.Token, prev: Node.Index) !void {
    const name = self.source.tokenLiteral(name_token);
    const prev_kind = self.getDeclarationKind(prev);
    const defined_in_current_scope = entry_index >= self.scope_tops.last() orelse 0;

    if (defined_in_current_scope) {
        try self.errors.addMessage(
            self.source.spanByToken(name_token),
            "redeclaration of {s} \"{s}\" in the same scope",
            .{ prev_kind, name },
        );
    } else {
        try self.errors.addMessage(
            self.source.spanByToken(name_token),
            "declaration of \"{s}\" shadows {s} from outer scope",
            .{ name, prev_kind },
        );
    }

    try self.errors.addMessage(self.spanByNode(prev), "previously declared here", .{});
    try self.errors.finishReport();
}

const Unification = enum { trivial, a_to_b, b_to_a };
fn unifyTypes(self: Sema, a: Type, b: Type) ?struct { Type, Unification } {
    return if (a.tag == .invalid or b.tag == .invalid)
        .{ .invalid, .trivial }
    else if (a.tag == b.tag)
        switch (a.tag) {
            .array => {
                const a_item_ty, const a_len = self.ast.extractAggr(a.aggr).array;
                const b_item_ty, const b_len = self.ast.extractAggr(b.aggr).array;
                return if (a_item_ty == b_item_ty and a_len == b_len) .{ a, .trivial } else null;
            },
            .@"struct" => return if (a.aggr == b.aggr) .{ a, .trivial } else null,
            else => return .{ a, .trivial },
        }
    else if (a.isInt() and b.isInt())
        // no `==` because that case covered is covered above
        if (@backingInt(a) < @backingInt(b)) .{ b, .a_to_b } else .{ a, .b_to_a }
    else
        null;
}

fn reportNarrowing(self: *Sema, span: Source.Span, from: Type, to: Type) !void {
    return self.errors.reportSingleMessage(
        span,
        "value of type `{f}` cannot be implicitly narrowed to type `{f}`",
        .{ self.fmtType(from), self.fmtType(to) },
    );
}

fn reportTypeMismatch(
    self: *Sema,
    comptime of: []const u8,
    span: Source.Span,
    expected: Type,
    actual: Type,
    expected_type_definition: ?Node.Index,
) !void {
    try self.errors.addMessage(
        span,
        "{s} type mismatch: expected `{f}`, but got `{f}`",
        .{ of, self.fmtType(expected), self.fmtType(actual) },
    );
    if (expected_type_definition) |def| {
        try self.errors.addMessage(self.spanByNode(def), "declared as `{f}` here", .{self.fmtType(expected)});
    }
    try self.errors.finishReport();
}

fn insertImplicitCast(self: *Sema, of: Node.Index, to: Type) !void {
    const new_idx: Node.Index = .fromU32(self.ast.nodeCount());
    try self.ast.nodes.append(self.gpa, self.ast.node(of));

    self.ast.nodePtr(of).* = .{
        .kind = .cast_implicit,
        .ty = to,
        .token = undefined,
        .data = .{ .node = new_idx },
    };
}

fn typeFromAst(self: Sema, node_index: Node.Index) !Type {
    switch (self.ast.nodeKind(node_index)) {
        .recovery => return .invalid,
        .name_ref => {
            const name_token_index = self.ast.nodeToken(node_index);
            const name_token = self.tokens.get(name_token_index);
            const name = self.source.tokenLiteral(name_token);
            if (self.declared_types.get(name)) |ty| {
                return ty;
            } else {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "reference to undefined type \"{s}\"",
                    .{name},
                );
                return .invalid;
            }
        },
        .array_type => {
            const len_token = self.tokens.get(self.ast.nodeToken(node_index) + 1);
            const len = std.fmt.parseUnsigned(u32, self.source.tokenLiteral(len_token), 10) catch |err|
                switch (err) {
                    error.InvalidCharacter => unreachable,
                    error.Overflow => {
                        try self.errors.reportSingleMessage(
                            self.source.spanByToken(len_token),
                            "array is too large (up to {d} elements are allowed)",
                            .{std.math.maxInt(u32)},
                        );
                        return .invalid;
                    },
                };

            const item_ty_node = self.ast.nodeData(node_index).node;
            const item_ty = try self.typeFromAst(item_ty_node);
            if (item_ty.tag == .invalid) {
                return .invalid;
            }

            const aggr_start = self.ast.extras.items.len;
            const aggr = Type.Aggr{ .array = .{ item_ty, len } };
            (try self.ast.extras.addManyAsArray(self.gpa, Type.Aggr.size_in_u32)).* = aggr.toParts();

            return .{ .tag = .array, .aggr = @intCast(aggr_start) };
        },
        else => unreachable,
    }
}

fn tokenByNode(self: Sema, node_index: Node.Index) lex.Token {
    return self.tokens.get(self.ast.nodeToken(node_index));
}

fn tokenKindByNode(self: Sema, node_index: Node.Index) lex.Token.Kind {
    return self.tokens.items(.kind)[self.ast.nodeToken(node_index)];
}

fn tokenOffsetByNode(self: Sema, node_index: Node.Index) u32 {
    return self.tokens.items(.offset)[self.ast.nodeToken(node_index)];
}

fn spanByNode(self: Sema, node_index: Node.Index) Source.Span {
    switch (self.ast.nodeKind(node_index)) {
        .root => return .{ .begin = 0, .len = 0 },
        .cast_implicit => return self.spanByNode(self.ast.nodeData(node_index).node),
        .fn_proto => {
            const first_token = self.tokens.get(self.ast.nodeToken(node_index));

            const info = Ast.info.fnProto(self.ast, self.tokens, node_index);

            const supposed_last_token_idx = if (info.params.len > 0)
                self.ast.nodeToken(info.params[info.params.len - 1])
            else
                info.name_token + 2;

            const last_token = self.tokens.get(@min(supposed_last_token_idx, self.tokens.len - 1));
            return self.source.spanByTokens(first_token, last_token);
        },
        .fn_decl => return .fromRange(
            self.tokenOffsetByNode(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end(),
        ),
        .var_decl => {
            const ty_expr_opt, const init_expr_opt = self.ast.nodeData(node_index).opt_node_and_opt_node;
            return if (init_expr_opt.toIndex()) |init_expr|
                .fromRange(
                    self.tokenOffsetByNode(node_index),
                    self.spanByNode(init_expr).end(),
                )
            else if (ty_expr_opt.toIndex()) |ty_expr|
                .fromRange(
                    self.tokenOffsetByNode(node_index),
                    self.spanByNode(ty_expr).end(),
                )
            else
                self.source.spanByToken(self.tokenByNode(node_index));
        },
        .block => {
            const opening = self.tokenOffsetByNode(node_index);

            const data = self.ast.nodeData(node_index).extra_range;
            const body: []const Node.Index = @ptrCast(self.ast.extractExtras(data));
            const last_stmt_end = if (body.len == 0)
                opening
            else
                self.spanByNode(body[body.len - 1]).end();

            const end = (std.mem.findScalarPos(u8, self.source.text, last_stmt_end, '}') orelse last_stmt_end) + 1;
            return .fromRange(opening, @intCast(end));
        },
        .subscript => {
            const arr_expr, const index_expr = self.ast.nodeData(node_index).node_and_node;
            const index_expr_span = self.spanByNode(index_expr);
            const end = (std.mem.findScalarPos(u8, self.source.text, index_expr_span.end(), ']') orelse index_expr_span.end()) + 1;
            return .fromRange(self.spanByNode(arr_expr).begin, @intCast(end));
        },
        .array_type => return .fromRange(
            self.spanByNode(self.ast.nodeData(node_index).node).begin,
            self.tokens.items(.offset)[self.ast.nodeToken(node_index) + 2],
        ),
        .struct_decl => {
            const opening = self.tokens.items(.offset)[self.ast.nodeToken(node_index) - 1];

            const data = self.ast.nodeData(node_index).extra_range;
            const body: []const Node.Index = @ptrCast(self.ast.extractExtras(data));
            const last_field_end = if (body.len == 0)
                opening
            else
                self.spanByNode(body[body.len - 1]).end();

            const end = (std.mem.findScalarPos(u8, self.source.text, last_field_end, '}') orelse last_field_end) + 1;

            return .fromRange(opening, @intCast(end));
        },
        .recovery,
        .name_ref,
        .literal,
        .@"continue",
        .@"break",
        => return self.source.spanByToken(self.tokens.get(self.ast.nodeToken(node_index))),
        .@"return" => return if (self.ast.nodeData(node_index).opt_node.toIndex()) |child|
            .fromRange(self.tokenOffsetByNode(node_index), self.spanByNode(child).end())
        else
            self.source.spanByToken(self.tokens.get(self.ast.nodeToken(node_index))),
        .fn_param,
        .field_decl,
        .unary,
        => return .fromRange(
            self.tokenOffsetByNode(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node).end(),
        ),
        .@"while" => return .fromRange(
            self.tokenOffsetByNode(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end(),
        ),
        .if_full, .if_simple => {
            const info = Ast.info.ifAny(self.ast, node_index);
            const last_child = info.else_node.toIndex() orelse info.then_node;
            return .fromRange(
                self.tokenOffsetByNode(node_index),
                self.spanByNode(last_child).end(),
            );
        },
        .member_ref_index, .member_ref_name => return .fromRange(
            self.spanByNode(self.ast.nodeData(node_index).node).begin,
            self.source.spanByToken(self.tokenByNode(node_index)).end(),
        ),
        .cast_explicit => {
            const last_expr_end = self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end();
            const end = (std.mem.findScalarPos(u8, self.source.text, last_expr_end, ')') orelse last_expr_end) + 1;
            return .fromRange(self.tokenOffsetByNode(node_index), @intCast(end));
        },
        .binary, .assign => {
            const lhs, const rhs = self.ast.nodeData(node_index).node_and_node;
            return .fromRange(self.spanByNode(lhs).begin, self.spanByNode(rhs).end());
        },
        .call => {
            const info = Ast.info.call(self.ast, node_index);

            const opening = self.tokenOffsetByNode(node_index);
            const last_expr_end = if (info.args.len == 0)
                opening
            else
                self.spanByNode(info.args[info.args.len - 1]).end();

            const end = (std.mem.findScalarPos(u8, self.source.text, last_expr_end, ')') orelse last_expr_end) + 1;

            return .fromRange(self.spanByNode(info.callee).begin, @intCast(end));
        },
    }
}
