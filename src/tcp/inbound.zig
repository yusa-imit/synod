//! synod.tcp.inbound — A connection on which another node sends messages here (ADR-011).
//!
//! A task reads what comes, takes the messages out of it and gives them to the `Receiver`, all that
//! have come together. While the receiver is busy nothing is read, so a sender that is too fast
//! fills its own buffers and not those of this node.
//!
//! What comes is not to be trusted. Whatever is not a frame, or not of the node that the connection
//! was made by, ends the connection and nothing else. That node makes a new one.
//!
//! Allocation: `init` only, one buffer that holds the longest frame.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const file_module = @import("file.zig");
const hello_module = @import("hello.zig");
const link_module = @import("link.zig");
const socket = @import("socket.zig");
const types = @import("../types.zig");
const wire = @import("../wire.zig");

const Entry = types.Entry;
const Guard = socket.Guard;
const Message = types.Message;
const NodeId = types.NodeId;
const SnapshotFile = @import("../interfaces.zig").SnapshotFile;

/// Takes the messages that arrive.
pub const Receiver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        receive: *const fn (*anyopaque, Io, []const Message) Io.Cancelable!void,
        /// Whether the file is not here yet. Null for a program that takes no files.
        file_wanted: ?*const fn (*anyopaque, *const SnapshotFile) bool = null,
        /// Reads all of the file and returns when it is on the disk. The reader ends with it.
        file_receive: ?*const fn (
            *anyopaque,
            Io,
            *const SnapshotFile,
            *Io.Reader,
        ) FileError!void = null,
    };

    pub const FileError = error{FileRefused} || Io.Cancelable;

    /// One message or more, from one node and in the order in which it has sent them. They and all
    /// that they point to are borrowed for this call. Each connection has a task that calls this,
    /// so it is called for several nodes at the same time, and in order for each. It may take its
    /// time. Sender, receiver and form have been checked, and nothing else.
    pub fn receive(self: Receiver, io: Io, messages: []const Message) Io.Cancelable!void {
        assert(messages.len > 0);
        return self.vtable.receive(self.ptr, io, messages);
    }
};

pub const Settings = struct {
    cluster: u64,
    self: NodeId,
    limits: Message.Limits,
    silence_ms: u32,
};

/// Most messages that are given to the receiver at once.
const messages_max = 64;
/// Room for the entries of so many messages that have as many as a message may have. Most have one.
const messages_full_max = 8;

pub const Inbound = struct {
    guard: Guard,
    /// Whether a task has it. Of the table that all of them are in, like `from`.
    used: bool,
    /// The node that made the connection, once it has said so, and what for.
    from: NodeId,
    kind: hello_module.Kind,
    buffer: []u8,
    entries: []Entry,

    pub fn init(
        inbound: *Inbound,
        gpa: Allocator,
        limits: Message.Limits,
        buffer_len: usize,
    ) Allocator.Error!void {
        assert(buffer_len >= wire.frame_bytes_max(limits));
        const buffer = try gpa.alloc(u8, buffer_len);
        errdefer gpa.free(buffer);
        const entries = try gpa.alloc(Entry, messages_full_max * limits.entries_max);
        inbound.* = .{
            .guard = .{},
            .used = false,
            .from = .none,
            .kind = .messages,
            .buffer = buffer,
            .entries = entries,
        };
    }

    pub fn deinit(inbound: *Inbound, gpa: Allocator) void {
        assert(!inbound.used);
        gpa.free(inbound.entries);
        gpa.free(inbound.buffer);
        inbound.* = undefined;
    }

    /// Reads the hello of a new connection. Null after a refusal.
    pub fn greet(
        inbound: *Inbound,
        io: Io,
        stream: net.Stream,
        settings: *const Settings,
    ) socket.Error!?hello_module.Hello {
        const bytes = inbound.buffer[0..hello_module.size];
        try socket.read_all(io, stream, bytes);
        const answer = hello_module.answer(bytes, settings.cluster, settings.self);
        if (answer == .accepted) return hello_module.decode(bytes).?;
        const byte = [1]u8{@backingInt(answer)};
        try socket.write_all(io, stream, &byte, &inbound.guard, settings.silence_ms);
        return null;
    }

    /// Reads and delivers what the hello has announced.
    pub fn serve(
        inbound: *Inbound,
        io: Io,
        stream: net.Stream,
        settings: *const Settings,
        receiver: Receiver,
    ) socket.Error!void {
        const accepted = [1]u8{@backingInt(hello_module.Answer.accepted)};
        try socket.write_all(io, stream, &accepted, &inbound.guard, settings.silence_ms);
        return switch (inbound.kind) {
            .messages => inbound.read_loop(io, stream, settings, receiver),
            .file => file_module.receive(
                io,
                stream,
                &inbound.guard,
                settings.silence_ms,
                receiver,
                inbound.buffer,
            ),
        };
    }

    /// Until the connection ends.
    fn read_loop(
        inbound: *Inbound,
        io: Io,
        stream: net.Stream,
        settings: *const Settings,
        receiver: Receiver,
    ) socket.Error!void {
        var start: usize = 0;
        var end: usize = 0;
        while (true) {
            // Whatever comes shows that the other side is there.
            inbound.guard.extend(io, socket.now_ms(io) + settings.silence_ms);
            end += try socket.read_some(io, stream, inbound.buffer[end..]);
            var needed: usize = link_module.ping.len;
            while (try inbound.next_size(start, end, settings.limits, &needed)) |size| {
                if (size == link_module.ping.len) {
                    start += size;
                    try socket.write_all(io, stream, &.{1}, &inbound.guard, settings.silence_ms);
                } else {
                    start = try inbound.deliver(io, start, end, settings, receiver);
                }
            }
            if (start == end) {
                start = 0;
                end = 0;
            } else if (needed > inbound.buffer.len - start) {
                @memmove(inbound.buffer[0 .. end - start], inbound.buffer[start..end]);
                end -= start;
                start = 0;
            }
            assert(end < inbound.buffer.len);
        }
    }

    /// Length of the frame or ping at `start`, or null if some of it is missing: then `needed` is
    /// the room that it takes, as far as it is known.
    fn next_size(
        inbound: *const Inbound,
        start: usize,
        end: usize,
        limits: Message.Limits,
        needed: *usize,
    ) error{ConnectionLost}!?usize {
        assert(start <= end);
        needed.* = link_module.ping.len;
        if (end - start < needed.*) return null;
        const first = inbound.buffer[start..][0..4];
        if (std.mem.eql(u8, first, &link_module.ping)) return link_module.ping.len;
        const size = wire.frame_size_of(first, limits) orelse return error.ConnectionLost;
        needed.* = size;
        if (end - start < size) return null;
        return size;
    }

    /// Gives the receiver the messages from `start` on that are here, as many as there is room for.
    /// Returns where the last of them ends. Precondition: there is one.
    fn deliver(
        inbound: *Inbound,
        io: Io,
        start: usize,
        end: usize,
        settings: *const Settings,
        receiver: Receiver,
    ) socket.Error!usize {
        const entries_max = settings.limits.entries_max;
        var messages: [messages_max]Message = undefined;
        var count: usize = 0;
        var entries_count: usize = 0;
        // Only a message with a snapshot has nodes, and it is the last one.
        var scratch: wire.Scratch = undefined;
        var at = start;
        while (count < messages.len and inbound.entries.len - entries_count >= entries_max) {
            scratch.entries = inbound.entries[entries_count..][0..entries_max];
            const size, const message = inbound.next(at, end, settings, &scratch) catch |err| {
                // What came before it is good, and the next call finds it again.
                if (count > 0) break;
                return err;
            } orelse break;
            messages[count] = message;
            count += 1;
            at += size;
            switch (message) {
                .append_entries => |*request| entries_count += request.entries.len,
                .install_snapshot => break,
                else => {},
            }
        }
        // The other side cannot show that it is there while nothing is read.
        inbound.guard.extend(io, std.math.maxInt(u64));
        try receiver.receive(io, messages[0..count]);
        inbound.guard.extend(io, socket.now_ms(io) + settings.silence_ms);
        return at;
    }

    /// The message at `start` and the length of its frame. Null if some of it is missing, or if it
    /// is a ping.
    fn next(
        inbound: *const Inbound,
        start: usize,
        end: usize,
        settings: *const Settings,
        scratch: *wire.Scratch,
    ) error{ConnectionLost}!?struct { usize, Message } {
        var needed: usize = undefined;
        const size = try inbound.next_size(start, end, settings.limits, &needed) orelse
            return null;
        if (size == link_module.ping.len) return null;
        const message = wire.decode(inbound.buffer[start..][0..size], scratch) catch
            return error.ConnectionLost;
        const header = message.header();
        if (header.from != inbound.from) return error.ConnectionLost;
        if (header.to != settings.self) return error.ConnectionLost;
        return .{ size, message };
    }
};
