const std = @import("std");
const Ast = @This();

const lex = @import("lex.zig");
const Token = lex.Token;

nodes: std.ArrayList(Node),
extras: std.ArrayList(u32),

pub const ExtraIndex = enum(u32) {
    _,

    pub fn fromU32(x: u32) ExtraIndex {
        return @fromBackingInt(x);
    }

    pub fn toU32(self: ExtraIndex) u32 {
        return @backingInt(self);
    }
};

/// range of extra data, `end` is not included
pub const ExtraRange = struct { begin: ExtraIndex, len: u32 };

comptime {
    std.debug.assert(@sizeOf(Type) == @sizeOf(u32));
}

pub const Type = packed struct(u32) {
    pub const Aggr = union {
        pub const size_in_u32 = @divExact(@sizeOf(Aggr), @sizeOf(u32));

        @"struct": ExtraRange, // field types
        array: struct { Type, u32 },

        pub fn toParts(self: Aggr) [size_in_u32]u32 {
            return @as(*const [size_in_u32]u32, @ptrCast(&self)).*;
        }

        pub fn fromParts(arr: [size_in_u32]u32) Aggr {
            return fromPartsPtr(&arr);
        }

        pub fn fromPartsPtr(arr: *const [size_in_u32]u32) Aggr {
            return @as(*const Aggr, @ptrCast(arr)).*;
        }
    };

    comptime {
        std.debug.assert(@alignOf(Aggr) == @alignOf(u32));
    }

    pub const Tag = enum(u4) {
        invalid,
        void,
        bool,
        int8,
        int16,
        int32,
        int64,
        string,
        @"struct",
        array,
    };

    tag: Tag,
    aggr: u28, // index into `extras` of the first `u32` of the `Aggr`

    pub const invalid: Type = .{ .tag = .invalid, .aggr = 0 };
    pub const @"void": Type = .{ .tag = .void, .aggr = 0 };
    pub const @"bool": Type = .{ .tag = .bool, .aggr = 0 };
    pub const string: Type = .{ .tag = .string, .aggr = 0 };
    pub const int8: Type = .{ .tag = .int8, .aggr = 0 };
    pub const int16: Type = .{ .tag = .int16, .aggr = 0 };
    pub const int32: Type = .{ .tag = .int32, .aggr = 0 };
    pub const int64: Type = .{ .tag = .int64, .aggr = 0 };

    pub fn isInt(self: Type) bool {
        return @backingInt(Tag.int8) <= @backingInt(self.tag) and @backingInt(self.tag) <= @backingInt(Tag.int64);
    }
};

pub const Node = struct {
    kind: Kind,
    ty: Type = .void,
    token: Token.Index,
    data: Data = undefined,

    pub const Index = enum(u32) {
        root = 0,
        _,

        pub fn fromU32(x: u32) Index {
            return @fromBackingInt(x);
        }

        pub fn toOptional(self: Node.Index) Node.OptIndex {
            std.debug.assert(@backingInt(self) != @backingInt(OptIndex.none));
            return @fromBackingInt(@backingInt(self));
        }

        pub fn toU32(self: Node.Index) u32 {
            return @backingInt(self);
        }
    };

    pub const OptIndex = enum(u32) {
        root = 0,
        none = std.math.maxInt(u32),
        _,

        pub fn fromIndex(i_opt: ?Index) Node.OptIndex {
            return if (i_opt) |i| i.toOptional() else .none;
        }

        pub fn toIndex(self: Node.OptIndex) ?Node.Index {
            if (self == .none) return null;
            return @fromBackingInt(@backingInt(self));
        }
    };

    pub const Kind = enum {
        /// root node of the AST
        /// `token` is the first token in the file
        /// `data` is `extra_range`
        /// extras format: [(extern_decl|fn_decl)*]
        root,
        /// recovery node, put as a plug in case of parsing failure
        /// `token` is some token related to the error
        recovery,
        /// function parameter
        /// `token` is the name
        /// data is `node`, pointing to type
        fn_param,
        /// function prototype, namely `def foo(a1: t1, a2: t2, ...)`
        /// `token` is either "extern" or "def"
        /// `data` is `extra_range`
        /// extras format: [ret_type, params...]
        ///
        /// extern functions are declared using this kind of node
        fn_proto,
        /// function declaration
        /// `token` is "def"
        /// `data` is `node_and_node`, pointing to `fn_proto` and function body
        fn_decl,
        /// struct declaration
        /// `token` is the name
        /// `data` is `extra_range`, poiting to field declarations
        struct_decl,
        /// field declaration
        /// `token` is the name
        /// `data` is `node`, pointing to type expression
        field_decl,
        /// variable declaration
        /// `token` is "var" or "val" to check mutability
        /// `data` is `opt_node_and_opt_node`, pointing to
        /// the type (optional) and initialization expression (optional)
        var_decl,
        /// reference to some kind of entity by its name
        /// `token` is the name
        /// `data` is not used
        name_ref,
        /// boolean, integer or string literal
        /// `token` is the literal (`kw_true`, `kw_false`, `number` or `string_literal`)
        /// `data` is not used
        literal,
        /// return statement
        /// `token` is "return"
        /// `data` is `opt_node`, pointing to the return value
        @"return",
        /// unary operations
        /// `token` is the op
        /// `data` is `node`, pointing to the operand
        unary,
        /// binary operations
        /// `token` is the op
        /// `data` is `node_and_node`, lhs and rhs respectively
        binary,
        /// assignment statement
        /// follows the same rules as `binary`, but separated for ease of checking
        assign,
        /// call expression
        /// `token` is the opening '('
        /// data is `extra_range`
        /// extras format: [callee, arg*]
        call,
        /// block of statements
        /// `token` is the opening '{'
        /// `data` is `extra_range`
        /// extras format: [stmt*]
        block,
        /// else'less "if" statement
        /// `token` is "if"
        /// `data` is `node_and_node`, pointing to condition and body
        if_simple,
        /// "if" statement with "else"
        /// `token` is "if"
        /// `data` is `node_and_extra`, `node` is pointing to condition
        /// extras format: [body, else]
        if_full,
        /// while loop statement
        /// `token` is "while"
        /// `data` is `node_and_node`, pointing to condition and body
        @"while",
        /// "continue" statement
        /// `token` is "continue"
        @"continue",
        /// "break" statement
        /// `token` is "break"
        @"break",
        /// `cast<T>(...)` expression
        /// `token` is "cast"
        /// `data` is `node_and_node`, pointing to desired type and the argument
        cast_explicit,
        /// implicit cast, created only during semantic analysis
        /// destination type is stored in `type` of the node
        /// `token` is undefined
        /// `data` is `node`, pointing to expression
        cast_implicit,
        /// array subscript expression, `foo[i]`
        /// `token` is the opening bracket
        /// `data` is `node`, pointing to the item type
        array_type,
        /// array subscript expression, `foo[i]`
        /// `token` is the opening bracket
        /// `data` is `node_and_node`, pointing to the array and index expressions
        subscript,
        /// member reference expression, `foo.bar`
        /// `token` is the name of the member
        /// `data` is `node`, the struct expression
        member_ref_name,
        /// member reference expression by index, created during semantic analysis
        /// `token` is the name of the member
        /// `data` is `node_and_u32`, pointing to struct and field index expressions
        member_ref_index,
    };

    pub const Data = union {
        node: Node.Index,
        opt_node: Node.OptIndex,
        node_and_node: struct { Node.Index, Node.Index },
        node_and_extra: struct { Node.Index, ExtraIndex },
        node_and_u32: struct { Node.Index, u32 },
        extra_range: ExtraRange,
        opt_node_and_opt_node: struct { Node.OptIndex, Node.OptIndex },
    };
};

pub const empty: Ast = .{ .extras = .empty, .nodes = .empty };

pub fn deinit(self: *Ast, gpa: std.mem.Allocator) void {
    defer self.* = undefined;

    self.nodes.deinit(gpa);
    self.extras.deinit(gpa);
}

pub fn extractAggr(self: Ast, start_index: u32) Type.Aggr {
    return .fromPartsPtr(@ptrCast(self.extras.items[start_index..]));
}

pub fn extractExtras(self: Ast, range: ExtraRange) []u32 {
    return self.extras.items[range.begin.toU32()..][0..range.len];
}

pub fn nodeCount(self: Ast) u32 {
    return @intCast(self.nodes.items.len);
}

pub fn node(self: Ast, index: Node.Index) Node {
    return self.nodes.items[index.toU32()];
}

pub fn nodePtr(self: *Ast, index: Node.Index) *Node {
    return &self.nodes.items[index.toU32()];
}

pub fn nodeKind(self: Ast, index: Node.Index) Node.Kind {
    return self.nodes.items[index.toU32()].kind;
}

pub fn nodeToken(self: Ast, index: Node.Index) Token.Index {
    return self.nodes.items[index.toU32()].token;
}

pub fn nodeType(self: Ast, index: Node.Index) Type {
    return self.nodes.items[index.toU32()].ty;
}

pub fn nodeTypePtr(self: *Ast, index: Node.Index) *Type {
    return &self.nodes.items[index.toU32()].ty;
}

pub fn nodeData(self: Ast, index: Node.Index) Node.Data {
    return self.nodes.items[index.toU32()].data;
}

pub const info = struct {
    pub const VarDecl = struct {
        mutability_token: Token.Index,
        name_token: Token.Index,
        ty: Node.OptIndex,
        init_expr: Node.OptIndex,
    };

    pub const If = struct {
        cond: Node.Index,
        then_node: Node.Index,
        else_node: Node.OptIndex,
    };

    pub const FnProto = struct {
        ret_type: Node.Index,
        is_extern: bool,
        name_token: Token.Index,
        params: []Node.Index,
    };

    pub const Call = struct {
        callee: Node.Index,
        args: []Node.Index,
    };

    pub fn varDecl(ast: *const Ast, node_index: Node.Index) info.VarDecl {
        std.debug.assert(ast.nodeKind(node_index) == .var_decl);

        const main_token = ast.nodeToken(node_index);
        const ty, const init_expr = ast.nodeData(node_index).opt_node_and_opt_node;
        return .{
            .mutability_token = main_token,
            .name_token = main_token + 1,
            .ty = ty,
            .init_expr = init_expr,
        };
    }

    pub fn ifAny(ast: *const Ast, node_index: Node.Index) info.If {
        return switch (ast.nodeKind(node_index)) {
            .if_simple => ifSimple(ast, node_index),
            .if_full => ifFull(ast, node_index),
            else => unreachable,
        };
    }

    pub fn ifSimple(ast: *const Ast, node_index: Node.Index) info.If {
        std.debug.assert(ast.nodeKind(node_index) == .if_simple);

        const cond, const then_node = ast.nodeData(node_index).node_and_node;
        return .{ .cond = cond, .then_node = then_node, .else_node = .none };
    }

    pub fn ifFull(ast: *const Ast, node_index: Node.Index) info.If {
        std.debug.assert(ast.nodeKind(node_index) == .if_full);

        const cond, const extra_index = ast.nodeData(node_index).node_and_extra;
        const then_node: Node.Index = .fromU32(ast.extras.items[extra_index.toU32()]);
        const else_node: Node.Index = .fromU32(ast.extras.items[extra_index.toU32() + 1]);
        return .{ .cond = cond, .then_node = then_node, .else_node = else_node.toOptional() };
    }

    pub fn fnProto(ast: *const Ast, tokens: lex.TokenList.Slice, node_index: Node.Index) info.FnProto {
        std.debug.assert(ast.nodeKind(node_index) == .fn_proto);

        const token_index = ast.nodeToken(node_index);
        const is_extern = tokens.items(.kind)[token_index] == .kw_extern;
        const name_token = if (is_extern) token_index + 2 else token_index + 1;

        const extras = ast.extractExtras(ast.nodeData(node_index).extra_range);
        return .{
            .ret_type = .fromU32(extras[0]),
            .is_extern = is_extern,
            .name_token = name_token,
            .params = @ptrCast(extras[1..]),
        };
    }

    pub fn call(ast: *const Ast, node_index: Node.Index) info.Call {
        std.debug.assert(ast.nodeKind(node_index) == .call);

        const data: []Node.Index = @ptrCast(ast.extractExtras(ast.nodeData(node_index).extra_range));
        return .{ .callee = data[0], .args = data[1..] };
    }
};
