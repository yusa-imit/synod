//! synod.tcp.link — The connection over which one other node is sent to (ADR-011).
//!
//! `send` puts the frame of a message behind the others that wait, and returns. A task of its own,
//! `run`, takes all that has gathered and writes it in one go. So a node that is slow or gone costs
//! the sender nothing, and holds up no message to another one. What does not fit is dropped, which
//! Raft is made for.
//!
//! While there is no connection only the newest message is kept. The older ones are of no use by
//! the time there is one.
//!
//! The task makes the connection again whenever it ends, after a pause that grows as long as it
//! does not last. TCP alone can take a quarter of an hour to notice that the other machine is gone,
//! so the task sends a ping now and then and wants an answer (`Guard`).
//!
//! Allocation: `init` only, both buffers.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const address_module = @import("address.zig");
const hello_module = @import("hello.zig");
const socket = @import("socket.zig");
const types = @import("../types.zig");
const wire = @import("../wire.zig");

const Address = address_module.Address;
const Guard = socket.Guard;
const Message = types.Message;
const NodeId = types.NodeId;

/// Zero, the length of no frame. The other side answers it with one byte.
pub const ping = [4]u8{ 0, 0, 0, 0 };

/// What is known of the connection to a node.
pub const Status = struct {
    connected: bool = false,
    /// Connections made so far.
    connections: u64 = 0,
    /// Messages written to a connection. Whether they arrived is not known here.
    sent: u64 = 0,
    /// Messages dropped because there was no connection, or no room behind a slow one.
    dropped: u64 = 0,
    /// What the other side said the last time it did not want the connection.
    refused: ?hello_module.Answer = null,
};

/// What every link of a node has in common.
pub const Settings = struct {
    cluster: u64,
    self: NodeId,
    connect_ms: u32,
    retry_ms_min: u32,
    retry_ms_max: u32,
    ping_ms: u32,
    silence_ms: u32,
};

pub const Link = struct {
    settings: *const Settings,
    guard: Guard,
    /// Whether there is a task. Of whoever starts and stops the tasks.
    started: bool,
    /// Of everything below, except what is said to belong to the task.
    mutex: Io.Mutex,
    /// Something to send, another peer, or no more reason to wait before the next try.
    changed: Io.Condition,
    /// The other node, or `.none` while this link is not in use.
    node: NodeId,
    /// Changes with `node` and with its address, so that the task drops what it has.
    version: u64,
    address: Address,
    host: [Address.host_bytes_max]u8,
    /// Set by whoever knows that the other node is there: try now.
    awake: bool,
    status: Status,
    /// Frames that wait for the task.
    waiting: []u8,
    waiting_len: usize,
    waiting_count: u32,
    /// The task's own: the frames that it is writing, and room for a ping behind them.
    writing: []u8,

    /// What the task connects to, and goes on with until `version` has changed.
    const Target = struct { node: NodeId, version: u64, address: Address };

    pub fn init(
        link: *Link,
        gpa: Allocator,
        settings: *const Settings,
        bytes_max: usize,
    ) Allocator.Error!void {
        assert(bytes_max > wire.header_size);
        const waiting = try gpa.alloc(u8, bytes_max + ping.len);
        errdefer gpa.free(waiting);
        const writing = try gpa.alloc(u8, bytes_max + ping.len);
        link.* = .{
            .settings = settings,
            .guard = .{},
            .started = false,
            .mutex = .init,
            .changed = .init,
            .node = .none,
            .version = 0,
            .address = undefined,
            .host = undefined,
            .awake = false,
            .status = .{},
            .waiting = waiting,
            .waiting_len = 0,
            .waiting_count = 0,
            .writing = writing,
        };
    }

    pub fn deinit(link: *Link, gpa: Allocator) void {
        assert(link.guard.stream == null);
        gpa.free(link.waiting);
        gpa.free(link.writing);
        link.* = undefined;
    }

    /// From here on this link is for `node` at `address`, or for nobody if `node` is `.none`.
    pub fn assign(link: *Link, io: Io, node: NodeId, address: ?Address) void {
        assert((node == .none) == (address == null));
        {
            link.mutex.lockUncancelable(io);
            defer link.mutex.unlock(io);
            if (node != link.node) link.status = .{};
            link.status.connected = false;
            // Read without the mutex by whoever looks for the link of a node.
            @atomicStore(NodeId, &link.node, node, .monotonic);
            link.version += 1;
            link.waiting_len = 0;
            link.waiting_count = 0;
            link.awake = true;
            if (address) |given| {
                link.address = given;
                switch (link.address) {
                    .ip => {},
                    .name => |*name| {
                        const bytes = name.host.bytes;
                        @memcpy(link.host[0..bytes.len], bytes);
                        name.host.bytes = link.host[0..bytes.len];
                    },
                }
            }
            link.changed.signal(io);
        }
        link.guard.shut(io);
    }

    /// The other node has just been heard of, so a try will do now.
    pub fn wake(link: *Link, io: Io) void {
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        link.awake = true;
        link.changed.signal(io);
    }

    /// Never waits for the network. Drops the message if this link is for another node by now.
    pub fn send(link: *Link, io: Io, message: *const Message) void {
        const size = wire.frame_size(message);
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        const room = link.waiting.len - ping.len;
        assert(size <= room);
        if (link.node != message.header().to) return;
        if (!link.status.connected) {
            link.status.dropped += link.waiting_count;
            link.waiting_len = 0;
            link.waiting_count = 0;
        }
        if (size > room - link.waiting_len) {
            link.status.dropped += 1;
            return;
        }
        _ = wire.encode(message, link.waiting[link.waiting_len..]);
        link.waiting_len += size;
        link.waiting_count += 1;
        assert(link.waiting_len <= room);
        // The task looks at `waiting_len` before it sleeps.
        if (link.waiting_count == 1) link.changed.signal(io);
    }

    /// The task. It ends only when it is cancelled.
    pub fn run(link: *Link, io: Io) Io.Cancelable!void {
        const settings = link.settings;
        var pause_ms = settings.retry_ms_min;
        var host: [Address.host_bytes_max]u8 = undefined;
        while (true) {
            const target = try link.target_wait(io, &host);
            const start_ms = socket.now_ms(io);
            link.serve(io, &target) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionLost => {},
            };
            const lasted_ms = socket.now_ms(io) - start_ms;
            const good = lasted_ms > settings.connect_ms + settings.retry_ms_max;
            if (good) pause_ms = settings.retry_ms_min;
            if (try link.pause(io, target.version, pause_ms)) {
                pause_ms = @min(pause_ms * 2, settings.retry_ms_max);
            } else {
                pause_ms = settings.retry_ms_min;
            }
        }
    }

    /// Waits until this link is for some node.
    fn target_wait(link: *Link, io: Io, host: *[Address.host_bytes_max]u8) Io.Cancelable!Target {
        try link.mutex.lock(io);
        defer link.mutex.unlock(io);
        while (link.node == .none) try link.changed.wait(io, &link.mutex);
        link.awake = false;
        return .{
            .node = link.node,
            .version = link.version,
            .address = link.address_copy(host),
        };
    }

    /// The address of `node`, or null if this link is for another one by now.
    pub fn address_of(
        link: *Link,
        io: Io,
        node: NodeId,
        host: *[Address.host_bytes_max]u8,
    ) ?Address {
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        return if (link.node == node) link.address_copy(host) else null;
    }

    /// What is known of the connection to `node`, or null if this link is for another one by now.
    pub fn status_of(link: *Link, io: Io, node: NodeId) ?Status {
        assert(node != .none);
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        return if (link.node == node) link.status else null;
    }

    /// The name of its host is copied into `host`. Precondition: `mutex` held.
    fn address_copy(link: *const Link, host: *[Address.host_bytes_max]u8) Address {
        var address = link.address;
        switch (address) {
            .ip => {},
            .name => |*name| {
                const len = name.host.bytes.len;
                @memcpy(host[0..len], name.host.bytes);
                name.host.bytes = host[0..len];
            },
        }
        return address;
    }

    /// Waits before the next try: `retry_ms_min` in any case, so that two nodes that cannot go on
    /// with each other are not busy with it, and up to `pause_ms`. False if there was a reason to
    /// stop waiting.
    fn pause(link: *Link, io: Io, version: u64, pause_ms: u32) Io.Cancelable!bool {
        const start_ms = socket.now_ms(io);
        try link.mutex.lock(io);
        defer link.mutex.unlock(io);
        while (link.version == version) {
            const wait_ms = if (link.awake) link.settings.retry_ms_min else pause_ms;
            const until = socket.deadline_of(start_ms + wait_ms);
            link.changed.waitTimeout(io, &link.mutex, until) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return !link.awake,
            };
        }
        return false;
    }

    /// One connection, from the beginning to the end.
    fn serve(link: *Link, io: Io, target: *const Target) socket.Error!void {
        const settings = link.settings;
        const stream = try target.address.dial(io, settings.connect_ms);
        defer stream.close(io);
        link.guard.arm(io, stream, socket.now_ms(io) + settings.silence_ms);
        defer link.guard.disarm(io);
        socket.set_nodelay(stream);

        const hello = hello_module.encode(&.{
            .cluster = settings.cluster,
            .from = settings.self,
            .to = target.node,
            .kind = .messages,
        });
        try socket.write_all(io, stream, &hello, &link.guard, settings.silence_ms);
        var answer: [1]u8 = undefined;
        try socket.read_all(io, stream, &answer);
        if (!link.answered(io, target.version, answer[0])) return;
        defer link.disconnected(io, target.version);
        try link.write_loop(io, stream, target.version);
    }

    /// Notes what the other side said to the hello. True if this link goes on with the connection.
    fn answered(link: *Link, io: Io, version: u64, byte: u8) bool {
        const answer = std.enums.fromInt(hello_module.Answer, byte) orelse .version;
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        if (link.version != version) return false;
        if (answer != .accepted) {
            link.status.refused = answer;
            return false;
        }
        link.status.refused = null;
        link.status.connected = true;
        link.status.connections += 1;
        return true;
    }

    fn disconnected(link: *Link, io: Io, version: u64) void {
        link.mutex.lockUncancelable(io);
        defer link.mutex.unlock(io);
        if (link.version != version) return;
        assert(link.status.connected);
        link.status.connected = false;
    }

    fn write_loop(link: *Link, io: Io, stream: net.Stream, version: u64) socket.Error!void {
        const settings = link.settings;
        var ping_next_ms = socket.now_ms(io) + settings.ping_ms;
        var pinged = false;
        link.guard.extend(io, ping_next_ms + settings.silence_ms);
        while (true) {
            const taken = try link.frames_wait(io, version, ping_next_ms) orelse return;
            var len = taken;
            const time_ms = socket.now_ms(io);
            if (pinged) {
                var answers: [16]u8 = undefined;
                if (try socket.read_ready(io, stream, &answers)) |_| {
                    pinged = false;
                    link.guard.extend(io, time_ms + settings.ping_ms + settings.silence_ms);
                }
            }
            if (time_ms >= ping_next_ms) {
                ping_next_ms = time_ms + settings.ping_ms;
                if (!pinged) {
                    @memcpy(link.writing[len..][0..ping.len], &ping);
                    len += ping.len;
                    pinged = true;
                }
            }
            const bytes = link.writing[0..len];
            try socket.write_all(io, stream, bytes, &link.guard, settings.silence_ms);
        }
    }

    /// Waits for frames, but not after `until_ms`, and takes all there are into `writing`. Returns
    /// their length, or null if this link is for another node or address by now.
    fn frames_wait(link: *Link, io: Io, version: u64, until_ms: u64) Io.Cancelable!?usize {
        const until = socket.deadline_of(until_ms);
        try link.mutex.lock(io);
        defer link.mutex.unlock(io);
        while (link.waiting_len == 0 and link.version == version) {
            link.changed.waitTimeout(io, &link.mutex, until) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => break,
            };
        }
        if (link.version != version) return null;
        const len = link.waiting_len;
        std.mem.swap([]u8, &link.waiting, &link.writing);
        link.status.sent += link.waiting_count;
        link.waiting_len = 0;
        link.waiting_count = 0;
        return len;
    }
};
