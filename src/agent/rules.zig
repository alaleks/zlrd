//! Alert rule evaluation: sliding-window rate, regex match-rate, first-seen
//! error signature, and silence detection.
//!
//! All state lives behind `RuleSet.mutex` because both the watcher (writer)
//! and the silence ticker (writer + reader) can poke it.

const std = @import("std");
const flags = @import("flags");
const regex = @import("regex");

const config = @import("config.zig");
const metrics = @import("metrics.zig");
const signature = @import("signature.zig");
const state = @import("state");

const buckets_per_window = 8;

/// Fixed-size sliding-window counter.
///
/// The window is split into `buckets_per_window` equal-sized buckets. Each
/// bucket records (epoch_id, count). On insert we map `now_ms` to a slot via
/// `(now_ms / bucket_size_ms) % N`; if the slot's stored epoch is stale, it's
/// recycled. On read, we sum buckets whose epoch is within `[now - window, now]`.
const WindowedCounter = struct {
    buckets: [buckets_per_window]Bucket = @splat(.{ .epoch = 0, .count = 0 }),
    window_ms: u64,
    bucket_size_ms: u64,
    threshold: u32,
    /// `null` until the rule has fired at least once. Latched per-epoch so
    /// the same burst doesn't repeatedly alert.
    last_fire_epoch: ?u64 = null,

    const Bucket = struct { epoch: u64, count: u32 };

    fn init(spec: config.ThresholdSpec) WindowedCounter {
        // Round up without overflowing u64 so the covered span is >= window_ms.
        const bucket = if (spec.window_ms == 0)
            1
        else
            (spec.window_ms - 1) / buckets_per_window + 1;
        return .{
            .window_ms = spec.window_ms,
            .bucket_size_ms = bucket,
            .threshold = spec.count,
        };
    }

    fn increment(self: *WindowedCounter, now_ms: i64) void {
        const epoch = epochOf(now_ms, self.bucket_size_ms);
        const slot = epoch % buckets_per_window;
        if (self.buckets[slot].epoch != epoch) {
            self.buckets[slot] = .{ .epoch = epoch, .count = 0 };
        }
        self.buckets[slot].count += 1;
    }

    fn sumWithin(self: *const WindowedCounter, now_ms: i64) u64 {
        const cur_epoch = epochOf(now_ms, self.bucket_size_ms);
        const min_epoch: u64 = if (cur_epoch >= buckets_per_window - 1)
            cur_epoch - (buckets_per_window - 1)
        else
            0;
        var total: u64 = 0;
        for (self.buckets) |b| {
            if (b.epoch >= min_epoch and b.epoch <= cur_epoch) total += b.count;
        }
        return total;
    }

    /// Returns true if the threshold was crossed AND the rule has not fired
    /// for the current "bucket epoch" yet. Without the latch the rule would
    /// fire on every observation after the threshold is hit; this caps it to
    /// one alert per bucket.
    fn shouldFire(self: *WindowedCounter, now_ms: i64) bool {
        const total = self.sumWithin(now_ms);
        if (total < self.threshold) return false;
        const cur_epoch = epochOf(now_ms, self.bucket_size_ms);
        if (self.last_fire_epoch) |prev| {
            if (prev == cur_epoch) return false;
        }
        self.last_fire_epoch = cur_epoch;
        return true;
    }
};

fn epochOf(now_ms: i64, bucket_size_ms: u64) u64 {
    if (now_ms <= 0) return 0;
    return @as(u64, @intCast(now_ms)) / bucket_size_ms;
}

const RegexState = struct {
    pattern: []const u8,
    re: regex.Regex,
    window: WindowedCounter,
};

/// `Fired` is the result of `RuleSet.observe`. It borrows slices from its
/// inputs — caller must consume or copy before they go out of scope.
pub const Fired = struct {
    kind: metrics.RuleKind,
    rule_id: []const u8,
    line: []const u8,
    file_path: []const u8,
    threshold_count: u32,
    threshold_window_ms: u64,
    /// Observed count in the window when the rule fired. For first-seen this
    /// is always 1; for silence it's 0.
    observed_count: u64,
};

/// Upper bound on distinct error signatures retained by the `first_seen`
/// rule.
///
/// The map only ever grows: an agent is a long-lived daemon, and a service
/// that emits high-cardinality errors (one signature per tenant, per request
/// id that normalisation fails to collapse) would otherwise expand it without
/// limit for the life of the process. Past the cap the rule stops treating
/// new signatures as novel rather than stopping the agent — the same
/// trade-off `max_aggregate_keys` makes in the reader.
pub const max_seen_signatures: usize = 100_000;

pub const RuleSet = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex,
    error_rate: ?WindowedCounter,
    regexes: []RegexState,
    seen_enabled: bool,
    seen: std.AutoHashMapUnmanaged(u64, void),
    /// Set once `seen` hits `max_seen_signatures`, so the warning is logged
    /// a single time instead of on every subsequent error line.
    seen_capped: bool,
    silence_window_ms: ?u64,
    /// Where novel signatures are persisted, when state is enabled. Without
    /// it the set is rebuilt from nothing on every start, and every error the
    /// agent already reported announces itself as new all over again — the
    /// second-loudest source of alert noise after a flapping service.
    store: ?*state.Store = null,

    /// Constructs a RuleSet from a parsed AgentConfig. Owns the `regexes`
    /// slice and `seen` map; takes a borrowed slice of regex specs.
    pub fn init(allocator: std.mem.Allocator, cfg: config.AgentConfig) !RuleSet {
        const regexes = try allocator.alloc(RegexState, cfg.regex_rules.len);
        errdefer allocator.free(regexes);

        var built: usize = 0;
        errdefer {
            for (regexes[0..built]) |*rs| rs.re.deinit();
        }
        for (cfg.regex_rules, 0..) |rule, i| {
            const re = regex.Regex.compile(rule.pattern) orelse return error.InvalidRegexPattern;
            regexes[i] = .{
                .pattern = rule.pattern,
                .re = re,
                .window = WindowedCounter.init(rule.threshold),
            };
            built += 1;
        }

        return .{
            .allocator = allocator,
            .mutex = .init,
            .error_rate = if (cfg.error_rate) |t| WindowedCounter.init(t) else null,
            .regexes = regexes,
            .seen_enabled = cfg.first_seen,
            .seen = .empty,
            .seen_capped = false,
            .silence_window_ms = cfg.silence_window_ms,
            .store = null,
        };
    }

    pub fn deinit(self: *RuleSet) void {
        for (self.regexes) |*rs| rs.re.deinit();
        self.allocator.free(self.regexes);
        self.seen.deinit(self.allocator);
        self.* = undefined;
    }

    /// Attaches the state store and adopts the signatures it carries, so a
    /// restart does not re-alert on errors previous runs already reported.
    ///
    /// Called before the watcher starts, while nothing else can touch the
    /// map, which is why it takes no lock.
    pub fn attachStore(self: *RuleSet, store: *state.Store) !void {
        self.store = store;
        if (!self.seen_enabled) return;
        for (store.signatureSlice()) |sig| {
            if (self.seen.count() >= max_seen_signatures) break;
            try self.seen.put(self.allocator, sig, {});
        }
    }

    /// Returns true if any rules need silence checking.
    pub fn hasSilenceRule(self: *const RuleSet) bool {
        return self.silence_window_ms != null;
    }

    /// Observe a single line. `level` is the detected level (may be null).
    /// Writes any fired alerts to `out` and returns the number written.
    /// At most 1 (error-rate) + N (regex rules) + 1 (first-seen) alerts can
    /// fire per call, so the caller can size `out` accordingly.
    pub fn observe(
        self: *RuleSet,
        io: std.Io,
        line: []const u8,
        level: ?flags.Level,
        file_path: []const u8,
        now_ms: i64,
        out: []Fired,
    ) error{OutOfMemory}!usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var n: usize = 0;

        if (self.error_rate) |*w| {
            if (level != null and signature.isErrorLevel(level.?)) {
                w.increment(now_ms);
                if (n < out.len and w.shouldFire(now_ms)) {
                    out[n] = .{
                        .kind = .error_rate,
                        .rule_id = "error_rate",
                        .line = line,
                        .file_path = file_path,
                        .threshold_count = w.threshold,
                        .threshold_window_ms = w.window_ms,
                        .observed_count = w.sumWithin(now_ms),
                    };
                    n += 1;
                }
            }
        }

        for (self.regexes) |*rs| {
            if (!rs.re.isMatch(line)) continue;
            rs.window.increment(now_ms);
            if (n < out.len and rs.window.shouldFire(now_ms)) {
                out[n] = .{
                    .kind = .regex,
                    .rule_id = rs.pattern,
                    .line = line,
                    .file_path = file_path,
                    .threshold_count = rs.window.threshold,
                    .threshold_window_ms = rs.window.window_ms,
                    .observed_count = rs.window.sumWithin(now_ms),
                };
                n += 1;
            }
        }

        if (self.seen_enabled and level != null and signature.isErrorLevel(level.?) and n < out.len) {
            const sig = signature.errorSignature(line);
            // Look before inserting: at the cap a known signature must still
            // resolve as already-seen, only genuinely new ones are refused.
            if (self.seen.count() >= max_seen_signatures and !self.seen.contains(sig)) {
                if (!self.seen_capped) {
                    self.seen_capped = true;
                    std.log.scoped(.zlrd_rules).warn(
                        "first_seen: {d} distinct error signatures retained; no longer tracking new ones",
                        .{max_seen_signatures},
                    );
                }
                return n;
            }
            const gop = try self.seen.getOrPut(self.allocator, sig);
            if (!gop.found_existing) {
                if (self.store) |st| st.recordSignature(sig);
                out[n] = .{
                    .kind = .first_seen,
                    .rule_id = "first_seen",
                    .line = line,
                    .file_path = file_path,
                    .threshold_count = 1,
                    .threshold_window_ms = 0,
                    .observed_count = 1,
                };
                n += 1;
            }
        }

        return n;
    }

    /// Called periodically by the watcher. If no line has been observed for a
    /// given file in the silence window, fires once per window period.
    ///
    /// `latch` is per-file state owned by the caller (typically a field on
    /// the watcher's `FileState`). Each file needs its own latch so one
    /// file's silence alert doesn't suppress alerts for every other silent
    /// file in the same window.
    pub fn checkSilence(
        self: *RuleSet,
        io: std.Io,
        file_path: []const u8,
        last_line_ms: i64,
        now_ms: i64,
        latch: *?u64,
        out: []Fired,
    ) usize {
        const window = self.silence_window_ms orelse return 0;
        if (window == 0 or out.len == 0) return 0;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (now_ms <= last_line_ms) return 0;
        const elapsed: u64 = @intCast(now_ms - last_line_ms);
        if (elapsed < window) return 0;

        // Latch by the timestamp of the last fire (rather than wall-clock
        // `now_ms / window`) so a file that goes silent near an epoch boundary
        // does not fire twice within one check interval.
        const now_u: u64 = if (now_ms > 0) @intCast(now_ms) else 0;
        if (latch.*) |prev| {
            if (now_u < prev) {
                latch.* = now_u;
                return 0;
            }
            if (now_u - prev < window) return 0;
        }
        latch.* = now_u;

        out[0] = .{
            .kind = .silence,
            .rule_id = "silence",
            .line = "",
            .file_path = file_path,
            .threshold_count = 0,
            .threshold_window_ms = window,
            .observed_count = 0,
        };
        return 1;
    }
};

const testing = std.testing;

test "WindowedCounter: below threshold does not fire" {
    var w = WindowedCounter.init(.{ .count = 5, .window_ms = 1_000 });
    var i: usize = 0;
    while (i < 4) : (i += 1) w.increment(1_000);
    try testing.expectEqual(false, w.shouldFire(1_000));
}

test "WindowedCounter: threshold crossed fires once per epoch" {
    var w = WindowedCounter.init(.{ .count = 3, .window_ms = 1_000 });
    var i: usize = 0;
    while (i < 3) : (i += 1) w.increment(1_000);
    try testing.expectEqual(true, w.shouldFire(1_000));
    // Same epoch -> latched, no re-fire.
    w.increment(1_000);
    try testing.expectEqual(false, w.shouldFire(1_000));
}

test "WindowedCounter: events outside window do not count" {
    var w = WindowedCounter.init(.{ .count = 3, .window_ms = 1_000 });
    // 3 events at t=0
    var i: usize = 0;
    while (i < 3) : (i += 1) w.increment(0);
    // Far-future query: those events have aged out (well beyond N buckets).
    try testing.expectEqual(false, w.shouldFire(60_000));
}

test "WindowedCounter: re-fires after the latch epoch advances" {
    var w = WindowedCounter.init(.{ .count = 2, .window_ms = 8_000 });
    // bucket_size_ms = 1000 (8000 / 8). All events land in the t=0 bucket.
    w.increment(0);
    w.increment(0);
    try testing.expect(w.shouldFire(0));
    try testing.expect(!w.shouldFire(0));
    // Two more events one bucket later — within the window, but in a new
    // epoch, so the latch reopens.
    w.increment(1_000);
    w.increment(1_000);
    try testing.expect(w.shouldFire(1_000));
}

test "RuleSet: error_rate fires on threshold of error/fatal/panic" {
    const allocator = testing.allocator;

    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_error_rate = "3/1s";

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;

    try testing.expectEqual(@as(usize, 0), try rs.observe(io, "x", .Error, "a.log", 100, &out));
    try testing.expectEqual(@as(usize, 0), try rs.observe(io, "x", .Error, "a.log", 100, &out));
    const n = try rs.observe(io, "x", .Error, "a.log", 100, &out);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(metrics.RuleKind.error_rate, out[0].kind);
}

test "RuleSet: non-error level does not count toward error_rate" {
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_error_rate = "2/1s";

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;
    _ = try rs.observe(io, "x", .Info, "a.log", 100, &out);
    _ = try rs.observe(io, "x", .Warn, "a.log", 100, &out);
    const n = try rs.observe(io, "x", .Debug, "a.log", 100, &out);
    try testing.expectEqual(@as(usize, 0), n);
}

test "RuleSet: regex fires after threshold matches" {
    const allocator = testing.allocator;

    const regexes = [_][]const u8{"panic:2/1s"};
    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_regexes = &regexes;

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;
    _ = try rs.observe(io, "all ok", .Info, "a.log", 100, &out);
    _ = try rs.observe(io, "PANIC at the disco", .Info, "a.log", 100, &out);
    const n = try rs.observe(io, "panic stations", .Info, "a.log", 100, &out);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(metrics.RuleKind.regex, out[0].kind);
    try testing.expectEqualStrings("panic", out[0].rule_id);
}

test "RuleSet: first_seen fires only on novel signatures" {
    const allocator = testing.allocator;

    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_first_seen = true;

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;
    var n = try rs.observe(io, "connection refused 10.0.0.1", .Error, "a.log", 100, &out);
    try testing.expectEqual(@as(usize, 1), n);

    // Different IDs, same signature — must NOT fire.
    n = try rs.observe(io, "connection refused 10.0.0.99", .Error, "a.log", 200, &out);
    try testing.expectEqual(@as(usize, 0), n);

    // Truly new signature -> fires.
    n = try rs.observe(io, "permission denied", .Error, "a.log", 300, &out);
    try testing.expectEqual(@as(usize, 1), n);
}

test "RuleSet: checkSilence fires after window elapses, latches per epoch" {
    const allocator = testing.allocator;

    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_silence = "1s";

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;
    var latch: ?u64 = null;

    // last_line at t=0, now=500ms -> within window, no fire.
    try testing.expectEqual(@as(usize, 0), rs.checkSilence(io, "a.log", 0, 500, &latch, &out));

    // last_line at t=0, now=2000ms -> >= 1s, fires once.
    try testing.expectEqual(@as(usize, 1), rs.checkSilence(io, "a.log", 0, 2_000, &latch, &out));
    try testing.expectEqual(metrics.RuleKind.silence, out[0].kind);

    // Same epoch -> latched, no fire.
    try testing.expectEqual(@as(usize, 0), rs.checkSilence(io, "a.log", 0, 2_500, &latch, &out));
}

test "RuleSet.checkSilence: per-file latch lets other files fire in the same epoch" {
    const allocator = testing.allocator;

    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_silence = "1s";

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    const io = std.Options.debug_io;
    var out: [4]Fired = undefined;
    var latch_a: ?u64 = null;
    var latch_b: ?u64 = null;

    // Both files silent past the window; both must fire even though they
    // hit the same epoch. The previous implementation used a single shared
    // latch on the RuleSet so the second file was silently suppressed.
    try testing.expectEqual(@as(usize, 1), rs.checkSilence(io, "a.log", 0, 2_000, &latch_a, &out));
    try testing.expectEqual(@as(usize, 1), rs.checkSilence(io, "b.log", 0, 2_000, &latch_b, &out));
}

test "first_seen: stops admitting new signatures at the cap" {
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_first_seen = true;

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    // Pre-fill to the cap without going through `observe`, so the test stays
    // fast; the guard reads `seen.count()`.
    var i: u64 = 0;
    while (i < max_seen_signatures) : (i += 1) {
        try rs.seen.put(allocator, i, {});
    }

    var fired: [8]Fired = undefined;
    const io = std.Options.debug_io;

    // A novel signature is refused rather than growing the map.
    const before = rs.seen.count();
    const n = try rs.observe(io, "ERROR something never seen before", .Error, "app.log", 1000, &fired);
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expectEqual(before, rs.seen.count());
    try testing.expect(rs.seen_capped);
}

test "first_seen: a signature already known still resolves at the cap" {
    // The cap must not turn known signatures into repeat alerts.
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_first_seen = true;

    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    var fired: [8]Fired = undefined;
    const io = std.Options.debug_io;
    const line = "ERROR disk full on /dev/sda1";

    // First sighting fires.
    try testing.expectEqual(@as(usize, 1), try rs.observe(io, line, .Error, "app.log", 1000, &fired));

    // Now fill the rest of the map to the cap.
    var i: u64 = 0;
    while (rs.seen.count() < max_seen_signatures) : (i += 1) {
        try rs.seen.put(allocator, 0x8000_0000_0000_0000 | i, {});
    }

    // The same line must stay "seen" — no alert, no growth.
    const before = rs.seen.count();
    try testing.expectEqual(@as(usize, 0), try rs.observe(io, line, .Error, "app.log", 2000, &fired));
    try testing.expectEqual(before, rs.seen.count());
}

test "first_seen: a signature carried over from a previous run does not re-alert" {
    const allocator = testing.allocator;
    const io = std.Options.debug_io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});

    var args = flags.Args{};
    args.metrics_token = "t";
    args.alert_first_seen = true;

    const line = "ERROR upstream refused the connection";
    var fired: [4]Fired = undefined;

    // First run: novel, so it alerts, and the signature is persisted.
    {
        var store = try state.Store.open(allocator, io, path);
        defer store.deinit();
        var cfg = try config.AgentConfig.fromArgs(allocator, args);
        defer cfg.deinit(allocator);
        var rs = try RuleSet.init(allocator, cfg);
        defer rs.deinit();
        try rs.attachStore(&store);

        try testing.expectEqual(@as(usize, 1), try rs.observe(io, line, .Error, "app.log", 1000, &fired));
        store.flush();
    }

    // Second run, same error: the agent has already reported it, and saying
    // so again on every restart is exactly the noise that gets an alerting
    // integration muted.
    {
        var store = try state.Store.open(allocator, io, path);
        defer store.deinit();
        var cfg = try config.AgentConfig.fromArgs(allocator, args);
        defer cfg.deinit(allocator);
        var rs = try RuleSet.init(allocator, cfg);
        defer rs.deinit();
        try rs.attachStore(&store);

        try testing.expectEqual(@as(usize, 0), try rs.observe(io, line, .Error, "app.log", 2000, &fired));
        // And something genuinely new still gets through.
        try testing.expectEqual(@as(usize, 1), try rs.observe(io, "ERROR disk quota exceeded", .Error, "app.log", 2001, &fired));
    }
}

test "WindowedCounter.init does not overflow on maxInt(u64) window" {
    const w = WindowedCounter.init(.{ .count = 1, .window_ms = std.math.maxInt(u64) });
    try testing.expect(w.bucket_size_ms > 0);
}

test "RuleSet.checkSilence: does not double-fire across epoch boundary and handles zero window" {
    const allocator = testing.allocator;
    const io = std.Options.debug_io;

    var args = flags.Args{};
    args.alert_silence = "60s";
    var cfg = try config.AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    var rs = try RuleSet.init(allocator, cfg);
    defer rs.deinit();

    var out: [1]Fired = undefined;
    var latch: ?u64 = null;

    // Last line right before an epoch boundary (59_900ms with 60_000ms window).
    try testing.expectEqual(@as(usize, 1), rs.checkSilence(io, "a.log", 59_900, 119_900, &latch, &out));
    // 1 second later crosses 120_000ms boundary — must stay latched.
    try testing.expectEqual(@as(usize, 0), rs.checkSilence(io, "a.log", 59_900, 120_900, &latch, &out));
    // Full window after the first fire — fires again.
    try testing.expectEqual(@as(usize, 1), rs.checkSilence(io, "a.log", 59_900, 179_900, &latch, &out));

    // Defensive zero window does not divide by zero.
    rs.silence_window_ms = 0;
    try testing.expectEqual(@as(usize, 0), rs.checkSilence(io, "a.log", 0, 1_000, &latch, &out));
}
