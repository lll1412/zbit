//! tui/tests.zig — Unit and 80x24 Vaxis frame-render verification tests for src/tui/*.

const std = @import("std");
const vaxis = @import("vaxis");
const mem_mod = @import("../mem.zig");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");
const rpc = @import("rpc.zig");
const input = @import("input.zig");
const layout = @import("layout.zig");
const render = @import("render.zig");
comptime {
    _ = @import("diff.zig");
    _ = @import("fsm.zig");
}

fn createTestSocketPair() ![2]std.posix.fd_t {
    const native_sock_nonblock = comptime (@import("builtin").os.tag == .linux);
    var fds: [2]std.posix.fd_t = .{ -1, -1 };
    const stype: u32 = if (native_sock_nonblock)
        @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK)
    else
        @intCast(std.posix.SOCK.STREAM);
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, stype, 0, &fds);
    if (std.posix.errno(rc) != .SUCCESS) return error.Unexpected;
    if (comptime !native_sock_nonblock) {
        for (fds) |fd| {
            const fl_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
            if (std.posix.errno(fl_rc) == .SUCCESS) {
                var o_flags: std.posix.O = @bitCast(@as(u32, @intCast(fl_rc)));
                o_flags.NONBLOCK = true;
                _ = std.posix.system.fcntl(fd, std.posix.F.SETFL, @as(c_int, @bitCast(@as(u32, @bitCast(o_flags)))));
            }
        }
    }
    return fds;
}

fn readTestNonBlock(fd: std.posix.fd_t, buf: []u8) []const u8 {
    const n = std.posix.read(fd, buf) catch return "";
    return buf[0..n];
}

const ThemeMode = theme.ThemeMode;
const ViewMode = theme.ViewMode;
const ThemeTokens = theme.ThemeTokens;
const resolveTheme = theme.resolveTheme;
const themeTokens = theme.themeTokens;
const ListViewport = theme.ListViewport;
const Layout = theme.Layout;
const Telemetry = theme.Telemetry;
const Unicode = theme.Unicode;
const DefaultStrings = theme.DefaultStrings;
const nowTuiMs = theme.nowTuiMs;
const sanitizeTerminalText = theme.sanitizeTerminalText;
const isPrintableUnicodeScalar = theme.isPrintableUnicodeScalar;
const isAllowedInlineByte = theme.isAllowedInlineByte;
const isWhitespace = theme.isWhitespace;
const formatCompactTokens = theme.formatCompactTokens;
const formatDurationCompact = theme.formatDurationCompact;
const formatProgressBar = theme.formatProgressBar;
const codepointDisplayWidth = theme.codepointDisplayWidth;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const wrapTextToWidth = theme.wrapTextToWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const prevUtf8Boundary = theme.prevUtf8Boundary;
const nextUtf8Boundary = theme.nextUtf8Boundary;
const LineKind = md_mod.LineKind;
const InlineSpanKind = md_mod.InlineSpanKind;
const InlineStyleFlags = md_mod.InlineStyleFlags;
const InlineSpan = md_mod.InlineSpan;
const isInlineWordByte = md_mod.isInlineWordByte;
const kindFromFlags = md_mod.kindFromFlags;
const findClosingDelimSkippingCode = md_mod.findClosingDelimSkippingCode;
const findClosingItalicStar = md_mod.findClosingItalicStar;
const findClosingItalicUnderscore = md_mod.findClosingItalicUnderscore;
const parseInlineRecursive = md_mod.parseInlineRecursive;
const parseInlineMarkdown = md_mod.parseInlineMarkdown;
const freeWrappedSpanRows = md_mod.freeWrappedSpanRows;
const wrapSpansToWidth = md_mod.wrapSpansToWidth;
const ThinkingSegment = md_mod.ThinkingSegment;
const RenderedLine = md_mod.RenderedLine;
const CodeTokenKind = md_mod.CodeTokenKind;
const CodeToken = md_mod.CodeToken;
const MarkdownStreamState = md_mod.MarkdownStreamState;
const tokenizeCodeLine = md_mod.tokenizeCodeLine;
const isCodeKeyword = md_mod.isCodeKeyword;
const classifyMarkdownLine = md_mod.classifyMarkdownLine;
const hasStarOutsideCode = md_mod.hasStarOutsideCode;
const splitListMarker = md_mod.splitListMarker;
const wrapCodeTokensToWidth = md_mod.wrapCodeTokensToWidth;
const isActivityLineKind = md_mod.isActivityLineKind;
const ActivityRunStats = md_mod.ActivityRunStats;
const accumulateThinkingSeg = md_mod.accumulateThinkingSeg;
const writeActivityTokCount = md_mod.writeActivityTokCount;
const classifyToolCategory = md_mod.classifyToolCategory;
const summarizeActivityRange = md_mod.summarizeActivityRange;
const formatThinkingHeader = md_mod.formatThinkingHeader;
const formatCollapsedActivityHeader = md_mod.formatCollapsedActivityHeader;
const SlashDomain = comp.SlashDomain;
const SlashCommandId = comp.SlashCommandId;
const SlashCommandSpec = comp.SlashCommandSpec;
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const ParsedSlashCommand = comp.ParsedSlashCommand;
const resolveSlashCommand = comp.resolveSlashCommand;
const filterSlashCommands = comp.filterSlashCommands;
const TokenSpan = comp.TokenSpan;
const DeleteDir = comp.DeleteDir;
const findAtomicAtTokenSpan = comp.findAtomicAtTokenSpan;
const deleteComposerAtCursor = comp.deleteComposerAtCursor;
const AtCandidateKind = comp.AtCandidateKind;
const AtCandidate = comp.AtCandidate;
const ActiveAtQuery = comp.ActiveAtQuery;
const findActiveAtQuery = comp.findActiveAtQuery;
const containsCaseInsensitive = comp.containsCaseInsensitive;
const startsWithCaseInsensitive = comp.startsWithCaseInsensitive;
const matchesFuzzySubsequence = comp.matchesFuzzySubsequence;
const filterAtCandidates = comp.filterAtCandidates;
const applyAtCandidate = comp.applyAtCandidate;
const QueueItemMode = comp.QueueItemMode;
const QueueItem = comp.QueueItem;
const QueueActionResult = comp.QueueActionResult;
const RunningQueue = comp.RunningQueue;
const DataPanelTab = comp.DataPanelTab;
const ConfigEditOutcome = comp.ConfigEditOutcome;
const ConfigGroup = comp.ConfigGroup;
const ConfigFieldId = comp.ConfigFieldId;
const ConfigField = comp.ConfigField;
const DataPanelState = comp.DataPanelState;
const enumOptionNames = comp.enumOptionNames;
const defaultConfigFields = comp.defaultConfigFields;
const SlashArgContext = comp.SlashArgContext;
const SlashArgOption = comp.SlashArgOption;
const findActiveSlashArgContext = comp.findActiveSlashArgContext;
const slashCmdHasArgPicker = comp.slashCmdHasArgPicker;
const currentLineBounds = comp.currentLineBounds;
const moveCursorVertical = comp.moveCursorVertical;
const VisualRowKind = state_mod.VisualRowKind;
const DetectedLink = state_mod.DetectedLink;
const LinkHit = state_mod.LinkHit;
const VisibleRowHit = state_mod.VisibleRowHit;
const TrackedJobInfo = state_mod.TrackedJobInfo;
const SessionInfo = state_mod.SessionInfo;
const VisualRow = state_mod.VisualRow;
const TurnVisualMeta = state_mod.TurnVisualMeta;
const VisualRowCacheKey = state_mod.VisualRowCacheKey;
const VisualRowCache = state_mod.VisualRowCache;
const StreamPacer = state_mod.StreamPacer;
const DiscoveredModelInfo = state_mod.DiscoveredModelInfo;
const PendingApproval = state_mod.PendingApproval;
const PendingQuestion = state_mod.PendingQuestion;
const TuiAppState = state_mod.TuiAppState;
const CONFIG_SOURCE_LITERALS = state_mod.CONFIG_SOURCE_LITERALS;
const setFieldOptionByStr = state_mod.setFieldOptionByStr;
const syncViewSubModes = state_mod.syncViewSubModes;
const syncLocalStateFromPanelField = state_mod.syncLocalStateFromPanelField;
const parseCanonicalPermStr = state_mod.parseCanonicalPermStr;
const isSlashPopupOpen = state_mod.isSlashPopupOpen;
const isSlashArgPopupOpen = state_mod.isSlashArgPopupOpen;
const isAtPopupOpen = state_mod.isAtPopupOpen;
const collectSlashArgOptions = state_mod.collectSlashArgOptions;
const flushStreamPacer = state_mod.flushStreamPacer;
const updateLiveStreamTps = state_mod.updateLiveStreamTps;
const insertSanitizedText = state_mod.insertSanitizedText;
const parsePosixTzFixedOffsetSec = state_mod.parsePosixTzFixedOffsetSec;
const parseTzFileAlloc = state_mod.parseTzFileAlloc;
const loadLocalTimezone = state_mod.loadLocalTimezone;
const resolveTzOffsetSeconds = state_mod.resolveTzOffsetSeconds;
const formatEpochLocal = state_mod.formatEpochLocal;
const openUriWithSystemDefault = state_mod.openUriWithSystemDefault;
const hitForMousePos = state_mod.hitForMousePos;
const sendSessionsListRpc = rpc.sendSessionsListRpc;
const sendSessionResumeRpc = rpc.sendSessionResumeRpc;
const sendSessionTurnsRpc = rpc.sendSessionTurnsRpc;
const sendSessionRewindRpc = rpc.sendSessionRewindRpc;
const sendPromptRpc = rpc.sendPromptRpc;
const sendConfigSetRpc = rpc.sendConfigSetRpc;
const sendModelSelectRpc = rpc.sendModelSelectRpc;
const sendApprovalResolveRpc = rpc.sendApprovalResolveRpc;
const sendQuestionRespondRpc = rpc.sendQuestionRespondRpc;
const sendJobsListRpc = rpc.sendJobsListRpc;
const sendJobsKillRpc = rpc.sendJobsKillRpc;
const stepConfigField = rpc.stepConfigField;
const applyProviderPayload = rpc.applyProviderPayload;
const applyConfigPayload = rpc.applyConfigPayload;
const applyModelsPayload = rpc.applyModelsPayload;
const applyJobsListPayload = rpc.applyJobsListPayload;
const applyExtListPayload = rpc.applyExtListPayload;
const applyWorkspaceFilesPayload = rpc.applyWorkspaceFilesPayload;
const applySessionsListPayload = rpc.applySessionsListPayload;
const applySessionResumePayload = rpc.applySessionResumePayload;
const applySessionTurnsPayload = rpc.applySessionTurnsPayload;
const applySessionRewindPayload = rpc.applySessionRewindPayload;
const handleRpcEvent = rpc.handleRpcEvent;
const handleMouseEvent = input.handleMouseEvent;
const handleKeyPress = input.handleKeyPress;
const executeSlashCommand = input.executeSlashCommand;
const makeFoldKey = layout.makeFoldKey;
const hasPathLikeExt = layout.hasPathLikeExt;
const stripLineColSuffix = layout.stripLineColSuffix;
const resolveCandidateTokenUri = layout.resolveCandidateTokenUri;
const trimTokenStartByte = layout.trimTokenStartByte;
const trimTokenEndByte = layout.trimTokenEndByte;
const detectLinksInText = layout.detectLinksInText;
const enrichSpansWithAutoLinks = layout.enrichSpansWithAutoLinks;
const TABLE_PAD_SPACES_ARR = layout.TABLE_PAD_SPACES_ARR;
const TABLE_PAD_SPACES = layout.TABLE_PAD_SPACES;
const FormattedTableRow = layout.FormattedTableRow;
const spansDisplayWidth = layout.spansDisplayWidth;
const appendTruncatedTableCellSpans = layout.appendTruncatedTableCellSpans;
const formatAlignedTableVisuals = layout.formatAlignedTableVisuals;
const isMarkdownTableSeparator = layout.isMarkdownTableSeparator;
const rebuildVisualRowCache = layout.rebuildVisualRowCache;
const rebuildTailRows = layout.rebuildTailRows;
const visualRowAt = layout.visualRowAt;
const renderShimmerText = render.renderShimmerText;
const renderFrame = render.renderFrame;
const renderFrameWithArena = render.renderFrameWithArena;
const renderPopupCounterBadge = render.renderPopupCounterBadge;
const renderHairlineDivider = render.renderHairlineDivider;
const renderApprovalPanel = render.renderApprovalPanel;
const renderQuestionPanel = render.renderQuestionPanel;
const renderTextWithDetectedLinks = render.renderTextWithDetectedLinks;
const renderWrappedSpansRow = render.renderWrappedSpansRow;

const TestRenderHarness = struct {
    alloc: std.mem.Allocator,
    env_map: std.process.Environ.Map,
    vx: vaxis.Vaxis,
    out: std.Io.Writer.Allocating,
    frame_arena: std.heap.ArenaAllocator,
    state: TuiAppState,
    client: serve.Client,

    fn init(alloc: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) !TestRenderHarness {
        var env_map: std.process.Environ.Map = .init(alloc);
        errdefer env_map.deinit();
        var vx = try vaxis.init(io, alloc, &env_map, .{});
        vx.sgr = .legacy;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try vx.resize(alloc, &out.writer, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        return .{
            .alloc = alloc,
            .env_map = env_map,
            .vx = vx,
            .out = out,
            .frame_arena = .init(alloc),
            .state = blk: {
                var st = TuiAppState.init(false);
                st.theme_mode = .dark; // harness asserts dark-palette colors; `system` has dedicated tests
                break :blk st;
            },
            .client = serve.Client.connectFd(alloc, io, -1),
        };
    }

    fn deinit(self: *TestRenderHarness) void {
        self.state.deinit(self.alloc);
        self.vx.deinit(self.alloc, &self.out.writer);
        self.frame_arena.deinit();
        self.out.deinit();
        self.env_map.deinit();
    }

    fn render(self: *TestRenderHarness) !void {
        _ = self.frame_arena.reset(.retain_capacity);
        try renderFrameWithArena(self.alloc, self.frame_arena.allocator(), &self.vx, &self.out.writer, &self.state);
    }
};

fn extractRowText(alloc: std.mem.Allocator, screen: *const vaxis.Screen, row: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var col: u16 = 0;
    while (col < screen.width) {
        const cell = screen.readCell(col, row) orelse {
            col += 1;
            continue;
        };
        const g = if (cell.char.grapheme.len > 0) cell.char.grapheme else " ";
        try buf.appendSlice(alloc, g);
        col += @max(@as(u16, 1), cell.char.width);
    }
    return try buf.toOwnedSlice(alloc);
}

fn findRowContaining(alloc: std.mem.Allocator, screen: *const vaxis.Screen, needle: []const u8) !?u16 {
    var r: u16 = 0;
    while (r < screen.height) : (r += 1) {
        const txt = try extractRowText(alloc, screen, r);
        defer alloc.free(txt);
        if (std.mem.indexOf(u8, txt, needle) != null) return r;
    }
    return null;
}

fn findCellAtText(alloc: std.mem.Allocator, screen: *const vaxis.Screen, row: u16, needle: []const u8) !?vaxis.Cell {
    const txt = try extractRowText(alloc, screen, row);
    defer alloc.free(txt);
    const byte_idx = std.mem.indexOf(u8, txt, needle) orelse return null;
    var col: u16 = 0;
    var cur_byte: usize = 0;
    while (col < screen.width) {
        if (cur_byte == byte_idx) return screen.readCell(col, row);
        const cell = screen.readCell(col, row) orelse break;
        const g = if (cell.char.grapheme.len > 0) cell.char.grapheme else " ";
        cur_byte += g.len;
        col += @max(@as(u16, 1), cell.char.width);
    }
    return null;
}

test "ListViewport.ensureVisible tracks selection across uniform and weighted rows" {
    _ = mem_mod;
    var vp: ListViewport = .{ .selected = 0, .scroll_offset = 0, .total_items = 10 };
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 0), vp.scroll_offset);

    // Move past bottom edge
    vp.selected = 6;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 3), vp.scroll_offset);

    // Move back above top edge
    vp.selected = 1;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 1), vp.scroll_offset);

    // Clamp out-of-bounds selection
    vp.selected = 99;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 9), vp.selected);
    try std.testing.expectEqual(@as(usize, 6), vp.scroll_offset);

    // Weighted heights (expanded tail / CJK wrapped rows)
    const heights = [_]usize{ 1, 2, 3, 1, 2 };
    vp.selected = 3;
    vp.scroll_offset = 0;
    vp.ensureVisibleWeighted(&heights, 4);
    // Rows [0..3] = 1+2+3+1 = 7 > 4 -> scrolls to index 2 (3+1 = 4 <= 4)
    try std.testing.expectEqual(@as(usize, 2), vp.scroll_offset);
}

test "MarkdownStreamState handles incremental headings, lists, code fences, thinking, and syntax tokens" {
    const gpa = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.feedThinking(gpa, "checking store.zig\nline two");
    try md.feedText(gpa, "# Title\n- item one\n```zig\nconst x = 42; // ok\n");
    // Unclosed code fence must remain active with fence_lang == "zig"
    try std.testing.expect(md.in_code_fence);
    try std.testing.expectEqualStrings("zig", md.currentFenceLang());
    try std.testing.expectEqual(LineKind.code_line, md.previewCurrentLine());

    try md.feedText(gpa, "```\nDone.");
    try md.flushPending(gpa);
    try std.testing.expect(!md.in_code_fence);

    try std.testing.expectEqual(LineKind.thinking, md.lines.items[0].kind);
    try std.testing.expectEqual(LineKind.thinking, md.lines.items[1].kind);
    try std.testing.expectEqual(LineKind.heading1, md.lines.items[2].kind);
    try std.testing.expectEqualStrings("Title", md.lines.items[2].text);
    try std.testing.expectEqual(LineKind.bullet_list, md.lines.items[3].kind);
    try std.testing.expectEqual(LineKind.code_fence_open, md.lines.items[4].kind);
    try std.testing.expectEqualStrings("zig", md.lines.items[4].langSlice());
    try std.testing.expectEqual(LineKind.code_line, md.lines.items[5].kind);
    try std.testing.expectEqual(LineKind.code_fence_close, md.lines.items[6].kind);
    try std.testing.expectEqual(LineKind.paragraph, md.lines.items[7].kind);

    var toks: [16]CodeToken = undefined;
    const n = tokenizeCodeLine("const x = \"hi\" // note", &toks);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqual(CodeTokenKind.keyword, toks[0].kind);
    try std.testing.expectEqualStrings("const", toks[0].text);
    try std.testing.expectEqual(CodeTokenKind.comment, toks[n - 1].kind);
}

test "ThemeTokens Warm Obsidian & Alabaster Ink 7 themes, semantic tokens, logoColor, effortColor, permColor/permSoftBg, selectionStyle, and NO_COLOR" {
    const dark = themeTokens(.dark);
    try std.testing.expect(vaxis.Color.eql(dark.bg_canvas, vaxis.Color.rgbFromUint(0x141312)));
    try std.testing.expect(vaxis.Color.eql(dark.bg_input, vaxis.Color.rgbFromUint(0x282522)));
    try std.testing.expect(vaxis.Color.eql(dark.bg_card_header, vaxis.Color.rgbFromUint(0x2D2A26)));
    try std.testing.expect(vaxis.Color.eql(dark.accent, vaxis.Color.rgbFromUint(0xE08B5B)));
    try std.testing.expect(vaxis.Color.eql(dark.accent_alt, vaxis.Color.rgbFromUint(0x8EA6D4)));
    try std.testing.expect(vaxis.Color.eql(dark.border_focus, vaxis.Color.rgbFromUint(0xD98A5F)));
    try std.testing.expect(!vaxis.Color.eql(dark.bg_input, dark.bg_canvas));
    try std.testing.expect(!vaxis.Color.eql(dark.bg_input, dark.bg_surface));
    try std.testing.expect(!vaxis.Color.eql(dark.code_keyword, dark.fg_primary));
    try std.testing.expect(!vaxis.Color.eql(dark.link, dark.fg_primary));
    try std.testing.expect(!dark.thinkingStyle(dark.bg_canvas).dim and dark.thinkingStyle(dark.bg_canvas).italic);

    const light = themeTokens(.light);
    try std.testing.expect(vaxis.Color.eql(light.bg_canvas, vaxis.Color.rgbFromUint(0xF5F2EB)));
    try std.testing.expect(vaxis.Color.eql(light.bg_card, vaxis.Color.rgbFromUint(0xFDFCF9)));
    try std.testing.expect(vaxis.Color.eql(light.bg_input, vaxis.Color.rgbFromUint(0xEAE5DA)));
    try std.testing.expect(vaxis.Color.eql(light.bg_card_header, vaxis.Color.rgbFromUint(0xE4DED2)));
    try std.testing.expect(vaxis.Color.eql(light.accent, vaxis.Color.rgbFromUint(0x9A4414)));
    try std.testing.expect(vaxis.Color.eql(light.accent_alt, vaxis.Color.rgbFromUint(0x416090)));
    try std.testing.expect(!vaxis.Color.eql(light.bg_card, light.bg_canvas));
    try std.testing.expect(!vaxis.Color.eql(light.bg_input, light.bg_surface));
    try std.testing.expect(!vaxis.Color.eql(light.code_keyword, light.fg_primary));
    try std.testing.expect(!vaxis.Color.eql(light.link, light.fg_primary));

    try std.testing.expect(vaxis.Color.eql(themeTokens(.tokyonight).bg_canvas, vaxis.Color.rgbFromUint(0x1A1B26)));
    try std.testing.expect(vaxis.Color.eql(themeTokens(.catppuccin).bg_canvas, vaxis.Color.rgbFromUint(0x1E1E2E)));
    try std.testing.expect(vaxis.Color.eql(themeTokens(.atom_one_light).bg_canvas, vaxis.Color.rgbFromUint(0xFAFAFA)));
    try std.testing.expect(vaxis.Color.eql(themeTokens(.atom_one_dark).bg_canvas, vaxis.Color.rgbFromUint(0x282C34)));

    // Helpers: logoColor, effortColor, permColor, permSoftBg, selectionStyle
    try std.testing.expect(vaxis.Color.eql(dark.logoColor(0, 9), dark.fg_primary));
    try std.testing.expect(vaxis.Color.eql(dark.logoColor(8, 9), dark.accent_alt));
    const mid = dark.logoColor(2, 9);
    try std.testing.expect(!vaxis.Color.eql(mid, dark.fg_primary) and !vaxis.Color.eql(mid, dark.accent));
    try std.testing.expect(vaxis.Color.eql(dark.effortColor("off"), dark.effort_off));
    try std.testing.expect(vaxis.Color.eql(dark.effortColor("low"), dark.effort_low));
    try std.testing.expect(vaxis.Color.eql(dark.effortColor("medium"), dark.effort_med));
    try std.testing.expect(vaxis.Color.eql(dark.effortColor("high"), dark.effort_high));
    try std.testing.expect(vaxis.Color.eql(dark.effortColor("xhigh"), dark.effort_xhigh));
    try std.testing.expect(vaxis.Color.eql(dark.permColor("auto"), dark.fg_primary));
    try std.testing.expect(vaxis.Color.eql(dark.permSoftBg("auto"), dark.bg_card_header));
    try std.testing.expect(vaxis.Color.eql(dark.permColor("full-access"), dark.err));
    try std.testing.expect(vaxis.Color.eql(dark.permSoftBg("full-access"), dark.bg_err_soft));
    try std.testing.expect(vaxis.Color.eql(dark.permColor("ask"), dark.fg_secondary));
    try std.testing.expect(vaxis.Color.eql(dark.permSoftBg("ask"), dark.bg_card_header));
    try std.testing.expect(vaxis.Color.eql(dark.selectionStyle().bg, dark.selection_bg));
    try std.testing.expect(vaxis.Color.eql(dark.selectionStyle().fg, dark.fg_primary));
    try std.testing.expect(vaxis.Color.eql(light.selectionStyle().bg, light.selection_bg));
    try std.testing.expect(vaxis.Color.eql(light.selectionStyle().fg, light.fg_primary));

    const nc = themeTokens(resolveTheme(.dark, true));
    try std.testing.expectEqual(ThemeMode.no_color, nc.mode);
    try std.testing.expect(vaxis.Color.eql(nc.bg_canvas, .default));
    try std.testing.expect(vaxis.Color.eql(nc.bg_card_header, .default));
    try std.testing.expect(vaxis.Color.eql(nc.fg_primary, .default));
    try std.testing.expect(vaxis.Color.eql(nc.accent, .default));
    try std.testing.expect(vaxis.Color.eql(nc.accent_alt, .default));
    try std.testing.expect(vaxis.Color.eql(nc.bg_diff_add, .default));
    try std.testing.expect(vaxis.Color.eql(nc.effort_xhigh, .default));
    try std.testing.expect(vaxis.Color.eql(nc.code_keyword, .default));
    try std.testing.expect(vaxis.Color.eql(nc.link, .default));
    try std.testing.expect(vaxis.Color.eql(nc.logoColor(1, 3), .default));
}

test "21 built-in slash commands, /compact [focus], RunningQueue 3-state, and Command Data Panel" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 21), BUILTIN_SLASH_COMMANDS.len);

    const compact = resolveSlashCommand("/compact preserve exact file paths").?;
    try std.testing.expectEqual(SlashCommandId.compact, compact.spec.id);
    try std.testing.expectEqualStrings("preserve exact file paths", compact.args);

    const effort_alias = resolveSlashCommand("/effort high").?;
    try std.testing.expectEqual(SlashCommandId.thinking, effort_alias.spec.id);
    try std.testing.expectEqualStrings("high", effort_alias.args);

    // 3-state queue
    var q: RunningQueue = .{};
    defer q.deinit(gpa);
    try q.enqueue(gpa, "next task", null);
    try std.testing.expectEqual(QueueItemMode.follow_up, q.items.items[0].mode);
    try std.testing.expectEqual(QueueItemMode.steer, q.cycleSelectedMode().?);
    try std.testing.expectEqual(QueueItemMode.cancel, q.cycleSelectedMode().?);
    try std.testing.expectEqual(QueueActionResult.cancelled, q.activateSelected(gpa));
    try std.testing.expectEqual(@as(usize, 0), q.items.items.len);

    // Command Data Panel: Tab switching, /config <-/-> editing, policy lock, and read-only cursor suppression
    var panel = DataPanelState.init();
    panel.openTab(.config);
    try std.testing.expect(panel.rendersSelectionCursor());
    // Select tui.theme and cycle all 7 themes: system -> dark -> light -> tokyonight -> catppuccin -> atom_one_light -> atom_one_dark -> system
    panel.config_vp.selected = ConfigFieldId.theme.idx();
    try std.testing.expectEqual(ThemeMode.system, panel.currentTheme());
    const expected_cycle = [_]ThemeMode{ .dark, .light, .tokyonight, .catppuccin, .atom_one_light, .atom_one_dark, .system };
    for (expected_cycle) |want_theme| {
        try std.testing.expectEqual(ConfigEditOutcome.theme_changed, panel.editSelectedConfig(1));
        try std.testing.expectEqual(want_theme, panel.currentTheme());
    }
    // Select locked field -> rejected with -32003 notice
    panel.config_vp.selected = ConfigFieldId.permission_mode.idx();
    panel.fieldPtr(.permission_mode).locked = true;
    try std.testing.expectEqual(ConfigEditOutcome.policy_locked, panel.editSelectedConfig(1));
    try std.testing.expect(std.mem.indexOf(u8, panel.statusSlot(), "-32003") != null);
    // Switch to read-only context tab -> no selection cursor rendered
    panel.nextTab();
    try std.testing.expectEqual(DataPanelTab.context, panel.tab);
    try std.testing.expect(!panel.rendersSelectionCursor());
}

test "findAtomicAtTokenSpan and atomic @<skill|file> deletion" {
    const gpa = std.testing.allocator;

    // Backspace right after trailing space deletes `@zig-017-style ` atomically
    const s1 = "use @zig-017-style please";
    const span_bs = findAtomicAtTokenSpan(s1, 19, .backspace).?;
    try std.testing.expectEqual(@as(usize, 4), span_bs.start);
    try std.testing.expectEqual(@as(usize, 19), span_bs.end);

    // Delete at `@` deletes `@src/serve.zig ` atomically
    const s2 = "check @src/serve.zig now";
    const span_del = findAtomicAtTokenSpan(s2, 6, .delete).?;
    try std.testing.expectEqual(@as(usize, 6), span_del.start);
    try std.testing.expectEqual(@as(usize, 21), span_del.end);

    // Embedded email address is NOT treated as @token
    try std.testing.expectEqual(@as(?TokenSpan, null), findAtomicAtTokenSpan("a@b.com", 4, .backspace));

    // Composer integration: popup closed -> atomic delete; popup open -> single char delete
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "hi @skill ");
    var cur: usize = buf.items.len;
    try std.testing.expect(deleteComposerAtCursor(&buf, &cur, .backspace, false));
    try std.testing.expectEqualStrings("hi ", buf.items);
    try std.testing.expectEqual(@as(usize, 3), cur);

    try buf.appendSlice(gpa, "@abc");
    cur = buf.items.len;
    try std.testing.expect(deleteComposerAtCursor(&buf, &cur, .backspace, true));
    try std.testing.expectEqualStrings("hi @ab", buf.items);
}

test "sanitizeTerminalText strips dangerous CSI and OSC terminal escapes" {
    const gpa = std.testing.allocator;
    const dirty = "hello \x1b[31mred\x1b[0m \x1b]0;FAKE_TITLE\x07world\r\n!";
    const clean = try sanitizeTerminalText(gpa, dirty);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("hello red world\n!", clean);
}

test "Tab completes every builtin with exactly one space and the cursor after it" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |focus| {
        var h = try TestRenderHarness.init(gpa, std.testing.io, 100, 30);
        defer h.deinit();
        h.state.focus_layout = focus;
        h.state.active_supports_reasoning = true;
        for (BUILTIN_SLASH_COMMANDS) |spec| {
            const name = if (focus and spec.id == .fork) "rewind" else spec.name;
            const expected = try gpa.print("/{s} ", .{name});
            defer gpa.free(expected);
            try state_mod.insertSanitizedText(gpa, &h.state, expected[0 .. expected.len - 1]);
            try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.tab });
            try std.testing.expectEqualStrings(expected, h.state.composer.items);
            try std.testing.expectEqual(expected.len, h.state.cursor);
            try std.testing.expect(!h.state.should_quit and !h.state.isModalOpen());
            try std.testing.expect(!isSlashPopupOpen(&h.state));
            try std.testing.expectEqual(slashCmdHasArgPicker(spec.id), state_mod.isSlashArgPopupOpen(&h.state));
            h.state.clearComposerDraft(gpa);
        }
    }
}

test "slash command popup filtering, Tab completion, Enter execution, and Ctrl+P toggle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    try state.composer.appendSlice(gpa, "/co");
    state.cursor = state.composer.items.len;
    try std.testing.expect(isSlashPopupOpen(&state));

    var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
    const n = filterSlashCommands(state.composer.items, &matches);
    const expected = [_]SlashCommandId{ .compact, .config, .context, .copy, .reconcile };
    try std.testing.expectEqual(expected.len, n);
    for (expected, matches[0..n]) |id, spec| try std.testing.expectEqual(id, spec.id);

    // Prepare dummy Vaxis & Client (not used by Ctrl+P or /config panel opening)
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);

    var client = serve.Client.connectFd(gpa, io, -1);

    // Select the second result and complete it even before the first render.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/config ", state.composer.items);

    // Enter executes /config and opens the Command Data Panel
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.panel.open);
    try std.testing.expectEqual(DataPanelTab.config, state.panel.tab);

    // Ctrl+P toggles panel closed, then open again
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(!state.panel.open);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(state.panel.open);
}

test "TUI provider/models RPC hydration, model cycling, effort clamping, and /model refresh" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);

    // 1. Hydrate provider/get response
    state.req_provider_get = 10;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"base_url\":\"https://api.example.com/v1\",\"has_api_key\":true,\"model\":\"gpt-4o-mini\",\"effort\":\"off\",\"context_window\":128000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":false}}");
    try std.testing.expectEqualStrings("https://api.example.com/v1", state.activeBaseUrl());
    try std.testing.expect(state.has_api_key);
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try std.testing.expectEqualStrings("off", state.activeEffortStr());

    // 2. Hydrate models/list response with 2 distinct models
    state.req_models_list = 11;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"active_model\":\"gpt-4o-mini\",\"active_effort\":\"off\",\"models\":[{\"id\":\"gpt-4o-mini\",\"context_window\":128000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":false,\"discovered\":true},{\"id\":\"o3-mini\",\"context_window\":200000,\"max_output_tokens\":16384,\"supports_vision\":false,\"supports_reasoning\":true,\"discovered\":true}]}}");
    try std.testing.expectEqual(@as(usize, 2), state.models.items.len);

    // Effort locked to off when on non-reasoning gpt-4o-mini
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'e', .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("off", state.activeEffortStr());

    // Open Config panel and cycle model -> o3-mini (enables reasoning & updates caps)
    state.panel.openTab(.config);
    state.panel.config_vp.selected = ConfigFieldId.model.idx();
    // A8: Left/Right never change the model row; only the Enter picker does.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.left });
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try std.testing.expect(std.mem.indexOf(u8, state.notice(), "Enter") != null);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.cfg_picker != null);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(state.cfg_picker == null);
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.cfg_picker == null);
    try std.testing.expectEqualStrings("model → o3-mini", state.notice());
    try std.testing.expectEqualStrings("o3-mini", state.activeModel());
    try std.testing.expect(state.active_supports_reasoning);
    try std.testing.expect(!state.active_supports_vision);
    try std.testing.expectEqualStrings("high", state.activeEffortStr());

    // Editing an address does not alter the live provider before testing and selection.
    state.panel.config_vp.selected = ConfigFieldId.provider_base_url.idx();
    const original = try gpa.dupe(u8, state.activeBaseUrl());
    defer gpa.free(original);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.provider_setup == .address);
    state.connection.address.clearRetainingCapacity();
    try state.connection.address.appendSlice(gpa, "http://127.0.0.1:9000/v1");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.provider_setup == .key);
    try std.testing.expectEqualStrings(original, state.activeBaseUrl());
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(state.provider_setup == .configured);

    // /model refresh & /model gpt-4o-mini slash commands
    state.panel.open = false;
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, .{
        .spec = resolveSlashCommand("/model").?.spec,
        .args = "refresh",
    });
    try std.testing.expectEqualStrings("refreshing models", state.notice());
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, .{
        .spec = resolveSlashCommand("/model").?.spec,
        .args = "gpt-4o-mini",
    });
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try std.testing.expectEqualStrings("off", state.activeEffortStr());
}

test "TUI config/get hydrates light theme, permission_mode, and running_queue_mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    try std.testing.expectEqual(ThemeMode.system, state.theme_mode);

    var client = serve.Client.connectFd(gpa, io, -1);
    state.req_config_get = 99;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"tui_theme\":\"light\",\"permission_mode\":\"auto\",\"running_queue_mode\":\"steer\",\"branch_generation\":2}}");

    try std.testing.expectEqual(ThemeMode.light, state.theme_mode);
    try std.testing.expectEqual(ThemeMode.light, state.panel.currentTheme());
    try std.testing.expectEqualStrings("auto", state.panel.currentPerm());
    try std.testing.expectEqual(QueueItemMode.steer, state.queue.default_mode);
    try std.testing.expectEqual(@as(u32, 2), state.branch_generation);

    // Hydrate each of the additional curated themes via config/get
    for ([_]struct { raw: []const u8, mode: ThemeMode }{
        .{ .raw = "tokyonight", .mode = .tokyonight },
        .{ .raw = "catppuccin", .mode = .catppuccin },
        .{ .raw = "atom_one_light", .mode = .atom_one_light },
        .{ .raw = "atom_one_dark", .mode = .atom_one_dark },
    }) |tc| {
        state.req_config_get = 100;
        const msg = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":100,\"result\":{{\"tui_theme\":\"{s}\"}}}}", .{tc.raw});
        defer gpa.free(msg);
        try handleRpcEvent(gpa, &state, &client, msg);
        try std.testing.expectEqual(tc.mode, state.theme_mode);
        try std.testing.expectEqual(tc.mode, state.panel.currentTheme());
    }
}

test "TUI CJK UTF-8 input, backspace/arrow navigation, paste, user message display, and turn_stats telemetry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    var client = serve.Client.connectFd(gpa, io, fds[1]);
    defer client.deinit();

    // 1. Insert Chinese text + fullwidth comma + typo character, then backspace full UTF-8 codepoint
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '你', .text = "你" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '好', .text = "好" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '，', .text = null });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '错', .text = "错" });
    try std.testing.expectEqualStrings("你好，错", state.composer.items);

    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqualStrings("你好，", state.composer.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(state.composer.items));

    // Left arrow moves one whole Chinese char back, insert "说"
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.left });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '说', .text = "说" });
    try std.testing.expectEqualStrings("你好说，", state.composer.items);

    // Paste Chinese string with newline
    try insertSanitizedText(gpa, &state, "世界\n完成");
    try std.testing.expectEqualStrings("你好说世界 完成，", state.composer.items);

    // 2. Sending prompt records .user_message in timeline BEFORE AI text_delta
    try sendPromptRpc(gpa, &client, "你好，测试", &state);
    try std.testing.expect(state.md.lines.items.len >= 2);
    try std.testing.expectEqual(LineKind.user_message, state.md.lines.items[0].kind);
    try std.testing.expectEqualStrings("> 你好，测试", state.md.lines.items[0].text);

    // 3. turn_stats event hydrates prompt_tokens, cached_tokens (cache_n), kv_pct, ctx_pct, and tok_per_sec
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":12000,\"cached_tokens\":0,\"cache_n\":9000,\"completion_tokens\":36,\"elapsed_ms\":250,\"tok_per_sec\":149}}");
    try std.testing.expectEqual(@as(u64, 12000), state.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 9000), state.cached_tokens);
    try std.testing.expectEqual(@as(u32, 75), state.kv_pct);
    try std.testing.expectEqual(@as(u32, 4), state.ctx_pct);
    try std.testing.expectEqual(@as(u32, 149), state.tok_per_sec);

    // 4. Failed done event surfaces error message to both notice and timeline
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"Unauthorized\"}}");
    try std.testing.expect(!state.is_running);
    try std.testing.expectEqualStrings("Unauthorized", state.notice());
    var saw_err = false;
    for (state.md.lines.items) |ln| {
        if (std.mem.indexOf(u8, ln.text, "[error] Unauthorized") != null) saw_err = true;
    }
    try std.testing.expect(saw_err);
}

test "parseInlineMarkdown and CJK wrapTextToWidth preserve UTF-8 boundaries and column limits" {
    const gpa = std.testing.allocator;

    const spans = try parseInlineMarkdown(gpa, "Use `zig` for **fast** *code* and ~~old~~ [doc](https://x.dev)!");
    defer gpa.free(spans);
    // 0: "Use ", 1: code "zig", 2: " for ", 3: bold "fast", 4: " ", 5: italic "code",
    // 6: " and ", 7: strike "old", 8: " ", 9: link_label "doc", 10: link_url "https://x.dev", 11: "!"
    try std.testing.expectEqual(@as(usize, 12), spans.len);
    try std.testing.expectEqual(InlineSpanKind.plain, spans[0].kind);
    try std.testing.expectEqualStrings("Use ", spans[0].text);
    try std.testing.expectEqual(InlineSpanKind.code, spans[1].kind);
    try std.testing.expectEqualStrings("zig", spans[1].text);
    try std.testing.expectEqual(InlineSpanKind.bold, spans[3].kind);
    try std.testing.expectEqualStrings("fast", spans[3].text);
    try std.testing.expectEqual(InlineSpanKind.italic, spans[5].kind);
    try std.testing.expectEqualStrings("code", spans[5].text);
    try std.testing.expectEqual(InlineSpanKind.strike, spans[7].kind);
    try std.testing.expectEqualStrings("old", spans[7].text);
    try std.testing.expectEqual(InlineSpanKind.link_label, spans[9].kind);
    try std.testing.expectEqualStrings("doc", spans[9].text);
    try std.testing.expectEqual(InlineSpanKind.link_url, spans[10].kind);
    try std.testing.expectEqualStrings("https://x.dev", spans[10].text);
    try std.testing.expectEqual(InlineSpanKind.plain, spans[11].kind);
    try std.testing.expectEqualStrings("!", spans[11].text);

    // Unmatched markers fall back safely to plain text without panicking
    const fallback = try parseInlineMarkdown(gpa, "a * b and **unclosed 中文");
    defer gpa.free(fallback);
    try std.testing.expectEqual(@as(usize, 1), fallback.len);
    try std.testing.expectEqual(InlineSpanKind.plain, fallback[0].kind);

    // CJK wide char display width wrapping: max 6 columns wraps every <= 6 cols cleanly
    const cjk = "你好世界测试ABC";
    const wrapped = try wrapTextToWidth(gpa, cjk, 6);
    defer gpa.free(wrapped);
    try std.testing.expect(wrapped.len >= 3);
    for (wrapped) |line| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        try std.testing.expect(utf8DisplayWidth(line) <= 6);
    }
}

fn expectWrappedLines(
    alloc: std.mem.Allocator,
    text: []const u8,
    max_cols: usize,
    expected: []const []const u8,
    enforce_col_limit: bool,
) !void {
    const wrapped = try wrapTextToWidth(alloc, text, max_cols);
    defer alloc.free(wrapped);

    const common = @min(expected.len, wrapped.len);
    for (0..common) |idx| {
        try std.testing.expectEqualStrings(expected[idx], wrapped[idx]);
    }
    try std.testing.expectEqual(expected.len, wrapped.len);

    for (wrapped) |line| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        if (enforce_col_limit and max_cols > 0) {
            try std.testing.expect(utf8DisplayWidth(line) <= max_cols);
        }
    }
}

test "wrapTextToWidth handles full-width word separator, indentation, long words, and UTF-8 boundaries" {
    const gpa = std.testing.allocator;

    // Issue #66: exact-width word followed by a single separator space
    try expectWrappedLines(gpa, "hello world", 5, &.{ "hello", "world" }, true);
    try expectWrappedLines(gpa, "你好 世界", 4, &.{ "你好", "世界" }, true);
    // Controls with spare width on first line
    try expectWrappedLines(gpa, "hello world", 6, &.{ "hello", "world" }, true);
    try expectWrappedLines(gpa, "你好 世界", 5, &.{ "你好", "世界" }, true);

    // Consecutive full-width words and trailing space after full-width word
    try expectWrappedLines(gpa, "hello world hello", 5, &.{ "hello", "world", "hello" }, true);
    try expectWrappedLines(gpa, "你好 世界 你好", 4, &.{ "你好", "世界", "你好" }, true);
    try expectWrappedLines(gpa, "hello ", 5, &.{"hello"}, true);
    try expectWrappedLines(gpa, "你好 ", 4, &.{"你好"}, true);

    // Multiple consecutive spaces: only one separator space is consumed at the wrap boundary
    try expectWrappedLines(gpa, "hello  hi", 5, &.{ "hello", " hi" }, true);
    try expectWrappedLines(gpa, "hello  world", 5, &.{ "hello", " worl", "d" }, true);
    try expectWrappedLines(gpa, "hello  world", 6, &.{ "hello", " world" }, true);
    try expectWrappedLines(gpa, "ab cd ef", 5, &.{ "ab cd", "ef" }, true);

    // Leading indentation and indentation after explicit newline
    try expectWrappedLines(gpa, "  hello", 10, &.{"  hello"}, true);
    try expectWrappedLines(gpa, "  hello world", 10, &.{ "  hello", "world" }, true);
    try expectWrappedLines(gpa, "  hello world", 7, &.{ "  hello", "world" }, true);
    try expectWrappedLines(gpa, "  hello world", 5, &.{ " ", "hello", "world" }, true);
    try expectWrappedLines(gpa, "   x", 2, &.{ " ", " x" }, true);
    try expectWrappedLines(gpa, "\n  hello", 10, &.{"\n  hello"}, true);
    try expectWrappedLines(gpa, "hi\n  hello", 12, &.{"hi\n  hello"}, true);
    try expectWrappedLines(gpa, "\n  hello world", 7, &.{ "\n  hello", "world" }, true);
    try expectWrappedLines(gpa, "a\n  bc def", 8, &.{ "a\n  bc", "def" }, true);

    // Long word splitting across ASCII, CJK, and mixed multi-byte UTF-8 boundaries
    try expectWrappedLines(gpa, "abcdefghij", 4, &.{ "abcd", "efgh", "ij" }, true);
    try expectWrappedLines(gpa, "abcdefghij kl", 5, &.{ "abcde", "fghij", "kl" }, true);
    try expectWrappedLines(gpa, "hello abcdefg", 5, &.{ "hello", "abcde", "fg" }, true);
    try expectWrappedLines(gpa, "hi abcdefg", 5, &.{ "hi", "abcde", "fg" }, true);
    try expectWrappedLines(gpa, "你好世界测试", 5, &.{ "你好", "世界", "测试" }, true);
    try expectWrappedLines(gpa, "你好世界测试", 4, &.{ "你好", "世界", "测试" }, true);
    try expectWrappedLines(gpa, "a你b好🚀c", 4, &.{ "a你b", "好🚀", "c" }, true);
    try expectWrappedLines(gpa, "a你🚀 world", 5, &.{ "a你🚀", "world" }, true);

    // Narrow width (1 col), width 0, and empty text edge cases
    try expectWrappedLines(gpa, "a b", 1, &.{ "a", "b" }, true);
    try expectWrappedLines(gpa, "ab c", 1, &.{ "a", "b", "c" }, true);
    try expectWrappedLines(gpa, "a 界 x", 2, &.{ "a", "界", "x" }, true);
    try expectWrappedLines(gpa, "   x", 1, &.{ " ", " ", " ", "x" }, true);
    try expectWrappedLines(gpa, "    x", 1, &.{ " ", " ", " ", " ", "x" }, true);
    try expectWrappedLines(gpa, "   ", 1, &.{ " ", " ", " " }, true);
    try expectWrappedLines(gpa, "   a b", 1, &.{ " ", " ", " ", "a", "b" }, true);
    try expectWrappedLines(gpa, "a   b", 1, &.{ "a", " ", " ", "b" }, true);
    try expectWrappedLines(gpa, "x   y", 1, &.{ "x", " ", " ", "y" }, true);
    try expectWrappedLines(gpa, "a    b", 1, &.{ "a", " ", " ", " ", "b" }, true);
    try expectWrappedLines(gpa, "a\n  x", 1, &.{ "a\n", " ", " ", "x" }, true);
    try expectWrappedLines(gpa, "\n   x", 1, &.{ "\n", " ", " ", "x" }, true);
    try expectWrappedLines(gpa, "a\u{0301} b", 1, &.{ "a\u{0301}", "b" }, true);
    try expectWrappedLines(gpa, " \u{0301} x", 1, &.{ " \u{0301}", " ", "x" }, true);
    try expectWrappedLines(gpa, "你 好", 1, &.{ "你", " ", "好" }, false);
    try expectWrappedLines(gpa, "你 好", 2, &.{ "你", "好" }, true);
    try expectWrappedLines(gpa, "你 好", 3, &.{ "你", "好" }, true);
    try expectWrappedLines(gpa, "你  好", 1, &.{ "你", " ", " ", "好" }, false);
    try expectWrappedLines(gpa, "你 ", 1, &.{ "你", " " }, false);
    try expectWrappedLines(gpa, "你好 世界", 1, &.{ "你", "好", " ", "世", "界" }, false);
    try expectWrappedLines(gpa, "🚀 x", 1, &.{ "🚀", " ", "x" }, false);
    try expectWrappedLines(gpa, "🚀 x", 2, &.{ "🚀", "x" }, true);
    try expectWrappedLines(gpa, "a 你 好", 1, &.{ "a", "你", " ", "好" }, false);
    try expectWrappedLines(gpa, "", 5, &.{""}, true);
    try expectWrappedLines(gpa, "hello world", 0, &.{"hello world"}, false);
}

test "TUI @ autocomplete, RPC hydration, multi-line composer, history, shortcuts, and approval" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);

    // 1. Hydrate @ candidates from ext/list + workspace/files
    state.req_ext_list = 41;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"skills\":[{\"name\":\"zig-017-style\",\"description\":\"Zig style guide\"}]}}");
    state.req_workspace_files = 42;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"files\":[\"README.md\",\"src/serve.zig\",\"src/main.zig\"]}}");

    try std.testing.expectEqual(@as(usize, 4), state.at_candidates.items.len);

    // Type "check @RE" -> Tab completes to "check @README.md "
    try insertSanitizedText(gpa, &state, "check @RE");
    try std.testing.expect(isAtPopupOpen(&state));
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("check @README.md ", state.composer.items);
    try std.testing.expect(!isAtPopupOpen(&state));

    // Ctrl+W removes "README.md " word, Ctrl+U clears to line start
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'w', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("check ", state.composer.items);
    try insertSanitizedText(gpa, &state, "alpha beta");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'a', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'k', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("", state.composer.items);

    // Multi-line composer via Alt+Enter + Ctrl+U + History Up/Down
    try insertSanitizedText(gpa, &state, "first line");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try insertSanitizedText(gpa, &state, "second line");
    try std.testing.expectEqualStrings("first line\nsecond line", state.composer.items);

    // Up moves inside multi-line composer to line 0
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(state.cursor <= "first line".len);

    // Push prompt history entry directly and recall via Up/Down
    try state.pushHistory(gpa, "prior prompt");
    state.composer.clearRetainingCapacity();
    state.cursor = 0;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("prior prompt", state.composer.items);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqualStrings("", state.composer.items);

    // approval_required event sets pending_approval; P0-01 barrier blocks 'y' until presented_approval_id is rendered;
    // P1-15 keeps pending_approval alive through .submitting until RPC ack clears it.
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var live_client = serve.Client.connectFd(gpa, io, dev_null.handle);
    try handleRpcEvent(gpa, &state, &live_client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":77,\"tool_name\":\"bash\"}}");
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expectEqualStrings("bash", state.pending_approval.?.toolName());
    try handleKeyPress(gpa, &vx, &null_w, &live_client, &state, .{ .codepoint = 'y' });
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.pending, state.pending_approval.?.submit_state);

    state.presented_approval_id = 77;
    try handleKeyPress(gpa, &vx, &null_w, &live_client, &state, .{ .codepoint = 'y' });
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.submitting, state.pending_approval.?.submit_state);
    const ack_id = state.req_approval_resolve.?;
    var ack_buf: [96]u8 = undefined;
    const ack_json = try std.fmt.bufPrint(&ack_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"session_resolved\":true}}}}", .{ack_id});
    try handleRpcEvent(gpa, &state, &live_client, ack_json);
    try std.testing.expect(state.pending_approval == null);
}

test "a growing Chinese paragraph never rewinds to the space after an English word" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "API 这段中文", "API 这段中文正在生成", "API **这段中文正在生成**" }) |text| {
        const spans = try parseInlineMarkdown(gpa, text);
        defer gpa.free(spans);
        const rows = try wrapSpansToWidth(gpa, spans, 12);
        defer freeWrappedSpanRows(gpa, rows);
        if (rows[0].len == 1) {
            try std.testing.expectEqualStrings("API 这段中文", rows[0][0].text);
        } else {
            try std.testing.expectEqualStrings("API ", rows[0][0].text);
            try std.testing.expectEqualStrings("这段中文", rows[0][1].text);
        }
    }
}

test "wrapSpansToWidth preserves inline styles across CJK and ASCII wraps, plus tool blocks and mouse scroll" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. wrapSpansToWidth preserves **bold** and `code` cleanly across soft wrap without leaking delimiters
    const spans = try parseInlineMarkdown(gpa, "这是***斜粗***与**非常长的加粗说明文字**和`code_fn()`以及snake_case_name与_em_");
    defer gpa.free(spans);
    try std.testing.expect(spans[1].kind == .bold_italic);
    var saw_italic_em = false;
    var broke_snake_case = false;
    for (spans) |sp| {
        if (sp.kind == .italic and std.mem.eql(u8, sp.text, "em")) saw_italic_em = true;
        if (sp.kind == .italic and std.mem.eql(u8, sp.text, "case")) broke_snake_case = true;
    }
    try std.testing.expect(saw_italic_em);
    try std.testing.expect(!broke_snake_case);

    const wrows = try wrapSpansToWidth(gpa, spans, 12);
    defer freeWrappedSpanRows(gpa, wrows);
    try std.testing.expect(wrows.len >= 3);
    var saw_wrapped_bold = false;
    for (wrows) |wrow| {
        var row_cols: usize = 0;
        for (wrow) |sp| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(sp.text));
            row_cols += utf8DisplayWidth(sp.text);
            if (sp.kind == .bold) saw_wrapped_bold = true;
        }
        try std.testing.expect(row_cols <= 12);
    }
    try std.testing.expect(saw_wrapped_bold);

    // 2. Structured tool_start -> tool_end replacement + 3-line output cap
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var client = serve.Client.connectFd(gpa, io, -1);

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"name\":\"bash\"}}");
    try std.testing.expectEqual(@as(usize, 1), state.md.lines.items.len);
    try std.testing.expectEqual(LineKind.tool_running, state.md.lines.items[0].kind);

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"name\":\"bash\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\nL5\\nL6\\nL7\\nL8\\nL9\\nL10\"}}");
    try std.testing.expectEqual(LineKind.tool_ok, state.md.lines.items[0].kind);
    try std.testing.expectEqual(@as(usize, 11), state.md.lines.items.len); // tool_ok + all 10 stored output lines (layout caps display)
    try std.testing.expectEqual(LineKind.tool_output, state.md.lines.items[1].kind);
    try std.testing.expectEqual(@as(u32, 10), state.md.lines.items[0].output_total);

    // 3. Mouse wheel_up disengages auto_scroll and wheel_down re-engages auto_scroll at bottom
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    state.last_body_rows = 5;
    state.timeline_vp.total_items = 20;
    state.timeline_vp.scroll_offset = 15;
    state.auto_scroll = true;
    try handleMouseEvent(gpa, &vx, &state, .{ .col = 5, .row = 5, .button = .wheel_up, .mods = .{}, .type = .press });
    try std.testing.expect(!state.auto_scroll);
    try std.testing.expectEqual(@as(usize, 12), state.timeline_vp.scroll_offset);
    try handleMouseEvent(gpa, &vx, &state, .{ .col = 5, .row = 5, .button = .wheel_down, .mods = .{}, .type = .press });
    try std.testing.expect(state.auto_scroll);
    try std.testing.expectEqual(@as(usize, 15), state.timeline_vp.scroll_offset);
}

test "renderFrame: rich Markdown layout, code syntax colors, and aligned table" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 32);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.state.md.appendUserMessage(gpa, "render markdown");
    try h.state.md.feedText(gpa,
        \\# Title One
        \\Paragraph with **bold** and `inline` here.
        \\- Bullet item
        \\> Quote note
        \\```zig
        \\const x = 42;
        \\```
        \\| ColA | ColB |
        \\| --- | --- |
        \\| 1 | 2 |
        \\
    );
    try h.render();

    const screen = &h.vx.screen;
    const h1_row = (try findRowContaining(gpa, screen, "▌ Title One")).?;
    const h1_bar = (try findCellAtText(gpa, screen, h1_row, "▌")).?;
    try std.testing.expectEqual(tokens.accent, h1_bar.style.fg);
    const h1_cell = (try findCellAtText(gpa, screen, h1_row, "Title")).?;
    try std.testing.expect(h1_cell.style.bold);
    try std.testing.expectEqual(tokens.accent, h1_cell.style.fg);

    const p_row = (try findRowContaining(gpa, screen, "Paragraph with bold and inline here.")).?;
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, screen, "**bold**"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, screen, "`inline`"));
    const bold_cell = (try findCellAtText(gpa, screen, p_row, "bold")).?;
    try std.testing.expect(bold_cell.style.bold);
    const code_span_cell = (try findCellAtText(gpa, screen, p_row, "inline")).?;
    try std.testing.expectEqual(tokens.bg_accent_soft, code_span_cell.style.bg);
    try std.testing.expectEqual(tokens.accent, code_span_cell.style.fg);

    try std.testing.expect((try findRowContaining(gpa, screen, "• Bullet item")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "┃ Quote note")) != null);

    const fence_row = (try findRowContaining(gpa, screen, "╭─ zig")).?;
    const fence_cell = (try findCellAtText(gpa, screen, fence_row, "zig")).?;
    try std.testing.expectEqual(tokens.bg_card_header, fence_cell.style.bg);
    try std.testing.expectEqual(tokens.accent, fence_cell.style.fg);
    try std.testing.expect((try findRowContaining(gpa, screen, "1 line")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "╰────────────")) != null);

    const code_row = (try findRowContaining(gpa, screen, "const x = 42;")).?;
    try std.testing.expect((try findRowContaining(gpa, screen, " 1 │ const x = 42;")) != null);
    const kw_cell = (try findCellAtText(gpa, screen, code_row, "const")).?;
    try std.testing.expect(kw_cell.style.bold);
    try std.testing.expectEqual(tokens.code_keyword, kw_cell.style.fg);
    const num_cell = (try findCellAtText(gpa, screen, code_row, "42")).?;
    try std.testing.expectEqual(tokens.code_number, num_cell.style.fg);

    try std.testing.expect((try findRowContaining(gpa, screen, "─┼─")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "ColA │ ColB")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "1    │ 2")) != null);
}

test "renderFrame: tui.view presets (compact/normal/verbose), tool (target) headers, and Ctrl+O removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 28);
    defer h.deinit();
    h.state.md.clock_override_ms = 1000;

    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);
    try h.state.md.appendUserMessage(gpa, "inspect tool");
    try h.state.md.feedThinking(gpa, "secret thought 1\nsecret thought 2\n");
    h.state.md.clock_override_ms = 2400;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":100,\"completion_tokens\":20,\"reasoning_tokens\":31}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"git status\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"git status\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\nL5\"}}");
    try h.state.md.feedText(gpa, "Done.\n");

    // 1. OpenCode compact default: consecutive Thought + bash group into `▸ Used 2 Thought, Shell`; Ctrl+O expands group + details globally
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 2 Thought, Shell")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Activity"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "ran 1 cmd"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "[Ctrl+O]"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "secret thought 1"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "L1"));
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);
    try std.testing.expect(h.state.details_expanded);
    try std.testing.expectEqualStrings("details: expanded", h.state.notice());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "╭ ▾ Used 2 Thought, Shell")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ ◇ Thought · 1.4s · 31 tok")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "secret thought 1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ $ bash git status")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L1")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expect(!h.state.details_expanded);
    try std.testing.expectEqualStrings("details: collapsed", h.state.notice());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 2 Thought, Shell")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "L1"));

    // 2. normal (detailed) preset: shell separates & expands; thinking remains standalone collapsed header
    h.state.clearFoldOverrides();
    syncViewSubModes(&h.state, .normal);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ ◇ Thought · 1.4s · 31 tok")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "╭ ▾ $ bash git status")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L1")) != null);

    // 3. verbose (everything) preset: all thinking + header duration/tok + all 5 tool lines separated & expanded
    syncViewSubModes(&h.state, .verbose);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "╭ ▾ ◇ Thought · 1.4s · 31 tok")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "secret thought 1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "secret thought 2")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L5")) != null);

    // 4. back to compact
    syncViewSubModes(&h.state, .compact);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 2 Thought, Shell")) != null);
}

test "Ctrl+T leaves all turns visible during streaming and after completion with gapped IDs" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 96, 30);
    defer h.deinit();
    try h.state.md.appendUserMessage(gpa, "Earlier");
    try h.state.md.feedText(gpa, "First answer\n");
    try h.state.md.appendUserMessage(gpa, "Next");
    try h.state.md.feedText(gpa, "Second answer\n");
    try h.state.md.appendUserMessage(gpa, "Latest");
    h.state.md.turn_ids.items[0] = 5;
    h.state.md.turn_ids.items[1] = 9;
    h.state.md.turn_ids.items[2] = 12;
    h.state.is_running = true;
    try h.state.md.feedText(gpa, "Latest answer");
    try h.render();
    for ([_]bool{ true, false }) |running| {
        if (!running) {
            try h.state.md.feedText(gpa, " complete\n");
            h.state.is_running = false;
        }
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
        try h.render();
        for ([_][]const u8{ "First answer", "Second answer", "Latest answer" }) |answer| {
            try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, answer)) != null);
        }
        for (h.state.visible_hits[0..h.state.visible_hit_rows]) |hit| try std.testing.expect(hit.fold_key == null);
    }
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Latest answer complete")) != null);
}

test "renderFrame: sticky scrolled user prompt header and unclipped bottom" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "First prompt alpha");
    for (1..26) |idx| {
        var line_buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line_buf, "AlphaLine {d:02}\n", .{idx});
        try h.state.md.feedText(gpa, s);
    }
    try h.state.md.appendUserMessage(gpa, "Second prompt beta");
    for (1..16) |idx| {
        var line_buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line_buf, "BetaLine {d:02}\n", .{idx});
        try h.state.md.feedText(gpa, s);
    }
    try h.state.md.feedText(gpa, "FINAL_LINE_END\n");

    // 1. scroll_offset == 0: row 0 = Top Session Header Bar, row 1 = user_message with Turn #1 badge, no sticky duplicate
    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = 0;
    try h.render();
    const sess_hdr = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(sess_hdr);
    try std.testing.expect(std.mem.indexOf(u8, sess_hdr, "◈ zbit") != null);
    const top_row_one = try extractRowText(gpa, &h.vx.screen, 1);
    defer gpa.free(top_row_one);
    try std.testing.expect(std.mem.indexOf(u8, top_row_one, "┃> First prompt alpha") != null or std.mem.indexOf(u8, top_row_one, "┃ > First prompt alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, top_row_one, "Turn #1") != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "▸ First prompt alpha"));

    // 2. Scrolled into Turn 1 -> sticky Turn #1 header docks at row 1 (below Top Session Header Bar)
    h.state.timeline_vp.scroll_offset = 6;
    try h.render();
    const sticky1 = try extractRowText(gpa, &h.vx.screen, 1);
    defer gpa.free(sticky1);
    try std.testing.expect(std.mem.indexOf(u8, sticky1, "▎ First prompt alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, sticky1, "Turn #1") != null);

    // 3. Scrolled into Turn 2 -> sticky switches to Turn #2 at row 1
    h.state.timeline_vp.scroll_offset = 30;
    try h.render();
    const sticky2 = try extractRowText(gpa, &h.vx.screen, 1);
    defer gpa.free(sticky2);
    try std.testing.expect(std.mem.indexOf(u8, sticky2, "▎ Second prompt beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, sticky2, "Turn #2") != null);

    // 4. Auto-scroll to bottom: sticky Turn #2 shown at row 1 AND FINAL_LINE_END is unclipped
    h.state.auto_scroll = true;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "FINAL_LINE_END")) != null);
    const sticky_bot = try extractRowText(gpa, &h.vx.screen, 1);
    defer gpa.free(sticky_bot);
    try std.testing.expect(std.mem.indexOf(u8, sticky_bot, "Turn #2") != null);
}

test "renderFrame: transparent 3-row composer has top/bottom rules, left > prompt, and collapses on short height" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.render();

    const screen = &h.vx.screen;
    // Row 23 = status bar; rows 20..22 = 3-row transparent ruled composer (top ─, " > " input, bottom ─)
    const bar_txt = try extractRowText(gpa, screen, 23);
    defer gpa.free(bar_txt);
    try std.testing.expect(std.mem.indexOf(u8, bar_txt, "[ASK]") != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_txt, "ctx ") != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_txt, "░░░░") != null);

    const top_rule = try extractRowText(gpa, screen, 20);
    defer gpa.free(top_rule);
    try std.testing.expect(std.mem.indexOf(u8, top_rule, "────") != null);
    const bot_rule = try extractRowText(gpa, screen, 22);
    defer gpa.free(bot_rule);
    try std.testing.expect(std.mem.indexOf(u8, bot_rule, "────") != null);

    const comp_txt = try extractRowText(gpa, screen, 21);
    defer gpa.free(comp_txt);
    try std.testing.expect(std.mem.indexOf(u8, comp_txt, " > ") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, comp_txt, "┃"));
    try std.testing.expect(std.mem.indexOf(u8, comp_txt, "Message zbit") != null);

    const lead_cell = screen.readCell(0, 21).?;
    try std.testing.expectEqual(tokens.bg_canvas, lead_cell.style.bg);
    try std.testing.expectEqualStrings(" ", lead_cell.char.grapheme);
    const chevron_cell = screen.readCell(1, 21).?;
    try std.testing.expectEqualStrings(">", chevron_cell.char.grapheme);
    try std.testing.expectEqual(tokens.accent, chevron_cell.style.fg);
    try std.testing.expectEqual(tokens.bg_canvas, chevron_cell.style.bg);

    // Tiny terminal height (< composer_border_min_height): rules collapse cleanly, 1-row composer stays crisp at row 6
    try h.vx.resize(gpa, &h.out.writer, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    try h.render();
    const tiny_bar = try extractRowText(gpa, &h.vx.screen, 7);
    defer gpa.free(tiny_bar);
    try std.testing.expect(std.mem.indexOf(u8, tiny_bar, "ctx ") != null);
    const tiny_comp_cell = h.vx.screen.readCell(1, 6).?;
    try std.testing.expectEqual(tokens.bg_canvas, tiny_comp_cell.style.bg);
    try std.testing.expectEqualStrings(">", tiny_comp_cell.char.grapheme);
}

test "renderFrame: dark/light theme RGB cells, user > highlight, and no top bar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "hello user");

    // Dark theme
    h.state.theme_mode = .dark;
    try h.render();
    const dark_tokens = themeTokens(.dark);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "zbit · "));

    const u_row_d = (try findRowContaining(gpa, &h.vx.screen, "hello user")).?;
    const u_row_d_txt = try extractRowText(gpa, &h.vx.screen, u_row_d);
    defer gpa.free(u_row_d_txt);
    try std.testing.expect(std.mem.indexOf(u8, u_row_d_txt, "┃") != null);
    const u_cell_d = (try findCellAtText(gpa, &h.vx.screen, u_row_d, "hello")).?;
    try std.testing.expectEqual(dark_tokens.bg_card, u_cell_d.style.bg);
    try std.testing.expectEqual(dark_tokens.bg_canvas, h.vx.screen.readCell(0, 5).?.style.bg);
    try std.testing.expectEqual(dark_tokens.bg_surface, h.vx.screen.readCell(0, 19).?.style.bg);

    // Light theme
    h.state.theme_mode = .light;
    try h.render();
    const light_tokens = themeTokens(.light);
    const u_row_l = (try findRowContaining(gpa, &h.vx.screen, "hello user")).?;
    const u_cell_l = (try findCellAtText(gpa, &h.vx.screen, u_row_l, "hello")).?;
    try std.testing.expectEqual(light_tokens.bg_card, u_cell_l.style.bg);
    try std.testing.expectEqual(light_tokens.fg_primary, u_cell_l.style.fg);
    try std.testing.expectEqual(light_tokens.bg_canvas, h.vx.screen.readCell(0, 5).?.style.bg);
    try std.testing.expectEqual(light_tokens.bg_surface, h.vx.screen.readCell(0, 19).?.style.bg);
}

test "renderFrame: Ctrl+P grouped Config panel exposes tui.view & editable 3-tier permissions and Esc closes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    h.client = serve.Client.connectFd(gpa, io, dev_null.handle);

    // Open Config panel via Ctrl+P
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.panel.open);
    try h.render();

    // Navigate down to `view` -> Appearance group + unified view visible
    var steps: usize = 0;
    while (steps < @backingInt(ConfigFieldId.view)) : (steps += 1) {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▎ Appearance")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "view")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "compact (")) != null);

    // Cycle view compact -> normal -> verbose via Right arrow
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(ViewMode.verbose, h.state.view_mode);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "verbose (")) != null);

    // Move down to permissions and cycle ask -> auto -> full-access cleanly (never locked)
    while (steps < @backingInt(ConfigFieldId.permission_mode)) : (steps += 1) {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▎ Safety")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "ask (")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("auto", h.state.panel.currentPerm());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("full-access", h.state.panel.currentPerm());

    // Esc closes panel cleanly
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.panel.open);
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "1 config"));
}

test "applyConfigPayload hydrates source, locked, tui.view, normalized permissions, and ignores retired aliases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var client = serve.Client.connectFd(gpa, io, -1);

    state.req_config_get = 77;
    try handleRpcEvent(
        gpa,
        &state,
        &client,
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"fields\":[" ++
            "{\"key\":\"tui.theme\",\"group\":\"appearance\",\"label\":\"theme\",\"value\":\"light\",\"options\":[\"dark\",\"light\"],\"source\":\"global\",\"locked\":false}," ++
            "{\"key\":\"tui.view\",\"group\":\"appearance\",\"label\":\"view\",\"value\":\"verbose\",\"options\":[\"compact\",\"normal\",\"verbose\"],\"source\":\"project\",\"locked\":true}," ++
            "{\"key\":\"permission_mode\",\"group\":\"safety\",\"label\":\"permissions\",\"value\":\"full_access\",\"options\":[\"ask\",\"auto\",\"full-access\"],\"source\":\"cli\",\"locked\":false}" ++
            "]}}",
    );

    try std.testing.expectEqual(ThemeMode.light, state.theme_mode);
    try std.testing.expectEqual(ViewMode.verbose, state.view_mode);
    try std.testing.expectEqualStrings("global", state.panel.field(.theme).source);
    try std.testing.expectEqualStrings("project", state.panel.field(.view).source);
    try std.testing.expect(state.panel.field(.view).locked);
    try std.testing.expectEqualStrings("full-access", state.panel.currentPerm());
    try std.testing.expect(!state.panel.field(.permission_mode).locked);

    // Retired legacy keys/aliases must NOT mutate state or silently fall back to ask
    state.req_config_get = 78;
    try handleRpcEvent(
        gpa,
        &state,
        &client,
        "{\"jsonrpc\":\"2.0\",\"id\":78,\"result\":{\"tui_detail_level\":\"compact\",\"permission_mode\":\"accept_edits\"}}",
    );
    try std.testing.expectEqual(ViewMode.verbose, state.view_mode);
    try std.testing.expectEqualStrings("full-access", state.panel.currentPerm());

    // Invalid `/permissions` argument leaves state untouched and sets error notice
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();
    setFieldOptionByStr(h.state.panel.fieldPtr(.permission_mode), "full-access");
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{
        .spec = resolveSlashCommand("/permissions").?.spec,
        .args = "accept-edits",
    });
    try std.testing.expectEqualStrings("full-access", h.state.panel.currentPerm());
    try std.testing.expect(std.mem.indexOf(u8, h.state.notice(), "invalid permission mode") != null);
}

test "MarkdownStreamState matches overlapping tool_start/tool_end by call_id and attaches output per call" {
    const gpa = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.appendToolStartWithId(gpa, "call_a", "read");
    try md.appendToolStartWithId(gpa, "call_b", "read");
    try md.appendToolEndWithId(gpa, "call_a", "read", false, "alpha line");
    try md.appendToolEndWithId(gpa, "call_b", "read", true, "beta error");

    try std.testing.expectEqual(LineKind.tool_ok, md.lines.items[0].kind);
    try std.testing.expectEqualStrings("call_a", md.lines.items[0].callIdSlice());
    try std.testing.expectEqual(LineKind.tool_output, md.lines.items[1].kind);
    try std.testing.expectEqualStrings("alpha line", md.lines.items[1].text);
    try std.testing.expectEqual(LineKind.tool_err, md.lines.items[2].kind);
    try std.testing.expectEqualStrings("call_b", md.lines.items[2].callIdSlice());
    try std.testing.expectEqual(LineKind.tool_output, md.lines.items[3].kind);
    try std.testing.expectEqualStrings("beta error", md.lines.items[3].text);
}

test "thinking duration and token counter distinguish exact zero vs byte fallback and freeze on text/done" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Live streaming estimated fallback (~N tok) and ticking duration
    h.state.md.clock_override_ms = 5000;
    try h.state.md.appendUserMessage(gpa, "think about tokens");
    try h.state.md.feedThinking(gpa, "abcdefgh"); // 8 bytes -> ~2 tok
    h.state.md.clock_override_ms = 5600;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "⠋ Thinking · 0.6s")) != null);
    try std.testing.expect(h.state.shimmer_active.load(.acquire));

    // Advance clock before freeze -> freezes on text arrival
    h.state.md.clock_override_ms = 6200;
    try h.state.md.feedText(gpa, "Final reply");
    try h.state.md.flushPending(gpa);
    h.state.md.clock_override_ms = 9999; // frozen duration must NOT advance to 4.9s
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thought · 1.2s · ~2 tok")) != null);
    try std.testing.expect(!h.state.shimmer_active.load(.acquire));

    // 2. Provider explicit reasoning_tokens = 0 overrides estimate
    h.state.md.clock_override_ms = 10000;
    try h.state.md.appendUserMessage(gpa, "zero tok turn");
    try h.state.md.feedThinking(gpa, "some short thought\n");
    h.state.md.clock_override_ms = 10300;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":20,\"completion_tokens\":5,\"reasoning_tokens\":0}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thought · 0.3s · 0 tok")) != null);
}

test "tui.view presets collapse semantic categories, separate, and expand cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 120, 28);
    defer h.deinit();
    h.state.chrome.sidebar_hidden = true;
    h.state.md.clock_override_ms = 100;

    try h.state.md.appendUserMessage(gpa, "multi-tool activity");
    try h.state.md.feedThinking(gpa, "plan reads and edits\n");
    h.state.md.clock_override_ms = 1200;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":50,\"completion_tokens\":10,\"reasoning_tokens\":15}}");
    for ([_][]const u8{ "bash", "bash", "read", "edit", "grep", "bash" }) |tname| {
        const is_err = std.mem.eql(u8, tname, "bash");
        try h.state.md.appendToolStart(gpa, tname);
        try h.state.md.appendToolEnd(gpa, tname, is_err and false, "ok");
    }
    try h.state.md.appendToolStart(gpa, "job");
    try h.state.md.appendToolEnd(gpa, "job", true, "boom");
    try h.state.md.feedText(gpa, "All done.\n");

    // 1. Default OpenCode compact: multi-item run groups cleanly into `▸ Used 8 Thought, Shell, Read, Edit, Grep`
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 8 Thought, Shell, Read, Edit, Grep")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "ran 4 cmds"));

    // 2. normal (detailed): Thought/Read/Grep remain compact; Shell & Edit separate and expand cleanly
    syncViewSubModes(&h.state, .normal);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ ◇ Thought · 1.1s · 15 tok")) != null);
    const read_row_n = (try findRowContaining(gpa, &h.vx.screen, "• read")).?;
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, read_row_n, "0.0s")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "& job")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "boom")) != null);

    // 3. verbose (everything): shows thinking body and all separate tool outputs
    syncViewSubModes(&h.state, .verbose);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "plan reads and edits")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "boom")) != null);
}

test "RGB shimmer sweeps active header when enabled and respects NO_COLOR and shimmer=false" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Shimmer ON in dark mode: produces varied RGB cell fg across active header text cols
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();
    h.state.md.clock_override_ms = 1000;
    try h.state.md.appendUserMessage(gpa, "shimmer");
    try h.state.md.feedThinking(gpa, "active stream");
    h.state.shimmer_phase = 2;
    try h.render();
    const srow = (try findRowContaining(gpa, &h.vx.screen, "⠹ Thinking")).?;
    const c_a = h.vx.screen.readCell(4, srow).?;
    const c_b = h.vx.screen.readCell(6, srow).?;
    try std.testing.expect(!std.meta.eql(c_a.style.fg, c_b.style.fg));

    // 2. shimmer_enabled = false disables shimmer wave (uniform text fg, shimmer_active = false)
    h.state.shimmer_enabled = false;
    try h.render();
    try std.testing.expect(!h.state.shimmer_active.load(.acquire));
    const u_a = h.vx.screen.readCell(4, srow).?;
    const u_b = h.vx.screen.readCell(6, srow).?;
    try std.testing.expectEqual(u_a.style.fg, u_b.style.fg);

    // 3. NO_COLOR disables color completely (.default fg)
    var h_nc = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h_nc.deinit();
    h_nc.state.no_color = true;
    h_nc.state.theme_mode = .no_color;
    try h_nc.state.md.appendUserMessage(gpa, "no color");
    try h_nc.state.md.feedThinking(gpa, "active");
    try h_nc.render();
    const nc_row = (try findRowContaining(gpa, &h_nc.vx.screen, "⠋ Thinking")).?;
    const nc_cell = h_nc.vx.screen.readCell(4, nc_row).?;
    try std.testing.expectEqual(vaxis.Color.default, nc_cell.style.fg);
    try std.testing.expect(!h_nc.state.shimmer_active.load(.acquire));
}

test "VisualRowCache hits on scroll, phase updates and Ctrl+T and invalidates on empty-output tool_end, resize, and reset" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "earlier turn");
    try h.state.md.appendUserMessage(gpa, "cache test");
    try h.state.md.appendToolStartWithId(gpa, "c_empty", "read");
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 0), h.state.row_cache.hits);

    // Idle re-render & shimmer phase tick hit cache without rebuild
    h.state.shimmer_phase +%= 1;
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.hits);

    // Empty-output tool_end MUST invalidate cache via committed_generation
    try h.state.md.appendToolEndWithId(gpa, "c_empty", "read", false, "");
    try h.render();
    try std.testing.expectEqual(@as(usize, 2), h.state.row_cache.misses);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "• read")) != null);

    // An unbound key must not rebuild the row cache
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expectEqual(@as(usize, 2), h.state.row_cache.misses);

    // Width resize invalidates cache
    try h.vx.resize(gpa, &h.out.writer, .{ .rows = 24, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    try h.render();
    try std.testing.expectEqual(@as(usize, 3), h.state.row_cache.misses);

    // /new reset invalidates cache cleanly
    h.state.md.reset(gpa);
    try h.render();
    try std.testing.expectEqual(@as(usize, 4), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 0), h.state.row_cache.rows.len);
}

test "mouse click-to-fold only toggles activity details and sets hover pointer shape" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();
    h.state.md.clock_override_ms = 500;

    try h.state.md.appendUserMessage(gpa, "historical prompt");
    try h.state.md.feedThinking(gpa, "inner thought body\n");
    try h.state.md.appendToolStartWithTarget(gpa, "", "read", "src/tui.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "", "read", "src/tui.zig", false, "line one content");
    try h.state.md.feedText(gpa, "Turn reply line\n");
    try h.render();

    // 1. Motion over left outer margin col 0 (< visible_body_x0) must not trigger hover; col inside visible body sets pointer hover; off-target resets
    const grp_row = (try findRowContaining(gpa, &h.vx.screen, "▸ Used 2 Thought, Read")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 0,
        .row = @intCast(grp_row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try std.testing.expect(h.vx.screen.mouse_shape == .default);
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(grp_row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try std.testing.expect(h.vx.screen.mouse_shape == .pointer);

    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = 27,
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try std.testing.expect(h.vx.screen.mouse_shape == .default);

    // 1b. Single left click (.press + .release) expands group revealing child Thinking & read headers
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(grp_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(grp_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ Used 2 Thought, Read")) != null);

    // 2. Single left click on `▸ ◇ Thought` inside group expands thinking directly in 1 click; second click collapses
    const think_row = (try findRowContaining(gpa, &h.vx.screen, "▸ ◇ Thought")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(think_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(think_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ ◇ Thought")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "inner thought body")) != null);
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(think_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(think_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "inner thought body"));

    // 3. Single left click on `▸ • read src/tui.zig` inside group expands tool output in 1 click; second click collapses
    const tool_row = (try findRowContaining(gpa, &h.vx.screen, "read src/tui.zig")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(tool_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(tool_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ • read src/tui.zig")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "line one content")) != null);

    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(tool_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 6,
        .row = @intCast(tool_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ • read src/tui.zig")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "line one content"));

    // Collapse group back cleanly
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(grp_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(grp_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 2 Thought, Read")) != null);

    // 4. A prompt stays passive when another turn starts.
    try h.state.md.appendUserMessage(gpa, "newest turn");
    try h.render();
    const user_row = (try findRowContaining(gpa, &h.vx.screen, "historical prompt")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(user_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(user_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn reply line")) != null);
}

test "auto-link detects URLs and existing workspace files/dirs with OSC 8 and Ctrl+click open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hello.zig", .data = "pub fn main() void {}\n" });
    var ws_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_len = try tmp.dir.realPath(io, &ws_abs_buf);
    const ws_abs = ws_abs_buf[0..ws_len];

    var h = try TestRenderHarness.init(gpa, io, 100, 24);
    defer h.deinit();
    h.state.io_opt = io;
    h.state.setWorkspaceAbs(ws_abs);
    h.state.suppress_system_open_for_test = true;

    try h.state.md.appendUserMessage(gpa, "check docs");
    try h.state.md.feedText(gpa, "Visit https://ziglang.org/docs and edit src/hello.zig or src plus missing/ghost.zig\n");
    try h.render();

    const row = (try findRowContaining(gpa, &h.vx.screen, "ziglang.org")).?;
    const url_cell = (try findCellAtText(gpa, &h.vx.screen, row, "https://ziglang.org/docs")).?;
    try std.testing.expectEqualStrings("https://ziglang.org/docs", url_cell.link.uri);

    const file_cell = (try findCellAtText(gpa, &h.vx.screen, row, "src/hello.zig")).?;
    const exp_uri = try gpa.print("file://{s}/src/hello.zig", .{ws_abs});
    defer gpa.free(exp_uri);
    try std.testing.expectEqualStrings(exp_uri, file_cell.link.uri);

    const ghost_cell = (try findCellAtText(gpa, &h.vx.screen, row, "missing/ghost.zig")).?;
    try std.testing.expectEqualStrings("", ghost_cell.link.uri);

    // Verify Ctrl+click records lastOpenedUri on URL
    const txt = try extractRowText(gpa, &h.vx.screen, row);
    defer gpa.free(txt);
    const url_col: u16 = @intCast(std.mem.indexOf(u8, txt, "https://ziglang.org/docs").?);
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = @intCast(url_col + 2),
        .row = @intCast(row),
        .button = .left,
        .mods = .{ .ctrl = true },
        .type = .press,
    });
    try std.testing.expectEqualStrings("https://ziglang.org/docs", h.state.lastOpenedUri());
}

test "bottom-docked Approval and Escalation panels cover composer cleanly and resolve with deny note" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Escalation event renders bottom-docked panel covering composer (matches Ctrl+P width/docking)
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":42,\"tool_name\":\"bash\",\"args_summary\":\"rm -rf /tmp/outside\",\"is_escalation\":true,\"reason\":\"outside workspace write\"}}",
    );
    try std.testing.expect(h.state.pending_approval != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Escalation Required")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Tool:   bash")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "outside workspace write")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "y allow")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Allow for session"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));
    // Bottom border of panel sits at row 22 (docked directly above row 23 bottom bar)
    const esc_hint_row = (try findRowContaining(gpa, &h.vx.screen, "d note")).?;
    try std.testing.expectEqual(@as(u16, 21), esc_hint_row);

    // Pressing 'a' MUST NOT dismiss an escalation modal
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a' });
    try std.testing.expect(h.state.pending_approval != null);

    // 2. Press 'd', type denial reason, press Enter -> resolves and clears modal
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'd' });
    try std.testing.expect(h.state.pending_approval.?.deny_note_active);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Type denial reason")) != null);
    for ("use read only") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    // P1-15: fd=-1 write failure keeps modal & deny note alive with .failed so user can retry or see error
    try std.testing.expect(h.state.pending_approval != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.failed, h.state.pending_approval.?.submit_state);
    try std.testing.expectEqualStrings("use read only", h.state.pending_approval.?.denyNote());
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_resolved\",\"approval_id\":42}}");
    try std.testing.expect(h.state.pending_approval == null);

    // 3. Standard approval card with 'y' quick accept (submitting -> resolved)
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    h.client = serve.Client.connectFd(gpa, io, dev_null.handle);
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":43,\"tool_name\":\"write\",\"args_summary\":\"foo.zig\",\"is_escalation\":false,\"reason\":\"permission mode ask\"}}",
    );
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Approval Required")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y' });
    try std.testing.expect(h.state.pending_approval != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.submitting, h.state.pending_approval.?.submit_state);
    const ack_id = h.state.req_approval_resolve.?;
    var ack_buf: [96]u8 = undefined;
    const ack_json = try std.fmt.bufPrint(&ack_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"session_resolved\":true}}}}", .{ack_id});
    try handleRpcEvent(gpa, &h.state, &h.client, ack_json);
    try std.testing.expect(h.state.pending_approval == null);
}

test "bottom-docked ask_user_question panel covers composer and supports multi-select & Other" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q9\",\"question\":\"Pick features?\",\"options\":[\"Auth\",\"Cache\"],\"multi_select\":true}}",
    );
    try std.testing.expect(h.state.pending_question != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Question (multi-select)")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[ ] Auth")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Other...")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Space toggle")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Question pending…"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));

    // Toggle first checkbox, navigate to Other..., enter custom text, submit
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ' ' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.pending_question.?.other_active);
    for ("TLS") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "› Other: [TLS|]")) != null);

    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    h.client = serve.Client.connectFd(gpa, io, dev_null.handle);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.pending_question != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.submitting, h.state.pending_question.?.submit_state);
    const qack_id = h.state.req_question_respond.?;
    var qack_buf: [96]u8 = undefined;
    const qack_json = try std.fmt.bufPrint(&qack_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"session_resolved\":true}}}}", .{qack_id});
    try handleRpcEvent(gpa, &h.state, &h.client, qack_json);
    try std.testing.expect(h.state.pending_question == null);
}

test "bottom bar shows cache%, panel hides composer with fixed tabs and stable footer across all tabs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 26);
    defer h.deinit();

    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":1000,\"cached_tokens\":400,\"completion_tokens\":80,\"tok_per_sec\":125}}",
    );
    try h.render();
    const bot = try extractRowText(gpa, &h.vx.screen, 25);
    defer gpa.free(bot);
    try std.testing.expect(std.mem.indexOf(u8, bot, "cache 40%") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bot, "KV "));

    // Verify "Tab/1-6 switch · Esc close" sits at the exact same display column index across all 6 tabs
    var expected_nav_col: ?usize = null;
    for ([_]DataPanelTab{ .config, .context, .jobs, .status, .help, .timeline }) |tab| {
        h.state.panel.openTab(tab);
        try h.render();
        const nav_row = (try findRowContaining(gpa, &h.vx.screen, "Tab/1-6 switch · Esc close")).?;
        const row_txt = try extractRowText(gpa, &h.vx.screen, nav_row);
        defer gpa.free(row_txt);
        const byte_col = std.mem.indexOf(u8, row_txt, "Tab/1-6 switch · Esc close").?;
        const col = utf8DisplayWidth(row_txt[0..byte_col]);
        if (expected_nav_col) |prev| {
            try std.testing.expectEqual(prev, col);
        } else {
            expected_nav_col = col;
        }
    }

    // Transient status message on left keeps right-hand nav hints at exact same display column
    h.state.panel.openTab(.config);
    h.state.panel.setStatusSlot("Config saved");
    try h.render();
    {
        const nav_row = (try findRowContaining(gpa, &h.vx.screen, "Tab/1-6 switch · Esc close")).?;
        const row_txt = try extractRowText(gpa, &h.vx.screen, nav_row);
        defer gpa.free(row_txt);
        try std.testing.expect(std.mem.indexOf(u8, row_txt, "Config saved") != null);
        const byte_col = std.mem.indexOf(u8, row_txt, "Tab/1-6 switch · Esc close").?;
        try std.testing.expectEqual(expected_nav_col.?, utf8DisplayWidth(row_txt[0..byte_col]));
    }

    // Context tab: composer hidden, fixed tab strip, progress bars
    h.state.panel.openTab(.context);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "1 config")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "2 context")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▎ Context & Cache Telemetry")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L0 Pfx")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));

    // Jobs tab: table header & hydrated row
    h.state.req_jobs_list = 88;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":88,\"result\":{\"jobs\":[{\"id\":3,\"pgid\":9001,\"running\":true,\"exit_code\":-1,\"elapsed_ms\":1200,\"label\":\"dev\",\"command\":\"sleep 60\"}]}}",
    );
    h.state.panel.openTab(.jobs);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "PGID")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "9001")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "x kill -pgid")) != null);

    // Status tab: includes read-only wal.fsync_mode=full_barrier
    h.state.panel.openTab(.status);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "wal.fsync_mode=full_barrier")) != null);

    // Help tab: structured non-clipped single-column sections at 80 cols
    h.state.panel.openTab(.help);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▎ Keybindings")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Toggle Config / Data panel")) != null);
}

test "ListViewport, flush popup positioning, 1/N counter, and slash popup wrap-around" {
    var vp: ListViewport = .{ .total_items = 4 };
    vp.moveUpWrap(4);
    try std.testing.expectEqual(@as(usize, 3), vp.selected);
    vp.moveDownWrap(4);
    try std.testing.expectEqual(@as(usize, 0), vp.selected);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // Default placeholder must not advertise newline hints
    try h.render();
    const ph_row = (try findRowContaining(gpa, &h.vx.screen, "Message zbit")).?;
    const ph_txt = try extractRowText(gpa, &h.vx.screen, ph_row);
    defer gpa.free(ph_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, ph_txt, "newline"));

    // Shift+Enter, Alt+Enter, and Ctrl+J all insert newlines into composer
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'j', .mods = .{ .ctrl = true } });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c' });
    try std.testing.expectEqualStrings("a\nb\nc", h.state.composer.items);
    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;

    try h.state.composer.appendSlice(gpa, "/");
    h.state.cursor = h.state.composer.items.len;
    try h.render();

    const mcount = state_mod.CommandMenu.collect(&h.state).len;
    try std.testing.expect(mcount > 1);
    try std.testing.expectEqual(@as(usize, 0), h.state.slash_popup_vp.selected);

    // Rounded popup top border holds 1/N index counter and last item sits inside bottom border flush above composer top rule (row 20)
    var cnt_buf: [24]u8 = undefined;
    const expect_cnt1 = try std.fmt.bufPrint(&cnt_buf, "1/{d}", .{mcount});
    const badge_row = (try findRowContaining(gpa, &h.vx.screen, expect_cnt1)).?;
    const vis_rows = @min(mcount, Layout.slash_popup_max_rows);
    const bot_item_row = badge_row + @as(u16, @intCast(vis_rows));
    // 3-row composer starts at row 20 on an 80x24 screen; popup bottom border is at row 19 -> last popup item sits at row 18
    try std.testing.expectEqual(@as(u16, 18), bot_item_row);

    // Up from 0 wraps to last command and updates badge to N/N
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(mcount - 1, h.state.slash_popup_vp.selected);
    try h.render();
    const expect_cnt_last = try std.fmt.bufPrint(&cnt_buf, "{d}/{d}", .{ mcount, mcount });
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, expect_cnt_last)) != null);

    // Down from last wraps back to 0
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 0), h.state.slash_popup_vp.selected);
}

test "slash argument pickers and /resume hides session ID and shows local TZ timestamp on right" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 24);
    defer h.deinit();
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    h.client = serve.Client.connectFd(gpa, io, dev_null.handle);
    // CST-8 => UTC+8 so 1765411200 (2025-12-11 00:00 UTC) displays as 2025-12-11 08:00
    h.state.local_tz_fixed_offset = parsePosixTzFixedOffsetSec("CST-8");
    try std.testing.expectEqual(@as(?i32, 8 * 3600), h.state.local_tz_fixed_offset);

    // Hydrate /models/list and /session/list responses
    h.state.req_models_list = 41;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"models\":[{\"id\":\"qwen-35b\",\"context_window\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supports_reasoning\":true,\"default_effort\":\"high\"},{\"id\":\"qwen-27b\",\"context_window\":131072,\"max_output_tokens\":16384,\"supports_vision\":false,\"supports_reasoning\":true,\"default_effort\":\"medium\"}]}}",
    );
    h.state.req_sessions_list = 42;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"sessions\":[{\"id\":\"s_1765411200_405233\",\"title\":\"previous bugfix session\",\"turns\":2,\"updated_sec\":1765411200,\"is_current\":false}]}}",
    );

    // 1. `/model ` opens argument picker listing both models + refresh, Enter selects qwen-27b
    try h.state.composer.appendSlice(gpa, "/model ");
    h.state.cursor = h.state.composer.items.len;
    try std.testing.expect(isSlashArgPopupOpen(&h.state));
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "qwen-27b")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 1), h.state.slash_arg_vp.selected);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("qwen-27b", h.state.activeModel());
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);

    // 2. `/thinking `, `/permissions `, `/theme ` open pickers
    for ([_][]const u8{ "/thinking ", "/permissions ", "/theme " }) |prefix| {
        h.state.composer.clearRetainingCapacity();
        try h.state.composer.appendSlice(gpa, prefix);
        h.state.cursor = h.state.composer.items.len;
        try std.testing.expect(isSlashArgPopupOpen(&h.state));
        try h.render();
    }

    // 3. `/resume ` hides session ID (`405233`), shows title on left & local-TZ time on right, and handles resume RPC error visibly
    h.state.composer.clearRetainingCapacity();
    try h.state.composer.appendSlice(gpa, "/resume ");
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    const res_row = (try findRowContaining(gpa, &h.vx.screen, "previous bugfix session")).?;
    const res_txt = try extractRowText(gpa, &h.vx.screen, res_row);
    defer gpa.free(res_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, res_txt, "405233"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, res_txt, "turns"));
    const title_col = std.mem.indexOf(u8, res_txt, "previous bugfix session").?;
    const time_col = std.mem.indexOf(u8, res_txt, "2025-12-11 08:00").?;
    try std.testing.expect(time_col > title_col + 20);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("resuming session", h.state.notice());
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);

    // Verify RPC error on session/resume is surfaced visibly rather than silently dropped
    h.state.req_session_resume = 99;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"id\":99,\"error\":{\"code\":-32003,\"message\":\"session is locked by another process\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "session is locked")) != null);

    // Now verify successful resume response hydrates timeline
    const resume_req: i64 = 43;
    h.state.req_session_resume = resume_req;
    var resp_buf: [512]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(
        &resp_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"s_1765411200_405233\",\"resumed\":true,\"messages\":[{{\"role\":\"user\",\"name\":\"\",\"content\":\"fix the bug\"}},{{\"role\":\"assistant\",\"name\":\"\",\"content\":\"Bug fixed in store.zig\\n\"}}]}}}}",
        .{resume_req},
    );
    try handleRpcEvent(gpa, &h.state, &h.client, resp_json);
    try std.testing.expect(!h.state.is_running);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fix the bug")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Bug fixed in store.zig")) != null);
}

test "StreamPacer smooth UTF-8 CJK draining and immediate flush" {
    const gpa = std.testing.allocator;
    var pacer: StreamPacer = .{};
    defer pacer.deinit(gpa);
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.appendUserMessage(gpa, "你好");
    try pacer.enqueueThinking(gpa, "正在检查文件");
    try pacer.enqueueText(gpa, "完成检查，准备输出第一行。\n第二行内容");
    try std.testing.expect(pacer.hasPending());

    // Step drain preserves valid UTF-8 codepoint boundaries and drains thinking before assistant text
    var steps: usize = 0;
    while (pacer.think_head < pacer.think_buf.items.len and steps < 20) : (steps += 1) {
        try std.testing.expect(try pacer.stepDrain(gpa, &md, false));
    }
    try std.testing.expectEqual(@as(usize, 0), pacer.think_buf.items.len);
    try std.testing.expect(md.thinking_segments.items.len == 1);

    // Next step begins assistant prose without splitting multi-byte UTF-8 sequences
    try std.testing.expect(try pacer.stepDrain(gpa, &md, false));
    try pacer.flushAll(gpa, &md);
    try std.testing.expect(!pacer.hasPending());
    try md.flushPending(gpa);
    try std.testing.expect(std.unicode.utf8ValidateSlice(md.lines.items[md.lines.items.len - 1].text));
}

test "VisualRowCache incremental tail avoids full rebuild during intra-line streaming" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "stream tail perf");
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);

    // Stream 10 intra-line tokens without '\n': committed cache MUST hit while screen updates
    for (0..10) |i| {
        var buf: [16]u8 = undefined;
        const tok = try std.fmt.bufPrint(&buf, "tok{d} ", .{i});
        try h.state.md.feedText(gpa, tok);
        try h.render();
    }
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 10), h.state.row_cache.hits);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "tok9")) != null);

    // Committing newline promotes line and increments misses once
    try h.state.md.feedText(gpa, "end\n");
    try h.render();
    try std.testing.expectEqual(@as(usize, 2), h.state.row_cache.misses);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "tok9 end")) != null);
}

test "nested inline Markdown and styled tables render *这是`test`* and | **k** | *这是`v`* | cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct nested inline spans: `*这是\`test\`*` -> italic "这是" + italic&code "test"
    const s1 = try parseInlineMarkdown(gpa, "*这是`test`*");
    defer gpa.free(s1);
    try std.testing.expectEqual(@as(usize, 2), s1.len);
    try std.testing.expectEqual(InlineSpanKind.italic, s1[0].kind);
    try std.testing.expect(s1[0].flags.italic);
    try std.testing.expectEqual(InlineSpanKind.code, s1[1].kind);
    try std.testing.expect(s1[1].flags.italic and s1[1].flags.code);

    // 2. `* 这是\`test\`*` classified as paragraph (NOT bullet_list), while `* see *em*` stays bullet_list
    try std.testing.expectEqual(LineKind.paragraph, classifyMarkdownLine("* 这是`test`*"));
    try std.testing.expectEqual(LineKind.bullet_list, classifyMarkdownLine("* see *em*"));

    // 3. Rendered frame: both paragraph `* 这是\`test\`*` and table `| **k** | *这是\`v\`* |` render without raw markers
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();
    const tokens = themeTokens(.dark);

    try h.state.md.appendUserMessage(gpa, "nested md");
    try h.state.md.feedText(gpa, "* 这是`test`*\n\n| **Key** | *Value* |\n| --- | --- |\n| **k** | *这是`v`* |\n");
    try h.render();

    const p_row = (try findRowContaining(gpa, &h.vx.screen, "这是test")).?;
    const p_txt = try extractRowText(gpa, &h.vx.screen, p_row);
    defer gpa.free(p_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, p_txt, "*"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, p_txt, "`"));
    const p_code_cell = (try findCellAtText(gpa, &h.vx.screen, p_row, "test")).?;
    try std.testing.expect(p_code_cell.style.italic);
    try std.testing.expectEqual(tokens.bg_accent_soft, p_code_cell.style.bg);

    const t_row = (try findRowContaining(gpa, &h.vx.screen, "这是v")).?;
    const t_txt = try extractRowText(gpa, &h.vx.screen, t_row);
    defer gpa.free(t_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "**"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "*"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "`"));
    const t_k_cell = (try findCellAtText(gpa, &h.vx.screen, t_row, "k")).?;
    try std.testing.expect(t_k_cell.style.bold);
    const t_v_cell = (try findCellAtText(gpa, &h.vx.screen, t_row, "v")).?;
    try std.testing.expect(t_v_cell.style.italic);
    try std.testing.expectEqual(tokens.bg_accent_soft, t_v_cell.style.bg);
}

test "expanded long tool/thinking block renders clickable bottom collapse footer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 28);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "long output");
    try h.state.md.appendToolStartWithTarget(gpa, "c9", "bash", "seq 1 8");
    try h.state.md.appendToolEndWithTarget(gpa, "c9", "bash", "seq 1 8", false, "R1\nR2\nR3\nR4\nR5\nR6\nR7\nR8");
    syncViewSubModes(&h.state, .verbose);
    try h.render();

    const foot_row = (try findRowContaining(gpa, &h.vx.screen, "╰─ Collapse output")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 8,
        .row = @intCast(foot_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 8,
        .row = @intCast(foot_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "R1"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ $ bash seq 1 8")) != null);
}

test "attempt_discarded rolls back partial stream text cleanly and guardrail panel renders steer labels" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Mid-stream partial text + thinking followed by attempt_discarded rolls back cleanly before retry text
    try h.state.md.appendUserMessage(gpa, "hello retry");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"reasoning_delta\",\"reasoning\":\"stale thought\\n\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"stale partial\\n\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"attempt_discarded\",\"attempt_id\":1,\"reason\":\"retryable_http\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"fresh clean reply\\n\"}}");
    try h.render();

    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "stale partial"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "stale thought"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fresh clean reply")) != null);

    // 2. Guardrail approval_required("doom_loop") displays Guardrail title & steer action
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":77,\"tool_name\":\"doom_loop\",\"is_escalation\":true,\"reason\":\"repeated identical tool calls\"}}",
    );
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Loop / Limit Guardrail")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Steer with instruction")) != null);
    h.state.pending_approval = null;
}

test "tui_mouse defaults to true, hydrates via applyConfigPayload, and removed slash stubs resolve null" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    try std.testing.expect(state.mouse_enabled);
    try std.testing.expect(state.applied_mouse_enabled == true);

    const parsed_off = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_mouse\":false}", .{});
    defer parsed_off.deinit();
    applyConfigPayload(&state, parsed_off.value.object);
    try std.testing.expect(!state.mouse_enabled);

    const parsed_on = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_mouse\":true}", .{});
    defer parsed_on.deinit();
    applyConfigPayload(&state, parsed_on.value.object);
    try std.testing.expect(state.mouse_enabled);

    try std.testing.expectEqual(SlashCommandId.reload, resolveSlashCommand("/reload").?.spec.id);
    try std.testing.expect(resolveSlashCommand("/diff") == null);
    try std.testing.expect(resolveSlashCommand("/rename foo") == null);
    try std.testing.expect(resolveSlashCommand("/export out.json") == null);
    try std.testing.expect(resolveSlashCommand("/trust") == null);
}

test "Rewind panel triggers (double-Esc, /rewind, /rewind <turn> --files, invalid arg) and RPC dispatch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Slash command spec exposes [turn] [--files]
    const fork_parsed = resolveSlashCommand("/rewind").?;
    try std.testing.expectEqual(SlashCommandId.fork, fork_parsed.spec.id);
    try std.testing.expectEqualStrings("[turn] [--files]", fork_parsed.spec.args_hint);

    // Connect a real non-blocking socketpair so we can inspect outbound JSON-RPC frames
    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    var rbuf: [2048]u8 = undefined;

    // 2. Single Esc on empty composer arms double-Esc without sending RPC
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.rewind_panel_open);
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

    // Second Esc opens Rewind panel and requests session/turns
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.rewind_panel_open);
    try std.testing.expect(h.state.req_session_turns != null);
    const req1 = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"method\":\"session/turns\"") != null);

    // Esc inside Rewind panel closes it cleanly
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.rewind_panel_open);
    try std.testing.expectEqualStrings("rewind cancelled", h.state.notice());

    // 3. /rewind with no args opens Rewind panel and requests session/turns
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind").?);
    try std.testing.expect(h.state.rewind_panel_open);
    const req2 = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, req2, "\"method\":\"session/turns\"") != null);
    h.state.rewind_panel_open = false;

    // 4. Invalid /rewind args set error notice and send NO RPC
    for ([_][]const u8{ "/rewind abc", "/rewind -1", "/rewind --files", "/rewind 1 --bogus", "/fork 1 2" }) |bad_cmd| {
        try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand(bad_cmd).?);
        try std.testing.expectEqualStrings("usage: /rewind [turn] [--files]", h.state.notice());
        try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));
    }

    // 5. /rewind 1 --files dispatches session/rewind with turn_idx=1 and restore_files=true
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind 1 --files").?);
    try std.testing.expect(h.state.req_session_rewind != null);
    const req3 = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, req3, "\"method\":\"session/rewind\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "\"turn_idx\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "\"restore_files\":true") != null);

    // 6. While state.is_running, /rewind and /rewind 1 are rejected with notice and send NO RPC
    h.state.is_running = true;
    h.state.rewind_panel_open = false;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind").?);
    try std.testing.expect(!h.state.rewind_panel_open);
    try std.testing.expectEqualStrings("cannot rewind while running (Esc to interrupt)", h.state.notice());
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind 1").?);
    try std.testing.expectEqualStrings("cannot rewind while running (Esc to interrupt)", h.state.notice());
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));
    h.state.is_running = false;
}

test "Rewind panel UI renders counter badge, file indicator, pick_mode choice, and hydrates truncated timeline + composer prefill" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // Seed initial 2-turn conversation in timeline
    try h.state.md.appendUserMessage(gpa, "first question");
    try h.state.md.feedText(gpa, "first answer\n");
    try h.state.md.flushPending(gpa);
    try h.state.md.appendUserMessage(gpa, "second question that edited files");
    try h.state.md.feedText(gpa, "second answer\n");
    try h.state.md.flushPending(gpa);
    try h.state.toggleFoldOverride(gpa, 42, false);

    // Open Rewind panel via /rewind and receive session/turns payload
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind").?);
    const turns_req_id = h.state.req_session_turns.?;
    const turns_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turns\":[{{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":2}},{{\"turn_idx\":1,\"prompt\":\"first question\",\"edited_files_after\":2}},{{\"turn_idx\":2,\"prompt\":\"second question that edited files\",\"edited_files_after\":0}}]}}}}",
        .{turns_req_id},
    );
    defer gpa.free(turns_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, turns_resp);

    // Defaults to latest turn < max_turn (turn 1 -> index 1)
    try std.testing.expectEqual(@as(usize, 3), h.state.rewind_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.state.rewind_vp.selected);

    // Render pick_turn panel: covers composer, shows 2/3 badge, file count badge, and stable footer
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "↺ Rewind")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "2/3")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "2 files")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "↑/↓ select · Enter choose · Esc close")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));

    // Press Enter on turn 1 (edited_files_after=2) -> enters pick_mode
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(state_mod.RewindStep.pick_mode, h.state.rewind_step);
    try std.testing.expect(!h.state.rewind_restore_files);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[1] Conversation only")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[2] Conversation + restore files (2)")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "↑/↓ toggle · 1/2/Enter confirm · Esc back")) != null);

    // Down toggles to restore_files=true; Esc returns to pick_turn; Enter re-enters pick_mode; '2' confirms restore_files=true
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(h.state.rewind_restore_files);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(state_mod.RewindStep.pick_turn, h.state.rewind_step);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = '2' });
    try std.testing.expect(!h.state.rewind_panel_open);
    const rw_req_id = h.state.req_session_rewind.?;

    // Drain socket and verify restore_files:true was sent
    var rbuf: [2048]u8 = undefined;
    const sent = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"session/rewind\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"turn_idx\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"restore_files\":true") != null);

    // Deliver session/rewind response -> rebuilds timeline, clears fold overrides, prefills composer, updates notice
    const rw_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"turn_idx\":1,\"restore_files\":true,\"restored_count\":2,\"branch_generation\":3,\"rewound_prompt\":\"second question that edited files\",\"messages\":[{{\"role\":\"user\",\"name\":\"\",\"content\":\"first question\"}},{{\"role\":\"assistant\",\"name\":\"\",\"content\":\"first answer\"}}]}}}}",
        .{rw_req_id},
    );
    defer gpa.free(rw_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, rw_resp);

    try std.testing.expectEqual(@as(u32, 3), h.state.branch_generation);
    try std.testing.expectEqual(@as(usize, 0), h.state.fold_overrides.count());
    try std.testing.expectEqualStrings("second question that edited files", h.state.composer.items);
    try std.testing.expectEqual(h.state.composer.items.len, h.state.cursor);
    try std.testing.expectEqualStrings("rewound to turn 1 + restored 2 file(s)", h.state.notice());

    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "first question")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "first answer")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "second answer"));

    // Direct confirm when edited_files_after == 0 (conversation only) + wrap-around Up/Down + gen notice
    // Also verifies reopening /rewind clears stale rewind_turns and ignores Enter while loading
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind").?);
    try std.testing.expectEqual(@as(usize, 0), h.state.rewind_turns.items.len);
    try std.testing.expect(h.state.req_session_turns != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Loading turn checkpoints")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.rewind_panel_open);
    const turns_req_id2 = h.state.req_session_turns.?;
    const turns_resp2 = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turns\":[{{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":0}},{{\"turn_idx\":1,\"prompt\":\"first question\",\"edited_files_after\":0}}]}}}}",
        .{turns_req_id2},
    );
    defer gpa.free(turns_resp2);
    try handleRpcEvent(gpa, &h.state, &h.client, turns_resp2);
    // Default selected is index 0 (turn 0 < max_turn 1); Up wraps to index 1, Down wraps back to index 0
    try std.testing.expectEqual(@as(usize, 0), h.state.rewind_vp.selected);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 1), h.state.rewind_vp.selected);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 0), h.state.rewind_vp.selected);

    // Enter on Turn 0 with 1 active turn enters confirm_chat step; Esc returns, Enter confirms and dispatches session/rewind
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.rewind_panel_open);
    try std.testing.expectEqual(state_mod.RewindStep.confirm_chat, h.state.rewind_step);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Discard all 1 active turn")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Enter/y confirm clear · Esc/n back")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(state_mod.RewindStep.pick_turn, h.state.rewind_step);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(!h.state.rewind_panel_open);
    const rw_req_id2 = h.state.req_session_rewind.?;
    const rw_resp2 = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"turn_idx\":0,\"restore_files\":false,\"restored_count\":0,\"branch_generation\":4,\"rewound_prompt\":\"first question\",\"messages\":[]}}}}",
        .{rw_req_id2},
    );
    defer gpa.free(rw_resp2);
    try handleRpcEvent(gpa, &h.state, &h.client, rw_resp2);
    try std.testing.expectEqual(@as(u32, 4), h.state.branch_generation);
    try std.testing.expectEqualStrings("first question", h.state.composer.items);
    try std.testing.expectEqualStrings("rewound to turn 0 (gen 4)", h.state.notice());
}

test "applySessionResumePayload renders empty rewound notice, system banner, and /resume detail labels" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Empty resumed session (rewound to turn 0) renders explanatory system banner + 0-active notice
    const sess_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"sessions\":[{\"id\":\"s_1\",\"title\":\"rewound session\",\"turns\":0,\"updated_sec\":1796980000,\"is_current\":false},{\"id\":\"s_2\",\"title\":\"active session\",\"turns\":4,\"updated_sec\":1796980100,\"is_current\":true}]}",
        .{},
    );
    defer sess_parsed.deinit();
    try applySessionsListPayload(gpa, &h.state, sess_parsed.value.object);

    var arg_arena: std.heap.ArenaAllocator = .init(gpa);
    defer arg_arena.deinit();
    const opts = try collectSlashArgOptions(arg_arena.allocator(), &h.state, .{
        .cmd_id = .resume_cmd,
        .cmd_name = "resume",
        .query = "",
    });
    try std.testing.expectEqual(@as(usize, 2), opts.len);
    try std.testing.expectEqualStrings("rewound (0 active)", opts[0].detail);
    try std.testing.expectEqualStrings("4 turns", opts[1].detail);

    const empty_resume = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"resumed\":true,\"session_id\":\"s_1\",\"branch_generation\":4,\"messages\":[]}",
        .{},
    );
    defer empty_resume.deinit();
    try applySessionResumePayload(gpa, &h.state, &h.client, empty_resume.value.object);
    try std.testing.expectEqualStrings("session resumed (0 active)", h.state.notice());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "0 active messages")) != null);

    // 2. System banner inside messages is hydrated cleanly
    const sys_resume = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"resumed\":true,\"session_id\":\"s_2\",\"branch_generation\":0,\"messages\":[{\"role\":\"system\",\"name\":\"\",\"content\":\"[2 earlier message(s) omitted]\"},{\"role\":\"user\",\"name\":\"\",\"content\":\"latest q\"}]}",
        .{},
    );
    defer sys_resume.deinit();
    try applySessionResumePayload(gpa, &h.state, &h.client, sys_resume.value.object);
    try std.testing.expectEqualStrings("session resumed", h.state.notice());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[2 earlier message(s) omitted]")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "latest q")) != null);
}

test "Rewind panel restores abandoned branches on 0-turn session and guards no-op on latest turn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. Rewound session with 0 active turns + 1 abandoned branch defaults to restore item and omits Turn 0
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    const req1 = h.state.req_session_turns.?;
    const resp1 = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turns\":[{{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":0}}],\"branches\":[{{\"restore_seq\":100,\"branch_generation\":0,\"turn_count\":3,\"prompt\":\"review repo again\"}}]}}}}",
        .{req1},
    );
    defer gpa.free(resp1);
    try handleRpcEvent(gpa, &h.state, &h.client, resp1);

    try std.testing.expectEqual(@as(usize, 1), h.state.rewind_turns.items.len);
    try std.testing.expectEqual(state_mod.RewindItemKind.restore_branch, h.state.rewind_turns.items[0].kind);
    try std.testing.expectEqual(@as(usize, 0), h.state.rewind_vp.selected);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "↩ Restore gen 0 (3 turns)")) != null);

    // Enter dispatches session/rewind with restore_seq:100
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(!h.state.rewind_panel_open);
    const rw_req = h.state.req_session_rewind.?;
    var rbuf: [2048]u8 = undefined;
    const sent = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"restore_seq\":100") != null);

    const rw_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"restored_branch\":true,\"restore_seq\":100,\"branch_generation\":5,\"turn_count\":3,\"rewound_prompt\":\"\",\"messages\":[{{\"role\":\"user\",\"name\":\"\",\"content\":\"restored q\"}},{{\"role\":\"assistant\",\"name\":\"\",\"content\":\"restored a\"}}]}}}}",
        .{rw_req},
    );
    defer gpa.free(rw_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, rw_resp);
    try std.testing.expectEqualStrings("restored branch (gen 5, 3 turns)", h.state.notice());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "restored q")) != null);

    // 2. Selecting current latest turn blocks no-op rewind without sending RPC
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/rewind").?);
    const req2 = h.state.req_session_turns.?;
    const resp2 = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turns\":[{{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":0}},{{\"turn_idx\":1,\"prompt\":\"q1\",\"edited_files_after\":0}}],\"branches\":[]}}}}",
        .{req2},
    );
    defer gpa.free(resp2);
    try handleRpcEvent(gpa, &h.state, &h.client, resp2);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 1), h.state.rewind_vp.selected);
    const prev_rw_req = h.state.req_session_rewind;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.rewind_panel_open);
    try std.testing.expectEqual(prev_rw_req, h.state.req_session_rewind);
    try std.testing.expectEqualStrings("already at latest turn (nothing to rewind)", h.state.notice());
}

test "P0 running steer injection (turn/inject), unknown_calls warning, and /reconcile RPC" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. Submitting while running with default_mode == .steer sends turn/inject immediately
    h.state.is_running = true;
    h.state.queue.default_mode = .steer;
    try h.state.composer.appendSlice(gpa, "pivot to tests");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 0), h.state.queue.items.items.len);
    try std.testing.expect(h.state.req_turn_inject != null);

    var rbuf: [4096]u8 = undefined;
    const steer_req = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, steer_req, "\"method\":\"turn/inject\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, steer_req, "\"mode\":\"steer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, steer_req, "\"if_active\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, steer_req, "pivot to tests") != null);

    // 2. Resuming with unknown_calls renders warning banner + Status line, and /reconcile dispatches outcome/reconcile
    h.state.is_running = false;
    const res_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"resumed\":true,\"session_id\":\"s_crash\",\"branch_generation\":0,\"unknown_calls\":[\"call_u1\"],\"messages\":[]}",
        .{},
    );
    defer res_parsed.deinit();
    try applySessionResumePayload(gpa, &h.state, &h.client, res_parsed.value.object);
    try std.testing.expectEqual(@as(usize, 1), h.state.unknown_calls.items.len);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "unresolved tool call")) != null);

    _ = readTestNonBlock(fds[0], &rbuf); // drain session/list sent by applySessionResumePayload
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/reconcile").?);
    try std.testing.expect(h.state.req_outcome_reconcile == null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "call_u1")) != null);
    for ([_]u21{ vaxis.Key.enter, vaxis.Key.escape }) |cp| try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = cp });
    try std.testing.expect(h.state.req_outcome_reconcile == null and h.state.reconcile_review == null);
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/reconcile call_u1 checked").?);
    for ([_]u21{ 'y', vaxis.Key.enter, vaxis.Key.enter }) |cp| try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = cp });
    try std.testing.expect(h.state.req_outcome_reconcile == null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y' });
    try std.testing.expect(h.state.req_outcome_reconcile == null);
    try h.render();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y' });
    const rec_id = h.state.req_outcome_reconcile.?;
    const rec_req = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"method\":\"outcome/reconcile\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"call_id\":\"call_u1\"") != null);

    const rec_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"reconciled\":true,\"remaining_unknown_calls\":[]}}}}",
        .{rec_id},
    );
    defer gpa.free(rec_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, rec_resp);
    try std.testing.expectEqual(@as(usize, 0), h.state.unknown_calls.items.len);
    try std.testing.expectEqualStrings("all tool calls reconciled", h.state.notice());
}

test "P1 copy full reply, /new reset, custom commands, paste routing, rollback, and P1 events/telemetry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 90, 26);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. collectLatestAssistantReplyAlloc gathers full multi-line assistant reply excluding thinking & tool lines
    try h.state.md.appendUserMessage(gpa, "first question");
    try h.state.md.feedText(gpa, "old reply\n");
    try h.state.md.appendUserMessage(gpa, "second question");
    try h.state.md.feedThinking(gpa, "private thought\n");
    try h.state.md.appendToolStartWithTarget(gpa, "c1", "bash", "ls");
    try h.state.md.appendToolEndWithTarget(gpa, "c1", "bash", "ls", true, "err line");
    try h.state.md.feedText(gpa, "Line one\nLine two\n");
    try h.state.md.flushPending(gpa);
    const copied = (try input.collectLatestAssistantReplyAlloc(gpa, &h.state.md)).?;
    defer gpa.free(copied);
    try std.testing.expectEqualStrings("Line one\nLine two", copied);

    // 2. applyExtListPayload loads commands + rules, template expands $ARGUMENTS, slash Enter dispatches prompt, Status renders counts
    const ext_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"skills\":[{\"name\":\"sk1\",\"description\":\"d\"}],\"commands\":[{\"name\":\"review\",\"description\":\"code review\",\"template\":\"Check $ARGUMENTS carefully\"}],\"rules\":[{\"id\":\"r1\",\"point\":\"pre_tool\",\"action\":\"deny\",\"source\":\"project\"}]}",
        .{},
    );
    defer ext_parsed.deinit();
    try applyExtListPayload(gpa, &h.state, ext_parsed.value.object);
    try std.testing.expectEqual(@as(usize, 1), h.state.custom_commands.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.state.loaded_rules.items.len);

    h.state.panel.openTab(.status);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "skills:1 · cmds:1 · rules:1")) != null);
    h.state.panel.open = false;

    try h.state.composer.appendSlice(gpa, "/review src/main.zig");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    var rbuf: [4096]u8 = undefined;
    const turn_req = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, turn_req, "Check src/main.zig carefully") != null);

    // 3. /new preserves queue/branch_generation until matching session/new success reply
    try h.state.queue.enqueue(gpa, "queued work", .follow_up);
    h.state.branch_generation = 4;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/new").?);
    const first_new_id = h.state.req_session_new.?;
    const busy_new = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32011,\"message\":\"busy\"}}}}", .{first_new_id});
    defer gpa.free(busy_new);
    try handleRpcEvent(gpa, &h.state, &h.client, busy_new);
    try std.testing.expectEqual(@as(usize, 1), h.state.queue.items.items.len);
    try std.testing.expectEqual(@as(u32, 4), h.state.branch_generation);

    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/new").?);
    const ok_new_id = h.state.req_session_new.?;
    const ok_new = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_ready\":true,\"branch_generation\":0}}}}", .{ok_new_id});
    defer gpa.free(ok_new);
    try handleRpcEvent(gpa, &h.state, &h.client, ok_new);
    try std.testing.expect(!h.state.is_running);
    try std.testing.expectEqual(@as(usize, 0), h.state.queue.items.items.len);
    try std.testing.expectEqual(@as(u32, 0), h.state.branch_generation);
    _ = readTestNonBlock(fds[0], &rbuf);

    // 4. Paste routes to deny_note_buf and other_buf instead of composer
    h.state.pending_approval = PendingApproval.fromTool(7, "bash");
    h.state.pending_approval.?.deny_note_active = true;
    try insertSanitizedText(gpa, &h.state, "no\nrm");
    try std.testing.expectEqualStrings("no rm", h.state.pending_approval.?.denyNote());
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_resolved\",\"approval_id\":7,\"decision\":\"denied\"}}");
    try std.testing.expect(h.state.pending_approval == null);

    h.state.pending_question = .{ .other_active = true };
    try insertSanitizedText(gpa, &h.state, "custom choice");
    try std.testing.expectEqualStrings("custom choice", h.state.pending_question.?.otherText());
    h.state.pending_question.?.deinit(gpa);
    h.state.pending_question = null;

    // 5. Invalid /thinking & /theme rejected; model/select error rolls back activeModel
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{
        .spec = resolveSlashCommand("/thinking").?.spec,
        .args = "bogus",
    });
    try std.testing.expectEqualStrings("invalid effort (off|low|medium|high|xhigh)", h.state.notice());
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{
        .spec = resolveSlashCommand("/theme").?.spec,
        .args = "neon",
    });
    try std.testing.expectEqualStrings("Unknown theme. Use /theme", h.state.notice());

    // /theme slash arg options expose all 7 curated themes and filter by query
    {
        var th_arena: std.heap.ArenaAllocator = .init(gpa);
        defer th_arena.deinit();
        const all_opts = try collectSlashArgOptions(th_arena.allocator(), &h.state, .{
            .cmd_id = .theme,
            .cmd_name = "theme",
            .query = "",
        });
        try std.testing.expectEqual(@as(usize, 7), all_opts.len);
        const filt_opts = try collectSlashArgOptions(th_arena.allocator(), &h.state, .{
            .cmd_id = .theme,
            .cmd_name = "theme",
            .query = "tokyo",
        });
        try std.testing.expectEqual(@as(usize, 1), filt_opts.len);
        try std.testing.expectEqualStrings("tokyonight", filt_opts[0].value);
        for (all_opts, h.state.panel.field(.theme).options) |opt, name| {
            try std.testing.expectEqualStrings(name, opt.value);
        }
        const atoms = try collectSlashArgOptions(th_arena.allocator(), &h.state, .{
            .cmd_id = .theme,
            .cmd_name = "theme",
            .query = "Atom One",
        });
        try std.testing.expectEqual(2, atoms.len);
        try std.testing.expectEqualStrings("atom_one_light", atoms[0].value);
        try std.testing.expectEqualStrings("atom_one_dark", atoms[1].value);
        try std.testing.expect(ThemeMode.fromStr("no_color") == null);
    }

    h.state.setActiveModelBuf("qwen-35b");
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{
        .spec = resolveSlashCommand("/model").?.spec,
        .args = "bad-model",
    });
    try std.testing.expectEqualStrings("bad-model", h.state.activeModel());
    const ms_err = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602,\"message\":\"unknown model\"}}}}", .{h.state.req_model_select.?});
    defer gpa.free(ms_err);
    try handleRpcEvent(gpa, &h.state, &h.client, ms_err);
    try std.testing.expectEqualStrings("qwen-35b", h.state.activeModel());

    // 6. context_overflow, cache_regression, and session/context_stats telemetry render
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"cache_regression\",\"expected_sha256\":\"abcd\"}}");
    try std.testing.expectEqual(@as(u32, 1), h.state.ctx_telemetry.cache_regressions);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"context_overflow\",\"context_tokens\":260000}}");
    try std.testing.expectEqualStrings("context overflow", h.state.notice());

    h.state.req_context_stats = 555;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":555,\"result\":{\"context_window\":262144,\"reserve_tokens\":16000,\"keep_recent_tokens\":20000,\"l0_a_bytes\":1200,\"l0_b_bytes\":800,\"l0_tools_json_bytes\":400,\"l0_est_tokens\":600,\"l0_prefix_sha256\":\"deadbeef1234\",\"l1_bytes\":3200,\"l1_est_tokens\":800,\"l1_segments\":2,\"l1_message_count\":6,\"total_est_tokens\":1400,\"utilization_pct\":1,\"last_prompt_tokens\":0,\"last_cached_tokens\":0,\"last_cache_n\":0,\"kv_hit_pct\":0,\"cache_regressions\":1,\"prune_count\":2,\"compaction_count\":1,\"unknown_call_count\":0,\"follow_up_queued\":0,\"steer_queued\":0}}",
    );
    h.state.panel.openTab(.context);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "A:1200B + B:800B")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "sha:deadbeef1234")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "6 msgs · 2 segs")) != null);
}

test "Config panel exposes tui.mouse and compaction.enabled and syncs via config/get & config/set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // Flat config/get payload syncs both panel fields and mouse_enabled
    h.state.req_config_get = 901;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":901,\"result\":{\"tui_mouse\":false,\"compaction_enabled\":false}}",
    );
    try std.testing.expect(!h.state.mouse_enabled);
    try std.testing.expectEqualStrings("false", h.state.panel.field(.mouse).value());
    try std.testing.expectEqualStrings("false", h.state.panel.field(.compaction_enabled).value());

    // Open Config panel, navigate to auto compact and mouse, verify rendered labels & config/set RPCs
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.compaction_enabled.idx();
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "auto compact")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("true", h.state.panel.field(.compaction_enabled).value());

    h.state.panel.config_vp.selected = ConfigFieldId.mouse.idx();
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "mouse")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expect(h.state.mouse_enabled);
    try std.testing.expectEqualStrings("true", h.state.panel.field(.mouse).value());

    var rbuf: [4096]u8 = undefined;
    const reqs = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"key\":\"compaction.enabled\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"key\":\"tui.mouse\"") != null);
}

test "TUI multi-provider hydration, Config panel provider cycling, and slash-safe cross-provider /model selection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 100, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    h.state.req_provider_get = 950;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":950,\"result\":{\"id\":\"local\",\"base_url\":\"http://127.0.0.1:3425/v1\",\"has_api_key\":true,\"model\":\"openai/gpt-6.2-astra\",\"effort\":\"high\",\"context_window\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supports_reasoning\":true,\"providers\":[{\"id\":\"deepseek\",\"base_url\":\"https://api.deepseek.com/v1\",\"has_api_key\":true,\"is_active\":false},{\"id\":\"local\",\"base_url\":\"http://127.0.0.1:3425/v1\",\"has_api_key\":true,\"is_active\":true}]}}",
    );
    try std.testing.expectEqualStrings("local", h.state.activeProvider());
    try std.testing.expectEqual(@as(usize, 2), h.state.providers.items.len);

    h.state.req_models_list = 951;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":951,\"result\":{\"active_provider\":\"local\",\"active_model\":\"openai/gpt-6.2-astra\",\"active_effort\":\"high\",\"models\":[{\"id\":\"openai/gpt-6.2-astra\",\"provider_id\":\"local\",\"context_window\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supports_reasoning\":true,\"discovered\":true},{\"id\":\"deepseek-reasoner\",\"provider_id\":\"deepseek\",\"context_window\":131072,\"max_output_tokens\":16384,\"supports_vision\":false,\"supports_reasoning\":true,\"discovered\":true}]}}",
    );
    try std.testing.expectEqual(@as(usize, 2), h.state.models.items.len);

    // /model arg picker lists both provider-bound models with qualified values
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const m_opts = try collectSlashArgOptions(arena.allocator(), &h.state, .{ .cmd_id = .model, .cmd_name = "model", .query = "" });
    try std.testing.expect(m_opts.len >= 2);
    try std.testing.expectEqualStrings("local/openai/gpt-6.2-astra", m_opts[0].value);
    try std.testing.expect(m_opts[0].is_active);
    try std.testing.expectEqualStrings("deepseek/deepseek-reasoner", m_opts[1].value);
    try std.testing.expect(!m_opts[1].is_active);

    // Cycle .provider in Config panel -> switches from local -> deepseek and emits provider/select
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.provider.idx();
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "local")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("local", h.state.activeProvider());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Select provider")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "deepseek")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("deepseek", h.state.activeProvider());
    try std.testing.expectEqualStrings("provider → deepseek", h.state.notice());
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1", h.state.activeBaseUrl());

    // Slash command `/model local/openai/gpt-6.2-astra` switches back to local while preserving `/` in model ID!
    h.state.panel.open = false;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{
        .spec = resolveSlashCommand("/model").?.spec,
        .args = "local/openai/gpt-6.2-astra",
    });
    try std.testing.expectEqualStrings("local", h.state.activeProvider());
    try std.testing.expectEqualStrings("openai/gpt-6.2-astra", h.state.activeModel());

    var rbuf: [4096]u8 = undefined;
    const reqs = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"method\":\"provider/select\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"method\":\"model/select\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"provider\":\"local\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reqs, "\"model\":\"openai/gpt-6.2-astra\"") != null);
}

// ════════════════ Terminal UX: responsive status bar, slash typo guard ════════════════

const planStatusBar = render.planStatusBar;
const StatusMidVariant = render.StatusMidVariant;
const unknownSlashCommandName = comp.unknownSlashCommandName;

fn expectStatusPlanFits(width: u16, plan: render.StatusBarPlan) !void {
    const lw = utf8DisplayWidth(plan.left);
    const rw = utf8DisplayWidth(plan.right);
    const mw = utf8DisplayWidth(plan.mid);
    try std.testing.expect(lw <= width);
    if (rw > 0) {
        try std.testing.expect(plan.right_col + rw <= width);
        try std.testing.expect(lw < plan.right_col); // at least one column between left and right
    }
    if (mw > 0) {
        try std.testing.expect(plan.mid_col >= lw + 1);
        if (rw > 0) try std.testing.expect(plan.mid_col + mw < plan.right_col);
        try std.testing.expect(plan.mid_col + mw <= width);
    }
}

test "planStatusBar degrades by display width without overlapping segments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    const left = [_][]const u8{
        " qwen4/qwen4-35b-a3b · high · auto",
        " qwen4/qwen4-35b-a3b · auto",
        " qwen4/qwen4-35b-a3b",
    };
    const right = [_][]const u8{
        "ctx 3.1k/262k · cache 99% · 468 tok/s ",
        "ctx 3.1k/262k · cache 99% ",
        "ctx 3.1k/262k ",
        "",
    };
    var w: u16 = 20;
    while (w <= 160) : (w += 1) {
        const plan = try planStatusBar(fa, w, &left, &right, &.{});
        try expectStatusPlanFits(w, plan);
        const with_notice = try planStatusBar(fa, w, &left, &right, &.{.{ .text = "Press Ctrl+C again to quit" }});
        try expectStatusPlanFits(w, with_notice);
    }

    // Wide: everything shown, right segment flush with the right edge (display width, not bytes).
    const wide = try planStatusBar(fa, 100, &left, &right, &.{});
    try std.testing.expectEqualStrings(left[0], wide.left);
    try std.testing.expectEqualStrings(right[0], wide.right);
    try std.testing.expectEqual(@as(usize, 100), wide.right_col + utf8DisplayWidth(wide.right));

    // 60 cols: effort dropped before model/permission collide with ctx.
    const mid60 = try planStatusBar(fa, 60, &left, &right, &.{});
    try std.testing.expectEqualStrings(left[1], mid60.left);
    try std.testing.expect(std.mem.startsWith(u8, mid60.right, "ctx "));

    // Transient notice wins over secondary telemetry instead of being truncated.
    const n100 = try planStatusBar(fa, 100, &left, &right, &.{.{ .text = "Press Ctrl+C again to quit" }});
    try std.testing.expectEqualStrings("Press Ctrl+C again to quit", n100.mid);
    const n80 = try planStatusBar(fa, 80, &left, &right, &.{.{ .text = "Press Ctrl+C again to quit" }});
    try std.testing.expectEqualStrings("Press Ctrl+C again to quit", n80.mid);

    // Scroll hint: long form only when nothing must be dropped; short form keeps telemetry.
    const scrolled = [_]StatusMidVariant{
        .{ .text = "↑ scrolled · PgDn/wheel", .max_degrade = 0 },
        .{ .text = "↑ scrolled" },
        .{ .text = "↑" },
    };
    const s80 = try planStatusBar(fa, 80, &left, &right, &scrolled);
    try std.testing.expectEqualStrings("↑ scrolled", s80.mid);
    const s120 = try planStatusBar(fa, 120, &left, &right, &scrolled);
    try std.testing.expectEqualStrings("↑ scrolled · PgDn/wheel", s120.mid);
    try std.testing.expectEqualStrings(right[0], s120.right);

    // Stale (low-priority) notice only uses spare room: never displaces telemetry, never truncated.
    const stale = [_]StatusMidVariant{.{ .text = "models refreshed", .max_degrade = 0 }};
    const st100 = try planStatusBar(fa, 100, &left, &right, &stale);
    try std.testing.expectEqualStrings("models refreshed", st100.mid);
    const st80 = try planStatusBar(fa, 80, &left, &right, &stale);
    try std.testing.expectEqualStrings("", st80.mid);
    try std.testing.expectEqualStrings(right[0], st80.right);

    // Very narrow: truncated model only.
    const tiny = try planStatusBar(fa, 12, &left, &right, &.{});
    try std.testing.expect(utf8DisplayWidth(tiny.left) <= 12);
    try std.testing.expectEqualStrings("", tiny.right);
}

test "renderFrame status bar keeps Ctrl+C quit notice whole at 80 cols and never overlaps at 60" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();
    h.state.setNotice("Press Ctrl+C again to quit");
    try h.render();
    try std.testing.expectEqual(@as(?u16, 23), try findRowContaining(gpa, &h.vx.screen, "Press Ctrl+C again to quit"));

    var h60 = try TestRenderHarness.init(gpa, io, 60, 20);
    defer h60.deinit();
    try h60.render();
    const row = try extractRowText(gpa, &h60.vx.screen, 19);
    defer gpa.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "ctx ") != null);
    // left segment ends before right segment begins (no glued "…ctx")
    const ctx_idx = std.mem.indexOf(u8, row, "ctx ").?;
    try std.testing.expect(ctx_idx > 0 and row[ctx_idx - 1] == ' ');
}

test "unknownSlashCommandName flags typos but never paths, builtins, or aliases" {
    try std.testing.expectEqualStrings("nosuchcmd", unknownSlashCommandName("/nosuchcmd hello").?);
    try std.testing.expectEqualStrings("modle", unknownSlashCommandName("  /modle  ").?);
    try std.testing.expect(unknownSlashCommandName("/model qwen") == null);
    try std.testing.expect(unknownSlashCommandName("/exit") == null); // alias
    try std.testing.expect(unknownSlashCommandName("/etc/hosts 是什么") == null);
    try std.testing.expect(unknownSlashCommandName("/tmp/a.py") == null);
    try std.testing.expect(unknownSlashCommandName("/") == null);
    try std.testing.expect(unknownSlashCommandName("/123") == null);
    try std.testing.expect(unknownSlashCommandName("hello /nosuch") == null);
    try std.testing.expect(unknownSlashCommandName("/运行 seq") == null);
}

test "Enter on an unknown /command keeps the draft and warns; second Enter sends it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // Running turn + follow_up mode: the confirmed send is queued locally (no live socket needed).
    h.state.is_running = true;
    h.state.queue.default_mode = .follow_up;
    try h.state.composer.appendSlice(gpa, "/nosuchcmd hello");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("/nosuchcmd hello", h.state.composer.items);
    try std.testing.expect(std.mem.indexOf(u8, h.state.notice(), "unknown command /nosuchcmd") != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "unknown command /nosuchcmd")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);
    try std.testing.expectEqual(@as(u64, 0), h.state.unknown_slash_confirm_hash);
    try std.testing.expectEqualStrings("queued while running", h.state.notice());
}

test "Help tab lists core compose keys first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 32);
    defer h.deinit();
    h.state.panel.open = true;
    h.state.panel.tab = .help;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▎ Compose")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Shift+Enter")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Interrupt running turn")) != null);
}

test "disarming Ctrl+C / Esc confirmations clears their stale prompt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.ctrl_c_armed);
    try std.testing.expectEqualStrings("Press Ctrl+C again to quit", h.state.notice());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
    try std.testing.expect(!h.state.ctrl_c_armed);
    try std.testing.expectEqualStrings("", h.state.notice());
    try std.testing.expect(!h.state.should_quit);

    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("Press Esc again to rewind", h.state.notice());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b', .text = "b" });
    try std.testing.expectEqualStrings("", h.state.notice());
}

const approval_diff_preview =
    \\{"kind":"diff","path":"src/a.zig","new_file":false,"added":1,"removed":1,"truncated":false,"hunks":[{"old_start":1,"old_lines":3,"new_start":1,"new_lines":3,"lines":[{"op":" ","text":"ctx line"},{"op":"-","text":"const value = compute(a, b);"},{"op":"+","text":"const value = compute(a, c);"},{"op":" ","text":"tail ctx"}]}]}
;

fn approvalEvent(alloc: std.mem.Allocator, id: u64, tool: []const u8, preview: ?[]const u8) ![]u8 {
    return alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"type\":\"approval_required\",\"approval_id\":{d},\"tool_name\":\"{s}\",\"args_summary\":\"x\"{s}{s}}}}}", .{
        id,
        tool,
        if (preview != null) ",\"preview\":" else "",
        preview orelse "",
    });
}

test "approval panel: diff preview, t/f keys, fullscreen scroll and leave" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();
    const ev = try approvalEvent(gpa, 9, "edit", approval_diff_preview);
    defer gpa.free(ev);
    try handleRpcEvent(gpa, &h.state, &h.client, ev);
    try std.testing.expect(h.state.pending_approval != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "• src/a.zig  +1 −1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "compute(a, c)")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "f full")) != null);

    // t toggles split (width 100 → split only when toggled); f enters fullscreen; approval stays pending.
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .text = "t" });
    try std.testing.expect(h.state.approval_preview.split_toggled);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "│")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'f', .text = "f" });
    try std.testing.expect(h.state.approval_preview.fullscreen);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "f/Esc back")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(h.state.pending_approval.?.selected_opt == 0);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.approval_preview.fullscreen);
    try std.testing.expect(h.state.pending_approval != null);
}

test "approval panel: command preview shows full command; no preview keeps old panel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 30);
    defer h.deinit();
    const ev = try approvalEvent(gpa, 3, "bash", "{\"kind\":\"command\",\"text\":\"cd /tmp && make clean\\nmake all\"}");
    defer gpa.free(ev);
    try handleRpcEvent(gpa, &h.state, &h.client, ev);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "cd /tmp && make clean")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "make all")) != null);

    const ev2 = try approvalEvent(gpa, 4, "bash", null);
    defer gpa.free(ev2);
    try handleRpcEvent(gpa, &h.state, &h.client, ev2);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_resolved\",\"approval_id\":3}}");
    try std.testing.expect(h.state.approval_preview.forApproval(4) == null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "make all")) == null);
    // t/f are not consumed without a preview (and must not crash).
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'f', .text = "f" });
    try std.testing.expect(!h.state.approval_preview.fullscreen);
}

test "A5 large paste becomes an atomic marker expanded on submit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);

    try state_mod.insertPastedText(gpa, &state, "small\r\nmulti");
    try std.testing.expectEqualStrings("small\nmulti", state.composer.items);
    try std.testing.expectEqual(@as(usize, 0), state.pastes.items.len);
    state.composer.clearRetainingCapacity();
    state.cursor = 0;

    const big = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12";
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'a', .text = "a" });
    try state_mod.insertPastedText(gpa, &state, big);
    try std.testing.expectEqualStrings("a[paste #1 +12 lines]", state.composer.items);
    // Left jumps over the whole marker, Right jumps back, Backspace removes it as one unit.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.left });
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(state.composer.items.len, state.cursor);

    // Submit while running -> queued with the marker expanded; history records when dequeued and sent via turn/send.
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var live_client = serve.Client.connectFd(gpa, io, dev_null.handle);
    state.is_running = true;
    state.active_turn_epoch = state.session_epoch;
    try handleKeyPress(gpa, &vx, &null_w, &live_client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try std.testing.expectEqualStrings("a" ++ big, state.queue.items.items[0].text);
    try std.testing.expectEqual(@as(usize, 0), state.historyLen());
    try std.testing.expectEqual(@as(usize, 0), state.pastes.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    try handleRpcEvent(gpa, &state, &live_client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expectEqual(@as(usize, 1), state.historyLen());
    try std.testing.expectEqualStrings("a" ++ big, state.historyAt(0));

    // Backspace over a marker deletes it atomically.
    try state_mod.insertPastedText(gpa, &state, big);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
}

test "A10 Alt+Enter while running queues with the non-default mode; Esc preserves follow-ups" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);

    // Not running: Alt+Enter stays a newline.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'x', .text = "x" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("x\n", state.composer.items);
    state.composer.clearRetainingCapacity();
    state.cursor = 0;

    // Running with default steer: Alt+Enter queues a follow_up.
    state.is_running = true;
    state.queue.default_mode = .steer;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'a', .text = "a" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try std.testing.expectEqual(comp.QueueItemMode.follow_up, state.queue.items.items[0].mode);
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    // Empty composer + Alt+Enter while running is still a newline (unchanged).
    // Esc keeps the paused follow-up separate from the draft.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'd', .text = "d" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("d", state.composer.items);
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try std.testing.expectEqualStrings("a", state.queue.items.items[0].text);
}

test "A6 Ctrl+G requests the external editor" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'g', .mods = .{ .ctrl = true } });
    try std.testing.expect(state.editor_requested);
}

test "A8 provider picker never changes provider on Left/Right" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    state.panel.openTab(.config);
    state.panel.config_vp.selected = ConfigFieldId.provider.idx();
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expect(std.mem.indexOf(u8, state.notice(), "Enter") != null);
    // No providers loaded: Enter reports instead of opening an empty picker.
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.cfg_picker == null);
    // Bool-like settings produce a labelled notice, never a bare value.
    state.panel.config_vp.selected = ConfigFieldId.shimmer.idx();
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("shimmer: off", state.notice());
}

test "A5 split bracketed paste reaches the composer as one marker" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var parser: vaxis.Parser = .{};
    defer parser.deinit();
    for ([_][]const u8{ "\x1b[200~", "a\r", "\na\na\na\na\na\na\na\na\na\na\na\n" }) |chunk| {
        const part = try parser.parse(chunk, gpa);
        try std.testing.expectEqual(chunk.len, part.n);
        try std.testing.expect(part.event == null);
    }
    const end = try parser.parse("\x1b[201~", gpa);
    const text = end.event.?.paste;
    defer gpa.free(text);
    try state_mod.insertPastedText(gpa, &state, text);
    try std.testing.expectEqualStrings("[paste #1 +12 lines]", state.composer.items);
    try std.testing.expectEqual(@as(usize, 1), state.pastes.items.len);
}

fn rpcEvent(h: *TestRenderHarness, json: []const u8) !void {
    try handleRpcEvent(std.testing.allocator, &h.state, &h.client, json);
}

test "tool row skips exit zero, keeps duration; shell output keeps the last 10 lines and Enter on focus shows all" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 40);
    defer h.deinit();
    try h.state.md.appendUserMessage(gpa, "run it");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"make test\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"make test\",\"is_error\":false,\"duration_ms\":1234,\"exit_code\":0,\"content\":\"L01\\nL02\\nL03\\nL04\\nL05\\nL06\\nL07\\nL08\\nL09\\nL10\\nL11\\nL12\\nL13\\nL14\\nL15\"}}");
    try h.state.md.feedText(gpa, "ok\n");
    syncViewSubModes(&h.state, .verbose);
    try h.render();
    const tool_r = (try findRowContaining(gpa, &h.vx.screen, "▾ $ bash make test")).?;
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, tool_r, "exit 0")) == null);
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, tool_r, "1.2s")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "L05"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L06")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L15")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Show 5 earlier lines")) != null);

    // Alt+Up focuses the most recent foldable block; walk to the "more lines" row and Enter shows all.
    var guard: usize = 0;
    while (guard < 6) : (guard += 1) {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try h.render();
        if (h.state.focus_key != null and h.state.focus_key.? >> 48 == 5) break;
    }
    try std.testing.expect(h.state.focus_key != null and h.state.focus_key.? >> 48 == 5);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L01")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Show less")) != null);
}

test "block focus: Alt+Down enters, Enter/Space toggle, Esc and printable keys leave" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();
    try h.state.md.appendUserMessage(gpa, "focus me");
    try h.state.md.appendToolStartWithId(gpa, "c1", "read");
    try h.state.md.appendToolEndWithId(gpa, "c1", "read", false, "alpha line");
    try h.state.md.feedText(gpa, "done\n");
    try h.render();
    try std.testing.expect(h.state.focus_key == null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down, .mods = .{ .alt = true } });
    try std.testing.expect(h.state.focus_key != null);
    try h.render();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ • read")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ' ' });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ • read")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.focus_key == null);

    // Printable key leaves focus mode and reaches the composer.
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
    try std.testing.expect(h.state.focus_key != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'x', .text = "x" });
    try std.testing.expect(h.state.focus_key == null);
    try std.testing.expectEqualStrings("x", h.state.composer.items);
}

test "edit tool shows inline diff with +A −R; todo display lists items; cancelled uses ⊘" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 40);
    defer h.deinit();
    try h.state.md.appendUserMessage(gpa, "edit it");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"e1\",\"name\":\"edit\",\"args_summary\":\"src/a.zig\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"e1\",\"name\":\"edit\",\"args_summary\":\"src/a.zig\",\"is_error\":false,\"content\":\"edited\",\"duration_ms\":12,\"display\":{\"kind\":\"diff\",\"path\":\"src/a.zig\",\"new_file\":false,\"added\":1,\"removed\":1,\"truncated\":false,\"hunks\":[{\"old_start\":1,\"old_lines\":2,\"new_start\":1,\"new_lines\":2,\"lines\":[{\"op\":\" \",\"text\":\"ctx_line\"},{\"op\":\"-\",\"text\":\"old_line\"},{\"op\":\"+\",\"text\":\"new_line\"}]}]}}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"t1\",\"name\":\"todo\",\"args_summary\":\"\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"t1\",\"name\":\"todo\",\"is_error\":false,\"content\":\"ok\",\"display\":{\"kind\":\"todo\",\"items\":[{\"text\":\"first item\",\"status\":\"done\"},{\"text\":\"second item\",\"status\":\"in_progress\"}]}}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"x1\",\"name\":\"bash\",\"args_summary\":\"sleep 9\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"x1\",\"name\":\"bash\",\"args_summary\":\"sleep 9\",\"is_error\":true,\"content\":\"[cancelled] interrupted\"}}");
    syncViewSubModes(&h.state, .verbose);
    try h.render();
    const edit_r = (try findRowContaining(gpa, &h.vx.screen, "• edit src/a.zig")).?;
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, edit_r, "+1")) != null);
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, edit_r, "−1")) != null);
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, edit_r, "0.0s")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "new_line")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "old_line")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "✓ first item")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "● second item")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "⊘ bash sleep 9")) != null);
}

test "prose wraps at 110 columns on wide terminals while tool/thinking headers stay intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 160, 24);
    defer h.deinit();
    try h.state.md.appendUserMessage(gpa, "wide");
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    for (0..60) |_| try long.appendSlice(gpa, "wordy ");
    try long.append(gpa, '\n');
    try h.state.md.feedText(gpa, long.items);
    try h.render();
    var rows_with_prose: usize = 0;
    var r: u16 = 0;
    const main_w: u16 = 126; // 160 - 34 wide sidebar (borderless tonal split)
    while (r < h.vx.screen.height) : (r += 1) {
        var main_buf: std.ArrayList(u8) = .empty;
        defer main_buf.deinit(gpa);
        var col: u16 = 0;
        while (col < main_w) : (col += 1) {
            if (h.vx.screen.readCell(col, r)) |cell| {
                try main_buf.appendSlice(gpa, cell.char.grapheme);
            }
        }
        const txt = main_buf.items;
        if (std.mem.indexOf(u8, txt, "wordy") == null or std.mem.indexOf(u8, txt, "> wide") != null) continue;
        rows_with_prose += 1;
        const trimmed = std.mem.trim(u8, txt, " ");
        try std.testing.expect(trimmed.len <= 110);
    }
    try std.testing.expect(rows_with_prose >= 3);
}

test "live thinking shows duration and a one-line preview; finished shows Thought" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 24);
    defer h.deinit();
    h.state.md.clock_override_ms = 1000;
    try h.state.md.appendUserMessage(gpa, "think");
    try h.state.md.feedThinking(gpa, "first idea\nsecond idea in progress");
    h.state.md.clock_override_ms = 4200;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "⠋ Thinking · 3.2s")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "second idea in progress")) != null);
    try h.state.md.feedText(gpa, "answer\n");
    h.state.md.clock_override_ms = 9000;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thought · 3.2s")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "second idea in progress"));
}

test "Ctrl+P redesign: border_focus, bg_card_header tabs, semantic config values, Context bars, Status/Jobs pills, 2-col Help" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 110, 28);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.theme.idx();
    try h.render();

    // 1. Soft-rounded Tab bar sits inside rounded border, active tab uses monochrome inverted pill, shadow row sits above ╭
    const tab_row = (try findRowContaining(gpa, &h.vx.screen, "1 config")).?;
    const active_cell = (try findCellAtText(gpa, &h.vx.screen, tab_row, "1 config")).?;
    try std.testing.expectEqual(tokens.selectionStyle().bg, active_cell.style.bg);
    try std.testing.expectEqual(tokens.selectionStyle().fg, active_cell.style.fg);
    try std.testing.expect(active_cell.style.bold);
    const inactive_cell = (try findCellAtText(gpa, &h.vx.screen, tab_row, "2 context")).?;
    try std.testing.expectEqual(tokens.bg_card_header, inactive_cell.style.bg);
    const border_top_row = (try findRowContaining(gpa, &h.vx.screen, "╭")).?;
    try std.testing.expectEqual(tab_row - 1, border_top_row);
    const shadow_cell = h.vx.screen.readCell(0, border_top_row - 1).?;
    try std.testing.expectEqual(tokens.bg_shadow, shadow_cell.style.bg);

    // 2. Semantic value coloring in Config tab (`true` -> ok, section bar -> border_focus)
    const hdr_row = (try findRowContaining(gpa, &h.vx.screen, "▎ Appearance")).?;
    const hdr_cell = (try findCellAtText(gpa, &h.vx.screen, hdr_row, "▎")).?;
    try std.testing.expectEqual(tokens.border_focus, hdr_cell.style.fg);
    const shimmer_row = (try findRowContaining(gpa, &h.vx.screen, "shimmer")).?;
    const true_cell = (try findCellAtText(gpa, &h.vx.screen, shimmer_row, "true")).?;
    try std.testing.expectEqual(tokens.ok, true_cell.style.fg);

    // 3. Context tab: graphical gauge bars with fg_secondary/warn/err & accent
    h.state.prompt_tokens = 180_000;
    h.state.ctx_pct = 72;
    h.state.kv_pct = 88;
    h.state.panel.openTab(.context);
    try h.render();
    const win_row = (try findRowContaining(gpa, &h.vx.screen, "Window")).?;
    const bar_fill = (try findCellAtText(gpa, &h.vx.screen, win_row, "█")).?;
    try std.testing.expectEqual(tokens.warn, bar_fill.style.fg);
    const cache_row = (try findRowContaining(gpa, &h.vx.screen, "  Cache    [")).?;
    const kv_fill = (try findCellAtText(gpa, &h.vx.screen, cache_row, "█")).?;
    try std.testing.expectEqual(tokens.accent, kv_fill.style.fg);

    // 4. Jobs tab: colored status pills (running -> ok/bg_ok_soft, exit 2 -> err/bg_err_soft)
    h.state.req_jobs_list = 91;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":91,\"result\":{\"jobs\":[{\"id\":1,\"pgid\":101,\"running\":true,\"exit_code\":-1,\"elapsed_ms\":500,\"label\":\"a\",\"command\":\"sleep 5\"},{\"id\":2,\"pgid\":102,\"running\":false,\"exit_code\":2,\"elapsed_ms\":900,\"label\":\"b\",\"command\":\"false\"}]}}",
    );
    h.state.panel.openTab(.jobs);
    try h.render();
    const j2_row = (try findRowContaining(gpa, &h.vx.screen, "exit 2")).?;
    const exit2_cell = (try findCellAtText(gpa, &h.vx.screen, j2_row, "exit 2")).?;
    try std.testing.expectEqual(tokens.err, exit2_cell.style.fg);
    try std.testing.expectEqual(tokens.bg_err_soft, exit2_cell.style.bg);

    // 5. Status tab: colored status pills
    h.state.panel.openTab(.status);
    try h.render();
    const st_row = (try findRowContaining(gpa, &h.vx.screen, "running:")).?;
    const false_cell = (try findCellAtText(gpa, &h.vx.screen, st_row, "false")).?;
    try std.testing.expectEqual(tokens.bg_card_header, false_cell.style.bg);

    // 6. Help tab >= 96 cols: 2-column layout with Compose on left, Keybindings & Ctrl+B on right
    h.state.panel.openTab(.help);
    try h.render();
    const compose_row = (try findRowContaining(gpa, &h.vx.screen, "▎ Compose")).?;
    const keybind_row = (try findRowContaining(gpa, &h.vx.screen, "▎ Keybindings")).?;
    try std.testing.expectEqual(compose_row, keybind_row);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Ctrl+B")) != null);
    const ctrl_b_row = (try findRowContaining(gpa, &h.vx.screen, "Ctrl+B")).?;
    const keycap_cell = (try findCellAtText(gpa, &h.vx.screen, ctrl_b_row, "Ctrl+B")).?;
    try std.testing.expectEqual(tokens.bg_card_header, keycap_cell.style.bg);
    try std.testing.expectEqual(tokens.fg_primary, keycap_cell.style.fg);
}

test "Live Theme Preview in Ctrl+P theme picker: live update, Esc revert, Ctrl+P revert, Enter persist" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 28);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // Start on dark theme
    state_mod.setFieldOptionByStr(h.state.panel.fieldPtr(.theme), "dark");
    state_mod.syncLocalStateFromPanelField(&h.state, .theme);
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);

    // Open Ctrl+P -> Config -> theme row -> Enter opens live theme picker
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.theme.idx();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker != null);
    try std.testing.expectEqual(ConfigFieldId.theme, h.state.cfg_picker.?.field);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Select theme")) != null);

    // Browse down: dark -> light -> tokyonight (updates theme_mode LIVE without sending config/set)
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ThemeMode.tokyonight, h.state.theme_mode);
    var rbuf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf)); // nothing persisted during preview

    // Esc reverts back to dark
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.cfg_picker == null);
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);
    try std.testing.expectEqual(ThemeMode.dark, h.state.panel.currentTheme());

    // Re-open picker, browse to catppuccin, then close via Ctrl+P -> also reverts to dark
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down }); // light
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down }); // tokyonight
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down }); // catppuccin
    try std.testing.expectEqual(ThemeMode.catppuccin, h.state.theme_mode);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(!h.state.panel.open);
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);

    // Re-open, navigate to theme, open picker, step to atom_one_dark, Enter confirms & persists via config/set
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.theme.idx();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up }); // system
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up }); // atom_one_dark
    try std.testing.expectEqual(ThemeMode.atom_one_dark, h.state.theme_mode);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker == null);
    try std.testing.expectEqual(ThemeMode.atom_one_dark, h.state.theme_mode);
    const sent = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"config/set\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"tui.theme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"atom_one_dark\"") != null);
}

test "/ and @ popups render bg_card + border_focus frame, colored category pills, and bold accent match highlight" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const tokens = themeTokens(.dark);

    // 1. `/` popup with `/co` query -> border_focus, neutral [cmd] pill, matched "co" in bold accent
    try h.state.composer.appendSlice(gpa, "/co");
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    const first_row = (try findRowContaining(gpa, &h.vx.screen, "[cmd]")).?;
    const cmd_pill = (try findCellAtText(gpa, &h.vx.screen, first_row, "[cmd]")).?;
    try std.testing.expectEqual(tokens.fg_secondary, cmd_pill.style.fg);
    try std.testing.expectEqual(tokens.selection_bg, cmd_pill.style.bg);
    const match_c = (try findCellAtText(gpa, &h.vx.screen, first_row, "compact")).?;
    try std.testing.expectEqual(tokens.accent, match_c.style.fg);
    try std.testing.expect(match_c.style.bold);
    const hdr_cell = h.vx.screen.readCell(0, first_row - 1).?;
    try std.testing.expectEqual(tokens.bg_card, hdr_cell.style.bg);
    try std.testing.expectEqualStrings("╭", hdr_cell.char.grapheme);
    const hdr_txt = try extractRowText(gpa, &h.vx.screen, first_row - 1);
    defer gpa.free(hdr_txt);
    try std.testing.expect(std.mem.indexOf(u8, hdr_txt, "Commands") != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "╰")) != null);

    // 2. `@` popup with skill + file candidates -> [skill] (accent) and [file] (fg_secondary) + match highlight
    h.state.composer.clearRetainingCapacity();
    try h.state.at_candidates.append(gpa, .{
        .kind = .skill,
        .name = try gpa.dupe(u8, "demo-skill"),
        .description = try gpa.dupe(u8, "Demo"),
    });
    try h.state.at_candidates.append(gpa, .{
        .kind = .file,
        .name = try gpa.dupe(u8, "sample_demo.zig"),
        .description = try gpa.dupe(u8, ""),
    });
    try h.state.composer.appendSlice(gpa, "@demo");
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    const sk_row = (try findRowContaining(gpa, &h.vx.screen, "[skill]")).?;
    const sk_pill = (try findCellAtText(gpa, &h.vx.screen, sk_row, "[skill]")).?;
    try std.testing.expectEqual(tokens.accent, sk_pill.style.fg);
    const fl_row = (try findRowContaining(gpa, &h.vx.screen, "[file]")).?;
    const fl_pill = (try findCellAtText(gpa, &h.vx.screen, fl_row, "[file]")).?;
    try std.testing.expectEqual(tokens.fg_secondary, fl_pill.style.fg);
    const fl_match = (try findCellAtText(gpa, &h.vx.screen, fl_row, "demo")).?;
    try std.testing.expectEqual(tokens.accent, fl_match.style.fg);
    try std.testing.expect(fl_match.style.bold);
}

test "Approval, Question, and Rewind modals render bg_card_header title strip and semantic borders" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    const tokens = themeTokens(.dark);

    // 1. Approval modal with diff preview: warn border, bg_card_header title & preview header
    const ev = try approvalEvent(gpa, 12, "edit", approval_diff_preview);
    defer gpa.free(ev);
    try handleRpcEvent(gpa, &h.state, &h.client, ev);
    try h.render();
    const ap_row = (try findRowContaining(gpa, &h.vx.screen, "Approval Required")).?;
    const ap_cell = (try findCellAtText(gpa, &h.vx.screen, ap_row, "Approval Required")).?;
    try std.testing.expectEqual(tokens.bg_card_header, ap_cell.style.bg);
    try std.testing.expectEqual(tokens.warn, ap_cell.style.fg);
    const ap_border = h.vx.screen.readCell(0, ap_row - 1).?;
    try std.testing.expectEqual(tokens.warn, ap_border.style.fg);
    const pv_row = (try findRowContaining(gpa, &h.vx.screen, "• src/a.zig")).?;
    const pv_cell = (try findCellAtText(gpa, &h.vx.screen, pv_row, "+1")).?;
    try std.testing.expectEqual(tokens.bg_card_header, pv_cell.style.bg);
    try std.testing.expectEqual(tokens.ok, pv_cell.style.fg);
    h.state.pending_approval = null;

    // 2. Question modal: neutral border_focus + bg_card_header title strip
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q1\",\"question\":\"Choose?\",\"options\":[\"A\",\"B\"],\"multi_select\":false}}",
    );
    try h.render();
    const q_row = (try findRowContaining(gpa, &h.vx.screen, "? Question")).?;
    const q_cell = (try findCellAtText(gpa, &h.vx.screen, q_row, "Question")).?;
    try std.testing.expectEqual(tokens.bg_card_header, q_cell.style.bg);
    try std.testing.expectEqual(tokens.fg_primary, q_cell.style.fg);
    const q_border = h.vx.screen.readCell(0, q_row - 1).?;
    try std.testing.expectEqual(tokens.border_focus, q_border.style.fg);
    if (h.state.pending_question) |*pq| {
        pq.deinit(gpa);
        h.state.pending_question = null;
    }

    // 3. Rewind modal: border_focus + bg_card_header title strip
    h.state.rewind_panel_open = true;
    try h.render();
    const rw_row = (try findRowContaining(gpa, &h.vx.screen, "↺ Rewind")).?;
    const rw_cell = (try findCellAtText(gpa, &h.vx.screen, rw_row, "Rewind")).?;
    try std.testing.expectEqual(tokens.bg_card_header, rw_cell.style.bg);
    try std.testing.expectEqual(tokens.fg_primary, rw_cell.style.fg);
    const rw_border = h.vx.screen.readCell(0, rw_row - 1).?;
    try std.testing.expectEqual(tokens.border_focus, rw_border.style.fg);
}

test "Warm Obsidian transcript: user Turn #N badge, state-tinted tool cards, semantic icons, braille spinner, H2/blockquote/code rounded card/zebra table, zero [Ctrl+O] noise" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 48);
    defer h.deinit();
    h.state.theme_mode = .dark;
    const tokens = themeTokens(.dark);
    h.state.md.clock_override_ms = 1000;
    // Use detailed placement so each tool renders as its own separate tool card
    syncViewSubModes(&h.state, .normal);

    // Turn 1: collapsed flat tool
    try h.state.md.appendUserMessage(gpa, "turn one prompt");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"t1_r\",\"name\":\"read\",\"args_summary\":\"foo.zig\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"t1_r\",\"name\":\"read\",\"args_summary\":\"foo.zig\",\"is_error\":false,\"duration_ms\":100,\"content\":\"ok\"}}");
    try h.state.md.feedText(gpa, "done one\n");

    // Turn 2: rich elements + flat tools (zero [Ctrl+O] badges on timeline rows)
    try h.state.md.appendUserMessage(gpa, "turn two prompt");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"t2_g\",\"name\":\"grep\",\"args_summary\":\"main\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"t2_g\",\"name\":\"grep\",\"args_summary\":\"main\",\"is_error\":true,\"exit_code\":2,\"duration_ms\":500,\"content\":\"err line\"}}");
    try rpcEvent(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"t2_w\",\"name\":\"write\",\"args_summary\":\"new.zig\"}}");
    try h.state.md.feedText(gpa,
        \\## Subheading
        \\> Quoted block
        \\```zig
        \\const a = 1;
        \\const b = 2;
        \\```
        \\| K | V |
        \\| --- | --- |
        \\| r1 | a |
        \\| r2 | b |
        \\
    );
    try h.render();

    // 1. The right-aligned badge uses accent text on the same background as the prompt.
    const u2_row = (try findRowContaining(gpa, &h.vx.screen, "turn two prompt")).?;
    const badge_cell = (try findCellAtText(gpa, &h.vx.screen, u2_row, "Turn #2")).?;
    const prompt_cell = (try findCellAtText(gpa, &h.vx.screen, u2_row, "turn two prompt")).?;
    try std.testing.expectEqual(tokens.bg_card, prompt_cell.style.bg);
    try std.testing.expectEqual(prompt_cell.style.bg, badge_cell.style.bg);
    try std.testing.expectEqual(tokens.accent, badge_cell.style.fg);

    // 2. Flat running tool row visible directly, zero Activity prefix and zero loud [Ctrl+O] pill
    const run_tool_row = (try findRowContaining(gpa, &h.vx.screen, "• write new.zig")).?;
    try std.testing.expect(run_tool_row > 0);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "[Ctrl+O]"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Activity"));

    // 3. H2 uses fg_primary bold; blockquote uses bg_surface + ┃ accent_alt
    const h2_row = (try findRowContaining(gpa, &h.vx.screen, "Subheading")).?;
    const h2_cell = (try findCellAtText(gpa, &h.vx.screen, h2_row, "Subheading")).?;
    try std.testing.expectEqual(tokens.fg_primary, h2_cell.style.fg);
    try std.testing.expect(h2_cell.style.bold);

    const bq_row = (try findRowContaining(gpa, &h.vx.screen, "┃ Quoted block")).?;
    const bq_bar = (try findCellAtText(gpa, &h.vx.screen, bq_row, "┃")).?;
    try std.testing.expectEqual(tokens.accent_alt, bq_bar.style.fg);
    try std.testing.expectEqual(tokens.bg_surface, bq_bar.style.bg);

    // 4. Rounded Code card has `╭─ zig` + `2 lines` header on bg_card_header + line-number gutters 1 and 2 + rounded `╰───╯` footer
    const code_hdr = (try findRowContaining(gpa, &h.vx.screen, "╭─ zig")).?;
    try std.testing.expectEqual(tokens.bg_card_header, (try findCellAtText(gpa, &h.vx.screen, code_hdr, "zig")).?.style.bg);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "2 lines")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, " 1 │ const a = 1;")) != null);
    const code_line2 = (try findRowContaining(gpa, &h.vx.screen, " 2 │ const b = 2;")).?;
    try std.testing.expectEqual(tokens.bg_card, h.vx.screen.readCell(2, code_line2 + 1).?.style.bg);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "╰───")) != null);

    // 5. Zebra table: header uses bg_card_header, row1 uses bg_card, row2 uses bg_surface
    const th_row = (try findRowContaining(gpa, &h.vx.screen, "K  │ V")).?;
    try std.testing.expectEqual(tokens.bg_card_header, (try findCellAtText(gpa, &h.vx.screen, th_row, "K")).?.style.bg);
    const tr1_row = (try findRowContaining(gpa, &h.vx.screen, "r1 │ a")).?;
    try std.testing.expectEqual(tokens.bg_card, (try findCellAtText(gpa, &h.vx.screen, tr1_row, "r1")).?.style.bg);
    const tr2_row = (try findRowContaining(gpa, &h.vx.screen, "r2 │ b")).?;
    try std.testing.expectEqual(tokens.bg_surface, (try findCellAtText(gpa, &h.vx.screen, tr2_row, "r2")).?.style.bg);

    // 6. Normal view: calm neutral Tool cards (bg_err_soft only on failed grep; bg_card on running write with braille spinner)
    syncViewSubModes(&h.state, .normal);
    h.state.shimmer_phase = 3;
    try h.render();
    const err_tool = (try findRowContaining(gpa, &h.vx.screen, "* grep main")).?;
    try std.testing.expectEqual(tokens.bg_err_soft, (try findCellAtText(gpa, &h.vx.screen, err_tool, "grep")).?.style.bg);
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, err_tool, "exit 2")) != null);
    const run_tool = (try findRowContaining(gpa, &h.vx.screen, "⠸ • write new.zig")).?;
    try std.testing.expectEqual(tokens.bg_card, (try findCellAtText(gpa, &h.vx.screen, run_tool, "write")).?.style.bg);
}

test "collectComposerSpans highlights /cmd, @ref, and [paste #N ...] without altering bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();

    const line0 = "/model qwen-35b @README.md [paste #1 +12 lines] end";
    const spans0 = try render.collectComposerSpans(fa, 0, line0);
    try std.testing.expectEqual(@as(usize, 6), spans0.len);
    try std.testing.expectEqual(render.ComposerSpanKind.slash_cmd, spans0[0].kind);
    try std.testing.expectEqualStrings("/model", line0[spans0[0].start..spans0[0].end]);
    try std.testing.expectEqual(render.ComposerSpanKind.plain, spans0[1].kind);
    try std.testing.expectEqual(render.ComposerSpanKind.at_ref, spans0[2].kind);
    try std.testing.expectEqualStrings("@README.md", line0[spans0[2].start..spans0[2].end]);
    try std.testing.expectEqual(render.ComposerSpanKind.paste_pill, spans0[4].kind);
    try std.testing.expectEqualStrings("[paste #1 +12 lines]", line0[spans0[4].start..spans0[4].end]);
    try std.testing.expectEqual(render.ComposerSpanKind.plain, spans0[5].kind);

    // Line > 0 never highlights leading /cmd; paths like /etc/hosts and emails foo@bar stay plain
    const line1 = "/etc/hosts foo@bar (@demo-skill) [paste #2 1005 chars]";
    const spans1 = try render.collectComposerSpans(fa, 1, line1);
    var saw_at = false;
    var saw_paste = false;
    for (spans1) |sp| {
        try std.testing.expect(sp.kind != .slash_cmd);
        if (sp.kind == .at_ref) {
            saw_at = true;
            try std.testing.expectEqualStrings("@demo-skill)", line1[sp.start..sp.end]);
        }
        if (sp.kind == .paste_pill) {
            saw_paste = true;
            try std.testing.expectEqualStrings("[paste #2 1005 chars]", line1[sp.start..sp.end]);
        }
    }
    try std.testing.expect(saw_at and saw_paste);

    const path0 = "/etc/hosts check";
    const pspans = try render.collectComposerSpans(fa, 0, path0);
    for (pspans) |sp| try std.testing.expectEqual(render.ComposerSpanKind.plain, sp.kind);
}

test "renderComposerCard: active border, running pulsing rail & hints, inline pills, and cursor col" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.state.composer.appendSlice(gpa, "/model @README.md [paste #1 +12 lines]");
    h.state.cursor = h.state.composer.items.len;
    try h.render();

    // Transparent 3-row ruled composer spans rows 20..22 on bg_canvas; input sits at row 21 with top/bottom rules at 20/22
    const top_rule_cell = h.vx.screen.readCell(1, 20).?;
    try std.testing.expectEqual(tokens.bg_canvas, top_rule_cell.style.bg);
    try std.testing.expectEqualStrings("─", top_rule_cell.char.grapheme);
    const bot_rule_cell = h.vx.screen.readCell(1, 22).?;
    try std.testing.expectEqual(tokens.bg_canvas, bot_rule_cell.style.bg);
    try std.testing.expectEqualStrings("─", bot_rule_cell.char.grapheme);

    const text_x0 = Layout.composerPromptCols(h.state.focus_layout);
    const slash_cell = h.vx.screen.readCell(text_x0, 21).?;
    try std.testing.expectEqualStrings("/", slash_cell.char.grapheme);
    try std.testing.expectEqual(tokens.accent, slash_cell.style.fg);
    try std.testing.expectEqual(tokens.bg_canvas, slash_cell.style.bg);
    try std.testing.expect(slash_cell.style.bold);

    const at_cell = h.vx.screen.readCell(text_x0 + 7, 21).?;
    try std.testing.expectEqualStrings("@", at_cell.char.grapheme);
    try std.testing.expectEqual(tokens.link, at_cell.style.fg);
    try std.testing.expectEqual(tokens.bg_canvas, at_cell.style.bg);
    try std.testing.expect(at_cell.style.bold);

    const paste_cell = h.vx.screen.readCell(text_x0 + 18, 21).?;
    try std.testing.expectEqualStrings("[", paste_cell.char.grapheme);
    try std.testing.expectEqual(tokens.fg_primary, paste_cell.style.fg);
    try std.testing.expectEqual(tokens.bg_accent_soft, paste_cell.style.bg);
    try std.testing.expect(paste_cell.style.bold);

    // Hardware cursor sits right after "[paste #1 +12 lines]" on row 21
    const expected_col: u16 = text_x0 + @as(u16, @intCast(utf8DisplayWidth(h.state.composer.items)));
    try std.testing.expect(h.vx.screen.cursor_vis);
    try std.testing.expectEqual(expected_col, h.vx.screen.cursor.col);
    try std.testing.expectEqual(@as(u16, 21), h.vx.screen.cursor.row);

    // Running state: prompt glyph at col 1 becomes breathing braille spinner, status bar shows spinner & telemetry
    h.state.is_running = true;
    h.state.shimmer_phase = 4;
    h.state.prompt_tokens = 63_000;
    h.state.ctx_pct = 24;
    h.state.kv_pct = 98;
    h.state.tok_per_sec = 42;
    try h.render();

    const run_prompt = h.vx.screen.readCell(1, 21).?;
    try std.testing.expectEqualStrings(md_mod.braille_spinner_frames[4], run_prompt.char.grapheme);
    try std.testing.expectEqual(tokens.accent, run_prompt.style.fg);

    const status_row = try extractRowText(gpa, &h.vx.screen, 23);
    defer gpa.free(status_row);
    try std.testing.expect(std.mem.indexOf(u8, status_row, md_mod.braille_spinner_frames[4]) != null);
    try std.testing.expect(std.mem.indexOf(u8, status_row, "[ASK]") != null);
    try std.testing.expect(std.mem.indexOf(u8, status_row, "▓░░░ 24%") != null);
    try std.testing.expect(std.mem.indexOf(u8, status_row, "cache 98%") != null);
    try std.testing.expect(std.mem.indexOf(u8, status_row, "42 tok/s") != null);
}

test "renderComposerCard & renderStatusBar degrade cleanly with zero overlap at 40 cols" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 40, 24);
    defer h.deinit();
    h.state.is_running = true;
    h.state.prompt_tokens = 63_000;
    h.state.ctx_pct = 24;
    h.state.kv_pct = 98;
    h.state.tok_per_sec = 42;
    try h.render();

    const status_row = try extractRowText(gpa, &h.vx.screen, 23);
    defer gpa.free(status_row);
    try std.testing.expect(std.mem.indexOf(u8, status_row, md_mod.braille_spinner_frames[0]) != null);
    try std.testing.expect(std.mem.indexOf(u8, status_row, "24%") != null);
    try std.testing.expect(utf8DisplayWidth(std.mem.trimEnd(u8, status_row, " ")) <= 40);
}

test "renderComposerCard preserves exact hardware cursor col across scrolled inline pills" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 40, 24);
    defer h.deinit();

    // Long line > 36 visible cols containing @ref, [paste #1 ...], and CJK chars
    const text = "prefix @README.md [paste #1 +12 lines] 你好世界 tail";
    try h.state.composer.appendSlice(gpa, text);
    h.state.cursor = h.state.composer.items.len;
    try h.render();

    const comp_txt = try extractRowText(gpa, &h.vx.screen, 21);
    defer gpa.free(comp_txt);
    const tail_byte_idx = std.mem.indexOf(u8, comp_txt, "tail").?;
    const tail_col: u16 = @intCast(utf8DisplayWidth(comp_txt[0..tail_byte_idx]) + 4);
    try std.testing.expectEqual(tail_col, h.vx.screen.cursor.col);
    try std.testing.expectEqual(@as(u16, 21), h.vx.screen.cursor.row);
}

test "renderComposerCard respects sidebar main_w split and deduplicates model in bottom bar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 140, 40);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.render();

    // Sidebar is open at 140x40 (width 30 -> main_w = 110), separated cleanly via tonal bg_surface vs bg_canvas on composer rows 36..38.
    const side_cell = h.vx.screen.readCell(110, 37).?;
    try std.testing.expectEqualStrings(" ", side_cell.char.grapheme);
    try std.testing.expectEqual(tokens.bg_surface, side_cell.style.bg);

    const comp_rule_edge = h.vx.screen.readCell(109, 36).?;
    try std.testing.expectEqualStrings("─", comp_rule_edge.char.grapheme);
    try std.testing.expectEqual(tokens.bg_canvas, comp_rule_edge.style.bg);
    const comp_edge = h.vx.screen.readCell(109, 37).?;
    try std.testing.expectEqual(tokens.bg_canvas, comp_edge.style.bg);

    // Unified bottom bar (row 39) shows [ASK], effort dots, and keycap hints, WITHOUT model name when sidebar is open.
    const bar_open = try extractRowText(gpa, &h.vx.screen, 39);
    defer gpa.free(bar_open);
    try std.testing.expect(std.mem.indexOf(u8, bar_open, "[ASK]") != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_open, "Enter send") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bar_open, DefaultStrings.model));

    // Toggle sidebar hidden -> composer expands across full 140 cols and status bar restores model & ctx telemetry.
    h.state.chrome.sidebar_hidden = true;
    try h.render();
    const expanded_rule = h.vx.screen.readCell(139, 36).?;
    try std.testing.expectEqualStrings("─", expanded_rule.char.grapheme);
    try std.testing.expectEqual(tokens.bg_canvas, expanded_rule.style.bg);
    const expanded_cell = h.vx.screen.readCell(139, 37).?;
    try std.testing.expectEqual(tokens.bg_canvas, expanded_cell.style.bg);
    const bar_closed = try extractRowText(gpa, &h.vx.screen, 39);
    defer gpa.free(bar_closed);
    try std.testing.expect(std.mem.indexOf(u8, bar_closed, DefaultStrings.model) != null);
    try std.testing.expect(std.mem.indexOf(u8, bar_closed, "ctx ") != null);
}

test "Approval fullscreen and bottom modals respect top session header bar on non-empty transcript" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 120, 40);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "edit sample");
    const ev = try approvalEvent(gpa, 19, "edit", approval_diff_preview);
    defer gpa.free(ev);
    try handleRpcEvent(gpa, &h.state, &h.client, ev);
    h.state.approval_preview.fullscreen = true;
    try h.render();

    // Row 0 keeps the 1-row Top Session Header Bar (`◈ zbit`) cleanly without modal border collision
    const row0 = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(row0);
    try std.testing.expect(std.mem.indexOf(u8, row0, "◈ zbit") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, row0, "╭"));

    // Row 1 has the fullscreen approval modal top rounded border, and row 2 has its title strip
    const row1_cell = h.vx.screen.readCell(0, 1).?;
    try std.testing.expectEqualStrings("╭", row1_cell.char.grapheme);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "f/Esc back")) != null);
}

test "sendPromptRpc immediately activates ticker and renders Working row before first SSE token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 28);
    defer h.deinit();

    // Open /dev/null as client transport so sendPromptRpc completes cleanly.
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    h.client = serve.Client.connectFd(gpa, io, dev_null.handle);
    h.state.md.clock_override_ms = 2000;

    try sendPromptRpc(gpa, &h.client, "check repo status", &h.state);
    h.state.turn_start_ms = 2000;
    h.state.md.clock_override_ms = 2400;

    try std.testing.expect(h.state.is_running);
    try std.testing.expect(h.state.immediate_render_needed);
    try std.testing.expect(h.state.ticker_active.load(.acquire));

    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Working · 0.4s")) != null);
    try std.testing.expect(h.state.shimmer_active.load(.acquire));
    try std.testing.expect(h.state.ticker_active.load(.acquire));

    // Arrival of thinking delta transitions smoothly from Working to Thinking
    try h.state.md.feedThinking(gpa, "reading layout.zig");
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Working ·"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Thinking · 0.0s — reading layout.zig")) != null);
}

test "flat tool row transitions smoothly from live spinner to collapsed tool chevron without nested wrapper" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 120, 30);
    defer h.deinit();

    h.state.md.clock_override_ms = 1000;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "run checks");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"ls -la\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "$ bash ls -la")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Activity"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "ran 1 cmd"));

    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"ls -la\",\"is_error\":false,\"content\":\"ok\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ $ bash ls -la")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "ran 1 cmd"));

    try h.state.md.feedText(gpa, "All clean.\n");
    h.state.is_running = false;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ $ bash ls -la")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Activity"));
}

test "zero duplication at 120x36: model only in sidebar, Ctrl+B only at row 0, effort/perm only in status bar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 120, 36);
    defer h.deinit();

    // Force session header visible as well as sidebar
    try h.state.md.appendUserMessage(gpa, "audit chrome");
    try h.state.md.feedText(gpa, "checked.\n");
    h.state.prompt_tokens = 20_000;
    h.state.ctx_pct = 8;
    h.state.kv_pct = 50;
    h.state.tok_per_sec = 33;
    try h.render();

    const main_w: u16 = 90; // 120 - 30 sidebar
    var model_in_sidebar = false;
    var ctrl_b_count: usize = 0;
    var r: u16 = 0;
    while (r < 36) : (r += 1) {
        var left_buf: std.ArrayList(u8) = .empty;
        defer left_buf.deinit(gpa);
        var side_buf: std.ArrayList(u8) = .empty;
        defer side_buf.deinit(gpa);
        var c: u16 = 0;
        while (c < 120) : (c += 1) {
            const g = if (h.vx.screen.readCell(c, r)) |cell| cell.char.grapheme else " ";
            if (c < main_w) {
                try left_buf.appendSlice(gpa, g);
            } else {
                try side_buf.appendSlice(gpa, g);
            }
        }
        const left_txt = left_buf.items;
        const side_txt = side_buf.items;
        if (std.mem.indexOf(u8, left_txt, "[Ctrl+B]") != null) ctrl_b_count += 1;
        if (r < 35 and std.mem.indexOf(u8, side_txt, "[Ctrl+B]") != null) {
            ctrl_b_count += 1;
            try std.testing.expectEqual(@as(u16, 0), r);
        }
        if (r < 35) {
            if (std.mem.indexOf(u8, side_txt, DefaultStrings.model) != null) model_in_sidebar = true;
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, side_txt, "[ASK]"));
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, side_txt, "Ctrl+B hide"));
        }
        if (r == 0) {
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, left_txt, DefaultStrings.model));
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, left_txt, "[Ctrl+B]"));
        }
        if (r == 35) {
            try std.testing.expect(std.mem.indexOf(u8, left_txt, "[ASK]") != null);
            try std.testing.expect(std.mem.indexOf(u8, left_txt, "Enter send") != null);
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, left_txt, DefaultStrings.model));
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, left_txt, "ctx "));
        }
    }
    try std.testing.expect(model_in_sidebar);
    try std.testing.expectEqual(@as(usize, 1), ctrl_b_count);
}

test "status bar degrades cleanly at 80x24 and 40x24 without overlap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]u16{ 80, 40 }) |w| {
        var h = try TestRenderHarness.init(gpa, io, w, 24);
        defer h.deinit();
        h.state.prompt_tokens = 15_000;
        h.state.ctx_pct = 6;
        h.state.kv_pct = 75;
        h.state.tok_per_sec = 21;
        try h.render();
        const bar = try extractRowText(gpa, &h.vx.screen, 23);
        defer gpa.free(bar);
        try std.testing.expect(std.mem.indexOf(u8, bar, DefaultStrings.model) != null);
        try std.testing.expect(std.mem.indexOf(u8, bar, "6%") != null);
        try std.testing.expect(utf8DisplayWidth(std.mem.trimEnd(u8, bar, " ")) <= w);
    }
}

test "thinking and tool fold blocks render continuous thin tree rail with bg_card header and bg_surface body" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    h.state.md.clock_override_ms = 1000;
    h.state.is_running = true;
    // Set detailed/everything separate placement with collapsed initial state to inspect standalone fold rail transitions cleanly
    var tl_det = theme.TimelineDetail.fromPreset(.compact);
    tl_det.thinking.placement = .separate;
    tl_det.shell.placement = .separate;
    h.state.timeline_prefs.detail = tl_det;
    h.state.bumpTimelinePrefs();
    try h.state.md.appendUserMessage(gpa, "reason deeply");

    // 1. Collapsed streaming thinking has NO thick ▎ bar at col 0 (card_x = 2) and sits on bg_surface
    try h.state.md.feedThinking(gpa, "checking edge cases\nsecond thought line\n");
    h.state.md.clock_override_ms = 1500;
    try h.render();
    const act_row = (try findRowContaining(gpa, &h.vx.screen, "Thinking · 0.5s")).?;
    const act_col0 = h.vx.screen.readCell(2, act_row).?;
    try std.testing.expectEqualStrings(" ", act_col0.char.grapheme);
    try std.testing.expectEqual(tokens.bg_surface, act_col0.style.bg);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "[Ctrl+O]"));

    // 2. Finished thinking + multi-line tool block remain clean collapsed strips; Ctrl+O expands both with continuous ╭ -> │ -> ╰ rails
    try h.state.md.appendToolStartWithTarget(gpa, "c1", "bash", "echo ok");
    try h.state.md.appendToolEndWithTarget(gpa, "c1", "bash", "echo ok", false, "out one\nout two\nout three");
    try h.state.md.feedText(gpa, "Final answer.\n");
    h.state.is_running = false;
    try h.render();
    const done_row = (try findRowContaining(gpa, &h.vx.screen, "◇ Thought · 0.5s")).?;
    try std.testing.expectEqual(tokens.bg_surface, h.vx.screen.readCell(2, done_row).?.style.bg);
    try std.testing.expectEqualStrings(" ", h.vx.screen.readCell(2, done_row).?.char.grapheme);
    const dia_cell = (try findCellAtText(gpa, &h.vx.screen, done_row, "◇")).?;
    try std.testing.expectEqual(tokens.accent_alt, dia_cell.style.fg);
    try std.testing.expect((try findCellAtText(gpa, &h.vx.screen, done_row, "[Ctrl+O]")) == null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try h.render();

    // Expanded Thinking block: header elevated to bg_card with thin ╭; children recessed to bg_surface with │ then ╰, text indented at card_x + 4 (= 6)
    const exp_think_hdr = (try findRowContaining(gpa, &h.vx.screen, "▾ ◇ Thought")).?;
    const think_top = h.vx.screen.readCell(2, exp_think_hdr).?;
    try std.testing.expectEqualStrings("╭", think_top.char.grapheme);
    try std.testing.expectEqual(tokens.accent_alt, think_top.style.fg);
    try std.testing.expectEqual(tokens.bg_card, think_top.style.bg);
    try std.testing.expect(!think_top.style.bold);

    const think_row1 = (try findRowContaining(gpa, &h.vx.screen, "checking edge cases")).?;
    const think_mid = h.vx.screen.readCell(2, think_row1).?;
    try std.testing.expectEqualStrings("│", think_mid.char.grapheme);
    try std.testing.expectEqual(tokens.accent_alt, think_mid.style.fg);
    try std.testing.expectEqual(tokens.bg_surface, think_mid.style.bg);
    try std.testing.expectEqualStrings("c", h.vx.screen.readCell(6, think_row1).?.char.grapheme);

    const think_row2 = (try findRowContaining(gpa, &h.vx.screen, "second thought line")).?;
    const think_bot = h.vx.screen.readCell(2, think_row2).?;
    try std.testing.expectEqualStrings("╰", think_bot.char.grapheme);
    try std.testing.expectEqual(tokens.accent_alt, think_bot.style.fg);
    try std.testing.expectEqual(tokens.bg_surface, think_bot.style.bg);

    // Expanded Tool block: header on bg_card with thin ╭; outputs recessed on bg_surface with continuous │ -> ╰ at col 0 (= 2) and text at col 4 (= 6)
    const exp_tool_hdr = (try findRowContaining(gpa, &h.vx.screen, "▾ $ bash echo ok")).?;
    const tool_top = h.vx.screen.readCell(2, exp_tool_hdr).?;
    try std.testing.expectEqualStrings("╭", tool_top.char.grapheme);
    try std.testing.expectEqual(tokens.border_focus, tool_top.style.fg);
    try std.testing.expectEqual(tokens.bg_card, tool_top.style.bg);

    const tool_out1 = (try findRowContaining(gpa, &h.vx.screen, "out one")).?;
    const tool_mid = h.vx.screen.readCell(2, tool_out1).?;
    try std.testing.expectEqualStrings("│", tool_mid.char.grapheme);
    try std.testing.expectEqual(tokens.border_focus, tool_mid.style.fg);
    try std.testing.expectEqual(tokens.bg_surface, tool_mid.style.bg);
    try std.testing.expectEqualStrings("o", h.vx.screen.readCell(6, tool_out1).?.char.grapheme);

    const tool_out3 = (try findRowContaining(gpa, &h.vx.screen, "out three")).?;
    const tool_bot = h.vx.screen.readCell(2, tool_out3).?;
    try std.testing.expectEqualStrings("╰", tool_bot.char.grapheme);
    try std.testing.expectEqual(tokens.border_focus, tool_bot.style.fg);
    try std.testing.expectEqual(tokens.bg_surface, tool_bot.style.bg);
}

test "transparent ruled composer grows smoothly on multiline input with > prompt and Light mode bg_canvas" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // Light mode surface separation: bg_canvas != bg_surface != bg_card
    h.state.theme_mode = .light;
    const light = themeTokens(.light);
    try std.testing.expect(!std.meta.eql(light.bg_canvas, light.bg_surface));
    try std.testing.expect(!std.meta.eql(light.bg_surface, light.bg_card));

    // Multiline draft expands 3-row composer cleanly inside top/bottom ─ rules (rows 19 & 22) without extra empty pad rows
    try h.state.composer.appendSlice(gpa, "line one\nline two");
    h.state.cursor = h.state.composer.items.len;
    try h.render();

    const r19 = try extractRowText(gpa, &h.vx.screen, 19);
    defer gpa.free(r19);
    const r20 = try extractRowText(gpa, &h.vx.screen, 20);
    defer gpa.free(r20);
    const r21 = try extractRowText(gpa, &h.vx.screen, 21);
    defer gpa.free(r21);
    const r22 = try extractRowText(gpa, &h.vx.screen, 22);
    defer gpa.free(r22);

    try std.testing.expect(std.mem.indexOf(u8, r19, "────") != null);
    try std.testing.expect(std.mem.indexOf(u8, r20, " > line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, r21, " · line two") != null);
    try std.testing.expect(std.mem.indexOf(u8, r22, "────") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, r20, "┃"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, r21, "┃"));
    try std.testing.expectEqual(light.bg_canvas, h.vx.screen.readCell(0, 19).?.style.bg);
    try std.testing.expectEqual(light.bg_canvas, h.vx.screen.readCell(0, 20).?.style.bg);
    try std.testing.expectEqual(light.bg_canvas, h.vx.screen.readCell(0, 21).?.style.bg);
    try std.testing.expectEqual(light.bg_canvas, h.vx.screen.readCell(0, 22).?.style.bg);
}

test "/theme, /thinking, /permissions slash-arg popups support live unconfirmed preview, code theme preview, Esc/edit-away revert, and Enter commit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 26);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. Start on `dark`; type `/theme ` -> pre-selects `dark`, renders live code block preview
    state_mod.setFieldOptionByStr(h.state.panel.fieldPtr(.theme), "dark");
    state_mod.syncLocalStateFromPanelField(&h.state, .theme);
    for ("/theme ") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try std.testing.expect(isSlashArgPopupOpen(&h.state));
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Themes — live preview")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "code theme preview")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "const theme = \"warm\"")) != null);

    // Down arrow moves to `light` and previews light palette + code syntax colors WITHOUT sending config/set
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
    try h.render();
    const light = themeTokens(.light);
    const code_row = (try findRowContaining(gpa, &h.vx.screen, "const theme")).?;
    const kw_cell = (try findCellAtText(gpa, &h.vx.screen, code_row, "const")).?;
    try std.testing.expectEqual(light.code_keyword, kw_cell.style.fg);
    var rbuf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

    // Esc reverts cleanly back to `dark`
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);
    try std.testing.expectEqualStrings("preview reverted", h.state.notice());

    // Edit-away test: `/theme li` previews `light`, backspacing space back to `/theme` reverts to `dark`
    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;
    for ("/theme li") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
    for (0..3) |_| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.backspace });
    }
    try std.testing.expectEqualStrings("/theme", h.state.composer.items);
    try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);

    // Confirm with Enter persists to config/set
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ' ', .text = " " });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
    const sent = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"tui.theme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"light\"") != null);

    // 2. `/permissions ` live preview & Esc revert
    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;
    for ("/permissions ") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try std.testing.expectEqualStrings("ask", h.state.panel.currentPerm());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqualStrings("auto", h.state.panel.currentPerm());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("ask", h.state.panel.currentPerm());

    // 3. `/thinking ` live preview & Esc revert
    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;
    const orig_eff = try gpa.dupe(u8, h.state.activeEffortStr());
    defer gpa.free(orig_eff);
    for ("/thinking ") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(!std.mem.eql(u8, h.state.activeEffortStr(), orig_eff));
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings(orig_eff, h.state.activeEffortStr());
}

test "Ctrl+P view picker supports live unconfirmed preview with Esc revert and Enter persist" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 96, 28);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.view.idx();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker != null);
    try std.testing.expectEqual(ConfigFieldId.view, h.state.cfg_picker.?.field);
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);

    // Move to `verbose` -> live preview updates view_mode immediately without RPC
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ViewMode.normal, h.state.view_mode);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(ViewMode.verbose, h.state.view_mode);
    var rbuf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

    // Esc reverts cleanly back to `compact`
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.cfg_picker == null);
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);

    // Re-open, move to `normal`, Enter commits & sends config/set
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(ViewMode.normal, h.state.view_mode);
    const sent = readTestNonBlock(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"tui.view\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"normal\"") != null);
}

test "composer history is strictly session-scoped per turn, ignores built-in slash commands, clears on /new, and syncs on /resume and /rewind" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Session 1: repeated & multiline turn inputs enter history 1-to-1; built-in slash commands do not; /new resets history
    {
        var h1 = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h1.deinit();
        h1.state.io_opt = io;

        const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
        defer dev_null.close(io);
        h1.client = serve.Client.connectFd(gpa, io, dev_null.handle);

        try h1.state.composer.appendSlice(gpa, "继续");
        h1.state.cursor = h1.state.composer.items.len;
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.enter });
        try handleRpcEvent(gpa, &h1.state, &h1.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");

        try h1.state.composer.appendSlice(gpa, "line1\nline2");
        h1.state.cursor = h1.state.composer.items.len;
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.enter });
        try handleRpcEvent(gpa, &h1.state, &h1.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");

        // Consecutive identical turn prompt is still recorded as its own turn
        try h1.state.composer.appendSlice(gpa, "继续");
        h1.state.cursor = h1.state.composer.items.len;
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.enter });
        try handleRpcEvent(gpa, &h1.state, &h1.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");

        // Built-in slash commands must NOT enter session turn history
        for ([_][]const u8{ "/timeline compact", "/status", "/quit" }) |cmd_txt| {
            h1.state.panel.open = false;
            h1.state.composer.clearRetainingCapacity();
            try h1.state.composer.appendSlice(gpa, cmd_txt);
            h1.state.cursor = h1.state.composer.items.len;
            try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.enter });
        }
        try std.testing.expect(h1.state.should_quit);
        h1.state.panel.open = false;
        h1.state.should_quit = false;
        try std.testing.expectEqual(@as(usize, 3), h1.state.history.items.len);

        // Unsent draft preserved; Up steps 1 turn per keypress even across multi-line turn "line1\nline2"
        h1.state.composer.clearRetainingCapacity();
        try h1.state.composer.appendSlice(gpa, "unsent draft");
        h1.state.cursor = h1.state.composer.items.len;

        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("继续", h1.state.composer.items);
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("line1\nline2", h1.state.composer.items);
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("继续", h1.state.composer.items);

        // Down steps forward through turns and restores unsent draft
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.down });
        try std.testing.expectEqualStrings("line1\nline2", h1.state.composer.items);
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.down });
        try std.testing.expectEqualStrings("继续", h1.state.composer.items);
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.down });
        try std.testing.expectEqualStrings("unsent draft", h1.state.composer.items);

        // /new clears session turn history only upon matching success reply
        h1.state.composer.clearRetainingCapacity();
        try h1.state.composer.appendSlice(gpa, "/new");
        h1.state.cursor = h1.state.composer.items.len;
        try handleKeyPress(gpa, &h1.vx, &h1.out.writer, &h1.client, &h1.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expectEqual(@as(usize, 3), h1.state.history.items.len);
        const h1_new_id = h1.state.req_session_new.?;
        const h1_ok = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_ready\":true,\"branch_generation\":0}}}}", .{h1_new_id});
        defer gpa.free(h1_ok);
        try handleRpcEvent(gpa, &h1.state, &h1.client, h1_ok);
        try std.testing.expectEqual(@as(usize, 0), h1.state.history.items.len);
    }

    // Session 2 (fresh app state): starts empty, /resume restores resumed session's per-turn prompts, /rewind trims them
    {
        var h2 = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h2.deinit();

        // Fresh session has empty Up history (no bleed from unrelated sessions)
        try std.testing.expectEqual(@as(usize, 0), h2.state.history.items.len);
        try handleKeyPress(gpa, &h2.vx, &h2.out.writer, &h2.client, &h2.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("", h2.state.composer.items);

        // Simulate `session/resume` response with 3 turns
        h2.state.req_session_resume = 91;
        try handleRpcEvent(
            gpa,
            &h2.state,
            &h2.client,
            "{\"jsonrpc\":\"2.0\",\"id\":91,\"result\":{\"resumed\":true,\"session_id\":\"s_1\",\"branch_generation\":0,\"messages\":[" ++
                "{\"role\":\"user\",\"content\":\"turn one prompt\"}," ++
                "{\"role\":\"assistant\",\"content\":\"reply one\"}," ++
                "{\"role\":\"user\",\"content\":\"line1\\nline2\"}," ++
                "{\"role\":\"assistant\",\"content\":\"reply two\"}," ++
                "{\"role\":\"user\",\"content\":\"turn three prompt\"}," ++
                "{\"role\":\"assistant\",\"content\":\"reply three\"}" ++
                "]}}",
        );
        try std.testing.expectEqual(@as(usize, 3), h2.state.history.items.len);
        try handleKeyPress(gpa, &h2.vx, &h2.out.writer, &h2.client, &h2.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("turn three prompt", h2.state.composer.items);
        try handleKeyPress(gpa, &h2.vx, &h2.out.writer, &h2.client, &h2.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("line1\nline2", h2.state.composer.items);
        try handleKeyPress(gpa, &h2.vx, &h2.out.writer, &h2.client, &h2.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("turn one prompt", h2.state.composer.items);

        // Simulate `session/rewind` back to Turn 2: prefills Turn 3 prompt and trims history to Turn 1..2
        h2.state.req_session_rewind = 92;
        try handleRpcEvent(
            gpa,
            &h2.state,
            &h2.client,
            "{\"jsonrpc\":\"2.0\",\"id\":92,\"result\":{\"turn_idx\":2,\"turn_count\":2,\"branch_generation\":1,\"rewound_prompt\":\"turn three prompt\",\"messages\":[" ++
                "{\"role\":\"user\",\"content\":\"turn one prompt\"}," ++
                "{\"role\":\"assistant\",\"content\":\"reply one\"}," ++
                "{\"role\":\"user\",\"content\":\"line1\\nline2\"}," ++
                "{\"role\":\"assistant\",\"content\":\"reply two\"}" ++
                "]}}",
        );
        try std.testing.expectEqualStrings("turn three prompt", h2.state.composer.items);
        try std.testing.expectEqual(@as(usize, 2), h2.state.history.items.len);
        h2.state.composer.clearRetainingCapacity();
        h2.state.cursor = 0;
        try handleKeyPress(gpa, &h2.vx, &h2.out.writer, &h2.client, &h2.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("line1\nline2", h2.state.composer.items);
    }
}

test "OpenCode Timeline presets, Advanced group/fold/hide toggles, timeline tab, and timeline.json persistence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tl_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg", "timeline.json" });
    defer gpa.free(tl_path);

    {
        var h = try TestRenderHarness.init(gpa, io, 100, 30);
        defer h.deinit();
        h.state.io_opt = io;
        h.state.setTimelinePrefsPath(tl_path);
        h.state.md.clock_override_ms = 1000;

        try h.state.md.appendUserMessage(gpa, "check timeline");
        try h.state.md.feedThinking(gpa, "t line 1\nt line 2\n");
        h.state.md.clock_override_ms = 1500;
        try h.state.md.appendToolStartWithTarget(gpa, "c1", "bash", "echo hi");
        try h.state.md.appendToolEndWithTarget(gpa, "c1", "bash", "echo hi", false, "out1\nout2");
        try h.state.md.appendToolStartWithTarget(gpa, "c2", "edit", "src/a.zig");
        try h.state.md.appendToolEndWithTarget(gpa, "c2", "edit", "src/a.zig", false, "updated src/a.zig");
        try h.state.md.appendToolStartWithTarget(gpa, "c3", "read", "README.md");
        try h.state.md.appendToolEndWithTarget(gpa, "c3", "read", "README.md", false, "readme content");
        try h.state.md.feedText(gpa, "All done.\n");

        // 1. Default `compact`: Thought + Shell + Edit + Read group into `▸ Used 4 Thought, Shell, Edit, Read`
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Used 4 Thought, Shell, Edit, Read")) != null);

        // Expand group with Ctrl+O -> col-2 continuous outer rail (╭ -> │ -> ╰) + col-6 inner rails inside bg_surface
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
        try h.render();
        const grp_hdr_r = (try findRowContaining(gpa, &h.vx.screen, "╭ ▾ Used 4")).?;
        try std.testing.expectEqualStrings("╭", h.vx.screen.readCell(2, grp_hdr_r).?.char.grapheme);
        const out2_r = (try findRowContaining(gpa, &h.vx.screen, "out2")).?;
        try std.testing.expectEqualStrings("│", h.vx.screen.readCell(2, out2_r).?.char.grapheme);
        try std.testing.expectEqualStrings("╰", h.vx.screen.readCell(6, out2_r).?.char.grapheme);
        const readme_r = (try findRowContaining(gpa, &h.vx.screen, "readme content")).?;
        try std.testing.expectEqualStrings("╰", h.vx.screen.readCell(2, readme_r).?.char.grapheme);
        try std.testing.expectEqualStrings("╰", h.vx.screen.readCell(6, readme_r).?.char.grapheme);

        // Toggle Ctrl+O back to collapsed
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });

        // 2. Open `/timeline` -> `6 timeline` tab renders 5-stop slider; step left to `quiet`, then toggle Advanced + persist
        for ("/timeline") |ch| {
            try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
        }
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(h.state.panel.open);
        try std.testing.expectEqual(DataPanelTab.timeline, h.state.panel.tab);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "6 timeline")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◉───○───○  compact")) != null);

        // Left once -> `quiet` (only Edit visible)
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.left });
        try std.testing.expectEqual(theme.TimelinePreset.quiet, h.state.timeline_prefs.detail.matchedPreset().?);

        // Open Advanced & flip width + changed_files + wrap_code + scroll_on_submit
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down }); // sel 1: Advanced
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(h.state.panel.timeline_advanced_open);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down }); // sel 2: Shell -> unhide & group via 'v'
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'v', .text = "v" });
        try std.testing.expectEqual(@as(?theme.TimelinePreset, null), h.state.timeline_prefs.detail.matchedPreset());

        // Move to Width (6), Fold long (7), Changed files (8), Wrap code (9), Scroll on submit (10)
        for (0..4) |_| try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.left }); // width -> focused
        try std.testing.expectEqual(theme.TimelineWidth.focused, h.state.timeline_prefs.width);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter }); // fold_long_messages -> true
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter }); // changed_files -> true
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter }); // wrap_code -> false
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter }); // scroll_on_submit -> false

        // Esc closes panel; verify Timeline renders changed files + collapsed quiet edit + respects width
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "1 file changed · src/a.zig")) != null);
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "readme content"));
    }

    // Session 2 reload verifies `timeline.json` persistence + fold_long_messages (>12 lines) + wrap_code=false + scroll_on_submit=false
    {
        var h2 = try TestRenderHarness.init(gpa, io, 90, 32);
        defer h2.deinit();
        h2.state.io_opt = io;
        h2.state.setTimelinePrefsPath(tl_path);
        h2.state.loadTimelinePrefsFromDisk(gpa, io);

        try std.testing.expectEqual(theme.TimelineWidth.focused, h2.state.timeline_prefs.width);
        try std.testing.expect(h2.state.timeline_prefs.fold_long_messages);
        try std.testing.expect(h2.state.timeline_prefs.changed_files);
        try std.testing.expect(!h2.state.timeline_prefs.wrap_code);
        try std.testing.expect(!h2.state.timeline_prefs.scroll_on_submit);

        // Long 15-line prompt folds at 12 lines with clickable `▸ Read more (+3 lines)`
        try h2.state.md.appendUserMessage(gpa, "L1\nL2\nL3\nL4\nL5\nL6\nL7\nL8\nL9\nL10\nL11\nL12\nL13\nL14\nL15");
        try h2.state.md.feedText(gpa, "```zig\nconst VERY_LONG_SINGLE_LINE_IDENTIFIER_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_END = 42;\n```\n");
        try h2.render();
        try std.testing.expect((try findRowContaining(gpa, &h2.vx.screen, "▸ Read more (+3 lines)")) != null);
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h2.vx.screen, "L15"));
        // wrap_code=false prevents wrapping long code line onto continuation rows
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h2.vx.screen, "_END = 42"));
    }
}

test "perf: live thinking ticks and intra-line deltas reuse VisualRowCache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Folded live thinking (quiet/compact default folds thinking): 100ms timer ticks & intra-line deltas stay O(1)
    h.state.md.clock_override_ms = 1_000;
    try h.state.md.appendUserMessage(gpa, "check perf");
    try h.state.md.feedThinking(gpa, "alpha ");
    try h.render();
    const misses_after_first = h.state.row_cache.misses;

    h.state.md.clock_override_ms = 1_100;
    try h.render();
    try h.state.md.feedThinking(gpa, "beta ");
    h.state.md.clock_override_ms = 1_200;
    try h.render();
    try std.testing.expectEqual(misses_after_first, h.state.row_cache.misses);
    try std.testing.expect(h.state.row_cache.hits >= 2);

    // 2. Expanded live thinking: intra-line append and +100ms clock tick keep full cache intact via rebuildTailRows
    h.state.md.clock_override_ms = 2_000;
    if (h.state.row_cache.active_thinking.fold_is_folded) {
        try h.state.toggleFoldOverride(gpa, h.state.row_cache.active_thinking.think_fk, true);
    }
    try h.render();
    const misses_expanded = h.state.row_cache.misses;
    h.state.md.clock_override_ms = 2_300;
    try h.state.md.feedThinking(gpa, "gamma");
    try h.render();
    try std.testing.expectEqual(misses_expanded, h.state.row_cache.misses);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "alpha beta gamma")) != null);
}

test "perf: multi-turn prefix cache hits during last-turn newline streaming" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "turn 1");
    try h.state.md.feedText(gpa, "answer 1 line\n");
    try h.state.md.appendUserMessage(gpa, "turn 2");
    try h.state.md.feedText(gpa, "answer 2 line\n");
    try h.state.md.appendUserMessage(gpa, "turn 3");
    try h.state.md.feedText(gpa, "streaming line 1\n");
    try h.render();
    const hits_before = h.state.row_cache.prefix_hits;

    try h.state.md.feedText(gpa, "streaming line 2\nstreaming line 3\n");
    try h.render();
    try std.testing.expect(h.state.row_cache.prefix_hits > hits_before);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "streaming line 3")) != null);
}

test "perf: approval preview layout cache reuses LCS layout across unchanged frames" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    const ev = try approvalEvent(gpa, 11, "edit", approval_diff_preview);
    defer gpa.free(ev);
    try handleRpcEvent(gpa, &h.state, &h.client, ev);
    try h.render();
    const hits_first = h.state.approval_preview.layout_hits;
    try h.render();
    try std.testing.expect(h.state.approval_preview.layout_hits > hits_first);
}

test "perf: no-op mouse motion skips immediate_render_needed while hover transitions trigger it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "q");
    try h.state.md.feedThinking(gpa, "inner thought\n");
    try h.state.md.feedText(gpa, "final answer\n");
    try h.render();

    const thought_row = (try findRowContaining(gpa, &h.vx.screen, "◇ Thought")).?;

    // Clear flag and emit off-target motion while the pointer is already normal -> no redraw
    h.state.immediate_render_needed = false;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{ .col = 0, .row = 24, .button = .none, .mods = .{}, .type = .motion });
    try std.testing.expect(h.vx.screen.mouse_shape == .default);
    try std.testing.expect(!h.state.immediate_render_needed);

    // Motion onto foldable thinking header changes the pointer -> triggers redraw
    try handleMouseEvent(gpa, &h.vx, &h.state, .{ .col = 4, .row = @intCast(thought_row), .button = .none, .mods = .{}, .type = .motion });
    try std.testing.expect(h.vx.screen.mouse_shape == .pointer);
    try std.testing.expect(h.state.immediate_render_needed);

    // Steady-state motion on the same hover state -> no redundant redraw
    h.state.immediate_render_needed = false;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{ .col = 5, .row = @intCast(thought_row), .button = .none, .mods = .{}, .type = .motion });
    try std.testing.expect(h.vx.screen.mouse_shape == .pointer);
    try std.testing.expect(!h.state.immediate_render_needed);
}

fn drainTestSocket(fd: std.posix.fd_t, buf: []u8) []const u8 {
    var total: usize = 0;
    while (total < buf.len) {
        const chunk = readTestNonBlock(fd, buf[total..]);
        if (chunk.len == 0) break;
        total += chunk.len;
    }
    return buf[0..total];
}

test "P0-01: approval presentation barrier blocks Enter/y/a pre-render, 80x8 & <20 tiny terminal, and fullscreen diff hscroll" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Pre-render barrier + break_event_batch + post-render 'a' allow_session
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        const ev = try approvalEvent(gpa, 101, "bash", null);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);
        try std.testing.expect(h.state.break_event_batch);
        try std.testing.expectEqual(@as(?u64, null), h.state.presented_approval_id);
        try std.testing.expect(h.state.pending_approval != null);

        // Same-batch / pre-render Enter, 'y', 'a' must all be ignored before render() presents the modal
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
        var rbuf: [2048]u8 = undefined;
        try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
        try std.testing.expectEqual(@as(?u64, null), h.state.req_approval_resolve);
        try std.testing.expectEqual(state_mod.ModalSubmitState.pending, h.state.pending_approval.?.submit_state);

        // render() sets presented_approval_id; 'a' now sends allow_session
        try h.render();
        try std.testing.expectEqual(@as(?u64, 101), h.state.presented_approval_id);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
        const sent = drainTestSocket(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"approval/resolve\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"allow_session\"") != null);
        try std.testing.expectEqual(state_mod.ModalSubmitState.submitting, h.state.pending_approval.?.submit_state);
    }

    // 2. Tiny terminal 80x8 (existing session with top header) and <20 cols must NOT silently allow on Enter/y/a
    for ([_][2]u16{ .{ 80, 8 }, .{ 18, 20 } }) |dims| {
        var h = try TestRenderHarness.init(gpa, io, dims[0], dims[1]);
        defer h.deinit();
        try h.state.md.appendUserMessage(gpa, "active session");

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        const ev = try approvalEvent(gpa, 102, "bash", null);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);
        try h.render();

        try std.testing.expectEqual(@as(?u64, null), h.state.presented_approval_id);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Approval pending")) != null);

        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
        var rbuf: [2048]u8 = undefined;
        try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
        try std.testing.expectEqual(@as(?u64, null), h.state.req_approval_resolve);
        try std.testing.expectEqual(state_mod.ModalSubmitState.pending, h.state.pending_approval.?.submit_state);

        // Resizing back to 80x24 presents the full panel and enables Enter
        try h.vx.resize(gpa, &h.out.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        try std.testing.expectEqual(@as(?u64, 102), h.state.presented_approval_id);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(std.mem.indexOf(u8, drainTestSocket(fds[0], &rbuf), "\"approval/resolve\"") != null);
    }

    // 3. Fullscreen diff approval preview ('f') consumes Enter exclusively and supports horizontal scroll
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        const wide_diff =
            "{\"kind\":\"diff\",\"path\":\"src/wide.zig\",\"new_file\":false,\"added\":1,\"removed\":1,\"truncated\":false," ++
            "\"hunks\":[{\"old_start\":1,\"old_lines\":1,\"new_start\":1,\"new_lines\":1,\"lines\":[" ++
            "{\"op\":\"-\",\"text\":\"const old_val = \\\"0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_OLD_SCROLLED_TOKEN_PAD123456\\\";\"}," ++
            "{\"op\":\"+\",\"text\":\"const new_val = \\\"0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_NEW_SCROLLED_TOKEN_PAD123456\\\";\"}" ++
            "]}]}";
        const ev = try approvalEvent(gpa, 103, "edit", wide_diff);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);
        try h.render();
        try std.testing.expectEqual(@as(?u64, 103), h.state.presented_approval_id);

        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'f', .text = "f" });
        try std.testing.expect(h.state.approval_preview.fullscreen);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "›")) != null);
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "NEW_SCROLLED_TOKEN"));

        // Enter/y/a must all be consumed exclusively while in fullscreen preview
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
        var rbuf: [2048]u8 = undefined;
        try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
        try std.testing.expectEqual(state_mod.ModalSubmitState.pending, h.state.pending_approval.?.submit_state);

        // Horizontal scroll updates approval_preview.hscroll and reaches the rightmost tail
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
        try std.testing.expectEqual(@as(usize, 4), h.state.approval_preview.hscroll);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right, .mods = .{ .shift = true } });
        try std.testing.expectEqual(@as(usize, 20), h.state.approval_preview.hscroll);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "‹")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "NEW_SCROLLED_TOKEN")) != null);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right, .mods = .{ .shift = true } });
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "PAD123456")) != null);

        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.left });
        try std.testing.expect(h.state.approval_preview.hscroll < 36);

        // Esc leaves fullscreen, after which Enter submits approval/resolve
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expect(!h.state.approval_preview.fullscreen);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(std.mem.indexOf(u8, drainTestSocket(fds[0], &rbuf), "\"approval/resolve\"") != null);
    }
}

test "P0-02: /permissions + Shift+Tab + Esc and /thinking + Alt+E + Esc preserve committed backend and UI state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. /permissions preview + Shift+Tab + Esc keeps UI badge [ASK] and backend committed_perm_opt aligned
    state_mod.setFieldOptionByStr(h.state.panel.fieldPtr(.permission_mode), "ask");
    h.state.committed_perm_opt = h.state.panel.field(.permission_mode).selected_opt;
    for ("/permissions ") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqualStrings("auto", h.state.panel.currentPerm());
    try std.testing.expectEqual(@as(usize, 0), h.state.committed_perm_opt);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    var rbuf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
    try std.testing.expectEqual(@as(usize, 0), h.state.committed_perm_opt);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("ask", h.state.panel.currentPerm());
    try std.testing.expectEqual(@as(usize, 0), h.state.committed_perm_opt);
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[ASK]")) != null);

    // Shift+Tab outside preview commits "auto" and sends config/set
    h.state.clearComposerDraft(gpa);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    const sent_perm = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent_perm, "\"permission_mode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent_perm, "\"auto\"") != null);

    // 2. /thinking preview + Alt+E + Esc keeps committed effort aligned
    h.state.active_supports_reasoning = true;
    h.state.setEffortIdxByStr("medium");
    h.state.committed_effort_opt = h.state.panel.field(.effort).selected_opt;
    const orig_effort_idx = h.state.committed_effort_opt;

    for ("/thinking ") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(!std.mem.eql(u8, h.state.activeEffortStr(), "medium"));
    try std.testing.expectEqual(orig_effort_idx, h.state.committed_effort_opt);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'e', .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
    try std.testing.expectEqual(orig_effort_idx, h.state.committed_effort_opt);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("medium", h.state.activeEffortStr());
    try std.testing.expectEqual(orig_effort_idx, h.state.committed_effort_opt);
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
}

test "P0-04: cross-session queue isolation prevents Session A follow-up from dequeuing into Session B" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // Session A (epoch 0) running with queued follow-up
    try sendPromptRpc(gpa, &h.client, "prompt A", &h.state);
    var rbuf: [4096]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, drainTestSocket(fds[0], &rbuf), "prompt A") != null);
    try h.state.queue.enqueueWithEpoch(gpa, "follow-up A", .follow_up, h.state.session_epoch);

    // Delayed `done` while switching_session == true must NOT dequeue Session A's item
    h.state.switching_session = true;
    h.state.req_session_resume = 50;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    const sent_during_switch = drainTestSocket(fds[0], &rbuf);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, sent_during_switch, "\"turn/send\""));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, sent_during_switch, "follow-up A"));
    try std.testing.expectEqual(@as(usize, 1), h.state.queue.items.items.len);

    // /resume B completes -> session_epoch increments and old-epoch queue entries are purged
    const epoch_before = h.state.session_epoch;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":50,\"result\":{\"resumed\":true,\"session_id\":\"B\",\"branch_generation\":0,\"messages\":[{\"role\":\"user\",\"content\":\"hello B\"},{\"role\":\"assistant\",\"content\":\"hi B\"}]}}",
    );
    try std.testing.expectEqual(epoch_before + 1, h.state.session_epoch);
    try std.testing.expectEqual(@as(usize, 0), h.state.queue.items.items.len);

    // Even if a stale epoch-0 queue entry & stale active_turn_epoch=0 existed when `done` arrives in Session B, nothing sends
    try h.state.queue.enqueueWithEpoch(gpa, "stale A", .follow_up, 0);
    h.state.is_running = true;
    h.state.active_turn_epoch = 0;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    const sent_after_done = drainTestSocket(fds[0], &rbuf);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, sent_after_done, "\"turn/send\""));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, sent_after_done, "stale A"));
}

test "P1-01: PathExistsCache + path_generation invalidation re-links Turn 1 prefix after Turn 2 creates missing file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var ws_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_len = try tmp.dir.realPath(io, &ws_abs_buf);
    const ws_abs = ws_abs_buf[0..ws_len];

    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();
    h.state.io_opt = io;
    h.state.setWorkspaceAbs(ws_abs);

    // Turn 1 mentions a file that does not exist yet
    try h.state.md.appendUserMessage(gpa, "check file");
    try h.state.md.feedText(gpa, "See src/newly_created.zig for implementation.\n");
    // Turn 2 is the active last turn so Turn 1 lives in the prefix cache
    try h.state.md.appendUserMessage(gpa, "create it");
    try h.state.md.feedText(gpa, "creating file...\n");
    try h.render();

    const row_t1_before = (try findRowContaining(gpa, &h.vx.screen, "newly_created.zig")).?;
    const cell_before = (try findCellAtText(gpa, &h.vx.screen, row_t1_before, "src/newly_created.zig")).?;
    try std.testing.expectEqualStrings("", cell_before.link.uri);

    // Turn 2 creates the file and finishes a mutating write tool -> bumps path_generation
    const gen_before = h.state.path_generation;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/newly_created.zig", .data = "pub const x = 1;\n" });
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"w1\",\"name\":\"write\",\"args_summary\":\"src/newly_created.zig\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"w1\",\"name\":\"write\",\"args_summary\":\"src/newly_created.zig\",\"is_error\":false,\"content\":\"ok\"}}");
    try std.testing.expect(h.state.path_generation > gen_before);

    // Turn 3 renders while Turn 1 is still in the prefix -> Turn 1 picks up the newly valid file link
    try h.state.md.appendUserMessage(gpa, "verify");
    try h.state.md.feedText(gpa, "verified.\n");
    try h.render();

    const row_t1_after = (try findRowContaining(gpa, &h.vx.screen, "newly_created.zig")).?;
    const cell_after = (try findCellAtText(gpa, &h.vx.screen, row_t1_after, "src/newly_created.zig")).?;
    const exp_uri = try gpa.print("file://{s}/src/newly_created.zig", .{ws_abs});
    defer gpa.free(exp_uri);
    try std.testing.expectEqualStrings(exp_uri, cell_after.link.uri);
}

test "P1-02: completed tool group + unnewlined reasoning_delta shows thinking spinner and preserves live thinking" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 26);
    defer h.deinit();

    h.state.md.clock_override_ms = 1000;
    try h.state.md.appendUserMessage(gpa, "run tools then think");
    try h.state.md.appendToolStartWithTarget(gpa, "t1", "bash", "echo one");
    try h.state.md.appendToolEndWithTarget(gpa, "t1", "bash", "echo one", false, "one");
    try h.state.md.appendToolStartWithTarget(gpa, "t2", "read", "src/a.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "t2", "read", "src/a.zig", false, "content");
    h.state.md.clock_override_ms = 1400;
    try h.state.md.feedThinking(gpa, "fresh unnewlined thought");
    try h.render();

    // Completed tools must NOT spin; active thinking drives the group spinner (rendered with brailleSpinner)
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Thinking ·")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "3 steps")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "bash"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "read"));

    // Expanding details shows the unnewlined active thinking text (never swallowed)
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fresh unnewlined thought")) != null);
}

test "P1-03: expanded live thinking + changed_files renders footer after live tail and excludes .tool_err" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();

    h.state.timeline_prefs.changed_files = true;
    h.state.timeline_prefs.detail.thinking.placement = .separate;
    h.state.timeline_prefs.detail.thinking.details = .expanded;
    h.state.bumpTimelinePrefs();
    h.state.md.clock_override_ms = 1000;

    try h.state.md.appendUserMessage(gpa, "edit files");
    try h.state.md.appendToolStartWithTarget(gpa, "e1", "edit", "src/ok.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "e1", "edit", "src/ok.zig", false, "updated");
    try h.state.md.appendToolStartWithTarget(gpa, "e2", "edit", "src/failed.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "e2", "edit", "src/failed.zig", true, "permission denied");
    h.state.md.clock_override_ms = 1500;
    try h.state.md.feedThinking(gpa, "committed thinking line\nlive tail thinking");
    try h.render();

    const committed_r = (try findRowContaining(gpa, &h.vx.screen, "committed thinking line")).?;
    const tail_r = (try findRowContaining(gpa, &h.vx.screen, "live tail thinking")).?;
    const footer_r = (try findRowContaining(gpa, &h.vx.screen, "1 file changed · src/ok.zig")).?;
    try std.testing.expect(committed_r < tail_r);
    try std.testing.expect(tail_r < footer_r);
    const footer_txt = try extractRowText(gpa, &h.vx.screen, footer_r);
    defer gpa.free(footer_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, footer_txt, "src/failed.zig"));
}

test "fresh ink follows a line break, leaves history alone and settles without holding text" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 60, 20);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.is_running = true;
    st.md.clock_override_ms = 100;
    const ink = st.tokens().fg_primary;
    try st.md.appendUserMessage(gpa, "stream");
    try st.md.feedText(gpa, "history\n");
    try st.pacer.enqueueText(gpa, "甲乙丙丁\n戊己\n");
    try std.testing.expect(try st.pacer.stepDrain(gpa, &st.md, false));
    try h.render();
    const screen = &h.vx.screen;
    const history = (try findRowContaining(gpa, screen, "history")).?;
    const first = (try findRowContaining(gpa, screen, "甲乙丙丁")).?;
    try std.testing.expect((try findCellAtText(gpa, screen, history, "history")).?.style.fg.eql(ink));
    const left = (try findCellAtText(gpa, screen, first, "甲")).?.style;
    const right = (try findCellAtText(gpa, screen, first, "丁")).?.style;
    try std.testing.expect(!left.fg.eql(right.fg) and !right.fg.eql(ink));

    st.md.clock_override_ms = 150;
    try std.testing.expect(try st.pacer.stepDrain(gpa, &st.md, false));
    try std.testing.expect(!st.pacer.hasPending());
    try h.render();
    const second = (try findRowContaining(gpa, screen, "戊己")).?;
    try std.testing.expect(second > first);
    const changed = (try findCellAtText(gpa, screen, first, "丁")).?.style;
    try std.testing.expect(!changed.fg.eql(right.fg) and changed.bg.eql(right.bg));
    try std.testing.expect(!(try findCellAtText(gpa, screen, second, "戊")).?.style.fg.eql(ink));
    try std.testing.expect(st.pacer.glow.next_ns != 0);

    st.md.clock_override_ms = 280;
    try h.render();
    try std.testing.expectEqual(@as(i64, 0), st.pacer.glow.next_ns);
    try std.testing.expect((try findCellAtText(gpa, screen, first, "甲乙丙丁")).?.style.fg.eql(ink));
    try std.testing.expect((try findCellAtText(gpa, screen, second, "戊己")).?.style.fg.eql(ink));
}

test "stream glow stays on a short reply when the receipt and child cards arrive" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |with_child| {
        for ([_]bool{ false, true }) |finish_before_drain| {
            var h = try TestRenderHarness.init(a, std.testing.io, 80, 28);
            defer h.deinit();
            const st = &h.state;
            st.focus_layout = true;
            st.stream_pacing_enabled = true;
            st.md.clock_override_ms = 100;
            const ink = st.tokens().fg_primary;
            try rpcEvent(&h,
                \\{"method":"event","params":{"type":"turn_started","prompt":"short","turn_id":1}}
            );
            if (with_child) try rpcEvent(&h,
                \\{"method":"event","params":{"type":"subagent_started","child_session_id":"worker-1","parent_session_id":"root","role":"coder","objective":"child-work","status":"running"}}
            );
            try rpcEvent(&h,
                \\{"method":"event","params":{"type":"text_delta","text":"Zyx"}}
            );
            const done =
                \\{"method":"event","params":{"type":"done","ok":true,"turn_id":1,"turn_summary":{"model":"fast-model","elapsed_ms":420,"tok_per_sec":33}}}
            ;
            if (finish_before_drain) try rpcEvent(&h, done);
            try std.testing.expect(try st.pacer.stepDrain(a, &st.md, false));
            try std.testing.expect(!st.pacer.hasPending());
            const screen = &h.vx.screen;
            var live_row: ?u16 = null;
            if (!finish_before_drain) {
                try h.render();
                live_row = (try findRowContaining(a, screen, "Zyx")).?;
                if (with_child) try std.testing.expect(live_row.? < (try findRowContaining(a, screen, "child-work")).?);
                st.md.clock_override_ms = 140;
                try rpcEvent(&h, done);
            }
            try h.render();
            const reply = (try findRowContaining(a, screen, "Zyx")).?;
            if (live_row) |row| try std.testing.expectEqual(row, reply);
            const receipt = (try findRowContaining(a, screen, "fast-model")).?;
            try std.testing.expect(reply < receipt);
            if (with_child) try std.testing.expect(receipt < (try findRowContaining(a, screen, "child-work")).?);
            const meta = (try findCellAtText(a, screen, receipt, "fast-model")).?.style.fg;
            try std.testing.expect(!(try findCellAtText(a, screen, reply, "Zyx")).?.style.fg.eql(ink));
            try std.testing.expect(st.pacer.glow.next_ns != 0);
            st.md.clock_override_ms = 280;
            try h.render();
            try std.testing.expect((try findCellAtText(a, screen, reply, "Zyx")).?.style.fg.eql(ink));
            try std.testing.expect((try findCellAtText(a, screen, receipt, "fast-model")).?.style.fg.eql(meta));
            try std.testing.expectEqual(0, st.pacer.glow.next_ns);
        }
    }
}

test "keyboard focus follows the child card below a wrapped live tail" {
    const a = std.testing.allocator;
    var h = try TestRenderHarness.init(a, std.testing.io, 48, 26);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    try rpcEvent(&h,
        \\{"method":"event","params":{"type":"turn_started","prompt":"short","turn_id":1}}
    );
    try st.upsertSubagent(a, .{ .session_id = "c123", .role = "coder", .objective = "card target", .status = .running });
    try st.md.feedReply(a, "partial");
    try h.render();
    try st.md.feedReply(a, " reply that wraps onto multiple lines before the first newline arrives");
    try h.render();
    try std.testing.expect(st.row_cache.tail_rows.len >= 2);
    try std.testing.expect(layout.focusStep(st, -1));
    const key = layout.subagentFoldKey("c123");
    try std.testing.expectEqual(key, st.focus_key.?);
    try std.testing.expectEqual(key, st.scroll_anchor.?.block_id);
    try std.testing.expect(try layout.focusToggle(a, st));
    try h.render();
    try std.testing.expect((try findRowContaining(a, &h.vx.screen, "session c123")) != null);
}

test "a stream glow never survives manual scroll, motion opt-out or transcript reset" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 60, 20);
    defer h.deinit();
    const st = &h.state;
    st.md.clock_override_ms = 100;
    st.is_running = true;
    try st.md.appendUserMessage(gpa, "stream");
    for (0..3) |i| {
        try st.pacer.enqueueText(gpa, "字");
        try std.testing.expect(try st.pacer.stepDrain(gpa, &st.md, false));
        try h.render();
        try std.testing.expect(st.pacer.glow.next_ns > 0);
        switch (i) {
            0 => st.auto_scroll = false,
            1 => st.shimmer_enabled = false,
            else => st.pacer.clearRetainingCapacity(),
        }
        try h.render();
        try std.testing.expectEqual(@as(i64, 0), st.pacer.glow.next_ns);
        try std.testing.expectEqual(@as(usize, 0), st.pacer.glow.len);
        st.auto_scroll = true;
        st.shimmer_enabled = true;
    }
}

test "streaming advances one stable row per paint and respects the reader's scroll position" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 60, 18);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "stream");
    for (0..20) |_| try h.state.md.feedText(gpa, "earlier\n");
    try h.render();
    try std.testing.expect(h.state.pacer.columns > 0 and h.state.pacer.columns < 60);
    try h.state.pacer.enqueueText(gpa, "a\nb\nc\nd\ne\nf\n");
    for (0..6) |_| {
        const before = h.state.timeline_vp.scroll_offset;
        try std.testing.expect(try h.state.pacer.stepDrain(gpa, &h.state.md, false));
        try h.render();
        try std.testing.expectEqual(before + 1, h.state.timeline_vp.scroll_offset);
    }
    try std.testing.expect(!h.state.pacer.hasPending());
    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = 4;
    try h.render();
    for (0..48) |_| try h.state.pacer.enqueueText(gpa, "more\n");
    while (try h.state.pacer.stepDrain(gpa, &h.state.md, false)) {
        try h.render();
        try std.testing.expectEqual(@as(usize, 4), h.state.timeline_vp.scroll_offset);
    }
}

test "paced text stays on the same row across stats, done and the last commit" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 100, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.stream_pacing_enabled = true;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "stream");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"甲\"}}");
    try std.testing.expect(try h.state.pacer.stepDrain(gpa, &h.state.md, false));
    try h.render();
    const row = (try findRowContaining(gpa, &h.vx.screen, "甲")).?;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"乙丙丁戊\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"completion_tokens\":5}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expect(!h.state.is_running);
    try std.testing.expectEqual(@as(u64, 5), h.state.session_total_completion_tokens);
    try std.testing.expectEqualStrings("甲", h.state.md.line_buf.items);
    try std.testing.expect(try h.state.pacer.stepDrain(gpa, &h.state.md, false));
    try std.testing.expectEqualStrings("甲乙丙", h.state.md.line_buf.items);
    try h.render();
    try std.testing.expectEqual(row, (try findRowContaining(gpa, &h.vx.screen, "甲乙丙")).?);
    try std.testing.expect(try h.state.pacer.stepDrain(gpa, &h.state.md, false));
    try std.testing.expect(!h.state.pacer.hasPending());
    try std.testing.expectEqual(h.state.md.lines.items.len, h.state.md.attempt_line_mark);
    try h.render();
    try std.testing.expectEqual(row, (try findRowContaining(gpa, &h.vx.screen, "甲乙丙丁戊")).?);
}

test "live Markdown previews avoid dangling syntax and transient waiting rows" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 100, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "render");
    const samples = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "##", "render", "##" },
        .{ " Result\n**渐进", "渐进", "**" },
        .{ "显示**\n", "渐进显示", "等待响应 ·" },
        .{ "`inline", "inline", "`" },
        .{ "` [docs](https://exa", "docs (https://exa", "[docs]" },
        .{ "mple.org)\n```zig", "╭─ zig", "```" },
        .{ "\nconst x = 42;\n```", "╰─", "```" },
        .{ "\n| Name | Value |\n|---", "─┼─", "─┼────────" },
        .{ "|---:|\n| A | 1", "A          │          1", "| A" },
        .{ " |\n| LongKey | 2050 |\n", "Name       │ Value", "等待响应 ·" },
    };
    for (samples) |sample| {
        try h.state.md.feedText(gpa, sample[0]);
        try h.render();
        try std.testing.expect(try findRowContaining(gpa, &h.vx.screen, sample[1]) != null);
        if (try findRowContaining(gpa, &h.vx.screen, sample[2])) |row| {
            const actual = try extractRowText(gpa, &h.vx.screen, row);
            defer gpa.free(actual);
            std.debug.print("unexpected '{s}' after '{s}' on row {d}: {s}\n", .{ sample[2], sample[0], row, actual });
            return error.TestUnexpectedResult;
        }
    }
}

test "P1-04: reasoning_delta -> turn_stats -> done preserves final line & segment; tool_start -> failed done clears active_tool_count" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. reasoning_delta -> turn_stats -> done preserves unnewlined final line and thinking segment tokens
    h.state.stream_pacing_enabled = true;
    try h.state.md.appendUserMessage(gpa, "think");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"reasoning_delta\",\"reasoning\":\"first thought\\nfinal unnewlined thought\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"reasoning_tokens\":55,\"prompt_tokens\":100,\"completion_tokens\":20}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");

    var found_final = false;
    for (h.state.md.lines.items) |ln| {
        if (ln.kind == .thinking and std.mem.eql(u8, ln.text, "final unnewlined thought")) {
            found_final = true;
            try std.testing.expect(ln.thinking_seg_idx != null);
            const seg = h.state.md.thinking_segments.items[ln.thinking_seg_idx.?];
            try std.testing.expectEqual(@as(?u64, 55), seg.exact_tokens);
        }
    }
    try std.testing.expect(found_final);

    // 2. tool_start -> failed done clears active_tool_count and marks tool as .tool_err
    try h.state.md.appendUserMessage(gpa, "run failing tool");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c_abort\",\"name\":\"bash\",\"args_summary\":\"sleep 9\"}}");
    try std.testing.expectEqual(@as(usize, 1), h.state.md.active_tool_count);

    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"wal write failed\"}}");
    try std.testing.expectEqual(@as(usize, 0), h.state.md.active_tool_count);
    try std.testing.expectEqual(@as(usize, 0), h.state.md.active_tools.items.len);
    var saw_tool_err = false;
    for (h.state.md.lines.items) |ln| {
        try std.testing.expect(ln.kind != .tool_running);
        if (ln.kind == .tool_err and std.mem.eql(u8, ln.callIdSlice(), "c_abort")) saw_tool_err = true;
    }
    try std.testing.expect(saw_tool_err);
    try h.render();
}

test "P1-05: accepted steer flushes pacer before the prompt and failed inject preserves history" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    h.state.stream_pacing_enabled = true;
    try sendPromptRpc(gpa, &h.client, "initial task", &h.state);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"turn_started\",\"turn_id\":1,\"prompt\":\"initial task\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"assistant buffered part\"}}");
    try std.testing.expect(h.state.pacer.hasPending());

    // Submit steer while running (Alt+Enter in follow-up default mode)
    try h.state.composer.appendSlice(gpa, "steer correction");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(usize, 1), h.state.historyLen());
    const accepted = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{h.state.req_turn_inject.?});
    defer gpa.free(accepted);
    try handleRpcEvent(gpa, &h.state, &h.client, accepted);

    var asst_idx: ?usize = null;
    var steer_idx: ?usize = null;
    for (h.state.md.lines.items, 0..) |ln, idx| {
        if (ln.kind == .paragraph and std.mem.eql(u8, ln.text, "assistant buffered part")) asst_idx = idx;
        if (ln.kind == .user_message and std.mem.indexOf(u8, ln.text, "steer correction") != null) steer_idx = idx;
    }
    try std.testing.expect(asst_idx != null and steer_idx != null);
    try std.testing.expect(asst_idx.? < steer_idx.?);
    try std.testing.expectEqual(@as(usize, 2), h.state.history.items.len);

    // A rejected injection never becomes a history entry or a submitted prompt.
    try h.state.composer.appendSlice(gpa, "rejected");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    const inj_id = h.state.req_turn_inject.?;
    const err_json = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"not running\"}}}}", .{inj_id});
    defer gpa.free(err_json);
    try handleRpcEvent(gpa, &h.state, &h.client, err_json);
    try std.testing.expectEqual(@as(usize, 2), h.state.history.items.len);
    try std.testing.expectEqualStrings("initial task", h.state.history.items[0]);
    try std.testing.expectEqualStrings("steer correction", h.state.history.items[1]);
    try std.testing.expectEqualStrings("rejected", h.state.composer.items);
}

test "P1-07: ScrollAnchor keeps reading position anchored across fold toggle above and terminal resize" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 16);
    defer h.deinit();

    h.state.timeline_prefs.detail.shell.placement = .separate;
    h.state.timeline_prefs.detail.shell.details = .collapsed;
    h.state.timeline_prefs.detail.tools.placement = .separate;
    h.state.timeline_prefs.detail.tools.details = .collapsed;
    h.state.bumpTimelinePrefs();

    // Turn 1: collapsible tool block above the anchor
    try h.state.md.appendUserMessage(gpa, "turn 1");
    try h.state.md.appendToolStartWithTarget(gpa, "c1", "bash", "seq 1 6");
    try h.state.md.appendToolEndWithTarget(gpa, "c1", "bash", "seq 1 6", false, "o1\no2\no3\no4\no5\no6");
    try h.state.md.feedText(gpa, "t1 reply\n");
    // Turns 2..5: populate scrollable content and anchor target in Turn 4
    try h.state.md.appendUserMessage(gpa, "turn 2");
    try h.state.md.feedText(gpa, "t2 a\nt2 b\nt2 c\n");
    try h.state.md.appendUserMessage(gpa, "turn 3");
    try h.state.md.feedText(gpa, "t3 a\nt3 b\nt3 c\n");
    try h.state.md.appendUserMessage(gpa, "turn 4");
    try h.state.md.feedText(gpa, "ANCHOR_TARGET_LINE\nt4 after\n");
    try h.state.md.appendUserMessage(gpa, "turn 5");
    try h.state.md.feedText(gpa, "t5 a\nt5 b\nt5 c\nt5 d\nt5 e\nt5 f\nt5 g\n");
    try h.render();

    // Find ANCHOR_TARGET_LINE visual row index and scroll so it sits inside the viewport
    var anchor_vr_idx: ?usize = null;
    for (0..layout.cacheTotalRows(&h.state.row_cache)) |ri| {
        const vr = layout.cacheVisualRowAt(&h.state.row_cache, ri);
        for (vr.spans) |sp| {
            if (std.mem.indexOf(u8, sp.text, "ANCHOR_TARGET_LINE") != null) {
                anchor_vr_idx = ri;
                break;
            }
        }
        if (anchor_vr_idx != null) break;
    }
    try std.testing.expect(anchor_vr_idx != null);
    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = anchor_vr_idx.? -| 2;
    try h.render();
    const row_before = (try findRowContaining(gpa, &h.vx.screen, "ANCHOR_TARGET_LINE")).?;
    try std.testing.expect(h.state.scroll_anchor != null);

    // Find Turn 1's tool fold_key and expand it (+6 rows above anchor)
    var t1_tool_fk: ?u64 = null;
    for (0..layout.cacheTotalRows(&h.state.row_cache)) |ri| {
        const vr = layout.cacheVisualRowAt(&h.state.row_cache, ri);
        if (vr.turn_num == 1 and vr.vkind == .tool_header) {
            t1_tool_fk = vr.fold_key;
            break;
        }
    }
    try h.state.toggleFoldOverride(gpa, t1_tool_fk.?, true);
    try h.render();
    try std.testing.expect(!h.state.auto_scroll);
    const row_after_fold = (try findRowContaining(gpa, &h.vx.screen, "ANCHOR_TARGET_LINE")).?;
    try std.testing.expectEqual(row_before, row_after_fold);

    // Terminal resize keeps ANCHOR_TARGET_LINE anchored in view
    try h.vx.resize(gpa, &h.out.writer, .{ .rows = 18, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "ANCHOR_TARGET_LINE")) != null);
}

test "P1-08: 3-state Ctrl+O preserves manual overrides and tool fold_key survives preceding output insertion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();

    h.state.timeline_prefs.detail.shell.placement = .separate;
    h.state.timeline_prefs.detail.shell.details = .collapsed;
    h.state.timeline_prefs.detail.tools.placement = .separate;
    h.state.timeline_prefs.detail.tools.details = .collapsed;
    h.state.bumpTimelinePrefs();

    try h.state.md.appendUserMessage(gpa, "two tools");
    try h.state.md.appendToolStartWithTarget(gpa, "cA", "bash", "echo A");
    try h.state.md.appendToolStartWithTarget(gpa, "cB", "bash", "echo B");
    try h.state.md.appendToolEndWithTarget(gpa, "cB", "bash", "echo B", false, "b_out_1\nb_out_2");
    try h.render();

    var fk_b_before: ?u64 = null;
    for (0..layout.cacheTotalRows(&h.state.row_cache)) |ri| {
        const vr = layout.cacheVisualRowAt(&h.state.row_cache, ri);
        if (vr.vkind == .tool_header and std.mem.indexOf(u8, vr.text, "echo B") != null) {
            fk_b_before = vr.fold_key;
            break;
        }
    }
    try std.testing.expect(fk_b_before != null);

    // Manually expand Tool B before Tool A inserts 5 output lines ahead of Tool B
    try h.state.toggleFoldOverride(gpa, fk_b_before.?, true);
    try h.state.md.appendToolEndWithTarget(gpa, "cA", "bash", "echo A", false, "a1\na2\na3\na4\na5");
    try h.render();

    var fk_b_after: ?u64 = null;
    for (0..layout.cacheTotalRows(&h.state.row_cache)) |ri| {
        const vr = layout.cacheVisualRowAt(&h.state.row_cache, ri);
        if (vr.vkind == .tool_header and std.mem.indexOf(u8, vr.text, "echo B") != null) {
            fk_b_after = vr.fold_key;
            break;
        }
    }
    try std.testing.expectEqual(fk_b_before, fk_b_after);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "b_out_1")) != null);

    // 3-state Ctrl+O cycle preserves manual override and honors .collapsed over .expanded category default
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.expanded, h.state.global_detail_fold);
    try std.testing.expect(h.state.fold_overrides.get(fk_b_before.?) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.collapsed, h.state.global_detail_fold);
    try std.testing.expect(!h.state.effectiveDefaultExpanded(.expanded));
    try std.testing.expect(h.state.fold_overrides.get(fk_b_before.?) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.inherit, h.state.global_detail_fold);
    try std.testing.expect(h.state.effectiveDefaultExpanded(.expanded));
    try std.testing.expect(h.state.fold_overrides.get(fk_b_before.?) != null);
}

test "P1-09: 中\\nx vertical cursor movement keeps valid UTF-8 and multiline paste marker stays atomic on Ctrl+W / Up / Down" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. 中\nx -> Up -> insert 'a' -> Down -> insert 'b' keeps valid UTF-8
    try h.state.composer.appendSlice(gpa, "中\nx");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(h.state.cursor == 0 or h.state.cursor == 3);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.state.composer.items));

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b', .text = "b" });
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.state.composer.items));

    // 2. Multiline paste marker integrity on Up/Down and Ctrl+W
    h.state.clearComposerDraft(gpa);
    try h.state.composer.appendSlice(gpa, "top line\n");
    h.state.cursor = h.state.composer.items.len;
    const big_ml = "p1\np2\np3\np4\np5\np6\np7\np8\np9\np10\np11\np12";
    try state_mod.insertPastedText(gpa, &h.state, big_ml);
    try std.testing.expect(std.mem.indexOf(u8, h.state.composer.items, "[paste #1 +12 lines]") != null);

    // Move Up to top line and back Down -> cursor snaps cleanly outside paste marker (not inside "[paste #1 +12 lines]")
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(comp.findPasteMarkerSpan(h.state.composer.items, h.state.cursor, .backspace) != null or
        h.state.cursor == "top line\n".len);

    // Move cursor to end of marker and press Ctrl+W -> deletes entire marker atomically without splitting on internal spaces
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'w', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("top line\n", h.state.composer.items);
}

test "P1-10: very long composer line clips cleanly without wrapping onto adjacent rows or bottom rule" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 60, 16);
    defer h.deinit();

    try h.state.composer.appendSlice(gpa, "START_");
    try h.state.composer.appendNTimes(gpa, 'x', 488);
    try h.state.composer.appendSlice(gpa, "_END");

    // Cursor at start (offset 0) must not let remaining 490+ bytes wrap onto bottom rule or status bar
    h.state.cursor = 0;
    try h.render();
    const top_rule = try extractRowText(gpa, &h.vx.screen, 12);
    defer gpa.free(top_rule);
    const comp_row = try extractRowText(gpa, &h.vx.screen, 13);
    defer gpa.free(comp_row);
    const bot_rule = try extractRowText(gpa, &h.vx.screen, 14);
    defer gpa.free(bot_rule);
    const bar_row = try extractRowText(gpa, &h.vx.screen, 15);
    defer gpa.free(bar_row);

    try std.testing.expect(std.mem.indexOf(u8, top_rule, "────") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp_row, "START_") != null);
    try std.testing.expect(std.mem.indexOf(u8, bot_rule, "────") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bot_rule, "xxx"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bar_row, "xxx"));

    // Cursor at end horizontally scrolls to show "_END" while keeping rules intact
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "_END")) != null);
    const bot_rule2 = try extractRowText(gpa, &h.vx.screen, 14);
    defer gpa.free(bot_rule2);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bot_rule2, "xxx"));
}

test "P1-24: FailingAllocator OOM safety on insertPastedText and replaceAtCandidatesByKind" {
    const gpa = std.testing.allocator;
    const big_paste = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12";

    var fail_idx: usize = 0;
    while (fail_idx < 24) : (fail_idx += 1) {
        var st = TuiAppState.init(false);
        defer st.deinit(gpa);
        const sk = [_]AtCandidate{
            .{ .kind = .skill, .name = try gpa.dupe(u8, "zig-017-style"), .description = try gpa.dupe(u8, "skill") },
        };
        try st.replaceAtCandidatesByKind(gpa, .skill, &sk);
        const old_f = [_]AtCandidate{
            .{ .kind = .file, .name = try gpa.dupe(u8, "old.zig"), .description = try gpa.dupe(u8, "old") },
        };
        try st.replaceAtCandidatesByKind(gpa, .file, &old_f);

        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        const paste_res = state_mod.insertPastedText(fa.allocator(), &st, big_paste);
        if (paste_res) |_| {} else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }

        const cands = [_]AtCandidate{
            .{ .kind = .file, .name = try gpa.dupe(u8, "src/a.zig"), .description = try gpa.dupe(u8, "file a") },
            .{ .kind = .file, .name = try gpa.dupe(u8, "src/b.zig"), .description = try gpa.dupe(u8, "file b") },
            .{ .kind = .file, .name = try gpa.dupe(u8, "src/c.zig"), .description = try gpa.dupe(u8, "file c") },
        };
        var fa2 = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        if (st.replaceAtCandidatesByKind(fa2.allocator(), .file, &cands)) |_| {} else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            for (cands) |c| {
                gpa.free(c.name);
                if (c.description.len > 0) gpa.free(c.description);
            }
        }
    }
}

test "P1-14: failed model/select rolls back full snapshot and tui.notify saves & hydrates" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"id\":\"prov_a\",\"base_url\":\"https://a.example\",\"has_api_key\":true,\"model\":\"model-a\",\"context_window\":128000,\"max_output_tokens\":16000,\"supports_vision\":true,\"supports_reasoning\":true,\"effort\":\"high\",\"providers\":[{\"id\":\"prov_a\",\"base_url\":\"https://a.example\",\"has_api_key\":true,\"is_active\":true},{\"id\":\"prov_b\",\"base_url\":\"https://b.example\",\"has_api_key\":false,\"is_active\":false}]}",
        .{},
    );
    defer parsed.deinit();
    applyProviderPayload(gpa, &h.state, parsed.value.object);

    // 1. Optimistic switch to prov_b + model-b followed by failed RPC error rolls back full snapshot
    h.state.savePrevModelForRollback();
    h.state.setActiveProviderBuf("prov_b");
    h.state.setBaseUrlBuf("https://b.example");
    h.state.has_api_key = false;
    h.state.setActiveModelBuf("model-b");
    h.state.active_context_window = 32_000;
    h.state.active_max_output_tokens = 4_000;
    h.state.active_supports_vision = false;
    h.state.active_supports_reasoning = false;
    h.state.setEffortIdxByStr("off");
    try sendModelSelectRpc(gpa, &h.client, &h.state, "prov_b", "model-b", "off");
    const req_id = h.state.req_model_select.?;
    const err_json = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32001,\"message\":\"model not found\"}}}}", .{req_id});
    defer gpa.free(err_json);
    try handleRpcEvent(gpa, &h.state, &h.client, err_json);

    try std.testing.expectEqualStrings("prov_a", h.state.activeProvider());
    try std.testing.expectEqualStrings("https://a.example", h.state.activeBaseUrl());
    try std.testing.expect(h.state.has_api_key);
    try std.testing.expectEqualStrings("model-a", h.state.activeModel());
    try std.testing.expectEqual(@as(u32, 128_000), h.state.active_context_window);
    try std.testing.expectEqual(@as(u32, 16_000), h.state.active_max_output_tokens);
    try std.testing.expect(h.state.active_supports_vision);
    try std.testing.expect(h.state.active_supports_reasoning);
    try std.testing.expectEqualStrings("high", h.state.activeEffortStr());

    // 2. tui.notify config save + hydration
    h.state.panel.openTab(.config);
    h.state.panel.config_vp.selected = ConfigFieldId.notify.idx();
    try stepConfigField(gpa, &h.client, &h.state, .notify, 1);
    var rbuf: [2048]u8 = undefined;
    const sent = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"tui.notify\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"osc9\"") != null);

    const cfg_parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_notify\":\"bell\"}", .{});
    defer cfg_parsed.deinit();
    applyConfigPayload(&h.state, cfg_parsed.value.object);
    try std.testing.expectEqualStrings("bell", @tagName(h.state.chrome.notify_mode));
}

test "P1-13 & P1-11: flushTimelinePrefsToDisk dirty retention, startup config/get vs timeline.json, and failed turn/send history rollback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Write error retains timeline_prefs_dirty = true; subsequent valid write clears it
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker_file", .data = "not a directory" });
    const bad_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blocker_file", "timeline.json" });
    defer gpa.free(bad_path);
    const good_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg", "timeline.json" });
    defer gpa.free(good_path);

    {
        var st = TuiAppState.init(false);
        defer st.deinit(gpa);
        st.io_opt = io;
        st.setTimelinePrefsPath(bad_path);
        st.timeline_prefs.detail.thinking.placement = .separate;
        st.timeline_prefs.detail.thinking.details = .expanded;
        st.timeline_prefs.changed_files = true;
        st.timeline_prefs_dirty = true;
        try std.testing.expect(!st.flushTimelinePrefsToDisk(gpa));
        try std.testing.expect(st.timeline_prefs_dirty);

        st.setTimelinePrefsPath(good_path);
        try std.testing.expect(st.flushTimelinePrefsToDisk(gpa));
        try std.testing.expect(!st.timeline_prefs_dirty);
    }

    // 2. Startup config/get base tui.view does NOT clobber saved timeline.json category detail
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();
        h.state.io_opt = io;
        h.state.setTimelinePrefsPath(good_path);
        h.state.loadTimelinePrefsFromDisk(gpa, io);
        h.state.req_config_get = 44;
        try handleRpcEvent(
            gpa,
            &h.state,
            &h.client,
            "{\"jsonrpc\":\"2.0\",\"id\":44,\"result\":{\"tui_view\":\"compact\",\"tui_theme\":\"dark\"}}",
        );
        try std.testing.expect(h.state.initial_config_hydrated);
        try std.testing.expectEqual(theme.TimelinePlacement.separate, h.state.timeline_prefs.detail.thinking.placement);
        try std.testing.expectEqual(theme.TimelineExpansion.expanded, h.state.timeline_prefs.detail.thinking.details);
        try std.testing.expect(h.state.timeline_prefs.changed_files);
    }

    // 3. P1-11: failed turn/send rolls back tentative history entry while keeping prior confirmed turns
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();
        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try sendPromptRpc(gpa, &h.client, "confirmed turn", &h.state);
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
        try sendPromptRpc(gpa, &h.client, "rejected turn", &h.state);
        try std.testing.expectEqual(@as(usize, 2), h.state.history.items.len);

        const send_id = h.state.req_turn_send.?;
        const err_json = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"rejected\"}}}}", .{send_id});
        defer gpa.free(err_json);
        try handleRpcEvent(gpa, &h.state, &h.client, err_json);
        try std.testing.expectEqual(@as(usize, 1), h.state.history.items.len);
        try std.testing.expectEqualStrings("confirmed turn", h.state.history.items[0]);
    }
}

test "P2: 36/60/80-col code line completeness, >128 token .plain tail, Markdown table escaping/>12 cols, >32 question options, and OSC 11 re-query" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. >128 tokens tail preserved as .plain in tokenizeCodeLine
    {
        var code_w: std.Io.Writer.Allocating = .init(gpa);
        defer code_w.deinit();
        for (0..80) |idx| {
            if (idx > 0) try code_w.writer.writeAll("+");
            try code_w.writer.print("v{d}", .{idx});
        }
        try code_w.writer.writeAll(";TAIL_END_MARKER");
        var toks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
        const cnt = tokenizeCodeLine(code_w.written(), &toks);
        try std.testing.expectEqual(Layout.max_code_tokens_per_line, cnt);
        try std.testing.expectEqual(CodeTokenKind.plain, toks[cnt - 1].kind);
        try std.testing.expect(std.mem.endsWith(u8, toks[cnt - 1].text, ";TAIL_END_MARKER"));
    }

    // 2. 36/60/80-col code line completeness: final column character renders intact on screen
    for ([_]u16{ 36, 60, 80 }) |cols| {
        var h = try TestRenderHarness.init(gpa, io, cols, 20);
        defer h.deinit();
        const card_w: u16 = cols -| 4;
        const code_w = layout.codeContentWidth(card_w, 2);
        const exact_line = try gpa.alloc(u8, code_w);
        defer gpa.free(exact_line);
        @memset(exact_line[0 .. code_w - 1], 'a');
        exact_line[code_w - 1] = 'Z';

        const md_src = try gpa.print("```zig\n{s}\n```\n", .{exact_line});
        defer gpa.free(md_src);
        try h.state.md.appendUserMessage(gpa, "code");
        try h.state.md.feedText(gpa, md_src);
        try h.render();

        const code_row = (try findRowContaining(gpa, &h.vx.screen, "aaa")).?;
        const row_txt = try extractRowText(gpa, &h.vx.screen, code_row);
        defer gpa.free(row_txt);
        try std.testing.expect(std.mem.indexOfScalar(u8, row_txt, 'Z') != null);
    }

    // 3. Escaped \| & inline-code `|` Markdown table cells + >12 cols non-dropping
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        const esc_lines = [_]RenderedLine{
            .{ .kind = .table_row, .text = try aa.dupe(u8, "| Col1 \\| X | `a|b` | Col3 |") },
            .{ .kind = .table_row, .text = try aa.dupe(u8, "|---|---|---|") },
            .{ .kind = .table_row, .text = try aa.dupe(u8, "| v1 | v2 | v3 |") },
        };
        const esc_rows = try formatAlignedTableVisuals(aa, null, "", &esc_lines, 80);
        try std.testing.expectEqual(@as(usize, 3), esc_rows.len);
        const joined_hdr = try std.mem.join(aa, "", blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            for (esc_rows[0].spans) |sp| try parts.append(aa, sp.text);
            break :blk parts.items;
        });
        try std.testing.expect(std.mem.indexOf(u8, joined_hdr, "Col1 | X") != null);
        try std.testing.expect(std.mem.indexOf(u8, joined_hdr, "a|b") != null);
        try std.testing.expect(std.mem.indexOf(u8, joined_hdr, "Col3") != null);

        // 14-column table keeps columns 13 & 14 in both wide horizontal and narrow degraded modes
        const wide_lines = [_]RenderedLine{
            .{ .kind = .table_row, .text = try aa.dupe(u8, "|c1|c2|c3|c4|c5|c6|c7|c8|c9|c10|c11|c12|c13|c14|") },
            .{ .kind = .table_row, .text = try aa.dupe(u8, "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|") },
            .{ .kind = .table_row, .text = try aa.dupe(u8, "|v1|v2|v3|v4|v5|v6|v7|v8|v9|v10|v11|v12|v13|v14|") },
        };
        const wide_rows = try formatAlignedTableVisuals(aa, null, "", &wide_lines, 200);
        const wide_data = try std.mem.join(aa, "", blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            for (wide_rows[2].spans) |sp| try parts.append(aa, sp.text);
            break :blk parts.items;
        });
        try std.testing.expect(std.mem.indexOf(u8, wide_data, "v13") != null);
        try std.testing.expect(std.mem.indexOf(u8, wide_data, "v14") != null);

        const narrow_rows = try formatAlignedTableVisuals(aa, null, "", &wide_lines, 40);
        var saw_v14 = false;
        for (narrow_rows) |nr| {
            for (nr.spans) |sp| {
                if (std.mem.indexOf(u8, sp.text, "v14") != null) saw_v14 = true;
            }
        }
        try std.testing.expect(saw_v14);
    }

    // 4. >32 question options multi-select + scrolling viewport
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 16);
        defer h.deinit();

        var q_w: std.Io.Writer.Allocating = .init(gpa);
        defer q_w.deinit();
        try q_w.writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q40\",\"question\":\"Pick\",\"multi_select\":true,\"options\":[");
        for (0..40) |idx| {
            if (idx > 0) try q_w.writer.writeByte(',');
            try q_w.writer.print("\"opt_{d:0>2}\"", .{idx});
        }
        try q_w.writer.writeAll("]}}");
        try handleRpcEvent(gpa, &h.state, &h.client, q_w.written());
        try h.render();

        for (0..35) |_| {
            try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        }
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ' ', .text = " " });
        try h.render();
        try std.testing.expect(h.state.pending_question.?.isOptionChecked(35));
        try std.testing.expect(h.state.pending_question.?.vp.scroll_offset > 0);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[x] opt_35")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Other...")) != null);
    }

    // 5. OSC 11 re-query emitted when switching non-system -> .system
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();
        h.state.theme_mode = .dark;
        state_mod.setFieldOptionByStr(h.state.panel.fieldPtr(.theme), "dark");
        const before_len = h.out.written().len;
        for ("/theme system") |ch| {
            try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = &.{ch} });
        }
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expectEqual(ThemeMode.system, h.state.theme_mode);
        const newly_written = h.out.written()[before_len..];
        try std.testing.expect(std.mem.indexOf(u8, newly_written, "\x1b]11;?") != null);
    }

    // 6. tui.exit_summary hydrates from config/get and toggles cleanly in Config panel
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try std.testing.expect(h.state.exit_summary_enabled);
        h.state.req_config_get = 911;
        try handleRpcEvent(
            gpa,
            &h.state,
            &h.client,
            "{\"jsonrpc\":\"2.0\",\"id\":911,\"result\":{\"tui_exit_summary\":false}}",
        );
        try std.testing.expect(!h.state.exit_summary_enabled);
        try std.testing.expectEqualStrings("false", h.state.panel.field(.exit_summary).value());

        h.state.panel.openTab(.config);
        h.state.panel.config_vp.selected = ConfigFieldId.exit_summary.idx();
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
        try std.testing.expect(h.state.exit_summary_enabled);
        var rbuf: [4096]u8 = undefined;
        const reqs = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, reqs, "\"key\":\"tui.exit_summary\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, reqs, "\"value\":\"true\"") != null);
    }

    // 7. Startup --continue/--resume with prompt defers turn/send until session/resume completes, and frees cleanly on error
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        h.state.deferred_initial_prompt = try gpa.dupe(u8, "follow up prompt");
        try sendSessionResumeRpc(gpa, &h.client, &h.state, "/tmp/ws/s_100.wal");
        var rbuf1: [4096]u8 = undefined;
        const sent1 = readTestNonBlock(fds[0], &rbuf1);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"method\":\"session/resume\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"path\":\"/tmp/ws/s_100.wal\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"method\":\"turn/send\"") == null);

        const rid = h.state.req_session_resume.?;
        const resume_ok = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"messages\":[{{\"role\":\"user\",\"content\":\"prior question\"}},{{\"role\":\"assistant\",\"content\":\"prior answer\"}}]}}}}",
            .{rid},
        );
        defer gpa.free(resume_ok);
        try handleRpcEvent(gpa, &h.state, &h.client, resume_ok);

        try std.testing.expect(h.state.deferred_initial_prompt == null);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "prior question")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "follow up prompt")) != null);
        var rbuf2: [4096]u8 = undefined;
        const sent2 = readTestNonBlock(fds[0], &rbuf2);
        try std.testing.expect(std.mem.indexOf(u8, sent2, "\"method\":\"turn/send\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent2, "follow up prompt") != null);

        // Error case frees deferred_initial_prompt without leak
        h.state.deferred_initial_prompt = try gpa.dupe(u8, "aborted prompt");
        try sendSessionResumeRpc(gpa, &h.client, &h.state, "s_bad");
        const err_rid = h.state.req_session_resume.?;
        const resume_err = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602,\"message\":\"session not found\"}}}}",
            .{err_rid},
        );
        defer gpa.free(resume_err);
        try handleRpcEvent(gpa, &h.state, &h.client, resume_err);
        try std.testing.expect(h.state.deferred_initial_prompt == null);
    }
}

test "PR4: authoritative turn_id badges, sticky header, and live turn reconciliation with branch gaps" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var h = try TestRenderHarness.init(gpa, io, 92, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // 1. Hydrate transcript with branch gaps (turns 1, 2, 5, 6) and verify badges + top header + sticky header.
    const gap_resume =
        "{\"resumed\":true,\"session_id\":\"s_gap\",\"branch_generation\":2,\"messages\":[" ++
        "{\"role\":\"user\",\"turn_id\":1,\"name\":\"\",\"content\":\"first branch q\"}," ++
        "{\"role\":\"assistant\",\"turn_id\":1,\"name\":\"\",\"content\":\"first answer\"}," ++
        "{\"role\":\"user\",\"turn_id\":2,\"name\":\"\",\"content\":\"second branch q\"}," ++
        "{\"role\":\"assistant\",\"turn_id\":2,\"name\":\"\",\"content\":\"second answer\"}," ++
        "{\"role\":\"user\",\"turn_id\":5,\"name\":\"\",\"content\":\"fifth after rewind\"}," ++
        "{\"role\":\"assistant\",\"turn_id\":5,\"name\":\"\",\"content\":\"line1\\nline2\\nline3\\nline4\\nline5\\nline6\\nline7\\nline8\\nline9\\nline10\\nline11\\nline12\\nline13\\nline14\\nline15\\nline16\\nline17\\nline18\\nline19\\nline20\"}," ++
        "{\"role\":\"user\",\"turn_id\":6,\"name\":\"\",\"content\":\"sixth latest q\"}," ++
        "{\"role\":\"assistant\",\"turn_id\":6,\"name\":\"\",\"content\":\"sixth answer\"}" ++
        "]}";
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, gap_resume, .{});
    defer parsed.deinit();
    try applySessionResumePayload(gpa, &h.state, &h.client, parsed.value.object);

    try std.testing.expectEqual(@as(usize, 4), h.state.md.turn_starts.items.len);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 5, 6 }, h.state.md.turn_ids.items);

    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = 0;
    try h.render();

    // Top session header reflects authoritative last turn_id (#6), not ordinal count (#4)
    const hdr_row = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(hdr_row);
    try std.testing.expect(std.mem.indexOf(u8, hdr_row, "Turn #6") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_row, "Turn #4") == null);

    // User card badges show authoritative IDs (1, 2, 5), never synthetic #3
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #2")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #5")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #3")) == null);

    // Scroll into the middle of Turn #5 -> sticky header displays "Turn #5"
    const t5_meta = layout.turnMetaAt(&h.state.row_cache, 3); // 3rd visual turn = authoritative Turn #5
    try std.testing.expectEqual(@as(u64, 5), t5_meta.turn_id);
    h.state.timeline_vp.scroll_offset = t5_meta.first_row + 3;
    try h.render();
    const sticky_row = try extractRowText(gpa, &h.vx.screen, 1);
    defer gpa.free(sticky_row);
    try std.testing.expect(std.mem.indexOf(u8, sticky_row, "Turn #5") != null);
    try std.testing.expect(std.mem.indexOf(u8, sticky_row, "Turn #3") == null);

    // Next live prompt starts as Turn #7, and authoritative done.turn_id=9 reconciles badge to Turn #9
    try sendPromptRpc(gpa, &h.client, "live follow up", &h.state);
    try std.testing.expectEqual(@as(u64, 7), h.state.md.turn_ids.items[h.state.md.turn_ids.items.len - 1]);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"turn_id\":9,\"ok\":true}}");
    try std.testing.expectEqual(@as(u64, 9), h.state.md.turn_ids.items[h.state.md.turn_ids.items.len - 1]);
    h.state.auto_scroll = true;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #9")) != null);

    // 2. Tail-sliced transcript starting at Turn #11 after omission notice preserves Turn #11 / #12
    const sliced_resume =
        "{\"resumed\":true,\"session_id\":\"s_tail\",\"branch_generation\":0,\"messages\":[" ++
        "{\"role\":\"system\",\"turn_id\":0,\"name\":\"\",\"content\":\"[20 earlier message(s) omitted from view; full history preserved in WAL]\"}," ++
        "{\"role\":\"user\",\"turn_id\":11,\"name\":\"\",\"content\":\"eleventh prompt\"}," ++
        "{\"role\":\"assistant\",\"turn_id\":11,\"name\":\"\",\"content\":\"eleventh reply\"}," ++
        "{\"role\":\"user\",\"turn_id\":12,\"name\":\"\",\"content\":\"twelfth prompt\"}" ++
        "]}";
    const parsed_tail = try std.json.parseFromSlice(std.json.Value, gpa, sliced_resume, .{});
    defer parsed_tail.deinit();
    try applySessionResumePayload(gpa, &h.state, &h.client, parsed_tail.value.object);
    try std.testing.expectEqualSlices(u64, &.{ 11, 12 }, h.state.md.turn_ids.items);
    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = 0;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #11")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #12")) != null);
}

test "PR4: deferred startup workspace/files, lazy @ catalog state machine, paste/skill/retry triggers, and coalesced session/list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Plain startup: NO workspace/files before @, YES session/list for welcome screen recents
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 26);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try rpc.sendStartupRpcs(gpa, &h.client, &h.state, .{ .initial_theme = "dark" });
        try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);
        // A delayed config/get must not replace a preview entered on the first frame.
        h.state.previewThemeOption(2);
        const saved = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_theme\":\"dark\"}", .{});
        defer saved.deinit();
        applyConfigPayload(&h.state, saved.value.object);
        try std.testing.expectEqual(ThemeMode.light, h.state.theme_mode);
        h.state.revertThemePreview();
        try std.testing.expectEqual(ThemeMode.dark, h.state.theme_mode);
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.unloaded, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files == null);
        try std.testing.expect(h.state.req_sessions_list != null);

        var rbuf: [8192]u8 = undefined;
        const sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"initialize\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"session_tree\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"session/subscribe\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"tree_events\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"session/list\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"workspace/files\"") == null);

        // Welcome screen recent sessions render cleanly once session/list responds
        const sl_resp = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[{{\"id\":\"s_recent\",\"path\":\"/tmp/s_recent.wal\",\"title\":\"recent welcome task\",\"turns\":3,\"updated_sec\":1700000000,\"is_current\":false}}]}}}}",
            .{h.state.req_sessions_list.?},
        );
        defer gpa.free(sl_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, sl_resp);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "recent welcome task")) != null);

        // First bare '@' interaction triggers workspace/files: unloaded -> loading -> loaded
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = '@', .text = "@" });
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.loading, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files != null);
        const wf_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, wf_sent, "\"method\":\"workspace/files\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, wf_sent, "\"query\":\"\"") != null);

        // RPC error transitions loading -> failed, and next '@' edit retries cleanly -> loading -> loaded
        const wf_err = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"scan failed\"}}}}",
            .{h.state.req_workspace_files.?},
        );
        defer gpa.free(wf_err);
        try handleRpcEvent(gpa, &h.state, &h.client, wf_err);
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.failed, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files == null);

        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 's', .text = "s" });
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.loading, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files != null);
        const retry_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, retry_sent, "\"method\":\"workspace/files\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, retry_sent, "\"query\":\"s\"") != null);

        // While "s" is in flight, type "rc" -> newer-query follow-up preserved after response
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'r', .text = "r" });
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c', .text = "c" });
        try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

        const wf_ok1 = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"files\":[\"src/main.zig\"],\"has_more\":true}}}}",
            .{h.state.req_workspace_files.?},
        );
        defer gpa.free(wf_ok1);
        try handleRpcEvent(gpa, &h.state, &h.client, wf_ok1);
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.loading, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files != null);
        const followup_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, followup_sent, "\"query\":\"src\"") != null);

        const wf_ok2 = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"files\":[\"src/main.zig\"],\"has_more\":false}}}}",
            .{h.state.req_workspace_files.?},
        );
        defer gpa.free(wf_ok2);
        try handleRpcEvent(gpa, &h.state, &h.client, wf_ok2);
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.loaded, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files == null);
    }

    // 2. First @ interaction matching an already-loaded skill STILL triggers workspace/files
    {
        var h = try TestRenderHarness.init(gpa, io, 90, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        h.state.req_ext_list = 10;
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"skills\":[{\"name\":\"demo-skill\",\"description\":\"Demo\"}]}}");
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.unloaded, h.state.workspace_files_state);

        // Paste "@demo" directly (matches demo-skill locally!) -> must still fire workspace/files
        try input.handlePastedText(gpa, &h.client, &h.state, "@demo");
        try std.testing.expectEqual(state_mod.WorkspaceFilesState.loading, h.state.workspace_files_state);
        try std.testing.expect(h.state.req_workspace_files != null);
        var rbuf: [4096]u8 = undefined;
        const sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"workspace/files\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"query\":\"demo\"") != null);
    }

    // 3. Startup with --resume skips eager workspace/files AND startup session/list,
    //    and applySessionResumePayload skips duplicate session/list unless /resume picker is open.
    {
        var h = try TestRenderHarness.init(gpa, io, 90, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try rpc.sendStartupRpcs(gpa, &h.client, &h.state, .{ .initial_resume_target = "s_prev" });
        var rbuf: [8192]u8 = undefined;
        const sent1 = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"method\":\"session/resume\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"method\":\"workspace/files\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, sent1, "\"method\":\"session/list\"") == null);
        try std.testing.expect(h.state.req_sessions_list == null);

        // Resume response completes -> NO redundant session/list fired (welcome is hidden, /resume closed)
        const resume_ok = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resumed\":true,\"session_id\":\"s_prev\",\"branch_generation\":0,\"messages\":[{{\"role\":\"user\",\"turn_id\":1,\"content\":\"hello\"}}]}}}}",
            .{h.state.req_session_resume.?},
        );
        defer gpa.free(resume_ok);
        try handleRpcEvent(gpa, &h.state, &h.client, resume_ok);
        const sent2 = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent2, "\"method\":\"session/context_stats\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent2, "\"method\":\"session/list\"") == null);
        try std.testing.expect(h.state.req_sessions_list == null);

        // Opening /resume picker fetches fresh session/list and coalesces duplicate requests while in flight
        try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/resume").?);
        try std.testing.expect(h.state.req_sessions_list != null);
        const first_sl_id = h.state.req_sessions_list.?;
        const sent3 = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent3, "\"method\":\"session/list\"") != null);

        // Duplicate trigger while in flight is coalesced (same req id, no second wire request)
        rpc.sendSessionsListRpc(&h.client, &h.state);
        try std.testing.expectEqual(first_sl_id, h.state.req_sessions_list.?);
        try std.testing.expectEqualStrings("", readTestNonBlock(fds[0], &rbuf));

        // Error clears req_sessions_list so subsequent open refreshes cleanly
        const sl_err = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"list failed\"}}}}",
            .{first_sl_id},
        );
        defer gpa.free(sl_err);
        try handleRpcEvent(gpa, &h.state, &h.client, sl_err);
        try std.testing.expect(h.state.req_sessions_list == null);
    }

    // 4. Startup with initial_prompt also skips eager workspace/files and startup session/list
    {
        var h = try TestRenderHarness.init(gpa, io, 90, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try rpc.sendStartupRpcs(gpa, &h.client, &h.state, .{ .initial_prompt = "run tests" });
        var rbuf: [8192]u8 = undefined;
        const sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"turn/send\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"workspace/files\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "\"method\":\"session/list\"") == null);
    }
}

test "PR5: welcome limited session/list, /resume pagination+dedup+query, independent prompt_history, and older-page scroll anchoring" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Welcome startup sends limit:6; /resume upgrades to limit:25, filters server-side, pages with cursor, and deduplicates by id
    {
        var h = try TestRenderHarness.init(gpa, io, 92, 24);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try rpc.sendStartupRpcs(gpa, &h.client, &h.state, .{});
        var rbuf: [8192]u8 = undefined;
        const startup_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, startup_sent, "\"method\":\"session/list\",\"params\":{\"limit\":6}") != null);

        // Complete startup welcome list with has_more=true
        const sl_welcome = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[{{\"id\":\"s_3\",\"path\":\"/p/3.wal\",\"title\":\"Alpha three\",\"turns\":2,\"updated_sec\":300,\"is_current\":false}}],\"total\":5,\"has_more\":true,\"next_cursor\":\"300:s_3\"}}}}",
            .{h.state.req_sessions_list.?},
        );
        defer gpa.free(sl_welcome);
        try handleRpcEvent(gpa, &h.state, &h.client, sl_welcome);
        try std.testing.expect(h.state.sessions_has_more);

        // Open /resume picker -> sends limit:25
        try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, resolveSlashCommand("/resume").?);
        const open_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, open_sent, "\"limit\":25") != null);

        const sl_p1 = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[" ++
                "{{\"id\":\"s_3\",\"path\":\"/p/3.wal\",\"title\":\"Alpha three\",\"turns\":2,\"updated_sec\":300,\"is_current\":false}}," ++
                "{{\"id\":\"s_2\",\"path\":\"/p/2.wal\",\"title\":\"Beta two\",\"turns\":1,\"updated_sec\":200,\"is_current\":false}}" ++
                "],\"total\":3,\"has_more\":true,\"next_cursor\":\"200:s_2\"}}}}",
            .{h.state.req_sessions_list.?},
        );
        defer gpa.free(sl_p1);
        try handleRpcEvent(gpa, &h.state, &h.client, sl_p1);
        try std.testing.expectEqual(@as(usize, 2), h.state.sessions.items.len);

        // Pressing Down near bottom triggers cursor-paginated append
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
        try std.testing.expect(h.state.req_sessions_list != null);
        try std.testing.expect(h.state.sessions_req_append);
        const page2_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, page2_sent, "\"cursor\":\"200:s_2\"") != null);

        // Page 2 includes overlapping s_2 (updated title) + new s_1 -> dedup keeps count=3 and updates s_2 in place
        const sl_p2 = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[" ++
                "{{\"id\":\"s_2\",\"path\":\"/p/2.wal\",\"title\":\"Beta two updated\",\"turns\":2,\"updated_sec\":200,\"is_current\":false}}," ++
                "{{\"id\":\"s_1\",\"path\":\"/p/1.wal\",\"title\":\"Gamma one\",\"turns\":4,\"updated_sec\":100,\"is_current\":false}}" ++
                "],\"total\":3,\"has_more\":false,\"next_cursor\":null}}}}",
            .{h.state.req_sessions_list.?},
        );
        defer gpa.free(sl_p2);
        try handleRpcEvent(gpa, &h.state, &h.client, sl_p2);
        try std.testing.expectEqual(@as(usize, 3), h.state.sessions.items.len);
        try std.testing.expectEqualStrings("Beta two updated", h.state.sessions.items[1].title);
        try std.testing.expectEqualStrings("s_1", h.state.sessions.items[2].id);
        try std.testing.expect(!h.state.sessions_has_more);

        // Typing filter query sends server-side query param
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
        const q_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, q_sent, "\"query\":\"a\"") != null);
    }

    // 2. Bounded tail resume + independent prompt_history recall + older-page load via PageUp (page < viewport)
    //    preserving scroll anchor, fold overrides, queue, prefs, and authoritative branch-gap turn IDs (1, 2, 5, 6)
    {
        var h = try TestRenderHarness.init(gpa, io, 92, 22);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        const tail_resume =
            "{\"resumed\":true,\"session_id\":\"s_paged\",\"branch_generation\":2,\"messages\":[" ++
            "{\"role\":\"user\",\"turn_id\":5,\"name\":\"\",\"content\":\"fifth after rewind\"}," ++
            "{\"role\":\"assistant\",\"turn_id\":5,\"name\":\"\",\"content\":\"fifth reply line\"}," ++
            "{\"role\":\"user\",\"turn_id\":6,\"name\":\"\",\"content\":\"sixth latest\"}," ++
            "{\"role\":\"assistant\",\"turn_id\":6,\"name\":\"\",\"content\":\"sixth reply line\"}" ++
            "],\"has_more_before\":true,\"oldest_msg_index\":4,\"earlier_messages\":4,\"total_messages\":8,\"before_cursor\":\"s_paged:2:4\"," ++
            "\"prompt_history\":[\"first q\",\"second q\",\"fifth after rewind\",\"sixth latest\"]}";
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, tail_resume, .{});
        defer parsed.deinit();
        try applySessionResumePayload(gpa, &h.state, &h.client, parsed.value.object);
        var rbuf: [8192]u8 = undefined;
        _ = readTestNonBlock(fds[0], &rbuf); // drain context_stats

        // Independent composer prompt history has all 4 prompts BEFORE loading older pages
        try std.testing.expectEqual(@as(usize, 4), h.state.historyLen());
        try std.testing.expectEqualStrings("first q", h.state.historyAt(0));
        try std.testing.expectEqualStrings("second q", h.state.historyAt(1));
        try std.testing.expectEqualStrings("fifth after rewind", h.state.historyAt(2));
        try std.testing.expectEqualStrings("sixth latest", h.state.historyAt(3));

        // Up arrow recalls all 4 prompts across restarts
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("sixth latest", h.state.composer.items);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("fifth after rewind", h.state.composer.items);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("second q", h.state.composer.items);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expectEqualStrings("first q", h.state.composer.items);
        h.state.clearComposerDraft(gpa);

        // Render initial short tail page (< viewport): top banner indicates older messages available
        try h.render();
        try std.testing.expect(h.state.timeline_vp.total_items <= h.state.last_body_rows);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Scroll up to load older messages (4 earlier)")) != null);

        // Record detail override on Turn #5 and a preference & queued item before loading older page
        const t5_fk = makeFoldKey(5, 5);
        try h.state.fold_overrides.put(gpa, t5_fk, .{ .base = false });
        h.state.timeline_prefs.changed_files = false;
        try h.state.queue.enqueueWithEpoch(gpa, "queued follow-up", .follow_up, h.state.session_epoch);

        // Press PageUp even though page < viewport -> triggers session/messages and captures anchor on Turn #5
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.page_up });
        try std.testing.expect(h.state.req_session_messages != null);
        try std.testing.expect(h.state.scroll_anchor != null);
        try std.testing.expectEqual(@as(u64, 5), h.state.scroll_anchor.?.turn_id);
        const sm_sent = readTestNonBlock(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, sm_sent, "\"method\":\"session/messages\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sm_sent, "\"before_index\":4") != null);
        try std.testing.expect(std.mem.indexOf(u8, sm_sent, "\"cursor\":\"s_paged:2:4\"") != null);

        // While loading, banner shows Loading state
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Loading older messages")) != null);

        // Deliver older page containing Turns 1 & 2 (enough lines to exceed viewport so scroll offset > 0!)
        const older_resp = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"s_paged\",\"branch_generation\":2,\"messages\":[" ++
                "{{\"role\":\"user\",\"turn_id\":1,\"name\":\"\",\"content\":\"first q\"}}," ++
                "{{\"role\":\"assistant\",\"turn_id\":1,\"name\":\"\",\"content\":\"a1\\na2\\na3\\na4\\na5\\na6\\na7\\na8\\na9\\na10\"}}," ++
                "{{\"role\":\"user\",\"turn_id\":2,\"name\":\"\",\"content\":\"second q\"}}," ++
                "{{\"role\":\"assistant\",\"turn_id\":2,\"name\":\"\",\"content\":\"b1\\nb2\\nb3\\nb4\\nb5\\nb6\\nb7\\nb8\\nb9\\nb10\"}}" ++
                "],\"has_more_before\":false,\"oldest_msg_index\":0,\"earlier_messages\":0,\"total_messages\":8,\"before_cursor\":null}}}}",
            .{h.state.req_session_messages.?},
        );
        defer gpa.free(older_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, older_resp);

        // Authoritative turn IDs are now [1, 2, 5, 6]; composer history, fold overrides, prefs, queue all preserved!
        try std.testing.expectEqualSlices(u64, &.{ 1, 2, 5, 6 }, h.state.md.turn_ids.items);
        try std.testing.expectEqual(@as(usize, 4), h.state.historyLen());
        try std.testing.expectEqual(false, h.state.fold_overrides.get(t5_fk).?.base.?);
        try std.testing.expect(!h.state.timeline_prefs.changed_files);
        try std.testing.expectEqual(@as(usize, 1), h.state.queue.items.items.len);
        try std.testing.expect(!h.state.transcript_has_more_before);

        // Render after prepend -> scroll anchor keeps Turn #5 in view (scroll_offset > 0, NOT jumped to Turn #1!)
        try h.render();
        try std.testing.expect(h.state.timeline_vp.scroll_offset > 0);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fifth after rewind")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #5")) != null);

        // Scrolling to top reveals older Turns #1 and #2 and removes the older-messages banner
        h.state.timeline_vp.scroll_offset = 0;
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn #1")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "first q")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Scroll up to load older")) == null);
    }

    // 3. Mouse wheel_up triggers session/messages at top, and SessionBusy vs stale_branch_gen errors behave cleanly
    {
        var h = try TestRenderHarness.init(gpa, io, 90, 22);
        defer h.deinit();

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        const tail_resume =
            "{\"resumed\":true,\"session_id\":\"s_wheel\",\"branch_generation\":1,\"messages\":[" ++
            "{\"role\":\"user\",\"turn_id\":10,\"content\":\"tenth q\"}" ++
            "],\"has_more_before\":true,\"oldest_msg_index\":18,\"earlier_messages\":18,\"total_messages\":19,\"before_cursor\":\"s_wheel:1:18\"}";
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, tail_resume, .{});
        defer parsed.deinit();
        try applySessionResumePayload(gpa, &h.state, &h.client, parsed.value.object);
        var rbuf: [4096]u8 = undefined;
        _ = readTestNonBlock(fds[0], &rbuf);
        try h.render();

        try input.handleMouseEventWithClient(gpa, &h.vx, &h.client, &h.state, .{
            .col = 10,
            .row = 5,
            .button = .wheel_up,
            .mods = .{},
            .type = .press,
        });
        try std.testing.expect(h.state.req_session_messages != null);
        const rid_busy = h.state.req_session_messages.?;
        _ = readTestNonBlock(fds[0], &rbuf);

        // SessionBusy error keeps has_more_before=true so user can retry once idle
        const busy_err = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32011,\"message\":\"busy\"}}}}", .{rid_busy});
        defer gpa.free(busy_err);
        try handleRpcEvent(gpa, &h.state, &h.client, busy_err);
        try std.testing.expect(h.state.req_session_messages == null);
        try std.testing.expect(h.state.transcript_has_more_before);

        // Retry via wheel_up, then stale_branch_gen clears has_more_before
        try input.handleMouseEventWithClient(gpa, &h.vx, &h.client, &h.state, .{
            .col = 10,
            .row = 5,
            .button = .wheel_up,
            .mods = .{},
            .type = .press,
        });
        const rid_stale = h.state.req_session_messages.?;
        const stale_err = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32010,\"message\":\"stale branch_generation\"}}}}", .{rid_stale});
        defer gpa.free(stale_err);
        try handleRpcEvent(gpa, &h.state, &h.client, stale_err);
        try std.testing.expect(h.state.req_session_messages == null);
        try std.testing.expect(!h.state.transcript_has_more_before);
    }
}

test "/mcp slash command, mcp/status response rendering, and Ctrl+P safety toggles" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const parsed_mcp = resolveSlashCommand("/mcp").?;
    try std.testing.expectEqual(SlashCommandId.mcp, parsed_mcp.spec.id);

    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    // 1. Hydrate sandbox.enforcement and mcp.enabled from config/get descriptor fields
    const cfg_json =
        "{\"fields\":[" ++
        "{\"key\":\"sandbox.enforcement\",\"value\":\"strict\",\"source\":\"global\",\"locked\":false}," ++
        "{\"key\":\"mcp.enabled\",\"value\":\"true\",\"source\":\"global\",\"locked\":false}" ++
        "]}";
    const parsed_cfg = try std.json.parseFromSlice(std.json.Value, gpa, cfg_json, .{});
    defer parsed_cfg.deinit();
    applyConfigPayload(&state, parsed_cfg.value.object);
    try std.testing.expectEqualStrings("strict", state.panel.field(.sandbox_enforcement).value());
    try std.testing.expectEqualStrings("true", state.panel.field(.mcp_enabled).value());
    try std.testing.expect(!state.panel.field(.mcp_enabled).locked);

    // 2. mcp/status disabled, error, and enabled 2-server payloads render cleanly
    state.req_mcp_status = 71;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":71,\"result\":{\"enabled\":false,\"loaded\":false,\"load_error\":\"\",\"live_servers\":0,\"total_spawns\":0,\"servers\":[]}}");
    try std.testing.expect(state.req_mcp_status == null);
    try std.testing.expectEqualStrings("mcp disabled", state.notice());

    state.req_mcp_status = 72;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":72,\"result\":{\"enabled\":true,\"loaded\":true,\"load_error\":\"\",\"live_servers\":1,\"total_spawns\":2,\"servers\":[{\"id\":\"fs\",\"enabled\":true,\"state\":\"live\",\"protocol\":\"2025-11-25\",\"cached_tools\":16,\"needs_discovery\":false},{\"id\":\"mem\",\"enabled\":true,\"state\":\"idle\",\"protocol\":\"2025-11-25\",\"cached_tools\":0,\"needs_discovery\":true}]}}");
    try std.testing.expect(state.req_mcp_status == null);
    try std.testing.expectEqualStrings("mcp status loaded", state.notice());

    state.req_mcp_status = 73;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":73,\"error\":{\"code\":-32603,\"message\":\"mcp err\"}}");
    try std.testing.expect(state.req_mcp_status == null);
    try std.testing.expectEqualStrings("mcp err", state.notice());
}

test "bracketed paste preserves LF, CRLF and CR without duplicating newlines" {
    const alloc = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(alloc);
    try state_mod.insertPastedText(alloc, &state, "a\nb\r\nc\rd");
    try std.testing.expectEqualStrings("a\nb\nc\nd", state.composer.items);
}

// ════════════════ model-based conformance ════════════════
// The abstract machine in fsm.zig is replayed against the REAL TuiAppState + input.handleKeyPress +
// rpc.handleRpcEvent. After every step the real state is projected onto fsm.State and must be a member of
// the model's successor set (state AND side effect). See docs/TUI_FSM.md.

const fsm = @import("fsm.zig");

const ConfFx = fsm.Fx;

const Conf = struct {
    gpa: std.mem.Allocator,
    h: TestRenderHarness,
    server_fd: std.posix.fd_t,
    layout: fsm.Layout = .classic,
    next_aid: u64 = 100,
    next_qid: u64 = 1,
    next_call: u64 = 1,
    fx: [8]ConfFx = undefined,
    fx_n: usize = 0,
    quit_seen: bool = false,
    unknown_methods: u32 = 0,

    fn init(gpa: std.mem.Allocator, io: std.Io) !Conf {
        var h = try TestRenderHarness.init(gpa, io, 100, 30);
        errdefer h.deinit();
        const fds = try createTestSocketPair();
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        return .{ .gpa = gpa, .h = h, .server_fd = fds[0] };
    }

    fn deinit(c: *Conf) void {
        c.h.client.deinit();
        const io = std.testing.io;
        const f: std.Io.File = .{ .handle = c.server_fd, .flags = .{ .nonblocking = true } };
        f.close(io);
        c.h.deinit();
    }

    fn st(c: *Conf) *TuiAppState {
        return &c.h.state;
    }

    /// Fresh real state equivalent to the abstract root `root` (see fsm.test_roots).
    fn reset(c: *Conf, root: fsm.State) !void {
        const gpa = c.gpa;
        c.h.state.deinit(gpa);
        c.h.state = TuiAppState.init(false);
        c.h.out.writer.end = 0;
        c.layout = root.layout;
        c.quit_seen = false;
        c.fx_n = 0;
        var buf: [4096]u8 = undefined;
        while (readTestNonBlock(c.server_fd, &buf).len > 0) {}
        const s = &c.h.state;
        s.theme_mode = .dark;
        s.focus_layout = root.layout == .focus;
        s.pending_resize = null;
        try s.providers.append(gpa, .{ .id = try gpa.dupe(u8, "p1"), .base_url = try gpa.dupe(u8, "http://p1/v1"), .has_api_key = true, .is_active = true, .display_name = try gpa.dupe(u8, "") });
        try s.providers.append(gpa, .{ .id = try gpa.dupe(u8, "p2"), .base_url = try gpa.dupe(u8, "http://p2/v1"), .has_api_key = true, .is_active = false, .display_name = try gpa.dupe(u8, "") });
        inline for (.{ .{ "m1", "p1" }, .{ "m2", "p1" }, .{ "m3", "p2" } }) |m| {
            try s.models.append(gpa, .{ .id = try gpa.dupe(u8, m[0]), .provider_id = try gpa.dupe(u8, m[1]), .context_window = 8000, .max_output_tokens = 1000, .supports_vision = false, .supports_reasoning = true, .discovered = true });
        }
        s.setActiveProviderBuf("p1");
        s.setActiveModelBuf("m1");
        s.setBaseUrlBuf("http://p1/v1");
        if (root.prov == .deferred) {
            s.provider_setup = .deferred;
            _ = s.requireProvider();
        }
        if (root.phase != .welcome) {
            try s.md.appendUserMessage(gpa, "hello");
            try s.md.appendToolStartWithTarget(gpa, "c0", "bash", "ls");
            try s.md.appendToolEndInfo(gpa, "c0", "bash", "ls", false, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", .{});
            try s.md.feedText(gpa, "done\n![pic](pic.png)\n");
            try s.md.flushPending(gpa);
        }
        if (root.hist) try s.pushHistory(gpa, "hello");
        if (root.phase == .running or root.phase == .interrupting) {
            s.is_running = true;
            s.active_turn_epoch = s.session_epoch;
            s.turn_interrupt_requested = root.phase == .interrupting;
        }
    }

    // ---- outgoing RPC capture ----

    fn fxOfLine(line: []const u8) ConfFx {
        const key = "\"method\":\"";
        const i = std.mem.indexOf(u8, line, key) orelse return .none;
        const rest = line[i + key.len ..];
        const j = std.mem.indexOfScalar(u8, rest, '"') orelse return .none;
        const m = rest[0..j];
        if (std.mem.eql(u8, m, "turn/interrupt")) return .interrupt;
        if (std.mem.eql(u8, m, "turn/send")) return .turn_send;
        if (std.mem.eql(u8, m, "turn/inject")) return .turn_inject;
        if (std.mem.eql(u8, m, "approval/resolve")) return if (std.mem.indexOf(u8, line, "\"decision\":\"deny\"") != null) .approval_deny else .approval_allow;
        if (std.mem.eql(u8, m, "question/respond")) return if (std.mem.indexOf(u8, line, "\"cancelled\":true") != null) .question_cancel else .question_answer;
        if (std.mem.eql(u8, m, "session/turns")) return if (std.mem.indexOf(u8, line, "\"preview_turn\"") != null) .none else .session_turns;
        if (std.mem.eql(u8, m, "session/rewind")) return .session_rewind;
        if (std.mem.eql(u8, m, "outcome/reconcile")) return .reconcile;
        if (std.mem.eql(u8, m, "config/set") or std.mem.eql(u8, m, "model/select") or std.mem.eql(u8, m, "provider/select")) return .config_set;
        if (std.mem.eql(u8, m, "provider/probe")) return .provider_probe;
        if (std.mem.startsWith(u8, m, "attachment/")) return .attachment;
        return .none;
    }

    fn drain(c: *Conf) void {
        var buf: [65536]u8 = undefined;
        while (true) {
            const got = readTestNonBlock(c.server_fd, &buf);
            if (got.len == 0) break;
            var it = std.mem.splitScalar(u8, got, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                const fx = fxOfLine(line);
                if (fx == .none) continue;
                if (c.fx_n < c.fx.len) {
                    c.fx[c.fx_n] = fx;
                    c.fx_n += 1;
                }
            }
        }
    }

    fn pendingFx(c: *Conf) ConfFx {
        var out: ConfFx = .none;
        if (c.fx_n > 0) out = c.fx[0];
        if (c.h.state.should_quit and !c.quit_seen) out = .quit;
        return out;
    }

    // ---- projection real -> abstract ----

    fn validUrl(address: []const u8) bool {
        if (std.mem.indexOfAny(u8, address, " \r\n\t") != null) return false;
        const uri = std.Uri.parse(address) catch return false;
        const host = uri.host orelse return false;
        return !host.isEmpty() and (std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "https")) and
            uri.user == null and uri.password == null and uri.query == null and uri.fragment == null;
    }

    fn validProviderId(id: []const u8) bool {
        if (id.len == 0 or id.len > 64 or std.mem.eql(u8, id, "all")) return false;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
        return true;
    }

    fn project(c: *Conf) fsm.State {
        const s = &c.h.state;
        const focus = s.focus_layout;
        var r: fsm.State = fsm.initial(c.layout);
        // overlay + FIFO interaction queue
        if (s.preview != null) {
            r.overlay = .preview;
        } else if (s.pending_question) |pq| {
            const tr = std.mem.trim(u8, pq.otherText(), " \t\r\n");
            r.otyped = tr.len > 0;
            r.ows = !r.otyped and pq.other_len > 0;
            r.qsel = @truncate(@min(pq.selected_idx, 2));
            if (pq.submit_state == .submitting) {
                r.overlay = .q_submit;
                r.subnote = pq.other_active;
            } else if (pq.other_active) {
                r.overlay = .q_other;
            } else {
                r.overlay = .q_list;
            }
        } else if (s.pending_approval) |ap| {
            const is_pres = s.presented_approval_id != null and s.presented_approval_id.? == ap.approval_id and
                (s.presented_approval_seq == null or s.presented_approval_seq.? == ap.instance_seq);
            const tr = std.mem.trim(u8, ap.denyNote(), " \t\r\n");
            r.otyped = tr.len > 0;
            r.ows = !r.otyped and ap.deny_note_len > 0;
            r.apseen = is_pres;
            if (ap.submit_state == .submitting) {
                r.overlay = .ap_submit;
                r.subnote = ap.deny_note_active;
                r.asel = @truncate(ap.selected_opt);
            } else if (!is_pres) {
                r.overlay = .ap_unseen;
            } else if (ap.deny_note_active) {
                r.overlay = .ap_note;
                r.asel = @truncate(ap.selected_opt);
            } else {
                r.overlay = .ap_list;
                r.asel = @truncate(ap.selected_opt);
            }
        }
        if (r.overlay != .none and r.overlay != .preview and s.interaction_queue.items.len > 0) {
            r.iqueue = switch (s.interaction_queue.items[0]) {
                .approval => .ap,
                .question => .q,
            };
        }
        // base (same priority chain as input.handleKeyPressInner)
        if (s.agents_modal_open) {
            r.base = .agents;
            r.rv_under = s.review_line != null;
            r.sel = @truncate(@min(s.agents_vp.selected, 1));
        } else if (s.rewind_panel_open) {
            r.base = switch (s.rewind_step) {
                .pick_turn => .rewind_turns,
                .pick_mode => if (!focus) .rewind_mode else if (s.rewind_confirm) .rewind_confirm else .rewind_scope,
                .confirm_chat => .rewind_clear,
            };
            r.rv_under = s.review_line != null;
            r.sel = @truncate(s.rewind_vp.selected);
            if (r.base == .rewind_turns) r.psel = @intFromBool(s.rewind_turns.items.len > 1);
            if (r.base == .rewind_scope) r.row = @truncate(s.rewind_scope);
        } else if (s.review_line != null) {
            r.base = .review;
        } else if (s.editingProviderSetup()) {
            r.base = switch (s.provider_setup) {
                .name => .setup_name,
                .rename => .setup_rename,
                .choice => .setup_choice,
                .address => .setup_address,
                .key => .setup_key,
                .checking => .setup_checking,
                .failed => .setup_failed,
                .models => .setup_models,
                .manual => .setup_manual,
                .saving => .setup_saving,
                .configured, .deferred => unreachable,
            };
            r.pnl = s.panel.open;
            r.mode = if (s.connection.adding) 1 else if (s.connection.editing) (if (s.cfg_picker != null and s.provider_detail != null) @as(u2, 3) else 2) else 0;
            if (r.mode == 3) r.psel = if (s.provider_detail.? == 1) 1 else 0;
            r.fromset = s.connection.from_settings;
            r.preset = @truncate(s.connection.preset);
            if (s.connectionInput()) |buf| {
                if (s.provider_setup == .name) {
                    r.typed = validProviderId(buf.items);
                    r.aws = !r.typed and buf.items.len > 0;
                } else {
                    const tr = std.mem.trim(u8, buf.items, " \t\r\n");
                    r.typed = tr.len > 0;
                    r.aws = !r.typed and buf.items.len > 0;
                }
            }
            r.ktyped = std.mem.trim(u8, s.connection.key.items, " \t\r\n").len > 0;
            r.aprefill = validUrl(std.mem.trim(u8, s.connection.address.items, " \t\r\n"));
            if (r.base == .setup_name) r.sel = 2;
            if (r.base == .setup_saving) r.rpres = s.req_provider_manage != null;
            r.row = @truncate(s.panel.config_vp.selected);
        } else if (s.reconcile_review) |rev| {
            r.base = if (rev.confirming) .reconcile_confirm else .reconcile;
            r.rpres = rev.confirming and rev.presented;
            r.row = @truncate(s.panel.config_vp.selected);
        } else if (s.panel.open) {
            r.row = @truncate(s.panel.config_vp.selected);
            if (s.panel.timeline_nested) {
                r.base = .panel_timeline_edit;
            } else if (s.cfg_picker) |pk| {
                if (pk.field == .model or pk.field == .provider) {
                    if (!focus) {
                        r.base = .pick_plain;
                    } else if (pk.field == .model) {
                        r.base = .pick_models;
                        r.mswitch = s.switching_model;
                    } else if (s.provider_detail) |pd| {
                        r.base = if (s.confirm_remove) .prov_confirm else .prov_detail;
                        r.psel = if (pd == 1) 1 else 0;
                        r.sel = @truncate(@min(pk.vp.selected, 4));
                    } else {
                        r.base = .pick_providers;
                        r.sel = @truncate(pk.vp.selected);
                    }
                } else r.base = .pick_preview;
            } else {
                r.base = switch (s.panel.tab) {
                    .config => .panel_config,
                    .context => .panel_context,
                    .jobs => .panel_jobs,
                    .status => .panel_status,
                    .help => .panel_help,
                    .timeline => .panel_timeline,
                };
            }
        }
        // phase
        r.phase = if (s.is_running) (if (s.turn_interrupt_requested) .interrupting else .running) else if (s.isWelcomeVisible()) .welcome else .idle;
        // composer
        const text = s.composer.items;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (text.len == 0) {
            r.composer = .empty;
        } else if (trimmed.len == 0) {
            r.composer = .ws;
        } else if (comp.findActiveSlashArgContext(text) != null) {
            r.composer = .arg;
            r.dismissed = s.slash_arg_dismissed;
        } else if (state_mod.isSlashMenuDraft(s)) {
            var matches: [BUILTIN_SLASH_COMMANDS.len]comp.SlashCommandSpec = undefined;
            const n = if (focus) state_mod.CommandMenu.collect(s).len else comp.filterSlashCommands(text, &matches);
            if (std.mem.trimStart(u8, text, "/").len == 0) {
                r.composer = if (s.slash_popup_vp.selected == 0) .s1 else .s1o;
            } else r.composer = if (n == 0) .sx else .s1o;
            r.dismissed = s.slash_popup_dismissed;
            r.unk = r.composer == .sx and s.unknown_slash_confirm_hash != 0 and s.unknown_slash_confirm_hash == std.hash.Wyhash.hash(0x2f, trimmed);
        } else if (focus and comp.findActiveAtQuery(text, s.cursor) != null) {
            r.composer = .at;
            r.dismissed = s.at_popup_dismissed;
        } else r.composer = .text;
        // queue & subagents
        r.queue = @intCast(@min(s.queue.items.items.len, 2));
        r.qwait = !s.is_running and r.queue > 0 and s.queue_waiting;
        if (s.editing_queue) {
            r.qf = .edit;
            r.draft_saved = s.queue_draft.text.items.len > 0;
        } else if (s.queue.focused) r.qf = .list;
        if (r.qf == .list) r.qact = switch (s.queue_action) {
            .follow_up => .follow,
            .steer => .steer,
            .cancel => .cancel,
        };
        r.child = s.child_view.active;
        r.subag = s.subagents.items.len > 0;
        r.ucall = s.unknown_calls.items.len > 0;
        if (r.base != .main and r.base != .agents and r.base != .review and !(@backingInt(r.base) >= @backingInt(fsm.Base.rewind_turns) and @backingInt(r.base) <= @backingInt(fsm.Base.rewind_confirm))) {
            r.origin = s.command_origin.text.items.len > 0;
            r.orig_s1 = r.origin and std.mem.trimStart(u8, s.command_origin.text.items, "/").len == 0 and s.command_viewport.selected == 0;
            r.direct = s.direct_command_picker;
        }
        r.aprev = s.req_attachment != null and s.attachment_preview;
        r.block = s.focus_key != null;
        r.stash = s.stash.text.items.len > 0;
        r.esc_armed = s.esc_count == 1;
        r.cc_armed = s.ctrl_c_armed;
        r.prov = if (s.editingProviderSetup()) (if (s.connection.editing) .configured else .deferred) else if (s.provider_setup == .deferred) .deferred else .configured;
        r.retry = s.retry_prompt != null;
        r.attach = s.req_attachment != null;
        r.hist = s.historyLen() > 0;
        r.browsing = s.history_idx != null and text.len > 0;
        r.quit = s.should_quit;
        for (s.md.lines.items) |ln| {
            if (ln.hasReviewDiff()) r.diff = true;
        }
        return r;
    }

    // ---- event application ----

    fn press(c: *Conf, key: vaxis.Key) !void {
        try handleKeyPress(c.gpa, &c.h.vx, &c.h.out.writer, &c.h.client, &c.h.state, key);
    }

    fn keyFor(e: fsm.Event) ?vaxis.Key {
        const K = vaxis.Key;
        return switch (e) {
            .esc => .{ .codepoint = K.escape },
            .enter => .{ .codepoint = K.enter },
            .alt_enter => .{ .codepoint = K.enter, .mods = .{ .alt = true } },
            .tab => .{ .codepoint = K.tab },
            .shift_tab => .{ .codepoint = K.tab, .mods = .{ .shift = true } },
            .up => .{ .codepoint = K.up },
            .down => .{ .codepoint = K.down },
            .left => .{ .codepoint = K.left },
            .right => .{ .codepoint = K.right },
            .backspace => .{ .codepoint = K.backspace },
            .page_up => .{ .codepoint = K.page_up },
            .page_down => .{ .codepoint = K.page_down },
            .ctrl_c => .{ .codepoint = 'c', .mods = .{ .ctrl = true } },
            .ctrl_p => .{ .codepoint = 'p', .mods = .{ .ctrl = true } },
            .ctrl_b => .{ .codepoint = 'b', .mods = .{ .ctrl = true } },
            .ctrl_o => .{ .codepoint = 'o', .mods = .{ .ctrl = true } },
            .ctrl_t => .{ .codepoint = 't', .mods = .{ .ctrl = true } },
            .ctrl_q => .{ .codepoint = 'q', .mods = .{ .ctrl = true } },
            .ctrl_d => .{ .codepoint = 'd', .mods = .{ .ctrl = true } },
            .ctrl_s => .{ .codepoint = 's', .mods = .{ .ctrl = true } },
            .ctrl_z => .{ .codepoint = 'z', .mods = .{ .ctrl = true } },
            .ctrl_r => .{ .codepoint = 'r', .mods = .{ .ctrl = true } },
            .ctrl_g => .{ .codepoint = 'g', .mods = .{ .ctrl = true } },
            .ctrl_y => .{ .codepoint = 'y', .mods = .{ .ctrl = true } },
            .ctrl_l => .{ .codepoint = 'l', .mods = .{ .ctrl = true } },
            .ctrl_v => .{ .codepoint = 'v', .mods = .{ .ctrl = true } },
            .alt_up => .{ .codepoint = K.up, .mods = .{ .alt = true } },
            .alt_down => .{ .codepoint = K.down, .mods = .{ .alt = true } },
            .alt_e => .{ .codepoint = 'e', .mods = .{ .alt = true } },
            .alt_i => .{ .codepoint = 'i', .mods = .{ .alt = true } },
            .space => .{ .codepoint = ' ', .text = " " },
            .ch_slash => .{ .codepoint = '/', .text = "/" },
            .ch_at => .{ .codepoint = '@', .text = "@" },
            .ch_x => .{ .codepoint = '9', .text = "9" },
            .ch_y => .{ .codepoint = 'y', .text = "y" },
            .ch_n => .{ .codepoint = 'n', .text = "n" },
            .ch_a => .{ .codepoint = 'a', .text = "a" },
            .ch_d => .{ .codepoint = 'd', .text = "d" },
            .ch_q => .{ .codepoint = 'q', .text = "q" },
            .ch_r => .{ .codepoint = 'r', .text = "r" },
            .ch_s => .{ .codepoint = 's', .text = "s" },
            .ch_j => .{ .codepoint = 'j', .text = "j" },
            .ch_k => .{ .codepoint = 'k', .text = "k" },
            .ch_f => .{ .codepoint = 'f', .text = "f" },
            .ch_t => .{ .codepoint = 't', .text = "t" },
            .ch_1 => .{ .codepoint = '1', .text = "1" },
            .ch_2 => .{ .codepoint = '2', .text = "2" },
            .ch_3 => .{ .codepoint = '3', .text = "3" },
            .ch_4 => .{ .codepoint = '4', .text = "4" },
            .ch_5 => .{ .codepoint = '5', .text = "5" },
            .ch_6 => .{ .codepoint = '6', .text = "6" },
            else => null,
        };
    }

    fn typeLine(c: *Conf, word: []const u8) !void {
        for (word) |ch| {
            var b = [1]u8{ch};
            try c.press(.{ .codepoint = ch, .text = b[0..1] });
        }
        try c.press(.{ .codepoint = vaxis.Key.enter });
    }

    fn feed(c: *Conf, comptime fmt: []const u8, args: anytype) !void {
        const msg = try c.gpa.print(fmt, args);
        defer c.gpa.free(msg);
        try handleRpcEvent(c.gpa, &c.h.state, &c.h.client, msg);
        if (c.h.state.pending_png) |png| {
            c.gpa.free(png);
            c.h.state.pending_png = null;
        }
    }

    const turns_active_json =
        "[{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":0}," ++
        "{\"turn_idx\":1,\"prompt\":\"t1\",\"edited_files_after\":0}," ++
        "{\"turn_idx\":2,\"prompt\":\"t2\",\"edited_files_after\":2}," ++
        "{\"turn_idx\":3,\"prompt\":\"t3\",\"edited_files_after\":0}]";

    const turns_empty_json = "[{\"turn_idx\":0,\"prompt\":\"\",\"edited_files_after\":0}]";

    fn deliverTurns(c: *Conf) !void {
        const s = &c.h.state;
        const id = s.req_session_turns orelse return;
        const payload = if (s.md.turn_starts.items.len == 0) turns_empty_json else turns_active_json;
        try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"turns\":{s}}}}}", .{ id, payload });
    }

    fn deliverSessionNew(c: *Conf) !void {
        const id = c.h.state.req_session_new orelse return;
        try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"s_new\",\"branch_generation\":0}}}}", .{id});
    }

    fn eventEnvelope(c: *Conf, comptime params: []const u8, args: anytype) !void {
        try c.feed("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":" ++ params ++ "}}", args);
    }

    fn applyEvent(c: *Conf, e: fsm.Event) !void {
        const s = &c.h.state;
        if (keyFor(e)) |k| {
            if (e == .alt_up or e == .alt_down) {
                const presented = s.presented_approval_id;
                const presented_seq = s.presented_approval_seq;
                const rpres = if (s.reconcile_review) |rev| rev.presented else false;
                try c.h.render();
                s.presented_approval_id = presented;
                s.presented_approval_seq = presented_seq;
                if (s.reconcile_review) |*rev| rev.presented = rpres;
            }
            try c.press(k);
            return;
        }
        switch (e) {
            .paste => try input.handlePastedText(c.gpa, &c.h.client, s, "pasted text"),
            .resize_narrow => s.pending_resize = .{ .rows = 30, .cols = 60, .x_pixel = 0, .y_pixel = 0 },
            .resize_normal => s.pending_resize = .{ .rows = 30, .cols = 100, .x_pixel = 0, .y_pixel = 0 },
            .resize_wide => s.pending_resize = .{ .rows = 30, .cols = 160, .x_pixel = 0, .y_pixel = 0 },
            .sse_text => try c.eventEnvelope("{{\"type\":\"text_delta\",\"text\":\"x\"}}", .{}),
            .sse_diff => {
                const n = c.next_call;
                c.next_call += 1;
                try c.eventEnvelope("{{\"type\":\"tool_end\",\"name\":\"edit\",\"call_id\":\"d{d}\",\"args_summary\":\"a.txt\",\"is_error\":false,\"content\":\"ok\",\"display\":{{\"kind\":\"diff\",\"path\":\"a.txt\",\"added\":1,\"removed\":0}}}}", .{n});
            },
            .sse_subagent => {
                try c.eventEnvelope("{{\"type\":\"subagent_started\",\"child_session_id\":\"sub-1\",\"role\":\"coder\",\"status\":\"running\"}}", .{});
                try c.eventEnvelope("{{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-1\",\"status\":\"running\"}}", .{});
            },
            .sse_unknown_call => {
                try s.unknown_calls.append(c.gpa, try c.gpa.dupe(u8, "call_u1"));
                try s.md.feedText(c.gpa, "\n[warning] 1 unresolved tool call(s) blocking writes; review each call with /reconcile\n");
                try s.md.flushPending(c.gpa);
            },
            .sse_approval => {
                const id = c.next_aid;
                c.next_aid += 1;
                try c.eventEnvelope("{{\"type\":\"approval_required\",\"approval_id\":{d},\"tool_name\":\"bash\",\"args_summary\":\"ls\"}}", .{id});
            },
            .sse_approval_resolved => {
                if (s.pending_approval) |ap| {
                    try c.eventEnvelope("{{\"type\":\"approval_resolved\",\"approval_id\":{d}}}", .{ap.approval_id});
                } else {
                    for (s.interaction_queue.items) |qi| {
                        if (qi == .approval) {
                            try c.eventEnvelope("{{\"type\":\"approval_resolved\",\"approval_id\":{d}}}", .{qi.approval.item.approval_id});
                            break;
                        }
                    }
                }
            },
            .sse_question => {
                const qid = c.next_qid;
                c.next_qid += 1;
                try c.eventEnvelope("{{\"type\":\"question_required\",\"question_id\":\"q{d}\",\"question\":\"pick\",\"options\":[\"a\",\"b\"]}}", .{qid});
            },
            .sse_done_ok => try c.eventEnvelope("{{\"type\":\"done\",\"ok\":true}}", .{}),
            .sse_done_err => try c.eventEnvelope("{{\"type\":\"done\",\"ok\":false,\"err_msg\":\"boom\"}}", .{}),
            .rpc_error => {
                const id: ?u64 = if (s.pending_question != null and s.pending_question.?.submit_state == .submitting)
                    s.req_question_respond
                else if (s.pending_approval != null and s.pending_approval.?.submit_state == .submitting)
                    s.req_approval_resolve
                else if (s.req_attachment) |a| a else if (s.req_provider_probe) |pr| pr else if (s.req_provider_manage) |pm| pm else if (s.req_provider_set) |ps| ps else if (s.switching_model) s.req_model_select else null;
                if (id) |rid| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"boom\"}}}}", .{rid});
            },
            .rsp_ok => {
                if (s.pending_approval != null and s.pending_approval.?.submit_state == .submitting) {
                    if (s.req_approval_resolve) |rid| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_resolved\":true,\"status\":\"approved_once\"}}}}", .{rid});
                } else if (s.pending_question != null and s.pending_question.?.submit_state == .submitting) {
                    if (s.req_question_respond) |rid| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_resolved\":true}}}}", .{rid});
                } else if (s.switching_model) {
                    if (s.req_model_select) |rid| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{rid});
                } else if (s.provider_setup == .saving) {
                    if (s.req_provider_manage) |rid| {
                        try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{rid});
                    } else if (s.req_provider_set) |rid| {
                        try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"refreshed\":true}}}}", .{rid});
                    }
                }
            },
            .rpc_eof => try state_mod.applyDisconnect(c.gpa, s),
            .rsp_turns => try c.deliverTurns(),
            .rsp_preview => if (s.req_attachment) |id| {
                s.io_opt = std.testing.io;
                defer s.io_opt = null;
                if (s.attachment_preview) {
                    s.native_graphics = true;
                    try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"data\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAHnOcQAAAAABJRU5ErkJggg==\"}}}}", .{id});
                    s.native_graphics = false;
                } else {
                    try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"name\":\"pic.png\"}}}}", .{id});
                }
            },
            .rsp_unconfigured => {
                s.provider_setup = .deferred;
                _ = s.requireProvider();
            },
            .rsp_probe_ok => if (s.req_provider_probe) |id| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"probe_id\":1,\"models\":[\"m1\",\"m2\"]}}}}", .{id}),
            .rsp_probe_fail => if (s.req_provider_probe) |id| try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Unauthorized\"}}}}", .{id}),
            .frame => try c.h.render(),
            .cmd_config => try c.typeLine("/config"),
            .cmd_model => try c.typeLine("/model"),
            .cmd_provider => try c.typeLine("/provider"),
            .cmd_rewind => try c.typeLine("/rewind"),
            .cmd_status => try c.typeLine("/status"),
            .cmd_agents => try c.typeLine("/agents"),
            .cmd_reconcile => try c.typeLine("/reconcile"),
            .cmd_timeline => try c.typeLine("/timeline"),
            .cmd_diff => try c.typeLine("/diff"),
            .cmd_quit => try c.typeLine("/quit"),
            else => unreachable,
        }
    }

    /// Applies `e`, then performs the environment follow-ups the model abstracts away
    /// (clipboard request, successful injection, session/turns response).
    /// Returns the observed side effect.
    fn run(c: *Conf, e: fsm.Event) !ConfFx {
        const s = &c.h.state;
        if (!(s.panel.open or s.rewind_panel_open or s.agents_modal_open)) s.panel.config_vp.selected = 0;
        c.fx_n = 0;
        if (e == .ctrl_v or e == .alt_i) {
            s.io_opt = std.testing.io;
            s.stub_clipboard_import_for_test = true;
            defer {
                s.io_opt = null;
                s.stub_clipboard_import_for_test = false;
            }
            try c.applyEvent(e);
        } else try c.applyEvent(e);
        c.drain();
        // The abstract running phase begins with the server's start event.
        if (s.awaiting_turn_start) {
            try c.eventEnvelope("{{\"type\":\"turn_started\",\"turn_id\":{d}}}", .{s.md.last_done_turn + 1});
            c.drain();
        }
        // The abstract turn_inject transition models an accepted steer. The
        // delayed, declined and failed replies have separate RPC/PTY tests.
        if (s.req_turn_inject) |id| {
            try c.feed("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"steer\"}}}}", .{id});
            c.drain();
        }
        if (s.req_session_turns != null) {
            try c.deliverTurns();
            c.drain();
        }
        if (s.req_session_new != null) {
            try c.deliverSessionNew();
            c.drain();
        }
        const fx = c.pendingFx();
        if (s.should_quit) c.quit_seen = true;
        return fx;
    }
};

const ConfReport = struct {
    gpa: std.mem.Allocator,
    map: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    steps: u64 = 0,
    skipped: u64 = 0,
    mismatches: u64 = 0,
    ignored_ok: u64 = 0,
    key_tag: []const u8 = "",

    const Entry = struct { count: u32, example: []u8 };

    fn deinit(r: *ConfReport) void {
        for (r.map.keys(), r.map.values()) |k, v| {
            r.gpa.free(k);
            r.gpa.free(v.example);
        }
        r.map.deinit(r.gpa);
    }

    fn diffNames(a: fsm.State, b: fsm.State, w: *std.Io.Writer) void {
        inline for (@typeInfo(fsm.State).@"struct".field_names) |fname| {
            const x = @field(a, fname);
            const y = @field(b, fname);
            if (x != y) w.print("{s}:{any}>{any} ", .{ fname, x, y }) catch {};
        }
    }

    fn fieldCount(a: fsm.State, b: fsm.State) usize {
        var n: usize = 0;
        inline for (@typeInfo(fsm.State).@"struct".field_names) |fname| {
            if (@field(a, fname) != @field(b, fname)) n += 1;
        }
        return n;
    }

    fn record(r: *ConfReport, tag: []const u8, e: fsm.Event, before: fsm.State, real: fsm.State, got_fx: ConfFx, succs: []const fsm.Succ, path: []const fsm.Event) !void {
        r.mismatches += 1;
        // closest successor
        var best: usize = 0;
        var best_n: usize = std.math.maxInt(usize);
        for (succs, 0..) |sc, i| {
            const n = fieldCount(sc.s, real) + @as(usize, if (sc.fx != got_fx) 1 else 0);
            if (n < best_n) {
                best_n = n;
                best = i;
            }
        }
        var dbuf: [512]u8 = undefined;
        var dw: std.Io.Writer = .fixed(&dbuf);
        diffNames(succs[best].s, real, &dw);
        // class key: layout event @overlay/base : diff fields (names only)
        var kbuf: [512]u8 = undefined;
        var kw: std.Io.Writer = .fixed(&kbuf);
        kw.print("{s} {s}{s}{s}: ", .{ @tagName(before.layout), @tagName(e), if (r.key_tag.len > 0) " " else "", r.key_tag }) catch {};
        inline for (@typeInfo(fsm.State).@"struct".field_names) |fname| {
            if (@field(succs[best].s, fname) != @field(real, fname)) kw.print("{s} ", .{fname}) catch {};
        }
        if (succs[best].fx != got_fx) kw.print("fx({s}!={s})", .{ @tagName(got_fx), @tagName(succs[best].fx) }) catch {};
        const key = std.mem.trimEnd(u8, kbuf[0..kw.end], " ");
        if (r.map.getPtr(key)) |ent| {
            ent.count += 1;
            return;
        }
        var ebuf: std.ArrayList(u8) = .empty;
        defer ebuf.deinit(r.gpa);
        try ebuf.print(r.gpa, "[{s}] path:", .{tag});
        for (path) |pe| try ebuf.print(r.gpa, " {s}", .{@tagName(pe)});
        var bbuf: [512]u8 = undefined;
        var bw: std.Io.Writer = .fixed(&bbuf);
        diffNames(fsm.initial(before.layout), before, &bw);
        try ebuf.print(r.gpa, "\n      from: {s}\n      model>real: {s}fx(real={s} model={s})", .{ bw.buffered(), dw.buffered(), @tagName(got_fx), @tagName(succs[best].fx) });
        var rbuf: [512]u8 = undefined;
        var rw: std.Io.Writer = .fixed(&rbuf);
        diffNames(before, real, &rw);
        try ebuf.print(r.gpa, "\n      real did: {s}fx={s}", .{ rw.buffered(), @tagName(got_fx) });
        for (succs) |sc| {
            var sbuf: [512]u8 = undefined;
            var sw: std.Io.Writer = .fixed(&sbuf);
            diffNames(before, sc.s, &sw);
            try ebuf.print(r.gpa, "\n      model opt: {s}fx={s}{s}", .{ sw.buffered(), @tagName(sc.fx), if (sc.ignored) " (ignored)" else "" });
        }
        const owned_key = try r.gpa.dupe(u8, key);
        errdefer r.gpa.free(owned_key);
        const ex = try ebuf.toOwnedSlice(r.gpa);
        try r.map.put(r.gpa, owned_key, .{ .count = 1, .example = ex });
    }

    fn finish(r: *ConfReport, name: []const u8) !void {
        const Ctx = struct {
            vals: []const Entry,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                return ctx.vals[a].count > ctx.vals[b].count;
            }
        };
        r.map.sort(Ctx{ .vals = r.map.values() });
        var fresh: usize = 0;
        var known: usize = 0;
        var known_n: u64 = 0;
        for (r.map.keys(), r.map.values()) |k, v| {
            if (confIsKnown(k)) {
                known += 1;
                known_n += v.count;
                if (conf_verbose) std.debug.print("  known {d:>6}  {s}\n    e.g. {s}\n", .{ v.count, k, v.example });
                continue;
            }
            fresh += 1;
            std.debug.print("  NEW   {d:>6}  {s}\n    e.g. {s}\n", .{ v.count, k, v.example });
        }
        std.debug.print("[conformance:{s}] steps={d} skipped(env)={d} ignored-ok={d} mismatches={d} classes={d} (known={d}/{d} mismatches, new={d})\n", .{ name, r.steps, r.skipped, r.ignored_ok, r.mismatches, r.map.count(), known, known_n, fresh });
        try std.testing.expectEqual(@as(usize, 0), fresh);
    }
};

/// Divergences between model and real code that are already reported (see conformance_known.txt);
/// delete a line when the model or the code is fixed. Anything else fails the test.
const conf_known = @embedFile("conformance_known.txt");
const conf_verbose = false;

fn confIsKnown(key: []const u8) bool {
    var it = std.mem.splitScalar(u8, conf_known, '\n');
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \r\t");
        if (l.len > 0 and l[0] != '#' and std.mem.eql(u8, l, key)) return true;
    }
    return false;
}

fn ctxKey(s: fsm.State) u32 {
    var k: u32 = @backingInt(s.layout);
    k = k << 4 | @backingInt(s.overlay);
    k = k << 2 | @backingInt(s.iqueue);
    k = k << 6 | @backingInt(s.base);
    k = k << 2 | @backingInt(s.phase);
    k = k << 3 | @backingInt(s.composer);
    k = k << 2 | @backingInt(s.qf);
    k = k << 1 | @intFromBool(s.child);
    return k;
}

const StepOutcome = enum { ok, skipped, mismatch };

fn isEnvEvent(e: fsm.Event) bool {
    return switch (fsm.kindOf(e)) {
        .sse, .rpc => true,
        else => false,
    };
}

fn maskedEqual(a: fsm.State, b: fsm.State, mask_armed: bool) bool {
    var x = a;
    var y = b;
    if (mask_armed) {
        x.cc_armed = false;
        y.cc_armed = false;
        x.esc_armed = false;
        y.esc_armed = false;
        x.unk = false;
        y.unk = false;
    }
    return fsm.keyOf(x) == fsm.keyOf(y);
}

/// Applies `e` to the real state and checks the projection against the model's successor set.
fn confStep(c: *Conf, rep: *ConfReport, tag: []const u8, cur: *fsm.State, e: fsm.Event, path: []const fsm.Event) !StepOutcome {
    const out = fsm.step(cur.*, e);
    const succs = out.slice();
    if (cur.quit) return .skipped;
    if (isEnvEvent(e) or fsm.kindOf(e) == .composite) {
        var any = false;
        for (succs) |sc| if (!sc.ignored) {
            any = true;
        };
        if (!any) {
            rep.skipped += 1;
            return .skipped;
        }
    }
    const got_fx = c.run(e) catch |err| {
        std.debug.print("REAL ERROR {s} in {s}: {s}\n", .{ @errorName(err), @tagName(e), tag });
        return err;
    };
    const real = c.project();
    rep.steps += 1;
    for (succs) |sc| {
        if (maskedEqual(sc.s, real, sc.ignored) and sc.fx == got_fx) {
            if (sc.ignored) rep.ignored_ok += 1;
            cur.* = real;
            return .ok;
        }
    }
    try rep.record(tag, e, cur.*, real, got_fx, succs, path);
    cur.* = real;
    return .mismatch;
}

/// Fresh real state for `root`, then `events`; null only when the fixture itself differs from `root`.
fn confReplay(c: *Conf, rep: *ConfReport, tag: []const u8, root: fsm.State, events: []const fsm.Event) !?fsm.State {
    try c.reset(root);
    var cur = root;
    const p0 = c.project();
    if (fsm.keyOf(p0) != fsm.keyOf(root)) {
        rep.steps += 1;
        var dbuf: [512]u8 = undefined;
        var dw: std.Io.Writer = .fixed(&dbuf);
        ConfReport.diffNames(root, p0, &dw);
        var kbuf: [128]u8 = undefined;
        const key = std.mem.trimEnd(u8, std.fmt.bufPrint(&kbuf, "ROOT {s} {s}/{s}/{s}/{s}", .{ @tagName(root.layout), @tagName(root.base), @tagName(root.phase), @tagName(root.prov), dw.buffered() }) catch "ROOT", " ");
        rep.mismatches += 1;
        if (rep.map.getPtr(key)) |ent| {
            ent.count += 1;
        } else {
            const ex = try rep.gpa.print("root fixture differs from model root: {s}", .{dw.buffered()});
            try rep.map.put(rep.gpa, try rep.gpa.dupe(u8, key), .{ .count = 1, .example = ex });
        }
        return null;
    }
    // After a mismatch the model continues from the projected real state, so later steps stay checked.
    for (events, 0..) |e, i| _ = try confStep(c, rep, tag, &cur, e, events[0 .. i + 1]);
    return cur;
}

// Same cone-of-influence slices and roots as fsm.zig's own model-checker tests.
const conf_slices = fsm.test_slices;

fn confRoots() [8]fsm.State {
    var idle_c = fsm.initial(.classic);
    idle_c.phase = .idle;
    idle_c.hist = true;
    var idle_f = fsm.initial(.focus);
    idle_f.phase = .idle;
    idle_f.hist = true;
    var run_c = idle_c;
    run_c.phase = .running;
    var run_f = idle_f;
    run_f.phase = .running;
    return .{
        fsm.initial(.classic),  fsm.initial(.focus),
        fsm.firstRun(.classic), fsm.firstRun(.focus),
        idle_c,                 idle_f,
        run_c,                  run_f,
    };
}

fn confRootOf(g: *const fsm.Graph, i: u32) fsm.State {
    var cur = i;
    while (g.parent.items[cur] != std.math.maxInt(u32)) cur = g.parent.items[cur];
    return g.states.items[cur];
}

const ConfGraphs = struct {
    g: [conf_slices.len]fsm.Graph,

    fn init(gpa: std.mem.Allocator) !ConfGraphs {
        const roots = confRoots();
        var out: ConfGraphs = undefined;
        var n: usize = 0;
        errdefer for (out.g[0..n]) |*x| x.deinit();
        for (conf_slices, 0..) |sl, i| {
            out.g[i] = try fsm.explore(gpa, &roots, sl, 2_000_000);
            n += 1;
        }
        return out;
    }
    fn deinit(self: *ConfGraphs) void {
        for (&self.g) |*x| x.deinit();
    }
};

fn confCheckRep(rep: *ConfReport, name: []const u8) !void {
    try rep.finish(name);
}

fn confRunStateCoverage(gpa: std.mem.Allocator, graphs: *const ConfGraphs) !void {
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    var path: std.ArrayList(fsm.Event) = .empty;
    defer path.deinit(gpa);
    var visited: usize = 0;
    var total: usize = 0;
    for (&graphs.g) |*g| total += g.states.items.len;
    const extra_every: usize = @max(1, total / 4000);
    for (&graphs.g) |*g| {
        for (g.states.items, 0..) |s, i| {
            const fresh = (try seen.fetchPut(gpa, ctxKey(s), {})) == null;
            if (!fresh and i % extra_every != 0) continue;
            try g.pathTo(@intCast(i), &path, gpa);
            visited += 1;
            _ = try confReplay(&c, &rep, "state", confRootOf(g, @intCast(i)), path.items);
        }
    }
    std.debug.print("\n[conformance:state] total states={d} replayed={d} distinct contexts={d}\n", .{ total, visited, seen.count() });
    try confCheckRep(&rep, "state");
}

fn confRunTransCoverage(gpa: std.mem.Allocator, graphs: *const ConfGraphs) !void {
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    var path: std.ArrayList(fsm.Event) = .empty;
    defer path.deinit(gpa);
    var ev_path: std.ArrayList(fsm.Event) = .empty;
    defer ev_path.deinit(gpa);
    var contexts: usize = 0;
    for (&graphs.g) |*g| {
        for (g.states.items, 0..) |s, i| {
            if (s.quit) continue;
            if ((try seen.fetchPut(gpa, ctxKey(s), {})) != null) continue;
            contexts += 1;
            try g.pathTo(@intCast(i), &path, gpa);
            const root = confRootOf(g, @intCast(i));
            var verified_prefix = false;
            var dirty = true;
            var cur: fsm.State = s;
            var root_ok = true;
            // Pass 1: explicitly ignored no-op events share a verified prefix replay unless
            // any projected field, armed flag, resize, or quit bit changes.
            for (std.enums.values(fsm.Event)) |e| {
                const out = fsm.step(s, e);
                const succs = out.slice();
                if (!(succs.len == 1 and succs[0].ignored and succs[0].fx == .none)) continue;
                if (verified_prefix and (isEnvEvent(e) or fsm.kindOf(e) == .composite)) {
                    rep.skipped += 1;
                    continue;
                }
                if (dirty) {
                    cur = (try confReplay(&c, &rep, "trans-prefix", root, path.items)) orelse {
                        root_ok = false;
                        break;
                    };
                    verified_prefix = true;
                    dirty = false;
                }
                ev_path.clearRetainingCapacity();
                try ev_path.appendSlice(gpa, path.items);
                try ev_path.append(gpa, e);
                const outcome = try confStep(&c, &rep, "trans", &cur, e, ev_path.items);
                dirty = outcome != .ok or fsm.keyOf(c.project()) != fsm.keyOf(s) or
                    c.h.state.should_quit or c.h.state.pending_resize != null;
            }
            if (!root_ok) continue;
            // Pass 2: every active/mutating transition runs on a fresh isolated replay.
            for (std.enums.values(fsm.Event)) |e| {
                const out = fsm.step(s, e);
                const succs = out.slice();
                if (succs.len == 1 and succs[0].ignored and succs[0].fx == .none) continue;
                cur = (try confReplay(&c, &rep, "trans-prefix", root, path.items)) orelse break;
                ev_path.clearRetainingCapacity();
                try ev_path.appendSlice(gpa, path.items);
                try ev_path.append(gpa, e);
                _ = try confStep(&c, &rep, "trans", &cur, e, ev_path.items);
            }
        }
    }
    std.debug.print("\n[conformance:trans] contexts={d}\n", .{contexts});
    try confCheckRep(&rep, "trans");
}

test "conformance: state and transition coverage - sampled states and every event per context" {
    const gpa = std.testing.allocator;
    var graphs = try ConfGraphs.init(gpa);
    defer graphs.deinit();
    try confRunStateCoverage(gpa, &graphs);
    try confRunTransCoverage(gpa, &graphs);
}

test "conformance: seeded random walks" {
    const gpa = std.testing.allocator;
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();
    const roots = confRoots();
    const events = std.enums.values(fsm.Event);
    var walk: u64 = 0;
    while (walk < 300) : (walk += 1) {
        var prng = std.Random.DefaultPrng.init(0x5eed0000 + walk);
        const rnd = prng.random();
        const root = roots[rnd.uintLessThan(usize, roots.len)];
        try c.reset(root);
        var cur = root;
        var path: std.ArrayList(fsm.Event) = .empty;
        defer path.deinit(gpa);
        var step: usize = 0;
        while (step < 60) : (step += 1) {
            // prefer events the model considers meaningful in the current state
            var e = events[rnd.uintLessThan(usize, events.len)];
            var tries: usize = 0;
            while (tries < 8) : (tries += 1) {
                var meaningful = false;
                for (fsm.step(cur, e).slice()) |sc| if (!sc.ignored) {
                    meaningful = true;
                };
                if (meaningful) break;
                e = events[rnd.uintLessThan(usize, events.len)];
            }
            try path.append(gpa, e);
            _ = try confStep(&c, &rep, "walk", &cur, e, path.items);
        }
    }
    try confCheckRep(&rep, "walk");
}

test "a failed turn preserves FIFO order in the paused queue" {
    const gpa = std.testing.allocator;
    var h = try TestRenderHarness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.is_running = true;
    try h.state.queue.enqueue(gpa, "first follow-up", null);
    try h.state.queue.enqueue(gpa, "second follow-up", null);
    try rpc.handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"HttpBodyReadFailed\"}}");
    try std.testing.expect(!h.state.is_running);
    try std.testing.expect(h.state.queue_auto_paused);
    try std.testing.expectEqual(@as(usize, 2), h.state.queue.items.items.len);
    try std.testing.expectEqualStrings("first follow-up", h.state.queue.items.items[0].text);
    try std.testing.expectEqualStrings("second follow-up", h.state.queue.items.items[1].text);
    try std.testing.expectEqualStrings("", h.state.composer.items);
}

test "paused follow-ups survive closing a focus settings panel opened from a partial palette query" {
    const gpa = std.testing.allocator;
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();

    // 1. Failed turn (`sse_done_err`) while settings panel opened from `/` (`command_origin` parked) is active.
    var root = fsm.initial(.focus);
    root.phase = .running;
    root.hist = true;
    try c.reset(root);
    var cur = root;
    // Queue a follow-up ("9"), then type "/" -> Enter on welcome/0-turn or "/conf" -> Enter? Use `/s` -> Enter (partial query parks command_origin!).
    const seq_fail = [_]fsm.Event{ .ch_x, .enter, .ch_slash, .ch_s, .enter, .sse_done_err, .esc };
    for (seq_fail, 0..) |e, i| {
        try std.testing.expectEqual(StepOutcome.ok, try confStep(&c, &rep, "origin-fail", &cur, e, seq_fail[0 .. i + 1]));
    }
    try std.testing.expectEqual(fsm.Base.main, c.project().base);
    try std.testing.expectEqualStrings("9", c.st().queue.items.items[0].text);
    try std.testing.expectEqualStrings("/s", c.st().composer.items);

    // 2. Ctrl+C interrupt while settings panel opened from `/s` is active.
    try c.reset(root);
    cur = root;
    const seq_int = [_]fsm.Event{ .ch_x, .enter, .ch_slash, .ch_s, .enter, .ctrl_c, .esc };
    for (seq_int, 0..) |e, i| {
        try std.testing.expectEqual(StepOutcome.ok, try confStep(&c, &rep, "origin-ctrlc", &cur, e, seq_int[0 .. i + 1]));
    }
    try std.testing.expectEqual(fsm.Base.main, c.project().base);
    try std.testing.expectEqualStrings("9", c.st().queue.items.items[0].text);
    try std.testing.expectEqualStrings("/s", c.st().composer.items);
    try rep.finish("origin-preserve");
}

test "conformance: slash menu - every highlighted item on Enter" {
    const gpa = std.testing.allocator;
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();
    const base = [_]fsm.State{ fsm.initial(.classic), fsm.initial(.focus), confRoots()[4], confRoots()[5], confRoots()[6], confRoots()[7] };
    for (base) |root| {
        var k: usize = 0;
        while (true) : (k += 1) {
            try c.reset(root);
            var cur = root;
            _ = try confStep(&c, &rep, "menu", &cur, .ch_slash, &.{.ch_slash});
            const s = c.st();
            const menu = state_mod.CommandMenu.collect(s);
            if (k >= menu.len) break;
            s.slash_popup_vp.total_items = menu.len;
            s.slash_popup_vp.selected = k;
            cur = c.project();
            rep.key_tag = menu.items[k].name;
            _ = try confStep(&c, &rep, "menu", &cur, .enter, &.{ .ch_slash, .enter });
            rep.key_tag = "";
        }
    }
    try rep.finish("menu");
}

test "conformance TDD: /diff palette item clears composer, paste respects diff review/preview, multiline slash closes popup" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    // 1. Focus palette `/diff` opens diff review AND clears `/diff` from the composer draft.
    h.state.focus_layout = true;
    try rpc.handleRpcEvent(gpa, &h.state, &h.client, "{\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"name\":\"edit\",\"call_id\":\"d1\",\"args_summary\":\"a.txt\",\"is_error\":false,\"content\":\"ok\",\"display\":{\"kind\":\"diff\",\"path\":\"a.txt\",\"added\":1,\"removed\":0}}}");
    for ("/diff") |ch| {
        var b = [1]u8{ch};
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch, .text = b[0..1] });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.review_line != null);
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);

    // 2. Bracketed paste while diff review (or image preview) is active must NOT mutate the hidden composer.
    try state_mod.insertPastedText(gpa, &h.state, "should not leak into composer");
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);
    h.state.review_line = null;
    h.state.preview = .{ .pixels = undefined, .size = 64 };
    try state_mod.insertPastedText(gpa, &h.state, "also blocked");
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);
    h.state.preview = null;

    // 3. Multi-line draft starting with `/` closes the slash popup in classic layout too.
    h.state.focus_layout = false;
    try h.state.composer.appendSlice(gpa, "/compact\nfollow-up line");
    h.state.cursor = h.state.composer.items.len;
    try std.testing.expect(!state_mod.isSlashPopupOpen(&h.state));
}

test "subagent FIFO multi-session approval & question queue ordering, badges, attribution RPC, and approval_resolved" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    // Concurrent: child-a approval (id=1, gen=2), root approval (id=1, gen=1), child-b question (id=q1, gen=4), child-c approval (id=9, gen=5)
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":1,\"tool_name\":\"bash\",\"args_summary\":\"rm -rf tmp\",\"session_id\":\"child-a\",\"parent_session_id\":\"root-1\",\"role\":\"researcher\",\"generation\":2}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":1,\"tool_name\":\"edit\",\"args_summary\":\"src/main.zig\",\"session_id\":\"root-1\",\"role\":\"root\",\"branch_generation\":1}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q1\",\"question\":\"Deploy canary?\",\"options\":[\"yes\",\"no\"],\"session_id\":\"child-b\",\"role\":\"reviewer\",\"branch_generation\":4}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":9,\"tool_name\":\"write\",\"args_summary\":\"out.txt\",\"session_id\":\"child-c\",\"role\":\"tester\",\"branch_generation\":5}}");

    // Front is child-a; 3 more sit in interaction_queue (none overwrote child-a despite colliding approval_id=1)
    try std.testing.expect(h.state.pending_approval != null);
    try std.testing.expectEqual(@as(usize, 3), h.state.interaction_queue.items.len);
    try std.testing.expectEqualStrings("child-a", h.state.pending_approval.?.sessionId());

    // External approval_resolved targeting child-c removes ONLY child-c from queue, leaving child-a & root intact
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_resolved\",\"approval_id\":9,\"session_id\":\"child-c\",\"branch_generation\":5}}");
    try std.testing.expectEqual(@as(usize, 2), h.state.interaction_queue.items.len);
    try std.testing.expectEqualStrings("child-a", h.state.pending_approval.?.sessionId());

    // Render child-a approval -> shows Agent: [researcher] child-a and [1/3 queued]
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[researcher] child-a")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "1/3")) != null);

    // Resolve child-a with 'y' -> verify outbound JSON includes session_id + branch_generation
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
    var rbuf: [4096]u8 = undefined;
    const sent1 = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent1, "\"approval/resolve\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent1, "\"session_id\":\"child-a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent1, "\"branch_generation\":2") != null);
    const ack1 = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_resolved\":true}}}}", .{h.state.req_approval_resolve.?});
    defer gpa.free(ack1);
    try handleRpcEvent(gpa, &h.state, &h.client, ack1);

    // Promoted next is root-1 (colliding approval_id=1) with seq barrier reset cleanly
    try std.testing.expect(h.state.pending_approval != null);
    try std.testing.expectEqualStrings("root-1", h.state.pending_approval.?.sessionId());
    try std.testing.expectEqual(@as(?u64, null), h.state.presented_approval_id);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[root] root-1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "1/2")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'n', .text = "n" });
    const sent2 = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent2, "\"session_id\":\"root-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent2, "\"branch_generation\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent2, "\"deny\"") != null);
    const ack2 = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_resolved\":true}}}}", .{h.state.req_approval_resolve.?});
    defer gpa.free(ack2);
    try handleRpcEvent(gpa, &h.state, &h.client, ack2);

    // Promoted next is child-b question_required
    try std.testing.expect(h.state.pending_approval == null);
    try std.testing.expect(h.state.pending_question != null);
    try std.testing.expectEqualStrings("child-b", h.state.pending_question.?.sessionId());
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[reviewer] child-b")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    const sent3 = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent3, "\"question/respond\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent3, "\"session_id\":\"child-b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent3, "\"branch_generation\":4") != null);
    const ack3 = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_resolved\":true}}}}", .{h.state.req_question_respond.?});
    defer gpa.free(ack3);
    try handleRpcEvent(gpa, &h.state, &h.client, ack3);
    try std.testing.expect(h.state.pending_question == null);
    try std.testing.expectEqual(@as(usize, 0), h.state.interaction_queue.items.len);
}

test "subagent lifecycle cards in main timeline render role, steps, status, summary and collapse/expand cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 28);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "Run research subagent");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_started\",\"child_session_id\":\"sub-res-1\",\"parent_session_id\":\"root-0\",\"role\":\"researcher\",\"objective\":\"Inspect allocator invariants\",\"status\":\"spawned\"}}");
    // Child events do NOT pollute root running flag or root transcript
    try std.testing.expect(!h.state.is_running);
    try std.testing.expectEqual(@as(usize, 1), h.state.subagents.items.len);

    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-res-1\",\"status\":\"running\",\"steps\":4,\"elapsed_ms\":1800}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-res-1\",\"text\":\"child-only secret line\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "researcher")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Inspect allocator invariants")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "child-only secret line")) == null);

    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-res-1\",\"status\":\"completed\",\"steps\":6,\"elapsed_ms\":4200,\"summary\":\"Found 2 zero-copy paths\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-rec-2\",\"role\":\"migrator\",\"objective\":\"Reconcile lockfile\",\"status\":\"needs_reconciliation\",\"summary\":\"Manual check needed\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Found 2 zero-copy paths")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "needs_reconciliation")) == null); // shortLabel is "reconcile"
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "reconcile")) != null);

    // Expand sub-res-1 card via fold override -> reveals detail rows (session id, steps, objective, summary)
    const fk = layout.subagentFoldKey("sub-res-1");
    try h.state.toggleFoldOverride(gpa, fk, true);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "session sub-res-1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Found 2 zero-copy paths")) != null);

    // Re-collapse -> hides detail rows while keeping header card summary
    try h.state.toggleFoldOverride(gpa, fk, false);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "session sub-res-1")) == null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Found 2 zero-copy paths")) != null);
}

test "/agents slash command, read-only child transcript view, targeted cancel, and Esc return without session/resume" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 28);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    try h.state.md.appendUserMessage(gpa, "root prompt stays intact");
    h.state.setRootSessionId("root-sess");

    // /agents command resolves and opens Agents modal + triggers session/children
    const parsed_agents = resolveSlashCommand("/agents").?;
    try std.testing.expectEqual(SlashCommandId.agents, parsed_agents.spec.id);
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, parsed_agents);
    try std.testing.expect(h.state.agents_modal_open);
    const children_req_id = h.state.req_session_children.?;

    var rbuf: [4096]u8 = undefined;
    const req_children_json = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, req_children_json, "\"session/children\"") != null);

    // Hydrate session/children response
    const children_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"children\":[{{\"session_id\":\"child-9\",\"parent_session_id\":\"root-sess\",\"role\":\"planner\",\"objective\":\"Draft rollout\",\"status\":\"running\",\"steps\":2}}]}}}}",
        .{children_req_id},
    );
    defer gpa.free(children_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, children_resp);
    try std.testing.expect(h.state.req_session_children == null);
    try std.testing.expectEqual(@as(usize, 1), h.state.subagents.items.len);

    // Render modal -> shows root and child-9; press Down -> Enter inspects child-9 read-only
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Agents")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "child-9")) != null);

    h.state.agents_vp.selected = 1;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(!h.state.agents_modal_open);
    try std.testing.expect(h.state.child_view.active);
    const msg_req_id = h.state.child_view.req_id.?;

    // Verify session/messages sent WITH child session_id, and NEVER session/resume!
    const sent_inspect = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent_inspect, "\"session/messages\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent_inspect, "\"session_id\":\"child-9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent_inspect, "session/resume") == null);

    // Hydrate child transcript via session/messages response
    const msgs_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"messages\":[{{\"role\":\"user\",\"content\":\"Analyze child-9 target\"}},{{\"role\":\"assistant\",\"content\":\"Child rollout plan ready\"}}]}}}}",
        .{msg_req_id},
    );
    defer gpa.free(msgs_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, msgs_resp);
    try std.testing.expect(!h.state.child_view.loading);
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"child-9\",\"text\":\"\\nlive child stream\"}}");
    try h.render();

    // Screen displays read-only banner + header + child transcript + live child text_delta (and NOT root prompt)
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "READ-ONLY")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Child rollout plan ready")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "live child stream")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "root prompt stays intact")) == null);

    // Pressing 'x' inside read-only view interrupts the targeted child via turn/interrupt + session_id
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'x', .text = "x" });
    const sent_cancel = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent_cancel, "\"turn/interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent_cancel, "\"session_id\":\"child-9\"") != null);

    // Pressing Esc returns cleanly to root view without sending session/resume or mutating root md
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.child_view.active);
    const sent_after_esc = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, sent_after_esc, "session/resume") == null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "root prompt stays intact")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Child rollout plan ready")) == null);
}

test "subagent backward compatibility with missing, null, and unknown JSON fields" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    // Legacy root approval without session_id / generation / role + extra unknown keys
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":55,\"tool_name\":\"bash\",\"args_summary\":\"echo ok\",\"future_field\":123}}");
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expect(!state.pending_approval.?.has_session_id);
    try std.testing.expect(!state.pending_approval.?.has_branch_generation);

    // Null optional fields on subagent event and done event
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_started\",\"child_session_id\":\"sub-legacy\",\"summary\":null,\"elapsed_ms\":null,\"steps\":null,\"unknown_nested\":{\"a\":1}}}");
    try std.testing.expectEqual(@as(usize, 1), state.subagents.items.len);
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"session_id\":null,\"ok\":true}}");
    try std.testing.expect(!state.is_running);
}

test "subagent fixes: child turn_stats isolation, child_view Up navigation over root queue, and short-terminal /agents viewport scrolling" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Child turn_stats does NOT overwrite root telemetry or flush root state.md
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 28);
        defer h.deinit();
        h.state.prompt_tokens = 500;
        h.state.session_total_prompt_tokens = 500;
        try h.state.upsertSubagent(gpa, .{
            .session_id = "sub-stat-1",
            .role = "coder",
            .objective = "Edit module",
            .status = .running,
        });
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"session_id\":\"sub-stat-1\",\"prompt_tokens\":9000,\"completion_tokens\":300,\"elapsed_ms\":1200}}");
        try std.testing.expectEqual(@as(u64, 500), h.state.prompt_tokens);
        try std.testing.expectEqual(@as(u64, 500), h.state.session_total_prompt_tokens);
        try std.testing.expectEqual(@as(u64, 9300), h.state.findSubagent("sub-stat-1").?.tokens);

        // Child todo_updated must NOT overwrite root chrome.todos
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"todo_updated\",\"items\":[{\"text\":\"Root plan step\",\"status\":\"in_progress\"}]}}");
        try std.testing.expectEqual(@as(usize, 1), h.state.chrome.todos.items.len);
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"todo_updated\",\"session_id\":\"sub-stat-1\",\"items\":[{\"text\":\"Child overwrite\",\"status\":\"done\"}]}}");
        try std.testing.expectEqual(@as(usize, 1), h.state.chrome.todos.items.len);
        try std.testing.expectEqualStrings("Root plan step", h.state.chrome.todos.items[0].text);
    }

    // 2. Child-view Up with empty composer and non-empty root queue scrolls child without focusing root queue or sending turn/inject
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 24);
        defer h.deinit();
        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        h.state.is_running = true;
        try h.state.queue.enqueue(gpa, "queued root msg", null);
        try h.state.upsertSubagent(gpa, .{ .session_id = "child-q", .role = "researcher", .status = .running });
        h.state.enterChildView(gpa, h.state.subagents.items[0]);
        for (0..25) |_| {
            try h.state.child_view.md.feedText(gpa, "child line\n");
        }
        try h.state.child_view.md.flushPending(gpa);
        try h.render();

        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
        try std.testing.expect(!h.state.queue.focused);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 's', .text = "s" });
        var rbuf: [1024]u8 = undefined;
        try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));
    }

    // 3. Short terminal (avail_h == 8) sizes /agents viewport to actual panel body (2 visible rows) so item index 3 scrolls into view
    {
        var h = try TestRenderHarness.init(gpa, io, 80, 9);
        defer h.deinit();
        for ([_][]const u8{ "sub-v1", "sub-v2", "sub-v3" }) |sid| {
            try h.state.upsertSubagent(gpa, .{ .session_id = sid, .role = "worker", .status = .running });
        }
        h.state.agents_modal_open = true;
        h.state.agents_vp = .{ .total_items = 4, .selected = 3 };
        try h.render();
        try std.testing.expect(h.state.agents_vp.scroll_offset >= 2);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "sub-v3")) != null);
    }

    // 4. Child attempt_discarded rolls back inspected child_view.md cleanly without mutating root md or unrelated children
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 24);
        defer h.deinit();
        try h.state.md.appendUserMessage(gpa, "root kept");
        try h.state.md.feedText(gpa, "root draft\n");
        try h.state.upsertSubagent(gpa, .{ .session_id = "sub-retry-1", .role = "coder", .status = .running });
        try h.state.upsertSubagent(gpa, .{ .session_id = "sub-retry-2", .role = "tester", .status = .running });
        h.state.enterChildView(gpa, h.state.subagents.items[0]);

        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"reasoning_delta\",\"session_id\":\"sub-retry-1\",\"reasoning\":\"child stale thought\\n\"}}");
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-retry-1\",\"text\":\"child stale partial\\n\"}}");
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"attempt_discarded\",\"session_id\":\"sub-retry-1\",\"attempt_id\":1,\"reason\":\"retryable_http\"}}");
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-retry-1\",\"text\":\"child clean retry\\n\"}}");
        // Unrelated sibling attempt_discarded must not clear active inspected child output
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"attempt_discarded\",\"session_id\":\"sub-retry-2\",\"attempt_id\":1,\"reason\":\"retryable_http\"}}");
        try h.render();

        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "child stale partial"));
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "child stale thought"));
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "child clean retry")) != null);

        // Exiting child view shows root transcript intact
        h.state.exitChildView(gpa);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "root draft")) != null);
    }

    // 5. Child snapshot preserves mid-load deltas and reconciles full committed transcript on completion
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 24);
        defer h.deinit();
        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try h.state.upsertSubagent(gpa, .{ .session_id = "sub-live-1", .role = "coder", .status = .running });
        h.state.enterChildView(gpa, h.state.subagents.items[0]);
        try rpc.sendChildMessagesRpc(gpa, &h.client, &h.state, "sub-live-1");
        const init_req_id = h.state.child_view.req_id.?;
        var rbuf: [2048]u8 = undefined;
        _ = drainTestSocket(fds[0], &rbuf);

        // Delta arrives while initial session/messages RPC is still in flight
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-live-1\",\"text\":\"middle-chunk \"}}");

        // Snapshot arrives containing only prior committed user prompt
        const init_resp = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"sub-live-1\",\"messages\":[{{\"role\":\"user\",\"content\":\"child prompt\"}}]}}}}",
            .{init_req_id},
        );
        defer gpa.free(init_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, init_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-live-1\",\"text\":\"suffix-chunk\\n\"}}");
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "child prompt")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "middle-chunk suffix-chunk")) != null);
        try std.testing.expect(h.state.child_view.refresh_on_completion);

        // Child done triggers automatic committed-history reconciliation request
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"session_id\":\"sub-live-1\",\"ok\":true}}");
        const rec_req_id = h.state.child_view.req_id.?;
        const rec_sent = drainTestSocket(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, rec_sent, "\"method\":\"session/messages\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, rec_sent, "\"sub-live-1\"") != null);

        // Reconciled response restores prefix streamed before child_view opened without duplicating anything
        const rec_resp = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"sub-live-1\",\"messages\":[{{\"role\":\"user\",\"content\":\"child prompt\"}},{{\"role\":\"assistant\",\"content\":\"prefix-before-open middle-chunk suffix-chunk\"}}]}}}}",
            .{rec_req_id},
        );
        defer gpa.free(rec_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, rec_resp);
        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "prefix-before-open middle-chunk suffix-chunk")) != null);
        try std.testing.expect(!h.state.child_view.refresh_on_completion);
    }

    // 6. Queued follow-up preserves active status across turn-1 subagent_completed/done so targeted x cancel works
    {
        var h = try TestRenderHarness.init(gpa, io, 100, 24);
        defer h.deinit();
        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_started\",\"child_session_id\":\"sub-fu-1\",\"role\":\"coder\",\"status\":\"running\"}}");
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-fu-1\",\"status\":\"running\"}}");
        h.state.enterChildView(gpa, h.state.subagents.items[0]);

        // Turn 1 ends while follow-up turn 2 is queued -> aggregate status stays .running even across child done!
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fu-1\",\"status\":\"running\",\"summary\":\"turn 1 done\"}}");
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"session_id\":\"sub-fu-1\",\"ok\":true}}");
        try std.testing.expectEqual(state_mod.SubagentStatus.running, h.state.findSubagent("sub-fu-1").?.status);
        try std.testing.expectEqual(state_mod.SubagentStatus.running, h.state.child_view.status);

        // Drain session/children RPC, then verify pressing 'x' still dispatches turn/interrupt for sub-fu-1
        var rbuf: [2048]u8 = undefined;
        _ = drainTestSocket(fds[0], &rbuf);
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'x', .text = "x" });
        const int_sent = drainTestSocket(fds[0], &rbuf);
        try std.testing.expect(std.mem.indexOf(u8, int_sent, "\"method\":\"turn/interrupt\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, int_sent, "\"sub-fu-1\"") != null);

        // Reactivation on live delta + final completion
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fu-1\",\"status\":\"completed\"}}");
        try std.testing.expectEqual(state_mod.SubagentStatus.completed, h.state.child_view.status);
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"session_id\":\"sub-fu-1\",\"text\":\"follow-up live\\n\"}}");
        try std.testing.expectEqual(state_mod.SubagentStatus.running, h.state.findSubagent("sub-fu-1").?.status);
        try std.testing.expectEqual(state_mod.SubagentStatus.running, h.state.child_view.status);
        try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"session_id\":\"sub-fu-1\",\"ok\":true}}");
        try std.testing.expectEqual(state_mod.SubagentStatus.completed, h.state.findSubagent("sub-fu-1").?.status);
        try std.testing.expectEqual(state_mod.SubagentStatus.completed, h.state.child_view.status);
    }
}

test "formatTranscriptErrorAlloc keeps raw code adjacent to [error] at 40 cols and appends friendly sentence" {
    const gpa = std.testing.allocator;
    const en_plain = try rpc.formatTranscriptErrorAlloc(gpa, .en, null, "ConnectionRefused", null);
    defer gpa.free(en_plain);
    try std.testing.expectEqualStrings("\n[error] ConnectionRefused\n", en_plain);

    const en_friendly = try rpc.formatTranscriptErrorAlloc(
        gpa,
        .en,
        null,
        "ConnectionRefused",
        "Cannot reach the model server. Check that it is running and the base URL in /provider.",
    );
    defer gpa.free(en_friendly);
    try std.testing.expect(std.mem.indexOf(u8, en_friendly, "[error] ConnectionRefused — Cannot reach") != null);

    const zh_friendly = try rpc.formatTranscriptErrorAlloc(
        gpa,
        .zh,
        null,
        "ConnectionRefused",
        "无法连接模型服务，请确认服务已启动，并在 /provider 检查服务地址。",
    );
    defer gpa.free(zh_friendly);
    try std.testing.expect(std.mem.indexOf(u8, zh_friendly, "[错误] ConnectionRefused — 无法连接") != null);

    const send_friendly = try rpc.formatTranscriptErrorAlloc(
        gpa,
        .en,
        "send",
        "Unauthorized",
        "The server rejected the API key. Update it in /provider.",
    );
    defer gpa.free(send_friendly);
    try std.testing.expectEqualStrings("\n[error] send failed (Unauthorized): The server rejected the API key. Update it in /provider.\n", send_friendly);
}

test "conformance TDD: applyDisconnect clears switching_model so /model picker is not frozen after EOF" {
    const gpa = std.testing.allocator;
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();

    var root = fsm.initial(.focus);
    root.phase = .idle;
    root.hist = true;
    try c.reset(root);

    // Trigger inline model switch (`Ctrl+P`, `Left`) which sets `switching_model = true`, then drop backend (`rpc_eof`).
    _ = try c.run(.ctrl_p);
    _ = try c.run(.left);
    try std.testing.expect(c.st().switching_model);
    _ = try c.run(.rpc_eof);
    try std.testing.expect(!c.st().switching_model);
    try std.testing.expectEqual(@as(?u64, null), c.st().req_model_select);

    // Opening `/model` (`Enter` on model row) must remain responsive and allow selecting a model (`Enter` -> config_set).
    _ = try c.run(.enter);
    try std.testing.expectEqual(fsm.Base.pick_models, c.project().base);
    try std.testing.expect(!c.project().mswitch);
    const fx = try c.run(.enter);
    try std.testing.expectEqual(fsm.Fx.config_set, fx);
}

test "FSM conformance covers aa01287 /agents child_view, FIFO interaction queue, and /reconcile two-step confirmation" {
    const gpa = std.testing.allocator;
    var c = try Conf.init(gpa, std.testing.io);
    defer c.deinit();
    var rep: ConfReport = .{ .gpa = gpa };
    defer rep.deinit();

    // 1. Running turn: subagent + FIFO approval -> question promotion + /agents -> child_view -> Esc.
    var run_root = fsm.initial(.focus);
    run_root.phase = .running;
    run_root.hist = true;
    try c.reset(run_root);
    var cur = run_root;
    const seq1 = [_]fsm.Event{
        .sse_subagent,
        .sse_approval,
        .sse_question, // queued behind active approval in FIFO interaction_queue
        .frame,
        .enter,
        .rsp_ok, // promotes queued question into overlay = .q_list
        .enter,
        .rsp_ok,
        .sse_done_ok,
        .cmd_agents,
        .enter, // enters read-only child_view
        .ch_a, // reopens /agents from child_view
        .esc,
        .esc, // exits child_view back to root session
    };
    for (seq1, 0..) |e, i| {
        try std.testing.expectEqual(StepOutcome.ok, try confStep(&c, &rep, "aa01287-1", &cur, e, seq1[0 .. i + 1]));
    }
    try std.testing.expect(!c.st().child_view.active);

    // 2. Idle session with unresolved WAL tool call: /reconcile -> Enter -> frame -> 'y' -> outcome/reconcile.
    var idle_root = fsm.initial(.focus);
    idle_root.phase = .idle;
    idle_root.hist = true;
    try c.reset(idle_root);
    cur = idle_root;
    const seq2 = [_]fsm.Event{
        .sse_unknown_call,
        .cmd_reconcile,
        .enter,
        .ch_y, // ignored before rendered frame presents the confirmation
        .frame,
        .ch_y, // sends outcome/reconcile
    };
    for (seq2, 0..) |e, i| {
        try std.testing.expectEqual(StepOutcome.ok, try confStep(&c, &rep, "aa01287-2", &cur, e, seq2[0 .. i + 1]));
    }
    try rep.finish("aa01287");
}

test "W7 D-7a: Esc sends current_turn vs Ctrl+C whole_tree while preserving idle UX and targeted child cancel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 24);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    var rbuf: [4096]u8 = undefined;

    // 1. Active Esc sends turn/interrupt with scope=current_turn
    h.state.is_running = true;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    const esc_sent = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, esc_sent, "\"method\":\"turn/interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, esc_sent, "\"scope\":\"current_turn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, esc_sent, "\"whole_tree\"") == null);
    try std.testing.expect(h.state.turn_interrupt_requested);

    // 2. Active Ctrl+C (empty composer) sends turn/interrupt with scope=whole_tree and does not arm quit
    h.state.is_running = true;
    h.state.turn_interrupt_requested = false;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    const ctrl_c_sent = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, ctrl_c_sent, "\"method\":\"turn/interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctrl_c_sent, "\"scope\":\"whole_tree\"") != null);
    try std.testing.expect(!h.state.ctrl_c_armed);
    try std.testing.expect(!h.state.should_quit);

    // 3. Idle Esc preserves draft-clearing semantics and rewind arming without sending turn/interrupt
    h.state.is_running = false;
    h.state.turn_interrupt_requested = false;
    try h.state.composer.appendSlice(gpa, "draft text");
    h.state.cursor = h.state.composer.items.len;
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(usize, 10), h.state.composer.items.len);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);
    try std.testing.expectEqualStrings("draft cleared", h.state.notice());
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));

    // 4. Idle Ctrl+C preserves double Ctrl+C quit-arm UX without sending RPC
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.ctrl_c_armed);
    try std.testing.expect(!h.state.should_quit);
    try std.testing.expectEqualStrings("Press Ctrl+C again to quit", h.state.notice());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.should_quit);
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));

    // 5. Targeted child cancel in /agents and child_view preserves root state and sends session_id + scope
    h.state.should_quit = false;
    h.state.ctrl_c_armed = false;
    try h.state.md.appendUserMessage(gpa, "root turn preserved");
    try h.state.upsertSubagent(gpa, .{ .session_id = "child-t1", .role = "researcher", .status = .running });
    try h.state.upsertSubagent(gpa, .{ .session_id = "child-t2", .role = "coder", .status = .running });

    h.state.agents_modal_open = true;
    h.state.agents_vp = .{ .total_items = 3, .selected = 1 };
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'x', .text = "x" });
    const agents_cancel = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, agents_cancel, "\"method\":\"turn/interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agents_cancel, "\"session_id\":\"child-t1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agents_cancel, "\"scope\":\"whole_tree\"") != null);
    h.state.agents_modal_open = false;

    h.state.enterChildView(gpa, h.state.subagents.items[1]);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'x', .text = "x" });
    const child_cancel = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, child_cancel, "\"method\":\"turn/interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, child_cancel, "\"session_id\":\"child-t2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, child_cancel, "\"scope\":\"whole_tree\"") != null);
    try std.testing.expectEqual(state_mod.SubagentStatus.running, h.state.findSubagent("child-t1").?.status);
    h.state.exitChildView(gpa);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "root turn preserved")) != null);
}

test "W7 D-1: session/subscribe pending_approvals hydrates escalation, args_sha256, metadata, and preview" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 30);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    const sha_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    h.state.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_id = h.state.req_session_subscribe.?;
    var rbuf: [4096]u8 = undefined;
    _ = drainTestSocket(fds[0], &rbuf);

    const sub_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sub_id\":1,\"snapshot_at_seq\":5,\"core_seq\":5,\"state\":\"live\",\"pending_approvals\":[{{\"branch_generation\":3,\"generation\":3,\"approval_id\":88,\"is_escalation\":true,\"args_sha256\":\"{s}\",\"tool_name\":\"bash\",\"args_summary\":\"cat /etc/hosts [REDACTED]\",\"reason\":\"outside workspace\",\"preview\":{{\"kind\":\"command\",\"text\":\"cat /etc/hosts\"}}}}]}}}}",
        .{ sub_id, sha_hex },
    );
    defer gpa.free(sub_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, sub_resp);

    const ap = h.state.pending_approval orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 88), ap.approval_id);
    try std.testing.expect(ap.is_escalation);
    try std.testing.expectEqualStrings(sha_hex, ap.argsSha256());
    try std.testing.expectEqualStrings("cat /etc/hosts [REDACTED]", ap.argsSummary());
    try std.testing.expectEqualStrings("outside workspace", ap.reasonSlice());
    try std.testing.expect(h.state.approval_preview.forApproval(88) != null);

    // Reconnected escalated card suppresses allow_session in UI and rejects 'a' key
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "outside workspace")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "cat /etc/hosts")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Allow for session"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "a session"));

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a', .text = "a" });
    try std.testing.expectEqualStrings("", drainTestSocket(fds[0], &rbuf));

    // Pressing 'y' sends allow_once cleanly
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
    const allow_sent = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, allow_sent, "\"method\":\"approval/resolve\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, allow_sent, "\"decision\":\"allow_once\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, allow_sent, "\"approval_id\":88") != null);
    h.state.pending_approval = null;
    h.state.approval_preview.clear();
    h.state.req_approval_resolve = null;

    // Live approval_required also hydrates args_sha256, and preview_json fallback works on reconnect
    const live_sha = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    const live_ev = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"type\":\"approval_required\",\"approval_id\":89,\"tool_name\":\"bash\",\"is_escalation\":true,\"args_sha256\":\"{s}\",\"args_summary\":\"id\",\"reason\":\"sandbox escalation\",\"preview_json\":\"{{\\\"kind\\\":\\\"command\\\",\\\"text\\\":\\\"id\\\"}}\"}}}}",
        .{live_sha},
    );
    defer gpa.free(live_ev);
    try handleRpcEvent(gpa, &h.state, &h.client, live_ev);
    try std.testing.expectEqualStrings(live_sha, h.state.pending_approval.?.argsSha256());
    try std.testing.expect(h.state.approval_preview.forApproval(89) != null);
}

test "W7 D-2: unknown_ops hydrates host_op_id and /reconcile sends host_op_id" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 100, 28);
    defer h.deinit();

    const fds = try createTestSocketPair();
    const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer server_file.close(io);
    h.client = serve.Client.connectFd(gpa, io, fds[1]);
    defer h.client.deinit();

    const op1 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const op2 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    h.state.req_session_resume = try h.client.request("session/resume", "{\"session_id\":\"s_ops\"}");
    const res_id = h.state.req_session_resume.?;
    var rbuf: [4096]u8 = undefined;
    _ = drainTestSocket(fds[0], &rbuf);

    const resume_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resumed\":true,\"session_id\":\"s_ops\",\"branch_generation\":1,\"unknown_calls\":[\"call_shared\",\"call_shared\"],\"unknown_ops\":[{{\"scope\":\"session\",\"call_id\":\"call_shared\",\"host_op_id\":\"{s}\",\"branch_generation\":1,\"turn_id\":2,\"step_idx\":0}},{{\"scope\":\"child\",\"child_session_id\":\"child-rec-1\",\"call_id\":\"call_shared\",\"host_op_id\":\"{s}\",\"branch_generation\":1,\"turn_id\":2,\"step_idx\":1}}],\"messages\":[]}}}}",
        .{ res_id, op1, op2 },
    );
    defer gpa.free(resume_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, resume_resp);

    try std.testing.expectEqual(@as(usize, 2), h.state.unknown_calls.items.len);
    try std.testing.expectEqual(@as(usize, 2), h.state.unknown_ops.items.len);
    try std.testing.expect(std.mem.indexOf(u8, h.state.unknown_calls.items[0], op1) != null);
    try std.testing.expect(std.mem.indexOf(u8, h.state.unknown_calls.items[1], op2) != null);
    try std.testing.expect(std.mem.indexOf(u8, h.state.unknown_calls.items[1], "child-rec-1") != null);
    try std.testing.expect(h.state.unknown_ops.items[0].has_host_op_id);
    try std.testing.expectEqualStrings(op1, &h.state.unknown_ops.items[0].host_op_id);
    try std.testing.expect(!h.state.unknown_ops.items[0].has_session_id);
    try std.testing.expect(h.state.unknown_ops.items[1].has_host_op_id);
    try std.testing.expectEqualStrings(op2, &h.state.unknown_ops.items[1].host_op_id);
    try std.testing.expectEqualStrings("child-rec-1", h.state.unknown_ops.items[1].session_id);

    // Ambiguous call_id-only /reconcile must reject instead of picking an arbitrary op
    try h.state.md.appendToolStartWithTarget(gpa, "call_shared", "bash", "root tool action");
    const parsed_ambig = resolveSlashCommand("/reconcile call_shared note").?;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, parsed_ambig);
    try std.testing.expect(h.state.reconcile_review == null);
    try std.testing.expectEqualStrings("Ambiguous call ID; specify host_op_id", h.state.notice());

    // Select second op explicitly via /reconcile <host_op_id> <note>
    const cmd = try gpa.print("/reconcile {s} verified op2", .{op2});
    defer gpa.free(cmd);
    const parsed_rec = resolveSlashCommand(cmd).?;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, parsed_rec);
    try std.testing.expect(h.state.reconcile_review != null);
    try std.testing.expectEqual(@as(usize, 1), h.state.reconcile_review.?.index);

    try h.render();
    // Review UI shows child session + host_op_id and avoids ambiguous call-ID-only root transcript details
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "child-rec-1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, op2)) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "No action details. Check external state first.")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });

    const rec_req = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"method\":\"outcome/reconcile\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"call_id\":\"call_shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"host_op_id\":\"" ++ op2 ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"session_id\":\"child-rec-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec_req, "\"note\":\"verified op2\"") != null);

    const rec_id = h.state.req_outcome_reconcile.?;
    const rec_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"ok\":true,\"reconciled\":true,\"remaining_unknown_calls\":[\"call_shared\"],\"remaining_unknown_ops\":[{{\"scope\":\"session\",\"call_id\":\"call_shared\",\"host_op_id\":\"{s}\",\"branch_generation\":1,\"turn_id\":2,\"step_idx\":0}}]}}}}",
        .{ rec_id, op1 },
    );
    defer gpa.free(rec_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, rec_resp);
    try std.testing.expectEqual(@as(usize, 1), h.state.unknown_calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.state.unknown_ops.items.len);
    try std.testing.expectEqualStrings(op1, &h.state.unknown_ops.items[0].host_op_id);

    // All-zero legacy host_op_id does not set has_host_op_id and is omitted from outcome/reconcile
    h.state.req_config_get = try h.client.request("config/get", "{}");
    const cg_id = h.state.req_config_get.?;
    _ = drainTestSocket(fds[0], &rbuf);
    const cg_resp = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"unknown_calls\":[\"call_legacy\"],\"unknown_ops\":[{{\"scope\":\"session\",\"call_id\":\"call_legacy\",\"host_op_id\":\"00000000000000000000000000000000\"}}]}}}}",
        .{cg_id},
    );
    defer gpa.free(cg_resp);
    try handleRpcEvent(gpa, &h.state, &h.client, cg_resp);
    try std.testing.expectEqual(@as(usize, 1), h.state.unknown_ops.items.len);
    try std.testing.expect(!h.state.unknown_ops.items[0].has_host_op_id);

    const parsed_legacy = resolveSlashCommand("/reconcile call_legacy legacy ok").?;
    try executeSlashCommand(gpa, &h.vx, &h.out.writer, &h.client, &h.state, parsed_legacy);
    try h.render();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y', .text = "y" });
    const leg_req = drainTestSocket(fds[0], &rbuf);
    try std.testing.expect(std.mem.indexOf(u8, leg_req, "\"call_id\":\"call_legacy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, leg_req, "\"host_op_id\"") == null);
}

fn issue60CustomDiffPreviewJson(
    alloc: std.mem.Allocator,
    truncated: bool,
    hunk_counts: []const usize,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var total: usize = 0;
    for (hunk_counts) |c| total += c;

    const header = try alloc.print(
        "{{\"kind\":\"diff\",\"path\":\"src/focus_issue60.zig\",\"new_file\":false,\"added\":{d},\"removed\":0,\"truncated\":{s},\"hunks\":[",
        .{ total, if (truncated) "true" else "false" },
    );
    defer alloc.free(header);
    try buf.appendSlice(alloc, header);

    var line_no: usize = 1;
    for (hunk_counts, 0..) |count, hi| {
        if (hi > 0) try buf.append(alloc, ',');
        const start: usize = hi * 20 + 1;
        const hunk_hdr = try alloc.print(
            "{{\"old_start\":{d},\"old_lines\":0,\"new_start\":{d},\"new_lines\":{d},\"lines\":[",
            .{ start, start, count },
        );
        defer alloc.free(hunk_hdr);
        try buf.appendSlice(alloc, hunk_hdr);
        for (0..count) |li| {
            if (li > 0) try buf.append(alloc, ',');
            const item = try alloc.print(
                "{{\"op\":\"+\",\"text\":\"const row_{d} = {d};\"}}",
                .{ line_no, line_no },
            );
            defer alloc.free(item);
            try buf.appendSlice(alloc, item);
            line_no += 1;
        }
        try buf.appendSlice(alloc, "]}");
    }
    try buf.appendSlice(alloc, "]}");
    return buf.toOwnedSlice(alloc);
}

fn issue60DiffPreviewJson(alloc: std.mem.Allocator, line_count: usize) ![]u8 {
    return issue60CustomDiffPreviewJson(alloc, false, &.{line_count});
}

fn expectIssue60ApprovalRendered(
    gpa: std.mem.Allocator,
    h: *TestRenderHarness,
    approval_id: u64,
    line_count: usize,
    expect_more: bool,
) !void {
    const ap = h.state.pending_approval orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(approval_id, ap.approval_id);
    try std.testing.expectEqual(@as(?u64, approval_id), h.state.presented_approval_id);
    try std.testing.expectEqual(state_mod.ModalSubmitState.pending, ap.submit_state);

    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[y] 仅允许一次")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[a] 本次会话允许")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[n] 拒绝")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "src/focus_issue60.zig")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "const row_1 = 1;")) != null);

    if (expect_more) {
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "还有 ")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "more lines")) == null);
        const omitted_line = try gpa.print("const row_{d} = {d};", .{ line_count, line_count });
        defer gpa.free(omitted_line);
        try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, omitted_line));
    }
}

test "issue #60: focus_layout 87x31 single-hunk diff approval at 13, 14, 15, and 22 lines (home)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for ([_]usize{ 13, 14, 15, 22 }) |line_count| {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;

        const preview_json = try issue60DiffPreviewJson(gpa, line_count);
        defer gpa.free(preview_json);
        const approval_id: u64 = 600 + line_count;
        const ev = try approvalEvent(gpa, approval_id, "edit", preview_json);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);

        try h.render();
        try expectIssue60ApprovalRendered(gpa, &h, approval_id, line_count, line_count >= 14);
    }
}

test "issue #60: focus_layout 87x31 active session approval diff at 13, 14, 15, and 22 lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Active session timeline (top_hdr_rows = 1) via approval_required event
    for ([_]usize{ 13, 14, 15, 22 }) |line_count| {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;
        try h.state.md.appendUserMessage(gpa, "Update src/focus_issue60.zig");
        try h.state.md.feedText(gpa, "Applying the requested change now.");
        try h.state.md.flushPending(gpa);

        const preview_json = try issue60DiffPreviewJson(gpa, line_count);
        defer gpa.free(preview_json);
        const approval_id: u64 = 700 + line_count;
        const ev = try approvalEvent(gpa, approval_id, "edit", preview_json);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);

        try h.render();
        try expectIssue60ApprovalRendered(gpa, &h, approval_id, line_count, true);
    }

    // 2. Active session timeline + reason + multi-line args_summary via session/subscribe
    const sha_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    for ([_]usize{ 13, 14, 15, 22 }) |line_count| {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;
        try h.state.md.appendUserMessage(gpa, "Update src/focus_issue60.zig");
        try h.state.md.feedText(gpa, "Applying the requested change now.");
        try h.state.md.flushPending(gpa);

        const fds = try createTestSocketPair();
        const server_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
        defer server_file.close(io);
        h.client = serve.Client.connectFd(gpa, io, fds[1]);
        defer h.client.deinit();

        h.state.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
        const sub_id = h.state.req_session_subscribe.?;
        var rbuf: [4096]u8 = undefined;
        _ = drainTestSocket(fds[0], &rbuf);

        const preview_json = try issue60DiffPreviewJson(gpa, line_count);
        defer gpa.free(preview_json);
        const approval_id: u64 = 800 + line_count;
        const sub_resp = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sub_id\":1,\"snapshot_at_seq\":5,\"core_seq\":5,\"state\":\"live\",\"pending_approvals\":[{{\"branch_generation\":3,\"generation\":3,\"approval_id\":{d},\"is_escalation\":false,\"args_sha256\":\"{s}\",\"tool_name\":\"edit\",\"args_summary\":\"src/focus_issue60.zig\\napply patch\",\"reason\":\"outside workspace\",\"preview\":{s}}}]}}}}",
            .{ sub_id, approval_id, sha_hex, preview_json },
        );
        defer gpa.free(sub_resp);
        try handleRpcEvent(gpa, &h.state, &h.client, sub_resp);

        try h.render();
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "outside workspace")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "apply patch")) != null);
        try expectIssue60ApprovalRendered(gpa, &h, approval_id, line_count, true);
    }
}

test "issue #60: focus_layout 87x31 13 diff lines with truncated=true or 2 hunks (unified_rows == 14)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Home (top_hdr_rows = 0): 13 lines + truncated=true => unified_rows == 14
    {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;

        const preview_json = try issue60CustomDiffPreviewJson(gpa, true, &.{13});
        defer gpa.free(preview_json);
        const ev = try approvalEvent(gpa, 901, "edit", preview_json);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);

        try h.render();
        try expectIssue60ApprovalRendered(gpa, &h, 901, 13, false);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "const row_13 = 13;")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "… 文件差异已截断")) != null);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "diff truncated")) == null);
    }

    // 2. Home (top_hdr_rows = 0): 2 hunks totaling 13 lines (6 + 7) => unified_rows == 14
    {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;

        const preview_json = try issue60CustomDiffPreviewJson(gpa, false, &.{ 6, 7 });
        defer gpa.free(preview_json);
        const ev = try approvalEvent(gpa, 902, "edit", preview_json);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);

        try h.render();
        try expectIssue60ApprovalRendered(gpa, &h, 902, 13, true);
        try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "@@ -21")) != null);
    }

    // 3. Active session (top_hdr_rows = 1): truncated=true and 2-hunk 13-line diffs => unified_rows == 14
    for ([_]struct { id: u64, truncated: bool, hunks: []const usize }{
        .{ .id = 903, .truncated = true, .hunks = &.{13} },
        .{ .id = 904, .truncated = false, .hunks = &.{ 6, 7 } },
    }) |case| {
        var h = try TestRenderHarness.init(gpa, io, 87, 31);
        defer h.deinit();
        h.state.focus_layout = true;
        try h.state.md.appendUserMessage(gpa, "Update src/focus_issue60.zig");
        try h.state.md.feedText(gpa, "Applying the requested change now.");
        try h.state.md.flushPending(gpa);

        const preview_json = try issue60CustomDiffPreviewJson(gpa, case.truncated, case.hunks);
        defer gpa.free(preview_json);
        const ev = try approvalEvent(gpa, case.id, "edit", preview_json);
        defer gpa.free(ev);
        try handleRpcEvent(gpa, &h.state, &h.client, ev);

        try h.render();
        try expectIssue60ApprovalRendered(gpa, &h, case.id, 13, true);
        if (case.hunks.len > 1) {
            try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "@@ -21")) != null);
        }
    }
}

test "file actions share one dot and keep the verb as the action label" {
    const actions = .{
        .{ "read", "Read", "读取文件" },
        .{ "write", "Write", "写入文件" },
        .{ "edit", "Edit", "修改文件" },
        .{ "apply_patch", "Apply patch", "应用补丁" },
    };
    inline for (actions) |action| {
        try std.testing.expectEqualStrings("•", md_mod.toolSemanticIcon(action[0]));
        try std.testing.expectEqualStrings(action[1], md_mod.toolAction(.en, action[0]));
        try std.testing.expectEqualStrings(action[2], md_mod.toolAction(.zh, action[0]));
    }
}
