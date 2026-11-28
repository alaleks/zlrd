//! Alert dispatcher: turns a fired rule into a structured JSON payload and
//! fans it out to the configured sinks (stderr, file, webhooks). On exit-mode,
//! it sets a flag that the main loop polls.
//!
//! Webhook delivery is delegated to `webhook.zig`; this module never blocks
//! the watcher loop on outbound network I/O for longer than the per-call HTTP
//! timeout.

const std = @import("std");

const config = @import("config.zig");
const metrics = @import("metrics.zig");
const rules = @import("rules.zig");
const kernel = @import("kernel");
const notify = @import("notify");
const state = @import("state");
const service = @import("service.zig");

/// Hooks set by the watcher / main loop so this file does not have to depend
/// on `webhook.zig` (which pulls in std.http). Set after construction.
pub const WebhookSender = *const fn (ctx: ?*anyopaque, url: []const u8, payload: []const u8) void;

/// Sidecar sink: three thunks that mirror the three dispatch entry points.
/// Set after construction via `setSidecarSink`. Implementations live in
/// `sidecar.zig` — they enqueue OTLP log records for async delivery.
pub const SidecarSink = struct {
    record_fired: *const fn (ctx: ?*anyopaque, fired: rules.Fired, now_ms: i64) void,
    record_kernel: *const fn (ctx: ?*anyopaque, ev: kernel.KernelEvent, now_ms: i64) void,
    record_service: *const fn (ctx: ?*anyopaque, ev: service.ServiceEvent, now_ms: i64) void,
    ctx: ?*anyopaque,
};

/// Thunk that adapts `Dispatcher.dispatchKernel` to the `kernel.Sink`
/// signature. `ctx` must be a `*Dispatcher`. Reads wall-clock ms internally
/// so callers don't have to thread `std.Io` through.
pub fn kernelSinkThunk(ctx: ?*anyopaque, event: kernel.KernelEvent) void {
    const d: *Dispatcher = @ptrCast(@alignCast(ctx orelse return));
    const now_ms = std.Io.Timestamp.now(d.io, .real).toMilliseconds();
    d.dispatchKernel(event, now_ms);
}

pub const Dispatcher = struct {
    io: std.Io,
    sinks: config.SinkConfig,
    file: ?std.Io.File,
    file_offset: u64,
    /// Serialises every sink write. The dispatchers run concurrently — the
    /// watcher thread, one thread per journal source, and the kernel
    /// monitor all call in — so without this two alerts interleave inside a
    /// single record.
    sink_mutex: std.Io.Mutex,
    metrics: *metrics.Metrics,
    exit_flag: std.atomic.Value(bool),
    alert_exit: bool,
    webhook_sender: ?WebhookSender,
    webhook_ctx: ?*anyopaque,
    sidecar_sink: ?SidecarSink,
    /// Durable bookkeeping, when `--no-state` did not turn it off. The
    /// dispatcher is the single point every kind of event passes through,
    /// which makes it the one place the store has to be wired into.
    store: ?*state.Store,

    pub fn init(
        io: std.Io,
        sinks: config.SinkConfig,
        m: *metrics.Metrics,
        alert_exit: bool,
    ) !Dispatcher {
        var file: ?std.Io.File = null;
        var offset: u64 = 0;
        if (sinks.file_path) |path| {
            // `read` is not for reading the file back — it widens the Windows
            // access mask. Without it NtCreateFile grants GENERIC_WRITE only,
            // and the `length()` below issues NtQueryInformationFile(.All),
            // which needs FILE_READ_ATTRIBUTES and fails with AccessDenied.
            // POSIX does not care, so the alert file sink was dead on Windows
            // for every release until CI started running the tests there.
            // The caller only prints the error name; without the path a
            // unit with an unwritable log dir just says "permission denied".
            const opened = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true }) catch |err| {
                std.log.scoped(.zlrd_alert).err("--alert-file {s}: {t}", .{ path, err });
                return err;
            };
            errdefer opened.close(io);
            offset = try opened.length(io);
            file = opened;
        }
        return .{
            .io = io,
            .sinks = sinks,
            .file = file,
            .file_offset = offset,
            .sink_mutex = .init,
            .metrics = m,
            .exit_flag = .init(false),
            .alert_exit = alert_exit,
            .webhook_sender = null,
            .webhook_ctx = null,
            .sidecar_sink = null,
            .store = null,
        };
    }

    pub fn setWebhookSender(self: *Dispatcher, sender: WebhookSender, ctx: ?*anyopaque) void {
        self.webhook_sender = sender;
        self.webhook_ctx = ctx;
    }

    pub fn setSidecarSink(self: *Dispatcher, sink: SidecarSink) void {
        self.sidecar_sink = sink;
    }

    pub fn setStore(self: *Dispatcher, store: *state.Store) void {
        self.store = store;
    }

    pub fn deinit(self: *Dispatcher) void {
        if (self.file) |f| f.close(self.io);
        self.file = null;
    }

    pub fn shouldExit(self: *const Dispatcher) bool {
        return self.exit_flag.load(.monotonic);
    }

    /// Fan out a service-lifecycle event to the same sinks. Uses the
    /// service payload schema (`formatServiceEventJson`), which is distinct
    /// from rule alerts (no threshold/window, has stack_trace).
    pub fn dispatchService(self: *Dispatcher, event: service.ServiceEvent, now_ms: i64) void {
        const rule_kind: metrics.RuleKind = switch (event.kind) {
            .crash => .service_crash,
            .stop => .service_stop,
            .restart => .service_restart,
        };
        self.metrics.observeAlert(rule_kind);
        switch (event.kind) {
            .crash => self.metrics.observeService(event.service_name, .crash),
            .restart => self.metrics.observeService(event.service_name, .restart),
            .stop => {},
        }

        // Stack traces run up to 4 KiB; 16 KiB leaves headroom for JSON
        // escaping. If a pathological control-heavy trace still overflows,
        // retry with a bounded trace so the crash is never silently dropped.
        var buf: [16 * 1024]u8 = undefined;
        var stamped: [16 * 1024 + max_host_bytes]u8 = undefined;
        const rendered = formatServiceEventJson(&buf, event, now_ms) catch blk: {
            var trimmed = event;
            trimmed.stack_trace = trimmed.stack_trace[0..@min(trimmed.stack_trace.len, 2048)];
            trimmed.detail = trimmed.detail[0..@min(trimmed.detail.len, 256)];
            break :blk formatServiceEventJson(&buf, trimmed, now_ms) catch null;
        };
        const payload: ?[]const u8 = if (rendered) |r|
            stampHost(&stamped, self.sinks.host_id, r) catch null
        else
            null;

        // `.crash` is the only durability-critical kind here — `stop` and
        // `restart` are housekeeping that don't justify a per-record fsync.
        const sync_to_disk = event.kind == .crash;

        if (payload) |p| {
            if (self.sinks.stderr) self.writeStderr(p);
            if (self.file != null) self.writeFile(p, sync_to_disk);
            self.fanOut(p, .{
                .event = switch (event.kind) {
                    .crash => .service_crash,
                    .stop => .service_stop,
                    .restart => .service_restart,
                },
                .subject = event.service_name,
                .source = event.file_path,
                .marker = event.marker,
                .detail = event.detail,
                .trace = event.stack_trace,
                .pid = event.pid,
                .crash_count = event.crash_count,
                .restart_count = event.restart_count,
            });
        } else {
            std.log.scoped(.zlrd_alert).warn("service alert for '{s}' exceeded format buffer; skipping JSON sinks", .{event.service_name});
        }
        if (self.store) |st| st.record(.{
            .ts_ms = now_ms,
            .kind = rule_kind.label(),
            .subject = event.service_name,
            .source = event.file_path,
            .detail = event.detail,
            .marker = event.marker,
            .trace = event.stack_trace,
            // The tracker owns these for the life of the process; it was
            // seeded from the store at startup, so they already include
            // everything previous runs saw.
            .counts = .{ .crash = event.crash_count, .restart = event.restart_count },
            .durable = sync_to_disk,
        });
        if (self.sidecar_sink) |sink| sink.record_service(sink.ctx, event, now_ms);
        if (self.alert_exit) self.exit_flag.store(true, .monotonic);
    }

    /// Fan out a kernel-level event to the same sinks. Distinct from
    /// `dispatch` because kernel events have their own payload schema
    /// (rendered by `kernel.formatEventJson`).
    pub fn dispatchKernel(self: *Dispatcher, event: kernel.KernelEvent, now_ms: i64) void {
        const rule_kind: metrics.RuleKind = switch (event.kind) {
            .oom => .kernel_oom,
            .segfault => .kernel_segfault,
            .panic_prev_boot => .kernel_panic,
        };
        self.metrics.observeAlert(rule_kind);
        self.metrics.observeKernel(switch (event.kind) {
            .oom => .oom,
            .segfault => .segfault,
            .panic_prev_boot => .panic,
        });

        // `comm[16]` + `detail[128]` can expand up to 6x under `\u00XX` JSON
        // escaping (~970 bytes); 2 KiB covers every possible kernel event.
        var buf: [2048]u8 = undefined;
        var stamped: [2048 + max_host_bytes]u8 = undefined;
        const rendered = kernel.formatEventJson(&buf, event, now_ms) catch null;
        const payload: ?[]const u8 = if (rendered) |r|
            stampHost(&stamped, self.sinks.host_id, r) catch null
        else
            null;

        const comm = event.comm[0..event.comm_len];
        const detail = event.detail[0..event.detail_len];

        if (payload) |p| {
            if (self.sinks.stderr) self.writeStderr(p);
            // Every kernel event is durability-critical — the next instant may
            // be a panic that takes the box down.
            if (self.file != null) self.writeFile(p, true);
            self.fanOut(p, .{
                .event = switch (event.kind) {
                    .oom => .kernel_oom,
                    .segfault => .kernel_segfault,
                    .panic_prev_boot => .kernel_panic,
                },
                .subject = comm,
                .source = event.source.label(),
                .detail = detail,
                .pid = event.pid,
            });
        } else {
            std.log.scoped(.zlrd_alert).warn("kernel alert for '{s}' exceeded format buffer; skipping JSON sinks", .{comm});
        }
        if (self.store) |st| st.record(.{
            .ts_ms = now_ms,
            .kind = rule_kind.label(),
            .subject = comm,
            .source = event.source.label(),
            .detail = detail,
            .durable = true,
        });
        if (self.sidecar_sink) |sink| sink.record_kernel(sink.ctx, event, now_ms);
        if (self.alert_exit) self.exit_flag.store(true, .monotonic);
    }

    /// Fan out a single fired rule to all enabled sinks. Each sink is
    /// best-effort: a failing webhook does not prevent the file/stderr write.
    pub fn dispatch(self: *Dispatcher, fired: rules.Fired, now_ms: i64) void {
        self.metrics.observeAlert(fired.kind);

        // Render once into a stack buffer, reuse for all sinks. 16 KiB covers
        // the 8 KiB upstream line cap plus typical JSON escaping; if a
        // control-heavy line still overflows, retry with a truncated line so
        // the alert is never silently dropped.
        var buf: [16 * 1024]u8 = undefined;
        var stamped: [16 * 1024 + max_host_bytes]u8 = undefined;
        const rendered = formatAlert(&buf, fired, now_ms) catch blk: {
            var trimmed = fired;
            trimmed.line = trimmed.line[0..@min(trimmed.line.len, 2048)];
            break :blk formatAlert(&buf, trimmed, now_ms) catch null;
        };
        const payload: ?[]const u8 = if (rendered) |r|
            stampHost(&stamped, self.sinks.host_id, r) catch null
        else
            null;

        // Rule alerts (error_rate, regex, first_seen, silence) don't earn
        // an fsync — they're statistical, not crash forensics. Skipping
        // the sync keeps the watcher thread unblocked under bursty match
        // rates on slow filesystems (NFS, etc.).
        if (payload) |p| {
            if (self.sinks.stderr) self.writeStderr(p);
            if (self.file != null) self.writeFile(p, false);
            self.fanOut(p, .{
                .event = switch (fired.kind) {
                    .error_rate => .error_rate,
                    .regex => .regex,
                    .first_seen => .first_seen,
                    .silence => .silence,
                    // Lifecycle and kernel kinds arrive through their own
                    // entry points and never reach a `Fired`.
                    else => .error_rate,
                },
                .subject = fired.rule_id,
                .source = fired.file_path,
                .detail = fired.line,
                .observed = fired.observed_count,
                .threshold = fired.threshold_count,
                .window_ms = fired.threshold_window_ms,
            });
        } else {
            std.log.scoped(.zlrd_alert).warn("rule alert '{s}' exceeded format buffer; skipping JSON sinks", .{fired.rule_id});
        }
        if (self.store) |st| st.record(.{
            .ts_ms = now_ms,
            .kind = fired.kind.label(),
            .subject = fired.rule_id,
            .source = fired.file_path,
            .detail = fired.line,
        });
        if (self.sidecar_sink) |sink| sink.record_fired(sink.ctx, fired, now_ms);
        if (self.alert_exit) self.exit_flag.store(true, .monotonic);
    }

    /// POSTs to every configured destination: the raw JSON payload to the
    /// ones that want a collector's document, and a rendered message to the
    /// ones that are a chat app.
    ///
    /// Rendering happens here, on the thread that produced the event, rather
    /// than in the sender: `webhook.Sender` queues `(url, body)` pairs and
    /// copies both, so a body that is already final costs it nothing new and
    /// the queue stays unaware that templating exists at all.
    fn fanOut(self: *Dispatcher, payload: []const u8, view_in: notify.Alert) void {
        const send = self.webhook_sender orelse return;
        var view = view_in;
        view.host = self.sinks.host_id;
        var body: [notify.max_body_bytes]u8 = undefined;
        for (self.sinks.webhooks) |target| {
            if (target.kind == .raw) {
                send(self.webhook_ctx, target.url, payload);
                continue;
            }
            const rendered = notify.render(&body, target, view) catch |err| {
                std.log.scoped(.zlrd_alert).warn("{t} body for {s}: {t}", .{ target.kind, target.url, err });
                continue;
            };
            send(self.webhook_ctx, target.url, rendered);
        }
    }

    /// Writes one alert record to stderr.
    ///
    /// The payload and its newline go out under the lock. Emitting them as
    /// two unguarded writes let a concurrent dispatch land between them,
    /// producing `{...}{...}\n\n` — two records merged onto one line and an
    /// empty line after, which breaks any JSONL consumer. `writeFile` was
    /// already fixed for exactly this; stderr had been left behind.
    fn writeStderr(self: *Dispatcher, payload: []const u8) void {
        const stderr = std.Io.File.stderr();
        self.sink_mutex.lockUncancelable(self.io);
        defer self.sink_mutex.unlock(self.io);
        stderr.writeStreamingAll(self.io, payload) catch return;
        stderr.writeStreamingAll(self.io, "\n") catch return;
    }

    fn writeFile(self: *Dispatcher, payload: []const u8, sync_to_disk: bool) void {
        const f = self.file orelse return;

        // Combine payload + newline into a single buffer so the write is one
        // syscall. 20 KiB exceeds the 16 KiB render buffer + max_host_bytes + 1.
        var combined: [20 * 1024]u8 = undefined;
        if (payload.len + 1 > combined.len) {
            // Should never fire in practice — the biggest renderer (service
            // events) writes into an 8 KiB buffer, well under this cap. But
            // silently dropping the alert is worse than logging the fact:
            // an operator has no other signal that an event was lost.
            std.log.scoped(.zlrd_alert).warn(
                "alert file: payload {d}B exceeds writeFile cap {d}B; dropping",
                .{ payload.len, combined.len },
            );
            return;
        }
        @memcpy(combined[0..payload.len], payload);
        combined[payload.len] = '\n';
        const record = combined[0 .. payload.len + 1];

        self.sink_mutex.lockUncancelable(self.io);
        defer self.sink_mutex.unlock(self.io);
        f.writePositionalAll(self.io, record, self.file_offset) catch return;
        self.file_offset += record.len;
        // Only fsync when the caller asked — crash + kernel events. Rule
        // alerts skip the sync to keep the dispatcher thread unblocked on
        // slow filesystems (NFS measured ~50 ms per fsync).
        if (sync_to_disk) f.sync(self.io) catch {};
    }
};

/// Room `stampHost` needs on top of the payload: `config.max_host_id` bytes,
/// each escaped to at most six (`\u00XX`), plus the key.
pub const max_host_bytes: usize = config.max_host_id * 6 + 16;

/// Prepends `"host":…` to a rendered `{…}` payload. Done after rendering so
/// the three payload schemas — the kernel one lives in another package — do
/// not each need to know about it. An empty `host` returns `payload` as is.
pub fn stampHost(out: []u8, host: []const u8, payload: []const u8) ![]const u8 {
    if (host.len == 0) return payload;
    std.debug.assert(payload.len >= 2 and payload[0] == '{');
    var w: std.Io.Writer = .fixed(out);
    try w.writeAll("{\"host\":");
    try writeJsonString(&w, host);
    if (payload.len > 2) try w.writeByte(',');
    try w.writeAll(payload[1..]);
    return w.buffered();
}

/// Renders `fired` as a single-line JSON payload into `buf`. Returns the
/// populated slice. Never includes a trailing newline — callers add it where
/// appropriate.
pub fn formatAlert(buf: []u8, fired: rules.Fired, now_ms: i64) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);

    try w.writeByte('{');
    try w.print("\"ts_ms\":{d}", .{now_ms});
    try w.print(",\"kind\":\"{s}\"", .{fired.kind.label()});
    try w.writeAll(",\"rule_id\":");
    try writeJsonString(&w, fired.rule_id);
    try w.writeAll(",\"file\":");
    try writeJsonString(&w, fired.file_path);
    try w.print(",\"threshold\":{{\"count\":{d},\"window_ms\":{d}}}", .{
        fired.threshold_count,
        fired.threshold_window_ms,
    });
    try w.print(",\"observed_count\":{d}", .{fired.observed_count});
    if (fired.line.len > 0) {
        try w.writeAll(",\"line\":");
        try writeJsonString(&w, fired.line);
    }
    try w.writeByte('}');

    return w.buffered();
}

/// Renders a `ServiceEvent` as a single-line JSON document.
pub fn formatServiceEventJson(buf: []u8, event: service.ServiceEvent, now_ms: i64) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeByte('{');
    try w.print("\"ts_ms\":{d}", .{now_ms});
    try w.print(",\"kind\":\"{s}\"", .{event.kind.label()});
    try w.writeAll(",\"service\":");
    try writeJsonString(&w, event.service_name);
    try w.writeAll(",\"file\":");
    try writeJsonString(&w, event.file_path);
    if (event.marker.len > 0) {
        try w.writeAll(",\"marker\":");
        try writeJsonString(&w, event.marker);
    }
    if (event.pid) |p| try w.print(",\"pid\":{d}", .{p});
    try w.print(",\"crash_count\":{d}", .{event.crash_count});
    try w.print(",\"restart_count\":{d}", .{event.restart_count});
    if (event.detail.len > 0) {
        try w.writeAll(",\"detail\":");
        try writeJsonString(&w, event.detail);
    }
    if (event.stack_trace.len > 0) {
        try w.writeAll(",\"stack_trace\":");
        try writeJsonString(&w, event.stack_trace);
    }
    try w.writeByte('}');
    return w.buffered();
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            // ASCII printable (excluding `"` 0x22 and `\` 0x5c handled above)
            // and every byte with the high bit set — the latter are valid
            // UTF-8 continuation bytes and must NOT be escaped as `\u00XX`
            // (that would decode as U+00XX and mangle multi-byte characters,
            // turning "é" (C3 A9) into "Ã©" in the downstream parser).
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e, 0x80...0xff => try w.writeByte(c),
            // Remaining controls + DEL: not representable as raw JSON, escape.
            else => try w.print("\\u{x:0>4}", .{c}),
        }
    }
    try w.writeByte('"');
}

const testing = std.testing;

test "formatAlert: emits valid JSON with expected keys" {
    var buf: [1024]u8 = undefined;
    const fired: rules.Fired = .{
        .kind = .regex,
        .rule_id = "panic",
        .line = "panic at line 1",
        .file_path = "app.log",
        .threshold_count = 5,
        .threshold_window_ms = 60_000,
        .observed_count = 7,
    };
    const out = try formatAlert(&buf, fired, 1_700_000_000_000);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expectEqualStrings("regex", obj.get("kind").?.string);
    try testing.expectEqualStrings("panic", obj.get("rule_id").?.string);
    try testing.expectEqualStrings("app.log", obj.get("file").?.string);
    try testing.expectEqualStrings("panic at line 1", obj.get("line").?.string);
    try testing.expectEqual(@as(i64, 1_700_000_000_000), obj.get("ts_ms").?.integer);
    try testing.expectEqual(@as(i64, 7), obj.get("observed_count").?.integer);

    const threshold = obj.get("threshold").?.object;
    try testing.expectEqual(@as(i64, 5), threshold.get("count").?.integer);
    try testing.expectEqual(@as(i64, 60_000), threshold.get("window_ms").?.integer);
}

test "stampHost: every payload gains a host field, the rest is untouched" {
    var buf: [256]u8 = undefined;
    const out = try stampHost(&buf, "web-01", "{\"ts_ms\":1,\"kind\":\"oom\"}");
    try testing.expectEqualStrings("{\"host\":\"web-01\",\"ts_ms\":1,\"kind\":\"oom\"}", out);

    // Escaped like any other string, and an empty object stays valid.
    const odd = try stampHost(&buf, "a\"b", "{}");
    try testing.expectEqualStrings("{\"host\":\"a\\\"b\"}", odd);

    // No host configured: the payload is returned as is.
    try testing.expectEqualStrings("{}", try stampHost(&buf, "", "{}"));
}

test "dispatch stamps the host into the alert file" {
    const allocator = testing.allocator;
    const io = std.Options.debug_io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const file_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/alerts.jsonl", .{tmp.sub_path});

    var m = metrics.Metrics.init(0);
    var d = try Dispatcher.init(io, .{
        .stderr = false,
        .file_path = file_path,
        .webhooks = &.{},
        .webhook_headers = &.{},
        .host_id = "db-02",
    }, &m, false);
    defer d.deinit();
    d.dispatchKernel(kernel.makeEvent(.oom, .kmsg, 7, "java", ""), 5);

    const contents = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(4096));
    defer allocator.free(contents);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, contents, "\n"), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("db-02", parsed.value.object.get("host").?.string);
    try testing.expectEqualStrings("kernel_oom", parsed.value.object.get("kind").?.string);
}

test "formatAlert: silence alert omits empty line field" {
    var buf: [1024]u8 = undefined;
    const fired: rules.Fired = .{
        .kind = .silence,
        .rule_id = "silence",
        .line = "",
        .file_path = "a.log",
        .threshold_count = 0,
        .threshold_window_ms = 60_000,
        .observed_count = 0,
    };
    const out = try formatAlert(&buf, fired, 1_000);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();

    try testing.expect(!parsed.value.object.contains("line"));
}

test "formatServiceEventJson: crash with marker, pid, detail, stack_trace" {
    var buf: [2048]u8 = undefined;
    const ev: service.ServiceEvent = .{
        .kind = .crash,
        .service_name = "api",
        .file_path = "/var/log/api.log",
        .marker = "go_panic",
        .pid = 1234,
        .detail = "panic: nil pointer",
        .stack_trace = "\tmain.go:1\n\tmain.go:2\n",
        .crash_count = 1,
        .restart_count = 0,
    };
    const out = try formatServiceEventJson(&buf, ev, 1_700_000_000_000);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("service_crash", obj.get("kind").?.string);
    try testing.expectEqualStrings("api", obj.get("service").?.string);
    try testing.expectEqualStrings("go_panic", obj.get("marker").?.string);
    try testing.expectEqual(@as(i64, 1234), obj.get("pid").?.integer);
    try testing.expectEqualStrings("panic: nil pointer", obj.get("detail").?.string);
    try testing.expect(std.mem.indexOf(u8, obj.get("stack_trace").?.string, "main.go:1") != null);
}

test "formatServiceEventJson: stop event omits empty fields" {
    var buf: [512]u8 = undefined;
    const ev: service.ServiceEvent = .{
        .kind = .stop,
        .service_name = "x",
        .file_path = "/x.log",
        .marker = "",
        .pid = null,
        .detail = "",
        .stack_trace = "",
        .crash_count = 1,
        .restart_count = 0,
    };
    const out = try formatServiceEventJson(&buf, ev, 0);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("service_stop", obj.get("kind").?.string);
    try testing.expect(!obj.contains("marker"));
    try testing.expect(!obj.contains("pid"));
    try testing.expect(!obj.contains("detail"));
    try testing.expect(!obj.contains("stack_trace"));
}

test "formatAlert: escapes quotes, backslashes, and control bytes in line" {
    var buf: [1024]u8 = undefined;
    const fired: rules.Fired = .{
        .kind = .regex,
        .rule_id = "p",
        .line = "weird: \"q\" \\ \n \t end",
        .file_path = "a.log",
        .threshold_count = 1,
        .threshold_window_ms = 1_000,
        .observed_count = 1,
    };
    const out = try formatAlert(&buf, fired, 0);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();

    // The parser does the reverse-escape — round-tripping is the strongest
    // check that the encoder was correct.
    try testing.expectEqualStrings("weird: \"q\" \\ \n \t end", parsed.value.object.get("line").?.string);
}

test "formatAlert: passes multi-byte UTF-8 through verbatim (no mojibake)" {
    var buf: [1024]u8 = undefined;
    const fired: rules.Fired = .{
        .kind = .regex,
        .rule_id = "p",
        // Mixed Latin, Cyrillic, CJK, emoji — every one of these has bytes
        // ≥ 0x80. The previous encoder escaped them as `\u00XX` which the
        // parser would decode as U+00XX, turning them into mojibake.
        .line = "café / привет / 你好 / 🚀",
        .file_path = "a.log",
        .threshold_count = 1,
        .threshold_window_ms = 1_000,
        .observed_count = 1,
    };
    const out = try formatAlert(&buf, fired, 0);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("café / привет / 你好 / 🚀", parsed.value.object.get("line").?.string);
}

test "concurrent dispatch produces whole records, never interleaved" {
    // Every dispatcher entry point is called from a different thread — the
    // watcher, one per journal source, and the kernel monitor. Two of them
    // writing a record as separate payload/newline calls used to interleave,
    // merging two alerts onto one line. Drive the file sink (same lock, and
    // unlike stderr it can be read back) from several threads at once and
    // check that every line parses on its own.
    const allocator = testing.allocator;
    const io = std.Options.debug_io;

    // `Dispatcher` opens its alert file relative to the process cwd. A fixed
    // name is not safe here: this file is imported by several modules, so the
    // test is linked into several test binaries, and `zig build test` runs
    // those concurrently from the same cwd. They then shared one fixture —
    // each `Dispatcher` tracking its own `file_offset` from 0, overwriting the
    // others' records, and each `defer deleteFile` yanking the file out from
    // under a run still in progress. The result was a short read (e.g. 729 of
    // 1200 lines) that looked like a lost-record race in `writeFile`, but only
    // ever reproduced under a parallel build. A per-run name isolates them.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const file_path = try std.fmt.bufPrint(
        &path_buf,
        ".zig-cache/tmp/{s}/alerts.jsonl",
        .{tmp.sub_path},
    );
    const cwd = std.Io.Dir.cwd();

    var m = metrics.Metrics.init(0);
    var d = try Dispatcher.init(io, .{
        .stderr = false,
        .file_path = file_path,
        .webhooks = &.{},
        .webhook_headers = &.{},
    }, &m, false);
    defer d.deinit();

    const threads_n = 6;
    const per_thread = 200;
    const Worker = struct {
        fn run(disp: *Dispatcher, id: usize) void {
            for (0..per_thread) |i| {
                disp.dispatch(.{
                    .kind = .regex,
                    .rule_id = "concurrent",
                    .line = "a line long enough that a split would be obvious",
                    .file_path = "worker.log",
                    .threshold_count = 1,
                    .threshold_window_ms = 1000,
                    .observed_count = @intCast(id * 1000 + i),
                }, 1_700_000_000_000);
            }
        }
    };

    var threads: [threads_n]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &d, id });
    for (threads) |t| t.join();

    const contents = try cwd.readFileAlloc(io, file_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(contents);

    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        // A merged pair would fail to parse; a stray newline would show up
        // as an empty line between records.
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.contains("observed_count"));
        lines += 1;
    }
    try testing.expectEqual(@as(usize, threads_n * per_thread), lines);
}

test "dispatch: large 4 KiB JSON line and control-heavy kernel event are not dropped" {
    const allocator = testing.allocator;
    const io = std.Options.debug_io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const file_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/large.jsonl", .{tmp.sub_path});

    var m = metrics.Metrics.init(0);
    var d = try Dispatcher.init(io, .{
        .stderr = false,
        .file_path = file_path,
        .webhooks = &.{},
        .webhook_headers = &.{},
        .host_id = "host-1",
    }, &m, false);
    defer d.deinit();

    var big_line: [4096]u8 = @splat('"');
    d.dispatch(.{
        .kind = .regex,
        .rule_id = "big",
        .line = &big_line,
        .file_path = "app.log",
        .threshold_count = 1,
        .threshold_window_ms = 1000,
        .observed_count = 1,
    }, 10);

    var ctrl_detail: [128]u8 = @splat(0x01);
    d.dispatchKernel(kernel.makeEvent(.oom, .kmsg, 42, "java", &ctrl_detail), 20);

    const contents = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(64 * 1024));
    defer allocator.free(contents);
    var lines: usize = 0;
    var it = std.mem.tokenizeScalar(u8, contents, '\n');
    while (it.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        lines += 1;
    }
    try testing.expectEqual(@as(usize, 2), lines);
}
