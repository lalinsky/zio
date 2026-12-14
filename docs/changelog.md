# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Breaking

- `CompletionQueue.wait`, `waitTimeout`, and its select result (`CompletionQueue.Result`)
  can now return `error.Interrupted`, so exhaustive switches on their errors need a case
  for it. It is returned only after `CompletionQueue.interrupt` is called.

- `File.readStreaming` and `File.writeStreaming` now take a plain slice instead of
  `ev.ReadBuf`/`ev.WriteBuf`. `File.readBuf`, `File.writeBuf`, `File.readStreamingTimeout`,
  `File.writeStreamingTimeout` and the `ReadStreamingError`/`WriteStreamingError` sets are
  gone. Use `File.ReadError`/`File.WriteError`, the new vectored variants, or the
  `prep*` functions to build an `ev` operation directly. `File.Reader` and `File.Writer`
  still support `setTimeout`.

- `zio.fs.openFile` and `zio.fs.openDir` now take flags, like their `Dir` counterparts.

### Added

- Added `File.readStreamingVec` and `File.writeStreamingVec`, plus `File.writeAll` and
  `File.writeStreamingAll`, which loop over short writes.

- Added `zio.ambient_io`, a `std.Io` that needs no `Runtime`: it suspends when called from
  a task and blocks the thread otherwise.

- Added `File.seekTo`, `File.seekBy` and `File.getPos` for the position used by the
  streaming reads and writes, and `File.isTty`.

- Added advisory file locking: `File.lock`, `File.tryLock`, `File.unlock` and
  `File.downgradeLock`. `lock` waits by polling with a backoff, so it does not block the
  executor. The `std.Io` adapter now uses these.

- Added `Dir.readFileAlloc`, `Dir.readFileBuf`, `Dir.writeFile` and `Dir.createDirPath`
  (`mkdir -p`).

- Added `Dir.copyFile` and `zio.fs.copyFile`, which copy a file through a temporary file
  renamed into place, keeping the source's permission bits, with options to refuse
  overwriting and to sync the copy before it is published.

- Added cwd-relative `zio.fs` functions for the `Dir` path operations that lacked one:
  `readFileAlloc`, `readFileBuf`, `writeFile`, `createDirPath`, `renamePreserve`,
  `readLink`, `symLink`, `hardLink`, `realPath` (for `Dir.realPathFile`),
  `setFilePermissions`, `setFileOwner` and `setFileTimestamps`.

- On Windows, `SignalKind` now has `ctrl_c`, `ctrl_break`, `ctrl_close`, `ctrl_logoff` and
  `ctrl_shutdown`, with `interrupt` and `terminate` kept as aliases.

- Added `CompletionQueue.interrupt`, which makes the driver's current or next wait return
  `error.Interrupted`. It can be called from any task or thread, so another task can wake
  the driver, for example to have it cancel one of its operations, without parking an
  `ev.Async` in the queue. Added the `zio.Interruptible` error set.

### Changed

- Tasks are allocated with the runtime's allocator instead of a mutex-protected pool
  shared by all executors. With a general-purpose allocator that keeps per-thread caches
  (`std.heap.smp_allocator`, jemalloc), spawning a task is 15-25% faster with several
  executors, and the memory of finished tasks goes back to the allocator instead of
  staying in the pool until the runtime is deinitialized. A slow allocator passed to
  `Runtime.init` now affects every spawn.

- Tasks woken by I/O completions are scheduled as each completion is processed again,
  instead of as one batch per event loop poll with several idle executors woken at once.
  The batch left a small number of busy connections on too few executors (bulk sends on
  8 connections ran at about half the throughput on a 48-thread machine) and woke more
  executors than needed otherwise.

- DNS lookups on Linux and the BSDs now use a new built-in resolver by default with every
  backend. Set `RuntimeOptions.dns.custom_resolver` to `false` to use `getaddrinfo`.

- The built-in DNS resolver no longer caches answers or merges identical lookups.

- `zio.debug_io` suspends the calling task only for logging and printing; everything else
  blocks the calling thread, and it no longer opens sockets, runs anything concurrently or
  takes timeouts.

- On Linux (epoll), macOS and BSD, a socket is now watched by each executor that waits on
  it, so its I/O completes on the waiting task's executor instead of always on the executor
  that first waited on the socket.

- In the low-level `ev` API on Linux (epoll), macOS and BSD, `FileWriteStreaming` on a pipe
  now writes right away and waits for the pipe to become writable only when it is full,
  saving a poll on every write that fits. A write to a pipe whose read end is closed now
  raises `SIGPIPE`, as it already did with io_uring, instead of failing with
  `error.BrokenPipe` without writing. `Runtime` handles `SIGPIPE` for you; programs that
  use `ev.Loop` without a `Runtime` must ignore or handle it themselves.

- In the low-level `ev` API, a loop sharing a group on Linux (epoll), macOS and BSD no longer
  keeps running while only other loops of the group have I/O in flight.

- In the low-level `ev` API, a completion with a null `callback` is no longer delivered
  through `Loop.nextDispatched()`; only `do_not_call_callbacks` does that. Removed
  `Loop.takeLastDispatched()`.

### Fixed

- A group spawn that failed with `error.RuntimeShutdown` freed the task even when a
  concurrent `Group.cancel` had already taken it from the group, which then canceled and
  released the freed task. The task is now freed by whichever of the two drops the last
  reference.

- With `zio.debug_io`, a program could hang when a task exited while another one was
  printing its first stack trace (#993).

- `Stream.Writer.sendFile` ignored the timeout set with `Stream.Writer.setTimeout` (#973).

- Opening a directory with `allow_directory = false` returned a file handle instead of
  `error.IsDir` on backends that open files on the thread pool (#383).

- A blocking task canceled during a blocking syscall leaked if the runtime shut down right
  after it finished.

- Reading the metadata of a file with a timestamp after 2262 or before 1677 panicked.
  `FileStatInfo.atime`, `mtime` and `ctime` are now `i96` nanoseconds, like
  `std.Io.Timestamp`.

- On Windows, with `zio.debug_io` as std's debug Io, a `main` that returned an error
  panicked with an integer overflow and a recursive panic instead of printing the error
  return trace (#958). Positional file reads and writes made outside a task, as std's
  symbolizer makes them to read the PDB, were refused as unseekable, and std's reader then
  sought to the wrong offsets. They now run at their offset.
- `Signal`'s handler is now async-signal-safe. It used to wake waiting tasks itself, taking
  locks and touching the scheduler from signal context, which could hang or corrupt the
  executor that the signal interrupted. It now only records the signal, wakes waiting
  threads with a futex wake, and notifies the executors' loops, which wake the tasks.
- Fixed `Signal` losing a signal that arrived just as a task started waiting, and a race
  between initializing and deinitializing watchers that could leave the wrong OS signal
  handler installed.

- With `debug_cancel`, a timeout that `AutoCancel.check` or `withTimeout` turned into
  `error.Timeout` was reported as a swallowed cancel at the task's next wait (#972), and a
  swallowed cancel went unreported if the task later handled another one.

- Fixed a crash when a task's memory was freed with an allocator that had to wait on a lock,
  such as a debug allocator capturing a stack trace.

- `setsockopt` failing with `EINVAL`, such as `TCP_NODELAY` on an already shut down
  connection on macOS, is no longer logged as an unexpected error.

- Fixed a crash when `ev.Async.notify` raced with its loop finishing and being deinitialized.

- Fixed tasks waiting on a socket on Linux (epoll), macOS and BSD sometimes never waking
  when another executor polled or peeked it, when it was also used as a file, or when its
  descriptor number was reused after a close off the event loop or through a file handle.

- Fixed `std.Io.net.Stream.readWithControl` and `readerWithControl` never receiving control data.

- Fixed a growing coroutine stack overflowing before it reached its maximum size, when the
  last growth step did not fit in a whole chunk.

- Fixed accept errors that belong to a single queued connection being reported as
  unexpected or fatal, and a crash in accept on Windows.

- Fixed the built-in DNS resolver returning IPv6 addresses first on machines without IPv6.

- Fixed `Server.accept` not timing out while queued connections kept failing.

- Fixed a rare race on macOS and BSD where closing a socket could leave a stale readiness
  registration on a new file that reused its descriptor number.

- Fixed `ev.PipePoll` on macOS and BSD reporting a descriptor the kernel refuses to watch,
  such as `/dev/tty` or `/dev/null` on macOS, as ready, so a caller polling it again spun.
  A refusal with `EINVAL` now fails with `error.PollNotSupported`, new in
  `ev.PipePoll.Error`; other refusals fail with the error for their errno. A write poll on
  a pipe whose read end is closed is still reported as ready.

- Fixed the event loop on macOS and BSD failing every poll with `error.Unexpected` once
  more process waits were refused in one poll than its event list holds. Process and Mach
  port waits are now registered when they are submitted, and each refusal is reported to
  its own wait.

- Fixed Windows terminating the process right after delivering a `terminate` signal, before
  the waiting task could clean up.

- Fixed an operation with a timeout dropping its result when it completed while its task was
  being canceled.

- Fixed the built-in DNS resolver not finding names with a trailing dot in `/etc/hosts`.

- Fixed `Socket.receiveMsg` not returning the length of the received control data.

- Fixed a `std.Io` stream read on a connection that timed out reporting `ConnectionResetByPeer`
  and not `ConnectionTimedOut`.

- Fixed a crash when `std.Io.swapCancelProtection` unblocked cancellation that was not blocked.

## [0.20.1] - 2026-11-12

### Fixed

- Fixed a deadlock when printing a stack trace through `debug_io` while the runtime
  uses an allocator that captures stack traces, such as `std.heap.SafeAllocator`.

## [0.20.0] - 2026-11-11

### Breaking

- Zig 0.17 is now required. For Zig 0.16, use the v0.19.x releases or the `zig-0.16`
  branch.

- `ev.ThreadPool.init` no longer takes an allocator, and its `scale_threshold` option
  is removed. The default `max_threads` is now 512 instead of twice the CPU count:
  workers can stay blocked on I/O indefinitely, so CPU count does not reflect the
  capacity needed to keep unrelated operations moving. The limit remains configurable.

- `File.pollable`, `ev.FileOpenResult.pollable`, and the streaming operations' `pollable`
  fields are replaced by `streaming_route`, distinguishing event-loop file I/O from
  pollable handles and blocking thread-pool I/O.

- `zio.select` now enforces a compile-time limit of 64 futures.

### Added

- Added `JoinHandle.requestCancel` and `CancelHandle` for requesting cancellation without
  waiting. A `CancelHandle` can cancel a task from another task or thread without owning
  its result; release it with `deinit` before shutting down the runtime.

- Added the `debug_cancel` option to report tasks that swallow `error.Canceled` and then
  block again, with stack traces showing where cancellation was delivered and where the
  task is waiting.

- Added `local_address` to `IpAddress.ConnectOptions`, including hostname connections,
  to select the source IP address and optionally the source port.

- Added `Dir.sync` to make directory entry changes durable on POSIX, and `File.syncRange`
  to start writeback of a file range on Linux ahead of a final `sync`.

- Added `CompletionQueue.submitAndWait` to run one event loop operation with cancellation
  and timeout support without creating a queue.

- Implemented file-to-socket transfers through `std.Io`'s `sendFile`, using native
  transfers where supported (including unbuffered readers) and buffered copying otherwise.

- Wine is now a supported platform, tested in CI alongside native Windows.

### Changed

- Accepted TCP sockets now inherit `TCP_NODELAY` from the listener instead of setting
  it on each connection. Zio's `listen` enables it automatically; callers supplying
  their own listener must set it themselves (#870).

- Reduced task scheduling and coroutine stack allocation overhead in spawn-heavy programs,
  especially with many executors. Stack caching is configurable through
  `RuntimeOptions.stack_pool.local_cache`.

- Accept loops drain waiting connections with fewer scheduler round trips, including an
  io_uring optimization on Linux 6.10 and later.

- `std.Io` datagram sends now use `sendmmsg` batches on Linux, FreeBSD and NetBSD.
  The new `ev.NetSendMmsg` operation exposes batched sends to event loop users.

- Repeatedly updating an `AutoCancel` deadline now avoids unnecessary timer removal and
  reinsertion. Event loop users can also extend an armed timer with `Timer.extend`.

- `Duration.parse` now accepts `0`, a leading `+`, fractions such as `.5s` and `1.s`,
  and the microsecond units `µs` and `μs`.

- Unexpected OS errors now log their error code in release builds too.

### Fixed

- Fixed `blockInPlace` panicking or returning an uninitialized result when called by
  a task with pending cancellation, also affecting hostname lookup and random data.

- Fixed a data race in the work-stealing run queue reported by ThreadSanitizer (#911).

- File path resolution on macOS and the BSDs now honors cancellation.

- Fixed FreeBSD batched datagram sends and receives reporting incorrect counts on
  big-endian systems (#845).

- Socket sends denied with `EPERM` now report `error.AccessDenied`, and `std.Io` Unix
  socket connections with no listener report `error.ConnectionRefused`.

- Fixed cancellation being lost when joining or canceling a child task that swallowed
  its cancellation, or when `std.Io.Group.async` ran a task inline after failing to spawn it
  ([upstream issue](https://codeberg.org/ziglang/zig/issues/37192)).

- An `AutoCancel` or `withTimeout` deadline that passes after the guarded operation
  finishes no longer cancels the task's next operation.

- File transfers now report partial progress when an error or cancellation interrupts
  the transfer, keeping the reader position consistent with the bytes sent. `std.Io`
  batches also return completed results when cancellation races completion. Pending
  cancellation is preserved for the next cancellation point (#885, #886).

- `std.Io` `sendManyTimeout` now preserves the count of messages already sent on timeout
  or cancellation and uses one deadline for the whole send.

- Fixed crashes and hangs when socket cancellation races completion on epoll or kqueue,
  and when a mutex, channel, timer or I/O wake races a task finishing (#880).

- Fixed a `select` hang when an event fires and is reset while its futures are being
  re-checked.

- Without work stealing, a task spawning on a busy executor yielded after every spawn,
  so an accept loop could leave new connections waiting for seconds (#873).

- Fixed tasks waiting for seconds under sustained load after overflowing an executor's
  run queue, including long delays with pinned scheduling.

- The blocking thread pool now adds workers when queued jobs cannot be served by idle
  workers, so a blocked stdin read no longer stalls stdout or stderr writes. Retired
  workers no longer leak their thread stacks, and cancellation no longer targets a
  worker that has already exited (#839, #879).

- On Windows, canceling synchronous pipe and standard-handle reads or writes now
  interrupts the blocked I/O. Streaming reads, writes and seeks on files opened with
  IOCP now work (#738).

- Fixed io_uring accepting blocking sockets that leaked into child processes, ignoring
  send flags other than `no_signal`, and ignoring the `direct` file open/create option.

- On Windows, connecting an explicitly bound socket now works, and ICMP errors from an
  earlier UDP send no longer fail an unrelated receive.

- Fixed task lifetime races when spawning into a group, including while it is being
  canceled, and runtime teardown racing Windows DNS or console callbacks or Unix signal
  delivery. Safe builds also detect external threads still waking tasks during teardown
  (#904, #905).

- Fixed logging from thread-pool workers potentially deadlocking against a task holding
  stderr.

- `File.sync` on macOS now flushes the drive's write cache with `F_FULLFSYNC`, falling
  back to `fsync` on filesystems that do not support it.

- IP parsing now accepts IPv4-embedded IPv6 addresses and rejects malformed addresses,
  loose port syntax and IPv4 octets with leading zeros. The built-in DNS resolver also
  correctly handles `/etc/hosts` comments beginning inside a field.

## [0.19.1] - 2026-10-06

### Changed

- TCP streams that zio connects or accepts, through both the native API and `std.Io`, now
  have Nagle's algorithm disabled (`TCP_NODELAY`), as Go does by default. A message
  written in more than one piece, such as a body spanning several TLS records, no longer
  waits up to 40ms for the peer's delayed ACK. `Socket.setNoDelay(false)` turns it back
  on, and the new `Socket.getNoDelay` reports the setting.

### Fixed

- Fixed a panic in `Runtime.init` with more than one executor when logging through
  `zio.debug_io` (#804).

## [0.19.0] - 2026-10-05

This is the last release for Zig 0.16. Later releases require Zig 0.17, and Zig 0.16
fixes continue on the `zig-0.16` branch.

### Breaking

- Compile-time options now come from a `pub const zio_options: zio.Options` declaration in
  the root module instead of build options, and `.scheduling` replaces the
  `task-migration` option and `RuntimeOptions.enable_task_migration`. Choosing the
  scheduling mode at compile time lets the `.single_executor` and `.pinned` modes drop the
  synchronization that only work stealing needs.

- The native `FileTimestamps` fields are now a `SetTimestamp` union instead of `?i96`.

- `Loop.done()` is no longer public, and with `.single_executor` scheduling a `LoopGroup`
  accepts only one loop.

### Added

- Added `spawnInto` to `Runtime`, `Group` and `zio`, for spawning a task on a specific
  executor.

- Added `blockInPlaceReserved`, a `blockInPlace` that never waits behind other queued
  jobs (#745).

### Changed

- With work stealing, idle executors park sooner and steal only from executors that are
  falling behind, which lowers CPU use on lightly loaded servers.

- With work stealing, a task stuck behind another task that never yields is now picked up
  by a parked executor within 10ms.

- Lower scheduling and event loop overhead: no mutex for cross-executor wakes with
  `.pinned`, no atomics for completions with `.single_executor`, and fewer syscalls and
  atomics in the event loop.

- On io_uring, short-lived connections use about 14% less CPU and small TCP reads and
  writes are about 5% faster.

- File descriptors received with `SCM_RIGHTS` are now close-on-exec.

- `lockStderr` without a terminal mode now detects colors for stderr instead of always
  disabling them.

- `std.Progress.start` no longer panics.

- `std.process.spawnPath` and `std.process.replacePath` return
  `error.OperationUnsupported` instead of panicking.

- Socket, file and rename operations report more specific errors in many cases that used
  to be `error.Unexpected`.

- On FreeBSD, batched UDP sends and receives used the wrong declarations for `sendmmsg` and
  `recvmmsg`, which only worked by chance on little-endian systems.

- The built-in DNS resolver now resolves `localhost` without querying DNS, and reports
  canonical names from `/etc/hosts` like glibc.

### Fixed

- Fixed a possible deadlock in reserved thread pool work, which backs `std.Io.concurrent`
  on the blocking Io.

- Fixed an error returned from `main` hanging, and panics losing their stack trace, when
  using `debug_io` (#744).

- Fixed coroutine stacks failing to allocate on aarch64 Linux with 16K or 64K pages (e.g.
  Asahi, Raspberry Pi 5).

- Fixed debug builds printing a spurious error for every coroutine stack on Linux kernels
  without transparent huge pages.

- Fixed `Runtime.blockingIo()` panicking in process spawning, path operations,
  `Batch.awaitConcurrent` and host name lookups.

- Fixed `Futex`, `Condition` and `Barrier` losing wakeups or breaking when a waiter was
  canceled at the same time, which could leave a `std.Io.Mutex` waiter stuck.

- Fixed several `Io.Batch` bugs: a use-after-free with work stealing, canceled operations
  showing up as completions, duration timeouts restarting, and empty reads blocking.

- Fixed `std.Io` TCP connect ignoring deadlines on the `.real` and `.boot` clocks.

- Fixed `std.process.replace` starting the new program with an empty environment.

- Fixed concurrent process spawns possibly leaving the SIGIO and SIGPIPE handlers replaced.

- Fixed stderr output possibly including stale bytes after a failed write.

- Fixed a file descriptor leak on non-Linux POSIX systems when configuring a new socket
  failed.

- Fixed several `std.Io` datagram receive bugs: a crash on Unix datagram senders, a panic
  with the `trunc` flag, truncated datagrams on systems without `recvmmsg`, and a dropped
  message on io_uring.

- Fixed the built-in DNS resolver losing or spreading cancellations, which could fail
  unrelated concurrent lookups of the same name with `error.Canceled`.

- Fixed the built-in DNS resolver losing its `/etc/hosts` entries when a reload failed.

- Fixed the built-in DNS resolver not retrying a truncated response over TCP.

- Fixed the built-in DNS resolver misreading `/etc/resolv.conf` and `/etc/hosts`, which
  could drop name servers or hosts entries.

- Fixed setting file timestamps to `.now` failing for non-owners, and leaving a timestamp
  unchanged not working on macOS and the BSDs.

- Fixed a failed directory read making the next read repeat entries, and macOS directory
  iteration returning deleted entries.

- Fixed several Windows filesystem bugs: opening a file as a directory, `deleteTree`
  following symlinks and junctions out of the tree, and directory reads mishandling long
  non-ASCII names.

## [0.18.0] - 2026-09-20

- `CompletionQueue` is now usable as a long-lived, thread-safe dispatcher. `submit` may
  be called from other tasks, completed operations may be resubmitted, and the queue can
  be used with `select`. New `close`, `isDrained`, targeted `cancel`, and
  `cancelAll(.keep/.discard)` APIs make shutdown and result ownership explicit. This is a
  breaking change: `submit` is fallible, and `wait`/`waitTimeout` keep waiting on an open
  empty queue and return `error.Closed` after a closed queue is drained instead of
  returning `null`.

- Added `TempFile` and `TempDir`, with helpers for creating them in an open directory or
  the system temporary directory. Their cleanup is shielded from cancellation. The
  new `Dir.deleteFileUncancelable`, `deleteDirUncancelable`, and
  `deleteTreeUncancelable` methods are also available for cleanup code. The atomic-file
  API was renamed from `createFileAtomic` to `createAtomicFile`.

- Added `File.prepRead`, `prepWrite`, `prepReadStreaming`, `prepWriteStreaming`,
  `prepStat`, and `prepSync` for preparing operations for a `CompletionQueue` or
  `zio.ev.Group`; `File.Reader`, `File.Writer`, and `File.Mode` are now available as
  nested names.

- Added `Socket.receiveFromBatch` and the `zio.ev.NetRecvMmsg` operation for receiving up
  to 64 datagrams at once. `std.Io`'s `receiveManyTimeout` now fills as many supplied
  message slots as the socket can satisfy after the first datagram arrives, instead of
  always returning one (#731).

- Added `Runtime.blockingIo()`, a `std.Io` handle whose `async`/`concurrent` work runs on
  the blocking thread pool. On supported POSIX targets, canceling `spawnBlocking` work
  can now interrupt zio's cancelable syscalls. `Runtime.fromIo` now safely returns
  `?*Runtime` for both regular and blocking handles instead of asserting and returning a
  non-optional pointer.

- Added `AutoCancel.setClock` for boot- and realtime-clock deadlines, and exported
  `Clock`. Re-arming an `AutoCancel` after task migration is now safe. Added `recancel()`
  for operations that must return a completed result while preserving a pending
  cancellation for the next cancellation point.

- Renamed `ResetEvent` to `Event`, matching `std.Io.Event`; `ResetEvent` remains as a
  deprecated alias. Renamed `timedWait` to `waitTimeout` on `Event`, `Condition`,
  `Semaphore`, `Futex`, `Signal`, and `CompletionQueue`, and `Futex.timedWaitClock` to
  `waitTimeoutClock`; the old names remain as deprecated aliases.

- Channel errors now use the shared `error.Closed` and `error.WouldBlock` names instead
  of `ChannelClosed`, `ChannelEmpty`, and `ChannelFull`; `Closeable` is exported for the
  common error set. The stateless `Notify` primitive was removed.

- Fixed races in `select` where a losing arm could still consume a channel or broadcast
  value, a channel rendezvous could be split between two winning selections, or a
  notification racing another arm could be lost. Channel close/cancellation and
  unbuffered channel send/receive selection are now safe, and canceled
  `BroadcastChannel` consumers no longer reuse a live wait node. This changes the custom
  future protocol: `asyncWait` now returns readiness/registration states instead of a
  boolean.

- Fixed I/O starting even though the task already had a pending cancellation. When
  cancellation loses a race with a completed operation, the result is returned and the
  cancellation is re-armed instead of being silently consumed.

- Reworked `debug_io`'s stderr locking so tasks may suspend or migrate while holding the
  lock without deadlocking runtime diagnostics. Logging from tasks, foreign threads, and
  blocking workers is serialized, and a panic while holding stderr still prints its
  message.

- Fixed duration timers armed after a long idle poll being backdated against stale
  cached time and firing immediately. Darwin realtime deadlines are no longer armed as
  XNU kernel timers, which do not rebase across wall-clock steps.

- Removed automatic I/O-load shedding from the work-stealing scheduler, along with the
  `sheds` metric; runnable tasks are still balanced by ordinary work stealing. Fixed a
  busy executor starving cross-thread wakes left in its overflow queue.

- Added a non-parking `dontwait` flag to `zio.ev` receive operations, advertised by
  `supports_recv_dontwait` and supported by every backend. The `poll` backend now also
  tries socket operations on submission and waits for readiness only on `WouldBlock`,
  matching `epoll` and `kqueue`.

- Fixed IOCP readiness polling consuming queued UDP datagrams. Oversized datagram
  receives now complete exactly once with `error.MessageOversize` instead of being
  misclassified or double-completed.

- `Server.accept` and the `std.Io` accept path now retry connections that abort while in
  the listen queue, while preserving the original timeout deadline and cancellation.

- `HostName.validate` now enforces the DNS wire-format limit: 253 characters without a
  trailing root dot, or 254 with one. POSIX DNS lookup also safely drops an unusably long
  canonical name instead of overrunning its destination buffer.

- Fixed relative paths containing `.` or `..` failing on Windows (#714), including paths
  relative to a drive-root handle. Malformed paths now return `error.BadPathName` instead
  of `error.Unexpected`; the affected create, delete, open, rename, stat, access, and
  real-path error sets include `BadPathName`.

- Timed `Futex` waits on FreeBSD now use `CLOCK_MONOTONIC`. `Mutex` and `Condition` are
  futex-backed there as on other platforms, fixing waits that returned without
  re-acquiring the mutex and could corrupt the thread pool queue or spin an idle worker.

- `RuntimeOptions.stack_pool.prewarm` now also works on the individually mapped stack
  path used by Windows, 32-bit targets, OpenBSD, and configurations with slabs disabled.

## [0.17.0] - 2026-08-05

- Work-stealing is fully wired up now. Idle executors publish an `idle_mask` and coordinate
  through a single-token searcher count; a newly-idle executor first does a short steal-free
  doze (100us) on the theory that an I/O completion will re-ready the tasks that just ran
  there, and only escalates to scanning other executors' local queues and stealing half a
  loaded victim's backlog after that. A pusher waking a sleeper can leave a "steal hint"
  pointing straight at the loaded ring instead of a random scan, and draining many ready
  tasks at once now wakes `ceil(log2(n))` sleepers instead of one per task. An overloaded
  executor also sheds new wakes to the global queue, covering the case where I/O-woken
  tasks are re-run so quickly that a stealer never gets a chance to claim them; the doze
  and steal-hint work above already narrows how often that's needed.

- Replaced the fixed 61-task scheduling quantum with an adaptive, time-based one, targeting
  ~100us of task time between I/O polls using an EWMA of recent quantum costs. A cheap
  clock checkpoint every 127 ticks (prime, to avoid resonating with periodic workloads)
  catches a mispredicted budget mid-batch. `maybeYield()` is now a pure time-slice check
  instead of a ready-queue-length threshold, and always checks cancellation on its fast
  path.

- Linux now auto-selects io_uring with an epoll fallback, instead of io_uring being the
  only option. The choice is made once (behind a mutex, so a loop group can't split
  between engines) and only falls back on `SystemOutdated`/`PermissionDenied`/
  `ArgumentsInvalid` from ring setup - the case that had no recovery before, e.g.
  containers with seccomp-restricted io_uring or old kernels.

- The io_uring backend now submits `bind`/`listen` as native SQEs on kernels that support
  it (Linux 6.11+), probed once at startup. It also gained a real zero-copy `sendfile`
  via a splice/pipe chain instead of falling back to the generic read/write loop.

- `sendfile` on kqueue is now a native `sendfile(2)` implementation, but only on FreeBSD.
  Darwin's `sendfile` is synchronous with respect to disk reads and would block the loop,
  so Darwin and other BSDs keep the generic fallback.

- `Mutex` is rewritten around an explicit atomic state word instead of a flag in the wait
  queue, switching from lock-handoff to barging: woken waiters now compete for the lock
  instead of being handed direct ownership, so a transfer no longer serializes behind the
  scheduler. Foreign-thread callers still block directly on the state word via a platform
  futex, as before.

- `RwLock` is rewritten around a single lock-free atomic state word plus a semaphore.
  Uncontended readers acquire with one CAS and never touch the internal mutex; writers
  wake via a semaphore post from the last departing reader instead of a broadcast condvar.

- Added 32-bit x86 (IA-32) coroutine context-switching support, rounding out the set of
  architectures zio's hand-written context switch covers.

- OpenBSD is now a supported platform. Its coroutine stacks are mapped `MAP_STACK` and
  fully committed up front, since OpenBSD requires every stack pointer the kernel sees to
  fall inside a `MAP_STACK` mapping, and that flag can only be set at `mmap` time, not
  added later with `mprotect`. That rules out zio's usual lazy on-demand growth on this
  platform: an OpenBSD stack doesn't grow past its initial reservation, and overflowing it
  faults on the guard page instead.

- The coroutine stack pool is rewritten from per-stack `mmap` allocation with count/age
  eviction to slab-based allocation with a demand-driven watermark. Stacks are now carved
  out of large `mmap`'d slabs (64 slots each by default) instead of getting an individual
  `mmap`, and releasing a stack no longer makes any syscalls at all - eviction moved to a
  periodic pass that tracks peak concurrent usage and decays toward it, unmapping whole
  empty slabs before falling back to individual stacks. `RuntimeOptions.stack_pool`'s
  `max_unused_stacks`/`max_age` options are replaced by `shrink_interval`, `slab_slots`,
  and a new `prewarm` option to commit stacks up front. 32-bit, Windows, OpenBSD, and WASI
  keep the old per-stack path, since slabs need a `PROT_NONE`-reserve-then-grow scheme
  those platforms can't use.

- Fixed a crash destroying a coroutine's TSan fiber if it never ran (e.g. a task created
  and torn down before it got to execute). Works around an upstream LLVM bug (fixed in
  LLVM 22, not yet in the LLVM 21.x that Zig 0.16 bundles): destroying a fiber with no
  recorded trace event corrupts TSan's own bookkeeping.

- The DNS resolver cache no longer caps entries at 6 addresses. Addresses are now stored
  in linked 4-address chunks from a shared pool, so one entry can hold up to 128 addresses
  without inflating every other slot, and `put()` can no longer fail - a reclaim pass
  evicts other entries if the pool runs short.

- DNS lookups no longer return `error.TooManyAddresses`; results are truncated instead
  and marked with a new `QueryResult.truncated` flag, and truncated results are never
  cached. Dual-stack answers are now interleaved IPv6-first (RFC 6724) before caching,
  so a cache hit and a fresh lookup return addresses in the same order.

- Added `Dir.createFileAtomic()`/`fs.createFileAtomic()`, returning an `AtomicFile` you
  write to and then finalize with `.link()` (fails if the destination exists) or
  `.replace()`. If never finalized, the temp file is cleaned up on `deinit()`, including
  under task cancellation.

- `currentPath`/`setCurrentDir`/`setCurrentPath`, `File.isTty`/`supportsAnsiEscapeCodes`,
  and file seeking are now implemented natively instead of delegating to a throwaway
  `Io.Threaded` instance per call. Windows' `isTty` now also recognizes an MSYS2/Cygwin
  pty, which isn't a console handle and was previously misreported as not a tty.

- `Socket.setReuse()` is removed. `reuse_address` and `reuse_port` are now independent
  options on `IpAddress.ListenOptions`/`BindOptions` instead of `SO_REUSEPORT` being
  bundled into `reuse_address`.

- Added `Loop.Options.do_not_call_callbacks` and `Loop.nextDispatched()`, for embedding
  zio in a foreign event loop: finished completions are queued instead of invoked inline,
  so the embedder can drain and invoke them after reacquiring a lock it dropped for the
  poll (e.g. Python's GIL).

- `Loop.run(mode: RunMode)` is replaced by `Loop.run()` (always runs to completion) and
  `Loop.poll(wait_cap: Duration)`, which takes an arbitrary cap instead of an all-or-nothing
  enum.

- zio now installs a do-nothing `SIGPIPE` handler at runtime init (refcounted across
  overlapping runtimes, not inherited across `execve`) if the disposition is still
  default. Zig 0.16 moved SIGPIPE-ignoring into `std.Io.Threaded.init`, which zio doesn't
  use, so writes to a peer-closed socket would otherwise kill the process instead of
  returning `error.BrokenPipe`.

- Added opt-in scheduler metrics (`zio_options.scheduler_metrics` build option) and a
  `RuntimeOptions.metrics_log_interval` that spawns a dedicated monitor thread to log
  them, deliberately not tied to an executor timer so it keeps logging even if every
  executor is wedged or asleep.

- Added `withTimeout(timeout, func, args)`, a scoped form of `AutoCancel`: it arms a timer
  around the call and, if the call returns `error.Canceled` because this timeout (rather
  than an external cancel) fired, rewrites it to `error.Timeout`. `WithTimeoutResult`
  computes the right return type - the function's own error set plus `Timeout` - and
  nested `withTimeout` calls each correctly report whichever deadline actually fired.

- Fixed a race in `AutoCancel` where a task that had migrated to another executor and was
  running (not parked) when its timer fired could observe the cancellation before the
  timer's own "I did this" flag was set, misreporting an auto-cancel timeout as a plain
  user cancel.

- Fixed a use-after-free in `AutoCancel.clear()`: if the timer was already mid-fire,
  `clear()` had no way to know its callback was still touching the (often
  stack-allocated) `AutoCancel` struct, and could return while the callback was still
  live. `clear()` now waits for an in-flight callback to finish before returning.

- `Waiter`'s timed wait now returns `error.Timeout` explicitly instead of returning
  success and leaving the caller to infer a timeout by rechecking its own condition, an
  easy-to-misuse contract that also let a wake that was already queued but not yet
  delivered read as a spurious timeout in `CompletionQueue`.

- I/O completions now deliver through the executor's dispatch queue instead of a direct
  callback, and an op that completes inline always charges the cooperative scheduling
  budget now, closing a gap where a task whose I/O always completed immediately could run
  indefinitely without ever hitting a yield point.

- Fixed a cross-thread race between a firing timer and a concurrent `clearTimer` (e.g. a
  migrated task clearing its own sleep timer from another loop's thread) that could
  double-decrement the completion counter or clobber a result an assert relies on.
  `clearTimer` now returns whether it actually reclaimed the timer.

- Consolidated completion lifecycle into a single atomic state word (phase + cancel
  flags), replacing a plain enum plus a separately-mutated cancel state. Closes an entire
  class of cross-thread lifecycle races, not just the timer one above.

- Fixed a race in `Condition`/`Futex`/`Notify`/`ResetEvent`'s timed wait: when a wake
  landed at the same moment its own timer fired, the wait still reported `error.Timeout`
  to the caller after quietly consuming the wake internally. That case is now reported as
  a successful wake instead of a timeout.

- Fixed two scheduler races around a task's `awaken` bit. In `yield`'s cancel path, the
  state was blindly overwritten back to plain `.ready` on the way out, erasing a
  concurrently-set awaken token. In `scheduleTask`, the wake CAS used to skip itself
  entirely once the awaken bit was already set, but a coalescing waker still needs to
  join the release sequence on `state`, or a payload published just ahead of a duplicate
  wake isn't guaranteed visible to the eventual reschedule.

- Fixed a race between `Async.notify()` and the loop registering the handle: both sides
  decide who wakes whom from the same `pending` flag, and a plain `.release` store on the
  notify side wasn't enough to guarantee the two sides agreed on it, occasionally
  dropping the wake instead of either side handling it.

- Fixed a race on Windows where a blocking-executor fast path assumed a blocking-mode
  socket handle for recv/send/accept, but accepted sockets are nonblocking by default -
  a recv issued before the peer's send could spuriously fail instead of waiting.

- Fixed a double-complete race in kqueue/epoll socket cancellation: canceling a parked op
  could race the owning loop's `service()` finishing the same op naturally on another
  thread. `sockreg.detach` now returns whether it actually still owned the op.

- Fixed silently-dropped wake failures on the kqueue and poll backends. A lost wake left
  the loop thread stuck until its poll timeout (potentially indefinitely for parked ops);
  both backends now retry `EINTR` and panic on anything else instead of swallowing it.

- `ThreadPool` reservations are now additive to `max_threads`, guaranteeing a worker picks
  up a reserved job even when the pool is saturated with blocked workers, fixing a
  potential deadlock when a job is queued behind workers waiting on it (#567).

- Fixed a task creation ordering bug in `spawnTask` and `spawnBlockingTask`, which
  registered a task with its group before taking their own reference, letting a
  concurrent `Group.cancel()` free the task out from under the spawning code.

- `Group.wait()` no longer closes the group. Previously, waiting once left the group
  permanently closed, so spawning into it again failed with `error.Closed` - or, through
  the `std.Io` vtable, silently ran the work synchronously instead of async. A group can
  now be spawned into and waited on repeatedly; only a failure or a `cancel()` with
  `fail_fast` set closes it for good.

- Fixed a shutdown race where a worker's loop could be torn down, closing its waker fd,
  while a cross-thread notifier was still mid-syscall writing to it.

- Fixed a real truncation bug in the `lseek` wrapper on 32-bit platforms, where a 64-bit
  resulting offset was truncated to `usize` instead of reported in full.

- Fixed `renamePreserve`'s hardlink-then-delete fallback silently swallowing delete
  errors, which could leave both the old and new name pointing at the same data with no
  error reported.

- Spawned child processes now inherit the parent's environment.

- Fixed `HostName.validate` checking the 255-byte length limit after stripping the
  trailing FQDN dot, letting a name that's actually 256 bytes pass validation.

- Fixed ThreadSanitizer false-positive races on coroutine stack reuse: raw `mmap`/`munmap`
  syscalls are invisible to TSan's shadow memory, so a recycled stack address looked like
  a race between unrelated coroutines. Now routed through libc's wrappers under
  `-fsanitize-thread`.

- NetBSD switched from bespoke `_lwp_park`/`_lwp_unpark` synchronization to the same
  generic futex-based path used elsewhere, removing ~150 lines of platform-specific code
  (requires NetBSD 10+).

## [0.16.0] - 2026-07-12

- Blocking operations running on thread-pool workers are now cancelable. Previously,
  canceling a task stuck in a blocking syscall had to wait for the syscall to finish;
  now the worker is interrupted with `SIGURG` and the operation returns `error.Canceled`.
  This covers `blockInPlace` and all file/directory operations that are delegated to the
  thread pool on backends without native async file I/O (kqueue, poll), including
  path-based metadata operations and directory reads. `getaddrinfo` itself cannot be
  interrupted, but a cancelation requested while the lookup was still queued is now
  honored before it starts. On Windows/WASI this degrades gracefully: queued-but-not-started
  work can still be canceled, in-progress syscalls run to completion as before.

- Added a `direct` flag to `FileOpenFlags`/`FileCreateFlags` for direct I/O, bypassing
  the OS page cache (`O_DIRECT` on Linux, `fcntl(F_NOCACHE)` on macOS,
  `FILE_FLAG_NO_BUFFERING` on Windows). The caller is responsible for meeting the
  platform's alignment requirements for buffers, offsets and transfer lengths.

- Added `Dir.iterate()` for native directory iteration, returning entry names and file
  kinds. The directory must be opened with `.iterate = true`.

- Added `Dir.deleteTree()` for recursively deleting a file or directory tree, ported
  from `std.Io.Dir`. Symlinks are removed, not followed. There is also
  `Dir.deleteTreeMinStackSize()`, a slower variant that keeps only one directory
  iterator open at a time to minimize memory usage.

- `Group` can now be used with `zio.select()` and `zio.wait()`. The group completes
  when its pending-task counter drains to zero. Unlike `Group.wait()`, this does not
  close the group and does not participate in fail-fast handling, so you can race a
  group against other futures and keep using it afterwards.

- Added a top-level `zio.maybeYield()`, a cheap fairness check for long CPU-bound
  loops: it yields only when enough other tasks are waiting on the current executor,
  and is a no-op when called from a thread without an executor.

- The io_uring backend now shares one kernel async worker pool across all executor
  rings via `IORING_SETUP_ATTACH_WQ`, instead of each ring creating its own.

- Task migration support can now be compiled out with the `task-migration` build option
  (default on). `RuntimeOptions.enable_task_migration` now defaults to whether support
  is compiled in, and enabling it at runtime in a build without support fails at init
  with `error.TaskMigrationNotCompiledIn`. Compiling it out removes the atomics that
  only exist to support cross-thread task movement.

- Replaced the per-executor run queue with a fixed-size ring buffer modeled on the
  local run queues in Go and Tokio, spilling into a shared overflow queue when full.
  This is the first phase of work-stealing; no stealing happens yet.

- `RuntimeOptions.executors = .auto` now honors the CPU limit of the current cgroup
  on Linux, in addition to the CPU affinity mask. Container CPU limits (Docker
  `--cpus`, Kubernetes `resources.limits.cpu`) and systemd `CPUQuota=` are enforced
  via the CFS bandwidth controller, which is invisible to `sched_getaffinity()`.
  Without this, `.auto` would size the executor pool to the host's CPU count and get
  throttled by the scheduler. The effective count is now `min(affinity, ceil(quota/period))`,
  mirroring Go's container-aware `GOMAXPROCS` default.

- Reduced locking in the event loop's timer processing: ticks with no due timers now
  skip the timer mutex entirely, and futex waits without a timeout skip the timer
  setup and one bucket-lock acquisition per wait.

- Fixed the coroutine context switch to clobber vector registers (`xmm`/`ymm` on
  x86_64, NEON on aarch64, RVV on riscv, LSX/LASX on loongarch64). The clobber lists
  only named the widest registers (e.g. `zmm` on x86_64), relying on them aliasing
  the narrower ones, but when the target CPU lacks the feature (e.g. AVX-512),
  LLVM silently drops such clobbers instead of applying them to the aliased
  registers. The compiler was then free to keep a vector value live across a
  context switch and read back another task's data. This surfaced on Windows, where
  the calling convention keeps values in callee-saved `xmm` registers.

- Fixed possible stack corruption in the IOCP backend on Windows. Overlapped I/O
  submissions passed the kernel pointers to stack-local out-parameters, which the
  kernel writes at completion time, after the submitting frame is gone. The
  out-parameters now live next to the `OVERLAPPED` for the whole operation.

- Fixed `File.setSize` on the io_uring backend with kernels older than 6.9, where
  `IORING_OP_FTRUNCATE` is not available. The opcode is now probed once at startup
  and older kernels transparently fall back to the thread pool.

- Fixed panic messages not being printed when panicking from scheduler code or
  signal handlers with `debug_io` enabled. I/O performed outside of a task context
  now takes a blocking path instead of re-entering the event loop, which would
  previously abort before writing the message.

- Added instrumentation for ThreadSanitizer, so that it recognizes our custom
  fiber context switching. You can now use `-fsanitize-thread` to detect
  data races across coroutines.

- Fixed a use-after-free in the event loop when the last operation in a completion
  group finished. The group owner's callback, which may free the group members,
  ran before the completed member's own callback, so the member was accessed after
  being freed, crashing the process.

## [0.15.0] - 2026-07-02

- Overhaul of the `epoll` and `kqueue` backends, to make them comparable to the performance of
  the io_uring backend. When migrating from libxev to our own event loop, I decided to use
  a similar approach for both backends, which really goes against the nature of these APIs.
  With this new rewrite, both backends keep fds registered in the kernel, so readiness is
  always available. This results in far fewer syscalls, and overall better performance.
  One side effect is that now tasks that were running on executor A can be moved to
  executor B, if the event loop B is where the fd is registered.

- Improved performance of `net.Stream.Writer.sendFile` on all platforms. There is now
  a native zero-copy implementation for Windows using `TransmitFile`, and the generic
  fallback now uses the entire reader/writer buffers, so it's always faster than the
  read/write loop fallback implemented in `std.Io.Writer`.

- Added `File.stdReader`/`File.stdWriter` to wrap a zio-opened file as the concrete
  `std.Io.File.Reader`/`std.Io.File.Writer` types, so it works with `std.Io` APIs that
  require them (like `std.Io.Writer.sendFileAll`).

- Implemented wall-clock timers, so you can now sleep/timeout using the real-time clock and be
  woken up exactly on time, even if the clock is adjusted. This is natively supported on Linux,
  but needs more careful coordination on other platforms.

- Added support for all clocks that `std.Io` supports (`real`, `boot`, `awake`, and the
  `cpu_process`/`cpu_thread` CPU-time clocks), as well as querying their resolution.

- Changed how `stdin`/`stdout`/`stderr` are handled on Windows, to make sure we can work
  with these without blocking the event loop, since they are not open as `OVERLAPPED` handles.

- Changed the `io_uring` backend from futex-based wake ups to `eventfd`, which works much
  more reliably. The previous futex approach introduced wake up latency that I could not explain.

- Error code `ETIMEDOUT` is now mapped to `error.ConnectionTimedOut` for send/recv operations.
  We are not using kernel-level socket timeouts, but it seems that these error codes can still happen.

- New `TaskLocal` API for storing custom task-local data.

- Added custom `random` and `randomSecure` APIs for generating random numbers,
  to reduce dependency on `std.Io.Threaded`.

- Fixed handling of Unix socket addresses containing null bytes.

- Fixed race in cross-thread handling of `AcceptEx` calls on Windows.

- Fixed shutdown sequence to properly stop the thread pool before closing the event loop.

- Fixed memory leak that happens after spawning blocking tasks on the thread pool.

## [0.14.0] - 2026-06-08

### Added

- Implemented `sendFile` for `net.Stream.Writer` on all platforms, for now just using generic code
  that does concurrent reads and writes. Platorm-specific improvements for Linux, FreeBSD and Windows 
  will be added later.
- Added support for opening/creating files with `resolve_beneath` on Linux, macOS, and FreeBSD.
  By default, the operation will fail on platforms that don't support it. You can disable it
  using the `resolve_beneath_mode` build option.
- Implemented support for `renamePreserve` on macOS.
- Implemented file locking on all platforms.
- Added `zio.Mutex.Recursive` that works in both blocking and non-blocking contexts.
- Added support for `pub const std_options_debug_io = zio.debug_io` in your root module,
  for integration with `std.log`, `std.debug.print` and also the default `panic` handler.

### Changed

- Setting `max_threads = 0` in the thread pool options now disables the thread pool, executing
  blocking work inline on the calling thread (the same behavior as a single-threaded build).
- Re-enabled task migration by default, so for example unlocking mutex will schedule the blocked
  task waiting on the mutex on the same thread, avoiding cross-thread wake up.
- Streaming file reads/writes now auto-detect the file type and use the appropriate method
  for async operations. This only affects macOS/BSDs on Linux with the epoll backend.
  Regular file reads/writes are still going through the thread pool, but pipes can go through
  the event loop.

### Fixed

- Fixed cross-thread I/O cancelation on kqueue backend.
- Fixed internal I/O operation accounting on the IOCP backend that could lead to integer underflow in multi-threaded mode.
- Fixed mapping of `ESPIPE` to `error.Unseekable` to help `std.Io.File.Reader` with mode detection.
- Fixed macOS-specific `deleteFile` error mapping, to return `error.IsDir` when the path is a directory.
- Fixed handling of `follow_symlinks`, `path_only`, and `allow_ctty` file open/create flags.

## [0.13.0] - 2026-05-31

### Added

- Built-in async DNS resolver on Linux (io_uring backend), replacing `getaddrinfo`. Reads `/etc/hosts`
  and `resolv.conf`, supports search domains, CNAME following, parallel A/AAAA queries, EDNS0,
  TCP fallback for large responses, response caching, and deduplication of concurrent identical
  lookups. Enabled by default on io_uring; opt-in via `RuntimeOptions.dns.custom_resolver`.
- `Runtime.initStatic` for stack-allocated or externally-owned `Runtime` instances that don't
  need a heap allocation.
- Single-threaded build support (`single_threaded = true`).

### Changed

- **BREAKING**: DNS lookup API changed from an iterator (`Result` with `next()` / `deinit()`) to a
  caller-supplied buffer (`lookup(&storage, options)` returning a count). Eliminates the allocation
  and the need to remember `deinit`.
- **BREAKING**: `BroadcastChannel.subscribe()` now returns a `Consumer` value instead of taking a
  pointer, and `unsubscribe()` is gone — consumers no longer need to be unregistered.
- `HostName` now accepts numeric IPv4 and IPv6 addresses in addition to DNS names.
- io_uring: when the submission queue is full, operations are queued internally and retried on the
  next loop iteration instead of failing the caller.
- Coroutine stacks are now periodically evicted from the pool when they exceed `max_age`, reclaiming
  virtual memory that would otherwise accumulate during idle periods.

## [0.12.1] - 2026-05-22

### Added

- Added sparc64 coroutine context switching (untested) (#398)

### Fixed

- Fixed io_uring event loop hanging when an I/O wait is registered while still single-threaded and executor threads are subsequently started (#402)

## [0.12.0] - 2026-05-19

### Added

- `std.Io`: batch operations now support concurrent execution and timeouts (#387, #388)

### Fixed

- Fixed possible deadlock in `RwLock.unlockShared` (#395)
- Fixed sockets not opened in non-blocking mode on the epoll backend (#392)
- Fixed integer overflow when using `.executors = .auto` on machines with 64+ CPUs (#390)
- Fixed coroutine stack allocation size doubling on POSIX (#386)

## [0.11.0] - 2026-05-11

### Added

- `std.Io` interface is now essentially complete. All major operations are implemented:
  - Spawn and wait on child processes, with non-blocking pipe I/O on POSIX.
  - Iterate over directory entries.
  - Create nested directory paths.
  - Create files atomically (write to temp file, then rename into place), with optional `make_path`
    and `replace` support.
  - Rename files without overwriting existing destinations.
  - Batch multiple file I/O operations for linear execution (concurrent execution is deferred).
- `Stream.Reader.fromStd` and `Stream.Writer.fromStd` convert `std.Io.net.Stream` to zio's buffered
  reader/writer, enabling seamless interop between zio and std networking in the same program.

### Changed

- `net.Stream.Reader` and `net.Stream.Writer` are now lighter, storing only the socket handle instead of
  the full stream.

### Fixed

- Fixed a critical bug on Linux with the epoll backend where non-blocking network reads and writes could
  silently succeed with garbage data instead of returning `error.WouldBlock`.

## [0.10.0] - 2026-04-26

### Added

- Support for Zig 0.16.
- Implementation of the `std.Io` interface. Supports fiber-based futures/groups, file and network operations.
  Still missing child process and batch operations. The rest of the codebase will be adjusted over time to align with `std.Io`
  to avoid some unnecessary type conversions.

### Changed

- `server.accept()` now takes options argument with timeout.

### Fixed

- Internal refactoring to handle data races on weakly ordered architectures in some cases.

## [0.9.0] - 2026-03-02

### Added

- Fully asynchronous DNS resolver on macOS and Windows using their native APIs.
- Added support for 64-bit PowerPC CPUs.
- Added `RwLock` for async readers-writer locking.
- Added `Timestamp.fromSeconds()` and `toSeconds()` for second-based conversions.
- Added `Timestamp.untilNow()` to get the duration elapsed since a timestamp.

### Changed

- Removed unused `JoinHandle.cast()` method.

### Fixed

- Fixed incorrect assert that could panic on a race between task finishing naturally and being cancelled.
- Added some extra clobbers to context switching assembly, already implicitly covered by others, but for consistency.

## [0.8.2] - 2026-02-17

### Fixed

- Fixed dependency loop compilation error when using zio as a dependency module, by inlining `Work.WorkFn` and `Work.CompletionFn` type aliases.

## [0.8.1] - 2026-02-17

### Added

- Added `blockInPlace` for running blocking functions on the thread pool without allocations.
- Added `os.thread.yield()` for yielding to the kernel from OS-level threads.

### Changed

- Removed LIFO slot optimization in the coroutine scheduler, to simplify the code while planning to rework the scheduler.
- Added check that prevents coroutines from being called multiple times per one event loop iteration.
- Internal refactoring of our `WaitQueue` primitive, to better express the semantics we need for synchronization primitives like `Mutex` or `Condition`.
- Internal refactoring of our `Waiter` primitive, avoiding indirect function calls and more direct integration with `select`.

### Fixed

- Fixed error returned from `Group` task closing the group, even if not in fail-fast mode.

## [0.8.0] - 2026-02-09

### Added

- Added `CompletionQueue` for waiting on multiple I/O operations.
- Added blocking I/O support for socket, pipe, poll, timer, and work operations. These operations can now be called from any thread without an async runtime.

### Changed

- Improved our CI setup, run significantly more tests in multi-threaded mode to catch possible race conditions.

### Fixed

- Fixed task migration race condition that could cause crashes under heavy multi-threaded load.
- Fixed pipe read/write using wrong offset in io_uring backend.
- Fixed NetBSD test failures.

## [0.7.0] - 2026-02-06

### Added

- Added CI for 32-bit ARM/Thumb and RISC-V CPUs to make sure these don't break.

### Changed

- **BREAKING**: Removed `rt` parameter from most functions. It's no longer needed.
  You can now use `zio.spawn`, `zio.sleep`, or `zio.yield` instead of calling
  them as `rt` methods.
- Synchronization primitives like `Mutex`, `Condition` or `Channel` can be now used
  from any thread, outside of coroutines, or across multiple runtimes.
- `Dir` and `File` I/O operations can be now called from any thread and then will
  run regular blocking syscalls.
- Internal: Update our user-mode futex implemenentation to a global hash table,
  to allow it to be used from any thread.
- Internal: Replaced `std.Thread` synchronization primitives with custom OS wrappers.

## [0.6.0] - 2026-01-31

### Added

- Added support 32-bit ARM/Thumb and RISC-V CPUs
- Added `Pipe` to explicitly support streaming-only file descriptors (#267)
- Added `Socket` methods for configuring OS-level buffer sizes (#243)
- Added custom panic handler that fully extends stack before calling the default handler
- Added convenience `fromXxx()` methods to `Timeout`

### Changed

- All timeout parameters now accept `Timeout` instead of `Duration` (#238, #239)
- Increased default stack commitment to 256KiB to avoid stack overflows in the default panic handler
- Internal refactoring to reduce memory usage and binary size

### Fixed

- Fixed possible race condition between `Channel.close` and task cancelation

## [0.5.1] - 2026-01-25

### Added

- Added `readVec` and `writeVec` methods to `Stream` (#236)
- Added custom panic handler to avoid stack overflow during panics (#237)

### Changed

- Made `ResetEvent.reset` idempotent (#235)

## [0.5.0] - 2026-01-24

This is a major release with many changes. It has been in development for a while, but I finally decided
to release it.

First of all, the codebase has been relicensed under the MIT license.

I replaced `libxev` with a custom I/O event loop, that has better cross-platform support,
natively supports multiple threads each running its own event loop, supports more filesystem operations,
consistent timer behavior across platforms, grouped operations, and more. This is available in `zio.ev` and
can be also used separately from the rest of the library. This switch was motivated by with Zig 0.16 which
removed a lot of lower-level I/O APIs, so it was hard to upgrade `libxev`, but in the end, I'm glad I did it.
The new event loop is more feature complete, more efficient, and more flexible.

The coroutine library has also been restructured, and it's now available in `zio.coro`.
I've added support for riscv64 and loongarch64 CPUs. Stack allocation has been completel rewritten,
it now properly allocates virtual memory from the operating system, marks guard pages and we also have
signal handlers for growing the virtual memory reservation on demand. Coroutines now start with 64KiB
of stack space, and grow dynamically as needed.

The `zio.select()` function has been completely rewritten, and now support comptime-based support
for waiting on things other than tasks. For example, you can use it to race two channel reads,
or add timeout support to any operation that doesn't handle timeouts natively.

There is now `zio.AutoCancel` for automatically cancelling the current task after a timeout.
This is useful when you want to call an arbitrary function that may take a long time to complete,
and you want to make sure it gets cancelled if it doesn't complete in a timely manner, for example,
in HTTP request handlers.

Many networking APIs now have direct timeout support. Additionally, in `zio.net.Stream.Reader` and
`zio.net.Stream.Writer`, you can call `setTimeout()` and it will make sure the underlying 
`std.Io.Reader` or `std.Io.Writer` doesn't block for too long. This is similar to
POSIX socket read/write timeouts, but also supports absolute deadlines.

Many new APIs have been added, for compatibility with the future `std.Io` API.

Internally, I've done a lot of refactoring to prepare for a future scheduler replacement.
I've started with project with an event-loop-per-thread model, and I still think it's the better
approach for servers, but I'm slowly migrating to a hybrid model, where tasks primarily stick to
the thread they were created on, but also can be freely moved to other threads,
when it's beneficial for load balancing.

## [0.4.0] - 2025-10-25

### Added

- Extended runtime to support multiple threads/executors (not full work-stealing yet)
- Added `Signal` for listening to OS signals
- Added `Notify` and `Future(T)` synchronization primitives
- Added `select()` for waiting on multiple tasks

### Changed

- Added `zio.net.IpAddress` and `zio.net.UnixAddress`, matching the future `std.net` API
- Renamed `zio.TcpListener` to `zio.net.Server`
- Renamed `zio.TcpStream` to `zio.net.Stream`
- Renamed `zio.UdpSocket` to `zio.net.Socket` (`Socket` can be also as a low-level primitive)
- `join()` is now uncancelable, it will cancel the task if the parent task is cancelled
- `sleep()` now correctly propagates `error.Canceled`
- Internal refactoring to allow more objects (e.g. `ResetEvent`) to participate in `select()`

### Fixed

- IPv6 address truncatation in network operations

## [0.3.0] - 2025-10-16

### Added

- `Runtime.now()` for getting the current monotonic time in milliseconds
- `JoinHandle.cast()` for converting between compatible error sets
- Exported `Barrier` and `RefCounter` synchronization primitives

### Changed

- **BREAKING**: Renamed `Queue` to `Channel` with channel-style API
- **BREAKING**: `JoinHandle(T)` type parameter `T` now represents the full error union type, not just the success payload
- Updated to use `std.net.Address` directly
- Internal refactoring to prepare for future multi-threaded runtime support (executor separation, unified waiter lists, improved cancellation-safety)

### Fixed

- macOS crash in event loop (updated libxev with kqueue fixes)

## [0.2.0] - 2025-10-10

### Added

- Cancellation support for all task types with proper cleanup and error handling
- `Barrier` and `BroadcastChannel` synchronization primitives
- `Future(T)` object for task-less async operations
- Stack memory reuse and direct context switching for better performance
- Thread parking support for blocking operations

### Changed

- `JoinHandle(T)` type parameter `T` now represents only the success payload, errors are stored separately
- All async operations can now return `error.Canceled`
- Increased default stack size to 2MB on Windows due to inefficient filename handling in `std.os.windows`

### Fixed

- Windows TIB fields handling and shadow space allocation
- Socket I/O vectored operations and EOF translation
- Context switching clobber lists for x86_64 and aarch64

## [0.1.0] - 2025-10-05

Initial release.

[0.14.0]: https://github.com/lalinsky/zio/releases/tag/v0.14.0
[0.13.0]: https://github.com/lalinsky/zio/releases/tag/v0.13.0
[0.12.1]: https://github.com/lalinsky/zio/releases/tag/v0.12.1
[0.12.0]: https://github.com/lalinsky/zio/releases/tag/v0.12.0
[0.11.0]: https://github.com/lalinsky/zio/releases/tag/v0.11.0
[0.10.0]: https://github.com/lalinsky/zio/releases/tag/v0.10.0
[0.9.0]: https://github.com/lalinsky/zio/releases/tag/v0.9.0
[0.8.2]: https://github.com/lalinsky/zio/releases/tag/v0.8.2
[0.8.1]: https://github.com/lalinsky/zio/releases/tag/v0.8.1
[0.8.0]: https://github.com/lalinsky/zio/releases/tag/v0.8.0
[0.7.0]: https://github.com/lalinsky/zio/releases/tag/v0.7.0
[0.6.0]: https://github.com/lalinsky/zio/releases/tag/v0.6.0
[0.5.1]: https://github.com/lalinsky/zio/releases/tag/v0.5.1
[0.5.0]: https://github.com/lalinsky/zio/releases/tag/v0.5.0
[0.4.0]: https://github.com/lalinsky/zio/releases/tag/v0.4.0
[0.3.0]: https://github.com/lalinsky/zio/releases/tag/v0.3.0
[0.2.0]: https://github.com/lalinsky/zio/releases/tag/v0.2.0
[0.1.0]: https://github.com/lalinsky/zio/releases/tag/v0.1.0
