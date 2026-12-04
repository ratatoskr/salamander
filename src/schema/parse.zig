//! Reads `.sal` text into a `Schema`, at runtime into an arena or at comptime.
//! Types read left to right, so `Item*[8]` is eight pointers. `?` and `[]` go in front and cover the rest, `!E` goes last.
//! A struct field without an offset goes after the one before, aligned like C.

const std = @import("std");

const Schema = @import("Schema.zig");
const check = @import("check.zig").check;

const Ref = Schema.Ref;

pub const Namespace = struct {
    name: []const u8,
    /// Null takes any name.
    annotations: ?[]const []const u8 = null,
    /// Ones that stand in for each other, like `Sig` and `Str`, so a game's own replaces the family's.
    groups: []const []const []const u8 = &.{},
};

/// A tool's annotation that marks a struct as a global, like `[Instance("..")] struct Player`. The
/// struct gets `static Player* instance`, whose annotations are the struct's with this one renamed to
/// `as`, so the tool finds it like any other static.
pub const InstanceTag = struct {
    namespace: []const u8,
    name: []const u8,
    as: []const u8,
};

pub const Options = struct {
    pointer_size: u8 = @sizeOf(usize),
    /// See `InstanceTag`.
    instances: []const InstanceTag = &.{},
    /// Namespaces tools registered, like `game`.
    namespaces: []const Namespace = &.{},
    /// Tools' namespaces in scope without a `use`, so a tool's own files can say `[Sig]`.
    uses: []const []const u8 = &.{},
    /// Namespaces whose types every file uses by short name, like C#'s `global using`. Undeclared ones are skipped.
    global_uses: []const []const u8 = &.{},
    /// Take any namespace, for tools that only read files.
    any_namespace: bool = false,
    /// Namespace for what a file without `namespace X;` declares. Empty is the top. See `FileNamespace` for bundles.
    namespace: []const u8 = "",
    file_namespaces: []const FileNamespace = &.{},
    /// The one game to keep of a family, like a running game's. Its others are dropped, but `has` still knows them.
    games: []const KeepGame = &.{},

    /// The namespace for a file that doesn't say, by its name in a bundle.
    pub fn namespaceOf(o: Options, file_name: []const u8) []const u8 {
        for (o.file_namespaces) |f| if (std.mem.startsWith(u8, file_name, f.prefix)) return f.namespace;
        return o.namespace;
    }
};

/// Bundle files whose names start with `prefix`, like `kai/`, go in `namespace` unless they say otherwise.
pub const FileNamespace = struct {
    prefix: []const u8,
    namespace: []const u8,
};

/// `family`'s game to keep, like `.{ .family = "Trails", .game = "Kuro" }`.
pub const KeepGame = struct {
    family: []const u8,
    game: []const u8,
};

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    schema: Schema,
    /// What positions point into.
    source: []const u8,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

pub const Error = error{ OutOfMemory, InvalidSchema };

pub fn parse(gpa: std.mem.Allocator, source: []const u8, options: Options, diagnostic: ?*Schema.Diagnostic) Error!Parsed {
    var scratch: Schema.Diagnostic = .{};
    const diag = diagnostic orelse &scratch;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const text = try arena.allocator().dupe(u8, source);
    var p: Parser = .init(text, diag, options, arena.allocator());
    try p.findNamespaces();
    var schema = try p.file();
    try p.resolve(&schema);
    schema.type_order = try p.typeOrder(schema.types);
    try p.layout(&schema);
    try check(schema, text, diag);
    return .{ .arena = arena, .schema = schema, .source = text };
}

/// A type written on its own, like `Player*[4]`. Names in it aren't checked. Kept in `arena`.
pub fn parseType(arena: std.mem.Allocator, text: []const u8, diagnostic: ?*Schema.Diagnostic) Error!Ref {
    var scratch: Schema.Diagnostic = .{};
    const diag = diagnostic orelse &scratch;
    var p: Parser = .init(try arena.dupe(u8, text), diag, .{}, arena);
    const r = try p.typeRef();
    if (p.tok.tag != .eof) return p.unexpected("the end of the type");
    return r;
}

const Token = struct {
    tag: Tag,
    start: usize,
    end: usize,

    const Tag = enum { ident, number, string, l_bracket, r_bracket, l_paren, r_paren, l_brace, r_brace, comma, semicolon, colon, equal, star, minus, question, bang, dot, lt, gt, eof, invalid };
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn scan(source: []const u8, at: usize) Token {
    var i = at;
    while (i < source.len) {
        const c = source[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
        } else if (std.mem.startsWith(u8, source[i..], "//")) {
            i = std.mem.indexOfScalarPos(u8, source, i, '\n') orelse source.len;
        } else if (std.mem.startsWith(u8, source[i..], "/*")) {
            const close = std.mem.indexOfPos(u8, source, i + 2, "*/") orelse return .{ .tag = .invalid, .start = i, .end = source.len };
            i = close + 2;
        } else break;
    }
    if (i >= source.len) return .{ .tag = .eof, .start = source.len, .end = source.len };
    const start = i;
    const c = source[i];
    if (std.ascii.isDigit(c)) {
        while (i < source.len and isIdentChar(source[i])) i += 1;
        // Like 1.5
        if (i + 1 < source.len and source[i] == '.' and std.ascii.isDigit(source[i + 1])) {
            i += 1;
            while (i < source.len and isIdentChar(source[i])) i += 1;
        }
        return .{ .tag = .number, .start = start, .end = i };
    }
    if (std.ascii.isAlphabetic(c) or c == '_') {
        while (i < source.len and isIdentChar(source[i])) i += 1;
        return .{ .tag = .ident, .start = start, .end = i };
    }
    if (c == '"') {
        i += 1;
        while (i < source.len and source[i] != '"' and source[i] != '\n') : (i += 1) {
            if (source[i] == '\\') i += 1;
        }
        if (i >= source.len or source[i] != '"') return .{ .tag = .invalid, .start = start, .end = i };
        return .{ .tag = .string, .start = start, .end = i + 1 };
    }
    const tag: Token.Tag = switch (c) {
        '[' => .l_bracket,
        ']' => .r_bracket,
        '(' => .l_paren,
        ')' => .r_paren,
        '{' => .l_brace,
        '}' => .r_brace,
        ',' => .comma,
        ';' => .semicolon,
        ':' => .colon,
        '=' => .equal,
        '*' => .star,
        '-' => .minus,
        '?' => .question,
        '!' => .bang,
        '.' => .dot,
        '<' => .lt,
        '>' => .gt,
        else => .invalid,
    };
    return .{ .tag = tag, .start = start, .end = start + 1 };
}

/// Annotations the format itself knows.
const Core = enum {
    offset,
    size,
    bit,
    virtual,
    cdecl,
    stdcall,
    thiscall,
    fastcall,
    winapi,
    x64,
    x86,
    root,

    const names = [_][]const u8{ "Offset", "Size", "Bit", "Virtual", "Cdecl", "Stdcall", "Thiscall", "Fastcall", "Winapi", "X64", "X86", "Root" };

    fn of(text: []const u8) ?Core {
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, text)) return @fromBackingInt(@intCast(i));
        return null;
    }

    fn name(self: Core) []const u8 {
        return names[@backingInt(self)];
    }

    fn conv(self: Core) ?Schema.Conv {
        return switch (self) {
            .cdecl => .cdecl,
            .stdcall => .stdcall,
            .thiscall => .thiscall,
            .fastcall => .fastcall,
            .winapi => .winapi,
            else => null,
        };
    }
};

const convs = [_]Core{ .cdecl, .stdcall, .thiscall, .fastcall, .winapi };

const Anns = struct {
    at: [Core.names.len]?usize = @splat(null),
    offset: usize = 0,
    size: usize = 0,
    bit: u16 = 0,
    virtual: usize = 0,
    conv: ?Schema.Conv = null,
    /// From `[X64]` or `[X86]`.
    pointer_size: ?u8 = null,
    extra: []const Schema.Annotation = &.{},
    /// In a family, the game being read doesn't have it.
    absent: bool = false,

    fn has(self: Anns, c: Core) bool {
        return self.at[@backingInt(c)] != null;
    }
};

const Parser = struct {
    const P = @This();

    source: []const u8,
    tok: Token,
    diag: *Schema.Diagnostic,
    opts: Options,
    arena: std.mem.Allocator,
    uses: []const []const u8 = &.{},
    /// The namespace what's declared now goes in, like `Client.Game`. Empty at the top.
    ns: []const u8 = "",
    /// `ns` is the file's own from the options, not one it said, so a `namespace X { }` at its top
    /// is X itself rather than inside it.
    implicit: bool = true,
    /// Outer namespaces of the `namespace X { }` blocks we're in, with their `[X86]` or `[X64]`.
    blocks: std.ArrayList(Block) = .empty,
    /// From `[X86] namespace X;` or the block we're in: what's in it is only for that pointer size.
    ns_pointer_size: ?u8 = null,
    /// Every `family X { .. }`, found before the rest.
    families: std.ArrayList(Schema.Family) = .empty,
    /// What each family's games declare, for `Family.Game.names` and `members`.
    family_names: std.ArrayList([]GameNames) = .empty,
    /// The family the rest of the file is in.
    family: ?u32 = null,
    /// Which of its games is being read.
    game: ?u32 = null,
    /// This file's `use`s of namespaces types are declared in, not tools'.
    type_uses: []const []const u8 = &.{},
    /// Every namespace a file declares, and the ones around them, so `use` knows which are types'.
    declared_namespaces: std.StringHashMapUnmanaged(void) = .empty,
    /// Where each namespace and file's `use`s start, in order, so names resolve where they're written.
    regions: std.ArrayList(Region) = .empty,
    /// Generic structs and unions, made into types for each set of types they're used with.
    templates: std.ArrayList(Template) = .empty,
    /// `Name<..>` as written, with its parts.
    generic_uses: std.StringHashMapUnmanaged(GenericUse) = .empty,
    /// Every type's index by name, once resolved.
    index: std.StringHashMapUnmanaged(u32) = .empty,

    const Region = struct {
        start: usize,
        ns: []const u8,
        uses: []const []const u8,
        /// In a family, where each declaration's namespace is its game's.
        family: bool = false,
    };

    const Block = struct {
        ns: []const u8,
        pointer_size: ?u8,
    };

    const GameNames = struct {
        names: std.ArrayList([]const u8) = .empty,
        members: std.ArrayList([]const u8) = .empty,
    };

    /// One annotation as written in a family, maybe for one game, like `Cs3: 0x40`.
    const Entry = struct {
        game: ?u32,
        core: ?Core,
        anns: Anns,
        extra: ?Schema.Annotation,
    };

    const Template = struct {
        type: Schema.Type,
        params: []const []const u8,
    };

    const GenericUse = struct {
        name: []const u8,
        args: []const Ref,
    };

    fn init(source: []const u8, diag: *Schema.Diagnostic, opts: Options, arena: std.mem.Allocator) P {
        return .{ .source = source, .tok = scan(source, 0), .diag = diag, .opts = opts, .arena = arena };
    }

    fn List(comptime T: type) type {
        return struct {
            list: std.ArrayList(T) = .empty,

            fn append(self: *@This(), p: *P, item: T) Error!void {
                try self.list.append(p.arena, item);
            }

            fn all(self: *const @This()) []const T {
                return self.list.items;
            }

            fn truncate(self: *@This(), n: usize) void {
                self.list.shrinkRetainingCapacity(n);
            }

            fn done(self: *@This(), p: *P) Error![]const T {
                return self.list.toOwnedSlice(p.arena);
            }
        };
    }

    fn box(p: *P, comptime T: type, value: T) Error!*const T {
        const ptr = try p.arena.create(T);
        ptr.* = value;
        return ptr;
    }

    fn dotted(p: *P, a: []const u8, b: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(p.arena, "{s}.{s}", .{ a, b });
    }

    fn fail(p: *P, at: usize, comptime format: []const u8, args: anytype) Error {
        return p.diag.fail(p.source, at, format, args);
    }

    fn text(p: *const P, tok: Token) []const u8 {
        return p.source[tok.start..tok.end];
    }

    fn advance(p: *P) Token {
        const t = p.tok;
        p.tok = scan(p.source, t.end);
        return t;
    }

    fn peek(p: *const P) Token {
        return scan(p.source, p.tok.end);
    }

    fn expect(p: *P, tag: Token.Tag, comptime what: []const u8) Error!Token {
        if (p.tok.tag != tag) return p.unexpected(what);
        return p.advance();
    }

    fn unexpected(p: *P, comptime what: []const u8) Error {
        return switch (p.tok.tag) {
            .eof => p.fail(p.tok.start, "expected " ++ what ++ ", found the end of the file", .{}),
            .invalid => p.fail(p.tok.start, "expected " ++ what ++ ", found something that isn't valid here (an unclosed string or comment?)", .{}),
            else => p.fail(p.tok.start, "expected " ++ what ++ ", found '{s}'", .{p.text(p.tok)}),
        };
    }

    fn isKeyword(p: *const P, word: []const u8) bool {
        return p.tok.tag == .ident and std.mem.eql(u8, p.text(p.tok), word);
    }

    fn name(p: *P, comptime what: []const u8) Error![]const u8 {
        return p.text(try p.expect(.ident, what));
    }

    fn number(p: *P, comptime T: type, comptime what: []const u8) Error!T {
        const tok = try p.expect(.number, what);
        const n = std.fmt.parseInt(u64, p.text(tok), 0) catch return p.fail(tok.start, "'{s}' isn't a whole number", .{p.text(tok)});
        return std.math.cast(T, n) orelse p.fail(tok.start, what ++ " {d} is out of range", .{n});
    }

    fn int(p: *P, comptime what: []const u8) Error!i128 {
        const negative = p.tok.tag == .minus;
        if (negative) _ = p.advance();
        const tok = try p.expect(.number, what);
        const n = std.fmt.parseInt(i128, p.text(tok), 0) catch return p.fail(tok.start, "'{s}' isn't a whole number", .{p.text(tok)});
        return if (negative) -n else n;
    }

    fn string(p: *P, comptime what: []const u8) Error![]const u8 {
        const tok = try p.expect(.string, what);
        return p.source[tok.start + 1 .. tok.end - 1];
    }

    fn optionalSemicolon(p: *P) void {
        if (p.tok.tag == .semicolon) _ = p.advance();
    }

    // Namespaces

    /// `A` or `A.B.C`, without spaces.
    fn dottedName(p: *P, comptime what: []const u8) Error![]const u8 {
        const first = try p.expect(.ident, what);
        if (p.tok.tag != .dot) return p.text(first);
        var parts: std.ArrayList(u8) = .empty;
        try parts.appendSlice(p.arena, p.text(first));
        var end = first.end;
        while (p.tok.tag == .dot and p.peek().tag == .ident) {
            _ = p.advance();
            const next = p.advance();
            try parts.print(p.arena, ".{s}", .{p.text(next)});
            end = next.end;
        }
        // The source's own slice when it's written without spaces
        if (std.mem.eql(u8, p.source[first.start..end], parts.items)) return p.source[first.start..end];
        return parts.toOwnedSlice(p.arena);
    }

    fn qualify(p: *P, ns: []const u8, n: []const u8) Error![]const u8 {
        if (ns.len == 0) return n;
        return p.dotted(ns, n);
    }

    /// What's declared here is called, inside the namespace. A signature's made-up type is always at the top, so it resolves the same anywhere.
    fn declName(p: *P, n: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, n, Schema.signature_name)) return n;
        return p.qualify(p.ns, n);
    }

    /// Every `namespace X` in the source and files' own from the options, so a `use` of one is known to be types'.
    fn findNamespaces(p: *P) Error!void {
        // Each open block's namespace and the depth of its braces
        var open: std.ArrayList(struct { ns: []const u8, depth: usize }) = .empty;
        var headers: std.ArrayList(struct { at: usize, outer: []const u8 }) = .empty;
        var file_ns: []const u8 = p.opts.namespaceOf("");
        var implicit = true;
        try p.declareNamespace(file_ns);
        var depth: usize = 0;
        var tok = scan(p.source, 0);
        while (tok.tag != .eof) : (tok = scan(p.source, tok.end)) {
            switch (tok.tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -|= 1;
                    if (open.items.len > 0 and open.items[open.items.len - 1].depth == depth) _ = open.pop();
                },
                .ident => {},
                else => continue,
            }
            if (tok.tag != .ident) continue;
            if (std.mem.eql(u8, p.text(tok), "file")) {
                const marked = scan(p.source, tok.end);
                if (marked.tag == .string) {
                    open.clearRetainingCapacity();
                    file_ns = p.opts.namespaceOf(unquote(p.text(marked)));
                    implicit = true;
                    try p.declareNamespace(file_ns);
                    depth = 0;
                    tok = marked;
                    continue;
                }
            }
            if (std.mem.eql(u8, p.text(tok), "family")) {
                try headers.append(p.arena, .{ .at = tok.start, .outer = if (open.items.len > 0) open.items[open.items.len - 1].ns else if (implicit) "" else file_ns });
                continue;
            }
            if (!std.mem.eql(u8, p.text(tok), "namespace")) continue;
            const outer = if (open.items.len > 0) open.items[open.items.len - 1].ns else if (implicit) "" else file_ns;
            var next = scan(p.source, tok.end);
            if (next.tag != .ident) continue;
            var full: std.ArrayList(u8) = .empty;
            try full.appendSlice(p.arena, outer);
            while (true) {
                if (full.items.len > 0) try full.append(p.arena, '.');
                try full.appendSlice(p.arena, p.text(next));
                try p.declared_namespaces.put(p.arena, try p.arena.dupe(u8, full.items), {});
                const after = scan(p.source, next.end);
                if (after.tag != .dot) {
                    tok = next;
                    if (after.tag == .semicolon) {
                        file_ns = try p.arena.dupe(u8, full.items);
                        implicit = false;
                    } else if (after.tag == .l_brace) {
                        try open.append(p.arena, .{ .ns = try p.arena.dupe(u8, full.items), .depth = depth });
                        depth += 1;
                        tok = after;
                    }
                    break;
                }
                next = scan(p.source, after.end);
                if (next.tag != .ident) {
                    tok = after;
                    break;
                }
            }
        }
        for (headers.items) |h| {
            p.tok = scan(p.source, h.at);
            try p.familyHeader(h.outer);
        }
        p.tok = scan(p.source, 0);
    }

    /// `family Ed8 { Cs1 [X86], Cs3 }`, read before the rest so a file can use one declared in another.
    fn familyHeader(p: *P, outer: []const u8) Error!void {
        const kw = p.advance();
        const n = try p.name("the family's name");
        // `family Ed8;` uses one
        if (p.tok.tag != .l_brace) return;
        _ = p.advance();
        var games: List(Schema.Family.Game) = .{};
        while (p.tok.tag != .r_brace) {
            const at = p.tok.start;
            const g = try p.name("a game's name, like Cs3");
            for (games.all()) |o| if (std.mem.eql(u8, o.name, g)) return p.fail(at, "{s} already has a game {s}", .{ n, g });
            const ga = try p.anns();
            try p.allow(ga, &.{ .x64, .x86 }, "a family's game");
            if (ga.extra.len > 0) return p.fail(at, "a family's game only takes [X86] or [X64]", .{});
            try games.append(p, .{ .name = g, .pointer_size = ga.pointer_size, .kept = p.keeps(n, g), .at = @intCast(at) });
            if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_brace) return p.unexpected("',' or '}}'");
        }
        _ = p.advance();
        if (games.all().len == 0) return p.fail(kw.start, "family {s} needs its games, like 'family {s} {{ Cs3, Cs4 }}'", .{ n, n });
        for (p.families.items) |f| if (std.mem.eql(u8, f.name, n)) return p.fail(kw.start, "there's already a family {s}", .{n});
        const family: Schema.Family = .{ .name = n, .namespace = outer, .games = try games.done(p), .at = @intCast(kw.start) };
        try p.families.append(p.arena, family);
        const names = try p.arena.alloc(GameNames, family.games.len);
        @memset(names, .{});
        try p.family_names.append(p.arena, names);
        const own = try p.qualify(outer, n);
        for (family.games) |g| try p.declareNamespace(try p.qualify(own, g.name));
    }

    /// Whether the options keep `game` of `family`: they name it, or none of its games.
    fn keeps(p: *const P, family: []const u8, game: []const u8) bool {
        for (p.opts.games) |k| if (std.mem.eql(u8, k.family, family)) return std.mem.eql(u8, k.game, game);
        return true;
    }

    /// `family Ed8 { .. }` or `family Ed8;`, which puts the rest of the file in it.
    fn familyUse(p: *P, a: Anns) Error!void {
        const kw = p.advance();
        try p.allow(a, &.{}, "a family");
        if (a.extra.len > 0) return p.fail(kw.start, "a family can't have annotations", .{});
        if (p.blocks.items.len > 0) return p.fail(kw.start, "a family is for the rest of the file, so it can't go in a namespace's {{ }}", .{});
        if (p.family != null) return p.fail(kw.start, "the rest of the file is already in a family", .{});
        const n = try p.name("the family's name");
        const i = for (p.families.items, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, n)) break i;
        } else return p.fail(kw.start, "there's no family {s}. Declare it like 'family {s} {{ Cs3, Cs4 }}'", .{ n, n });
        if (p.tok.tag == .l_brace) {
            while (p.tok.tag != .r_brace and p.tok.tag != .eof) _ = p.advance();
            _ = try p.expect(.r_brace, "'}}'");
            p.optionalSemicolon();
        } else _ = try p.expect(.semicolon, "';' or its games in {{ }}");
        p.family = @intCast(i);
        try p.regions.append(p.arena, .{ .start = p.tok.start, .ns = p.ns, .uses = p.type_uses, .family = true });
    }

    fn currentFamily(p: *const P) ?*const Schema.Family {
        return &p.families.items[p.family orelse return null];
    }

    fn gameIndex(p: *const P, n: []const u8) ?u32 {
        const f = p.currentFamily() orelse return null;
        for (f.games, 0..) |g, i| if (std.mem.eql(u8, g.name, n)) return @intCast(i);
        return null;
    }

    /// Where `at` is, with a family's declarations in their game's namespace.
    fn declRegion(p: *const P, at: usize, decl_name: []const u8) Region {
        var r = p.regionAt(at);
        if (r.family) r.ns = decl_name[0 .. Schema.namespaceEnd(decl_name) orelse 0];
        return r;
    }

    fn pushRegion(p: *P) Error!void {
        try p.regions.append(p.arena, .{ .start = p.tok.start, .ns = p.ns, .uses = p.type_uses });
    }

    /// `A.B.C` and the ones around it, as namespaces types are in.
    fn declareNamespace(p: *P, full: []const u8) Error!void {
        var rest = full;
        while (rest.len > 0) {
            try p.declared_namespaces.put(p.arena, rest, {});
            rest = rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '.') orelse 0];
        }
    }

    /// Inside a type its nested ones come first, like C#, so `Event` in `trait Vfs` is `Vfs.Event`. Bases and generic params don't count.
    fn typeScope(region: Region, type_name: []const u8) Region {
        if (std.mem.indexOfScalar(u8, type_name, '<') != null) return region;
        // One declared outside where it's written, like a signature's, keeps the namespace's
        if (region.ns.len > 0 and !(std.mem.startsWith(u8, type_name, region.ns) and type_name.len > region.ns.len and type_name[region.ns.len] == '.')) return region;
        var inside = region;
        inside.ns = type_name;
        return inside;
    }

    /// The namespace and `use`s where `at` is.
    fn regionAt(p: *const P, at: usize) Region {
        const list = p.regions.items;
        var lo: usize = 0;
        var hi: usize = list.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (list[mid].start <= at) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) .{ .start = 0, .ns = "", .uses = &.{} } else list[lo - 1];
    }

    /// `namespace A.B;` for the rest of the file, or `namespace A.B { .. }`.
    fn namespaceDecl(p: *P, a: Anns) Error!void {
        const kw = p.advance();
        try p.allow(a, &.{ .x64, .x86 }, "a namespace");
        if (a.extra.len > 0) return p.fail(kw.start, "a namespace only takes [X86] or [X64]", .{});
        if (p.family != null) return p.fail(kw.start, "a family puts each game in its own namespace, so it can't have namespaces in it", .{});
        const n = try p.dottedName("the namespace's name");
        if (p.tok.tag == .semicolon) {
            _ = p.advance();
            if (p.blocks.items.len > 0) return p.fail(kw.start, "`namespace {s};` is for the whole file, so it can't go in a namespace's {{ }}", .{n});
            p.ns = n;
            p.implicit = false;
            p.ns_pointer_size = a.pointer_size;
        } else {
            _ = try p.expect(.l_brace, "';' or '{{'");
            // Written at the top of a file that didn't say its namespace, it's the one it names
            const outer = if (p.blocks.items.len == 0 and p.implicit) "" else p.ns;
            try p.blocks.append(p.arena, .{ .ns = p.ns, .pointer_size = p.ns_pointer_size });
            p.ns = try p.qualify(outer, n);
            if (a.pointer_size) |size| p.ns_pointer_size = size;
        }
        try p.pushRegion();
    }

    fn endFile(p: *P) Error!void {
        if (p.blocks.items.len > 0) return p.fail(p.tok.start, "namespace {s} needs a '}}'", .{p.ns});
        p.ns = "";
        p.ns_pointer_size = null;
        p.family = null;
    }

    /// A file's own namespace from the options, till it says otherwise.
    fn startFile(p: *P, file_name: []const u8) void {
        p.ns = p.opts.namespaceOf(file_name);
        p.implicit = true;
    }

    fn registered(p: *const P, ns: []const u8) ?Namespace {
        for (p.opts.namespaces) |n| if (std.mem.eql(u8, n.name, ns)) return n;
        return null;
    }

    fn takes(p: *const P, ns: []const u8, ann: []const u8) bool {
        const n = p.registered(ns) orelse return p.opts.any_namespace;
        const list = n.annotations orelse return true;
        for (list) |a| if (std.mem.eql(u8, a, ann)) return true;
        return false;
    }

    fn useNamespace(p: *P, list: *List([]const u8), at: usize, ns: []const u8) Error!void {
        if (p.registered(ns) == null and !p.opts.any_namespace) return p.fail(at, "there's no namespace '{s}'. Tools register theirs", .{ns});
        for (list.all()) |u| if (std.mem.eql(u8, u, ns)) return;
        try list.append(p, ns);
    }

    // Annotations

    fn anns(p: *P) Error!Anns {
        var a: Anns = .{};
        var extra: List(Schema.Annotation) = .{};
        var entries: List(Entry) = .{};
        var marks: List(u32) = .{};
        // `[]T` is a slice type, not an annotation
        while (p.tok.tag == .l_bracket and p.peek().tag != .r_bracket) {
            _ = p.advance();
            while (true) {
                try p.annEntry(&entries, &marks);
                if (p.tok.tag == .comma) {
                    _ = p.advance();
                    continue;
                }
                _ = try p.expect(.r_bracket, "',' or ']'");
                break;
            }
        }
        try p.settle(&a, &extra, entries.all(), marks.all());
        a.extra = try extra.done(p);
        return a;
    }

    /// One annotation, maybe for one game like `Cs3: 0x40`, or a game on its own, saying it has it.
    fn annEntry(p: *P, entries: *List(Entry), marks: *List(u32)) Error!void {
        var game: ?u32 = null;
        if (p.isKeyword("Only") and p.peek().tag == .l_paren) return p.onlyIn(marks);
        if (p.tok.tag == .ident) {
            const next = p.peek().tag;
            const n = p.text(p.tok);
            if (next == .colon) {
                const tok = p.advance();
                const f = p.currentFamily() orelse return p.fail(tok.start, "values for one game, like '{s}: ..', only go in a family", .{n});
                const i = p.gameIndex(n) orelse return p.fail(tok.start, "{s} has no game {s}", .{ f.name, n });
                _ = p.advance();
                game = i;
            } else if (next != .l_paren and next != .dot and p.gameIndex(n) != null) {
                return p.fail(p.tok.start, "for only some games, write [Only({s})]", .{n});
            }
        }
        const at = p.tok.start;
        var one: Anns = .{};
        var ex: List(Schema.Annotation) = .{};
        try p.annotation(&one, &ex);
        const core_kind: ?Core = for (one.at, 0..) |x, i| {
            if (x != null) break @fromBackingInt(@intCast(i));
        } else null;
        if (game != null and core_kind != null and (core_kind.? == .x64 or core_kind.? == .x86))
            return p.fail(at, "a game's [X86] or [X64] goes in its family, like 'family F {{ Game [X86] }}'", .{});
        try entries.append(p, .{ .game = game, .core = core_kind, .anns = one, .extra = if (ex.all().len > 0) ex.all()[0] else null });
    }

    /// `Only(Cs3, Cs4)`: it's only in those of the family's games.
    fn onlyIn(p: *P, marks: *List(u32)) Error!void {
        const kw = p.advance();
        const f = p.currentFamily() orelse return p.fail(kw.start, "[Only] lists a family's games, so it goes in a family", .{});
        if (marks.all().len > 0) return p.fail(kw.start, "there's already an [Only]", .{});
        _ = try p.expect(.l_paren, "'('");
        while (true) {
            const tok = try p.expect(.ident, "a game's name");
            const n = p.text(tok);
            const i = p.gameIndex(n) orelse return p.fail(tok.start, "{s} has no game {s}", .{ f.name, n });
            for (marks.all()) |m| if (m == i) return p.fail(tok.start, "{s} is already listed", .{n});
            try marks.append(p, i);
            if (p.tok.tag != .comma) break;
            _ = p.advance();
        }
        _ = try p.expect(.r_paren, "',' or ')'");
    }

    /// The entries for the game being read: its own, else the ones for every game. It doesn't have what
    /// only some games give values for, or what lists games without it.
    fn settle(p: *P, a: *Anns, extra: *List(Schema.Annotation), entries: []const Entry, marks: []const u32) Error!void {
        const here = p.game;
        if (marks.len > 0) if (here) |g| {
            if (std.mem.indexOfScalar(u32, marks, g) == null) a.absent = true;
        };
        for (entries) |e| {
            if (e.game) |g| {
                if (g != here) continue;
            } else if (here) |g| {
                if (p.kindFor(entries, e, g)) continue;
            }
            try p.apply(a, extra, e);
        }
        const g = here orelse return;
        for (entries) |e| {
            if (e.game == null) continue;
            const default = for (entries) |o| {
                if (o.game == null and p.sameKind(o, e)) break true;
            } else false;
            if (!default and !p.kindFor(entries, e, g)) a.absent = true;
        }
    }

    /// Whether game `g` has its own of `e`'s kind.
    fn kindFor(p: *const P, entries: []const Entry, e: Entry, g: u32) bool {
        for (entries) |o| if (o.game == g and p.sameKind(o, e)) return true;
        return false;
    }

    fn sameKind(p: *const P, x: Entry, y: Entry) bool {
        if (x.core) |c| return if (y.core) |d| kindOf(c) == kindOf(d) else false;
        if (y.core != null) return false;
        const ax = x.extra.?;
        const ay = y.extra.?;
        return std.mem.eql(u8, ax.namespace, ay.namespace) and std.mem.eql(u8, p.groupOf(ax), p.groupOf(ay));
    }

    /// Calling conventions are one kind, and so are [X64] and [X86].
    fn kindOf(c: Core) Core {
        if (c.conv() != null) return .cdecl;
        return if (c == .x86) .x64 else c;
    }

    /// The first of the group a tool's annotation stands in with, or its own name.
    fn groupOf(p: *const P, a: Schema.Annotation) []const u8 {
        const n = p.registered(a.namespace) orelse return a.name;
        for (n.groups) |group| for (group) |member| if (std.mem.eql(u8, member, a.name)) return group[0];
        return a.name;
    }

    fn apply(p: *P, a: *Anns, extra: *List(Schema.Annotation), e: Entry) Error!void {
        if (e.extra) |x| return extra.append(p, x);
        const c = e.core.?;
        const i = @backingInt(c);
        const at = e.anns.at[i].?;
        if (c.conv() != null) {
            if (a.conv != null) return p.fail(at, "there's already a calling convention", .{});
        } else if (c == .x64 or c == .x86) {
            if (a.pointer_size != null) return p.fail(at, "there's already an [X64] or [X86]", .{});
        } else if (a.has(c)) {
            return if (c == .offset) p.fail(at, "there's already an offset", .{}) else p.fail(at, "there's already a [{s}]", .{c.name()});
        }
        a.at[i] = at;
        switch (c) {
            .offset => a.offset = e.anns.offset,
            .size => a.size = e.anns.size,
            .bit => a.bit = e.anns.bit,
            .virtual => a.virtual = e.anns.virtual,
            .x64, .x86 => a.pointer_size = e.anns.pointer_size,
            .root => {},
            else => a.conv = e.anns.conv,
        }
    }

    fn annotation(p: *P, a: *Anns, extra: *List(Schema.Annotation)) Error!void {
        const tok = p.tok;
        if (tok.tag == .number) {
            if (a.has(.offset)) return p.fail(tok.start, "there's already an offset", .{});
            a.offset = try p.number(usize, "an offset");
            a.at[@backingInt(Core.offset)] = tok.start;
            return;
        }
        const first = try p.name("an annotation");
        var ns: []const u8 = "";
        var n = first;
        if (p.tok.tag == .dot) {
            _ = p.advance();
            ns = first;
            n = try p.name("the annotation's name");
        }
        if (ns.len == 0) if (Core.of(n)) |c| return p.core(a, c, tok);

        if (ns.len > 0) {
            if (p.registered(ns) == null and !p.opts.any_namespace) return p.fail(tok.start, "there's no namespace '{s}'. Tools register theirs", .{ns});
            if (!p.takes(ns, n)) return p.fail(tok.start, "there's no [{s}.{s}]", .{ ns, n });
        } else {
            for (p.uses) |u| if (p.takes(u, n)) {
                if (ns.len > 0) return p.fail(tok.start, "[{s}] could be {s}.{s} or {s}.{s}. Write the one you mean", .{ n, ns, n, u, n });
                ns = u;
            };
            if (ns.len == 0) return p.fail(tok.start, "there's no [{s}]. The core ones are Offset, Size, Bit, Virtual, X64, X86, Root, Only and the calling conventions. Others need their namespace, like [wraith.{s}], or a `use`", .{ n, n });
        }
        const list = if (p.tok.tag == .l_paren) try p.argList() else &.{};
        try extra.append(p, .{ .namespace = ns, .name = n, .args = list, .at = @intCast(tok.start) });
    }

    fn core(p: *P, a: *Anns, c: Core, tok: Token) Error!void {
        if (a.has(c)) return p.fail(tok.start, "there's already a [{s}]", .{c.name()});
        a.at[@backingInt(c)] = tok.start;
        if (c.conv()) |conv| {
            if (a.conv != null) return p.fail(tok.start, "there's already a calling convention", .{});
            a.conv = conv;
            return;
        }
        if (c == .x64 or c == .x86) {
            if (a.pointer_size != null) return p.fail(tok.start, "there's already an [X64] or [X86]", .{});
            a.pointer_size = if (c == .x64) 8 else 4;
            return;
        }
        if (c == .root) return;
        _ = try p.expect(.l_paren, "'('");
        switch (c) {
            .offset => a.offset = try p.number(usize, "an offset"),
            .size => a.size = try p.number(usize, "a size"),
            .bit => a.bit = try p.number(u16, "a bit"),
            .virtual => a.virtual = try p.number(usize, "a vtable slot"),
            else => unreachable,
        }
        _ = try p.expect(.r_paren, "')'");
    }

    fn argList(p: *P) Error![]const Schema.Arg {
        _ = try p.expect(.l_paren, "'('");
        var list: List(Schema.Arg) = .{};
        while (p.tok.tag != .r_paren) {
            try list.append(p, try p.arg());
            if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_paren) return p.unexpected("',' or ')'");
        }
        _ = p.advance();
        return list.done(p);
    }

    fn arg(p: *P) Error!Schema.Arg {
        switch (p.tok.tag) {
            .string => return .{ .string = try p.string("a string") },
            .minus, .number => return switch (try p.literal()) {
                .int => |n| .{ .int = n },
                .float => |f| .{ .float = f },
                else => unreachable,
            },
            .ident => {
                const n = p.text(p.advance());
                if (p.tok.tag == .l_paren) return .{ .call = .{ .name = n, .args = try p.argList() } };
                return .{ .ident = n };
            },
            else => return p.unexpected("a number, a string or a name"),
        }
    }

    fn allow(p: *P, a: Anns, allowed: []const Core, what: []const u8) Error!void {
        outer: for (a.at, 0..) |at, i| {
            const pos = at orelse continue;
            for (allowed) |ok| if (@backingInt(ok) == i) continue :outer;
            const which: Core = @fromBackingInt(@intCast(i));
            return p.fail(pos, "{s} can't have [{s}]", .{ what, which.name() });
        }
    }

    // Types

    /// A type's name, like `Player`, `Scene.Object` or `StdVector<Item*>`. Generics stay as written till resolved.
    fn namedType(p: *P, comptime what: []const u8) Error![]const u8 {
        const start = p.tok.start;
        const n = try p.dottedName(what);
        if (p.tok.tag != .lt) return n;
        _ = p.advance();
        var args: List(Ref) = .{};
        while (true) {
            try args.append(p, try p.typeRef());
            if (p.tok.tag != .comma) break;
            _ = p.advance();
        }
        const close = try p.expect(.gt, "',' or '>'");
        const written = p.source[start..close.end];
        const gop = try p.generic_uses.getOrPut(p.arena, written);
        if (!gop.found_existing) gop.value_ptr.* = .{ .name = n, .args = try args.done(p) };
        return written;
    }
    fn typeRef(p: *P) Error!Ref {
        var r = try p.typeNoResult();
        if (p.tok.tag == .bang) {
            _ = p.advance();
            const ok = try p.box(Ref, r);
            r = .{ .result = .{ .ok = ok, .err = try p.dottedName("an error set's name, like 'T!LoadError'") } };
        }
        return r;
    }

    fn typeNoResult(p: *P) Error!Ref {
        if (p.tok.tag == .question) {
            _ = p.advance();
            return .{ .optional = try p.box(Ref, try p.typeNoResult()) };
        }
        if (p.tok.tag == .l_bracket) {
            _ = p.advance();
            _ = try p.expect(.r_bracket, "']' for a slice. Arrays go after the type, like u8[4]");
            return .{ .slice = try p.box(Ref, try p.typeNoResult()) };
        }
        if (p.isKeyword("fn")) {
            _ = p.advance();
            const params = try p.paramList();
            const ret = try p.typeRef();
            return .{ .func = try p.box(Schema.Signature, .{ .params = params, .ret = ret }) };
        }
        const t = try p.namedType("a type");
        var r: Ref = if (std.meta.stringToEnum(Schema.Prim, t)) |prim| .{ .prim = prim } else .{ .named = t };
        while (true) switch (p.tok.tag) {
            .star => {
                _ = p.advance();
                const child = try p.box(Ref, r);
                r = .{ .pointer = child };
            },
            .l_bracket => {
                if (p.peek().tag == .r_bracket) return p.fail(p.tok.start, "a slice's [] goes in front, like []u8", .{});
                _ = p.advance();
                // `T[count]` takes its length from a field
                const count: ?[]const u8 = if (p.tok.tag == .ident) p.text(p.advance()) else null;
                const len = if (count == null) try p.number(usize, "an array length, or the field with it") else 0;
                _ = try p.expect(.r_bracket, "']'");
                const child = try p.box(Ref, r);
                r = .{ .array = .{ .len = len, .child = child, .count = count } };
            },
            else => break,
        };
        return r;
    }

    fn paramList(p: *P) Error![]const Schema.Param {
        _ = try p.expect(.l_paren, "'(' and the parameters");
        var list: List(Schema.Param) = .{};
        while (p.tok.tag != .r_paren) {
            const at = p.tok.start;
            const keep = p.isKeyword("keep");
            if (keep) _ = p.advance();
            const inout = p.isKeyword("inout");
            if (inout) _ = p.advance();
            const plain = try p.typeRef();
            // Crosses as a pointer to it, which the callee can change, or null for `inout ?T`
            const ty: Ref = if (!inout) plain else if (plain == .optional)
                .{ .optional = try p.box(Ref, .{ .pointer = plain.optional }) }
            else
                .{ .pointer = try p.box(Ref, plain) };
            const n = try p.name("the parameter's name");
            try list.append(p, .{ .name = n, .type = ty, .at = @intCast(at), .keep = keep, .inout = inout });
            if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_paren) return p.unexpected("',' or ')'");
        }
        _ = p.advance();
        return list.done(p);
    }

    const Literal = Schema.Constant.Value;

    fn literal(p: *P) Error!Literal {
        if (p.isKeyword("true") or p.isKeyword("false")) return .{ .bool = p.text(p.advance())[0] == 't' };
        if (p.tok.tag == .string) return .{ .string = try p.string("a string") };
        const negative = p.tok.tag == .minus;
        if (negative) _ = p.advance();
        const tok = try p.expect(.number, "a value");
        const t = p.text(tok);
        const is_hex = t.len > 1 and (t[1] == 'x' or t[1] == 'X');
        if (!is_hex and (std.mem.indexOfAny(u8, t, ".eE") != null)) {
            const f = std.fmt.parseFloat(f64, t) catch return p.fail(tok.start, "'{s}' isn't a number", .{t});
            return .{ .float = if (negative) -f else f };
        }
        const n = std.fmt.parseInt(i128, t, 0) catch return p.fail(tok.start, "'{s}' isn't a number", .{t});
        return .{ .int = if (negative) -n else n };
    }

    /// A field's `= value`: a literal, an enum value's name, or `{ field: value, .. }` for a struct.
    fn defaultValue(p: *P) Error!Schema.Default {
        if (p.tok.tag == .l_brace) {
            _ = p.advance();
            var list: List(Schema.Default.Named) = .{};
            while (p.tok.tag != .r_brace) {
                const at = p.tok.start;
                const n = try p.name("a field's name");
                _ = try p.expect(.colon, "':'");
                try list.append(p, .{ .name = n, .value = try p.defaultValue(), .at = @intCast(at) });
                if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_brace) return p.unexpected("',' or '}}'");
            }
            _ = p.advance();
            return .{ .fields = try list.done(p) };
        }
        if (p.tok.tag == .ident and !p.isKeyword("true") and !p.isKeyword("false")) return .{ .name = p.text(p.advance()) };
        return switch (try p.literal()) {
            inline else => |v, tag| @unionInit(Schema.Default, @tagName(tag), v),
        };
    }

    // Declarations

    /// The `use`s at the top of a file, or of each file in a bundle, after a tool's own.
    fn uses_(p: *P) Error!void {
        var uses: List([]const u8) = .{};
        var type_uses: List([]const u8) = .{};
        for (p.opts.uses) |u| try p.useNamespace(&uses, 0, u);
        // Like C#'s `global using`, at the same level as the file's own
        for (p.opts.global_uses) |u| if (p.declared_namespaces.contains(u)) try type_uses.append(p, u);
        while (p.isKeyword("use")) {
            const at = p.advance().start;
            const ns = try p.dottedName("a namespace");
            if (p.declared_namespaces.contains(ns)) {
                try type_uses.append(p, ns);
                // A tool's too if it registered it
                if (p.registered(ns) != null) try p.useNamespace(&uses, at, ns);
            } else try p.useNamespace(&uses, at, ns);
            _ = try p.expect(.semicolon, "';'");
        }
        p.uses = try uses.done(p);
        p.type_uses = try type_uses.done(p);
        try p.pushRegion();
    }

    fn file(p: *P) Error!Schema {
        if (p.isKeyword("file")) try p.fileMarker() else p.startFile("");
        try p.uses_();
        const first_uses = p.uses;

        var l: Lists = .{};
        while (p.tok.tag != .eof) {
            // The end of a `namespace X { }`
            if (p.tok.tag == .r_brace and p.blocks.items.len > 0) {
                _ = p.advance();
                const b = p.blocks.pop().?;
                p.ns = b.ns;
                p.ns_pointer_size = b.pointer_size;
                try p.pushRegion();
                continue;
            }
            const family = p.currentFamily() orelse {
                try p.declaration(&l);
                continue;
            };
            if (p.isKeyword("file")) {
                try p.declaration(&l);
                continue;
            }
            // Read once for each game, in its namespace
            const start = p.tok;
            const outer = p.ns;
            for (family.games, 0..) |g, i| {
                p.tok = start;
                p.game = @intCast(i);
                p.ns = try p.qualify(try p.qualify(family.namespace, family.name), g.name);
                try p.declaration(&l);
            }
            p.game = null;
            p.ns = outer;
        }
        try p.endFile();
        const families = try p.arena.dupe(Schema.Family, p.families.items);
        for (families, p.family_names.items) |*f, names| {
            const games = try p.arena.dupe(Schema.Family.Game, f.games);
            for (games, names) |*g, n| {
                g.names = n.names.items;
                g.members = n.members.items;
            }
            f.games = games;
        }
        return .{
            .pointer_size = p.opts.pointer_size,
            .uses = first_uses,
            .types = try l.types.done(p),
            .traits = try l.traits.done(p),
            .impls = try l.impls.done(p),
            .constants = try l.constants.done(p),
            .functions = try l.functions.done(p),
            .statics = try l.statics.done(p),
            .families = families,
        };
    }

    const Lists = struct {
        types: List(Schema.Type) = .{},
        traits: List(Schema.Trait) = .{},
        impls: List(Schema.Impl) = .{},
        constants: List(Schema.Constant) = .{},
        functions: List(Schema.Method) = .{},
        statics: List(Schema.Static) = .{},
    };

    /// One declaration, or a namespace, family or file starting. Dropped if it's for the other pointer
    /// size, a family's game being read doesn't have it, or the options don't keep that game.
    fn declaration(p: *P, l: *Lists) Error!void {
        var a = try p.anns();
        if (p.isKeyword("namespace")) return p.namespaceDecl(a);
        if (p.game != null and p.isKeyword("impl")) return p.fail(p.tok.start, "impls don't go in a family yet", .{});
        const game_size = if (p.game) |g| p.currentFamily().?.games[g].pointer_size else null;
        const only = a.pointer_size orelse game_size orelse p.ns_pointer_size;
        a.at[@backingInt(Core.x64)] = null;
        a.at[@backingInt(Core.x86)] = null;
        const before: [7]usize = .{ l.types.all().len, l.traits.all().len, l.impls.all().len, l.constants.all().len, l.functions.all().len, l.statics.all().len, p.templates.items.len };
        try p.declarationBody(l, a);
        if (p.game != null and !a.absent) try p.noteNames(l, before);
        const dropped = if (p.game) |g| !p.currentFamily().?.games[g].kept else false;
        if (a.absent or dropped or (only != null and only.? != p.opts.pointer_size)) {
            l.types.truncate(before[0]);
            l.traits.truncate(before[1]);
            l.impls.truncate(before[2]);
            l.constants.truncate(before[3]);
            l.functions.truncate(before[4]);
            l.statics.truncate(before[5]);
            p.templates.shrinkRetainingCapacity(before[6]);
        }
    }

    /// What a family's game declared, without its namespace, even when this build drops it.
    fn noteNames(p: *P, l: *const Lists, before: [7]usize) Error!void {
        const names = &p.family_names.items[p.family.?][p.game.?];
        const skip = p.ns.len + 1;
        for (l.types.all()[before[0]..]) |t| {
            if (t.nested) continue;
            try p.noteType(names, t, skip);
        }
        for (p.templates.items[before[6]..]) |t| try p.noteType(names, t.type, skip);
        for (l.traits.all()[before[1]..]) |t| try names.names.append(p.arena, t.name[skip..]);
        for (l.constants.all()[before[3]..]) |k| try names.names.append(p.arena, k.name[skip..]);
        for (l.functions.all()[before[4]..]) |f| try names.names.append(p.arena, f.name[skip..]);
        for (l.statics.all()[before[5]..]) |v| try names.names.append(p.arena, v.name[skip..]);
    }

    fn noteType(p: *P, names: *GameNames, t: Schema.Type, skip: usize) Error!void {
        const leaf = t.name[skip..];
        try names.names.append(p.arena, leaf);
        const st = switch (t.kind) {
            .@"struct", .@"union" => |st| st,
            else => return,
        };
        for (st.fields) |f| try names.members.append(p.arena, try p.dotted(leaf, f.name));
        for (st.methods) |m| try names.members.append(p.arena, try p.dotted(leaf, m.name));
        for (st.statics) |v| try names.members.append(p.arena, try p.dotted(leaf, v.name));
        for (st.constants) |k| try names.members.append(p.arena, try p.dotted(leaf, k.name));
    }

    fn declarationBody(p: *P, l: *Lists, a: Anns) Error!void {
        if (p.isKeyword("struct") or p.isKeyword("union")) {
            var params: []const []const u8 = &.{};
            const t = try p.structDef(a, &l.types, &params);
            if (params.len > 0) {
                try p.templates.append(p.arena, .{ .type = t, .params = params });
            } else try l.types.append(p, t);
        } else if (p.isKeyword("family")) {
            try p.familyUse(a);
        } else if (p.isKeyword("enum")) {
            try l.types.append(p, try p.enumDef(a));
        } else if (p.isKeyword("bitfield")) {
            try l.types.append(p, try p.bitfieldDef(a));
        } else if (p.isKeyword("error")) {
            try l.types.append(p, try p.errorDef(a));
        } else if (p.isKeyword("opaque")) {
            const kw = p.advance();
            try p.allow(a, &.{}, "an opaque type");
            const n = try p.declName(try p.name("the type's name"));
            _ = try p.expect(.semicolon, "';'");
            try l.types.append(p, .{ .name = n, .at = @intCast(kw.start), .annotations = a.extra, .kind = .@"opaque" });
        } else if (p.isKeyword("fn")) {
            // A named function type, like `fn void Task(u32 id);`
            const kw = p.advance();
            try p.allow(a, &convs, "a function type");
            const ret = try p.typeRef();
            const n = try p.declName(try p.name("the function type's name"));
            const params = try p.paramList();
            _ = try p.expect(.semicolon, "';'");
            try l.types.append(p, .{ .name = n, .at = @intCast(kw.start), .annotations = a.extra, .kind = .{ .func = .{ .params = params, .ret = ret, .conv = a.conv orelse .c } } });
        } else if (p.isKeyword("trait")) {
            try l.traits.append(p, try p.traitDef(a));
        } else if (p.isKeyword("impl")) {
            try l.impls.append(p, try p.implDef(a));
        } else if (p.isKeyword("const")) {
            try l.constants.append(p, try p.constDef(a, true));
        } else if (p.isKeyword("file")) {
            // The next file in a bundle, with its own `use`s
            try p.allow(a, &.{}, "a file");
            try p.endFile();
            try p.fileMarker();
            try p.uses_();
        } else if (p.isKeyword("use")) {
            return p.fail(p.tok.start, "`use` goes at the top of the file, before anything else", .{});
        } else if (p.isKeyword("static")) {
            // A global in existing code, like `[Sig("..")] static Player* player;`
            const at = p.advance().start;
            const ty = try p.typeRef();
            const n = try p.declName(try p.name("the static's name"));
            try l.statics.append(p, try p.gameStatic(a, ty, n, at));
        } else if (p.tok.tag == .ident or p.tok.tag == .question) {
            // A function in existing code, like `[Sig("..")] i32 spawn(u32 kind);`
            const at = p.tok.start;
            const ret = try p.typeRef();
            const n = try p.declName(try p.name("the function's name"));
            if (p.tok.tag != .l_paren) return p.fail(at, "expected struct, union, enum, bitfield, error, opaque, fn, trait, impl, const, static, namespace or a function like 'i32 spawn(u32 kind);'", .{});
            try l.functions.append(p, try p.gameMethod(a, ret, n, at, false, true));
        } else {
            return p.unexpected("struct, union, enum, bitfield, error, opaque, fn, trait, impl, const, static, namespace, family or a function");
        }
    }

    /// `file "name.sal";`, which a bundle puts before each file.
    fn fileMarker(p: *P) Error!void {
        _ = p.advance();
        const marked = try p.expect(.string, "the file's name, in quotes");
        _ = try p.expect(.semicolon, "';'");
        p.startFile(unquote(p.text(marked)));
    }

    /// A bundle's file name, which `bundle` keeps free of quotes and newlines.
    fn unquote(s: []const u8) []const u8 {
        return if (s.len >= 2) s[1 .. s.len - 1] else s;
    }

    /// A field's own bitfield goes in `types` too. A generic one's type parameters go in `params`.
    fn structDef(p: *P, a: Anns, types: *List(Schema.Type), params: *[]const []const u8) Error!Schema.Type {
        const is_union = p.isKeyword("union");
        const kw = p.advance();
        try p.allow(a, &.{.size}, if (is_union) "a union" else "a struct");
        const type_name = try p.declName(try p.name("the type's name"));
        if (p.tok.tag == .lt) {
            _ = p.advance();
            var list: List([]const u8) = .{};
            while (true) {
                const at = p.tok.start;
                const n = try p.name("a type parameter, like T");
                if (std.meta.stringToEnum(Schema.Prim, n) != null) return p.fail(at, "{s} is already a type, so pick another name for the parameter", .{n});
                for (list.all()) |o| if (std.mem.eql(u8, o, n)) return p.fail(at, "{s} already has a parameter {s}", .{ type_name, n });
                try list.append(p, n);
                if (p.tok.tag == .comma) {
                    _ = p.advance();
                    continue;
                }
                _ = try p.expect(.gt, "',' or '>'");
                break;
            }
            params.* = try list.done(p);
        }
        var s: Schema.Struct = .{};
        if (p.tok.tag == .colon) {
            if (is_union) return p.taggedDef(a, kw.start, type_name, params.*, types);
            _ = p.advance();
            s.base = try p.namedType("a base type");
        }
        _ = try p.expect(.l_brace, "'{{'");
        var fields: List(Schema.Field) = .{};
        var methods: List(Schema.Method) = .{};
        var statics: List(Schema.Static) = .{};
        var constants: List(Schema.Constant) = .{};
        while (p.tok.tag != .r_brace) {
            const fa = try p.anns();
            const at = p.tok.start;
            if (p.isKeyword("const")) {
                if (is_union) return p.fail(at, "{s}: a union only holds data", .{type_name});
                const k = try p.constDef(fa, false);
                if (!fa.absent) try constants.append(p, k);
                continue;
            }
            if (p.isKeyword("static")) {
                if (is_union) return p.fail(at, "{s}: a union only holds data", .{type_name});
                _ = p.advance();
                const ty = try p.typeRef();
                const n = try p.name("the static's name");
                if (p.tok.tag == .l_paren) {
                    const m = try p.gameMethod(fa, ty, n, at, true, true);
                    if (!fa.absent) try methods.append(p, m);
                } else {
                    const v = try p.gameStatic(fa, ty, n, at);
                    if (!fa.absent) try statics.append(p, v);
                }
                continue;
            }
            const ty = try p.typeRef();
            const n = try p.name("the field's name");
            if (p.tok.tag == .l_paren) {
                if (is_union) return p.fail(at, "{s}: a union only holds data", .{type_name});
                const m = try p.gameMethod(fa, ty, n, at, true, false);
                if (!fa.absent) try methods.append(p, m);
                continue;
            }
            try p.allow(fa, if (is_union) &.{} else &.{.offset}, if (is_union) "a union field" else "a field");
            const offset = if (fa.has(.offset)) fa.offset else Schema.Type.auto;
            if (p.tok.tag == .l_brace) {
                // Its own bitfield, like `u8 flags { bool alive; [Bit(4)] bool dead; }`
                const backing: ?Schema.Prim = switch (ty) {
                    .prim => |prim| if (prim.isInt() and !prim.isSigned()) prim else null,
                    else => null,
                };
                if (backing == null) return p.fail(at, "{s}.{s}: a field with bits is an unsigned int, not {f}", .{ type_name, n, ty });
                const bits_name = try p.dotted(type_name, n);
                const members = try p.bitsBody(bits_name);
                if (fa.absent) continue;
                try types.append(p, .{ .name = bits_name, .at = @intCast(at), .nested = true, .kind = .{ .bitfield = .{ .backing = backing.?, .members = members } } });
                try fields.append(p, .{ .name = n, .type = .{ .named = bits_name }, .offset = offset, .at = @intCast(at), .annotations = fa.extra });
                continue;
            }
            const default: ?*const Schema.Default = if (p.tok.tag == .equal) blk: {
                if (is_union) return p.fail(p.tok.start, "{s}.{s}: a union's fields share their memory, so they have no default", .{ type_name, n });
                _ = p.advance();
                break :blk try p.box(Schema.Default, try p.defaultValue());
            } else null;
            _ = try p.expect(.semicolon, "';'");
            if (!fa.absent) try fields.append(p, .{ .name = n, .type = ty, .offset = offset, .at = @intCast(at), .annotations = fa.extra, .default = default });
        }
        _ = p.advance();
        p.optionalSemicolon();
        if (try p.instanceOf(a, type_name, is_union)) |v| try statics.append(p, v);
        s.fields = try fields.done(p);
        s.methods = try methods.done(p);
        s.statics = try statics.done(p);
        s.constants = try constants.done(p);
        return .{
            .name = type_name,
            .at = @intCast(kw.start),
            .size = if (a.has(.size)) a.size else Schema.Type.auto,
            .annotations = a.extra,
            .kind = if (is_union) .{ .@"union" = s } else .{ .@"struct" = s },
        };
    }

    /// `union Shape : Kind { Circle circle; void none; }`, after its name, as a struct of its `tag` and a nested `payload` union.
    fn taggedDef(p: *P, a: Anns, start: usize, type_name: []const u8, params: []const []const u8, types: *List(Schema.Type)) Error!Schema.Type {
        if (params.len > 0) return p.fail(start, "{s}: a tagged union can't be generic", .{type_name});
        try p.allow(a, &.{}, "a tagged union");
        _ = p.advance();
        const tag = try p.namedType("the enum naming its members");
        _ = try p.expect(.l_brace, "'{{'");
        var members: List(Schema.Field) = .{};
        var held: List(Schema.Field) = .{};
        while (p.tok.tag != .r_brace) {
            const fa = try p.anns();
            try p.allow(fa, &.{}, "a tagged union's member");
            if (fa.absent) return p.fail(p.tok.start, "a tagged union's members are in every game", .{});
            const at = p.tok.start;
            const ty = try p.typeRef();
            const n = try p.name("the member's name");
            _ = try p.expect(.semicolon, "';'");
            const f: Schema.Field = .{ .name = n, .type = ty, .at = @intCast(at) };
            try members.append(p, f);
            if (!(ty == .prim and ty.prim == .void)) try held.append(p, f);
        }
        _ = p.advance();
        p.optionalSemicolon();
        var fields: List(Schema.Field) = .{};
        try fields.append(p, .{ .name = "tag", .type = .{ .named = tag }, .offset = Schema.Type.auto, .at = @intCast(start) });
        const held_done = try held.done(p);
        if (held_done.len > 0) {
            const payload = try p.dotted(type_name, Schema.payload_name);
            try types.append(p, .{ .name = payload, .at = @intCast(start), .nested = true, .kind = .{ .@"union" = .{ .fields = held_done } } });
            try fields.append(p, .{ .name = "payload", .type = .{ .named = payload }, .offset = Schema.Type.auto, .at = @intCast(start) });
        }
        return .{
            .name = type_name,
            .at = @intCast(start),
            .annotations = a.extra,
            .kind = .{ .@"struct" = .{ .fields = try fields.done(p), .tagged = .{ .tag = tag, .members = try members.done(p) } } },
        };
    }

    /// A function in existing code, after its return type and name. A struct's can be `[Virtual(n)]`.
    fn gameMethod(p: *P, a: Anns, ret: Ref, n: []const u8, at: usize, in_struct: bool, static: bool) Error!Schema.Method {
        try p.allow(a, if (in_struct and !static) &(convs ++ [_]Core{.virtual}) else &convs, if (static and in_struct) "a static method" else if (in_struct) "a method" else "a function");
        const params = try p.paramList();
        _ = try p.expect(.semicolon, "';'");
        return .{
            .name = n,
            // MSVC's methods take `this` in ecx on x86
            .signature = .{ .params = params, .ret = ret, .conv = a.conv orelse if (in_struct and !static and p.opts.pointer_size == 4) .thiscall else .c },
            .static = static or !in_struct,
            .virtual = if (a.has(.virtual)) a.virtual else null,
            .at = @intCast(at),
            .annotations = a.extra,
        };
    }

    /// `Type.instance` for a struct tagged with one of `opts.instances`.
    fn instanceOf(p: *P, a: Anns, type_name: []const u8, is_union: bool) Error!?Schema.Static {
        for (a.extra, 0..) |ann, i| for (p.opts.instances) |tag| {
            if (!std.mem.eql(u8, ann.namespace, tag.namespace) or !std.mem.eql(u8, ann.name, tag.name)) continue;
            if (is_union) return p.fail(ann.at, "[{s}] goes on a struct, and {s} is a union", .{ tag.name, type_name });
            const annotations = try p.arena.dupe(Schema.Annotation, a.extra);
            annotations[i].name = tag.as;
            const self = try p.arena.create(Ref);
            self.* = .{ .named = type_name };
            return .{ .name = "instance", .type = .{ .pointer = self }, .at = ann.at, .annotations = annotations };
        };
        return null;
    }

    /// A global in existing code, after its type and name.
    fn gameStatic(p: *P, a: Anns, ty: Ref, n: []const u8, at: usize) Error!Schema.Static {
        try p.allow(a, &.{}, "a static");
        _ = try p.expect(.semicolon, "';' or '(' and its parameters");
        return .{ .name = n, .type = ty, .at = @intCast(at), .annotations = a.extra };
    }

    fn backingType(p: *P, comptime example: []const u8) Error!Schema.Prim {
        _ = try p.expect(.colon, "':' and its backing type, like '" ++ example ++ "'");
        const tok = try p.expect(.ident, "a backing type");
        const prim = std.meta.stringToEnum(Schema.Prim, p.text(tok));
        if (prim == null or !prim.?.isInt()) return p.fail(tok.start, "a backing type is an int, not {s}", .{p.text(tok)});
        return prim.?;
    }

    fn enumDef(p: *P, a: Anns) Error!Schema.Type {
        const kw = p.advance();
        try p.allow(a, &.{}, "an enum");
        const type_name = try p.declName(try p.name("the type's name"));
        const backing = try p.backingType("enum Job : u8");
        _ = try p.expect(.l_brace, "'{{'");
        var values: List(Schema.Enum.Value) = .{};
        var next: i128 = 0;
        while (p.tok.tag != .r_brace) {
            const at = p.tok.start;
            const n = try p.name("a value's name");
            if (p.tok.tag == .equal) {
                _ = p.advance();
                next = try p.int("a value");
            }
            try values.append(p, .{ .name = n, .value = next, .at = @intCast(at) });
            next += 1;
            if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_brace) return p.unexpected("',' or '}}'");
        }
        _ = p.advance();
        p.optionalSemicolon();
        return .{ .name = type_name, .at = @intCast(kw.start), .annotations = a.extra, .kind = .{ .@"enum" = .{ .backing = backing, .values = try values.done(p) } } };
    }

    fn bitfieldDef(p: *P, a: Anns) Error!Schema.Type {
        const kw = p.advance();
        try p.allow(a, &.{}, "a bitfield");
        const type_name = try p.declName(try p.name("the type's name"));
        const backing = try p.backingType("bitfield Flags : u32");
        if (backing.isSigned()) return p.fail(kw.start, "{s}: a bitfield's backing type is unsigned", .{type_name});
        return .{ .name = type_name, .at = @intCast(kw.start), .annotations = a.extra, .kind = .{ .bitfield = .{ .backing = backing, .members = try p.bitsBody(type_name) } } };
    }

    fn bitsBody(p: *P, type_name: []const u8) Error![]const Schema.Bits {
        _ = try p.expect(.l_brace, "'{{'");
        var members: List(Schema.Bits) = .{};
        var next: u16 = 0;
        while (p.tok.tag != .r_brace) {
            const ma = try p.anns();
            try p.allow(ma, &.{.bit}, "a bitfield member");
            const type_tok = p.tok;
            const ty = try p.dottedName("a type: bool, an unsigned int or an enum");
            const n = try p.name("the member's name");
            var width: ?u16 = null;
            if (p.tok.tag == .colon) {
                _ = p.advance();
                width = try p.number(u16, "a width in bits");
            }
            _ = try p.expect(.semicolon, "';'");

            var member: Schema.Bits.Member = undefined;
            var bits: u16 = undefined;
            if (std.meta.stringToEnum(Schema.Prim, ty)) |prim| {
                if (prim == .bool) {
                    member = .bool;
                    bits = width orelse 1;
                } else if (prim.isInt() and !prim.isSigned()) {
                    member = .uint;
                    const max: u16 = @intCast(prim.size(p.opts.pointer_size) * 8);
                    bits = width orelse max;
                    if (bits > max) return p.fail(type_tok.start, "{s}.{s}: a {s} is {d} bits, not {d}", .{ type_name, n, ty, max, bits });
                } else {
                    return p.fail(type_tok.start, "{s}.{s}: a bitfield member is a bool, an unsigned int or an enum, not {s}", .{ type_name, n, ty });
                }
            } else {
                member = .{ .@"enum" = ty };
                bits = width orelse return p.fail(type_tok.start, "{s}.{s}: an enum member needs a width, like '{s} {s} : 4;'", .{ type_name, n, ty, n });
            }
            if (bits == 0) return p.fail(type_tok.start, "{s}.{s} needs at least one bit", .{ type_name, n });
            const bit = if (ma.has(.bit)) ma.bit else next;
            if (ma.absent) continue;
            try members.append(p, .{ .name = n, .bit = bit, .bits = bits, .type = member, .at = @intCast(type_tok.start) });
            next = bit +| bits;
        }
        _ = p.advance();
        p.optionalSemicolon();
        return members.done(p);
    }

    fn errorDef(p: *P, a: Anns) Error!Schema.Type {
        const kw = p.advance();
        try p.allow(a, &.{}, "an error set");
        const type_name = try p.declName(try p.name("the error set's name"));
        _ = try p.expect(.l_brace, "'{{'");
        var errors: List(Schema.ErrorSet.Error) = .{};
        var next: u32 = 1;
        while (p.tok.tag != .r_brace) {
            const at = p.tok.start;
            const n = try p.name("an error's name");
            if (p.tok.tag == .equal) {
                _ = p.advance();
                next = try p.number(u32, "an error code");
            }
            try errors.append(p, .{ .name = n, .code = next, .at = @intCast(at) });
            next +|= 1;
            if (p.tok.tag == .comma) _ = p.advance() else if (p.tok.tag != .r_brace) return p.unexpected("',' or '}}'");
        }
        _ = p.advance();
        p.optionalSemicolon();
        return .{ .name = type_name, .at = @intCast(kw.start), .annotations = a.extra, .kind = .{ .@"error" = .{ .errors = try errors.done(p) } } };
    }

    fn traitDef(p: *P, a: Anns) Error!Schema.Trait {
        const kw = p.advance();
        try p.allow(a, &.{.root}, "a trait");
        const trait_name = try p.declName(try p.name("the trait's name"));
        var bases: List([]const u8) = .{};
        if (p.tok.tag == .colon) {
            _ = p.advance();
            while (true) {
                try bases.append(p, try p.namedType("a base trait"));
                if (p.tok.tag != .comma) break;
                _ = p.advance();
            }
        }
        _ = try p.expect(.l_brace, "'{{'");
        var methods: List(Schema.Method) = .{};
        while (p.tok.tag != .r_brace) {
            const ma = try p.anns();
            const at = p.tok.start;
            try p.allow(ma, &convs, "a method");
            if (ma.absent) return p.fail(at, "a trait's methods are in every game", .{});
            var static = false;
            var is_async = false;
            while (true) {
                if (p.isKeyword("static")) {
                    if (static) return p.fail(p.tok.start, "there's already a `static`", .{});
                    static = true;
                } else if (p.isKeyword("async")) {
                    if (is_async) return p.fail(p.tok.start, "there's already an `async`", .{});
                    is_async = true;
                } else break;
                _ = p.advance();
            }
            const ret = try p.typeRef();
            const n = try p.name("the method's name");
            if (p.tok.tag != .l_paren) return p.fail(at, "{s}.{s}: a trait only has methods, like '{f} {s}();'. Data goes in a struct", .{ trait_name, n, ret, n });
            const params = try p.paramList();
            _ = try p.expect(.semicolon, "';'");
            try methods.append(p, .{
                .name = n,
                .signature = .{ .params = params, .ret = ret, .conv = ma.conv orelse .c },
                .static = static,
                .async = is_async,
                .at = @intCast(at),
                .annotations = ma.extra,
            });
        }
        _ = p.advance();
        p.optionalSemicolon();
        return .{ .name = trait_name, .at = @intCast(kw.start), .bases = try bases.done(p), .methods = try methods.done(p), .annotations = a.extra, .root = a.has(.root) };
    }

    fn implDef(p: *P, a: Anns) Error!Schema.Impl {
        const kw = p.advance();
        try p.allow(a, &convs, "an impl");
        const trait = try p.namedType("the trait's name");
        if (!p.isKeyword("for")) return p.unexpected("'for' and a struct, like 'impl Damageable for Player'");
        _ = p.advance();
        const for_type = try p.namedType("the struct's name");
        var items: List(Schema.Item) = .{};
        if (p.tok.tag == .semicolon) {
            _ = p.advance();
        } else {
            _ = try p.expect(.l_brace, "'{{' or ';'");
            while (p.tok.tag != .r_brace) try items.append(p, try p.implItem());
            _ = p.advance();
            p.optionalSemicolon();
        }
        return .{ .trait = trait, .@"for" = for_type, .items = try items.done(p), .conv = a.conv, .at = @intCast(kw.start), .annotations = a.extra };
    }

    fn implItem(p: *P) Error!Schema.Item {
        const ia = try p.anns();
        const at = p.tok.start;
        const n = try p.name("a method's name");
        var source: Schema.Source = undefined;
        if (p.tok.tag == .equal) {
            _ = p.advance();
            try p.allow(ia, &.{}, "a method mapped with '='");
            if (p.isKeyword("field")) {
                _ = p.advance();
                const first = try p.expect(.ident, "a field's name");
                var end = first.end;
                while (p.tok.tag == .dot) {
                    _ = p.advance();
                    end = (try p.expect(.ident, "a field's name")).end;
                }
                source = .{ .field = p.source[first.start..end] };
            } else if (p.isKeyword("fn")) {
                _ = p.advance();
                source = .{ .alias = try p.name("a method's name") };
            } else return p.unexpected("'field' or 'fn', like 'health = field hp;'");
        } else {
            try p.allow(ia, &(convs ++ [_]Core{.virtual}), "an impl's method");
            source = if (ia.has(.virtual))
                .{ .virtual = ia.virtual }
            else if (ia.extra.len > 0)
                .external
            else
                return p.fail(at, "{s} needs to say where it is: [Virtual(n)], a tool's annotation, '= field f' or '= fn other'. Leave it out if the struct doesn't have it", .{n});
        }
        _ = try p.expect(.semicolon, "';'");
        return .{ .method = n, .source = source, .conv = ia.conv, .at = @intCast(at), .annotations = ia.extra };
    }

    /// `const u32 max = 4;`, or a whole number per game like a field's offset: `[4, Cs3: 8] const u32 max;`.
    fn constDef(p: *P, a: Anns, top: bool) Error!Schema.Constant {
        _ = p.advance();
        try p.allow(a, &.{.offset}, "a constant");
        const at = p.tok.start;
        const ty = try p.typeRef();
        const leaf = try p.name("the constant's name");
        const n = if (top) try p.declName(leaf) else leaf;
        const value: Literal = if (a.has(.offset)) blk: {
            if (p.tok.tag == .equal) return p.fail(p.tok.start, "{s} has its value in [..] already", .{leaf});
            break :blk .{ .int = a.offset };
        } else if (a.absent and p.tok.tag == .semicolon) .{ .int = 0 } else blk: {
            _ = try p.expect(.equal, "'=' and its value, or the value in [..] before it");
            break :blk try p.literal();
        };
        _ = try p.expect(.semicolon, "';'");
        return .{ .name = n, .type = ty, .value = value, .at = @intCast(at), .annotations = a.extra };
    }

    // Lookups

    /// `types` sorted by name, for `Schema.findType`.
    fn typeOrder(p: *P, types: []const Schema.Type) Error![]const u32 {
        const order = try p.arena.alloc(u32, types.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, types, struct {
            fn lessThan(ts: []const Schema.Type, a: u32, b: u32) bool {
                return std.mem.lessThan(u8, ts[a].name, ts[b].name);
            }
        }.lessThan);
        return order;
    }

    // Resolving names

    const Known = enum { type, trait, template };

    /// Template parameters and what they stand for, in a generic's instance.
    const Subst = struct {
        params: []const []const u8 = &.{},
        args: []const Ref = &.{},
    };

    /// Every name as the full name of what it means where written, with a type for each generic use.
    fn resolve(p: *P, s: *Schema) Error!void {
        var r: Resolver = .{ .p = p };
        try r.types.appendSlice(p.arena, s.types);
        for (s.types) |t| try r.known.put(p.arena, t.name, .type);
        for (s.traits) |t| {
            const gop = try r.known.getOrPut(p.arena, t.name);
            if (!gop.found_existing) gop.value_ptr.* = .trait;
        }
        for (p.templates.items, 0..) |t, i| {
            const gop = try r.known.getOrPut(p.arena, t.type.name);
            if (gop.found_existing) return p.fail(t.type.at, "there's already something named {s}", .{t.type.name});
            gop.value_ptr.* = .template;
            try r.template_index.put(p.arena, t.type.name, @intCast(i));
        }
        const declared = r.types.items.len;
        for (0..declared) |i| {
            const t = r.types.items[i];
            const done = try r.typeDef(t, typeScope(p.declRegion(t.at, t.name), t.name), .{});
            r.types.items[i] = done;
        }
        const traits = try p.arena.dupe(Schema.Trait, s.traits);
        for (traits) |*t| {
            const region = p.declRegion(t.at, t.name);
            const bases = try p.arena.alloc([]const u8, t.bases.len);
            for (t.bases, bases) |b, *out| out.* = try r.name(b, region, .{}, t.at);
            t.bases = bases;
            const inside = typeScope(region, t.name);
            const methods = try p.arena.dupe(Schema.Method, t.methods);
            for (methods) |*m| m.signature = try r.signature(m.signature, inside, .{}, m.at);
            t.methods = methods;
        }
        const impls = try p.arena.dupe(Schema.Impl, s.impls);
        for (impls) |*im| {
            const region = p.regionAt(im.at);
            im.trait = try r.name(im.trait, region, .{}, im.at);
            im.@"for" = try r.name(im.@"for", region, .{}, im.at);
        }
        const functions = try p.arena.dupe(Schema.Method, s.functions);
        for (functions) |*f| f.signature = try r.signature(f.signature, p.declRegion(f.at, f.name), .{}, f.at);
        const statics = try p.arena.dupe(Schema.Static, s.statics);
        for (statics) |*v| v.type = try r.ref(v.type, p.declRegion(v.at, v.name), .{}, v.at);
        s.types = r.types.items;
        s.traits = traits;
        s.impls = impls;
        s.functions = functions;
        s.statics = statics;
        for (s.types, 0..) |t, i| {
            const gop = try p.index.getOrPut(p.arena, t.name);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
        }
    }

    const Resolver = struct {
        p: *P,
        types: std.ArrayList(Schema.Type) = .empty,
        known: std.StringHashMapUnmanaged(Known) = .empty,
        template_index: std.StringHashMapUnmanaged(u32) = .empty,
        /// Instances being made inside each other.
        depth: usize = 0,

        const max_depth = 64;

        fn box(r: *Resolver, value: Ref) Error!*const Ref {
            return r.p.box(Ref, value);
        }

        fn typeDef(r: *Resolver, t: Schema.Type, region: Region, subst: Subst) Error!Schema.Type {
            var out = t;
            switch (t.kind) {
                .@"struct", .@"union" => |st| {
                    var done = st;
                    if (st.base) |b| done.base = try r.name(b, region, subst, t.at);
                    const fields = try r.p.arena.dupe(Schema.Field, st.fields);
                    for (fields) |*f| f.type = try r.ref(f.type, region, subst, f.at);
                    done.fields = fields;
                    const methods = try r.p.arena.dupe(Schema.Method, st.methods);
                    for (methods) |*m| m.signature = try r.signature(m.signature, region, subst, m.at);
                    done.methods = methods;
                    const statics = try r.p.arena.dupe(Schema.Static, st.statics);
                    for (statics) |*v| v.type = try r.ref(v.type, region, subst, v.at);
                    done.statics = statics;
                    if (st.tagged) |tg| {
                        const members = try r.p.arena.dupe(Schema.Field, tg.members);
                        // A void member has nothing to resolve
                        for (members) |*m| if (!(m.type == .prim and m.type.prim == .void)) {
                            m.type = try r.ref(m.type, region, subst, m.at);
                        };
                        done.tagged = .{ .tag = try r.name(tg.tag, region, subst, t.at), .members = members };
                    }
                    out.kind = if (t.kind == .@"union") .{ .@"union" = done } else .{ .@"struct" = done };
                },
                .bitfield => |b| {
                    const members = try r.p.arena.dupe(Schema.Bits, b.members);
                    for (members) |*m| switch (m.type) {
                        .@"enum" => |n| m.type = .{ .@"enum" = try r.name(n, region, subst, m.at) },
                        else => {},
                    };
                    out.kind = .{ .bitfield = .{ .backing = b.backing, .members = members } };
                },
                .func => |sig| out.kind = .{ .func = try r.signature(sig, region, subst, t.at) },
                else => {},
            }
            return out;
        }

        fn signature(r: *Resolver, sig: Schema.Signature, region: Region, subst: Subst, at: usize) Error!Schema.Signature {
            var out = sig;
            const params = try r.p.arena.dupe(Schema.Param, sig.params);
            for (params) |*q| q.type = try r.ref(q.type, region, subst, if (q.at != 0) q.at else at);
            out.params = params;
            out.ret = try r.ref(sig.ret, region, subst, at);
            return out;
        }

        fn ref(r: *Resolver, x: Ref, region: Region, subst: Subst, at: usize) Error!Ref {
            return switch (x) {
                .prim => x,
                .named => |n| {
                    for (subst.params, subst.args) |param, value| if (std.mem.eql(u8, param, n)) return value;
                    return .{ .named = try r.name(n, region, subst, at) };
                },
                .pointer => |c| .{ .pointer = try r.box(try r.ref(c.*, region, subst, at)) },
                .slice => |c| .{ .slice = try r.box(try r.ref(c.*, region, subst, at)) },
                .optional => |c| .{ .optional = try r.box(try r.ref(c.*, region, subst, at)) },
                .array => |a| {
                    var out = a;
                    out.child = try r.box(try r.ref(a.child.*, region, subst, at));
                    return .{ .array = out };
                },
                .result => |res| .{ .result = .{ .ok = try r.box(try r.ref(res.ok.*, region, subst, at)), .err = try r.name(res.err, region, subst, at) } },
                .func => |sig| .{ .func = try r.p.box(Schema.Signature, try r.signature(sig.*, region, subst, at)) },
            };
        }

        /// The full name `written` means where written, making a generic's instance if new. Left as is if unknown, for checking to report.
        fn name(r: *Resolver, written: []const u8, region: Region, subst: Subst, at: usize) Error![]const u8 {
            const p = r.p;
            if (p.generic_uses.get(written)) |g| {
                const full = try r.lookup(g.name, region, true, at) orelse {
                    if (try r.lookup(g.name, region, false, at)) |found| return p.fail(at, "{s} isn't generic, so it doesn't take types", .{found});
                    return p.fail(at, "there's no generic type named {s}", .{g.name});
                };
                const template = &p.templates.items[r.template_index.get(full).?];
                if (g.args.len != template.params.len) return p.fail(at, "{s} takes {d} type{s}, not {d}", .{ full, template.params.len, if (template.params.len == 1) "" else "s", g.args.len });
                const args = try p.arena.alloc(Ref, g.args.len);
                var spelled: std.ArrayList(u8) = .empty;
                try spelled.print(p.arena, "{s}<", .{full});
                for (g.args, args, 0..) |written_arg, *out, i| {
                    out.* = try r.ref(written_arg, region, subst, at);
                    try spelled.print(p.arena, "{s}{f}", .{ if (i > 0) ", " else "", out.* });
                }
                try spelled.append(p.arena, '>');
                if (r.known.getKey(spelled.items)) |key| return key;
                const instance = try spelled.toOwnedSlice(p.arena);
                try r.instantiate(template, args, instance, at);
                return instance;
            }
            if (try r.lookup(written, region, false, at)) |found| return found;
            if (try r.lookup(written, region, true, at)) |found| return p.fail(at, "{s} is generic, so it needs its types, like {s}<..>", .{ found, written });
            return written;
        }

        /// A generic's type for `args`, named `instance`, at the end of `types`.
        fn instantiate(r: *Resolver, template: *const Template, args: []const Ref, instance: []const u8, at: usize) Error!void {
            const p = r.p;
            if (r.depth >= max_depth) return p.fail(at, "{s} makes types from itself without end", .{template.type.name});
            r.depth += 1;
            defer r.depth -= 1;
            try r.known.put(p.arena, instance, .type);
            var t = template.type;
            t.name = instance;
            // Its place, kept while what it uses is made
            const i = r.types.items.len;
            try r.types.append(p.arena, t);
            const done = try r.typeDef(t, p.declRegion(template.type.at, template.type.name), .{ .params = template.params, .args = args });
            r.types.items[i] = done;
        }

        /// The namespace it's in and the ones around it first, then the top, then `use`s.
        fn lookup(r: *Resolver, written: []const u8, region: Region, template: bool, at: usize) Error!?[]const u8 {
            var buf: [1024]u8 = undefined;
            var ns = region.ns;
            while (true) {
                const candidate = if (ns.len == 0) written else std.fmt.bufPrint(&buf, "{s}.{s}", .{ ns, written }) catch written;
                if (r.match(candidate, template)) |key| return key;
                if (ns.len == 0) break;
                ns = ns[0 .. std.mem.lastIndexOfScalar(u8, ns, '.') orelse 0];
            }
            var found: ?[]const u8 = null;
            for (region.uses) |u| {
                const candidate = std.fmt.bufPrint(&buf, "{s}.{s}", .{ u, written }) catch continue;
                const key = r.match(candidate, template) orelse continue;
                if (found) |other| if (!std.mem.eql(u8, other, key)) return r.p.fail(at, "{s} could be {s} or {s}. Write the one you mean", .{ written, other, key });
                found = key;
            }
            return found;
        }

        fn match(r: *Resolver, candidate: []const u8, template: bool) ?[]const u8 {
            const entry = r.known.getEntry(candidate) orelse return null;
            if ((entry.value_ptr.* == .template) != template) return null;
            return entry.key_ptr.*;
        }
    };

    // Layout

    const visiting = std.math.maxInt(u16);

    fn layout(p: *P, s: *Schema) Error!void {
        try p.layoutAll(s.*, @constCast(s.types));
    }

    fn layoutAll(p: *P, s: Schema, types: []Schema.Type) Error!void {
        var view = s;
        view.types = types;
        for (0..types.len) |i| try p.layoutType(view, types, i);
    }

    fn typeIndex(p: *const P, types: []const Schema.Type, n: []const u8) ?usize {
        if (p.index.count() > 0) return if (p.index.get(n)) |i| i else null;
        for (types, 0..) |t, i| if (std.mem.eql(u8, t.name, n)) return i;
        return null;
    }

    fn layoutType(p: *P, s: Schema, types: []Schema.Type, i: usize) Error!void {
        const t = &types[i];
        if (t.alignment == visiting) return p.fail(t.at, "{s} contains itself. Use a pointer", .{t.name});
        if (t.alignment != 0) return;
        const ps = s.pointer_size;
        switch (t.kind) {
            .@"enum" => |e| {
                t.size = e.backing.size(ps);
                t.alignment = @intCast(e.backing.alignment(ps));
            },
            .bitfield => |b| {
                t.size = b.backing.size(ps);
                t.alignment = @intCast(b.backing.alignment(ps));
            },
            .@"error", .@"opaque" => {
                t.size = 0;
                t.alignment = 1;
            },
            .func => {
                t.size = 2 * @as(usize, ps);
                t.alignment = ps;
            },
            .@"struct", .@"union" => |st| {
                const is_union = t.kind == .@"union";
                t.alignment = visiting;
                var cursor: usize = 0;
                var end: usize = 0;
                var max_align: usize = 1;
                if (st.base) |b| {
                    const bi = p.typeIndex(types, b) orelse return p.fail(t.at, "{s}'s base {s} isn't a type", .{ t.name, b });
                    if (types[bi].kind != .@"struct") return p.fail(t.at, "{s}'s base {s} isn't a struct", .{ t.name, b });
                    if (types[bi].alignment == visiting) return p.fail(t.at, "{s}'s bases go in a circle", .{t.name});
                    try p.layoutType(s, types, bi);
                    cursor = types[bi].size;
                    end = cursor;
                    max_align = types[bi].alignment;
                }
                var fields: List(Schema.Field) = .{};
                for (st.fields) |f| {
                    try p.layoutRef(s, types, f.type, f.at);
                    const m = s.memory(f.type) orelse return p.fail(f.at, "{s}.{s}: {s}", .{ t.name, f.name, P.whyNotMemory(f.type) });
                    var out = f;
                    if (is_union) {
                        out.offset = 0;
                    } else if (out.offset == Schema.Type.auto) {
                        out.offset = std.mem.alignForward(usize, cursor, m.alignment);
                    }
                    cursor = out.offset + m.size;
                    end = @max(end, cursor);
                    max_align = @max(max_align, m.alignment);
                    try fields.append(p, out);
                }
                var done = st;
                done.fields = try fields.done(p);
                t.kind = if (is_union) .{ .@"union" = done } else .{ .@"struct" = done };
                if (t.size == Schema.Type.auto) {
                    t.size = std.mem.alignForward(usize, end, max_align);
                } else if (t.size < end) {
                    return p.fail(t.at, "{s} is [Size(0x{x})], but its fields need 0x{x}", .{ t.name, t.size, end });
                }
                // Like Zig's extern struct, each field only counts as far as its offset and the size allow
                var a: usize = 1;
                var chain: ?*const Schema.Type = t;
                while (chain) |cur| : (chain = if (cur.kind == .@"struct") (if (cur.kind.@"struct".base) |b| &types[p.typeIndex(types, b).?] else null) else null) {
                    for (switch (cur.kind) {
                        .@"struct", .@"union" => |x| x.fields,
                        else => unreachable,
                    }) |f| a = @max(a, Schema.fitAlign((s.memory(f.type) orelse unreachable).alignment, f.offset, t.size));
                }
                t.alignment = @intCast(a);
            },
        }
    }

    fn whyNotMemory(r: Ref) []const u8 {
        return switch (r) {
            .named => "an opaque type only goes behind a pointer, and an error set after a '!'",
            .optional => "in memory, ? only goes on pointers, traits and fn types. Use a bool next to it",
            .result => "a result like 'T!E' is only for returns",
            .prim => "void is only for returns and pointers, like void*",
            .array => |a| whyNotMemory(a.child.*),
            else => "that can't be kept in memory",
        };
    }

    /// Lays out what `r` holds by value first.
    fn layoutRef(p: *P, s: Schema, types: []Schema.Type, r: Ref, at: usize) Error!void {
        switch (r) {
            .named => |n| {
                if (p.typeIndex(types, n)) |i| return p.layoutType(s, types, i);
                if (s.findTrait(n) == null) return p.fail(at, "there's no type or trait named {s}", .{n});
            },
            .array => |a| try p.layoutRef(s, types, a.child.*, at),
            .optional => |c| try p.layoutRef(s, types, c.*, at),
            else => {},
        }
    }
};
