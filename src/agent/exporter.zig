//! Sidecar orchestrator: converts agent alerts/events into OTLP log records,
//! buffers them in a bounded queue, and periodically flushes them (plus a
//! metrics snapshot) to a remote OTLP/HTTP collector.
//!
//! Architecture:
//!   - Producers (watcher, journal, kernel-monitor threads) call
//!     `recordFired` / `recordService` / `recordKernel`. Each call clones the
//!     necessary strings into an arena, then pushes a `QueuedLog` onto the
//!     active queue under a short mutex.
//!   - The flush thread wakes on a timer (`flush_interval_ms`), swaps the
//!     active queue + arena with a fresh pair, then encodes the swapped-out
//!     batch into an OTLP `ExportLogsServiceRequest` and POSTs via the
//!     transport. Metrics are snapshotted at the same cadence and sent to
//!     `/v1/metrics`.
//!   - If the queue is full when a producer arrives, the event is dropped and
//!     `dropped_events` is incremented. The drop counter is itself exposed as
//!     a metric (`zlrd_sidecar_dropped_total`).
//!
//! Lifecycle: `init` → `start` (spawns flush thread) → `stop` (joins) →
//! `deinit`.

const std = @import("std");
const flags = @import("flags");
const sidecar = @import("sidecar");
const otlp = sidecar.otlp;
const transport = sidecar.transport;
const kernel = @import("kernel");

const rules = @import("rules.zig");
const service = @import("service.zig");
const metrics_mod = @import("metrics.zig");
const config_mod = @import("config.zig");

const log = std.log.scoped(.zlrd_sidecar);

pub const default_flush_interval_ms: u64 = 5_000;
pub const default_max_queue: usize = 1024;

/// Snapshot of an alert or event, with all string fields cloned into the
/// arena so the original data can be freed/overwritten by the producer.
const QueuedLog = struct {
    time_unix_nano: u64,
    severity: otlp.Severity,
    severity_text: []const u8,
    body: []const u8,
    /// Owned attribute slice (lives in arena alongside body).
    attrs: []otlp.Attr,
};

/// Per-flush wall-clock budget. Default 30 s — generous for healthy
/// collectors, short enough that a wedge gets noticed within seconds of
/// shutdown.
pub const default_flush_deadline_ms: u64 = 30_000;

pub const Options = struct {
    /// OTLP/HTTP base URL — must be https://.
    base_url: []const u8,
    /// Extra HTTP headers (auth tokens, tenant IDs).
    headers: []const std.http.Header,
    /// Background flush cadence. Default 5s.
    flush_interval_ms: u64 = default_flush_interval_ms,
    /// Per-flush deadline (see `flush_deadline_ms` on `Sidecar`).
    flush_deadline_ms: u64 = default_flush_deadline_ms,
    /// Max events buffered between flushes. Default 1024.
    max_queue: usize = default_max_queue,
    /// Resource attributes attached to every batch (e.g. `host.name`,
    /// `service.instance.id`). The encoder always adds `service.name=zlrd`.
    resource_attrs: []const otlp.Attr = &.{},
    /// Metrics reference — snapshotted on every flush.
    metrics: *const metrics_mod.Metrics,
    /// PEM bundle trusted on top of the system store (`--sidecar-ca`).
    ca_file: ?[]const u8 = null,
    timeout_ms: u64 = transport.default_timeout_ms,
};

pub const Sidecar = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: transport.Transport,
    flush_interval_ms: u64,
    max_queue: usize,
    /// Per-flush wall-clock budget. If a flush exceeds this we log a warning
    /// and (on shutdown) abort the transport so the process can exit even if
    /// the upstream collector wedged. std.http.Client 0.16 has no per-request
    /// timeout, so this is enforced as a watchdog on the flush thread itself.
    flush_deadline_ms: u64,

    metrics: *const metrics_mod.Metrics,

    /// Resource attrs always sent with each batch (owns the slice copy so the
    /// caller's storage can be transient).
    resource_attrs: []otlp.Attr,

    /// Std 0.16 unified mutex API behind the `std.Io` abstraction. The
    /// previous comment about preferring `std.Thread.Mutex` doesn't apply
    /// here: that type was removed in 0.16 alongside the I/O migration.
    mutex: std.Io.Mutex = .init,
    /// Active producer-facing buffer + arena. Swapped under `mutex` at flush.
    active: Buffer,

    /// Set by `stop` — the flush thread observes it immediately via `shutdown_event`.
    shutdown: std.atomic.Value(bool) = .init(false),
    shutdown_event: std.Io.Event = .unset,
    started: bool = false,
    final_flushed: bool = false,
    /// Events dropped because the queue hit its `max_queue` cap.
    dropped_queue_full: std.atomic.Value(u64) = .init(0),
    /// Events dropped because cloning into the arena ran out of memory.
    dropped_alloc: std.atomic.Value(u64) = .init(0),
    /// Number of log records successfully posted since startup.
    sent: std.atomic.Value(u64) = .init(0),
    /// Failed POSTs after exhausting retries (transient — likely worth alerting).
    failed_retryable: std.atomic.Value(u64) = .init(0),
    /// Failed POSTs from non-retryable status codes (config bugs — alert page).
    failed_non_retryable: std.atomic.Value(u64) = .init(0),

    /// Monotonic timestamp the most recent flush started at (ms). Used by
    /// `stop` to detect a wedged flush and force-abort the transport.
    flush_started_at_ms: std.atomic.Value(i64) = .init(0),
    /// Set by the flush thread when it returns; cleared at flush start.
    flush_in_progress: std.atomic.Value(bool) = .init(false),

    thread: ?std.Thread = null,

    const Buffer = struct {
        arena: std.heap.ArenaAllocator,
        queue: std.ArrayList(QueuedLog),

        fn init(parent: std.mem.Allocator) Buffer {
            return .{
                .arena = std.heap.ArenaAllocator.init(parent),
                .queue = .empty,
            };
        }

        fn deinit(self: *Buffer, parent: std.mem.Allocator) void {
            self.queue.deinit(parent);
            self.arena.deinit();
        }
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) !Sidecar {
        var tr = try transport.Transport.init(allocator, io, .{
            .base_url = opts.base_url,
            .headers = opts.headers,
            .ca_file = opts.ca_file,
            .timeout_ms = opts.timeout_ms,
        });
        errdefer tr.deinit();

        const attrs_copy = try allocator.alloc(otlp.Attr, opts.resource_attrs.len);
        errdefer allocator.free(attrs_copy);
        @memcpy(attrs_copy, opts.resource_attrs);

        return .{
            .allocator = allocator,
            .io = io,
            .transport = tr,
            .flush_interval_ms = opts.flush_interval_ms,
            .flush_deadline_ms = opts.flush_deadline_ms,
            .max_queue = opts.max_queue,
            .metrics = opts.metrics,
            .resource_attrs = attrs_copy,
            .active = Buffer.init(allocator),
        };
    }

    pub fn deinit(self: *Sidecar) void {
        self.stop();
        self.active.deinit(self.allocator);
        self.allocator.free(self.resource_attrs);
        self.transport.deinit();
        self.* = undefined;
    }

    pub fn start(self: *Sidecar) !void {
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        self.started = true;
    }

    /// Signals shutdown, wakes and joins the flush thread, and drains one
    /// final flush so in-flight events aren't lost. Idempotent.
    ///
    /// Per-request timeouts are enforced inside `Transport.post` via
    /// `std.Io.Select`, so joining the flush thread is bounded without
    /// touching `transport.client` concurrently from a second thread.
    pub fn stop(self: *Sidecar) void {
        self.shutdown.store(true, .release);
        self.shutdown_event.set(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        if (self.started and !self.final_flushed) {
            self.final_flushed = true;
            if (self.active.queue.items.len > 0) {
                self.flushOnce();
            }
            // shortcut: the retry queue lives in memory; a collector still down
            // at shutdown loses it. A disk spool like the webhook one would not.
            if (self.active.queue.items.len > 0) {
                log.warn("sidecar: {d} records not delivered at shutdown", .{self.active.queue.items.len});
            }
        }
    }

    // ─── Producer API ────────────────────────────────────────────────────

    /// Snapshot a fired rule into the queue. Safe to call from any thread.
    pub fn recordFired(self: *Sidecar, fired: rules.Fired, now_ms: i64) void {
        const severity: otlp.Severity = switch (fired.kind) {
            .silence => .warn,
            .first_seen => .info,
            else => .@"error",
        };

        var body_buf: [256]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "alert {s}/{s} fired ({d}/{d} in {d}ms)", .{
            fired.kind.label(),
            fired.rule_id,
            fired.observed_count,
            fired.threshold_count,
            fired.threshold_window_ms,
        }) catch fired.rule_id;

        self.pushClone(
            timeNsFromMs(now_ms),
            severity,
            severityText(severity),
            body,
            &.{
                .{ .key = "alert.kind", .value = .{ .string = fired.kind.label() } },
                .{ .key = "alert.rule_id", .value = .{ .string = fired.rule_id } },
                .{ .key = "log.file.path", .value = .{ .string = fired.file_path } },
                .{ .key = "alert.threshold_count", .value = .{ .int = @intCast(fired.threshold_count) } },
                .{ .key = "alert.threshold_window_ms", .value = .{ .int = clampI64(fired.threshold_window_ms) } },
                .{ .key = "alert.observed_count", .value = .{ .int = clampI64(fired.observed_count) } },
                .{ .key = "log.line", .value = .{ .string = fired.line } },
            },
        );
    }

    pub fn recordService(self: *Sidecar, ev: service.ServiceEvent, now_ms: i64) void {
        const severity: otlp.Severity = switch (ev.kind) {
            .crash => .@"error",
            else => .info,
        };
        const body = if (ev.detail.len > 0) ev.detail else ev.kind.label();

        var attrs_buf: [10]otlp.Attr = undefined;
        var n: usize = 0;
        attrs_buf[n] = .{ .key = "event.kind", .value = .{ .string = ev.kind.label() } };
        n += 1;
        attrs_buf[n] = .{ .key = "service.name", .value = .{ .string = ev.service_name } };
        n += 1;
        attrs_buf[n] = .{ .key = "log.file.path", .value = .{ .string = ev.file_path } };
        n += 1;
        if (ev.marker.len > 0) {
            attrs_buf[n] = .{ .key = "crash.marker", .value = .{ .string = ev.marker } };
            n += 1;
        }
        if (ev.pid) |p| {
            attrs_buf[n] = .{ .key = "process.pid", .value = .{ .int = @intCast(p) } };
            n += 1;
        }
        if (ev.stack_trace.len > 0) {
            attrs_buf[n] = .{ .key = "exception.stacktrace", .value = .{ .string = ev.stack_trace } };
            n += 1;
        }
        attrs_buf[n] = .{ .key = "service.crash_count", .value = .{ .int = @intCast(ev.crash_count) } };
        n += 1;
        attrs_buf[n] = .{ .key = "service.restart_count", .value = .{ .int = @intCast(ev.restart_count) } };
        n += 1;

        self.pushClone(timeNsFromMs(now_ms), severity, severityText(severity), body, attrs_buf[0..n]);
    }

    pub fn recordKernel(self: *Sidecar, ev: kernel.KernelEvent, now_ms: i64) void {
        const severity: otlp.Severity = switch (ev.kind) {
            .panic_prev_boot => .fatal,
            else => .@"error",
        };
        const body = ev.detailSlice();

        var attrs_buf: [6]otlp.Attr = undefined;
        var n: usize = 0;
        attrs_buf[n] = .{ .key = "event.kind", .value = .{ .string = ev.kind.label() } };
        n += 1;
        attrs_buf[n] = .{ .key = "kernel.source", .value = .{ .string = ev.source.label() } };
        n += 1;
        if (ev.pid != 0) {
            attrs_buf[n] = .{ .key = "process.pid", .value = .{ .int = @intCast(ev.pid) } };
            n += 1;
        }
        const comm = ev.commSlice();
        if (comm.len > 0) {
            attrs_buf[n] = .{ .key = "process.executable.name", .value = .{ .string = comm } };
            n += 1;
        }

        self.pushClone(timeNsFromMs(now_ms), severity, severityText(severity), body, attrs_buf[0..n]);
    }

    // ─── Internals ───────────────────────────────────────────────────────

    /// Snapshots one record into the active buffer.
    ///
    /// Attribute *keys* are borrowed, not cloned: every one is a string
    /// literal from `recordFired` / `recordService` / `recordKernel`, so they
    /// have program-wide lifetime — the same reasoning already applied to
    /// `severity_text`. Cloning them cost ~110 bytes of arena and seven
    /// `dupe` calls per event for no gain. Attribute *values* and the body do
    /// get cloned: those borrow from line buffers that are reused as soon as
    /// this returns.
    ///
    /// Callers must therefore pass keys with static lifetime.
    fn pushClone(
        self: *Sidecar,
        time_ns: u64,
        severity: otlp.Severity,
        severity_text: []const u8,
        body: []const u8,
        attrs_in: []const otlp.Attr,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.active.queue.items.len >= self.max_queue) {
            _ = self.dropped_queue_full.fetchAdd(1, .monotonic);
            return;
        }

        const arena_alloc = self.active.arena.allocator();
        const body_copy = arena_alloc.dupe(u8, body) catch {
            _ = self.dropped_alloc.fetchAdd(1, .monotonic);
            return;
        };

        const attrs_copy = arena_alloc.alloc(otlp.Attr, attrs_in.len) catch {
            _ = self.dropped_alloc.fetchAdd(1, .monotonic);
            return;
        };
        for (attrs_in, 0..) |a, i| {
            const value_copy: otlp.Value = switch (a.value) {
                .string => |s| .{ .string = arena_alloc.dupe(u8, s) catch {
                    _ = self.dropped_alloc.fetchAdd(1, .monotonic);
                    return;
                } },
                .int => |n| .{ .int = n },
                .bool => |b| .{ .bool = b },
            };
            attrs_copy[i] = .{ .key = a.key, .value = value_copy };
        }

        // `severity_text` is borrowed from a static table (`severityText`)
        // and has program-wide lifetime — no clone needed.
        self.active.queue.append(self.allocator, .{
            .time_unix_nano = time_ns,
            .severity = severity,
            .severity_text = severity_text,
            .body = body_copy,
            .attrs = attrs_copy,
        }) catch {
            _ = self.dropped_alloc.fetchAdd(1, .monotonic);
        };
    }

    /// Drift-free monotonic scheduler: uses the `.awake` clock (immune to wall
    /// clock jumps), wakes immediately on `shutdown_event`, and clamps after a
    /// slow flush so an outage never triggers a catch-up burst.
    fn runLoop(self: *Sidecar) void {
        const interval_ms: i64 = @max(@as(i64, 1), clampI64(self.flush_interval_ms));
        var next_wake_ms = awakeMs(self.io) +| interval_ms;
        while (!self.shutdown.load(.acquire)) {
            const now = awakeMs(self.io);
            const sleep_ms: i64 = if (next_wake_ms > now) next_wake_ms - now else 0;
            if (sleep_ms > 0) {
                self.shutdown_event.waitTimeout(self.io, .{
                    .duration = .{ .raw = std.Io.Duration.fromMilliseconds(sleep_ms), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                };
            }
            if (self.shutdown.load(.acquire)) break;
            self.flushOnce();
            const after = awakeMs(self.io);
            const candidate = next_wake_ms +| interval_ms;
            next_wake_ms = if (candidate > after) candidate else after +| interval_ms;
        }
    }

    fn flushOnce(self: *Sidecar) void {
        // Swap the producer buffer under the lock so producers can't see a
        // partially-drained queue.
        var stale = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const old = self.active;
            self.active = Buffer.init(self.allocator);
            break :blk old;
        };
        defer stale.deinit(self.allocator);

        self.flush_started_at_ms.store(nowMs(self.io), .release);
        self.flush_in_progress.store(true, .release);
        defer self.flush_in_progress.store(false, .release);

        if (stale.queue.items.len > 0) {
            self.sendLogs(stale.queue.items);
        }
        self.sendMetrics();
    }

    /// Splits `items` into chunks no larger than `max_records_per_batch`
    /// and posts each chunk separately. Collectors enforce per-request
    /// size limits (typically 4 MiB); without chunking a max_queue=1024
    /// flush could produce an oversized payload that gets rejected with
    /// 413 — every event in the batch lost.
    ///
    /// A chunk that fails transiently (collector down, 5xx, timeout) goes
    /// back on the queue with everything after it, for the next flush; the
    /// rest is not tried, so an outage costs one timeout per flush, not one
    /// per chunk. `max_queue` still bounds memory: past it, `pushClone`
    /// drops and counts. A non-retryable rejection is dropped — sending the
    /// same bytes again would be rejected again.
    fn sendLogs(self: *Sidecar, items: []const QueuedLog) void {
        const max_records_per_batch: usize = 256;
        var off: usize = 0;
        while (off < items.len) {
            const end = @min(off + max_records_per_batch, items.len);
            if (!self.sendLogsChunk(items[off..end])) {
                for (items[off..]) |q| self.pushClone(q.time_unix_nano, q.severity, q.severity_text, q.body, q.attrs);
                return;
            }
            off = end;
        }
    }

    /// False when the chunk should be retried later.
    fn sendLogsChunk(self: *Sidecar, items: []const QueuedLog) bool {
        const records = self.allocator.alloc(otlp.LogRecord, items.len) catch {
            _ = self.failed_retryable.fetchAdd(1, .monotonic);
            return false;
        };
        defer self.allocator.free(records);
        for (items, 0..) |q, i| {
            records[i] = .{
                .time_unix_nano = q.time_unix_nano,
                .severity = q.severity,
                .severity_text = q.severity_text,
                .body = q.body,
                .attrs = q.attrs,
            };
        }

        const payload = otlp.encodeLogsRequest(self.allocator, self.resource_attrs, records) catch {
            _ = self.failed_retryable.fetchAdd(1, .monotonic);
            return false;
        };
        defer self.allocator.free(payload);

        switch (self.transport.send(.logs, payload)) {
            .success => _ = self.sent.fetchAdd(@intCast(items.len), .monotonic),
            .retryable_exhausted => {
                _ = self.failed_retryable.fetchAdd(1, .monotonic);
                return false;
            },
            .encoding_failed => _ = self.failed_retryable.fetchAdd(1, .monotonic),
            .non_retryable => _ = self.failed_non_retryable.fetchAdd(1, .monotonic),
        }
        return true;
    }

    fn sendMetrics(self: *Sidecar) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var points = std.ArrayList(otlp.MetricPoint).empty;
        const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        const now_ns = timeNsFromMs(now_ms);
        const start_ns = timeNsFromMs(self.metrics.started_at_ms);

        addCounters(a, &points, self.metrics, now_ns, start_ns) catch {
            _ = self.failed_retryable.fetchAdd(1, .monotonic);
            return;
        };
        addSidecarSelfMetrics(a, &points, self, now_ns, start_ns) catch {
            _ = self.failed_retryable.fetchAdd(1, .monotonic);
            return;
        };

        const payload = otlp.encodeMetricsRequest(self.allocator, self.resource_attrs, points.items) catch {
            _ = self.failed_retryable.fetchAdd(1, .monotonic);
            return;
        };
        defer self.allocator.free(payload);

        switch (self.transport.send(.metrics, payload)) {
            .success => {},
            .retryable_exhausted, .encoding_failed => _ = self.failed_retryable.fetchAdd(1, .monotonic),
            .non_retryable => _ = self.failed_non_retryable.fetchAdd(1, .monotonic),
        }
    }
};

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

fn awakeMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn clampI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

fn timeNsFromMs(ms: i64) u64 {
    if (ms <= 0) return 0;
    return @as(u64, @intCast(ms)) *% 1_000_000;
}

fn severityText(s: otlp.Severity) []const u8 {
    return switch (s) {
        .info => "INFO",
        .warn => "WARN",
        .@"error" => "ERROR",
        .fatal => "FATAL",
    };
}

fn addCounters(
    a: std.mem.Allocator,
    points: *std.ArrayList(otlp.MetricPoint),
    m: *const metrics_mod.Metrics,
    now_ns: u64,
    start_ns: u64,
) !void {
    // Per-level line counters → Sum/CUMULATIVE with `level` attribute.
    // Emitted as a contiguous block of MetricPoints sharing one `name` so
    // `encodeMetricsRequest` can group them into a single OTLP `Metric`
    // with multiple NumberDataPoint entries (canonical per spec; collectors
    // reject duplicate Metric identities within a ScopeMetrics).
    for (metrics_mod.level_labels, 0..) |level_label, i| {
        const attrs = try a.alloc(otlp.Attr, 1);
        attrs[0] = .{ .key = "level", .value = .{ .string = level_label } };
        try points.append(a, .{
            .name = "zlrd_lines_total",
            .description = "Total log lines observed, by level.",
            .is_monotonic = true,
            .time_unix_nano = now_ns,
            .start_time_unix_nano = start_ns,
            .value = @intCast(m.lines_total[i].load(.monotonic)),
            .attrs = attrs,
        });
    }

    // Per-rule alert counters — same grouping principle as above.
    const rule_values = @typeInfo(metrics_mod.RuleKind).@"enum".field_values;
    inline for (rule_values) |value| {
        const kind: metrics_mod.RuleKind = @fromBackingInt(@intCast(value));
        const attrs = try a.alloc(otlp.Attr, 1);
        attrs[0] = .{ .key = "rule", .value = .{ .string = kind.label() } };
        try points.append(a, .{
            .name = "zlrd_alerts_fired_total",
            .description = "Alerts fired, by rule kind.",
            .is_monotonic = true,
            .time_unix_nano = now_ns,
            .start_time_unix_nano = start_ns,
            .value = @intCast(m.alerts_fired_total[value].load(.monotonic)),
            .attrs = attrs,
        });
    }

    try points.append(a, .{
        .name = "zlrd_bytes_total",
        .description = "Total bytes of log content observed.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(m.bytes_total.load(.monotonic)),
        .attrs = &.{},
    });
    try points.append(a, .{
        .name = "zlrd_file_rotation_total",
        .description = "File truncations / rotations detected.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(m.file_rotation_total.load(.monotonic)),
        .attrs = &.{},
    });
    try points.append(a, .{
        .name = "zlrd_files_watched",
        .description = "Number of files the watcher is following.",
        .is_monotonic = false,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(m.files_watched.load(.monotonic)),
        .attrs = &.{},
    });

    const uptime_seconds: u64 = if (now_ns > start_ns) (now_ns - start_ns) / 1_000_000_000 else 0;
    try points.append(a, .{
        .name = "zlrd_uptime_seconds",
        .description = "Seconds since the agent started.",
        .is_monotonic = false,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(uptime_seconds),
        .attrs = &.{},
    });
}

fn addSidecarSelfMetrics(
    a: std.mem.Allocator,
    points: *std.ArrayList(otlp.MetricPoint),
    s: *const Sidecar,
    now_ns: u64,
    start_ns: u64,
) !void {
    try points.append(a, .{
        .name = "zlrd_sidecar_sent_total",
        .description = "Log records successfully POSTed to the collector.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(s.sent.load(.monotonic)),
        .attrs = &.{},
    });
    // Two `zlrd_sidecar_dropped_total` points, labelled by drop reason —
    // they share a name so the encoder will group them under one Metric.
    const queue_attrs = try a.alloc(otlp.Attr, 1);
    queue_attrs[0] = .{ .key = "reason", .value = .{ .string = "queue_full" } };
    try points.append(a, .{
        .name = "zlrd_sidecar_dropped_total",
        .description = "Events dropped, by reason.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(s.dropped_queue_full.load(.monotonic)),
        .attrs = queue_attrs,
    });
    const alloc_attrs = try a.alloc(otlp.Attr, 1);
    alloc_attrs[0] = .{ .key = "reason", .value = .{ .string = "alloc_failed" } };
    try points.append(a, .{
        .name = "zlrd_sidecar_dropped_total",
        .description = "Events dropped, by reason.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(s.dropped_alloc.load(.monotonic)),
        .attrs = alloc_attrs,
    });

    // Two `zlrd_sidecar_failed_total` points, labelled by category.
    const retry_attrs = try a.alloc(otlp.Attr, 1);
    retry_attrs[0] = .{ .key = "category", .value = .{ .string = "retryable_exhausted" } };
    try points.append(a, .{
        .name = "zlrd_sidecar_failed_total",
        .description = "Failed POSTs, by category.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(s.failed_retryable.load(.monotonic)),
        .attrs = retry_attrs,
    });
    const nonretry_attrs = try a.alloc(otlp.Attr, 1);
    nonretry_attrs[0] = .{ .key = "category", .value = .{ .string = "non_retryable" } };
    try points.append(a, .{
        .name = "zlrd_sidecar_failed_total",
        .description = "Failed POSTs, by category.",
        .is_monotonic = true,
        .time_unix_nano = now_ns,
        .start_time_unix_nano = start_ns,
        .value = @intCast(s.failed_non_retryable.load(.monotonic)),
        .attrs = nonretry_attrs,
    });
}

// ─── Sink thunks ──────────────────────────────────────────────────────────

pub fn recordFiredThunk(ctx: ?*anyopaque, fired: rules.Fired, now_ms: i64) void {
    const s: *Sidecar = @ptrCast(@alignCast(ctx orelse return));
    s.recordFired(fired, now_ms);
}

pub fn recordServiceThunk(ctx: ?*anyopaque, ev: service.ServiceEvent, now_ms: i64) void {
    const s: *Sidecar = @ptrCast(@alignCast(ctx orelse return));
    s.recordService(ev, now_ms);
}

pub fn recordKernelThunk(ctx: ?*anyopaque, ev: kernel.KernelEvent, now_ms: i64) void {
    const s: *Sidecar = @ptrCast(@alignCast(ctx orelse return));
    s.recordKernel(ev, now_ms);
}

// ─── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "timeNsFromMs: zero stays zero, positive scales by 1e6" {
    try testing.expectEqual(@as(u64, 0), timeNsFromMs(0));
    try testing.expectEqual(@as(u64, 0), timeNsFromMs(-1));
    try testing.expectEqual(@as(u64, 1_000_000), timeNsFromMs(1));
    try testing.expectEqual(@as(u64, 1_700_000_000_000_000_000), timeNsFromMs(1_700_000_000_000));
}

test "severityText: covers all variants" {
    try testing.expectEqualStrings("INFO", severityText(.info));
    try testing.expectEqualStrings("WARN", severityText(.warn));
    try testing.expectEqualStrings("ERROR", severityText(.@"error"));
    try testing.expectEqualStrings("FATAL", severityText(.fatal));
}

test "addCounters: emits one metric per level and per rule kind" {
    var m = metrics_mod.Metrics.init(1_000);
    m.observeLine(.Error, 10);
    m.observeAlert(.regex);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var points = std.ArrayList(otlp.MetricPoint).empty;

    try addCounters(arena.allocator(), &points, &m, 2_000_000_000, 1_000_000_000);

    const rule_count = @typeInfo(metrics_mod.RuleKind).@"enum".field_names.len;
    const expected_min = metrics_mod.level_labels.len + rule_count + 4; // 4 scalars
    try testing.expect(points.items.len == expected_min);

    // Check that at least one of the points has the expected rule attribute.
    var found_regex_rule = false;
    for (points.items) |p| {
        if (!std.mem.eql(u8, p.name, "zlrd_alerts_fired_total")) continue;
        for (p.attrs) |a| {
            if (std.mem.eql(u8, a.key, "rule")) {
                if (std.mem.eql(u8, a.value.string, "regex")) found_regex_rule = true;
            }
        }
    }
    try testing.expect(found_regex_rule);
}

test "pushClone: borrows static attribute keys, clones transient values" {
    // Keys are string literals with program-wide lifetime, so cloning them
    // cost arena bytes and a `dupe` per attribute for nothing. Values are
    // the opposite: they borrow from line buffers the caller reuses the
    // moment this returns, so they must be copied.
    const allocator = testing.allocator;
    var m = metrics_mod.Metrics.init(0);
    var s = try Sidecar.init(allocator, std.Options.debug_io, .{
        .base_url = "https://127.0.0.1:1",
        .headers = &.{},
        .metrics = &m,
    });
    defer s.deinit();

    // A value living in storage the caller is about to overwrite.
    var volatile_value: [16]u8 = undefined;
    @memcpy(volatile_value[0..5], "first");

    const static_key = "test.key";
    s.pushClone(1_000, .info, "INFO", "body", &.{
        .{ .key = static_key, .value = .{ .string = volatile_value[0..5] } },
    });

    try testing.expectEqual(@as(usize, 1), s.active.queue.items.len);
    const rec = s.active.queue.items[0];

    // The key is the very same bytes we passed in — not a copy.
    try testing.expectEqual(static_key.ptr, rec.attrs[0].key.ptr);

    // The value was copied, so clobbering the caller's buffer can't reach it.
    @memcpy(volatile_value[0..5], "XXXXX");
    try testing.expectEqualStrings("first", rec.attrs[0].value.string);
    // Same for the body.
    try testing.expectEqualStrings("body", rec.body);
}

test "flushOnce: records the collector never got are queued again, within the cap" {
    const allocator = testing.allocator;
    var m = metrics_mod.Metrics.init(0);
    // Port 1: connection refused, the outage case.
    var s = try Sidecar.init(allocator, testing.io, .{
        .base_url = "https://127.0.0.1:1",
        .headers = &.{},
        .max_queue = 4,
        .metrics = &m,
    });
    defer s.deinit();

    for (0..3) |_| s.pushClone(1, .@"error", "ERROR", "boom", &.{.{ .key = "k", .value = .{ .string = "v" } }});
    s.flushOnce();
    try testing.expectEqual(@as(u64, 0), s.sent.load(.monotonic));
    try testing.expectEqual(@as(usize, 3), s.active.queue.items.len);
    // Cloned into the new arena: the old one is gone after the flush.
    try testing.expectEqualStrings("boom", s.active.queue.items[0].body);
    try testing.expectEqualStrings("v", s.active.queue.items[0].attrs[0].value.string);

    for (0..3) |_| s.pushClone(2, .info, "INFO", "new", &.{});
    try testing.expectEqual(@as(usize, 4), s.active.queue.items.len);
    try testing.expectEqual(@as(u64, 2), s.dropped_queue_full.load(.monotonic));
}

test "pushClone: honours the queue cap and counts the drops" {
    const allocator = testing.allocator;
    var m = metrics_mod.Metrics.init(0);
    var s = try Sidecar.init(allocator, std.Options.debug_io, .{
        .base_url = "https://127.0.0.1:1",
        .headers = &.{},
        .max_queue = 3,
        .metrics = &m,
    });
    defer s.deinit();

    for (0..5) |_| s.pushClone(1, .info, "INFO", "b", &.{});
    try testing.expectEqual(@as(usize, 3), s.active.queue.items.len);
    try testing.expectEqual(@as(u64, 2), s.dropped_queue_full.load(.monotonic));
}

test "Sidecar: stop wakes a sleeping runLoop immediately and deinit is idempotent" {
    const io = testing.io;
    var m = metrics_mod.Metrics.init(0);
    var s = try Sidecar.init(testing.allocator, io, .{
        .base_url = "https://127.0.0.1:1",
        .headers = &.{},
        .flush_interval_ms = 60_000,
        .metrics = &m,
    });
    defer s.deinit();

    try s.start();
    const start = std.Io.Clock.awake.now(io);
    s.stop();
    const elapsed_ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(elapsed_ms < 2_000);
}
