//! A schema as a `.zig` file. Structs holding text or slices come as plain Zig at the top and the
//! wire layout under `raw`, and methods convert between them. Only needs `salamander_runtime`.

const std = @import("std");
const salamander_schema = @import("salamander_schema");
const lang = @import("salamander_lang");

const plan = salamander_schema.plan;

const Schema = salamander_schema.Schema;
const Ref = Schema.Ref;
/// A name as Zig has it, namespaces and generics flattened like `Schema.writeFlatName`.
fn id(n: []const u8) Id {
    return .{ .n = n };
}

const Id = struct {
    n: []const u8,

    pub fn format(self: Id, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // Only what's in a namespace or generic. Others keep their spelling, like an impl's label.
        if (std.mem.indexOfAny(u8, self.n, ".<") == null) return w.print("{f}", .{std.zig.fmtId(self.n)});
        var buf: [4096]u8 = undefined;
        var flat: std.Io.Writer = .fixed(&buf);
        Schema.writeFlatName(&flat, self.n) catch return error.WriteFailed;
        try w.print("{f}", .{std.zig.fmtId(flat.buffered())});
    }
};

pub const Error = std.Io.Writer.Error || error{ OutOfMemory, NameClash };

pub const Options = struct {
    /// Where it came from, for the header.
    label: []const u8 = "a .sal file",
    runtime: []const u8 = "salamander_runtime",
    /// What was parsed, so `aliases` can tell which file each thing's in.
    source: []const u8 = "",
    aliases: []const Alias = &.{},
};

/// Files whose names start with `prefix` come from Zig module `import`, with the same names. Structs are checked against the schema's layout.
pub const Alias = struct {
    prefix: []const u8,
    import: []const u8,
};

/// Two things Zig can't tell apart are `error.NameClash`.
pub fn write(gpa: std.mem.Allocator, s: Schema, w: *std.Io.Writer, options: Options, diagnostic: ?*Schema.Diagnostic) Error!void {
    var scratch: Schema.Diagnostic = .{};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var g: Gen = .{ .s = s, .w = w, .a = arena.allocator(), .diag = diagnostic orelse &scratch, .source = options.source, .aliases = options.aliases };
    try g.file(options);
}

const Gen = struct {
    s: Schema,
    w: *std.Io.Writer,
    a: std.mem.Allocator,
    diag: *Schema.Diagnostic,
    source: []const u8 = "",
    aliases: []const Alias = &.{},
    top: std.ArrayList([]const u8) = .empty,
    /// Every `addresses` function, for `resolve`.
    finds: std.ArrayList([]const u8) = .empty,
    /// Structs with a plain version, since they hold text or slices.
    lifted: std.ArrayList([]const u8) = .empty,
    /// Writing `raw`, where every name's qualified.
    in_raw: bool = false,
    /// What's in a namespace, so `Scene.Node` works as well as `Scene_Node`.
    members: std.ArrayList(Member) = .empty,

    const Member = struct {
        /// Like `Scene`, or a struct's name for what's declared inside it.
        parent: []const u8,
        /// Like `Node`.
        leaf: []const u8,
        /// Its flattened name at the top.
        target: []const u8,
    };

    const lastDot = Schema.namespaceEnd;

    fn addMember(g: *Gen, name: []const u8) Error!void {
        const dot = lastDot(name) orelse return;
        try g.members.append(g.a, .{ .parent = name[0..dot], .leaf = name[dot + 1 ..], .target = try g.typeName(name) });
    }

    fn isNamespace(g: *const Gen, path: []const u8) bool {
        for (g.members.items) |m| if (std.mem.eql(u8, m.parent, path) or (std.mem.startsWith(u8, m.parent, path) and m.parent.len > path.len and m.parent[path.len] == '.')) return true;
        return false;
    }

    /// Whether `path` is a struct, union or trait, whose members go in its own body.
    fn isRecord(g: *const Gen, path: []const u8) bool {
        if (g.s.findTrait(path) != null) return true;
        const t = g.s.findType(path) orelse return false;
        return t.kind == .@"struct" or t.kind == .@"union";
    }

    /// Every namespace's members, from the ones at the top.
    fn findMembers(g: *Gen) Error!void {
        for (g.s.types) |t| {
            if (t.nested) continue;
            try g.addMember(t.name);
            if (t.kind == .@"error") try g.addMember(try g.codeName(t.name));
        }
        for (g.s.traits) |t| try g.addMember(t.name);
        for (g.s.constants) |k| try g.addMember(k.name);
        for (g.s.functions) |f| try g.addMember(f.name);
        for (g.s.statics) |v| {
            try g.addMember(v.name);
            if (v.type == .pointer) try g.addMember(try std.fmt.allocPrint(g.a, "{s}OrFail", .{v.name}));
        }
        // A namespace that's also something else can only be a struct's, in its body
        for (g.members.items) |m| {
            var path = m.parent;
            while (true) {
                if (g.s.findType(path) != null or g.s.findTrait(path) != null or g.s.findConstant(path) != null) {
                    if (!g.isRecord(path)) {
                        g.diag.print("{s}: Zig can't have it be a namespace too, since only structs, unions and traits have room for what's in them", .{path});
                        return error.NameClash;
                    }
                }
                path = path[0 .. lastDot(path) orelse break];
            }
            const root = m.parent[0 .. std.mem.indexOfScalar(u8, m.parent, '.') orelse m.parent.len];
            if (!g.isRecord(root) and !contains(g.top.items, root)) try g.top.append(g.a, root);
        }
    }

    /// The game's code right in namespace `path`, like `Kai.addresses.spawn()` and `Kai.Fns.spawn`.
    fn namespaceCode(g: *Gen, path: []const u8, indent: []const u8) Error!void {
        const w = g.w;
        const s = g.s;
        var statics: usize = 0;
        var functions: usize = 0;
        for (s.statics) |v| statics += @intFromBool(inNamespace(v.name, path));
        for (s.functions) |f| functions += @intFromBool(inNamespace(f.name, path));
        if (statics + functions == 0) return;
        try w.print("{s}pub const addresses = struct {{\n", .{indent});
        for (s.statics) |v| if (inNamespace(v.name, path)) try w.print("{s}    pub const {f} = generated.addresses.{f};\n", .{ indent, id(v.name[path.len + 1 ..]), id(v.name) });
        for (s.functions) |f| if (inNamespace(f.name, path)) try w.print("{s}    pub const {f} = generated.addresses.{f};\n", .{ indent, id(f.name[path.len + 1 ..]), id(f.name) });
        try w.print("{s}}};\n", .{indent});
        if (functions == 0) return;
        try w.print("{s}pub const Fns = struct {{\n", .{indent});
        for (s.functions) |f| if (inNamespace(f.name, path)) try w.print("{s}    pub const {f} = generated.Fns.{f};\n", .{ indent, id(f.name[path.len + 1 ..]), id(f.name) });
        try w.print("{s}}};\n", .{indent});
    }

    fn inNamespace(name: []const u8, path: []const u8) bool {
        const end = lastDot(name) orelse return false;
        return std.mem.eql(u8, name[0..end], path);
    }

    /// `pub const Node = generated.Scene_Node;` for each of `path`'s, and its namespaces as structs.
    fn namespaceMembers(g: *Gen, path: []const u8, indent: []const u8, names: ?*std.ArrayList([]const u8)) Error!void {
        const w = g.w;
        var subs: std.ArrayList([]const u8) = .empty;
        for (g.members.items) |m| {
            if (std.mem.eql(u8, m.parent, path)) {
                if (names) |list| try g.claim(list, path, m.leaf);
                try w.print("{s}pub const {f} = generated.{f};\n", .{ indent, id(m.leaf), id(m.target) });
                continue;
            }
            // The namespace right under `path` that it's in
            if (path.len > 0 and !(std.mem.startsWith(u8, m.parent, path) and m.parent.len > path.len and m.parent[path.len] == '.')) continue;
            const rest = if (path.len == 0) m.parent else m.parent[path.len + 1 ..];
            const seg = rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
            const sub = if (path.len == 0) seg else try std.fmt.allocPrint(g.a, "{s}.{s}", .{ path, seg });
            // A struct's own go in its body
            if (g.isRecord(sub) or contains(subs.items, sub)) continue;
            try subs.append(g.a, sub);
        }
        // A family has a namespace, with one in it for each of its games, even an empty one
        for (g.s.families) |f| {
            const own = try g.familyNamespace(f);
            if (std.mem.eql(u8, own[0 .. lastDot(own) orelse 0], path) and !contains(subs.items, own)) try subs.append(g.a, own);
            for (f.games) |game| {
                if (!Schema.Family.builds(game, g.s.pointer_size)) continue;
                const ns = try g.gameNamespace(f, game);
                if (!std.mem.eql(u8, ns[0 .. lastDot(ns) orelse 0], path) or contains(subs.items, ns)) continue;
                try subs.append(g.a, ns);
            }
        }
        const inner = try std.fmt.allocPrint(g.a, "{s}    ", .{indent});
        if (path.len > 0 and !g.isRecord(path)) try g.namespaceCode(path, indent);
        for (g.s.families) |f| if (std.mem.eql(u8, try g.familyNamespace(f), path)) {
            if (names) |list| for ([_][]const u8{ "Game", "pointer_sizes", "Of", "has", "names", "members" }) |n| try g.claim(list, path, n);
            try g.familyDef(f, indent);
        };
        if (g.s.gameOf(try std.fmt.allocPrint(g.a, "{s}.x", .{path}))) |found| if (std.mem.eql(u8, try g.gameNamespace(found.family.*, found.game.*), path)) {
            if (names) |list| for ([_][]const u8{ "family", "game", "has" }) |n| try g.claim(list, path, n);
            const fam = try g.familyNamespace(found.family.*);
            try w.print(
                \\{s}pub const family = generated.{s};
                \\{s}pub const game: generated.{s}.Game = .{f};
                \\{s}/// Whether this game has `decl`, or its `member` unless that's null. Names no game has don't compile.
                \\{s}pub inline fn has(comptime decl: @TypeOf(.enum_literal), comptime member: anytype) bool {{
                \\{s}    return comptime generated.{s}.has(.{f}, decl, member);
                \\{s}}}
                \\
            , .{ indent, fam, indent, fam, id(found.game.name), indent, indent, indent, fam, id(found.game.name), indent });
        };
        for (subs.items) |sub| {
            const seg = sub[if (lastDot(sub)) |d| d + 1 else 0..];
            if (names) |list| try g.claim(list, path, seg);
            try w.print("{s}pub const {f} = struct {{\n", .{ indent, id(seg) });
            try g.namespaceMembers(sub, inner, null);
            try w.print("{s}}};\n", .{indent});
        }
    }

    fn familyNamespace(g: *Gen, f: Schema.Family) Error![]const u8 {
        var buf: [256]u8 = undefined;
        return g.a.dupe(u8, f.ownNamespace(&buf));
    }

    fn gameNamespace(g: *Gen, f: Schema.Family, game: Schema.Family.Game) Error![]const u8 {
        var buf: [256]u8 = undefined;
        return g.a.dupe(u8, f.namespaceOf(&buf, game));
    }

    /// A family's games, each one's namespace in this build, and `has`, which checks a name against them all. In its namespace.
    fn familyDef(g: *Gen, f: Schema.Family, indent: []const u8) Error!void {
        var out: std.Io.Writer.Allocating = .init(g.a);
        const w = &out.writer;
        try w.print("/// The games family {s} covers.\npub const Game = enum {{", .{f.name});
        for (f.games, 0..) |game, i| try w.print("{s}{f}", .{ if (i > 0) ", " else " ", id(game.name) });
        try w.writeAll(" };\n/// Each game's pointer size, null for either.\npub const pointer_sizes = [_]?u8{");
        for (f.games, 0..) |game, i| {
            try w.writeAll(if (i > 0) ", " else " ");
            if (game.pointer_size) |size| try w.print("{d}", .{size}) else try w.writeAll("null");
        }
        try w.writeAll(" };\n\n/// A game's namespace, or void in a build for the other pointer size.\npub fn Of(comptime game: Game) type {\n    return switch (game) {\n");
        for (f.games) |game| {
            if (Schema.Family.builds(game, g.s.pointer_size)) {
                const ns = try g.gameNamespace(f, game);
                try w.print("        .{f} => generated.{s},\n", .{ id(game.name), ns });
            } else try w.print("        .{f} => void,\n", .{id(game.name)});
        }
        try w.writeAll("    };\n}\n\n");
        for ([_][]const u8{ "names", "members" }) |which| {
            try w.print("const {s} = [_][]const []const u8{{\n", .{which});
            for (f.games) |game| {
                try w.writeAll("    &.{");
                const list = if (which[0] == 'n') game.names else game.members;
                for (list, 0..) |n, i| try w.print("{s}\"{s}\"", .{ if (i > 0) ", " else " ", n });
                try w.writeAll(if (list.len > 0) " },\n" else "},\n");
            }
            try w.writeAll("};\n");
        }
        try w.print(
            \\
            \\/// Whether `game` has `decl`, or its `member` unless that's null. Names no game has don't compile.
            \\pub inline fn has(comptime game: Game, comptime decl: @TypeOf(.enum_literal), comptime member: anytype) bool {{
            \\    return comptime blk: {{
            \\        @setEvalBranchQuota(1_000_000);
            \\        const whole = @TypeOf(member) == @TypeOf(null);
            \\        const full = if (whole) @tagName(decl) else @tagName(decl) ++ "." ++ @tagName(member);
            \\        const lists = if (whole) &names else &members;
            \\        var anywhere = false;
            \\        for (lists, 0..) |list, i| for (list) |n| if (std.mem.eql(u8, n, full)) {{
            \\            if (i == @intFromEnum(game)) break :blk true;
            \\            anywhere = true;
            \\        }};
            \\        if (!anywhere) @compileError("no game in {s} has " ++ full);
            \\        break :blk false;
            \\    }};
            \\}}
            \\
        , .{f.name});
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |line| {
            if (line.len == 0) {
                if (lines.peek() != null) try g.w.writeAll("\n");
                continue;
            }
            try g.w.print("{s}{s}\n", .{ indent, line });
        }
    }

    fn isLifted(g: *const Gen, n: []const u8) bool {
        return contains(g.lifted.items, n);
    }

    /// The module what's declared at `at` comes from, if its file's aliased.
    fn aliasOf(g: *const Gen, at: Schema.Pos) ?[]const u8 {
        if (g.aliases.len == 0) return null;
        const file_name = Schema.fileOf(g.source, at);
        for (g.aliases) |a| if (std.mem.startsWith(u8, file_name, a.prefix)) return a.import;
        return null;
    }

    /// `pub const T = @import("m").T;`, and for structs a check it's laid out as the schema says.
    fn aliasDef(g: *Gen, t: *const Schema.Type, import: []const u8) Error!void {
        const w = g.w;
        const n = try g.typeName(t.name);
        try w.print("pub const {f} = @import(\"{s}\").{f};\n", .{ id(n), import, id(n) });
        if (t.kind == .@"error") {
            const c = try g.codeName(t.name);
            try w.print("pub const {f} = @import(\"{s}\").{f};\n", .{ id(c), import, id(c) });
        }
        if (t.kind != .@"struct" and t.kind != .@"union") return;
        // The wire one, which plain structs have in `raw`
        const T = if (g.isLifted(t.name))
            try std.fmt.allocPrint(g.a, "@import(\"{s}\").raw.{f}", .{ import, id(n) })
        else
            try std.fmt.allocPrint(g.a, "{f}", .{id(n)});
        try w.print("comptime {{\n    if (@sizeOf({s}) != {d}) @compileError(\"salamander: {s} from {s} isn't {d} bytes like the schema says\");\n", .{ T, t.size, t.name, import, t.size });
        if (t.kind == .@"struct") {
            var it: plan.Slots = .init(g.s, t);
            while (it.next()) |slot| switch (slot) {
                .pad => {},
                .field => |f| try w.print("    if (@offsetOf({s}, \"{s}\") != {d}) @compileError(\"salamander: {s}.{s} from {s} isn't at {d} like the schema says\");\n", .{ T, f.field.name, f.field.offset, t.name, f.field.name, import, f.field.offset }),
            };
        }
        try w.writeAll("}\n");
    }

    /// Whether `r`'s plain type differs from its wire one.
    fn differs(g: *const Gen, r: Ref) bool {
        return switch (r) {
            .prim => |p| p == .string,
            .slice => true,
            .named => |n| g.isLifted(n),
            .array => |a| g.differs(a.child.*),
            .optional => |c| c.* != .pointer and g.differs(c.*),
            else => false,
        };
    }

    fn findLifted(g: *Gen) Error!void {
        var changed = true;
        while (changed) {
            changed = false;
            for (g.s.types) |t| {
                if (t.kind != .@"struct" or g.isLifted(t.name)) continue;
                // Plain Zig has a tagged union as a `union(enum)`
                if (t.kind.@"struct".tagged != null) {
                    try g.lifted.append(g.a, t.name);
                    changed = true;
                    continue;
                }
                for (t.kind.@"struct".fields) |f| if (g.differs(f.type)) {
                    try g.lifted.append(g.a, t.name);
                    changed = true;
                    break;
                };
            }
        }
    }

    /// Whether a parameter or return's plain type differs. Text and slices of what doesn't differ cross as they are.
    fn argDiffers(g: *const Gen, r: Ref) bool {
        return switch (r) {
            .prim => false,
            .slice => |c| g.differs(c.*),
            .optional => |c| c.* != .pointer and g.argDiffers(c.*),
            .result => |res| g.argDiffers(res.ok.*),
            else => g.differs(r),
        };
    }

    fn touches(g: *const Gen, sig: Schema.Signature) bool {
        for (sig.params) |p| if (g.argDiffers(p.type)) return true;
        return g.argDiffers(sig.ret);
    }

    fn file(g: *Gen, options: Options) Error!void {
        const s = g.s;
        try g.w.print(
            \\//! Generated by salamander from {s}. Don't edit it, it's written again every build.
            \\
            \\const rt = @import("{s}");
            \\const generated = @This();
            \\
        , .{ options.label, options.runtime });
        // Only layouts depend on pointer size, so a file of traits works for any
        const laid_out = for (s.types) |t| {
            if (t.kind == .@"struct" or t.kind == .@"union") break true;
        } else false;
        try g.w.writeAll("const std = @import(\"std\");\n");
        if (laid_out) try g.w.print(
            \\
            \\comptime {{
            \\    if (@sizeOf(usize) != {d}) @compileError("salamander: these types are for {d}-bit code");
            \\}}
            \\
        , .{ s.pointer_size, @as(usize, s.pointer_size) * 8 });

        for (plan.reserved) |n| try g.claim(&g.top, "", n);
        try g.claim(&g.top, "", "std");
        for (s.types) |t| {
            try g.claim(&g.top, "", try g.typeName(t.name));
            if (t.kind == .@"error") try g.claim(&g.top, "", try g.codeName(t.name));
        }
        for (s.traits) |t| try g.claim(&g.top, "", try g.typeName(t.name));
        for (s.constants) |k| try g.claim(&g.top, "", try g.typeName(k.name));
        for (s.functions) |f| try g.claim(&g.top, "", try g.typeName(f.name));
        for (s.statics) |v| {
            try g.claim(&g.top, "", try g.typeName(v.name));
            if (v.type == .pointer) try g.claim(&g.top, "", try g.typeName(try std.fmt.allocPrint(g.a, "{s}OrFail", .{v.name})));
        }
        if (s.functions.len + s.statics.len > 0) {
            try g.claim(&g.top, "", "addresses");
            if (s.functions.len > 0) try g.claim(&g.top, "", "Fns");
        }
        if (hasGameCode(s)) try g.claim(&g.top, "", "resolve");
        try g.claim(&g.top, "", "raw");
        try g.claim(&g.top, "", "generated");
        try g.findMembers();
        try g.findLifted();

        for (s.types) |*t| {
            try g.w.writeAll("\n");
            if (g.aliasOf(t.at)) |import| {
                try g.aliasDef(t, import);
                continue;
            }
            switch (t.kind) {
                .@"struct", .@"union" => if (g.isLifted(t.name)) try g.plainDef(t) else try g.structDef(t),
                .@"enum" => |e| {
                    try g.w.print("pub const {f} = ", .{id(try g.typeName(t.name))});
                    try g.enumBody(@intCast(e.backing.size(s.pointer_size) * 8), e.backing.isSigned(), e.values);
                    try g.w.writeAll(";\n");
                },
                .bitfield => try g.bitfieldDef(t),
                .@"error" => |e| try g.errorDef(t, e),
                .@"opaque" => try g.w.print("pub const {f} = opaque {{}};\n", .{id(t.name)}),
                .func => |sig| {
                    try g.w.print("pub const {f} = ", .{id(t.name)});
                    try g.fnValue(sig);
                    try g.w.writeAll(";\n");
                },
            }
        }
        if (s.constants.len > 0) try g.w.writeAll("\n");
        for (s.constants) |k| {
            if (g.aliasOf(k.at)) |import| {
                try g.w.print("pub const {f} = @import(\"{s}\").{f};\n", .{ id(k.name), import, id(k.name) });
            } else try g.constant(k);
        }
        for (s.traits) |*t| {
            if (g.aliasOf(t.at)) |import| {
                try g.w.print("\npub const {f} = @import(\"{s}\").{f};\n", .{ id(t.name), import, id(t.name) });
            } else try g.trait(t);
        }
        if (s.impls.len > 0) try g.impls();
        try g.globals();
        if (g.finds.items.len > 0) try g.resolveFn();
        if (g.members.items.len > 0 or s.families.len > 0) {
            try g.w.writeAll("\n// Namespaces, with what's in them\n");
            try g.namespaceMembers("", "", null);
        }
        try g.rawNamespace();
    }

    /// Every type as it crosses: the wire structs, and the rest as they are.
    fn rawNamespace(g: *Gen) Error!void {
        const w = g.w;
        try w.writeAll("\n/// Every type as it crosses, for implementing traits and passing tables around.\npub const raw = struct {\n");
        for (g.s.types) |*t| {
            const n = try g.typeName(t.name);
            if (g.isLifted(t.name)) {
                if (g.aliasOf(t.at)) |import| {
                    try w.print("pub const {f} = @import(\"{s}\").raw.{f};\n", .{ id(n), import, id(n) });
                    continue;
                }
                g.in_raw = true;
                defer g.in_raw = false;
                try g.structDef(t);
            } else {
                try w.print("pub const {f} = generated.{f};\n", .{ id(n), id(n) });
                if (t.kind == .@"error") {
                    const c = try g.codeName(t.name);
                    try w.print("pub const {f} = generated.{f};\n", .{ id(c), id(c) });
                }
            }
        }
        for (g.s.traits) |t| try w.print("pub const {f} = generated.{f};\n", .{ id(t.name), id(t.name) });
        try w.writeAll("};\n");
    }

    /// A struct with text or slices as plain Zig, with defaults.
    fn plainDef(g: *Gen, t: *const Schema.Type) Error!void {
        const w = g.w;
        if (t.kind.@"struct".tagged) |tg| return g.plainTagged(t, tg);
        try w.print("pub const {f} = struct {{\n", .{id(try g.typeName(t.name))});
        var names: std.ArrayList([]const u8) = .empty;
        var chain: std.ArrayList(*const Schema.Type) = .empty;
        var at: ?*const Schema.Type = t;
        while (at) |cur| : (at = g.s.baseOf(cur)) try chain.insert(g.a, 0, cur);
        for (chain.items) |cur| for (cur.kind.@"struct".fields) |f| {
            try g.claim(&names, t.name, f.name);
            try w.writeAll("    ");
            try g.fieldHead(true, f);
            try w.writeAll(" = ");
            try g.fieldDefault(true, f);
            try w.writeAll(",\n");
        };
        try g.structConstants(t, &names);
        try g.jsonHints(t, &names);
        try g.claim(&names, t.name, "salamander_raw");
        try w.print("    pub const salamander_raw = raw.{f};\n", .{id(try g.typeName(t.name))});
        try g.namespaceMembers(t.name, "    ", &names);
        try w.writeAll("};\n");
    }

    /// A struct's constants, like `pub const add_hp: u32 = 8;`.
    fn structConstants(g: *Gen, t: *const Schema.Type, names: *std.ArrayList([]const u8)) Error!void {
        const ks = t.kind.@"struct".constants;
        if (ks.len > 0) try g.w.writeAll("\n");
        for (ks) |k| {
            try g.claim(names, t.name, k.name);
            try g.w.writeAll("    ");
            try g.constant(k);
        }
    }

    /// A tagged union as a `union(enum)` with the same names.
    fn plainTagged(g: *Gen, t: *const Schema.Type, tg: Schema.Tagged) Error!void {
        const w = g.w;
        try w.print("pub const {f} = union(enum) {{\n", .{id(try g.typeName(t.name))});
        var names: std.ArrayList([]const u8) = .empty;
        for (tg.members) |m| {
            try g.claim(&names, t.name, m.name);
            try w.print("    {f}: ", .{id(m.name)});
            if (m.type == .prim and m.type.prim == .void) try w.writeAll("void") else try g.plainType(m.type);
            try w.writeAll(",\n");
        }
        try w.writeAll("\n");
        try g.claim(&names, t.name, "salamander_raw");
        try w.print("    pub const salamander_raw = raw.{f};\n", .{id(try g.typeName(t.name))});
        try g.namespaceMembers(t.name, "    ", &names);
        try w.writeAll("};\n");
    }

    /// Fields `rt.json` can't tell from their Zig type: `[]u8` is bytes, and `utf8[N]` is text.
    fn jsonHints(g: *Gen, t: *const Schema.Type, names: *std.ArrayList([]const u8)) Error!void {
        var text: std.ArrayList([]const u8) = .empty;
        var bytes: std.ArrayList([]const u8) = .empty;
        var at: ?*const Schema.Type = t;
        while (at) |cur| : (at = g.s.baseOf(cur)) for (cur.kind.@"struct".fields) |f| switch (jsonHint(f.type)) {
            .text => try text.append(g.a, f.name),
            .bytes => try bytes.append(g.a, f.name),
            .none => {},
        };
        if (text.items.len + bytes.items.len == 0) return;
        try g.claim(names, t.name, "salamander_json");
        const w = g.w;
        try w.writeAll("\n    pub const salamander_json = struct {\n");
        for ([_][]const u8{ "text", "bytes" }, [_][]const []const u8{ text.items, bytes.items }) |what, list| {
            if (list.len == 0) continue;
            try w.print("        pub const {s}: []const []const u8 = &.{{", .{what});
            for (list, 0..) |n, i| try w.print("{s} \"{s}\"", .{ if (i > 0) "," else "", n });
            try w.writeAll(" };\n");
        }
        try w.writeAll("    };\n");
    }

    fn jsonHint(r: Ref) enum { none, text, bytes } {
        var cur = r;
        var in: enum { none, slice, array } = .none;
        while (true) switch (cur) {
            .slice => |c| {
                in = .slice;
                cur = c.*;
            },
            .array => |arr| {
                in = .array;
                cur = arr.child.*;
            },
            .optional => |c| cur = c.*,
            .prim => |p| return switch (p) {
                .u8 => if (in == .slice) .bytes else .none,
                .utf8 => if (in == .array) .text else .none,
                else => .none,
            },
            else => return .none,
        };
    }

    fn plainType(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .prim => |p| if (p == .string) try g.w.writeAll("[]const u8") else try g.prim(p),
            .named => |n| if (g.isLifted(n)) try g.w.print("{f}", .{id(try g.typeName(n))}) else try g.named(n),
            .slice => |c| {
                try g.w.writeAll("[]const ");
                try g.plainType(c.*);
            },
            .array => |a| {
                try g.w.print("[{d}]", .{a.len});
                try g.plainType(a.child.*);
            },
            .optional => |c| if (c.* == .pointer) try g.memType(r) else try g.plainType(c.*),
            else => try g.memType(r),
        }
    }

    /// A field's `= value`, or its type's defaults, or zeroes.
    fn fieldDefault(g: *Gen, plain: bool, f: Schema.Field) Error!void {
        if (f.default) |d| return g.valueOf(plain, f.type, d.*, 0);
        if (g.hasDefaults(f.type, 0)) return g.structValue(plain, f.type.named, &.{}, 0);
        if (plain) return g.plainDefault(f.type);
        try g.w.writeAll("std.mem.zeroes(");
        try g.memType(f.type);
        try g.w.writeAll(")");
    }

    /// A struct with a default somewhere in it, so zeroes aren't its default.
    fn hasDefaults(g: *Gen, r: Ref, depth: usize) bool {
        if (r != .named or depth > g.s.types.len) return false;
        const t = g.s.findType(r.named) orelse return false;
        if (t.kind != .@"struct" or t.kind.@"struct".tagged != null) return false;
        var at: ?*const Schema.Type = t;
        while (at) |cur| : (at = g.s.baseOf(cur)) for (cur.kind.@"struct".fields) |f| {
            if (f.default != null or g.hasDefaults(f.type, depth + 1)) return true;
        };
        return false;
    }

    fn valueOf(g: *Gen, plain: bool, r: Ref, d: Schema.Default, depth: usize) Error!void {
        const w = g.w;
        switch (d) {
            .int => |n| try w.print("{d}", .{n}),
            .float => |x| try w.print("{d}", .{x}),
            .bool => |b| try w.writeAll(if (b) "true" else "false"),
            .string => |text| if (plain)
                try w.print("\"{f}\"", .{std.zig.fmtString(text)})
            else
                try w.print(".{{ .ptr = \"{f}\", .len = {d} }}", .{ std.zig.fmtString(text), text.len }),
            .name => |n| try w.print(".{f}", .{id(n)}),
            .fields => |given| try g.structValue(plain, r.named, given, depth),
        }
    }

    /// Every field of struct `name`, the ones in `given` as they say and the rest as their own defaults.
    fn structValue(g: *Gen, plain: bool, name: []const u8, given: []const Schema.Default.Named, depth: usize) Error!void {
        const w = g.w;
        const t = g.s.findType(name).?;
        try w.writeAll(".{ ");
        var chain: std.ArrayList(*const Schema.Type) = .empty;
        var at: ?*const Schema.Type = t;
        while (at) |cur| : (at = g.s.baseOf(cur)) try chain.insert(g.a, 0, cur);
        var first = true;
        for (chain.items) |cur| for (cur.kind.@"struct".fields) |f| {
            if (!first) try w.writeAll(", ");
            first = false;
            try w.print(".{f} = ", .{id(f.name)});
            const set = for (given) |x| {
                if (std.mem.eql(u8, x.name, f.name)) break x.value;
            } else null;
            if (set) |v| try g.valueOf(plain, f.type, v, depth + 1) else try g.fieldDefault(plain, f);
        };
        try w.writeAll(" }");
    }

    fn plainDefault(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .prim => |p| if (p == .string) return g.w.writeAll("\"\""),
            .slice => return g.w.writeAll("&.{}"),
            .named => |n| if (g.isLifted(n)) {
                // A tagged union's has to be one of its members, so it's its first
                if (g.s.findType(n)) |t| if (t.kind == .@"struct") if (t.kind.@"struct".tagged) |tg| if (tg.members.len > 0) {
                    const m = tg.members[0];
                    try g.w.print(".{{ .{f} = ", .{id(m.name)});
                    if (m.type == .prim and m.type.prim == .void) try g.w.writeAll("{}") else try g.plainDefault(m.type);
                    return g.w.writeAll(" }");
                };
                return g.w.writeAll(".{}");
            },
            .array => |a| if (g.differs(a.child.*)) {
                try g.w.writeAll("@splat(");
                try g.plainDefault(a.child.*);
                return g.w.writeAll(")");
            },
            else => {},
        }
        try g.w.writeAll("std.mem.zeroes(");
        try g.plainType(r);
        try g.w.writeAll(")");
    }

    /// A method's parameter as callers write it.
    fn plainParam(g: *Gen, r: Ref) Error!void {
        if (!g.argDiffers(r)) return g.paramType(r);
        switch (r) {
            .optional => |c| {
                try g.w.writeAll("?");
                try g.plainParam(c.*);
            },
            else => try g.plainType(r),
        }
    }

    fn plainReturn(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .result => |res| {
                try g.w.print("({f} || rt.Failure)!", .{id(res.err)});
                try g.plainReturn(res.ok.*);
            },
            else => if (g.argDiffers(r)) try g.plainParam(r) else try g.returnType(r),
        }
    }

    fn claim(g: *Gen, list: *std.ArrayList([]const u8), owner: []const u8, n: []const u8) Error!void {
        for (list.items) |o| if (std.mem.eql(u8, o, n)) {
            if (owner.len == 0) g.diag.print("{s}: Zig can't have two things called that at the top", .{n}) else g.diag.print("{s}.{s}: Zig can't have two things called that in one type", .{ owner, n });
            return error.NameClash;
        };
        try list.append(g.a, n);
    }

    fn typeName(g: *Gen, n: []const u8) Error![]const u8 {
        return Schema.flatName(g.a, n);
    }

    fn codeName(g: *Gen, n: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(g.a, "{s}" ++ plan.code_suffix, .{n});
    }

    // Types

    fn prim(g: *Gen, p: Schema.Prim) Error!void {
        try g.w.writeAll(switch (p) {
            .utf8 => "u8",
            .utf16 => "u16",
            .string => "rt.String",
            .object => "rt.AnyObject",
            .blob => "rt.Blob",
            .cstring => "?[*:0]const u8",
            .void => "anyopaque",
            else => @tagName(p),
        });
    }

    /// A wire type's name. Plain ones' wire versions are in `raw`, and inside it everything's qualified.
    fn named(g: *Gen, n: []const u8) Error!void {
        const prefix = if (g.in_raw or g.isLifted(n)) "raw." else "";
        try g.w.print("{s}{f}", .{ prefix, id(try g.typeName(n)) });
    }

    fn memType(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .prim => |p| try g.prim(p),
            .named => |n| try g.named(n),
            .pointer => |c| try g.pointerTo(c.*, true),
            .array => |a| {
                try g.w.print("[{d}]", .{a.len});
                try g.memType(a.child.*);
            },
            .slice => |c| {
                try g.w.writeAll("rt.Slice(");
                try g.memType(c.*);
                try g.w.writeAll(")");
            },
            .optional => |c| switch (c.*) {
                .pointer => |pc| try g.pointerTo(pc.*, true),
                else => try g.memType(c.*),
            },
            .func => |sig| try g.fnValue(sig.*),
            .result => unreachable,
        }
    }

    fn pointerTo(g: *Gen, c: Ref, nullable: bool) Error!void {
        if (nullable) try g.w.writeAll("?");
        if (c == .prim) switch (c.prim) {
            .utf8 => return g.w.writeAll("[*:0]u8"),
            .utf16 => return g.w.writeAll("[*:0]u16"),
            else => {},
        };
        try g.w.writeAll("*");
        try g.memType(c);
    }

    fn paramType(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .prim => |p| if (p == .string) try g.w.writeAll("[]const u8") else try g.prim(p),
            .pointer => |c| try g.pointerTo(c.*, false),
            .slice => |c| {
                try g.w.writeAll("[]const ");
                try g.memType(c.*);
            },
            .optional => |c| switch (c.*) {
                .pointer => |pc| try g.pointerTo(pc.*, true),
                .named => {
                    try g.w.writeAll("?");
                    if (g.s.isObject(c.*)) try g.memType(c.*) else try g.paramType(c.*);
                },
                else => {
                    try g.w.writeAll("?");
                    try g.paramType(c.*);
                },
            },
            else => try g.memType(r),
        }
    }

    fn returnType(g: *Gen, r: Ref) Error!void {
        switch (r) {
            .prim => |p| if (p == .void) try g.w.writeAll("void") else try g.paramType(r),
            .result => |res| {
                try g.w.print("({f} || rt.Failure)!", .{id(res.err)});
                try g.returnType(res.ok.*);
            },
            else => try g.paramType(r),
        }
    }

    /// `fn (f32, []const u8) bool`, without names so they can't shadow anything.
    fn fnType(g: *Gen, sig: Schema.Signature, is_async: bool) Error!void {
        try g.w.writeAll("fn (");
        for (sig.params, 0..) |p, i| {
            if (i > 0) try g.w.writeAll(", ");
            try g.paramType(p.type);
        }
        try g.w.writeAll(") ");
        try g.wrapAsync(sig.ret, is_async);
    }

    fn wrapAsync(g: *Gen, ret: Ref, is_async: bool) Error!void {
        if (is_async) try g.w.writeAll("rt.Promise(");
        try g.returnType(ret);
        if (!is_async) return;
        if (ret == .result) try g.w.print(", {f})", .{id(try g.codeName(ret.result.err))}) else try g.w.writeAll(", null)");
    }

    /// `.conv`, `.static` and `.Errors` after `.Fn`, when they aren't the defaults.
    fn methodExtras(g: *Gen, sig: Schema.Signature, static: bool, is_async: bool) Error!void {
        if (sig.conv != .c) try g.w.print(", .conv = .{t}", .{sig.conv});
        if (static) try g.w.writeAll(", .static = true");
        // An async method's errors go with its promise
        if (sig.ret == .result and !is_async) try g.w.print(", .Errors = {f}", .{id(try g.codeName(sig.ret.result.err))});
    }

    fn fnValue(g: *Gen, sig: Schema.Signature) Error!void {
        try g.w.writeAll("rt.Fn(.{ .name = \"fn\", .Fn = ");
        try g.fnType(sig, false);
        try g.methodExtras(sig, false, false);
        try g.w.print(", .sig = 0x{x:0>16} }})", .{Schema.signatureHash(sig)});
    }

    // Declarations

    fn structDef(g: *Gen, t: *const Schema.Type) Error!void {
        const w = g.w;
        try w.print("pub const {f} = extern {s} {{\n", .{ id(try g.typeName(t.name)), if (t.kind == .@"union") "union" else "struct" });
        var names: std.ArrayList([]const u8) = .empty;
        var counted: std.ArrayList(Counted) = .empty;
        var it: plan.Slots = .init(g.s, t);
        while (it.next()) |slot| switch (slot) {
            .pad => |p| if (t.kind == .@"union")
                try w.print("    _bytes: [0x{x}]u8,\n", .{p.len})
            else
                try w.print("    _pad_0x{x}: [0x{x}]u8 = @splat(0),\n", .{ p.offset, p.len }),
            .field => |f| {
                try g.claim(&names, t.name, f.field.name);
                if (f.field.type == .array) if (f.field.type.array.count) |n| try counted.append(g.a, .{ .field = f.field.name, .count = n, .child = f.field.type.array.child.*, .alignment = if (f.alignment < f.natural) f.alignment else null });
                try w.writeAll("    ");
                try g.fieldHead(false, f.field);
                if (f.alignment < f.natural) try w.print(" align({d})", .{f.alignment});
                // Its default, or zero like the comptime types, outside unions
                if (t.kind != .@"union") {
                    try w.writeAll(" = ");
                    try g.fieldDefault(false, f.field);
                }
                try w.writeAll(",\n");
            },
        };
        // `T[count]` fields are empty arrays, with these for what's there
        for (counted.items) |c| {
            const fn_name = try std.fmt.allocPrint(g.a, "{s}Slice", .{c.field});
            try g.claim(&names, t.name, fn_name);
            try w.print("\n    /// `{s}`, as long as `{s}` says now.\n", .{ c.field, c.count });
            const elem = try g.typeText(c.child);
            const al = if (c.alignment) |n| try std.fmt.allocPrint(g.a, "align({d}) ", .{n}) else "";
            try w.print("    pub fn {f}(self: *@This()) []{s}{s} {{\n", .{ id(fn_name), al, elem });
            try w.print("        return @as([*]{s}{s}, @ptrCast(&self.{f}))[0..@intCast(@max(self.{f}, 0))];\n    }}\n", .{ al, elem, id(c.field), id(c.count) });
        }
        if (t.kind == .@"struct") try g.structConstants(t, &names);
        if (t.kind == .@"struct" and !g.in_raw) try g.jsonHints(t, &names);
        if (t.kind == .@"struct") try g.gameCode(t, &names);
        if (!g.in_raw) try g.namespaceMembers(t.name, "    ", &names);
        try w.writeAll("};\n");
    }

    const Counted = struct {
        field: []const u8,
        count: []const u8,
        child: Ref,
        alignment: ?usize,
    };

    /// `memType`'s text on its own.
    fn typeText(g: *Gen, r: Ref) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(g.a);
        const saved = g.w;
        g.w = &out.writer;
        defer g.w = saved;
        try g.memType(r);
        return out.written();
    }

    // Existing code, found through `rt.declared`

    /// A struct's code and its bases', and its statics.
    fn gameCode(g: *Gen, t: *const Schema.Type, names: *std.ArrayList([]const u8)) Error!void {
        const w = g.w;
        var methods: std.ArrayList(*const Schema.Method) = .empty;
        var statics: std.ArrayList(*const Schema.Static) = .empty;
        var at: ?*const Schema.Type = t;
        var depth: usize = 0;
        while (at) |cur| : (at = g.s.baseOf(cur)) {
            depth += 1;
            if (depth > g.s.types.len) break;
            const st = cur.kind.@"struct";
            outer: for (st.methods) |*m| {
                for (methods.items) |o| if (std.mem.eql(u8, o.name, m.name)) continue :outer;
                try methods.append(g.a, m);
            }
            outer: for (st.statics) |*v| {
                for (statics.items) |o| if (std.mem.eql(u8, o.name, v.name)) continue :outer;
                try statics.append(g.a, v);
            }
        }
        if (methods.items.len + statics.items.len == 0) return;
        const has_virtual = for (methods.items) |m| {
            if (m.virtual != null) break true;
        } else false;
        for (statics.items) |v| {
            try g.claim(names, t.name, v.name);
            if (v.type == .pointer) try g.claim(names, t.name, try std.fmt.allocPrint(g.a, "{s}OrFail", .{v.name}));
        }
        for (methods.items) |m| try g.claim(names, t.name, m.name);
        try g.claim(names, t.name, "addresses");
        if (methods.items.len > 0) try g.claim(names, t.name, "Fns");
        if (has_virtual) try g.claim(names, t.name, "slots");
        var scope: std.ArrayList([]const u8) = .empty;
        try scope.appendSlice(g.a, g.top.items);
        try scope.appendSlice(g.a, names.items);
        const self_type = try g.typeName(t.name);

        for (statics.items) |v| try g.staticFn("    ", t.name, v);
        for (methods.items) |m| try g.methodFn("    ", t.name, self_type, m, scope.items);

        if (methods.items.len > 0) {
            try w.writeAll("\n    pub const Fns = struct {\n");
            for (methods.items) |m| {
                try w.print("        pub const {f} = ", .{id(m.name)});
                try g.gameFnType(m, if (m.static) null else self_type);
                try w.writeAll(";\n");
            }
            try w.writeAll("    };\n");
        }
        if (has_virtual) {
            try w.writeAll("\n    pub const slots = struct {\n");
            for (methods.items) |m| if (m.virtual) |n| try w.print("        pub const {f} = {d};\n", .{ id(m.name), n });
            try w.writeAll("    };\n");
        }
        try w.writeAll("\n    pub const addresses = struct {\n");
        for (statics.items) |v| try g.foundFn("        ", t.name, v.name, v.name);
        for (methods.items) |m| {
            if (m.virtual == null) {
                try g.foundFn("        ", t.name, m.name, m.name);
                continue;
            }
            try w.print("        /// Slot `{s}` in the vtable every `{s}` shares. Slot hook it to hook them all.\n", .{ m.name, t.name });
            try w.print("        pub fn {f}() anyerror!usize {{\n            return try vtable() + {f}.slots.{f} * @sizeOf(usize);\n        }}\n", .{ id(m.name), id(self_type), id(m.name) });
        }
        if (has_virtual) try g.foundFn("        ", t.name, "", "vtable");
        try w.writeAll("    };\n");
    }

    fn globals(g: *Gen) Error!void {
        const w = g.w;
        const s = g.s;
        if (s.functions.len + s.statics.len == 0) return;
        try w.writeAll("\n// Existing code\n");
        for (s.statics) |*v| try g.staticFn("", "", v);
        for (s.functions) |*f| try g.methodFn("", "", "", f, g.top.items);
        if (s.functions.len > 0) {
            try w.writeAll("\npub const Fns = struct {\n");
            for (s.functions) |*f| {
                try w.print("    pub const {f} = ", .{id(f.name)});
                try g.gameFnType(f, null);
                try w.writeAll(";\n");
            }
            try w.writeAll("};\n");
        }
        try w.writeAll("\npub const addresses = struct {\n");
        for (s.statics) |v| try g.foundFn("    ", "", v.name, v.name);
        for (s.functions) |f| try g.foundFn("    ", "", f.name, f.name);
        try w.writeAll("};\n");
    }

    fn resolveFn(g: *Gen) Error!void {
        const w = g.w;
        try w.writeAll(
            \\
            \\/// Finds every static, function and vtable now, instead of on first use. Gives the first error,
            \\/// after trying them all.
            \\pub fn resolve() anyerror!void {
            \\    var first: ?anyerror = null;
            \\
        );
        try w.print("    @setEvalBranchQuota({d});\n    inline for (.{{\n", .{1000 + 10 * g.finds.items.len});
        for (g.finds.items) |f| try w.print("        {s},\n", .{f});
        try w.writeAll(
            \\    }) |find| {
            \\        _ = find() catch |err| {
            \\            if (first == null) first = err;
            \\        };
            \\    }
            \\    if (first) |err| return err;
            \\}
            \\
        );
    }

    /// `addresses.<fn_name>`, finding `owner.name`, or `owner` for "".
    fn foundFn(g: *Gen, indent: []const u8, owner: []const u8, name: []const u8, fn_name: []const u8) Error!void {
        const full = if (owner.len == 0) name else if (name.len == 0) owner else try std.fmt.allocPrint(g.a, "{s}.{s}", .{ owner, name });
        try g.w.print("{s}pub fn {f}() anyerror!usize {{\n{s}    return rt.declared.Found(\"{f}\").get();\n{s}}}\n", .{
            indent, id(fn_name), indent, std.zig.fmtString(full), indent,
        });
        const path = if (owner.len == 0) try std.fmt.allocPrint(g.a, "addresses.{f}", .{id(fn_name)}) else try std.fmt.allocPrint(g.a, "{f}.addresses.{f}", .{ id(try g.typeName(owner)), id(fn_name) });
        try g.finds.append(g.a, path);
    }

    /// A pointer static gives what's stored there, anything else a pointer to it.
    fn staticFn(g: *Gen, indent: []const u8, owner: []const u8, v: *const Schema.Static) Error!void {
        const w = g.w;
        const full = if (owner.len == 0) v.name else try std.fmt.allocPrint(g.a, "{s}.{s}", .{ owner, v.name });
        if (v.type == .pointer) {
            try w.print("\n{s}/// `{s}`, what's stored there.\n{s}pub ", .{ indent, full, indent });
            try g.staticHead(v);
            try w.print(" {{\n{s}    const at: *align(1) const ", .{indent});
            try g.memType(v.type);
            try w.print(" = @ptrFromInt(try {s}addresses.{f}());\n{s}    return at.*;\n{s}}}\n", .{ try g.qual(owner), id(v.name), indent, indent });
            // The same, for when null means it's too early
            const or_fail = try std.fmt.allocPrint(g.a, "{s}OrFail", .{v.name});
            try w.print("\n{s}/// `{s}`, or `error.NotThereYet` while it's null.\n{s}pub fn {f}() anyerror!*", .{ indent, full, indent, id(or_fail) });
            try g.memType(v.type.pointer.*);
            try w.print(" {{\n{s}    return (try {s}{f}()) orelse error.NotThereYet;\n{s}}}\n", .{ indent, try g.qual(owner), id(v.name), indent });
            return;
        }
        try w.print("\n{s}/// `{s}`, the global itself.\n{s}pub ", .{ indent, full, indent });
        try g.staticHead(v);
        try w.print(" {{\n{s}    return @ptrFromInt(try {s}addresses.{f}());\n{s}}}\n", .{ indent, try g.qual(owner), id(v.name), indent });
    }

    /// Calls it where it's found, or through `self`'s vtable for a [Virtual(n)] one.
    fn methodFn(g: *Gen, indent: []const u8, owner: []const u8, self_type: []const u8, m: *const Schema.Method, scope: []const []const u8) Error!void {
        const w = g.w;
        const full = if (owner.len == 0) m.name else try std.fmt.allocPrint(g.a, "{s}.{s}", .{ owner, m.name });
        const has_this = owner.len > 0 and !m.static;
        var used: std.ArrayList([]const u8) = .empty;
        try used.appendSlice(g.a, scope);
        if (has_this) try used.append(g.a, "self");
        var params: std.ArrayList([]const u8) = .empty;
        for (m.signature.params) |p| {
            var n = p.name;
            while (contains(used.items, n)) n = try std.fmt.allocPrint(g.a, "{s}_", .{n});
            try used.append(g.a, n);
            try params.append(g.a, n);
        }
        try w.print("\n{s}/// `{s}`{s}.\n{s}pub ", .{ indent, full, if (m.virtual != null) ", through the vtable" else "", indent });
        try g.declaredHead(if (has_this) self_type else null, m, params.items);
        const q = try g.qual(owner);
        try w.print(" {{\n{s}    const f: *const {s}Fns.{f} = @ptrFromInt(", .{ indent, q, id(m.name) });
        if (m.virtual != null) {
            try w.print("rt.declared.virtualAt(self, {s}slots.{f})", .{ q, id(m.name) });
        } else {
            try w.print("{s}addresses.{f}() catch |err| rt.declared.missing(\"{f}\", err)", .{ q, id(m.name), std.zig.fmtString(full) });
        }
        try w.print(");\n{s}    return f(", .{indent});
        if (has_this) try w.writeAll("self");
        for (params.items, 0..) |n, i| {
            if (has_this or i > 0) try w.writeAll(", ");
            try w.print("{f}", .{id(n)});
        }
        try w.print(");\n{s}}}\n", .{indent});
    }

    /// As it's called, with `this` first if there's one.
    fn gameFnType(g: *Gen, m: *const Schema.Method, this: ?[]const u8) Error!void {
        const w = g.w;
        try w.writeAll("fn (");
        if (this) |t| try w.print("*{f}", .{id(t)});
        for (m.signature.params, 0..) |p, i| {
            if (this != null or i > 0) try w.writeAll(", ");
            try g.memType(p.type);
        }
        try w.print(") callconv(rt.callingConvention(.{t})) ", .{m.signature.conv});
        try g.gameReturn(m.signature.ret);
    }

    /// `Player.`, so a struct's decls aren't mistaken for the top's of the same name.
    fn qual(g: *Gen, owner: []const u8) Error![]const u8 {
        if (owner.len == 0) return "";
        return std.fmt.allocPrint(g.a, "{f}.", .{id(try g.typeName(owner))});
    }

    fn gameReturn(g: *Gen, r: Ref) Error!void {
        if (r == .prim and r.prim == .void) return g.w.writeAll("void");
        try g.memType(r);
    }

    fn enumBody(g: *Gen, bits: u16, signed: bool, values: []const Schema.Enum.Value) Error!void {
        try g.w.print("enum({c}{d}) {{ ", .{ @as(u8, if (signed) 'i' else 'u'), bits });
        for (values, 0..) |v, i| {
            if (i > 0) try g.w.writeAll(", ");
            try g.w.print("{f} = {d}", .{ id(v.name), v.value });
        }
        if (!plan.exhaustive(bits, values.len)) try g.w.writeAll(if (values.len > 0) ", _" else "_");
        try g.w.writeAll(" }");
    }

    fn bitfieldDef(g: *Gen, t: *const Schema.Type) Error!void {
        const w = g.w;
        const b = t.kind.bitfield;
        try w.print("pub const {f} = bitpack struct(u{d}) {{\n", .{ id(try g.typeName(t.name)), b.backing.size(g.s.pointer_size) * 8 });
        var it: plan.Bits = .init(g.s, b);
        while (it.next()) |bit| switch (bit) {
            .pad => |p| try w.print("    _bit_{d}: u{d} = 0,\n", .{ p.bit, p.bits }),
            .member => |m| {
                try w.print("    {f}: ", .{id(m.name)});
                switch (m.type) {
                    .bool => if (m.bits == 1) try w.writeAll("bool = false") else try w.print("u{d} = 0", .{m.bits}),
                    .uint => try w.print("u{d} = 0", .{m.bits}),
                    .@"enum" => |n| {
                        const values = g.s.findType(n).?.kind.@"enum".values;
                        try g.enumBody(m.bits, false, values);
                        // Zero like the comptime types, unless it's an enum with no zero
                        if (plan.hasZero(m.bits, values)) try w.writeAll(" = @enumFromInt(0)");
                    },
                }
                try w.writeAll(",\n");
            },
        };
        try w.writeAll("};\n");
    }

    fn errorDef(g: *Gen, t: *const Schema.Type, e: Schema.ErrorSet) Error!void {
        const w = g.w;
        try w.print("pub const {f} = error{{", .{id(t.name)});
        for (e.errors, 0..) |x, i| try w.print("{s}{f}", .{ if (i > 0) ", " else " ", id(x.name) });
        try w.writeAll(" };\n");
        try w.print("pub const {f} = enum(u32) {{", .{id(try g.codeName(t.name))});
        for (e.errors) |x| try w.print(" {f} = {d},", .{ id(x.name), x.code });
        try w.writeAll(" _ };\n");
    }

    fn constant(g: *Gen, k: Schema.Constant) Error!void {
        const w = g.w;
        try w.writeAll("pub ");
        try g.constantHead(k);
        switch (k.value) {
            .int => |n| try w.print(" = {d};\n", .{n}),
            .float => |f| try w.print(" = {d};\n", .{f}),
            .bool => |b| try w.print(" = {};\n", .{b}),
            .string => |str| try w.print(" = \"{s}\";\n", .{str}),
        }
    }

    fn trait(g: *Gen, t: *const Schema.Trait) Error!void {
        const w = g.w;
        const name = t.name;
        var buf: [plan.max_methods]*const Schema.Method = undefined;
        const ms = plan.methods(g.s, t, &buf);

        // Fields and decls share one namespace
        var members: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "data", "table", "salamander", "init", "self" }) |n| try members.append(g.a, n);
        const accessor = g.s.accessorOf(name);
        if (t.root) try g.claim(&members, name, "current");
        if (t.root or accessor != null) try g.claim(&members, name, "instance");
        for (ms) |m| try g.claim(&members, name, m.name);

        try w.print(
            \\
            \\pub const {f} = extern struct {{
            \\    data: usize = 0,
            \\    table: ?*const anyopaque = null,
            \\
            \\    pub const salamander = struct {{
            \\        pub const name = "{s}";
            \\        pub const hash: u64 = 0x{x:0>16};
            \\        pub const methods: []const rt.Method = &.{{
            \\
        , .{ id(name), name, g.s.traitHash(t) });
        for (ms) |m| {
            try w.print("            .{{ .name = \"{s}\", .Fn = ", .{m.name});
            try g.fnType(m.signature, m.async);
            try g.methodExtras(m.signature, m.static, m.async);
            try w.print(", .sig = 0x{x:0>16} }},\n", .{Schema.methodHash(m)});
        }
        try w.print(
            \\        }};
            \\    }};
            \\
            \\    pub fn init(data: anytype, table: *const rt.Table({f})) {f} {{
            \\        return .{{ .data = rt.toData(data), .table = table }};
            \\    }}
            \\
        , .{ id(name), id(name) });
        // Unless it has its own
        const has_release = for (ms) |m| {
            if (std.mem.eql(u8, m.name, "release")) break true;
        } else false;
        if (!has_release) try w.print(
            \\
            \\    /// Done holding it, after getting it through a `keep` parameter or a return.
            \\    pub fn release(self: {f}) void {{
            \\        rt.host().release(self);
            \\    }}
            \\
        , .{id(name)});

        for (ms) |m| {
            // A parameter can't shadow anything in scope
            var taken: std.ArrayList([]const u8) = .empty;
            try taken.appendSlice(g.a, g.top.items);
            try taken.appendSlice(g.a, members.items);
            // And a plain method's locals
            try taken.appendSlice(g.a, &.{ "arena", "args", "got", "T" });
            var params: std.ArrayList([]const u8) = .empty;
            for (m.signature.params) |p| {
                var n = p.name;
                while (contains(taken.items, n)) n = try std.fmt.allocPrint(g.a, "{s}_", .{n});
                try taken.append(g.a, n);
                try params.append(g.a, n);
            }

            if (!m.async and g.touches(m.signature)) {
                try g.plainMethod(name, m, params.items);
                continue;
            }
            try w.writeAll("\n    pub ");
            try g.methodHead(name, m, params.items);
            try w.print(" {{\n        return rt.invoke({f}, \"{s}\", self, .{{", .{ id(name), m.name });
            // Spaced like zig fmt, which only pads two or more
            const pad = params.items.len > 1;
            for (params.items, 0..) |n, i| try w.print("{s}{f}", .{ if (i > 0) ", " else if (pad) " " else "", id(n) });
            try w.writeAll(if (pad) " });\n    }\n" else "});\n    }\n");
        }
        if (t.root) try w.print(
            \\
            \\    /// The plugin's own, set as it starts.
            \\    pub var current: ?{f} = null;
            \\
            \\    /// Only once the plugin's started.
            \\    pub fn instance() {f} {{
            \\        return current orelse @panic("There's no {s} till the plugin's started");
            \\    }}
            \\
        , .{ id(name), id(name), name }) else if (accessor) |a| try w.print(
            \\
            \\    /// The plugin's own, the same as `{s}.instance().{s}()`. Only once the plugin's started.
            \\    pub fn instance() {f} {{
            \\        return {f}.instance().{f}();
            \\    }}
            \\
        , .{ a.root.name, a.method.name, id(name), id(a.root.name), id(a.method.name) });
        try g.namespaceMembers(name, "    ", &members);
        try w.writeAll("};\n");
    }

    // How each thing's declared, which `Names` gives docs too

    /// `fn heal(self: Player, amount: u32) bool`, a trait's method, plain when it takes or gives what converts. `params` are what it calls them.
    fn methodHead(g: *Gen, trait_name: []const u8, m: *const Schema.Method, params: []const []const u8) Error!void {
        const w = g.w;
        const plain = !m.async and g.touches(m.signature);
        try w.print("fn {f}(self: {f}", .{ id(m.name), id(trait_name) });
        for (m.signature.params, params) |p, n| {
            try w.print(", {f}: ", .{id(n)});
            if (plain) try g.plainParam(p.type) else try g.paramType(p.type);
        }
        try w.writeAll(") ");
        if (plain) try g.plainReturn(m.signature.ret) else try g.wrapAsync(m.signature.ret, m.async);
    }

    /// `pos: Vec3`, a plain struct's field or one as it is in memory.
    fn fieldHead(g: *Gen, plain: bool, f: Schema.Field) Error!void {
        try g.w.print("{f}: ", .{id(f.name)});
        if (plain) try g.plainType(f.type) else try g.memType(f.type);
    }

    /// `fn heal(self: *Player, amount: u32) bool`, existing code's function, taking `self` when there's a `self_type`.
    fn declaredHead(g: *Gen, self_type: ?[]const u8, m: *const Schema.Method, params: []const []const u8) Error!void {
        const w = g.w;
        try w.print("fn {f}(", .{id(m.name)});
        if (self_type) |t| try w.print("self: *{f}", .{id(t)});
        for (m.signature.params, params, 0..) |p, n, i| {
            if (self_type != null or i > 0) try w.writeAll(", ");
            try w.print("{f}: ", .{id(n)});
            try g.memType(p.type);
        }
        try w.writeAll(") ");
        try g.gameReturn(m.signature.ret);
    }

    /// `fn instance() anyerror!?*Player`: a pointer static gives what's stored there, anything else a pointer to it.
    fn staticHead(g: *Gen, v: *const Schema.Static) Error!void {
        try g.w.print("fn {f}() anyerror!", .{id(v.name)});
        try g.staticRet(v);
    }

    fn staticRet(g: *Gen, v: *const Schema.Static) Error!void {
        const w = g.w;
        if (v.type != .pointer) {
            // Methods need a struct's own alignment. Anything else could be anywhere
            const whole = v.type == .named and switch (g.s.findType(v.type.named).?.kind) {
                .@"struct", .@"union" => true,
                else => false,
            };
            try w.writeAll(if (whole) "*" else "*align(1) ");
        }
        try g.memType(v.type);
    }

    fn constantHead(g: *Gen, k: Schema.Constant) Error!void {
        try g.w.print("const {f}: ", .{id(k.name)});
        try g.paramType(k.type);
    }

    /// A method taking and giving plain types, converting them for the call.
    fn plainMethod(g: *Gen, name: []const u8, m: *const Schema.Method, params: []const []const u8) Error!void {
        const w = g.w;
        const sig = m.signature;
        try w.writeAll("\n    pub ");
        try g.methodHead(name, m, params);
        try w.writeAll(" {\n");
        try w.writeAll("        var arena: @import(\"std\").heap.ArenaAllocator = .init(@import(\"std\").heap.smp_allocator);\n        defer arena.deinit();\n");
        try w.print("        const args: rt.Args({f}, \"{s}\") = .{{", .{ id(name), m.name });
        for (sig.params, params, 0..) |p, n, i| {
            try w.writeAll(if (i > 0) ", " else " ");
            if (g.argDiffers(p.type))
                try w.print("rt.toWire(@FieldType(rt.Args({f}, \"{s}\"), \"{d}\"), arena.allocator(), {f}) catch @panic(\"salamander: out of memory\")", .{ id(name), m.name, i, id(n) })
            else
                try w.print("{f}", .{id(n)});
        }
        try w.writeAll(if (sig.params.len > 0) " };\n" else "};\n");
        try w.print("        const got = rt.invoke({f}, \"{s}\", self, args);\n", .{ id(name), m.name });
        const ok: Ref = if (sig.ret == .result) sig.ret.result.ok.* else sig.ret;
        if (!g.argDiffers(ok)) return w.writeAll("        return got;\n    }\n");
        try w.writeAll("        const T = ");
        try g.plainParam(ok);
        try w.writeAll(";\n");
        if (sig.ret == .result)
            try w.writeAll("        return rt.fromWire(T, rt.lifting(), try got) catch error.Unsupported;\n    }\n")
        else
            try w.writeAll("        return rt.fromWire(T, rt.lifting(), got) catch @panic(\"salamander: out of memory\");\n    }\n");
    }

    fn impls(g: *Gen) Error!void {
        const w = g.w;
        try w.writeAll("\n/// Tables for game structs' impls. Tools fill in what their annotations find.\npub const impl = struct {\n");
        for (g.s.impls, 0..) |*im, i| {
            if (i > 0) try w.writeAll("\n");
            const t = g.s.findTrait(im.trait).?;
            var buf: [plan.max_methods]*const Schema.Method = undefined;
            const ms = plan.methods(g.s, t, &buf);
            const label = try std.fmt.allocPrint(g.a, "{s} for {s}", .{ try g.typeName(im.trait), try g.typeName(im.@"for") });
            try w.print("    pub fn {f}() *rt.Table({f}) {{\n        return rt.mapped({f}, &.{{\n", .{ id(label), id(im.trait), id(im.trait) });
            for (ms) |m| {
                try w.print("            .{{ .method = \"{s}\", .how = ", .{m.name});
                switch (plan.how(g.s, im, m)) {
                    .virtual => |v| try w.print(".{{ .virtual = .{{ .slot = {d}, .conv = .{t} }} }}", .{ v.slot, v.conv }),
                    .get => |o| try w.print(".{{ .get = 0x{x} }}", .{o}),
                    .set => |o| try w.print(".{{ .set = 0x{x} }}", .{o}),
                    .missing => try w.writeAll(".missing"),
                }
                try w.writeAll(" },\n");
            }
            try w.writeAll("        });\n    }\n");
        }
        try w.writeAll("};\n");
    }
};

//// How Zig names and declares each thing, from the same builders the writer uses. `a` should be an arena.
/// Names are namespaced, like `Game.Player`, which Zig has as well as the flat `Game_Player`.
pub const Names = struct {
    g: *Gen,
    /// Flat names to their namespaced ones.
    dotted: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn init(a: std.mem.Allocator, s: Schema, options: Options, diagnostic: ?*Schema.Diagnostic) Error!Names {
        const g = try a.create(Gen);
        g.* = .{ .s = s, .w = try lang.sink(a), .a = a, .diag = diagnostic orelse try a.create(Schema.Diagnostic), .source = options.source, .aliases = options.aliases };
        try g.file(options);
        var n: Names = .{ .g = g };
        for (s.types) |t| {
            if (t.nested) continue;
            try n.addDotted(t.name);
            if (t.kind == .@"error") try n.addDotted(try g.codeName(t.name));
        }
        for (s.traits) |t| try n.addDotted(t.name);
        for (s.constants) |c| try n.addDotted(c.name);
        for (s.functions) |f| try n.addDotted(f.name);
        for (s.statics) |v| try n.addDotted(v.name);
        return n;
    }

    fn addDotted(n: *Names, name: []const u8) Error!void {
        if (std.mem.indexOfScalar(u8, name, '.') == null or std.mem.indexOfScalar(u8, name, '<') != null) return;
        try n.dotted.put(n.g.a, try n.g.typeName(name), name);
    }

    /// `s` with flat names as namespaced ones, except the one it declares, which can't have dots.
    fn undot(n: *const Names, s: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        for ([_][]const u8{ "fn ", "const " }) |head| if (std.mem.startsWith(u8, s, head)) {
            i = head.len;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '@' or s[i] == '"')) i += 1;
            try out.appendSlice(n.g.a, s[0..i]);
        };
        while (i < s.len) {
            if (!(std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) {
                try out.append(n.g.a, s[i]);
                i += 1;
                continue;
            }
            var end = i;
            while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
            const word = s[i..end];
            // Not a field or decl after a dot, like `rt.Promise`
            const after_dot = i > 0 and s[i - 1] == '.';
            try out.appendSlice(n.g.a, if (after_dot) word else n.dotted.get(word) orelse word);
            i = end;
        }
        return out.items;
    }

    /// What `f` writes through the generator, on its own.
    fn text(n: *const Names, comptime f: anytype, args: anytype) Error![]const u8 {
        const g = n.g;
        const saved = g.w;
        defer g.w = saved;
        var out: std.Io.Writer.Allocating = .init(g.a);
        g.w = &out.writer;
        try @call(.auto, f, .{g} ++ args);
        return n.undot(out.written());
    }

    fn idText(n: *const Names, name: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(n.g.a, "{f}", .{id(name)});
    }

    /// A namespaced name works as well as its flat one, except for generics.
    fn nameOf(n: *const Names, name: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, name, '<') == null) return name;
        return n.idText(name);
    }

    /// Each parameter, typed by `f`.
    fn params(n: *const Names, m: *const Schema.Method, comptime f: anytype) Error![]const lang.Param {
        const out = try n.g.a.alloc(lang.Param, m.signature.params.len);
        for (m.signature.params, out) |p, *q| {
            const pn = try n.idText(p.name);
            const pt = try n.text(f, .{p.type});
            q.* = .{ .name = pn, .type = pt, .text = try std.fmt.allocPrint(n.g.a, "{s}: {s}", .{ pn, pt }) };
        }
        return out;
    }

    fn names(n: *const Names, m: *const Schema.Method) Error![]const []const u8 {
        const out = try n.g.a.alloc([]const u8, m.signature.params.len);
        for (m.signature.params, out) |p, *q| q.* = p.name;
        return out;
    }

    fn leafPath(n: *const Names, full: []const u8) Error!lang.Decl {
        const leaf = if (Schema.namespaceEnd(full)) |e| full[e + 1 ..] else full;
        return .{ .name = try n.idText(leaf), .path = try n.nameOf(full) };
    }

    pub fn typeName(n: *const Names, t: *const Schema.Type) Error!?lang.Decl {
        return try n.leafPath(t.name);
    }

    pub fn traitName(n: *const Names, t: *const Schema.Trait) Error!?lang.Decl {
        return try n.leafPath(t.name);
    }

    pub fn method(n: *const Names, t: *const Schema.Trait, m: *const Schema.Method) Error!?lang.Decl {
        const plain = !m.async and n.g.touches(m.signature);
        return .{
            .name = try n.idText(m.name),
            .params = if (plain) try n.params(m, Gen.plainParam) else try n.params(m, Gen.paramType),
            .type = if (plain) try n.text(Gen.plainReturn, .{m.signature.ret}) else try n.text(Gen.wrapAsync, .{ m.signature.ret, m.async }),
            .text = try n.text(Gen.methodHead, .{ t.name, m, try n.names(m) }),
        };
    }

    pub fn field(n: *const Names, t: *const Schema.Type, f: *const Schema.Field) Error!?lang.Decl {
        const plain = n.g.isLifted(t.name);
        return .{
            .name = try n.idText(f.name),
            .type = if (plain) try n.text(Gen.plainType, .{f.type}) else try n.text(Gen.memType, .{f.type}),
            .text = try n.text(Gen.fieldHead, .{ plain, f.* }),
        };
    }

    /// An enum's value, an error or a bitfield's member.
    pub fn member(n: *const Names, t: *const Schema.Type, name: []const u8) Error!?lang.Decl {
        const prefix = switch (t.kind) {
            .@"enum" => ".",
            .@"error" => "error.",
            else => "",
        };
        return .{ .name = try std.fmt.allocPrint(n.g.a, "{s}{f}", .{ prefix, id(name) }) };
    }

    pub fn function(n: *const Names, in: ?*const Schema.Type, m: *const Schema.Method) Error!?lang.Decl {
        var d: lang.Decl = if (in != null) .{ .name = try n.idText(m.name) } else try n.leafPath(m.name);
        d.params = try n.params(m, Gen.memType);
        d.type = try n.text(Gen.gameReturn, .{m.signature.ret});
        d.text = try n.text(Gen.declaredHead, .{ if (in != null and !m.static) in.?.name else null, m, try n.names(m) });
        return d;
    }

    pub fn static(n: *const Names, in: ?*const Schema.Type, v: *const Schema.Static) Error!?lang.Decl {
        var d: lang.Decl = if (in != null) .{ .name = try n.idText(v.name) } else try n.leafPath(v.name);
        d.type = try n.text(Gen.staticRet, .{v});
        d.text = try n.text(Gen.staticHead, .{v});
        return d;
    }

    pub fn constant(n: *const Names, in: ?*const Schema.Type, c: *const Schema.Constant) Error!?lang.Decl {
        var d: lang.Decl = if (in != null) .{ .name = try n.idText(c.name) } else try n.leafPath(c.name);
        d.type = try n.text(Gen.paramType, .{c.type});
        d.text = try n.text(Gen.constantHead, .{c.*});
        return d;
    }
};

fn hasGameCode(s: Schema) bool {
    if (s.functions.len + s.statics.len > 0) return true;
    for (s.types) |t| switch (t.kind) {
        .@"struct" => |st| if (st.methods.len + st.statics.len > 0) return true,
        else => {},
    };
    return false;
}

const contains = lang.contains;

test "writes the types" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\struct Vec3 { f32 x; f32 y; f32 z; }
        \\error LoadError { NotFound, Corrupt = 7 }
        \\trait Mover { [Thiscall] Vec3 move(Vec3 by, string why); Vec3!LoadError load(string self); }
    , .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    const want = [_][]const u8{
        "pub const Vec3 = extern struct {\n    x: f32 = std.mem.zeroes(f32),\n    y: f32 = std.mem.zeroes(f32),\n    z: f32 = std.mem.zeroes(f32),\n};",
        "pub const LoadError = error{ NotFound, Corrupt };",
        "pub const LoadErrorCode = enum(u32) { NotFound = 1, Corrupt = 7, _ };",
        ".{ .name = \"move\", .Fn = fn (Vec3, []const u8) Vec3, .conv = .thiscall, .sig = 0x",
        "pub fn move(self: Mover, by: Vec3, why: []const u8) Vec3 {",
        // `self` is taken, so the parameter gets a _
        "pub fn load(self: Mover, self_: []const u8) (LoadError || rt.Failure)!Vec3 {",
    };
    for (want) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\n\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}

test "a struct with a tagged union defaults it to its first member" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\enum Kind : u8 { weight, label }
        \\union Value : Kind { f32 weight; string label; }
        \\struct Edit { string key; Value value; }
        \\trait Edits { void put(Edit edit); }
    , .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    if (std.mem.indexOf(u8, text, "value: Value = .{ .weight = std.mem.zeroes(f32) },") == null) {
        std.debug.print("in:\n{s}\n", .{text});
        return error.TestUnexpectedResult;
    }
}

test "a trait holds what's in the namespace of its name" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\namespace Wraith;
        \\trait Vfs { Event next(); }
        \\namespace Vfs { enum Kind : u8 { open, read } struct Event { Kind kind; } }
    , .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    const body = text[std.mem.indexOf(u8, text, "pub const Wraith_Vfs = extern struct {").?..];
    const end = std.mem.indexOf(u8, body, "\n};\n").?;
    try std.testing.expect(std.mem.indexOf(u8, body[0..end], "pub const Event = generated.Wraith_Vfs_Event;") != null);
    try std.testing.expect(std.mem.indexOf(u8, body[0..end], "pub const Kind = generated.Wraith_Vfs_Kind;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pub const Vfs = generated.Wraith_Vfs;") != null);
}

test "a root's traits each have their instance" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\namespace Host;
        \\trait Tweaks { u32 count(); }
        \\[Root] trait Api { Tweaks tweaks(); u32 version(); }
    , .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    for ([_][]const u8{
        "pub var current: ?Host_Api = null;",
        "return current orelse @panic(\"There's no Host.Api till the plugin's started\");",
        "pub fn instance() Host_Tweaks {\n        return Host_Api.instance().tweaks();",
    }) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\n\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}

test "a namespace has its own game code by their own names" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\namespace Kai;
        \\[game.Sig("90")] static u32 count;
        \\[game.Sig("91")] i32 spawn(u32 kind);
    , .{ .pointer_size = 8, .any_namespace = true }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    for ([_][]const u8{
        "pub const Kai = struct {",
        "    pub const addresses = struct {\n        pub const count = generated.addresses.Kai_count;\n        pub const spawn = generated.addresses.Kai_spawn;\n    };",
        "    pub const Fns = struct {\n        pub const spawn = generated.Fns.Kai_spawn;\n    };",
    }) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\n\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}

test "names Zig can't tell apart" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator, "struct rt { u32 x; }", .{}, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.NameClash, write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag));
}

test "aliased files come from another module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try salamander_schema.bundle(a, &.{
        .{ .name = "math/math.sal", .text = "struct Vec3 { f32 x; f32 y; f32 z; }\nstruct Named { string name; f32 w; }\ntrait Shape { f32 area(); }\nconst u32 dims = 3;" },
        .{ .name = "game.sal", .text = "struct Player { Vec3 at; }\ntrait Mover { Vec3 move(Vec3 by, Named n); }" },
    });
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(a, source, .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try write(a, parsed.schema, &out.writer, .{ .source = source, .aliases = &.{.{ .prefix = "math/", .import = "tuft_math" }} }, &diag);
    const text = out.written();
    const want = [_][]const u8{
        "pub const Vec3 = @import(\"tuft_math\").Vec3;",
        "if (@sizeOf(Vec3) != 12)",
        "if (@offsetOf(Vec3, \"z\") != 8)",
        // Plain structs are checked by their wire layout
        "pub const Named = @import(\"tuft_math\").Named;",
        "if (@sizeOf(@import(\"tuft_math\").raw.Named) != 24)",
        "pub const Shape = @import(\"tuft_math\").Shape;",
        "pub const dims = @import(\"tuft_math\").dims;",
        // Everything else is written as usual, using them
        "pub const Player = extern struct {\n    at: Vec3 = std.mem.zeroes(Vec3),",
        "pub fn move(self: Mover, by: Vec3, n: Named) Vec3 {",
    };
    for (want) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\n\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, text, "pub const Vec3 = extern struct") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pub const Named = @import(\"tuft_math\").raw.Named;") != null);
}

test "Names give what the writer declares" {
    const make = struct {
        fn make(a: std.mem.Allocator, s: Schema) anyerror!Names {
            return .init(a, s, .{}, null);
        }
    }.make;
    try lang.expectNames(Names, make, .{
        .method = "fn count(self: G.Counter, who: []const u8) u32",
        .field = "hp: u32",
        .function = "fn heal(self: *G.Player, amount: u32) bool",
        .static = "fn instance() anyerror!?*G.Player",
        .constant = "const G_max_players: u32",
    });
}

test "fields have their defaults, and structs holding them theirs" {
    var diag: Schema.Diagnostic = .{};
    var parsed = try salamander_schema.parse(std.testing.allocator,
        \\struct Vec3 { f32 x; f32 y; f32 z; }
        \\enum Mode : u8 { walk, run }
        \\struct Move { Vec3 at; Vec3 scale = { x: 1, y: 1, z: 1 }; Mode mode = run; string name = "kai"; }
        \\struct Holder { Move move; }
    , .{ .pointer_size = 8 }, &diag);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, parsed.schema, &out.writer, .{}, &diag);
    const text = out.written();
    const want = [_][]const u8{
        "scale: Vec3 = .{ .x = 1, .y = 1, .z = 1 },",
        "mode: Mode = .run,",
        "name: []const u8 = \"kai\",",
        "name: rt.String = .{ .ptr = \"kai\", .len = 3 },",
        "move: Move = .{ .at = std.mem.zeroes(Vec3), .scale = .{ .x = 1, .y = 1, .z = 1 }, .mode = .run, .name = \"kai\" },",
    };
    for (want) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing: {s}\n\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}
