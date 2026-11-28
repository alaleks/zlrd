//! Agent-mode configuration: lifts parsed CLI flags into a typed config and
//! parses the small DSLs used by `--alert-error-rate`, `--alert-regex`,
//! `--alert-silence`, and `--webhook-header`.

const std = @import("std");
const flags = @import("flags");
const notify = @import("notify");

const log = std.log.scoped(.zlrd_agent);

pub const default_listen = "127.0.0.1:9100";

/// Longest `--host-id`: the DNS limit for a hostname.
pub const max_host_id: usize = 253;

/// `N/Ws` threshold: at most `count` events per `window_ms` milliseconds before
/// the rule fires.
pub const ThresholdSpec = struct {
    count: u32,
    window_ms: u64,
};

pub const RegexRule = struct {
    pattern: []const u8,
    threshold: ThresholdSpec,
};

pub const HeaderSpec = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParseError = error{
    InvalidThresholdSpec,
    InvalidDuration,
    InvalidRegexSpec,
    InvalidHeaderSpec,
    InvalidServiceSpec,
    InvalidJournalSpec,
    MissingMetricsToken,
    InvalidBatchSize,
    InvalidSidecarUrl,
    InvalidTelegramTarget,
    InvalidHostId,
};

pub const ServiceSpec = struct {
    name: []const u8,
    path: []const u8,
};

/// Binding between a logical service name and a systemd unit pattern.
/// `pattern` may contain glob characters; it is passed through to
/// `journalctl -u` verbatim.
pub const JournalSpec = struct {
    name: []const u8,
    pattern: []const u8,
};

pub const SinkConfig = struct {
    stderr: bool,
    file_path: ?[]const u8,
    /// Every outbound destination, raw and templated alike. `notify.Kind`
    /// decides which body each one receives.
    webhooks: []notify.Target,
    webhook_headers: []HeaderSpec,
    /// Stamped into every payload as `host`, so alerts from several machines
    /// that land in one place can be told apart. Empty leaves it out.
    host_id: []const u8 = "",
    /// HMAC-SHA256 key for `X-Zlrd-Signature`. Null sends requests unsigned.
    webhook_secret: ?[]const u8 = null,

    pub fn hasAny(self: SinkConfig) bool {
        return self.stderr or self.file_path != null or self.webhooks.len > 0;
    }
};

/// Builds the destination list from the four sink flags.
///
/// Order is `--alert-webhook` first, then Slack, Discord and Telegram, so the
/// list reads the way the command line did. A Telegram entry owns its URL —
/// the operator gives a bot token and the endpoint is derived from it — which
/// is why the targets are freed through `Target.deinit` rather than a plain
/// `free` of the slice.
fn buildTargets(allocator: std.mem.Allocator, args: flags.Args) (ParseError || error{OutOfMemory})![]notify.Target {
    const total = args.alert_webhooks.len + args.alert_slack.len +
        args.alert_discord.len + args.alert_telegram.len;
    const targets = try allocator.alloc(notify.Target, total);

    var n: usize = 0;
    errdefer {
        for (targets[0..n]) |*t| t.deinit(allocator);
        allocator.free(targets);
    }

    for (args.alert_webhooks) |url| {
        // A Slack or Discord URL here receives the raw payload and is
        // rejected with a 400 that only ever appears in the agent's own log.
        // Say so at startup instead, while someone is still looking.
        if (notify.looksTemplated(url)) |kind| {
            log.warn("--alert-webhook {s} looks like a {t} endpoint; --alert-{t} sends a body it accepts", .{
                url, kind, kind,
            });
        }
        targets[n] = .{ .kind = .raw, .url = url };
        n += 1;
    }
    for (args.alert_slack) |url| {
        targets[n] = .{ .kind = .slack, .url = url };
        n += 1;
    }
    for (args.alert_discord) |url| {
        targets[n] = .{ .kind = .discord, .url = url };
        n += 1;
    }
    for (args.alert_telegram) |spec| {
        targets[n] = notify.parseTelegram(allocator, spec) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidTelegramTarget => return error.InvalidTelegramTarget,
        };
        n += 1;
    }

    return targets;
}

/// Sidecar export config. `enabled = url != null`. Defaults: 5s flush, 1024
/// batch. Headers are pre-parsed `Name: Value` pairs.
pub const SidecarConfig = struct {
    url: ?[]const u8,
    headers: []HeaderSpec,
    flush_interval_ms: u64,
    batch_size: u32,
    /// PEM file trusted on top of the system store.
    ca_file: ?[]const u8 = null,

    pub fn enabled(self: SidecarConfig) bool {
        return self.url != null;
    }
};

pub const AgentConfig = struct {
    listen_addr: []const u8,
    metrics_token: []const u8,
    /// Whether to bind the metrics endpoint at all.
    ///
    /// It is opt-in because most of what agent mode does — watching services
    /// for crashes, alerting into a chat, keeping the state file — needs no
    /// scraper on the other end. Requiring a token to start meant every
    /// invocation carried `--metrics-token=$(openssl rand -hex 16)` whether
    /// anything was ever going to read it or not.
    http_enabled: bool,
    error_rate: ?ThresholdSpec,
    regex_rules: []RegexRule,
    first_seen: bool,
    silence_window_ms: ?u64,
    sinks: SinkConfig,
    alert_exit: bool,
    services: []ServiceSpec,
    crash_markers: []const []const u8,
    journal_units: []JournalSpec,
    sidecar: SidecarConfig,

    pub fn deinit(self: *AgentConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.regex_rules);
        for (self.sinks.webhooks) |*t| t.deinit(allocator);
        allocator.free(self.sinks.webhooks);
        allocator.free(self.sinks.webhook_headers);
        allocator.free(self.services);
        allocator.free(self.journal_units);
        allocator.free(self.sidecar.headers);
        self.* = undefined;
    }

    /// Returns the service name bound to `path`, or null if no binding.
    pub fn serviceForPath(self: *const AgentConfig, path: []const u8) ?[]const u8 {
        for (self.services) |svc| {
            if (std.mem.eql(u8, svc.path, path)) return svc.name;
        }
        return null;
    }

    /// Build an AgentConfig from CLI flags. Allocates only the parsed
    /// `regex_rules` and `sinks.webhook_headers` slices — all string slices
    /// remain borrowed from `args` and stay valid for the lifetime of `args`.
    pub fn fromArgs(allocator: std.mem.Allocator, args: flags.Args) (ParseError || error{OutOfMemory})!AgentConfig {
        // Asking for either half of the endpoint turns it on. `--listen`
        // without a token still fails: opening an unauthenticated port is a
        // worse answer than refusing to start.
        const http_enabled = args.metrics_token != null or args.listen != null;
        const token = if (http_enabled) blk: {
            const t = args.metrics_token orelse return error.MissingMetricsToken;
            if (t.len == 0) return error.MissingMetricsToken;
            break :blk t;
        } else "";

        const error_rate: ?ThresholdSpec = if (args.alert_error_rate) |s|
            try parseThresholdSpec(s)
        else
            null;

        const silence_ms: ?u64 = if (args.alert_silence) |s| blk: {
            const ms = try parseDuration(s);
            if (ms == 0) return error.InvalidDuration;
            break :blk ms;
        } else null;

        const regex_rules = try allocator.alloc(RegexRule, args.alert_regexes.len);
        errdefer allocator.free(regex_rules);
        for (args.alert_regexes, 0..) |spec, i| {
            regex_rules[i] = try parseRegexRuleSpec(spec);
        }

        const targets = try buildTargets(allocator, args);
        errdefer {
            for (targets) |*t| t.deinit(allocator);
            allocator.free(targets);
        }

        const headers = try allocator.alloc(HeaderSpec, args.webhook_headers.len);
        errdefer allocator.free(headers);
        for (args.webhook_headers, 0..) |spec, i| {
            headers[i] = try parseHeaderSpec(spec);
        }

        const services = try allocator.alloc(ServiceSpec, args.services.len);
        errdefer allocator.free(services);
        for (args.services, 0..) |spec, i| {
            services[i] = try parseServiceSpec(spec);
        }

        const journal_units = try allocator.alloc(JournalSpec, args.journal_units.len);
        errdefer allocator.free(journal_units);
        for (args.journal_units, 0..) |spec, i| {
            journal_units[i] = try parseJournalSpec(spec);
        }

        if (args.host_id) |h| if (h.len == 0 or h.len > max_host_id) return error.InvalidHostId;

        const sidecar_headers = try allocator.alloc(HeaderSpec, args.sidecar_headers.len);
        errdefer allocator.free(sidecar_headers);
        for (args.sidecar_headers, 0..) |spec, i| {
            sidecar_headers[i] = try parseHeaderSpec(spec);
        }

        const sidecar_flush_ms: u64 = if (args.sidecar_flush_interval) |s| blk: {
            const ms = try parseDuration(s);
            if (ms == 0) return error.InvalidDuration;
            break :blk ms;
        } else 5_000;
        const sidecar_batch_size: u32 = if (args.sidecar_batch_size) |s| blk: {
            const n = std.fmt.parseInt(u32, s, 10) catch return error.InvalidBatchSize;
            if (n == 0) return error.InvalidBatchSize;
            break :blk n;
        } else 1024;
        if (args.sidecar_url) |url| {
            if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidSidecarUrl;
        }

        // Default sink: if the user enabled agent mode but specified no sink at all,
        // emit alerts to stderr so the process is never silently producing them.
        const any_sink = args.alert_stderr or args.alert_file != null or targets.len > 0;
        const stderr_enabled = args.alert_stderr or !any_sink;

        return .{
            .listen_addr = args.listen orelse default_listen,
            .metrics_token = token,
            .http_enabled = http_enabled,
            .error_rate = error_rate,
            .regex_rules = regex_rules,
            .first_seen = args.alert_first_seen,
            .silence_window_ms = silence_ms,
            .sinks = .{
                .stderr = stderr_enabled,
                .file_path = args.alert_file,
                .webhooks = targets,
                .webhook_headers = headers,
                // `main.zig` fills in the hostname when this is null; the
                // agent re-checks so a library caller gets the same default.
                .host_id = args.host_id orelse "",
                .webhook_secret = args.webhook_secret,
            },
            .alert_exit = args.alert_exit_on_alert,
            .services = services,
            .crash_markers = args.crash_markers,
            .journal_units = journal_units,
            .sidecar = .{
                .url = args.sidecar_url,
                .headers = sidecar_headers,
                .flush_interval_ms = sidecar_flush_ms,
                .batch_size = sidecar_batch_size,
                .ca_file = args.sidecar_ca,
            },
        };
    }
};

/// Parses `NAME=PATH`. Both halves must be non-empty. NAME may not contain `=`.
pub fn parseServiceSpec(s: []const u8) ParseError!ServiceSpec {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse return error.InvalidServiceSpec;
    if (eq == 0 or eq == s.len - 1) return error.InvalidServiceSpec;
    return .{ .name = s[0..eq], .path = s[eq + 1 ..] };
}

/// Parses `NAME=UNIT_PATTERN`. Pattern is opaque — passed through to
/// `journalctl -u`, which natively supports `*` and `?` globs.
pub fn parseJournalSpec(s: []const u8) ParseError!JournalSpec {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse return error.InvalidJournalSpec;
    if (eq == 0 or eq == s.len - 1) return error.InvalidJournalSpec;
    return .{ .name = s[0..eq], .pattern = s[eq + 1 ..] };
}

/// Parses an `N/Ws` threshold spec into its components. `W` accepts the same
/// duration suffixes as `parseDuration` (`ms`, `s`, `m`, `h`).
pub fn parseThresholdSpec(s: []const u8) ParseError!ThresholdSpec {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return error.InvalidThresholdSpec;
    if (slash == 0 or slash == s.len - 1) return error.InvalidThresholdSpec;

    const count = std.fmt.parseInt(u32, s[0..slash], 10) catch return error.InvalidThresholdSpec;
    if (count == 0) return error.InvalidThresholdSpec;

    const window_ms = try parseDuration(s[slash + 1 ..]);
    if (window_ms == 0) return error.InvalidThresholdSpec;

    return .{ .count = count, .window_ms = window_ms };
}

/// Parses durations with unit suffix: `ms`, `s`, `m`, `h`. Returns milliseconds.
pub fn parseDuration(s: []const u8) ParseError!u64 {
    if (s.len == 0) return error.InvalidDuration;

    var digit_end: usize = 0;
    while (digit_end < s.len and s[digit_end] >= '0' and s[digit_end] <= '9') : (digit_end += 1) {}
    if (digit_end == 0) return error.InvalidDuration;

    const num = std.fmt.parseInt(u64, s[0..digit_end], 10) catch return error.InvalidDuration;
    const unit = s[digit_end..];

    const ms: u64 = if (std.mem.eql(u8, unit, "ms"))
        num
    else if (std.mem.eql(u8, unit, "s"))
        std.math.mul(u64, num, 1_000) catch return error.InvalidDuration
    else if (std.mem.eql(u8, unit, "m"))
        std.math.mul(u64, num, 60_000) catch return error.InvalidDuration
    else if (std.mem.eql(u8, unit, "h"))
        std.math.mul(u64, num, 3_600_000) catch return error.InvalidDuration
    else
        return error.InvalidDuration;

    if (ms > std.math.maxInt(i64)) return error.InvalidDuration;
    return ms;
}

/// Splits `pattern:N/Ws` into a RegexRule. The `:` is the LAST one in the
/// string so patterns may themselves contain `:`.
pub fn parseRegexRuleSpec(s: []const u8) ParseError!RegexRule {
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.InvalidRegexSpec;
    if (colon == 0) return error.InvalidRegexSpec;

    const pattern = s[0..colon];
    const threshold = parseThresholdSpec(s[colon + 1 ..]) catch return error.InvalidRegexSpec;
    return .{ .pattern = pattern, .threshold = threshold };
}

/// Splits `Name: Value` into HeaderSpec. Leading whitespace in the value is
/// trimmed; the name is taken verbatim.
pub fn parseHeaderSpec(s: []const u8) ParseError!HeaderSpec {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return error.InvalidHeaderSpec;
    if (colon == 0 or colon == s.len - 1) return error.InvalidHeaderSpec;
    const name = s[0..colon];
    const value = std.mem.trimStart(u8, s[colon + 1 ..], " \t");
    if (value.len == 0) return error.InvalidHeaderSpec;
    return .{ .name = name, .value = value };
}

const testing = std.testing;

test "parseDuration accepts ms/s/m/h" {
    try testing.expectEqual(@as(u64, 250), try parseDuration("250ms"));
    try testing.expectEqual(@as(u64, 60_000), try parseDuration("60s"));
    try testing.expectEqual(@as(u64, 120_000), try parseDuration("2m"));
    try testing.expectEqual(@as(u64, 3_600_000), try parseDuration("1h"));
}

test "parseDuration rejects empty, bare digits, unknown unit" {
    try testing.expectError(error.InvalidDuration, parseDuration(""));
    try testing.expectError(error.InvalidDuration, parseDuration("60"));
    try testing.expectError(error.InvalidDuration, parseDuration("60xy"));
    try testing.expectError(error.InvalidDuration, parseDuration("ms"));
}

test "parseThresholdSpec valid cases" {
    const t = try parseThresholdSpec("10/60s");
    try testing.expectEqual(@as(u32, 10), t.count);
    try testing.expectEqual(@as(u64, 60_000), t.window_ms);

    const t2 = try parseThresholdSpec("1/500ms");
    try testing.expectEqual(@as(u32, 1), t2.count);
    try testing.expectEqual(@as(u64, 500), t2.window_ms);
}

test "parseThresholdSpec rejects malformed input" {
    try testing.expectError(error.InvalidThresholdSpec, parseThresholdSpec(""));
    try testing.expectError(error.InvalidThresholdSpec, parseThresholdSpec("10"));
    try testing.expectError(error.InvalidThresholdSpec, parseThresholdSpec("/60s"));
    try testing.expectError(error.InvalidThresholdSpec, parseThresholdSpec("10/"));
    try testing.expectError(error.InvalidThresholdSpec, parseThresholdSpec("0/60s"));
    try testing.expectError(error.InvalidDuration, parseThresholdSpec("10/60"));
}

test "parseRegexRuleSpec splits on last colon" {
    const r = try parseRegexRuleSpec("panic:5/30s");
    try testing.expectEqualStrings("panic", r.pattern);
    try testing.expectEqual(@as(u32, 5), r.threshold.count);
    try testing.expectEqual(@as(u64, 30_000), r.threshold.window_ms);

    // patterns with colons survive
    const r2 = try parseRegexRuleSpec("level:error:3/60s");
    try testing.expectEqualStrings("level:error", r2.pattern);
    try testing.expectEqual(@as(u32, 3), r2.threshold.count);
}

test "parseRegexRuleSpec rejects malformed input" {
    try testing.expectError(error.InvalidRegexSpec, parseRegexRuleSpec("panic"));
    try testing.expectError(error.InvalidRegexSpec, parseRegexRuleSpec(":5/30s"));
}

test "parseHeaderSpec trims leading whitespace in value" {
    const h = try parseHeaderSpec("Authorization: Bearer xyz");
    try testing.expectEqualStrings("Authorization", h.name);
    try testing.expectEqualStrings("Bearer xyz", h.value);

    const h2 = try parseHeaderSpec("X-Source:zlrd");
    try testing.expectEqualStrings("X-Source", h2.name);
    try testing.expectEqualStrings("zlrd", h2.value);
}

test "parseHeaderSpec rejects malformed input" {
    try testing.expectError(error.InvalidHeaderSpec, parseHeaderSpec("Authorization"));
    try testing.expectError(error.InvalidHeaderSpec, parseHeaderSpec(":value"));
    try testing.expectError(error.InvalidHeaderSpec, parseHeaderSpec("Name:"));
    try testing.expectError(error.InvalidHeaderSpec, parseHeaderSpec("Name:  "));
}

test "AgentConfig.fromArgs: defaults listen, defaults stderr sink when no sink given" {
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.agent_mode = true;
    args.metrics_token = "t";
    var cfg = try AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    try testing.expectEqualStrings(default_listen, cfg.listen_addr);
    try testing.expect(cfg.sinks.stderr);
    try testing.expect(cfg.sinks.file_path == null);
    try testing.expectEqual(@as(usize, 0), cfg.sinks.webhooks.len);
    try testing.expectEqual(@as(usize, 0), cfg.regex_rules.len);
}

test "parseServiceSpec: splits on first =" {
    const s = try parseServiceSpec("api=/var/log/api.log");
    try testing.expectEqualStrings("api", s.name);
    try testing.expectEqualStrings("/var/log/api.log", s.path);
}

test "parseServiceSpec: rejects malformed input" {
    try testing.expectError(error.InvalidServiceSpec, parseServiceSpec("noequals"));
    try testing.expectError(error.InvalidServiceSpec, parseServiceSpec("=onlypath"));
    try testing.expectError(error.InvalidServiceSpec, parseServiceSpec("onlyname="));
}

test "parseJournalSpec: splits NAME=UNIT_PATTERN" {
    const s = try parseJournalSpec("api=myapp.service");
    try testing.expectEqualStrings("api", s.name);
    try testing.expectEqualStrings("myapp.service", s.pattern);

    const s2 = try parseJournalSpec("worker=myapp@*.service");
    try testing.expectEqualStrings("worker", s2.name);
    try testing.expectEqualStrings("myapp@*.service", s2.pattern);
}

test "parseJournalSpec: rejects malformed input" {
    try testing.expectError(error.InvalidJournalSpec, parseJournalSpec("noequals"));
    try testing.expectError(error.InvalidJournalSpec, parseJournalSpec("=onlypath"));
    try testing.expectError(error.InvalidJournalSpec, parseJournalSpec("onlyname="));
}

test "AgentConfig: services parsed and serviceForPath lookup works" {
    const allocator = testing.allocator;
    const services = [_][]const u8{
        "api=/var/log/api.log",
        "gw=/var/log/gw.log",
    };
    var args = flags.Args{};
    args.metrics_token = "t";
    args.services = &services;
    var cfg = try AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);

    try testing.expectEqual(@as(usize, 2), cfg.services.len);
    try testing.expectEqualStrings("api", cfg.serviceForPath("/var/log/api.log").?);
    try testing.expectEqualStrings("gw", cfg.serviceForPath("/var/log/gw.log").?);
    try testing.expectEqual(@as(?[]const u8, null), cfg.serviceForPath("/other.log"));
}

test "AgentConfig.fromArgs: explicit sink suppresses default stderr" {
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.agent_mode = true;
    args.metrics_token = "t";
    args.alert_file = "/tmp/alerts.jsonl";
    var cfg = try AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    try testing.expect(!cfg.sinks.stderr);
    try testing.expectEqualStrings("/tmp/alerts.jsonl", cfg.sinks.file_path.?);
}

test "AgentConfig.fromArgs: host id and webhook secret reach the sinks" {
    const allocator = testing.allocator;
    var args = flags.Args{};
    args.host_id = "web-01";
    args.webhook_secret = "k";
    var cfg = try AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    try testing.expectEqualStrings("web-01", cfg.sinks.host_id);
    try testing.expectEqualStrings("k", cfg.sinks.webhook_secret.?);

    args.host_id = "";
    try testing.expectError(error.InvalidHostId, AgentConfig.fromArgs(allocator, args));
    const long: [max_host_id + 1]u8 = @splat('h');
    args.host_id = &long;
    try testing.expectError(error.InvalidHostId, AgentConfig.fromArgs(allocator, args));
}

test "the metrics endpoint is off until it is asked for" {
    const allocator = testing.allocator;
    // Watching a service and alerting into a chat needs no scraper, and
    // making a token mandatory put one in every command line whether or not
    // anything would ever read it.
    var args = flags.Args{};
    args.agent_mode = true;
    var cfg = try AgentConfig.fromArgs(allocator, args);
    defer cfg.deinit(allocator);
    try testing.expect(!cfg.http_enabled);
}

test "a token turns the endpoint on; --listen without one is refused" {
    const allocator = testing.allocator;
    {
        var args = flags.Args{};
        args.agent_mode = true;
        args.metrics_token = "t";
        var cfg = try AgentConfig.fromArgs(allocator, args);
        defer cfg.deinit(allocator);
        try testing.expect(cfg.http_enabled);
        try testing.expectEqualStrings(default_listen, cfg.listen_addr);
    }
    {
        // Binding a port nobody has to authenticate against is a worse
        // answer than not starting.
        var args = flags.Args{};
        args.agent_mode = true;
        args.listen = "0.0.0.0:9100";
        try testing.expectError(error.MissingMetricsToken, AgentConfig.fromArgs(allocator, args));
    }
    {
        var args = flags.Args{};
        args.agent_mode = true;
        args.metrics_token = "";
        try testing.expectError(error.MissingMetricsToken, AgentConfig.fromArgs(allocator, args));
    }
}

test "parseDuration rejects overflow past maxInt(i64) and fromArgs rejects zero intervals/batch" {
    try testing.expectError(error.InvalidDuration, parseDuration("9999999999999999999ms"));

    const allocator = testing.allocator;
    {
        var args = flags.Args{};
        args.alert_silence = "0s";
        try testing.expectError(error.InvalidDuration, AgentConfig.fromArgs(allocator, args));
    }
    {
        var args = flags.Args{};
        args.sidecar_flush_interval = "0ms";
        try testing.expectError(error.InvalidDuration, AgentConfig.fromArgs(allocator, args));
    }
    {
        var args = flags.Args{};
        args.sidecar_batch_size = "0";
        try testing.expectError(error.InvalidBatchSize, AgentConfig.fromArgs(allocator, args));
    }
}
