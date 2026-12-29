//! synod.host.waiting — Tasks that wait for something of the host (ADR-012).
//!
//! Whoever waits puts a `Waiter`, which stays on its own stack, into a `List` and sleeps on its
//! event. So each is woken when its own wait is over, and nobody else is.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const types = @import("../types.zig");

pub const Outcome = enum { done, failed, unknown, stopped };

pub const Waiter = struct {
    /// What it waits for: a position, or the number of a read.
    number: u64,
    /// Or the messages that it has brought.
    messages: []const types.Message = &.{},
    outcome: ?Outcome = null,
    event: Io.Event = .unset,
    previous: ?*Waiter = null,
    next: ?*Waiter = null,

    /// Sleeps until `List.finish` was called for this one, which is in `list` already. After an
    /// error it is no more. Precondition: `mutex`, that of the list, is not held.
    pub fn wait(
        waiter: *Waiter,
        io: Io,
        mutex: *Io.Mutex,
        list: *List,
        timeout: Io.Timeout,
    ) Io.Event.WaitTimeoutError!Outcome {
        waiter.event.waitTimeout(io, timeout) catch |err| {
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            // It may have been finished meanwhile.
            if (waiter.outcome) |outcome| {
                if (err == error.Canceled) io.recancel();
                return outcome;
            }
            list.remove(waiter);
            return err;
        };
        return waiter.outcome.?;
    }
};

/// In the order in which they came. Every call but `Waiter.wait` needs the mutex of the list.
pub const List = struct {
    first: ?*Waiter = null,
    last: ?*Waiter = null,

    pub fn append(list: *List, waiter: *Waiter) void {
        assert(waiter.outcome == null);
        assert(waiter.previous == null and waiter.next == null);
        waiter.previous = list.last;
        if (list.last) |last| last.next = waiter else list.first = waiter;
        list.last = waiter;
    }

    pub fn remove(list: *List, waiter: *Waiter) void {
        if (waiter.previous) |previous| previous.next = waiter.next else list.first = waiter.next;
        if (waiter.next) |next| next.previous = waiter.previous else list.last = waiter.previous;
        waiter.previous = null;
        waiter.next = null;
    }

    /// Takes `waiter` out and wakes its task. It must not be touched afterwards.
    pub fn finish(list: *List, io: Io, waiter: *Waiter, outcome: Outcome) void {
        list.remove(waiter);
        waiter.outcome = outcome;
        waiter.event.set(io);
    }
};
