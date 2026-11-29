//! What a stage costs once a GPU compiler has inlined every call, as Metal's does: the
//! size of its code with each call replaced by its callee (`size`: a function called
//! eight times is compiled eight times), that with each loop of a constant count unrolled
//! (`unrolled`, which compile time follows: before SAM-928 Song Cloth's cover was 141 000
//! against the next cover's 84 000, and took 10 s to the others' 1-3 s), the work one
//! invocation does (`work`: a loop of a constant count run that many times, a branch the
//! larger of its two), and the textures it reads (`samples`, counted as `work` is). After
//! specialisation: a condition that folds costs only the branch it takes. The units are
//! the IR's nodes (an operator, a call, a variable read), not instructions: a measure to
//! compare a stage with itself over time, and stages with each other.

const std = @import("std");
const Session = @import("../Session.zig");
const Ir = @import("Ir.zig");
const reach = @import("reach.zig");
const eval = @import("eval.zig");
const builtins = @import("../sema/builtins.zig");

pub const Error = error{OutOfMemory};

pub const Cost = struct {
    size: u64 = 0,
    /// `size` with each loop of a constant count unrolled (its body that many times), as
    /// GPU compilers unroll them
    unrolled: u64 = 0,
    work: u64 = 0,
    samples: u64 = 0,
    /// loops whose count is not a constant (counted once in `work`)
    open_loops: u32 = 0,

    fn add(a: Cost, b: Cost) Cost {
        return .{ .size = a.size +| b.size, .unrolled = a.unrolled +| b.unrolled, .work = a.work +| b.work, .samples = a.samples +| b.samples, .open_loops = a.open_loops +| b.open_loops };
    }

    /// One node of its own.
    fn node(a: Cost) Cost {
        return a.add(.{ .size = 1, .unrolled = 1, .work = 1 });
    }
};

pub const Options = struct {
    /// a loop of a constant count is unrolled in `unrolled` when its body that many times
    /// is at most this (in `unrolled`'s units); a longer one is counted once, as kept
    unroll_limit: u64 = std.math.maxInt(u64),
};

/// What `info`, a stage of `prog`, costs from its `main`.
pub fn stage(s: *const Session, prog: *const Ir.Program, info: Ir.StageInfo, a: std.mem.Allocator) Error!Cost {
    return stageWith(s, prog, info, .{}, a);
}

pub fn stageWith(s: *const Session, prog: *const Ir.Program, info: Ir.StageInfo, options: Options, a: std.mem.Allocator) Error!Cost {
    var r = try reach.stage(s, prog, info, a);
    var c: Counter = .{ .s = s, .r = &r, .a = a, .options = options };
    return c.function(info.main);
}

const Counter = struct {
    s: *const Session,
    r: *reach.Reach,
    a: std.mem.Allocator,
    options: Options = .{},
    /// each function's cost, once (the checker refuses recursion)
    memo: std.AutoHashMapUnmanaged(Ir.Ref, Cost) = .empty,

    fn mod(c: *Counter, mi: u32) *const Ir.Module {
        return &c.s.modules[mi];
    }

    fn function(c: *Counter, ref: Ir.Ref) Error!Cost {
        const r = c.r.fill(ref);
        if (c.memo.get(r)) |got| return got;
        const f = c.mod(r.module).functions[r.index];
        const cost = if (f.body == .none) Cost{} else try c.stmt(r.module, f.body);
        try c.memo.put(c.a, r, cost);
        return cost;
    }

    fn stmt(c: *Counter, mi: u32, sid: Ir.StmtId) Error!Cost {
        if (sid == .none) return .{};
        const m = c.mod(mi);
        return switch (m.stmt(sid).data) {
            .block => |l| blk: {
                var sum: Cost = .{};
                for (m.list(l)) |raw| sum = sum.add(try c.stmt(mi, @fromBackingInt(raw)));
                break :blk sum;
            },
            .local => |d| (try c.expr(mi, d.init)).node(),
            .expr => |x| try c.expr(mi, x),
            .@"if" => |d| blk: {
                if (c.r.folded(mi, d.cond)) |taken| break :blk try c.stmt(mi, if (taken) d.then else d.@"else");
                break :blk branch(try c.expr(mi, d.cond), try c.stmt(mi, d.then), try c.stmt(mi, d.@"else"));
            },
            .@"for" => |d| blk: {
                const head = (try c.stmt(mi, d.init));
                const each = (try c.expr(mi, d.cond)).add(try c.expr(mi, d.step)).add(try c.stmt(mi, d.body));
                var out = head.add(.{ .size = each.size, .open_loops = each.open_loops });
                if (c.trips(mi, d)) |n| {
                    const all = each.unrolled *| n;
                    out.unrolled +|= if (all <= c.options.unroll_limit) all else each.unrolled;
                    out.work +|= each.work *| n;
                    out.samples +|= each.samples *| n;
                } else {
                    out.unrolled +|= each.unrolled;
                    out.work +|= each.work;
                    out.samples +|= each.samples;
                    out.open_loops +|= 1;
                }
                break :blk out.node();
            },
            .@"return" => |x| (try c.expr(mi, x)).node(),
            .@"break", .@"continue", .discard => Cost.node(.{}),
        };
    }

    fn expr(c: *Counter, mi: u32, x: Ir.ExprId) Error!Cost {
        if (x == .none) return .{};
        const m = c.mod(mi);
        return switch (m.expr(x).data) {
            .literal, .string, .local, .param, .global, .builtin_var, .array_length => Cost.node(.{}),
            // printed where it is named, so it costs there
            .alias => |r| (try c.expr(r.module, c.mod(r.module).aliases[r.index].value)),
            .call => |d| (try c.args(mi, d.args)).add(try c.function(d.callee)).node(),
            .builtin_call => |d| blk: {
                var cost = (try c.args(mi, d.args)).node();
                if (isSample(builtins.functions[d.func].name)) {
                    cost.samples +|= 1;
                }
                break :blk cost;
            },
            .construct => |l| (try c.args(mi, l)).node(),
            .unary => |d| (try c.expr(mi, d.operand)).node(),
            .binary => |d| (try c.expr(mi, d.lhs)).add(try c.expr(mi, d.rhs)).node(),
            .assign => |d| (try c.expr(mi, d.lhs)).add(try c.expr(mi, d.rhs)).node(),
            .ternary => |d| blk: {
                if (c.r.folded(mi, d.cond)) |taken| break :blk try c.expr(mi, if (taken) d.then else d.@"else");
                break :blk branch(try c.expr(mi, d.cond), try c.expr(mi, d.then), try c.expr(mi, d.@"else")).node();
            },
            .index => |d| (try c.expr(mi, d.base)).add(try c.expr(mi, d.index)).node(),
            .swizzle => |d| try c.expr(mi, d.base),
            .field => |d| try c.expr(mi, d.base),
        };
    }

    fn args(c: *Counter, mi: u32, l: Ir.List) Error!Cost {
        var sum: Cost = .{};
        for (c.mod(mi).list(l)) |raw| sum = sum.add(try c.expr(mi, @fromBackingInt(raw)));
        return sum;
    }

    /// How many times a loop runs, when its counter starts at a constant, steps by a
    /// constant and is compared with one (`for (int i = 0; i < N; i++)`, N a constant or
    /// a spec value); null otherwise.
    fn trips(c: *Counter, mi: u32, d: anytype) ?u64 {
        const m = c.mod(mi);
        if (d.init == .none or d.cond == .none or d.step == .none) return null;
        const init = switch (m.stmt(d.init).data) {
            .local => |l| l,
            else => return null,
        };
        const start = c.number(mi, init.init) orelse return null;
        const cond = switch (m.expr(d.cond).data) {
            .binary => |b| b,
            else => return null,
        };
        if (!isLocal(m, cond.lhs, init.local)) return null;
        const bound = c.number(mi, cond.rhs) orelse return null;
        const by: f64 = switch (m.expr(d.step).data) {
            .unary => |u| if (!isLocal(m, u.operand, init.local)) return null else switch (u.op) {
                .pre_inc, .post_inc => 1,
                .pre_dec, .post_dec => -1,
                else => return null,
            },
            .assign => |as| if (!isLocal(m, as.lhs, init.local)) return null else switch (as.op) {
                .add => c.number(mi, as.rhs) orelse return null,
                .sub => -(c.number(mi, as.rhs) orelse return null),
                else => return null,
            },
            else => return null,
        };
        // run the counter (a loop the checker took is at most this long to count)
        var v = start;
        var n: u64 = 0;
        while (n < 1 << 20) : (n += 1) {
            const go = switch (cond.op) {
                .lt => v < bound,
                .le => v <= bound,
                .gt => v > bound,
                .ge => v >= bound,
                .ne => v != bound,
                else => return null,
            };
            if (!go) return n;
            v += by;
        }
        return null;
    }

    fn number(c: *Counter, mi: u32, x: Ir.ExprId) ?f64 {
        const v = eval.constant(c.s.modules, mi, x, c.r.specs) orelse return null;
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .uint => |u| @floatFromInt(u),
            .float => |f| f,
            .bool => null,
        };
    }
};

fn isLocal(m: *const Ir.Module, x: Ir.ExprId, local: u32) bool {
    return switch (m.expr(x).data) {
        .local => |l| l == local,
        else => false,
    };
}

/// A branch: its condition and both sides in the code, the larger side's work.
fn branch(cond: Cost, then: Cost, other: Cost) Cost {
    return .{
        .size = cond.size +| then.size +| other.size,
        .unrolled = cond.unrolled +| then.unrolled +| other.unrolled,
        .work = cond.work +| @max(then.work, other.work),
        .samples = cond.samples +| @max(then.samples, other.samples),
        .open_loops = cond.open_loops +| then.open_loops +| other.open_loops,
    };
}

/// A built-in that reads texels (`textureSize` reads none).
fn isSample(name: []const u8) bool {
    if (std.mem.eql(u8, name, "textureSize")) return false;
    return std.mem.startsWith(u8, name, "texture") or std.mem.eql(u8, name, "texelFetch");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn costOf(files: []const struct { []const u8, []const u8 }, program: []const u8) !struct { v: Cost, f: Cost } {
    var s: Session = .init(testing.allocator, .{});
    defer s.deinit();
    for (files) |f| _ = try s.addSource(f[0], f[1]);
    try s.analyze();
    if (s.errorCount() != 0) {
        for (s.diagnostics()) |d| std.debug.print("{s}\n", .{d.message});
        return error.TestUnexpectedResult;
    }
    const p = s.findProgram(program).?;
    return .{ .v = try stage(&s, p, p.vertex.?, s.arena()), .f = try stage(&s, p, p.fragment.?, s.arena()) };
}

const vert = .{ "v.bulg", "void main(){ gl_Position = vec4(0.); }" };

test "a function called n times is n times the size; a constant loop is its count times the work" {
    const once = try costOf(&.{
        vert,
        .{
            "f.bulg",
            \\out vec4 o;
            \\float h(float x){ return sin(x)*cos(x)+x*x; }
            \\void main(){ o = vec4(h(1.)); }
            \\program p { vertex "v"; fragment "f"; }
        },
    }, "p");
    const thrice = try costOf(&.{
        vert,
        .{
            "f.bulg",
            \\out vec4 o;
            \\float h(float x){ return sin(x)*cos(x)+x*x; }
            \\void main(){ o = vec4(h(1.)+h(2.)+h(3.)); }
            \\program p { vertex "v"; fragment "f"; }
        },
    }, "p");
    // h's body is in the code three times
    try testing.expect(thrice.f.size > once.f.size * 2);
    const looped = try costOf(&.{
        vert,
        .{
            "f.bulg",
            \\out vec4 o;
            \\uniform sampler2D t;
            \\spec int N = 24;
            \\void main(){ vec4 a = vec4(0.); for (int i = 0; i < N; i++) { a += texture(t, vec2(float(i))); } o = a; }
            \\program p { vertex "v"; fragment "f"; spec N = 8; }
        },
    }, "p");
    // the program's N, not the default
    try testing.expectEqual(@as(u64, 8), looped.f.samples);
    try testing.expectEqual(@as(u32, 0), looped.f.open_loops);
    try testing.expect(looped.f.work > looped.f.size);
    // the loop's body is in the code 8 times once unrolled
    try testing.expect(looped.f.unrolled > looped.f.size * 4);
}

test "a folded condition costs only the branch taken; an open loop is counted once and said" {
    const files = .{
        vert,
        .{
            "f.bulg",
            \\out vec4 o;
            \\uniform sampler2D t;
            \\uniform int uN;
            \\spec bool FANCY = false;
            \\void main(){
            \\  vec4 a = vec4(0.);
            \\  if (FANCY) { a = texture(t, vec2(.1)) + texture(t, vec2(.2)) + texture(t, vec2(.3)); }
            \\  for (int i = 0; i < uN; i++) { a += vec4(1.); }
            \\  o = a;
            \\}
            \\program plain { vertex "v"; fragment "f"; }
            \\program fancy { vertex "v"; fragment "f"; spec FANCY = true; }
        },
    };
    const plain = try costOf(&files, "plain");
    const fancy = try costOf(&files, "fancy");
    try testing.expectEqual(@as(u64, 0), plain.f.samples);
    try testing.expectEqual(@as(u64, 3), fancy.f.samples);
    try testing.expect(fancy.f.size > plain.f.size);
    try testing.expectEqual(@as(u32, 1), plain.f.open_loops);
}

// ---------------------------------------------------------------- a tree's costs

/// A stage's cost, by its program's name.
pub const Entry = struct { program: []const u8, stage: Ir.Stage, cost: Cost };

/// Every built program's stages (templates are not built), the largest unrolled first.
pub fn tree(s: *const Session, options: Options, a: std.mem.Allocator) Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (s.programs) |*p| {
        if (p.is_template) continue;
        if (p.vertex) |v| try out.append(a, .{ .program = p.name, .stage = .vertex, .cost = try stageWith(s, p, v, options, a) });
        if (p.fragment) |f| try out.append(a, .{ .program = p.name, .stage = .fragment, .cost = try stageWith(s, p, f, options, a) });
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            if (x.cost.unrolled != y.cost.unrolled) return x.cost.unrolled > y.cost.unrolled;
            const o = std.mem.order(u8, x.program, y.program);
            return if (o != .eq) o == .lt else @backingInt(x.stage) < @backingInt(y.stage);
        }
    }.lt);
    return out.items;
}

/// The costs as JSON (`bulg.stats/1`), to compare a later run with (`compare`).
pub fn writeJson(entries: []const Entry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("{\"format\":\"bulg.stats/1\",\"stages\":[");
    for (entries, 0..) |e, i| {
        try w.print("{s}\n{{\"program\":{f},\"stage\":\"{t}\",\"size\":{d},\"unrolled\":{d},\"work\":{d},\"samples\":{d},\"open_loops\":{d}}}", .{ if (i == 0) "" else ",", std.json.fmt(e.program, .{}), e.stage, e.cost.size, e.cost.unrolled, e.cost.work, e.cost.samples, e.cost.open_loops });
    }
    try w.writeAll("\n]}\n");
}

/// A stage whose size, unrolled size or work grew past the tolerance since the baseline,
/// or that the baseline does not have.
pub const Change = struct {
    program: []const u8,
    stage: Ir.Stage,
    /// null: not in the baseline
    was: ?Cost,
    now: Cost,
};

pub const Comparison = struct {
    /// grew past the tolerance: the check fails on these
    grew: []const Change,
    /// not in the baseline
    new: []const Change,
    /// shrank past it (the baseline wants writing again)
    shrank: usize,
};

/// `entries` against a baseline written by `writeJson`: what grew by more than
/// `tolerance` (0.1: a tenth) in size, unrolled size or work. Error.BadBaseline: it is
/// not one.
pub fn compare(entries: []const Entry, baseline_json: []const u8, tolerance: f64, a: std.mem.Allocator) (Error || error{BadBaseline})!Comparison {
    const Base = struct {
        format: []const u8,
        stages: []const struct { program: []const u8, stage: Ir.Stage, size: u64, unrolled: u64, work: u64, samples: u64, open_loops: u32 },
    };
    const base = std.json.parseFromSliceLeaky(Base, a, baseline_json, .{ .ignore_unknown_fields = true }) catch return error.BadBaseline;
    if (!std.mem.eql(u8, base.format, "bulg.stats/1")) return error.BadBaseline;
    var grew: std.ArrayList(Change) = .empty;
    var new: std.ArrayList(Change) = .empty;
    var shrank: usize = 0;
    for (entries) |e| {
        const b = for (base.stages) |b| {
            if (b.stage == e.stage and std.mem.eql(u8, b.program, e.program)) break b;
        } else {
            try new.append(a, .{ .program = e.program, .stage = e.stage, .was = null, .now = e.cost });
            continue;
        };
        const was: Cost = .{ .size = b.size, .unrolled = b.unrolled, .work = b.work, .samples = b.samples, .open_loops = b.open_loops };
        const over = struct {
            fn f(now: u64, then: u64, tol: f64) bool {
                return @as(f64, @floatFromInt(now)) > @as(f64, @floatFromInt(then)) * (1 + tol);
            }
        }.f;
        if (over(e.cost.size, was.size, tolerance) or over(e.cost.unrolled, was.unrolled, tolerance) or over(e.cost.work, was.work, tolerance)) {
            try grew.append(a, .{ .program = e.program, .stage = e.stage, .was = was, .now = e.cost });
        } else if (over(was.size, e.cost.size, tolerance) or over(was.unrolled, e.cost.unrolled, tolerance) or over(was.work, e.cost.work, tolerance)) shrank += 1;
    }
    return .{ .grew = grew.items, .new = new.items, .shrank = shrank };
}

test "a run against its own baseline is unchanged; a stage that grew past the tolerance is said" {
    const entries = [_]Entry{
        .{ .program = "reef", .stage = .fragment, .cost = .{ .size = 1000, .unrolled = 3000, .work = 5000, .samples = 3 } },
        .{ .program = "reef", .stage = .vertex, .cost = .{ .size = 20, .unrolled = 20, .work = 20 } },
    };
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try writeJson(&entries, &buf.writer);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const same = try compare(&entries, buf.written(), 0.1, arena.allocator());
    try testing.expectEqual(@as(usize, 0), same.grew.len);
    try testing.expectEqual(@as(usize, 0), same.new.len);
    const later = [_]Entry{
        .{ .program = "reef", .stage = .fragment, .cost = .{ .size = 1050, .unrolled = 3100, .work = 9000, .samples = 3 } },
        .{ .program = "dune", .stage = .fragment, .cost = .{ .size = 10, .unrolled = 10, .work = 10 } },
    };
    const cmp = try compare(&later, buf.written(), 0.1, arena.allocator());
    // reef's work nearly doubled (its size is within a tenth); dune is new
    try testing.expectEqual(@as(usize, 1), cmp.grew.len);
    try testing.expectEqualStrings("reef", cmp.grew[0].program);
    try testing.expectEqual(@as(usize, 1), cmp.new.len);
    try testing.expectError(error.BadBaseline, compare(&later, "{}", 0.1, arena.allocator()));
}
