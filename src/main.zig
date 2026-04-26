const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const os = std.os.linux;
const ChildProcess = std.process.Child;

pub const Listener = enum {
    status,
    metadata,

    pub const Event = struct {
        listener: Listener,
        msg: []u8,
    };

    pub fn args(comptime self: @This()) []const []const u8 {
        return &switch (self) {
            .status => [_][]const u8{"status"},
            .metadata => [_][]const u8{
                "--format",
                "{{ artist }} - {{ title }}",
                "metadata",
            },
        };
    }
};

pub const State = struct {
    /// either `playing` or an empty string
    playing: bool,
    /// contains information of current track in the form of `Artist - Song`
    metadata: []const u8,

    pub fn jsonStringify(value: @This(), jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("class");
        try jws.write(if (value.playing) "playing" else "");
        try jws.objectField("text");
        try jws.write(value.metadata);
        try jws.endObject();
    }

    pub fn writeJson(self: @This(), writer: *Io.Writer) !void {
        try std.json.fmt(self, .{}).format(writer);
        try writer.writeByte('\n');
        try writer.flush();
    }
};

const base_args = [_][]const u8{ "playerctl", "--player", "spotify", "--follow" };

/// Creates and spawns a process.
pub fn createProcess(io: Io, comptime args: []const []const u8) !ChildProcess {
    return try std.process.spawn(io, .{ .argv = base_args ++ args, .stdout = .pipe, .stderr = .ignore, .stdin = .ignore });
}

const EventQueue = Io.Queue(Listener.Event);

/// Wrapper for `std.debug.print` for cleaner iteration when `error{Canceled}` needs to be returned.
fn takeLineFeed(reader: *Io.Reader) error{Canceled}!?[]u8 {
    return reader.takeDelimiter('\n') catch |err| {
        std.debug.print("takeDelimeter failed: {}\n", .{err});
        return null;
    };
}

fn listenToProcess(io: Io, listener: Listener, stdout: Io.File, queue: *EventQueue) error{Canceled}!void {
    var buf: [256]u8 = undefined;
    var reader = stdout.reader(io, &buf);
    while (try takeLineFeed(&reader.interface)) |msg| {
        queue.putOne(io, .{ .listener = listener, .msg = msg }) catch return;
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var process_status = createProcess(io, Listener.status.args()) catch |err|
        return std.debug.print("failed to spawn {s}: {}\n", .{ std.enums.tagName(Listener, Listener.status).?, err });
    defer process_status.kill(io);

    var process_metadata = createProcess(io, Listener.metadata.args()) catch |err|
        return std.debug.print("failed to spawn {s}: {}\n", .{ std.enums.tagName(Listener, .metadata).?, err });
    defer process_metadata.kill(io);

    var queue_buf: [4]Listener.Event = undefined;
    var queue: Io.Queue(Listener.Event) = .init(&queue_buf);

    var group: Io.Group = .init;
    defer group.cancel(io);

    try group.concurrent(io, listenToProcess, .{ io, Listener.status, process_status.stdout.?, &queue });
    try group.concurrent(io, listenToProcess, .{ io, Listener.metadata, process_metadata.stdout.?, &queue });

    var stdout_buffer: [256]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var state = State{
        .playing = false,
        .metadata = "",
    };

    while (queue.getOne(io)) |ev| {
        switch (ev.listener) {
            .status => state.playing = std.mem.eql(u8, "Playing", ev.msg),
            .metadata => state.metadata = ev.msg,
        }
        try state.writeJson(stdout);
    } else |_| {}
}
