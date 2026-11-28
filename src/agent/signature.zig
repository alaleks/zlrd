//! Level extraction + normalized error-signature hashing for first-seen alerting.
//!
//! Level extraction reuses the simd-accelerated key scanners that the reader
//! package already uses to detect levels in JSON, bracketed plain text, and
//! logfmt input.

const std = @import("std");
const flags = @import("flags");
const simd = @import("simd");

/// Extracts the log level from a line in any of the three supported formats.
/// Returns null when no recognizable level field is present.
pub fn extractLevel(line: []const u8) ?flags.Level {
    if (line.len == 0) return null;

    if (line[0] == '{') {
        if (simd.extractJsonField(line, "level", 16)) |v| {
            return flags.parseLevelInsensitive(v);
        }
        return null;
    }
    if (line[0] == '[') {
        if (simd.findBracketedLevel(line)) |r| {
            if (flags.parseLevelInsensitive(line[r.start..r.end])) |lvl| return lvl;
        }
    }
    if (simd.findLogfmtLevel(line)) |r| {
        if (flags.parseLevelInsensitive(line[r.start..r.end])) |lvl| return lvl;
    }
    return freeStandingLevel(line);
}

/// Fallback for consoles that print the level as a bare word rather than a
/// structured field — zerolog's console writer (`10:00:00 FTL msg`), Java's
/// `10:00:00 [main] INFO com.foo - msg`, most hand-rolled formatters.
///
/// Without this the agent saw no level on those lines at all, which cost it
/// twice: a genuine `FTL` never raised a crash, and an `INF` line quoting
/// "panic:" had nothing to prove it was only quoting.
///
/// The token must be whitespace-delimited and entirely uppercase. Both
/// halves matter, and this is deliberately stricter than the reader's
/// equivalent: the reader only tints a line, whereas here a stray match
/// raises a crash alert. `GET /api/panic:status` fails the delimiter test,
/// and prose like `user hit the panic button` fails the case test — a
/// lowercase level word standing alone in a sentence is prose essentially
/// every time, while console loggers uppercase it essentially every time.
fn freeStandingLevel(line: []const u8) ?flags.Level {
    var from: usize = 0;
    while (simd.nextAlphaToken(line, from)) |tok| {
        from = tok.end;
        const len = tok.end - tok.start;
        if (len < 3 or len > 8) continue;
        // `2026-10-16 10:00:00 [ERROR] msg`, nginx's `[error]`: brackets are
        // structure, not prose, so any case is a level.
        const bracketed = tok.start > 0 and line[tok.start - 1] == '[' and
            tok.end < line.len and line[tok.end] == ']';
        if (!bracketed) {
            if (tok.start > 0 and !isSpace(line[tok.start - 1])) continue;
            if (tok.end < line.len and !isLevelTrailer(line[tok.end])) continue;
            if (!isAllUpper(line[tok.start..tok.end])) continue;
        }
        if (flags.parseLevelInsensitive(line[tok.start..tok.end])) |lvl| return lvl;
    }
    return null;
}

inline fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// What may follow a free-standing level: whitespace, or the `:` / `]` some
/// formatters attach (`INFO: msg`, `WARN] msg`).
inline fn isLevelTrailer(c: u8) bool {
    return isSpace(c) or c == ':' or c == ']' or c == '\r';
}

fn isAllUpper(s: []const u8) bool {
    for (s) |c| {
        if (c < 'A' or c > 'Z') return false;
    }
    return true;
}

/// Returns true if the level should be treated as an error condition for
/// rate-rule purposes: any of error, fatal, panic.
pub fn isErrorLevel(level: flags.Level) bool {
    return switch (level) {
        .Error, .Fatal, .Panic => true,
        else => false,
    };
}

/// Computes a stable normalized signature for an error line so two structurally
/// identical messages with different IDs/timestamps map to the same hash.
///
/// Normalization is intentionally light:
///   - ASCII letters are lowercased.
///   - Runs of digits collapse to a single `#`.
///   - Hex runs of length >= 8 (UUIDs, request IDs) collapse to `<id>`.
///   - Other bytes are passed through verbatim.
///
/// Returns the SipHash64 digest of the normalized buffer.
///
/// The buffer is sized to match `watcher.max_line_bytes` so the first-seen
/// hash is computed over the same byte range the watcher actually surfaces
/// — if the watcher's cap rises, this needs to track it.
pub fn errorSignature(line: []const u8) u64 {
    var buf: [8 * 1024]u8 = undefined;
    const n = normalizeInto(&buf, line);
    return std.hash.Wyhash.hash(0, buf[0..n]);
}

/// Writes the normalized form of `line` into `dest` and returns the number of
/// bytes written. The output is truncated if `dest` is too small.
pub fn normalizeInto(dest: []u8, line: []const u8) usize {
    var i: usize = 0;
    var out: usize = 0;
    while (i < line.len and out < dest.len) {
        const c = line[i];

        if (isHexDigit(c)) {
            // Collapse standard hyphenated UUIDs (`8-4-4-4-12`) as a single
            // `<id>` so their 4-char middle segments don't diverge between
            // digit-only (`1234` -> `#`) and mixed (`e29b` -> `e#b`).
            if (isUuidAt(line, i)) {
                const tag = "<id>";
                for (tag) |b| {
                    if (out >= dest.len) break;
                    dest[out] = b;
                    out += 1;
                }
                i += 36;
                continue;
            }
            // Check for a hex run of length >= 8 (request IDs, hashes) before
            // digit collapsing so digit-prefixed IDs don't split into `#` + a
            // short tail.
            var j = i;
            while (j < line.len and isHexDigit(line[j])) : (j += 1) {}
            if (j - i >= 8) {
                const tag = "<id>";
                for (tag) |b| {
                    if (out >= dest.len) break;
                    dest[out] = b;
                    out += 1;
                }
                i = j;
                continue;
            }
        }

        if (isAsciiDigit(c)) {
            // Collapse a run of digits to a single '#'.
            while (i < line.len and isAsciiDigit(line[i])) : (i += 1) {}
            if (out < dest.len) {
                dest[out] = '#';
                out += 1;
            }
            continue;
        }

        dest[out] = std.ascii.toLower(c);
        out += 1;
        i += 1;
    }
    return out;
}

inline fn isAsciiDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

inline fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

/// True when `line[i..]` begins with a standard 36-byte UUID (`8-4-4-4-12` hex).
fn isUuidAt(line: []const u8, i: usize) bool {
    if (i + 36 > line.len) return false;
    const s = line[i..][0..36];
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return false;
    for (s, 0..) |ch, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) continue;
        if (!isHexDigit(ch)) return false;
    }
    return true;
}

const testing = std.testing;

test "extractLevel: json" {
    const line = "{\"time\":\"2024-01-20T12:00:00Z\",\"level\":\"error\",\"msg\":\"x\"}";
    try testing.expectEqual(flags.Level.Error, extractLevel(line).?);
}

test "extractLevel: bracketed" {
    // Same shape the reader package recognizes: bracketed level must lead the line.
    const line = "[ERROR] something broke";
    try testing.expectEqual(flags.Level.Error, extractLevel(line).?);
}

test "extractLevel: bracketed after a timestamp" {
    try testing.expectEqual(flags.Level.Error, extractLevel("2026-10-16 10:00:01 [ERROR] db down").?);
    try testing.expectEqual(flags.Level.Error, extractLevel("2026/10/16 10:00:01 [error] 12#0: upstream").?);
    try testing.expect(extractLevel("2026-10-16 10:00:01 [main] started") == null);
    try testing.expect(extractLevel("GET /api/panic:status 200") == null);
}

test "extractLevel: logfmt" {
    const line = "time=2024-01-20T12:00:00Z level=warn msg=\"slow\"";
    try testing.expectEqual(flags.Level.Warn, extractLevel(line).?);
}

test "extractLevel: missing returns null" {
    try testing.expect(extractLevel("hello world") == null);
    try testing.expect(extractLevel("") == null);
}

test "isErrorLevel: only error/fatal/panic" {
    try testing.expect(isErrorLevel(.Error));
    try testing.expect(isErrorLevel(.Fatal));
    try testing.expect(isErrorLevel(.Panic));
    try testing.expect(!isErrorLevel(.Warn));
    try testing.expect(!isErrorLevel(.Info));
    try testing.expect(!isErrorLevel(.Trace));
}

test "normalizeInto: collapses digit runs" {
    var buf: [128]u8 = undefined;
    const n = normalizeInto(&buf, "user 42 failed in 1234ms");
    try testing.expectEqualStrings("user # failed in #ms", buf[0..n]);
}

test "normalizeInto: collapses hex runs of length >= 8" {
    var buf: [128]u8 = undefined;
    const n = normalizeInto(&buf, "req=abcdef0123 user=42");
    // "abcdef0123" is 10 hex chars -> <id>; "42" is digits -> #
    try testing.expectEqualStrings("req=<id> user=#", buf[0..n]);
}

test "normalizeInto: short hex passes through (case-lowered)" {
    var buf: [128]u8 = undefined;
    const n = normalizeInto(&buf, "code=AbC");
    // 3 hex chars is < 8, so they pass through, lowercased.
    try testing.expectEqualStrings("code=abc", buf[0..n]);
}

test "errorSignature: identical structure yields identical hash" {
    const a = errorSignature("connection refused to 10.0.0.1:5432 in 1500ms");
    const b = errorSignature("connection refused to 10.0.0.2:5433 in 2200ms");
    try testing.expectEqual(a, b);
}

test "errorSignature: distinct messages yield distinct hashes" {
    const a = errorSignature("connection refused");
    const b = errorSignature("permission denied");
    try testing.expect(a != b);
}

test "extractLevel: leading non-level brackets fall through to later level" {
    try testing.expectEqual(flags.Level.Error, extractLevel("[2026-10-16 10:00:01] [ERROR] db down").?);
    try testing.expectEqual(flags.Level.Error, extractLevel("[2026-10-16T10:00:01Z] ERROR db down").?);
    try testing.expectEqual(flags.Level.Fatal, extractLevel("[main] FATAL cannot bind port").?);
    try testing.expectEqual(flags.Level.Error, extractLevel("[worker-1] level=error msg=failed").?);
}

test "normalizeInto: digit-prefixed hex IDs and UUIDs collapse to <id>" {
    var buf: [128]u8 = undefined;
    const n1 = normalizeInto(&buf, "req=9a1b2c3d4e user=42");
    try testing.expectEqualStrings("req=<id> user=#", buf[0..n1]);

    const a = errorSignature("failed req=550e8400-e29b-41d4-a716-446655440000");
    const b = errorSignature("failed req=a50e8400-1234-41d4-a716-a46655440000");
    try testing.expectEqual(a, b);
}
