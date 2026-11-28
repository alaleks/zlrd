//! Agent mode entry point: orchestrates config, metrics, rules, dispatcher,
//! HTTP server, and the watcher loop.
//!
//! The HTTP server runs in its own OS thread; the watcher runs in the calling
//! thread (so it can return cleanly when stop conditions are met).

const std = @import("std");
const builtin = @import("builtin");
const flags = @import("flags");
const kernel = @import("kernel");
const state = @import("state");
const build_options = @import("build_options");

pub const config = @import("config.zig");
pub const metrics = @import("metrics.zig");
pub const signature = @import("signature.zig");
pub const rules = @import("rules.zig");
pub const alert = @import("alert.zig");
pub const server = @import("server.zig");
pub const watcher = @import("watcher.zig");
pub const webhook = @import("webhook.zig");
pub const journal = @import("journal.zig");
pub const service = @import("service.zig");
pub const exporter = @import("exporter.zig");

/// Re-exported so `main.zig` can open the same store for `zlrd status`
/// without importing the package twice under two names.
pub const store = state;

const log = std.log.scoped(.zlrd_agent);

pub const RunError = error{
    NoFiles,
    InvalidListenAddress,
} || config.ParseError || error{
    OutOfMemory,
    InvalidRegexPattern,
    TlsRequired,
    InvalidUrl,
};

/// Runs agent mode until `--alert-exit` fires or the process receives a stop
/// signal. The return value is non-zero iff the agent should exit with a
/// non-zero status (i.e. an alert fired in `--alert-exit` mode).
///
/// `state_path` is where bookkeeping that must survive a restart is kept, or
/// null for `--no-state`. It arrives already resolved because the default
/// depends on the environment, and reading the environment is the caller's
/// job — the agent should not be reaching for `$HOME` on its own.
/// `default_host` is the machine's hostname, used when `--host-id` is unset,
/// for the same reason.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: flags.Args,
    state_path: ?[]const u8,
    default_host: []const u8,
) !u8 {
    if (args.files.len == 0 and args.journal_units.len == 0) return error.NoFiles;

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    if (cfg.sinks.host_id.len == 0) cfg.sinks.host_id = default_host[0..@min(default_host.len, config.max_host_id)];

    var m = metrics.Metrics.init(nowMs(io));
    m.version = build_options.version;
    for (cfg.services) |s| m.registerService(s.name);
    for (cfg.journal_units) |j| m.registerService(j.name);

    var rs = try rules.RuleSet.init(allocator, cfg);
    defer rs.deinit();

    var dispatcher = try alert.Dispatcher.init(io, cfg.sinks, &m, cfg.alert_exit);
    defer dispatcher.deinit();

    // Durable state, wired in before anything can fire. A store that cannot
    // be opened is reported and skipped: the agent's job is watching logs,
    // and an unwritable state directory should not stop it from doing that.
    var store_storage: ?state.Store = null;
    defer if (store_storage) |*st| st.deinit();
    if (state_path) |path| {
        if (state.Store.open(allocator, io, path)) |opened| {
            store_storage = opened;
            const st = &store_storage.?;
            st.start() catch |err| log.warn("state saver did not start: {t}", .{err});
            dispatcher.setStore(st);
            rs.attachStore(st) catch |err| log.warn("state: seeding first-seen failed: {t}", .{err});
            log.info("state at {s}", .{path});
        } else |err| {
            log.warn("state {s}: {t}; continuing without it", .{ path, err });
        }
    }

    var sender_storage: ?webhook.Sender = null;
    defer if (sender_storage) |*s| s.deinit();
    // Undeliverable webhooks wait next to the state file, so `--no-state`
    // turns this off with everything else the agent keeps on disk.
    const spool_path: ?[]u8 = if (state_path) |p|
        try std.fs.path.join(allocator, &.{ std.fs.path.dirname(p) orelse ".", "webhooks.spool" })
    else
        null;
    defer if (spool_path) |p| allocator.free(p);
    if (cfg.sinks.webhooks.len > 0) {
        sender_storage = try webhook.Sender.init(allocator, io, cfg.sinks.webhook_headers, .{
            .secret = cfg.sinks.webhook_secret,
            .spool_path = spool_path,
        });
        try sender_storage.?.start();
        dispatcher.setWebhookSender(webhook.sendThunk, &sender_storage.?);
    }

    // Sidecar exporter — OTLP/HTTP stream of alerts + metrics. Set up
    // before the watcher runs so no early events are missed.
    var sidecar_headers_storage: []std.http.Header = &.{};
    defer if (sidecar_headers_storage.len > 0) allocator.free(sidecar_headers_storage);
    var sidecar_storage: ?exporter.Sidecar = null;
    defer if (sidecar_storage) |*s| s.deinit();
    if (cfg.sidecar.enabled()) {
        sidecar_headers_storage = try allocator.alloc(std.http.Header, cfg.sidecar.headers.len);
        for (cfg.sidecar.headers, 0..) |h, i| {
            sidecar_headers_storage[i] = .{ .name = h.name, .value = h.value };
        }
        sidecar_storage = try exporter.Sidecar.init(allocator, io, .{
            .base_url = cfg.sidecar.url.?,
            .headers = sidecar_headers_storage,
            .flush_interval_ms = cfg.sidecar.flush_interval_ms,
            .max_queue = cfg.sidecar.batch_size,
            .ca_file = cfg.sidecar.ca_file,
            .metrics = &m,
            .resource_attrs = &.{.{ .key = "host.name", .value = .{ .string = cfg.sinks.host_id } }},
        });
        try sidecar_storage.?.start();
        dispatcher.setSidecarSink(.{
            .record_fired = exporter.recordFiredThunk,
            .record_kernel = exporter.recordKernelThunk,
            .record_service = exporter.recordServiceThunk,
            .ctx = &sidecar_storage.?,
        });
        log.info("sidecar exporting to {s} every {d}ms (queue cap {d})", .{
            cfg.sidecar.url.?,
            cfg.sidecar.flush_interval_ms,
            cfg.sidecar.batch_size,
        });
    }
    defer if (sidecar_storage) |*s| s.stop();

    // The metrics endpoint only exists if it was asked for. Everything else
    // in agent mode runs without it.
    var srv_storage: ?server.Server = null;
    defer if (srv_storage) |*s| s.deinit();
    // Registered before the thread is spawned so the listener is closed and
    // joined on every exit path, including the `try`s below.
    var server_thread: ?std.Thread = null;
    defer if (server_thread) |t| {
        srv_storage.?.requestShutdown();
        t.join();
    };
    if (cfg.http_enabled) {
        srv_storage = try server.Server.listen(allocator, io, &m, .{
            .listen_addr = cfg.listen_addr,
            .metrics_token = cfg.metrics_token,
        });
        log.info("metrics on {s}", .{cfg.listen_addr});
    }

    log.info("host {s}", .{cfg.sinks.host_id});
    log.info("watching {d} file(s); error_rate={s} regex={d} first_seen={s} silence={s}", .{
        args.files.len,
        if (args.alert_error_rate) |s| s else "off",
        cfg.regex_rules.len,
        if (cfg.first_seen) "on" else "off",
        if (args.alert_silence) |s| s else "off",
    });

    var w = try watcher.Watcher.init(allocator, io, &m, &rs, &dispatcher, &cfg, args.files);
    defer w.deinit();
    if (store_storage) |*st| w.seedTrackers(st);

    if (srv_storage) |*s| {
        server_thread = try std.Thread.spawn(.{}, runServer, .{s});
    }

    var km: ?kernel.Monitor = if (args.kernel_probes)
        kernel.Monitor.init(io, alert.kernelSinkThunk, &dispatcher)
    else
        null;
    if (km) |*m_ref| {
        m_ref.start() catch |err| {
            log.warn("kernel probes failed to start: {t}", .{err});
        };
    }
    defer if (km) |*m_ref| {
        m_ref.stop();
        m_ref.join();
    };

    // Journal sources: one subprocess + thread per `--journal-unit` binding.
    // The watcher's own crash regexes are shared via Watcher.detector.
    var journals = std.ArrayList(*journal.JournalSource).empty;
    defer journals.deinit(allocator);
    var journal_threads = std.ArrayList(std.Thread).empty;
    defer journal_threads.deinit(allocator);
    defer {
        for (journals.items) |js| {
            js.requestStop();
        }
        for (journal_threads.items) |t| t.join();
        for (journals.items) |js| {
            js.deinit();
            allocator.destroy(js);
        }
    }
    for (cfg.journal_units) |spec| {
        // Reserve both list slots up front so neither append can fail after
        // the source is owned or the thread is spawned (preventing double-free
        // and unjoined threads on OOM).
        try journals.ensureUnusedCapacity(allocator, 1);
        try journal_threads.ensureUnusedCapacity(allocator, 1);
        const js = try allocator.create(journal.JournalSource);
        js.* = journal.JournalSource.init(
            allocator,
            io,
            spec.name,
            spec.pattern,
            &dispatcher,
            &w.detector,
        );
        if (store_storage) |*st| js.setStore(st);
        journals.appendAssumeCapacity(js);
        const th = std.Thread.spawn(.{}, runJournal, .{js}) catch |err| {
            log.warn("failed to spawn journal thread for '{s}': {t}", .{ spec.name, err });
            continue;
        };
        journal_threads.appendAssumeCapacity(th);
        log.info("journal source '{s}' tracking unit pattern '{s}'", .{ spec.name, spec.pattern });
    }

    // Track whether the watcher's main loop died on us. We still want all
    // the defers below to run (server shutdown, kernel monitor join, etc.),
    // so we can't `return err` straight away — instead we record the
    // failure and surface it via the exit code after cleanup completes.
    var watcher_failed = false;
    installStopHandler(&w.stop_flag);
    defer uninstallStopHandler();
    w.run() catch |err| {
        log.err("watcher exited unexpectedly: {t}", .{err});
        watcher_failed = true;
    };

    if (dispatcher.shouldExit()) return 1;
    if (watcher_failed) return 2;
    return 0;
}

/// The flag SIGTERM and SIGINT set. A plain global because a signal handler
/// gets no context; it is written once, before the handler is installed.
var stop_flag_for_signals: ?*std.atomic.Value(bool) = null;

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    if (stop_flag_for_signals) |f| f.store(true, .monotonic);
}

/// Turns SIGTERM and SIGINT into a clean stop: the watcher loop ends, and
/// the deferred shutdown in `run` gets to park queued webhooks in the spool,
/// flush the state file and the sidecar queue. Without it `systemctl stop`
/// killed the process where it stood and all of that was lost.
///
/// `RESETHAND` makes a second signal the default one, so an agent stuck in
/// shutdown still dies on a second Ctrl-C.
///
/// shortcut: POSIX only. On Windows Ctrl-C still terminates immediately;
/// SetConsoleCtrlHandler would be the equivalent if that ever matters.
fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    if (comptime builtin.os.tag == .windows) return;
    stop_flag_for_signals = flag;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

/// Restores default signal dispositions before `w.stop_flag` goes out of
/// scope or is invalidated by `w.deinit()`, so a late signal cannot write
/// through a dangling pointer.
fn uninstallStopHandler() void {
    if (comptime builtin.os.tag == .windows) return;
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &dfl, null);
    std.posix.sigaction(.INT, &dfl, null);
    stop_flag_for_signals = null;
}

fn runServer(srv: *server.Server) void {
    srv.run();
}

fn runJournal(src: *journal.JournalSource) void {
    src.run() catch |err| {
        std.log.scoped(.zlrd_agent).warn("journal source '{s}' exited: {t}", .{ src.name, err });
    };
}

/// Wall-clock milliseconds since epoch. Wraps the std.Io clock API so callers
/// stay backend-agnostic.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}
