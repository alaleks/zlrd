//! HTTP metrics server: serves `/metrics`, `/metrics.json`, and `/healthz`.
//!
//! Auth: every protected route requires `Authorization: Bearer <token>`. The
//! comparison is constant-time so timing leaks don't reveal the token.
//! `/healthz` is unauthenticated by convention (kubelet liveness probes etc.).

const std = @import("std");

const metrics = @import("metrics.zig");

const log = std.log.scoped(.zlrd_server);

/// Per-connection deadline so a stalled TCP client (Slowloris / half-open
/// socket) cannot block `/healthz` and `/metrics` or stall shutdown.
pub const default_request_timeout_ms: u64 = 5_000;

pub const Options = struct {
    listen_addr: []const u8,
    metrics_token: []const u8,
    request_timeout_ms: u64 = default_request_timeout_ms,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    metrics: *metrics.Metrics,
    token: []const u8,
    request_timeout_ms: u64,
    listener: std.Io.net.Server,
    shutdown_flag: std.atomic.Value(bool),
    /// Signaled by `requestShutdown` to wake both `accept()` and any in-flight
    /// connection via `std.Io.Select` without closing `listener` from another
    /// thread. `listener.deinit` runs solely in `deinit()` after thread join.
    shutdown_event: std.Io.Event,

    pub fn listen(
        allocator: std.mem.Allocator,
        io: std.Io,
        m: *metrics.Metrics,
        opts: Options,
    ) !Server {
        const addr = try std.Io.net.IpAddress.parseLiteral(opts.listen_addr);
        const listener = try addr.listen(io, .{ .reuse_address = true });
        return .{
            .allocator = allocator,
            .io = io,
            .metrics = m,
            .token = opts.metrics_token,
            .request_timeout_ms = opts.request_timeout_ms,
            .listener = listener,
            .shutdown_flag = .init(false),
            .shutdown_event = .unset,
        };
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
        self.* = undefined;
    }

    /// Signals the accept loop and any in-flight request to stop. Does not
    /// close `listener` concurrently — `deinit()` closes it after the server
    /// thread joins.
    pub fn requestShutdown(self: *Server) void {
        self.shutdown_flag.store(true, .release);
        self.shutdown_event.set(self.io);
    }

    const AcceptWait = union(enum) {
        accepted: std.Io.net.Server.AcceptError!std.Io.net.Stream,
        shutdown: std.Io.Cancelable!void,
    };

    /// Blocks until shutdown is requested. Accepts connections sequentially —
    /// scrape rates for a single tenant are low and one /metrics call takes
    /// microseconds, so concurrency adds complexity without a payoff here.
    pub fn run(self: *Server) void {
        while (!self.shutdown_flag.load(.acquire)) {
            const stream = self.acceptOrShutdown() orelse return;
            self.serve(stream);
        }
    }

    fn acceptOrShutdown(self: *Server) ?std.Io.net.Stream {
        while (!self.shutdown_flag.load(.acquire)) {
            var buf: [2]AcceptWait = undefined;
            var sel: std.Io.Select(AcceptWait) = .init(self.io, &buf);
            defer sel.cancelDiscard();
            sel.concurrent(.accepted, acceptOnce, .{self}) catch {
                // Single-threaded Io fallback: run blocking accept directly.
                return self.handleAcceptResult(self.listener.accept(self.io)) orelse continue;
            };
            sel.concurrent(.shutdown, std.Io.Event.wait, .{ &self.shutdown_event, self.io }) catch {};
            const outcome = sel.await() catch return null;
            switch (outcome) {
                .shutdown => return null,
                .accepted => |res| {
                    if (self.handleAcceptResult(res)) |stream| return stream;
                    if (self.shutdown_flag.load(.acquire)) return null;
                },
            }
        }
        return null;
    }

    fn acceptOnce(self: *Server) std.Io.net.Server.AcceptError!std.Io.net.Stream {
        return self.listener.accept(self.io);
    }

    fn handleAcceptResult(self: *Server, res: std.Io.net.Server.AcceptError!std.Io.net.Stream) ?std.Io.net.Stream {
        _ = self;
        return res catch |err| switch (err) {
            error.SocketNotListening, error.Canceled => null,
            error.WouldBlock, error.ConnectionAborted => null,
            else => {
                log.warn("accept failed: {t}", .{err});
                return null;
            },
        };
    }

    const ServeWait = union(enum) {
        done: void,
        timeout: std.Io.Cancelable!void,
        shutdown: std.Io.Cancelable!void,
    };

    fn serve(self: *Server, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);

        var buf: [3]ServeWait = undefined;
        var sel: std.Io.Select(ServeWait) = .init(self.io, &buf);
        defer sel.cancelDiscard();
        sel.concurrent(.done, serveOne, .{ self, stream }) catch {
            self.serveOne(stream);
            return;
        };
        sel.concurrent(.timeout, std.Io.sleep, .{
            self.io,
            std.Io.Duration.fromMilliseconds(@intCast(@min(self.request_timeout_ms, @as(u64, std.math.maxInt(i64))))),
            .awake,
        }) catch {};
        sel.concurrent(.shutdown, std.Io.Event.wait, .{ &self.shutdown_event, self.io }) catch {};
        _ = sel.await() catch {};
    }

    fn serveOne(self: *Server, stream: std.Io.net.Stream) void {
        // 8 KiB recv buffer matches HTTP/1.1 typical limits — Bearer tokens
        // with JWT payloads can run 1-2 KiB on their own, plus standard
        // request headers. 4 KiB rejected those requests with parse errors.
        var recv_buffer: [8 * 1024]u8 = undefined;
        var send_buffer: [8192]u8 = undefined;
        var conn_reader = stream.reader(self.io, &recv_buffer);
        var conn_writer = stream.writer(self.io, &send_buffer);
        var http_server = std.http.Server.init(&conn_reader.interface, &conn_writer.interface);

        // One request per accepted connection is enough — keep-alive is nice
        // but adds re-entry edge cases; scrape clients can reopen cheaply.
        if (http_server.reader.state != .ready) return;
        var request = http_server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing, error.HttpHeadersInvalid => return,
            else => {
                log.warn("receiveHead failed: {t}", .{err});
                return;
            },
        };

        self.routeRequest(&request);
    }

    fn routeRequest(self: *Server, request: *std.http.Server.Request) void {
        const target = request.head.target;
        const route = classifyRoute(target);

        if (route == .healthz) {
            self.respond(request, route, .ok, "text/plain", "ok\n");
            return;
        }
        if (route == .other) {
            self.respond(request, route, .not_found, "text/plain", "not found\n");
            return;
        }
        if (!self.authorized(request)) {
            self.respond(request, route, .unauthorized, "text/plain", "unauthorized\n");
            return;
        }

        // Dynamic buffer so large service lists never hit a fixed cap and 500.
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        defer body.deinit();

        const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        switch (route) {
            .metrics => {
                metrics.renderPrometheus(self.metrics, &body.writer, now_ms) catch {
                    self.respond(request, route, .internal_server_error, "text/plain", "render failed\n");
                    return;
                };
                self.respond(request, route, .ok, "text/plain; version=0.0.4", body.written());
            },
            .metrics_json => {
                metrics.renderJson(self.metrics, &body.writer, now_ms) catch {
                    self.respond(request, route, .internal_server_error, "text/plain", "render failed\n");
                    return;
                };
                self.respond(request, route, .ok, "application/json", body.written());
            },
            else => unreachable,
        }
    }

    fn respond(
        self: *Server,
        request: *std.http.Server.Request,
        route: metrics.HttpRoute,
        status: std.http.Status,
        content_type: []const u8,
        body: []const u8,
    ) void {
        self.metrics.observeHttp(route, @backingInt(status));
        request.respond(body, .{
            .status = status,
            .extra_headers = &.{
                .{ .name = "content-type", .value = content_type },
                .{ .name = "cache-control", .value = "no-store" },
            },
        }) catch |err| {
            log.warn("respond failed: {t}", .{err});
        };
    }

    fn authorized(self: *const Server, request: *std.http.Server.Request) bool {
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
            const prefix = "Bearer ";
            if (h.value.len <= prefix.len) return false;
            if (!std.ascii.eqlIgnoreCase(h.value[0..prefix.len], prefix)) return false;
            const presented = std.mem.trim(u8, h.value[prefix.len..], " \t");
            return ctEqual(presented, self.token);
        }
        return false;
    }
};

pub fn classifyRoute(target: []const u8) metrics.HttpRoute {
    // Strip a trailing query string when classifying.
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..path_end];

    if (std.mem.eql(u8, path, "/metrics")) return .metrics;
    if (std.mem.eql(u8, path, "/metrics.json")) return .metrics_json;
    if (std.mem.eql(u8, path, "/healthz")) return .healthz;
    return .other;
}

/// Constant-time byte-slice equality. Returns false on length mismatch (length
/// is not secret information). For equal-length inputs, runs in `O(len)` and
/// does not short-circuit on the first differing byte.
pub fn ctEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

const testing = std.testing;

test "classifyRoute: handles known paths and unknowns" {
    try testing.expectEqual(metrics.HttpRoute.metrics, classifyRoute("/metrics"));
    try testing.expectEqual(metrics.HttpRoute.metrics_json, classifyRoute("/metrics.json"));
    try testing.expectEqual(metrics.HttpRoute.healthz, classifyRoute("/healthz"));
    try testing.expectEqual(metrics.HttpRoute.other, classifyRoute("/"));
    try testing.expectEqual(metrics.HttpRoute.other, classifyRoute("/api/v1/x"));
}

test "classifyRoute: strips query string" {
    try testing.expectEqual(metrics.HttpRoute.metrics, classifyRoute("/metrics?fmt=text"));
}

test "ctEqual: equal strings match, unequal do not" {
    try testing.expect(ctEqual("hello", "hello"));
    try testing.expect(!ctEqual("hello", "world"));
    try testing.expect(!ctEqual("hello", "hell"));
    try testing.expect(ctEqual("", ""));
}

test "Server: shuts down promptly even with a stalled client connected" {
    const io = testing.io;
    var m = metrics.Metrics.init(0);
    var srv = try Server.listen(testing.allocator, io, &m, .{
        .listen_addr = "127.0.0.1:0",
        .metrics_token = "secret",
        .request_timeout_ms = 5_000,
    });
    defer srv.deinit();

    const th = try std.Thread.spawn(.{}, Server.run, .{&srv});

    // Open a TCP connection and send nothing (Slowloris).
    const client = try srv.listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};

    const start = std.Io.Clock.awake.now(io);
    srv.requestShutdown();
    th.join();
    const elapsed_ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(elapsed_ms < 2_000);
}
