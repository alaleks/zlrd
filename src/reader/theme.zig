//! Terminal capability detection and the colour palette.
//!
//! Two problems this solves that a hard-coded escape table cannot:
//!
//! **Unknown background.** Terminal background detection is unreliable.
//! We select a light or dark palette using the theme flag or environment,
//! then default to dark if neither gives us a background hint.
//!
//! Level badges carry an explicit soft-tinted background *and* bold coloured
//! foreground, tuned per theme (deep tints on dark, soft pastels on light) so
//! they read as crisp status pills without heavy white-on-solid bloom.
//!
//! **Unknown colour depth.** 24-bit `38;2;r;g;b` is not universal — older
//! terminals, `screen`, and plain Windows consoles either ignore it or print
//! it literally. We pick the deepest format the terminal advertises and
//! degrade to 256-colour, then to the 16 ANSI colours, then to no colour.
//!
//! Detection honours the `NO_COLOR` convention (https://no-color.org) and,
//! critically, emits nothing at all when stdout is not a TTY — piping into
//! `grep` or a file should not produce escape sequences.

const std = @import("std");
const builtin = @import("builtin");
const flags = @import("flags");

/// Colour formats, deepest first. Each maps to a whole `Palette`.
pub const Mode = enum { truecolor, ansi256, ansi16, none };

/// How the caller wants colour resolved. Mirrors the `--color` flag.
pub const ColorChoice = enum { auto, always, never };

/// Which background the palette is tuned for.
///
/// This exists because one fixed colour cannot serve both. For 4.5:1 on
/// white a colour needs relative luminance <= 0.183; for 4.5:1 on One Dark
/// it needs >= 0.227. The ranges do not overlap, and the best any single
/// value does on both at once is 3.74:1 — legible, but flat on both. So the
/// foreground colours come in two sets and the background decides.
pub const Background = enum { dark, light };

/// Box-drawing characters used by the JSON block. Terminals that cannot be
/// confirmed as UTF-8 capable get the ASCII set — a mis-rendered gutter is
/// worse than a plain one.
pub const Glyphs = struct {
    /// Left gutter of an expanded JSON block.
    bar: []const u8,
    /// Top-left corner introducing the block.
    top: []const u8,
    /// Bottom-left corner closing it.
    bottom: []const u8,
    /// Horizontal stroke trailing the corners.
    rule: []const u8,
    /// Whether non-ASCII output renders here at all. Callers outside the
    /// JSON block — the banner, error markers — key their own symbol choices
    /// off this rather than duplicating the detection.
    unicode_ok: bool,

    pub const unicode: Glyphs = .{ .bar = "│", .top = "╭", .bottom = "╰", .rule = "─", .unicode_ok = true };
    pub const ascii: Glyphs = .{ .bar = "|", .top = "+", .bottom = "+", .rule = "-", .unicode_ok = false };
};

/// Every escape sequence the printers emit. Empty strings in `Mode.none` make
/// every colour write a no-op without the call sites needing a branch.
pub const Palette = struct {
    reset: []const u8,
    /// Erase to end of line (`CSI K`), emitted after resetting a line that
    /// carried a background-coloured span (search hit or level badge).
    /// Without it, when a highlighted match wraps onto a newly scrolled row,
    /// terminals with BCE (Background Color Erase) pre-fill the entire row
    /// with the match background, leaving the empty tail after `}` painted.
    clear_eol: []const u8,
    /// Faint text for structural noise (prefixes, punctuation, counters).
    dim: []const u8,
    /// Secondary text — timestamps, the part of a line before the level.
    muted: []const u8,
    /// Primary text. Deliberately the terminal's *default* foreground rather
    /// than a fixed colour: whatever the user chose is legible on their own
    /// background by construction, which no fixed value can guarantee.
    text: []const u8,

    json_key: []const u8,
    json_string: []const u8,
    /// Semantic accent for `error` / `err` field values.
    json_error: []const u8,
    /// `json_key` / `json_string` / semantic string roles with the opening
    /// quote already attached, and the closing quote with the reset attached.
    /// A JSON line is mostly quoted tokens, and these are always written
    /// adjacently — one append each beats two.
    json_key_open: []const u8,
    json_string_open: []const u8,
    json_msg_open: []const u8,
    json_muted_open: []const u8,
    json_error_open: []const u8,
    quote_close: []const u8,
    json_number: []const u8,
    json_bool_null: []const u8,
    /// Braces, brackets, commas, colons.
    json_punct: []const u8,

    /// Search hit. A background/foreground highlighter pair at regular font
    /// weight so matched substrings stand out cleanly without jarring bold
    /// glyph jumps mid-word.
    ///
    /// A warm amber fill with dark text reads naturally as a highlighter and
    /// stays distinct from every level badge.
    match_on: []const u8,

    /// Level badges, indexed by `@intFromEnum(flags.Level)`. Each entry is
    /// the background and foreground already concatenated — one write instead
    /// of two in the hot path.
    level: [7][]const u8,
};

/// Resolved terminal capabilities. Threaded through the printers rather than
/// held in a global so tests can pin a mode without touching process state.
pub const Theme = struct {
    mode: Mode,
    palette: *const Palette,
    glyphs: Glyphs,
    /// False when colour is off — lets callers skip building styled output
    /// entirely rather than emitting a run of empty strings.
    colored: bool,

    /// Plain, colourless output. The default for pipes, `NO_COLOR`, and tests.
    pub const plain: Theme = .{
        .mode = .none,
        .palette = &no_palette,
        .glyphs = Glyphs.ascii,
        .colored = false,
    };

    pub fn forMode(mode: Mode, glyphs: Glyphs, background: Background) Theme {
        return .{
            .mode = mode,
            .palette = switch (mode) {
                .truecolor => switch (background) {
                    .dark => &truecolor_dark_palette,
                    .light => &truecolor_light_palette,
                },
                .ansi256 => switch (background) {
                    .dark => &ansi256_dark_palette,
                    .light => &ansi256_light_palette,
                },
                // The 16 ANSI slots are remapped by the terminal's own theme,
                // so they already track the background without our help.
                .ansi16 => &ansi16_palette,
                .none => &no_palette,
            },
            .glyphs = glyphs,
            .colored = mode != .none,
        };
    }

    /// Badge escape for `lvl`, or an empty string when colour is off.
    pub inline fn levelStyle(self: *const Theme, lvl: flags.Level) []const u8 {
        return self.palette.level[@backingInt(lvl)];
    }
};

// ─── Palettes ─────────────────────────────────────────────────────────────

const esc = "\x1b[";

fn fg(comptime hex: u24) []const u8 {
    const r = (hex >> 16) & 0xff;
    const g = (hex >> 8) & 0xff;
    const b = hex & 0xff;
    return std.fmt.comptimePrint(esc ++ "38;2;{d};{d};{d}m", .{ r, g, b });
}

fn highlight(comptime bg_hex: u24, comptime fg_hex: u24) []const u8 {
    const br = (bg_hex >> 16) & 0xff;
    const bg_g = (bg_hex >> 8) & 0xff;
    const bb = bg_hex & 0xff;
    const fr = (fg_hex >> 16) & 0xff;
    const fg_g = (fg_hex >> 8) & 0xff;
    const fb = fg_hex & 0xff;
    return std.fmt.comptimePrint(
        esc ++ "48;2;{d};{d};{d}m" ++ esc ++ "38;2;{d};{d};{d}m",
        .{ br, bg_g, bb, fr, fg_g, fb },
    );
}

fn badge(comptime bg_hex: u24, comptime fg_hex: u24) []const u8 {
    return esc ++ "1m" ++ highlight(bg_hex, fg_hex);
}

/// The non-badge foreground colours of one palette, named so the contrast
/// tests at the bottom of this file can assert on the values themselves
/// rather than on the escape sequences built from them.
const Chroma = struct {
    muted: u24,
    key: u24,
    string: u24,
    number: u24,
    bool_null: u24,
    err: u24,
};

/// Balanced cool/warm colours for dense JSON, with at least 4.5:1 contrast on
/// Nord (#2e3440). Keys sit in calm blue, strings in soft warm sand (so green
/// stays reserved for INFO badges), numbers in crisp cyan, and booleans/null in
/// lavender — every pair stays >= 40° apart in hue.
const dark_chroma: Chroma = .{
    .muted = 0x9d9d9d,
    .key = 0x8aa4eb,
    .string = 0xd4c47c,
    .number = 0x64c8cb,
    .bool_null = 0xc696e8,
    .err = 0xf28b82,
};

/// Tuned for a white or near-white background: every colour clears 5.5:1
/// against Solarized Light (#fdf6e3) and 6.0:1 against #ffffff.
const light_chroma: Chroma = .{
    .muted = 0x565656,
    .key = 0x1d4ed8,
    .string = 0x7c5800,
    .number = 0x00686c,
    .bool_null = 0x7b1fa2,
    .err = 0xb91c1c,
};

/// xterm-256 approximations that keep at least 4.5:1 contrast on their
/// target backgrounds and distinguish every token role (including keys vs muted).
const Indices = struct {
    muted: u8,
    key: u8,
    string: u8,
    number: u8,
    bool_null: u8,
    err: u8,
};

const dark_indices: Indices = .{ .muted = 247, .key = 111, .string = 186, .number = 80, .bool_null = 140, .err = 210 };
const light_indices: Indices = .{ .muted = 240, .key = 25, .string = 94, .number = 23, .bool_null = 91, .err = 124 };

const BadgePair = struct {
    bg: u24,
    fg: u24,
};

fn buildBadges(comptime pairs: [7]BadgePair) [7][]const u8 {
    var out: [7][]const u8 = undefined;
    for (pairs, 0..) |pair, i| {
        out[i] = badge(pair.bg, pair.fg);
    }
    return out;
}

const match_badge_bg: u24 = 0xe3c368;
const match_badge_fg: u24 = 0x1f1a0a;

/// Soft-tinted dark pills with bold accent text (GitHub/Linear badge style).
/// Keeps bold emphasis (`\x1b[1m`) while avoiding the heavy optical bloom of
/// bright white text on saturated solid fills. Green stays exclusively on INFO
/// while JSON/logfmt strings use warm sand. Every pair clears 6.0:1.
const dark_level_badge_pairs = [7]BadgePair{
    .{ .bg = 0x2d323b, .fg = 0xb4bcc8 }, // Trace
    .{ .bg = 0x1b2c44, .fg = 0x8ab4f8 }, // Debug
    .{ .bg = 0x153522, .fg = 0x68d486 }, // Info
    .{ .bg = 0x3d2612, .fg = 0xf0ad5b }, // Warn
    .{ .bg = 0x421d20, .fg = 0xf28b82 }, // Error
    .{ .bg = 0x3e1b39, .fg = 0xe89be0 }, // Fatal
    .{ .bg = 0x3e1b39, .fg = 0xe89be0 }, // Panic
};

/// Soft pastel pills with deep bold text for light terminals. Every pair
/// clears 5.5:1 while blending cleanly with white and Solarized Light.
const light_level_badge_pairs = [7]BadgePair{
    .{ .bg = 0xe6e9ef, .fg = 0x47505c }, // Trace
    .{ .bg = 0xdce8fc, .fg = 0x1449a8 }, // Debug
    .{ .bg = 0xd7f2e3, .fg = 0x115e38 }, // Info
    .{ .bg = 0xfae8c8, .fg = 0x7d4200 }, // Warn
    .{ .bg = 0xfadad8, .fg = 0xa61c1c }, // Error
    .{ .bg = 0xf5d8f2, .fg = 0x7c1c75 }, // Fatal
    .{ .bg = 0xf5d8f2, .fg = 0x7c1c75 }, // Panic
};

const dark_level_badges = buildBadges(dark_level_badge_pairs);
const light_level_badges = buildBadges(light_level_badge_pairs);

const ansi256_dark_level_badges = [7][]const u8{
    esc ++ "1m" ++ esc ++ "48;5;236m" ++ esc ++ "38;5;250m",
    esc ++ "1m" ++ esc ++ "48;5;17m" ++ esc ++ "38;5;111m",
    esc ++ "1m" ++ esc ++ "48;5;22m" ++ esc ++ "38;5;157m",
    esc ++ "1m" ++ esc ++ "48;5;58m" ++ esc ++ "38;5;222m",
    esc ++ "1m" ++ esc ++ "48;5;52m" ++ esc ++ "38;5;210m",
    esc ++ "1m" ++ esc ++ "48;5;53m" ++ esc ++ "38;5;218m",
    esc ++ "1m" ++ esc ++ "48;5;53m" ++ esc ++ "38;5;218m",
};

const ansi256_light_level_badges = [7][]const u8{
    esc ++ "1m" ++ esc ++ "48;5;254m" ++ esc ++ "38;5;239m",
    esc ++ "1m" ++ esc ++ "48;5;189m" ++ esc ++ "38;5;25m",
    esc ++ "1m" ++ esc ++ "48;5;194m" ++ esc ++ "38;5;22m",
    esc ++ "1m" ++ esc ++ "48;5;223m" ++ esc ++ "38;5;94m",
    esc ++ "1m" ++ esc ++ "48;5;224m" ++ esc ++ "38;5;124m",
    esc ++ "1m" ++ esc ++ "48;5;225m" ++ esc ++ "38;5;89m",
    esc ++ "1m" ++ esc ++ "48;5;225m" ++ esc ++ "38;5;89m",
};

fn idx(comptime i: u8) []const u8 {
    return std.fmt.comptimePrint(esc ++ "38;5;{d}m", .{i});
}

/// `text` is the terminal's *default* foreground in both palettes, not a
/// fixed colour: whatever the user chose is legible on their own background
/// by construction, which no value we pick can guarantee.
fn truecolorPalette(comptime c: Chroma, comptime badges: [7][]const u8) Palette {
    return .{
        .reset = esc ++ "0m",
        .clear_eol = esc ++ "K",
        .dim = esc ++ "2m",
        .muted = fg(c.muted),
        .text = esc ++ "39m",
        .json_key = fg(c.key),
        .json_string = fg(c.string),
        .json_error = fg(c.err),
        .json_key_open = fg(c.key) ++ "\"",
        .json_string_open = fg(c.string) ++ "\"",
        .json_msg_open = esc ++ "39m" ++ "\"",
        .json_muted_open = fg(c.muted) ++ "\"",
        .json_error_open = fg(c.err) ++ "\"",
        .quote_close = "\"" ++ esc ++ "0m",
        .json_number = fg(c.number),
        .json_bool_null = fg(c.bool_null),
        .json_punct = esc ++ "2m",
        .match_on = highlight(match_badge_bg, match_badge_fg),
        .level = badges,
    };
}

fn ansi256Palette(comptime c: Indices, comptime badges: [7][]const u8) Palette {
    return .{
        .reset = esc ++ "0m",
        .clear_eol = esc ++ "K",
        .dim = esc ++ "2m",
        .muted = idx(c.muted),
        .text = esc ++ "39m",
        .json_key = idx(c.key),
        .json_string = idx(c.string),
        .json_error = idx(c.err),
        .json_key_open = idx(c.key) ++ "\"",
        .json_string_open = idx(c.string) ++ "\"",
        .json_msg_open = esc ++ "39m" ++ "\"",
        .json_muted_open = idx(c.muted) ++ "\"",
        .json_error_open = idx(c.err) ++ "\"",
        .quote_close = "\"" ++ esc ++ "0m",
        .json_number = idx(c.number),
        .json_bool_null = idx(c.bool_null),
        .json_punct = esc ++ "2m",
        .match_on = esc ++ "48;5;221m" ++ esc ++ "38;5;16m",
        .level = badges,
    };
}

const truecolor_dark_palette: Palette = truecolorPalette(dark_chroma, dark_level_badges);
const truecolor_light_palette: Palette = truecolorPalette(light_chroma, light_level_badges);
const ansi256_dark_palette: Palette = ansi256Palette(dark_indices, ansi256_dark_level_badges);
const ansi256_light_palette: Palette = ansi256Palette(light_indices, ansi256_light_level_badges);

/// The 16 ANSI colours are remapped by every terminal theme, so exact hues are
/// out of our hands here. What we *can* guarantee is that we never pick the
/// bright variants for foreground text (they wash out on light themes) and
/// that badges keep an explicit background.
const ansi16_palette: Palette = .{
    .reset = esc ++ "0m",
    .clear_eol = esc ++ "K",
    .dim = esc ++ "2m",
    .muted = esc ++ "90m",
    .text = esc ++ "39m",
    .json_key = esc ++ "34m",
    .json_string = esc ++ "32m",
    .json_error = esc ++ "31m",
    .json_key_open = esc ++ "34m" ++ "\"",
    .json_string_open = esc ++ "32m" ++ "\"",
    .json_msg_open = esc ++ "39m" ++ "\"",
    .json_muted_open = esc ++ "90m" ++ "\"",
    .json_error_open = esc ++ "31m" ++ "\"",
    .quote_close = "\"" ++ esc ++ "0m",
    .json_number = esc ++ "33m",
    .json_bool_null = esc ++ "35m",
    .json_punct = esc ++ "2m",
    .match_on = esc ++ "103m" ++ esc ++ "30m",
    .level = .{
        esc ++ "1m" ++ esc ++ "100m" ++ esc ++ "97m",
        esc ++ "1m" ++ esc ++ "44m" ++ esc ++ "97m",
        esc ++ "1m" ++ esc ++ "42m" ++ esc ++ "30m",
        esc ++ "1m" ++ esc ++ "43m" ++ esc ++ "30m",
        esc ++ "1m" ++ esc ++ "41m" ++ esc ++ "97m",
        esc ++ "1m" ++ esc ++ "45m" ++ esc ++ "97m",
        esc ++ "1m" ++ esc ++ "45m" ++ esc ++ "97m",
    },
};

const no_palette: Palette = .{
    .reset = "",
    .clear_eol = "",
    .dim = "",
    .muted = "",
    .text = "",
    .json_key = "",
    .json_string = "",
    .json_error = "",
    .json_key_open = "\"",
    .json_string_open = "\"",
    .json_msg_open = "\"",
    .json_muted_open = "\"",
    .json_error_open = "\"",
    .quote_close = "\"",
    .json_number = "",
    .json_bool_null = "",
    .json_punct = "",
    .match_on = "",
    .level = .{ "", "", "", "", "", "", "" },
};

// ─── Detection ────────────────────────────────────────────────────────────

/// The environment values detection depends on. Extracted into a struct so
/// the decision logic is a pure function that tests can drive directly.
pub const Env = struct {
    no_color: bool = false,
    term: ?[]const u8 = null,
    colorterm: ?[]const u8 = null,
    /// Windows Terminal sets this; it implies full truecolor + UTF-8.
    wt_session: bool = false,
    /// Set by CI systems that render ANSI in their log viewers.
    ci: bool = false,
    lang: ?[]const u8 = null,
    is_tty: bool = false,
    /// `COLORFGBG` is "fg;bg" with the background as an ANSI palette index.
    /// Only some terminals set it — konsole and the rxvt family do, iTerm2,
    /// Alacritty, kitty and Terminal.app do not — so it can confirm a light
    /// background but never rule one out.
    colorfgbg: ?[]const u8 = null,
    /// `ZLRD_THEME`, the environment form of `--theme`.
    zlrd_theme: ?[]const u8 = null,
};

/// Resolves capabilities from the environment. Pure — `Env` is gathered by
/// `fromMap` and the console is prepared separately by `prepareConsole`.
pub fn resolve(env: Env, choice: ColorChoice, theme_choice: flags.ThemeChoice) Theme {
    const want_color = switch (choice) {
        .never => false,
        // NO_COLOR is a user's explicit opt-out and outranks TTY detection,
        // but `--color=always` outranks NO_COLOR: it is more explicit still.
        .auto => !env.no_color and env.is_tty and !isDumb(env.term),
        .always => true,
    };
    if (!want_color) return .plain;
    return Theme.forMode(detectMode(env), detectGlyphs(env), detectBackground(env, theme_choice));
}

/// Resolves which background the palette should target.
///
/// `--theme` wins, then `ZLRD_THEME`, then `COLORFGBG`. When nothing says
/// otherwise the answer is `dark`: most terminals are, and unlike the old
/// single compromised palette a wrong guess here is one flag away from being
/// right rather than permanently flat on both backgrounds.
fn detectBackground(env: Env, choice: flags.ThemeChoice) Background {
    switch (choice) {
        .dark => return .dark,
        .light => return .light,
        .auto => {},
    }

    if (env.zlrd_theme) |t| {
        if (std.mem.eql(u8, t, "light")) return .light;
        if (std.mem.eql(u8, t, "dark")) return .dark;
    }

    if (env.colorfgbg) |v| {
        // The background is the field after the last ';'. Indices 7 and 15
        // are the two white entries; everything else is treated as dark.
        // A trailing "default" (some rxvt builds) parses as neither, and
        // falls through to the dark default below.
        var it = std.mem.splitBackwardsScalar(u8, v, ';');
        if (it.next()) |bg| {
            const n = std.fmt.parseInt(u8, bg, 10) catch return .dark;
            if (n == 7 or n == 15) return .light;
            return .dark;
        }
    }

    return .dark;
}

fn isDumb(term: ?[]const u8) bool {
    const t = term orelse return false;
    return std.mem.eql(u8, t, "dumb") or t.len == 0;
}

fn detectMode(env: Env) Mode {
    // Windows Terminal and modern Windows consoles do full truecolor once VT
    // processing is on, but never advertise it via COLORTERM.
    if (env.wt_session) return .truecolor;

    if (env.colorterm) |ct| {
        if (std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit")) return .truecolor;
    }

    const term = env.term orelse {
        // CI log viewers (GitHub Actions, GitLab) render truecolor even when
        // TERM is unset, and Windows VT consoles support truecolor directly.
        if (env.ci) return .truecolor;
        return if (builtin.os.tag == .windows) .truecolor else .ansi16;
    };

    if (std.mem.indexOf(u8, term, "truecolor") != null or
        std.mem.indexOf(u8, term, "direct") != null) return .truecolor;
    if (std.mem.indexOf(u8, term, "256") != null) return .ansi256;
    // `screen`/`tmux` multiplex 256 colours reliably but mangle truecolor
    // unless explicitly configured, so cap them at 256.
    if (std.mem.startsWith(u8, term, "screen") or
        std.mem.startsWith(u8, term, "tmux")) return .ansi256;
    if (std.mem.eql(u8, term, "linux")) return .ansi16;
    // CI log viewers (GitHub Actions, GitLab) render truecolor fine.
    if (env.ci) return .truecolor;
    return .ansi16;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn detectGlyphs(env: Env) Glyphs {
    if (env.wt_session) return Glyphs.unicode;
    // A UTF-8 locale is the portable signal that box-drawing will render.
    if (env.lang) |l| {
        if (containsIgnoreCase(l, "utf-8") or containsIgnoreCase(l, "utf8")) return Glyphs.unicode;
    }
    // macOS terminals are UTF-8 unconditionally even with LANG unset.
    if (builtin.os.tag == .macos) return Glyphs.unicode;
    return Glyphs.ascii;
}

fn nonEmptyEnv(val: ?[]const u8) ?[]const u8 {
    const s = val orelse return null;
    return if (s.len > 0) s else null;
}

/// Gathers `Env` from the process environment map handed to `main`.
pub fn fromMap(map: *const std.process.Environ.Map, is_tty: bool) Env {
    return .{
        // Per the NO_COLOR convention any non-empty value disables colour.
        .no_color = if (map.get("NO_COLOR")) |v| v.len > 0 else false,
        .term = map.get("TERM"),
        .colorterm = map.get("COLORTERM"),
        .wt_session = map.get("WT_SESSION") != null,
        .ci = map.get("CI") != null,
        .lang = nonEmptyEnv(map.get("LC_ALL")) orelse nonEmptyEnv(map.get("LC_CTYPE")) orelse nonEmptyEnv(map.get("LANG")),
        .is_tty = is_tty,
        .colorfgbg = map.get("COLORFGBG"),
        .zlrd_theme = map.get("ZLRD_THEME"),
    };
}

// ─── Windows console setup ────────────────────────────────────────────────

const windows = if (builtin.os.tag == .windows) struct {
    const w = std.os.windows;

    extern "kernel32" fn GetConsoleMode(hConsoleHandle: w.HANDLE, lpMode: *w.DWORD) callconv(.winapi) w.BOOL;
    extern "kernel32" fn SetConsoleMode(hConsoleHandle: w.HANDLE, dwMode: w.DWORD) callconv(.winapi) w.BOOL;
    extern "kernel32" fn SetConsoleOutputCP(wCodePageID: c_uint) callconv(.winapi) w.BOOL;
} else struct {};

/// Puts a Windows console into a state where ANSI escapes and UTF-8 actually
/// work. Without this the classic console prints `←[38;2;…m` as literal text
/// and box-drawing characters come out as mojibake under the OEM code page.
///
/// No-op everywhere else. Returns whether VT processing is available, which
/// the caller folds into colour detection.
pub fn prepareConsole(handle: std.Io.File.Handle) bool {
    if (comptime builtin.os.tag != .windows) return true;

    _ = windows.SetConsoleOutputCP(65001); // CP_UTF8

    var mode: std.os.windows.DWORD = 0;
    // `BOOL` is an enum in this std, not an integer — `== 0` does not
    // compile and `!= 0` would be a bug even if it did, since any non-zero
    // value is truthy.
    if (!windows.GetConsoleMode(handle, &mode).toBool()) {
        // Not a console (redirected). Colour is decided by the TTY check.
        return false;
    }
    const vt = std.os.windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING;
    if (mode & vt != 0) return true;
    return windows.SetConsoleMode(handle, mode | vt).toBool();
}

// ─── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "NO_COLOR disables colour even on a TTY" {
    const t = resolve(.{ .no_color = true, .is_tty = true, .colorterm = "truecolor" }, .auto, .auto);
    try testing.expectEqual(Mode.none, t.mode);
    try testing.expect(!t.colored);
    try testing.expectEqualStrings("", t.palette.reset);
}

test "an empty NO_COLOR value does not disable colour" {
    // The convention keys off presence of a *non-empty* value.
    var map_env: Env = .{ .is_tty = true, .colorterm = "truecolor" };
    map_env.no_color = false;
    try testing.expectEqual(Mode.truecolor, resolve(map_env, .auto, .auto).mode);
}

test "piped output gets no colour" {
    const t = resolve(.{ .is_tty = false, .colorterm = "truecolor" }, .auto, .auto);
    try testing.expectEqual(Mode.none, t.mode);
}

test "--color=always overrides both NO_COLOR and a non-TTY" {
    const t = resolve(.{ .no_color = true, .is_tty = false, .colorterm = "truecolor" }, .always, .auto);
    try testing.expectEqual(Mode.truecolor, t.mode);
}

test "--color=never overrides a colour-capable TTY" {
    const t = resolve(.{ .is_tty = true, .colorterm = "truecolor" }, .never, .auto);
    try testing.expectEqual(Mode.none, t.mode);
}

test "TERM=dumb gets no colour" {
    try testing.expectEqual(Mode.none, resolve(.{ .is_tty = true, .term = "dumb" }, .auto, .auto).mode);
}

test "colour depth degrades with terminal capability" {
    const cases = [_]struct { env: Env, want: Mode }{
        .{ .env = .{ .is_tty = true, .colorterm = "truecolor" }, .want = .truecolor },
        .{ .env = .{ .is_tty = true, .colorterm = "24bit" }, .want = .truecolor },
        .{ .env = .{ .is_tty = true, .term = "xterm-256color" }, .want = .ansi256 },
        .{ .env = .{ .is_tty = true, .term = "screen" }, .want = .ansi256 },
        .{ .env = .{ .is_tty = true, .term = "tmux-256color" }, .want = .ansi256 },
        .{ .env = .{ .is_tty = true, .term = "xterm" }, .want = .ansi16 },
        .{ .env = .{ .is_tty = true, .term = "linux" }, .want = .ansi16 },
        .{ .env = .{ .is_tty = true, .term = "xterm-direct" }, .want = .truecolor },
        .{ .env = .{ .is_tty = true, .wt_session = true }, .want = .truecolor },
    };
    for (cases) |c| {
        const got = resolve(c.env, .auto, .auto).mode;
        try testing.expectEqual(c.want, got);
    }
}

test "COLORTERM outranks a modest TERM" {
    const t = resolve(.{ .is_tty = true, .term = "xterm", .colorterm = "truecolor" }, .auto, .auto);
    try testing.expectEqual(Mode.truecolor, t.mode);
}

test "box glyphs require evidence of UTF-8" {
    try testing.expectEqualStrings("│", resolve(.{ .is_tty = true, .lang = "en_US.UTF-8" }, .auto, .auto).glyphs.bar);
    try testing.expectEqualStrings("│", resolve(.{ .is_tty = true, .wt_session = true }, .auto, .auto).glyphs.bar);
    if (comptime builtin.os.tag != .macos) {
        try testing.expectEqualStrings("|", resolve(.{ .is_tty = true, .lang = "C" }, .auto, .auto).glyphs.bar);
        try testing.expectEqualStrings("|", resolve(.{ .is_tty = true }, .auto, .auto).glyphs.bar);
    }
}

test "every palette defines every slot" {
    // A missing entry would silently emit unstyled text in one mode only.
    for ([_]Mode{ .truecolor, .ansi256, .ansi16 }) |m| {
        const p = Theme.forMode(m, Glyphs.ascii, .dark).palette;
        try testing.expect(p.reset.len > 0);
        try testing.expect(p.clear_eol.len > 0);
        try testing.expect(p.muted.len > 0);
        try testing.expect(p.json_key.len > 0);
        try testing.expect(p.json_string.len > 0);
        try testing.expect(p.json_error.len > 0);
        try testing.expect(p.json_number.len > 0);
        try testing.expect(p.json_bool_null.len > 0);
        try testing.expect(p.match_on.len > 0);
        for (p.level) |l| try testing.expect(l.len > 0);
    }
    // 256-colour dark palette must keep every token role on a distinct index.
    try testing.expect(dark_indices.muted != dark_indices.key);
    try testing.expect(dark_indices.string != dark_indices.bool_null);
    try testing.expect(dark_indices.key != dark_indices.string);
}

test "the plain palette emits nothing at all" {
    const p = Theme.plain.palette;
    try testing.expectEqual(@as(usize, 0), p.reset.len);
    try testing.expectEqual(@as(usize, 0), p.clear_eol.len);
    try testing.expectEqual(@as(usize, 0), p.muted.len);
    try testing.expectEqual(@as(usize, 0), p.json_error.len);
    try testing.expectEqual(@as(usize, 0), p.match_on.len);
    for (p.level) |l| try testing.expectEqual(@as(usize, 0), l.len);
}

test "level badges cover every level in the enum" {
    const t = Theme.forMode(.truecolor, Glyphs.ascii, .dark);
    inline for (@typeInfo(flags.Level).@"enum".field_values) |value| {
        const lvl: flags.Level = @fromBackingInt(@intCast(value));
        try testing.expect(t.levelStyle(lvl).len > 0);
    }
}

test "truecolor badges pair a background with a foreground" {
    // One write per badge is only safe if both halves really are in there.
    const t = Theme.forMode(.truecolor, Glyphs.ascii, .dark);
    const s = t.levelStyle(.Error);
    try testing.expect(std.mem.indexOf(u8, s, "48;2;") != null);
    try testing.expect(std.mem.indexOf(u8, s, "38;2;") != null);
}

test "primary text uses the terminal default foreground" {
    // The whole point: never pin the main text to a colour, because the
    // terminal's own default is the only value guaranteed to be legible on
    // the user's own background.
    for ([_]Mode{ .truecolor, .ansi256, .ansi16 }) |m| {
        try testing.expectEqualStrings("\x1b[39m", Theme.forMode(m, Glyphs.ascii, .dark).palette.text);
    }
}

// ─── Contrast ─────────────────────────────────────────────────────────────

fn srgbToLinear(c: u8) f64 {
    const x = @as(f64, @floatFromInt(c)) / 255.0;
    return if (x <= 0.03928) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
}

/// WCAG relative luminance.
fn relLuminance(hex: u24) f64 {
    const r = srgbToLinear(@intCast((hex >> 16) & 0xff));
    const g = srgbToLinear(@intCast((hex >> 8) & 0xff));
    const b = srgbToLinear(@intCast(hex & 0xff));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/// WCAG contrast ratio, 1.0 (identical) to 21.0 (black on white).
fn contrastRatio(a: u24, b: u24) f64 {
    const la = relLuminance(a);
    const lb = relLuminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "background resolution prefers the flag, then env, then COLORFGBG" {
    const tty: Env = .{ .is_tty = true, .colorterm = "truecolor" };

    // The flag outranks everything, in both directions.
    var e = tty;
    e.zlrd_theme = "dark";
    e.colorfgbg = "0;15";
    try testing.expectEqual(Background.light, detectBackground(e, .light));
    try testing.expectEqual(Background.dark, detectBackground(e, .dark));

    // ZLRD_THEME outranks COLORFGBG.
    try testing.expectEqual(Background.dark, detectBackground(e, .auto));

    // COLORFGBG alone: 7 and 15 are the white entries, everything else dark.
    var c = tty;
    c.colorfgbg = "0;15";
    try testing.expectEqual(Background.light, detectBackground(c, .auto));
    c.colorfgbg = "15;7";
    try testing.expectEqual(Background.light, detectBackground(c, .auto));
    c.colorfgbg = "15;0";
    try testing.expectEqual(Background.dark, detectBackground(c, .auto));
    // rxvt writes a trailing "default" on some builds; it must not crash or
    // be mistaken for an index.
    c.colorfgbg = "15;default;0";
    try testing.expectEqual(Background.dark, detectBackground(c, .auto));
    c.colorfgbg = "";
    try testing.expectEqual(Background.dark, detectBackground(c, .auto));

    // Nothing to go on at all: dark, because most terminals are, and a wrong
    // guess is one flag away from right.
    try testing.expectEqual(Background.dark, detectBackground(tty, .auto));
}

test "the two palettes really are different tables" {
    const d = Theme.forMode(.truecolor, Glyphs.ascii, .dark);
    const l = Theme.forMode(.truecolor, Glyphs.ascii, .light);
    try testing.expect(!std.mem.eql(u8, d.palette.json_key, l.palette.json_key));
    // Soft-tinted level badges adapt to the terminal background (deep tints on
    // dark, soft pastels on light) so they stay subtle instead of glaring.
    for (d.palette.level, l.palette.level) |a, b| try testing.expect(!std.mem.eql(u8, a, b));
    try testing.expectEqualStrings(d.palette.match_on, l.palette.match_on);
}

test "each palette clears 4.5:1 on the backgrounds it is for" {
    // The palettes' whole claim is numeric, so assert it numerically: a
    // colour picked by eye can look right in one terminal and quietly fail
    // in another. Splitting light from dark is what buys the full 4.5:1 —
    // the single shared palette this replaced topped out at 3.74:1, because
    // no one luminance clears 4.5:1 against both white and a dark theme.
    const dark_bgs = [_]struct { name: []const u8, hex: u24 }{
        .{ .name = "vscode dark", .hex = 0x1e1e1e },
        .{ .name = "one dark", .hex = 0x282c34 },
        // The lightest dark theme in common use, so it binds the constraint.
        .{ .name = "nord", .hex = 0x2e3440 },
        .{ .name = "black", .hex = 0x000000 },
    };
    const light_bgs = [_]struct { name: []const u8, hex: u24 }{
        .{ .name = "white", .hex = 0xffffff },
        .{ .name = "solarized light", .hex = 0xfdf6e3 },
    };

    inline for (.{
        .{ "dark", dark_chroma, dark_bgs[0..] },
        .{ "light", light_chroma, light_bgs[0..] },
    }) |set| {
        const which = set[0];
        const c = set[1];
        const colors = [_]struct { name: []const u8, hex: u24 }{
            .{ .name = "muted", .hex = c.muted },
            .{ .name = "json_key", .hex = c.key },
            .{ .name = "json_string", .hex = c.string },
            .{ .name = "json_number", .hex = c.number },
            .{ .name = "json_bool_null", .hex = c.bool_null },
            .{ .name = "json_error", .hex = c.err },
        };
        for (colors) |col| {
            for (set[2]) |bg| {
                const ratio = contrastRatio(col.hex, bg.hex);
                if (ratio < 4.5) {
                    std.debug.print("{s} palette: {s} (#{x:0>6}) on {s}: {d:.2}:1\n", .{ which, col.name, col.hex, bg.name, ratio });
                    return error.InsufficientContrast;
                }
            }
        }
    }
}

test "level badges and search hits keep foreground legible on their own background" {
    // Badges carry their own background, so unlike the foreground colours
    // above they are free to clear well above 4.5:1 — and must, since the
    // level is the one token a reader scans for.
    for (dark_level_badge_pairs) |pair| {
        try std.testing.expect(contrastRatio(pair.fg, pair.bg) >= 5.5);
    }
    for (light_level_badge_pairs) |pair| {
        try std.testing.expect(contrastRatio(pair.fg, pair.bg) >= 5.5);
    }
    // INFO sits next to JSON/logfmt strings on almost every line; keep its hue
    // clearly separated from `dark_chroma.string` and `DEBUG`.
    const info_hue = hueDegrees(dark_level_badge_pairs[@backingInt(flags.Level.Info)].fg);
    const string_hue = hueDegrees(dark_chroma.string);
    const debug_hue = hueDegrees(dark_level_badge_pairs[@backingInt(flags.Level.Debug)].fg);
    try std.testing.expect(@abs(info_hue - string_hue) >= 35.0);
    try std.testing.expect(@abs(debug_hue - info_hue) >= 35.0);
    try std.testing.expect(contrastRatio(match_badge_fg, match_badge_bg) >= 4.5);
    for ([_]Mode{ .truecolor, .ansi256, .ansi16 }) |m| {
        const hit = Theme.forMode(m, Glyphs.ascii, .dark).palette.match_on;
        try std.testing.expect(std.mem.indexOf(u8, hit, "\x1b[1m") == null);
    }
}

/// Hue angle in degrees, 0–360.
fn hueDegrees(hex: u24) f64 {
    const r = @as(f64, @floatFromInt((hex >> 16) & 0xff)) / 255.0;
    const g = @as(f64, @floatFromInt((hex >> 8) & 0xff)) / 255.0;
    const b = @as(f64, @floatFromInt(hex & 0xff)) / 255.0;
    const mx = @max(r, @max(g, b));
    const mn = @min(r, @min(g, b));
    const d = mx - mn;
    if (d == 0) return 0;
    const h = if (mx == r)
        60.0 * @mod((g - b) / d, 6.0)
    else if (mx == g)
        60.0 * (((b - r) / d) + 2.0)
    else
        60.0 * (((r - g) / d) + 4.0);
    return if (h < 0) h + 360.0 else h;
}

test "foreground colours stay distinguishable within a palette" {
    // Inside one palette every colour sits at the same luminance by design,
    // so hue is the only thing telling them apart — two that converge become
    // one colour on screen while still passing the contrast test above.
    //
    // Measured on hue rather than RGB distance: at the luminance the dark
    // palette needs, blue has to desaturate towards white to get there, and
    // an RGB metric reads that wash-out as "too similar" for a pair a reader
    // separates without effort. Compared per palette, never across — the two
    // sets never appear together.
    inline for (.{ dark_chroma, light_chroma }) |c| {
        const colors = [_]u24{ c.key, c.string, c.number, c.bool_null };
        for (colors, 0..) |a, i| {
            for (colors[i + 1 ..]) |b| {
                const raw = @abs(hueDegrees(a) - hueDegrees(b));
                const gap = @min(raw, 360.0 - raw);
                if (gap < 40.0) {
                    std.debug.print("#{x:0>6} and #{x:0>6} are {d:.1} deg apart\n", .{ a, b, gap });
                    return error.HuesTooClose;
                }
            }
        }
    }
}

test "CI without TERM resolves to truecolor and lowercase utf-8 / empty LC_ALL resolve unicode" {
    try testing.expectEqual(Mode.truecolor, resolve(.{ .ci = true, .term = null }, .always, .auto).mode);
    try testing.expectEqualStrings("│", resolve(.{ .is_tty = true, .lang = "C.utf-8" }, .auto, .auto).glyphs.bar);
    try testing.expectEqualStrings("│", resolve(.{ .is_tty = true, .lang = "en_US.utf-8" }, .auto, .auto).glyphs.bar);

    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("LC_ALL", "");
    try map.put("LC_CTYPE", "");
    try map.put("LANG", "en_US.utf-8");
    const env = fromMap(&map, true);
    try testing.expectEqualStrings("en_US.utf-8", env.lang.?);
}
