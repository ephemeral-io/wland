// SPDX-FileCopyrightText: 2026 Pooya Parsa <pooya@pi0.io>
// SPDX-License-Identifier: MPL-2.0

//! Session profile end to end over socketpairs: scripted clients ⇄ the real
//! relay ⇄ the session host (session.zig, the core hosted natively) ⇄
//! scripted viewers on StreamLinks. The test thread plays the clients and
//! the viewers; the relay and the host run their usual threads.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const core = @import("core");
const stream = core.stream;
const shm = @import("shm.zig");
const harness = @import("harness.zig");
const relay_mod = @import("relay.zig");
const Session = @import("session.zig").Session;
const StreamLink = @import("stream_link.zig").StreamLink;
const Client = harness.Client;
const Received = harness.Engine.Received;
const op = harness.op;

const timeout_ms = 5000;

const Viewer = struct {
    gpa: std.mem.Allocator,
    /// [0] the host's end (its StreamLink), [1] the test's
    fds: [2]i32,
    link: StreamLink,
    thread: std.Thread,
    /// every frame received, in order
    frames: std.ArrayList(Received) = .empty,
    /// the host closed the link (a takeover kicked it)
    eof: bool = false,
    joined: bool = false,
    rx: std.ArrayList(u8) = .empty,

    fn call(self: *Viewer, o: stream.CallOp, args: []const u8) !void {
        var buf: [512]u8 = undefined;
        const frame = stream.encodeOpFrame(buf[stream.record_header_len..], .call, @intFromEnum(o), args);
        stream.writeRecordHeader(buf[0..stream.record_header_len], @intCast(frame.len));
        try writeAll(self.fds[1], buf[0 .. stream.record_header_len + frame.len]);
    }

    fn ack(self: *Viewer, serial: u32) !void {
        var buf: [stream.record_header_len + stream.ack_len]u8 = undefined;
        stream.writeRecordHeader(buf[0..stream.record_header_len], stream.ack_len);
        stream.writeAck(buf[stream.record_header_len..], 1, serial);
        try writeAll(self.fds[1], &buf);
    }

    fn init(self: *Viewer) !void {
        try self.call(.init, &(le(1) ++ le(120)));
    }

    /// One record off the link (it is readable), or eof.
    fn readOne(self: *Viewer) !void {
        harness.readRecord(self.gpa, self.fds[1], &self.rx) catch |err| switch (err) {
            error.EndOfStream => {
                self.eof = true;
                return;
            },
            else => return err,
        };
        var rest = self.rx.items;
        while (rest.len > 0) {
            const p = try stream.parseNext(rest);
            try self.frames.append(self.gpa, .{ .type = std.meta.activeTag(p.frame), .bytes = try self.gpa.dupe(u8, rest[0..p.consumed]) });
            rest = rest[p.consumed..];
        }
    }

    /// Hang up (a page reload) and wait for the host to let go of it.
    fn close(self: *Viewer) void {
        if (self.joined) return;
        _ = linux.shutdown(self.fds[1], linux.SHUT.RDWR);
        self.thread.join();
        self.joined = true;
        _ = linux.close(self.fds[0]);
        _ = linux.close(self.fds[1]);
    }

    fn deinit(self: *Viewer) void {
        self.close();
        for (self.frames.items) |f| self.gpa.free(f.bytes);
        self.frames.deinit(self.gpa);
        self.rx.deinit(self.gpa);
    }

    fn count(self: *const Viewer, t: stream.FrameType) usize {
        var n: usize = 0;
        for (self.frames.items) |f| n += @intFromBool(f.type == t);
        return n;
    }

    /// Index of the first EVENT `o` at or after `from`.
    fn findEvent(self: *const Viewer, from: usize, o: stream.EventOp) ?usize {
        for (self.frames.items[from..], from..) |f, i| {
            if (f.type == .event and f.parse().event.op == @intFromEnum(o)) return i;
        }
        return null;
    }

    fn hasSynced(self: *const Viewer) bool {
        return self.findEvent(0, .synced) != null;
    }
};

fn le(v: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    return b;
}

const Rig = struct {
    gpa: std.mem.Allocator,
    threaded: Io.Threaded,
    relay: relay_mod.Relay,
    session: *Session,
    clients: [2]Client = undefined,
    app_threads: [2]std.Thread = undefined,
    n_clients: usize = 0,
    viewers: [3]Viewer = undefined,
    n_viewers: usize = 0,

    fn start(self: *Rig, gpa: std.mem.Allocator) !void {
        return self.startWithBuffers(gpa, .copy);
    }

    fn startWithBuffers(self: *Rig, gpa: std.mem.Allocator, backend: @import("buffers.zig").Backend) !void {
        return self.startWithExternal(gpa, backend, false);
    }

    fn startWithExternal(self: *Rig, gpa: std.mem.Allocator, backend: @import("buffers.zig").Backend, external: bool) !void {
        self.* = .{ .gpa = gpa, .threaded = .init(gpa, .{}), .relay = undefined, .session = undefined };
        const io = self.threaded.io();
        self.relay = .{ .io = io, .gpa = gpa, .backend = backend, .external = external };
        self.session = try Session.create(gpa, io);
        try self.session.start(&self.relay);
    }

    fn connect(self: *Rig) !*Client {
        return self.connectScaled(0);
    }

    /// An app of a socket whose apps are shown scale `scale` (`--lodpi`).
    fn connectScaled(self: *Rig, scale: u32) !*Client {
        const fds = try harness.socketpair();
        const c = &self.clients[self.n_clients];
        c.* = .{ .gpa = self.gpa, .fd = fds[1] };
        const app: Io.net.Stream = .{ .socket = .{ .handle = fds[0], .address = undefined } };
        self.app_threads[self.n_clients] = try std.Thread.spawn(.{}, relay_mod.serveAppScaled, .{ &self.relay, app, scale });
        self.n_clients += 1;
        return c;
    }

    /// A viewer link (WS or stream in real life) handed to the host.
    fn viewer(self: *Rig) !*Viewer {
        const v = &self.viewers[self.n_viewers];
        self.n_viewers += 1;
        v.* = .{ .gpa = self.gpa, .fds = try harness.socketpair(), .link = undefined, .thread = undefined };
        v.link.init(self.threaded.io(), v.fds[0], .engine);
        v.thread = try std.Thread.spawn(.{}, Session.serveViewer, .{ self.session, &v.link.link });
        return v;
    }

    fn stop(self: *Rig) void {
        for (self.viewers[0..self.n_viewers]) |*v| v.deinit();
        self.session.destroy(); // the relay's link goes: every conn is dropped
        for (self.app_threads[0..self.n_clients]) |t| t.join();
        for (self.clients[0..self.n_clients]) |*c| c.deinit();
        self.relay.deinit();
        self.threaded.deinit();
    }

    /// Pump every client and open viewer until `pred` holds (5 s).
    fn until(self: *Rig, ctx: anytype, comptime pred: fn (@TypeOf(ctx)) bool) !void {
        const io = self.threaded.io();
        const deadline = Io.Clock.now(.awake, io).toMilliseconds() + timeout_ms;
        while (!pred(ctx)) {
            var pfds: [5]linux.pollfd = undefined;
            var who: [5]?*Viewer = undefined;
            var n: usize = 0;
            for (self.clients[0..self.n_clients]) |c| {
                pfds[n] = .{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 };
                who[n] = null;
                n += 1;
            }
            for (self.viewers[0..self.n_viewers]) |*v| {
                pfds[n] = .{ .fd = if (v.eof or v.joined) -1 else v.fds[1], .events = linux.POLL.IN, .revents = 0 };
                who[n] = v;
                n += 1;
            }
            const left = deadline - Io.Clock.now(.awake, io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            const rc = linux.poll(&pfds, n, @intCast(@min(left, 50)));
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS) return error.PollFailed;
            for (pfds[0..n], who[0..n], 0..) |p, w, i| {
                if (p.revents == 0) continue;
                if (w) |v| try v.readOne() else try self.clients[i].read();
            }
        }
    }

    fn roundtrip(self: *Rig, c: *Client) !void {
        const cb = c.newId();
        try c.send(1, comptime op("wl_display", .request, "sync"), &.{.{ .new_id = cb }});
        const Ctx = struct { c: *Client, cb: u32 };
        try self.until(Ctx{ .c = c, .cb = cb }, struct {
            fn pred(x: Ctx) bool {
                return x.c.count(x.cb, comptime op("wl_callback", .event, "done")) > 0;
            }
        }.pred);
    }

    fn synced(self: *Rig, v: *Viewer) !void {
        try self.until(v, struct {
            fn pred(x: *Viewer) bool {
                return x.hasSynced();
            }
        }.pred);
    }

    fn expectShadows(self: *Rig, count: usize) !void {
        const s = self.session;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try std.testing.expectEqual(count, s.shadows.count());
    }

    /// Pump for `ms` (whatever arrives is recorded).
    fn idle(self: *Rig, ms: i64) !void {
        const io = self.threaded.io();
        const Ctx = struct { io: Io, until: i64 };
        try self.until(Ctx{ .io = io, .until = Io.Clock.now(.awake, io).toMilliseconds() + ms }, struct {
            fn pred(x: Ctx) bool {
                return Io.Clock.now(.awake, x.io).toMilliseconds() >= x.until;
            }
        }.pred);
    }
};

const Window = struct { registry: u32, compositor: u32, shm: u32, surface: u32, xdg_surface: u32, toplevel: u32, seat: u32, pointer: u32 };

fn bind(c: *Client, registry: u32, comptime iface: []const u8, version: u32) !u32 {
    const name = c.globalName(registry, iface) orelse return error.MissingGlobal;
    const id = c.newId();
    try c.send(registry, comptime op("wl_registry", .request, "bind"), &.{
        .{ .uint = name },
        .{ .new_id_dynamic = .{ .interface = iface, .version = version, .id = id } },
    });
    return id;
}

fn openWindow(rig: *Rig, c: *Client) !Window {
    const registry = c.newId();
    try c.send(1, comptime op("wl_display", .request, "get_registry"), &.{.{ .new_id = registry }});
    try rig.roundtrip(c);
    var w: Window = .{
        .registry = registry,
        .compositor = try bind(c, registry, "wl_compositor", 6),
        .shm = try bind(c, registry, "wl_shm", 1),
        .surface = undefined,
        .xdg_surface = undefined,
        .toplevel = undefined,
        .seat = try bind(c, registry, "wl_seat", 5),
        .pointer = undefined,
    };
    w.pointer = c.newId();
    try c.send(w.seat, comptime op("wl_seat", .request, "get_pointer"), &.{.{ .new_id = w.pointer }});
    const wm = try bind(c, registry, "xdg_wm_base", 1);
    w.surface = c.newId();
    try c.send(w.compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = w.surface }});
    const xdg_surface = c.newId();
    w.xdg_surface = xdg_surface;
    try c.send(wm, comptime op("xdg_wm_base", .request, "get_xdg_surface"), &.{ .{ .new_id = xdg_surface }, .{ .object = w.surface } });
    w.toplevel = c.newId();
    try c.send(xdg_surface, comptime op("xdg_surface", .request, "get_toplevel"), &.{.{ .new_id = w.toplevel }});
    try c.send(w.toplevel, comptime op("xdg_toplevel", .request, "set_title"), &.{.{ .string = "kept" }});
    try c.send(w.toplevel, comptime op("xdg_toplevel", .request, "set_app_id"), &.{.{ .string = "kept.app" }});
    try c.send(w.toplevel, comptime op("xdg_toplevel", .request, "set_min_size"), &.{ .{ .int = 2 }, .{ .int = 1 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    const configure = c.last(xdg_surface, comptime op("xdg_surface", .event, "configure")) orelse return error.NoConfigure;
    try c.send(xdg_surface, comptime op("xdg_surface", .request, "ack_configure"), &.{.{ .uint = std.mem.readInt(u32, configure.body[0..4], .little) }});
    return w;
}

/// A 4×2 XRGB buffer (LE words 0x0010_20xx + i → RGBA 10 20 xx+i ff).
fn makeBuffer(c: *Client, w: Window, base: u32) !u32 {
    return makeSizedBuffer(c, w, base, 4, 2);
}

fn makeSizedBuffer(c: *Client, w: Window, base: u32, comptime width: comptime_int, comptime height: comptime_int) !u32 {
    var pixels: [width * height * 4]u8 = undefined;
    for (0..width * height) |i| std.mem.writeInt(u32, pixels[i * 4 ..][0..4], 0x0010_2000 + base + @as(u32, @intCast(i)), .little);
    const fd = try shm.createMemfd("session-test", &pixels);
    defer _ = linux.close(fd);
    const pool = c.newId();
    try c.sendFd(w.shm, comptime op("wl_shm", .request, "create_pool"), &.{ .{ .new_id = pool }, .fd, .{ .int = pixels.len } }, fd);
    const buffer = c.newId();
    try c.send(pool, comptime op("wl_shm_pool", .request, "create_buffer"), &.{
        .{ .new_id = buffer }, .{ .int = 0 }, .{ .int = width }, .{ .int = height }, .{ .int = width * 4 }, .{ .uint = 1 },
    });
    try c.send(pool, comptime op("wl_shm_pool", .request, "destroy"), &.{});
    return buffer;
}

fn present(c: *Client, w: Window, base: u32) !void {
    const buffer = try makeBuffer(c, w, base);
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = buffer }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 4 }, .{ .int = 2 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
}

/// The RGBA of a pixel frame (BUFFER, or BUFFER_LZ decoded), with its rects.
fn framePixels(gpa: std.mem.Allocator, f: Received) !struct { b: stream.BufferFrame, px: []u8 } {
    switch (f.parse()) {
        .buffer => |b| return .{ .b = b, .px = try gpa.dupe(u8, b.pixels) },
        .buffer_lz => |b| {
            const px = try gpa.alloc(u8, b.raw_len);
            if ((core.lz4.decompress(b.comp, px) orelse 0) != px.len) return error.BadLz4;
            return .{ .b = .{ .conn_id = b.conn_id, .surface_id = b.surface_id, .width = b.width, .height = b.height, .n_rects = b.n_rects, .rect_bytes = b.rect_bytes, .pixels = px }, .px = px };
        },
        else => return error.NotPixels,
    }
}

fn expectWindowPixels(gpa: std.mem.Allocator, f: Received, surface: u32, base: u8) !void {
    const got = try framePixels(gpa, f);
    defer gpa.free(got.px);
    try std.testing.expectEqual(surface, got.b.surface_id);
    try std.testing.expectEqual(@as(u32, 4), got.b.width);
    try std.testing.expectEqual(@as(u32, 1), got.b.n_rects);
    try std.testing.expectEqual(stream.Rect{ .x = 0, .y = 0, .w = 4, .h = 2 }, got.b.rectAt(0));
    for (0..8) |i| try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x20, base + @as(u8, @intCast(i)), 0xff }, got.px[i * 4 ..][0..4]);
}

/// The scene replay after `from`: CONN_OPEN for `conn`, the window's
/// SURFACE (a toplevel) before its surface_event, title, app id and size
/// hints, one whole-window pixel frame with `base`'s pixels, synced last.
fn expectReplay(gpa: std.mem.Allocator, v: *const Viewer, from: usize, conn: u32, w: Window, base: u8) !void {
    const frames = v.frames.items;
    const synced = v.findEvent(from, .synced).?;
    try std.testing.expectEqual(frames.len - 1, synced); // nothing after it yet
    var open_at: ?usize = null;
    var surface_at: ?usize = null;
    var pixels_at: ?usize = null;
    var n_pixels: usize = 0;
    for (frames[from..synced], from..) |f, i| switch (f.parse()) {
        .conn_open => |id| if (id == conn) {
            open_at = i;
        },
        .surface => |s| if (s.surface_id == w.surface and surface_at == null) {
            try std.testing.expectEqual(conn, s.conn_id);
            try std.testing.expectEqual(@as(u32, 1), s.role);
            try std.testing.expectEqual(w.surface, s.root);
            try std.testing.expectEqual(@as(i32, 4), s.geom_w);
            surface_at = i;
        },
        .buffer, .buffer_lz => {
            n_pixels += 1;
            pixels_at = i;
            try expectWindowPixels(gpa, f, w.surface, base);
        },
        else => {},
    };
    try std.testing.expect(open_at.? < surface_at.?);
    try std.testing.expectEqual(@as(usize, 1), n_pixels);
    const role_at = v.findEvent(from, .surface_event).?;
    const role = v.frames.items[role_at].parse().event;
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(1)), role.args);
    const title_at = v.findEvent(from, .set_title).?;
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(4) ++ "kept".*), v.frames.items[title_at].parse().event.args);
    const app_id_at = v.findEvent(from, .set_app_id).?;
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(8) ++ "kept.app".*), v.frames.items[app_id_at].parse().event.args);
    const limits_at = v.findEvent(from, .size_limits).?;
    // (min 2×1 from openWindow; the max is what the test set since)
    const limits = v.frames.items[limits_at].parse().event.args;
    try std.testing.expectEqual(@as(usize, 24), limits.len);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(2) ++ le(1)), limits[0..16]);
    try std.testing.expect(surface_at.? < role_at and role_at < title_at and title_at < app_id_at and app_id_at < limits_at and limits_at < pixels_at.? and pixels_at.? < synced);
    // the selection (nobody's) and the lock state precede synced
    try std.testing.expect(v.findEvent(from, .selection).? < synced);
    try std.testing.expect(v.findEvent(from, .keyboard_locks_state).? < synced);
}

test "session: FEATURE session first, nothing before init, init replays the scene; a viewer that goes leaves the app connected, the next one gets the scene with the whole current image" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();

    // an app runs with no viewer at all: the compositor is the relay's
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    try present(c, w, 0x30);
    try rig.roundtrip(c);
    const conn: u32 = 1;

    // a viewer: FEATURE session, then nothing (the app keeps committing)
    const a = try rig.viewer();
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.frames.items.len > 0;
        }
    }.pred);
    const feature = a.frames.items[0].parse().feature;
    try std.testing.expectEqual(@as(u32, @intFromEnum(stream.FeatureKind.session)), feature.feature);
    try std.testing.expectEqual(@as(usize, 8), feature.bytes.len);
    try std.testing.expectEqual(rig.session.session_id, std.mem.readInt(u64, feature.bytes[0..8], .little));
    try present(c, w, 0x40);
    try rig.roundtrip(c);
    try a.call(.pointer_enter, &(le(conn) ++ le(w.surface) ++ le(0) ++ le(0))); // before init: ignored
    try rig.idle(100);
    try std.testing.expectEqual(@as(usize, 1), a.frames.items.len);
    try std.testing.expectEqual(@as(usize, 0), c.count(w.pointer, comptime op("wl_pointer", .event, "enter")));

    // init: the replay, ending in synced, with the latest image
    try a.init();
    try rig.synced(a);
    try expectReplay(gpa, a, 1, conn, w, 0x40);

    // live: a commit's pixels follow, after its surface's SURFACE if changed
    var mark = a.frames.items.len;
    try present(c, w, 0x50);
    try rig.roundtrip(c);
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.count(.buffer) + v.count(.buffer_lz) >= 2;
        }
    }.pred);
    for (a.frames.items[mark..]) |f| {
        if (f.type == .wire or f.type == .fdmsg or f.type == .presented or f.type == .srvobj) return error.RelayFrameLeaked;
    }
    // input reaches the app
    try a.call(.pointer_enter, &(le(conn) ++ le(w.surface) ++ le(256) ++ le(256)));
    const Pc = struct { c: *Client, p: u32, ev: u16 };
    try rig.until(Pc{ .c = c, .p = w.pointer, .ev = comptime op("wl_pointer", .event, "enter") }, struct {
        fn pred(x: Pc) bool {
            return x.c.count(x.p, x.ev) == 1;
        }
    }.pred);
    // close asks the app (xdg_toplevel.close), nothing more
    try a.call(.close, &(le(conn) ++ le(w.surface)));
    const Tc = struct { c: *Client, t: u32 };
    try rig.until(Tc{ .c = c, .t = w.toplevel }, struct {
        fn pred(x: Tc) bool {
            return x.c.count(x.t, comptime op("xdg_toplevel", .event, "close")) == 1;
        }
    }.pred);
    // size hints a commit changes reach the live viewer
    mark = a.frames.items.len;
    try c.send(w.toplevel, comptime op("xdg_toplevel", .request, "set_max_size"), &.{ .{ .int = 640 }, .{ .int = 480 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    const Lc = struct { v: *Viewer, from: usize };
    try rig.until(Lc{ .v = a, .from = mark }, struct {
        fn pred(x: Lc) bool {
            return x.v.findEvent(x.from, .size_limits) != null;
        }
    }.pred);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(2) ++ le(1) ++ le(640) ++ le(480)), a.frames.items[a.findEvent(mark, .size_limits).?].parse().event.args);
    // read_selection with nothing to read: selection_data status 3
    mark = a.frames.items.len;
    try a.call(.read_selection, &(le(10) ++ "text/plain".* ++ le(7) ++ le(1000)));
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.findEvent(0, .selection_data) != null;
        }
    }.pred);
    try std.testing.expectEqualSlices(u8, &(le(7) ++ le(3) ++ le(0)), a.frames.items[a.findEvent(mark, .selection_data).?].parse().event.args);

    // the viewer goes: the pointer leaves the app, which stays connected
    a.close();
    try rig.until(Pc{ .c = c, .p = w.pointer, .ev = comptime op("wl_pointer", .event, "leave") }, struct {
        fn pred(x: Pc) bool {
            return x.c.count(x.p, x.ev) == 1;
        }
    }.pred);
    try present(c, w, 0x60);
    // frame callbacks still fire (the idle clock)
    const cb = c.newId();
    try c.send(w.surface, comptime op("wl_surface", .request, "frame"), &.{.{ .new_id = cb }});
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    const Cb = struct { c: *Client, cb: u32 };
    try rig.until(Cb{ .c = c, .cb = cb }, struct {
        fn pred(x: Cb) bool {
            return x.c.count(x.cb, comptime op("wl_callback", .event, "done")) == 1;
        }
    }.pred);
    try rig.roundtrip(c);

    // the next viewer is sent the scene as it is now
    const b = try rig.viewer();
    try rig.until(b, struct {
        fn pred(v: *Viewer) bool {
            return v.frames.items.len > 0;
        }
    }.pred);
    try std.testing.expectEqual(stream.FrameType.feature, b.frames.items[0].type);
    try b.init();
    try rig.synced(b);
    try expectReplay(gpa, b, 1, conn, w, 0x60);
    try rig.roundtrip(c); // still connected
}

test "session: an app of the --lodpi socket is shown scale 1 by the relay's compositor while the others follow the viewer's dpr" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    {
        rig.session.mutex.lockUncancelable(rig.session.io);
        defer rig.session.mutex.unlock(rig.session.io);
        rig.session.comp.setScale(2, 240); // what a retina viewer's set_dpr does
    }
    const plain = try rig.connect();
    const lodpi = try rig.connectScaled(1);
    var seen: [2]i32 = undefined;
    for ([_]*Client{ plain, lodpi }, 0..) |c, i| {
        const registry = c.newId();
        try c.send(1, comptime op("wl_display", .request, "get_registry"), &.{.{ .new_id = registry }});
        try rig.roundtrip(c);
        const output = try bind(c, registry, "wl_output", 2);
        try rig.roundtrip(c);
        const ev = c.last(output, comptime op("wl_output", .event, "scale")) orelse return error.NoScale;
        seen[i] = std.mem.readInt(i32, ev.body[0..4], .little);
    }
    try std.testing.expectEqual([2]i32{ 2, 1 }, seen);
}

test "session: a new viewer takes over — the old one's link is closed, the new one gets the scene; the app never notices" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    try present(c, w, 0x30);
    try rig.roundtrip(c);

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const b = try rig.viewer();
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.eof;
        }
    }.pred);
    try b.init();
    try rig.synced(b);
    try expectReplay(gpa, b, 1, 1, w, 0x30);
    try rig.roundtrip(c);
    // the app's commits reach the new viewer
    try present(c, w, 0x70);
    try rig.roundtrip(c);
    try rig.until(b, struct {
        fn pred(v: *Viewer) bool {
            return v.count(.buffer) + v.count(.buffer_lz) >= 2;
        }
    }.pred);
}

test "session: an app that leaves goes from the viewer as CONN_CLOSE; one that comes is CONN_OPEN" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    try std.testing.expectEqual(@as(usize, 0), a.count(.conn_open));
    const c = try rig.connect();
    _ = try openWindow(&rig, c);
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.count(.surface) >= 1 and v.findEvent(0, .surface_event) != null;
        }
    }.pred);
    try std.testing.expectEqual(@as(usize, 1), a.count(.conn_open));
    c.close();
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.count(.conn_close) == 1;
        }
    }.pred);
}

const DecoWindow = struct { surface: u32, toplevel: u32, decoration: u32 };

/// A toplevel (xdg_wm_base v4: configure_bounds) that makes its decoration
/// object before its initial commit, as SDL, foot and Qt do; acked.
fn openDecoWindow(rig: *Rig, c: *Client) !DecoWindow {
    const registry = c.newId();
    try c.send(1, comptime op("wl_display", .request, "get_registry"), &.{.{ .new_id = registry }});
    try rig.roundtrip(c);
    const compositor = try bind(c, registry, "wl_compositor", 6);
    const wm = try bind(c, registry, "xdg_wm_base", 4);
    const manager = try bind(c, registry, "zxdg_decoration_manager_v1", 1);
    var w: DecoWindow = .{ .surface = c.newId(), .toplevel = undefined, .decoration = undefined };
    try c.send(compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = w.surface }});
    const xdg_surface = c.newId();
    try c.send(wm, comptime op("xdg_wm_base", .request, "get_xdg_surface"), &.{ .{ .new_id = xdg_surface }, .{ .object = w.surface } });
    w.toplevel = c.newId();
    try c.send(xdg_surface, comptime op("xdg_surface", .request, "get_toplevel"), &.{.{ .new_id = w.toplevel }});
    w.decoration = c.newId();
    try c.send(manager, comptime op("zxdg_decoration_manager_v1", .request, "get_toplevel_decoration"), &.{ .{ .new_id = w.decoration }, .{ .object = w.toplevel } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    const configure = c.last(xdg_surface, comptime op("xdg_surface", .event, "configure")) orelse return error.NoConfigure;
    try c.send(xdg_surface, comptime op("xdg_surface", .request, "ack_configure"), &.{.{ .uint = std.mem.readInt(u32, configure.body[0..4], .little) }});
    return w;
}

const deco_configure = op("zxdg_toplevel_decoration_v1", .event, "configure");
const bounds_event = op("xdg_toplevel", .event, "configure_bounds");

/// Wait until the app has had `n` decoration configures; the last one's mode.
fn decoModeAfter(rig: *Rig, c: *Client, w: DecoWindow, n: usize) !u32 {
    const Dc = struct { c: *Client, d: u32, n: usize };
    try rig.until(Dc{ .c = c, .d = w.decoration, .n = n }, struct {
        fn pred(x: Dc) bool {
            return x.c.count(x.d, deco_configure) >= x.n;
        }
    }.pred);
    return std.mem.readInt(u32, c.last(w.decoration, deco_configure).?.body[0..4], .little);
}

test "session: init carries the viewer's decorations — apps' toplevels are answered again before the replay, which carries `decorated`; set_bounds reaches the app; the next viewer's mode and bounds replace the last one's" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();

    // an app maps before any viewer: client-side (the core's default)
    const c = try rig.connect();
    const w = try openDecoWindow(&rig, c);
    try std.testing.expectEqual(@as(u32, 1), try decoModeAfter(&rig, c, w, 1));
    const conn: u32 = 1;

    // a viewer drawing frames: init's third word; the app is answered
    // server_side, and the replay says decorated
    const a = try rig.viewer();
    try a.call(.init, &(le(1) ++ le(120) ++ le(1)));
    try rig.synced(a);
    try std.testing.expectEqual(@as(u32, 2), try decoModeAfter(&rig, c, w, 2));
    const synced_at = a.findEvent(0, .synced).?;
    const deco_at = a.findEvent(0, .decoration) orelse return error.NoDecorationEvent;
    try std.testing.expect(deco_at < synced_at);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(1)), a.frames.items[deco_at].parse().event.args);
    try std.testing.expect(a.findEvent(deco_at + 1, .decoration) == null); // told once

    // set_bounds: a decorated toplevel gets the decorated area
    try a.call(.set_bounds, &(le(800) ++ le(600) ++ le(780) ++ le(560)));
    const Bc = struct { c: *Client, t: u32 };
    try rig.until(Bc{ .c = c, .t = w.toplevel }, struct {
        fn pred(x: Bc) bool {
            const e = x.c.last(x.t, bounds_event) orelse return false;
            return std.mem.readInt(i32, e.body[0..4], .little) == 780;
        }
    }.pred);
    try std.testing.expectEqual(@as(i32, 560), std.mem.readInt(i32, c.last(w.toplevel, bounds_event).?.body[4..8], .little));
    // a live change reaches the viewer: client_side asked
    var mark = a.frames.items.len;
    try c.send(w.decoration, comptime op("zxdg_toplevel_decoration_v1", .request, "set_mode"), &.{.{ .uint = 1 }});
    try std.testing.expectEqual(@as(u32, 1), try decoModeAfter(&rig, c, w, 3));
    const Lc = struct { v: *Viewer, from: usize };
    try rig.until(Lc{ .v = a, .from = mark }, struct {
        fn pred(x: Lc) bool {
            return x.v.findEvent(x.from, .decoration) != null;
        }
    }.pred);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(0)), a.frames.items[a.findEvent(mark, .decoration).?].parse().event.args);
    mark = a.frames.items.len;
    try c.send(w.decoration, comptime op("zxdg_toplevel_decoration_v1", .request, "unset_mode"), &.{});
    try std.testing.expectEqual(@as(u32, 2), try decoModeAfter(&rig, c, w, 4));
    a.close();

    // a viewer that predates decorations (init without the word): client-
    // side again, the last viewer's bounds gone (the desktop's size), and
    // nothing decorated in its replay
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(@as(u32, 1), try decoModeAfter(&rig, c, w, 5));
    try std.testing.expect(b.findEvent(0, .decoration) == null);
    try rig.until(Bc{ .c = c, .t = w.toplevel }, struct {
        fn pred(x: Bc) bool {
            const e = x.c.last(x.t, bounds_event) orelse return false;
            return std.mem.readInt(i32, e.body[0..4], .little) == core.compositor.output_width;
        }
    }.pred);
    try rig.roundtrip(c); // still connected
}

const V6Window = struct { surface: u32, xdg_surface: u32, toplevel: u32, wm: u32 };

/// A toplevel on xdg_wm_base `version`, configured and acked.
fn openToplevel(rig: *Rig, c: *Client, version: u32) !V6Window {
    const registry = c.newId();
    try c.send(1, comptime op("wl_display", .request, "get_registry"), &.{.{ .new_id = registry }});
    try rig.roundtrip(c);
    const compositor = try bind(c, registry, "wl_compositor", 6);
    var w: V6Window = .{ .surface = c.newId(), .xdg_surface = undefined, .toplevel = undefined, .wm = try bind(c, registry, "xdg_wm_base", version) };
    try c.send(compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = w.surface }});
    w.xdg_surface = c.newId();
    try c.send(w.wm, comptime op("xdg_wm_base", .request, "get_xdg_surface"), &.{ .{ .new_id = w.xdg_surface }, .{ .object = w.surface } });
    w.toplevel = c.newId();
    try c.send(w.xdg_surface, comptime op("xdg_surface", .request, "get_toplevel"), &.{.{ .new_id = w.toplevel }});
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    const configure = c.last(w.xdg_surface, comptime op("xdg_surface", .event, "configure")) orelse return error.NoConfigure;
    try c.send(w.xdg_surface, comptime op("xdg_surface", .request, "ack_configure"), &.{.{ .uint = std.mem.readInt(u32, configure.body[0..4], .little) }});
    return w;
}

const toplevel_configure = op("xdg_toplevel", .event, "configure");

/// Wait until the app has had `n` toplevel configures; the last one's states.
fn statesAfter(rig: *Rig, c: *Client, toplevel: u32, n: usize, out: []u32) ![]u32 {
    const Tc = struct { c: *Client, t: u32, n: usize };
    try rig.until(Tc{ .c = c, .t = toplevel, .n = n }, struct {
        fn pred(x: Tc) bool {
            return x.c.count(x.t, toplevel_configure) >= x.n;
        }
    }.pred);
    const body = c.last(toplevel, toplevel_configure).?.body;
    const len = std.mem.readInt(u32, body[8..12], .little) / 4;
    for (0..len) |i| out[i] = std.mem.readInt(u32, body[12 + i * 4 ..][0..4], .little);
    return out[0..len];
}

test "session: set_visible hides a window for the viewer (suspended), the next viewer's init shows it again" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openToplevel(&rig, c, 6);
    const conn: u32 = 1;
    var states: [8]u32 = undefined;

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const n = c.count(w.toplevel, toplevel_configure);
    try a.call(.set_visible, &(le(conn) ++ le(w.surface) ++ le(0)));
    try std.testing.expectEqualSlices(u32, &.{9}, try statesAfter(&rig, c, w.toplevel, n + 1, &states)); // suspended
    a.close();

    // (the viewer's going suspends every window; a hidden one already is)
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqualSlices(u32, &.{}, try statesAfter(&rig, c, w.toplevel, n + 2, &states));
    try rig.roundtrip(c);
    try std.testing.expectEqual(n + 2, c.count(w.toplevel, toplevel_configure));
}

fn leI(v: i32) [4]u8 {
    return le(@bitCast(v));
}

test "session: set_tiled (with a size, a cause) — the app's configure, EVENT configure with the cause, EVENT acked at its commit; request_resize without a cause says 0; the next viewer's replay has the acked configure and its init untiles" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openToplevel(&rig, c, 6);
    const conn: u32 = 1;
    var states: [8]u32 = undefined;

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const n = c.count(w.toplevel, toplevel_configure);
    var mark = a.frames.items.len;
    try a.call(.set_tiled, &(le(conn) ++ le(w.surface) ++ le(4 | 1) ++ leI(300) ++ leI(200) ++ le(7)));
    try std.testing.expectEqualSlices(u32, &.{ 5, 7 }, try statesAfter(&rig, c, w.toplevel, n + 1, &states)); // tiled_left, tiled_top
    const body = c.last(w.toplevel, toplevel_configure).?.body;
    try std.testing.expectEqual(@as(i32, 300), std.mem.readInt(i32, body[0..4], .little));
    const serial = std.mem.readInt(u32, c.last(w.xdg_surface, comptime op("xdg_surface", .event, "configure")).?.body[0..4], .little);
    const Ev = struct { v: *Viewer, from: usize, o: stream.EventOp };
    const pred = struct {
        fn pred(x: Ev) bool {
            return x.v.findEvent(x.from, x.o) != null;
        }
    }.pred;
    try rig.until(Ev{ .v = a, .from = mark, .o = .configure }, pred);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(serial) ++ leI(300) ++ leI(200) ++ le(5 << 4) ++ le(7)), a.frames.items[a.findEvent(mark, .configure).?].parse().event.args);
    // acked and committed: EVENT acked
    mark = a.frames.items.len;
    try c.send(w.xdg_surface, comptime op("xdg_surface", .request, "ack_configure"), &.{.{ .uint = serial }});
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.until(Ev{ .v = a, .from = mark, .o = .acked }, pred);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(serial) ++ leI(300) ++ leI(200)), a.frames.items[a.findEvent(mark, .acked).?].parse().event.args);
    // a viewer before tokens: no cause word, read as 0
    mark = a.frames.items.len;
    try a.call(.request_resize, &(le(conn) ++ le(w.surface) ++ leI(310) ++ leI(210)));
    try rig.until(Ev{ .v = a, .from = mark, .o = .configure }, pred);
    try std.testing.expectEqualSlices(u8, &le(0), a.frames.items[a.findEvent(mark, .configure).?].parse().event.args[24..28]);
    _ = try statesAfter(&rig, c, w.toplevel, n + 2, &states);
    a.close();

    // the next viewer: the acked configure in its replay, before synced; its
    // init untiles the window (a configure without the tiled states)
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    const acked_at = b.findEvent(0, .acked) orelse return error.NoAckedReplay;
    try std.testing.expect(acked_at < b.findEvent(0, .synced).?);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(w.surface) ++ le(serial) ++ leI(300) ++ leI(200)), b.frames.items[acked_at].parse().event.args);
    // (n + 3: suspended as the viewer went; n + 4: back at the init)
    try std.testing.expectEqualSlices(u32, &.{}, try statesAfter(&rig, c, w.toplevel, n + 5, &states));
}

/// A popup of `w` from a positioner: a 1×1 anchor rect at (x, y),
/// anchor and gravity bottom_right, 200×150, flip_x allowed; committed.
/// Its xdg_popup's id.
fn openPopup(rig: *Rig, c: *Client, w: V6Window, x: i32, y: i32) !u32 {
    const registry = c.newId();
    try c.send(1, comptime op("wl_display", .request, "get_registry"), &.{.{ .new_id = registry }});
    try rig.roundtrip(c);
    const compositor = try bind(c, registry, "wl_compositor", 6);
    const pos = c.newId();
    try c.send(w.wm, comptime op("xdg_wm_base", .request, "create_positioner"), &.{.{ .new_id = pos }});
    try c.send(pos, comptime op("xdg_positioner", .request, "set_size"), &.{ .{ .int = 200 }, .{ .int = 150 } });
    try c.send(pos, comptime op("xdg_positioner", .request, "set_anchor_rect"), &.{ .{ .int = x }, .{ .int = y }, .{ .int = 1 }, .{ .int = 1 } });
    try c.send(pos, comptime op("xdg_positioner", .request, "set_anchor"), &.{.{ .uint = 8 }});
    try c.send(pos, comptime op("xdg_positioner", .request, "set_gravity"), &.{.{ .uint = 8 }});
    try c.send(pos, comptime op("xdg_positioner", .request, "set_constraint_adjustment"), &.{.{ .uint = 4 }}); // flip_x
    const surface = c.newId();
    try c.send(compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = surface }});
    const xdg = c.newId();
    try c.send(w.wm, comptime op("xdg_wm_base", .request, "get_xdg_surface"), &.{ .{ .new_id = xdg }, .{ .object = surface } });
    const popup = c.newId();
    try c.send(xdg, comptime op("xdg_surface", .request, "get_popup"), &.{ .{ .new_id = popup }, .{ .object = w.xdg_surface }, .{ .object = pos } });
    try c.send(surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    return popup;
}

fn popupX(c: *Client, popup: u32) !i32 {
    const e = c.last(popup, comptime op("xdg_popup", .event, "configure")) orelse return error.NoConfigure;
    return std.mem.readInt(i32, e.body[0..4], .little);
}

test "session: set_window_position constrains the app's popups to the output (flip_x near the right edge); the next viewer's init forgets the position" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openToplevel(&rig, c, 6);
    const conn: u32 = 1;

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    // the window's geometry at x 1200 of the 1280 px output: a menu at its
    // x 50 would run off the right edge, so it flips left of the anchor
    try a.call(.set_window_position, &(le(conn) ++ le(w.surface) ++ leI(1200) ++ leI(10)));
    // (a CALL after it the app sees: the viewer's CALLs apply in order)
    var states: [8]u32 = undefined;
    const n = c.count(w.toplevel, toplevel_configure);
    try a.call(.request_resize, &(le(conn) ++ le(w.surface) ++ leI(64) ++ leI(48)));
    _ = try statesAfter(&rig, c, w.toplevel, n + 1, &states);
    try std.testing.expectEqual(@as(i32, 50 - 200), try popupX(c, try openPopup(&rig, c, w, 50, 20)));
    a.close();

    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(@as(i32, 51), try popupX(c, try openPopup(&rig, c, w, 50, 20)));
}

test "session: set_keymap — the viewer's keymap reaches the app's keyboard (init's 4th word: one follows, no round trip through the built-in); a next viewer without one puts the built-in back" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const keyboard = c.newId();
    try c.send(w.seat, comptime op("wl_seat", .request, "get_keyboard"), &.{.{ .new_id = keyboard }});
    const keymap_ev = comptime op("wl_keyboard", .event, "keymap");
    const Kc = struct { c: *Client, k: u32, n: usize };
    const keymaps = struct {
        fn pred(x: Kc) bool {
            return x.c.count(x.k, keymap_ev) >= x.n;
        }
    }.pred;
    try rig.until(Kc{ .c = c, .k = keyboard, .n = 1 }, keymaps);
    const size = struct {
        fn of(cl: *Client, k: u32) u32 {
            return std.mem.readInt(u32, cl.last(k, keymap_ev).?.body[4..8], .little); // format, (fd), size
        }
    }.of;
    const builtin: u32 = core.compositor.keymap_text.len + 1;
    try std.testing.expectEqual(builtin, size(c, keyboard));

    const text = "xkb_keymap { xkb_keycodes { <RALT> = 108; }; xkb_symbols { key <RALT> { [ ISO_Level3_Shift ] }; }; };";
    const a = try rig.viewer();
    try a.call(.init, &(le(1) ++ le(120) ++ le(0) ++ le(1)));
    try a.call(.set_keymap, &(le(text.len) ++ text.* ++ le(4) ++ le(100 | 128 << 16)));
    try rig.synced(a);
    try rig.until(Kc{ .c = c, .k = keyboard, .n = 2 }, keymaps);
    try std.testing.expectEqual(@as(u32, text.len + 1), size(c, keyboard));
    try rig.roundtrip(c);
    try std.testing.expectEqual(@as(usize, 2), c.count(keyboard, keymap_ev)); // the built-in was not sent between
    a.close();

    // a viewer with no keymap (one before set_keymap): the built-in again
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try rig.until(Kc{ .c = c, .k = keyboard, .n = 3 }, keymaps);
    try std.testing.expectEqual(builtin, size(c, keyboard));
}

test "session: touch — touch_bound when the app gets a wl_touch, the touch CALLs reach it, a viewer that goes cancels its points, the next one's replay says the app has one" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const conn: u32 = 1;

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const mark = a.frames.items.len;
    const touch = c.newId();
    try c.send(w.seat, comptime op("wl_seat", .request, "get_touch"), &.{.{ .new_id = touch }});
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.findEvent(0, .touch_bound) != null;
        }
    }.pred);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(1)), a.frames.items[a.findEvent(mark, .touch_bound).?].parse().event.args);

    try a.call(.touch_down, &(le(conn) ++ le(7) ++ le(w.surface) ++ leI(2) ++ leI(3 * 256) ++ leI(4 * 256)));
    try a.call(.touch_motion, &(le(conn) ++ le(8) ++ leI(2) ++ leI(5 * 256) ++ leI(6 * 256)));
    try a.call(.touch_frame, &le(conn));
    const down = comptime op("wl_touch", .event, "down");
    const frame = comptime op("wl_touch", .event, "frame");
    const Ctx = struct { c: *Client, id: u32, opcode: u16, n: usize };
    const seen = struct {
        fn pred(x: Ctx) bool {
            return x.c.count(x.id, x.opcode) >= x.n;
        }
    }.pred;
    try rig.until(Ctx{ .c = c, .id = touch, .opcode = frame, .n = 1 }, seen);
    const d = c.last(touch, down) orelse return error.NoDown;
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, d.body[4..8], .little)); // time
    try std.testing.expectEqual(w.surface, std.mem.readInt(u32, d.body[8..12], .little));
    try std.testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, d.body[12..16], .little));
    try std.testing.expectEqual(@as(usize, 1), c.count(touch, comptime op("wl_touch", .event, "motion")));

    // the viewer goes with the finger down: cancelled
    a.close();
    try rig.until(Ctx{ .c = c, .id = touch, .opcode = comptime op("wl_touch", .event, "cancel"), .n = 1 }, seen);

    // the next viewer learns the app has a wl_touch from the replay
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    const at = b.findEvent(0, .touch_bound).?;
    try std.testing.expect(at < b.findEvent(0, .synced).?);
    try std.testing.expectEqualSlices(u8, &(le(conn) ++ le(1)), b.frames.items[at].parse().event.args);
}

test "session: the viewer's own drag — drag_begin offers its types to the app under it, the app's receive (a real pipe) waits for drag_data, then the relay writes the bytes; accept is EVENT drag_action; the drop" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const conn: u32 = 1;
    const ddm = try bind(c, w.registry, "wl_data_device_manager", 3);
    const device = c.newId();
    try c.send(ddm, comptime op("wl_data_device_manager", .request, "get_data_device"), &.{ .{ .new_id = device }, .{ .object = w.seat } });
    try rig.roundtrip(c);

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const mark = a.frames.items.len;
    const mime = "text/plain;charset=utf-8";
    try a.call(.drag_begin, &(le(mime.len) ++ mime.* ++ le(1)));
    try a.call(.drag_motion, &(le(conn) ++ le(w.surface) ++ le(5) ++ leI(2 * 256) ++ leI(1 * 256)));
    const Ctx = struct { c: *Client, id: u32, opcode: u16, n: usize };
    const seen = struct {
        fn pred(x: Ctx) bool {
            return x.c.count(x.id, x.opcode) >= x.n;
        }
    }.pred;
    const enter = comptime op("wl_data_device", .event, "enter");
    try rig.until(Ctx{ .c = c, .id = device, .opcode = enter, .n = 1 }, seen);
    const e = c.last(device, enter).?;
    try std.testing.expectEqual(w.surface, std.mem.readInt(u32, e.body[4..8], .little));
    const offer = std.mem.readInt(u32, e.body[16..20], .little);
    try std.testing.expect(offer >= 0xff000000);
    try std.testing.expectEqual(@as(usize, 1), c.count(offer, comptime op("wl_data_offer", .event, "offer")));

    // the app reads at once, through a pipe: nothing is written yet
    var pfd: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pfd, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
    defer _ = linux.close(pfd[0]);
    try c.sendFd(offer, comptime op("wl_data_offer", .request, "receive"), &.{ .{ .string = mime }, .fd }, pfd[1]);
    _ = linux.close(pfd[1]);
    try c.send(offer, comptime op("wl_data_offer", .request, "accept"), &.{ .{ .uint = std.mem.readInt(u32, e.body[0..4], .little) }, .{ .string = mime } });
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            return v.findEvent(0, .drag_action) != null;
        }
    }.pred);
    try std.testing.expectEqualSlices(u8, &le(1), a.frames.items[a.findEvent(mark, .drag_action).?].parse().event.args);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(pfd[0], &buf, buf.len)));

    // the bytes: the relay writes them into the app's pipe and closes it
    const data = "dropped text";
    const entry = le(mime.len) ++ mime.* ++ le(data.len) ++ data.*;
    try a.call(.drag_data, &(le(entry.len) ++ entry));
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const io = rig.threaded.io();
    const deadline = Io.Clock.now(.awake, io).toMilliseconds() + timeout_ms;
    while (true) {
        if (Io.Clock.now(.awake, io).toMilliseconds() > deadline) return error.Timeout;
        const rc = linux.read(pfd[0], &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break; // EOF: every write end closed
                try got.appendSlice(gpa, buf[0..rc]);
            },
            .AGAIN, .INTR => {
                var p = [_]linux.pollfd{.{ .fd = pfd[0], .events = linux.POLL.IN, .revents = 0 }};
                _ = linux.poll(&p, 1, 50);
            },
            else => return error.ReadFailed,
        }
    }
    try std.testing.expectEqualStrings(data, got.items);

    // the drop; the action goes back to 0
    try a.call(.drag_drop, &.{});
    try rig.until(Ctx{ .c = c, .id = device, .opcode = comptime op("wl_data_device", .event, "drop"), .n = 1 }, seen);
    try rig.until(a, struct {
        fn pred(v: *Viewer) bool {
            const first = v.findEvent(0, .drag_action) orelse return false;
            return v.findEvent(first + 1, .drag_action) != null;
        }
    }.pred);
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

test "session: set_gpu_source is a bitmask — bit 0 says virtgpu; bit 1 (external buffers) offers nothing here" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(gpa);
    defer rig.stop();
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const Ctx = struct { s: *Session, want: bool };
    const Step = struct { mask: u32, want: bool };
    for ([_]Step{ .{ .mask = 2, .want = false }, .{ .mask = 3, .want = true }, .{ .mask = 0, .want = false }, .{ .mask = 1, .want = true } }) |step| {
        try a.call(.set_gpu_source, &le(step.mask));
        try rig.until(Ctx{ .s = rig.session, .want = step.want }, struct {
            fn pred(x: Ctx) bool {
                x.s.mutex.lockUncancelable(x.s.io);
                defer x.s.mutex.unlock(x.s.io);
                return x.s.comp.gpu_source == x.want;
            }
        }.pred);
        rig.session.mutex.lockUncancelable(rig.session.io);
        defer rig.session.mutex.unlock(rig.session.io);
        // this session was started without --external-buffers
        try std.testing.expect(!rig.session.comp.external_source);
        try std.testing.expect(!rig.session.comp.externalOffered());
    }
}

fn waitRelease(rig: *Rig, c: *Client, id: u32) !void {
    const Target = struct { c: *Client, id: u32 };
    try rig.until(Target{ .c = c, .id = id }, struct {
        fn ready(t: Target) bool {
            return t.c.count(t.id, comptime op("wl_buffer", .event, "release")) > 0;
        }
    }.ready);
}

// A viewer-side round trip, independent of the app thread. With no
// selection the relay answers immediately, after earlier viewer messages.
fn viewerRoundtrip(rig: *Rig, v: *Viewer) !void {
    const Check = struct { v: *Viewer, from: usize };
    try v.call(.read_selection, &(le(10) ++ "text/plain".* ++ le(7) ++ le(1000)));
    try rig.until(Check{ .v = v, .from = v.frames.items.len }, struct {
        fn done(x: Check) bool {
            return x.v.findEvent(x.from, .selection_data) != null;
        }
    }.done);
}

const external_iface = "wland_external_buffer_manager_v1";

fn makeExternal(c: *Client, manager: u32, buffer: u32, id: u32) !void {
    try c.send(manager, comptime op(external_iface, .request, "create_buffer"), &.{
        .{ .new_id = buffer }, .{ .uint = 0 }, .{ .uint = id },
        .{ .int = 4 },         .{ .int = 2 },  .{ .uint = 0x34325241 },
        .{ .uint = 0 },
    });
}

fn attachCommit(c: *Client, w: Window, buffer: u32) !void {
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = buffer }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 4 }, .{ .int = 2 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
}

/// After sendFd the relay owns the only write end. EOF means it closed
/// the lease, EAGAIN that it is still held. No data may ever arrive.
fn retain(c: *Client, manager: u32, buffer: u32) !i32 {
    var pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
    defer _ = linux.close(pipe[1]);
    errdefer _ = linux.close(pipe[0]);
    try c.sendFd(manager, comptime op(external_iface, .request, "retain"), &.{ .{ .object = buffer }, .fd }, pipe[1]);
    return pipe[0];
}

fn expectLease(fd: i32, open: bool) !void {
    var b: [1]u8 = undefined;
    if (open) {
        try std.testing.expect(linux.errno(linux.read(fd, &b, 1)) == .AGAIN);
    } else {
        try harness.waitReadable(fd);
        try std.testing.expectEqual(0, linux.read(fd, &b, 1));
    }
}

test "session external: leases survive proxy destruction, id reuse and viewer changes until the last read and front retire" {
    var rig: Rig = undefined;
    try rig.startWithExternal(std.testing.allocator, .copy, true);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const manager = try bind(c, w.registry, external_iface, 2);
    const b = c.newId();
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);

    try makeExternal(c, manager, b, 11);
    try attachCommit(c, w, b);
    try attachCommit(c, w, b);
    const old = try retain(c, manager, b);
    defer _ = linux.close(old);
    try c.send(b, comptime op("wl_buffer", .request, "destroy"), &.{});
    try c.send(manager, comptime op(external_iface, .request, "destroy"), &.{});
    try rig.roundtrip(c);
    try std.testing.expectEqual(1, rig.relay.external_leases.load(.monotonic)); // two reads, one fd

    // Reuse the wl_buffer id for unrelated content before either read
    // finishes. Neither the late ACKs nor the lease may follow the id.
    const next = try bind(c, w.registry, external_iface, 2);
    try makeExternal(c, next, b, 22);
    try attachCommit(c, w, b);
    const current = try retain(c, next, b);
    defer _ = linux.close(current);
    try rig.until(v, struct {
        fn ready(viewer: *Viewer) bool {
            return viewer.count(.commit) == 3;
        }
    }.ready);
    try v.ack(2);
    try viewerRoundtrip(&rig, v);
    try rig.roundtrip(c);
    try expectLease(old, true);
    try v.ack(1);
    try expectLease(old, false);
    try v.ack(3);
    v.close();
    try expectLease(current, true);

    const fresh = try rig.viewer();
    try fresh.init();
    try rig.synced(fresh);
    try std.testing.expectEqual(1, fresh.count(.commit));
    for (fresh.frames.items) |f| {
        if (f.type == .commit) try std.testing.expectEqual(22, (try f.parse().commit.external()).id);
    }
    try attachCommit(c, w, 0);
    try rig.roundtrip(c);
    try expectLease(current, true); // unmapped but still being read
    try fresh.ack(3);
    try expectLease(current, false);
    try waitRelease(&rig, c, b);
    try std.testing.expectEqual(1, c.count(b, comptime op("wl_buffer", .event, "release")));
    const retired = try retain(c, next, b);
    defer _ = linux.close(retired);
    try expectLease(retired, false);
    try std.testing.expectEqual(0, rig.relay.external_leases.load(.monotonic));
}

test "session external: consume unsupported or duplicate lease fds, close a live lease on client disconnect" {
    var rig: Rig = undefined;
    try rig.startWithExternal(std.testing.allocator, .procfd, true);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const manager = try bind(c, w.registry, external_iface, 2);
    const legacy = try bind(c, w.registry, external_iface, 1);
    const shm_buffer = try makeBuffer(c, w, 0x10);
    try attachCommit(c, w, shm_buffer);
    const wrong = try retain(c, manager, shm_buffer);
    defer _ = linux.close(wrong);
    try expectLease(wrong, false);

    const b = c.newId();
    try makeExternal(c, manager, b, 7);
    try attachCommit(c, w, b);
    const unsupported = try retain(c, legacy, b);
    defer _ = linux.close(unsupported);
    try expectLease(unsupported, false);
    const live = try retain(c, manager, b);
    defer _ = linux.close(live);
    const extra = try retain(c, manager, b);
    defer _ = linux.close(extra);
    try expectLease(extra, false);
    try attachCommit(c, w, b); // extends the same busy period
    try c.send(b, comptime op("wl_buffer", .request, "destroy"), &.{});
    const stale = try retain(c, manager, b);
    defer _ = linux.close(stale);
    try expectLease(stale, false);
    try c.send(manager, comptime op(external_iface, .request, "destroy"), &.{});
    try rig.roundtrip(c);

    // The Vulkan driver has destroyed its proxies, but the native surface
    // remains mapped. Even a viewer that arrives now needs the last image.
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    try std.testing.expectEqual(1, v.count(.commit));
    for (v.frames.items) |f| {
        if (f.type != .commit) continue;
        const commit = f.parse().commit;
        try std.testing.expectEqual(7, (try commit.external()).id);
        try v.ack(commit.serial);
    }
    try viewerRoundtrip(&rig, v);
    try expectLease(live, true);
    c.close();
    try expectLease(live, false);
}

test "session repaint: only a mapped toplevel's complete copy, no scene reset" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    var other = w;
    other.surface = c.newId();
    try c.send(w.compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = other.surface }});
    try present(c, w, 0x10);
    try present(c, other, 0x20);
    try rig.roundtrip(c);
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    const mark = v.frames.items.len;
    try v.call(.repaint, &(le(1) ++ le(other.surface))); // role-less
    try v.call(.repaint, &(le(2) ++ le(w.surface))); // no such conn
    try v.call(.repaint, &(le(1) ++ le(w.surface)));
    try viewerRoundtrip(&rig, v);
    try std.testing.expectEqual(1, v.count(.conn_open));
    try std.testing.expect(v.findEvent(mark, .synced) == null);
    try std.testing.expectEqual(3, v.count(.buffer) + v.count(.buffer_lz));
    try expectWindowPixels(rig.gpa, v.frames.items[mark], w.surface, 0x10);
}

test "session repaint: serialize reads, promote an overtaking partial commit, retire it once" {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const release = comptime op("wl_buffer", .event, "release");
    try present(c, w, 0x10);
    const first = c.next_id - 1;
    try rig.roundtrip(c);
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    const target = le(1) ++ le(w.surface);
    try v.call(.repaint, &target);
    try v.call(.repaint, &target);
    try viewerRoundtrip(&rig, v);
    try std.testing.expectEqual(1, v.count(.commit));
    try v.ack(1);
    // The ACK alone must flush the waiting repaint.
    try rig.until(v, struct {
        fn ready(viewer: *Viewer) bool {
            return viewer.count(.commit) >= 2;
        }
    }.ready);
    try std.testing.expectEqual(1, v.count(.handle_open));
    try std.testing.expectEqual(0, c.count(first, release));

    // The next request races a replacement. It needs full damage, and
    // the old buffer must stay busy until its repaint has been read.
    try v.call(.repaint, &target);
    try viewerRoundtrip(&rig, v);
    const second = try makeBuffer(c, w, 0x20);
    const attach = comptime op("wl_surface", .request, "attach");
    const commit = comptime op("wl_surface", .request, "commit");
    try c.send(w.surface, attach, &.{ .{ .object = second }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 2 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } });
    try c.send(w.surface, commit, &.{});
    try rig.roundtrip(c);
    try viewerRoundtrip(&rig, v);
    try std.testing.expectEqual(3, v.count(.commit));
    try std.testing.expectEqual(0, c.count(first, release));
    try v.ack(1);
    try waitRelease(&rig, c, first);
    try v.ack(2);
    try v.call(.repaint, &target); // no previous read outstanding
    try viewerRoundtrip(&rig, v);
    try std.testing.expectEqual(4, v.count(.commit));
    try std.testing.expectEqual(2, v.count(.handle_open));
    var n: usize = 0;
    for (v.frames.items) |f| if (f.type == .commit) {
        const notice = f.parse().commit;
        const expected: u32 = if (n < 2) 1 else 2;
        try std.testing.expectEqual(expected, notice.serial);
        try std.testing.expectEqual(expected, (try notice.shm()).handle_id);
        try std.testing.expectEqual(stream.Rect{ .x = 0, .y = 0, .w = 4, .h = 2 }, notice.rectAt(0));
        n += 1;
    };
    try v.call(.repaint, &target); // this viewer goes before its ACK
    try viewerRoundtrip(&rig, v);
    v.close();
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(1, b.count(.commit));
    try std.testing.expectEqual(0, c.count(second, release));
    try c.send(w.surface, attach, &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, commit, &.{});
    try rig.roundtrip(c);
    try b.call(.repaint, &target); // unmapped
    try b.ack(2);
    try b.ack(2);
    try viewerRoundtrip(&rig, b);
    try waitRelease(&rig, c, second);
    try std.testing.expectEqual(1, b.count(.commit));
    try std.testing.expectEqual(1, c.count(first, release));
    try std.testing.expectEqual(1, c.count(second, release));
}

test "session handles: undamaged replacement changes ownership, NULL unmaps, reattach restores the full image" {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const release = comptime op("wl_buffer", .event, "release");
    const attach = comptime op("wl_surface", .request, "attach");
    const commit = comptime op("wl_surface", .request, "commit");
    try present(c, w, 0x10);
    const first = c.next_id - 1;
    const second = try makeBuffer(c, w, 0x10);
    try c.send(w.surface, attach, &.{ .{ .object = second }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, commit, &.{});
    try c.send(w.surface, commit, &.{}); // no attach or damage, no third serial
    try waitRelease(&rig, c, first);
    try std.testing.expectEqual(0, c.count(second, release));
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    try std.testing.expectEqual(1, a.count(.commit));
    for (a.frames.items) |f| if (f.type == .commit) {
        const notice = f.parse().commit;
        try std.testing.expectEqual(2, notice.serial);
        try std.testing.expectEqual(2, (try notice.shm()).handle_id);
        try a.ack(notice.serial);
    };
    try c.send(w.surface, attach, &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, commit, &.{});
    try waitRelease(&rig, c, second);
    a.close();
    try c.send(w.surface, attach, &.{ .{ .object = first }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, commit, &.{});
    try rig.roundtrip(c);
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(1, b.count(.commit));
    for (b.frames.items) |f| if (f.type == .commit) {
        const notice = f.parse().commit;
        try std.testing.expectEqual(3, notice.serial);
        try std.testing.expectEqual(1, (try notice.shm()).handle_id);
        try std.testing.expectEqual(stream.Rect{ .x = 0, .y = 0, .w = 4, .h = 2 }, notice.rectAt(0));
    };
    try std.testing.expectEqual(1, c.count(first, release));
    try std.testing.expectEqual(1, c.count(second, release));
}

test "session handles: destroying a pending buffer unmaps the previous front only on commit" {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const release = comptime op("wl_buffer", .event, "release");
    try present(c, w, 0x10);
    const first = c.next_id - 1;
    const second = try makeBuffer(c, w, 0x20);
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = second }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(second, comptime op("wl_buffer", .request, "destroy"), &.{});
    try rig.roundtrip(c);

    const before = try rig.viewer();
    try before.init();
    try rig.synced(before);
    try std.testing.expectEqual(1, before.count(.commit));
    try std.testing.expectEqual(0, c.count(first, release));
    try before.ack(1);
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    before.close();

    const after = try rig.viewer();
    try after.init();
    try rig.synced(after);
    try std.testing.expectEqual(0, after.count(.commit));
    try waitRelease(&rig, c, first);
    try std.testing.expectEqual(1, c.count(first, release));
    try std.testing.expectEqual(0, c.count(second, release));
}

test "session copies: unmapping a parent or role-less surface frees only its own pixels" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const sub = try bind(c, w.registry, "wl_subcompositor", 1);
    var child = w;
    child.surface = c.newId();
    var cursor = w;
    cursor.surface = c.newId();
    for ([_]u32{ child.surface, cursor.surface }) |id| {
        try c.send(w.compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = id }});
    }
    try c.send(sub, comptime op("wl_subcompositor", .request, "get_subsurface"), &.{ .{ .new_id = c.newId() }, .{ .object = child.surface }, .{ .object = w.surface } });
    try present(c, child, 0x10);
    try present(c, w, 0x20);
    try present(c, cursor, 0x30);
    const attach = comptime op("wl_surface", .request, "attach");
    const commit = comptime op("wl_surface", .request, "commit");
    const pending = try makeBuffer(c, w, 0x40);
    try c.send(w.surface, attach, &.{ .{ .object = pending }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(pending, comptime op("wl_buffer", .request, "destroy"), &.{});
    try c.send(cursor.surface, attach, &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    try rig.roundtrip(c);
    try rig.expectShadows(3);
    try c.send(w.surface, commit, &.{});
    try c.send(cursor.surface, commit, &.{});
    try rig.roundtrip(c);
    try rig.expectShadows(1);
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    try std.testing.expectEqual(1, v.count(.buffer) + v.count(.buffer_lz));
    for (v.frames.items) |f| if (f.type == .buffer or f.type == .buffer_lz)
        try expectWindowPixels(rig.gpa, f, child.surface, 0x10);
}

test "a remapped subsurface's first commit is whole, later damage stays small" {
    try checkRemap(.procfd);
    try checkRemap(.copy);
}

fn checkRemap(backend: @import("buffers.zig").Backend) !void {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, backend);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const sub = try bind(c, w.registry, "wl_subcompositor", 1);
    const child = c.newId();
    try c.send(w.compositor, comptime op("wl_compositor", .request, "create_surface"), &.{.{ .new_id = child }});
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    var role: u32 = 0;
    for (0..3) |i| {
        if (i == 1) try c.send(role, comptime op("wl_subsurface", .request, "destroy"), &.{});
        if (i < 2) {
            role = c.newId();
            try c.send(sub, comptime op("wl_subcompositor", .request, "get_subsurface"), &.{ .{ .new_id = role }, .{ .object = child }, .{ .object = w.surface } });
        }
        // A remap still needs pixels when the old shadow is identical.
        const buffer = try makeBuffer(c, w, if (i == 2) 0x20 else 0x10);
        try c.send(child, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = buffer }, .{ .int = 0 }, .{ .int = 0 } });
        try c.send(child, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 1 } });
        try c.send(child, comptime op("wl_surface", .request, "commit"), &.{});
    }
    try rig.until(v, struct {
        fn ready(viewer: *Viewer) bool {
            return viewer.count(.commit) + viewer.count(.buffer) >= 3;
        }
    }.ready);
    try std.testing.expectEqual(3, v.count(if (backend == .copy) .buffer else .commit));
    var n: usize = 0;
    for (v.frames.items) |f| if (f.type == .commit) {
        const notice = f.parse().commit;
        try std.testing.expectEqual(child, notice.surface_id);
        try std.testing.expectEqual(@as(i32, if (notice.serial == 3) 1 else 4), notice.rectAt(0).w);
    } else if (f.type == .buffer) {
        n += 1;
        const pixels = f.parse().buffer;
        try std.testing.expectEqual(child, pixels.surface_id);
        try std.testing.expectEqual(@as(i32, if (n == 3) 1 else 4), pixels.rectAt(0).w);
    };
}

test "session kwshm fallback: an equal-area resize and xdg role recreation each need a whole copy" {
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    const fake = @import("kwshm.zig").fake;
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .{ .kwshm = 1 });
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    fake.failNext(.INVAL);
    try present(c, w, 0x10);
    try waitRelease(&rig, c, c.next_id - 1);

    // Identical bytes seen as 2×4 instead of 4×2.
    fake.failNext(.INVAL);
    const tall = try makeSizedBuffer(c, w, 0x10, 2, 4);
    for (0..2) |i| {
        if (i == 1) {
            try waitRelease(&rig, c, tall);
            try c.send(w.toplevel, comptime op("xdg_toplevel", .request, "destroy"), &.{});
            try c.send(w.xdg_surface, comptime op("xdg_surface", .request, "get_toplevel"), &.{.{ .new_id = c.newId() }});
            try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
            try rig.roundtrip(c);
            const cfg = c.last(w.xdg_surface, comptime op("xdg_surface", .event, "configure")) orelse return error.NoConfigure;
            try c.send(w.xdg_surface, comptime op("xdg_surface", .request, "ack_configure"), &.{.{ .uint = std.mem.readInt(u32, cfg.body[0..4], .little) }});
        }
        try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = tall }, .{ .int = 0 }, .{ .int = 0 } });
        try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    }
    try rig.until(v, struct {
        fn ready(viewer: *Viewer) bool {
            return viewer.count(.buffer) >= 3;
        }
    }.ready);
    var n: usize = 0;
    for (v.frames.items) |f| if (f.type == .buffer) {
        const b = f.parse().buffer;
        try std.testing.expectEqual(stream.Rect{ .x = 0, .y = 0, .w = if (n == 0) 4 else 2, .h = if (n == 0) 2 else 4 }, b.rectAt(0));
        try std.testing.expectEqual(32, b.pixels.len);
        n += 1;
    };
    try std.testing.expectEqual(3, n);
    try std.testing.expectEqual(0, fake.live());
}

test "a session copies only unexportable kwshm buffers and replays them after a shared front" {
    std.testing.log_level = .err; // the relay warns about the refused export
    defer std.testing.log_level = .warn;
    const gpa = std.testing.allocator;
    const fake = @import("kwshm.zig").fake;
    var rig: Rig = undefined;
    try rig.startWithBuffers(gpa, .{ .kwshm = 1 });
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    fake.failNext(.INVAL); // e.g. a regular file outside tmpfs
    try present(c, w, 0x20);
    const file = c.next_id - 1;
    try waitRelease(&rig, c, file);
    // (a copied buffer is released before its BUFFER reaches the session)
    try rig.roundtrip(c);
    try std.testing.expectEqual(0, fake.live());
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    try expectReplay(gpa, a, 1, 1, w, 0x20);
    try present(c, w, 0x30);
    const shared = c.next_id - 1;
    try rig.until(a, struct {
        fn ready(v: *Viewer) bool {
            return v.count(.commit) == 1;
        }
    }.ready);
    try std.testing.expectEqual(1, fake.live());
    try a.ack(1);
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = file }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 1 }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 1 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try waitRelease(&rig, c, shared);
    a.close();
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(0, b.count(.commit));
    try std.testing.expectEqual(1, b.count(.buffer) + b.count(.buffer_lz));
    for (b.frames.items) |f| if (f.type == .buffer or f.type == .buffer_lz)
        try expectWindowPixels(gpa, f, w.surface, 0x20);
    try rig.expectShadows(1);
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.roundtrip(c);
    try rig.expectShadows(0);
}

test "session handles: a viewer that never ACKs cannot pin an endless backlog" {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    try present(c, w, 0x10);
    try rig.roundtrip(c);
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    for (0..65) |_| {
        for (0..64) |_| {
            try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 1 } });
            try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
        }
        try rig.roundtrip(c);
    }
    try rig.until(a, struct {
        fn pred(viewer: *Viewer) bool {
            return viewer.eof;
        }
    }.pred);
    a.close();
    try std.testing.expectEqual(4097, a.count(.commit));
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(1, b.count(.commit));
    try rig.roundtrip(c);
}

test "session handles: retain front across ACK and detach, release replaced buffers only after reads" {
    var rig: Rig = undefined;
    try rig.startWithBuffers(std.testing.allocator, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const release = comptime op("wl_buffer", .event, "release");
    try present(c, w, 0x10);
    const first = c.next_id - 1;
    try rig.roundtrip(c);

    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    try std.testing.expectEqual(1, a.count(.handle_open));
    try std.testing.expectEqual(1, a.count(.commit));
    try std.testing.expectEqual(0, a.count(.buffer) + a.count(.buffer_lz));
    try a.ack(1);
    try a.ack(1);
    try a.ack(2); // a future serial does not end a read
    try rig.idle(50);
    try std.testing.expectEqual(0, c.count(first, release));

    try present(c, w, 0x20);
    const second = c.next_id - 1;
    try present(c, w, 0x30);
    const third = c.next_id - 1;
    try rig.roundtrip(c);
    try rig.idle(100);
    try std.testing.expectEqual(1, c.count(first, release));
    try std.testing.expectEqual(0, c.count(second, release));
    try std.testing.expectEqual(0, c.count(third, release));
    // Detaching finishes the outstanding read of the replaced buffer.
    a.close();
    try rig.idle(100);
    try std.testing.expectEqual(1, c.count(second, release));
    try std.testing.expectEqual(0, c.count(third, release));

    // Only one dirty pixel on the latest frame. Replay the whole buffer
    // from its still-live handle, even after wl_buffer.destroy.
    try c.send(w.surface, comptime op("wl_surface", .request, "damage_buffer"), &.{ .{ .int = 2 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try c.send(third, comptime op("wl_buffer", .request, "destroy"), &.{});
    try rig.roundtrip(c);
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    try std.testing.expectEqual(1, b.count(.commit));
    var found = false;
    for (b.frames.items) |f| switch (f.parse()) {
        .handle_open => |h| if (h.handle_id == 3) {
            found = true;
        },
        .commit => |commit| {
            try std.testing.expect(found);
            try std.testing.expectEqual(3, (try commit.shm()).handle_id);
            try std.testing.expectEqual(4, commit.serial);
            try std.testing.expectEqual(stream.Rect{ .x = 0, .y = 0, .w = 4, .h = 2 }, commit.rectAt(0));
            try b.ack(commit.serial);
        },
        else => {},
    };
    try c.send(w.surface, comptime op("wl_surface", .request, "attach"), &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    try c.send(w.surface, comptime op("wl_surface", .request, "commit"), &.{});
    try rig.until(b, struct {
        fn ready(v: *Viewer) bool {
            return v.count(.handle_close) == 1;
        }
    }.ready);
    try std.testing.expectEqual(0, c.count(third, release));
}

test "session: follow a high refresh display, bound the rate and reset on viewer change" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator);
    defer rig.stop();
    const a = try rig.viewer();
    try a.init();
    try rig.synced(a);
    const Ctx = struct { s: *Session, ns: u32 };
    const Sample = struct { ns: u32, want: u32 };
    for ([_]Sample{
        .{ .ns = 8_333_333, .want = 8_333_333 },
        .{ .ns = 1, .want = 4_166_667 },
        .{ .ns = 999_999_999, .want = 41_666_667 },
    }) |r| {
        try a.call(.set_refresh, &le(r.ns));
        try rig.until(Ctx{ .s = rig.session, .ns = r.want }, struct {
            fn pred(x: Ctx) bool {
                x.s.mutex.lockUncancelable(x.s.io);
                defer x.s.mutex.unlock(x.s.io);
                return x.s.period_ns == x.ns;
            }
        }.pred);
    }
    // Trailing age (including 0) marks a display tick. Suspending
    // stops viewer ticks, leaving only the idle timer.
    const Display = struct {
        fn active(s: *Session) bool {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            return s.viewer_tick_ns != null and s.period_ns == 8_333_333;
        }
        fn idle(s: *Session) bool {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            return s.comp.suspended and s.period_ns == 16_666_667 and s.viewer_tick_ns == null;
        }
    };
    try a.call(.set_refresh, &(le(8_333_333) ++ le(0)));
    try rig.until(rig.session, Display.active);
    try a.call(.set_suspended, &le(1));
    try a.call(.set_refresh, &(le(16_666_667) ++ le(1200)));
    try rig.until(rig.session, Display.idle);
    try a.call(.set_suspended, &le(0));
    try a.call(.set_refresh, &(le(8_333_333) ++ le(1200)));
    try rig.until(rig.session, Display.active);
    a.close();
    const b = try rig.viewer();
    try b.init();
    try rig.synced(b);
    rig.session.mutex.lockUncancelable(rig.session.io);
    defer rig.session.mutex.unlock(rig.session.io);
    try std.testing.expectEqual(16_666_667, rig.session.period_ns);
    try std.testing.expectEqual(null, rig.session.viewer_tick_ns);
}

test "session clock: with no visible viewer it wakes at the idle period only; a viewer that shows again or attaches gets the apps' waiting frames at once" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    try present(c, w, 0x10);
    const frame = struct {
        const Cb = struct { c: *Client, id: u32 };
        fn done(x: Cb) bool {
            return x.c.count(x.id, comptime op("wl_callback", .event, "done")) > 0;
        }
        fn ask(r: *Rig, cl: *Client, win: Window) !Cb {
            const cb = cl.newId();
            try cl.send(win.surface, comptime op("wl_surface", .request, "frame"), &.{.{ .new_id = cb }});
            try cl.send(win.surface, comptime op("wl_surface", .request, "commit"), &.{});
            try r.roundtrip(cl);
            return .{ .c = cl, .id = cb };
        }
        fn now(r: *Rig) i64 {
            return Io.Clock.now(.awake, r.threaded.io()).toMilliseconds();
        }
    };
    // Two frames in a row with no viewer: the second asked for right after
    // an idle tick, so it takes a whole idle period (266 ms).
    try rig.until(try frame.ask(&rig, c, w), frame.done);
    var t = frame.now(&rig);
    try rig.until(try frame.ask(&rig, c, w), frame.done);
    try std.testing.expect(frame.now(&rig) - t >= 200);
    // A frame asked for right after an idle tick, then a viewer: at once.
    // (The best of a few rounds: a loaded machine can hold one up, the idle
    // period would hold up every one.)
    var best: i64 = std.math.maxInt(i64);
    for (0..2) |_| {
        try rig.until(try frame.ask(&rig, c, w), frame.done);
        const cb = try frame.ask(&rig, c, w);
        t = frame.now(&rig);
        const v = try rig.viewer();
        try v.init();
        try rig.until(cb, frame.done);
        best = @min(best, frame.now(&rig) - t);
        v.close();
    }
    try std.testing.expect(best < 130);
    // The same for a viewer whose page was hidden.
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    best = std.math.maxInt(i64);
    for (0..3) |_| {
        try v.call(.set_suspended, &le(1));
        // (the second waits for an idle tick, whenever the first came)
        try rig.until(try frame.ask(&rig, c, w), frame.done);
        try rig.until(try frame.ask(&rig, c, w), frame.done);
        const cb = try frame.ask(&rig, c, w);
        t = frame.now(&rig);
        try v.call(.set_suspended, &le(0));
        try rig.until(cb, frame.done);
        best = @min(best, frame.now(&rig) - t);
    }
    try std.testing.expect(best < 130);
}

test "session clock: a surface whose replaced buffer the viewer still reads gets no frame callback until the ACK; other surfaces, and a client that doesn't wait for its callbacks, do" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.startWithBuffers(gpa, .procfd);
    defer rig.stop();
    const c = try rig.connect();
    const w = try openWindow(&rig, c);
    const other = try rig.connect();
    const ow = try openWindow(&rig, other);
    const v = try rig.viewer();
    try v.init();
    try rig.synced(v);
    const Cb = struct {
        c: *Client,
        id: u32,
        fn done(x: @This()) bool {
            return x.c.count(x.id, comptime op("wl_callback", .event, "done")) > 0;
        }
        fn ask(cl: *Client, win: Window) !@This() {
            const id = cl.newId();
            try cl.send(win.surface, comptime op("wl_surface", .request, "frame"), &.{.{ .new_id = id }});
            return .{ .c = cl, .id = id };
        }
    };
    // The viewer has read nothing yet: one image out, the callback comes.
    const one = try Cb.ask(c, w);
    try present(c, w, 0x10);
    const first = c.next_id - 1;
    try rig.until(one, Cb.done);
    // The second replaces it: both buffers are busy now.
    const two = try Cb.ask(c, w);
    try present(c, w, 0x20);
    try rig.roundtrip(c);
    // Ten ticks of another app's frames later it still has none.
    for (0..10) |_| {
        const cb = try Cb.ask(other, ow);
        try other.send(ow.surface, comptime op("wl_surface", .request, "commit"), &.{});
        try rig.until(cb, Cb.done);
    }
    try rig.roundtrip(c);
    try std.testing.expect(!two.done());
    try v.ack(1);
    try rig.until(two, Cb.done);
    try std.testing.expectEqual(1, c.count(first, comptime op("wl_buffer", .event, "release")));
    // Replaced again, unread, and two callbacks due: not held.
    const three = try Cb.ask(c, w);
    try present(c, w, 0x30);
    const four = try Cb.ask(c, w);
    try present(c, w, 0x40);
    try rig.until(three, Cb.done);
    try rig.until(four, Cb.done);
    // The viewer goes with its reads: nothing is held after it.
    const five = try Cb.ask(c, w);
    try present(c, w, 0x50);
    v.close();
    try rig.until(five, Cb.done);
}
