//! synod.tcp — A `Transport` that sends messages to other machines over TCP (ADR-011).
//!
//!     var transport: synod.tcp.Transport = undefined;
//!     try transport.init(io, gpa, &options);
//!     try transport.peer_set(node, try .parse("10.0.0.2:7100"));
//!     try transport.start(&server, receiver); // Listens already.
//!     const for_the_driver = synod.interfaces.Transport.init(&transport);
//!
//! Each node makes a connection to every other one and sends over that; it receives over those that
//! the others make. So a connection has one direction, and nobody has to agree who makes it.
//!
//! A snapshot is a file, and goes over a connection that is made for it (`file_send`).
//!
//! `send` never waits. A task for each other node writes, one for each connection reads, one takes
//! new connections, and one ends those whose other side has fallen silent.
//!
//! Nothing here is secret or proven: whoever can connect to the port of a node can speak for any
//! other one. The port belongs on a network that only the nodes are in.
//!
//! Allocation: `init` only, and what `std.Io` needs to start a task.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const file_module = @import("tcp/file.zig");
const hello_module = @import("tcp/hello.zig");
const inbound_module = @import("tcp/inbound.zig");
const interfaces = @import("interfaces.zig");
const link_module = @import("tcp/link.zig");
const socket = @import("tcp/socket.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");

const Inbound = inbound_module.Inbound;
const Link = link_module.Link;
const Message = types.Message;
const NodeId = types.NodeId;

pub const Address = @import("tcp/address.zig").Address;
pub const Answer = @import("tcp/hello.zig").Answer;
pub const PeerStatus = link_module.Status;
pub const Receiver = inbound_module.Receiver;

pub const Options = struct {
    /// The same for all nodes of a cluster, and another for every other cluster: drawn once when it
    /// is made. A node takes no message from another cluster.
    cluster: u64,
    /// This node. The number of a node that is gone is not used again.
    self: NodeId,
    /// `raft.Config.message_limits`, the same on all nodes.
    limits: Message.Limits,
    /// Most other nodes at the same time.
    peers_max: u32,
    /// What may wait for a node that is slow, in bytes. At least one message always may.
    waiting_bytes_max: u32 = 4 * 1024 * 1024,
    connect_ms: u32 = 2_000,
    /// The pause before a connection is tried again grows from the one to the other.
    retry_ms_min: u32 = 50,
    retry_ms_max: u32 = 1_000,
    ping_ms: u32 = 1_000,
    /// A connection ends when nothing has come from the other side for so long.
    silence_ms: u32 = 5_000,
};

pub const Transport = struct {
    io: Io,
    link_settings: link_module.Settings,
    inbound_settings: inbound_module.Settings,
    links: []Link,
    /// Who may add or remove a peer, start or stop. Taken before the mutex of a link.
    mutex: Io.Mutex,
    running: bool,
    tasks: Io.Group,
    server: *net.Server,
    receiver: Receiver,
    /// Three for each other node, for its new connection may come before the old one has ended, and
    /// it may send a file, and some for whoever else tries the port.
    inbounds: []Inbound,
    inbound_mutex: Io.Mutex,
    /// A connection has ended.
    inbound_free: Io.Condition,
    /// Of the connection that a file goes over.
    file_guard: socket.Guard,

    const strangers_max: u32 = 4;

    /// `transport` must stay where it is until `deinit`.
    pub fn init(
        transport: *Transport,
        io: Io,
        gpa: Allocator,
        options: *const Options,
    ) Allocator.Error!void {
        options_assert(options);
        const frame_bytes: usize = @intCast(wire.frame_bytes_max(options.limits));
        const waiting_bytes = @max(options.waiting_bytes_max, frame_bytes);
        const buffer_bytes = @max(64 * 1024, frame_bytes + link_module.ping.len);

        const links = try gpa.alloc(Link, options.peers_max);
        errdefer gpa.free(links);
        const inbounds = try gpa.alloc(Inbound, options.peers_max * 3 + strangers_max);
        errdefer gpa.free(inbounds);
        transport.* = .{
            .io = io,
            .link_settings = .{
                .cluster = options.cluster,
                .self = options.self,
                .connect_ms = options.connect_ms,
                .retry_ms_min = options.retry_ms_min,
                .retry_ms_max = options.retry_ms_max,
                .ping_ms = options.ping_ms,
                .silence_ms = options.silence_ms,
            },
            .inbound_settings = .{
                .cluster = options.cluster,
                .self = options.self,
                .limits = options.limits,
                .silence_ms = options.silence_ms + options.ping_ms,
            },
            .links = links,
            .mutex = .init,
            .running = false,
            .tasks = .init,
            .server = undefined,
            .receiver = undefined,
            .inbounds = inbounds,
            .inbound_mutex = .init,
            .inbound_free = .init,
            .file_guard = .{},
        };
        var links_done: usize = 0;
        errdefer for (links[0..links_done]) |*link| link.deinit(gpa);
        for (links) |*link| {
            try link.init(gpa, &transport.link_settings, waiting_bytes);
            links_done += 1;
        }
        var inbounds_done: usize = 0;
        errdefer for (inbounds[0..inbounds_done]) |*inbound| inbound.deinit(gpa);
        for (inbounds) |*inbound| {
            try inbound.init(gpa, options.limits, buffer_bytes);
            inbounds_done += 1;
        }
    }

    fn options_assert(options: *const Options) void {
        assert(options.self != .none);
        assert(options.peers_max > 0);
        assert(options.connect_ms > 0);
        assert(options.retry_ms_min > 0);
        assert(options.retry_ms_min <= options.retry_ms_max);
        assert(options.ping_ms > 0);
        assert(options.ping_ms < options.silence_ms);
        assert(options.limits.entries_max > 0);
    }

    /// Precondition: not running, and nobody in a call of it.
    pub fn deinit(transport: *Transport, gpa: Allocator) void {
        assert(!transport.running);
        for (transport.inbounds) |*inbound| inbound.deinit(gpa);
        gpa.free(transport.inbounds);
        for (transport.links) |*link| link.deinit(gpa);
        gpa.free(transport.links);
        transport.* = undefined;
    }

    /// Takes connections on `server`, which listens already and stays the caller's, and makes those
    /// to the peers. `receiver` may be called before this returns. Do not listen with the
    /// `reuse_address` of std.Io: it lets a second server share the port in silence.
    pub fn start(
        transport: *Transport,
        server: *net.Server,
        receiver: Receiver,
    ) Io.ConcurrentError!void {
        const io = transport.io;
        transport.mutex.lockUncancelable(io);
        defer transport.mutex.unlock(io);
        assert(!transport.running);
        transport.server = server;
        transport.receiver = receiver;
        errdefer transport.tasks_end();
        try transport.tasks.concurrent(io, accept_run, .{transport});
        try transport.tasks.concurrent(io, watch_run, .{transport});
        for (transport.links) |*link| {
            if (link.node != .none) try transport.link_start(link);
        }
        transport.running = true;
    }

    /// Ends all connections and tasks. No call of the receiver is under way afterwards, so this
    /// must not be called from there. It may be started again.
    pub fn stop(transport: *Transport) void {
        const io = transport.io;
        {
            transport.mutex.lockUncancelable(io);
            defer transport.mutex.unlock(io);
            if (!transport.running) return;
            transport.running = false;
        }
        transport.file_guard.shut(io);
        // Without the mutex: a task may wait for the receiver, and that for `peer_set`.
        transport.tasks_end();
    }

    fn tasks_end(transport: *Transport) void {
        transport.tasks.cancel(transport.io);
        for (transport.inbounds) |*inbound| assert(!inbound.used);
        for (transport.links) |*link| {
            assert(link.guard.stream == null);
            link.started = false;
        }
    }

    /// The task of a link goes on until `stop`, whoever the link is for.
    fn link_start(transport: *Transport, link: *Link) Io.ConcurrentError!void {
        if (link.started) return;
        try transport.tasks.concurrent(transport.io, Link.run, .{ link, transport.io });
        link.started = true;
    }

    pub const PeerError = error{
        /// There are `peers_max` others already.
        PeersFull,
    } || Io.ConcurrentError;

    /// Sends to `node` at `address` from now on, in place of the one it had. The name in `address`
    /// is copied.
    pub fn peer_set(transport: *Transport, node: NodeId, address: Address) PeerError!void {
        assert(node != .none);
        assert(node != transport.link_settings.self);
        const io = transport.io;
        transport.mutex.lockUncancelable(io);
        defer transport.mutex.unlock(io);
        const link = transport.link_of(node) orelse transport.link_of(.none) orelse
            return error.PeersFull;
        if (transport.running) try transport.link_start(link);
        link.assign(io, node, address);
    }

    /// Sends nothing to `node` any more. What it sends still arrives.
    pub fn peer_remove(transport: *Transport, node: NodeId) void {
        assert(node != .none);
        const io = transport.io;
        transport.mutex.lockUncancelable(io);
        defer transport.mutex.unlock(io);
        const link = transport.link_of(node) orelse return;
        link.assign(io, .none, null);
    }

    pub fn peer_status(transport: *Transport, node: NodeId) ?PeerStatus {
        assert(node != .none);
        const link = transport.link_of(node) orelse return null;
        link.mutex.lockUncancelable(transport.io);
        defer link.mutex.unlock(transport.io);
        return if (link.node == node) link.status else null;
    }

    /// `interfaces.Transport`. A message to a node that is not a peer is dropped.
    pub fn send(transport: *Transport, message: *const Message) void {
        assert(message.header().from == transport.link_settings.self);
        const link = transport.link_of(message.header().to) orelse return;
        link.send(transport.io, message);
    }

    /// The link of `node`, or if that is `.none`, one that is free. It may have changed since,
    /// unless the caller holds `mutex`.
    /// `interfaces.FileTransport`. The file goes over a connection of its own, in the task of the
    /// caller. One at a time.
    pub fn file_send(
        transport: *Transport,
        to: NodeId,
        file: *const interfaces.SnapshotFile,
        reader: *Io.Reader,
    ) interfaces.FileTransport.SendError!void {
        const io = transport.io;
        const settings = &transport.link_settings;
        var host: [Address.host_bytes_max]u8 = undefined;
        const link = transport.link_of(to) orelse return error.FileNotDelivered;
        const address = link.address_of(io, to, &host) orelse return error.FileNotDelivered;
        const stream = address.dial(io, settings.connect_ms) catch |err| return file_error(err);
        defer stream.close(io);
        transport.file_guard.arm(io, stream, socket.now_ms(io) + settings.silence_ms);
        defer transport.file_guard.disarm(io);
        // `stop` has shut the guard, or will find it.
        if (!transport.is_running()) return error.FileNotDelivered;

        const hello = hello_module.encode(&.{
            .cluster = settings.cluster,
            .from = settings.self,
            .to = to,
            .kind = .file,
        });
        const guard = &transport.file_guard;
        socket.write_all(io, stream, &hello, guard, settings.silence_ms) catch |err|
            return file_error(err);
        var answer: [1]u8 = undefined;
        socket.read_all(io, stream, &answer) catch |err| return file_error(err);
        if (answer[0] != @backingInt(Answer.accepted)) return error.FileNotDelivered;
        const sending: file_module.Sending = .{
            .settings = settings,
            .guard = guard,
            .stream = stream,
        };
        return sending.run(io, file, reader);
    }

    fn file_error(err: socket.Error) interfaces.FileTransport.SendError {
        return if (err == error.Canceled) error.Canceled else error.FileNotDelivered;
    }

    fn is_running(transport: *Transport) bool {
        transport.mutex.lockUncancelable(transport.io);
        defer transport.mutex.unlock(transport.io);
        return transport.running;
    }

    fn link_of(transport: *Transport, node: NodeId) ?*Link {
        for (transport.links) |*link| {
            if (@atomicLoad(NodeId, &link.node, .monotonic) == node) return link;
        }
        return null;
    }

    fn watch_run(transport: *Transport) Io.Cancelable!void {
        const io = transport.io;
        const settings = &transport.link_settings;
        const period_ms = @max(1, @min(settings.silence_ms, settings.ping_ms) / 4);
        while (true) {
            try socket.timeout_of(period_ms).sleep(io);
            const time_ms = socket.now_ms(io);
            transport.file_guard.shut_if_late(io, time_ms);
            for (transport.links) |*link| link.guard.shut_if_late(io, time_ms);
            for (transport.inbounds) |*inbound| inbound.guard.shut_if_late(io, time_ms);
        }
    }

    fn accept_run(transport: *Transport) Io.Cancelable!void {
        const io = transport.io;
        while (true) {
            const stream = transport.server.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // Out of descriptors, or the other side has gone already.
                else => {
                    try socket.timeout_of(transport.link_settings.retry_ms_min).sleep(io);
                    continue;
                },
            };
            const inbound = transport.inbound_take(stream) orelse {
                stream.close(io);
                continue;
            };
            transport.tasks.concurrent(io, inbound_run, .{ transport, inbound, stream }) catch {
                transport.inbound_give(inbound, stream);
            };
        }
    }

    /// A free place for a new connection, which is guarded from here on.
    fn inbound_take(transport: *Transport, stream: net.Stream) ?*Inbound {
        const io = transport.io;
        const deadline_ms = socket.now_ms(io) + transport.link_settings.silence_ms;
        transport.inbound_mutex.lockUncancelable(io);
        defer transport.inbound_mutex.unlock(io);
        for (transport.inbounds) |*inbound| {
            if (inbound.used) continue;
            inbound.used = true;
            inbound.from = .none;
            inbound.kind = .messages;
            inbound.guard.arm(io, stream, deadline_ms);
            return inbound;
        }
        return null;
    }

    fn inbound_give(transport: *Transport, inbound: *Inbound, stream: net.Stream) void {
        const io = transport.io;
        inbound.guard.disarm(io);
        stream.close(io);
        transport.inbound_mutex.lockUncancelable(io);
        defer transport.inbound_mutex.unlock(io);
        assert(inbound.used);
        inbound.used = false;
        inbound.from = .none;
        transport.inbound_free.broadcast(io);
    }

    fn inbound_run(
        transport: *Transport,
        inbound: *Inbound,
        stream: net.Stream,
    ) Io.Cancelable!void {
        defer transport.inbound_give(inbound, stream);
        transport.inbound_serve(inbound, stream) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ConnectionLost => {},
        };
    }

    fn inbound_serve(
        transport: *Transport,
        inbound: *Inbound,
        stream: net.Stream,
    ) socket.Error!void {
        const io = transport.io;
        const settings = &transport.inbound_settings;
        socket.set_nodelay(stream);
        const hello = try inbound.greet(io, stream, settings) orelse return;
        const from = hello.from;
        try transport.inbound_claim(inbound, from, hello.kind);
        // It is there, so the connection to it can be made as well.
        if (transport.link_of(from)) |link| link.wake(io);
        try inbound.serve(io, stream, settings, transport.receiver);
    }

    /// Makes `inbound` the one connection of `from` for this kind of thing. An older one has been
    /// given up by that node, so it is ended. Its last message may still be with the receiver, and
    /// is waited for: the messages of one node arrive one after the other.
    fn inbound_claim(
        transport: *Transport,
        inbound: *Inbound,
        from: NodeId,
        kind: hello_module.Kind,
    ) socket.Error!void {
        const io = transport.io;
        const until_ms = socket.now_ms(io) + transport.link_settings.silence_ms;
        try transport.inbound_mutex.lock(io);
        defer transport.inbound_mutex.unlock(io);
        while (true) {
            for (transport.inbounds) |*other| {
                if (!other.used or other.from != from or other.kind != kind) continue;
                other.guard.shut(io);
                break;
            } else {
                inbound.from = from;
                inbound.kind = kind;
                return;
            }
            const until = socket.deadline_of(until_ms);
            transport.inbound_free.waitTimeout(io, &transport.inbound_mutex, until) catch |err|
                switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => return error.ConnectionLost,
                };
        }
    }
};

test {
    _ = @import("tcp/address.zig");
    _ = @import("tcp/hello.zig");
    _ = @import("tcp_test.zig");
}
