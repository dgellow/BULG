//! What a dialect's texts of a session are, as files: each file one function (its entry
//! point and stage), and each program's stages by their function and file. `bulg emit
//! --manifest` writes it as JSON (bulg.manifest/1) beside the texts, for tools that build a
//! library from them (Kykeon's Metal archive: the functions to compile, the pipelines to
//! make from them).
//!
//! MSL's files are its functions: a stage the programs that use it share (`emit.entryName`)
//! is one file, `ENTRY.metal`, whichever program it was emitted for. GLSL's are a program's
//! stages, `PROGRAM.vert` and `PROGRAM.frag`, each entered at `main`.

const std = @import("std");
const Session = @import("../Session.zig");
const Ir = @import("../ir/Ir.zig");
const emit = @import("emit.zig");

pub const format = "bulg.manifest/1";

pub const Function = struct {
    entry: []const u8,
    stage: Ir.Stage,
    file: []const u8,
    /// the first program it is a stage of (what to emit it from)
    program: *const Ir.Program,
};

pub const Stage = struct { entry: []const u8, file: []const u8 };
pub const Program = struct { name: []const u8, vertex: Stage, fragment: Stage, targets: []const Ir.Target };

pub const Manifest = struct {
    dialect: emit.Dialect,
    functions: []const Function,
    programs: []const Program,

    /// As JSON (bulg.manifest/1).
    pub fn writeJson(m: Manifest, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\n  \"format\": \"{s}\",\n  \"dialect\": \"{t}\",\n  \"functions\": [", .{ format, m.dialect });
        for (m.functions, 0..) |f, i| {
            try w.print("{s}\n    {{ \"entry\": {f}, \"stage\": \"{t}\", \"file\": {f} }}", .{ if (i == 0) "" else ",", std.json.fmt(f.entry, .{}), f.stage, std.json.fmt(f.file, .{}) });
        }
        try w.writeAll(if (m.functions.len == 0) "],\n  \"programs\": [" else "\n  ],\n  \"programs\": [");
        for (m.programs, 0..) |p, i| {
            try w.print("{s}\n    {{ \"name\": {f}, \"vertex\": {{ \"entry\": {f}, \"file\": {f} }}, \"fragment\": {{ \"entry\": {f}, \"file\": {f} }}, \"targets\": [", .{
                if (i == 0) "" else ",",
                std.json.fmt(p.name, .{}),
                std.json.fmt(p.vertex.entry, .{}),
                std.json.fmt(p.vertex.file, .{}),
                std.json.fmt(p.fragment.entry, .{}),
                std.json.fmt(p.fragment.file, .{}),
            });
            for (p.targets, 0..) |t, k| {
                try w.print("{s}{{ \"format\": {f}, \"depth\": {}, \"blend\": {f} }}", .{ if (k == 0) "" else ", ", std.json.fmt(t.format, .{}), t.depth, std.json.fmt(t.blend, .{}) });
            }
            try w.writeAll("] }");
        }
        try w.writeAll(if (m.programs.len == 0) "]\n}\n" else "\n  ]\n}\n");
    }
};

/// The manifest of every program of `s` that links (not the templates), in `a`.
pub fn make(s: *const Session, dialect: emit.Dialect, a: std.mem.Allocator) emit.Error!Manifest {
    var functions: std.ArrayList(Function) = .empty;
    var programs: std.ArrayList(Program) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (s.programs) |*p| {
        if (p.is_template or !s.programChecked(p)) continue;
        var stages: [2]Stage = undefined;
        for ([_]Ir.Stage{ .vertex, .fragment }, &stages) |stage, *st| {
            const entry = if (dialect == .msl) try emit.entryName(s, p, stage, a) else "main";
            const file = if (dialect == .msl)
                try std.fmt.allocPrint(a, "{s}.metal", .{entry})
            else
                try std.fmt.allocPrint(a, "{s}.{s}", .{ p.name, dialect.extension(stage) });
            st.* = .{ .entry = entry, .file = file };
            if ((try seen.getOrPut(a, file)).found_existing) continue;
            try functions.append(a, .{ .entry = entry, .stage = stage, .file = file, .program = p });
        }
        try programs.append(a, .{ .name = p.name, .vertex = stages[0], .fragment = stages[1], .targets = p.targets });
    }
    return .{ .dialect = dialect, .functions = functions.items, .programs = programs.items };
}

test "the MSL manifest: a shared stage is one file, each program names its stages' files, and it is JSON" {
    const t = std.testing;
    var s: Session = .init(t.allocator, .{});
    defer s.deinit();
    _ = try s.addSource("fs.bulg", "out vec2 vUv;\nvoid main(){ vUv = vec2(0.); gl_Position = vec4(0.,0.,0.,1.); }\n");
    _ = try s.addSource("f.bulg",
        \\uniform float uK;
        \\in vec2 vUv;
        \\out vec4 o;
        \\void main(){ o = vec4(vUv, uK, 1.); }
        \\program one { vertex "fs"; fragment "f"; }
        \\program two { vertex "fs"; fragment "f"; }
    );
    try s.analyze();
    try t.expectEqual(@as(usize, 0), s.errorCount());
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try make(&s, .msl, arena.allocator());
    // fs_vert once; the fragment reads the programs' loose uniform, which is the same in
    // both (equal inputs): one function too, named for its inputs
    try t.expectEqual(@as(usize, 2), m.functions.len);
    try t.expectEqualStrings("fs_vert.metal", m.programs[0].vertex.file);
    try t.expectEqualStrings(m.programs[0].vertex.file, m.programs[1].vertex.file);
    try t.expectEqualStrings(m.programs[0].fragment.file, m.programs[1].fragment.file);
    try t.expect(std.mem.startsWith(u8, m.programs[0].fragment.entry, "f_frag_"));
    var buf: std.Io.Writer.Allocating = .init(t.allocator);
    defer buf.deinit();
    try m.writeJson(&buf.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, buf.written(), .{});
    defer parsed.deinit();
    try t.expectEqualStrings(format, parsed.value.object.get("format").?.string);
    try t.expectEqual(@as(usize, 2), parsed.value.object.get("programs").?.array.items.len);
}
