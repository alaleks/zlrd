//! OTLP/HTTP transport: POSTs a protobuf payload to an OTLP endpoint with
//! retry + exponential backoff. Built on `std.http.Client` so TLS is handled
//! by the standard library — no third-party deps.
//!
//! Policy:
//!   - URL must be https:// (TLS mandatory)
//!   - Caller supplies a base URL like `https://collector.example.com:4318`;
//!     `Transport.send` appends `/v1/logs` or `/v1/metrics`.
//!   - Payload is gzipped on the wire (Content-Encoding: gzip).
//!   - Retry on connection errors, 408, 429, and 5xx
//!   - Give up on other 4xx (caller misconfiguration)
//!   - Backoff: 100ms, 200ms, 400ms, 800ms (capped at 5s)
//!
//! Caveat — std.http.Client 0.16 has no per-request timeout. A wedged TLS
//! handshake or stalled collector can block `fetch` indefinitely; callers
//! should use `Sidecar`'s shutdown watchdog to recover.

const std = @import("std");

const log = std.log.scoped(.zlrd_sidecar);

pub const Signal = enum {
    logs,
    metrics,

    pub fn path(self: Signal) []const u8 {
        return switch (self) {
            .logs => "/v1/logs",
            .metrics => "/v1/metrics",
        };
    }
};

/// Outcome of a `Transport.send` call. The enum splits the previous bool
/// return so callers can distinguish transient infrastructure errors (worth
/// alerting on but expected) from configuration mistakes (need an operator).
pub const SendResult = enum {
    success,
    retryable_exhausted,
    non_retryable,
    encoding_failed,
};

pub const Error = error{
    InvalidUrl,
    TlsRequired,
    UrlTooLong,
    CaFileUnreadable,
} || std.mem.Allocator.Error;

/// Bound on one POST attempt, connect through response headers.
/// `std.http.Client` has no timeout of its own: a collector that accepts the
/// connection and then stalls would hold the flush thread forever.
pub const default_timeout_ms: u64 = 10_000;

/// Hard upper bound for the rendered endpoint URL. Generous for any real
/// collector hostname + signal path.
const max_url_bytes: usize = 4096;

/// Default cap on the compressed payload size posted in one HTTP request.
/// Most OTLP collectors honor `max_recv_msg_size = 4 MiB` (the protobuf
/// default for gRPC). Sidecar splits batches to stay below this.
pub const default_max_payload_bytes: usize = 4 * 1024 * 1024;

pub const Transport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    /// Owned URL — we copy the caller's base because `Transport` outlives
    /// most callers' string storage. The previous version held a borrowed
    /// slice and worked only because `agent.run` happened to keep the
    /// config alive for the full sidecar lifetime.
    base_url: []u8,
    /// Owned headers — same lifetime reasoning as `base_url`. Includes the
    /// `Content-Encoding: gzip` entry, appended once here: every payload
    /// goes out compressed, so rebuilding this array on each `send` only
    /// bought an allocate/free pair per batch.
    extra_headers: []std.http.Header,
    max_retries: u8,
    max_payload_bytes: usize,
    /// Reused 64 KiB window for the gzip compressor so each `send` doesn't
    /// allocate it from scratch. Single-threaded use — the flush thread
    /// is the only caller.
    gzip_window: []u8,
    /// Reused compressor output. A fresh `Allocating` per send re-grew the
    /// same few tens of KiB by doubling every time; retaining it means a
    /// steady stream of batches settles at one buffer. Same single-threaded
    /// reasoning as `gzip_window`.
    ///
    /// Must be created with capacity: `flate.Compress.init` asserts its
    /// output writer already has more than 8 bytes of buffer, so a
    /// zero-capacity `Allocating` panics on the first compress in any
    /// safety-checked build.
    gzip_out: std.Io.Writer.Allocating,
    /// Owned copy of `Options.ca_file`; kept so `installCa` can run again
    /// on a client the shutdown watchdog had to replace.
    ca_file: ?[]u8,
    timeout_ms: u64,

    pub const Options = struct {
        /// Base URL like `https://collector.example.com:4318`. The `/v1/*`
        /// path is appended per signal.
        base_url: []const u8,
        /// Extra headers (auth tokens, tenant IDs). Borrowed slice — caller
        /// keeps ownership of the underlying memory.
        headers: []const std.http.Header,
        max_retries: u8 = 3,
        max_payload_bytes: usize = default_max_payload_bytes,
        /// PEM bundle trusted in addition to the system store: a private CA
        /// or a self-signed collector.
        ca_file: ?[]const u8 = null,
        timeout_ms: u64 = default_timeout_ms,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) Error!Transport {
        if (!std.mem.startsWith(u8, opts.base_url, "https://")) return error.TlsRequired;
        // Strip trailing slash so endpoint = base + "/v1/logs" stays clean.
        var trimmed = opts.base_url;
        while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        if (trimmed.len < "https://x".len) return error.InvalidUrl;
        if (trimmed.len + max_signal_path_len > max_url_bytes) return error.UrlTooLong;

        const base_copy = try allocator.dupe(u8, trimmed);
        errdefer allocator.free(base_copy);

        // Caller headers plus the fixed Content-Encoding entry. `std` 0.16
        // has no typed slot for it, so it rides along in the free-form list.
        const headers_copy = try allocator.alloc(std.http.Header, opts.headers.len + 1);
        errdefer allocator.free(headers_copy);
        @memcpy(headers_copy[0..opts.headers.len], opts.headers);
        headers_copy[opts.headers.len] = .{ .name = "Content-Encoding", .value = "gzip" };

        const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        errdefer allocator.free(window);

        var gzip_out: std.Io.Writer.Allocating = try .initCapacity(allocator, gzip_out_initial_capacity);
        errdefer gzip_out.deinit();

        const ca_copy: ?[]u8 = if (opts.ca_file) |p| try allocator.dupe(u8, p) else null;
        errdefer if (ca_copy) |p| allocator.free(p);

        var t: Transport = .{
            .allocator = allocator,
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
            .base_url = base_copy,
            .extra_headers = headers_copy,
            .max_retries = opts.max_retries,
            .max_payload_bytes = opts.max_payload_bytes,
            .gzip_window = window,
            .gzip_out = gzip_out,
            .ca_file = ca_copy,
            .timeout_ms = opts.timeout_ms,
        };
        errdefer t.client.deinit();
        try t.installCa();
        return t;
    }

    pub fn deinit(self: *Transport) void {
        self.client.deinit();
        self.allocator.free(self.base_url);
        self.allocator.free(self.extra_headers);
        self.allocator.free(self.gzip_window);
        self.gzip_out.deinit();
        if (self.ca_file) |p| self.allocator.free(p);
        self.* = undefined;
    }

    /// Loads the system store plus `ca_file` into the client. Setting
    /// `client.now` is what stops `std.http.Client` from rescanning the
    /// system store on its own and dropping the extra CA. A no-op without
    /// `ca_file`: the client then scans the system store lazily as before.
    pub fn installCa(self: *Transport) Error!void {
        const path = self.ca_file orelse return;
        var bundle: std.crypto.Certificate.Bundle = .empty;
        errdefer bundle.deinit(self.allocator);
        const now = std.Io.Clock.real.now(self.io);
        bundle.rescan(self.allocator, self.io, now) catch |err| {
            log.warn("--sidecar-ca: loading the system CA store failed: {t}", .{err});
            return error.CaFileUnreadable;
        };
        bundle.addCertsFromFilePath(self.allocator, self.io, now, std.Io.Dir.cwd(), path) catch |err| {
            log.warn("--sidecar-ca {s}: {t}", .{ path, err });
            return error.CaFileUnreadable;
        };
        self.client.ca_bundle.deinit(self.allocator);
        self.client.ca_bundle = bundle;
        self.client.now = now;
    }

    /// Posts `payload` to `<base_url><signal.path()>` with retries on
    /// transient failures. Payload is gzipped on the wire; the helpful
    /// `Content-Encoding: gzip` header tells the collector to decompress.
    pub fn send(self: *Transport, signal: Signal, payload: []const u8) SendResult {
        var url_buf: [max_url_bytes]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "{s}{s}", .{ self.base_url, signal.path() }) catch {
            log.warn("sidecar: URL too long for {s}", .{signal.path()});
            return .encoding_failed;
        };

        // Borrowed from `self.gzip_out`; valid until the next `send`.
        const compressed = self.gzipCompress(payload) catch |err| {
            log.warn("sidecar: gzip failed for {s}: {t}", .{ url, err });
            return .encoding_failed;
        };

        // Collectors enforce per-request size limits; refuse to send a
        // batch that's certainly going to be rejected.
        if (compressed.len > self.max_payload_bytes) {
            log.warn("sidecar: compressed payload {d} bytes exceeds cap {d}", .{
                compressed.len, self.max_payload_bytes,
            });
            return .non_retryable;
        }

        var attempt: u8 = 0;
        while (attempt <= self.max_retries) : (attempt += 1) {
            if (attempt > 0) {
                const ms = backoffMs(attempt);
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
            }

            const result = self.post(url, compressed) catch |err| {
                if (attempt == self.max_retries) {
                    log.warn("sidecar POST {s} failed after {d} retries: {t}", .{ url, attempt, err });
                    return .retryable_exhausted;
                }
                continue;
            };

            const code = @backingInt(result.status);
            if (code >= 200 and code < 300) return .success;
            if (!retryable(code)) {
                log.warn("sidecar POST {s} returned {d} (non-retryable)", .{ url, code });
                return .non_retryable;
            }
            if (attempt == self.max_retries) {
                log.warn("sidecar POST {s} returned {d} after {d} retries", .{ url, code, attempt });
                return .retryable_exhausted;
            }
        }
        return .retryable_exhausted;
    }

    const Attempt = union(enum) {
        done: std.http.Client.FetchError!std.http.Client.FetchResult,
        timeout: std.Io.Cancelable!void,
    };

    /// One POST, raced against `timeout_ms`. The loser is canceled and
    /// waited for, so the client is never used by two threads at once.
    fn post(self: *Transport, url: []const u8, body: []const u8) !std.http.Client.FetchResult {
        var buf: [2]Attempt = undefined;
        var sel: std.Io.Select(Attempt) = .init(self.io, &buf);
        defer sel.cancelDiscard();
        sel.concurrent(.done, fetchOnce, .{ self, url, body }) catch return self.fetchOnce(url, body);
        // shortcut: no spare unit of concurrency means no deadline; the
        // shutdown watchdog is then the only bound.
        sel.concurrent(.timeout, std.Io.sleep, .{
            self.io, std.Io.Duration.fromMilliseconds(@intCast(self.timeout_ms)), .awake,
        }) catch {};
        return switch (try sel.await()) {
            .done => |r| r,
            .timeout => error.Timeout,
        };
    }

    fn fetchOnce(self: *Transport, url: []const u8, body: []const u8) std.http.Client.FetchError!std.http.Client.FetchResult {
        return self.client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{
                .content_type = .{ .override = "application/x-protobuf" },
            },
            .extra_headers = self.extra_headers,
        });
    }

    /// Compresses `src` into the retained output buffer. The returned slice
    /// borrows from `self` and stays valid until the next call.
    fn gzipCompress(self: *Transport, src: []const u8) ![]const u8 {
        self.gzip_out.clearRetainingCapacity();
        var compress = try std.compress.flate.Compress.init(
            &self.gzip_out.writer,
            self.gzip_window,
            .gzip,
            .level_6,
        );
        try compress.writer.writeAll(src);
        try compress.finish();
        return self.gzip_out.written();
    }
};

/// Starting size of the reused compressor output buffer. Must be greater
/// than 8 — see `Transport.gzip_out`.
const gzip_out_initial_capacity: usize = 8 * 1024;

/// Longest `Signal.path()` value. Used at init to bound the URL length.
const max_signal_path_len: usize = "/v1/metrics".len;

fn retryable(code: u16) bool {
    if (code == 408 or code == 429) return true;
    return code >= 500 and code < 600;
}

/// Exponential backoff with a 5s cap: 100ms, 200ms, 400ms, 800ms, 1600ms, …
fn backoffMs(attempt: u8) u64 {
    const base: u64 = 100;
    const shift: u6 = @min(attempt - 1, 6);
    const ms = base * (@as(u64, 1) << shift);
    return @min(ms, 5_000);
}

// ─── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn holdSidecarConnection(listener: *std.Io.net.Server, io: std.Io) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    std.Io.sleep(io, std.Io.Duration.fromSeconds(2), .awake) catch {};
}

test "send: a collector that accepts and never answers is cut off by the timeout" {
    const io = testing.io;
    // Keep the accepted socket open so the test observes a stalled peer on
    // every platform. Leaving it in the listen backlog is platform-dependent.
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const holder = try std.Thread.spawn(.{}, holdSidecarConnection, .{ &server, io });
    defer holder.join();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}", .{server.socket.address.getPort()});

    var t = try Transport.init(testing.allocator, io, .{
        .base_url = url,
        .headers = &.{},
        .max_retries = 0,
        .timeout_ms = 1_000,
    });
    defer t.deinit();

    const start = std.Io.Clock.awake.now(io);
    try testing.expectEqual(SendResult.retryable_exhausted, t.send(.logs, "x"));
    const ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(ms >= 1_000 and ms < 10_000);
}

test "Transport.init: an unreadable --sidecar-ca fails init" {
    try testing.expectError(error.CaFileUnreadable, Transport.init(testing.allocator, testing.io, .{
        .base_url = "https://collector:4318",
        .headers = &.{},
        .ca_file = "/nonexistent/ca.pem",
    }));
}

test "Signal: paths" {
    try testing.expectEqualStrings("/v1/logs", Signal.logs.path());
    try testing.expectEqualStrings("/v1/metrics", Signal.metrics.path());
}

test "retryable: 5xx and 429 are retryable, other 4xx are not" {
    try testing.expect(retryable(500));
    try testing.expect(retryable(503));
    try testing.expect(retryable(599));
    try testing.expect(retryable(408));
    try testing.expect(retryable(429));
    try testing.expect(!retryable(400));
    try testing.expect(!retryable(401));
    try testing.expect(!retryable(404));
    try testing.expect(!retryable(200));
    try testing.expect(!retryable(301));
}

test "backoffMs: doubles until cap" {
    try testing.expectEqual(@as(u64, 100), backoffMs(1));
    try testing.expectEqual(@as(u64, 200), backoffMs(2));
    try testing.expectEqual(@as(u64, 400), backoffMs(3));
    try testing.expectEqual(@as(u64, 800), backoffMs(4));
    try testing.expectEqual(@as(u64, 1600), backoffMs(5));
    try testing.expectEqual(@as(u64, 3200), backoffMs(6));
    try testing.expectEqual(@as(u64, 5_000), backoffMs(7));
    try testing.expectEqual(@as(u64, 5_000), backoffMs(20));
}

test "Transport.init: rejects non-https base URL" {
    const opts: Transport.Options = .{
        .base_url = "http://collector.example.com:4318",
        .headers = &.{},
    };
    try testing.expectError(error.TlsRequired, Transport.init(testing.allocator, std.Options.debug_io, opts));
}

test "Transport.init: clones base_url and survives caller-side free" {
    const stack_url = "https://collector.example.com:4318/";
    const heap_url = try testing.allocator.dupe(u8, stack_url);
    var tr = try Transport.init(testing.allocator, std.Options.debug_io, .{
        .base_url = heap_url,
        .headers = &.{},
    });
    // Free the caller's storage — `Transport` must hold its own copy.
    testing.allocator.free(heap_url);
    // Trailing slash should have been stripped.
    try testing.expectEqualStrings("https://collector.example.com:4318", tr.base_url);
    tr.deinit();
}

/// Counts allocations so the per-send behaviour can be asserted rather than
/// eyeballed.
const CountingAllocator = struct {
    child: std.mem.Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(b, a, n, ra);
    }
    fn remap(ctx: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawRemap(b, a, n, ra);
    }
    fn free(ctx: *anyopaque, b: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(b, a, ra);
    }
};

test "Content-Encoding is folded into the header list once, at init" {
    var t = try Transport.init(testing.allocator, std.Options.debug_io, .{
        .base_url = "https://collector.example.com:4318",
        .headers = &.{.{ .name = "x-tenant", .value = "acme" }},
    });
    defer t.deinit();

    try testing.expectEqual(@as(usize, 2), t.extra_headers.len);
    try testing.expectEqualStrings("x-tenant", t.extra_headers[0].name);
    try testing.expectEqualStrings("Content-Encoding", t.extra_headers[1].name);
    try testing.expectEqualStrings("gzip", t.extra_headers[1].value);
}

test "gzipCompress reuses its buffer across calls" {
    // A fresh `Allocating` per send re-grew the output by doubling every
    // time. Once the buffer has settled, repeat payloads of the same size
    // must not allocate at all.
    var counting = CountingAllocator{ .child = testing.allocator };
    const alloc = counting.allocator();

    var t = try Transport.init(alloc, std.Options.debug_io, .{
        .base_url = "https://collector.example.com:4318",
        .headers = &.{},
    });
    defer t.deinit();

    var payload: [16 * 1024]u8 = undefined;
    for (&payload, 0..) |*c, i| c.* = @intCast('a' + (i % 26));

    // First call grows the buffer.
    const first = try t.gzipCompress(&payload);
    try testing.expect(first.len > 0);

    // Subsequent identical calls should not.
    const before = counting.allocs;
    for (0..8) |_| {
        const out = try t.gzipCompress(&payload);
        try testing.expectEqual(first.len, out.len);
    }
    try testing.expectEqual(before, counting.allocs);
}

test "gzipCompress output round-trips through the gzip decoder" {
    // The buffer is reused, so a stale tail from a longer previous payload
    // would silently corrupt a shorter one.
    var t = try Transport.init(testing.allocator, std.Options.debug_io, .{
        .base_url = "https://collector.example.com:4318",
        .headers = &.{},
    });
    defer t.deinit();

    const long: [4096]u8 = @splat('L');
    const short = "short payload";

    _ = try t.gzipCompress(&long);
    const compressed = try t.gzipCompress(short);

    var in: std.Io.Reader = .fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var decompress = std.compress.flate.Decompress.init(&in, .gzip, &window);
    _ = try decompress.reader.streamRemaining(&out.writer);
    try testing.expectEqualStrings(short, out.written());
}
