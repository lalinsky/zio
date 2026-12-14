const std = @import("std");
const builtin = @import("builtin");
const zio_options = @import("../options.zig").options;

/// With `.single_executor` scheduling each completion is only ever touched by
/// its own loop's thread: `Loop.init` allows one loop per group, and
/// `Loop.cancel` refuses completions owned by another loop. State transitions
/// are then plain loads and stores instead of atomic read-modify-writes.
pub const single_owner = zio_options.scheduling == .single_executor;
const posix = @import("../os/posix.zig");

const Loop = @import("loop.zig").Loop;
const Backend = @import("backend.zig").Backend;
const HeapNode = @import("heap.zig").HeapNode;
const ReadBuf = @import("buf.zig").ReadBuf;
const WriteBuf = @import("buf.zig").WriteBuf;
const os = @import("../os/root.zig");
const net = @import("../os/net.zig");
const fs = @import("../os/fs.zig");
const Timestamp = @import("../time.zig").Timestamp;
const TimeInt = @import("../time.zig").TimeInt;
const Timeout = @import("../time.zig").Timeout;
const Clock = @import("../time.zig").Clock;

pub const NetLookup = @import("dns/root.zig").NetLookup;
pub const FileReadAll = @import("file.zig").FileReadAll;

/// Compile-time classification of where an operation can execute. `maybe`
/// reserves both the backend scratch and fallback state; the Loop resolves the
/// route against the initialized backend instance when the operation is added.
pub const Support = enum {
    yes,
    no,
    maybe,
};

/// How a backend handles timers on a wall clock (`boot`, `real`). The loop's
/// poll timeout is measured on `awake`, which tracks neither suspend nor a
/// wall-clock step, so a wall deadline the backend does not own has to be
/// re-examined on a cap instead.
///
/// `native_capped` is for a kernel timer that is worth having for a property
/// only it provides, while the loop's own timeout stays the schedule. Darwin's
/// boot timer is the case: it is the only thing that can fire a deadline coming
/// due during suspend, but the kernel may coalesce it by tens of milliseconds,
/// so the poll timeout is what fires a timer that comes due while awake.
pub const WallTimerMode = enum {
    /// The loop drives this clock entirely through the capped poll timeout.
    fallback,
    /// The backend owns the deadline; the loop stops timing this clock.
    native,
    /// The backend arms the deadline as a backstop, and the loop keeps timing it.
    native_capped,
};

/// The route selected for a `maybe` operation. It is recorded at submission so
/// cancellation follows the original route rather than repeating a feature or
/// handle probe whose answer might no longer describe the in-flight work.
pub const ExecutionRoute = enum {
    none,
    backend,
    fallback,
};

const NoRoute = enum { none };

pub const Op = enum {
    group,
    timer,
    async,
    work,
    net_open,
    net_bind,
    net_listen,
    net_connect,
    net_accept,
    net_recv,
    net_send,
    net_recvfrom,
    net_sendto,
    net_recvmsg,
    net_recvmmsg,
    net_sendmsg,
    net_sendmmsg,
    net_poll,
    net_shutdown,
    net_close,
    net_send_file,
    net_lookup,
    file_read_all,
    file_open,
    file_create,
    file_close,
    file_read,
    file_write,
    file_read_streaming,
    file_write_streaming,
    file_sync,
    file_sync_range,
    file_set_size,
    file_set_permissions,
    file_set_owner,
    file_set_timestamps,
    dir_create_dir,
    dir_rename,
    dir_rename_preserve,
    dir_delete_file,
    dir_delete_dir,
    file_size,
    file_stat,
    dir_open,
    dir_close,
    dir_set_permissions,
    dir_set_owner,
    dir_set_file_permissions,
    dir_set_file_owner,
    dir_set_file_timestamps,
    dir_sym_link,
    dir_read_link,
    dir_hard_link,
    dir_access,
    dir_read,
    dir_real_path,
    dir_real_path_file,
    file_real_path,
    file_hard_link,
    pipe_poll,
    pipe_create,
    pipe_close,
    device_io_control,
    mach_port,
    process_wait,

    /// Get the completion type for this operation
    pub fn toType(comptime op: Op) type {
        return switch (op) {
            .group => Group,
            .timer => Timer,
            .async => Async,
            .work => Work,
            .net_open => NetOpen,
            .net_bind => NetBind,
            .net_listen => NetListen,
            .net_connect => NetConnect,
            .net_accept => NetAccept,
            .net_recv => NetRecv,
            .net_send => NetSend,
            .net_recvfrom => NetRecvFrom,
            .net_sendto => NetSendTo,
            .net_recvmsg => NetRecvMsg,
            .net_recvmmsg => NetRecvMmsg,
            .net_sendmsg => NetSendMsg,
            .net_sendmmsg => NetSendMmsg,
            .net_poll => NetPoll,
            .net_close => NetClose,
            .net_shutdown => NetShutdown,
            .net_send_file => NetSendFile,
            .net_lookup => NetLookup,
            .file_read_all => FileReadAll,
            .file_open => FileOpen,
            .file_create => FileCreate,
            .file_close => FileClose,
            .file_read => FileRead,
            .file_write => FileWrite,
            .file_read_streaming => FileReadStreaming,
            .file_write_streaming => FileWriteStreaming,
            .file_sync => FileSync,
            .file_sync_range => FileSyncRange,
            .file_set_size => FileSetSize,
            .file_set_permissions => FileSetPermissions,
            .file_set_owner => FileSetOwner,
            .file_set_timestamps => FileSetTimestamps,
            .dir_create_dir => DirCreateDir,
            .dir_rename => DirRename,
            .dir_rename_preserve => DirRenamePreserve,
            .dir_delete_file => DirDeleteFile,
            .dir_delete_dir => DirDeleteDir,
            .file_size => FileSize,
            .file_stat => FileStat,
            .dir_open => DirOpen,
            .dir_close => DirClose,
            .dir_set_permissions => DirSetPermissions,
            .dir_set_owner => DirSetOwner,
            .dir_set_file_permissions => DirSetFilePermissions,
            .dir_set_file_owner => DirSetFileOwner,
            .dir_set_file_timestamps => DirSetFileTimestamps,
            .dir_sym_link => DirSymLink,
            .dir_read_link => DirReadLink,
            .dir_hard_link => DirHardLink,
            .dir_access => DirAccess,
            .dir_read => DirRead,
            .dir_real_path => DirRealPath,
            .dir_real_path_file => DirRealPathFile,
            .file_real_path => FileRealPath,
            .file_hard_link => FileHardLink,
            .pipe_poll => PipePoll,
            .pipe_create => PipeCreate,
            .pipe_close => PipeClose,
            .device_io_control => DeviceIoControl,
            .mach_port => MachPort,
            .process_wait => ProcessWait,
        };
    }

    /// Get the operation type from a completion type
    pub fn fromType(comptime T: type) Op {
        return switch (T) {
            Group => .group,
            Timer => .timer,
            Async => .async,
            Work => .work,
            NetOpen => .net_open,
            NetBind => .net_bind,
            NetListen => .net_listen,
            NetConnect => .net_connect,
            NetAccept => .net_accept,
            NetRecv => .net_recv,
            NetSend => .net_send,
            NetRecvFrom => .net_recvfrom,
            NetSendTo => .net_sendto,
            NetRecvMsg => .net_recvmsg,
            NetRecvMmsg => .net_recvmmsg,
            NetSendMsg => .net_sendmsg,
            NetSendMmsg => .net_sendmmsg,
            NetPoll => .net_poll,
            NetClose => .net_close,
            NetShutdown => .net_shutdown,
            NetSendFile => .net_send_file,
            NetLookup => .net_lookup,
            FileReadAll => .file_read_all,
            FileOpen => .file_open,
            FileCreate => .file_create,
            FileClose => .file_close,
            FileRead => .file_read,
            FileWrite => .file_write,
            FileReadStreaming => .file_read_streaming,
            FileWriteStreaming => .file_write_streaming,
            FileSync => .file_sync,
            FileSyncRange => .file_sync_range,
            FileSetSize => .file_set_size,
            FileSetPermissions => .file_set_permissions,
            FileSetOwner => .file_set_owner,
            FileSetTimestamps => .file_set_timestamps,
            DirCreateDir => .dir_create_dir,
            DirRename => .dir_rename,
            DirRenamePreserve => .dir_rename_preserve,
            DirDeleteFile => .dir_delete_file,
            DirDeleteDir => .dir_delete_dir,
            FileSize => .file_size,
            FileStat => .file_stat,
            DirOpen => .dir_open,
            DirClose => .dir_close,
            DirSetPermissions => .dir_set_permissions,
            DirSetOwner => .dir_set_owner,
            DirSetFilePermissions => .dir_set_file_permissions,
            DirSetFileOwner => .dir_set_file_owner,
            DirSetFileTimestamps => .dir_set_file_timestamps,
            DirSymLink => .dir_sym_link,
            DirReadLink => .dir_read_link,
            DirHardLink => .dir_hard_link,
            DirAccess => .dir_access,
            DirRead => .dir_read,
            DirRealPath => .dir_real_path,
            DirRealPathFile => .dir_real_path_file,
            FileRealPath => .file_real_path,
            FileHardLink => .file_hard_link,
            PipePoll => .pipe_poll,
            PipeCreate => .pipe_create,
            PipeClose => .pipe_close,
            DeviceIoControl => .device_io_control,
            MachPort => .mach_port,
            ProcessWait => .process_wait,
            else => @compileError("unknown completion type"),
        };
    }
};

pub const Completion = struct {
    pub const Flags = packed struct(u8) {
        /// Finish through the completions queue instead of synchronously from
        /// whatever context completed the op; a deferred callback may freely
        /// chain further operations. Opt out only when the callback just
        /// records a result or wakes a waiter (waitForIo does).
        defer_callback: bool = true,
        /// Re-add the completion after its callback returns (persistent
        /// handles). Implies the deferred finish: a synchronous re-add can
        /// recurse when the handle completes immediately. The callback must
        /// not free the completion.
        rearm: bool = false,
        _reserved: u6 = 0,
    };

    op: Op,

    /// One atomic word holding the lifecycle phase and the cancel flags; all
    /// cross-thread races on a completion resolve through the modification
    /// order of this word. Access only through the transition methods below.
    state: std.atomic.Value(State) = .init(.{}),

    flags: Flags = .{},

    userdata: ?*anyopaque = null,
    /// Called on the loop's thread once the operation has finished. The
    /// completion is already dead when it runs, and for a completion with
    /// neither `rearm` nor a group or queue owner the loop does not touch it
    /// after the callback returns. The callback may therefore free it, or
    /// reuse its memory for the next operation, of the same or another type,
    /// and `add` it again. With `rearm` the loop re-adds it afterwards, so it
    /// must stay alive; with an owner, the owner is notified afterwards, so
    /// it must stay alive until then.
    ///
    /// When the loop has `do_not_call_callbacks`, a completion without
    /// `rearm` or an owner is handed out through `Loop.nextDispatched`
    /// instead, and the same applies to whoever takes it from there.
    callback: ?*const CallbackFn = null,

    /// Loop this completion was submitted to. Monotonic accesses; visibility
    /// comes from `state`: a thread that observed phase `.running` sees the
    /// loop published by `enterRunning` (async notify pairs via `pending`).
    loop: ?*Loop = null,

    /// Cancel queue intrusive linked list
    cancel_next: ?*Completion = null,

    /// Intrusive node for group/queue membership.
    /// Used by ev.Group to link children, and by CompletionQueue for pending/completed tracking.
    /// A completion can only be in one group or queue at a time.
    group: struct {
        next: ?*@This() = null,
        prev: ?*@This() = null,
        owner: ?*anyopaque = null,
        owner_callback: ?*const fn (*Loop, *Completion) void = null,
        userdata: usize = 0,
        in_list: if (std.debug.runtime_safety) bool else void =
            if (std.debug.runtime_safety) false else {},
    } = .{},

    /// Error result - null means success, error means failure.
    /// Stored here instead of in each operation type to simplify error handling.
    err: ?anyerror = null,

    /// Whether a result has been set. Written only by the servicing thread
    /// (under the timer mutex for timers, where `.running` plus a result means
    /// mid-fire).
    has_result: bool = false,

    /// Backend-specific internal data for async operations.
    /// Used by backends like IOCP to store OVERLAPPED structures.
    internal: if (@hasDecl(Backend, "CompletionData")) Backend.CompletionData else struct {} = .{},

    /// Intrusive linked list of completions.
    /// Used for submission queue OR poll queue (mutually exclusive).
    prev: ?*Completion = null,
    next: ?*Completion = null,

    pub const State = packed struct(u8) {
        phase: Phase = .new,
        /// Cancel was requested; backends poll it to stop retrying.
        cancel_requested: bool = false,
        /// A cancel pass (cancelLocal) owns the finish dispatch.
        cancel_inflight: bool = false,
        _reserved: u4 = 0,

        pub const Phase = enum(u2) { new, running, completed, dead };
    };

    pub const CallbackFn = fn (
        loop: *Loop,
        completion: *Completion,
    ) void;

    pub fn init(op: Op) Completion {
        return .{ .op = op };
    }

    pub fn setLoop(c: *Completion, loop: ?*Loop) void {
        @atomicStore(?*Loop, &c.loop, loop, .monotonic);
    }

    pub fn getLoop(c: *const Completion) ?*Loop {
        return @atomicLoad(?*Loop, &c.loop, .monotonic);
    }

    pub fn loadState(c: *const Completion) State {
        return c.state.load(.monotonic);
    }

    /// {new,dead} -> running. Publishes the preceding `setLoop`. A cancel
    /// latched before the first submission is kept; one aimed at a dead
    /// incarnation is dropped on rearm. Returns the previous state.
    pub fn enterRunning(c: *Completion) State {
        var old = c.loadState();
        while (true) {
            std.debug.assert(old.phase == .new or old.phase == .dead);
            std.debug.assert(!old.cancel_inflight);
            const new_state: State = .{
                .phase = .running,
                .cancel_requested = old.cancel_requested and old.phase == .new,
            };
            old = c.casState(old, new_state) orelse return old;
        }
    }

    /// running -> completed. Returns the previous state; `cancel_inflight` in
    /// it means a cancel pass owns the dispatch.
    pub fn enterCompleted(c: *Completion) State {
        var old = c.loadState();
        while (true) {
            std.debug.assert(old.phase == .running);
            var new_state = old;
            new_state.phase = .completed;
            old = c.casState(old, new_state) orelse return old;
        }
    }

    /// completed -> dead, keeping `cancel_requested` so callbacks can see it.
    /// No concurrent writers remain at this point.
    pub fn enterDead(c: *Completion) void {
        const old = c.loadState();
        std.debug.assert(old.phase == .completed);
        c.state.store(.{ .phase = .dead, .cancel_requested = old.cancel_requested }, .monotonic);
    }

    /// running -> new (disarm a timer without completing it). A latched cancel
    /// request is kept for the next incarnation, exactly as if it had arrived
    /// while the completion sat in `.new`.
    ///
    /// Fails when a cancel pass has claimed the completion: that pass owns the
    /// finish dispatch, and clearing `cancel_inflight` under it would let both
    /// it and the next incarnation dispatch the same completion.
    pub fn tryDisarm(c: *Completion) bool {
        var old = c.loadState();
        while (true) {
            std.debug.assert(old.phase == .running);
            if (old.cancel_inflight) return false;
            const new_state: State = .{ .phase = .new, .cancel_requested = old.cancel_requested };
            old = c.casState(old, new_state) orelse return true;
        }
    }

    /// Latch a cancel request. Returns the previous state: phase `.running`
    /// without `cancel_requested` means the caller latched `cancel_inflight`
    /// and must run (or route) the cancel pass. On `.new` only the request is
    /// latched; `enterRunning` picks it up. Completed/dead: too late, no-op.
    pub fn requestCancel(c: *Completion) State {
        var old = c.loadState();
        while (true) {
            if (old.cancel_requested) return old;
            if (old.phase == .completed or old.phase == .dead) return old;
            var new_state = old;
            new_state.cancel_requested = true;
            new_state.cancel_inflight = old.phase == .running;
            old = c.casState(old, new_state) orelse return old;
        }
    }

    /// Clear `cancel_inflight` at the end of a cancel pass. Returns the
    /// previous state: phase `.completed` means the completion finished during
    /// the pass and the caller owns its dispatch.
    pub fn finishCancelPass(c: *Completion) State {
        if (single_owner) {
            const old = c.loadState();
            var new_state = old;
            new_state.cancel_inflight = false;
            c.state.store(new_state, .monotonic);
            return old;
        }
        const mask: u8 = @bitCast(State{ .cancel_inflight = true });
        return @bitCast(@atomicRmw(u8, @as(*u8, @ptrCast(&c.state.raw)), .And, ~mask, .acq_rel));
    }

    /// Compare-and-set of the state word; returns null on success, like
    /// `cmpxchgWeak`. With a single owner nothing else writes the word, so it
    /// is a plain store that always succeeds.
    inline fn casState(c: *Completion, old: State, new_state: State) ?State {
        if (single_owner) {
            c.state.store(new_state, .monotonic);
            return null;
        }
        return c.state.cmpxchgWeak(old, new_state, .acq_rel, .monotonic);
    }

    /// Clear per-incarnation fields when re-adding a dead completion.
    ///
    /// `group` is not one of them: it is membership state belonging to whoever
    /// linked the completion, and its links are maintained by that owner. A
    /// caller that links and then arms - `CompletionQueue.submit`, the batch
    /// path in `io.zig` - would have its bookkeeping erased here.
    ///
    /// Ownership is sticky: a completion that has been in a group or a queue
    /// stays marked as that owner's until it is re-initialised. Its owner may
    /// arm it again (a queue re-submitting a finished completion does), anyone
    /// else must `init` it first.
    pub fn reset(c: *Completion) void {
        c.has_result = false;
        c.err = null;
        c.cancel_next = null;
    }

    pub fn call(c: *Completion, loop: *Loop) void {
        if (c.callback) |func| {
            func(loop, c);
        }
    }

    pub fn cast(c: *Completion, comptime T: type) *T {
        std.debug.assert(c.op == Op.fromType(T));
        return @alignCast(@fieldParentPtr("c", c));
    }

    pub fn getResult(c: *const Completion, comptime op: Op) (op.toType().Error)!@FieldType(op.toType(), "result_private_do_not_touch") {
        std.debug.assert(c.has_result);
        std.debug.assert(c.op == op);
        if (c.err) |err| return @errorCast(err);
        const T = op.toType();
        const parent: *const T = @alignCast(@fieldParentPtr("c", c));
        return parent.result_private_do_not_touch;
    }

    pub fn setError(c: *Completion, err: anyerror) void {
        std.debug.assert(!c.has_result);
        c.err = err;
        c.has_result = true;
    }

    pub fn setResult(c: *Completion, comptime op: Op, result: @FieldType(op.toType(), "result_private_do_not_touch")) void {
        std.debug.assert(!c.has_result);
        std.debug.assert(c.op == op);
        const T = op.toType();
        c.cast(T).result_private_do_not_touch = result;
        c.has_result = true;
    }
};

pub const Cancelable = error{Canceled};

pub const Group = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    head: ?*GroupNode = null,
    remaining: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    race: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub const GroupNode = @FieldType(Completion, "group");

    pub const Error = Cancelable;

    pub const Mode = enum { gather, race };

    pub fn init(mode: Mode) Group {
        return .{
            .c = .init(.group),
            .race = std.atomic.Value(bool).init(mode == .race),
        };
    }

    /// Add a completion to this group. Must be called before submitting the group.
    /// Children are submitted in the reverse order they were added. In race mode,
    /// a child that completes during its submission cancels the ones after it
    /// before they start, so add the operation most likely to be ready last.
    pub fn add(self: *Group, c: *Completion) void {
        std.debug.assert(c.loadState().phase == .new);
        std.debug.assert(self.c.loadState().phase == .new); // Group must not be submitted yet
        std.debug.assert(c.group.owner == null);
        std.debug.assert(!c.flags.rearm); // groups are single-shot
        c.group.next = self.head;
        c.group.owner = self;
        c.group.owner_callback = &groupCallback;
        self.head = &c.group;
        _ = self.remaining.fetchAdd(1, .monotonic);
    }

    fn groupCallback(loop: *Loop, completion: *Completion) void {
        const self: *Group = @ptrCast(@alignCast(completion.group.owner.?));

        // Race mode: first to clear the flag wins, cancels siblings.
        //
        // This MUST run before the `remaining` decrement below. With IOCP,
        // whose loops share one completion port, the children of a race group
        // can complete concurrently on different loops - e.g. the I/O on
        // whichever loop dequeued it and its timeout timer on the submitting
        // loop. Whichever thread drives
        // `remaining` to zero completes the group and wakes its waiter, which
        // frees the stack frame the Group (and the sibling completions) live on.
        // If we decremented first, that free could happen while this thread is
        // still walking `self.head` to cancel siblings -> use-after-free. By
        // cancelling before decrementing, `remaining` stays >= 1 for the duration
        // of this loop, so the frame cannot be freed until the final decrementer
        // runs - by which point every sibling cancellation has completed.
        if (self.race.swap(false, .acq_rel)) {
            var node = self.head;
            while (node) |n| {
                const next = n.next;
                const c: *Completion = @fieldParentPtr("group", n);
                if (c != completion) {
                    loop.cancel(c);
                }
                node = next;
            }
        }

        const prev = self.remaining.fetchSub(1, .acq_rel);
        if (prev == 1) {
            if (self.c.loadState().cancel_requested) {
                self.c.setError(error.Canceled);
            } else {
                self.c.setResult(.group, {});
            }
            loop.state.markCompleted(&self.c);
        }
    }

    pub fn getResult(self: *const Group) Error!void {
        return self.c.getResult(.group);
    }
};

pub const Timer = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    timeout: Timeout,
    /// Clock the `timeout`/`deadline` is measured against. Only the wall-clock
    /// clocks are valid for a timer; the CPU-time clocks are rejected when the
    /// timer is set. Defaults to `.awake` (monotonic), the historical behavior.
    clock: Clock = .awake,
    deadline: Timestamp = .zero,
    heap: HeapNode(Timer) = .{},
    /// The deadline the timer is due at, which `extend` moves later without
    /// the heap knowing; `deadline` is never after it. The scan that finds
    /// `deadline` passed re-inserts the timer at this one when it has not.
    /// `closed` while the timer is not armed, and from when it is committed
    /// to completing: a fire and an extension are decided by one CAS on this
    /// word. Absent where it would not be lock-free.
    extended: if (can_extend) std.atomic.Value(TimeInt) else void = if (can_extend) .init(closed) else {},

    pub const Error = Cancelable;

    pub const closed: TimeInt = 1 << (@bitSizeOf(TimeInt) - 1);

    /// 32-bit targets have no 64-bit atomics; `extend` always fails there.
    pub const can_extend = @bitSizeOf(usize) >= @bitSizeOf(TimeInt);

    /// Move an armed timer's deadline to `deadline`, a timestamp on its own
    /// clock, without taking the loop's timer lock. Only later: returns
    /// false, changing nothing, for an earlier deadline, or for a timer that
    /// is not armed or has already been committed to fire or to be canceled.
    /// A cancel requested before this but not yet processed still wins: the
    /// extension succeeds and the timer completes with `error.Canceled`.
    pub fn extend(timer: *Timer, deadline: Timestamp) bool {
        if (!can_extend) return false;
        var w = timer.extended.load(.monotonic);
        while (true) {
            if (w & closed != 0 or deadline.value < w or deadline.value & closed != 0) return false;
            w = timer.extended.cmpxchgWeak(w, deadline.value, .monotonic, .monotonic) orelse return true;
        }
    }

    pub fn init(timeout: Timeout) Timer {
        return .{
            .c = .init(.timer),
            .timeout = timeout,
        };
    }

    pub fn initClock(timeout: Timeout, clock: Clock) Timer {
        return .{
            .c = .init(.timer),
            .timeout = timeout,
            .clock = clock,
        };
    }

    pub fn getResult(self: *const Timer) Error!void {
        return self.c.getResult(.timer);
    }
};

pub const Async = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    pending: std.atomic.Value(Pending) = .init(.{ .disarmed = true }),

    pub const Error = Cancelable;

    pub const Pending = packed struct(u8) {
        /// Set by `notify`, cleared by the loop when it completes the handle.
        /// A notification that arrives while the handle is disarmed stays
        /// latched, and the next `add` completes the handle at once.
        notified: bool = false,
        /// Held by the `notify` that set `notified` on an armed handle, until
        /// it is done touching the loop, waker syscall included. The loop does
        /// not complete or disarm the handle while it is set: that is what
        /// would allow its owner to stop and deinit the loop, or free the
        /// handle. Implies `notified` and not `disarmed`.
        busy: bool = false,
        /// Not in a loop's async list: before the first `add`, and from when
        /// the loop completes, cancels, or is deinitialized under the handle
        /// until the next `add`. `notify` then only latches `notified`, and
        /// never touches the loop.
        disarmed: bool = true,
        _reserved: u5 = 0,

        /// `fetchAnd` mask clearing `busy`.
        pub const clear_busy: Pending = @bitCast(~@as(u8, @bitCast(Pending{ .busy = true, .disarmed = false })));
    };

    /// Construct with this or the field defaults; zeroed memory is an armed
    /// handle without a loop.
    pub fn init() Async {
        return .{
            .c = .init(.async),
        };
    }

    /// Notify the loop to wake up and complete this async handle. Safe to
    /// call from any thread, and from a signal handler, at any time while the
    /// `Async` itself is alive: concurrently with the loop completing the
    /// handle, with it being canceled, stopped, deinitialized, or re-added.
    pub fn notify(self: *Async) void {
        // Always an RMW, even when already notified: pairs with the RMWs the
        // loop takes the notification and arms the handle with, so either the
        // loop sees `notified`, or this sees the handle armed and, through the
        // acquire, the loop `add` published with `setLoop`.
        var old = self.pending.load(.monotonic);
        while (true) {
            // Only the notify that moves an armed handle to notified wakes
            // the loop and owns `busy`; any other sees `busy` as someone
            // else's.
            const waker = !old.notified and !old.disarmed;
            var new = old;
            if (!old.notified) {
                new.notified = true;
                new.busy = waker;
            }
            old = self.pending.cmpxchgWeak(old, new, .acq_rel, .monotonic) orelse {
                if (!waker) return;
                break;
            };
        }
        // We moved an armed handle to notified: wake its loop.
        self.c.getLoop().?.wakeAsync();
        // Release: a loop that reads `busy` clear sees this notify done with it.
        _ = self.pending.fetchAnd(Pending.clear_busy, .release);
    }

    pub fn getResult(self: *const Async) Error!void {
        return self.c.getResult(.async);
    }
};

pub const Work = struct {
    c: Completion,
    result_private_do_not_touch: void = {},

    func: *const fn (work: *Work) void,
    userdata: ?*anyopaque,

    completion_fn: ?*const fn (ctx: ?*anyopaque, work: *Work) void = null,
    completion_context: ?*anyopaque = null,
    state: std.atomic.Value(State) = std.atomic.Value(State).init(.pending),

    /// Optional token enabling cancellation of blocking syscalls made by `func`.
    /// When set, the worker binds it (`enter`/`exit`) around `func`, and
    /// `ThreadPool.cancel` signals it to interrupt an in-progress syscall.
    cancel_token: ?*os.syscall_cancel.Token = null,

    /// When set, the pool guarantees a worker will pick this job up: at submit it
    /// reuses an idle worker if one is free, and only spawns a new worker (beyond
    /// `max_threads` if needed) when idle workers can't cover every outstanding
    /// reserved job. The job goes to the front of the queue, so the spare worker
    /// takes it rather than an older regular job; reserved jobs are therefore
    /// LIFO among themselves. Used to honor std.Io's `concurrent` guarantee from a
    /// saturated pool without deadlocking — a job queued behind blocked workers
    /// that are themselves waiting on it. See issue #567. Also backs
    /// `blockInPlaceReserved` (#745).
    reserve_thread: bool = false,

    /// Intrusive link + membership key for the loop's cancel-resend list
    /// (`Loop.cancel_resend`). A canceled-but-still-blocked worker is added here
    /// so `tick` re-sends `SIGURG` until it acknowledges. `resend_key` is the
    /// public completion whose finalization removes this work from the list
    /// (== `&c` for a plain `.work` op, or the owning op's completion for a
    /// delegated file op); non-null means "in the list". Touched only on the
    /// owning loop's thread.
    resend_next: ?*Work = null,
    resend_key: ?*Completion = null,

    /// Optional hook fired when this work leaves the cancel-resend list (the
    /// worker acknowledged the cancel). Used by pool-direct work that is not a
    /// loop-managed completion — e.g. a blocking task — to drop the reference it
    /// held to keep the work alive across the resend window. Called once, on the
    /// loop thread, after the entry is unlinked. Null for loop-managed work.
    resend_release: ?*const fn (work: *Work) void = null,

    pub const Error = error{NoThreadPool} || Cancelable;

    pub const State = enum(u8) {
        pending,
        running,
        completed,
        canceled,
    };

    pub fn init(func: *const fn (work: *Work) void, userdata: ?*anyopaque) Work {
        return .{
            .c = .init(.work),
            .func = func,
            .userdata = userdata,
        };
    }

    pub fn getResult(self: *const Work) Error!void {
        return self.c.getResult(.work);
    }
};

pub const NetClose = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: Backend.NetHandle,

    pub const Error = Cancelable;

    pub fn init(handle: Backend.NetHandle) NetClose {
        return .{
            .c = .init(.net_close),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const NetClose) Error!void {
        return self.c.getResult(.net_close);
    }
};

pub const NetShutdown = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: Backend.NetHandle,
    how: net.ShutdownHow,

    pub const Error = net.ShutdownError || Cancelable;

    pub fn init(handle: Backend.NetHandle, how: net.ShutdownHow) NetShutdown {
        return .{
            .c = .init(.net_shutdown),
            .handle = handle,
            .how = how,
        };
    }

    pub fn getResult(self: *const NetShutdown) Error!void {
        return self.c.getResult(.net_shutdown);
    }
};

pub const NetOpen = struct {
    c: Completion,
    result_private_do_not_touch: Backend.NetHandle = undefined,
    domain: net.Domain,
    socket_type: net.Type,
    protocol: net.Protocol = .ip,
    flags: net.OpenFlags = .{ .nonblocking = true },

    pub const Error = net.OpenError || Cancelable;

    pub fn init(
        domain: net.Domain,
        socket_type: net.Type,
        protocol: net.Protocol,
        flags: net.OpenFlags,
    ) NetOpen {
        return .{
            .c = .init(.net_open),
            .domain = domain,
            .socket_type = socket_type,
            .protocol = protocol,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const NetOpen) Error!Backend.NetHandle {
        return self.c.getResult(.net_open);
    }
};

pub const NetBind = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: Backend.NetHandle,
    addr: *net.sockaddr,
    addr_len: *net.socklen_t,

    pub const Error = net.BindError || Cancelable;

    pub fn init(handle: Backend.NetHandle, addr: *net.sockaddr, addr_len: *net.socklen_t) NetBind {
        return .{
            .c = .init(.net_bind),
            .handle = handle,
            .addr = addr,
            .addr_len = addr_len,
        };
    }

    pub fn getResult(self: *const NetBind) Error!void {
        return self.c.getResult(.net_bind);
    }
};

pub const NetListen = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: Backend.NetHandle,
    backlog: u31,

    pub const Error = net.ListenError || Cancelable;

    pub fn init(handle: Backend.NetHandle, backlog: u31) NetListen {
        return .{
            .c = .init(.net_listen),
            .handle = handle,
            .backlog = backlog,
        };
    }

    pub fn getResult(self: *const NetListen) Error!void {
        return self.c.getResult(.net_listen);
    }
};

pub const NetConnect = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: if (@hasDecl(Backend, "NetConnectData")) Backend.NetConnectData else struct {} = .{},
    handle: Backend.NetHandle,
    addr: *const net.sockaddr,
    addr_len: net.socklen_t,

    pub const Error = net.ConnectError || Cancelable;

    pub fn init(handle: Backend.NetHandle, addr: *const net.sockaddr, addr_len: net.socklen_t) NetConnect {
        return .{
            .c = .init(.net_connect),
            .handle = handle,
            .addr = addr,
            .addr_len = addr_len,
        };
    }

    pub fn getResult(self: *const NetConnect) Error!void {
        return self.c.getResult(.net_connect);
    }
};

pub const NetAccept = struct {
    c: Completion,
    result_private_do_not_touch: Backend.NetHandle = undefined,
    internal: if (@hasDecl(Backend, "NetAcceptData")) Backend.NetAcceptData else struct {} = .{},
    handle: Backend.NetHandle,
    addr: ?*net.sockaddr,
    addr_len: ?*net.socklen_t,
    flags: net.OpenFlags = .{ .nonblocking = true },

    pub const Error = net.AcceptError || Cancelable;

    pub fn init(
        handle: Backend.NetHandle,
        addr: ?*net.sockaddr,
        addr_len: ?*net.socklen_t,
    ) NetAccept {
        return .{
            .c = .init(.net_accept),
            .handle = handle,
            .addr = addr,
            .addr_len = addr_len,
        };
    }

    pub fn getResult(self: *const NetAccept) Error!Backend.NetHandle {
        return self.c.getResult(.net_accept);
    }
};

pub const NetRecv = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: if (@hasDecl(Backend, "NetRecvData")) Backend.NetRecvData else struct {} = .{},
    handle: Backend.NetHandle,
    buffers: ReadBuf,
    flags: net.RecvFlags,

    pub const Error = net.RecvError || Cancelable;

    pub fn init(handle: Backend.NetHandle, buffer: ReadBuf, flags: net.RecvFlags) NetRecv {
        return .{
            .c = .init(.net_recv),
            .handle = handle,
            .buffers = buffer,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const NetRecv) Error!usize {
        return self.c.getResult(.net_recv);
    }
};

pub const NetSend = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: if (@hasDecl(Backend, "NetSendData")) Backend.NetSendData else struct {} = .{},
    handle: Backend.NetHandle,
    buffer: WriteBuf,
    flags: net.SendFlags,

    pub const Error = net.SendError || Cancelable;

    pub fn init(handle: Backend.NetHandle, buffer: WriteBuf, flags: net.SendFlags) NetSend {
        return .{
            .c = .init(.net_send),
            .handle = handle,
            .buffer = buffer,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const NetSend) Error!usize {
        return self.c.getResult(.net_send);
    }
};

/// Transfer the contents of a file to a socket ("sendfile").
///
/// Backends that advertise `net_send_file` handle this natively (e.g. io_uring
/// splice). Otherwise the loop drives a generic read/write callback loop using
/// the `Fallback` state below: read a chunk from the file into `buf`, send it to
/// the socket, repeat until EOF or `remaining` is exhausted. Socket short-writes
/// drain the remaining buffer before the next read.
///
/// An error or cancel that ends the op after some bytes were sent finishes it
/// with that count instead, since those bytes can't be taken back; a caller
/// that tries again from there gets the error, with nothing sent.
pub const NetSendFile = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,

    /// Destination socket.
    handle: Backend.NetHandle,
    /// Source file.
    file: fs.fd_t,
    /// Current read offset into the file.
    offset: u64,
    /// Bytes still allowed to send (use `maxInt(usize)` for the whole file).
    remaining: usize,
    /// Up to two scratch buffers borrowed from the caller for the generic
    /// fallback loop. If both are non-empty the loop double-buffers (read into
    /// one while sending the other); if only one is non-empty it runs a serial
    /// read-then-send loop. The two buffers may differ in size (e.g. the
    /// writer's buffer and the reader's buffer). Unused by native backends, so
    /// both can be empty.
    bufs: [2][]u8,

    internal: BackendOpData(.net_send_file, "NetSendFileData") = .{},
    fallback: if (Backend.capability(.net_send_file) != .yes) Fallback else struct {} = .{},
    route: RouteData(.net_send_file) = .none,

    /// State for the generic read/write loop. Unused by native backends.
    pub const Fallback = struct {
        read: FileRead = undefined,
        send: NetSend = undefined,
        /// Two ping-pong transfer buffers (userspace equivalent of the splice
        /// pipe). One is filled by a read while the other is drained by a send.
        /// Derived from the caller's buffers by `netSendFileStart`; an empty
        /// `bufs[1]` means a single-buffer serial loop.
        bufs: [2][]u8 = .{ &.{}, &.{} },
        /// Bytes available in each buffer (0 = empty/free).
        filled: [2]usize = .{ 0, 0 },
        /// Drain cursor within the buffer currently being sent.
        sent: [2]usize = .{ 0, 0 },
        /// Next buffer index to read into / send from (both alternate 0,1,0,1
        /// from the same start, preserving send order).
        next_read: u1 = 0,
        next_send: u1 = 0,
        /// Index of the buffer with a read / send currently in flight.
        reading: ?u1 = null,
        sending: ?u1 = null,
        /// Set once the source file is exhausted.
        eof: bool = false,
        /// Bytes still allowed to be read from the file (the limit).
        read_remaining: usize = 0,
        /// Total bytes sent so far (the operation result).
        total: usize = 0,
        /// First error (or cancel) seen; parked until the sibling op drains.
        pending_err: ?anyerror = null,
        read_iov: [1]os.iovec = undefined,
        send_iov: [1]os.iovec_const = undefined,
    };

    pub const Error = (net.SendError || fs.FileReadError) || Cancelable || error{
        /// The backend cannot send the file with the buffers given, which
        /// depends on the backend; both empty is enough on some. Nothing was
        /// sent, and the caller can copy the file itself.
        Unimplemented,
    };

    /// Set the result of a native sendfile that ends early (failed, canceled,
    /// or unable to wait) to the bytes it already sent, if it sent any, and
    /// return whether it did. The caller sets the outcome otherwise.
    pub fn finishPartial(self: *NetSendFile) bool {
        if (comptime @hasField(@TypeOf(self.internal), "sent")) {
            if (self.internal.sent > 0) {
                self.c.setResult(.net_send_file, self.internal.sent);
                return true;
            }
        }
        return false;
    }

    /// `bufs` are borrowed for the generic fallback loop and must outlive the
    /// operation. Provide two non-empty buffers for double-buffering, or one
    /// for a serial loop. Native backends ignore `bufs`, so both can be empty.
    pub fn init(handle: Backend.NetHandle, file: fs.fd_t, offset: u64, limit: usize, bufs: [2][]u8) NetSendFile {
        return .{
            .c = .init(.net_send_file),
            .handle = handle,
            .file = file,
            .offset = offset,
            .remaining = limit,
            .bufs = bufs,
        };
    }

    pub fn getResult(self: *const NetSendFile) Error!usize {
        return self.c.getResult(.net_send_file);
    }
};

pub const NetRecvFrom = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: if (@hasDecl(Backend, "NetRecvFromData")) Backend.NetRecvFromData else struct {} = .{},
    handle: Backend.NetHandle,
    buffer: ReadBuf,
    flags: net.RecvFlags,
    addr: ?*net.sockaddr,
    addr_len: ?*net.socklen_t,

    pub const Error = net.RecvError || Cancelable;

    pub fn init(
        handle: Backend.NetHandle,
        buffer: ReadBuf,
        flags: net.RecvFlags,
        addr: ?*net.sockaddr,
        addr_len: ?*net.socklen_t,
    ) NetRecvFrom {
        return .{
            .c = .init(.net_recvfrom),
            .handle = handle,
            .buffer = buffer,
            .flags = flags,
            .addr = addr,
            .addr_len = addr_len,
        };
    }

    pub fn getResult(self: *const NetRecvFrom) Error!usize {
        return self.c.getResult(.net_recvfrom);
    }
};

pub const NetSendTo = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: if (@hasDecl(Backend, "NetSendToData")) Backend.NetSendToData else struct {} = .{},
    handle: Backend.NetHandle,
    buffer: WriteBuf,
    flags: net.SendFlags,
    addr: *const net.sockaddr,
    addr_len: net.socklen_t,

    pub const Error = net.SendError || Cancelable;

    pub fn init(
        handle: Backend.NetHandle,
        buffer: WriteBuf,
        flags: net.SendFlags,
        addr: *const net.sockaddr,
        addr_len: net.socklen_t,
    ) NetSendTo {
        return .{
            .c = .init(.net_sendto),
            .handle = handle,
            .buffer = buffer,
            .flags = flags,
            .addr = addr,
            .addr_len = addr_len,
        };
    }

    pub fn getResult(self: *const NetSendTo) Error!usize {
        return self.c.getResult(.net_sendto);
    }
};

pub const NetRecvMsg = struct {
    c: Completion,
    result_private_do_not_touch: net.RecvMsgResult = undefined,
    internal: if (@hasDecl(Backend, "NetRecvMsgData")) Backend.NetRecvMsgData else struct {} = .{},
    handle: Backend.NetHandle,
    data: ReadBuf,
    flags: net.RecvFlags,
    addr: ?*net.sockaddr,
    addr_len: ?*net.socklen_t,
    control: ?[]u8,

    pub const Error = net.RecvError || Cancelable;
    pub const Result = net.RecvMsgResult;

    pub fn init(
        handle: Backend.NetHandle,
        data: ReadBuf,
        flags: net.RecvFlags,
        addr: ?*net.sockaddr,
        addr_len: ?*net.socklen_t,
        control: ?[]u8,
    ) NetRecvMsg {
        return .{
            .c = .init(.net_recvmsg),
            .handle = handle,
            .data = data,
            .flags = flags,
            .addr = addr,
            .addr_len = addr_len,
            .control = control,
        };
    }

    pub fn getResult(self: *const NetRecvMsg) Error!Result {
        return self.c.getResult(.net_recvmsg);
    }
};

pub const NetRecvMmsg = struct {
    c: Completion,
    result_private_do_not_touch: u32 = undefined,
    internal: if (@hasDecl(Backend, "NetRecvMmsgData")) Backend.NetRecvMmsgData else struct {} = .{},
    handle: Backend.NetHandle,
    slots: []Slot,
    flags: net.RecvFlags,
    drained: bool = false,
    /// Set when the first slot was received on its own and receiving the
    /// rest failed. The messages are the result, so the error is kept here;
    /// the socket may not report it again.
    drain_error: ?net.RecvError = null,

    pub const Error = net.RecvError || Cancelable;
    pub const Result = u32;

    pub const Slot = struct {
        data: []u8,
        received_len: u32 = 0,
        addr: net.sockaddr.storage = undefined,
        addr_len: net.socklen_t = @sizeOf(net.sockaddr.storage),
        msg_flags: u32 = 0,
    };

    pub fn init(
        handle: Backend.NetHandle,
        slots: []Slot,
        flags: net.RecvFlags,
    ) NetRecvMmsg {
        return .{
            .c = .init(.net_recvmmsg),
            .handle = handle,
            .slots = slots,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const NetRecvMmsg) Error!Result {
        return self.c.getResult(.net_recvmmsg);
    }

    const max_batch = 64;

    pub fn recvFromSlots(self: *NetRecvMmsg) net.RecvError!u32 {
        const flags: net.RecvFlags = .{
            .peek = self.flags.peek,
            .oob = self.flags.oob,
            .trunc = self.flags.trunc,
            .dontwait = true,
        };
        if (net.has_recvmmsg) {
            const batch_len: u32 = @intCast(@min(self.slots.len, max_batch));
            var msgvec: [max_batch]net.mmsghdr = undefined;
            var iovecs: [max_batch]net.iovec = undefined;
            for (0..batch_len) |i| {
                iovecs[i] = net.iovecFromSlice(self.slots[i].data);
                msgvec[i] = .{
                    .hdr = .{
                        .name = @ptrCast(&self.slots[i].addr),
                        .namelen = self.slots[i].addr_len,
                        .iov = (&iovecs[i])[0..1].ptr,
                        .iovlen = 1,
                        .control = null,
                        .controllen = 0,
                        .flags = 0,
                    },
                    .len = 0,
                };
            }
            const n = net.recvmmsg(self.handle, &msgvec, batch_len, flags) catch |err| switch (err) {
                error.Unexpected => return recvSingleFromSlot(self.handle, &self.slots[0], flags),
                else => |e| return e,
            };
            for (0..n) |i| {
                self.slots[i].received_len = @intCast(msgvec[i].len);
                self.slots[i].addr_len = msgvec[i].hdr.namelen;
                self.slots[i].msg_flags = msgvec[i].hdr.flags;
            }
            self.drained = true;
            return n;
        }
        return recvSingleFromSlot(self.handle, &self.slots[0], flags);
    }

    fn recvSingleFromSlot(handle: Backend.NetHandle, slot: *Slot, flags: net.RecvFlags) net.RecvError!u32 {
        var iov = net.iovecFromSlice(slot.data);
        const result = try net.recvmsg(handle, (&iov)[0..1], flags, @ptrCast(&slot.addr), &slot.addr_len, null);
        slot.received_len = @intCast(result.len);
        slot.msg_flags = result.flags;
        return 1;
    }
};

pub const NetSendMsg = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: if (@hasDecl(Backend, "NetSendMsgData")) Backend.NetSendMsgData else struct {} = .{},
    handle: Backend.NetHandle,
    data: WriteBuf,
    flags: net.SendFlags,
    addr: ?*const net.sockaddr,
    addr_len: net.socklen_t,
    control: ?[]const u8,

    pub const Error = net.SendError || Cancelable;

    pub fn init(
        handle: Backend.NetHandle,
        data: WriteBuf,
        flags: net.SendFlags,
        addr: ?*const net.sockaddr,
        addr_len: net.socklen_t,
        control: ?[]const u8,
    ) NetSendMsg {
        return .{
            .c = .init(.net_sendmsg),
            .handle = handle,
            .data = data,
            .flags = flags,
            .addr = addr,
            .addr_len = addr_len,
            .control = control,
        };
    }

    pub fn getResult(self: *const NetSendMsg) Error!usize {
        return self.c.getResult(.net_sendmsg);
    }
};

/// Sends a batch of messages, each with its own address and control data. The
/// result is how many went out, counted from the first slot, and may fall short
/// of `slots.len` whenever the socket stops taking messages; the caller
/// re-submits the rest. Without sendmmsg, a completion sends one message.
pub const NetSendMmsg = struct {
    c: Completion,
    result_private_do_not_touch: u32 = undefined,
    internal: if (@hasDecl(Backend, "NetSendMmsgData")) Backend.NetSendMmsgData else struct {} = .{},
    handle: Backend.NetHandle,
    slots: []Slot,
    flags: net.SendFlags,

    pub const Error = net.SendError || Cancelable;
    pub const Result = u32;

    pub const Slot = struct {
        data: []const u8,
        addr: ?*const net.sockaddr = null,
        addr_len: net.socklen_t = 0,
        control: ?[]const u8 = null,
        sent_len: usize = 0,
    };

    pub fn init(
        handle: Backend.NetHandle,
        slots: []Slot,
        flags: net.SendFlags,
    ) NetSendMmsg {
        std.debug.assert(slots.len > 0);
        return .{
            .c = .init(.net_sendmmsg),
            .handle = handle,
            .slots = slots,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const NetSendMmsg) Error!Result {
        return self.c.getResult(.net_sendmmsg);
    }

    const max_batch = 64;

    /// Sends from the start of `slots` without waiting, in a single syscall,
    /// and fills in `sent_len` for each message that went out.
    pub fn sendSlots(handle: Backend.NetHandle, slots: []Slot, flags: net.SendFlags) net.SendError!u32 {
        if (!net.has_sendmmsg) {
            const slot = &slots[0];
            const iov = net.iovecConstFromSlice(slot.data);
            slot.sent_len = try net.sendmsg(handle, (&iov)[0..1], flags, slot.addr, slot.addr_len, slot.control);
            return 1;
        }
        const batch_len: u32 = @intCast(@min(slots.len, max_batch));
        var msgvec: [max_batch]net.mmsghdr = undefined;
        var iovecs: [max_batch]net.iovec_const = undefined;
        for (slots[0..batch_len], 0..) |slot, i| {
            iovecs[i] = net.iovecConstFromSlice(slot.data);
            msgvec[i] = .{
                .hdr = .{
                    .name = @ptrCast(@constCast(slot.addr)),
                    .namelen = slot.addr_len,
                    .iov = @ptrCast(&iovecs[i]),
                    .iovlen = 1,
                    .control = if (slot.control) |ctl| @constCast(ctl.ptr) else null,
                    .controllen = if (slot.control) |ctl| @intCast(ctl.len) else 0,
                    .flags = 0,
                },
                .len = 0,
            };
        }
        const n = try net.sendmmsg(handle, &msgvec, batch_len, flags);
        for (slots[0..n], msgvec[0..n]) |*slot, msg| slot.sent_len = @intCast(msg.len);
        return n;
    }
};

/// How a streaming (current-position) read or write on a handle is carried
/// out. Decided when zio opens the handle, or by probing a handle it did not
/// open the first time a streaming op is submitted on it.
pub const StreamingRoute = enum(u8) {
    /// A non-seekable handle (pipe, socket, tty) the event loop drives: by
    /// readiness on POSIX, by an overlapped operation at offset zero on IOCP.
    pollable,
    /// A seekable file the event loop drives itself at the file's own position.
    /// Only the IOCP backend produces it, for files it opened and associated
    /// with its completion port; other backends send seekable files to the
    /// thread pool.
    loop_file,
    /// Blocking read/write on the thread pool: seekable files on backends
    /// without a native path for them, and handles the loop cannot drive, such
    /// as inherited standard handles on Windows.
    thread_pool,
};

/// Result of a file open/create: the new fd plus its streaming route. The
/// route is determined when the backend opens the file via the thread pool
/// (`thread_pool` on backends with a native open), letting callers seed
/// streaming ops without re-probing.
pub const FileOpenResult = struct {
    fd: fs.fd_t,
    streaming_route: StreamingRoute = .thread_pool,
};

/// State for file/dir operations delegated to the thread pool. This is Loop
/// fallback state, deliberately separate from a backend's `internal` scratch.
/// `linked_context.linked` back-points to the owning Completion, so worker
/// callbacks and the cancel-resend machinery need no per-operation container
/// layout knowledge.
pub const DelegatedWork = struct {
    work: Work = undefined,
    linked_context: Loop.LinkedWorkContext = undefined,
    /// Bound by the worker (`enter`/`exit`) around the syscall; signaled on
    /// cancel. See `os.syscall_cancel`. The cancel-resend linkage now lives on
    /// the embedded `work` (see `Work.resend_next`/`resend_key`), keyed on
    /// `linked_context.linked` so it is reachable generically from a completion.
    token: os.syscall_cancel.Token = .{},
};

fn BackendOpData(comptime op: Op, comptime decl_name: []const u8) type {
    if (Backend.capability(op) == .no) return struct {};
    if (@hasDecl(Backend, decl_name)) return @field(Backend, decl_name);
    return struct {};
}

fn LinkedWorkData(comptime op: Op) type {
    return if (Backend.capability(op) != .yes) DelegatedWork else struct {};
}

fn RouteData(comptime op: Op) type {
    return if (Backend.capability(op) == .maybe) ExecutionRoute else NoRoute;
}

pub const FileOpen = struct {
    c: Completion,
    result_private_do_not_touch: FileOpenResult = undefined,
    internal: BackendOpData(.file_open, "FileOpenData") = .{},
    linked_work: LinkedWorkData(.file_open) = .{},
    route: RouteData(.file_open) = .none,
    dir: fs.fd_t,
    path: []const u8,
    flags: fs.FileOpenFlags,

    pub const Error = fs.FileOpenError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, flags: fs.FileOpenFlags) FileOpen {
        return .{
            .c = .init(.file_open),
            .dir = dir,
            .path = path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileOpen) Error!FileOpenResult {
        return self.c.getResult(.file_open);
    }
};

pub const FileCreate = struct {
    c: Completion,
    result_private_do_not_touch: FileOpenResult = undefined,
    internal: BackendOpData(.file_create, "FileCreateData") = .{},
    linked_work: LinkedWorkData(.file_create) = .{},
    route: RouteData(.file_create) = .none,
    dir: fs.fd_t,
    path: []const u8,
    flags: fs.FileCreateFlags,

    pub const Error = fs.FileOpenError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, flags: fs.FileCreateFlags) FileCreate {
        return .{
            .c = .init(.file_create),
            .dir = dir,
            .path = path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileCreate) Error!FileOpenResult {
        return self.c.getResult(.file_create);
    }
};

pub const FileClose = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_close, "FileCloseData") = .{},
    linked_work: LinkedWorkData(.file_close) = .{},
    route: RouteData(.file_close) = .none,
    handle: fs.fd_t,

    pub const Error = fs.FileCloseError || Cancelable;

    pub fn init(handle: fs.fd_t) FileClose {
        return .{
            .c = .init(.file_close),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const FileClose) Error!void {
        return self.c.getResult(.file_close);
    }
};

pub const FileRead = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.file_read, "FileReadData") = .{},
    linked_work: LinkedWorkData(.file_read) = .{},
    route: RouteData(.file_read) = .none,
    handle: fs.fd_t,
    buffer: ReadBuf,
    offset: u64,

    pub const Error = fs.FileReadError || Cancelable;

    pub fn init(handle: fs.fd_t, buffer: ReadBuf, offset: u64) FileRead {
        return .{
            .c = .init(.file_read),
            .handle = handle,
            .buffer = buffer,
            .offset = offset,
        };
    }

    pub fn getResult(self: *const FileRead) Error!usize {
        return self.c.getResult(.file_read);
    }
};

pub const FileWrite = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.file_write, "FileWriteData") = .{},
    linked_work: LinkedWorkData(.file_write) = .{},
    route: RouteData(.file_write) = .none,
    handle: fs.fd_t,
    buffer: WriteBuf,
    offset: u64,

    pub const Error = fs.FileWriteError || Cancelable;

    pub fn init(handle: fs.fd_t, buffer: WriteBuf, offset: u64) FileWrite {
        return .{
            .c = .init(.file_write),
            .handle = handle,
            .buffer = buffer,
            .offset = offset,
        };
    }

    pub fn getResult(self: *const FileWrite) Error!usize {
        return self.c.getResult(.file_write);
    }
};

pub const FileReadStreaming = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.file_read_streaming, "FileReadStreamingData") = .{},
    linked_work: LinkedWorkData(.file_read_streaming) = .{},
    route: RouteData(.file_read_streaming) = .none,
    handle: fs.fd_t,
    buffer: ReadBuf,
    /// How the operation reaches the OS. `null` until classified by capability
    /// resolution on first submission. Callers may seed a value they know from
    /// opening the handle to skip re-classification.
    streaming_route: ?StreamingRoute = null,

    pub const Error = fs.FileReadError || Cancelable;

    pub fn init(handle: fs.fd_t, buffer: ReadBuf) FileReadStreaming {
        return .{
            .c = .init(.file_read_streaming),
            .handle = handle,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const FileReadStreaming) Error!usize {
        return self.c.getResult(.file_read_streaming);
    }
};

/// A write at the handle's current position, for pipes, terminals and other
/// streaming handles.
///
/// Writing to a pipe whose read end is closed raises `SIGPIPE`, which kills the
/// process unless it is ignored or handled. `Runtime` installs a handler for as
/// long as it exists; programs that use `ev.Loop` without a `Runtime` must
/// ignore or handle `SIGPIPE` themselves. The write then fails with
/// `error.BrokenPipe`.
pub const FileWriteStreaming = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.file_write_streaming, "FileWriteStreamingData") = .{},
    linked_work: LinkedWorkData(.file_write_streaming) = .{},
    route: RouteData(.file_write_streaming) = .none,
    handle: fs.fd_t,
    buffer: WriteBuf,
    /// How the operation reaches the OS. `null` until classified by capability
    /// resolution on first submission. Callers may seed a value they know from
    /// opening the handle to skip re-classification.
    streaming_route: ?StreamingRoute = null,

    pub const Error = fs.FileWriteError || Cancelable;

    pub fn init(handle: fs.fd_t, buffer: WriteBuf) FileWriteStreaming {
        return .{
            .c = .init(.file_write_streaming),
            .handle = handle,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const FileWriteStreaming) Error!usize {
        return self.c.getResult(.file_write_streaming);
    }
};

pub const FileSync = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_sync, "FileSyncData") = .{},
    linked_work: LinkedWorkData(.file_sync) = .{},
    route: RouteData(.file_sync) = .none,
    handle: fs.fd_t,
    flags: fs.FileSyncFlags,

    pub const Error = fs.FileSyncError || Cancelable;

    pub fn init(handle: fs.fd_t, flags: fs.FileSyncFlags) FileSync {
        return .{
            .c = .init(.file_sync),
            .handle = handle,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileSync) Error!void {
        return self.c.getResult(.file_sync);
    }
};

pub const FileSyncRange = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_sync_range, "FileSyncRangeData") = .{},
    linked_work: LinkedWorkData(.file_sync_range) = .{},
    route: RouteData(.file_sync_range) = .none,
    handle: fs.fd_t,
    offset: u64,
    len: u64,
    flags: fs.FileSyncRangeFlags,

    pub const Error = fs.FileSyncRangeError || Cancelable;

    pub fn init(handle: fs.fd_t, offset: u64, len: u64, flags: fs.FileSyncRangeFlags) FileSyncRange {
        return .{
            .c = .init(.file_sync_range),
            .handle = handle,
            .offset = offset,
            .len = len,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileSyncRange) Error!void {
        return self.c.getResult(.file_sync_range);
    }
};

pub const FileSetSize = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_set_size, "FileSetSizeData") = .{},
    linked_work: LinkedWorkData(.file_set_size) = .{},
    route: RouteData(.file_set_size) = .none,
    handle: fs.fd_t,
    length: u64,

    pub const Error = fs.FileSetSizeError || Cancelable;

    pub fn init(handle: fs.fd_t, length: u64) FileSetSize {
        return .{
            .c = .init(.file_set_size),
            .handle = handle,
            .length = length,
        };
    }

    pub fn getResult(self: *const FileSetSize) Error!void {
        return self.c.getResult(.file_set_size);
    }
};

pub const FileSetPermissions = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_set_permissions, "FileSetPermissionsData") = .{},
    linked_work: LinkedWorkData(.file_set_permissions) = .{},
    route: RouteData(.file_set_permissions) = .none,
    handle: fs.fd_t,
    mode: fs.mode_t,

    pub const Error = fs.FileSetPermissionsError || Cancelable;

    pub fn init(handle: fs.fd_t, mode: fs.mode_t) FileSetPermissions {
        return .{
            .c = .init(.file_set_permissions),
            .handle = handle,
            .mode = mode,
        };
    }

    pub fn getResult(self: *const FileSetPermissions) Error!void {
        return self.c.getResult(.file_set_permissions);
    }
};

pub const FileSetOwner = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_set_owner, "FileSetOwnerData") = .{},
    linked_work: LinkedWorkData(.file_set_owner) = .{},
    route: RouteData(.file_set_owner) = .none,
    handle: fs.fd_t,
    uid: ?fs.uid_t,
    gid: ?fs.gid_t,

    pub const Error = fs.FileSetOwnerError || Cancelable;

    pub fn init(handle: fs.fd_t, uid: ?fs.uid_t, gid: ?fs.gid_t) FileSetOwner {
        return .{
            .c = .init(.file_set_owner),
            .handle = handle,
            .uid = uid,
            .gid = gid,
        };
    }

    pub fn getResult(self: *const FileSetOwner) Error!void {
        return self.c.getResult(.file_set_owner);
    }
};

pub const FileSetTimestamps = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_set_timestamps, "FileSetTimestampsData") = .{},
    linked_work: LinkedWorkData(.file_set_timestamps) = .{},
    route: RouteData(.file_set_timestamps) = .none,
    handle: fs.fd_t,
    timestamps: fs.FileTimestamps,

    pub const Error = fs.FileSetTimestampsError || Cancelable;

    pub fn init(handle: fs.fd_t, timestamps: fs.FileTimestamps) FileSetTimestamps {
        return .{
            .c = .init(.file_set_timestamps),
            .handle = handle,
            .timestamps = timestamps,
        };
    }

    pub fn getResult(self: *const FileSetTimestamps) Error!void {
        return self.c.getResult(.file_set_timestamps);
    }
};

pub const DirSetPermissions = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_set_permissions, "DirSetPermissionsData") = .{},
    linked_work: LinkedWorkData(.dir_set_permissions) = .{},
    route: RouteData(.dir_set_permissions) = .none,
    handle: fs.fd_t,
    mode: fs.mode_t,

    pub const Error = fs.FileSetPermissionsError || Cancelable;

    pub fn init(handle: fs.fd_t, mode: fs.mode_t) DirSetPermissions {
        return .{
            .c = .init(.dir_set_permissions),
            .handle = handle,
            .mode = mode,
        };
    }

    pub fn getResult(self: *const DirSetPermissions) Error!void {
        return self.c.getResult(.dir_set_permissions);
    }
};

pub const DirSetOwner = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_set_owner, "DirSetOwnerData") = .{},
    linked_work: LinkedWorkData(.dir_set_owner) = .{},
    route: RouteData(.dir_set_owner) = .none,
    handle: fs.fd_t,
    uid: ?fs.uid_t,
    gid: ?fs.gid_t,

    pub const Error = fs.FileSetOwnerError || Cancelable;

    pub fn init(handle: fs.fd_t, uid: ?fs.uid_t, gid: ?fs.gid_t) DirSetOwner {
        return .{
            .c = .init(.dir_set_owner),
            .handle = handle,
            .uid = uid,
            .gid = gid,
        };
    }

    pub fn getResult(self: *const DirSetOwner) Error!void {
        return self.c.getResult(.dir_set_owner);
    }
};

pub const DirSetFilePermissions = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_set_file_permissions, "DirSetFilePermissionsData") = .{},
    linked_work: LinkedWorkData(.dir_set_file_permissions) = .{},
    route: RouteData(.dir_set_file_permissions) = .none,
    dir: fs.fd_t,
    path: []const u8,
    mode: fs.mode_t,
    flags: fs.PathSetFlags,

    pub const Error = fs.FileSetPermissionsError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, mode: fs.mode_t, flags: fs.PathSetFlags) DirSetFilePermissions {
        return .{
            .c = .init(.dir_set_file_permissions),
            .dir = dir,
            .path = path,
            .mode = mode,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirSetFilePermissions) Error!void {
        return self.c.getResult(.dir_set_file_permissions);
    }
};

pub const DirSetFileOwner = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_set_file_owner, "DirSetFileOwnerData") = .{},
    linked_work: LinkedWorkData(.dir_set_file_owner) = .{},
    route: RouteData(.dir_set_file_owner) = .none,
    dir: fs.fd_t,
    path: []const u8,
    uid: ?fs.uid_t,
    gid: ?fs.gid_t,
    flags: fs.PathSetFlags,

    pub const Error = fs.FileSetOwnerError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, uid: ?fs.uid_t, gid: ?fs.gid_t, flags: fs.PathSetFlags) DirSetFileOwner {
        return .{
            .c = .init(.dir_set_file_owner),
            .dir = dir,
            .path = path,
            .uid = uid,
            .gid = gid,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirSetFileOwner) Error!void {
        return self.c.getResult(.dir_set_file_owner);
    }
};

pub const DirSetFileTimestamps = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_set_file_timestamps, "DirSetFileTimestampsData") = .{},
    linked_work: LinkedWorkData(.dir_set_file_timestamps) = .{},
    route: RouteData(.dir_set_file_timestamps) = .none,
    dir: fs.fd_t,
    path: []const u8,
    timestamps: fs.FileTimestamps,
    flags: fs.PathSetFlags,

    pub const Error = fs.FileSetTimestampsError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, timestamps: fs.FileTimestamps, flags: fs.PathSetFlags) DirSetFileTimestamps {
        return .{
            .c = .init(.dir_set_file_timestamps),
            .dir = dir,
            .path = path,
            .timestamps = timestamps,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirSetFileTimestamps) Error!void {
        return self.c.getResult(.dir_set_file_timestamps);
    }
};

pub const DirSymLink = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_sym_link, "DirSymLinkData") = .{},
    linked_work: LinkedWorkData(.dir_sym_link) = .{},
    route: RouteData(.dir_sym_link) = .none,
    dir: fs.fd_t,
    target: []const u8,
    link_path: []const u8,
    flags: fs.SymLinkFlags,

    pub const Error = fs.SymLinkError || Cancelable;

    pub fn init(dir: fs.fd_t, target: []const u8, link_path: []const u8, flags: fs.SymLinkFlags) DirSymLink {
        return .{
            .c = .init(.dir_sym_link),
            .dir = dir,
            .target = target,
            .link_path = link_path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirSymLink) Error!void {
        return self.c.getResult(.dir_sym_link);
    }
};

pub const DirReadLink = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.dir_read_link, "DirReadLinkData") = .{},
    linked_work: LinkedWorkData(.dir_read_link) = .{},
    route: RouteData(.dir_read_link) = .none,
    dir: fs.fd_t,
    path: []const u8,
    buffer: []u8,

    pub const Error = fs.ReadLinkError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, buffer: []u8) DirReadLink {
        return .{
            .c = .init(.dir_read_link),
            .dir = dir,
            .path = path,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const DirReadLink) Error!usize {
        return self.c.getResult(.dir_read_link);
    }
};

pub const DirHardLink = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_hard_link, "DirHardLinkData") = .{},
    linked_work: LinkedWorkData(.dir_hard_link) = .{},
    route: RouteData(.dir_hard_link) = .none,
    old_dir: fs.fd_t,
    old_path: []const u8,
    new_dir: fs.fd_t,
    new_path: []const u8,
    flags: fs.HardLinkFlags,

    pub const Error = fs.HardLinkError || Cancelable;

    pub fn init(old_dir: fs.fd_t, old_path: []const u8, new_dir: fs.fd_t, new_path: []const u8, flags: fs.HardLinkFlags) DirHardLink {
        return .{
            .c = .init(.dir_hard_link),
            .old_dir = old_dir,
            .old_path = old_path,
            .new_dir = new_dir,
            .new_path = new_path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirHardLink) Error!void {
        return self.c.getResult(.dir_hard_link);
    }
};

pub const DirAccess = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_access, "DirAccessData") = .{},
    linked_work: LinkedWorkData(.dir_access) = .{},
    route: RouteData(.dir_access) = .none,
    dir: fs.fd_t,
    path: []const u8,
    flags: fs.AccessFlags,

    pub const Error = fs.DirAccessError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, flags: fs.AccessFlags) DirAccess {
        return .{
            .c = .init(.dir_access),
            .dir = dir,
            .path = path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirAccess) Error!void {
        return self.c.getResult(.dir_access);
    }
};

pub const DirRealPath = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.dir_real_path, "DirRealPathData") = .{},
    linked_work: LinkedWorkData(.dir_real_path) = .{},
    route: RouteData(.dir_real_path) = .none,
    fd: fs.fd_t,
    buffer: []u8,

    pub const Error = fs.DirRealPathError || Cancelable;

    pub fn init(fd: fs.fd_t, buffer: []u8) DirRealPath {
        return .{
            .c = .init(.dir_real_path),
            .fd = fd,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const DirRealPath) Error!usize {
        return self.c.getResult(.dir_real_path);
    }
};

pub const DirRealPathFile = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.dir_real_path_file, "DirRealPathFileData") = .{},
    linked_work: LinkedWorkData(.dir_real_path_file) = .{},
    route: RouteData(.dir_real_path_file) = .none,
    dir: fs.fd_t,
    path: []const u8,
    buffer: []u8,

    pub const Error = fs.DirRealPathFileError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, buffer: []u8) DirRealPathFile {
        return .{
            .c = .init(.dir_real_path_file),
            .dir = dir,
            .path = path,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const DirRealPathFile) Error!usize {
        return self.c.getResult(.dir_real_path_file);
    }
};

pub const FileRealPath = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.file_real_path, "FileRealPathData") = .{},
    linked_work: LinkedWorkData(.file_real_path) = .{},
    route: RouteData(.file_real_path) = .none,
    fd: fs.fd_t,
    buffer: []u8,

    pub const Error = fs.DirRealPathError || Cancelable;

    pub fn init(fd: fs.fd_t, buffer: []u8) FileRealPath {
        return .{
            .c = .init(.file_real_path),
            .fd = fd,
            .buffer = buffer,
        };
    }

    pub fn getResult(self: *const FileRealPath) Error!usize {
        return self.c.getResult(.file_real_path);
    }
};

pub const FileHardLink = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.file_hard_link, "FileHardLinkData") = .{},
    linked_work: LinkedWorkData(.file_hard_link) = .{},
    route: RouteData(.file_hard_link) = .none,
    fd: fs.fd_t,
    new_dir: fs.fd_t,
    new_path: []const u8,
    flags: fs.HardLinkFlags,

    pub const Error = fs.FileHardLinkError || Cancelable;

    pub fn init(fd: fs.fd_t, new_dir: fs.fd_t, new_path: []const u8, flags: fs.HardLinkFlags) FileHardLink {
        return .{
            .c = .init(.file_hard_link),
            .fd = fd,
            .new_dir = new_dir,
            .new_path = new_path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileHardLink) Error!void {
        return self.c.getResult(.file_hard_link);
    }
};

pub const DirCreateDir = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_create_dir, "DirCreateDirData") = .{},
    linked_work: LinkedWorkData(.dir_create_dir) = .{},
    route: RouteData(.dir_create_dir) = .none,
    dir: fs.fd_t,
    path: []const u8,
    mode: fs.mode_t,

    pub const Error = fs.DirCreateDirError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, mode: fs.mode_t) DirCreateDir {
        return .{
            .c = .init(.dir_create_dir),
            .dir = dir,
            .path = path,
            .mode = mode,
        };
    }

    pub fn getResult(self: *const DirCreateDir) Error!void {
        return self.c.getResult(.dir_create_dir);
    }
};

pub const DirRename = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_rename, "DirRenameData") = .{},
    linked_work: LinkedWorkData(.dir_rename) = .{},
    route: RouteData(.dir_rename) = .none,
    old_dir: fs.fd_t,
    old_path: []const u8,
    new_dir: fs.fd_t,
    new_path: []const u8,

    pub const Error = fs.DirRenameError || Cancelable;

    pub fn init(old_dir: fs.fd_t, old_path: []const u8, new_dir: fs.fd_t, new_path: []const u8) DirRename {
        return .{
            .c = .init(.dir_rename),
            .old_dir = old_dir,
            .old_path = old_path,
            .new_dir = new_dir,
            .new_path = new_path,
        };
    }

    pub fn getResult(self: *const DirRename) Error!void {
        return self.c.getResult(.dir_rename);
    }
};

pub const DirRenamePreserve = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_rename_preserve, "DirRenamePreserveData") = .{},
    linked_work: LinkedWorkData(.dir_rename_preserve) = .{},
    route: RouteData(.dir_rename_preserve) = .none,
    old_dir: fs.fd_t,
    old_path: []const u8,
    new_dir: fs.fd_t,
    new_path: []const u8,

    pub const Error = fs.DirRenamePreserveError || Cancelable;

    pub fn init(old_dir: fs.fd_t, old_path: []const u8, new_dir: fs.fd_t, new_path: []const u8) DirRenamePreserve {
        return .{
            .c = .init(.dir_rename_preserve),
            .old_dir = old_dir,
            .old_path = old_path,
            .new_dir = new_dir,
            .new_path = new_path,
        };
    }

    pub fn getResult(self: *const DirRenamePreserve) Error!void {
        return self.c.getResult(.dir_rename_preserve);
    }
};

pub const DirDeleteFile = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_delete_file, "DirDeleteFileData") = .{},
    linked_work: LinkedWorkData(.dir_delete_file) = .{},
    route: RouteData(.dir_delete_file) = .none,
    dir: fs.fd_t,
    path: []const u8,

    pub const Error = fs.DirDeleteFileError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8) DirDeleteFile {
        return .{
            .c = .init(.dir_delete_file),
            .dir = dir,
            .path = path,
        };
    }

    pub fn getResult(self: *const DirDeleteFile) Error!void {
        return self.c.getResult(.dir_delete_file);
    }
};

pub const DirDeleteDir = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_delete_dir, "DirDeleteDirData") = .{},
    linked_work: LinkedWorkData(.dir_delete_dir) = .{},
    route: RouteData(.dir_delete_dir) = .none,
    dir: fs.fd_t,
    path: []const u8,

    pub const Error = fs.DirDeleteDirError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8) DirDeleteDir {
        return .{
            .c = .init(.dir_delete_dir),
            .dir = dir,
            .path = path,
        };
    }

    pub fn getResult(self: *const DirDeleteDir) Error!void {
        return self.c.getResult(.dir_delete_dir);
    }
};

pub const FileSize = struct {
    c: Completion,
    result_private_do_not_touch: u64 = undefined,
    internal: BackendOpData(.file_size, "FileSizeData") = .{},
    linked_work: LinkedWorkData(.file_size) = .{},
    route: RouteData(.file_size) = .none,
    handle: fs.fd_t,

    pub const Error = fs.FileSizeError || Cancelable;

    pub fn init(handle: fs.fd_t) FileSize {
        return .{
            .c = .init(.file_size),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const FileSize) Error!u64 {
        return self.c.getResult(.file_size);
    }
};

pub const FileStat = struct {
    c: Completion,
    result_private_do_not_touch: fs.FileStatInfo = undefined,
    internal: BackendOpData(.file_stat, "FileStatData") = .{},
    linked_work: LinkedWorkData(.file_stat) = .{},
    route: RouteData(.file_stat) = .none,
    handle: fs.fd_t,
    path: ?[]const u8,
    flags: fs.FileStatFlags,

    pub const Error = fs.FileStatError || Cancelable;

    /// Initialize a file stat operation.
    /// If path is null, stats the file descriptor directly (fstat); `flags` is ignored.
    /// If path is provided, stats the file at path relative to handle (fstatat).
    pub fn init(handle: fs.fd_t, path: ?[]const u8, flags: fs.FileStatFlags) FileStat {
        return .{
            .c = .init(.file_stat),
            .handle = handle,
            .path = path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const FileStat) Error!fs.FileStatInfo {
        return self.c.getResult(.file_stat);
    }
};

pub const DirOpen = struct {
    c: Completion,
    result_private_do_not_touch: fs.fd_t = undefined,
    internal: BackendOpData(.dir_open, "DirOpenData") = .{},
    linked_work: LinkedWorkData(.dir_open) = .{},
    route: RouteData(.dir_open) = .none,
    dir: fs.fd_t,
    path: []const u8,
    flags: fs.DirOpenFlags,

    pub const Error = fs.DirOpenError || Cancelable;

    pub fn init(dir: fs.fd_t, path: []const u8, flags: fs.DirOpenFlags) DirOpen {
        return .{
            .c = .init(.dir_open),
            .dir = dir,
            .path = path,
            .flags = flags,
        };
    }

    pub fn getResult(self: *const DirOpen) Error!fs.fd_t {
        return self.c.getResult(.dir_open);
    }
};

pub const DirClose = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    internal: BackendOpData(.dir_close, "DirCloseData") = .{},
    linked_work: LinkedWorkData(.dir_close) = .{},
    route: RouteData(.dir_close) = .none,
    handle: fs.fd_t,

    pub const Error = Cancelable;

    pub fn init(handle: fs.fd_t) DirClose {
        return .{
            .c = .init(.dir_close),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const DirClose) Error!void {
        return self.c.getResult(.dir_close);
    }
};

pub const DirRead = struct {
    c: Completion,
    result_private_do_not_touch: usize = undefined,
    internal: BackendOpData(.dir_read, "DirReadData") = .{},
    linked_work: LinkedWorkData(.dir_read) = .{},
    route: RouteData(.dir_read) = .none,
    handle: fs.fd_t,
    buffer: []u8,
    restart: bool,

    pub const Error = fs.DirReadError || Cancelable;

    pub fn init(handle: fs.fd_t, buffer: []u8, restart: bool) DirRead {
        return .{
            .c = .init(.dir_read),
            .handle = handle,
            .buffer = buffer,
            .restart = restart,
        };
    }

    pub fn getResult(self: *const DirRead) Error!usize {
        return self.c.getResult(.dir_read);
    }
};

pub const NetPoll = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: Backend.NetHandle,
    event: Event,

    pub const Error = net.RecvError || Cancelable;

    /// Event to monitor for
    pub const Event = enum {
        recv,
        send,
    };

    pub fn init(handle: Backend.NetHandle, event: Event) NetPoll {
        return .{
            .c = .init(.net_poll),
            .handle = handle,
            .event = event,
        };
    }

    pub fn getResult(self: *const NetPoll) Error!void {
        return self.c.getResult(.net_poll);
    }
};

pub const PipePoll = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: fs.fd_t,
    event: Event,

    pub const Error = fs.FileReadError || fs.FileWriteError || Cancelable || error{
        /// The kernel refused to watch the descriptor for this event, so
        /// nothing tells when it is ready for it. Only the kqueue backend
        /// reports it, for a registration refused with `EINVAL`, as macOS does
        /// for `/dev/tty` and `/dev/null`.
        PollNotSupported,
    };

    /// Event to monitor for
    pub const Event = enum {
        read,
        write,
    };

    pub fn init(handle: fs.fd_t, event: Event) PipePoll {
        return .{
            .c = .init(.pipe_poll),
            .handle = handle,
            .event = event,
        };
    }

    pub fn getResult(self: *const PipePoll) Error!void {
        return self.c.getResult(.pipe_poll);
    }
};

pub const PipeCreate = struct {
    c: Completion,
    result_private_do_not_touch: [2]fs.fd_t = undefined,

    pub const Error = fs.PipeError || Cancelable;

    pub fn init() PipeCreate {
        return .{
            .c = .init(.pipe_create),
        };
    }

    pub fn getResult(self: *const PipeCreate) Error![2]fs.fd_t {
        return self.c.getResult(.pipe_create);
    }
};

pub const PipeClose = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    handle: fs.fd_t,

    pub const Error = fs.FileCloseError || Cancelable;

    pub fn init(handle: fs.fd_t) PipeClose {
        return .{
            .c = .init(.pipe_close),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const PipeClose) Error!void {
        return self.c.getResult(.pipe_close);
    }
};

pub const DeviceIoControl = if (builtin.os.tag == .windows) struct {
    c: Completion,
    result_private_do_not_touch: std.os.windows.IO_STATUS_BLOCK = undefined,
    internal: BackendOpData(.device_io_control, "DeviceIoControlData") = .{},
    linked_work: LinkedWorkData(.device_io_control) = .{},
    route: RouteData(.device_io_control) = .none,
    handle: fs.fd_t,
    code: std.os.windows.CTL_CODE,
    in: []const u8,
    out: []u8,

    pub const Result = std.os.windows.IO_STATUS_BLOCK;
    pub const Error = Cancelable;

    pub fn init(handle: fs.fd_t, code: std.os.windows.CTL_CODE, in: []const u8, out: []u8) DeviceIoControl {
        return .{
            .c = .init(.device_io_control),
            .handle = handle,
            .code = code,
            .in = in,
            .out = out,
        };
    }

    pub fn getResult(self: *const DeviceIoControl) Error!Result {
        return self.c.getResult(.device_io_control);
    }
} else struct {
    c: Completion,
    result_private_do_not_touch: i32 = undefined,
    internal: BackendOpData(.device_io_control, "DeviceIoControlData") = .{},
    linked_work: LinkedWorkData(.device_io_control) = .{},
    route: RouteData(.device_io_control) = .none,
    handle: fs.fd_t,
    code: u32,
    arg: ?*anyopaque,

    pub const Result = i32;
    pub const Error = Cancelable;

    pub fn init(handle: fs.fd_t, code: u32, arg: ?*anyopaque) DeviceIoControl {
        return .{
            .c = .init(.device_io_control),
            .handle = handle,
            .code = code,
            .arg = arg,
        };
    }

    pub fn getResult(self: *const DeviceIoControl) Error!Result {
        return self.c.getResult(.device_io_control);
    }
};

pub const MachPort = struct {
    c: Completion,
    result_private_do_not_touch: void = {},
    port: u32,

    pub const Error = error{Unexpected} || Cancelable;

    pub fn init(port: u32) MachPort {
        return .{
            .c = .init(.mach_port),
            .port = port,
        };
    }

    pub fn getResult(self: *const MachPort) Error!void {
        return self.c.getResult(.mach_port);
    }
};

pub const ProcessWait = struct {
    c: Completion,
    result_private_do_not_touch: ExitStatus = undefined,
    handle: ProcessHandle,
    internal: BackendOpData(.process_wait, "ProcessWaitData") = .{},
    linked_work: LinkedWorkData(.process_wait) = .{},
    route: RouteData(.process_wait) = .none,

    pub const ProcessHandle = switch (builtin.os.tag) {
        .windows => std.os.windows.HANDLE,
        else => posix.sys.pid_t,
    };

    pub const ExitStatus = struct {
        code: u8,
        signal: ?u8 = null,
    };

    pub const Error = error{ ProcessNotFound, SystemResources, Unexpected } || Cancelable;

    pub fn init(handle: ProcessHandle) ProcessWait {
        return .{
            .c = .init(.process_wait),
            .handle = handle,
        };
    }

    pub fn getResult(self: *const ProcessWait) Error!ExitStatus {
        return self.c.getResult(.process_wait);
    }
};
