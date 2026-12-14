const Self = @This();

const std = @import("std");
const lex = @import("lex.zig");
const Source = @import("Source.zig");
const Ast = @import("Ast.zig");
const ErrorBundle = @import("ErrorBundle.zig");

gpa: std.mem.Allocator,
source: Source,
tokens: lex.TokenList.Slice,
ast: *Ast,
errors: *ErrorBundle,

/// Defined named entities
declared_values: std.StringArrayHashMapUnmanaged(DeclarationInfo),
/// Because `vars` is an `ArrayHashMap`, we can use indices to keep track of scope stacking
scope_tops: std.ArrayList(u32),

// TODO: make value type a union when structs are added
declared_types: std.StringArrayHashMapUnmanaged(Ast.Type),

cur_fn_proto: ?Ast.Node.Index,
inside_loop: bool,

const DeclarationInfo = Ast.Node.Index;

pub fn init(
    gpa: std.mem.Allocator,
    source: Source,
    tokens: lex.TokenList.Slice,
    ast: *Ast,
    errors: *ErrorBundle,
) !Self {
    return .{
        .gpa = gpa,
        .source = source,
        .tokens = tokens,
        .ast = ast,
        .errors = errors,
        .declared_values = .empty,
        .declared_types = try .init(
            gpa,
            &.{ "Void", "Bool", "Int8", "Int16", "Int32", "Int64", "String" },
            &.{ .void, .bool, .int8, .int16, .int32, .int64, .string },
        ),
        .scope_tops = .empty,
        .inside_loop = false,
        .cur_fn_proto = null,
    };
}

pub fn deinit(self: *Self) void {
    defer self.* = undefined;

    self.declared_values.deinit(self.gpa);
    self.scope_tops.deinit(self.gpa);
    self.declared_types.deinit(self.gpa);
}

pub fn run(self: *Self) !void {
    _ = try self.visitNode(.root);
}

fn enterScope(self: *Self) !void {
    try self.scope_tops.append(self.gpa, @intCast(self.declared_values.entries.len));
}

fn leaveScope(self: *Self) void {
    const top = self.scope_tops.pop().?;
    self.declared_values.shrinkRetainingCapacity(@intCast(top));
}

const NodeInfo = enum(u8) {
    none = 0,
    valid_lvalue_but_constant = 1,
    assignable = 2,
    terminator = 3,
    @"return" = 4,

    pub fn meetTerminators(a: NodeInfo, b: NodeInfo) NodeInfo {
        return @fromBackingInt(@min(@backingInt(a), @backingInt(b)));
    }

    pub fn isTerminator(self: NodeInfo) bool {
        return self == .terminator or self == .@"return";
    }
};

fn getDeclarationKind(self: Self, decl: DeclarationInfo) []const u8 {
    switch (self.ast.nodeKind(decl)) {
        .var_decl => {
            const mutability_token = self.tokenKindByNodeIndex(decl);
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

fn reportRedeclaration(self: *Self, entry_index: usize, name_token: lex.Token.Index, prev: DeclarationInfo) !void {
    const name = self.source.tokenLiteral(self.tokens.get(name_token));
    const prev_kind = self.getDeclarationKind(prev);
    const defined_in_current_scope = entry_index >= self.scope_tops.last() orelse 0;

    if (defined_in_current_scope) {
        try self.errors.addMessage(
            self.source.spanByToken(self.tokens.get(name_token)),
            "redeclaration of {s} `{s}` in the same scope",
            .{ prev_kind, name },
        );
    } else {
        try self.errors.addMessage(
            self.source.spanByToken(self.tokens.get(name_token)),
            "declaration of `{s}` shadows {s} from outer scope",
            .{ name, prev_kind },
        );
    }

    try self.errors.addMessage(self.spanByNode(prev), "previously declared here", .{});
    try self.errors.finishReport();
}

const Unification = enum { trivial, a_to_b, b_to_a };
fn unifyTypes(a: Ast.Type, b: Ast.Type) ?struct { Ast.Type, Unification } {
    return if (a == .invalid or b == .invalid)
        .{ .invalid, .trivial }
    else if (a.compare(b)) |cmp_res|
        switch (cmp_res) {
            .eq => .{ a, .trivial },
            .lt => .{ b, .a_to_b },
            .gt => .{ a, .b_to_a },
        }
    else
        null;
}

fn reportNarrowing(self: *Self, span: Source.Span, from: Ast.Type, to: Ast.Type) !void {
    return self.errors.reportSingleMessage(
        span,
        "value of type {s} cannot be implicitly narrowed to type {s}",
        .{ from.toString(), to.toString() },
    );
}

fn reportTypeMismatch(
    self: *Self,
    comptime of: []const u8,
    span: Source.Span,
    expected: Ast.Type,
    actual: Ast.Type,
    expected_type_definition: ?Ast.Node.Index,
) ErrorBundle.ReportError!void {
    try self.errors.addMessage(
        span,
        "{s} type mismatch: expected '{s}', but got '{s}'",
        .{ of, expected.toString(), actual.toString() },
    );
    if (expected_type_definition) |def| {
        try self.errors.addMessage(self.spanByNode(def), "declared as '{s}' here", .{expected.toString()});
    }
    try self.errors.finishReport();
}

fn insertImplicitCast(self: *Self, of: Ast.Node.Index, to: Ast.Type) !void {
    const new_idx: Ast.Node.Index = .fromU32(self.ast.nodeCount());
    try self.ast.nodes.append(self.gpa, self.ast.node(of));

    self.ast.nodePtr(of).* = .{
        .kind = .cast_implicit,
        .ty = to,
        .token = undefined,
        .data = .{ .node = new_idx },
    };
}

fn findType(self: Self, node: Ast.Node.Index) ErrorBundle.ReportError!Ast.Type {
    switch (self.ast.nodeKind(node)) {
        .name_ref => {
            const name_token_index = self.ast.nodeToken(node);
            const name_token = self.tokens.get(name_token_index);
            const name = self.source.tokenLiteral(name_token);
            if (self.declared_types.get(name)) |ty| {
                return ty;
            } else {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node),
                    "reference to undefined type '{s}'",
                    .{name},
                );
                return .invalid;
            }
        },
        .recovery => return .invalid,
        else => unreachable,
    }
}

fn visitNode(self: *Self, node_index: Ast.Node.Index) ErrorBundle.ReportError!NodeInfo {
    switch (self.ast.nodeKind(node_index)) {
        .recovery => return .assignable,
        .cast_implicit => unreachable, // nodes should not be visited twice
        .root => {
            const body: []const Ast.Node.Index =
                @ptrCast(self.ast.extractExtras(self.ast.nodeData(node_index).extra_range));

            for (body) |func| {
                switch (self.ast.nodeKind(func)) {
                    .fn_proto => {
                        _ = try self.visitNode(func);
                    },
                    .fn_decl => {
                        const proto = self.ast.nodeData(func).node_and_node.@"0";
                        _ = try self.visitNode(proto);
                        self.ast.nodeTypePtr(func).* = self.ast.nodeType(proto);
                    },
                    .recovery => {},
                    else => unreachable,
                }
            }

            for (body) |func| {
                if (self.ast.nodeKind(func) != .fn_decl) {
                    continue;
                }
                _ = try self.visitNode(func);
            }

            const seen_main = self.declared_values.contains("main");
            if (!seen_main) {
                try self.errors.addMessage(self.spanByNode(.root), "no 'main' function in the file", .{});
            }

            return .none;
        },
        .fn_param => {
            self.ast.nodeTypePtr(node_index).* = try self.findType(self.ast.nodeData(node_index).node);
            return .none;
        },
        .fn_proto => {
            const info = Ast.info.fnProto(self.ast, self.tokens, node_index);
            const name = self.source.tokenLiteral(self.tokens.get(info.name_token));

            const gop_res = try self.declared_values.getOrPut(self.gpa, name);
            if (gop_res.found_existing) {
                try self.reportRedeclaration(gop_res.index, info.name_token, gop_res.value_ptr.*);
            } else {
                gop_res.value_ptr.* = node_index;
            }

            for (info.params) |param_index| {
                _ = try self.visitNode(param_index);
            }

            self.ast.nodeTypePtr(node_index).* = try self.findType(info.ret_type);

            return .none;
        },
        .fn_decl => {
            const proto, const body = self.ast.nodeData(node_index).node_and_node;

            self.cur_fn_proto = proto;
            defer self.cur_fn_proto = null;

            const ret_type = self.ast.nodeType(node_index);

            try self.enterScope();
            defer self.leaveScope();

            const params = Ast.info.fnProto(self.ast, self.tokens, proto).params;
            for (params) |param| {
                const name_token_idx = self.ast.nodeToken(param);
                const name_token = self.tokens.get(name_token_idx);
                const name = self.source.tokenLiteral(name_token);
                const gop_res = try self.declared_values.getOrPut(self.gpa, name);
                if (gop_res.found_existing) {
                    try self.reportRedeclaration(gop_res.index, name_token_idx, gop_res.value_ptr.*);
                } else {
                    gop_res.value_ptr.* = param;
                }
            }

            const body_info = try self.visitNode(body);
            if (ret_type != .void and body_info != .@"return") {
                try self.errors.reportSingleMessage(
                    self.spanByNode(body),
                    "function with non-void return type implicitly returns",
                    .{},
                );
            }

            return .none;
        },
        .block => {
            const body: []const Ast.Node.Index = @ptrCast(self.ast.extractExtras(self.ast.nodeData(node_index).extra_range));

            try self.enterScope();
            defer self.leaveScope();

            var terminator_body_index_opt: ?usize = null;
            var terminator_info: NodeInfo = .none;
            for (body, 0..) |child_node_index, i| {
                const info = try self.visitNode(child_node_index);
                if (terminator_body_index_opt == null and info.isTerminator()) {
                    terminator_body_index_opt = i;
                    terminator_info = info;
                }
            }

            if (terminator_body_index_opt) |terminator_body_index| {
                const tail = body[terminator_body_index + 1 ..];
                if (tail.len != 0) {
                    const terminator_index: Ast.Node.Index = body[terminator_body_index];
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

            return if (terminator_body_index_opt != null) terminator_info else .none;
        },
        .if_full, .if_simple => {
            const info = Ast.info.ifAny(self.ast, node_index);

            _ = try self.visitNode(info.cond);

            const cond_ty = self.ast.nodeType(info.cond);
            if (cond_ty != .bool and cond_ty != .invalid) {
                try self.reportTypeMismatch("condition", self.spanByNode(info.cond), .bool, cond_ty, null);
            }

            try self.enterScope();
            const then_info = then: {
                defer self.leaveScope(); // to be safe if `visitNode` returns an error
                break :then try self.visitNode(info.then_node);
            };

            if (info.else_node.toIndex()) |else_node| {
                try self.enterScope();
                defer self.leaveScope();

                const else_info = try self.visitNode(else_node);

                return NodeInfo.meetTerminators(then_info, else_info);
            } else {
                return .none;
            }
        },
        .@"while" => {
            const cond, const body = self.ast.nodeData(node_index).node_and_node;
            _ = try self.visitNode(cond);

            const cond_ty = self.ast.nodeType(cond);
            if (cond_ty != .bool and cond_ty != .invalid) {
                try self.reportTypeMismatch("condition", self.spanByNode(cond), .bool, cond_ty, null);
            }

            self.inside_loop = true;
            defer self.inside_loop = false;

            try self.enterScope();
            defer self.leaveScope();

            const body_info = try self.visitNode(body);
            if (body_info == .terminator) {
                return body_info;
            }

            return .none;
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
            const info = Ast.info.varDecl(self.ast, node_index);
            const name = self.source.tokenLiteral(self.tokens.get(info.name_token));

            const gop_res = try self.declared_values.getOrPut(self.gpa, name);
            if (gop_res.found_existing) {
                try self.reportRedeclaration(gop_res.index, info.name_token, gop_res.value_ptr.*);
            } else {
                gop_res.value_ptr.* = node_index;
            }

            _ = try self.visitNode(info.init_expr);
            const init_expr_ty = self.ast.nodeType(info.init_expr);

            const res_ty = if (info.ty.toIndex()) |ty_node| with_type: {
                const declared_type = try self.findType(ty_node);
                if (unifyTypes(init_expr_ty, declared_type)) |unify_res| {
                    switch (unify_res.@"1") {
                        .trivial => break :with_type declared_type,
                        .a_to_b => {
                            try self.insertImplicitCast(info.init_expr, declared_type);
                            break :with_type declared_type;
                        },
                        .b_to_a => {
                            try self.reportNarrowing(self.spanByNode(info.init_expr), init_expr_ty, declared_type);
                            break :with_type .invalid;
                        },
                    }
                } else {
                    try self.reportTypeMismatch(
                        "initializer",
                        self.spanByNode(info.init_expr),
                        declared_type,
                        init_expr_ty,
                        ty_node,
                    );
                    break :with_type .invalid;
                }
            } else init_expr_ty;

            if (res_ty != .void) {
                self.ast.nodeTypePtr(node_index).* = res_ty;
            } else {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "type '{s}' is not allowed for variables",
                    .{Ast.Type.void.toString()},
                );
                self.ast.nodeTypePtr(node_index).* = .invalid;
            }

            return .none;
        },
        .name_ref => {
            const name_token = self.tokens.get(self.ast.nodeToken(node_index));
            const name = self.source.tokenLiteral(name_token);

            const ty_ptr = self.ast.nodeTypePtr(node_index);

            const decl_opt = self.declared_values.get(name);
            if (decl_opt) |decl| {
                ty_ptr.* = self.ast.nodeType(decl);
                switch (self.ast.nodeKind(decl)) {
                    .var_decl => {
                        const mutability_token = self.tokenKindByNodeIndex(decl);
                        const is_mutable = mutability_token == .kw_var;

                        if (is_mutable) {
                            return .assignable;
                        }
                        return .valid_lvalue_but_constant;
                    },
                    .fn_param => return .assignable,
                    else => unreachable,
                }
            } else {
                try self.errors.reportSingleMessage(
                    self.source.spanByToken(name_token),
                    "reference to undefined name '{s}'",
                    .{name},
                );
                ty_ptr.* = .invalid;
                return .assignable;
            }
        },
        .call => {
            const call_info = Ast.info.call(self.ast, node_index);

            const callee_ref = self.ast.node(call_info.callee);
            const callee_opt: ?Ast.Node.Index, const callee_info_opt: ?Ast.info.FnProto =
                if (callee_ref.kind != .name_ref)
                    .{ null, null }
                else name_ref: {
                    const name_token = self.tokens.get(callee_ref.token);
                    const name = self.source.tokenLiteral(name_token);

                    const decl = self.declared_values.get(name) orelse {
                        try self.errors.reportSingleMessage(
                            self.source.spanByToken(name_token),
                            "reference to undefined name '{s}'",
                            .{name},
                        );
                        break :name_ref .{ null, null };
                    };

                    if (self.ast.nodeKind(decl) == .fn_proto) {
                        break :name_ref .{ decl, Ast.info.fnProto(self.ast, self.tokens, decl) };
                    } else {
                        try self.errors.reportSingleMessage(
                            self.spanByNode(call_info.callee),
                            "expression is not callable",
                            .{},
                        );
                        break :name_ref .{ null, null };
                    }
                };

            if (callee_info_opt) |callee_info| {
                self.ast.nodeTypePtr(node_index).* = self.ast.nodeType(callee_opt.?);

                if (callee_info.params.len != call_info.args.len) {
                    try self.errors.addMessage(
                        self.spanByNode(node_index),
                        "invalid argument count: expected {d}, but got {d}",
                        .{ callee_info.params.len, call_info.args.len },
                    );
                    try self.errors.addMessage(
                        self.spanByNode(callee_opt.?),
                        "function defined here",
                        .{},
                    );
                    try self.errors.finishReport();
                }

                for (call_info.args, 0..) |arg, i| {
                    _ = try self.visitNode(arg);

                    if (i >= callee_info.params.len) {
                        continue;
                    }

                    const arg_ty = self.ast.nodeType(arg);
                    const param_ty = self.ast.nodeType(callee_info.params[i]);

                    if (unifyTypes(arg_ty, param_ty)) |unify_res| {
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
            } else {
                for (call_info.args) |arg| {
                    _ = try self.visitNode(arg);
                }
            }

            return .none;
        },
        .cast_explicit => {
            const cast_to, const child = self.ast.nodeData(node_index).node_and_node;

            const res_ty = try self.findType(cast_to);

            _ = try self.visitNode(child);
            const child_ty = self.ast.nodeType(child);

            const cast_allowed =
                child_ty == .invalid or res_ty == .invalid or
                (child_ty == res_ty) or
                (child_ty.isInt() and res_ty.isInt()) or
                (child_ty == .bool and res_ty.isInt());

            if (!cast_allowed) {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "cast from '{s}' to '{s}' is not allowed",
                    .{ child_ty.toString(), res_ty.toString() },
                );
            }
            self.ast.nodeTypePtr(node_index).* = if (cast_allowed) res_ty else .invalid;

            return .none;
        },
        .literal => {
            const token = self.tokens.get(self.ast.nodeToken(node_index));
            switch (token.kind) {
                .kw_true, .kw_false => {
                    self.ast.nodeTypePtr(node_index).* = .bool;
                },
                .number => {
                    const value = std.fmt.parseUnsigned(u64, self.source.tokenLiteral(token), 10) catch
                        std.math.maxInt(u64); // greater than both |minInt(i64)| and maxInt(i64)

                    const ty: Ast.Type = if (value <= std.math.maxInt(i8))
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
                    var iter = lex.StringLiteralIterator{ .offset = self.tokenOffsetByNodeIndex(node_index) };

                    while (true) {
                        if (iter.next(self.source.text)) |c| {
                            if (c == null) {
                                break;
                            }
                        } else |err| switch (err) {
                            error.UnknownEscapeSequence => {
                                try self.errors.reportSingleMessage(
                                    .{ .begin = iter.offset - 1, .len = 2 },
                                    "unknown escape sequence '{s}'",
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

            return .none;
        },
        .@"return" => {
            const ret_expr_idx_opt = self.ast.nodeData(node_index).opt_node.toIndex();

            const ret_expr_ty = if (ret_expr_idx_opt) |ret_expr_idx| value: {
                _ = try self.visitNode(ret_expr_idx);
                break :value self.ast.nodeType(ret_expr_idx);
            } else .void;

            const cur_ret_type = self.ast.nodeType(self.cur_fn_proto.?);

            if (unifyTypes(ret_expr_ty, cur_ret_type)) |unify_res| {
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
            _ = try self.visitNode(child_idx);
            const child_ty = self.ast.nodeType(child_idx);

            const op = self.tokenKindByNodeIndex(node_index);

            const res_ty: Ast.Type = switch (op) {
                .minus => if (child_ty.isInt() or child_ty == .invalid) child_ty else .invalid,
                .bang => if (child_ty == .bool) .bool else .invalid,
                else => unreachable,
            };

            self.ast.nodeTypePtr(node_index).* = res_ty;

            if (child_ty != .invalid and res_ty == .invalid) {
                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "operator '{s}' not allowed on '{s}'",
                    .{ op.toString(), child_ty.toString() },
                );
            }

            return .none;
        },
        .binary => {
            const lhs, const rhs = self.ast.nodeData(node_index).node_and_node;
            _ = try self.visitNode(lhs);
            _ = try self.visitNode(rhs);

            const op = self.tokenKindByNodeIndex(node_index);

            const lhs_ty = self.ast.nodeType(lhs);
            const rhs_ty = self.ast.nodeType(rhs);
            if (unifyTypes(lhs_ty, rhs_ty)) |unify_res| {
                const common, const unification = unify_res;
                switch (unification) {
                    .trivial => {},
                    .a_to_b => try self.insertImplicitCast(lhs, common),
                    .b_to_a => try self.insertImplicitCast(rhs, common),
                }

                var res_ty: Ast.Type = .invalid;
                var op_allowed = false;
                switch (op) {
                    .plus, .minus, .asterisk, .slash => if (common.isInt()) {
                        res_ty = common;
                        op_allowed = true;
                    },
                    .logical_or, .logical_and => {
                        res_ty = .bool;
                        op_allowed = (common == .bool);
                    },
                    .eq, .ne => {
                        res_ty = .bool;
                        op_allowed = (common == .bool or common.isInt() or common == .string);
                    },
                    .lt, .gt, .le, .ge => {
                        res_ty = .bool;
                        op_allowed = common.isInt();
                    },
                    else => unreachable,
                }
                self.ast.nodeTypePtr(node_index).* = res_ty;

                if (!op_allowed) {
                    try self.errors.reportSingleMessage(
                        self.spanByNode(node_index),
                        "operator '{s}' not allowed on '{s}'",
                        .{ op.toString(), common.toString() },
                    );
                }
            } else {
                self.ast.nodeTypePtr(node_index).* = .invalid;

                try self.errors.reportSingleMessage(
                    self.spanByNode(node_index),
                    "operand types mismatch: lhs is '{s}', rhs is '{s}'",
                    .{ lhs_ty.toString(), rhs_ty.toString() },
                );
            }

            return .none;
        },
        .assign => {
            const dest_index, const source_index = self.ast.nodeData(node_index).node_and_node;

            const dest_info = try self.visitNode(dest_index);
            _ = try self.visitNode(source_index);

            const dest_ty = self.ast.nodeType(dest_index);
            const source_ty = self.ast.nodeType(source_index);

            // check types
            if (dest_info == .assignable or dest_info == .valid_lvalue_but_constant) {
                if (unifyTypes(source_ty, dest_ty)) |unify_res| {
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
                .assignable => {}, // explicitly do nothing
                .valid_lvalue_but_constant => {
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
                else => try self.errors.reportSingleMessage(
                    self.spanByNode(dest_index),
                    "expression is not assignable",
                    .{},
                ),
            }

            return .none;
        },
    }
}

fn tokenKindByNodeIndex(self: Self, node_index: Ast.Node.Index) lex.Token.Kind {
    return self.tokens.items(.kind)[self.ast.nodeToken(node_index)];
}

fn tokenOffsetByNodeIndex(self: Self, node_index: Ast.Node.Index) u32 {
    return self.tokens.items(.offset)[self.ast.nodeToken(node_index)];
}

fn spanByNode(self: Self, node_index: Ast.Node.Index) Source.Span {
    return switch (self.ast.nodeKind(node_index)) {
        .root => .{ .begin = 0, .len = 0 },
        .cast_implicit => self.spanByNode(self.ast.nodeData(node_index).node),
        .fn_proto => fn_proto: {
            const first_token = self.tokens.get(self.ast.nodeToken(node_index));

            const info = Ast.info.fnProto(self.ast, self.tokens, node_index);

            const supposed_last_token_idx = if (info.params.len > 0)
                self.ast.nodeToken(info.params[info.params.len - 1])
            else
                info.name_token + 2;

            const last_token = self.tokens.get(@min(supposed_last_token_idx, self.tokens.len - 1));
            break :fn_proto self.source.spanByTokens(first_token, last_token);
        },
        .fn_decl => .fromRange(
            self.tokenOffsetByNodeIndex(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end(),
        ),
        .var_decl => .fromRange(
            self.tokenOffsetByNodeIndex(node_index),
            self.spanByNode(self.ast.nodeData(node_index).opt_node_and_node.@"1").end(),
        ),
        .block => block_span: {
            const opening = self.tokenOffsetByNodeIndex(node_index);

            const data = self.ast.nodeData(node_index).extra_range;
            const body: []const Ast.Node.Index = @ptrCast(self.ast.extractExtras(data));
            const last_stmt_end = if (body.len == 0)
                opening
            else
                self.spanByNode(body[body.len - 1]).end();

            const end = (std.mem.findScalarPos(u8, self.source.text, last_stmt_end, '}') orelse last_stmt_end) + 1;

            break :block_span .fromRange(opening, @intCast(end));
        },
        .recovery,
        .name_ref,
        .literal,
        .@"continue",
        .@"break",
        => self.source.spanByToken(self.tokens.get(self.ast.nodeToken(node_index))),
        .@"return" => if (self.ast.nodeData(node_index).opt_node.toIndex()) |child|
            .fromRange(self.tokenOffsetByNodeIndex(node_index), self.spanByNode(child).end())
        else
            self.source.spanByToken(self.tokens.get(self.ast.nodeToken(node_index))),
        .fn_param,
        .unary,
        => .fromRange(
            self.tokenOffsetByNodeIndex(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node).end(),
        ),
        .@"while" => .fromRange(
            self.tokenOffsetByNodeIndex(node_index),
            self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end(),
        ),
        .if_full, .if_simple => if_span: {
            const info = Ast.info.ifAny(self.ast, node_index);
            const last_child = info.else_node.toIndex() orelse info.then_node;
            break :if_span .fromRange(
                self.tokenOffsetByNodeIndex(node_index),
                self.spanByNode(last_child).end(),
            );
        },
        .cast_explicit => cast_span: {
            const last_expr_end = self.spanByNode(self.ast.nodeData(node_index).node_and_node.@"1").end();
            const end = (std.mem.findScalarPos(u8, self.source.text, last_expr_end, ')') orelse last_expr_end) + 1;

            break :cast_span .fromRange(self.tokenOffsetByNodeIndex(node_index), @intCast(end));
        },
        .binary, .assign => binary_span: {
            const lhs, const rhs = self.ast.nodeData(node_index).node_and_node;
            break :binary_span .fromRange(self.spanByNode(lhs).begin, self.spanByNode(rhs).end());
        },
        .call => call: {
            const info = Ast.info.call(self.ast, node_index);

            const opening = self.tokenOffsetByNodeIndex(node_index);
            const last_expr_end = if (info.args.len == 0)
                opening
            else
                self.spanByNode(info.args[info.args.len - 1]).end();

            const end = (std.mem.findScalarPos(u8, self.source.text, last_expr_end, ')') orelse last_expr_end) + 1;

            break :call .fromRange(self.spanByNode(info.callee).begin, @intCast(end));
        },
    };
}
