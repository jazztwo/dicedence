pub fn copyToClipboard(
    gpa: std.mem.Allocator,
    io: std.Io,
    p_environ_map: *const std.process.Environ.Map,
    p_str: []const u8,
) !void {
    var conn: wc.Connection = try .connect(gpa, io, p_environ_map);
    defer conn.deinit();

    const session = &conn.session;
    const display: wl.Display = .{ .id = .display };
    const registry = try display.getRegistry(session);

    var global_objects: GlobalObjects = .{};

    try conn.setListener(display, {}, onDisplayEvent);
    try conn.setListener(registry, &global_objects, onRegistryEvent);
    try conn.roundtrip();

    defer global_objects.compositor.release(session) catch {};
    defer global_objects.data_device_manager.release(session) catch {};
    defer global_objects.seat.release(session) catch {};
    defer global_objects.shm.release(session) catch {};
    defer global_objects.wm_base.destroy(session) catch {};

    if (global_objects.compositor.id == .null or
        global_objects.data_device_manager.id == .null or
        global_objects.shm.id == .null or
        global_objects.wm_base.id == .null or
        global_objects.seat.id == .null)
    {
        return error.MissingGlobal;
    }

    try conn.setListener(global_objects.wm_base, {}, onWmBaseEvent);

    const seat = &global_objects.seat;
    var keyboard: wl.Keyboard = .{ .id = .null };

    try conn.setListener(seat.*, &keyboard, onSeatEvent);
    try conn.roundtrip();

    if (keyboard.id == .null) {
        return error.NoKeyboard;
    }
    defer keyboard.release(session) catch {};

    var running = true;
    var serial: ?u32 = null;
    try conn.setListener(keyboard, &serial, onKeyboardEvent);

    const ddm = &global_objects.data_device_manager;
    const data_device = try ddm.getDataDevice(session, seat.*);
    defer data_device.release(session) catch {};

    const compositor = &global_objects.compositor;
    {
        const surface = try compositor.createSurface(session);
        defer surface.destroy(session) catch {};

        const xdg_surface = try global_objects.wm_base.getXdgSurface(session, surface);
        defer xdg_surface.destroy(session) catch {};

        var configured = false;
        try conn.setListener(xdg_surface, &configured, onXdgSurfaceEvent);

        const toplevel = try xdg_surface.getToplevel(session);
        defer toplevel.destroy(session) catch {};
        try conn.setListener(toplevel, &running, onToplevelEvent);

        try surface.commit(session);

        while (!configured) {
            _ = try conn.dispatch();
        }

        var memfd: std.os.linux.fd_t = undefined;

        const wl_buffer = block: {
            memfd = try std.posix.memfd_create("pixel", std.os.linux.MFD.CLOEXEC);
            if (0 != std.os.linux.ftruncate(memfd, 4)) {
                return error.Foos;
            }

            const wl_pool = try global_objects.shm.createPool(session, memfd, 4);
            defer wl_pool.destroy(session) catch {};

            const wl_buffer = try wl_pool.createBuffer(session, 0, 1, 1, 4, .argb8888);
            break :block wl_buffer;
        };
        defer wl_buffer.destroy(session) catch {};
        defer _ = std.os.linux.close(memfd);

        try surface.attach(session, wl_buffer, 0, 0);
        try surface.commit(session);

        while (running and serial == null) {
            _ = try conn.dispatch();
        }
    }

    if (serial == null) {
        return error.NullSerial;
    }

    const data_source = try ddm.createDataSource(session);
    defer data_source.destroy(session) catch {};
    try data_source.offer(session, "text/plain;charset=utf-8");
    try data_source.offer(session, "text/plain");
    try data_source.offer(session, "UTF8_STRING");
    try data_source.offer(session, "TEXT");
    try data_source.offer(session, "STRING");
    try data_device.setSelection(session, data_source, serial.?);

    var data_source_buffer: [256]u8 = undefined;
    var data_source_context: DataSourceContext = .{
        .io = io,
        .buffer = &data_source_buffer,
        .running = &running,
        .text_to_copy = p_str,
    };
    try conn.setListener(data_source, &data_source_context, onDataSourceEvent);
    try conn.roundtrip();

    try fork();

    while (running) {
        _ = try conn.dispatch();
    }
}

fn fork() !void {
    const pid: std.os.linux.pid_t = @intCast(@as(isize, @bitCast(std.os.linux.fork())));
    if (pid < 0) {
        return error.Fork;
    }
    if (pid > 0) {
        std.os.linux.exit(0);
    }

    _ = std.os.linux.setsid();
    _ = std.os.linux.chdir("/");

    const dev_null: std.os.linux.fd_t = @intCast(@as(isize, @bitCast(std.os.linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0))));
    if (dev_null >= 0) {
        _ = std.os.linux.dup2(dev_null, 0);
        _ = std.os.linux.dup2(dev_null, 1);
        _ = std.os.linux.dup2(dev_null, 2);
        if (dev_null > 2) {
            _ = std.os.linux.close(dev_null);
        }
    }
}

fn onToplevelEvent(p_running: *bool, _: *wc.Connection, _: xdg.Toplevel, p_event: xdg.Toplevel.Event) void {
    switch (p_event) {
        .close => p_running.* = false,
        else => {},
    }
}

fn onXdgSurfaceEvent(p_configured: *bool, p_conn: *wc.Connection, p_surface: xdg.Surface, p_event: xdg.Surface.Event) !void {
    switch (p_event) {
        .configure => |conf| {
            try p_surface.ackConfigure(&p_conn.session, conf.serial);
            p_configured.* = true;
        },
    }
}

fn onSeatEvent(p_keyboard: *wl.Keyboard, p_conn: *wc.Connection, p_seat: wl.Seat, p_event: wl.Seat.Event) !void {
    switch (p_event) {
        .capabilities => |caps| {
            if (caps.capabilities.keyboard) {
                p_keyboard.* = try p_seat.getKeyboard(&p_conn.session);
            }
        },
        .name => {},
    }
}

const DataSourceContext = struct {
    io: std.Io,
    buffer: []u8,
    text_to_copy: []const u8,
    running: *bool,
};

fn onDataSourceEvent(p_ctx: *DataSourceContext, _: *wc.Connection, _: wl.DataSource, p_event: wl.DataSource.Event) !void {
    switch (p_event) {
        .send => |send| {
            const file: std.Io.File = .{ .handle = send.fd, .flags = .{ .nonblocking = false } };
            defer file.close(p_ctx.io);

            var file_writer = file.writer(p_ctx.io, p_ctx.buffer);
            const w = &file_writer.interface;

            if (eql(send.mime_type, "text/plain") or
                eql(send.mime_type, "text/plain;charset=utf-8") or
                eql(send.mime_type, "UTF8_STRING") or
                eql(send.mime_type, "TEXT") or
                eql(send.mime_type, "STRING"))
            {
                try w.writeAll(p_ctx.text_to_copy);
                try w.flush();
            }

            //const rc = std.os.linux.fcntl(send.fd, std.os.linux.F.GETPIPE_SZ, 0);
            //if (std.os.linux.errno(rc) == .SUCCESS) {
            //    std.debug.print("pipe capacity: {d} bytes\n", .{rc});
            //}
        },
        .cancelled => p_ctx.running.* = false,
        else => {},
    }
}

fn onKeyboardEvent(p_serial: *?u32, _: *wc.Connection, _: wl.Keyboard, p_event: wl.Keyboard.Event) void {
    switch (p_event) {
        .enter => |data| p_serial.* = data.serial,
        .keymap => |keymap| _ = std.os.linux.close(keymap.fd),
        else => {},
    }
}

fn onWmBaseEvent(_: void, p_conn: *wc.Connection, p_wmbase: xdg.WmBase, p_event: xdg.WmBase.Event) !void {
    switch (p_event) {
        .ping => |ping| {
            try p_wmbase.pong(&p_conn.session, ping.serial);
        },
    }
}

const GlobalObjects = struct {
    compositor: wl.Compositor = .{ .id = .null },
    data_device_manager: wl.DataDeviceManager = .{ .id = .null },
    seat: wl.Seat = .{ .id = .null },
    shm: wl.Shm = .{ .id = .null },
    wm_base: xdg.WmBase = .{ .id = .null },
};

fn onRegistryEvent(p_ctx: *GlobalObjects, p_conn: *wc.Connection, p_registry: wl.Registry, event: wl.Registry.Event) !void {
    const sess = &p_conn.session;

    switch (event) {
        .global => |g| {
            if (eql(wl.Compositor.interface.name, g.interface)) {
                p_ctx.compositor = try p_registry.bind(sess, g.name, wl.Compositor, g.version);
            } else if (eql(xdg.WmBase.interface.name, g.interface)) {
                p_ctx.wm_base = try p_registry.bind(sess, g.name, xdg.WmBase, g.version);
            } else if (eql(wl.Shm.interface.name, g.interface)) {
                p_ctx.shm = try p_registry.bind(sess, g.name, wl.Shm, g.version);
            } else if (eql(wl.DataDeviceManager.interface.name, g.interface)) {
                p_ctx.data_device_manager = try p_registry.bind(sess, g.name, wl.DataDeviceManager, g.version);
            } else if (eql(wl.Seat.interface.name, g.interface)) {
                p_ctx.seat = try p_registry.bind(sess, g.name, wl.Seat, g.version);
            }
        },
        .global_remove => {},
    }
}

fn onDisplayEvent(_: void, p_conn: *wc.Connection, p_display: wl.Display, p_event: wl.Display.Event) void {
    _ = &p_conn;
    _ = &p_display;

    switch (p_event) {
        .@"error" => |err| {
            std.log.err("{d} {s} {}", .{ err.code, err.message, err.object_id });
        },
        else => {},
    }
}

const std = @import("std");
const wc = @import("wayland-client");
const wl = @import("wayland-protocols").wl;
const xdg = @import("wayland-protocols").xdg;

inline fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
