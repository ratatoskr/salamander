const std = @import("std");
const testing = std.testing;

const schema = @import("root.zig");
const Schema = schema.Schema;

const test_sal = @embedFile("test.sal");
const wraith: []const schema.Namespace = &.{.{ .name = "wraith", .annotations = &.{ "Sig", "VirtualTable" } }};

fn parseTest(source: []const u8, options: schema.Options) !schema.Parsed {
    var diag: Schema.Diagnostic = .{};
    return schema.parse(testing.allocator, source, options, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message()});
        return err;
    };
}

fn offsetOf(s: Schema, type_name: []const u8, field: []const u8) usize {
    return s.findField(s.findType(type_name).?, field).?.offset;
}

fn expectLayout(s: Schema) !void {
    const player = s.findType("Player").?;
    try testing.expectEqual(0x100, player.size);
    try testing.expectEqual(8, player.alignment);
    try testing.expectEqual(0x20, offsetOf(s, "Player", "name"));
    try testing.expectEqual(0x30, offsetOf(s, "Player", "title"));
    try testing.expectEqual(0x3C, offsetOf(s, "Player", "job"));
    try testing.expectEqual(0x44, offsetOf(s, "Player", "stat"));
    try testing.expectEqual(0x76, offsetOf(s, "Player", "level"));
    try testing.expectEqual(0x80, offsetOf(s, "Player", "owner"));
    try testing.expectEqual(0x10, offsetOf(s, "Player", "pos"));
    try testing.expectEqual(0x14, s.fieldPath(player, "pos.y").?.offset);

    const pair = s.findType("Pair").?;
    try testing.expectEqual(8, pair.size);
    try testing.expectEqual(4, offsetOf(s, "Pair", "b"));
    try testing.expectEqual(4, s.findType("Stat").?.size);
}

test "parses everything" {
    var parsed = try parseTest(test_sal, .{ .pointer_size = 8, .namespaces = wraith });
    defer parsed.deinit();
    const s = parsed.schema;
    try expectLayout(s);

    const relation = s.findType("Player.relation").?;
    try testing.expect(relation.nested);
    try testing.expectEqual(6, relation.kind.bitfield.members[2].bit);

    try testing.expectEqual(7, s.findType("LoadError").?.kind.@"error".errors[1].code);
    try testing.expectEqual(-9.8, s.findConstant("gravity").?.value.float);

    const damageable = s.findTrait("Damageable").?;
    try testing.expectEqualStrings("Transform", s.findMethod(damageable, "position").?.trait.name);
    try testing.expectEqual(Schema.Conv.thiscall, s.findMethod(damageable, "damage").?.method.signature.conv);
    try testing.expect(s.findMethod(damageable, "local").?.method.static);

    const impl = s.findImpl("Damageable", "Player").?;
    try testing.expectEqual(Schema.Conv.thiscall, impl.conv.?);
    try testing.expectEqual(12, impl.items[0].source.virtual);
    try testing.expectEqual(.external, impl.items[1].source);
    // The `use` made [Sig] mean the namespaced one
    try testing.expectEqualStrings("wraith", impl.items[1].annotations[0].namespace);
    try testing.expectEqualStrings("health", impl.items[4].source.alias);
    try testing.expectEqualStrings("Rip", impl.items[7].annotations[0].args[1].ident);

    const vt = Schema.findAnnotation(s.findType("Player").?.annotations, "wraith", "VirtualTable").?;
    try testing.expectEqual(13, vt.args[1].call.args[0].int);
}

test "opaque, function and object types" {
    var parsed = try parseTest(test_sal, .{ .pointer_size = 8, .namespaces = wraith });
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expectEqual(.@"opaque", s.findType("Handle").?.kind);
    try testing.expectEqual(1, s.findType("Visitor").?.kind.func.params.len);
    try testing.expectEqual(0, offsetOf(s, "Hooks", "visit"));
    try testing.expectEqual(16, offsetOf(s, "Hooks", "maybe"));
    try testing.expectEqual(32, offsetOf(s, "Hooks", "handle"));
    try testing.expectEqual(40, offsetOf(s, "Hooks", "any"));
    try testing.expectEqual(56, s.findType("Hooks").?.size);
}

test "types print back as written" {
    var parsed = try parseTest(test_sal, .{ .pointer_size = 8, .namespaces = wraith });
    defer parsed.deinit();
    const freecam = parsed.schema.findTrait("Freecam").?;
    var buf: [128]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "onLand", "(fn(Vec3 at, ?Player* near) void listener) void" },
        .{ "load", "(string path, ?u32 limit) []u8" },
        .{ "find", "(u32 id) ?Damageable!LoadError" },
    };
    for (cases) |case| {
        const m = parsed.schema.findMethod(freecam, case[0]).?.method;
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buf, "{f}", .{m.signature}));
    }
    try testing.expect(parsed.schema.findMethod(freecam, "flyTo").?.method.async);
}

test "an array as long as a field prints back, and takes no room" {
    var parsed = try parseTest("struct Pair { u8 a; u32 b; } struct Bag { u32 count; Pair[count] pairs; }", .{ .pointer_size = 8 });
    defer parsed.deinit();
    const s = parsed.schema;
    const pairs = s.findField(s.findType("Bag").?, "pairs").?;
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Pair[count]", try std.fmt.bufPrint(&buf, "{f}", .{pairs.type}));
    try testing.expectEqual(0, s.sizeOf(pairs.type));
    try testing.expectEqual(4, pairs.offset);
}

test "default namespaces need no use" {
    var parsed = try parseTest(
        \\struct A { u32 x; }
        \\trait T { void f(); }
        \\impl T for A { [Sig("90")] f; }
    , .{ .namespaces = wraith, .uses = &.{"wraith"} });
    defer parsed.deinit();
    try testing.expectEqualStrings("wraith", parsed.schema.impls[0].items[0].annotations[0].namespace);
}

test "a tagged struct is a global, as its instance" {
    const tagged: []const schema.Namespace = &.{.{ .name = "wraith", .annotations = &.{ "Sig", "Instance", "Module" } }};
    const options: schema.Options = .{
        .namespaces = tagged,
        .uses = &.{"wraith"},
        .instances = &.{.{ .namespace = "wraith", .name = "Instance", .as = "Sig" }},
    };
    var parsed = try parseTest(
        \\[Instance("48 8B 0D ?? ?? ?? ?? 3D", Rip), Module("game.exe")]
        \\struct Manager { u32 mira; }
    , options);
    defer parsed.deinit();
    const v = parsed.schema.findStatic("Manager.instance").?.static;
    try testing.expectEqualStrings("Manager", v.type.pointer.named);
    // Renamed for the tool, with what's next to it, and still where it was written
    const sig = Schema.findAnnotation(v.annotations, "wraith", "Sig").?;
    try testing.expectEqualStrings("48 8B 0D ?? ?? ?? ?? 3D", sig.args[0].string);
    try testing.expectEqual(std.mem.indexOf(u8, parsed.source, "Instance(").?, sig.at);
    try testing.expect(Schema.findAnnotation(v.annotations, "wraith", "Module") != null);

    var diag: Schema.Diagnostic = .{};
    try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, "[Instance(\"90\")] union U { u32 a; }", options, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "union") != null);
    try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, "[Instance(\"90\")] struct S { [Sig(\"90\")] static S* instance; }", options, &diag));
    // Without the option it's just the struct's own annotation
    var plain = try parseTest("[Instance(\"90\")] struct S { u32 a; }", .{ .namespaces = tagged, .uses = &.{"wraith"} });
    defer plain.deinit();
    try testing.expectEqual(null, plain.schema.findStatic("S.instance"));
}

test "game code is declared where it lives" {
    const source =
        \\[VirtualTable("48 8D 05 ?? ?? ?? ??", Offset(3), Rip)]
        \\struct Entity {
        \\    [8] u32 id;
        \\    [Virtual(2)] void update(f32 dt);
        \\}
        \\struct Player : Entity {
        \\    [0x10] f32 health;
        \\    [Sig("48 89 5C"), Thiscall] f32 heal(f32 amount);
        \\    [Sig("40 53")] static i32 total(u32 n);
        \\    [Sig("48 8B 05", Offset(3), Rip)] static Player* instance;
        \\}
        \\[Sig("E8 ?? ?? ?? ??", Follow)] i32 spawn(Player* at, u32 kind);
        \\[Sig("B8")] static u32 answer;
    ;
    var parsed = try parseTest(source, .{ .namespaces = wraith, .uses = &.{"wraith"} });
    defer parsed.deinit();
    const s = parsed.schema;

    const update = s.findFunction("Player.update").?;
    try testing.expectEqual(2, update.method.virtual.?);
    try testing.expectEqualStrings("Entity", update.owner.?.name);
    try testing.expect(update.hasThis());
    const heal = s.findFunction("Player.heal").?;
    try testing.expectEqual(Schema.Conv.thiscall, heal.method.signature.conv);
    try testing.expectEqualStrings("Sig", heal.method.annotations[0].name);
    try testing.expect(!s.findFunction("Player.total").?.hasThis());
    try testing.expect(!s.findFunction("spawn").?.hasThis());
    try testing.expect(s.findFunction("Player.nope") == null);
    try testing.expectEqualStrings("Player", s.findStatic("Player.instance").?.owner.?.name);
    try testing.expectEqualStrings("answer", s.findStatic("answer").?.static.name);
    // Methods don't change the layout
    try testing.expectEqual(0x14, s.findType("Player").?.size);

    // Signatures by name, with `this` first for methods
    var buf: [128]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "Player.heal", "(Player* self, f32 amount) f32" },
        .{ "Player.update", "(Player* self, f32 dt) void" },
        .{ "Player.total", "(u32 n) i32" },
        .{ "spawn", "(Player* at, u32 kind) i32" },
    };
    for (cases) |case| {
        var named = try schema.parseSignature(testing.allocator, source, case[0], .{ .namespaces = wraith, .uses = &.{"wraith"} }, null);
        defer named.deinit();
        const sig = named.schema.findType(schema.signature_name).?.kind.func;
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buf, "{f}", .{sig}));
    }
    var diag: Schema.Diagnostic = .{};
    try testing.expectError(error.InvalidSchema, schema.parseSignature(testing.allocator, source, "Player.nope", .{ .namespaces = wraith, .uses = &.{"wraith"} }, &diag));
    try testing.expectEqualStrings("there's no function or method named Player.nope", diag.message());
    try testing.expectError(error.NotASignature, schema.parseSignature(testing.allocator, source, "not a (sig", .{}, null));
}

test "winapi is a calling convention" {
    var parsed = try parseTest("trait T { [Winapi] u32 f(); }", .{});
    defer parsed.deinit();
    try testing.expectEqual(Schema.Conv.winapi, parsed.schema.traits[0].methods[0].signature.conv);
}

test "declarations for one kind of code" {
    const source =
        \\[X64] struct Cpu { u64 rax; }
        \\[X86] struct Cpu { u32 eax; }
        \\[X86] const u32 bits = 32;
        \\[X64] const u32 bits = 64;
        \\trait T { void f(Cpu c); }
    ;
    var wide = try parseTest(source, .{ .pointer_size = 8 });
    defer wide.deinit();
    try testing.expectEqualStrings("rax", wide.schema.findType("Cpu").?.kind.@"struct".fields[0].name);
    try testing.expectEqual(64, wide.schema.findConstant("bits").?.value.int);
    var narrow = try parseTest(source, .{ .pointer_size = 4 });
    defer narrow.deinit();
    try testing.expectEqualStrings("eax", narrow.schema.findType("Cpu").?.kind.@"struct".fields[0].name);
    try testing.expectEqual(32, narrow.schema.findConstant("bits").?.value.int);
}

test "inout crosses as a pointer, and counts in the hash" {
    var parsed = try parseTest(
        \\struct Pair { i32 a; i32 b; }
        \\trait T { void f(inout Pair p, inout f32 x, inout f32[3] v); void g(Pair* p, f32* x, f32[3]* v); }
    , .{});
    defer parsed.deinit();
    const ms = parsed.schema.traits[0].methods;
    const f = ms[0].signature;
    try testing.expect(f.params[0].inout and f.params[1].inout and f.params[2].inout and !ms[1].signature.params[0].inout);
    try testing.expectEqualStrings("Pair", f.params[0].inoutType().?.named);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("(inout Pair p, inout f32 x, inout f32[3] v) void", try std.fmt.bufPrint(&buf, "{f}", .{f}));
    // The same ABI as plain pointers, but not the same contract
    try testing.expect(f.params[0].type.eql(ms[1].signature.params[0].type));
    try testing.expect(!f.eql(ms[1].signature));
    try testing.expect(Schema.signatureHash(f) != Schema.signatureHash(ms[1].signature));
}

test "keep marks objects that outlive a call" {
    var parsed = try parseTest(
        \\fn void Cb();
        \\struct Hooks { Cb on; }
        \\trait T { void a(Cb f); void b(keep Cb f); void c(keep ?Hooks h); void d(keep []T all); }
    , .{});
    defer parsed.deinit();
    const ms = parsed.schema.traits[0].methods;
    try testing.expect(!ms[0].signature.params[0].keep);
    for (ms[1..]) |m| try testing.expect(m.signature.params[0].keep);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("(keep Cb f) void", try std.fmt.bufPrint(&buf, "{f}", .{ms[1].signature}));
    // A different contract, so callers built against the other don't match it
    try testing.expect(Schema.methodHash(&ms[0]) != Schema.methodHash(&ms[1]));
}

test "a bundle is one schema across files" {
    const files = [_]schema.File{
        .{ .name = "math.sal", .text = "struct Vec3 { f32 x; f32 y; f32 z; }" },
        .{ .name = "cam.sal", .text =
        \\use wraith;
        \\trait Camera { Vec3 at(); }
        \\struct Cam { Vec3 pos; }
        \\impl Camera for Cam { [Sig("90")] at; }
        },
    };
    const text = try schema.bundle(testing.allocator, &files);
    defer testing.allocator.free(text);
    var parsed = try parseTest(text, .{ .namespaces = wraith });
    defer parsed.deinit();
    // Types from one file in another's, and each file's own `use`
    try testing.expectEqual(12, parsed.schema.findType("Cam").?.size);
    try testing.expectEqualStrings("wraith", parsed.schema.impls[0].items[0].annotations[0].namespace);
}

test "problems in a bundle say which file" {
    const text = try schema.bundle(testing.allocator, &.{
        .{ .name = "ok.sal", .text = "struct A { u32 x; }" },
        .{ .name = "bad.sal", .text = "struct B { u32 y; }\nstruct C { D d; }" },
    });
    defer testing.allocator.free(text);
    var diag: Schema.Diagnostic = .{};
    try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, text, .{}, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "bad.sal:2:"));
    try testing.expectError(error.InvalidFileName, schema.bundle(testing.allocator, &.{.{ .name = "a\"b", .text = "" }}));
}

test "pointers to arrays are fine as parameters" {
    var parsed = try parseTest("trait T { u8[4]* f(u8[4]* in, []u8 any); }", .{});
    defer parsed.deinit();
}

test "32-bit layout" {
    var parsed = try parseTest(
        \\struct S { u8 a; void* p; []u8 bytes; u64 big; }
    , .{ .pointer_size = 4 });
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expectEqual(4, offsetOf(s, "S", "p"));
    try testing.expectEqual(8, offsetOf(s, "S", "bytes"));
    try testing.expectEqual(16, offsetOf(s, "S", "big"));
    try testing.expectEqual(24, s.findType("S").?.size);
}

test "mistakes say where and why" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "struct A { u32 x; void f(); }", "1:19: A.f needs to say where it is" },
        // C# capitalises members and drops underscores, so these are one name there
        .{ "namespace N; namespace T { fn void Tick(); } trait T { void tick(); }", "T.tick and N.T.Tick are one name in C#" },
        .{ "namespace N; trait T { void on_tick(); void onTick(); }", "T.on_tick and N.T.onTick are one name in C#" },
        .{ "namespace N; trait T { void runAsync(); async void run(); }", "T.runAsync and N.T.run are one name in C#" },
        .{ "namespace N; struct S { u32 max_hp; u32 maxHp; }", "S.max_hp and N.S.maxHp are one name in C#" },
        .{ "namespace N; enum E : u8 { pos_y, posY }", "E.pos_y and N.E.posY are one name in C#" },
        .{ "namespace N; error E { unsupported = 1 }", "every result can already fail with Unsupported" },
        .{ "struct A { u32 x; [Virtual(1)] void x(); }", "A already has a field x" },
        .{ "struct A { u32 x; [Virtual(1)] static void f(); }", "a static method can't have [Virtual]" },
        .{ "struct A { u32 x; static u32 count; }", "A.count needs to say where it is" },
        .{ "union U { u32 x; [Virtual(1)] void f(); }", "a union only holds data" },
        .{ "i32 spawn(u32 kind);", "spawn needs to say where it is" },
        .{ "[Virtual(2)] i32 spawn(u32 kind);", "a function can't have [Virtual]" },
        .{ "struct A { u32 x; } [wraith.Sig(\"90\")] static u32 A;", "already something named A" },
        .{ "strcut A { u32 x; }", "expected struct, union" },
        .{ "struct A { B b; }", "there's no type or trait named B" },
        .{ "struct A { A a; }", "A contains itself" },
        .{ "struct A : B { } struct B : A { }", "go in a circle" },
        .{ "[Size(2)] struct A { u32 x; }", "is [Size(0x2)], but its fields need 0x4" },
        .{ "struct A { [0] u32 x; [2] u16 y; }", "A.y at 0x2 overlaps x" },
        .{ "struct A { ?u32 x; }", "in memory, ? only goes on pointers" },
        .{ "struct A { u32!E x; } error E { X }", "A.x: a result like 'T!E' is only for returns" },
        .{ "struct A { void x; }", "A.x: void is only for returns" },
        .{ "enum K : u8 { a, b } union U : K { u32 a; }", "U has no member for K.b" },
        .{ "enum K : u8 { a } union U : K { u32 a; u32 c; }", "U.c: K has no value called that" },
        .{ "struct K { u32 x; } union U : K { u32 x; }", "U's tag K isn't an enum" },
        .{ "enum K : u8 { tag } union U : K { u32 tag; }", "members can't be called tag or payload" },
        .{ "enum K : u8 { a } union U<T> : K { T a; }", "a tagged union can't be generic" },
        .{ "struct A { u32 x; } struct A { u32 y; }", "already something named A" },
        .{ "[Sig(\"90\")] struct A { u32 x; }", "there's no [Sig]" },
        .{ "[foo.Bar] struct A { u32 x; }", "there's no namespace 'foo'" },
        .{ "struct A { u32 x; } use wraith;", "`use` goes at the top" },
        .{ "enum E : u8 { a = 300 }", "E.a = 300 doesn't fit in a u8" },
        .{ "struct A { u8[n] xs; }", "A has no field n for xs's length" },
        .{ "struct A { f32 n; u8[n] xs; }", "A.n has the length of xs, so it has to be a whole number" },
        .{ "struct A { u32 n; } [wraith.Sig(\"90\")] static u8[n] xs;", "an array as long as n only goes on a struct's field" },
        .{ "enum E : u8 { a = 1, b = 1 }", "E.a and E.b are both 1" },
        .{ "bitfield F : u8 { u8 a : 6; u8 b : 4; }", "F.b goes past bit 8" },
        .{ "bitfield F : u8 { u8 a : 4; [Bit(2)] bool b; }", "F.b overlaps a" },
        .{ "error E { A = 0 }", "codes start at 1" },
        .{ "error E { A = 4294967293 }", "the top three codes are Cancelled, Unsupported and Gone" },
        .{ "error E { Gone }", "every result can already fail with Gone" },
        .{ "trait T { u32 x; }", "a trait only has methods" },
        .{ "trait T { void f(E e); } error E { X }", "E is an error set" },
        .{ "trait T { void f(u32!E e); } error E { X }", "only for returns" },
        .{ "trait T { void f(u32 a, u32 a); }", "already a parameter named a" },
        .{ "trait T { void f(keep u32 a); }", "keep is for objects outliving the call, and a has none" },
        .{ "struct S { [X64] u32 x; }", "can't have [X64]" },
        .{ "[X64] [X86] struct S { u32 x; }", "there's already an [X64] or [X86]" },
        .{ "trait T { void f(inout string s); }", "inout is for numbers, enums, bitfields, structs, unions and arrays of them, not string" },
        .{ "trait T { void f(inout T t); }", "inout is for numbers" },
        .{ "trait A { void f(); } trait B { void f(); } trait C : A, B { }", "C: A.f and B.f have the same name" },
        .{ "trait A : B { } trait B : A { }", "go in a circle" },
        .{ "trait T { u32 data(); }", "T.data: objects and tables use that name" },
        .{ "trait T { void f(); } struct S { u32 x; } impl T for S { g = field x; }", "T has no method g" },
        .{ "trait T { void f(); } struct S { u32 x; } impl T for S { f; }", "f needs to say where it is" },
        .{ "trait T { f32 f(); } struct S { u32 x; } impl T for S { f = field x; }", "f isn't a getter or setter of x, a u32" },
        .{ "trait T { u32 f(); } struct S { u32 x; } impl T for S { f = field y; }", "S has no field y" },
        .{ "trait T { u32 f(); u32 g(); } struct S { u32 x; } impl T for S { f = fn g; }", "g isn't in this impl" },
        .{ "trait T { u32 f(); f32 g(); } struct S { f32 y; } impl T for S { g = field y; f = fn g; }", "f and g have different signatures" },
        .{ "trait T { static u32 f(); } struct S { u32 x; } impl T for S { [Virtual(1)] f; }", "f is static" },
        .{ "trait T { } struct S { u32 x; } impl T for S; impl T for S;", "already an impl T for S" },
        .{ "const u8 x = 256;", "x = 256 doesn't fit in a u8" },
        .{ "const u8 x = \"a\";", "x is a u8, so it can't be string" },
        .{ "struct A { u32[4 x; }", "expected ']'" },
        .{ "struct A { u32 x; ", "found the end of the file" },
        .{ "trait T { void f(u32[] x); }", "a slice's [] goes in front" },
        .{ "trait T { void f(u8[4] x); }", "C can't pass an array by value" },
        .{ "opaque O; struct A { O o; }", "only goes behind a pointer" },
        .{ "opaque O; trait T { void f(O o); }", "O is opaque, so it only goes behind a pointer" },
        .{ "fn void F(u8[4] x);", "C can't pass an array by value" },
    };
    for (cases) |case| {
        var diag: Schema.Diagnostic = .{};
        if (schema.parse(testing.allocator, case[0], .{ .namespaces = wraith }, &diag)) |p| {
            var parsed = p;
            parsed.deinit();
            std.debug.print("no error for: {s}\n", .{case[0]});
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqual(error.InvalidSchema, err);
            if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
                std.debug.print("for: {s}\nwanted: {s}\ngot:    {s}\n", .{ case[0], case[1], diag.message() });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "types typed in, and lookups through bases" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try schema.parseType(arena.allocator(), " Player*[4] ", null);
    try testing.expectEqual(4, t.array.len);
    try testing.expectEqualStrings("Player", t.array.child.pointer.named);
    var diag: schema.Diagnostic = .{};
    try testing.expectError(error.InvalidSchema, schema.parseType(arena.allocator(), "u8 x", &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "the end of the type") != null);

    var p = try schema.parse(testing.allocator, test_sal, .{ .namespaces = wraith }, null);
    defer p.deinit();
    const s = p.schema;
    const player = s.findType("Player").?;
    const id = s.fieldOf(player, "id").?;
    try testing.expectEqualStrings("Entity", id.owner.name);
    try testing.expectEqual(0x8, id.field.offset);
    try testing.expectEqual(2, s.methodOf(player, "attack").?.method.virtual.?);
    try testing.expectEqualStrings("count", s.staticOf(player, "count").?.static.name);
    const job = s.findType("Job").?;
    try testing.expectEqualStrings("mage", Schema.enumName(job, 2).?);
    try testing.expectEqual(3, Schema.enumValue(job, "thief").?);
    try testing.expectEqual(4, Schema.findBits(s.findType("Flags").?, "level").?.bit);
    try testing.expectEqual(4 * @as(usize, s.pointer_size), s.sizeOf(t).?);
}

test "names resolve from where they're written, outward" {
    var parsed = try parseTest(
        \\file "a.sal";
        \\struct Item { u32 top; }
        \\namespace Game {
        \\    struct Item { u32 game; }
        \\    namespace Scene {
        \\        struct Node { Item* item; Scene.Node* next; Game.Item* again; }
        \\    }
        \\    struct Holder { Scene.Node node; }
        \\}
        \\file "b.sal";
        \\use Game.Scene;
        \\struct Outside { Node node; Item item; }
        \\file "c.sal";
        \\namespace Tools;
        \\[wraith.Sig("90")] i32 spawn(Game.Scene.Node* at);
        \\[wraith.Sig("90")] static u32 count;
    , .{ .namespaces = wraith });
    defer parsed.deinit();
    const s = parsed.schema;
    const node = s.findType("Game.Scene.Node").?;
    // The inner Item wins, and either spelling of itself is the same
    try testing.expectEqualStrings("Game.Item", s.findField(node, "item").?.type.pointer.named);
    try testing.expectEqualStrings("Game.Scene.Node", s.findField(node, "next").?.type.pointer.named);
    try testing.expectEqualStrings("Game.Item", s.findField(node, "again").?.type.pointer.named);
    try testing.expectEqualStrings("Game.Scene.Node", s.findField(s.findType("Game.Holder").?, "node").?.type.named);
    // A `use` doesn't hide the top's
    const outside = s.findType("Outside").?;
    try testing.expectEqualStrings("Game.Scene.Node", s.findField(outside, "node").?.type.named);
    try testing.expectEqualStrings("Item", s.findField(outside, "item").?.type.named);
    // Functions and statics are in namespaces too, and found by their whole name
    try testing.expect(!s.findFunction("Tools.spawn").?.hasThis());
    try testing.expectEqualStrings("count", s.findStatic("Tools.count").?.static.name[6..]);
}

test "files with no namespace of their own get the one the options give" {
    var parsed = try parseTest(
        \\file "kai/player.sal";
        \\struct Player { u32 hp; }
        \\file "kai/world.sal";
        \\namespace World { struct Cell { u8 kind; } }
        \\file "wraith/math.sal";
        \\namespace Wraith;
        \\struct Vec3 { f32 x; f32 y; f32 z; }
        \\struct Point { i32 x; i32 y; }
        \\file "kai/party.sal";
        \\struct Point { u8 slot; }
        \\struct Party { Player* leader; Vec3 at; Point mine; Wraith.Point theirs; World.Cell cell; }
    , .{ .file_namespaces = &.{.{ .prefix = "kai/", .namespace = "Kai" }}, .global_uses = &.{"Wraith"} });
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expect(s.findType("Kai.Player") != null);
    // A namespace it names is that one, not one inside its own
    try testing.expect(s.findType("World.Cell") != null);
    const party = s.findType("Kai.Party").?;
    try testing.expectEqualStrings("Kai.Player", s.findField(party, "leader").?.type.pointer.named);
    // A namespace every file uses, like C#'s `global using`, and its own namespace's is closer
    try testing.expectEqualStrings("Wraith.Vec3", s.findField(party, "at").?.type.named);
    try testing.expectEqualStrings("Kai.Point", s.findField(party, "mine").?.type.named);
    try testing.expectEqualStrings("Wraith.Point", s.findField(party, "theirs").?.type.named);
    try testing.expectEqualStrings("World.Cell", s.findField(party, "cell").?.type.named);
}

test "inside a type, what's nested in it comes first" {
    var parsed = try parseTest(
        \\namespace Wraith;
        \\struct Event { u8 outer; }
        \\trait Vfs { Event next(); Wraith.Event other(); }
        \\namespace Vfs { struct Event { u8 inner; } struct Holder { Event e; } }
        \\struct Elsewhere { Event e; Vfs.Event v; }
    , .{});
    defer parsed.deinit();
    const s = parsed.schema;
    const vfs = s.findTrait("Wraith.Vfs").?;
    try testing.expectEqualStrings("Wraith.Vfs.Event", vfs.methods[0].signature.ret.named);
    try testing.expectEqualStrings("Wraith.Event", vfs.methods[1].signature.ret.named);
    try testing.expectEqualStrings("Wraith.Vfs.Event", s.findField(s.findType("Wraith.Vfs.Holder").?, "e").?.type.named);
    const elsewhere = s.findType("Wraith.Elsewhere").?;
    try testing.expectEqualStrings("Wraith.Event", s.findField(elsewhere, "e").?.type.named);
    try testing.expectEqualStrings("Wraith.Vfs.Event", s.findField(elsewhere, "v").?.type.named);
}

test "namespaces every file uses are at the level of its own uses" {
    var diag: Schema.Diagnostic = .{};
    const source =
        \\file "a.sal";
        \\namespace A { struct X { u8 a; } }
        \\namespace B { struct X { u8 b; } }
        \\file "b.sal";
        \\use B;
        \\struct Y { X x; }
    ;
    try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, source, .{ .global_uses = &.{"A"} }, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "X could be") != null);
}

test "generics are made for each set of types they're used with" {
    var parsed = try parseTest(
        \\namespace Std {
        \\    struct Vector<T> { T* first; T* last; T* end; }
        \\    struct Pair<A, B> { A a; B b; }
        \\    struct Map<K, V> { Vector<Pair<K, V>> items; }
        \\}
        \\struct Item { u8 x; }
        \\struct Bag : Std.Vector<Item> {
        \\    Std.Map<u32, Item*> byId;
        \\    Std.Pair<u8, u64> odd;
        \\    Std.Vector<Item> same;
        \\}
    , .{ .pointer_size = 8 });
    defer parsed.deinit();
    const s = parsed.schema;
    const bag = s.findType("Bag").?;
    try testing.expectEqualStrings("Std.Vector<Item>", bag.kind.@"struct".base.?);
    try testing.expectEqualStrings("Std.Vector<Item>", s.findField(bag, "same").?.type.named);
    try testing.expectEqualStrings("Item", s.findField(s.findType("Std.Vector<Item>").?, "first").?.type.pointer.named);
    // Laid out like any struct, each with its own types
    try testing.expectEqual(16, s.findType("Std.Pair<u8, u64>").?.size);
    try testing.expectEqual(8, offsetOf(s, "Std.Pair<u8, u64>", "b"));
    const items = s.findField(s.findType("Std.Map<u32, Item*>").?, "items").?;
    try testing.expectEqualStrings("Std.Vector<Std.Pair<u32, Item*>>", items.type.named);
    try testing.expectEqualStrings("Item", s.findField(s.findType("Std.Pair<u32, Item*>").?, "b").?.type.pointer.named);
    // One of each, and the generics themselves aren't types
    var vectors: usize = 0;
    for (s.types) |t| vectors += @intFromBool(std.mem.startsWith(u8, t.name, "Std.Vector<"));
    try testing.expectEqual(2, vectors);
    try testing.expectEqual(null, s.findType("Std.Vector"));
}

test "namespace and generic mistakes say what's wrong" {
    const cases = [_][2][]const u8{
        .{ "struct List<T> { T* first; } struct A { List<u8, u16> l; }", "List takes 1 type, not 2" },
        .{ "struct List<T> { T* first; } struct A { List l; }", "List is generic, so it needs its types" },
        .{ "struct B { u8 x; } struct A { B<u8> b; }", "B isn't generic" },
        .{ "struct A { Nope<u8> n; }", "there's no generic type named Nope" },
        .{ "struct Grow<T> { Grow<T*>* next; } struct A { Grow<u8> g; }", "makes types from itself without end" },
        .{ "struct List<T> { u8 x; } struct List { u8 y; }", "there's already something named List" },
        .{ "namespace A { struct X { u8 a; }", "namespace A needs a '}'" },
        .{ "namespace A { namespace B; }", "is for the whole file" },
        .{ "namespace A { struct X {} } namespace B { struct X {} } use A; struct Y { X x; }", "`use` goes at the top" },
        .{ "file \"a.sal\";\nnamespace A { struct X { u8 a; } }\nnamespace B { struct X { u8 b; } }\nfile \"b.sal\";\nuse A;\nuse B;\nstruct Y { X x; }", "X could be A.X or B.X" },
    };
    for (cases) |case| {
        var diag: Schema.Diagnostic = .{};
        try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, case[0], .{}, &diag));
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("expected '{s}' in '{s}'\n", .{ case[1], diag.message() });
            return error.TestUnexpectedResult;
        }
    }
}

test "names given as text are found from a namespace, like they are in schemas" {
    var sig_diag: Schema.Diagnostic = .{};
    var with_home = schema.parseSignature(testing.allocator, "file \"kai/game.sal\";\nstruct Player { u32 hp; }", "fn void (Player* p)", .{ .file_namespaces = &.{.{ .prefix = "kai/", .namespace = "Kai" }}, .namespace = "Kai" }, &sig_diag) catch |err| {
        std.debug.print("{s}\n", .{sig_diag.message()});
        return err;
    };
    defer with_home.deinit();
    // The signature's names are found from there, and its type's still at the top
    const sig = with_home.schema.findType(schema.signature_name).?.kind.func;
    try testing.expectEqualStrings("Kai.Player", sig.params[0].type.pointer.named);
    var parsed = try parseTest(
        \\file "kai/game.sal";
        \\struct Player { [wraith.Sig("90")] void heal(u32 amount); }
        \\file "other/game.sal";
        \\namespace Other;
        \\struct Player { [wraith.Sig("90")] void heal(f32 amount); }
    , .{ .namespaces = wraith, .file_namespaces = &.{.{ .prefix = "kai/", .namespace = "Kai" }} });
    defer parsed.deinit();
    const s = parsed.schema;
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Kai.Player.heal", s.nameFrom(&buf, "Kai", "Player.heal"));
    try testing.expectEqualStrings("Other.Player.heal", s.nameFrom(&buf, "Kai", "Other.Player.heal"));
    try testing.expectEqualStrings("Player.heal", s.nameFrom(&buf, "", "Player.heal"));
}

test "signatures name namespaced code and generics" {
    const source =
        \\namespace Game {
        \\    struct Box<T> { T value; }
        \\    struct Player { [Sig("90")] f32 heal(f32 amount); }
        \\}
    ;
    var buf: [128]u8 = undefined;
    var named = try schema.parseSignature(testing.allocator, source, "Game.Player.heal", .{ .namespaces = wraith, .uses = &.{"wraith"} }, null);
    defer named.deinit();
    try testing.expectEqualStrings("(Game.Player* self, f32 amount) f32", try std.fmt.bufPrint(&buf, "{f}", .{named.schema.findType(schema.signature_name).?.kind.func}));
    var written = try schema.parseSignature(testing.allocator, source, "fn void (Game.Box<u16>* b)", .{ .namespaces = wraith, .uses = &.{"wraith"} }, null);
    defer written.deinit();
    try testing.expectEqual(2, written.schema.findType("Game.Box<u16>").?.size);
}

test "a tagged union is its tag, then a union of what its members hold" {
    var parsed = try parseTest("enum K : u8 { circle, rect, none } struct Rect { f32 w; f32 h; } union Shape : K { f32 circle; Rect rect; void none; }", .{ .pointer_size = 8 });
    defer parsed.deinit();
    const s = parsed.schema;
    const shape = s.findType("Shape").?;
    try testing.expectEqualStrings("K", shape.kind.@"struct".tagged.?.tag);
    try testing.expectEqual(3, shape.kind.@"struct".tagged.?.members.len);
    try testing.expectEqual(12, shape.size);
    try testing.expectEqual(0, offsetOf(s, "Shape", "tag"));
    try testing.expectEqual(4, offsetOf(s, "Shape", "payload"));
    // Only what holds something is in the payload
    try testing.expectEqual(2, s.findType("Shape.Members").?.kind.@"union".fields.len);
}

const family_sal =
    \\family Ed8 { Cs1 [X86], Cs3, Cs4 }
    \\
    \\struct Camera {
    \\    [0x34, Cs3: 0x38, Cs4: 0x40]
    \\    f32 fov;
    \\
    \\    // Only in the games listed
    \\    [Cs3: 0x80, Cs4: 0x90]
    \\    f32 goal_fov;
    \\
    \\    [wraith.Sig("E8 ?? ?? ?? ??", Rip), Cs1: wraith.Str("camera")]
    \\    void apply(bool smoothed);
    \\
    \\    Party* party;
    \\}
    \\
    \\[Only(Cs3, Cs4)]
    \\struct Minimap {
    \\    u32 zoom;
    \\}
    \\
    \\[Size(0x10), Cs1: Size(0x8)]
    \\struct Party {
    \\    u8 slots;
    \\}
;

const family_options: schema.Options = .{ .namespaces = &.{.{ .name = "wraith", .annotations = &.{ "Sig", "Str" }, .groups = &.{&.{ "Sig", "Str" }} }} };

test "a family's games each get its declarations, with their own values" {
    var options = family_options;
    options.pointer_size = 8;
    var parsed = try parseTest(family_sal, options);
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expectEqual(0x38, offsetOf(s, "Ed8.Cs3.Camera", "fov"));
    try testing.expectEqual(0x40, offsetOf(s, "Ed8.Cs4.Camera", "fov"));
    try testing.expectEqual(0x90, offsetOf(s, "Ed8.Cs4.Camera", "goal_fov"));
    // Names resolve in the game's own namespace
    try testing.expectEqualStrings("Ed8.Cs4.Party", s.findField(s.findType("Ed8.Cs4.Camera").?, "party").?.type.pointer.named);
    try testing.expect(s.findType("Ed8.Cs3.Minimap") != null);
    // Cs1 is x86, so this build drops it
    try testing.expect(s.findType("Ed8.Cs1.Camera") == null);
    try testing.expectEqual(Schema.Conv.c, s.findFunction("Ed8.Cs3.Camera.apply").?.method.signature.conv);

    const f = s.findFamily("Ed8").?;
    try testing.expectEqual(3, f.games.len);
    try testing.expectEqual(4, f.games[0].pointer_size.?);
    // What a game has is kept even when this build drops it
    const has = struct {
        fn in(list: []const []const u8, n: []const u8) bool {
            for (list) |x| if (std.mem.eql(u8, x, n)) return true;
            return false;
        }
    };
    try testing.expect(has.in(f.games[0].members, "Camera.fov"));
    try testing.expect(!has.in(f.games[0].members, "Camera.goal_fov"));
    try testing.expect(!has.in(f.games[0].names, "Minimap"));
    try testing.expect(has.in(f.games[2].names, "Minimap"));
    try testing.expect(has.in(f.games[2].members, "Camera.goal_fov"));
    try testing.expectEqualStrings("Cs4", s.gameOf("Ed8.Cs4.Camera").?.game.name);
}

test "a family's x86 games, and their methods taking this in ecx" {
    var options = family_options;
    options.pointer_size = 4;
    var parsed = try parseTest(family_sal, options);
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expectEqual(0x34, offsetOf(s, "Ed8.Cs1.Camera", "fov"));
    try testing.expect(s.findField(s.findType("Ed8.Cs1.Camera").?, "goal_fov") == null);
    try testing.expect(s.findType("Ed8.Cs1.Minimap") == null);
    try testing.expect(s.findType("Ed8.Cs3.Camera") != null);
    try testing.expectEqual(0x8, s.findType("Ed8.Cs1.Party").?.size);
    const apply = s.findFunction("Ed8.Cs1.Camera.apply").?.method;
    try testing.expectEqual(Schema.Conv.thiscall, apply.signature.conv);
    // Cs1's own Str stands in for the family's Sig
    try testing.expectEqual(1, apply.annotations.len);
    try testing.expectEqualStrings("Str", apply.annotations[0].name);
    try testing.expectEqualStrings("Sig", s.findFunction("Ed8.Cs3.Camera.apply").?.method.annotations[0].name);
}

test "a family can be used from another file, and namespaces can be for one pointer size" {
    const files = [_]schema.File{
        .{ .name = "family.sal", .text = "family Trails { Kai, Kuro }" },
        .{ .name = "camera.sal", .text = "family Trails;\nstruct Camera { [0x10, Kuro: 0x20] f32 fov; }" },
        .{ .name = "old.sal", .text = "[X86] namespace Old;\nstruct Camera { f32 fov; [Virtual(1)] void apply(); [Virtual(2), Cdecl] void reset(); }" },
    };
    const text = try schema.bundle(testing.allocator, &files);
    defer testing.allocator.free(text);
    var parsed = try parseTest(text, .{ .pointer_size = 8 });
    defer parsed.deinit();
    try testing.expectEqual(0x20, offsetOf(parsed.schema, "Trails.Kuro.Camera", "fov"));
    try testing.expect(parsed.schema.findType("Old.Camera") == null);
    var x86 = try parseTest(text, .{ .pointer_size = 4 });
    defer x86.deinit();
    try testing.expectEqual(Schema.Conv.thiscall, x86.schema.findFunction("Old.Camera.apply").?.method.signature.conv);
    try testing.expectEqual(Schema.Conv.cdecl, x86.schema.findFunction("Old.Camera.reset").?.method.signature.conv);
}

test "families' games are in their family's namespace, so two can have the same games" {
    const files = [_]schema.File{
        .{ .name = "fdk/family.sal", .text = "family Fdk { Kai, Kuro }\nstruct Camera { [Kai: 0x10, Kuro: 0x20] f32 fov; }" },
        .{ .name = "trails.sal", .text = "family Trails { Kai, Kuro }\nstruct Camera { [0x30] f32 fov; }" },
    };
    const text = try schema.bundle(testing.allocator, &files);
    defer testing.allocator.free(text);
    var parsed = try parseTest(text, .{ .namespace = "Trails", .file_namespaces = &.{.{ .prefix = "fdk/", .namespace = "Fdk" }} });
    defer parsed.deinit();
    try testing.expectEqual(0x20, offsetOf(parsed.schema, "Fdk.Kuro.Camera", "fov"));
    try testing.expectEqual(0x30, offsetOf(parsed.schema, "Trails.Kuro.Camera", "fov"));
}

test "the options can keep one game of a family, dropping the rest like another pointer size's" {
    var options = family_options;
    options.pointer_size = 8;
    options.games = &.{.{ .family = "Ed8", .game = "Cs4" }};
    var parsed = try parseTest(family_sal, options);
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expect(s.findType("Ed8.Cs4.Camera") != null);
    try testing.expect(s.findType("Ed8.Cs3.Camera") == null);
    try testing.expect(s.findFunction("Ed8.Cs3.Camera.apply") == null);
    // What a dropped game has is still known
    const f = s.findFamily("Ed8").?;
    try testing.expect(!Schema.Family.builds(f.games[1], 8));
    for (f.games[1].names) |n| {
        if (std.mem.eql(u8, n, "Minimap")) break;
    } else return error.TestUnexpectedResult;
}

test "family mistakes name the game" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "family F { A, B } struct S { [0x0] u32 x; [0x2, B: 0x4] u16 y; }", "F.A.S.y at 0x2 overlaps x" },
        .{ "family F { A, B } struct S { [0x0] u32 x; [A: 0x4, B: 0x2] u16 y; }", "F.B.S.y at 0x2 overlaps x" },
        .{ "family F { A, B } struct S { [C: 0x4] u32 x; }", "F has no game C" },
        .{ "struct S { [A: 0x4] u32 x; }", "only go in a family" },
        .{ "family F { A } family F { B }", "already a family F" },
        .{ "family G;", "there's no family G" },
        .{ "family F { A, A }", "F already has a game A" },
        .{ "family F { A } namespace N;", "can't have namespaces in it" },
        .{ "family F { A } struct S { [A: X86] u32 x; }", "goes in its family" },
        .{ "family F { A, B } struct S { [A: 0x4, A: 0x8] u32 x; }", "there's already an offset" },
        .{ "family F { A, B } [A] struct S { u32 x; }", "for only some games, write [Only(A)]" },
        .{ "family F { A, B } [Only(C)] struct S { u32 x; }", "F has no game C" },
        .{ "family F { A, B } [Only(A, A)] struct S { u32 x; }", "A is already listed" },
        .{ "[Only(A)] struct S { u32 x; }", "[Only] lists a family's games, so it goes in a family" },
    };
    for (cases) |c| {
        var diag: Schema.Diagnostic = .{};
        if (schema.parse(testing.allocator, c[0], .{ .pointer_size = 8 }, &diag)) |p| {
            var parsed = p;
            parsed.deinit();
            std.debug.print("parsed but expected: {s}\n", .{c[1]});
            return error.TestUnexpectedResult;
        } else |_| {}
        if (std.mem.indexOf(u8, diag.message(), c[1]) == null) {
            std.debug.print("expected '{s}', got '{s}'\n", .{ c[1], diag.message() });
            return error.TestUnexpectedResult;
        }
    }
}

test "each game's own locator of a group, with no default" {
    var options: schema.Options = .{ .any_namespace = true, .namespaces = &.{.{ .name = "wraith", .groups = &.{&.{ "Sig", "Str" }} }} };
    options.pointer_size = 8;
    options.uses = &.{"wraith"};
    var parsed = try parseTest(
        \\family F { A [X64], B [X64] }
        \\struct S {
        \\    [A: Str("x"), B: Sig("90")]
        \\    i32 f();
        \\}
    , options);
    defer parsed.deinit();
    try testing.expect(parsed.schema.findFunction("F.A.S.f") != null);
    try testing.expect(parsed.schema.findFunction("F.B.S.f") != null);
}

test "a struct's constants, with a value per game" {
    var parsed = try parseTest(
        \\family F { A, B }
        \\struct S {
        \\    u32 x;
        \\    const u32 add = 8;
        \\    [0x19, B: 0x11] const u32 party;
        \\    [B: 3] const u32 only_b;
        \\}
    , .{ .pointer_size = 8 });
    defer parsed.deinit();
    const s = parsed.schema;
    try testing.expectEqual(8, s.findConstant("F.A.S.add").?.value.int);
    try testing.expectEqual(0x19, s.findConstant("F.A.S.party").?.value.int);
    try testing.expectEqual(0x11, s.findConstant("F.B.S.party").?.value.int);
    try testing.expect(s.findConstant("F.A.S.only_b") == null);
    try testing.expectEqual(3, s.findConstant("F.B.S.only_b").?.value.int);
    const b = s.findFamily("F").?.games[1];
    for (b.members) |m| {
        if (std.mem.eql(u8, m, "S.only_b")) break;
    } else return error.TestUnexpectedResult;
}

test "a constant's mistakes" {
    const cases = [_][2][]const u8{
        .{ "struct S { u32 x; const u32 x = 1; }", "S already has a field x" },
        .{ "[4] const u32 n = 4;", "has its value in [..] already" },
        .{ "union U { u32 a; const u32 n = 1; }", "a union only holds data" },
        .{ "struct S { const u8 n = 300; }", "doesn't fit in a u8" },
    };
    for (cases) |c| {
        var diag: Schema.Diagnostic = .{};
        var parsed = schema.parse(testing.allocator, c[0], .{ .pointer_size = 8 }, &diag) catch {
            if (std.mem.indexOf(u8, diag.message(), c[1]) == null) {
                std.debug.print("expected '{s}', got '{s}'\n", .{ c[1], diag.message() });
                return error.TestUnexpectedResult;
            }
            continue;
        };
        parsed.deinit();
        std.debug.print("expected '{s}' from '{s}'\n", .{ c[1], c[0] });
        return error.TestUnexpectedResult;
    }
}

test "fields can have defaults, which have to fit" {
    var parsed = try parseTest(
        \\struct Vec3 { f32 x; f32 y; f32 z; }
        \\enum Mode : u8 { walk, run }
        \\struct Move {
        \\    Vec3 scale = { x: 1, y: 1, z: 1 };
        \\    f32 weight = 0.5;
        \\    u32 tries = 3;
        \\    Mode mode = run;
        \\    string name = "kai";
        \\    bool on = true;
        \\}
    , .{});
    defer parsed.deinit();
    const s = parsed.schema;
    const move = s.findType("Move").?;
    try testing.expectEqual(3, s.findField(move, "tries").?.default.?.int);
    try testing.expectEqualStrings("run", s.findField(move, "mode").?.default.?.name);
    try testing.expectEqualStrings("y", s.findField(move, "scale").?.default.?.fields[1].name);

    const bad = [_][]const u8{
        "struct S { u8 n = 300; }",
        "struct S { u8 n = \"text\"; }",
        "enum E : u8 { a } struct S { E e = b; }",
        "struct V { f32 x; } struct S { V v = { y: 1 }; }",
        "struct V { f32 x; } struct S { V v = { x: 1, x: 2 }; }",
        "union U { u32 a = 1; f32 b; }",
    };
    var diag: Schema.Diagnostic = .{};
    for (bad) |text| try testing.expectError(error.InvalidSchema, schema.parse(testing.allocator, text, .{}, &diag));
}
