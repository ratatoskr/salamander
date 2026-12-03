//! `salamander-gen zig <out.zig> <in> [--pointer-size N] [--runtime NAME] [--use NS]... [--global-use NS]... [--namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--check]`
//! `salamander-gen c <out.h> <in> [--pointer-size N] [--prefix P] [--core] [--check]`
//! `salamander-gen cs <out.cs> <in> [--pointer-size N] [--namespace NS] [--class NAME] [--core] [--check]`
//! `salamander-gen rust <out.rs> <in> [--pointer-size N] [--namespace MOD] [--core] [--alias PREFIX=PATH]... [--check]`
//! `salamander-gen cpp <out.hpp> <in> [--pointer-size N] [--namespace NS] [--core] [--alias PREFIX=HEADER]... [--check]`
//! `--namespace NS` is where files that don't say a namespace go, and C#'s home for its `Raw`. C++ puts what has no namespace there. `--class
//! NAME` is C#'s class with the constants.
//! `--file-namespace PREFIX=NS` puts files whose names start with PREFIX in NS instead, like a
//! dependency's `freecam/=Freecam`.
//! `--global-use NS` lets every file use NS's types by their short names, like C#'s `global using`.
//! `salamander-gen json <out.json> <in> [--pointer-size N] [--namespace NS] [--class NAME] [--prefix P]`, everything with
//! docs and layouts, and how each language writes it, for docs and tools. The flags mean what they do for each language.
//! `salamander-gen ts <out.d.ts> <in> [--module NAME]` and `lua <out.lua> <in> [--module NAME]`, typings for scripts'
//! editors, with each top namespace a global, or on what `NAME` gives.
//! `salamander-gen bundle <out.sal> <in>`
//! `<in>` is a `.sal` file or a folder whose `.sal` files, nested too, make one schema.
//! `--use NS` puts a tool's namespace in scope, like a `use` in every file.
//! `--with NAME DIR` adds another folder's `.sal` files, named `NAME/...`, like a dependency's.
//! `--alias PREFIX=MODULE` takes what files starting with PREFIX declare from the Zig module MODULE,
//! like `--alias wraith/=wraith_api_zig`, so the types are the ones that module already has. For C
//! it's a header to include, like `--alias wraith/=wraith.h`, the same for C++, and for C# a namespace.
//! `--check` writes nothing and fails if the output isn't what it would write.

const std = @import("std");
const salamander_schema = @import("salamander_schema");
const salamander_zig = @import("salamander_zig");
const salamander_c = @import("salamander_c");
const salamander_cs = @import("salamander_cs");
const salamander_cpp = @import("salamander_cpp");
const salamander_rust = @import("salamander_rust");
const salamander_json = @import("salamander_json");
const salamander_types = @import("salamander_types");
const salamander_lang = @import("salamander_lang");

const Schema = salamander_schema.Schema;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const lang = args.next() orelse return usage();
    const is_c = std.mem.eql(u8, lang, "c");
    const is_cs = std.mem.eql(u8, lang, "cs");
    const is_cpp = std.mem.eql(u8, lang, "cpp");
    const is_rust = std.mem.eql(u8, lang, "rust");
    const is_json = std.mem.eql(u8, lang, "json");
    const is_bundle = std.mem.eql(u8, lang, "bundle");
    const is_ts = std.mem.eql(u8, lang, "ts");
    const is_lua = std.mem.eql(u8, lang, "lua");
    if (!is_c and !is_cs and !is_cpp and !is_rust and !is_json and !is_bundle and !is_ts and !is_lua and !std.mem.eql(u8, lang, "zig")) return usage();
    const out_path = args.next() orelse return usage();
    const in_path = args.next() orelse return usage();
    var pointer_size: u8 = @sizeOf(usize);
    var runtime: []const u8 = "salamander_runtime";
    var check = false;
    var module: ?[]const u8 = null;
    var prefix: []const u8 = "";
    var namespace: []const u8 = "";
    var class: []const u8 = "Schema";
    var core = false;
    var uses: std.ArrayList([]const u8) = .empty;
    var global_uses: std.ArrayList([]const u8) = .empty;
    var default_namespace: []const u8 = "";
    var file_namespaces: std.ArrayList(salamander_schema.FileNamespace) = .empty;
    var with: std.ArrayList([2][]const u8) = .empty;
    var aliases: std.ArrayList(salamander_zig.Alias) = .empty;
    var cs_aliases: std.ArrayList(salamander_cs.Alias) = .empty;
    var c_aliases: std.ArrayList(salamander_c.Alias) = .empty;
    var cpp_aliases: std.ArrayList(salamander_cpp.Alias) = .empty;
    var rust_aliases: std.ArrayList(salamander_rust.Alias) = .empty;
    var instances: std.ArrayList(salamander_schema.InstanceTag) = .empty;
    var namespaces: std.ArrayList(salamander_schema.Namespace) = .empty;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--pointer-size")) {
            pointer_size = std.fmt.parseInt(u8, args.next() orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, arg, "--runtime")) {
            runtime = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--module")) {
            module = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--prefix")) {
            prefix = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--namespace")) {
            namespace = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--class")) {
            class = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--core")) {
            core = true;
        } else if (std.mem.eql(u8, arg, "--use")) {
            try uses.append(arena, args.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--global-use")) {
            try global_uses.append(arena, args.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--default-namespace")) {
            default_namespace = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--file-namespace")) {
            // Like `freecam/=Freecam`
            const spec = args.next() orelse return usage();
            const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return usage();
            try file_namespaces.append(arena, .{ .prefix = spec[0..eq], .namespace = spec[eq + 1 ..] });
        } else if (std.mem.eql(u8, arg, "--instance")) {
            // Like `wraith.Instance=Sig`
            const spec = args.next() orelse return usage();
            const dot = std.mem.indexOfScalar(u8, spec, '.') orelse return usage();
            const eq = std.mem.indexOfScalarPos(u8, spec, dot, '=') orelse return usage();
            try instances.append(arena, .{ .namespace = spec[0..dot], .name = spec[dot + 1 .. eq], .as = spec[eq + 1 ..] });
        } else if (std.mem.eql(u8, arg, "--group")) {
            // Like `wraith=Sig,Str`
            const spec = args.next() orelse return usage();
            const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return usage();
            var names: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, spec[eq + 1 ..], ',');
            while (it.next()) |n| try names.append(arena, n);
            const group = try arena.dupe([]const []const u8, &.{names.items});
            for (namespaces.items) |*ns| {
                if (!std.mem.eql(u8, ns.name, spec[0..eq])) continue;
                ns.groups = try std.mem.concat(arena, []const []const u8, &.{ ns.groups, group });
                break;
            } else try namespaces.append(arena, .{ .name = spec[0..eq], .groups = group });
        } else if (std.mem.eql(u8, arg, "--with")) {
            const name = args.next() orelse return usage();
            try with.append(arena, .{ name, args.next() orelse return usage() });
        } else if (std.mem.eql(u8, arg, "--alias")) {
            const spec = args.next() orelse return usage();
            const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return usage();
            try aliases.append(arena, .{ .prefix = spec[0..eq], .import = spec[eq + 1 ..] });
            try cs_aliases.append(arena, .{ .prefix = spec[0..eq], .namespace = spec[eq + 1 ..] });
            try c_aliases.append(arena, .{ .prefix = spec[0..eq], .include = spec[eq + 1 ..] });
            try cpp_aliases.append(arena, .{ .prefix = spec[0..eq], .include = spec[eq + 1 ..] });
            try rust_aliases.append(arena, .{ .prefix = spec[0..eq], .path = spec[eq + 1 ..] });
        } else return usage();
    }

    var files: std.ArrayList(salamander_schema.File) = .empty;
    for (with.items) |w| try readFolder(arena, io, w[1], w[0], &files);
    const source, const is_dir = try read(arena, io, in_path, &files);
    if (is_bundle) return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = source });
    var diag: Schema.Diagnostic = .{};
    // Annotations are for tools, so any namespace is fine here
    var parsed = salamander_schema.parse(arena, source, .{
        .pointer_size = pointer_size,
        .any_namespace = true,
        .uses = uses.items,
        .global_uses = global_uses.items,
        .namespace = default_namespace,
        .file_namespaces = file_namespaces.items,
        .instances = instances.items,
        .namespaces = namespaces.items,
    }, &diag) catch |err| switch (err) {
        error.InvalidSchema => fail(in_path, is_dir, diag.message()),
        else => return err,
    };
    defer parsed.deinit();

    var out: std.Io.Writer.Allocating = .init(arena);
    const label = std.fs.path.basename(in_path);
    const written = if (is_ts)
        salamander_types.ts.globals(&out.writer, parsed.schema, source, &.{}, module)
    else if (is_lua)
        salamander_types.luals.globals(&out.writer, parsed.schema, source, &.{}, module)
    else if (is_json)
        salamander_json.write(arena, parsed.schema, &out.writer, .{ .label = label, .source = source, .external = try withNames(arena, with.items), .langs = try langsFor(arena, parsed.schema, .{
            .label = label,
            .source = source,
            .runtime = runtime,
            .prefix = prefix,
            .namespace = namespace,
            .class = class,
            .aliases = aliases.items,
            .c_aliases = c_aliases.items,
            .cpp_aliases = cpp_aliases.items,
            .cs_aliases = cs_aliases.items,
            .rust_aliases = rust_aliases.items,
        }) })
    else if (is_c)
        salamander_c.write(arena, parsed.schema, &out.writer, .{ .label = label, .prefix = prefix, .core = core, .source = source, .aliases = c_aliases.items }, &diag)
    else if (is_rust)
        salamander_rust.write(arena, parsed.schema, &out.writer, .{ .label = label, .namespace = namespace, .core = core, .source = source, .aliases = rust_aliases.items }, &diag)
    else if (is_cpp)
        salamander_cpp.write(arena, parsed.schema, &out.writer, .{ .label = label, .namespace = namespace, .core = core, .source = source, .aliases = cpp_aliases.items }, &diag)
    else if (is_cs)
        salamander_cs.write(arena, parsed.schema, &out.writer, .{ .label = label, .namespace = namespace, .class = class, .core = core, .source = source, .aliases = cs_aliases.items }, &diag)
    else
        salamander_zig.write(arena, parsed.schema, &out.writer, .{ .label = label, .runtime = runtime, .source = source, .aliases = aliases.items }, &diag);
    written catch |err| switch (err) {
        error.NameClash => fail(in_path, is_dir, diag.message()),
        else => return err,
    };
    const text = if (is_ts or is_lua or is_c or is_cs or is_cpp or is_rust or is_json) out.written() else try formatted(arena, out.written());
    if (check) {
        const have = std.Io.Dir.cwd().readFileAlloc(io, out_path, arena, .limited(16 << 20)) catch "";
        if (!std.mem.eql(u8, std.mem.trim(u8, have, "\r\n"), std.mem.trim(u8, text, "\r\n"))) {
            std.debug.print("{s} is out of date with {s}. Write it again, with `zig build core` for the runtime's.\n", .{ out_path, in_path });
            std.process.exit(1);
        }
        return;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = text });
}

const LangOptions = struct {
    label: []const u8,
    source: []const u8,
    runtime: []const u8,
    prefix: []const u8,
    namespace: []const u8,
    class: []const u8,
    aliases: []const salamander_zig.Alias,
    c_aliases: []const salamander_c.Alias,
    cpp_aliases: []const salamander_cpp.Alias,
    cs_aliases: []const salamander_cs.Alias,
    rust_aliases: []const salamander_rust.Alias,
};

/// Every language's spellings, in the docs' order. One whose generator can't write the schema is left out, saying why.
/// The `--with` folders' names, whose things JSON leaves to their own.
fn withNames(arena: std.mem.Allocator, with: []const [2][]const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, with.len);
    for (with, out) |w, *o| o.* = w[0];
    return out;
}

fn langsFor(arena: std.mem.Allocator, s: Schema, o: LangOptions) ![]const salamander_lang.Names {
    var out: std.ArrayList(salamander_lang.Names) = .empty;
    const ts = try arena.create(salamander_types.ts.Names);
    ts.* = .init(arena, s);
    try out.append(arena, .of(salamander_types.ts.Names, "ts", "TypeScript", ts));
    const lua = try arena.create(salamander_types.luals.Names);
    lua.* = .init(arena, s);
    try out.append(arena, .of(salamander_types.luals.Names, "lua", "Lua", lua));
    try addLang(arena, &out, salamander_cs, salamander_cs.Options, "cs", "C#", s, .{ .label = o.label, .namespace = o.namespace, .class = o.class, .source = o.source, .aliases = o.cs_aliases });
    try addLang(arena, &out, salamander_cpp, salamander_cpp.Options, "cpp", "C++", s, .{ .label = o.label, .namespace = o.namespace, .source = o.source, .aliases = o.cpp_aliases });
    try addLang(arena, &out, salamander_rust, salamander_rust.Options, "rust", "Rust", s, .{ .label = o.label, .namespace = o.namespace, .source = o.source, .aliases = o.rust_aliases });
    try addLang(arena, &out, salamander_zig, salamander_zig.WriteOptions, "zig", "Zig", s, .{ .label = o.label, .runtime = o.runtime, .source = o.source, .aliases = o.aliases });
    try addLang(arena, &out, salamander_c, salamander_c.Options, "c", "C", s, .{ .label = o.label, .prefix = o.prefix, .source = o.source, .aliases = o.c_aliases });
    return out.items;
}

fn addLang(arena: std.mem.Allocator, out: *std.ArrayList(salamander_lang.Names), comptime lang: type, comptime O: type, id: []const u8, label: []const u8, s: Schema, options: O) !void {
    // Kept, since the generator holds on to it
    const diag = try arena.create(Schema.Diagnostic);
    diag.* = .{};
    const names = try arena.create(lang.Names);
    names.* = lang.Names.init(arena, s, options, diag) catch |err| switch (err) {
        error.NameClash => {
            std.debug.print("leaving {s} out: {s}\n", .{ label, diag.message() });
            return;
        },
        else => return err,
    };
    try out.append(arena, .of(lang.Names, id, label, names));
}

/// Like `zig fmt` leaves it, so the file stays the same after it.
fn formatted(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var tree = try std.zig.Ast.parse(arena, try arena.dupeSentinel(u8, source, 0), .{});
    defer tree.deinit(arena);
    if (tree.errors.len > 0) {
        std.debug.print("the Zig written doesn't parse, at token {d}\n", .{tree.errors[0].token});
        return error.InvalidZig;
    }
    return tree.renderAlloc(arena);
}

/// A file's text, or a folder's `.sal` files bundled by path. `extra` goes first, like `--with` folders.
fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8, extra: *std.ArrayList(salamander_schema.File)) !struct { []const u8, bool } {
    const cwd = std.Io.Dir.cwd();
    const start = extra.items.len;
    readFolder(arena, io, path, "", extra) catch |err| switch (err) {
        error.NotDir => {
            const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
            if (start == 0) return .{ text, false };
            try extra.append(arena, .{ .name = std.fs.path.basename(path), .text = text });
            return .{ try salamander_schema.bundle(arena, extra.items), true };
        },
        else => return err,
    };
    return .{ try salamander_schema.bundle(arena, extra.items), true };
}

/// A folder's `.sal` files, nested too, sorted and named by path, after `prefix/` if there is one.
fn readFolder(arena: std.mem.Allocator, io: std.Io, path: []const u8, prefix: []const u8, files: *std.ArrayList(salamander_schema.File)) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const start = files.items.len;
    var walker = try dir.walk(arena);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".sal")) continue;
        const name = if (prefix.len > 0) try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.path }) else try arena.dupe(u8, entry.path);
        // The same on every platform
        std.mem.replaceScalar(u8, name, '\\', '/');
        try files.append(arena, .{ .name = name, .text = try dir.readFileAlloc(io, entry.path, arena, .limited(16 << 20)) });
    }
    std.mem.sort(salamander_schema.File, files.items[start..], {}, struct {
        fn lessThan(_: void, a: salamander_schema.File, b: salamander_schema.File) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
}

fn usage() error{Usage} {
    std.debug.print(
        \\usage: salamander-gen zig <out.zig> <in> [--pointer-size N] [--runtime NAME] [--use NS]... [--global-use NS]... [--namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--check]
        \\       salamander-gen c <out.h> <in> [--pointer-size N] [--prefix P] [--core] [--use NS]... [--global-use NS]... [--namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--alias PREFIX=HEADER]... [--check]
        \\       salamander-gen cs <out.cs> <in> [--pointer-size N] [--namespace NS] [--class NAME] [--core] [--check]
        \\       salamander-gen cpp <out.hpp> <in> [--pointer-size N] [--namespace NS] [--core] [--use NS]... [--global-use NS]... [--default-namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--alias PREFIX=HEADER]... [--check]
        \\       salamander-gen rust <out.rs> <in> [--pointer-size N] [--namespace MOD] [--core] [--use NS]... [--global-use NS]... [--default-namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--alias PREFIX=PATH]... [--check]
        \\       salamander-gen json <out.json> <in> [--pointer-size N] [--namespace NS] [--class NAME] [--prefix P] [--use NS]... [--global-use NS]... [--default-namespace NS] [--file-namespace PREFIX=NS]... [--instance NS.TAG=AS]... [--group NS=A,B]... [--with NAME DIR]... [--alias PREFIX=TARGET]... [--check]
        \\       salamander-gen ts <out.d.ts> <in> [--module NAME] [--use NS]... [--global-use NS]... [--with NAME DIR]... [--check]
        \\       salamander-gen lua <out.lua> <in> [--module NAME] [--use NS]... [--global-use NS]... [--with NAME DIR]... [--check]
        \\       salamander-gen bundle <out.sal> <in>
        \\<in> is a .sal file, or a folder of them that make one schema.
        \\
    , .{});
    return error.Usage;
}

/// A bundle's messages start with the file they're in, so they go under the folder.
fn fail(path: []const u8, is_dir: bool, message: []const u8) noreturn {
    const sep = if (is_dir) "/" else if (message.len > 0 and std.ascii.isDigit(message[0])) ":" else ": ";
    std.debug.print("{s}{s}{s}\n", .{ path, sep, message });
    std.process.exit(1);
}
