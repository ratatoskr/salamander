//! Values laid out like `rt.Abi`, walked by a schema parsed at runtime: copied, freed, compared, and as
//! JSON the same as `rt.json`'s. A value owns its text, slices, cstrings and blob counts. Pointers,
//! objects and fns are borrowed, so they're copied as they are.

const std = @import("std");
const salamander_schema = @import("salamander_schema");
const rt = @import("salamander_runtime");
const memory = @import("memory.zig");

const Schema = salamander_schema.Schema;
const Ref = Schema.Ref;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

/// When JSON doesn't fit the type.
pub const ReadError = error{ OutOfMemory, Mismatch };
/// `Unsupported` for what has no JSON, like a pointer or an untagged union.
pub const WriteError = Stringify.Error || error{Unsupported};

/// The largest whole number every language reads exactly.
const exact = (1 << 53) - 1;

/// Whether it holds anything `free` gives back.
pub fn owns(s: Schema, r: Ref) bool {
    return ownsIn(s, r, 0);
}

fn ownsIn(s: Schema, r: Ref, depth: usize) bool {
    if (depth > s.types.len) return false;
    return switch (r) {
        .prim => |p| p == .string or p == .blob or p == .cstring,
        .slice => true,
        .array => |a| a.len > 0 and ownsIn(s, a.child.*, depth + 1),
        .named => |n| {
            const t = s.findType(n) orelse return false;
            if (t.kind != .@"struct") return false;
            if (t.kind.@"struct".tagged) |tg| {
                for (tg.members) |m| if (ownsIn(s, m.type, depth + 1)) return true;
                return false;
            }
            var it = memory.fields(s, t);
            while (it.next()) |f| if (ownsIn(s, f.type, depth + 1)) return true;
            return false;
        },
        else => false,
    };
}

fn sizeOf(s: Schema, r: Ref) usize {
    return s.sizeOf(r) orelse 0;
}

// Defaults

/// Zeroed, then each field's default from the schema, with its own of any text in `a`. On failure
/// it holds what it got to, for `free`.
pub fn init(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8) error{OutOfMemory}!void {
    @memset(mem[0..sizeOf(s, r)], 0);
    try defaults(s, r, a, mem, 0);
}

/// Each field's default, through structs held by value.
fn defaults(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8, depth: usize) error{OutOfMemory}!void {
    if (r != .named or depth > s.types.len) return;
    const t = s.findType(r.named) orelse return;
    if (t.kind != .@"struct" or t.kind.@"struct".tagged != null) return;
    var it = memory.fields(s, t);
    while (it.next()) |f| {
        if (f.default) |d| try putDefault(s, f.type, a, mem + f.offset, d.*, depth + 1) else try defaults(s, f.type, a, mem + f.offset, depth + 1);
    }
}

fn putDefault(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8, d: Schema.Default, depth: usize) error{OutOfMemory}!void {
    const ps = s.pointer_size;
    switch (r) {
        .prim => |p| switch (d) {
            .int => |n| if (p.isFloat()) memory.putFloat(mem, p, @floatFromInt(n)) else putInt(mem, p.size(ps), p.isSigned(), n) catch {},
            .float => |x| memory.putFloat(mem, p, x),
            .bool => |b| mem[0] = @intFromBool(b),
            .string => |text| {
                const owned = try a.dupe(u8, text);
                memory.putSlice(mem, owned.ptr, owned.len);
            },
            else => {},
        },
        .named => |n| {
            const t = s.findType(n) orelse return;
            switch (t.kind) {
                .@"enum" => |e| if (d == .name) if (Schema.enumValue(t, d.name)) |v| putInt(mem, e.backing.size(ps), e.backing.isSigned(), v) catch {},
                .@"struct" => {
                    if (d != .fields) return;
                    var it = memory.fields(s, t);
                    while (it.next()) |f| {
                        const set = for (d.fields) |x| {
                            if (std.mem.eql(u8, x.name, f.name)) break x.value;
                        } else null;
                        if (set) |v| try putDefault(s, f.type, a, mem + f.offset, v, depth + 1) else if (f.default) |fd|
                            try putDefault(s, f.type, a, mem + f.offset, fd.*, depth + 1)
                        else
                            try defaults(s, f.type, a, mem + f.offset, depth + 1);
                    }
                },
                else => {},
            }
        },
        else => {},
    }
}

// Copying

/// `src` into `dst`, with its own of what it owns, in `a`. What `dst` held is overwritten, not freed.
pub fn copy(s: Schema, r: Ref, a: std.mem.Allocator, dst: [*]u8, src: [*]const u8) error{OutOfMemory}!void {
    const size = sizeOf(s, r);
    @memcpy(dst[0..size], src[0..size]);
    if (owns(s, r)) try own(s, r, a, dst);
}

/// What `mem` borrows, as its own. On failure it's zeroed, owning nothing.
fn own(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8) error{OutOfMemory}!void {
    errdefer @memset(mem[0..sizeOf(s, r)], 0);
    switch (r) {
        .prim => |p| switch (p) {
            .string => {
                const text = memory.slice(mem).get();
                memory.putSlice(mem, (try a.dupe(u8, text)).ptr, text.len);
            },
            .cstring => {
                const at = cstring(mem) orelse return;
                putCstring(mem, try a.dupeSentinel(u8, std.mem.span(at), 0));
            },
            .blob => {
                const b = memory.blob(mem);
                if (b.table != null) b.retain();
            },
            else => {},
        },
        .slice => |child| {
            const from = memory.slice(mem);
            if (from.len == 0) return memory.putSlice(mem, null, 0);
            const out = try allocItems(s, child.*, a, from.len);
            const size = sizeOf(s, child.*);
            if (from.len > 0) @memcpy(out[0 .. from.len * size], from.ptr.?[0 .. from.len * size]);
            if (ownsIn(s, child.*, 0)) for (0..from.len) |i| own(s, child.*, a, out + i * size) catch |err| {
                for (0..i) |j| freeIn(s, child.*, a, out + j * size);
                freeItems(s, child.*, a, out, from.len);
                return err;
            };
            memory.putSlice(mem, out, from.len);
        },
        .array => |arr| {
            const size = sizeOf(s, arr.child.*);
            for (0..arr.len) |i| own(s, arr.child.*, a, mem + i * size) catch |err| {
                for (0..i) |j| freeIn(s, arr.child.*, a, mem + j * size);
                return err;
            };
        },
        .named => |n| {
            const t = s.findType(n) orelse return;
            if (t.kind != .@"struct") return;
            if (t.kind.@"struct".tagged != null) {
                const m = memory.liveMember(s, t, mem) orelse return;
                return own(s, m.type, a, mem + memory.payloadAt(t));
            }
            var it = memory.fields(s, t);
            var done = it;
            while (it.next()) |f| own(s, f.type, a, mem + f.offset) catch |err| {
                // The ones before it
                while (done.next()) |g| {
                    if (std.mem.eql(u8, g.name, f.name) and g.offset == f.offset) break;
                    freeIn(s, g.type, a, mem + g.offset);
                }
                return err;
            };
        },
        else => {},
    }
}

// Freeing

/// Gives back what it owns, leaving it zeroed.
pub fn free(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8) void {
    if (owns(s, r)) freeIn(s, r, a, mem);
    @memset(mem[0..sizeOf(s, r)], 0);
}

fn freeIn(s: Schema, r: Ref, a: std.mem.Allocator, mem: [*]u8) void {
    switch (r) {
        .prim => |p| switch (p) {
            .string => {
                a.free(memory.slice(mem).get());
                memory.putSlice(mem, null, 0);
            },
            .cstring => {
                if (cstring(mem)) |at| a.free(std.mem.span(at));
                putCstring(mem, null);
            },
            .blob => {
                const b = memory.blob(mem);
                if (b.table != null) b.release();
                memory.putObject(mem, .{});
            },
            else => {},
        },
        .slice => |child| {
            const sl = memory.slice(mem);
            const at = sl.ptr orelse return;
            const size = sizeOf(s, child.*);
            const items: [*]u8 = @constCast(at);
            if (ownsIn(s, child.*, 0)) for (0..sl.len) |i| freeIn(s, child.*, a, items + i * size);
            freeItems(s, child.*, a, items, sl.len);
            memory.putSlice(mem, null, 0);
        },
        .array => |arr| {
            if (!ownsIn(s, arr.child.*, 0)) return;
            const size = sizeOf(s, arr.child.*);
            for (0..arr.len) |i| freeIn(s, arr.child.*, a, mem + i * size);
        },
        .named => |n| {
            const t = s.findType(n) orelse return;
            if (t.kind != .@"struct") return;
            if (t.kind.@"struct".tagged != null) {
                const m = memory.liveMember(s, t, mem) orelse return;
                return freeIn(s, m.type, a, mem + memory.payloadAt(t));
            }
            var it = memory.fields(s, t);
            while (it.next()) |f| freeIn(s, f.type, a, mem + f.offset);
        },
        else => {},
    }
}

fn allocItems(s: Schema, child: Ref, a: std.mem.Allocator, n: usize) error{OutOfMemory}![*]u8 {
    const m = s.memory(child) orelse return error.OutOfMemory;
    const bytes = @max(n * m.size, 1);
    const p = a.rawAlloc(bytes, .fromByteUnits(@max(m.alignment, 1)), @returnAddress()) orelse return error.OutOfMemory;
    @memset(p[0..bytes], 0);
    return p;
}

fn freeItems(s: Schema, child: Ref, a: std.mem.Allocator, items: [*]u8, n: usize) void {
    const m = s.memory(child).?;
    a.rawFree(items[0..@max(n * m.size, 1)], .fromByteUnits(@max(m.alignment, 1)), @returnAddress());
}

fn cstring(mem: [*]const u8) ?[*:0]const u8 {
    return @as(*align(1) const ?[*:0]const u8, @ptrCast(mem)).*;
}

fn putCstring(mem: [*]u8, v: ?[*:0]const u8) void {
    @as(*align(1) ?[*:0]const u8, @ptrCast(mem)).* = v;
}

// Comparing

/// Whether they hold the same: text and slices by what's in them, the rest by its bytes.
pub fn eql(s: Schema, r: Ref, x: [*]const u8, y: [*]const u8) bool {
    if (!owns(s, r)) return eqlBytes(s, r, x, y);
    return switch (r) {
        .prim => |p| switch (p) {
            .string => std.mem.eql(u8, memory.slice(x).get(), memory.slice(y).get()),
            .cstring => std.mem.eql(u8, spanOf(x), spanOf(y)),
            .blob => std.mem.eql(u8, blobBytes(x), blobBytes(y)),
            else => eqlBytes(s, r, x, y),
        },
        .slice => |child| {
            const a = memory.slice(x);
            const b = memory.slice(y);
            if (a.len != b.len) return false;
            const size = sizeOf(s, child.*);
            for (0..a.len) |i| if (!eql(s, child.*, a.ptr.? + i * size, b.ptr.? + i * size)) return false;
            return true;
        },
        .array => |arr| {
            const size = sizeOf(s, arr.child.*);
            for (0..arr.len) |i| if (!eql(s, arr.child.*, x + i * size, y + i * size)) return false;
            return true;
        },
        .named => |n| {
            const t = s.findType(n).?;
            if (t.kind.@"struct".tagged != null) {
                const m = memory.liveMember(s, t, x);
                const o = memory.liveMember(s, t, y);
                if (m == null or o == null) return eqlBytes(s, r, x, y);
                if (!std.mem.eql(u8, m.?.name, o.?.name)) return false;
                const at = memory.payloadAt(t);
                return eql(s, m.?.type, x + at, y + at);
            }
            var it = memory.fields(s, t);
            while (it.next()) |f| if (!eql(s, f.type, x + f.offset, y + f.offset)) return false;
            return true;
        },
        else => eqlBytes(s, r, x, y),
    };
}

/// Struct by struct, so padding doesn't count.
fn eqlBytes(s: Schema, r: Ref, x: [*]const u8, y: [*]const u8) bool {
    if (r == .named) if (s.findType(r.named)) |t| if (t.kind == .@"struct" and t.kind.@"struct".tagged == null) {
        var it = memory.fields(s, t);
        while (it.next()) |f| if (!eqlBytes(s, f.type, x + f.offset, y + f.offset)) return false;
        return true;
    };
    const size = sizeOf(s, r);
    return std.mem.eql(u8, x[0..size], y[0..size]);
}

fn spanOf(mem: [*]const u8) []const u8 {
    return if (cstring(mem)) |at| std.mem.span(at) else "";
}

fn blobBytes(mem: [*]const u8) []const u8 {
    const b = memory.blob(mem);
    return if (b.table != null) b.bytes() else "";
}

// JSON

/// As one JSON value on `out`.
pub fn write(s: Schema, r: Ref, out: *Stringify, mem: [*]const u8) WriteError!void {
    const ps = s.pointer_size;
    switch (r) {
        .prim => |p| switch (p) {
            .bool => try out.write(mem[0] != 0),
            .f32 => try writeFloat(out, @as(f32, @floatCast(memory.float(mem, .f32)))),
            .f64 => try writeFloat(out, memory.float(mem, .f64)),
            .string => try out.write(memory.slice(mem).get()),
            .cstring => if (cstring(mem)) |at| try out.write(std.mem.span(at)) else try out.write(null),
            .blob => {
                const b = memory.blob(mem);
                if (b.table == null) return out.write(null);
                try out.beginWriteRaw();
                try out.writer.writeByte('"');
                try std.base64.standard.Encoder.encodeWriter(out.writer, b.bytes());
                try out.writer.writeByte('"');
                out.endWriteRaw();
            },
            .object, .void => return error.Unsupported,
            else => switch (memory.int(mem, p, ps)) {
                inline else => |n| try writeInt(out, n),
            },
        },
        .array => |arr| {
            if (memory.isText(arr)) |kind| {
                if (kind == .utf8) return out.write(memory.utf8Text(mem, arr.len));
                var buf: [1024]u8 = undefined;
                return out.write(memory.utf16Text(mem, arr.len, &buf));
            }
            const size = sizeOf(s, arr.child.*);
            try out.beginArray();
            for (0..arr.len) |i| try write(s, arr.child.*, out, mem + i * size);
            try out.endArray();
        },
        .slice => |child| {
            const sl = memory.slice(mem);
            const size = sizeOf(s, child.*);
            try out.beginArray();
            for (0..sl.len) |i| try write(s, child.*, out, sl.ptr.? + i * size);
            try out.endArray();
        },
        .named => |n| {
            const t = s.findType(n) orelse return error.Unsupported;
            switch (t.kind) {
                .@"enum" => |e| {
                    const v = memory.int(mem, e.backing, ps);
                    const wide: i128 = switch (v) {
                        inline else => |x| x,
                    };
                    if (Schema.enumName(t, wide)) |name| return out.write(name);
                    try writeInt(out, wide);
                },
                .bitfield => |bf| {
                    const word = memory.bits(mem, bf.backing.size(ps));
                    try out.beginObject();
                    for (bf.members) |m| {
                        try out.objectField(m.name);
                        const v = bitsOf(word, m);
                        switch (m.type) {
                            .uint => try writeInt(out, v),
                            .bool => try out.write(v != 0),
                            .@"enum" => |en| if (s.findType(en)) |et| {
                                if (Schema.enumName(et, v)) |name| try out.write(name) else try writeInt(out, v);
                            } else try writeInt(out, v),
                        }
                    }
                    try out.endObject();
                },
                .@"struct" => |st| {
                    if (st.tagged != null) {
                        const m = memory.liveMember(s, t, mem) orelse return out.write(null);
                        if (memory.isVoid(m.type)) return out.write(m.name);
                        try out.beginObject();
                        try out.objectField(m.name);
                        try write(s, m.type, out, mem + memory.payloadAt(t));
                        return out.endObject();
                    }
                    try out.beginObject();
                    var it = memory.fields(s, t);
                    while (it.next()) |f| {
                        if (skipped(f.name)) continue;
                        try out.objectField(f.name);
                        try write(s, f.type, out, mem + f.offset);
                    }
                    try out.endObject();
                },
                else => return error.Unsupported,
            }
        },
        else => return error.Unsupported,
    }
}

/// As JSON text the caller frees.
pub fn stringifyAlloc(s: Schema, r: Ref, gpa: std.mem.Allocator, mem: [*]const u8, options: Stringify.Options) error{ OutOfMemory, Unsupported }![]u8 {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var out: Stringify = .{ .writer = &buf.writer, .options = options };
    write(s, r, &out, mem) catch |err| return switch (err) {
        error.Unsupported => error.Unsupported,
        error.WriteFailed => error.OutOfMemory,
    };
    return buf.toOwnedSlice();
}

/// Padding generated Zig adds, which `rt.json` leaves out too.
fn skipped(n: []const u8) bool {
    return std.mem.startsWith(u8, n, "_pad_") or std.mem.startsWith(u8, n, "_bit_");
}

fn writeInt(out: *Stringify, n: anytype) Stringify.Error!void {
    // Past what doubles hold, as text so nothing's lost
    if (n > exact or n < -exact) return out.print("\"{d}\"", .{n});
    try out.print("{d}", .{n});
}

fn writeFloat(out: *Stringify, v: anytype) Stringify.Error!void {
    if (std.math.isNan(v)) return out.write(@as([]const u8, "NaN"));
    if (std.math.isInf(v)) return out.write(@as([]const u8, if (v > 0) "Infinity" else "-Infinity"));
    try out.print("{d}", .{v});
}

fn bitsOf(word: u64, m: Schema.Bits) u64 {
    const mask: u64 = if (m.bits >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(m.bits)) - 1;
    return (word >> @intCast(m.bit)) & mask;
}

/// `v` into `mem`, which holds a value already, like a default: missing or null fields keep theirs.
/// What's replaced is freed and what's read is in `a`. On a mismatch it's partly read, but still whole.
pub fn read(s: Schema, r: Ref, a: std.mem.Allocator, v: Value, mem: [*]u8) ReadError!void {
    const ps = s.pointer_size;
    switch (r) {
        .prim => |p| switch (p) {
            .bool => mem[0] = switch (v) {
                .bool => |b| @intFromBool(b),
                else => return error.Mismatch,
            },
            .f32, .f64 => memory.putFloat(mem, p, try floatOf(v)),
            .string => {
                const text = try a.dupe(u8, try textOf(v));
                freeIn(s, r, a, mem);
                memory.putSlice(mem, text.ptr, text.len);
            },
            .cstring => {
                const text = try a.dupeSentinel(u8, try textOf(v), 0);
                freeIn(s, r, a, mem);
                putCstring(mem, text);
            },
            .blob => {
                const text = switch (v) {
                    .null => "",
                    .string => |t| t,
                    else => return error.Mismatch,
                };
                var made: rt.Blob = .{};
                if (v == .string) {
                    const decoder = std.base64.standard.Decoder;
                    made = try rt.blobs.make(decoder.calcSizeForSlice(text) catch return error.Mismatch);
                    decoder.decode(rt.blobs.mutable(made), text) catch {
                        made.release();
                        return error.Mismatch;
                    };
                }
                freeIn(s, r, a, mem);
                memory.putObject(mem, .{ .data = made.data, .table = made.table });
            },
            .object, .void => return error.Mismatch,
            else => try putInt(mem, p.size(ps), p.isSigned(), try intOf(v)),
        },
        .array => |arr| {
            if (memory.isText(arr)) |kind| {
                const text = try textOf(v);
                const size = sizeOf(s, r);
                @memset(mem[0..size], 0);
                memory.putText(mem, kind, arr.len, text) catch return error.Mismatch;
                return;
            }
            const items = switch (v) {
                .array => |list| list.items,
                else => return error.Mismatch,
            };
            if (items.len != arr.len) return error.Mismatch;
            const size = sizeOf(s, arr.child.*);
            for (items, 0..) |x, i| if (x != .null) try read(s, arr.child.*, a, x, mem + i * size);
        },
        .slice => |child| {
            const items = switch (v) {
                .array => |list| list.items,
                else => return error.Mismatch,
            };
            const size = sizeOf(s, child.*);
            const out = try allocItems(s, child.*, a, items.len);
            for (items, 0..) |x, i| read(s, child.*, a, x, out + i * size) catch |err| {
                for (0..i + 1) |j| freeIn(s, child.*, a, out + j * size);
                freeItems(s, child.*, a, out, items.len);
                return err;
            };
            freeIn(s, r, a, mem);
            memory.putSlice(mem, if (items.len > 0) out else blk: {
                freeItems(s, child.*, a, out, 0);
                break :blk null;
            }, items.len);
        },
        .named => |n| {
            const t = s.findType(n) orelse return error.Mismatch;
            switch (t.kind) {
                .@"enum" => |e| {
                    const value: i128 = switch (v) {
                        .string => |text| Schema.enumValue(t, text) orelse return error.Mismatch,
                        else => try intOf(v),
                    };
                    try putInt(mem, e.backing.size(ps), e.backing.isSigned(), value);
                },
                .bitfield => |bf| {
                    const object = switch (v) {
                        .object => |o| o,
                        else => return error.Mismatch,
                    };
                    const size = bf.backing.size(ps);
                    var word = memory.bits(mem, size);
                    for (bf.members) |m| {
                        const x = object.get(m.name) orelse continue;
                        if (x == .null) continue;
                        const bits: i128 = switch (m.type) {
                            .uint => try intOf(x),
                            .bool => switch (x) {
                                .bool => |b| @intFromBool(b),
                                else => return error.Mismatch,
                            },
                            .@"enum" => |en| switch (x) {
                                .string => |text| Schema.enumValue(s.findType(en) orelse return error.Mismatch, text) orelse return error.Mismatch,
                                else => try intOf(x),
                            },
                        };
                        const mask: u64 = if (m.bits >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(m.bits)) - 1;
                        if (bits < 0 or bits > mask) return error.Mismatch;
                        word = (word & ~(mask << @intCast(m.bit))) | (@as(u64, @intCast(bits)) << @intCast(m.bit));
                    }
                    memory.put(mem, size, word);
                },
                .@"struct" => |st| {
                    if (st.tagged != null) return readTagged(s, t, a, v, mem);
                    const object = switch (v) {
                        .object => |o| o,
                        else => return error.Mismatch,
                    };
                    var it = memory.fields(s, t);
                    while (it.next()) |f| {
                        if (skipped(f.name)) continue;
                        const x = object.get(f.name) orelse continue;
                        if (x != .null) try read(s, f.type, a, x, mem + f.offset);
                    }
                },
                else => return error.Mismatch,
            }
        },
        else => return error.Mismatch,
    }
}

/// `{"member": value}`, or a member's name when it holds nothing.
fn readTagged(s: Schema, t: *const Schema.Type, a: std.mem.Allocator, v: Value, mem: [*]u8) ReadError!void {
    const tg = t.kind.@"struct".tagged.?;
    const at = memory.payloadAt(t);
    const live = memory.liveMember(s, t, mem);
    const member: Schema.Field, const x: ?Value = switch (v) {
        .string => |text| for (tg.members) |m| {
            if (memory.isVoid(m.type) and std.mem.eql(u8, m.name, text)) break .{ m, null };
        } else return error.Mismatch,
        .object => |o| if (o.count() == 1) for (tg.members) |m| {
            if (!memory.isVoid(m.type) and std.mem.eql(u8, m.name, o.keys()[0])) break .{ m, o.values()[0] };
        } else return error.Mismatch else return error.Mismatch,
        else => return error.Mismatch,
    };
    // The same member, read over what it has
    if (live != null and std.mem.eql(u8, live.?.name, member.name)) {
        if (x) |got| try read(s, member.type, a, got, mem + at);
        return;
    }
    const payload = t.size - at;
    var fresh: [256]u8 align(16) = @splat(0);
    var heap: []u8 = &.{};
    defer if (heap.len > 0) a.free(heap);
    const buf: []u8 = if (payload <= fresh.len) fresh[0..payload] else blk: {
        heap = try a.alloc(u8, payload);
        @memset(heap, 0);
        break :blk heap;
    };
    if (x) |got| if (!memory.isVoid(member.type)) read(s, member.type, a, got, buf.ptr) catch |err| {
        freeIn(s, member.type, a, buf.ptr);
        return err;
    };
    if (live) |old| freeIn(s, old.type, a, mem + at);
    @memcpy(mem[at..][0..payload], buf);
    memory.putTag(s, t, mem, member.name);
}

fn textOf(v: Value) ReadError![]const u8 {
    return switch (v) {
        .string => |t| t,
        else => error.Mismatch,
    };
}

fn intOf(v: Value) ReadError!i128 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| wholeOf(f),
        // 64-bit numbers can come as text
        .number_string, .string => |text| std.fmt.parseInt(i128, text, 10) catch
            wholeOf(std.fmt.parseFloat(f64, text) catch return error.Mismatch),
        else => error.Mismatch,
    };
}

/// `1.0` as an integer, which some writers give.
fn wholeOf(f: f64) ReadError!i128 {
    if (f != @trunc(f) or @abs(f) > exact) return error.Mismatch;
    return @as(i64, @intFromFloat(f));
}

fn floatOf(v: Value) ReadError!f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch error.Mismatch,
        .string => |text| if (std.mem.eql(u8, text, "NaN"))
            std.math.nan(f64)
        else if (std.mem.eql(u8, text, "Infinity"))
            std.math.inf(f64)
        else if (std.mem.eql(u8, text, "-Infinity"))
            -std.math.inf(f64)
        else
            error.Mismatch,
        else => error.Mismatch,
    };
}

/// Checked against what `n` bytes hold.
fn putInt(mem: [*]u8, n: usize, signed: bool, v: i128) ReadError!void {
    const bits: u8 = @intCast(n * 8);
    const lo: i128 = if (signed) -(@as(i128, 1) << @intCast(bits - 1)) else 0;
    const hi: i128 = if (signed) (@as(i128, 1) << @intCast(bits - 1)) - 1 else (@as(i128, 1) << @intCast(bits)) - 1;
    if (v < lo or v > hi) return error.Mismatch;
    memory.put(mem, n, @truncate(@as(u128, @bitCast(v))));
}

const testing = std.testing;

const test_source =
    \\enum Mode : u8 { walk = 1, run = 2 }
    \\bitfield Flags : u8 {
    \\    bool on;
    \\    [Bit(4)] u8 level : 4;
    \\}
    \\enum ShapeKind : u8 { circle, label, none }
    \\union Shape : ShapeKind {
    \\    f32 circle;
    \\    string label;
    \\    void none;
    \\}
    \\struct Item {
    \\    string name;
    \\    []u8 data;
    \\    utf8[8] tag;
    \\}
    \\struct Doc {
    \\    u64 id;
    \\    i64 small;
    \\    f32 scale;
    \\    Mode mode;
    \\    Flags flags;
    \\    []Item items;
    \\    f32[3] point;
    \\    Shape shape;
    \\}
;

/// `Doc` as it's laid out.
const Item = extern struct { name: rt.String = .{}, data: rt.Slice(u8) = .{}, tag: [8]u8 = @splat(0) };
const Shape = extern struct { kind: u8 = 0, payload: extern union { circle: f32, label: rt.String } = .{ .circle = 0 } };
const Doc = extern struct {
    id: u64 = 0,
    small: i64 = 0,
    scale: f32 = 1,
    mode: u8 = 1,
    flags: u8 = 0,
    items: rt.Slice(Item) = .{},
    point: [3]f32 = @splat(0),
    shape: Shape = .{},
};

fn parseTest() !salamander_schema.Parsed {
    return salamander_schema.parse(testing.allocator, test_source, .{}, null);
}

fn bytesOf(p: anytype) [*]u8 {
    return @ptrCast(p);
}

test "values go to JSON and back by their schema" {
    var parsed = try parseTest();
    defer parsed.deinit();
    const s = parsed.schema;
    const r: Ref = .{ .named = "Doc" };
    try testing.expectEqual(@sizeOf(Doc), s.sizeOf(r).?);

    const items = [_]Item{.{ .name = .init("kai"), .data = .init(&.{ 1, 2 }), .tag = "hi\x00\x00\x00\x00\x00\x00".* }};
    var doc: Doc = .{
        .id = 1 << 60,
        .small = -5,
        .scale = 0.1,
        .mode = 2,
        .flags = 1 | (3 << 4),
        .items = .init(&items),
        .point = .{ 1, 2.5, -3 },
        .shape = .{ .kind = 1, .payload = .{ .label = .init("box") } },
    };
    const text = try stringifyAlloc(s, r, testing.allocator, bytesOf(&doc), .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\{"id":"1152921504606846976","small":-5,"scale":0.1,"mode":"run","flags":{"on":true,"level":3},"items":[{"name":"kai","data":[1,2],"tag":"hi"}],"point":[1,2.5,-3],"shape":{"label":"box"}}
    , text);

    var back: Doc = .{};
    defer free(s, r, testing.allocator, bytesOf(&back));
    const v = try std.json.parseFromSlice(Value, testing.allocator, text, .{ .parse_numbers = false });
    defer v.deinit();
    try read(s, r, testing.allocator, v.value, bytesOf(&back));
    try testing.expect(eql(s, r, bytesOf(&doc), bytesOf(&back)));
    try testing.expectEqualStrings("box", back.shape.payload.label.get());

    // Missing fields keep theirs, and a new member frees the old one's
    const v2 = try std.json.parseFromSlice(Value, testing.allocator,
        \\{"small":3,"later":1,"shape":{"circle":2}}
    , .{ .parse_numbers = false });
    defer v2.deinit();
    try read(s, r, testing.allocator, v2.value, bytesOf(&back));
    try testing.expectEqual(3, back.small);
    try testing.expectEqual(0.1, back.scale);
    try testing.expectEqual(0, back.shape.kind);
    try testing.expectEqual(2, back.shape.payload.circle);
    try testing.expect(!eql(s, r, bytesOf(&doc), bytesOf(&back)));
}

test "a copy owns its own, and compares the same" {
    var parsed = try parseTest();
    defer parsed.deinit();
    const s = parsed.schema;
    const r: Ref = .{ .named = "Doc" };
    var name = "kai".*;
    const items = [_]Item{.{ .name = .init(&name), .data = .init(&.{ 1, 2 }) }};
    var doc: Doc = .{ .items = .init(&items), .shape = .{ .kind = 1, .payload = .{ .label = .init("box") } } };
    var dup: Doc = undefined;
    try copy(s, r, testing.allocator, bytesOf(&dup), bytesOf(&doc));
    defer free(s, r, testing.allocator, bytesOf(&dup));
    try testing.expect(dup.items.ptr != doc.items.ptr);
    try testing.expect(eql(s, r, bytesOf(&doc), bytesOf(&dup)));
    name[0] = 'm';
    try testing.expect(!eql(s, r, bytesOf(&doc), bytesOf(&dup)));
    try testing.expectEqualStrings("kai", dup.items.get()[0].name.get());
}

test "a value starts as its schema's defaults" {
    var parsed = try salamander_schema.parse(testing.allocator,
        \\struct Vec3 { f32 x; f32 y; f32 z; }
        \\enum Mode : u8 { walk, run }
        \\struct Move {
        \\    Vec3 at;
        \\    Vec3 scale = { x: 1, y: 2 };
        \\    Mode mode = run;
        \\    string name = "kai";
        \\}
        \\struct Holder { Move move; u32 n; }
    , .{}, null);
    defer parsed.deinit();
    const s = parsed.schema;
    const Move = extern struct { at: [3]f32, scale: [3]f32, mode: u8, name: rt.String };
    const Holder = extern struct { move: Move, n: u32 };
    var h: Holder = undefined;
    try init(s, .{ .named = "Holder" }, testing.allocator, bytesOf(&h));
    defer free(s, .{ .named = "Holder" }, testing.allocator, bytesOf(&h));
    try testing.expectEqual([3]f32{ 1, 2, 0 }, h.move.scale);
    try testing.expectEqual([3]f32{ 0, 0, 0 }, h.move.at);
    try testing.expectEqual(1, h.move.mode);
    try testing.expectEqualStrings("kai", h.move.name.get());
}

test "copying cleans up when it runs out" {
    var parsed = try parseTest();
    defer parsed.deinit();
    const s = parsed.schema;
    const items = [_]Item{ .{ .name = .init("a"), .data = .init(&.{1}) }, .{ .name = .init("b") } };
    var doc: Doc = .{ .items = .init(&items), .shape = .{ .kind = 1, .payload = .{ .label = .init("box") } } };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator, sc: Schema, from: *Doc) !void {
            var dup: Doc = undefined;
            try copy(sc, .{ .named = "Doc" }, a, bytesOf(&dup), bytesOf(from));
            free(sc, .{ .named = "Doc" }, a, bytesOf(&dup));
        }
    }.run, .{ s, &doc });
}
