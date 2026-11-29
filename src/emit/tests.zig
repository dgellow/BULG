//! The emitters' tests: programs in, exact texts out.

const std = @import("std");
const Session = @import("../Session.zig");
const emit = @import("emit.zig");
const testing = std.testing;

const File = struct { []const u8, []const u8 };

fn session(files: []const File) !Session {
    var s: Session = .init(testing.allocator, .{});
    errdefer s.deinit();
    for (files) |f| _ = try s.addSource(f[0], f[1]);
    try s.analyze();
    if (s.errorCount() != 0) {
        for (s.diagnostics()) |d| std.debug.print("{s}\n", .{d.message});
        return error.TestUnexpectedResult;
    }
    return s;
}

fn expectStage(files: []const File, program: []const u8, stage: @import("../ir/Ir.zig").Stage, dialect: emit.Dialect, want: []const u8) !void {
    var s = try session(files);
    defer s.deinit();
    var out = try emit.emit(&s, s.findProgram(program).?, stage, dialect, testing.allocator);
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings(want, out.text);
}

const world = [_]File{
    .{ "frame.bulg", "uniform block Frame { vec4 uRes4; float uTime; };\nalias uRes = (uRes4.xy);\n" },
    .{
        "fullscreen.bulg",
        \\out vec2 vUv;
        \\void main(){
        \\  vec2 p=vec2(float((gl_VertexID<<1)&2),float(gl_VertexID&2));
        \\  vUv=p;
        \\  gl_Position=vec4(p*2.-1.,0.,1.);
        \\}
    },
    .{
        "world_main.bulg",
        \\import "frame";
        \\spec bool FADE = false;
        \\spec int STEPS = 48;
        \\extern vec3 scene(vec2 p);
        \\in vec2 vUv;
        \\out vec4 fragColor;
        \\float unused() { return 1.; }
        \\void main() {
        \\  vec3 c = scene(vUv * uRes / uRes.y);
        \\  if (FADE) { c *= .5; } else { c += 1e-3; }
        \\  for (int i = 0; i < STEPS; i++) c = c * c;
        \\  fragColor = vec4(FADE ? c : -c, 1.);
        \\}
        \\program template world { vertex "fullscreen"; fragment "world_main"; }
    },
    .{
        "reef.bulg",
        \\import "frame";
        \\float h(float x) { return fract(sin(x) * 43758.5453); }
        \\vec3 scene(vec2 p) { return vec3(p, h(uTime)); }
        \\program reef : world { spec FADE = true; spec STEPS = 96; }
        \\program plain : world;
    },
};

test "a stage: header, the reached declarations in order, specs folded" {
    // modules in link order with the imported first (frame, world_main, reef), and in each
    // module the source's order; an alias prints its expression (the tree of the macro it
    // was: `(uRes4.xy).y` and `uRes4.xy.y` are one tree)
    try expectStage(&world, "reef", .fragment, .es300,
        \\#version 300 es
        \\precision highp float;
        \\precision highp int;
        \\precision highp sampler2D;
        \\layout(std140) uniform Frame {
        \\  vec4 uRes4;
        \\  float uTime;
        \\};
        \\const int STEPS = 96;
        \\in vec2 vUv;
        \\out vec4 fragColor;
        \\float h(float x) {
        \\  return fract(sin(x) * 43758.5453);
        \\}
        \\vec3 scene(vec2 p) {
        \\  return vec3(p, h(uTime));
        \\}
        \\void main() {
        \\  vec3 c = scene(vUv * uRes4.xy / uRes4.xy.y);
        \\  {
        \\    c *= .5;
        \\  }
        \\  for (int i = 0; i < STEPS; i++) {
        \\    c = c * c;
        \\  }
        \\  fragColor = vec4(c, 1.);
        \\}
        \\
    );
    try expectStage(&world, "plain", .fragment, .glsl330,
        \\#version 330 core
        \\layout(std140) uniform Frame {
        \\  vec4 uRes4;
        \\  float uTime;
        \\};
        \\const int STEPS = 48;
        \\in vec2 vUv;
        \\out vec4 fragColor;
        \\float h(float x) {
        \\  return fract(sin(x) * 43758.5453);
        \\}
        \\vec3 scene(vec2 p) {
        \\  return vec3(p, h(uTime));
        \\}
        \\void main() {
        \\  vec3 c = scene(vUv * uRes4.xy / uRes4.xy.y);
        \\  {
        \\    c += 1e-3;
        \\  }
        \\  for (int i = 0; i < STEPS; i++) {
        \\    c = c * c;
        \\  }
        \\  fragColor = vec4(-c, 1.);
        \\}
        \\
    );
    try expectStage(&world, "reef", .vertex, .glsl330,
        \\#version 330 core
        \\out vec2 vUv;
        \\void main() {
        \\  vec2 p = vec2(float(gl_VertexID << 1 & 2), float(gl_VertexID & 2));
        \\  vUv = p;
        \\  gl_Position = vec4(p * 2. - 1., 0., 1.);
        \\}
        \\
    );
}

test "the line map takes a driver's log back to the sources" {
    var s = try session(&world);
    defer s.deinit();
    var out = try emit.emit(&s, s.findProgram("reef").?, .fragment, .glsl330, testing.allocator);
    defer out.deinit(testing.allocator);
    // the emitted line of `return fract(...)` comes from reef.bulg's line 2
    var line: u32 = 1;
    var it = std.mem.splitScalar(u8, out.text, '\n');
    const at = while (it.next()) |l| : (line += 1) {
        if (std.mem.indexOf(u8, l, "return fract") != null) break line;
    } else unreachable;
    const entry = out.lookup(at).?;
    try testing.expectEqualStrings("reef.bulg", s.source(entry.src).path);
    try testing.expectEqual(@as(u32, 2), entry.src_line);

    // Mesa writes `0:LINE(COL)`, ANGLE `0:LINE:`, others `0(LINE)`
    const log = try std.fmt.allocPrint(testing.allocator, "0:{d}(12): error: x\nERROR: 0:{d}: y\n0({d}) : z\nversion 330 at 10:20\n", .{ at, at, at });
    defer testing.allocator.free(log);
    var mapped: std.Io.Writer.Allocating = .init(testing.allocator);
    defer mapped.deinit();
    try emit.mapLog(&s, &out, log, &mapped.writer);
    try testing.expectEqualStrings("reef.bulg:2(12): error: x\nERROR: reef.bulg:2: y\nreef.bulg:2 : z\nversion 330 at 10:20\n", mapped.written());
}

test "a stage whose modules have errors is not emitted" {
    var s: Session = .init(testing.allocator, .{});
    defer s.deinit();
    _ = try s.addSource("v.bulg", "void main() { gl_Position = vec4(1.); }");
    _ = try s.addSource("f.bulg", "out vec4 c; void main() { c = 1; } program p { vertex \"v\"; fragment \"f\"; }");
    try s.analyze();
    try testing.expect(s.errorCount() > 0);
    try testing.expectError(error.NotChecked, emit.emit(&s, s.findProgram("p").?, .fragment, .es300, testing.allocator));
    try testing.expect(!s.programChecked(s.findProgram("p").?));
}

test "emitting runs out of memory cleanly" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s: Session = .init(testing.allocator, .{});
            defer s.deinit();
            for (world) |f| _ = try s.addSource(f[0], f[1]);
            try s.analyze();
            var out = try emit.emit(&s, s.findProgram("reef").?, .fragment, .es300, gpa);
            out.deinit(gpa);
        }
    }.run, .{});
}

test "constant vectors and matrices, component by component" {
    var s = try session(&.{.{ "c.bulg", "const vec3 A = vec3(1., vec2(2, 3)); const mat2 M = mat2(2.); const vec4 B = -vec4(A, 4.); const ivec2 I = ivec2(vec2(1.5, -2.5));" }});
    defer s.deinit();
    const eval = @import("../ir/eval.zig");
    var buf: [16]@import("../ir/Ir.zig").Const = undefined;
    const m = s.modules[0];
    const want = [_][]const f32{ &.{ 1, 2, 3 }, &.{ 2, 0, 0, 2 }, &.{ -1, -2, -3, -4 } };
    for (want, 0..) |w, gi| {
        const got = eval.components(s.modules, 0, m.globals[gi].init, .{ .values = &.{} }, &buf).?;
        try testing.expectEqual(w.len, got.len);
        for (w, got) |x, y| try testing.expectEqual(x, y.float);
    }
    const ints = eval.components(s.modules, 0, m.globals[3].init, .{ .values = &.{} }, &buf).?;
    try testing.expectEqual(@as(i32, 1), ints[0].int);
    try testing.expectEqual(@as(i32, -2), ints[1].int);
}

test "MSL spells out what Metal lacks" {
    var s = try session(&.{
        .{ "frame.bulg", "uniform block Frame { vec4 uRes4; vec3 uSun; float uTime; };\n" },
        .{ "v.bulg", "out vec2 vUv;\nvoid main(){ vUv = vec2(0.); gl_Position = vec4(0., 0., 0., 1.); }\n" },
        .{
            "f.bulg",
            \\import "frame";
            \\in vec2 vUv;
            \\out vec4 o;
            \\uniform mat4 uM;
            \\void main(){
            \\  float c = cos(uTime), s = sin(uTime);
            \\  mat2 r = mat2(c, -s, s, c);
            \\  mat3 m = mat3(uM);
            \\  vec3 v = vec3(vec4(uSun, 1.));
            \\  bool x = (c > 0.) ^^ (s > 0.);
            \\  bvec2 n = not(lessThan(vUv, vec2(.5)));
            \\  vec2 q = vUv;
            \\  q.yx *= r;
            \\  uint bits = (uint(c) >> (2u * uint(s) + 1u)) & 1u;
            \\  o = vec4(min(m * v, 0.), mod(atan(vUv.t, vUv.s), 2.)) + vec4(r * vUv.st + q, float(x), float(n.x) + float(bits));
            \\}
            \\program p { vertex "v"; fragment "f"; }
        },
    });
    defer s.deinit();
    var out = try emit.emit(&s, s.findProgram("p").?, .fragment, .msl, testing.allocator);
    defer out.deinit(testing.allocator);
    const want = [_][]const u8{
        "float2x2 r = float2x2(float2(c, -s), float2(s, c));",
        "float3x3 m = bulg_mat3(bulg_params->uM);",
        "float3 v = float3(float4(bulg_Frame->uSun, 1.f).xyz);",
        "bool x = c > 0.f != s > 0.f;",
        "bool2 n = (!lessThan(vUv, float2(.5f)));",
        "min(m * v, float3(0.f))",
        "mod(atan2(vUv.y, vUv.x), 2.f)",
        "r * vUv.xy",
        "q.yx = q.yx * r;",
        "uint bits = (uint(c) >> (2u * uint(s) + 1u)) & 1u;",
        "packed_float3 uSun;",
        "template<typename T> inline T mod(T x, T y)",
        "inline float3x3 bulg_mat3(float4x4 m)",
        "constant Frame& bulg_Frame_buffer [[buffer(0)]]",
        "constant bulg_Params& bulg_params_buffer [[buffer(1)]]",
    };
    for (want) |w| if (std.mem.indexOf(u8, out.text, w) == null) {
        std.debug.print("missing `{s}` in:\n{s}\n", .{ w, out.text });
        return error.TestUnexpectedResult;
    };

    // and what a host binds for it
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try emit.metalStage(&s, s.findProgram("p").?, .fragment, arena.allocator());
    try testing.expectEqual(@as(usize, 1), m.blocks.len);
    try testing.expectEqualStrings("Frame", m.blocks[0]);
    try testing.expectEqual(@as(usize, 1), m.params.len);
    try testing.expectEqualStrings("uM", m.params[0].name);
    try testing.expectEqual(@as(u32, 64), m.params_size);
    try testing.expectEqual(@as(usize, 0), m.textures.len);
}

test "loose uniforms are one std140 block, the same in both stages" {
    var s = try session(&.{
        .{ "v.bulg", "uniform float uA;\nuniform vec3 uB;\nout vec2 vUv;\nvoid main(){ vUv = vec2(uA); gl_Position = vec4(uB, 1.); }\n" },
        .{
            "f.bulg",
            \\in vec2 vUv;
            \\out vec4 o;
            \\uniform float uC;
            \\uniform vec3 uB;
            \\void main(){ o = vec4(uB * uC, vUv.x); }
            \\program p { vertex "v"; fragment "f"; }
        },
    });
    defer s.deinit();
    const p = s.findProgram("p").?;
    const block =
        \\layout(std140) uniform bulg_Params {
        \\  float uA;
        \\  vec3 uB;
        \\  float uC;
        \\};
    ;
    for ([_]@import("../ir/Ir.zig").Stage{ .vertex, .fragment }) |st| {
        var out = try emit.emit(&s, p, st, .es300, testing.allocator);
        defer out.deinit(testing.allocator);
        if (std.mem.indexOf(u8, out.text, block) == null) {
            std.debug.print("no block in:\n{s}\n", .{out.text});
            return error.TestUnexpectedResult;
        }
        try testing.expect(std.mem.indexOf(u8, out.text, "uniform float") == null);
    }
    // Metal: the same offsets (uB at 16, uC packed after it at 28)
    var m = try emit.emit(&s, p, .fragment, .msl, testing.allocator);
    defer m.deinit(testing.allocator);
    const want =
        \\struct bulg_Params {
        \\  float uA;
        \\  char bulg_pad0[12];
        \\  packed_float3 uB;
        \\  float uC;
        \\};
    ;
    if (std.mem.indexOf(u8, m.text, want) == null) {
        std.debug.print("not in:\n{s}\n", .{m.text});
        return error.TestUnexpectedResult;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try @import("../reflect/Reflection.zig").reflect(&s, p, arena.allocator());
    const pb = r.params_block.?;
    try testing.expectEqual(@as(usize, 3), pb.members.len);
    try testing.expectEqual(@as(u32, 16), pb.members[1].offset);
    try testing.expectEqual(@as(u32, 28), pb.members[2].offset);
    try testing.expectEqual(@as(u32, 32), pb.size);
}

fn isHashed(name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix) or name.len != prefix.len + 13 or name[prefix.len] != '_') return false;
    for (name[prefix.len + 1 ..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn entryOf(s: *const Session, p: []const u8, st: @import("../ir/Ir.zig").Stage, a: std.mem.Allocator) ![]const u8 {
    return emit.entryName(s, s.findProgram(p).?, st, a);
}

test "MSL entry points: a stage given nothing a program changes is its module's, one given something is its module's and its inputs'" {
    var s = try session(&(world ++ [_]File{
        .{
            "tinted.bulg",
            \\import "frame";
            \\uniform float uTint;
            \\out vec2 vUv;
            \\void main(){ vUv = vec2(uTint); gl_Position = vec4(0.,0.,0.,1.); }
            \\vec3 scene(vec2 p) { return vec3(p, uTime); }
            \\program tinted : world { vertex "tinted"; }
        },
    }));
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the full-screen vertex stage: reef's specs are its fragment's, so one function
    try testing.expectEqualStrings("fullscreen_vert", try entryOf(&s, "reef", .vertex, a));
    try testing.expectEqualStrings("fullscreen_vert", try entryOf(&s, "plain", .vertex, a));
    var rv = try emit.emit(&s, s.findProgram("reef").?, .vertex, .msl, testing.allocator);
    defer rv.deinit(testing.allocator);
    var pv = try emit.emit(&s, s.findProgram("plain").?, .vertex, .msl, testing.allocator);
    defer pv.deinit(testing.allocator);
    try testing.expectEqualStrings(rv.text, pv.text);
    try testing.expect(std.mem.indexOf(u8, rv.text, "[[vertex]] bulg_VertexOut fullscreen_vert(") != null);
    // the world's fragment: its extern filled (and reef's specs), so its inputs' name
    const rf = try entryOf(&s, "reef", .fragment, a);
    const pf = try entryOf(&s, "plain", .fragment, a);
    try testing.expect(isHashed(rf, "world_main_frag"));
    try testing.expect(isHashed(pf, "world_main_frag"));
    try testing.expect(!std.mem.eql(u8, rf, pf));
    // a vertex stage that reads the program's loose uniforms
    try testing.expect(isHashed(try entryOf(&s, "tinted", .vertex, a), "tinted_vert"));
    // what a host looks up is the same name, and it is in the text
    try testing.expectEqualStrings(rf, (try emit.metalStage(&s, s.findProgram("reef").?, .fragment, a)).entry);
    var rft = try emit.emit(&s, s.findProgram("reef").?, .fragment, .msl, testing.allocator);
    defer rft.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, rft.text, rf) != null);
    // GLSL keeps `main`
    var g = try emit.emit(&s, s.findProgram("reef").?, .vertex, .es300, testing.allocator);
    defer g.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, g.text, "void main()") != null);
}

test "MSL entry points: the spec values a stage reads are its inputs, the others are not; equal inputs, one function" {
    var s = try session(&.{
        .{
            "wave.bulg",
            \\spec float AMP = 0.;
            \\out vec2 vUv;
            \\void main(){ vUv = vec2(AMP); gl_Position = vec4(0.,0.,0.,1.); }
        },
        .{
            "shade.bulg",
            \\spec bool LOUD = false;
            \\const bool QUIET = !LOUD;
            \\in vec2 vUv;
            \\out vec4 o;
            \\void main(){ if (QUIET) { o = vec4(vUv, 0., 1.); } else { o = vec4(1.); } }
            \\program template t { vertex "wave"; fragment "shade"; }
            \\program quiet : t;
            \\program loud : t { spec LOUD = true; }
            \\program moved : t { spec AMP = 2.; }
            \\program moved_too : t { spec AMP = 2.; }
            \\program still : t { spec AMP = 0.; }
        },
    });
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // LOUD is read by the fragment only (through a constant, in a folded condition)
    try testing.expectEqualStrings("wave_vert", try entryOf(&s, "quiet", .vertex, a));
    try testing.expectEqualStrings("wave_vert", try entryOf(&s, "loud", .vertex, a));
    try testing.expectEqualStrings("shade_frag", try entryOf(&s, "quiet", .fragment, a));
    try testing.expect(isHashed(try entryOf(&s, "loud", .fragment, a), "shade_frag"));
    // AMP changes the vertex stage; two programs giving it the same value share it
    const mv = try entryOf(&s, "moved", .vertex, a);
    try testing.expect(isHashed(mv, "wave_vert"));
    try testing.expectEqualStrings(mv, try entryOf(&s, "moved_too", .vertex, a));
    try testing.expectEqualStrings("shade_frag", try entryOf(&s, "moved", .fragment, a));
    // a value given that is the default is no input
    try testing.expectEqualStrings("wave_vert", try entryOf(&s, "still", .vertex, a));
    // and the names are what the texts are: equal names, equal texts
    var m1 = try emit.emit(&s, s.findProgram("moved").?, .vertex, .msl, testing.allocator);
    defer m1.deinit(testing.allocator);
    var m2 = try emit.emit(&s, s.findProgram("moved_too").?, .vertex, .msl, testing.allocator);
    defer m2.deinit(testing.allocator);
    try testing.expectEqualStrings(m1.text, m2.text);
}

test "MSL entry points: a name is one text across the tree, or the generated Zig is refused" {
    // `fs/x` and `fs_x` both make `fs_x_vert`, with two texts
    var s = try session(&.{
        .{ "fs/x.bulg", "out vec2 vUv;\nvoid main(){ vUv = vec2(1.); gl_Position = vec4(0.,0.,0.,1.); }\n" },
        .{ "fs_x.bulg", "out vec2 vUv;\nvoid main(){ vUv = vec2(2.); gl_Position = vec4(0.,0.,0.,1.); }\n" },
        .{
            "f.bulg",
            \\in vec2 vUv;
            \\out vec4 o;
            \\void main(){ o = vec4(vUv, 0., 1.); }
            \\program one { vertex "fs/x"; fragment "f"; }
            \\program two { vertex "fs_x"; fragment "f"; }
        },
    });
    defer s.deinit();
    var why: []const u8 = "";
    const zig = @import("../reflect/zig.zig");
    try testing.expectError(error.Unsupported, zig.generate(&s, .{ .dialects = &.{.msl}, .why = &why }, testing.allocator));
    defer testing.allocator.free(why);
    try testing.expect(std.mem.indexOf(u8, why, "fs_x_vert") != null);
}

test "MSL entry points in the generated Zig: each program's, and each stage's in its metal table" {
    var s = try session(&world);
    defer s.deinit();
    const zig = @import("../reflect/zig.zig");
    const text = try zig.generate(&s, .{ .dialects = &.{ .es300, .msl } }, testing.allocator);
    defer testing.allocator.free(text);
    const src = try testing.allocator.dupeSentinel(u8, text, 0);
    defer testing.allocator.free(src);
    var tree = try std.zig.Ast.parse(testing.allocator, src, .{});
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    try testing.expect(std.mem.indexOf(u8, text, ".msl_entry = .{ .vertex = \"fullscreen_vert\", .fragment = \"world_main_frag_") != null);
    try testing.expect(std.mem.indexOf(u8, text, ".entry = \"fullscreen_vert\",") != null);
}

test "MSL entry points: a module added elsewhere in the tree changes no name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s1 = try session(&world);
    defer s1.deinit();
    // the same tree with an unrelated module first: every module's index moves
    var s2 = try session(&([_]File{.{ "aaa_unrelated.bulg", "spec float Z = 1.;\nuniform float uZ;\nfloat z(){ return Z + uZ; }\n" }} ++ world));
    defer s2.deinit();
    for ([_][]const u8{ "reef", "plain" }) |p| for ([_]@import("../ir/Ir.zig").Stage{ .vertex, .fragment }) |st| {
        try testing.expectEqualStrings(try entryOf(&s1, p, st, a), try entryOf(&s2, p, st, a));
    };
}
