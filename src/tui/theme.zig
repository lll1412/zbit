//! tui/theme.zig — Theme tokens, layout telemetry constants, terminal text sanitation, and UTF-8 width/wrapping helpers.

const std = @import("std");
const vaxis = @import("vaxis");

/// Static workbench copy. text returns immutable_shared literals, print
/// returns an owned_transfer string in the caller's existing frame arena.
pub const Language = enum {
    zh,
    en,

    pub inline fn text(self: Language, comptime en: []const u8, comptime zh: []const u8) []const u8 {
        return if (self == .en) en else zh;
    }

    pub fn print(self: Language, alloc: std.mem.Allocator, comptime en: []const u8, comptime zh: []const u8, args: anytype) ![]u8 {
        return if (self == .en) alloc.print(en, args) else alloc.print(zh, args);
    }
};

pub const ThemeMode = enum {
    /// Follows the terminal: light/dark Cyber palette picked from the OSC 11 reply, canvas left to the terminal default bg.
    system,
    dark,
    light,
    tokyonight,
    catppuccin,
    gruvbox,
    nord,
    no_color,

    /// Display labels are immutable_shared. Keys and command arguments stay canonical.
    pub fn label(self: ThemeMode, lang: Language) []const u8 {
        return switch (self) {
            .system => lang.text("System", "终端默认"),
            .dark => lang.text("Dark", "深色"),
            .light => lang.text("Light", "浅色"),
            .tokyonight => "Tokyo Night",
            .catppuccin => "Catppuccin",
            .gruvbox => "Gruvbox",
            .nord => "Nord",
            .no_color => lang.text("No color", "无色"),
        };
    }

    /// Parses one of the 7 user-selectable theme names (`no_color` is controlled via NO_COLOR).
    pub fn fromStr(s: []const u8) ?ThemeMode {
        if (std.mem.eql(u8, s, "system")) return .system;
        if (std.mem.eql(u8, s, "dark")) return .dark;
        if (std.mem.eql(u8, s, "light")) return .light;
        if (std.mem.eql(u8, s, "tokyonight")) return .tokyonight;
        if (std.mem.eql(u8, s, "catppuccin")) return .catppuccin;
        if (std.mem.eql(u8, s, "gruvbox")) return .gruvbox;
        if (std.mem.eql(u8, s, "nord")) return .nord;
        return null;
    }
};

pub const TurnFoldMode = enum {
    auto,
    all,
    off,

    pub fn next(self: TurnFoldMode) TurnFoldMode {
        return switch (self) {
            .auto => .all,
            .all => .off,
            .off => .auto,
        };
    }

    pub fn fromStr(s: []const u8) ?TurnFoldMode {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "all")) return .all;
        if (std.mem.eql(u8, s, "off")) return .off;
        return null;
    }
};

pub const ViewMode = enum {
    compact,
    normal,
    verbose,

    pub fn next(self: ViewMode) ViewMode {
        return switch (self) {
            .compact => .normal,
            .normal => .verbose,
            .verbose => .compact,
        };
    }

    pub fn fromStr(s: []const u8) ?ViewMode {
        if (std.mem.eql(u8, s, "compact")) return .compact;
        if (std.mem.eql(u8, s, "normal")) return .normal;
        if (std.mem.eql(u8, s, "verbose")) return .verbose;
        return null;
    }
};

pub const TimelinePlacement = enum(u8) {
    separate,
    grouped,
    hidden,

    pub fn toStr(self: TimelinePlacement) []const u8 {
        return switch (self) {
            .separate => "separate",
            .grouped => "grouped",
            .hidden => "hidden",
        };
    }

    pub fn fromStr(s: []const u8) ?TimelinePlacement {
        if (std.mem.eql(u8, s, "separate")) return .separate;
        if (std.mem.eql(u8, s, "grouped")) return .grouped;
        if (std.mem.eql(u8, s, "hidden")) return .hidden;
        return null;
    }
};

pub const TimelineExpansion = enum(u8) {
    collapsed,
    expanded,

    pub fn toStr(self: TimelineExpansion) []const u8 {
        return switch (self) {
            .collapsed => "collapsed",
            .expanded => "expanded",
        };
    }

    pub fn fromStr(s: []const u8) ?TimelineExpansion {
        if (std.mem.eql(u8, s, "collapsed")) return .collapsed;
        if (std.mem.eql(u8, s, "expanded")) return .expanded;
        return null;
    }
};

pub const TimelineCategory = enum(u8) {
    shell,
    edit,
    thinking,
    tools,

    pub fn label(self: TimelineCategory) []const u8 {
        return switch (self) {
            .shell => "Shell",
            .edit => "Edit",
            .thinking => "Thinking",
            .tools => "Other tools",
        };
    }
};

pub const TimelineCategorySetting = struct {
    placement: TimelinePlacement = .grouped,
    details: TimelineExpansion = .collapsed,
    last_visible: TimelinePlacement = .grouped,

    pub fn eqlForCat(a: TimelineCategorySetting, b: TimelineCategorySetting, cat: TimelineCategory) bool {
        if (a.placement != b.placement) return false;
        if (a.placement == .hidden or cat == .tools) return true;
        return a.details == b.details;
    }
};

pub const TimelinePreset = enum(u8) {
    text_only = 0,
    quiet = 1,
    compact = 2,
    detailed = 3,
    everything = 4,

    pub const all = [_]TimelinePreset{ .text_only, .quiet, .compact, .detailed, .everything };

    pub fn step(self: TimelinePreset, backwards: bool, wrap: bool) TimelinePreset {
        const i: usize = @backingInt(self);
        if (backwards) return if (i > 0) all[i - 1] else if (wrap) all[all.len - 1] else self;
        return if (i + 1 < all.len) all[i + 1] else if (wrap) all[0] else self;
    }

    pub fn toStr(self: TimelinePreset) []const u8 {
        return switch (self) {
            .text_only => "text-only",
            .quiet => "quiet",
            .compact => "compact",
            .detailed => "detailed",
            .everything => "everything",
        };
    }

    pub fn fromStr(s: []const u8) ?TimelinePreset {
        if (std.mem.eql(u8, s, "text-only") or std.mem.eql(u8, s, "text_only")) return .text_only;
        if (std.mem.eql(u8, s, "quiet")) return .quiet;
        if (std.mem.eql(u8, s, "compact")) return .compact;
        if (std.mem.eql(u8, s, "detailed") or std.mem.eql(u8, s, "normal")) return .detailed;
        if (std.mem.eql(u8, s, "everything") or std.mem.eql(u8, s, "verbose")) return .everything;
        return null;
    }

    pub fn summaryDesc(self: TimelinePreset) []const u8 {
        return switch (self) {
            .text_only => "Show messages only; hide shell, edits, thinking & tools.",
            .quiet => "Group file edits only; hide shell, thinking & other tools.",
            .compact => "Group activities and collapse details. Messages always shown.",
            .detailed => "Show shell & edits separately; group thinking & tools.",
            .everything => "Show all shell, edits, thinking & tools expanded separately.",
        };
    }
};

pub const TimelineWidth = enum(u8) {
    focused = 0,
    comfortable = 1,
    wide = 2,

    pub fn toStr(self: TimelineWidth) []const u8 {
        return switch (self) {
            .focused => "focused",
            .comfortable => "comfortable",
            .wide => "wide",
        };
    }

    pub fn fromStr(s: []const u8) ?TimelineWidth {
        if (std.mem.eql(u8, s, "focused")) return .focused;
        if (std.mem.eql(u8, s, "comfortable")) return .comfortable;
        if (std.mem.eql(u8, s, "wide")) return .wide;
        return null;
    }

    pub fn next(self: TimelineWidth) TimelineWidth {
        return switch (self) {
            .focused => .comfortable,
            .comfortable => .wide,
            .wide => .focused,
        };
    }

    pub fn prev(self: TimelineWidth) TimelineWidth {
        return switch (self) {
            .focused => .wide,
            .comfortable => .focused,
            .wide => .comfortable,
        };
    }
};

pub const TimelineDetail = struct {
    shell: TimelineCategorySetting = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
    edit: TimelineCategorySetting = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
    thinking: TimelineCategorySetting = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
    tools: TimelineCategorySetting = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },

    pub fn fromPreset(p: TimelinePreset) TimelineDetail {
        return switch (p) {
            .text_only => .{
                .shell = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
                .edit = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
                .thinking = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
                .tools = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
            },
            .quiet => .{
                .shell = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
                .edit = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
                .thinking = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
                .tools = .{ .placement = .hidden, .details = .collapsed, .last_visible = .grouped },
            },
            .compact => .{},
            .detailed => .{
                .shell = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
                .edit = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
                .thinking = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
                .tools = .{ .placement = .grouped, .details = .collapsed, .last_visible = .grouped },
            },
            .everything => .{
                .shell = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
                .edit = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
                .thinking = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
                .tools = .{ .placement = .separate, .details = .expanded, .last_visible = .separate },
            },
        };
    }

    pub fn fromViewMode(vm: ViewMode) TimelineDetail {
        return switch (vm) {
            .compact => fromPreset(.compact),
            .normal => fromPreset(.detailed),
            .verbose => fromPreset(.everything),
        };
    }

    pub fn matchedPreset(self: TimelineDetail) ?TimelinePreset {
        for (TimelinePreset.all) |p| {
            const exp = fromPreset(p);
            if (self.shell.eqlForCat(exp.shell, .shell) and
                self.edit.eqlForCat(exp.edit, .edit) and
                self.thinking.eqlForCat(exp.thinking, .thinking) and
                self.tools.eqlForCat(exp.tools, .tools))
            {
                return p;
            }
        }
        return null;
    }

    pub fn category(self: TimelineDetail, cat: TimelineCategory) TimelineCategorySetting {
        return switch (cat) {
            .shell => self.shell,
            .edit => self.edit,
            .thinking => self.thinking,
            .tools => self.tools,
        };
    }

    pub fn categoryPtr(self: *TimelineDetail, cat: TimelineCategory) *TimelineCategorySetting {
        return switch (cat) {
            .shell => &self.shell,
            .edit => &self.edit,
            .thinking => &self.thinking,
            .tools => &self.tools,
        };
    }

    pub fn hasDetailsToggle(cat: TimelineCategory) bool {
        return cat != .tools;
    }
};

pub const TimelinePrefs = struct {
    detail: TimelineDetail = TimelineDetail.fromPreset(.compact),
    width: TimelineWidth = .comfortable,
    fold_long_messages: bool = false,
    changed_files: bool = false,
    wrap_code: bool = true,
    scroll_on_submit: bool = true,
};

/// Use the closest xterm cube or grey ramp entry. The first 16 slots
/// are user-defined, so using them for a theme can change its contrast.
pub fn indexedColor(color: vaxis.Color) vaxis.Color {
    const rgb = switch (color) {
        .rgb => |v| v,
        else => return color,
    };
    const sum = @as(u16, rgb[0]) + rgb[1] + rgb[2];
    const grey: u8 = @intCast(@min(23, (sum -| 9) / 30));
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    var cube: u8 = 0;
    var cube_error: i32 = 0;
    var grey_error: i32 = 0;
    for (rgb) |v| {
        const step = if (v < 48) 0 else @max(1, (v - 35) / 40);
        cube = cube * 6 + step;
        const dc = @as(i32, v) - levels[step];
        const dg = @as(i32, v) - (8 + 10 * grey);
        cube_error += dc * dc;
        grey_error += dg * dg;
    }
    return .{ .index = if (grey_error < cube_error) 232 + grey else 16 + cube };
}

test "indexed colors retain terminal defaults, grey ramps and cube endpoints" {
    try std.testing.expect(indexedColor(.default) == .default);
    try std.testing.expectEqual(@as(u8, 3), indexedColor(.{ .index = 3 }).index);
    for ([_]u24{ 0x000000, 0xffffff, 0x141312, 0x22201e, 0x5f87af, 0xff0000 }, [_]u8{ 16, 231, 233, 234, 67, 196 }) |rgb, expected| {
        try std.testing.expectEqual(expected, indexedColor(.rgbFromUint(rgb)).index);
    }
}

pub const ThemeTokens = struct {
    mode: ThemeMode,
    bg_shadow: vaxis.Color,
    bg_canvas: vaxis.Color,
    bg_surface: vaxis.Color,
    bg_card: vaxis.Color,
    bg_input: vaxis.Color,
    bg_card_header: vaxis.Color,
    fg_primary: vaxis.Color,
    fg_secondary: vaxis.Color,
    fg_muted: vaxis.Color,
    fg_subtle_text: vaxis.Color,
    accent: vaxis.Color,
    accent_alt: vaxis.Color,
    code_keyword: vaxis.Color,
    code_string: vaxis.Color,
    code_number: vaxis.Color,
    code_comment: vaxis.Color,
    link: vaxis.Color,
    ok: vaxis.Color,
    warn: vaxis.Color,
    err: vaxis.Color,
    border: vaxis.Color,
    border_focus: vaxis.Color,
    selection_bg: vaxis.Color,
    bg_ok_soft: vaxis.Color,
    bg_warn_soft: vaxis.Color,
    bg_err_soft: vaxis.Color,
    bg_accent_soft: vaxis.Color,
    bg_diff_add: vaxis.Color,
    bg_diff_del: vaxis.Color,
    bg_diff_add_word: vaxis.Color,
    bg_diff_del_word: vaxis.Color,
    effort_off: vaxis.Color,
    effort_low: vaxis.Color,
    effort_med: vaxis.Color,
    effort_high: vaxis.Color,
    effort_xhigh: vaxis.Color,

    workbench: bool = false,
    bg_overlay: vaxis.Color = .default,
    bg_backdrop: vaxis.Color = .default,

    /// Restore the palette's card color only inside a popup or modal.
    pub fn forOverlay(self: ThemeTokens) ThemeTokens {
        if (!self.workbench) return self;
        var t = self;
        t.bg_canvas = t.bg_overlay;
        t.bg_surface = t.bg_overlay;
        t.bg_card = t.bg_overlay;
        t.bg_card_header = t.bg_overlay;
        // The workbench uses ink for diff rows. Inherit the card, even
        // when the system theme leaves the underlying canvas transparent.
        t.bg_diff_add = t.bg_overlay;
        t.bg_diff_del = t.bg_overlay;
        return t;
    }

    /// The composer and replies share the canvas. Sent prompts, selection
    /// and changed words retain their own backgrounds.
    pub fn forWorkbench(self: ThemeTokens) ThemeTokens {
        var t = self;
        t.workbench = true;
        t.bg_overlay = self.bg_card;
        // System has a transparent canvas. Its shadow is already derived from OSC 11.
        t.bg_backdrop = if (self.mode == .system) self.bg_shadow else mixRgbColor(self.bg_canvas, self.bg_shadow, if (self.mode == .light) 3 else 4, 5);
        t.bg_surface = t.bg_canvas;
        t.bg_card = t.bg_canvas;
        t.bg_card_header = t.bg_canvas;
        t.bg_shadow = t.bg_canvas;
        t.bg_diff_add = t.bg_canvas;
        t.bg_diff_del = t.bg_canvas;
        switch (t.mode) {
            .dark => {
                t.fg_secondary = vaxis.Color.rgbFromUint(0xC5BFB5);
                t.fg_muted = vaxis.Color.rgbFromUint(0xA49D93);
                t.bg_input = vaxis.Color.rgbFromUint(0x262421);
                t.border = vaxis.Color.rgbFromUint(0x49443E);
                t.accent = vaxis.Color.rgbFromUint(0xF0A371);
                t.link = vaxis.Color.rgbFromUint(0x91B8CF);
                t.code_keyword = vaxis.Color.rgbFromUint(0xB9A5D0);
                t.code_number = t.fg_secondary;
            },
            .light => {
                t.accent = vaxis.Color.rgbFromUint(0x9A4414);
                t.link = vaxis.Color.rgbFromUint(0x315F87);
                t.code_number = t.fg_secondary;
            },
            else => {},
        }
        // Status labels and actions also appear on the selected row. Keep the
        // palette hue, adjusting only colors that are hard to read there.
        if (t.bg_canvas == .rgb) {
            const surfaces = [_][3]u8{ t.bg_canvas.rgb, t.bg_input.rgb, t.selection_bg.rgb, t.bg_overlay.rgb };
            inline for (.{ "fg_secondary", "fg_muted", "fg_subtle_text", "accent", "accent_alt", "link", "ok", "warn", "err", "code_keyword", "code_string", "code_number", "code_comment" }) |key| {
                @field(t, key) = clampColor(@field(t, key), &surfaces);
            }
            t.border_focus = t.accent;
            t.effort_high = clampColor(t.effort_high, surfaces[0..1]);
            t.effort_xhigh = clampColor(t.effort_xhigh, surfaces[0..1]);
        }
        return t;
    }

    /// High-contrast monochrome style for active tabs (ivory pill on dark, obsidian pill on light).
    pub fn activeTabStyle(self: ThemeTokens) vaxis.Style {
        if (self.mode == .no_color) return .{ .reverse = true, .bold = true };
        const fg_on_pill: vaxis.Color = if (self.bg_canvas != .default)
            self.bg_canvas
        else switch (self.fg_primary) {
            .rgb => |f| if (contrastRatio(f, .{ 0x14, 0x13, 0x12 }) >= contrastRatio(f, .{ 0xF5, 0xF2, 0xEB }))
                vaxis.Color.rgbFromUint(0x141312)
            else
                vaxis.Color.rgbFromUint(0xF5F2EB),
            else => .default,
        };
        return .{ .fg = fg_on_pill, .bg = self.fg_primary, .bold = true };
    }

    /// Foreground for text drawn on an `accent` background. Explicit themes use the canvas color; `system`
    /// has no canvas color, so pick black/white by accent luminance (>= 4.5:1 for any accent).
    pub fn onAccent(self: ThemeTokens) vaxis.Color {
        if (self.mode != .system) return self.bg_canvas;
        return switch (self.accent) {
            .rgb => |a| if (contrastRatio(a, .{ 0, 0, 0 }) >= contrastRatio(a, .{ 255, 255, 255 }))
                vaxis.Color.rgbFromUint(0x000000)
            else
                vaxis.Color.rgbFromUint(0xFFFFFF),
            else => .default,
        };
    }

    pub fn thinkingStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_muted,
            .bg = self.bg_canvas,
            .dim = true,
            .italic = true,
        };
    }

    pub fn primaryStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_primary,
            .bg = self.bg_canvas,
        };
    }

    pub fn barStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_secondary,
            .bg = self.bg_surface,
        };
    }

    pub fn cardStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_primary,
            .bg = self.bg_card,
        };
    }

    pub fn inputStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_primary,
            .bg = self.bg_input,
        };
    }

    /// Maps an effort string (`off`/`low`/`medium`/`med`/`high`/`xhigh`) to its semantic token.
    pub fn effortColor(self: ThemeTokens, effort_str: []const u8) vaxis.Color {
        if (std.mem.eql(u8, effort_str, "xhigh")) return self.effort_xhigh;
        if (std.mem.eql(u8, effort_str, "high")) return self.effort_high;
        if (std.mem.eql(u8, effort_str, "medium") or std.mem.eql(u8, effort_str, "med")) return self.effort_med;
        if (std.mem.eql(u8, effort_str, "low")) return self.effort_low;
        if (std.mem.eql(u8, effort_str, "off") or effort_str.len == 0) return self.effort_off;
        return self.fg_muted;
    }

    /// Maps a permission mode string (`ask`/`auto`/`full-access`/`full_access`) to its foreground token.
    /// Only high-risk `full-access` carries a semantic warning tint; routine modes stay neutral.
    pub fn permColor(self: ThemeTokens, perm_str: []const u8) vaxis.Color {
        if (std.mem.eql(u8, perm_str, "full-access") or std.mem.eql(u8, perm_str, "full_access") or std.mem.eql(u8, perm_str, "full")) return self.err;
        if (std.mem.eql(u8, perm_str, "auto")) return self.fg_primary;
        if (std.mem.eql(u8, perm_str, "ask")) return self.fg_secondary;
        return self.fg_muted;
    }

    /// Maps a permission mode string (`ask`/`auto`/`full-access`/`full_access`) to its badge background token.
    pub fn permSoftBg(self: ThemeTokens, perm_str: []const u8) vaxis.Color {
        if (std.mem.eql(u8, perm_str, "full-access") or std.mem.eql(u8, perm_str, "full_access") or std.mem.eql(u8, perm_str, "full")) return self.bg_err_soft;
        return self.bg_card_header;
    }
};

pub fn resolveTheme(requested: ThemeMode, no_color_env: bool) ThemeMode {
    if (no_color_env) return .no_color;
    return requested;
}

/// Interpolates smoothly from `a` to `b` for step `idx` in `0..total` (falls back to `a` if non-RGB).
pub fn gradientRgb(a: vaxis.Color, b: vaxis.Color, idx: usize, total: usize) vaxis.Color {
    if (total <= 1 or idx == 0) return a;
    if (a != .rgb or b != .rgb) return a;
    const den: u32 = @intCast(total - 1);
    const num: u32 = @intCast(@min(idx, total - 1));
    return mixRgbColor(a, b, num, den);
}

/// Smooth triangular breathing interpolation between `a` and `b` over `period` ticks.
pub fn breatheColor(a: vaxis.Color, b: vaxis.Color, phase: u32, period: u32) vaxis.Color {
    if (a != .rgb or b != .rgb or period < 2) return b;
    const half: u32 = period / 2;
    const step: u32 = phase % period;
    const num: u32 = if (step <= half) step else (period - step);
    return mixRgbColor(a, b, num, half);
}

/// Named palettes are fixed. Do the contrast calculations once at compile
/// time, never in the render loop or while drawing each picker swatch.
pub fn namedWorkbenchTokens(mode: ThemeMode) ThemeTokens {
    @setEvalBranchQuota(2_000_000);
    return switch (mode) {
        .system => unreachable,
        inline else => |m| comptime themeTokens(m).forWorkbench(),
    };
}

pub fn themeTokens(mode: ThemeMode) ThemeTokens {
    return switch (mode) {
        .dark => .{
            .mode = .dark,
            .bg_shadow = vaxis.Color.rgbFromUint(0x0C0B0A),
            .bg_canvas = vaxis.Color.rgbFromUint(0x141312),
            .bg_surface = vaxis.Color.rgbFromUint(0x1B1A18),
            .bg_card = vaxis.Color.rgbFromUint(0x22201E),
            .bg_input = vaxis.Color.rgbFromUint(0x282522),
            .bg_card_header = vaxis.Color.rgbFromUint(0x2D2A26),
            .fg_primary = vaxis.Color.rgbFromUint(0xECE8E1),
            .fg_secondary = vaxis.Color.rgbFromUint(0xACA499),
            .fg_muted = vaxis.Color.rgbFromUint(0x928A7F),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0x928A7F),
            .accent = vaxis.Color.rgbFromUint(0xE08B5B),
            .accent_alt = vaxis.Color.rgbFromUint(0x8EA6D4),
            .code_keyword = vaxis.Color.rgbFromUint(0xC594C5),
            .code_string = vaxis.Color.rgbFromUint(0x8CC49B),
            .code_number = vaxis.Color.rgbFromUint(0xE5A96F),
            .code_comment = vaxis.Color.rgbFromUint(0x928A7F),
            .link = vaxis.Color.rgbFromUint(0x79B4E2),
            .ok = vaxis.Color.rgbFromUint(0x7CC48E),
            .warn = vaxis.Color.rgbFromUint(0xE5B567),
            .err = vaxis.Color.rgbFromUint(0xE06C75),
            .border = vaxis.Color.rgbFromUint(0x34302C),
            .border_focus = vaxis.Color.rgbFromUint(0xD98A5F),
            .selection_bg = vaxis.Color.rgbFromUint(0x36302A),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0x1A261E),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0x282117),
            .bg_err_soft = vaxis.Color.rgbFromUint(0x2B1A1C),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0x2A211B),
            .bg_diff_add = vaxis.Color.rgbFromUint(0x18271D),
            .bg_diff_del = vaxis.Color.rgbFromUint(0x2B191B),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0x24422E),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0x4A2328),
            .effort_off = vaxis.Color.rgbFromUint(0x928A7F),
            .effort_low = vaxis.Color.rgbFromUint(0x88A6C2),
            .effort_med = vaxis.Color.rgbFromUint(0x7CC48E),
            .effort_high = vaxis.Color.rgbFromUint(0xE5B567),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xE08B5B),
        },
        .light => .{
            .mode = .light,
            .bg_shadow = vaxis.Color.rgbFromUint(0xDCD5C9),
            .bg_canvas = vaxis.Color.rgbFromUint(0xF5F2EB),
            .bg_surface = vaxis.Color.rgbFromUint(0xEBE6DC),
            .bg_card = vaxis.Color.rgbFromUint(0xFDFCF9),
            .bg_input = vaxis.Color.rgbFromUint(0xFFFFFF),
            .bg_card_header = vaxis.Color.rgbFromUint(0xE4DED2),
            .fg_primary = vaxis.Color.rgbFromUint(0x1E1B18),
            .fg_secondary = vaxis.Color.rgbFromUint(0x565048),
            .fg_muted = vaxis.Color.rgbFromUint(0x686158),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0x686158),
            .accent = vaxis.Color.rgbFromUint(0xC25E34),
            .accent_alt = vaxis.Color.rgbFromUint(0x466599),
            .code_keyword = vaxis.Color.rgbFromUint(0x7A3E8F),
            .code_string = vaxis.Color.rgbFromUint(0x2B734B),
            .code_number = vaxis.Color.rgbFromUint(0xB35E1E),
            .code_comment = vaxis.Color.rgbFromUint(0x686158),
            .link = vaxis.Color.rgbFromUint(0x25659C),
            .ok = vaxis.Color.rgbFromUint(0x2B734B),
            .warn = vaxis.Color.rgbFromUint(0xA66714),
            .err = vaxis.Color.rgbFromUint(0xBA3844),
            .border = vaxis.Color.rgbFromUint(0xCFC7B9),
            .border_focus = vaxis.Color.rgbFromUint(0xC25E34),
            .selection_bg = vaxis.Color.rgbFromUint(0xE5DDCE),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0xE3F0E7),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0xF5ECDA),
            .bg_err_soft = vaxis.Color.rgbFromUint(0xF5E2E4),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0xF3E7DF),
            .bg_diff_add = vaxis.Color.rgbFromUint(0xE1F0E6),
            .bg_diff_del = vaxis.Color.rgbFromUint(0xF5E0E2),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0xC3E2CE),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0xEBC0C5),
            .effort_off = vaxis.Color.rgbFromUint(0x686158),
            .effort_low = vaxis.Color.rgbFromUint(0x466599),
            .effort_med = vaxis.Color.rgbFromUint(0x2B734B),
            .effort_high = vaxis.Color.rgbFromUint(0xA66714),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xC25E34),
        },
        .tokyonight => .{
            .mode = .tokyonight,
            .bg_shadow = vaxis.Color.rgbFromUint(0x10111A),
            .bg_canvas = vaxis.Color.rgbFromUint(0x1A1B26),
            .bg_surface = vaxis.Color.rgbFromUint(0x1F2335),
            .bg_card = vaxis.Color.rgbFromUint(0x24283B),
            .bg_input = vaxis.Color.rgbFromUint(0x282E44),
            .bg_card_header = vaxis.Color.rgbFromUint(0x292E42),
            .fg_primary = vaxis.Color.rgbFromUint(0xC0CAF5),
            .fg_secondary = vaxis.Color.rgbFromUint(0xA9B1D6),
            .fg_muted = vaxis.Color.rgbFromUint(0x8B93BD),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0x8B93BD),
            .accent = vaxis.Color.rgbFromUint(0x7AA2F7),
            .accent_alt = vaxis.Color.rgbFromUint(0xBB9AF7),
            .code_keyword = vaxis.Color.rgbFromUint(0xBB9AF7),
            .code_string = vaxis.Color.rgbFromUint(0x9ECE6A),
            .code_number = vaxis.Color.rgbFromUint(0xFF9E64),
            .code_comment = vaxis.Color.rgbFromUint(0x8B93BD),
            .link = vaxis.Color.rgbFromUint(0x7DCFFF),
            .ok = vaxis.Color.rgbFromUint(0x9ECE6A),
            .warn = vaxis.Color.rgbFromUint(0xE0AF68),
            .err = vaxis.Color.rgbFromUint(0xF7768E),
            .border = vaxis.Color.rgbFromUint(0x3B4261),
            .border_focus = vaxis.Color.rgbFromUint(0x7AA2F7),
            .selection_bg = vaxis.Color.rgbFromUint(0x33467C),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0x202D2A),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0x2E2924),
            .bg_err_soft = vaxis.Color.rgbFromUint(0x32222E),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0x242942),
            .bg_diff_add = vaxis.Color.rgbFromUint(0x1F302D),
            .bg_diff_del = vaxis.Color.rgbFromUint(0x36222E),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0x2D4B43),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0x5A3042),
            .effort_off = vaxis.Color.rgbFromUint(0x8B93BD),
            .effort_low = vaxis.Color.rgbFromUint(0x7DCFFF),
            .effort_med = vaxis.Color.rgbFromUint(0x9ECE6A),
            .effort_high = vaxis.Color.rgbFromUint(0x7AA2F7),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xBB9AF7),
        },
        .catppuccin => .{
            .mode = .catppuccin,
            .bg_shadow = vaxis.Color.rgbFromUint(0x11111B),
            .bg_canvas = vaxis.Color.rgbFromUint(0x1E1E2E),
            .bg_surface = vaxis.Color.rgbFromUint(0x181825),
            .bg_card = vaxis.Color.rgbFromUint(0x262637),
            .bg_input = vaxis.Color.rgbFromUint(0x36384C),
            .bg_card_header = vaxis.Color.rgbFromUint(0x313244),
            .fg_primary = vaxis.Color.rgbFromUint(0xCDD6F4),
            .fg_secondary = vaxis.Color.rgbFromUint(0xBAC2DE),
            .fg_muted = vaxis.Color.rgbFromUint(0x9399B2),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0x9399B2),
            .accent = vaxis.Color.rgbFromUint(0xCBA6F7),
            .accent_alt = vaxis.Color.rgbFromUint(0x89DCEB),
            .code_keyword = vaxis.Color.rgbFromUint(0xCBA6F7),
            .code_string = vaxis.Color.rgbFromUint(0xA6E3A1),
            .code_number = vaxis.Color.rgbFromUint(0xFAB387),
            .code_comment = vaxis.Color.rgbFromUint(0x9399B2),
            .link = vaxis.Color.rgbFromUint(0x89B4FA),
            .ok = vaxis.Color.rgbFromUint(0xA6E3A1),
            .warn = vaxis.Color.rgbFromUint(0xF9E2AF),
            .err = vaxis.Color.rgbFromUint(0xF38BA8),
            .border = vaxis.Color.rgbFromUint(0x45475A),
            .border_focus = vaxis.Color.rgbFromUint(0xCBA6F7),
            .selection_bg = vaxis.Color.rgbFromUint(0x45475A),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0x22332F),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0x34312B),
            .bg_err_soft = vaxis.Color.rgbFromUint(0x362432),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0x2F2944),
            .bg_diff_add = vaxis.Color.rgbFromUint(0x213530),
            .bg_diff_del = vaxis.Color.rgbFromUint(0x382534),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0x2E5246),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0x5E344B),
            .effort_off = vaxis.Color.rgbFromUint(0x9399B2),
            .effort_low = vaxis.Color.rgbFromUint(0x89DCEB),
            .effort_med = vaxis.Color.rgbFromUint(0xA6E3A1),
            .effort_high = vaxis.Color.rgbFromUint(0xCBA6F7),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xF5C2E7),
        },
        .gruvbox => .{
            .mode = .gruvbox,
            .bg_shadow = vaxis.Color.rgbFromUint(0x141617),
            .bg_canvas = vaxis.Color.rgbFromUint(0x1D2021),
            .bg_surface = vaxis.Color.rgbFromUint(0x282828),
            .bg_card = vaxis.Color.rgbFromUint(0x32302F),
            .bg_input = vaxis.Color.rgbFromUint(0x3C3836),
            .bg_card_header = vaxis.Color.rgbFromUint(0x3C3836),
            .fg_primary = vaxis.Color.rgbFromUint(0xEBDBB2),
            .fg_secondary = vaxis.Color.rgbFromUint(0xD5C4A1),
            .fg_muted = vaxis.Color.rgbFromUint(0xADA08E),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0xADA08E),
            .accent = vaxis.Color.rgbFromUint(0xD3869B),
            .accent_alt = vaxis.Color.rgbFromUint(0x83A598),
            .code_keyword = vaxis.Color.rgbFromUint(0xD3869B),
            .code_string = vaxis.Color.rgbFromUint(0xB8BB26),
            .code_number = vaxis.Color.rgbFromUint(0xFE8019),
            .code_comment = vaxis.Color.rgbFromUint(0xADA08E),
            .link = vaxis.Color.rgbFromUint(0x83A598),
            .ok = vaxis.Color.rgbFromUint(0xB8BB26),
            .warn = vaxis.Color.rgbFromUint(0xFABD2F),
            .err = vaxis.Color.rgbFromUint(0xFB4934),
            .border = vaxis.Color.rgbFromUint(0x504945),
            .border_focus = vaxis.Color.rgbFromUint(0xD3869B),
            .selection_bg = vaxis.Color.rgbFromUint(0x504945),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0x2A2D1E),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0x332B1D),
            .bg_err_soft = vaxis.Color.rgbFromUint(0x38211E),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0x30262B),
            .bg_diff_add = vaxis.Color.rgbFromUint(0x272D1F),
            .bg_diff_del = vaxis.Color.rgbFromUint(0x3B211E),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0x3D4728),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0x632E28),
            .effort_off = vaxis.Color.rgbFromUint(0xADA08E),
            .effort_low = vaxis.Color.rgbFromUint(0x83A598),
            .effort_med = vaxis.Color.rgbFromUint(0xB8BB26),
            .effort_high = vaxis.Color.rgbFromUint(0xD3869B),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xFE8019),
        },
        .nord => .{
            .mode = .nord,
            .bg_shadow = vaxis.Color.rgbFromUint(0x222630),
            .bg_canvas = vaxis.Color.rgbFromUint(0x2E3440),
            .bg_surface = vaxis.Color.rgbFromUint(0x353C4A),
            .bg_card = vaxis.Color.rgbFromUint(0x3B4252),
            .bg_input = vaxis.Color.rgbFromUint(0x434C5E),
            .bg_card_header = vaxis.Color.rgbFromUint(0x434C5E),
            .fg_primary = vaxis.Color.rgbFromUint(0xECEFF4),
            .fg_secondary = vaxis.Color.rgbFromUint(0xD8DEE9),
            .fg_muted = vaxis.Color.rgbFromUint(0xA8B2C6),
            .fg_subtle_text = vaxis.Color.rgbFromUint(0xA8B2C6),
            .accent = vaxis.Color.rgbFromUint(0x88C0D0),
            .accent_alt = vaxis.Color.rgbFromUint(0x81A1C1),
            .code_keyword = vaxis.Color.rgbFromUint(0x96B6D8),
            .code_string = vaxis.Color.rgbFromUint(0xA3BE8C),
            .code_number = vaxis.Color.rgbFromUint(0xCFAAC8),
            .code_comment = vaxis.Color.rgbFromUint(0xA8B2C6),
            .link = vaxis.Color.rgbFromUint(0x88C0D0),
            .ok = vaxis.Color.rgbFromUint(0xA3BE8C),
            .warn = vaxis.Color.rgbFromUint(0xEBCB8B),
            .err = vaxis.Color.rgbFromUint(0xBF616A),
            .border = vaxis.Color.rgbFromUint(0x4C566A),
            .border_focus = vaxis.Color.rgbFromUint(0x88C0D0),
            .selection_bg = vaxis.Color.rgbFromUint(0x4C566A),
            .bg_ok_soft = vaxis.Color.rgbFromUint(0x34423E),
            .bg_warn_soft = vaxis.Color.rgbFromUint(0x423E38),
            .bg_err_soft = vaxis.Color.rgbFromUint(0x42323A),
            .bg_accent_soft = vaxis.Color.rgbFromUint(0x32404E),
            .bg_diff_add = vaxis.Color.rgbFromUint(0x33443F),
            .bg_diff_del = vaxis.Color.rgbFromUint(0x46323B),
            .bg_diff_add_word = vaxis.Color.rgbFromUint(0x456055),
            .bg_diff_del_word = vaxis.Color.rgbFromUint(0x6A3F4B),
            .effort_off = vaxis.Color.rgbFromUint(0xA8B2C6),
            .effort_low = vaxis.Color.rgbFromUint(0x88C0D0),
            .effort_med = vaxis.Color.rgbFromUint(0xA3BE8C),
            .effort_high = vaxis.Color.rgbFromUint(0x81A1C1),
            .effort_xhigh = vaxis.Color.rgbFromUint(0xB48EAD),
        },
        // Pre-OSC-11 fallback: dark Cyber palette on the terminal's own canvas (see systemTokens for the detected variant).
        .system => systemTokens(false, null),
        .no_color => .{
            .mode = .no_color,
            .bg_shadow = .default,
            .bg_canvas = .default,
            .bg_surface = .default,
            .bg_card = .default,
            .bg_input = .default,
            .bg_card_header = .default,
            .fg_primary = .default,
            .fg_secondary = .default,
            .fg_muted = .default,
            .fg_subtle_text = .default,
            .accent = .default,
            .accent_alt = .default,
            .code_keyword = .default,
            .code_string = .default,
            .code_number = .default,
            .code_comment = .default,
            .link = .default,
            .ok = .default,
            .warn = .default,
            .err = .default,
            .border = .default,
            .border_focus = .default,
            .selection_bg = .default,
            .bg_ok_soft = .default,
            .bg_warn_soft = .default,
            .bg_err_soft = .default,
            .bg_accent_soft = .default,
            .bg_diff_add = .default,
            .bg_diff_del = .default,
            .bg_diff_add_word = .default,
            .bg_diff_del_word = .default,
            .effort_off = .default,
            .effort_low = .default,
            .effort_med = .default,
            .effort_high = .default,
            .effort_xhigh = .default,
        },
    };
}

/// Minimum WCAG contrast ratio between any foreground token and the backgrounds it can land on.
pub const min_contrast: f64 = 4.5;

fn srgbChannelLinear(c: u8) f64 {
    const v = @as(f64, @floatFromInt(c)) / 255.0;
    return if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

pub fn relativeLuminance(rgb: [3]u8) f64 {
    return 0.2126 * srgbChannelLinear(rgb[0]) + 0.7152 * srgbChannelLinear(rgb[1]) + 0.0722 * srgbChannelLinear(rgb[2]);
}

pub fn contrastRatio(a: [3]u8, b: [3]u8) f64 {
    const la = relativeLuminance(a);
    const lb = relativeLuminance(b);
    const hi = @max(la, lb);
    const lo = @min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
}

fn mixRgb(a: [3]u8, b: [3]u8, num: u32, den: u32) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |i| {
        out[i] = @intCast((@as(u32, a[i]) * (den - num) + @as(u32, b[i]) * num) / den);
    }
    return out;
}

/// Pushes `fg` towards black or white (whichever contrasts more with `bg`) until contrast >= min_contrast.
pub fn clampContrast(fg: [3]u8, bg: [3]u8) [3]u8 {
    if (contrastRatio(fg, bg) >= min_contrast) return fg;
    const white: [3]u8 = .{ 255, 255, 255 };
    const black: [3]u8 = .{ 0, 0, 0 };
    const target = if (contrastRatio(white, bg) >= contrastRatio(black, bg)) white else black;
    var t: u32 = 1;
    while (t <= 32) : (t += 1) {
        const cand = mixRgb(fg, target, t, 32);
        if (contrastRatio(cand, bg) >= min_contrast) return cand;
    }
    return target;
}

pub fn isLightBackground(bg: [3]u8) bool {
    return relativeLuminance(bg) > 0.179;
}

fn clampColor(c: vaxis.Color, bgs: []const [3]u8) vaxis.Color {
    switch (c) {
        .rgb => |rgb| {
            if (bgs.len == 0) return c;
            var all_ok = true;
            for (bgs) |bg| {
                if (contrastRatio(rgb, bg) < min_contrast) {
                    all_ok = false;
                    break;
                }
            }
            if (all_ok) return c;
            const white: [3]u8 = .{ 255, 255, 255 };
            const black: [3]u8 = .{ 0, 0, 0 };
            var min_w: f64 = std.math.inf(f64);
            var min_k: f64 = std.math.inf(f64);
            for (bgs) |bg| {
                min_w = @min(min_w, contrastRatio(white, bg));
                min_k = @min(min_k, contrastRatio(black, bg));
            }
            const target = if (min_w >= min_k) white else black;
            var t: u32 = 1;
            while (t <= 32) : (t += 1) {
                const cand = mixRgb(rgb, target, t, 32);
                var ok = true;
                for (bgs) |bg| {
                    if (contrastRatio(cand, bg) < min_contrast) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return .{ .rgb = cand };
            }
            return .{ .rgb = target };
        },
        else => return c,
    }
}

fn colorRgb(c: vaxis.Color) [3]u8 {
    return switch (c) {
        .rgb => |v| v,
        else => .{ 0, 0, 0 },
    };
}

/// `system` palette: the canvas is never painted (terminal default bg); surfaces are a faint tint of the detected
/// background (or default when OSC 11 did not answer); every foreground is clamped to >= 4.5:1 against the
/// detected (or assumed) background and the tinted surfaces.
/// `bg_rgb` is borrowed by value (no ownership); null means "unknown, assume dark".
pub fn systemTokens(light: bool, bg_rgb: ?[3]u8) ThemeTokens {
    var t = themeTokens(if (light) .light else .dark);
    t.mode = .system;
    t.bg_canvas = .default;
    const bg: [3]u8 = bg_rgb orelse colorRgb(themeTokens(if (light) .light else .dark).bg_canvas);
    var surface: [3]u8 = bg;
    var card: [3]u8 = bg;
    var card_header: [3]u8 = bg;
    if (bg_rgb) |b| {
        const fgp = colorRgb(t.fg_primary);
        const lum = relativeLuminance(b);
        // On mid-luminance backgrounds (e.g. #707070 or #7A7A7A), tinting towards fg_primary
        // pushes surfaces across the 0.179 luminance boundary so no foreground can clear 4.5:1
        // on both canvas and card_header; tint away from mid-gray instead.
        const tint_target: [3]u8 = if (!isLightBackground(b))
            (if (lum >= 0.10) .{ 0, 0, 0 } else fgp)
        else
            (if (lum <= 0.28) .{ 255, 255, 255 } else fgp);
        surface = mixRgb(b, tint_target, 1, 32);
        card = mixRgb(b, tint_target, 1, 16);
        card_header = mixRgb(b, tint_target, 3, 32);
        t.bg_shadow = .{ .rgb = mixRgb(b, .{ 0, 0, 0 }, 1, if (light) 9 else 4) };
        t.bg_surface = .{ .rgb = surface };
        t.bg_card = .{ .rgb = card };
        t.bg_input = .{ .rgb = card };
        t.bg_card_header = .{ .rgb = card_header };
        t.selection_bg = .{ .rgb = mixRgb(b, tint_target, 3, 20) };
        t.border = .{ .rgb = mixRgb(b, fgp, 3, 20) };
        // Near the 0.179 dark/light boundary, tinting towards a bright semantic hue crosses into
        // mid-gray where no foreground clears 4.5:1; anchor soft fills on `card` with a lighter touch.
        const mid_lum = (!isLightBackground(b) and lum >= 0.10) or (isLightBackground(b) and lum <= 0.28);
        const soft_base = if (mid_lum) card else b;
        const soft_den: u32 = if (mid_lum) 20 else 8;
        t.bg_ok_soft = .{ .rgb = mixRgb(soft_base, colorRgb(t.ok), 1, soft_den) };
        t.bg_warn_soft = .{ .rgb = mixRgb(soft_base, colorRgb(t.warn), 1, soft_den) };
        t.bg_err_soft = .{ .rgb = mixRgb(soft_base, colorRgb(t.err), 1, soft_den) };
        t.bg_accent_soft = .{ .rgb = mixRgb(soft_base, colorRgb(t.accent), 1, soft_den) };
        t.bg_diff_add = .{ .rgb = mixRgb(b, colorRgb(t.ok), 1, 8) };
        t.bg_diff_del = .{ .rgb = mixRgb(b, colorRgb(t.err), 1, 8) };
        t.bg_diff_add_word = .{ .rgb = mixRgb(b, colorRgb(t.ok), 1, 4) };
        t.bg_diff_del_word = .{ .rgb = mixRgb(b, colorRgb(t.err), 1, 4) };
    } else {
        t.bg_shadow = .default;
        t.bg_surface = .default;
        t.bg_card = .default;
        t.bg_input = .default;
        t.bg_card_header = .default;
        t.selection_bg = .default;
        t.border = .default;
        t.bg_ok_soft = .default;
        t.bg_warn_soft = .default;
        t.bg_err_soft = .default;
        t.bg_accent_soft = .default;
        t.bg_diff_add = .default;
        t.bg_diff_del = .default;
        t.bg_diff_add_word = .default;
        t.bg_diff_del_word = .default;
    }
    const ok_s = if (t.bg_ok_soft == .rgb) t.bg_ok_soft.rgb else bg;
    const warn_s = if (t.bg_warn_soft == .rgb) t.bg_warn_soft.rgb else bg;
    const err_s = if (t.bg_err_soft == .rgb) t.bg_err_soft.rgb else bg;
    const acc_s = if (t.bg_accent_soft == .rgb) t.bg_accent_soft.rgb else bg;
    const sel_s = if (t.selection_bg == .rgb) t.selection_bg.rgb else bg;
    const bgs = [_][3]u8{ bg, surface, card, card_header, sel_s };
    const bgs_all_soft = [_][3]u8{ bg, surface, card, card_header, sel_s, ok_s, warn_s, err_s, acc_s };
    const bgs_err_soft = [_][3]u8{ bg, surface, card, card_header, sel_s, err_s };
    const bgs_acc_soft = [_][3]u8{ bg, surface, card, card_header, sel_s, err_s, acc_s };
    const bgs_ok_soft = [_][3]u8{ bg, surface, card, card_header, sel_s, ok_s };
    const bgs_warn_soft = [_][3]u8{ bg, surface, card, card_header, sel_s, warn_s };
    t.fg_primary = clampColor(t.fg_primary, &bgs_all_soft);
    t.fg_secondary = clampColor(t.fg_secondary, &bgs_err_soft);
    t.fg_muted = clampColor(t.fg_muted, &bgs_err_soft);
    t.fg_subtle_text = clampColor(t.fg_subtle_text, &bgs);
    t.accent = clampColor(t.accent, &bgs_acc_soft);
    t.accent_alt = clampColor(t.accent_alt, &bgs_err_soft);
    t.code_keyword = clampColor(t.code_keyword, &bgs);
    t.code_string = clampColor(t.code_string, &bgs);
    t.code_number = clampColor(t.code_number, &bgs);
    t.code_comment = clampColor(t.code_comment, &bgs);
    t.link = clampColor(t.link, &bgs);
    t.ok = clampColor(t.ok, &bgs_ok_soft);
    t.warn = clampColor(t.warn, &bgs_warn_soft);
    t.err = clampColor(t.err, &bgs_err_soft);
    t.effort_off = clampColor(t.effort_off, &bgs);
    t.effort_low = clampColor(t.effort_low, &bgs);
    t.effort_med = clampColor(t.effort_med, &bgs);
    t.effort_high = clampColor(t.effort_high, &bgs);
    t.effort_xhigh = clampColor(t.effort_xhigh, &bgs);
    return t;
}

pub const ListViewport = struct {
    selected: usize = 0,
    scroll_offset: usize = 0,
    total_items: usize = 0,

    pub fn ensureVisible(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected >= self.total_items) {
            self.selected = self.total_items - 1;
        }
        if (visible_rows == 0) return;

        if (self.selected < self.scroll_offset) {
            self.scroll_offset = self.selected;
        } else if (self.selected >= self.scroll_offset + visible_rows) {
            self.scroll_offset = self.selected + 1 - visible_rows;
        }

        if (self.total_items <= visible_rows) {
            self.scroll_offset = 0;
        } else if (self.scroll_offset > self.total_items - visible_rows) {
            self.scroll_offset = self.total_items - visible_rows;
        }
    }

    /// 按实际渲染单元格行数（item_heights[i]）夹紧视口，适应展开尾行与 CJK 折行。
    pub fn ensureVisibleWeighted(self: *ListViewport, item_heights: []const usize, visible_rows: usize) void {
        self.total_items = item_heights.len;
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected >= self.total_items) {
            self.selected = self.total_items - 1;
        }
        if (visible_rows == 0) return;

        if (self.selected < self.scroll_offset) {
            self.scroll_offset = self.selected;
            return;
        }

        // 确保从 scroll_offset 到 selected（含）的总单元格行数不超过 visible_rows
        while (self.scroll_offset < self.selected) {
            var rows: usize = 0;
            var i = self.scroll_offset;
            while (i <= self.selected) : (i += 1) {
                rows += @max(@as(usize, 1), item_heights[i]);
            }
            if (rows <= visible_rows) break;
            self.scroll_offset += 1;
        }
    }

    pub fn moveUp(self: *ListViewport, visible_rows: usize) void {
        if (self.selected > 0) self.selected -= 1;
        self.ensureVisible(visible_rows);
    }

    pub fn moveDown(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items > 0 and self.selected + 1 < self.total_items) {
            self.selected += 1;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn moveUpWrap(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected > 0) {
            self.selected -= 1;
        } else {
            self.selected = self.total_items - 1;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn moveDownWrap(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected + 1 < self.total_items) {
            self.selected += 1;
        } else {
            self.selected = 0;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn scrollBy(self: *ListViewport, delta: isize, visible_rows: usize) void {
        if (self.total_items <= visible_rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_off = self.total_items - visible_rows;
        if (delta < 0) {
            const dec: usize = @intCast(-delta);
            self.scroll_offset = if (self.scroll_offset > dec) self.scroll_offset - dec else 0;
        } else {
            const inc: usize = @intCast(delta);
            self.scroll_offset = @min(max_off, self.scroll_offset + inc);
        }
    }
};

pub const Layout = struct {
    pub const min_width: u16 = 20;
    pub const min_height: u16 = 4;
    /// How long a status-bar notice may displace telemetry before yielding to it.
    pub const notice_fresh_ms: i64 = 5000;
    pub const top_bar_rows: u16 = 0;
    pub const bottom_bar_rows: u16 = 1;
    pub const composer_rows: u16 = 1;
    pub const composer_max_rows: u16 = 5;
    pub const composer_top_gap: u16 = 0;
    pub const composer_pad_y: u16 = 0;
    pub const composer_pad_min_height: u16 = 14;
    pub const composer_border_min_height: u16 = 10;
    pub const composer_gap_min_height: u16 = 10;
    pub const user_msg_fold_lines: usize = 12;
    pub const timeline_width_focused: u16 = 76;
    pub const sidebar_min_cols: u16 = 120;
    pub const sidebar_min_rows: u16 = 10;
    pub const timeline_width_comfortable: u16 = 104;
    pub const normal_tool_preview_lines: usize = 3;
    pub const tool_output_cap_lines: usize = 10;
    pub const auto_fold_keep_recent_turns: usize = 2;
    pub const chrome_rows: u16 = top_bar_rows + composer_rows + bottom_bar_rows;
    pub const composer_margin_x: u16 = 2;
    pub const min_margin_width: u16 = 10;
    // One glyph and a space. The legacy layout also has a leading space.
    pub fn composerPromptCols(focus_layout: bool) u16 {
        return if (focus_layout) 2 else 3;
    }
    pub const timeline_col_offset: u16 = 2;
    pub const panel_min_screen_height: u16 = 6;
    pub const panel_height: u16 = 18;
    pub const focus_panel_height: u16 = 14;
    pub const settings_width: u16 = 82;
    // Two three-cell click targets at the right edge of a settings row.
    pub const setting_controls_width: u16 = 6;
    pub const settings_height: u16 = 16;
    pub const panel_border_rows: u16 = 2;
    pub const slash_popup_max_rows: usize = 6;
    pub const completion_rows: u16 = 9;
    pub const slash_popup_min_screen_height: u16 = 6;
    pub const at_popup_max_rows: usize = 6;
    pub const at_popup_candidates_cap: usize = 512;
    pub const prompt_history_max: usize = 2048;
    pub const batch_drain_max_events: usize = 64;
    pub const frame_interval_ns: i96 = std.time.ns_per_s / 60;
    pub const frame_tick_ms: i64 = 16;
    pub const shimmer_tick_divisor: u8 = 7;
    pub const max_code_tokens_per_line: usize = 128;
    pub const max_inline_spans_per_line: usize = 64;
    pub const queue_visible_rows: usize = 4;
    pub const fallback_page_rows: usize = 10;
    pub const page_scroll_step: isize = 5;
    pub const mouse_scroll_step: isize = 3;
};

pub const Telemetry = struct {
    pub const default_context_window: u32 = 262_144;
    pub const default_max_output_tokens: u32 = 32_768;
    pub const fallback_model_ctx: u32 = 128_000;
    pub const fallback_model_out: u32 = 16_384;
    pub const live_tps_min_ms: i64 = 50;
    pub const bytes_per_token: usize = 4;
};

pub const Unicode = struct {
    pub const ascii_space: u21 = 0x20;
    pub const ascii_del: u21 = 0x7F;
    pub const kitty_pua_start: u21 = 0xE000;
    pub const kitty_pua_end: u21 = 0xF8FF;
    pub const max_scalar: u21 = 0x10FFFF;
};

pub const DefaultStrings = struct {
    pub const model: []const u8 = "qwen-35b";
    pub const base_url: []const u8 = "";
    pub const redacted_key: []const u8 = "sk-***REDACTED***";
    pub const unset_key: []const u8 = "(not set)";
};

pub fn nowTuiMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

pub fn sanitizeTerminalText(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b == 0x1b) {
            i += 1;
            if (i < input.len) {
                if (input[i] == '[') {
                    // Skip CSI sequence until final byte 0x40..0x7E
                    i += 1;
                    while (i < input.len and (input[i] < 0x40 or input[i] > 0x7E)) : (i += 1) {}
                    if (i < input.len) i += 1;
                } else if (input[i] == ']') {
                    // Skip OSC sequence until BEL (0x07) or ST (ESC \)
                    i += 1;
                    while (i < input.len) {
                        if (input[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if (b < 0x20 and b != '\n' and b != '\t') {
            i += 1;
            continue;
        }
        if (b == 0x7f) {
            i += 1;
            continue;
        }
        try out.append(alloc, b);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn isPrintableUnicodeScalar(cp: u21) bool {
    if (cp < Unicode.ascii_space or cp == Unicode.ascii_del) return false;
    if (cp >= Unicode.kitty_pua_start and cp <= Unicode.kitty_pua_end) return false;
    if (cp > Unicode.max_scalar) return false;
    return true;
}

pub fn isAllowedInlineByte(b: u8) bool {
    return b >= Unicode.ascii_space and b != Unicode.ascii_del;
}

pub fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

pub fn formatCompactTokens(buf: []u8, count: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (count < 1000) {
        w.print("{d}", .{count}) catch {};
    } else if (count < 100_000) {
        const whole_k = count / 1000;
        const tenths = (count % 1000) / 100;
        if (tenths > 0) {
            w.print("{d}.{d}k", .{ whole_k, tenths }) catch {};
        } else {
            w.print("{d}k", .{whole_k}) catch {};
        }
    } else {
        w.print("{d}k", .{count / 1000}) catch {};
    }
    return buf[0..w.end];
}

pub fn formatDurationCompact(buf: []u8, dur_ms: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (dur_ms < 60_000) {
        const secs = dur_ms / 1000;
        const tenths = (dur_ms % 1000) / 100;
        w.print("{d}.{d}s", .{ secs, tenths }) catch {};
    } else {
        const mins = dur_ms / 60_000;
        const secs = (dur_ms % 60_000) / 1000;
        w.print("{d}m {d}s", .{ mins, secs }) catch {};
    }
    return buf[0..w.end];
}

pub fn formatProgressBar(buf: []u8, pct: u32, width: usize) []const u8 {
    const w = @min(width, buf.len / 3);
    const clamped = @min(@as(u32, 100), pct);
    const filled: usize = (@as(usize, clamped) * w + 50) / 100;
    var pos: usize = 0;
    for (0..w) |idx| {
        const ch: []const u8 = if (idx < filled) "█" else "░";
        @memcpy(buf[pos .. pos + 3], ch);
        pos += 3;
    }
    return buf[0..pos];
}

pub fn mixRgbColor(base: vaxis.Color, hi: vaxis.Color, num: u32, den: u32) vaxis.Color {
    if (den == 0 or num == 0) return base;
    const clamped = @min(num, den);
    switch (base) {
        .rgb => |b| switch (hi) {
            .rgb => |h| {
                const r: u8 = @intCast((@as(u32, b[0]) * (den - clamped) + @as(u32, h[0]) * clamped) / den);
                const g: u8 = @intCast((@as(u32, b[1]) * (den - clamped) + @as(u32, h[1]) * clamped) / den);
                const bl: u8 = @intCast((@as(u32, b[2]) * (den - clamped) + @as(u32, h[2]) * clamped) / den);
                return .{ .rgb = .{ r, g, bl } };
            },
            else => return base,
        },
        else => return base,
    }
}

pub fn codepointDisplayWidth(cp: u21) usize {
    if (cp < 0x20 or cp == 0x7F) return 0;
    if ((cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0xFE00 and cp <= 0xFE0F)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0x9FFF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF01 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        cp >= 0x1F300)
    {
        return 2;
    }
    return 1;
}

/// A transport or protocol failure in words a user can act on.
/// `short` fits a status slot (<= 30 columns); `long` is one sentence for the transcript and is
/// empty when the raw text already carries the detail worth keeping. Both are immutable_shared.
pub const FriendlyError = struct { short: []const u8, long: []const u8 };

/// Maps the error name a failed turn reports (`@errorName`, or `HttpUnexpectedStatus (422): ...`)
/// to a friendly message, or null when the text is already human-readable.
pub fn friendlyError(lang: Language, raw: []const u8) ?FriendlyError {
    const Entry = struct {
        names: []const []const u8,
        short_en: []const u8,
        short_zh: []const u8,
        long_en: []const u8,
        long_zh: []const u8,
    };
    const table = [_]Entry{
        .{
            .names = &.{ "ConnectionRefused", "UnknownHostName", "NameServerFailure", "TemporaryNameServerFailure", "NetworkUnreachable", "HostUnreachable" },
            .short_en = "Can't reach the server",
            .short_zh = "无法连接服务",
            .long_en = "Cannot reach the model server. Check that it is running and the base URL in /provider.",
            .long_zh = "无法连接模型服务，请确认服务已启动，并在 /provider 检查服务地址。",
        },
        .{
            .names = &.{"ConnectionTimedOut"},
            .short_en = "Server timed out",
            .short_zh = "服务响应超时",
            .long_en = "The model server did not answer in time. Press Ctrl+R to retry.",
            .long_zh = "模型服务响应超时，按 Ctrl+R 重试。",
        },
        .{
            .names = &.{ "ConnectionResetByPeer", "BrokenPipe", "EndOfStream", "UnexpectedEndOfStream", "HttpConnectionClosing", "HttpBodyReadFailed", "ReadFailed" },
            .short_en = "Connection dropped",
            .short_zh = "连接中断",
            .long_en = "The connection dropped before the reply finished. Press Ctrl+R to retry.",
            .long_zh = "回复尚未结束连接就中断了，按 Ctrl+R 重试。",
        },
        .{
            .names = &.{"Unauthorized"},
            .short_en = "API key rejected",
            .short_zh = "密钥被拒绝",
            .long_en = "The server rejected the API key. Update it in /provider.",
            .long_zh = "服务拒绝了 API 密钥，请在 /provider 更新。",
        },
        .{
            .names = &.{"HttpRateLimited"},
            .short_en = "Rate limited",
            .short_zh = "请求被限流",
            .long_en = "The server is rate limiting requests. Wait a moment, then press Ctrl+R.",
            .long_zh = "服务正在限流，稍候按 Ctrl+R 重试。",
        },
        .{
            .names = &.{"HttpServerError"},
            .short_en = "Server error",
            .short_zh = "服务端错误",
            .long_en = "The model server reported an internal error. Press Ctrl+R to retry.",
            .long_zh = "模型服务内部出错，按 Ctrl+R 重试。",
        },
        .{
            .names = &.{ "InvalidSseJson", "SseFrameTooLarge" },
            .short_en = "Unreadable reply",
            .short_zh = "回复无法解析",
            .long_en = "The server sent a reply zbit cannot read. Try another model or provider.",
            .long_zh = "服务返回了无法解析的内容，请换一个模型或服务商。",
        },
    };
    for (table) |e| {
        for (e.names) |n| {
            if (std.mem.eql(u8, raw, n)) return .{
                .short = if (lang == .en) e.short_en else e.short_zh,
                .long = if (lang == .en) e.long_en else e.long_zh,
            };
        }
    }
    // `HttpUnexpectedStatus (422): detail` keeps its detail in the transcript.
    if (std.mem.startsWith(u8, raw, "HttpUnexpectedStatus")) return .{ .short = lang.text("Request rejected", "请求被拒绝"), .long = "" };
    return null;
}

pub fn utf8DisplayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            cols += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        cols += codepointDisplayWidth(cp);
        i += seq_len;
    }
    return cols;
}

const WrapCodepoint = struct {
    next: usize,
    cp: u21,
    width: usize,
};

/// Decodes one UTF-8 codepoint (falling back to a raw byte) and its display width.
fn nextWrapCodepoint(s: []const u8, pos: usize) WrapCodepoint {
    const seq_len = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
    const next_pos = @min(s.len, pos + seq_len);
    const cp: u21 = if (next_pos - pos == seq_len)
        (std.unicode.utf8Decode(s[pos..next_pos]) catch s[pos])
    else
        s[pos];
    return .{ .next = next_pos, .cp = cp, .width = codepointDisplayWidth(cp) };
}

/// Returns whether a codepoint represents visible non-space word content.
fn isVisibleWordCodepoint(cp: u21, w: usize) bool {
    return cp != ' ' and cp != '\n' and w > 0;
}

/// Tracks whether visible word content appears after any newline in a slice.
fn sliceHasWordAfterNewline(s: []const u8) bool {
    var has_word = false;
    var pos: usize = 0;
    while (pos < s.len) {
        const ch = nextWrapCodepoint(s, pos);
        if (ch.cp == '\n') {
            has_word = false;
        } else if (isVisibleWordCodepoint(ch.cp, ch.width)) {
            has_word = true;
        }
        pos = ch.next;
    }
    return has_word;
}

pub fn wrapTextToWidth(alloc: std.mem.Allocator, text: []const u8, max_cols: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);

    if (text.len == 0 or max_cols == 0) {
        try out.append(alloc, text);
        return out.toOwnedSlice(alloc);
    }

    var line_start: usize = 0;
    var line_cols: usize = 0;
    var last_space_end: ?usize = null;
    var last_space_start: ?usize = null;
    var line_has_word: bool = false;

    var i: usize = 0;
    while (i < text.len) {
        const ch = nextWrapCodepoint(text, i);
        const next_i = ch.next;
        const cp = ch.cp;
        const w = ch.width;

        if (line_cols + w > max_cols and i > line_start) {
            // Consume a single word-separator space only when visible word content fills the line to max_cols.
            if (text[i] == ' ' and line_cols == max_cols and line_has_word and (last_space_end == null or last_space_end.? != i)) {
                try out.append(alloc, text[line_start..i]);
                line_start = next_i;
                line_cols = 0;
                last_space_start = null;
                last_space_end = null;
                line_has_word = false;
                i = next_i;
                continue;
            }
            if (last_space_start) |sp_start| {
                if (sp_start > line_start) {
                    try out.append(alloc, text[line_start..sp_start]);
                    line_start = last_space_end.?;
                    last_space_start = null;
                    last_space_end = null;
                    line_cols = utf8DisplayWidth(text[line_start..i]);
                    if (line_cols + w > max_cols and i > line_start) {
                        try out.append(alloc, text[line_start..i]);
                        line_start = i;
                        line_cols = w;
                        line_has_word = isVisibleWordCodepoint(cp, w);
                    } else {
                        line_cols += w;
                        line_has_word = sliceHasWordAfterNewline(text[line_start..next_i]);
                    }
                    i = next_i;
                    continue;
                }
            }
            try out.append(alloc, text[line_start..i]);
            line_start = i;
            line_cols = w;
            last_space_start = null;
            last_space_end = null;
            line_has_word = isVisibleWordCodepoint(cp, w);
            i = next_i;
            continue;
        }

        if (text[i] == ' ') {
            last_space_start = i;
            last_space_end = next_i;
        } else if (cp == '\n') {
            line_has_word = false;
        } else if (isVisibleWordCodepoint(cp, w)) {
            line_has_word = true;
        }
        line_cols += w;
        i = next_i;
    }

    if (line_start < text.len) {
        try out.append(alloc, text[line_start..]);
    }
    return out.toOwnedSlice(alloc);
}

pub fn truncateUtf8ToWidth(fa: std.mem.Allocator, text: []const u8, max_cols: usize) ![]const u8 {
    if (utf8DisplayWidth(text) <= max_cols) return text;
    if (max_cols == 0) return "";
    if (max_cols == 1) return "…";
    const budget = max_cols - 1;
    var used: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + seq_len);
        const cp: u21 = if (next_pos - pos == seq_len)
            (std.unicode.utf8Decode(text[pos..next_pos]) catch text[pos])
        else
            text[pos];
        const w = codepointDisplayWidth(cp);
        if (used + w > budget) break;
        used += w;
        pos = next_pos;
    }
    return try fa.print("{s}…", .{text[0..pos]});
}

pub fn prevUtf8Boundary(bytes: []const u8, pos: usize) usize {
    if (pos == 0 or bytes.len == 0) return 0;
    var i: usize = @min(pos, bytes.len) - 1;
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn nextUtf8Boundary(bytes: []const u8, pos: usize) usize {
    if (pos >= bytes.len) return bytes.len;
    const len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 1;
    return @min(bytes.len, pos + len);
}
