const std = @import("std");

// General parser conventions:
//
// Errors are passed internally using Zig's error handling mechanism
// No parse error escapes parser by language error handling mechanism, only by reporting it to `ErrorBundle`
// Errors are reported by the creating side
//
// `parse*` methods return null if parsing failed and no tokens were consumed and error if parsing failed and at least a token was consumed
// `expect*` methods return error if parsing failed, token consumption does not matter

const Parser = @This();

const lex = @import("lex.zig");
const Ast = @import("Ast.zig");
const Source = @import("Source.zig");
const ErrorBundle = @import("ErrorBundle.zig");

const Token = lex.Token;
const Node = Ast.Node;

const Error = error{ParseError};
pub const NonParseError = ErrorBundle.ReportError;

gpa: std.mem.Allocator,
source: Source,
errors: *ErrorBundle,

token_index: Token.Index,
tokens: lex.TokenList.Slice,

ast: Ast,

/// Scratch buffer for building extras
///
/// Example: while parsing a block, we enter another block
/// Their extras ranges must not overlap, so we build the new extras in the scratch,
/// then copy it to extras, and only after the outer block ends, we add its contents into the extras
scratch: std.ArrayList(u32),

pub fn init(gpa: std.mem.Allocator, source: Source, tokens: lex.TokenList.Slice, errors: *ErrorBundle) Parser {
    return .{
        .gpa = gpa,
        .source = source,
        .errors = errors,
        .token_index = 0,
        .tokens = tokens,
        .ast = .empty,
        .scratch = .empty,
    };
}

pub fn deinit(self: *Parser) void {
    defer self.* = undefined;
    self.scratch.deinit(self.gpa);
}

pub fn run(self: *Parser) NonParseError!Ast {
    std.debug.assert(self.tokens.len > 0);

    _ = try self.addNode(.{ .kind = .root, .token = 0 });

    while (self.tokenKind(self.token_index) != .eof) {
        const top_level_decl_opt = try self.parseTopLevelDecl();

        if (top_level_decl_opt) |decl| {
            try self.scratch.append(self.gpa, decl.toU32());
        } else {
            try self.reportUnexpected(self.tokenKind(self.token_index), .{"a declaration"});
            try self.scratch.append(self.gpa, (try self.addRecoveryNode()).toU32());
            _ = self.nextToken();
            continue;
        }
    }

    self.ast.nodes.items[Node.Index.root.toU32()].data = .{ .extra_range = .{
        .begin = .fromU32(@intCast(self.ast.extras.items.len)),
        .len = @intCast(self.scratch.items.len),
    } };
    try self.ast.extras.appendSlice(self.gpa, @ptrCast(self.scratch.items));

    return self.ast;
}

fn addNode(self: *Parser, node: Node) !Node.Index {
    const result: u32 = @intCast(self.ast.nodes.items.len);
    try self.ast.nodes.append(self.gpa, node);
    return .fromU32(result);
}

fn addRecoveryNode(self: *Parser) !Node.Index {
    return self.addNode(.{ .kind = .recovery, .token = self.token_index, .ty = .invalid });
}

fn tokenKind(self: Parser, index: Token.Index) Token.Kind {
    return self.tokens.items(.kind)[index];
}

/// Eat a token if its `kind` is present in `kinds`. Returns index of the eaten token
fn eatTokenAny(self: *Parser, comptime kinds: []const Token.Kind) ?Token.Index {
    if (std.mem.findScalar(Token.Kind, kinds, self.tokenKind(self.token_index)) != null) {
        return self.nextToken();
    }
    return null;
}

/// Eat a token if its `kind` matches the given one. Returns index of the eaten token
fn eatToken(self: *Parser, comptime kind: Token.Kind) ?Token.Index {
    if (self.tokenKind(self.token_index) == kind) {
        return self.nextToken();
    }

    return null;
}

/// Advance current token index. Returns index of the next token
fn nextToken(self: *Parser) Token.Index {
    defer self.token_index += 1;
    return self.token_index;
}

/// Format a list of *things* into a readable "A, B, C, D or E". Accepts `Token.Kind`s or strings of any kind
inline fn formatExpectedList(comptime list: anytype) []const u8 {
    var result: []const u8 = "";

    const info = @typeInfo(@TypeOf(list)).@"struct";
    const fields = info.field_names.len;

    for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        const value = @field(list, field_name);

        if (i > 0 and i + 2 < fields.len) {
            result = result ++ ", ";
        } else if (i > 0 and i + 1 < fields.len) {
            result = result ++ " or ";
        }

        result = result ++
            if (field_type == Token.Kind)
                value.toString()
            else switch (@typeInfo(field_type)) {
                .pointer => |field_info| switch (field_info.size) {
                    .one, .slice => @as([]const u8, value),
                    .many, .c => @as([:0]const u8, std.mem.span(value)),
                },
                .array => @as([]const u8, &value),
                else => @compileError("only `Token.Kind` and strings are supported for \"expected\" formatting"),
            };
    }

    return result;
}

fn report(self: *Parser, comptime fmt: []const u8, args: anytype) NonParseError!void {
    const cur_token = self.tokens.get(self.token_index);
    try self.errors.reportSingleMessage(self.source.spanByToken(cur_token), fmt, args);
}

fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) (Parser.Error || NonParseError) {
    try self.report(fmt, args);
    return Error.ParseError;
}

fn reportUnexpected(self: *Parser, actual: Token.Kind, comptime expected: anytype) NonParseError!void {
    switch (actual) {
        .err_invalid_character,
        .err_number_has_leading_zero,
        .err_unterminated_multiline_comment,
        .err_unterminated_string_literal,
        => try self.report("{s}", .{actual.toString()}),
        else => try self.report(
            "expected {s}, but got {s}",
            .{ comptime formatExpectedList(expected), actual.toString() },
        ),
    }
}

fn failWithUnexpected(self: *Parser, actual: Token.Kind, comptime expected: anytype) (Parser.Error || NonParseError) {
    try self.reportUnexpected(actual, expected);
    return Error.ParseError;
}

fn expectToken(self: *Parser, comptime kind: Token.Kind) !Token.Index {
    if (self.tokenKind(self.token_index) != kind) {
        return self.failWithUnexpected(self.tokenKind(self.token_index), .{kind});
    }

    return self.nextToken();
}

/// Skip tokens until one with `kind` is seen, then also eat it
fn skipUntilInclusive(self: *Parser, comptime kind: Token.Kind) void {
    if (self.skipUntil(kind)) {
        _ = self.nextToken();
    }
}

/// Skip tokens until one with `kind` is seen.
/// Returns `true` iff the token was found before end of file
fn skipUntil(self: *Parser, comptime kind: Token.Kind) bool {
    if (std.mem.findScalarPos(
        Token.Kind,
        self.tokens.items(.kind),
        self.token_index,
        kind,
    )) |index| {
        self.token_index = @intCast(index);
        return true;
    } else {
        self.token_index = @intCast(self.tokens.len - 1);
        return false;
    }
}

/// Skip tokens until one with `kind` present in `kinds` is seen, then also eat it
fn skipUntilAnyInclusive(self: *Parser, comptime kinds: []const Token.Kind) void {
    const skipped_until = self.skipUntilAny(kinds);
    if (std.mem.findScalar(Token.Kind, kinds, skipped_until) != null) {
        _ = self.nextToken();
    }
}

/// Skip tokens until one with `kind` present in `kinds` is seen.
/// Returns a kind from `kinds` if an expected token was found, `eof` otherwise
fn skipUntilAny(self: *Parser, comptime kinds: []const Token.Kind) Token.Kind {
    if (std.mem.findAnyPos(
        Token.Kind,
        self.tokens.items(.kind),
        self.token_index,
        kinds,
    )) |index| {
        self.token_index = @intCast(index);
        return self.tokenKind(self.token_index);
    } else {
        self.token_index = @intCast(self.tokens.len - 1);
        std.debug.assert(self.tokenKind(self.token_index) == .eof);
        return .eof;
    }
}

/// Parse a top-level declaration (`def ...` or `extern def ...`, `struct ...`)
/// Recovers from errors
fn parseTopLevelDecl(self: *Parser) NonParseError!?Node.Index {
    const struct_decl_opt = self.parseStructDecl() catch |err| switch (err) {
        error.ParseError => {
            defer self.skipUntilAnyInclusive(&.{ .semi, .rparen, .rbrace, .kw_def, .kw_extern });
            return try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    if (struct_decl_opt) |struct_decl| {
        return struct_decl;
    }

    const extern_token_opt = self.eatToken(.kw_extern);
    const proto = self.parseFnProto() catch |err| switch (err) {
        error.ParseError => {
            defer self.skipUntilAnyInclusive(&.{ .semi, .rparen, .rbrace, .kw_def, .kw_extern });
            return try self.addRecoveryNode();
        },
        else => |e| return e,
    } orelse {
        if (extern_token_opt == null)
            try self.reportUnexpected(self.tokenKind(self.token_index), .{"function signature"});
        return null;
    };

    if (extern_token_opt) |extern_token| {
        // TODO: additional error and recovery path if '{' is found here?
        _ = self.expectToken(.semi) catch {};

        self.ast.nodes.items[proto.toU32()].token = extern_token;
        return proto;
    } else {
        const body = try self.parseBlock() orelse no_body: {
            try self.reportUnexpected(self.tokenKind(self.token_index), .{"function body"});
            break :no_body try self.addRecoveryNode();
        };

        const def_token = self.ast.nodes.items[proto.toU32()].token;
        return try self.addNode(.{
            .kind = .fn_decl,
            .token = def_token,
            .data = .{ .node_and_node = .{ proto, body } },
        });
    }
}

fn parseFnProto(self: *Parser) !?Node.Index {
    const def_token = self.eatToken(.kw_def) orelse return null;
    _ = try self.expectToken(.ident);
    const lparen_token = try self.expectToken(.lparen);

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    var first = true;
    while (true) : (first = false) {
        switch (self.tokenKind(self.token_index)) {
            .rparen => {
                _ = self.nextToken();
                break;
            },
            .eof => {
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(self.token_index)),
                    "unclosed parameter list",
                    .{},
                );
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(lparen_token)),
                    "opened here",
                    .{},
                );
                try self.errors.finishReport();
                break;
            },
            else => if (!first) {
                _ = self.expectToken(.comma) catch {};
            },
        }

        const param_name = self.expectToken(.ident) catch continue;

        const param_type = ty: {
            _ = self.expectToken(.colon) catch {
                defer _ = self.skipUntilAny(&.{ .comma, .rparen });
                break :ty try self.addRecoveryNode();
            };

            break :ty self.expectType() catch |err| switch (err) {
                error.ParseError => recovery: {
                    defer _ = self.skipUntilAny(&.{ .comma, .rparen });
                    break :recovery try self.addRecoveryNode();
                },
                else => |e| return e,
            };
        };

        const param = try self.addNode(.{
            .kind = .fn_param,
            .token = param_name,
            .data = .{ .node = param_type },
        });
        try self.scratch.append(self.gpa, param.toU32());
    }

    _ = self.expectToken(.colon) catch {}; // for error message only
    const ret_type = try self.expectType();

    const n_params: u32 = @intCast(self.scratch.items.len - scratch_top);
    const data: Ast.ExtraRange = .{
        .begin = .fromU32(@intCast(self.ast.extras.items.len)),
        .len = n_params + 1, // `+ 1` to account for return type
    };

    try self.ast.extras.append(self.gpa, ret_type.toU32());
    try self.ast.extras.appendSlice(self.gpa, @ptrCast(self.scratch.items[scratch_top..]));
    return try self.addNode(.{
        .kind = .fn_proto,
        .token = def_token,
        .data = .{ .extra_range = data },
    });
}

fn parseStructDecl(self: *Parser) !?Node.Index {
    _ = self.eatToken(.kw_struct) orelse return null;

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    const name_token = try self.expectToken(.ident);
    const lbrace_token = try self.expectToken(.lbrace);

    while (true) {
        switch (self.tokenKind(self.token_index)) {
            .rbrace => {
                _ = self.nextToken();
                break;
            },
            .eof => {
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(self.token_index)),
                    "unclosed struct declaration",
                    .{},
                );
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(lbrace_token)),
                    "opened here",
                    .{},
                );
                try self.errors.finishReport();
                break;
            },
            else => {},
        }

        const field_name = self.expectToken(.ident) catch continue;

        const field_type = ty: {
            _ = self.expectToken(.colon) catch {
                defer _ = self.skipUntilAny(&.{ .semi, .rbrace });
                break :ty try self.addRecoveryNode();
            };

            break :ty self.expectType() catch |err| switch (err) {
                error.ParseError => recovery: {
                    defer _ = self.skipUntilAny(&.{ .semi, .rbrace });
                    break :recovery try self.addRecoveryNode();
                },
                else => |e| return e,
            };
        };

        _ = self.expectToken(.semi) catch self.nextToken();

        const field = try self.addNode(.{
            .kind = .field_decl,
            .token = field_name,
            .data = .{ .node = field_type },
        });
        try self.scratch.append(self.gpa, field.toU32());
    }

    const n_fields: u32 = @intCast(self.scratch.items.len - scratch_top);
    const data: Ast.ExtraRange = .{
        .begin = .fromU32(@intCast(self.ast.extras.items.len)),
        .len = n_fields,
    };

    try self.ast.extras.appendSlice(self.gpa, @ptrCast(self.scratch.items[scratch_top..]));
    return try self.addNode(.{
        .kind = .struct_decl,
        .token = name_token,
        .data = .{ .extra_range = data },
    });
}

fn expectStatement(self: *Parser) !Node.Index {
    return try self.parseStatement() orelse
        self.failWithUnexpected(
            self.tokenKind(self.token_index),
            .{"a statement"},
        );
}

/// Eats semicolons for statements expecting one. Recovers from errors
fn parseStatement(self: *Parser) NonParseError!?Node.Index {
    return try self.parseStatementWithoutSemicolon() orelse
        self.parseStatementWithSemicolon() catch |err| switch (err) {
        error.ParseError => {
            defer self.skipUntilInclusive(.semi);
            return try self.addRecoveryNode();
        },
        else => |e| return e,
    };
}

/// Parse a subclass of statements that expect a semicolon
fn parseStatementWithSemicolon(self: *Parser) !?Node.Index {
    const stmt = try self.parseSingleTokenNode(.kw_continue, .@"continue") orelse
        try self.parseSingleTokenNode(.kw_break, .@"break") orelse
        try self.parseVarDecl() orelse
        try self.parseReturn() orelse
        try self.parseAssignmentOrExpr();

    _ = try self.expectToken(.semi);
    return stmt;
}

/// Parse a subclas of statements that do not expect a semicolon. Recovers from errors
fn parseStatementWithoutSemicolon(self: *Parser) NonParseError!?Node.Index {
    return try self.parseBlock() orelse
        try self.parseIf() orelse
        try self.parseWhile();
}

/// Parse a node represented by a token of kind `token_kind`
fn parseSingleTokenNode(
    self: *Parser,
    comptime token_kind: Token.Kind,
    comptime node_kind: Node.Kind,
) NonParseError!?Node.Index {
    return if (self.eatToken(token_kind)) |token_index|
        try self.addNode(.{ .kind = node_kind, .token = token_index })
    else
        null;
}

/// Parse a node represented by a token of kind present in `tokens_kinds`
fn parseSingleTokenNodeAny(
    self: *Parser,
    comptime token_kinds: []const Token.Kind,
    comptime node_kind: Node.Kind,
) NonParseError!?Node.Index {
    return if (self.eatTokenAny(token_kinds)) |token_index|
        try self.addNode(.{ .kind = node_kind, .token = token_index })
    else
        null;
}

/// Recovers from errors
fn parseVarDecl(self: *Parser) NonParseError!?Node.Index {
    const var_token = self.eatTokenAny(&.{ .kw_val, .kw_var }) orelse return null;

    _ = self.expectToken(.ident) catch try self.addRecoveryNode();

    const ty: ?Node.Index = if (self.eatToken(.colon) == null)
        null
    else
        self.expectType() catch |err| switch (err) {
            error.ParseError => recovery: {
                defer _ = self.skipUntilAny(&.{ .assign, .semi });
                break :recovery try self.addRecoveryNode();
            },
            else => |e| return e,
        };

    const init_expr = if (self.eatToken(.assign) == null)
        null
    else
        self.expectExpr() catch |err| switch (err) {
            error.ParseError => recovery: {
                defer _ = self.skipUntil(.semi);
                break :recovery try self.addRecoveryNode();
            },
            else => |e| return e,
        };

    return try self.addNode(.{
        .kind = .var_decl,
        .token = var_token,
        .data = .{ .opt_node_and_opt_node = .{ .fromIndex(ty), .fromIndex(init_expr) } },
    });
}

/// Recovers from errors
fn parseReturn(self: *Parser) NonParseError!?Node.Index {
    const ret_token = self.eatToken(.kw_return) orelse return null;

    const retval: ?Node.Index = self.parseExpr() catch |err| switch (err) {
        error.ParseError => recovery: {
            defer _ = self.skipUntil(.semi);
            break :recovery try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    return try self.addNode(.{
        .kind = .@"return",
        .token = ret_token,
        .data = .{ .opt_node = .fromIndex(retval) },
    });
}

/// Recovers from errors
fn parseBlock(self: *Parser) NonParseError!?Node.Index {
    const brace_token = self.eatToken(.lbrace) orelse return null;

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    while (true) {
        switch (self.tokenKind(self.token_index)) {
            .rbrace => {
                _ = self.nextToken();
                break;
            },
            .eof => {
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(self.token_index)),
                    "unclosed block",
                    .{},
                );
                try self.errors.addMessage(
                    self.source.spanByToken(self.tokens.get(brace_token)),
                    "opened here",
                    .{},
                );
                try self.errors.finishReport();
                break;
            },
            else => {},
        }

        const stmt = self.expectStatement() catch |err|
            if (err == error.ParseError) recovery: {
                defer if (self.skipUntilAny(&.{ .semi, .rbrace }) == .semi) {
                    _ = self.nextToken();
                };
                break :recovery try self.addRecoveryNode();
            } else return @errorCast(err);
        try self.scratch.append(self.gpa, stmt.toU32());
    }

    const data: Ast.ExtraRange = .{
        .begin = .fromU32(@intCast(self.ast.extras.items.len)),
        .len = @intCast(self.scratch.items.len - scratch_top),
    };

    try self.ast.extras.appendSlice(self.gpa, @ptrCast(self.scratch.items[scratch_top..]));
    return try self.addNode(.{
        .kind = .block,
        .token = brace_token,
        .data = .{ .extra_range = data },
    });
}

/// Parse condition of an "if" or "while" (an expression in parentheses).
/// Differs from `parseParenExpr` in error recovery, suitable for "if" and "while"
fn parseCondition(self: *Parser) NonParseError!Node.Index {
    _ = self.expectToken(.lparen) catch {
        defer switch (self.skipUntilAny(&.{ .rparen, .lbrace, .semi, .rbrace })) {
            .rparen, .semi, .rbrace => _ = self.nextToken(),
            else => {},
        };
        return try self.addRecoveryNode();
    };

    const res = self.expectExpr() catch |err| switch (err) {
        error.ParseError => {
            defer switch (self.skipUntilAny(&.{ .rparen, .lbrace, .semi, .rbrace })) {
                .rparen, .semi, .rbrace => _ = self.nextToken(),
                else => {},
            };
            return try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    _ = self.expectToken(.rparen) catch {
        defer switch (self.skipUntilAny(&.{ .lbrace, .semi, .rbrace })) {
            .semi, .rbrace => _ = self.nextToken(),
            else => {},
        };
        return try self.addRecoveryNode();
    };
    return res;
}

/// Recovers from errors
fn parseIf(self: *Parser) NonParseError!?Node.Index {
    const kw_token = self.eatToken(.kw_if) orelse return null;

    const cond = try self.parseCondition();
    const then_node = self.expectStatement() catch |err| switch (err) {
        error.ParseError => recovery: {
            defer {
                _ = self.skipUntilAny(&.{ .semi, .rbrace });
                _ = self.nextToken();
            }
            break :recovery try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    if (self.eatToken(.kw_else) != null) {
        const else_node = self.expectStatement() catch |err| switch (err) {
            error.ParseError => recovery: {
                defer {
                    _ = self.skipUntilAny(&.{ .semi, .rbrace });
                    _ = self.nextToken();
                }
                break :recovery try self.addRecoveryNode();
            },
            else => |e| return e,
        };

        const extra_index: Ast.ExtraIndex = .fromU32(@intCast(self.ast.extras.items.len));
        try self.ast.extras.appendSlice(self.gpa, @ptrCast(&.{ then_node, else_node }));

        return try self.addNode(.{
            .kind = .if_full,
            .token = kw_token,
            .data = .{ .node_and_extra = .{ cond, extra_index } },
        });
    } else return try self.addNode(.{
        .kind = .if_simple,
        .token = kw_token,
        .data = .{ .node_and_node = .{ cond, then_node } },
    });
}

/// Recovers from errors
fn parseWhile(self: *Parser) NonParseError!?Node.Index {
    const kw_token = self.eatToken(.kw_while) orelse return null;

    const cond = try self.parseCondition();
    const body = self.expectStatement() catch |err| switch (err) {
        error.ParseError => recovery: {
            defer {
                _ = self.skipUntilAny(&.{ .semi, .rbrace });
                _ = self.nextToken();
            }
            break :recovery try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    return try self.addNode(.{
        .kind = .@"while",
        .token = kw_token,
        .data = .{ .node_and_node = .{ cond, body } },
    });
}

/// Parse a type
fn parseType(self: *Parser) NonParseError!?Node.Index {
    var res = try self.parseSingleTokenNode(.ident, .name_ref) orelse return try self.addRecoveryNode();

    while (self.eatToken(.lbracket)) |lbracket_token| {
        _ = self.expectToken(.number) catch {
            defer self.skipUntilInclusive(.rbracket);
            res = try self.addRecoveryNode();
            break;
        };
        _ = self.expectToken(.rbracket) catch {};

        res = try self.addNode(.{
            .kind = .array_type,
            .token = lbracket_token,
            .data = .{ .node = res },
        });
    }

    return res;
}

fn expectType(self: *Parser) !Node.Index {
    return try self.parseType() orelse Error.ParseError;
}

/// Try and eat a token representing an assignment operator
fn eatAssignmentOp(self: *Parser) ?Token.Index {
    return self.eatToken(.assign);
}

/// Recovers from errors when right hand side is missing
fn parseAssignmentOrExpr(self: *Parser) !?Node.Index {
    const lhs = try self.parseExpr() orelse return null;

    const assignment_token = self.eatAssignmentOp() orelse return lhs;

    const rhs = self.expectExpr() catch |err| switch (err) {
        error.ParseError => recovery: {
            defer _ = self.skipUntil(.semi);
            break :recovery try self.addRecoveryNode();
        },
        else => |e| return e,
    };
    return try self.addNode(.{
        .kind = .assign,
        .token = assignment_token,
        .data = .{ .node_and_node = .{ lhs, rhs } },
    });
}

fn expectExpr(self: *Parser) !Node.Index {
    return try self.parseExpr() orelse
        self.failWithUnexpected(
            self.tokenKind(self.token_index),
            .{"an expression"},
        );
}

fn parseExpr(self: *Parser) (Parser.Error || NonParseError)!?Node.Index {
    const lhs = try self.parseTerm() orelse return null;
    return try self.parseExprPrecedence(lhs, 0);
}

const Associativity = enum {
    none,
    left,
    right,
};

fn peekBinaryOp(self: Parser) ?struct { token: Token.Index, precedence: u32, associativity: Associativity } {
    const kind = self.tokenKind(self.token_index);

    const precedence: u32, const associativity: Associativity = switch (kind) {
        .logical_or => .{ 0, .left },
        .logical_and => .{ 1, .left },
        .eq, .ne => .{ 2, .none },
        .lt, .gt, .le, .ge => .{ 3, .none },
        .plus, .minus => .{ 4, .left },
        .asterisk, .slash => .{ 5, .left },
        else => return null,
    };

    return .{ .token = self.token_index, .precedence = precedence, .associativity = associativity };
}

/// Parse a binary expression (if an operator is present)
fn parseExprPrecedence(self: *Parser, initial_lhs: Node.Index, min_prec: u32) !Node.Index {
    var lhs = initial_lhs;

    while (true) {
        const op = self.peekBinaryOp() orelse break;
        if (op.precedence < min_prec) break;

        _ = self.nextToken();

        var rhs = try self.expectTerm();

        while (true) {
            const next_op = self.peekBinaryOp() orelse break;
            if (op.associativity == .none and next_op.associativity == .none and op.precedence == next_op.precedence) {
                return self.fail("cannot chain non-associative operators with same precedence", .{});
            }
            if (!(next_op.precedence > op.precedence or
                (next_op.associativity == .right and next_op.precedence == op.precedence)))
                break;

            rhs = try self.parseExprPrecedence(rhs, next_op.precedence);
        }

        lhs = try self.addNode(.{
            .kind = .binary,
            .token = op.token,
            .data = .{ .node_and_node = .{ lhs, rhs } },
        });
    }

    return lhs;
}

fn expectTerm(self: *Parser) !Node.Index {
    return try self.parseTerm() orelse
        self.failWithUnexpected(
            self.tokenKind(self.token_index),
            .{"a term"},
        );
}

/// Try and eat a token representing a unary operator
fn eatUnaryOp(self: *Parser) ?Token.Index {
    return self.eatTokenAny(&.{ .minus, .bang });
}

/// Parse a term: unary expression, call expression or a primary expression
fn parseTerm(self: *Parser) (Parser.Error || NonParseError)!?Node.Index {
    if (self.eatUnaryOp()) |unary_op| {
        const operand = try self.expectTerm();
        return try self.addNode(.{
            .kind = .unary,
            .token = unary_op,
            .data = .{ .node = operand },
        });
    }

    var res = try self.parsePrimaryExpr() orelse return null;

    // postfix expressions
    while (true) {
        switch (self.tokenKind(self.token_index)) {
            .dot => {
                _ = self.nextToken(); // eat '.'
                const member_name = try self.expectToken(.ident);

                res = try self.addNode(.{
                    .kind = .member_ref_name,
                    .token = member_name,
                    .data = .{ .node = res },
                });
            },
            .lbracket => {
                const lbracket_token = self.nextToken();
                const index = self.expectExpr() catch |err| recovery: {
                    switch (err) {
                        error.ParseError => {
                            defer _ = self.skipUntil(.rbracket);
                            break :recovery try self.addRecoveryNode();
                        },
                        else => |e| return e,
                    }
                };
                _ = try self.expectToken(.rbracket);

                res = try self.addNode(.{
                    .kind = .subscript,
                    .token = lbracket_token,
                    .data = .{ .node_and_node = .{ res, index } },
                });
            },
            .lparen => {
                const lparen_token = self.nextToken();

                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                try self.scratch.append(self.gpa, res.toU32());

                var first = true;
                while (true) : (first = false) {
                    switch (self.tokenKind(self.token_index)) {
                        .rparen => {
                            _ = self.nextToken();
                            break;
                        },
                        .eof => {
                            try self.errors.addMessage(
                                self.source.spanByToken(self.tokens.get(self.token_index)),
                                "unclosed argument list",
                                .{},
                            );
                            try self.errors.addMessage(
                                self.source.spanByToken(self.tokens.get(lparen_token)),
                                "opened here",
                                .{},
                            );
                            try self.errors.finishReport();
                            break;
                        },
                        else => if (!first) {
                            _ = self.expectToken(.comma) catch {};
                        },
                    }

                    const arg = self.expectExpr() catch |err| switch (err) {
                        error.ParseError => recovery: {
                            defer if (self.skipUntilAny(&.{ .comma, .semi, .rparen }) == .semi) {
                                _ = self.nextToken();
                            };
                            break :recovery try self.addRecoveryNode();
                        },
                        else => |e| return e,
                    };
                    try self.scratch.append(self.gpa, arg.toU32());
                }

                const data: Ast.ExtraRange = .{
                    .begin = .fromU32(@intCast(self.ast.extras.items.len)),
                    .len = @intCast(self.scratch.items.len - scratch_top),
                };

                try self.ast.extras.appendSlice(self.gpa, @ptrCast(self.scratch.items[scratch_top..]));
                res = try self.addNode(.{
                    .kind = .call,
                    .token = lparen_token,
                    .data = .{ .extra_range = data },
                });
            },
            else => return res,
        }
    }
}

/// Parse a primary expression: bool literal, integer literal, variable reference, cast or an expression in parentheses
fn parsePrimaryExpr(self: *Parser) (Parser.Error || NonParseError)!?Node.Index {
    return try self.parseSingleTokenNodeAny(&.{ .kw_true, .kw_false, .number, .string_literal }, .literal) orelse
        try self.parseSingleTokenNode(.ident, .name_ref) orelse
        try self.parseCastExpr() orelse
        try self.parseParenExpr();
}

fn parseCastExpr(self: *Parser) (Parser.Error || NonParseError)!?Node.Index {
    const main_token = self.eatToken(.kw_cast) orelse return null;

    const ty = parse_type: {
        _ = self.expectToken(.lt) catch {
            defer if (self.skipUntilAny(&.{ .gt, .lparen, .rparen, .semi }) == .gt) {
                _ = self.nextToken();
            };
            break :parse_type try self.addRecoveryNode();
        };

        const ty = self.expectType() catch |err| switch (err) {
            error.ParseError => {
                defer if (self.skipUntilAny(&.{ .gt, .lparen, .rparen, .semi }) == .gt) {
                    _ = self.nextToken();
                };
                break :parse_type try self.addRecoveryNode();
            },
            else => |e| return e,
        };

        _ = self.expectToken(.gt) catch {
            defer _ = self.skipUntilAny(&.{ .lparen, .rparen, .semi });
            break :parse_type try self.addRecoveryNode();
        };

        break :parse_type ty;
    };

    const expr = try self.parseParenExpr() orelse recovery: {
        try self.reportUnexpected(self.tokenKind(self.token_index), .{"cast argument"});
        break :recovery try self.addRecoveryNode();
    };

    return try self.addNode(.{
        .kind = .cast_explicit,
        .token = main_token,
        .data = .{ .node_and_node = .{ ty, expr } },
    });
}

/// Recovers from errors
fn parseParenExpr(self: *Parser) NonParseError!?Node.Index {
    _ = self.eatToken(.lparen) orelse return null;

    const res = self.expectExpr() catch |err| switch (err) {
        error.ParseError => {
            defer if (self.skipUntilAny(&.{ .rparen, .semi }) == .rparen) {
                _ = self.nextToken();
            };
            return try self.addRecoveryNode();
        },
        else => |e| return e,
    };

    // used instead of `eatToken` only because of its error message
    _ = self.expectToken(.rparen) catch {};

    return res;
}
