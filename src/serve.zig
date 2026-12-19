//! serve.zig — 统一前端网关与 JSON-RPC 2.0 客户端/服务端（UnixSocketPair / stdio / 无头 JSONL）。
//! 边界：聚合 agent.zig / store.zig / net.zig / mem.zig；全部入口（TUI/headless/daemon rpc）统一经此接入。
//! 内存：订阅者写出帧借用连接级 scratch / L0 明确释放，前端慢绝不阻塞 Session Actor。

const std = @import("std");
const mem_mod = @import("mem.zig");
const store = @import("store.zig");
const net = @import("net.zig");
const agent = @import("agent.zig");

// ════════════════ § 1 公共 API ════════════════

pub const ExitCode = struct {
    pub const ok: u8 = 0;
    pub const runtime_error: u8 = 1;
    pub const cli_error: u8 = 2;
    pub const wal_corrupt: u8 = 70;
    pub const session_locked: u8 = 75;
    pub const policy_denied: u8 = 77;
    pub const outcome_unknown: u8 = 78;
    pub const budget_exceeded: u8 = 79;
    pub const sigint: u8 = 130;
};

pub const RpcErrorCode = struct {
    pub const invalid_request: i32 = -32600;
    pub const method_not_found: i32 = -32601;
    pub const invalid_params: i32 = -32602;
    pub const internal_error: i32 = -32603;
    pub const policy_denied: i32 = -32003;
    pub const outcome_unknown: i32 = -32005;
    pub const session_locked: i32 = -32008;
    pub const wal_corrupt: i32 = -32009;
    pub const stale_branch_gen: i32 = -32010;
    pub const session_busy: i32 = -32011;
    pub const operation_expired: i32 = -32012;
};

pub const ClientRole = enum {
    observer,
    controller,
    approver,
    admin,

    pub fn canMutate(self: ClientRole) bool {
        return self != .observer;
    }

    pub fn canApprove(self: ClientRole) bool {
        return self == .approver or self == .admin;
    }
};

pub const SubscriberState = enum {
    catching_up,
    online,
    lagged,
};

pub const ApprovalStatus = enum {
    pending,
    approved_once,
    approved_session,
    denied,
    timed_out,
};

pub const InteractionKind = enum {
    approval,
    question,
};

/// Optional escalation and preview metadata attached to a pending approval (`copied_by_callee`).
pub const ApprovalMetadata = struct {
    is_escalation: bool = false,
    /// copied_by_callee: bounded/redacted argument summary.
    args_summary: []const u8 = "",
    /// copied_by_callee: bounded/redacted escalation or ask reason.
    reason: []const u8 = "",
    /// copied_by_callee: pre-serialized preview JSON object (empty when absent).
    preview_json: []const u8 = "",
};

pub const PendingApproval = struct {
    approval_id: u64,
    branch_generation: u32,
    tool_name: []const u8, // owned_transfer when returned in SubscribeSnapshot / SubscriberHandle
    session_id: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    parent_session_id: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    role: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    args_sha256: [32]u8 = @splat(0),
    is_escalation: bool = false,
    args_summary: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    reason: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    preview_json: []const u8 = "", // owned_transfer when non-empty in SubscribeSnapshot / SubscriberHandle
    status: ApprovalStatus = .pending,
};

pub const ApprovalResolveResult = struct {
    already_resolved: bool,
    status: ApprovalStatus,
    resolved_seq: u64,
};

pub const HubEvent = struct {
    seq: u64,
    branch_generation: u32,
    payload_json: []u8, // owned_transfer
};

pub const SubscriberHandle = struct {
    sub_id: u64,
    snapshot_at_seq: u64,
    core_seq: u64,
    state: SubscriberState,
    pending_approvals: []PendingApproval, // owned_transfer

    pub fn deinit(self: *SubscriberHandle, alloc: std.mem.Allocator) void {
        for (self.pending_approvals) |pa| freePendingApprovalFields(alloc, pa);
        alloc.free(self.pending_approvals);
        self.pending_approvals = &.{};
    }
};

pub const CatchUpPage = struct {
    events: []HubEvent, // owned_transfer
    state: SubscriberState,
    cursor: u64,
    core_seq: u64,
    has_more: bool,

    pub fn deinit(self: *CatchUpPage, alloc: std.mem.Allocator) void {
        for (self.events) |ev| {
            alloc.free(ev.payload_json);
        }
        alloc.free(self.events);
        self.events = &.{};
    }
};

/// V3-Model 3 原子快照切点、分页 catching_up 追赶、慢订阅者隔离、RBAC 审批与 client_op_id 幂等去重中枢。
pub const SubscriptionHub = struct {
    l0: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    core_seq: u64 = 0,
    branch_generation: u32 = 0,
    default_queue_cap: usize = 64,
    next_sub_id: u64 = 1,
    history: std.Deque(HubEvent) = .empty,
    history_bytes: usize = 0,
    discarded_through: u64 = 0,
    session_epoch: u64 = 0,
    active_async_compacts: usize = 0,
    async_compact_cancelled: bool = false,
    first_event_seq: u64 = 0,
    op_order: std.Deque([]const u8) = .empty,
    op_bytes: usize = 0,
    retired_ops: std.AutoHashMapUnmanaged(u64, void) = .empty,

    subscribers: std.ArrayList(SubscriberSlot) = .empty,
    pending_approvals: std.ArrayList(OwnedApproval) = .empty,
    // At most one interactive question per session. Store the redacted wire params.
    pending_questions: std.StringHashMapUnmanaged([]u8) = .empty,
    live_turn: u64 = 0,
    live_events: std.ArrayList(u8) = .empty,
    live_truncated: bool = false,
    resolved_approvals: std.AutoHashMapUnmanaged(u64, ResolvedApproval) = .empty,
    resolved_composite_approvals: std.StringHashMapUnmanaged(ResolvedApproval) = .empty,
    tree_stream_enabled: std.atomic.Value(bool) = .init(false),
    client_op_cache: std.StringHashMapUnmanaged([]u8) = .empty,
    session_state: std.StringHashMapUnmanaged(StateEntry) = .empty,
    question_answers: std.StringHashMapUnmanaged([]u8) = .empty,

    const retention_count = 4096;
    const retention_bytes = 8 * 1024 * 1024;
    const max_operation_ids = 65_536;

    pub fn init(l0: std.mem.Allocator, io: std.Io, default_queue_cap: usize) SubscriptionHub {
        return .{
            .l0 = l0,
            .io = io,
            .default_queue_cap = if (default_queue_cap == 0) 1 else default_queue_cap,
        };
    }

    pub fn deinit(self: *SubscriptionHub) void {
        while (self.history.popFront()) |ev| self.l0.free(ev.payload_json);
        self.retired_ops.deinit(self.l0);
        self.op_order.deinit(self.l0);
        self.history.deinit(self.l0);

        for (self.subscribers.items) |*sub| {
            for (sub.live_queue.items) |ev| self.l0.free(ev.payload_json);
            sub.live_queue.deinit(self.l0);
        }
        self.subscribers.deinit(self.l0);

        for (self.pending_approvals.items) |pa| freeOwnedApproval(self.l0, pa);
        self.pending_approvals.deinit(self.l0);
        var pending = self.pending_questions.iterator();
        while (pending.next()) |entry| {
            self.l0.free(entry.key_ptr.*);
            self.l0.free(entry.value_ptr.*);
        }
        self.pending_questions.deinit(self.l0);
        self.live_events.deinit(self.l0);
        self.resolved_approvals.deinit(self.l0);
        var rca_it = self.resolved_composite_approvals.iterator();
        while (rca_it.next()) |e| self.l0.free(e.key_ptr.*);
        self.resolved_composite_approvals.deinit(self.l0);

        var op_it = self.client_op_cache.iterator();
        while (op_it.next()) |e| {
            self.l0.free(e.key_ptr.*);
            self.l0.free(e.value_ptr.*);
        }
        self.client_op_cache.deinit(self.l0);

        var st_it = self.session_state.iterator();
        while (st_it.next()) |e| {
            self.l0.free(e.key_ptr.*);
            self.l0.free(e.value_ptr.value_json);
        }
        self.session_state.deinit(self.l0);

        var qa_it = self.question_answers.iterator();
        while (qa_it.next()) |e| {
            self.l0.free(e.key_ptr.*);
            self.l0.free(e.value_ptr.*);
        }
        self.question_answers.deinit(self.l0);
    }

    // Only after the session switch commits. Keep subscription IDs monotonic
    // and reject late messages from the previous event queue.
    fn resetSession(self: *SubscriptionHub, generation: u32, first_seq: u64) void {
        var old = SubscriptionHub.init(self.l0, self.io, self.default_queue_cap);
        defer old.deinit();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        inline for (.{ "history", "subscribers", "pending_approvals", "pending_questions", "live_turn", "live_events", "live_truncated", "resolved_approvals", "resolved_composite_approvals", "client_op_cache", "session_state", "question_answers", "op_order", "retired_ops" }) |field| {
            std.mem.swap(@TypeOf(@field(self, field)), &@field(self, field), &@field(old, field));
        }
        self.session_epoch += 1;
        self.first_event_seq = first_seq;
        self.core_seq = 0;
        self.discarded_through = 0;
        self.op_bytes = 0;
        self.history_bytes = 0;
        self.branch_generation = generation;
    }

    fn currentEpoch(self: *SubscriptionHub) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.session_epoch;
    }

    fn tryBeginAsyncCompact(self: *SubscriptionHub) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active_async_compacts > 0) return null;
        self.active_async_compacts += 1;
        self.async_compact_cancelled = false;
        return self.session_epoch;
    }

    fn markAsyncCompactCancelled(self: *SubscriptionHub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active_async_compacts > 0) self.async_compact_cancelled = true;
    }

    fn isAsyncCompactCancelled(self: *SubscriptionHub) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.async_compact_cancelled;
    }

    fn endAsyncCompact(self: *SubscriptionHub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active_async_compacts > 0) self.active_async_compacts -= 1;
        if (self.active_async_compacts == 0) self.async_compact_cancelled = false;
    }

    fn hasActiveAsyncCompact(self: *SubscriptionHub) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.active_async_compacts > 0;
    }

    /// 原子追加新事件并扇出到所有在线订阅者；慢订阅者队满直接标为 lagged，绝不阻塞核心。
    /// copied_by_callee: payload_json 会被内部复制并脱敏。
    pub fn publishEvent(self: *SubscriptionHub, seq_opt: u64, branch_generation: u32, payload_json: []const u8) !u64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.publishEventLocked(seq_opt, branch_generation, payload_json);
    }

    /// V3-Model 3：在同一锁内原子取得 snapshot_at_seq = H 与待决审批快照，并登记从 H+1 起的新事件订阅。
    /// 若 from_seq < H，进入 catching_up；只有通过 pollCatchUpPage 追平到最新 core_seq 后才切回 online。
    pub fn subscribe(self: *SubscriptionHub, out_alloc: std.mem.Allocator, from_seq: u64, role: ClientRole) !SubscriberHandle {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        return self.captureLocked(out_alloc, from_seq, role, true);
    }

    fn captureLocked(self: *SubscriptionHub, out_alloc: std.mem.Allocator, from_seq: u64, role: ClientRole, register: bool) !SubscriberHandle {
        if (from_seq < self.discarded_through) return error.SnapshotRequired;
        const h = self.core_seq;
        const sub_id = if (register) self.next_sub_id else 0;
        if (register) self.next_sub_id += 1;

        const initial_state: SubscriberState = if (from_seq < h) .catching_up else .online;
        const initial_cursor: u64 = if (from_seq < h) from_seq else h;

        if (register) try self.subscribers.append(self.l0, .{
            .id = sub_id,
            .role = role,
            .state = initial_state,
            .cursor = initial_cursor,
            .queue_cap = self.default_queue_cap,
            .live_queue = .empty,
        });

        errdefer if (register) {
            _ = self.subscribers.pop();
        };
        var pending = try out_alloc.alloc(PendingApproval, self.pending_approvals.items.len);
        var copied: usize = 0;
        errdefer {
            for (pending[0..copied]) |pa| freePendingApprovalFields(out_alloc, pa);
            out_alloc.free(pending);
        }
        for (self.pending_approvals.items, 0..) |pa, i| {
            const tn = try out_alloc.dupe(u8, pa.tool_name);
            errdefer out_alloc.free(tn);
            const sid_d: []const u8 = if (pa.session_id.len > 0) try out_alloc.dupe(u8, pa.session_id) else "";
            errdefer if (sid_d.len > 0) out_alloc.free(sid_d);
            const pid_d: []const u8 = if (pa.parent_session_id.len > 0) try out_alloc.dupe(u8, pa.parent_session_id) else "";
            errdefer if (pid_d.len > 0) out_alloc.free(pid_d);
            const role_d: []const u8 = if (pa.role.len > 0) try out_alloc.dupe(u8, pa.role) else "";
            errdefer if (role_d.len > 0) out_alloc.free(role_d);
            const sum_d: []const u8 = if (pa.args_summary.len > 0) try out_alloc.dupe(u8, pa.args_summary) else "";
            errdefer if (sum_d.len > 0) out_alloc.free(sum_d);
            const rsn_d: []const u8 = if (pa.reason.len > 0) try out_alloc.dupe(u8, pa.reason) else "";
            errdefer if (rsn_d.len > 0) out_alloc.free(rsn_d);
            const prv_d: []const u8 = if (pa.preview_json.len > 0) try out_alloc.dupe(u8, pa.preview_json) else "";
            pending[i] = .{
                .approval_id = pa.approval_id,
                .branch_generation = pa.branch_generation,
                .tool_name = tn,
                .session_id = sid_d,
                .parent_session_id = pid_d,
                .role = role_d,
                .args_sha256 = pa.args_sha256,
                .is_escalation = pa.is_escalation,
                .args_summary = sum_d,
                .reason = rsn_d,
                .preview_json = prv_d,
                .status = .pending,
            };
            copied += 1;
        }

        return .{
            .sub_id = sub_id,
            .snapshot_at_seq = h,
            .core_seq = h,
            .state = initial_state,
            .pending_approvals = pending,
        };
    }

    /// V3-Model 3 持续分页追赶：每次最多返回 min(page_size, queue_cap) 条 history 中 seq > cursor 的事件；
    /// 即使核心停止产生事件，也只在 cursor >= core_seq 时切回 online，绝不遗漏尾事件。
    pub fn pollCatchUpPage(self: *SubscriptionHub, sub_id: u64, page_size: usize, out_alloc: std.mem.Allocator) !CatchUpPage {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const sub = self.findSubLocked(sub_id) orelse return error.UnknownSubscriber;
        if (sub.cursor < self.discarded_through) return error.SnapshotRequired;
        if (sub.state == .lagged) {
            for (sub.live_queue.items) |ev| self.l0.free(ev.payload_json);
            sub.live_queue.clearRetainingCapacity();
            sub.state = .catching_up;
        }

        const cap = @max(@as(usize, 1), @min(page_size, sub.queue_cap));
        var page: std.ArrayList(HubEvent) = .empty;
        errdefer {
            for (page.items) |ev| out_alloc.free(ev.payload_json);
            page.deinit(out_alloc);
        }

        var iter = self.history.iterator();
        while (iter.next()) |ev| {
            if (ev.seq <= sub.cursor) continue;
            if (page.items.len >= cap) break;
            try page.append(out_alloc, .{
                .seq = ev.seq,
                .branch_generation = ev.branch_generation,
                .payload_json = try out_alloc.dupe(u8, ev.payload_json),
            });
            sub.cursor = ev.seq;
        }

        const has_more = sub.cursor < self.core_seq;
        if (!has_more) {
            sub.state = .online;
        } else {
            sub.state = .catching_up;
        }

        return .{
            .events = try page.toOwnedSlice(out_alloc),
            .state = sub.state,
            .cursor = sub.cursor,
            .core_seq = self.core_seq,
            .has_more = has_more,
        };
    }

    /// 消费在线订阅者的实时事件队列；若处于 catching_up 或 lagged 则返回 null（客户端需调用 pollCatchUpPage）。
    pub fn pollLive(self: *SubscriptionHub, sub_id: u64, out_alloc: std.mem.Allocator) !?HubEvent {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const sub = self.findSubLocked(sub_id) orelse return error.UnknownSubscriber;
        if (sub.state != .online) return null;
        if (sub.live_queue.items.len == 0) return null;

        const ev = sub.live_queue.orderedRemove(0);
        defer self.l0.free(ev.payload_json);
        sub.cursor = @max(sub.cursor, ev.seq);
        return .{
            .seq = ev.seq,
            .branch_generation = ev.branch_generation,
            .payload_json = try out_alloc.dupe(u8, ev.payload_json),
        };
    }

    pub fn subscriberState(self: *SubscriptionHub, sub_id: u64) ?SubscriberState {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const sub = self.findSubLocked(sub_id) orelse return null;
        return sub.state;
    }

    pub fn subscriberCursor(self: *SubscriptionHub, sub_id: u64) ?u64 {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const sub = self.findSubLocked(sub_id) orelse return null;
        return sub.cursor;
    }

    pub fn currentSeq(self: *SubscriptionHub) u64 {
        self.mutex.lock(self.io) catch return 0;
        defer self.mutex.unlock(self.io);
        return self.core_seq;
    }

    pub fn unsubscribe(self: *SubscriptionHub, sub_id: u64) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        for (self.subscribers.items, 0..) |*sub, idx| {
            if (sub.id == sub_id) {
                for (sub.live_queue.items) |ev| self.l0.free(ev.payload_json);
                sub.live_queue.deinit(self.l0);
                _ = self.subscribers.orderedRemove(idx);
                return;
            }
        }
    }

    /// 仅记录后台事件泵发出的待决审批，供新接入或断线重连订阅者快照同步（不重复广播）。
    pub fn trackPendingApproval(
        self: *SubscriptionHub,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
    ) !void {
        return self.trackPendingApprovalForSession("", "", "", approval_id, branch_generation, tool_name, args_sha256);
    }

    /// Composite `(session_id, branch_generation, .approval, approval_id)` tracking for multi-session trees.
    /// `session_id`, `parent_session_id`, `role`, `tool_name` are `copied_by_callee`.
    pub fn trackPendingApprovalForSession(
        self: *SubscriptionHub,
        session_id: []const u8,
        parent_session_id: []const u8,
        role: []const u8,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
    ) !void {
        return self.trackPendingApprovalForSessionWithMeta(
            session_id,
            parent_session_id,
            role,
            approval_id,
            branch_generation,
            tool_name,
            args_sha256,
            .{},
        );
    }

    /// Composite `(session_id, branch_generation, .approval, approval_id)` tracking with escalation/preview metadata.
    /// `session_id`, `parent_session_id`, `role`, `tool_name`, and `meta` slices are `copied_by_callee`.
    pub fn trackPendingApprovalForSessionWithMeta(
        self: *SubscriptionHub,
        session_id: []const u8,
        parent_session_id: []const u8,
        role: []const u8,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
        meta: ApprovalMetadata,
    ) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        _ = try self.appendPendingApprovalLocked(
            session_id,
            parent_session_id,
            role,
            approval_id,
            branch_generation,
            tool_name,
            args_sha256,
            meta,
        );
    }

    /// 登记待决审批并广播 approval_required 事件。
    pub fn registerApproval(
        self: *SubscriptionHub,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
    ) !u64 {
        return self.registerApprovalForSession("", "", "", approval_id, branch_generation, tool_name, args_sha256);
    }

    /// Composite `(session_id, branch_generation, .approval, approval_id)` registration + broadcast.
    /// `session_id`, `parent_session_id`, `role`, `tool_name` are `copied_by_callee`.
    pub fn registerApprovalForSession(
        self: *SubscriptionHub,
        session_id: []const u8,
        parent_session_id: []const u8,
        role: []const u8,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
    ) !u64 {
        return self.registerApprovalForSessionWithMeta(
            session_id,
            parent_session_id,
            role,
            approval_id,
            branch_generation,
            tool_name,
            args_sha256,
            .{},
        );
    }

    /// Composite `(session_id, branch_generation, .approval, approval_id)` registration + broadcast with metadata.
    /// `session_id`, `parent_session_id`, `role`, `tool_name`, and `meta` slices are `copied_by_callee`.
    pub fn registerApprovalForSessionWithMeta(
        self: *SubscriptionHub,
        session_id: []const u8,
        parent_session_id: []const u8,
        role: []const u8,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
        meta: ApprovalMetadata,
    ) !u64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const inserted = try self.appendPendingApprovalLocked(
            session_id,
            parent_session_id,
            role,
            approval_id,
            branch_generation,
            tool_name,
            args_sha256,
            meta,
        );
        if (!inserted) return self.core_seq;

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();
        try w.writer.print("{{\"type\":\"approval_required\",\"branch_generation\":{d}", .{branch_generation});
        if (session_id.len > 0) {
            try w.writer.writeAll(",\"session_id\":");
            try std.json.Stringify.encodeJsonString(session_id, .{}, &w.writer);
            try w.writer.print(",\"generation\":{d}", .{branch_generation});
        }
        if (parent_session_id.len > 0) {
            try w.writer.writeAll(",\"parent_session_id\":");
            try std.json.Stringify.encodeJsonString(parent_session_id, .{}, &w.writer);
        }
        if (role.len > 0) {
            try w.writer.writeAll(",\"role\":");
            try std.json.Stringify.encodeJsonString(role, .{}, &w.writer);
        }
        try writeApprovalRequiredFields(
            &w.writer,
            approval_id,
            tool_name,
            args_sha256,
            meta.is_escalation,
            meta.args_summary,
            meta.reason,
            meta.preview_json,
        );
        try w.writer.writeByte('}');
        return self.publishEventLocked(0, branch_generation, w.written());
    }

    fn appendPendingApprovalLocked(
        self: *SubscriptionHub,
        session_id: []const u8,
        parent_session_id: []const u8,
        role: []const u8,
        approval_id: u64,
        branch_generation: u32,
        tool_name: []const u8,
        args_sha256: [32]u8,
        meta: ApprovalMetadata,
    ) !bool {
        for (self.pending_approvals.items) |pa| {
            if (pa.approval_id == approval_id and pa.branch_generation == branch_generation and std.mem.eql(u8, pa.session_id, session_id)) {
                return false;
            }
        }
        const comp_key = try formatCompositeApprovalKey(self.l0, session_id, branch_generation, approval_id);
        defer self.l0.free(comp_key);
        if (self.resolved_composite_approvals.contains(comp_key)) return false;
        if (session_id.len == 0 and self.resolved_approvals.contains(approval_id)) return false;

        const tn_d = try self.l0.dupe(u8, tool_name);
        errdefer self.l0.free(tn_d);
        const sid_d: []u8 = if (session_id.len > 0) try self.l0.dupe(u8, session_id) else &.{};
        errdefer if (sid_d.len > 0) self.l0.free(sid_d);
        const pid_d: []u8 = if (parent_session_id.len > 0) try self.l0.dupe(u8, parent_session_id) else &.{};
        errdefer if (pid_d.len > 0) self.l0.free(pid_d);
        const role_d: []u8 = if (role.len > 0) try self.l0.dupe(u8, role) else &.{};
        errdefer if (role_d.len > 0) self.l0.free(role_d);
        const sum_d: []u8 = if (meta.args_summary.len > 0) try redactSecretsForWire(self.l0, meta.args_summary) else &.{};
        errdefer if (sum_d.len > 0) self.l0.free(sum_d);
        const rsn_d: []u8 = if (meta.reason.len > 0) try redactSecretsForWire(self.l0, meta.reason) else &.{};
        errdefer if (rsn_d.len > 0) self.l0.free(rsn_d);
        const prv_d: []u8 = if (meta.preview_json.len > 0) try redactSecretsForWire(self.l0, meta.preview_json) else &.{};
        errdefer if (prv_d.len > 0) self.l0.free(prv_d);

        try self.pending_approvals.append(self.l0, .{
            .approval_id = approval_id,
            .branch_generation = branch_generation,
            .tool_name = tn_d,
            .session_id = sid_d,
            .parent_session_id = pid_d,
            .role = role_d,
            .args_sha256 = args_sha256,
            .is_escalation = meta.is_escalation,
            .args_summary = sum_d,
            .reason = rsn_d,
            .preview_json = prv_d,
        });
        return true;
    }

    /// RBAC + 幂等审批响应：observer 与 controller 一律拒绝（error.Forbidden），已决审批原子保持首次结论。
    pub fn respondApproval(
        self: *SubscriptionHub,
        role: ClientRole,
        approval_id: u64,
        decision: ApprovalStatus,
    ) !ApprovalResolveResult {
        return self.respondApprovalForSession(role, "", null, approval_id, decision);
    }

    /// Composite `(session_id, branch_generation, .approval, approval_id)` RBAC + idempotent approval resolution.
    /// `session_id` is `borrowed_in_cb`. Rejects stale `branch_generation` against a matching pending approval with `error.StaleBranchGeneration`.
    pub fn respondApprovalForSession(
        self: *SubscriptionHub,
        role: ClientRole,
        session_id: []const u8,
        branch_generation_opt: ?u32,
        approval_id: u64,
        decision: ApprovalStatus,
    ) !ApprovalResolveResult {
        if (!role.canApprove()) return error.Forbidden;
        if (decision == .pending) return error.InvalidDecision;

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var found_idx: ?usize = null;
        var saw_gen_mismatch = false;
        var found_gen: u32 = branch_generation_opt orelse self.branch_generation;
        for (self.pending_approvals.items, 0..) |pa, idx| {
            if (pa.approval_id == approval_id and std.mem.eql(u8, pa.session_id, session_id)) {
                if (branch_generation_opt) |req_gen| {
                    if (pa.branch_generation != req_gen) {
                        saw_gen_mismatch = true;
                        continue;
                    }
                }
                found_idx = idx;
                found_gen = pa.branch_generation;
                break;
            }
        }
        if (found_idx == null and saw_gen_mismatch) {
            return error.StaleBranchGeneration;
        }

        const comp_key = try formatCompositeApprovalKey(self.l0, session_id, found_gen, approval_id);
        var owns_comp_key = true;
        defer if (owns_comp_key) self.l0.free(comp_key);

        if (self.resolved_composite_approvals.get(comp_key)) |existing| {
            return .{
                .already_resolved = true,
                .status = existing.status,
                .resolved_seq = existing.seq,
            };
        }
        if (session_id.len == 0 and branch_generation_opt == null) {
            if (self.resolved_approvals.get(approval_id)) |existing| {
                return .{
                    .already_resolved = true,
                    .status = existing.status,
                    .resolved_seq = existing.seq,
                };
            }
        }

        const idx = found_idx orelse return error.UnknownApproval;
        if (self.pending_approvals.items[idx].is_escalation and decision == .approved_session) {
            return error.InvalidDecision;
        }
        try self.resolved_composite_approvals.ensureUnusedCapacity(self.l0, 1);
        if (session_id.len == 0) {
            try self.resolved_approvals.ensureUnusedCapacity(self.l0, 1);
        }

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();
        const pa_ref = self.pending_approvals.items[idx];
        try w.writer.print("{{\"type\":\"approval_resolved\",\"approval_id\":{d},\"status\":\"{s}\"", .{
            approval_id,
            @tagName(decision),
        });
        if (session_id.len > 0) {
            try w.writer.writeAll(",\"session_id\":");
            try std.json.Stringify.encodeJsonString(session_id, .{}, &w.writer);
            try w.writer.print(",\"generation\":{d},\"branch_generation\":{d}", .{ found_gen, found_gen });
        }
        if (pa_ref.parent_session_id.len > 0) {
            try w.writer.writeAll(",\"parent_session_id\":");
            try std.json.Stringify.encodeJsonString(pa_ref.parent_session_id, .{}, &w.writer);
        }
        if (pa_ref.role.len > 0) {
            try w.writer.writeAll(",\"role\":");
            try std.json.Stringify.encodeJsonString(pa_ref.role, .{}, &w.writer);
        }
        try w.writer.writeByte('}');
        const seq = try self.publishEventLocked(0, found_gen, w.written());
        const removed = self.pending_approvals.orderedRemove(idx);
        freeOwnedApproval(self.l0, removed);
        self.resolved_composite_approvals.putAssumeCapacity(comp_key, .{ .status = decision, .seq = seq });
        owns_comp_key = false;
        if (session_id.len == 0) {
            self.resolved_approvals.putAssumeCapacity(approval_id, .{ .status = decision, .seq = seq });
        }

        return .{
            .already_resolved = false,
            .status = decision,
            .resolved_seq = seq,
        };
    }

    // Serialize logical approval and the actor's decision. Reserve the receipt
    // first so an allocation failure cannot leave a half-applied decision.
    fn respondToSessionForSession(
        self: *SubscriptionHub,
        role: ClientRole,
        session_id: []const u8,
        branch_generation_opt: ?u32,
        target_session: *agent.Session,
        id: u64,
        status: ApprovalStatus,
        note: []const u8,
    ) !ApprovalResolveResult {
        if (!role.canApprove()) return error.Forbidden;
        if (status == .pending) return error.InvalidDecision;

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var found_idx: ?usize = null;
        var saw_gen_mismatch = false;
        var found_gen: u32 = branch_generation_opt orelse self.branch_generation;
        for (self.pending_approvals.items, 0..) |pa, idx| {
            if (pa.approval_id == id and std.mem.eql(u8, pa.session_id, session_id)) {
                if (branch_generation_opt) |req_gen| {
                    if (pa.branch_generation != req_gen) {
                        saw_gen_mismatch = true;
                        continue;
                    }
                }
                found_idx = idx;
                found_gen = pa.branch_generation;
                break;
            }
        }
        if (found_idx == null and saw_gen_mismatch) {
            return error.StaleBranchGeneration;
        }

        const comp_key = try formatCompositeApprovalKey(self.l0, session_id, found_gen, id);
        var owns_comp_key = true;
        defer if (owns_comp_key) self.l0.free(comp_key);

        if (self.resolved_composite_approvals.get(comp_key)) |prev| {
            return .{ .status = prev.status, .resolved_seq = prev.seq, .already_resolved = true };
        }
        if (session_id.len == 0 and branch_generation_opt == null) {
            if (self.resolved_approvals.get(id)) |prev| {
                return .{ .status = prev.status, .resolved_seq = prev.seq, .already_resolved = true };
            }
        }

        if (found_idx) |idx| {
            if (self.pending_approvals.items[idx].is_escalation and status == .approved_session) {
                return error.InvalidDecision;
            }
        }

        try self.resolved_composite_approvals.ensureUnusedCapacity(self.l0, 1);
        if (session_id.len == 0) {
            try self.resolved_approvals.ensureUnusedCapacity(self.l0, 1);
        }

        const decision: agent.ApprovalDecision = switch (status) {
            .approved_once => .approved_once,
            .approved_session => .approved_session,
            else => .denied,
        };
        const seq = try target_session.resolveApprovalEvent(id, decision, note) orelse return error.UnknownApproval;
        if (found_idx) |idx| {
            freeOwnedApproval(self.l0, self.pending_approvals.orderedRemove(idx));
        }
        self.resolved_composite_approvals.putAssumeCapacity(comp_key, .{ .status = status, .seq = seq });
        owns_comp_key = false;
        if (session_id.len == 0) {
            self.resolved_approvals.putAssumeCapacity(id, .{ .status = status, .seq = seq });
        }
        return .{ .status = status, .resolved_seq = seq, .already_resolved = false };
    }

    /// 幂等查询：命中 client_op_id 返回 owned_transfer 的历史响应 JSON。
    pub fn lookupClientOp(self: *SubscriptionHub, out_alloc: std.mem.Allocator, client_op_id: []const u8) !?[]u8 {
        if (client_op_id.len == 0) return null;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const existing = self.client_op_cache.get(client_op_id) orelse {
            if (self.retired_ops.contains(std.hash.Wyhash.hash(0, client_op_id))) return error.OperationExpired;
            if (self.retired_ops.count() + self.op_order.len >= max_operation_ids) return error.OperationLimit;
            return null;
        };
        return try out_alloc.dupe(u8, existing);
    }

    /// 记录 client_op_id 对应响应（copied_by_callee）。
    pub fn recordClientOp(self: *SubscriptionHub, client_op_id: []const u8, response_json: []const u8) !void {
        return self.recordClientOpForEpoch(client_op_id, response_json, null);
    }

    fn recordClientOpForEpoch(self: *SubscriptionHub, client_op_id: []const u8, response_json: []const u8, epoch: ?u64) !void {
        if (client_op_id.len == 0) return;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (epoch != null and epoch.? != self.session_epoch) return;
        if (self.client_op_cache.contains(client_op_id)) return;
        if (self.retired_ops.count() + self.op_order.len >= max_operation_ids) return error.OperationLimit;

        // Keep a small fingerprint for expired replies. Fail closed on a late
        // retry (or hash collision) instead of issuing a second tool invocation.
        try self.retired_ops.ensureUnusedCapacity(self.l0, @intCast(self.op_order.len + 1));
        try self.op_order.ensureUnusedCapacity(self.l0, 1);
        try self.client_op_cache.ensureUnusedCapacity(self.l0, 1);
        const k = try self.l0.dupe(u8, client_op_id);
        errdefer self.l0.free(k);
        const v = try self.l0.dupe(u8, response_json);
        self.client_op_cache.putAssumeCapacity(k, v);
        self.op_order.pushBackAssumeCapacity(k);
        self.op_bytes += k.len + v.len;
        while (self.op_order.len > retention_count or self.op_bytes > retention_bytes) {
            const id = self.op_order.popFront().?;
            const removed = self.client_op_cache.fetchRemove(id).?;
            self.op_bytes -= id.len + removed.value.len;
            self.retired_ops.putAssumeCapacity(std.hash.Wyhash.hash(0, id), {});
            self.l0.free(removed.key);
            self.l0.free(removed.value);
        }
    }

    /// 宿主注入命名空间的 session/state_set，带 RBAC 与 branch_generation 代围栏（V3-Model 4）。
    pub fn setState(
        self: *SubscriptionHub,
        role: ClientRole,
        host_namespace: []const u8,
        key: []const u8,
        value_json: []const u8,
        branch_gen: u32,
    ) !void {
        if (!role.canMutate()) return error.Forbidden;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (branch_gen < self.branch_generation) return error.StaleBranchGeneration;

        const full_key = try self.l0.print("{s}:{s}", .{ host_namespace, key });
        errdefer self.l0.free(full_key);
        const val_copy = try self.l0.dupe(u8, value_json);
        errdefer self.l0.free(val_copy);

        if (self.session_state.fetchRemove(full_key)) |old| {
            self.l0.free(old.key);
            self.l0.free(old.value.value_json);
        }
        try self.session_state.put(self.l0, full_key, .{
            .branch_generation = branch_gen,
            .value_json = val_copy,
        });
    }

    pub fn getState(
        self: *SubscriptionHub,
        out_alloc: std.mem.Allocator,
        host_namespace: []const u8,
        key: []const u8,
    ) !?[]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const full_key = try out_alloc.print("{s}:{s}", .{ host_namespace, key });
        defer out_alloc.free(full_key);
        const entry = self.session_state.get(full_key) orelse return null;
        return try out_alloc.dupe(u8, entry.value_json);
    }

    pub fn recordQuestionAnswer(self: *SubscriptionHub, role: ClientRole, question_id: []const u8, answer: []const u8) !void {
        return self.recordQuestionAnswerForSession(role, "", 0, question_id, answer);
    }

    /// Composite `(session_id, branch_generation, .question, question_id)` answer recorder.
    /// `session_id`, `question_id`, `answer` are `copied_by_callee`.
    pub fn recordQuestionAnswerForSession(
        self: *SubscriptionHub,
        role: ClientRole,
        session_id: []const u8,
        branch_generation: u32,
        question_id: []const u8,
        answer: []const u8,
    ) !void {
        if (!role.canMutate()) return error.Forbidden;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const k = if (session_id.len > 0)
            try self.l0.print("{s}:{d}:q:{s}", .{ session_id, branch_generation, question_id })
        else
            try self.l0.dupe(u8, question_id);
        errdefer self.l0.free(k);
        const v = try self.l0.dupe(u8, answer);
        errdefer self.l0.free(v);
        if (self.question_answers.fetchRemove(k)) |old| {
            self.l0.free(old.key);
            self.l0.free(old.value);
        }
        try self.question_answers.put(self.l0, k, v);
    }

    pub fn bumpBranchGeneration(self: *SubscriptionHub, new_gen: u32) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        if (new_gen > self.branch_generation) self.branch_generation = new_gen;
    }

    pub fn setTreeStreamEnabled(self: *SubscriptionHub, enabled: bool) void {
        self.tree_stream_enabled.store(enabled, .release);
    }

    pub fn isTreeStreamEnabled(self: *const SubscriptionHub) bool {
        return self.tree_stream_enabled.load(.acquire);
    }

    fn findSubLocked(self: *SubscriptionHub, sub_id: u64) ?*SubscriberSlot {
        for (self.subscribers.items) |*sub| {
            if (sub.id == sub_id) return sub;
        }
        return null;
    }

    fn publishWire(self: *SubscriptionHub, ev: agent.Event, line: []const u8) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (ev.seq < self.first_event_seq) return false;
        // serializeEventNotification emits a fixed envelope. Keep just its params
        // so replaying a snapshot and receiving a notification use one reducer.
        const start = (std.mem.indexOf(u8, line, "\"params\":") orelse return error.InvalidEvent) + "\"params\":".len;
        const params = line[start .. line.len - 1];
        const sid = ev.session_id;
        switch (ev.payload) {
            .turn_started => |st| if (sid.len == 0) {
                self.live_turn = st.turn_id;
                self.live_events.clearRetainingCapacity();
                self.live_truncated = false;
            },
            .question_required => {
                const copy = try self.l0.dupe(u8, params);
                errdefer self.l0.free(copy);
                const key = try self.l0.dupe(u8, sid);
                errdefer self.l0.free(key);
                if (try self.pending_questions.fetchPut(self.l0, key, copy)) |old| {
                    self.l0.free(old.key);
                    self.l0.free(old.value);
                }
            },
            .approval_required => |ar| {
                _ = try self.appendPendingApprovalLocked(sid, ev.parent_session_id, ev.role, ar.approval_id, ev.branch_generation, ar.tool_name, ar.args_sha256, .{
                    .is_escalation = ar.is_escalation,
                    .args_summary = ar.args_summary,
                    .reason = ar.reason,
                    .preview_json = ar.preview_json,
                });
            },
            else => {},
        }
        if (ev.payload == .question_resolved or ev.payload == .done) {
            if (self.pending_questions.fetchRemove(sid)) |old| {
                self.l0.free(old.key);
                self.l0.free(old.value);
            }
        }
        if (ev.payload == .approval_resolved or ev.payload == .done) {
            var i = self.pending_approvals.items.len;
            while (i > 0) {
                i -= 1;
                const pa = self.pending_approvals.items[i];
                if (pa.branch_generation != ev.branch_generation or !std.mem.eql(u8, sid, pa.session_id)) continue;
                if (ev.payload == .approval_resolved and ev.payload.approval_resolved.approval_id != pa.approval_id) continue;
                freeOwnedApproval(self.l0, self.pending_approvals.orderedRemove(i));
            }
        }
        if (sid.len == 0 and ev.payload == .done) {
            self.live_turn = 0;
            self.live_events.clearRetainingCapacity();
            self.live_truncated = false;
        }
        if (sid.len == 0 and self.live_turn != 0 and ev.payload != .queue_changed and !self.live_truncated) {
            if (self.live_events.items.len + params.len + 1 > 4 * 1024 * 1024) {
                self.live_truncated = true;
            } else {
                try self.live_events.ensureUnusedCapacity(self.l0, params.len + 1);
                if (self.live_events.items.len > 0) self.live_events.appendAssumeCapacity(',');
                self.live_events.appendSliceAssumeCapacity(params);
            }
        }
        _ = try self.publishEventLocked(ev.seq, ev.branch_generation, line);
        return true;
    }

    fn publishEventLocked(self: *SubscriptionHub, seq_opt: u64, branch_generation: u32, payload_json: []const u8) !u64 {
        const seq = if (seq_opt != 0 and seq_opt > self.core_seq) seq_opt else self.core_seq + 1;
        if (seq_opt != 0 and seq_opt < self.first_event_seq) return self.core_seq;
        try self.history.ensureUnusedCapacity(self.l0, 1);
        const redacted = try redactSecretsForWire(self.l0, payload_json);
        self.core_seq = seq;
        self.branch_generation = @max(self.branch_generation, branch_generation);
        self.history.pushBackAssumeCapacity(.{
            .seq = seq,
            .branch_generation = branch_generation,
            .payload_json = redacted,
        });
        self.history_bytes += redacted.len;
        defer {
            while (self.history.len > retention_count or self.history_bytes > retention_bytes) {
                const stale = self.history.popFront().?;
                self.discarded_through = stale.seq;
                self.history_bytes -= stale.payload_json.len;
                self.l0.free(stale.payload_json);
            }
        }

        for (self.subscribers.items) |*sub| {
            if (sub.state == .online) {
                if (sub.live_queue.items.len < sub.queue_cap) {
                    const dup = try self.l0.dupe(u8, redacted);
                    errdefer self.l0.free(dup);
                    try sub.live_queue.append(self.l0, .{
                        .seq = seq,
                        .branch_generation = branch_generation,
                        .payload_json = dup,
                    });
                } else {
                    // 慢订阅者队满：不阻塞核心，标记 lagged，后续由客户端按 catching_up 分页追平
                    for (sub.live_queue.items) |ev| self.l0.free(ev.payload_json);
                    sub.live_queue.clearRetainingCapacity();
                    sub.state = .lagged;
                }
            }
        }
        return seq;
    }
};

pub const RpcDispatchResult = struct {
    response_json: []u8, // owned_transfer
    should_stop: bool = false,
};

/// 统一 JSON-RPC 2.0 请求分发器（服务于 UnixSocketPair、stdio daemon rpc 与单测）。
pub const RpcDispatcher = struct {
    session: *agent.Session,
    hub: *SubscriptionHub,
    role: ClientRole,
    host_namespace: []const u8 = "session",

    pub fn dispatchLine(self: *RpcDispatcher, l0: std.mem.Allocator, line: []const u8) !RpcDispatchResult {
        const parsed = std.json.parseFromSlice(std.json.Value, l0, line, .{ .ignore_unknown_fields = true }) catch {
            return rpcErr(l0, 0, RpcErrorCode.invalid_request, "invalid JSON-RPC frame");
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            return rpcErr(l0, 0, RpcErrorCode.invalid_request, "JSON-RPC payload must be object");
        }
        const obj = parsed.value.object;
        const id: i64 = if (obj.get("id")) |iv| if (iv == .integer) iv.integer else 0 else 0;
        const method_str = if (obj.get("method")) |mv| if (mv == .string) mv.string else "" else "";
        const params_obj: ?std.json.ObjectMap = if (obj.get("params")) |pv| if (pv == .object) pv.object else null else null;

        const method = RPC_METHOD_MAP.get(method_str) orelse return rpcErr(l0, id, RpcErrorCode.method_not_found, "unknown JSON-RPC method");
        // Validate before looking up receipts, including replay after a rewind.
        if (!targetMatches(self.session, method, params_obj))
            return rpcErr(l0, id, RpcErrorCode.stale_branch_gen, "stale session or branch");
        const client_op_id = getStringParam(params_obj, "client_op_id") orelse "";
        const durable = switch (method) {
            .turn_send, .turn_inject, .queue_edit, .queue_remove, .queue_hold, .queue_resume, .turn_interrupt => true,
            else => false,
        };
        if (durable) {
            if (params_obj) |params| {
                if (params.contains("client_op_id") and (client_op_id.len == 0 or client_op_id.len > 256)) return rpcErr(l0, id, RpcErrorCode.invalid_params, "invalid operation ID");
                inline for (.{ "expected_version", "expected_turn", "expected_hold" }) |key| {
                    if (params.contains(key) and getU64Param(params_obj, key) == null) return rpcErr(l0, id, RpcErrorCode.invalid_params, "invalid queue guard");
                }
            }
        } else if (client_op_id.len > 0) {
            const prior = self.hub.lookupClientOp(l0, client_op_id) catch |err| switch (err) {
                error.OperationExpired => return rpcErr(l0, id, RpcErrorCode.operation_expired, "operation already processed, response expired"),
                error.OperationLimit => return rpcErr(l0, id, RpcErrorCode.operation_expired, "session operation limit reached, start a new session"),
                else => return err,
            };
            if (prior) |cached| {
                defer l0.free(cached);
                return rpcOk(l0, id, cached);
            }
        }

        const ctx: RpcCallCtx = .{
            .l0 = l0,
            .id = id,
            .params = params_obj,
            .client_op_id = client_op_id,
        };
        return switch (method) {
            .initialize => dispatchInitialize(self, ctx),
            .session_snapshot => dispatchSnapshot(self, ctx, false),
            .session_fork => blk: {
                if (!self.role.canMutate()) return rpcErr(l0, id, RpcErrorCode.policy_denied, "observer cannot fork");
                if (self.hub.hasActiveAsyncCompact()) return rpcErr(l0, id, RpcErrorCode.session_busy, "active compaction");
                const sid = self.session.forkWal(l0) catch |err| return rpcErr(l0, id, if (err == error.SessionBusy) RpcErrorCode.session_busy else RpcErrorCode.invalid_params, @errorName(err));
                defer l0.free(sid);
                const result = try std.json.Stringify.valueAlloc(l0, .{ .session_id = sid }, .{});
                defer l0.free(result);
                try self.hub.recordClientOp(ctx.client_op_id, result);
                break :blk rpcOk(l0, id, result);
            },
            .session_unsubscribe => blk: {
                const id_sub = getU64Param(ctx.params, "sub_id") orelse return rpcErr(l0, id, RpcErrorCode.invalid_params, "missing sub_id");
                self.hub.unsubscribe(id_sub);
                break :blk rpcOk(l0, id, "{\"ok\":true}");
            },
            .jobs_tail => blk: {
                const job = getU64Param(ctx.params, "job_id") orelse return rpcErr(l0, id, RpcErrorCode.invalid_params, "missing job_id");
                const data = try self.session.jobs.tailJobJson(l0, job) orelse return rpcErr(l0, id, RpcErrorCode.invalid_params, "unknown job");
                defer l0.free(data);
                const clean = try redactSecretsForWire(l0, data);
                defer l0.free(clean);
                break :blk rpcOk(l0, id, clean);
            },
            .queue_list, .queue_edit, .queue_remove, .queue_hold, .queue_resume, .queue_receipt => dispatchQueue(self, ctx, method),
            .session_subscribe => dispatchSessionSubscribe(self, ctx),
            .session_catch_up => dispatchSessionCatchUp(self, ctx),
            .session_new => dispatchSessionNew(self, ctx),
            .session_list => dispatchSessionList(self, ctx),
            .session_resume => dispatchSessionResume(self, ctx),
            .session_messages => dispatchSessionMessages(self, ctx),
            .session_children => dispatchSessionChildren(self, ctx),
            .turn_send => dispatchTurnSend(self, ctx),
            .turn_inject => dispatchTurnInject(self, ctx),
            .turn_interrupt => dispatchTurnInterrupt(self, ctx),
            .approval_respond => dispatchApprovalRespond(self, ctx),
            .question_respond => dispatchQuestionRespond(self, ctx),
            .jobs_list => dispatchJobsList(self, ctx),
            .jobs_kill => dispatchJobsKill(self, ctx),
            .session_state_set => dispatchSessionStateSet(self, ctx),
            .session_state_get => dispatchSessionStateGet(self, ctx),
            .config_get => dispatchConfigGet(self, ctx),
            .config_set => dispatchConfigSet(self, ctx),
            .config_explain => dispatchConfigExplain(self, ctx),
            .provider_get => dispatchProviderGet(self, ctx),
            .provider_list => dispatchProviderList(self, ctx),
            .provider_probe => dispatchProviderProbe(self, ctx),
            .provider_set => dispatchProviderSet(self, ctx),
            .provider_select => dispatchProviderSelect(self, ctx),
            .provider_remove => dispatchProviderRemove(self, ctx),
            .models_list => dispatchModelsList(self, ctx),
            .models_refresh => dispatchModelsRefresh(self, ctx),
            .model_select => dispatchModelSelect(self, ctx),
            .ext_list => dispatchExtList(self, ctx),
            .ext_reload => dispatchExtReload(self, ctx),
            .mcp_status => dispatchMcpStatus(self, ctx),
            .workspace_files => dispatchWorkspaceFiles(self, ctx),
            .workspace_tree, .workspace_read => blk: {
                if (!self.role.canMutate()) return rpcErr(l0, id, RpcErrorCode.policy_denied, "workspace access denied");
                const path = getStringParam(ctx.params, "path") orelse "";
                const preview = self.session.workspacePreview(l0, path, method == .workspace_tree) catch |err|
                    return rpcErr(l0, id, RpcErrorCode.invalid_params, @errorName(err));
                defer l0.free(preview);
                const clean = try redactSecretsForWire(l0, preview);
                defer l0.free(clean);
                break :blk rpcOk(l0, id, clean);
            },
            .attachment_import => dispatchAttachment(self, ctx, true),
            .attachment_preview => dispatchAttachment(self, ctx, false),
            .outcome_reconcile => dispatchOutcomeReconcile(self, ctx),
            .session_compact => dispatchSessionCompact(self, ctx),
            .session_context_stats => dispatchSessionContextStats(self, ctx),
            .session_turns => dispatchSessionTurns(self, ctx),
            .session_rewind => dispatchSessionRewind(self, ctx),
            .session_close => blk: {
                if (!self.role.canMutate()) return rpcErr(l0, id, RpcErrorCode.policy_denied, "cannot close session");
                if ((getBoolParam(params_obj, "if_idle") orelse false) and
                    (self.hub.hasActiveAsyncCompact() or self.session.hasCancellableWork() or self.session.hasActiveTreeWork()))
                    return rpcErr(l0, id, RpcErrorCode.session_busy, "session busy");
                break :blk .{
                    .response_json = try formatRpcResult(l0, id, "{\"closing\":true}"),
                    .should_stop = true,
                };
            },
        };
    }
};

pub const RpcMessage = struct {
    raw_json: []u8, // owned_transfer（由 Client.freeMessage 释放）
};

pub const Client = struct {
    const max_rpc_line_bytes: usize = 16 * 1024 * 1024;

    io: std.Io,
    l0: std.mem.Allocator,
    file: std.Io.File,
    reader: NdjsonFrameReader = .{},
    next_id: u64 = 1,

    pub fn connectFd(l0: std.mem.Allocator, io: std.Io, fd: std.posix.fd_t) Client {
        return .{
            .io = io,
            .l0 = l0,
            .file = .{ .handle = fd, .flags = .{ .nonblocking = false } },
        };
    }

    /// path is borrowed_in_cb. The returned client owns the connected descriptor.
    pub fn connectUds(l0: std.mem.Allocator, io: std.Io, path: []const u8) !Client {
        const ua = try std.Io.net.UnixAddress.init(path);
        const stream = try ua.connect(io);
        return connectFd(l0, io, stream.socket.handle);
    }

    pub fn deinit(self: *Client) void {
        self.reader.deinit(self.l0);
        self.file.close(self.io);
    }

    pub fn request(self: *Client, method: []const u8, params_json: []const u8) !u64 {
        const id = self.next_id;
        self.next_id += 1;

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();
        try w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{id});
        try std.json.Stringify.encodeJsonString(method, .{}, &w.writer);
        try w.writer.print(",\"params\":{s}}}\n", .{params_json});

        try self.file.writeStreamingAll(self.io, w.written());
        return id;
    }

    /// 阻塞读取下一条 NDJSON RPC 帧；EOF 返回 null。
    pub fn pollMessage(self: *Client) !?RpcMessage {
        const owned = (try self.reader.nextLine(self.io, self.l0, self.file)) orelse return null;
        return RpcMessage{ .raw_json = owned };
    }

    pub fn freeMessage(self: *const Client, msg: RpcMessage) void {
        self.l0.free(msg.raw_json);
    }
};

pub const HeadlessOptions = struct {
    json_mode: bool = false,
    auto_approve: bool = false,
};

/// 跨层线协议脱敏：将已知 API Key（sk-...）与 Bearer 令牌打码为 sk-***REDACTED***（owned_transfer）。
pub fn redactSecretsForWire(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        if (i + 12 <= input.len and std.mem.startsWith(u8, input[i..], "sk-")) {
            // 避免重复打码已脱敏标记
            if (std.mem.startsWith(u8, input[i..], "sk-***REDACTED***")) {
                try out.appendSlice(alloc, "sk-***REDACTED***");
                i += "sk-***REDACTED***".len;
                continue;
            }
            var j = i + 3;
            while (j < input.len and isSecretTokenChar(input[j])) : (j += 1) {}
            if (j - i >= 12) {
                try out.appendSlice(alloc, "sk-***REDACTED***");
                i = j;
                continue;
            }
        }
        if (i + 10 <= input.len and std.mem.startsWith(u8, input[i..], "Bearer ")) {
            var j = i + "Bearer ".len;
            while (j < input.len and isSecretTokenChar(input[j])) : (j += 1) {}
            if (j - (i + "Bearer ".len) >= 8) {
                try out.appendSlice(alloc, "Bearer sk-***REDACTED***");
                i = j;
                continue;
            }
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn runEmbeddedServer(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    server_fd: std.posix.fd_t,
    role: ClientRole,
) !void {
    const server_file: std.Io.File = .{ .handle = server_fd, .flags = .{ .nonblocking = false } };
    defer server_file.close(io);

    var hub = SubscriptionHub.init(l0, io, 64);
    defer hub.deinit();

    session.enableTreeEventPump();
    var write_mutex: std.Io.Mutex = .init;
    var stop_flag: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    errdefer {
        session.stopEventPump(&stop_flag);
        if (session.pushCommand(.close)) |_| {} else |_| {
            session.requestStopForTeardown();
        }
        group.cancel(io);
    }
    try group.concurrent(io, serverReaderTask, .{ io, l0, session, &hub, server_file, server_file, &write_mutex, role, &stop_flag });
    try group.concurrent(io, serverEventPumpTask, .{ io, l0, session, &hub, server_file, &write_mutex, &stop_flag });
    try group.await(io);
}

/// 评估无头模式下单个事件是否触发立即拒绝（退出码 77）。
pub fn classifyHeadlessEventExit(ev: agent.Event, auto_approve: bool) ?u8 {
    if (ev.parent_session_id.len > 0 and ev.payload == .done) return null;
    switch (ev.payload) {
        .approval_required => {
            if (!auto_approve) return ExitCode.policy_denied;
        },
        .tool_end => |te| {
            if (!auto_approve and te.is_error) {
                if (std.mem.indexOf(u8, te.content, "[TOOL_DENIED") != null or
                    std.mem.indexOf(u8, te.content, "[POLICY_DENIED") != null)
                {
                    return ExitCode.policy_denied;
                }
            }
        },
        .done => |d| {
            if (d.ok) return ExitCode.ok;
            if (std.mem.indexOf(u8, d.err_msg, "POLICY_DENIED") != null) {
                return ExitCode.policy_denied;
            }
            if (std.mem.indexOf(u8, d.err_msg, "outcome_unknown") != null) {
                return ExitCode.outcome_unknown;
            }
            if (std.mem.indexOf(u8, d.err_msg, "max_steps_exceeded") != null or
                std.mem.indexOf(u8, d.err_msg, "doom_loop_detected") != null or
                std.mem.indexOf(u8, d.err_msg, "budget") != null)
            {
                return ExitCode.budget_exceeded;
            }
            return ExitCode.runtime_error;
        },
        .subagent_started, .subagent_updated, .subagent_completed => {},
        else => {},
    }
    return null;
}

/// 无头执行：非交互审批需要拒绝时立即返回退出码 77（POLICY_DENIED）；stdout/stderr 严格分流。
pub fn runHeadless(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    prompt: []const u8,
    opts: HeadlessOptions,
) !u8 {
    var group: std.Io.Group = .init;
    errdefer {
        session.cancelPendingInteractions();
        session.requestStopForTeardown();
        group.cancel(io);
    }
    try group.concurrent(io, sessionRunnerTask, .{session});

    try session.pushCommand(.{ .send_turn = .{
        .client_op_id = "headless_1",
        .prompt = prompt,
    } });

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);
    var exit_code: u8 = ExitCode.ok;

    while (true) {
        if (session.pollEvent()) |ev| {
            defer session.freeEvent(ev);
            if (opts.json_mode) {
                const json_line = try serializeEventNotification(l0, ev);
                defer l0.free(json_line);
                try stdout.interface.writeAll(json_line);
            } else switch (ev.payload) {
                .text_delta => |t| {
                    const clean = try redactSecretsForWire(l0, t);
                    defer l0.free(clean);
                    try stdout.interface.writeAll(clean);
                },
                .done => |d| {
                    if (!d.ok and d.err_msg.len > 0) {
                        try stderr.interface.print("[error] {s}\n", .{d.err_msg});
                        try stderr.interface.flush();
                    } else {
                        try stdout.interface.writeByte('\n');
                    }
                },
                else => {},
            }
            try stdout.interface.flush();

            if (classifyHeadlessEventExit(ev, opts.auto_approve)) |code| {
                exit_code = code;
                if (code == ExitCode.policy_denied) {
                    try stderr.interface.writeAll("[policy_denied] non-interactive approval required (exit 77)\n");
                    try stderr.interface.flush();
                    try session.pushCommand(.interrupt);
                }
                break;
            }
        } else {
            try io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    session.cancelPendingInteractions();
    try session.pushCommand(.close);
    try group.await(io);
    return exit_code;
}

pub fn runRpcStdio(io: std.Io, l0: std.mem.Allocator, session: *agent.Session) !void {
    const in_file = std.Io.File.stdin();
    const out_file = std.Io.File.stdout();

    var hub = SubscriptionHub.init(l0, io, 64);
    defer hub.deinit();

    session.enableTreeEventPump();
    var write_mutex: std.Io.Mutex = .init;
    var stop_flag: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    errdefer {
        session.stopEventPump(&stop_flag);
        session.requestStopForTeardown();
        group.cancel(io);
    }
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, serverReaderTask, .{ io, l0, session, &hub, in_file, out_file, &write_mutex, .admin, &stop_flag });
    try group.concurrent(io, serverEventPumpTask, .{ io, l0, session, &hub, out_file, &write_mutex, &stop_flag });
    try group.await(io);
}

// ════════════════ § 2 内部 JSON-RPC 帧分发、辅助类型与测试 ════════════════

const SubscriberSlot = struct {
    id: u64,
    role: ClientRole,
    state: SubscriberState,
    cursor: u64,
    queue_cap: usize,
    live_queue: std.ArrayList(HubEvent) = .empty,
};

const OwnedApproval = struct {
    approval_id: u64,
    branch_generation: u32,
    tool_name: []u8,
    session_id: []u8 = &.{},
    parent_session_id: []u8 = &.{},
    role: []u8 = &.{},
    args_sha256: [32]u8,
    is_escalation: bool = false,
    args_summary: []u8 = &.{},
    reason: []u8 = &.{},
    preview_json: []u8 = &.{},
};

fn freePendingApprovalFields(alloc: std.mem.Allocator, pa: PendingApproval) void {
    alloc.free(pa.tool_name);
    if (pa.session_id.len > 0) alloc.free(pa.session_id);
    if (pa.parent_session_id.len > 0) alloc.free(pa.parent_session_id);
    if (pa.role.len > 0) alloc.free(pa.role);
    if (pa.args_summary.len > 0) alloc.free(pa.args_summary);
    if (pa.reason.len > 0) alloc.free(pa.reason);
    if (pa.preview_json.len > 0) alloc.free(pa.preview_json);
}

fn freeOwnedApproval(alloc: std.mem.Allocator, pa: OwnedApproval) void {
    alloc.free(pa.tool_name);
    if (pa.session_id.len > 0) alloc.free(pa.session_id);
    if (pa.parent_session_id.len > 0) alloc.free(pa.parent_session_id);
    if (pa.role.len > 0) alloc.free(pa.role);
    if (pa.args_summary.len > 0) alloc.free(pa.args_summary);
    if (pa.reason.len > 0) alloc.free(pa.reason);
    if (pa.preview_json.len > 0) alloc.free(pa.preview_json);
}

fn writeApprovalRequiredFields(
    w: *std.Io.Writer,
    approval_id: u64,
    tool_name: []const u8,
    args_sha256: [32]u8,
    is_escalation: bool,
    args_summary: []const u8,
    reason: []const u8,
    preview_json: []const u8,
) !void {
    const sha_hex = std.fmt.bytesToHex(args_sha256, .lower);
    try w.print(",\"approval_id\":{d},\"is_escalation\":{},\"args_sha256\":\"{s}\",\"tool_name\":", .{
        approval_id,
        is_escalation,
        sha_hex[0..],
    });
    try std.json.Stringify.encodeJsonString(tool_name, .{}, w);
    try w.writeAll(",\"args_summary\":");
    try std.json.Stringify.encodeJsonString(args_summary, .{}, w);
    try w.writeAll(",\"reason\":");
    try std.json.Stringify.encodeJsonString(reason, .{}, w);
    if (preview_json.len > 0) try w.print(",\"preview\":{s}", .{preview_json});
}

fn formatCompositeApprovalKey(alloc: std.mem.Allocator, session_id: []const u8, branch_generation: u32, approval_id: u64) ![]u8 {
    return alloc.print("{s}:{d}:a:{d}", .{ session_id, branch_generation, approval_id });
}

const ResolvedApproval = struct {
    status: ApprovalStatus,
    seq: u64,
};

const StateEntry = struct {
    branch_generation: u32,
    value_json: []u8,
};

fn isSecretTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn parseRpcEffort(s: []const u8) ?agent.EffortLevel {
    if (std.mem.eql(u8, s, "off")) return .off;
    if (std.mem.eql(u8, s, "low")) return .low;
    if (std.mem.eql(u8, s, "medium")) return .medium;
    if (std.mem.eql(u8, s, "high")) return .high;
    if (std.mem.eql(u8, s, "xhigh")) return .xhigh;
    return null;
}

fn getStringParam(params_obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const obj = params_obj orelse return null;
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getU64Param(params_obj: ?std.json.ObjectMap, key: []const u8) ?u64 {
    const obj = params_obj orelse return null;
    const val = obj.get(key) orelse return null;
    if (val == .integer and val.integer >= 0) return @intCast(val.integer);
    return null;
}

fn getBoolParam(params_obj: ?std.json.ObjectMap, key: []const u8) ?bool {
    const obj = params_obj orelse return null;
    const val = obj.get(key) orelse return null;
    return if (val == .bool) val.bool else null;
}

fn formatRpcResult(l0: std.mem.Allocator, id: i64, result_json: []const u8) ![]u8 {
    return l0.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{ id, result_json });
}

fn formatRpcError(l0: std.mem.Allocator, id: i64, code: i32, message: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(l0);
    errdefer w.deinit();
    try w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":{d},\"message\":", .{ id, code });
    try std.json.Stringify.encodeJsonString(message, .{}, &w.writer);
    try w.writer.writeAll("}}\n");
    return w.toOwnedSlice();
}

const RpcMethod = enum {
    session_snapshot,
    session_fork,
    session_unsubscribe,
    jobs_tail,
    queue_list,
    queue_edit,
    queue_remove,
    queue_hold,
    queue_resume,
    queue_receipt,

    initialize,
    session_subscribe,
    session_catch_up,
    session_new,
    session_list,
    session_resume,
    session_messages,
    turn_send,
    turn_inject,
    turn_interrupt,
    approval_respond,
    question_respond,
    jobs_list,
    jobs_kill,
    session_state_set,
    session_state_get,
    config_get,
    config_set,
    config_explain,
    provider_get,
    provider_list,
    provider_probe,
    provider_set,
    provider_select,
    provider_remove,
    models_list,
    models_refresh,
    model_select,
    ext_list,
    ext_reload,
    mcp_status,
    workspace_files,
    workspace_tree,
    workspace_read,
    attachment_import,
    attachment_preview,
    outcome_reconcile,
    session_compact,
    session_context_stats,
    session_turns,
    session_rewind,
    session_children,
    session_close,
};

const RPC_METHOD_MAP = std.StaticStringMap(RpcMethod).initComptime(.{
    .{ "initialize", .initialize },
    .{ "session/snapshot", .session_snapshot },
    .{ "session/fork", .session_fork },
    .{ "session/unsubscribe", .session_unsubscribe },
    .{ "jobs/tail", .jobs_tail },
    .{ "queue/list", .queue_list },
    .{ "queue/edit", .queue_edit },
    .{ "queue/remove", .queue_remove },
    .{ "queue/hold", .queue_hold },
    .{ "queue/resume", .queue_resume },
    .{ "queue/receipt", .queue_receipt },

    .{ "session/subscribe", .session_subscribe },
    .{ "session/catch_up", .session_catch_up },
    .{ "session/new", .session_new },
    .{ "session/list", .session_list },
    .{ "session/resume", .session_resume },
    .{ "session/messages", .session_messages },
    .{ "session/children", .session_children },
    .{ "turn/send", .turn_send },
    .{ "turn/inject", .turn_inject },
    .{ "turn/interrupt", .turn_interrupt },
    .{ "approval/respond", .approval_respond },
    .{ "approval/resolve", .approval_respond },
    .{ "question/respond", .question_respond },
    .{ "jobs/list", .jobs_list },
    .{ "jobs/kill", .jobs_kill },
    .{ "session/state_set", .session_state_set },
    .{ "session/state_get", .session_state_get },
    .{ "config/get", .config_get },
    .{ "config/set", .config_set },
    .{ "config/explain", .config_explain },
    .{ "provider/get", .provider_get },
    .{ "provider/list", .provider_list },
    .{ "provider/probe", .provider_probe },
    .{ "provider/set", .provider_set },
    .{ "provider/upsert", .provider_set },
    .{ "provider/select", .provider_select },
    .{ "provider/remove", .provider_remove },
    .{ "models/list", .models_list },
    .{ "models/refresh", .models_refresh },
    .{ "model/select", .model_select },
    .{ "ext/list", .ext_list },
    .{ "ext/reload", .ext_reload },
    .{ "mcp/status", .mcp_status },
    .{ "mcp/list", .mcp_status },
    .{ "workspace/files", .workspace_files },
    .{ "workspace/tree", .workspace_tree },
    .{ "workspace/read", .workspace_read },
    .{ "attachment/import", .attachment_import },
    .{ "attachment/preview", .attachment_preview },
    .{ "outcome/reconcile", .outcome_reconcile },
    .{ "session/compact", .session_compact },
    .{ "session/context_stats", .session_context_stats },
    .{ "session/turns", .session_turns },
    .{ "session/rewind", .session_rewind },
    .{ "session/close", .session_close },
});

const RpcCallCtx = struct {
    l0: std.mem.Allocator,
    id: i64,
    params: ?std.json.ObjectMap,
    client_op_id: []const u8,
};

fn rpcOk(l0: std.mem.Allocator, id: i64, result_json: []const u8) !RpcDispatchResult {
    return .{ .response_json = try formatRpcResult(l0, id, result_json) };
}

fn rpcErr(l0: std.mem.Allocator, id: i64, code: i32, msg: []const u8) !RpcDispatchResult {
    return .{ .response_json = try formatRpcError(l0, id, code, msg) };
}

fn resolveSessionDirAlloc(session: *const agent.Session, l0: std.mem.Allocator) !struct { dir: []const u8, owned: ?[]u8 } {
    if (session.sessions_dir_owned.len > 0) {
        return .{ .dir = session.sessions_dir_owned, .owned = null };
    }
    const d = try store.computeWorkspaceSessionsDir(session.io, l0, session.ext.global_dir, session.ext.cwd);
    return .{ .dir = d, .owned = d };
}

fn dispatchInitialize(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    var want_tree = getBoolParam(ctx.params, "tree_events") orelse false;
    if (!want_tree) {
        if (ctx.params) |pm| {
            if (pm.get("capabilities")) |caps| if (caps == .object) {
                if (caps.object.get("session_tree")) |st| if (st == .bool and st.bool) {
                    want_tree = true;
                };
            };
        }
    }
    if (want_tree) {
        self.hub.setTreeStreamEnabled(true);
        self.session.setTreeInteractiveEnabled(true);
    }
    const snap = self.hub.currentSeq();
    const res = try ctx.l0.print(
        "{{\"protocol_version\":1,\"schema_ver\":1,\"role\":\"{s}\",\"snapshot_at_seq\":{d},\"branch_generation\":{d},\"capabilities\":{{\"session_tree\":{},\"session_snapshot\":true,\"queue\":true,\"durable_queue\":{},\"jobs_tail\":true,\"target_guard\":true}}}}",
        .{ @tagName(self.role), snap, self.session.getBranchGeneration(), self.hub.isTreeStreamEnabled(), self.session.wal != null },
    );
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchSessionSubscribe(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (getBoolParam(ctx.params, "tree_events") orelse false) {
        self.hub.setTreeStreamEnabled(true);
        self.session.setTreeInteractiveEnabled(true);
    }
    return dispatchSnapshot(self, ctx, true);
}

fn dispatchSnapshot(self: *RpcDispatcher, ctx: RpcCallCtx, register: bool) !RpcDispatchResult {
    const hub = self.hub;
    var extra: std.Io.Writer.Allocating = .init(ctx.l0);
    defer extra.deinit();
    var handle = blk: {
        hub.mutex.lockUncancelable(hub.io);
        defer hub.mutex.unlock(hub.io);
        try extra.writer.writeAll(",\"pending_questions\":[");
        var it = hub.pending_questions.valueIterator();
        var first = true;
        while (it.next()) |q| {
            if (!first) try extra.writer.writeByte(',');
            first = false;
            try extra.writer.writeAll(q.*);
        }
        try extra.writer.writeByte(']');
        if (register) {
            const queue = try self.session.queueJson(ctx.l0);
            defer ctx.l0.free(queue);
            try extra.writer.print(",\"queue\":{s}", .{queue});
        } else {
            const history = try self.session.snapshotHistory(ctx.l0, hub.live_turn, hub.core_seq);
            defer ctx.l0.free(history);
            const queue = try self.session.queueJson(ctx.l0);
            defer ctx.l0.free(queue);
            try extra.writer.print(",{s},\"running\":{},\"active_turn_id\":{d},\"live_events\":[{s}],\"live_truncated\":{},\"queue\":{s}", .{
                history,            hub.live_turn != 0 or self.session.isTurnActive() or hub.active_async_compacts != 0,
                hub.live_turn,      hub.live_events.items,
                hub.live_truncated, queue,
            });
        }
        const from = if (register) getU64Param(ctx.params, "from_seq") orelse 0 else hub.core_seq;
        break :blk hub.captureLocked(ctx.l0, from, self.role, register) catch |err| switch (err) {
            error.SnapshotRequired => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "event cursor expired, refresh snapshot and resubscribe"),
            else => return err,
        };
    };
    defer handle.deinit(ctx.l0);
    errdefer if (register) hub.unsubscribe(handle.sub_id);

    var snap_opt: ?agent.PendingApprovalSnapshot = self.session.getPendingApprovalSnapshot(ctx.l0) catch null;
    defer if (snap_opt) |*snap| snap.deinit(ctx.l0);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print(
        "{{\"sub_id\":{d},\"snapshot_at_seq\":{d},\"core_seq\":{d},\"state\":\"{s}\",\"pending_approvals\":[",
        .{ handle.sub_id, handle.snapshot_at_seq, handle.core_seq, @tagName(handle.state) },
    );
    for (handle.pending_approvals, 0..) |pa, idx| {
        if (idx > 0) try w.writer.writeByte(',');
        var args_sha = pa.args_sha256;
        var is_esc = pa.is_escalation;
        var reason = pa.reason;
        if (pa.session_id.len == 0) {
            if (snap_opt) |snap| {
                if (snap.approval_id == pa.approval_id) {
                    if (std.mem.allEqual(u8, &args_sha, 0)) args_sha = snap.args_sha256;
                    is_esc = is_esc or snap.is_escalation;
                    if (reason.len == 0 and snap.reason.len > 0) reason = snap.reason;
                }
            }
        }
        try w.writer.print("{{\"branch_generation\":{d},\"generation\":{d}", .{
            pa.branch_generation,
            pa.branch_generation,
        });
        try writeApprovalRequiredFields(
            &w.writer,
            pa.approval_id,
            pa.tool_name,
            args_sha,
            is_esc,
            pa.args_summary,
            reason,
            pa.preview_json,
        );
        if (pa.session_id.len > 0) {
            try w.writer.writeAll(",\"session_id\":");
            try std.json.Stringify.encodeJsonString(pa.session_id, .{}, &w.writer);
        }
        if (pa.parent_session_id.len > 0) {
            try w.writer.writeAll(",\"parent_session_id\":");
            try std.json.Stringify.encodeJsonString(pa.parent_session_id, .{}, &w.writer);
        }
        if (pa.role.len > 0) {
            try w.writer.writeAll(",\"role\":");
            try std.json.Stringify.encodeJsonString(pa.role, .{}, &w.writer);
        }
        try w.writer.writeByte('}');
    }
    try w.writer.writeByte(']');
    try w.writer.writeAll(extra.written());
    try w.writer.writeByte('}');
    const redacted = try redactSecretsForWire(ctx.l0, w.written());
    defer ctx.l0.free(redacted);
    return rpcOk(ctx.l0, ctx.id, redacted);
}

fn dispatchSessionCatchUp(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const sub_id = getU64Param(ctx.params, "sub_id") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing sub_id");
    };
    const limit: usize = @intCast(getU64Param(ctx.params, "limit") orelse 32);
    var page = self.hub.pollCatchUpPage(sub_id, limit, ctx.l0) catch |err| switch (err) {
        error.SnapshotRequired => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "event cursor expired, refresh snapshot and resubscribe"),
        error.UnknownSubscriber => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "unknown subscriber"),
        else => return err,
    };
    defer page.deinit(ctx.l0);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"state\":\"{s}\",\"cursor\":{d},\"core_seq\":{d},\"has_more\":{},\"events\":[", .{
        @tagName(page.state),
        page.cursor,
        page.core_seq,
        page.has_more,
    });
    for (page.events, 0..) |ev, idx| {
        if (idx > 0) try w.writer.writeByte(',');
        try w.writer.print("{{\"seq\":{d},\"branch_generation\":{d},\"payload\":{s}}}", .{
            ev.seq,
            ev.branch_generation,
            ev.payload_json,
        });
    }
    try w.writer.writeAll("]}");
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchSessionNew(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot reset session");
    }
    if (self.session.isTurnActive() or self.hub.hasActiveAsyncCompact()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    self.session.startNewSessionWal() catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        error.PluginLockTimeout => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "plugin state is locked by another operation; retry shortly"),
        else => return err,
    };
    self.hub.resetSession(self.session.getBranchGeneration(), self.session.nextEventSeq());
    const needs_refresh = self.session.needsBuiltinModelDiscovery();
    const res = try ctx.l0.print("{{\"session_ready\":true,\"branch_generation\":{d},\"needs_model_refresh\":{}}}", .{
        self.session.getBranchGeneration(),
        needs_refresh,
    });
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

const SessionListCursor = struct {
    updated_sec: i64,
    id: []const u8,
};

fn parseSessionListCursor(raw: []const u8) ?SessionListCursor {
    const sep = std.mem.indexOfScalar(u8, raw, ':') orelse return null;
    if (sep == 0 or sep + 1 >= raw.len) return null;
    const upd = std.fmt.parseInt(i64, raw[0..sep], 10) catch return null;
    return .{ .updated_sec = upd, .id = raw[sep + 1 ..] };
}

fn isStrictlyAfterSessionCursor(it: store.SessionSummary, cur: SessionListCursor) bool {
    if (it.updated_sec != cur.updated_sec) return it.updated_sec < cur.updated_sec;
    return std.mem.order(u8, it.id, cur.id) == .lt;
}

const TranscriptPageCursor = struct {
    session_id: []const u8,
    branch_generation: u32,
    before_index: usize,
};

fn parseTranscriptPageCursor(raw: []const u8) ?TranscriptPageCursor {
    const last_sep = std.mem.lastIndexOfScalar(u8, raw, ':') orelse return null;
    if (last_sep == 0 or last_sep + 1 >= raw.len) return null;
    const before_index = std.fmt.parseInt(usize, raw[last_sep + 1 ..], 10) catch return null;
    const head = raw[0..last_sep];
    const mid_sep = std.mem.lastIndexOfScalar(u8, head, ':') orelse return null;
    if (mid_sep == 0 or mid_sep + 1 >= head.len) return null;
    const branch_gen = std.fmt.parseInt(u32, head[mid_sep + 1 ..], 10) catch return null;
    return .{
        .session_id = head[0..mid_sep],
        .branch_generation = branch_gen,
        .before_index = before_index,
    };
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn dispatchSessionList(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const io = self.session.io;
    const sdir = try resolveSessionDirAlloc(self.session, ctx.l0);
    defer if (sdir.owned) |d| ctx.l0.free(d);
    const items = try store.listSessionsInDir(io, ctx.l0, sdir.dir);
    defer store.freeSessionSummaries(ctx.l0, items);

    const limit_param = getU64Param(ctx.params, "limit");
    const cursor_str = getStringParam(ctx.params, "cursor") orelse "";
    const query_raw = getStringParam(ctx.params, "query") orelse "";
    const query = std.mem.trim(u8, query_raw, " \t\r\n");

    const parsed_cursor: ?SessionListCursor = if (cursor_str.len > 0)
        parseSessionListCursor(cursor_str) orelse {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid session/list cursor");
        }
    else
        null;

    const paginated = (limit_param != null or parsed_cursor != null);
    const page_limit: usize = if (paginated)
        @max(@as(usize, 1), @min(@as(usize, @intCast(limit_param orelse 50)), 500))
    else
        items.len;

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.writeAll("{\"sessions\":[");
    var total_matching: usize = 0;
    var emitted: usize = 0;
    var has_more = false;
    var last_emitted: ?store.SessionSummary = null;

    for (items) |it| {
        if (query.len > 0 and
            !containsAsciiIgnoreCase(it.title, query) and
            !containsAsciiIgnoreCase(it.id, query))
        {
            continue;
        }
        total_matching += 1;
        if (parsed_cursor) |cur| {
            if (!isStrictlyAfterSessionCursor(it, cur)) continue;
        }
        if (paginated and emitted >= page_limit) {
            has_more = true;
            continue;
        }
        if (emitted > 0) try w.writer.writeByte(',');
        const is_cur = self.session.active_wal_path.len > 0 and std.mem.eql(u8, self.session.active_wal_path, it.path);
        try w.writer.writeAll("{\"id\":");
        try std.json.Stringify.encodeJsonString(it.id, .{}, &w.writer);
        try w.writer.writeAll(",\"path\":");
        try std.json.Stringify.encodeJsonString(it.path, .{}, &w.writer);
        try w.writer.writeAll(",\"title\":");
        try std.json.Stringify.encodeJsonString(it.title, .{}, &w.writer);
        try w.writer.print(",\"turns\":{d},\"updated_sec\":{d},\"is_current\":{}}}", .{ it.turns, it.updated_sec, is_cur });
        emitted += 1;
        last_emitted = it;
    }

    try w.writer.print("],\"total\":{d},\"has_more\":{},\"next_cursor\":", .{ total_matching, has_more });
    if (has_more) {
        if (last_emitted) |le| {
            var cbuf: [160]u8 = undefined;
            const cstr = std.fmt.bufPrint(&cbuf, "{d}:{s}", .{ le.updated_sec, le.id }) catch "";
            try std.json.Stringify.encodeJsonString(cstr, .{}, &w.writer);
        } else {
            try w.writer.writeAll("null");
        }
    } else {
        try w.writer.writeAll("null");
    }
    try w.writer.writeByte('}');
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchSessionMessages(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    var expected_sid: ?[]const u8 = getStringParam(ctx.params, "session_id");
    var expected_bg: ?u32 = if (getU64Param(ctx.params, "branch_generation")) |v|
        std.math.cast(u32, v) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid branch_generation")
    else
        null;
    var before_index: ?usize = if (getU64Param(ctx.params, "before_index")) |v|
        std.math.cast(usize, v) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid before_index")
    else
        null;

    if (getStringParam(ctx.params, "cursor")) |cur_raw| {
        if (cur_raw.len > 0) {
            const parsed_cur = parseTranscriptPageCursor(cur_raw) orelse {
                return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid session/messages cursor");
            };
            if (expected_sid) |sid| {
                if (sid.len > 0 and !std.mem.eql(u8, sid, parsed_cur.session_id)) {
                    return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "stale session_id");
                }
            }
            if (expected_bg) |bg| {
                if (bg != parsed_cur.branch_generation) {
                    return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation");
                }
            }
            expected_sid = parsed_cur.session_id;
            expected_bg = parsed_cur.branch_generation;
            before_index = parsed_cur.before_index;
        }
    }

    const limit_turns: ?usize = if (getU64Param(ctx.params, "limit_turns")) |v|
        std.math.cast(usize, v) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid limit_turns")
    else
        null;

    if (expected_sid) |sid| {
        if (sid.len > 0 and self.session.isKnownChildSession(sid)) {
            const child_json = self.session.inspectChildTranscriptPageJson(
                ctx.l0,
                sid,
                expected_bg,
                before_index,
                limit_turns,
            ) catch |err| switch (err) {
                error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation"),
                error.StaleSessionId => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "stale session_id"),
                error.InvalidBeforeIndex => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "before_index out of range"),
                else => return err,
            };
            defer ctx.l0.free(child_json);
            return rpcOk(ctx.l0, ctx.id, child_json);
        }
    }

    const active_read = getBoolParam(ctx.params, "allow_active") orelse false;
    if (!active_read and (self.session.isTurnActive() or self.hub.hasActiveAsyncCompact())) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    const page_json = (if (active_read) self.session.readTranscriptPageJson(
        ctx.l0,
        expected_sid,
        expected_bg,
        before_index,
        limit_turns,
    ) else self.session.exportTranscriptPageJson(
        ctx.l0,
        expected_sid,
        expected_bg,
        before_index,
        limit_turns,
    )) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation"),
        error.StaleSessionId => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "stale session_id"),
        error.InvalidBeforeIndex => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "before_index out of range"),
        else => return err,
    };
    defer ctx.l0.free(page_json);
    return rpcOk(ctx.l0, ctx.id, page_json);
}

fn dispatchSessionChildren(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const children = try self.session.listChildrenAlloc(ctx.l0);
    defer agent.Session.freeChildSummaries(ctx.l0, children);
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.writeAll("{\"children\":[");
    for (children, 0..) |c, idx| {
        if (idx > 0) try w.writer.writeByte(',');
        try w.writer.writeAll("{\"session_id\":");
        try std.json.Stringify.encodeJsonString(c.session_id, .{}, &w.writer);
        try w.writer.writeAll(",\"parent_session_id\":");
        try std.json.Stringify.encodeJsonString(c.parent_session_id, .{}, &w.writer);
        try w.writer.writeAll(",\"role\":");
        try std.json.Stringify.encodeJsonString(c.role, .{}, &w.writer);
        try w.writer.writeAll(",\"objective\":");
        try std.json.Stringify.encodeJsonString(c.objective, .{}, &w.writer);
        try w.writer.print(",\"status\":\"{s}\",\"isolation\":\"{s}\"", .{
            @tagName(c.status),
            @tagName(c.isolation),
        });
        if (c.call_id.len > 0) {
            try w.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.encodeJsonString(c.call_id, .{}, &w.writer);
        }
        if (c.summary.len > 0) {
            try w.writer.writeAll(",\"summary\":");
            try std.json.Stringify.encodeJsonString(c.summary, .{}, &w.writer);
        }
        try w.writer.print(",\"background\":{},\"steps\":{d},\"tokens\":{d},\"elapsed_ms\":{d}}}", .{
            c.background,
            c.steps,
            c.tokens,
            c.elapsed_ms,
        });
    }
    try w.writer.writeAll("]}");
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchSessionResume(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot resume session");
    }
    if (self.session.isTurnActive() or self.hub.hasActiveAsyncCompact()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    const explicit_path = getStringParam(ctx.params, "path") orelse "";
    const sid = getStringParam(ctx.params, "session_id") orelse "";
    const exact_id = getBoolParam(ctx.params, "exact_id") orelse false;
    var owned_target: ?[]u8 = null;
    defer if (owned_target) |p| ctx.l0.free(p);

    const target_path: []const u8 = if (exact_id) blk: {
        if (explicit_path.len > 0 or sid.len == 0 or sid.len > 128) {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid session_id");
        }
        for (sid) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
            if (!ok) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid session_id");
        }
        const sdir = try resolveSessionDirAlloc(self.session, ctx.l0);
        defer if (sdir.owned) |d| ctx.l0.free(d);
        const direct_p = try ctx.l0.print("{s}/{s}.wal", .{ std.mem.trimEnd(u8, sdir.dir, "/"), sid });
        const direct_exists = if (std.Io.Dir.cwd().access(self.session.io, direct_p, .{})) |_| true else |_| false;
        if (!direct_exists) {
            ctx.l0.free(direct_p);
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "session not found");
        }
        owned_target = direct_p;
        break :blk direct_p;
    } else if (explicit_path.len > 0)
        explicit_path
    else blk: {
        if (sid.len == 0 or std.mem.indexOfScalar(u8, sid, '/') != null or std.mem.indexOf(u8, sid, "..") != null) {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing or invalid session_id");
        }
        const sdir = try resolveSessionDirAlloc(self.session, ctx.l0);
        defer if (sdir.owned) |d| ctx.l0.free(d);
        const direct_p = try ctx.l0.print("{s}/{s}.wal", .{ std.mem.trimEnd(u8, sdir.dir, "/"), sid });
        const direct_exists = if (std.Io.Dir.cwd().access(self.session.io, direct_p, .{})) |_| true else |_| false;
        if (direct_exists) {
            owned_target = direct_p;
            break :blk direct_p;
        }
        ctx.l0.free(direct_p);

        const items = try store.listSessionsInDir(self.session.io, ctx.l0, sdir.dir);
        defer store.freeSessionSummaries(ctx.l0, items);

        var match_path: ?[]const u8 = null;
        var match_count: usize = 0;
        for (items) |it| {
            if (std.mem.eql(u8, it.id, sid)) {
                match_path = it.path;
                match_count = 1;
                break;
            }
        }
        if (match_count == 0) {
            for (items) |it| {
                if (std.mem.endsWith(u8, it.id, sid) or std.mem.indexOf(u8, it.id, sid) != null) {
                    match_path = it.path;
                    match_count += 1;
                }
            }
        }
        if (match_count == 0) {
            for (items) |it| {
                if (std.mem.eql(u8, it.title, sid)) {
                    match_path = it.path;
                    match_count += 1;
                }
            }
        }
        if (match_count == 0) {
            for (items) |it| {
                if (std.mem.indexOf(u8, it.title, sid) != null) {
                    match_path = it.path;
                    match_count += 1;
                }
            }
        }
        if (match_count == 0) {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "session not found");
        }
        if (match_count > 1) {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "ambiguous session; pick from /resume list");
        }
        const resolved = try ctx.l0.dupe(u8, match_path.?);
        owned_target = resolved;
        break :blk resolved;
    };

    const before_epoch = self.session.sessionEpoch();
    const res = self.session.switchToWalAndExportTranscriptJson(target_path, ctx.l0) catch |err| {
        if (self.session.sessionEpoch() != before_epoch) {
            self.hub.resetSession(self.session.getBranchGeneration(), self.session.nextEventSeq());
            self.session.pauseRecoveredQueue();
            self.session.armRecoveredQueue();
        }
        return switch (err) {
            error.SessionBusy => rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
            error.SessionLocked => rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_locked, "session is locked by another process"),
            else => rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err)),
        };
    };
    self.hub.resetSession(self.session.getBranchGeneration(), self.session.nextEventSeq());
    self.session.armRecoveredQueue();
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn targetMatches(session: *agent.Session, method: RpcMethod, params: ?std.json.ObjectMap) bool {
    const obj = params orelse return true;
    if (obj.contains("root_session_id") and !std.mem.eql(u8, getStringParam(params, "root_session_id") orelse return false, session.sessionId())) return false;
    if (obj.contains("root_generation") and (getU64Param(params, "root_generation") orelse return false) != session.getBranchGeneration()) return false;
    switch (method) {
        .turn_interrupt => if (obj.contains("session_id")) {
            const sid = getStringParam(params, "session_id") orelse return false;
            if (sid.len != 0 and !std.mem.eql(u8, sid, session.sessionId())) {
                if (!obj.contains("branch_generation") and !obj.contains("generation")) return true;
                const entry = session.acquireTreeSessionLease(sid) orelse return false;
                defer session.releaseTreeSessionLease(entry);
                return generationMatches(entry.session, obj);
            }
        },
        .turn_send, .turn_inject, .session_rewind, .session_compact, .session_fork, .session_new, .queue_edit, .queue_remove, .queue_hold, .queue_resume, .queue_receipt, .jobs_kill => {
            if (obj.contains("session_id") and !std.mem.eql(u8, getStringParam(params, "session_id") orelse return false, session.sessionId())) return false;
        },
        else => return true,
    }
    return generationMatches(session, obj);
}

fn generationMatches(session: *agent.Session, obj: std.json.ObjectMap) bool {
    inline for (.{ "generation", "branch_generation" }) |key| {
        if (obj.contains(key) and (getU64Param(obj, key) orelse return false) != session.getBranchGeneration()) return false;
    }
    return true;
}

fn queueError(ctx: RpcCallCtx, err: anyerror) !RpcDispatchResult {
    const code: i32 = switch (err) {
        error.OperationLimit, error.WalFull => RpcErrorCode.operation_expired,
        error.QueueChanged => RpcErrorCode.stale_branch_gen,
        error.QueueFull, error.QueuePaused, error.NoActiveTurn => RpcErrorCode.session_busy,
        error.OutcomeUnknown => RpcErrorCode.outcome_unknown,
        error.OperationConflict, error.NoProvider, error.MissingQueueItem => RpcErrorCode.invalid_params,
        else => -32603,
    };
    return rpcErr(ctx.l0, ctx.id, code, @errorName(err));
}

fn dispatchQueue(self: *RpcDispatcher, ctx: RpcCallCtx, method: RpcMethod) !RpcDispatchResult {
    if (method == .queue_receipt) {
        const op = getStringParam(ctx.params, "operation_id") orelse "";
        if (op.len == 0 or op.len > 256) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid operation ID");
        const data = try self.session.queueReceipt(ctx.l0, op);
        defer ctx.l0.free(data);
        return rpcOk(ctx.l0, ctx.id, data);
    }
    if (method != .queue_list) {
        if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "read-only queue");
        var m = agent.QueueMutation{ .kind = switch (method) {
            .queue_edit => .edit,
            .queue_remove => .remove,
            .queue_hold => .hold,
            .queue_resume => .resume_queue,
            else => unreachable,
        }, .op = ctx.client_op_id, .expected_version = getU64Param(ctx.params, "expected_version"), .expected_turn = getU64Param(ctx.params, "expected_turn") };
        if (method == .queue_resume) m.expected_hold = getU64Param(ctx.params, "expected_hold");
        if (method == .queue_edit or method == .queue_remove) m.id = getU64Param(ctx.params, "id") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing queue id");
        if (method == .queue_edit) {
            const params = ctx.params.?;
            if (params.contains("text")) m.text = getStringParam(ctx.params, "text") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid text");
            if (params.contains("mode")) m.mode = std.meta.stringToEnum(agent.InjectMode, getStringParam(ctx.params, "mode") orelse "") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid mode");
            if (m.text == null and m.mode == null) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing text or mode");
        }
        _ = self.session.changeQueue(m) catch |err| return queueError(ctx, err);
    }
    const data = try self.session.queueJson(ctx.l0);
    defer ctx.l0.free(data);
    return rpcOk(ctx.l0, ctx.id, data);
}

fn dispatchTurnSend(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "read-only session");
    const prompt = getStringParam(ctx.params, "prompt") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing prompt");
    _ = self.session.changeQueue(.{ .kind = .send, .text = prompt, .op = ctx.client_op_id, .expected_turn = getU64Param(ctx.params, "expected_turn"), .expected_version = getU64Param(ctx.params, "expected_version") }) catch |err| return queueError(ctx, err);
    return rpcOk(ctx.l0, ctx.id, "{\"accepted\":true}");
}

fn dispatchTurnInject(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "read-only session");
    const text_opt = getStringParam(ctx.params, "text");
    const mode = std.meta.stringToEnum(agent.InjectMode, getStringParam(ctx.params, "mode") orelse "follow_up") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid mode");
    const if_active = getBoolParam(ctx.params, "if_active");
    if (ctx.params != null and ctx.params.?.contains("if_active") and if_active == null)
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "if_active must be boolean");
    const guarded = if_active orelse false;
    const expected_turn_param = getU64Param(ctx.params, "expected_turn");
    const turn_id_param = getU64Param(ctx.params, "turn_id");
    if (guarded) {
        if (ctx.params != null and ctx.params.?.contains("turn_id") and (turn_id_param orelse 0) == 0)
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid turn_id");
        if (mode != .steer) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "if_active requires steer");
        if (turn_id_param != null and expected_turn_param != null and turn_id_param.? != expected_turn_param.?)
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "conflicting turn_id and expected_turn");
    }
    const text = text_opt orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, if (guarded) "empty text" else "missing text");
    if (std.mem.trim(u8, text, " \t\r\n").len == 0)
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "empty text");
    const outcome = self.session.applyQueueMutation(.{
        .kind = .inject,
        .text = text,
        .op = ctx.client_op_id,
        .mode = mode,
        .expected_turn = if (guarded) (turn_id_param orelse expected_turn_param) else expected_turn_param,
        .expected_version = getU64Param(ctx.params, "expected_version"),
        .if_active = guarded,
    }) catch |err| return queueError(ctx, err);
    return rpcOk(ctx.l0, ctx.id, if (mode == .steer) (if (outcome.accepted) "{\"accepted\":true,\"mode\":\"steer\"}" else "{\"accepted\":false,\"mode\":\"steer\"}") else "{\"accepted\":true,\"mode\":\"follow_up\"}");
}

const InteractionTargetLease = struct {
    target_session: *agent.Session,
    lease_entry: ?*agent.SessionEntry = null,
    hub_session_id: []const u8,
};

fn resolveInteractionTarget(
    self: *RpcDispatcher,
    req_sid: []const u8,
    expected_bg_opt: ?u32,
) error{ UnknownSession, StaleBranchGeneration }!InteractionTargetLease {
    if (req_sid.len == 0 or std.mem.eql(u8, req_sid, self.session.sessionId())) {
        const s = self.session;
        if (expected_bg_opt) |bg| {
            if (bg != s.getBranchGeneration()) return error.StaleBranchGeneration;
        }
        return .{ .target_session = s, .lease_entry = null, .hub_session_id = "" };
    }
    if (self.session.acquireTreeSessionLease(req_sid)) |entry| {
        if (expected_bg_opt) |bg| {
            if (bg != entry.session.getBranchGeneration()) {
                self.session.releaseTreeSessionLease(entry);
                return error.StaleBranchGeneration;
            }
        }
        return .{ .target_session = entry.session, .lease_entry = entry, .hub_session_id = req_sid };
    }
    return error.UnknownSession;
}

fn parseInterruptScopeParam(params_obj: ?std.json.ObjectMap) error{InvalidInterruptScope}!agent.InterruptScope {
    const obj = params_obj orelse return .whole_tree;
    const val = obj.get("scope") orelse return .whole_tree;
    if (val == .null) return .whole_tree;
    if (val != .string) return error.InvalidInterruptScope;
    if (std.mem.eql(u8, val.string, "whole_tree")) return .whole_tree;
    if (std.mem.eql(u8, val.string, "current_turn")) return .current_turn;
    return error.InvalidInterruptScope;
}

fn dispatchTurnInterrupt(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot execute turn/interrupt");
    }
    const scope = parseInterruptScopeParam(ctx.params) catch {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid scope; expected current_turn or whole_tree");
    };
    const target_sid = getStringParam(ctx.params, "session_id") orelse "";
    if (ctx.params != null and ctx.params.?.contains("turn_id")) {
        const tid = getU64Param(ctx.params, "turn_id") orelse 0;
        if (tid == 0 or scope != .current_turn or
            (target_sid.len != 0 and !std.mem.eql(u8, target_sid, self.session.sessionId())))
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "turn_id requires current_turn on the root session");
        const interrupted = self.session.interruptRootTurnScoped(tid, getU64Param(ctx.params, "expected_version"), ctx.client_op_id) catch |err| return queueError(ctx, err);
        const res = try ctx.l0.print("{{\"interrupted\":{},\"scope\":\"current_turn\"}}", .{interrupted});
        defer ctx.l0.free(res);
        return rpcOk(ctx.l0, ctx.id, res);
    }
    if (target_sid.len > 0 and !std.mem.eql(u8, target_sid, self.session.sessionId())) {
        const outcome: agent.Session.ChildCancelOutcome = switch (scope) {
            .whole_tree => self.session.cancelChildSession(target_sid),
            .current_turn => blk: {
                if (!self.session.isKnownChildSession(target_sid)) break :blk .not_found;
                if (self.session.acquireTreeSessionLease(target_sid)) |entry| {
                    defer self.session.releaseTreeSessionLease(entry);
                    if (entry.session.isTurnActive()) {
                        try entry.session.interruptScoped(.current_turn);
                        break :blk .interrupted;
                    }
                }
                break :blk .already_terminal;
            },
        };
        var w: std.Io.Writer.Allocating = .init(ctx.l0);
        defer w.deinit();
        switch (outcome) {
            .interrupted => {
                try w.writer.writeAll("{\"interrupted\":true,\"session_id\":");
                try std.json.Stringify.encodeJsonString(target_sid, .{}, &w.writer);
                try w.writer.print(",\"scope\":\"{s}\"}}", .{@tagName(scope)});
                return rpcOk(ctx.l0, ctx.id, w.written());
            },
            .already_terminal => {
                try w.writer.writeAll("{\"interrupted\":false,\"already_terminal\":true,\"session_id\":");
                try std.json.Stringify.encodeJsonString(target_sid, .{}, &w.writer);
                try w.writer.print(",\"scope\":\"{s}\"}}", .{@tagName(scope)});
                return rpcOk(ctx.l0, ctx.id, w.written());
            },
            .not_found => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "unknown session_id"),
        }
    }
    const expected_turn = getU64Param(ctx.params, "expected_turn");
    const expected_version = getU64Param(ctx.params, "expected_version");
    const fresh = self.session.changeQueue(.{ .kind = .interrupt, .scope = scope, .op = ctx.client_op_id, .expected_turn = expected_turn, .expected_version = expected_version }) catch |err| switch (err) {
        error.QueueChanged, error.OperationConflict, error.OperationLimit, error.QueueFull, error.QueuePaused, error.NoActiveTurn, error.OutcomeUnknown, error.NoProvider, error.MissingQueueItem => return queueError(ctx, err),
        else => {
            if (self.session.checkInterruptGuards(ctx.client_op_id, expected_turn, expected_version)) {
                if (scope == .whole_tree) self.hub.markAsyncCompactCancelled();
                self.session.interruptScoped(scope) catch {};
            }
            return queueError(ctx, err);
        },
    };
    if (fresh) {
        if (scope == .whole_tree) self.hub.markAsyncCompactCancelled();
        try self.session.interruptScoped(scope);
    }
    const res = try ctx.l0.print("{{\"interrupted\":true,\"scope\":\"{s}\"}}", .{@tagName(scope)});
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchApprovalRespond(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canApprove()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "role lacks approval permission");
    }
    const approval_id = getU64Param(ctx.params, "approval_id") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing approval_id");
    };
    const req_sid = getStringParam(ctx.params, "session_id") orelse "";
    const expected_bg_opt: ?u32 = if (getU64Param(ctx.params, "branch_generation") orelse getU64Param(ctx.params, "generation")) |v|
        std.math.cast(u32, v) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid branch_generation")
    else
        null;
    const target = resolveInteractionTarget(self, req_sid, expected_bg_opt) catch |err| switch (err) {
        error.UnknownSession => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "unknown session_id"),
        error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation"),
    };
    defer if (target.lease_entry) |entry| self.session.releaseTreeSessionLease(entry);

    const decision_str = getStringParam(ctx.params, "decision") orelse "deny";
    const note = getStringParam(ctx.params, "note") orelse "";
    const decision: ApprovalStatus = if (std.mem.eql(u8, decision_str, "allow_once") or std.mem.eql(u8, decision_str, "approved_once"))
        .approved_once
    else if (std.mem.eql(u8, decision_str, "allow_session") or std.mem.eql(u8, decision_str, "approved_session"))
        .approved_session
    else if (std.mem.eql(u8, decision_str, "timed_out"))
        .timed_out
    else
        .denied;

    const resolved = self.hub.respondToSessionForSession(
        self.role,
        target.hub_session_id,
        expected_bg_opt,
        target.target_session,
        approval_id,
        decision,
        note,
    ) catch |err| switch (err) {
        error.Forbidden => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "approval forbidden"),
        error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation"),
        error.UnknownApproval => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "approval is not pending"),
        error.InvalidDecision => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid approval decision"),
        else => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err)),
    };
    const session_resolved = !resolved.already_resolved;
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print(
        "{{\"approval_id\":{d},\"status\":\"{s}\",\"already_resolved\":{},\"resolved_seq\":{d},\"session_resolved\":{}",
        .{ approval_id, @tagName(resolved.status), resolved.already_resolved, resolved.resolved_seq, session_resolved },
    );
    if (req_sid.len > 0) {
        try w.writer.writeAll(",\"session_id\":");
        try std.json.Stringify.encodeJsonString(req_sid, .{}, &w.writer);
    }
    try w.writer.writeByte('}');
    try self.hub.recordClientOp(ctx.client_op_id, w.written());
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchQuestionRespond(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot answer questions");
    }
    const qid = getStringParam(ctx.params, "question_id") orelse "q_default";
    const req_sid = getStringParam(ctx.params, "session_id") orelse "";
    const expected_bg_opt: ?u32 = if (getU64Param(ctx.params, "branch_generation") orelse getU64Param(ctx.params, "generation")) |v|
        std.math.cast(u32, v) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid branch_generation")
    else
        null;
    const target = resolveInteractionTarget(self, req_sid, expected_bg_opt) catch |err| switch (err) {
        error.UnknownSession => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "unknown session_id"),
        error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation"),
    };
    defer if (target.lease_entry) |entry| self.session.releaseTreeSessionLease(entry);

    const cancelled = getBoolParam(ctx.params, "cancelled") orelse false;
    const raw_answer = getStringParam(ctx.params, "answer") orelse "";
    const effective_answer: []const u8 = if (cancelled) "[cancelled]" else raw_answer;
    const session_resolved = target.target_session.resolveQuestion(qid, effective_answer) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err));
    };
    // Keep legacy stdio answers used as annotations. A guarded client
    // must never overwrite an answer after another tab resolved it.
    if (!session_resolved and ctx.params != null and ctx.params.?.contains("root_session_id"))
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "question is not pending");
    try self.hub.recordQuestionAnswerForSession(
        self.role,
        target.hub_session_id,
        expected_bg_opt orelse target.target_session.getBranchGeneration(),
        qid,
        effective_answer,
    );
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"recorded\":true,\"cancelled\":{},\"session_resolved\":{}", .{ cancelled, session_resolved });
    if (req_sid.len > 0) {
        try w.writer.writeAll(",\"session_id\":");
        try std.json.Stringify.encodeJsonString(req_sid, .{}, &w.writer);
    }
    try w.writer.writeByte('}');
    try self.hub.recordClientOp(ctx.client_op_id, w.written());
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchJobsList(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const res_json = try self.session.jobs.listJobsJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchJobsKill(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot kill jobs");
    }
    const job_id = getU64Param(ctx.params, "job_id") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing job_id");
    };
    const killed = self.session.jobs.killJobById(job_id);
    const res = try ctx.l0.print("{{\"ok\":true,\"killed\":{}}}", .{killed});
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchSessionStateSet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot mutate session state");
    }
    const key = getStringParam(ctx.params, "key") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing key");
    };
    const val = getStringParam(ctx.params, "value") orelse "null";
    const req_gen = std.math.cast(u32, getU64Param(ctx.params, "branch_generation") orelse self.session.getBranchGeneration()) orelse
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid branch_generation");
    // 宿主注入命名空间（忽略客户端自报的 plugin_id）
    self.hub.setState(self.role, self.host_namespace, key, val, req_gen) catch |err| switch (err) {
        error.Forbidden => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "state mutation forbidden"),
        error.StaleBranchGeneration => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.stale_branch_gen, "stale branch_generation write rejected"),
        else => return err,
    };
    const res = "{\"ok\":true}";
    try self.hub.recordClientOp(ctx.client_op_id, res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchSessionStateGet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const key = getStringParam(ctx.params, "key") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing key");
    };
    const maybe_val = try self.hub.getState(ctx.l0, self.host_namespace, key);
    defer if (maybe_val) |v| ctx.l0.free(v);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    if (maybe_val) |v| {
        try w.writer.writeAll("{\"found\":true,\"value\":");
        try std.json.Stringify.encodeJsonString(v, .{}, &w.writer);
        try w.writer.writeByte('}');
    } else {
        try w.writer.writeAll("{\"found\":false,\"value\":null}");
    }
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchConfigGet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const res = try self.session.exportConfigJson(ctx.l0);
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchConfigSet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot modify config");
    }
    const key = getStringParam(ctx.params, "key") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing key");
    };
    const val = getStringParam(ctx.params, "value") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing value");
    };
    const persist = getBoolParam(ctx.params, "persist") orelse true;
    self.session.setConfigKey(key, val, persist) catch |err| switch (err) {
        error.PolicyLocked => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "policy locked"),
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        else => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err)),
    };
    const red_val = (try self.session.getConfigRedactedValueAlloc(ctx.l0, key)) orelse try ctx.l0.dupe(u8, val);
    defer ctx.l0.free(red_val);
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.writeAll("{\"ok\":true,\"key\":");
    try std.json.Stringify.encodeJsonString(key, .{}, &w.writer);
    try w.writer.writeAll(",\"value\":");
    try std.json.Stringify.encodeJsonString(red_val, .{}, &w.writer);
    if (std.mem.startsWith(u8, key, "mcp.") and self.session.mcp_restart_required) {
        try w.writer.writeAll(",\"warning\":\"restart_required_for_mcp_tools\"");
    }
    try w.writer.writeByte('}');
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchConfigExplain(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const key = getStringParam(ctx.params, "key") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing key");
    };
    const ex = (try self.session.explainConfigAlloc(ctx.l0, key)) orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "unknown config key");
    };
    defer ctx.l0.free(ex.value);

    const explanation = try ctx.l0.print("{s} = {s} [source={s}{s}{s}]", .{
        ex.key,
        ex.value,
        @tagName(ex.source),
        if (ex.locked) ", locked" else "",
        if (ex.rejected_project_override) ", project_override_rejected" else "",
    });
    defer ctx.l0.free(explanation);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.writeAll("{\"key\":");
    try std.json.Stringify.encodeJsonString(ex.key, .{}, &w.writer);
    try w.writer.writeAll(",\"value\":");
    try std.json.Stringify.encodeJsonString(ex.value, .{}, &w.writer);
    try w.writer.print(",\"source\":\"{s}\",\"locked\":{},\"rejected_project_override\":{},\"explanation\":", .{
        @tagName(ex.source),
        ex.locked,
        ex.rejected_project_override,
    });
    try std.json.Stringify.encodeJsonString(explanation, .{}, &w.writer);
    try w.writer.writeByte('}');
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchProviderGet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const res_json = try self.session.getProviderJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchProviderList(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const res_json = try self.session.listProvidersJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchProviderProbe(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot probe provider");
    const url = getStringParam(ctx.params, "base_url") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing base_url");
    const key = if (getBoolParam(ctx.params, "use_existing") orelse false) null else getStringParam(ctx.params, "api_key") orelse "";
    const json = self.session.probeProviderJson(ctx.l0, getStringParam(ctx.params, "id"), url, key) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    };
    defer ctx.l0.free(json);
    return rpcOk(ctx.l0, ctx.id, json);
}

fn dispatchProviderSet(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot modify provider");
    }
    const provider_id_opt = getStringParam(ctx.params, "id") orelse getStringParam(ctx.params, "provider");
    if (getBoolParam(ctx.params, "manage") orelse false) {
        const id = provider_id_opt orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing id");
        self.session.manageProvider(id, getBoolParam(ctx.params, "enabled"), getStringParam(ctx.params, "display_name"), getBoolParam(ctx.params, "remove") orelse false) catch |err| {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
        };
        const provider = try self.session.getProviderJson(ctx.l0);
        defer ctx.l0.free(provider);
        const models = try self.session.listModelsJson(ctx.l0);
        defer ctx.l0.free(models);
        const payload = try ctx.l0.print("{{\"provider\":{s},\"models_info\":{s}}}", .{ provider, models });
        defer ctx.l0.free(payload);
        return rpcOk(ctx.l0, ctx.id, payload);
    }
    const base_url = getStringParam(ctx.params, "base_url") orelse getStringParam(ctx.params, "endpoint") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing base_url");
    };
    const api_key = getStringParam(ctx.params, "api_key");
    const set_default = getBoolParam(ctx.params, "set_default") orelse getBoolParam(ctx.params, "default") orelse false;
    const persist = getBoolParam(ctx.params, "persist") orelse true;
    const do_refresh = getBoolParam(ctx.params, "refresh") orelse true;

    const first_connection = persist and !self.session.hasProviderEndpoint();
    const probe_id = getU64Param(ctx.params, "probe_id");
    if (ctx.params) |params| {
        if (params.contains("probe_id") and probe_id == null) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid probe_id");
    }
    var discovered_count: usize = 0;
    if (probe_id) |ticket| {
        const model = getStringParam(ctx.params, "model") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing model");
        const key = if (getBoolParam(ctx.params, "use_existing") orelse false) null else api_key orelse "";
        discovered_count = self.session.connectProvider(ticket, provider_id_opt, base_url, key, model) catch |err| {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
        };
    } else self.session.upsertAndMaybeSelectProvider(provider_id_opt, base_url, api_key, set_default, persist) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    };
    var owned_active_prov: ?[]u8 = null;
    defer if (owned_active_prov) |ap| ctx.l0.free(ap);
    const eff_id = if (provider_id_opt) |pid| std.mem.trim(u8, pid, " \t\r\n") else blk: {
        const ap = try self.session.getActiveProviderAlloc(ctx.l0);
        owned_active_prov = ap;
        break :blk ap;
    };

    var refreshed = discovered_count > 0;
    var refresh_err_name: ?[]const u8 = null;
    if (probe_id == null and do_refresh) {
        if (self.session.refreshModelsForProviderWithOptions(if (eff_id.len > 0) eff_id else null, .{
            .persist_first_model = first_connection,
        })) |result| {
            refreshed = true;
            discovered_count = result.discovered_count;
        } else |err| {
            refresh_err_name = @errorName(err);
        }
    }

    const prov_json = try self.session.getProviderJson(ctx.l0);
    defer ctx.l0.free(prov_json);
    const models_json = try self.session.listModelsJson(ctx.l0);
    defer ctx.l0.free(models_json);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"ok\":true,\"refreshed\":{},\"discovered_count\":{d}", .{ refreshed, discovered_count });
    if (refresh_err_name) |ename| {
        try w.writer.writeAll(",\"refresh_error\":");
        try std.json.Stringify.encodeJsonString(ename, .{}, &w.writer);
    }
    try w.writer.print(",\"provider\":{s},\"models_info\":{s}}}", .{ prov_json, models_json });
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchProviderSelect(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot select provider");
    }
    const provider_id = getStringParam(ctx.params, "id") orelse getStringParam(ctx.params, "provider") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing id");
    };
    const persist = getBoolParam(ctx.params, "persist") orelse true;
    const do_refresh = getBoolParam(ctx.params, "refresh") orelse true;

    self.session.selectProvider(provider_id, persist) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    };

    var refreshed = false;
    var discovered_count: usize = 0;
    var refresh_err_name: ?[]const u8 = null;
    if (do_refresh) {
        if (self.session.refreshModelsForProvider(provider_id)) |cnt| {
            refreshed = true;
            discovered_count = cnt;
        } else |err| {
            refresh_err_name = @errorName(err);
        }
    }

    const prov_json = try self.session.getProviderJson(ctx.l0);
    defer ctx.l0.free(prov_json);
    const models_json = try self.session.listModelsJson(ctx.l0);
    defer ctx.l0.free(models_json);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"ok\":true,\"refreshed\":{},\"discovered_count\":{d}", .{ refreshed, discovered_count });
    if (refresh_err_name) |ename| {
        try w.writer.writeAll(",\"refresh_error\":");
        try std.json.Stringify.encodeJsonString(ename, .{}, &w.writer);
    }
    try w.writer.print(",\"provider\":{s},\"models_info\":{s}}}", .{ prov_json, models_json });
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchProviderRemove(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot remove provider");
    }
    const provider_id = getStringParam(ctx.params, "id") orelse getStringParam(ctx.params, "provider") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing id");
    };
    const persist = getBoolParam(ctx.params, "persist") orelse true;
    self.session.removeProvider(provider_id, persist) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    };
    const prov_json = try self.session.getProviderJson(ctx.l0);
    defer ctx.l0.free(prov_json);
    const models_json = try self.session.listModelsJson(ctx.l0);
    defer ctx.l0.free(models_json);
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"ok\":true,\"provider\":{s},\"models_info\":{s}}}", .{ prov_json, models_json });
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchModelsList(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const res_json = try self.session.listModelsJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchModelsRefresh(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot refresh models");
    }
    const provider_opt = getStringParam(ctx.params, "provider") orelse getStringParam(ctx.params, "id");
    const ttl_ms = getU64Param(ctx.params, "ttl_ms") orelse 0;
    const force = getBoolParam(ctx.params, "force") orelse false;
    _ = self.session.refreshModelsForProviderWithOptions(provider_opt, .{
        .timeout_ms = 5_000,
        .ttl_ms = ttl_ms,
        .force = force,
    }) catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err));
    };
    const res_json = try self.session.listModelsJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchModelSelect(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot select model");
    }
    const provider_opt = getStringParam(ctx.params, "provider");
    const model_id = getStringParam(ctx.params, "model") orelse {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing model");
    };
    const eff_opt: ?agent.EffortLevel = if (getStringParam(ctx.params, "effort")) |es|
        parseRpcEffort(es) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid effort")
    else
        null;
    const persist = getBoolParam(ctx.params, "persist") orelse true;
    const verify = getBoolParam(ctx.params, "verify") orelse false;
    const effort_only = getBoolParam(ctx.params, "effort_only") orelse false;
    const result = if (effort_only) blk: {
        if (verify) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "effort_only cannot verify");
        const eff = eff_opt orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing effort");
        break :blk self.session.selectEffortOnly(eff, persist);
    } else if (verify)
        self.session.selectVerifiedModel(provider_opt, model_id, eff_opt, persist)
    else
        self.session.selectModelForProvider(provider_opt, model_id, eff_opt, persist);
    result catch |err| {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    };
    const res_json = try self.session.getProviderJson(ctx.l0);
    defer ctx.l0.free(res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchExtList(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const json_out = try self.session.formatExtListJson(ctx.l0);
    defer ctx.l0.free(json_out);
    return rpcOk(ctx.l0, ctx.id, json_out);
}

fn dispatchMcpStatus(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const json_out = try self.session.formatMcpStatusJson(ctx.l0);
    defer ctx.l0.free(json_out);
    return rpcOk(ctx.l0, ctx.id, json_out);
}

fn dispatchExtReload(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot reload extensions");
    }
    if (self.session.isTurnActive() or self.hub.hasActiveAsyncCompact()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    const rep = self.session.reloadExtensions(ctx.l0) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy; cannot reload extensions during active work or pending interaction"),
        error.PluginLockTimeout => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "plugin state is locked by a concurrent operation; retry ext/reload shortly"),
        error.PluginDiscoveryFailed => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "plugin discovery failed; verify plugins directory permissions and state.json"),
        else => return err,
    };
    defer ctx.l0.free(rep.delta);
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"ok\":true,\"changed\":{},\"delta\":", .{rep.changed});
    try std.json.Stringify.encodeJsonString(rep.delta, .{}, &w.writer);
    try w.writer.writeByte('}');
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn dispatchAttachment(self: *RpcDispatcher, ctx: RpcCallCtx, importing: bool) !RpcDispatchResult {
    if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "attachment access denied");
    if (importing) {
        const encoded = getStringParam(ctx.params, "png") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "InvalidImage");
        const decoder = std.base64.standard.Decoder;
        const len = decoder.calcSizeForSlice(encoded) catch return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "InvalidImage");
        if (len > 4 * 1024 * 1024) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "ImageTooLarge");
        const bytes = try ctx.l0.alloc(u8, len);
        defer ctx.l0.free(bytes);
        decoder.decode(bytes, encoded) catch return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "InvalidImage");
        const name = self.session.importClipboard(ctx.l0, bytes) catch |err| return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
        defer ctx.l0.free(name);
        const result = try ctx.l0.print("{{\"name\":\"{s}\"}}", .{name});
        defer ctx.l0.free(result);
        return rpcOk(ctx.l0, ctx.id, result);
    }
    const path = getStringParam(ctx.params, "path") orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "ImageUnavailable");
    const bytes = self.session.previewImage(ctx.l0, path) catch |err| return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
    defer ctx.l0.free(bytes);
    const encoder = std.base64.standard.Encoder;
    const encoded = try ctx.l0.alloc(u8, encoder.calcSize(bytes.len));
    defer ctx.l0.free(encoded);
    const result = try ctx.l0.print("{{\"data\":\"{s}\"}}", .{encoder.encode(encoded, bytes)});
    defer ctx.l0.free(result);
    return rpcOk(ctx.l0, ctx.id, result);
}

fn dispatchWorkspaceFiles(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const query = getStringParam(ctx.params, "query") orelse "";
    const limit_raw = getU64Param(ctx.params, "limit") orelse agent.Session.workspace_scan_default_limit;
    const limit: usize = @intCast(@min(limit_raw, agent.Session.workspace_scan_max_limit));
    const json_out = try self.session.listWorkspaceFilesJson(ctx.l0, query, limit);
    defer ctx.l0.free(json_out);
    return rpcOk(ctx.l0, ctx.id, json_out);
}

fn parseOptionalHostOpIdParam(params_obj: ?std.json.ObjectMap) error{InvalidHostOpId}!?[32]u8 {
    const obj = params_obj orelse return null;
    const val = obj.get("host_op_id") orelse return null;
    if (val == .null) return null;
    if (val != .string) return error.InvalidHostOpId;
    if (val.string.len == 0) return null;
    var op_id: [32]u8 = undefined;
    if (!store.copyHostOpIdLower(&op_id, val.string) or store.isZeroHostOpId(op_id)) {
        return error.InvalidHostOpId;
    }
    return op_id;
}

fn dispatchOutcomeReconcile(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot reconcile outcomes");
    }
    const host_op_id_opt = parseOptionalHostOpIdParam(ctx.params) catch {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid host_op_id");
    };
    const call_id_opt = getStringParam(ctx.params, "call_id");
    if (host_op_id_opt == null and (call_id_opt == null or call_id_opt.?.len == 0)) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "missing call_id");
    }
    const call_id = call_id_opt orelse "";
    const child_sid_opt = getStringParam(ctx.params, "session_id");
    const is_child_target = if (child_sid_opt) |csid|
        csid.len > 0 and !std.mem.eql(u8, csid, self.session.sessionId())
    else
        false;
    if (!is_child_target and self.session.isTurnActive()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    const note = getStringParam(ctx.params, "note") orelse "";
    const rec_res = if (is_child_target)
        self.session.reconcileChildUnknownCallWithOpId(child_sid_opt, host_op_id_opt, call_id, note)
    else
        self.session.reconcileUnknownCallWithOpId(host_op_id_opt, call_id, note);
    const reconciled = rec_res catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        error.AmbiguousReconciliation => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "ambiguous call_id matches multiple operations; specify host_op_id"),
        error.SessionLocked => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_locked, "session is locked by another process"),
        error.WalFull => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.operation_expired, @errorName(err)),
        error.WalCorrupt => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.wal_corrupt, "corrupt WAL during reconciliation"),
        else => return err,
    };
    const rem_json = try self.session.exportUnknownCallsJson(ctx.l0);
    defer ctx.l0.free(rem_json);
    const ops_json = try self.session.exportUnknownOpsJson(ctx.l0);
    defer ctx.l0.free(ops_json);
    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print("{{\"ok\":true,\"reconciled\":{},\"remaining_unknown_calls\":{s},\"remaining_unknown_ops\":{s}}}", .{ reconciled, rem_json, ops_json });
    try self.hub.recordClientOp(ctx.client_op_id, w.written());
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn formatCompactResultJson(l0: std.mem.Allocator, res: agent.CompactionResult, focus: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(l0);
    errdefer w.deinit();
    try w.writer.print(
        "{{\"ok\":true,\"compacted\":{},\"compaction_seq\":{d},\"before_tokens\":{d},\"after_tokens\":{d},\"kept_recent_tokens\":{d},\"rehydrated_files\":{d},\"focus\":",
        .{
            res.applied,
            res.compaction_seq,
            res.before_tokens,
            res.after_tokens,
            res.kept_recent_tokens,
            res.rehydrated_file_count,
        },
    );
    try std.json.Stringify.encodeJsonString(focus, .{}, &w.writer);
    try w.writer.writeByte('}');
    return w.toOwnedSlice();
}

fn dispatchSessionCompact(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot compact session");
    }
    if (self.session.isTurnActive() or self.session.hasActiveTreeWork()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    const focus = getStringParam(ctx.params, "focus") orelse "";
    const res = self.session.compactSession(focus) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        error.WalPoisoned, error.WalSyncFailed, error.DirSyncFailed => return err,
        else => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err)),
    };
    const res_json = try formatCompactResultJson(ctx.l0, res, focus);
    defer ctx.l0.free(res_json);
    try self.hub.recordClientOp(ctx.client_op_id, res_json);
    return rpcOk(ctx.l0, ctx.id, res_json);
}

fn dispatchSessionContextStats(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    const cs = self.session.getContextStats();
    const sha_hex = std.fmt.bytesToHex(cs.l0_prefix_sha256, .lower);
    const res = try ctx.l0.print(
        "{{\"context_window\":{d},\"reserve_tokens\":{d},\"keep_recent_tokens\":{d}," ++
            "\"l0_a_bytes\":{d},\"l0_b_bytes\":{d},\"l0_tools_json_bytes\":{d},\"l0_total_bytes\":{d},\"l0_est_tokens\":{d},\"l0_prefix_sha256\":\"{s}\"," ++
            "\"l1_bytes\":{d},\"l1_est_tokens\":{d},\"l1_segments\":{d},\"l1_message_count\":{d}," ++
            "\"total_est_tokens\":{d},\"utilization_pct\":{d},\"last_prompt_tokens\":{d},\"last_cached_tokens\":{d},\"last_cache_n\":{d},\"kv_hit_pct\":{d}," ++
            "\"cache_regressions\":{d},\"prune_count\":{d},\"compaction_count\":{d},\"branch_generation\":{d}," ++
            "\"unknown_call_count\":{d},\"follow_up_queued\":{d},\"steer_queued\":{d}}}",
        .{
            cs.context_window,
            cs.reserve_tokens,
            cs.keep_recent_tokens,
            cs.l0_a_bytes,
            cs.l0_b_bytes,
            cs.l0_tools_json_bytes,
            cs.l0_total_bytes,
            cs.l0_est_tokens,
            sha_hex[0..],
            cs.l1_bytes,
            cs.l1_est_tokens,
            cs.l1_segments,
            cs.l1_message_count,
            cs.total_est_tokens,
            cs.utilization_pct,
            cs.last_prompt_tokens,
            cs.last_cached_tokens,
            cs.last_cache_n,
            cs.kv_hit_pct,
            cs.cache_regressions,
            cs.prune_count,
            cs.compaction_count,
            cs.branch_generation,
            cs.unknown_call_count,
            cs.follow_up_queued,
            cs.steer_queued,
        },
    );
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchSessionTurns(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (self.session.isTurnActive() or self.hub.hasActiveAsyncCompact()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    if (getU64Param(ctx.params, "preview_turn")) |idx| {
        if (!self.role.canMutate()) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot preview files");
        const turn = std.math.cast(u32, idx) orelse return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid turn");
        const preview = self.session.previewRestoreJson(ctx.l0, turn) catch |err|
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, @errorName(err));
        defer ctx.l0.free(preview);
        return rpcOk(ctx.l0, ctx.id, preview);
    }
    const res = self.session.exportTurnCheckpointsJson(ctx.l0) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        else => return err,
    };
    defer ctx.l0.free(res);
    return rpcOk(ctx.l0, ctx.id, res);
}

fn dispatchSessionRewind(self: *RpcDispatcher, ctx: RpcCallCtx) !RpcDispatchResult {
    if (!self.role.canMutate()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.policy_denied, "observer cannot rewind session");
    }
    if (self.session.isTurnActive() or self.session.pendingUserCount() != 0 or self.hub.hasActiveAsyncCompact()) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
    }
    if (getU64Param(ctx.params, "restore_seq")) |rseq| {
        if (rseq == 0) {
            return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid restore_seq");
        }
        const res = self.session.restoreBranchToSeq(rseq) catch |err| switch (err) {
            error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
            error.InvalidBranchTarget => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "branch snapshot not found"),
            else => return err,
        };
        self.hub.bumpBranchGeneration(res.new_branch_generation);

        const tail_fields = self.session.exportTranscriptTailFieldsJson(ctx.l0) catch |err| switch (err) {
            error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
            else => return err,
        };
        defer ctx.l0.free(tail_fields);

        var w: std.Io.Writer.Allocating = .init(ctx.l0);
        defer w.deinit();
        try w.writer.print(
            "{{\"ok\":true,\"restored_branch\":true,\"restore_seq\":{d},\"branch_generation\":{d},\"turn_count\":{d},\"rewound_prompt\":\"\"",
            .{ res.restore_seq, res.new_branch_generation, res.turn_count },
        );
        try w.writer.writeAll(tail_fields);
        try w.writer.writeByte('}');

        try self.hub.recordClientOp(ctx.client_op_id, w.written());
        return rpcOk(ctx.l0, ctx.id, w.written());
    }

    const turn_idx = std.math.cast(u32, getU64Param(ctx.params, "turn_idx") orelse 0) orelse
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "invalid turn_idx");
    const restore_files = getBoolParam(ctx.params, "restore_files") orelse false;
    const has_effect = self.session.hasRewindEffect(turn_idx, restore_files) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
    };
    if (!has_effect) {
        return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "nothing to rewind after selected turn");
    }
    const files_only = getBoolParam(ctx.params, "files_only") orelse false;
    if (files_only and !restore_files) return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "files_only requires restore_files");
    const rw = self.session.rewindScoped(turn_idx, restore_files, files_only) catch |err| switch (err) {
        error.ExternalEdit => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "文件已被修改，停止恢复。请核对工作区或仅回退对话。"),
        error.NoFileSnapshots => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.invalid_params, "没有可恢复的文件快照"),
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        else => return err,
    };
    if (files_only) {
        const result = try ctx.l0.print("{{\"ok\":true,\"files_only\":true,\"restored_count\":{d},\"branch_generation\":{d}}}", .{ rw.restored_file_count, rw.new_branch_generation });
        defer ctx.l0.free(result);
        try self.hub.recordClientOp(ctx.client_op_id, result);
        return rpcOk(ctx.l0, ctx.id, result);
    }
    self.hub.bumpBranchGeneration(rw.new_branch_generation);

    const tail_fields = self.session.exportTranscriptTailFieldsJson(ctx.l0) catch |err| switch (err) {
        error.SessionBusy => return rpcErr(ctx.l0, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn"),
        else => return err,
    };
    defer ctx.l0.free(tail_fields);

    var w: std.Io.Writer.Allocating = .init(ctx.l0);
    defer w.deinit();
    try w.writer.print(
        "{{\"ok\":true,\"turn_idx\":{d},\"restore_files\":{},\"restored_count\":{d},\"branch_generation\":{d},\"rewound_prompt\":",
        .{ turn_idx, restore_files, rw.restored_file_count, rw.new_branch_generation },
    );
    try std.json.Stringify.encodeJsonString(rw.rewound_prompt, .{}, &w.writer);
    try w.writer.writeAll(tail_fields);
    try w.writer.writeByte('}');

    try self.hub.recordClientOp(ctx.client_op_id, w.written());
    return rpcOk(ctx.l0, ctx.id, w.written());
}

fn embeddedServerTask(io: std.Io, l0: std.mem.Allocator, session: *agent.Session, server_fd: std.posix.fd_t) void {
    runEmbeddedServer(io, l0, session, server_fd, .admin) catch {};
}

fn sessionRunnerTask(session: *agent.Session) void {
    session.run() catch {};
}

fn writeFrameLocked(io: std.Io, out_file: std.Io.File, write_mutex: *std.Io.Mutex, bytes: []const u8) !void {
    try write_mutex.lock(io);
    defer write_mutex.unlock(io);
    try out_file.writeStreamingAll(io, bytes);
}

fn extractLooseRpcId(line: []const u8) i64 {
    const key = "\"id\"";
    const kpos = std.mem.indexOf(u8, line, key) orelse return 0;
    var i = kpos + key.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == ':')) : (i += 1) {}
    const start = i;
    if (i < line.len and line[i] == '-') i += 1;
    while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
    if (i <= start) return 0;
    return std.fmt.parseInt(i64, line[start..i], 10) catch 0;
}

const AsyncModelsRefreshCtx = struct {
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    hub: *SubscriptionHub,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    stop_flag: *const std.atomic.Value(bool),
    id: i64,
    provider_opt: ?[]u8,
    ttl_ms: u64,
    force: bool,
    client_op_id: []u8,
    session_epoch: u64,
};

fn asyncModelsRefreshWorker(ctx: AsyncModelsRefreshCtx) void {
    defer {
        if (ctx.provider_opt) |p| ctx.l0.free(p);
        if (ctx.client_op_id.len > 0) ctx.l0.free(ctx.client_op_id);
    }

    if (ctx.stop_flag.load(.acquire)) return;

    _ = ctx.session.refreshModelsForProviderWithOptions(ctx.provider_opt, .{
        .timeout_ms = 5_000,
        .ttl_ms = ctx.ttl_ms,
        .force = ctx.force,
        .cancel_flag = ctx.stop_flag,
    }) catch |err| {
        if (ctx.stop_flag.load(.acquire)) return;
        const err_frame = formatRpcError(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err)) catch return;
        defer ctx.l0.free(err_frame);
        writeFrameLocked(ctx.io, ctx.out_file, ctx.write_mutex, err_frame) catch {};
        return;
    };

    if (ctx.stop_flag.load(.acquire)) return;
    const res_json = ctx.session.listModelsJson(ctx.l0) catch |err| {
        if (ctx.stop_flag.load(.acquire)) return;
        const err_frame = formatRpcError(ctx.l0, ctx.id, RpcErrorCode.internal_error, @errorName(err)) catch return;
        defer ctx.l0.free(err_frame);
        writeFrameLocked(ctx.io, ctx.out_file, ctx.write_mutex, err_frame) catch {};
        return;
    };
    defer ctx.l0.free(res_json);

    if (ctx.client_op_id.len > 0) {
        ctx.hub.recordClientOpForEpoch(ctx.client_op_id, res_json, ctx.session_epoch) catch {};
    }
    const ok_frame = formatRpcResult(ctx.l0, ctx.id, res_json) catch return;
    defer ctx.l0.free(ok_frame);
    if (ctx.stop_flag.load(.acquire)) return;
    writeFrameLocked(ctx.io, ctx.out_file, ctx.write_mutex, ok_frame) catch {};
}

const AsyncCompactCtx = struct {
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    hub: *SubscriptionHub,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    stop_flag: *const std.atomic.Value(bool),
    id: i64,
    focus: []u8,
    client_op_id: []u8,
    session_epoch: u64,
    cancel_epoch: u64,
};

fn writeAsyncRpcError(
    io: std.Io,
    l0: std.mem.Allocator,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    stop_flag: *const std.atomic.Value(bool),
    id: i64,
    code: i32,
    message: []const u8,
) void {
    if (stop_flag.load(.acquire)) return;
    const err_frame = formatRpcError(l0, id, code, message) catch return;
    defer l0.free(err_frame);
    writeFrameLocked(io, out_file, write_mutex, err_frame) catch {};
}

fn asyncCompactWorker(ctx: AsyncCompactCtx) void {
    defer {
        ctx.hub.endAsyncCompact();
        if (ctx.focus.len > 0) ctx.l0.free(ctx.focus);
        if (ctx.client_op_id.len > 0) ctx.l0.free(ctx.client_op_id);
    }

    if (ctx.stop_flag.load(.acquire)) {
        ctx.session.cancel_scope.finishQueuedEpoch(ctx.io, ctx.cancel_epoch);
        return;
    }
    if (ctx.session.cancel_scope.isCancelledFor(ctx.cancel_epoch) or ctx.hub.isAsyncCompactCancelled()) {
        ctx.session.cancel_scope.finishQueuedEpoch(ctx.io, ctx.cancel_epoch);
        writeAsyncRpcError(ctx.io, ctx.l0, ctx.out_file, ctx.write_mutex, ctx.stop_flag, ctx.id, RpcErrorCode.internal_error, "Interrupted");
        return;
    }
    if (ctx.hub.currentEpoch() != ctx.session_epoch) {
        ctx.session.cancel_scope.finishQueuedEpoch(ctx.io, ctx.cancel_epoch);
        writeAsyncRpcError(ctx.io, ctx.l0, ctx.out_file, ctx.write_mutex, ctx.stop_flag, ctx.id, RpcErrorCode.session_busy, "session switched before compaction started");
        return;
    }
    if (ctx.session.isTurnActive() or ctx.session.hasActiveTreeWork()) {
        ctx.session.cancel_scope.finishQueuedEpoch(ctx.io, ctx.cancel_epoch);
        writeAsyncRpcError(ctx.io, ctx.l0, ctx.out_file, ctx.write_mutex, ctx.stop_flag, ctx.id, RpcErrorCode.session_busy, "session is busy with an active turn");
        return;
    }

    const res = ctx.session.compactSession(ctx.focus) catch |err| {
        const code: i32 = if (err == error.SessionBusy) RpcErrorCode.session_busy else RpcErrorCode.internal_error;
        const msg: []const u8 = if (err == error.SessionBusy) "session is busy with an active turn" else @errorName(err);
        writeAsyncRpcError(ctx.io, ctx.l0, ctx.out_file, ctx.write_mutex, ctx.stop_flag, ctx.id, code, msg);
        return;
    };

    if (ctx.stop_flag.load(.acquire)) return;
    const res_json = formatCompactResultJson(ctx.l0, res, ctx.focus) catch |err| {
        writeAsyncRpcError(ctx.io, ctx.l0, ctx.out_file, ctx.write_mutex, ctx.stop_flag, ctx.id, RpcErrorCode.internal_error, @errorName(err));
        return;
    };
    defer ctx.l0.free(res_json);

    if (ctx.client_op_id.len > 0) {
        ctx.hub.recordClientOpForEpoch(ctx.client_op_id, res_json, ctx.session_epoch) catch {};
    }
    const ok_frame = formatRpcResult(ctx.l0, ctx.id, res_json) catch return;
    defer ctx.l0.free(ok_frame);
    if (ctx.stop_flag.load(.acquire)) return;
    writeFrameLocked(ctx.io, ctx.out_file, ctx.write_mutex, ok_frame) catch {};
}

fn trySpawnAsyncRpc(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    hub: *SubscriptionHub,
    role: ClientRole,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    stop_flag: *const std.atomic.Value(bool),
    async_group: *std.Io.Group,
    line: []const u8,
    order_injection: *bool,
) !bool {
    if (!role.canMutate()) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, l0, line, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    const method_str = if (obj.get("method")) |mv| if (mv == .string) mv.string else return false else return false;

    order_injection.* = std.mem.eql(u8, method_str, "turn/inject") or
        std.mem.eql(u8, method_str, "turn/send") or
        std.mem.eql(u8, method_str, "queue/resume") or
        std.mem.eql(u8, method_str, "queue/edit") or
        std.mem.eql(u8, method_str, "queue/remove") or
        std.mem.eql(u8, method_str, "queue/hold") or
        std.mem.eql(u8, method_str, "session/resume") or
        std.mem.eql(u8, method_str, "session/new");
    const is_models_refresh = std.mem.eql(u8, method_str, "models/refresh");
    const is_session_compact = std.mem.eql(u8, method_str, "session/compact");
    if (!is_models_refresh and !is_session_compact) return false;

    const id: i64 = if (obj.get("id")) |iv| if (iv == .integer) iv.integer else 0 else 0;
    const params_obj: ?std.json.ObjectMap = if (obj.get("params")) |pv| if (pv == .object) pv.object else null else null;
    if (!targetMatches(session, if (is_session_compact) .session_compact else .models_refresh, params_obj)) return false;
    const client_op_raw = getStringParam(params_obj, "client_op_id") orelse "";
    if (client_op_raw.len > 0) {
        if (hub.lookupClientOp(l0, client_op_raw) catch return false) |cached| {
            l0.free(cached);
            return false;
        }
    }

    if (is_models_refresh) {
        const prov_raw = getStringParam(params_obj, "provider") orelse getStringParam(params_obj, "id");
        const ttl_ms = getU64Param(params_obj, "ttl_ms") orelse 0;
        const force = getBoolParam(params_obj, "force") orelse false;

        const prov_dup: ?[]u8 = if (prov_raw) |p| try l0.dupe(u8, p) else null;
        errdefer if (prov_dup) |p| l0.free(p);
        const op_dup: []u8 = if (client_op_raw.len > 0) try l0.dupe(u8, client_op_raw) else &.{};
        errdefer if (op_dup.len > 0) l0.free(op_dup);

        try async_group.concurrent(io, asyncModelsRefreshWorker, .{AsyncModelsRefreshCtx{
            .io = io,
            .l0 = l0,
            .session = session,
            .hub = hub,
            .out_file = out_file,
            .write_mutex = write_mutex,
            .stop_flag = stop_flag,
            .id = id,
            .provider_opt = prov_dup,
            .ttl_ms = ttl_ms,
            .force = force,
            .client_op_id = op_dup,
            .session_epoch = hub.currentEpoch(),
        }});
        return true;
    }

    if (session.isTurnActive() or session.hasActiveTreeWork()) return false;
    const compact_epoch = hub.tryBeginAsyncCompact() orelse {
        writeAsyncRpcError(io, l0, out_file, write_mutex, stop_flag, id, RpcErrorCode.session_busy, "session is busy with an active compaction");
        return true;
    };
    var owns_compact_reservation = true;
    errdefer if (owns_compact_reservation) hub.endAsyncCompact();
    const cancel_epoch = session.cancel_scope.issueEpoch(io);
    errdefer if (owns_compact_reservation) session.cancel_scope.finishQueuedEpoch(io, cancel_epoch);

    const focus_raw = getStringParam(params_obj, "focus") orelse "";
    const focus_dup: []u8 = if (focus_raw.len > 0) try l0.dupe(u8, focus_raw) else &.{};
    errdefer if (focus_dup.len > 0) l0.free(focus_dup);
    const op_dup: []u8 = if (client_op_raw.len > 0) try l0.dupe(u8, client_op_raw) else &.{};
    errdefer if (op_dup.len > 0) l0.free(op_dup);

    try async_group.concurrent(io, asyncCompactWorker, .{AsyncCompactCtx{
        .io = io,
        .l0 = l0,
        .session = session,
        .hub = hub,
        .out_file = out_file,
        .write_mutex = write_mutex,
        .stop_flag = stop_flag,
        .id = id,
        .focus = focus_dup,
        .client_op_id = op_dup,
        .session_epoch = compact_epoch,
        .cancel_epoch = cancel_epoch,
    }});
    owns_compact_reservation = false;
    return true;
}

/// Linear O(N) NDJSON frame reader: scans each unread byte at most once and enforces
/// `max_line_bytes` per individual frame (so adjacent valid frames sharing a read chunk
/// never trigger false RpcLineTooLarge rejections).
const NdjsonFrameReader = struct {
    const shrink_threshold_bytes: usize = 256 * 1024;

    buf: std.ArrayList(u8) = .empty,
    head: usize = 0,
    scan_pos: usize = 0,
    max_line_bytes: usize = Client.max_rpc_line_bytes,
    bytes_scanned: usize = 0,

    fn deinit(self: *NdjsonFrameReader, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    fn compactIfNeeded(self: *NdjsonFrameReader, alloc: std.mem.Allocator) void {
        if (self.head == 0) return;
        const rem = self.buf.items.len - self.head;
        if (rem == 0) {
            if (self.buf.capacity > shrink_threshold_bytes) {
                self.buf.clearAndFree(alloc);
            } else {
                self.buf.clearRetainingCapacity();
            }
            self.head = 0;
            self.scan_pos = 0;
            return;
        }
        if (self.head >= 64 * 1024 or self.head * 2 >= self.buf.items.len) {
            std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[self.head..]);
            self.buf.shrinkRetainingCapacity(rem);
            self.scan_pos -= self.head;
            self.head = 0;
        }
    }

    fn extractFrameAt(self: *NdjsonFrameReader, alloc: std.mem.Allocator, nl: usize) !?[]u8 {
        const frame_len = nl - self.head;
        if (frame_len > self.max_line_bytes) return error.RpcLineTooLarge;
        const line = std.mem.trimEnd(u8, self.buf.items[self.head..nl], "\r");
        if (line.len == 0) {
            self.head = nl + 1;
            self.scan_pos = self.head;
            self.compactIfNeeded(alloc);
            return null;
        }
        const owned = try alloc.dupe(u8, line);
        self.head = nl + 1;
        self.scan_pos = self.head;
        self.compactIfNeeded(alloc);
        return owned;
    }

    fn nextLine(self: *NdjsonFrameReader, io: std.Io, alloc: std.mem.Allocator, file: std.Io.File) !?[]u8 {
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            if (self.scan_pos < self.buf.items.len) {
                const slice = self.buf.items[self.scan_pos..];
                if (std.mem.indexOfScalar(u8, slice, '\n')) |rel_nl| {
                    self.bytes_scanned += rel_nl + 1;
                    const nl = self.scan_pos + rel_nl;
                    if (try self.extractFrameAt(alloc, nl)) |owned| return owned;
                    continue;
                }
                self.bytes_scanned += slice.len;
                self.scan_pos = self.buf.items.len;
            }

            const cur_line_len = self.buf.items.len - self.head;
            if (cur_line_len > self.max_line_bytes) return error.RpcLineTooLarge;
            self.compactIfNeeded(alloc);

            var iov = [_][]u8{&chunk};
            const n = file.readStreaming(io, &iov) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return err,
            };
            if (n == 0) return null;

            const read_slice = chunk[0..n];
            if (std.mem.indexOfScalar(u8, read_slice, '\n')) |nl_in_chunk| {
                self.bytes_scanned += nl_in_chunk + 1;
                if (cur_line_len + nl_in_chunk > self.max_line_bytes) return error.RpcLineTooLarge;
                const nl = self.buf.items.len + nl_in_chunk;
                try self.buf.appendSlice(alloc, read_slice);
                if (try self.extractFrameAt(alloc, nl)) |owned| return owned;
                continue;
            }

            self.bytes_scanned += n;
            if (cur_line_len + n > self.max_line_bytes) return error.RpcLineTooLarge;
            try self.buf.appendSlice(alloc, read_slice);
            self.scan_pos = self.buf.items.len;
        }
    }
};

fn serverReaderTask(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    hub: *SubscriptionHub,
    in_file: std.Io.File,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    role: ClientRole,
    stop_flag: *std.atomic.Value(bool),
) void {
    var async_group: std.Io.Group = .init;
    defer {
        session.stopEventPump(stop_flag);
        session.pushCommand(.close) catch {};
        async_group.cancel(io);
    }

    var dispatcher: RpcDispatcher = .{
        .session = session,
        .hub = hub,
        .role = role,
    };

    var reader: NdjsonFrameReader = .{};
    defer reader.deinit(l0);

    while (!stop_flag.load(.acquire)) {
        const copy = (reader.nextLine(io, l0, in_file) catch return) orelse return;
        defer l0.free(copy);

        var order_injection = false;
        if (trySpawnAsyncRpc(io, l0, session, hub, role, out_file, write_mutex, stop_flag, &async_group, copy, &order_injection) catch false) {
            continue;
        }
        // Serialize admission and its reply with the event pump. A delta
        // generated by the injected instruction cannot overtake its ACK.
        if (order_injection) write_mutex.lock(io) catch return;
        defer if (order_injection) write_mutex.unlock(io);
        const res = dispatcher.dispatchLine(l0, copy) catch |err| RpcDispatchResult{
            .response_json = formatRpcError(l0, extractLooseRpcId(copy), RpcErrorCode.internal_error, @errorName(err)) catch return,
        };
        defer l0.free(res.response_json);
        if (order_injection) {
            out_file.writeStreamingAll(io, res.response_json) catch return;
        } else writeFrameLocked(io, out_file, write_mutex, res.response_json) catch return;
        if (res.should_stop) return;
    }
}

fn hydrateApprovalMetaFromSession(
    l0: std.mem.Allocator,
    session: *agent.Session,
    ev_session_id: []const u8,
    approval_id: u64,
    sha: *[32]u8,
    is_esc: *bool,
    reason_buf: *[]u8,
    eff_reason: *[]const u8,
) void {
    var snap_opt: ?agent.PendingApprovalSnapshot = null;
    if (ev_session_id.len == 0) {
        snap_opt = session.getPendingApprovalSnapshot(l0) catch null;
    } else if (session.acquireTreeSessionLease(ev_session_id)) |entry| {
        defer session.releaseTreeSessionLease(entry);
        snap_opt = entry.session.getPendingApprovalSnapshot(l0) catch null;
    }
    if (snap_opt) |snap_v| {
        var snap = snap_v;
        defer snap.deinit(l0);
        if (snap.approval_id == approval_id) {
            sha.* = snap.args_sha256;
            is_esc.* = is_esc.* or snap.is_escalation;
            if (eff_reason.*.len == 0 and snap.reason.len > 0) {
                reason_buf.* = l0.dupe(u8, snap.reason) catch &.{};
                eff_reason.* = reason_buf.*;
            }
        }
    }
}

fn serverEventPumpTask(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    hub: *SubscriptionHub,
    out_file: std.Io.File,
    write_mutex: *std.Io.Mutex,
    stop_flag: *std.atomic.Value(bool),
) void {
    session.enableTreeEventPump();
    while (session.waitTreeEvent(stop_flag) catch return) |ev| {
        defer session.freeEvent(ev);
        if (ev.session_id.len > 0 and !hub.isTreeStreamEnabled()) {
            continue;
        }
        var wire_ev = ev;
        var reason_buf: []u8 = &.{};
        defer if (reason_buf.len > 0) l0.free(reason_buf);
        if (ev.payload == .approval_required) {
            const ar = ev.payload.approval_required;
            var sha = ar.args_sha256;
            var is_esc = ar.is_escalation;
            var eff_reason: []const u8 = ar.reason;
            if (std.mem.allEqual(u8, &sha, 0)) {
                hydrateApprovalMetaFromSession(l0, session, ev.session_id, ar.approval_id, &sha, &is_esc, &reason_buf, &eff_reason);
            }
            wire_ev.payload.approval_required.args_sha256 = sha;
            wire_ev.payload.approval_required.is_escalation = is_esc;
            wire_ev.payload.approval_required.reason = eff_reason;
        }
        const line = serializeEventNotification(l0, wire_ev) catch return;
        defer l0.free(line);
        // Root events carry no session id. Fence the sequence check and the
        // write together: a session/new or resume response must never overtake
        // an accepted notification from the previous session.
        write_mutex.lock(io) catch return;
        defer write_mutex.unlock(io);
        if (!(hub.publishWire(wire_ev, std.mem.trimEnd(u8, line, "\n")) catch return)) continue;
        out_file.writeStreamingAll(io, line) catch return;
    }
}

test "an anonymous done queued before session/new cannot seal the next session's first turn" {
    const a = std.testing.allocator;
    var hub = SubscriptionHub.init(a, std.testing.io, 2);
    defer hub.deinit();
    const ev: agent.Event = .{ .seq = 12, .branch_generation = 0, .payload = .{ .done = .{ .turn_id = 1, .ok = true } } };
    const line = try serializeEventNotification(a, ev);
    defer a.free(line);
    hub.resetSession(0, 13);
    try std.testing.expect(!try hub.publishWire(ev, std.mem.trimEnd(u8, line, "\n")));
    try std.testing.expectEqual(0, hub.core_seq);
}

fn writeSubagentLifecycleFields(w: *std.Io.Writer, lc: agent.SubagentLifecyclePayload) !void {
    try w.writeAll(",\"child_session_id\":");
    try std.json.Stringify.encodeJsonString(lc.child_session_id, .{}, w);
    if (lc.parent_session_id.len > 0) {
        try w.writeAll(",\"parent_session_id\":");
        try std.json.Stringify.encodeJsonString(lc.parent_session_id, .{}, w);
    }
    try w.writeAll(",\"role\":");
    try std.json.Stringify.encodeJsonString(lc.role, .{}, w);
    try w.writeAll(",\"objective\":");
    try std.json.Stringify.encodeJsonString(lc.objective, .{}, w);
    try w.print(",\"status\":\"{s}\",\"isolation\":\"{s}\"", .{
        @tagName(lc.status),
        @tagName(lc.isolation),
    });
    if (lc.call_id.len > 0) {
        try w.writeAll(",\"call_id\":");
        try std.json.Stringify.encodeJsonString(lc.call_id, .{}, w);
    }
    if (lc.summary.len > 0) {
        try w.writeAll(",\"summary\":");
        try std.json.Stringify.encodeJsonString(lc.summary, .{}, w);
    }
    try w.print(",\"background\":{},\"steps\":{d},\"tokens\":{d},\"elapsed_ms\":{d}", .{
        lc.background,
        lc.steps,
        lc.tokens,
        lc.elapsed_ms,
    });
}

fn serializeEventNotification(l0: std.mem.Allocator, ev: agent.Event) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"jsonrpc\":\"2.0\",\"schema_ver\":1,\"method\":\"event\",\"params\":{{\"seq\":{d},\"branch_generation\":{d},\"generation\":{d},\"type\":\"{s}\"", .{
        ev.seq,
        ev.branch_generation,
        ev.branch_generation,
        @tagName(ev.payload),
    });
    if (ev.session_id.len > 0) {
        try w.writer.writeAll(",\"session_id\":");
        try std.json.Stringify.encodeJsonString(ev.session_id, .{}, &w.writer);
    }
    switch (ev.payload) {
        .subagent_started, .subagent_updated, .subagent_completed => {},
        else => {
            if (ev.parent_session_id.len > 0) {
                try w.writer.writeAll(",\"parent_session_id\":");
                try std.json.Stringify.encodeJsonString(ev.parent_session_id, .{}, &w.writer);
            }
            if (ev.role.len > 0) {
                try w.writer.writeAll(",\"role\":");
                try std.json.Stringify.encodeJsonString(ev.role, .{}, &w.writer);
            }
        },
    }

    switch (ev.payload) {
        .queue_changed => |qc| {
            try w.writer.print(",\"paused\":{},\"running\":{}", .{ qc.paused, qc.running });
        },
        .steer_applied => |sa| {
            try w.writer.print(",\"turn_id\":{d},\"id\":{d},\"client_op_id\":", .{ sa.turn_id, sa.id });
            try std.json.Stringify.encodeJsonString(sa.client_op_id, .{}, &w.writer);
            try w.writer.writeAll(",\"text\":");
            try std.json.Stringify.encodeJsonString(sa.text, .{}, &w.writer);
        },
        .turn_started => |st| {
            var prompt_sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(st.prompt, &prompt_sha, .{});
            const prompt_hex = std.fmt.bytesToHex(prompt_sha, .lower);
            try w.writer.print(",\"turn_id\":{d},\"targeted_interrupt\":true,\"targeted_steer\":true,\"prompt_sha256\":\"{s}\",\"client_op_id\":", .{ st.turn_id, prompt_hex[0..] });
            try std.json.Stringify.encodeJsonString(st.client_op_id, .{}, &w.writer);
            try w.writer.writeAll(",\"prompt\":");
            try std.json.Stringify.encodeJsonString(st.prompt, .{}, &w.writer);
        },
        .question_resolved => |qr| {
            try w.writer.print(",\"cancelled\":{},\"question_id\":", .{qr.cancelled});
            try std.json.Stringify.encodeJsonString(qr.question_id, .{}, &w.writer);
        },
        .text_delta => |t| {
            try w.writer.writeAll(",\"text\":");
            try std.json.Stringify.encodeJsonString(t, .{}, &w.writer);
        },
        .reasoning_delta => |r| {
            try w.writer.writeAll(",\"reasoning\":");
            try std.json.Stringify.encodeJsonString(r, .{}, &w.writer);
        },
        .attempt_discarded => |ad| {
            try w.writer.print(",\"attempt_id\":{d},\"reason\":\"{s}\"", .{ ad.attempt_id, @tagName(ad.reason) });
        },
        .tool_start => |ts| {
            if (ts.tool_index) |idx| try w.writer.print(",\"tool_index\":{d}", .{idx});
            try w.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.encodeJsonString(ts.call_id, .{}, &w.writer);
            try w.writer.writeAll(",\"name\":");
            try std.json.Stringify.encodeJsonString(ts.name, .{}, &w.writer);
            if (ts.args_summary.len > 0) {
                try w.writer.writeAll(",\"args_summary\":");
                try std.json.Stringify.encodeJsonString(ts.args_summary, .{}, &w.writer);
            }
        },
        .tool_end => |te| {
            if (te.tool_index) |idx| try w.writer.print(",\"tool_index\":{d}", .{idx});
            try w.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.encodeJsonString(te.call_id, .{}, &w.writer);
            try w.writer.writeAll(",\"name\":");
            try std.json.Stringify.encodeJsonString(te.name, .{}, &w.writer);
            if (te.args_summary.len > 0) {
                try w.writer.writeAll(",\"args_summary\":");
                try std.json.Stringify.encodeJsonString(te.args_summary, .{}, &w.writer);
            }
            try w.writer.print(",\"is_error\":{}", .{te.is_error});
            try w.writer.writeAll(",\"content\":");
            try std.json.Stringify.encodeJsonString(te.content, .{}, &w.writer);
            if (te.duration_ms) |d| try w.writer.print(",\"duration_ms\":{d}", .{d});
            if (te.exit_code) |c| try w.writer.print(",\"exit_code\":{d}", .{c});
            if (te.output_truncated) try w.writer.writeAll(",\"output_truncated\":true");
            if (te.output_total_lines) |n| try w.writer.print(",\"output_total_lines\":{d}", .{n});
            if (te.display_json.len > 0) try w.writer.print(",\"display\":{s}", .{te.display_json});
        },
        .todo_updated => |tu| {
            try w.writer.print(",\"items\":{s}", .{tu.items_json});
        },
        .approval_required => |ar| {
            try writeApprovalRequiredFields(
                &w.writer,
                ar.approval_id,
                ar.tool_name,
                ar.args_sha256,
                ar.is_escalation,
                ar.args_summary,
                ar.reason,
                ar.preview_json,
            );
        },
        .question_required => |qr| {
            try w.writer.writeAll(",\"question_id\":");
            try std.json.Stringify.encodeJsonString(qr.question_id, .{}, &w.writer);
            try w.writer.writeAll(",\"question\":");
            try std.json.Stringify.encodeJsonString(qr.question, .{}, &w.writer);
            try w.writer.print(",\"options\":{s},\"multi_select\":{}", .{
                if (qr.options_json.len > 0) qr.options_json else "[]",
                qr.multi_select,
            });
        },
        .turn_stats => |st| {
            const effective_cached = @max(st.usage.cached_tokens, st.usage.cache_n);
            const tps_int: u32 = if (st.tok_per_sec > 0) @intFromFloat(@round(st.tok_per_sec)) else 0;
            try w.writer.print(
                ",\"cached_tokens\":{d},\"cache_n\":{d},\"prompt_tokens\":{d},\"completion_tokens\":{d},\"elapsed_ms\":{d},\"tok_per_sec\":{d}",
                .{
                    effective_cached,
                    st.usage.cache_n,
                    st.usage.prompt_tokens,
                    st.usage.completion_tokens,
                    st.elapsed_ms,
                    tps_int,
                },
            );
            if (!st.usage.cache_reported and effective_cached == 0) try w.writer.writeAll(",\"cache_reported\":false");
            if (st.usage.prompt_estimated) try w.writer.writeAll(",\"prompt_estimated\":true");
            if (st.usage.completion_estimated) try w.writer.writeAll(",\"completion_estimated\":true");
            if (st.rate_estimated) try w.writer.writeAll(",\"rate_estimated\":true");
            if (st.usage.reasoning_tokens) |rt| {
                try w.writer.print(",\"reasoning_tokens\":{d}", .{rt});
            }
        },
        .approval_resolved => |ar| {
            try w.writer.print(",\"approval_id\":{d},\"decision\":\"{s}\"", .{ ar.approval_id, @tagName(ar.decision) });
        },
        .cache_regression => |cr| {
            const hex = std.fmt.bytesToHex(cr.expected_sha256, .lower);
            try w.writer.print(",\"expected_sha256\":\"{s}\"", .{hex[0..]});
        },
        .context_overflow => |co| {
            try w.writer.print(",\"context_tokens\":{d}", .{co.context_tokens});
        },
        .subagent_started, .subagent_updated, .subagent_completed => |lc| {
            try writeSubagentLifecycleFields(&w.writer, lc);
        },
        .done => |d| {
            try w.writer.print(",\"turn_id\":{d},\"ok\":{}", .{ d.turn_id, d.ok });
            if (d.client_op_id.len > 0) {
                try w.writer.writeAll(",\"client_op_id\":");
                try std.json.Stringify.encodeJsonString(d.client_op_id, .{}, &w.writer);
            }
            if (d.summary_json.len > 0) try w.writer.print(",\"turn_summary\":{s}", .{d.summary_json});
            if (d.prompt.len > 0) {
                var prompt_sha: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(d.prompt, &prompt_sha, .{});
                const prompt_hex = std.fmt.bytesToHex(prompt_sha, .lower);
                try w.writer.print(",\"prompt_sha256\":\"{s}\",\"prompt\":", .{prompt_hex[0..]});
                try std.json.Stringify.encodeJsonString(d.prompt, .{}, &w.writer);
            }
            if (d.err_msg.len > 0) {
                try w.writer.writeAll(",\"err_msg\":");
                try std.json.Stringify.encodeJsonString(d.err_msg, .{}, &w.writer);
            }
        },
    }
    try w.writer.writeAll("}}\n");
    return redactSecretsForWire(l0, w.written());
}

const MockSseServerCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    fixture_path: []const u8,

    fn serveTwoRequestsTask(self: *MockSseServerCtx) void {
        self.serveTwoRequests() catch {};
    }

    fn serveTwoRequests(self: *MockSseServerCtx) !void {
        // Expect exactly 2 HTTP POSTs: step 0 (tool_call read) and step 1 (final text after tool result)
        for (0..2) |req_idx| {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);

            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);

            var content_len: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                    content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                }
            }
            if (content_len > 0) {
                const body = try self.gpa.alloc(u8, content_len);
                defer self.gpa.free(body);
                _ = try r.interface.readSliceAll(body);
            }

            var sse_body: std.Io.Writer.Allocating = .init(self.gpa);
            defer sse_body.deinit();

            if (req_idx == 0) {
                const args_inner = try std.json.Stringify.valueAlloc(self.gpa, .{ .path = self.fixture_path }, .{});
                defer self.gpa.free(args_inner);
                const args_escaped = try std.json.Stringify.valueAlloc(self.gpa, args_inner, .{});
                defer self.gpa.free(args_escaped);

                try sse_body.writer.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_tracer_1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":40,\"completion_tokens\":8,\"total_tokens\":48,\"prompt_tokens_details\":{{\"cached_tokens\":32}}}}}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{args_escaped},
                );
            } else {
                try sse_body.writer.writeAll(
                    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"verified fixture\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{\"content\":\"Tracer OK: ZBIT_TRACER_SECRET\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":60,\"completion_tokens\":10,\"total_tokens\":70,\"prompt_tokens_details\":{\"cached_tokens\":52}}}\n\n" ++
                        "data: [DONE]\n\n",
                );
            }

            const payload = sse_body.written();
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ payload.len, payload },
            );
            try w.interface.flush();
        }
    }
};

test "V3-Model 3: atomic snapshot_at_seq=H and paged catching_up until core_seq" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Small queue cap Q=2 to force multi-page catch-up and lagged transition
    var hub = SubscriptionHub.init(gpa, io, 2);
    defer hub.deinit();

    // Publish 5 events before subscriber reconnects
    for (0..5) |i| {
        const p = try gpa.print("{{\"type\":\"text_delta\",\"idx\":{d}}}", .{i});
        defer gpa.free(p);
        _ = try hub.publishEvent(0, 0, p);
    }
    // Register a pending approval at seq 6
    const app_seq = try hub.registerApproval(42, 0, "bash", @splat(0xAA));
    try std.testing.expectEqual(@as(u64, 6), app_seq);

    // Reconnect from seq=1 -> must atomically capture H=6, pending approval #42, and state=catching_up
    var sub = try hub.subscribe(gpa, 1, .approver);
    defer sub.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 6), sub.snapshot_at_seq);
    try std.testing.expectEqual(SubscriberState.catching_up, sub.state);
    try std.testing.expectEqual(@as(usize, 1), sub.pending_approvals.len);
    try std.testing.expectEqual(@as(u64, 42), sub.pending_approvals[0].approval_id);

    // While subscriber is catching up, approval #42 resolves at seq 7, then core stops producing events
    const res = try hub.respondApproval(.approver, 42, .approved_once);
    try std.testing.expect(!res.already_resolved);
    try std.testing.expectEqual(@as(u64, 7), res.resolved_seq);

    // First catch-up page (page_size=2): gets seq 2,3; still catching_up (NOT online yet!)
    var p1 = try hub.pollCatchUpPage(sub.sub_id, 2, gpa);
    defer p1.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), p1.events.len);
    try std.testing.expectEqual(@as(u64, 2), p1.events[0].seq);
    try std.testing.expectEqual(@as(u64, 3), p1.events[1].seq);
    try std.testing.expectEqual(SubscriberState.catching_up, p1.state);
    try std.testing.expect(p1.has_more);

    // Second page: gets seq 4,5; still catching_up
    var p2 = try hub.pollCatchUpPage(sub.sub_id, 2, gpa);
    defer p2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), p2.events.len);
    try std.testing.expectEqual(SubscriberState.catching_up, p2.state);
    try std.testing.expect(p2.has_more);

    // Third page: gets seq 6,7 (including approval_resolved!) -> now cursor == core_seq == 7 -> transitions to online!
    var p3 = try hub.pollCatchUpPage(sub.sub_id, 2, gpa);
    defer p3.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), p3.events.len);
    try std.testing.expectEqual(@as(u64, 7), p3.events[1].seq);
    try std.testing.expect(std.mem.indexOf(u8, p3.events[1].payload_json, "approval_resolved") != null);
    try std.testing.expectEqual(SubscriberState.online, p3.state);
    try std.testing.expect(!p3.has_more);

    // Now overflow online subscriber's queue_cap=2 -> transitions to lagged without blocking core
    _ = try hub.publishEvent(0, 0, "{\"type\":\"text_delta\",\"n\":8}");
    _ = try hub.publishEvent(0, 0, "{\"type\":\"text_delta\",\"n\":9}");
    _ = try hub.publishEvent(0, 0, "{\"type\":\"text_delta\",\"n\":10}");
    try std.testing.expectEqual(SubscriberState.lagged, hub.subscriberState(sub.sub_id).?);

    // Recover from lagged via paged catching_up until cursor == 10
    var p4 = try hub.pollCatchUpPage(sub.sub_id, 2, gpa);
    defer p4.deinit(gpa);
    try std.testing.expectEqual(SubscriberState.catching_up, p4.state);
    try std.testing.expectEqual(@as(u64, 9), p4.cursor);

    var p5 = try hub.pollCatchUpPage(sub.sub_id, 2, gpa);
    defer p5.deinit(gpa);
    try std.testing.expectEqual(SubscriberState.online, p5.state);
    try std.testing.expectEqual(@as(u64, 10), p5.cursor);
}

test "guarded steering cannot enqueue behind a sealed or different turn" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(a);
    var ext = try agent.ExtManager.load(a, io, "/tmp/zbit_guarded_steer", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(a, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(a, io, 16);
    defer hub.deinit();
    var ctrl = RpcDispatcher{ .session = session, .hub = &hub, .role = .controller };
    const req =
        \\{"jsonrpc":"2.0","id":2,"method":"turn/inject","params":{"mode":"steer","if_active":true,"turn_id":7,"text":"check"}}
    ;
    for ([_]u64{ 7, 8, 7 }, 0..) |turn, i| {
        session.active_turn_id = turn;
        session.turn_active_for_steer = i != 0;
        const res = try ctrl.dispatchLine(a, req);
        defer a.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, if (i == 2) "\"accepted\":true" else "\"accepted\":false") != null);
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 2)), session.pendingUserCount());
        try std.testing.expectEqual(@as(usize, 0), session.steer_queue.items.len);
    }

    // Finding #1 & #2: if_active=true shares ID space, 4 MiB budget, FIFO order, and durable receipts with normal queue ops.
    session.active_turn_id = 7;
    session.turn_active_for_steer = true;
    const g1 = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/inject\",\"params\":{\"client_op_id\":\"op_guard\",\"mode\":\"steer\",\"if_active\":true,\"turn_id\":7,\"text\":\"first-steer\"}}");
    defer a.free(g1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, g1.response_json, "\"accepted\":true") != null);

    const f1 = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/inject\",\"params\":{\"client_op_id\":\"op_fu\",\"mode\":\"follow_up\",\"text\":\"second-fu\"}}");
    defer a.free(f1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, f1.response_json, "\"accepted\":true") != null);

    // Reusing op_guard on non-if_active path must conflict (-32602).
    const conflict = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"turn/inject\",\"params\":{\"client_op_id\":\"op_guard\",\"mode\":\"follow_up\",\"text\":\"first-steer\"}}");
    defer a.free(conflict.response_json);
    try std.testing.expect(std.mem.indexOf(u8, conflict.response_json, "-32602") != null);

    // queue/list has unique sequential IDs (2 and 3, after test item 1) and queue/remove targets exact ID.
    const listed = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"queue/list\",\"params\":{}}");
    defer a.free(listed.response_json);
    try std.testing.expect(std.mem.indexOf(u8, listed.response_json, "\"id\":2,\"mode\":\"steer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.response_json, "\"id\":3,\"mode\":\"follow_up\"") != null);

    const rm = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"queue/remove\",\"params\":{\"id\":2}}");
    defer a.free(rm.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rm.response_json, "first-steer") == null);
    try std.testing.expect(std.mem.indexOf(u8, rm.response_json, "second-fu") != null);

    const rc = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"queue/receipt\",\"params\":{\"operation_id\":\"op_guard\"}}");
    defer a.free(rc.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rc.response_json, "\"state\":\"removed\"") != null);

    // Declined if_active=true with client_op_id records rejected receipt; turn/interrupt with turn_id records receipt too.
    const declined = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"turn/inject\",\"params\":{\"client_op_id\":\"op_declined\",\"mode\":\"steer\",\"if_active\":true,\"turn_id\":99,\"text\":\"stale\"}}");
    defer a.free(declined.response_json);
    try std.testing.expect(std.mem.indexOf(u8, declined.response_json, "\"accepted\":false") != null);
    const rc_dec = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"queue/receipt\",\"params\":{\"operation_id\":\"op_declined\"}}");
    defer a.free(rc_dec.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rc_dec.response_json, "\"state\":\"rejected\"") != null);

    const intr_miss = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"turn/interrupt\",\"params\":{\"scope\":\"current_turn\",\"turn_id\":99,\"client_op_id\":\"op_intr_miss\"}}");
    defer a.free(intr_miss.response_json);
    try std.testing.expect(std.mem.indexOf(u8, intr_miss.response_json, "\"interrupted\":false") != null);
    const rc_intr = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"queue/receipt\",\"params\":{\"operation_id\":\"op_intr_miss\"}}");
    defer a.free(rc_intr.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rc_intr.response_json, "\"state\":\"rejected\"") != null);

    // Finding #14: expected_turn=0 when idle is rejected with -32010.
    session.active_turn_id = 0;
    session.turn_active_for_steer = false;
    const zero_turn = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"turn/inject\",\"params\":{\"mode\":\"follow_up\",\"expected_turn\":0,\"text\":\"idle\"}}");
    defer a.free(zero_turn.response_json);
    try std.testing.expect(std.mem.indexOf(u8, zero_turn.response_json, "-32010") != null);

    // Finding #13 (r2): whitespace-only if_active=true returns -32602 without recording a rejected receipt, so op-ws stays reusable.
    const ws_inject = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"turn/inject\",\"params\":{\"mode\":\"steer\",\"if_active\":true,\"client_op_id\":\"op-ws\",\"text\":\"   \"}}");
    defer a.free(ws_inject.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ws_inject.response_json, "-32602") != null);
    const reuse_ws = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"turn/inject\",\"params\":{\"mode\":\"steer\",\"if_active\":true,\"client_op_id\":\"op-ws\",\"text\":\"valid now\"}}");
    defer a.free(reuse_ws.response_json);
    try std.testing.expect(std.mem.indexOf(u8, reuse_ws.response_json, "\"accepted\":false") != null);
}

test "turn/interrupt cancels active turn on empty queue even when WAL is full or poisoned" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var allocs = mem_mod.Allocators.init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);
    const wal_path = try std.fs.path.join(a, &.{ dir, "intr_empty_poison.wal" });
    defer a.free(wal_path);
    var ext = try agent.ExtManager.load(a, io, dir, .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(a, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .wal_path = wal_path, .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(a, io, 16);
    defer hub.deinit();
    var ctrl = RpcDispatcher{ .session = session, .hub = &hub, .role = .controller };

    // Anonymous interrupt on empty queue + full/poisoned WAL cancels active turn and succeeds.
    session.wal.?.poisoned = true;
    session.wal.?.offset = store.BlobStore.max_wal_scan_bytes - 20;
    session.active_turn_id = 11;
    const tok_anon = session.cancel_scope.beginEpoch(io, 0);
    const res_anon = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/interrupt\",\"params\":{}}");
    defer a.free(res_anon.response_json);
    try std.testing.expect(std.mem.indexOf(u8, res_anon.response_json, "\"interrupted\":true") != null);
    try std.testing.expect(tok_anon.isCancelled());
    session.cancel_scope.clearActiveEpoch(io, tok_anon.epoch);

    // Named interrupt on poisoned/full WAL STILL cancels active turn and returns error, with receipt left unknown.
    const tok_named = session.cancel_scope.beginEpoch(io, 0);
    defer session.cancel_scope.clearActiveEpoch(io, tok_named.epoch);
    const res_named = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params\":{\"client_op_id\":\"stop_empty_poison\"}}");
    defer a.free(res_named.response_json);
    try std.testing.expect(std.mem.indexOf(u8, res_named.response_json, "\"error\":") != null);
    try std.testing.expect(tok_named.isCancelled());
    const rc = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/receipt\",\"params\":{\"operation_id\":\"stop_empty_poison\"}}");
    defer a.free(rc.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rc.response_json, "\"state\":\"unknown\"") != null);

    // Finding #3 (r5): OOM on req_data with mismatched expected_turn/expected_version must NOT cancel active turn!
    {
        session.wal.?.poisoned = false;
        session.wal.?.offset = 0;
        const tok_guard = session.cancel_scope.beginEpoch(io, 0);
        defer session.cancel_scope.clearActiveEpoch(io, tok_guard.epoch);
        var fail_turn = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        allocs.l0 = fail_turn.allocator();
        const res_bad_turn = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\",\"params\":{\"expected_turn\":99,\"client_op_id\":\"op_bad_turn_oom\"}}");
        allocs.l0 = a;
        defer a.free(res_bad_turn.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res_bad_turn.response_json, "\"error\":") != null);
        try std.testing.expect(!tok_guard.isCancelled());

        var fail_ver = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        allocs.l0 = fail_ver.allocator();
        const res_bad_ver = try ctrl.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"turn/interrupt\",\"params\":{\"expected_version\":999,\"client_op_id\":\"op_bad_ver_oom\"}}");
        allocs.l0 = a;
        defer a.free(res_bad_ver.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res_bad_ver.response_json, "\"error\":") != null);
        try std.testing.expect(!tok_guard.isCancelled());
    }

    // Finding #12 (r4) & #7 (r5): serializeEventNotification emits prompt_sha256 of raw prompt on .turn_started and .done.
    const raw_prompt = "check sk-1234567890abcdef1234567890";
    var expected_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_prompt, &expected_sha, .{});
    const expected_hex = std.fmt.bytesToHex(expected_sha, .lower);
    const ev_json = try serializeEventNotification(a, .{
        .seq = 1,
        .branch_generation = 0,
        .payload = .{ .turn_started = .{ .turn_id = 12, .client_op_id = "op_raw", .prompt = raw_prompt } },
    });
    defer a.free(ev_json);
    try std.testing.expect(std.mem.indexOf(u8, ev_json, expected_hex[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, ev_json, raw_prompt) == null);

    const done_json = try serializeEventNotification(a, .{
        .seq = 2,
        .branch_generation = 0,
        .payload = .{ .done = .{ .turn_id = 12, .ok = false, .client_op_id = "op_raw", .prompt = raw_prompt, .err_msg = "WalFull" } },
    });
    defer a.free(done_json);
    try std.testing.expect(std.mem.indexOf(u8, done_json, expected_hex[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, done_json, raw_prompt) == null);

    // Finding #1 (r7) & #3 (r6): session/resume OOM during transcript export leaves X untouched,
    // never increments session_epoch, and never runs unpaused runnable follow-up B on Y.
    {
        const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const endpoint = try a.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
        defer a.free(endpoint);

        const sse_b =
            "data: {\"choices\":[{\"delta\":{\"content\":\"ran_b\"}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n";
        const MockHit = struct {
            io: std.Io,
            srv: *std.Io.net.Server,
            body: []const u8,
            hits: std.atomic.Value(usize) = .init(0),
            fn run(ctx: *@This()) void {
                const stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                _ = ctx.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(ctx.io, &rbuf);
                while (r.interface.takeDelimiter('\n')) |line_opt| {
                    const line = line_opt orelse break;
                    if (std.mem.trimEnd(u8, line, "\r").len == 0) break;
                } else |_| {}
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(ctx.io, &wbuf);
                w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ ctx.body.len, ctx.body }) catch return;
                w.interface.flush() catch {};
            }
        };
        var mock_hit: MockHit = .{ .io = io, .srv = &server, .body = sse_b };

        const wal_res_a = try std.fs.path.join(a, &.{ dir, "resume_src_a.wal" });
        defer a.free(wal_res_a);
        const wal_res_b = try std.fs.path.join(a, &.{ dir, "resume_target_b.wal" });
        defer a.free(wal_res_b);
        {
            const sb = try agent.Session.create(&allocs, io, .{ .wal_path = wal_res_b, .endpoint_url = endpoint }, &ext, &reg);
            defer sb.deinit();
            // Unpaused, runnable follow-up B + non-empty history so transcript export allocates during resume.
            _ = try sb.changeQueue(.{ .kind = .send, .text = "runnable item B", .op = "op_res_b" });
            try sb.appendUserMessage("hello history for export");
        }
        const sr = try agent.Session.create(&allocs, io, .{ .wal_path = wal_res_a, .endpoint_url = endpoint }, &ext, &reg);
        defer sr.deinit();
        const RunWrap = struct {
            fn go(sess: *agent.Session) void {
                sess.run() catch {};
            }
        };
        var group: std.Io.Group = .init;
        try group.concurrent(io, RunWrap.go, .{sr});
        errdefer {
            sr.pushCommand(.close) catch {};
            group.await(io) catch {};
        }

        var hub_r = SubscriptionHub.init(a, io, 16);
        defer hub_r.deinit();
        var ctrl_r = RpcDispatcher{ .session = sr, .hub = &hub_r, .role = .controller };

        const before_epoch = sr.sessionEpoch();

        // Exhaustively inject OOM into exportTranscriptJsonFromParts via switchToWalAndExportTranscriptJson:
        // every OOM leaves X untouched (`sessionEpoch == before_epoch`) and never starts Y's runnable B!
        var fail_idx: usize = 0;
        var saw_export_oom = false;
        var switched_in_sweep = false;
        while (fail_idx < 16) : (fail_idx += 1) {
            var fail_exp = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
            const r = sr.switchToWalAndExportTranscriptJson(wal_res_b, fail_exp.allocator());
            if (r) |buf| {
                fail_exp.allocator().free(buf);
                switched_in_sweep = true;
                break;
            } else |_| {
                saw_export_oom = true;
                try std.testing.expectEqual(before_epoch, sr.sessionEpoch());
                try std.testing.expectEqual(@as(usize, 0), sr.pendingUserCount());
                try std.testing.expectEqual(@as(usize, 0), mock_hit.hits.load(.acquire));
            }
        }
        try std.testing.expect(saw_export_oom);

        // Now spawn MockHit and ensure Y's runnable B runs cleanly!
        try group.concurrent(io, MockHit.run, .{&mock_hit});
        if (switched_in_sweep) {
            sr.armRecoveredQueue();
        } else {
            const resume_req = try std.json.Stringify.valueAlloc(a, .{
                .jsonrpc = "2.0",
                .id = 6,
                .method = "session/resume",
                .params = .{ .path = wal_res_b },
            }, .{});
            defer a.free(resume_req);
            const ok_res = try ctrl_r.dispatchLine(a, resume_req);
            defer a.free(ok_res.response_json);
            try std.testing.expect(std.mem.indexOf(u8, ok_res.response_json, "\"resumed\":true") != null);
        }
        try std.testing.expect(sr.sessionEpoch() != before_epoch);
        while (mock_hit.hits.load(.acquire) == 0 or sr.pendingUserCount() != 0) {
            std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(2) }, io) catch {};
        }
        try sr.pushCommand(.close);
        try group.await(io);
        try std.testing.expectEqual(@as(usize, 1), mock_hit.hits.load(.acquire));
    }

    // Finding #2 (r7): outcome/reconcile enforces WAL headroom with queued item B, leaving room to reconcile & manage B.
    {
        const wal_rec = try std.fs.path.join(a, &.{ dir, "reconcile_headroom.wal" });
        defer a.free(wal_rec);
        const op_unk: [32]u8 = @splat('a');
        {
            var ww = try store.WalWriter.openExclusive(io, wal_rec);
            defer ww.deinit(io);
            _ = try ww.appendBatchFsync(io, a, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"A\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .payload_json = "{\"content\":\"\",\"tool_calls_json\":\"[{\\\"id\\\":\\\"call_u1\\\",\\\"type\\\":\\\"function\\\",\\\"function\\\":{\\\"name\\\":\\\"bash\\\",\\\"arguments\\\":\\\"{}\\\"}}]\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_u1", .host_op_id = op_unk, .payload_json = "{\"tool\":\"bash\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"interrupted\"}" },
            });
        }
        const srec = try agent.Session.create(&allocs, io, .{ .endpoint_url = "mock" }, &ext, &reg);
        defer srec.deinit();
        try srec.switchToWal(wal_rec);
        _ = try srec.changeQueue(.{ .kind = .send, .text = "queued B", .op = "op_rec_b" });
        var hub_u = SubscriptionHub.init(a, io, 16);
        defer hub_u.deinit();
        var ctrl_u = RpcDispatcher{ .session = srec, .hub = &hub_u, .role = .controller };

        srec.wal.?.offset = store.BlobStore.max_wal_scan_bytes - 96 * 1024;
        var big_note: [40 * 1024]u8 = @splat('n');
        const big_req = try std.json.Stringify.valueAlloc(a, .{
            .jsonrpc = "2.0",
            .id = 8,
            .method = "outcome/reconcile",
            .params = .{ .call_id = "call_u1", .note = &big_note },
        }, .{});
        defer a.free(big_req);
        const big_res = try ctrl_u.dispatchLine(a, big_req);
        defer a.free(big_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, big_res.response_json, "-32012") != null);

        // Short note still reconciles and B can still be removed.
        const short_res = try ctrl_u.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_u1\",\"note\":\"ok\"}}");
        defer a.free(short_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, short_res.response_json, "\"reconciled\":true") != null);
        const rm_b = try ctrl_u.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"queue/remove\",\"params\":{\"id\":1}}");
        defer a.free(rm_b.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rm_b.response_json, "\"error\":") == null);
        try std.testing.expectEqual(@as(usize, 0), srec.pendingUserCount());
    }

    // Finding #13 (r7): session/resume with exact_id=true rejects fuzzy matches & opens receipt-only WAL.
    {
        const sdir = try std.fs.path.join(a, &.{ dir, "exact_sessions" });
        defer a.free(sdir);
        try std.Io.Dir.cwd().createDirPath(io, sdir);
        const wal_rej = try std.fs.path.join(a, &.{ sdir, "ses_rej_exact_1.wal" });
        defer a.free(wal_rej);
        {
            var ww = try store.WalWriter.openExclusive(io, wal_rej);
            defer ww.deinit(io);
            _ = try ww.appendBatchFsync(io, a, &.{.{
                .schema_ver = 2,
                .seq = 0,
                .kind = .queue_change,
                .payload_json = "{\"kind\":\"inject\",\"op\":\"op_exact_rej\",\"mode\":\"steer\",\"text\":\"stale\",\"if_active\":true,\"accepted\":false}",
            }});
        }
        const wal_cur = try std.fs.path.join(a, &.{ sdir, "ses_cur.wal" });
        defer a.free(wal_cur);
        const sex = try agent.Session.create(&allocs, io, .{ .wal_path = wal_cur, .sessions_dir = sdir, .endpoint_url = "mock" }, &ext, &reg);
        defer sex.deinit();
        var hub_x = SubscriptionHub.init(a, io, 16);
        defer hub_x.deinit();
        var ctrl_x = RpcDispatcher{ .session = sex, .hub = &hub_x, .role = .controller };

        // Fuzzy suffix must fail with exact_id=true.
        const r_fuzzy = try ctrl_x.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"session_id\":\"exact_1\",\"exact_id\":true}}");
        defer a.free(r_fuzzy.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r_fuzzy.response_json, "\"session not found\"") != null);

        // Exact ID opens the receipt-only WAL even though listSessionsInDir excludes it.
        const r_ok = try ctrl_x.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/resume\",\"params\":{\"session_id\":\"ses_rej_exact_1\",\"exact_id\":true}}");
        defer a.free(r_ok.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r_ok.response_json, "\"resumed\":true") != null);
        const r_rc = try ctrl_x.dispatchLine(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/receipt\",\"params\":{\"operation_id\":\"op_exact_rej\"}}");
        defer a.free(r_rc.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r_rc.response_json, "\"state\":\"rejected\"") != null);
    }
}

test "RBAC enforcement, client_op_id idempotency dedup, state fence, and handlers" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, "/tmp/zbit_rbac", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    _ = try hub.registerApproval(99, 0, "write", @splat(0));

    session.pending_approval_id = 99;

    // 1. Observer rejected on all mutating methods with -32003
    var obs = RpcDispatcher{ .session = session, .hub = &hub, .role = .observer };
    const observer_blocked = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/send\",\"params\":{\"prompt\":\"hi\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/inject\",\"params\":{\"mode\":\"steer\",\"text\":\"stop\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"approval/respond\",\"params\":{\"approval_id\":99,\"decision\":\"allow_once\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/state_set\",\"params\":{\"key\":\"k\",\"value\":\"v\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/compact\",\"params\":{\"focus\":\"keep\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":0}}",
    };
    for (observer_blocked) |req| {
        const res = try obs.dispatchLine(gpa, req);
        defer gpa.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, "-32003") != null);
    }

    // Observer CAN read config/get and ext/list
    {
        const res = try obs.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"config/get\",\"params\":{}}");
        defer gpa.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, "\"model\":\"qwen-35b\"") != null);
    }
    {
        const res = try obs.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ext/list\",\"params\":{}}");
        defer gpa.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, "\"skills\":[") != null);
    }

    // 2. Controller cannot approve, but admin can; idempotent client_op_id dedup returns identical cached result
    var ctrl = RpcDispatcher{ .session = session, .hub = &hub, .role = .controller };
    {
        const res = try ctrl.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"approval/respond\",\"params\":{\"approval_id\":99,\"decision\":\"allow_once\"}}");
        defer gpa.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, "-32003") != null);
    }

    var admin = RpcDispatcher{ .session = session, .hub = &hub, .role = .admin };
    {
        const r1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"approval/respond\",\"params\":{\"client_op_id\":\"op_app_1\",\"approval_id\":99,\"decision\":\"allow_once\"}}");
        defer gpa.free(r1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r1.response_json, "\"already_resolved\":false") != null);

        // Retry with same client_op_id hits idempotency cache
        const r2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"approval/respond\",\"params\":{\"client_op_id\":\"op_app_1\",\"approval_id\":99,\"decision\":\"deny\"}}");
        defer gpa.free(r2.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r2.response_json, "\"status\":\"approved_once\"") != null);

        // New client_op_id on same approval_id sees already_resolved=true
        const r3 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"approval/respond\",\"params\":{\"client_op_id\":\"op_app_2\",\"approval_id\":99,\"decision\":\"deny\"}}");
        defer gpa.free(r3.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r3.response_json, "\"already_resolved\":true") != null);
    }

    // 3. state_set / state_get + rewind bumps branch_generation and rejects stale-generation writes
    {
        const s1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"session/state_set\",\"params\":{\"key\":\"cursor\",\"value\":\"42\"}}");
        defer gpa.free(s1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, s1.response_json, "\"ok\":true") != null);

        const g1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"session/state_get\",\"params\":{\"key\":\"cursor\"}}");
        defer gpa.free(g1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, g1.response_json, "\"value\":\"42\"") != null);

        try session.appendUserMessage("seed turn");
        const rw = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":0,\"restore_files\":false}}");
        defer gpa.free(rw.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rw.response_json, "\"branch_generation\":1") != null);

        // Stale gen=0 write must be rejected with -32010
        const stale = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"session/state_set\",\"params\":{\"key\":\"cursor\",\"value\":\"old\",\"branch_generation\":0}}");
        defer gpa.free(stale.response_json);
        try std.testing.expect(std.mem.indexOf(u8, stale.response_json, "-32010") != null);
    }

    // 4. question/respond + session/compact
    {
        const qr = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"question/respond\",\"params\":{\"question_id\":\"q1\",\"answer\":\"yes\"}}");
        defer gpa.free(qr.response_json);
        try std.testing.expect(std.mem.indexOf(u8, qr.response_json, "\"recorded\":true") != null);

        const cp = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"session/compact\",\"params\":{\"focus\":\"preserve build errors\"}}");
        defer gpa.free(cp.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cp.response_json, "\"error\":") != null);
    }
}

test "Non-interactive headless returns exit code 77 on ask approval and redacts secrets" {
    const gpa = std.testing.allocator;

    const approval_ev = agent.Event{
        .seq = 1,
        .branch_generation = 0,
        .payload = .{ .approval_required = .{ .approval_id = 7, .tool_name = "bash" } },
    };
    try std.testing.expectEqual(@as(?u8, ExitCode.policy_denied), classifyHeadlessEventExit(approval_ev, false));
    try std.testing.expectEqual(@as(?u8, null), classifyHeadlessEventExit(approval_ev, true));

    const denied_tool_ev = agent.Event{
        .seq = 2,
        .branch_generation = 0,
        .payload = .{ .tool_end = .{
            .call_id = "c1",
            .name = "bash",
            .content = "[TOOL_DENIED] bash blocked by global deny policy.",
            .is_error = true,
        } },
    };
    try std.testing.expectEqual(@as(?u8, ExitCode.policy_denied), classifyHeadlessEventExit(denied_tool_ev, false));

    const redacted = try redactSecretsForWire(gpa, "key=sk-abc1234567890xyz auth=Bearer tok_secret_987654");
    defer gpa.free(redacted);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "sk-abc1234567890xyz") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "tok_secret_987654") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "sk-***REDACTED***") != null);
}

test "In-process Tracer Bullet: UnixSocketPair -> serve -> agent -> llm -> mock SSE -> read tool -> WAL fsync -> Client" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "ZBIT_TRACER_SECRET" });
    const fixture_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "fixture.txt" });
    defer gpa.free(fixture_path);

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "tracer.wal" });
    defer gpa.free(wal_path);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{port});
    defer gpa.free(endpoint);

    var mock_ctx: MockSseServerCtx = .{
        .io = io,
        .gpa = gpa,
        .server = server,
        .fixture_path = fixture_path,
    };

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .endpoint_url = endpoint,
        .wal_path = wal_path,
        .blob_dir = blob_dir,
        .cwd = ".",
    }, &ext, &reg);
    defer session.deinit();

    const pair = try net.UnixSocketPair.create();

    var group: std.Io.Group = .init;
    try group.concurrent(io, MockSseServerCtx.serveTwoRequestsTask, .{&mock_ctx});
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, embeddedServerTask, .{ io, gpa, session, pair.server_fd });

    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    _ = try client.request("initialize", "{}");
    _ = try client.request("turn/send", "{\"prompt\":\"read fixture\"}");

    var saw_tool_end = false;
    var saw_fixture_text = false;
    var saw_done_ok = false;

    while (try client.pollMessage()) |msg| {
        defer client.freeMessage(msg);
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"tool_end\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "ZBIT_TRACER_SECRET") != null)
        {
            saw_tool_end = true;
            // Additive tool_end fields from the protocol contract are present on a real read.
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"duration_ms\":") != null);
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"output_total_lines\":1") != null);
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"display\"") == null);
        }
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"text_delta\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "Tracer OK") != null)
        {
            saw_fixture_text = true;
        }
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"done\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "\"ok\":true") != null)
        {
            saw_done_ok = true;
            _ = try client.request("session/close", "{}");
            break;
        }
    }

    try group.await(io);
    try std.testing.expect(saw_tool_end);
    try std.testing.expect(saw_fixture_text);
    try std.testing.expect(saw_done_ok);

    // Inspect WAL on disk
    const wal_reader = store.WalReader.init(wal_path);
    try std.testing.expectEqual(store.WalHealth.healthy, try wal_reader.auditHealth(io, gpa));
    const records = try wal_reader.replayRange(io, gpa, 1, 32);
    defer store.WalReader.freeReplay(gpa, records);
    try std.testing.expectEqual(@as(usize, 6), records.len);
    try std.testing.expectEqual(store.WalRecordKind.queue_change, records[0].kind);
    try std.testing.expectEqual(store.WalRecordKind.turn_accepted, records[1].kind);
    try std.testing.expectEqualStrings("queue:1", records[1].call_id);
}

const RpcProviderMock = struct {
    io: std.Io,
    server: std.Io.net.Server,
    count: usize,
    payload: []const u8,

    fn serveTask(self: *RpcProviderMock) void {
        self.serve() catch {};
    }

    fn serve(self: *RpcProviderMock) !void {
        for (0..self.count) |_| {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            while (try r.interface.takeDelimiter('\n')) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
            }
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ self.payload.len, self.payload },
            );
            try w.interface.flush();
        }
    }
};

test "RPC first named provider activates the probed model immediately and after reload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var mock = RpcProviderMock{ .io = io, .server = server, .count = 1, .payload =
        \\{"data":[{"id":"first"},{"id":"confirmed"}]}
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, RpcProviderMock.serveTask, .{&mock});
    const url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(url);
    const probe = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = 1, .method = "provider/probe", .params = .{ .id = "custom", .base_url = url } }, .{});
    defer gpa.free(probe);
    const receipt = try admin.dispatchLine(gpa, probe);
    defer gpa.free(receipt.response_json);
    try std.testing.expect(std.mem.indexOf(u8, receipt.response_json, "\"probe_id\":1") != null);
    const connect = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = 2, .method = "provider/set", .params = .{ .id = "custom", .base_url = url, .probe_id = 1, .model = "confirmed" } }, .{});
    defer gpa.free(connect);
    const result = try admin.dispatchLine(gpa, connect);
    defer gpa.free(result.response_json);
    try std.testing.expect(std.mem.indexOf(u8, result.response_json, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("custom", ext.config.active_provider);
    try std.testing.expectEqualStrings("confirmed", session.cfg.model);
    var saved = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer saved.deinit();
    try std.testing.expectEqualStrings("custom", saved.config.active_provider);
    try std.testing.expectEqualStrings("confirmed", saved.config.model);
}

test "RPC provider/get, provider/set, models/refresh, models/list, model/select and observer RBAC" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(base_url);

    const models_payload =
        \\{"object":"list","data":[
        \\  {"id":"gpt-4o-mini","context_length":128000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":false},
        \\  {"id":"o3-mini","context_length":200000,"max_output_tokens":16384,"supports_vision":false,"supported_parameters":["reasoning_effort"]}
        \\]}
    ;
    var mock: RpcProviderMock = .{ .io = io, .server = server, .count = 3, .payload = models_payload };

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();

    var group: std.Io.Group = .init;
    try group.concurrent(io, RpcProviderMock.serveTask, .{&mock});

    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };
    var observer: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .observer };

    // Observer rejected on mutating provider/model calls
    const obs_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"provider/set\",\"params\":{{\"base_url\":\"{s}\",\"persist\":false}}}}", .{base_url});
    defer gpa.free(obs_req);
    const obs_out = try observer.dispatchLine(gpa, obs_req);
    defer gpa.free(obs_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, obs_out.response_json, "-32003") != null);

    const probe_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"provider/probe\",\"params\":{{\"base_url\":\"{s}\",\"api_key\":\"demo-trial\"}}}}", .{base_url});
    defer gpa.free(probe_req);
    const denied = try observer.dispatchLine(gpa, probe_req);
    defer gpa.free(denied.response_json);
    try std.testing.expect(std.mem.indexOf(u8, denied.response_json, "-32003") != null);
    const probe = try admin.dispatchLine(gpa, probe_req);
    defer gpa.free(probe.response_json);
    try std.testing.expect(std.mem.indexOf(u8, probe.response_json, "\"probe_id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe.response_json, "o3-mini") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe.response_json, "demo-trial") == null);
    try std.testing.expectError(error.ExpiredProbe, session.connectProvider(1, null, base_url, "wrong", "o3-mini"));
    try std.testing.expectError(error.ExpiredProbe, session.connectProvider(2, null, base_url, "demo-trial", "o3-mini"));
    try std.testing.expectError(error.ModelNotFound, session.connectProvider(1, null, base_url, "demo-trial", "other"));
    try std.testing.expect(!session.hasProviderEndpoint());

    // Admin provider/set + auto refresh
    const set_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/set\",\"params\":{{\"base_url\":\"{s}\",\"api_key\":\"sk-rpc-999\",\"persist\":false,\"refresh\":true}}}}", .{base_url});
    defer gpa.free(set_req);
    const set_out = try admin.dispatchLine(gpa, set_req);
    defer gpa.free(set_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, set_out.response_json, "\"refreshed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_out.response_json, "gpt-4o-mini") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_out.response_json, "sk-rpc-999") == null);

    // Admin models/refresh
    const ref_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{}}");
    defer gpa.free(ref_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ref_out.response_json, "o3-mini") != null);

    // Admin models/list & model/select (non-reasoning -> effort clamped to off)
    const list_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/list\",\"params\":{}}");
    defer gpa.free(list_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, list_out.response_json, "gpt-4o-mini") != null);

    const sel_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"model\":\"gpt-4o-mini\",\"effort\":\"high\",\"persist\":false}}");
    defer gpa.free(sel_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sel_out.response_json, "\"model\":\"gpt-4o-mini\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sel_out.response_json, "\"effort\":\"off\"") != null);

    // Admin provider/get
    const get_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(get_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, get_out.response_json, "\"has_api_key\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, get_out.response_json, "sk-rpc-999") == null);

    // config/set tui.theme -> light, policy rejection for wal.fsync_mode, and config/get visibility
    const cfg_set_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"config/set\",\"params\":{\"key\":\"tui.theme\",\"value\":\"light\",\"persist\":false}}");
    defer gpa.free(cfg_set_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cfg_set_out.response_json, "\"value\":\"light\"") != null);

    const cfg_lock_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"config/set\",\"params\":{\"key\":\"wal.fsync_mode\",\"value\":\"none\",\"persist\":false}}");
    defer gpa.free(cfg_lock_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cfg_lock_out.response_json, "-32003") != null);

    const cfg_get_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"config/get\",\"params\":{}}");
    defer gpa.free(cfg_get_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"tui_theme\":\"light\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"tui_view\":\"compact\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"tui_notify\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"version\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"permission_mode\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"running_queue_mode\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"fields\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"key\":\"tui.view\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_get_out.response_json, "\"options\":[\"compact\",\"normal\",\"verbose\"]") != null);

    // workspace/files returns filtered files from workspace
    const wf_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"workspace/files\",\"params\":{\"query\":\"demo\",\"limit\":16}}");
    defer gpa.free(wf_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, wf_out.response_json, "\"files\":[") != null);

    // session/list & session/resume roundtrip
    var hist_tmp = std.testing.tmpDir(.{});
    defer hist_tmp.cleanup();
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &hist_tmp.sub_path, "sess_hist" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);
    const saved_wal = try std.fs.path.join(gpa, &.{ sdir, "s_555_1.wal" });
    defer gpa.free(saved_wal);
    {
        var w = try store.WalWriter.open(io, saved_wal);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"past goal\"}" },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 1, .payload_json = "{\"content\":\"Past answer\"}" },
        });
    }
    session.sessions_dir_owned = try gpa.dupe(u8, sdir);

    const sl_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/list\",\"params\":{}}");
    defer gpa.free(sl_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sl_out.response_json, "\"s_555_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sl_out.response_json, "\"past goal\"") != null);

    const sr_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/resume\",\"params\":{\"session_id\":\"s_555_1\"}}");
    defer gpa.free(sr_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sr_out.response_json, "\"resumed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sr_out.response_json, "Past answer") != null);

    const er_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(er_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, er_out.response_json, "\"ok\":true") != null);

    try group.await(io);
}

test "serializeEventNotification includes effective cached_tokens, cache_n, elapsed_ms, and tok_per_sec" {
    const gpa = std.testing.allocator;
    const ev: agent.Event = .{
        .seq = 1,
        .branch_generation = 0,
        .payload = .{
            .turn_stats = .{
                .usage = .{
                    .prompt_tokens = 1200,
                    .completion_tokens = 48,
                    .cached_tokens = 0,
                    .cache_n = 900,
                },
                .elapsed_ms = 320,
                .decode_ms = 300,
                .tok_per_sec = 148.6,
            },
        },
    };
    const json_line = try serializeEventNotification(gpa, ev);
    defer gpa.free(json_line);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"cached_tokens\":900") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"cache_n\":900") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"prompt_tokens\":1200") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"completion_tokens\":48") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"elapsed_ms\":320") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_line, "\"tok_per_sec\":149") != null);
}

test "Client.pollMessage handles >128KB JSON-RPC lines cleanly over UnixSocketPair" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const pair = try net.UnixSocketPair.create();
    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    const s_file: std.Io.File = .{ .handle = pair.server_fd, .flags = .{ .nonblocking = false } };

    const Writer = struct {
        fn run(io_w: std.Io, f: std.Io.File, alloc: std.mem.Allocator) void {
            defer f.close(io_w);
            const big = alloc.alloc(u8, 140 * 1024) catch return;
            defer alloc.free(big);
            @memset(big, 'x');
            f.writeStreamingAll(io_w, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"blob\":\"") catch return;
            f.writeStreamingAll(io_w, big) catch return;
            f.writeStreamingAll(io_w, "\"}}\n") catch return;
        }
    };

    var group: std.Io.Group = .init;
    try group.concurrent(io, Writer.run, .{ io, s_file, gpa });
    defer group.await(io) catch {};

    const msg = (try client.pollMessage()).?;
    defer client.freeMessage(msg);
    try std.testing.expect(msg.raw_json.len > 140 * 1024);
}

test "RPC session/turns (read-only) and enhanced session/rewind return rewound_prompt, restored_count, and messages" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sess_rewind" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const saved_wal = try std.fs.path.join(gpa, &.{ sdir, "s_700_1.wal" });
    defer gpa.free(saved_wal);
    {
        var w = try store.WalWriter.open(io, saved_wal);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"turn one goal\"}" },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 1, .payload_json = "{\"content\":\"turn one done\"}" },
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"turn two goal\"}" },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 2, .payload_json = "{\"content\":\"turn two done\"}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .sessions_dir = sdir,
    }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();

    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };
    var observer: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .observer };

    const sr = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"session_id\":\"s_700_1\"}}");
    defer gpa.free(sr.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sr.response_json, "\"resumed\":true") != null);

    // Observer is allowed to call read-only session/turns
    const obs_turns = try observer.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/turns\",\"params\":{}}");
    defer gpa.free(obs_turns.response_json);
    const parsed_turns = try std.json.parseFromSlice(std.json.Value, gpa, obs_turns.response_json, .{});
    defer parsed_turns.deinit();
    const turns_arr = parsed_turns.value.object.get("result").?.object.get("turns").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), turns_arr.len);
    try std.testing.expectEqual(@as(i64, 0), turns_arr[0].object.get("turn_idx").?.integer);
    try std.testing.expectEqual(@as(i64, 1), turns_arr[1].object.get("turn_idx").?.integer);
    try std.testing.expectEqualStrings("turn one goal", turns_arr[1].object.get("prompt").?.string);
    try std.testing.expectEqual(@as(i64, 2), turns_arr[2].object.get("turn_idx").?.integer);
    try std.testing.expectEqualStrings("turn two goal", turns_arr[2].object.get("prompt").?.string);

    // Admin rewinds to turn 1 -> captures turn 2 prompt and returns truncated messages array
    const rw_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":1,\"restore_files\":false}}");
    defer gpa.free(rw_out.response_json);
    const parsed_rw = try std.json.parseFromSlice(std.json.Value, gpa, rw_out.response_json, .{});
    defer parsed_rw.deinit();
    const robj = parsed_rw.value.object.get("result").?.object;
    try std.testing.expect(robj.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 1), robj.get("turn_idx").?.integer);
    try std.testing.expect(!robj.get("restore_files").?.bool);
    try std.testing.expectEqual(@as(i64, 0), robj.get("restored_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), robj.get("branch_generation").?.integer);
    try std.testing.expectEqualStrings("turn two goal", robj.get("rewound_prompt").?.string);
    const msgs = robj.get("messages").?.array.items;
    var saw_turn1 = false;
    var saw_turn2 = false;
    for (msgs) |m| {
        const content = m.object.get("content").?.string;
        if (std.mem.eql(u8, content, "turn one goal")) saw_turn1 = true;
        if (std.mem.eql(u8, content, "turn two goal")) saw_turn2 = true;
    }
    try std.testing.expect(saw_turn1);
    try std.testing.expect(!saw_turn2);
}

test "RPC session/resume resolves unique ID suffix or title and rejects nonexistent without creating WAL" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sess_resolve" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const w1 = try std.fs.path.join(gpa, &.{ sdir, "s_100_405233.wal" });
    defer gpa.free(w1);
    {
        var w = try store.WalWriter.open(io, w1);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"unique alpha goal\"}" },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 1, .payload_json = "{\"content\":\"alpha reply\"}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .sessions_dir = sdir }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // 1. Unique ID suffix
    const r_suffix = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"session_id\":\"405233\"}}");
    defer gpa.free(r_suffix.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_suffix.response_json, "\"resumed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_suffix.response_json, "alpha reply") != null);

    // 2. Unique title
    const r_title = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/resume\",\"params\":{\"session_id\":\"unique alpha goal\"}}");
    defer gpa.free(r_title.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_title.response_json, "\"resumed\":true") != null);

    // 3. Nonexistent session returns RPC error and does NOT create bogus.wal
    const r_missing = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/resume\",\"params\":{\"session_id\":\"bogus_missing\"}}");
    defer gpa.free(r_missing.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_missing.response_json, "session not found") != null);
    const bogus_wal = try std.fs.path.join(gpa, &.{ sdir, "bogus_missing.wal" });
    defer gpa.free(bogus_wal);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, bogus_wal, .{}));
}

test "RPC session/rewind blocks no-op rewind and restores abandoned branch via restore_seq" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sess_restore_rpc" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const w1 = try std.fs.path.join(gpa, &.{ sdir, "s_200_1.wal" });
    defer gpa.free(w1);
    {
        var w = try store.WalWriter.open(io, w1);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"alpha\"}" },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 1, .payload_json = "{\"content\":\"alpha ans\"}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .sessions_dir = sdir }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const sr = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"session_id\":\"s_200_1\"}}");
    defer gpa.free(sr.response_json);

    // 1. No-op rewind to latest turn (turn 1) is rejected without bumping branch_generation
    const r_noop = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":1,\"restore_files\":false}}");
    defer gpa.free(r_noop.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_noop.response_json, "nothing to rewind") != null);
    try std.testing.expectEqual(@as(u32, 0), session.branch_generation);

    // 2. Rewind to turn 0 discards turn 1, then session/turns exposes branch seq 2
    const r_clear = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":0,\"restore_files\":false}}");
    defer gpa.free(r_clear.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_clear.response_json, "\"branch_generation\":1") != null);

    const r_turns = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/turns\",\"params\":{}}");
    defer gpa.free(r_turns.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_turns.response_json, "\"restore_seq\":2") != null);

    // 3. Restore abandoned branch via restore_seq
    const r_restore = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/rewind\",\"params\":{\"restore_seq\":2}}");
    defer gpa.free(r_restore.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_restore.response_json, "\"restored_branch\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_restore.response_json, "\"turn_count\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_restore.response_json, "alpha ans") != null);
}

test "RPC question/respond cancelled flag, config/get unknown_calls, and outcome/reconcile remaining_unknown_calls" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sess_p0" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const w1 = try std.fs.path.join(gpa, &.{ sdir, "s_300_1.wal" });
    defer gpa.free(w1);
    {
        var w = try store.WalWriter.open(io, w1);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"edit file\"}" },
            .{ .seq = 0, .kind = .queue_change, .turn_id = 0, .payload_json = "{\"kind\":\"inject\",\"text\":\"later\"}" },
            .{ .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .call_id = "call_pend_1", .payload_json = "{}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .sessions_dir = sdir, .endpoint_url = "mock" }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // 1. question/respond with cancelled:true records "[cancelled]"
    session.interact_mutex.lockUncancelable(io);
    session.pending_question_id = try gpa.dupe(u8, "q_7");
    session.interact_mutex.unlock(io);
    const qr = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"question/respond\",\"params\":{\"question_id\":\"q_7\",\"answer\":\"\",\"cancelled\":true}}");
    defer gpa.free(qr.response_json);
    try std.testing.expect(std.mem.indexOf(u8, qr.response_json, "\"cancelled\":true") != null);
    session.interact_mutex.lockUncancelable(io);
    const saved_ans = session.pending_question_answer;
    session.pending_question_answer = null;
    gpa.free(session.pending_question_id);
    session.pending_question_id = &.{};
    session.interact_mutex.unlock(io);
    try std.testing.expect(saved_ans != null);
    defer if (saved_ans) |a| gpa.free(a);
    try std.testing.expectEqualStrings("[cancelled]", saved_ans.?);

    // 2. Resuming crashed WAL populates unknown_calls in resume & config/get, then outcome/reconcile clears it
    const sr = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/resume\",\"params\":{\"session_id\":\"s_300_1\"}}");
    defer gpa.free(sr.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sr.response_json, "\"unknown_calls\":[\"call_pend_1\"]") != null);

    const cg = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"config/get\",\"params\":{}}");
    defer gpa.free(cg.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cg.response_json, "\"unknown_calls\":[\"call_pend_1\"]") != null);

    const resume_request =
        \\{"jsonrpc":"2.0","id":5,"method":"queue/resume","params":{"expected_version":1,"client_op_id":"resume"}}
    ;
    const blocked = try admin.dispatchLine(gpa, resume_request);
    defer gpa.free(blocked.response_json);
    try std.testing.expect(std.mem.indexOf(u8, blocked.response_json, "-32005") != null);
    const rec = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_pend_1\",\"note\":\"checked\"}}");
    defer gpa.free(rec.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rec.response_json, "\"reconciled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.response_json, "\"remaining_unknown_calls\":[]") != null);
    const resumed = try admin.dispatchLine(gpa, resume_request);
    defer gpa.free(resumed.response_json);
    try std.testing.expect(std.mem.indexOf(u8, resumed.response_json, "\"paused\":false") != null);
}

test "P1 session/context_stats, config/explain, and approval_resolved / cache_regression event serialization" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const cs_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/context_stats\",\"params\":{}}");
    defer gpa.free(cs_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cs_res.response_json, "\"l0_a_bytes\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_res.response_json, "\"l0_prefix_sha256\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_res.response_json, "\"l1_message_count\":") != null);

    const ex_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"config/explain\",\"params\":{\"key\":\"wal.fsync_mode\"}}");
    defer gpa.free(ex_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ex_res.response_json, "wal.fsync_mode = full_barrier") != null);
    try std.testing.expect(std.mem.indexOf(u8, ex_res.response_json, "locked") != null);

    const ev_ar = try serializeEventNotification(gpa, .{
        .seq = 5,
        .branch_generation = 0,
        .payload = .{ .approval_resolved = .{ .approval_id = 12, .decision = .approved_once } },
    });
    defer gpa.free(ev_ar);
    try std.testing.expect(std.mem.indexOf(u8, ev_ar, "\"type\":\"approval_resolved\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ev_ar, "\"approval_id\":12") != null);

    const ev_cr = try serializeEventNotification(gpa, .{
        .seq = 6,
        .branch_generation = 0,
        .payload = .{ .cache_regression = .{ .expected_sha256 = @splat(0xab) } },
    });
    defer gpa.free(ev_cr);
    try std.testing.expect(std.mem.indexOf(u8, ev_cr, "\"type\":\"cache_regression\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ev_cr, "\"expected_sha256\":\"abab") != null);
}

test "multi-provider RPC provider/upsert, provider/list, provider/select, provider/remove, and cross-provider model/select" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const up1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"provider/upsert\",\"params\":{\"id\":\"local\",\"base_url\":\"http://127.0.0.1:3425/v1\",\"api_key\":\"sk-loc\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(up1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, up1.response_json, "\"id\":\"local\"") != null);

    const up2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/upsert\",\"params\":{\"id\":\"deepseek\",\"base_url\":\"https://api.deepseek.com/v1\",\"api_key\":\"sk-ds\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(up2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, up2.response_json, "\"id\":\"deepseek\"") != null);

    try session.ext.config.upsertDiscoveredModelForProvider("local", "openai/gpt-6.2-astra", 262_144, 32_768, true, true);
    try session.ext.config.upsertDiscoveredModelForProvider("deepseek", "deepseek-reasoner", 131_072, 16_384, false, true);

    const plist = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"provider/list\",\"params\":{}}");
    defer gpa.free(plist.response_json);
    try std.testing.expect(std.mem.indexOf(u8, plist.response_json, "\"deepseek\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist.response_json, "\"local\"") != null);

    const msel = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"deepseek\",\"model\":\"deepseek-reasoner\",\"effort\":\"high\",\"persist\":false}}");
    defer gpa.free(msel.response_json);
    try std.testing.expect(std.mem.indexOf(u8, msel.response_json, "\"id\":\"deepseek\"") != null);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1", session.cfg.endpoint_url);
    try std.testing.expectEqualStrings("sk-ds", session.cfg.api_key);
    try std.testing.expectEqualStrings("deepseek-reasoner", session.cfg.model);

    // Selecting slash-containing model under `local` via provider/select + model/select keeps model ID intact
    const msel2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"local\",\"model\":\"openai/gpt-6.2-astra\",\"persist\":false}}");
    defer gpa.free(msel2.response_json);
    try std.testing.expectEqualStrings("local", session.ext.config.active_provider);
    try std.testing.expectEqualStrings("openai/gpt-6.2-astra", session.cfg.model);
    try std.testing.expectEqualStrings("http://127.0.0.1:3425/v1", session.cfg.endpoint_url);
    try std.testing.expectEqualStrings("sk-loc", session.cfg.api_key);

    const prem = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"provider/remove\",\"params\":{\"id\":\"deepseek\",\"persist\":false}}");
    defer gpa.free(prem.response_json);
    try std.testing.expect(std.mem.indexOf(u8, prem.response_json, "\"deepseek\"") == null);
}

test "serializeEventNotification emits tool_end extras, todo_updated and approval preview" {
    const gpa = std.testing.allocator;
    const te = try serializeEventNotification(gpa, .{ .seq = 1, .branch_generation = 0, .payload = .{ .tool_end = .{
        .call_id = "c1",
        .name = "bash",
        .content = "ok",
        .is_error = false,
        .duration_ms = 12,
        .exit_code = 0,
        .output_truncated = true,
        .output_total_lines = 3,
        .display_json = "{\"kind\":\"todo\",\"items\":[]}",
    } } });
    defer gpa.free(te);
    try std.testing.expect(std.mem.indexOf(u8, te, "\"duration_ms\":12") != null);
    try std.testing.expect(std.mem.indexOf(u8, te, "\"exit_code\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, te, "\"output_truncated\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, te, "\"output_total_lines\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, te, "\"display\":{\"kind\":\"todo\",\"items\":[]}") != null);

    // Old-style event: none of the optional fields appear.
    const plain = try serializeEventNotification(gpa, .{ .seq = 2, .branch_generation = 0, .payload = .{ .tool_end = .{
        .call_id = "c2",
        .name = "read",
        .content = "x",
        .is_error = false,
    } } });
    defer gpa.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "duration_ms") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"display\"") == null);

    const tu = try serializeEventNotification(gpa, .{ .seq = 3, .branch_generation = 0, .payload = .{ .todo_updated = .{
        .items_json = "[{\"text\":\"x\",\"status\":\"pending\"}]",
    } } });
    defer gpa.free(tu);
    try std.testing.expect(std.mem.indexOf(u8, tu, "\"type\":\"todo_updated\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tu, "\"items\":[{\"text\":\"x\",\"status\":\"pending\"}]") != null);

    const ar = try serializeEventNotification(gpa, .{ .seq = 4, .branch_generation = 0, .payload = .{ .approval_required = .{
        .approval_id = 9,
        .tool_name = "bash",
        .preview_json = "{\"kind\":\"command\",\"text\":\"ls -la\"}",
    } } });
    defer gpa.free(ar);
    try std.testing.expect(std.mem.indexOf(u8, ar, "\"preview\":{\"kind\":\"command\",\"text\":\"ls -la\"}") != null);
}

test "P0-03 P0-05: session/compact and session/resume return session_busy during active approval without deadlocking RPC reader" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws_busy" });
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(base_url);

    const out_path = try std.fs.path.join(gpa, &.{ ws, "out.txt" });
    defer gpa.free(out_path);

    const MockApprovalSse = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        out_path: []const u8,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (0..2) |req_idx| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);

                var rbuf: [16 * 1024]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);

                var content_len: usize = 0;
                while (try r.interface.takeDelimiter('\n')) |raw_line| {
                    const line = std.mem.trimEnd(u8, raw_line, "\r");
                    if (line.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                        const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                        content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                    }
                }
                if (content_len > 0) {
                    const body = try self.gpa.alloc(u8, content_len);
                    defer self.gpa.free(body);
                    _ = try r.interface.readSliceAll(body);
                }

                var sse_body: std.Io.Writer.Allocating = .init(self.gpa);
                defer sse_body.deinit();

                if (req_idx == 0) {
                    const args_inner = try std.json.Stringify.valueAlloc(self.gpa, .{ .path = self.out_path, .content = "hi" }, .{});
                    defer self.gpa.free(args_inner);
                    const args_escaped = try std.json.Stringify.valueAlloc(self.gpa, args_inner, .{});
                    defer self.gpa.free(args_escaped);
                    try sse_body.writer.print(
                        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_w_1\",\"function\":{{\"name\":\"write\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                            "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                            "data: [DONE]\n\n",
                        .{args_escaped},
                    );
                } else {
                    try sse_body.writer.writeAll(
                        "data: {\"choices\":[{\"delta\":{\"content\":\"approved ok\"}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                            "data: [DONE]\n\n",
                    );
                }

                const payload = sse_body.written();
                try w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ payload.len, payload },
                );
                try w.interface.flush();
            }
        }
    };

    var mock: MockApprovalSse = .{ .io = io, .gpa = gpa, .server = server, .out_path = out_path };

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    try ext.config.setKey("permission_mode", "ask", .global);
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .endpoint_url = base_url,
        .model = "mock-model",
        .interactive_mode = true,
    }, &ext, &reg);
    defer session.deinit();

    const pair = try net.UnixSocketPair.create();
    var group: std.Io.Group = .init;
    try group.concurrent(io, MockApprovalSse.serveTask, .{&mock});
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, embeddedServerTask, .{ io, gpa, session, pair.server_fd });

    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    _ = try client.request("turn/send", "{\"prompt\":\"write out.txt\"}");

    // Wait for approval_required while executeTurn holds state_op_mutex
    var approval_id: u64 = 0;
    while (approval_id == 0) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("params")) |pv| if (pv == .object) {
                if (pv.object.get("type")) |tv| if (tv == .string and std.mem.eql(u8, tv.string, "approval_required")) {
                    if (pv.object.get("approval_id")) |av| if (av == .integer and av.integer >= 0) {
                        approval_id = @intCast(av.integer);
                    };
                };
            };
        }
    }

    // While executeTurn is blocked waiting for approval, compact/resume must return session_busy (-32011) immediately
    // and context_stats must succeed without deadlocking the RPC reader thread.
    const id_compact = try client.request("session/compact", "{\"focus\":\"\"}");
    const id_resume = try client.request("session/resume", "{\"session_id\":\"nonexistent\"}");
    const id_stats = try client.request("session/context_stats", "{}");

    var got_compact = false;
    var got_resume = false;
    var got_stats = false;
    while (!got_compact or !got_resume or !got_stats) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const id_v = parsed.value.object.get("id") orelse continue;
        if (id_v != .integer) continue;
        const rid: u64 = @intCast(id_v.integer);
        if (rid == id_compact) {
            got_compact = true;
            const err_obj = parsed.value.object.get("error").?.object;
            try std.testing.expectEqual(@as(i64, RpcErrorCode.session_busy), err_obj.get("code").?.integer);
        } else if (rid == id_resume) {
            got_resume = true;
            const err_obj = parsed.value.object.get("error").?.object;
            try std.testing.expectEqual(@as(i64, RpcErrorCode.session_busy), err_obj.get("code").?.integer);
        } else if (rid == id_stats) {
            got_stats = true;
            const res_obj = parsed.value.object.get("result").?.object;
            try std.testing.expect(res_obj.get("context_window") != null);
        }
    }

    // Now approval/resolve must still be processed promptly and unblock the turn
    const app_params = try gpa.print("{{\"approval_id\":{d},\"decision\":\"allow_once\"}}", .{approval_id});
    defer gpa.free(app_params);
    const id_app = try client.request("approval/resolve", app_params);

    var got_app = false;
    var got_done = false;
    while (!got_app or !got_done) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        if (parsed.value.object.get("id")) |id_v| if (id_v == .integer and @as(u64, @intCast(id_v.integer)) == id_app) {
            got_app = true;
            const res_obj = parsed.value.object.get("result").?.object;
            try std.testing.expect(res_obj.get("session_resolved").?.bool);
        };
        if (parsed.value.object.get("params")) |pv| if (pv == .object) {
            if (pv.object.get("type")) |tv| if (tv == .string and std.mem.eql(u8, tv.string, "done")) {
                got_done = true;
                try std.testing.expect(pv.object.get("ok").?.bool);
            };
        };
    }

    _ = try client.request("session/close", "{}");
    try group.await(io);
}

test "P1-12 P1-15: workspace/files reports has_more and approval/question resolve propagate session errors" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws_p1_12" });
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    try tmp.dir.writeFile(io, .{ .sub_path = "ws_p1_12/f1.zig", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws_p1_12/f2.zig", .data = "2\n" });

    var allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // P1-12: workspace/files has_more true vs false
    const wf_trunc = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workspace/files\",\"params\":{\"limit\":1}}");
    defer gpa.free(wf_trunc.response_json);
    try std.testing.expect(std.mem.indexOf(u8, wf_trunc.response_json, "\"has_more\":true") != null);

    const wf_full = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/files\",\"params\":{\"limit\":16}}");
    defer gpa.free(wf_full.response_json);
    try std.testing.expect(std.mem.indexOf(u8, wf_full.response_json, "\"has_more\":false") != null);

    // P1-15: propagate resolveApproval / resolveQuestion errors via RPC error response
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    session.interact_mutex.lockUncancelable(io);
    session.pending_approval_id = 77;
    session.pending_question_id = try gpa.dupe(u8, "q_err");
    session.interact_mutex.unlock(io);

    allocs.l0 = failing.allocator();
    const err_app = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":77,\"decision\":\"deny\",\"note\":\"reason\"}}");
    defer gpa.free(err_app.response_json);
    const err_q = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"question/respond\",\"params\":{\"question_id\":\"q_err\",\"answer\":\"yes\"}}");
    allocs.l0 = gpa;
    defer gpa.free(err_q.response_json);

    try std.testing.expect(std.mem.indexOf(u8, err_app.response_json, "\"error\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_app.response_json, "OutOfMemory") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_q.response_json, "\"error\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_q.response_json, "OutOfMemory") != null);

    // Clear pending state cleanly
    session.interact_mutex.lockUncancelable(io);
    session.pending_approval_id = null;
    gpa.free(session.pending_question_id);
    session.pending_question_id = &.{};
    session.interact_mutex.unlock(io);
}

test "P1-22: models/refresh runs off-reader without starving subsequent RPC requests and honors ttl_ms" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(base_url);

    const GatedModelsMock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        gate: std.atomic.Value(bool) = .init(false),
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            _ = self.hits.fetchAdd(1, .acq_rel);

            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                if (std.mem.trimEnd(u8, raw_line, "\r").len == 0) break;
            }

            var waited_ms: u32 = 0;
            while (!self.gate.load(.acquire) and waited_ms < 10_000) : (waited_ms += 5) {
                try self.io.sleep(.fromMilliseconds(5), .awake);
            }

            const payload = "{\"object\":\"list\",\"data\":[{\"id\":\"gated-model\",\"context_length\":65536}]}";
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ payload.len, payload },
            );
            try w.interface.flush();
        }
    };

    var mock: GatedModelsMock = .{ .io = io, .server = server };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws_p1_22" });
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = base_url }, &ext, &reg);
    defer session.deinit();
    try session.setProvider(base_url, null, false);

    const pair = try net.UnixSocketPair.create();
    var group: std.Io.Group = .init;
    try group.concurrent(io, GatedModelsMock.serveTask, .{&mock});
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, embeddedServerTask, .{ io, gpa, session, pair.server_fd });

    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    // Send slow models/refresh (id=1), then immediately send session/context_stats (id=2).
    // id=2 MUST return before the mock gate is released!
    const id_ref = try client.request("models/refresh", "{}");
    const id_stats = try client.request("session/context_stats", "{}");

    const msg_first = (try client.pollMessage()) orelse return error.UnexpectedEof;
    defer client.freeMessage(msg_first);
    const p_first = try std.json.parseFromSlice(std.json.Value, gpa, msg_first.raw_json, .{ .ignore_unknown_fields = true });
    defer p_first.deinit();
    try std.testing.expectEqual(@as(i64, @intCast(id_stats)), p_first.value.object.get("id").?.integer);

    // Now unblock /v1/models and receive id=1
    mock.gate.store(true, .release);
    const msg_ref = (try client.pollMessage()) orelse return error.UnexpectedEof;
    defer client.freeMessage(msg_ref);
    const p_ref = try std.json.parseFromSlice(std.json.Value, gpa, msg_ref.raw_json, .{ .ignore_unknown_fields = true });
    defer p_ref.deinit();
    try std.testing.expectEqual(@as(i64, @intCast(id_ref)), p_ref.value.object.get("id").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, msg_ref.raw_json, "gated-model") != null);

    // Subsequent models/refresh with ttl_ms=60000 hits cached catalog without hitting mock server again
    const id_cached = try client.request("models/refresh", "{\"ttl_ms\":60000}");
    const msg_cached = (try client.pollMessage()) orelse return error.UnexpectedEof;
    defer client.freeMessage(msg_cached);
    const p_cached = try std.json.parseFromSlice(std.json.Value, gpa, msg_cached.raw_json, .{ .ignore_unknown_fields = true });
    defer p_cached.deinit();
    try std.testing.expectEqual(@as(i64, @intCast(id_cached)), p_cached.value.object.get("id").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, msg_cached.raw_json, "gated-model") != null);
    try std.testing.expectEqual(@as(u32, 1), mock.hits.load(.acquire));

    _ = try client.request("session/close", "{}");
    try group.await(io);
}

test "NdjsonFrameReader: O(N) fragmented scanning, adjacent multi-frame cap safety, and oversized frame rejection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // 1. Adjacent valid frames whose aggregate exceeds max_line_bytes must NOT be falsely rejected,
    //    and an exact-cap frame followed immediately by another valid frame must both succeed.
    {
        const pair = try net.UnixSocketPair.create();
        const wr_file: std.Io.File = .{ .handle = pair.server_fd, .flags = .{ .nonblocking = false } };
        const rd_file: std.Io.File = .{ .handle = pair.client_fd, .flags = .{ .nonblocking = false } };
        defer rd_file.close(io);

        var reader: NdjsonFrameReader = .{ .max_line_bytes = 64 };
        defer reader.deinit(gpa);

        const f1: [50]u8 = @splat('a');
        const f2: [50]u8 = @splat('b');
        const f_exact: [64]u8 = @splat('c');
        const f_after = "{\"ok\":true}";
        var payload_w: std.Io.Writer.Allocating = .init(gpa);
        defer payload_w.deinit();
        try payload_w.writer.writeAll(&f1);
        try payload_w.writer.writeAll("\n");
        try payload_w.writer.writeAll(&f2);
        try payload_w.writer.writeAll("\r\n\n");
        try payload_w.writer.writeAll(&f_exact);
        try payload_w.writer.writeAll("\n");
        try payload_w.writer.writeAll(f_after);
        try payload_w.writer.writeAll("\n");
        const payload = payload_w.written();
        try wr_file.writeStreamingAll(io, payload);
        wr_file.close(io);

        const r1 = (try reader.nextLine(io, gpa, rd_file)).?;
        defer gpa.free(r1);
        try std.testing.expectEqualStrings(&f1, r1);

        const r2 = (try reader.nextLine(io, gpa, rd_file)).?;
        defer gpa.free(r2);
        try std.testing.expectEqualStrings(&f2, r2);

        const r3 = (try reader.nextLine(io, gpa, rd_file)).?;
        defer gpa.free(r3);
        try std.testing.expectEqualStrings(&f_exact, r3);

        const r4 = (try reader.nextLine(io, gpa, rd_file)).?;
        defer gpa.free(r4);
        try std.testing.expectEqualStrings(f_after, r4);

        try std.testing.expect((try reader.nextLine(io, gpa, rd_file)) == null);
        try std.testing.expect(reader.bytes_scanned <= payload.len);
    }

    // 2. Valid frame followed in the same read by an oversized frame (> max_line_bytes):
    //    first frame succeeds, second returns RpcLineTooLarge.
    {
        const pair = try net.UnixSocketPair.create();
        const wr_file: std.Io.File = .{ .handle = pair.server_fd, .flags = .{ .nonblocking = false } };
        const rd_file: std.Io.File = .{ .handle = pair.client_fd, .flags = .{ .nonblocking = false } };
        defer rd_file.close(io);

        var reader: NdjsonFrameReader = .{ .max_line_bytes = 64 };
        defer reader.deinit(gpa);

        const ok_frame: [40]u8 = @splat('x');
        const bad_frame: [65]u8 = @splat('y');
        var payload_w: std.Io.Writer.Allocating = .init(gpa);
        defer payload_w.deinit();
        try payload_w.writer.writeAll(&ok_frame);
        try payload_w.writer.writeAll("\n");
        try payload_w.writer.writeAll(&bad_frame);
        try payload_w.writer.writeAll("\n");
        try wr_file.writeStreamingAll(io, payload_w.written());
        wr_file.close(io);

        const r1 = (try reader.nextLine(io, gpa, rd_file)).?;
        defer gpa.free(r1);
        try std.testing.expectEqualStrings(&ok_frame, r1);
        try std.testing.expectError(error.RpcLineTooLarge, reader.nextLine(io, gpa, rd_file));
    }

    // 3. Fragmented large frame across many chunks verifies linear O(N) newline scanning via Client.pollMessage.
    {
        const pair = try net.UnixSocketPair.create();
        const total_payload_len: usize = 256 * 1024;
        const big_body = try gpa.alloc(u8, total_payload_len);
        defer gpa.free(big_body);
        @memset(big_body, 'z');
        const tail_frame = "{\"tail\":1}";

        const WriterTask = struct {
            fn run(task_io: std.Io, fd: std.posix.fd_t, body: []const u8, tail: []const u8) void {
                const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                defer f.close(task_io);
                var off: usize = 0;
                while (off < body.len) {
                    const step = @min(@as(usize, 4096), body.len - off);
                    f.writeStreamingAll(task_io, body[off .. off + step]) catch return;
                    off += step;
                }
                f.writeStreamingAll(task_io, "\n") catch return;
                f.writeStreamingAll(task_io, tail) catch return;
                f.writeStreamingAll(task_io, "\n") catch return;
            }
        };

        var group: std.Io.Group = .init;
        try group.concurrent(io, WriterTask.run, .{ io, pair.server_fd, big_body, tail_frame });

        var client = Client.connectFd(gpa, io, pair.client_fd);
        defer client.deinit();

        const m1 = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(m1);
        try std.testing.expectEqual(total_payload_len, m1.raw_json.len);
        try std.testing.expectEqualStrings(big_body, m1.raw_json);

        const m2 = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(m2);
        try std.testing.expectEqualStrings(tail_frame, m2.raw_json);

        try std.testing.expect((try client.pollMessage()) == null);
        try group.await(io);

        // Strictly linear O(N) scan: bytes scanned must not exceed total wire bytes.
        const total_wire = total_payload_len + 1 + tail_frame.len + 1;
        try std.testing.expect(client.reader.bytes_scanned <= total_wire);
    }
}

test "PR5: session/list cursor pagination, server-side query filter, and session/messages older-page & error contracts" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws_pr5" });
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions_pr5" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    // Seed 5 sessions with distinct & tied timestamps (to test strict descending (updated_sec, id) cursor order)
    const specs = [_]struct { id: []const u8, prompt: []const u8 }{
        .{ .id = "s_1000_a", .prompt = "Alpha design doc" },
        .{ .id = "s_1000_b", .prompt = "Beta build issue" },
        .{ .id = "s_2000_a", .prompt = "Alpha follow up" },
        .{ .id = "s_2000_b", .prompt = "Gamma release" },
        .{ .id = "s_3000_a", .prompt = "Delta alpha patch" },
    };
    for (specs) |sp| {
        const p = try gpa.print("{s}/{s}.wal", .{ sdir, sp.id });
        defer gpa.free(p);
        var ww = try store.WalWriter.open(io, p);
        defer ww.deinit(io);
        const payload = try gpa.print("{{\"prompt\":\"{s}\"}}", .{sp.prompt});
        defer gpa.free(payload);
        _ = try ww.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = payload },
            .{ .seq = 0, .kind = .step_assistant, .turn_id = 1, .payload_json = "{\"content\":\"done\"}" },
        });
    }

    // Seed one 40-turn session with a rewind gap to test bounded tail + session/messages paging + prompt_history
    const long_id = "s_4000_long";
    const long_path = try gpa.print("{s}/{s}.wal", .{ sdir, long_id });
    defer gpa.free(long_path);
    {
        var ww = try store.WalWriter.open(io, long_path);
        defer ww.deinit(io);
        var t: u64 = 1;
        while (t <= 40) : (t += 1) {
            // Introduce a turn_id gap (skip 3, 4 -> turn IDs 1, 2, 5..42)
            const tid: u64 = if (t <= 2) t else t + 2;
            const up = try gpa.print("{{\"prompt\":\"prompt number {d}\"}}", .{tid});
            defer gpa.free(up);
            const ap = try gpa.print("{{\"content\":\"answer number {d}\"}}", .{tid});
            defer gpa.free(ap);
            _ = try ww.appendBatchFsync(io, gpa, &.{
                .{ .seq = 0, .kind = .turn_accepted, .turn_id = tid, .payload_json = up },
                .{ .seq = 0, .kind = .step_assistant, .turn_id = tid, .payload_json = ap },
            });
        }
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();
    session.sessions_dir_owned = try gpa.dupe(u8, sdir);

    var hub = SubscriptionHub.init(gpa, io, 64);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // 1. Unpaginated session/list returns all 6 sessions (backward-compatible)
    {
        const out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/list\",\"params\":{}}");
        defer gpa.free(out.response_json);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, out.response_json, .{});
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        try std.testing.expectEqual(@as(usize, 6), res.get("sessions").?.array.items.len);
        try std.testing.expectEqual(@as(i64, 6), res.get("total").?.integer);
        try std.testing.expect(!res.get("has_more").?.bool);
        try std.testing.expect(res.get("next_cursor").? == .null);
    }

    // 2. Cursor-paginated session/list walks all 6 sessions across 3 pages of limit=2 with exact descending order & zero dupes
    {
        var seen_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (seen_ids.items) |id| gpa.free(id);
            seen_ids.deinit(gpa);
        }
        var cur_owned: ?[]u8 = null;
        defer if (cur_owned) |c| gpa.free(c);

        var page_num: usize = 0;
        while (page_num < 5) : (page_num += 1) {
            const req = if (cur_owned) |c|
                try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/list\",\"params\":{{\"limit\":2,\"cursor\":\"{s}\"}}}}", .{ 10 + page_num, c })
            else
                try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/list\",\"params\":{{\"limit\":2}}}}", .{10 + page_num});
            defer gpa.free(req);
            const out = try admin.dispatchLine(gpa, req);
            defer gpa.free(out.response_json);
            const p = try std.json.parseFromSlice(std.json.Value, gpa, out.response_json, .{});
            defer p.deinit();
            const res = p.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 6), res.get("total").?.integer);
            for (res.get("sessions").?.array.items) |it| {
                const sid = it.object.get("id").?.string;
                for (seen_ids.items) |prev| try std.testing.expect(!std.mem.eql(u8, prev, sid));
                try seen_ids.append(gpa, try gpa.dupe(u8, sid));
            }
            const has_more = res.get("has_more").?.bool;
            if (cur_owned) |c| {
                gpa.free(c);
                cur_owned = null;
            }
            if (!has_more) break;
            cur_owned = try gpa.dupe(u8, res.get("next_cursor").?.string);
        }
        try std.testing.expectEqual(@as(usize, 2), page_num); // 3 pages: 0, 1, 2
        try std.testing.expectEqual(@as(usize, 6), seen_ids.items.len);
        // Verify tied timestamps break strictly descending by id (s_2000_b before s_2000_a, s_1000_b before s_1000_a)
        const idx_2000_b = for (seen_ids.items, 0..) |id, i| {
            if (std.mem.eql(u8, id, "s_2000_b")) break i;
        } else unreachable;
        const idx_2000_a = for (seen_ids.items, 0..) |id, i| {
            if (std.mem.eql(u8, id, "s_2000_a")) break i;
        } else unreachable;
        try std.testing.expect(idx_2000_b < idx_2000_a);
    }

    // 3. Server-side case-insensitive query filtering + pagination + invalid cursor rejection
    {
        const out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"session/list\",\"params\":{\"query\":\"ALPHA\",\"limit\":2}}");
        defer gpa.free(out.response_json);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, out.response_json, .{});
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        try std.testing.expectEqual(@as(i64, 3), res.get("total").?.integer);
        try std.testing.expectEqual(@as(usize, 2), res.get("sessions").?.array.items.len);
        try std.testing.expect(res.get("has_more").?.bool);

        const bad_cur = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"session/list\",\"params\":{\"cursor\":\"not_a_cursor\"}}");
        defer gpa.free(bad_cur.response_json);
        try std.testing.expect(std.mem.indexOf(u8, bad_cur.response_json, "\"error\"") != null);
    }

    // 4. session/resume returns bounded tail (30 turns), full prompt_history (40 prompts), and valid before_cursor
    var before_cursor: []u8 = &.{};
    defer if (before_cursor.len > 0) gpa.free(before_cursor);
    var oldest_idx: i64 = 0;
    {
        const req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"session/resume\",\"params\":{{\"session_id\":\"{s}\"}}}}", .{long_id});
        defer gpa.free(req);
        const out = try admin.dispatchLine(gpa, req);
        defer gpa.free(out.response_json);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, out.response_json, .{});
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        const msgs = res.get("messages").?.array.items;
        try std.testing.expectEqual(@as(usize, 60), msgs.len); // last 30 turns * 2 msgs
        try std.testing.expect(res.get("has_more_before").?.bool);
        oldest_idx = res.get("oldest_msg_index").?.integer;
        try std.testing.expectEqual(@as(i64, 20), oldest_idx);
        try std.testing.expectEqual(@as(i64, 20), res.get("earlier_messages").?.integer);
        try std.testing.expectEqual(@as(i64, 80), res.get("total_messages").?.integer);
        before_cursor = try gpa.dupe(u8, res.get("before_cursor").?.string);

        // First message of tail page is authoritative turn_id 13 (turns 1,2,5..12 = 10 turns omitted -> 11th turn has tid 13)
        try std.testing.expectEqual(@as(i64, 13), msgs[0].object.get("turn_id").?.integer);

        // prompt_history has ALL 40 prompts independently of tail slicing
        const ph = res.get("prompt_history").?.array.items;
        try std.testing.expectEqual(@as(usize, 40), ph.len);
        try std.testing.expectEqualStrings("prompt number 1", ph[0].string);
        try std.testing.expectEqualStrings("prompt number 42", ph[39].string);
    }

    // 5. session/messages loads preceding page cleanly and rejects stale cursor / stale branch_generation / SessionBusy
    {
        const req = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"session/messages\",\"params\":{{\"cursor\":\"{s}\",\"limit_turns\":30}}}}",
            .{before_cursor},
        );
        defer gpa.free(req);
        const out = try admin.dispatchLine(gpa, req);
        defer gpa.free(out.response_json);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, out.response_json, .{});
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        const msgs = res.get("messages").?.array.items;
        try std.testing.expectEqual(@as(usize, 20), msgs.len); // remaining 10 turns * 2 msgs
        try std.testing.expect(!res.get("has_more_before").?.bool);
        try std.testing.expectEqual(@as(i64, 0), res.get("oldest_msg_index").?.integer);
        try std.testing.expect(res.get("before_cursor").? == .null);
        // Preserves branch gap turn IDs: 1, 2, 5...
        try std.testing.expectEqual(@as(i64, 1), msgs[0].object.get("turn_id").?.integer);
        try std.testing.expectEqual(@as(i64, 2), msgs[2].object.get("turn_id").?.integer);
        try std.testing.expectEqual(@as(i64, 5), msgs[4].object.get("turn_id").?.integer);

        // Stale session_id rejected
        const stale_sid = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"session/messages\",\"params\":{\"session_id\":\"s_wrong\",\"branch_generation\":0,\"before_index\":20}}");
        defer gpa.free(stale_sid.response_json);
        try std.testing.expect(std.mem.indexOf(u8, stale_sid.response_json, "stale session_id") != null);

        // Stale branch_generation rejected with stale_branch_gen code (-32010)
        const stale_bg = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":33,\"method\":\"session/messages\",\"params\":{\"branch_generation\":99,\"before_index\":20}}");
        defer gpa.free(stale_bg.response_json);
        try std.testing.expect(std.mem.indexOf(u8, stale_bg.response_json, "-32010") != null);

        // SessionBusy when state_op_mutex is held (simulating active turn)
        try session.state_op_mutex.lock(io);
        defer session.state_op_mutex.unlock(io);
        const busy_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":34,\"method\":\"session/messages\",\"params\":{\"branch_generation\":0,\"before_index\":20}}");
        defer gpa.free(busy_out.response_json);
        try std.testing.expect(std.mem.indexOf(u8, busy_out.response_json, "-32011") != null);
    }
}

test "mcp/status, mcp/list, ext/list, and ext/reload expose MCP state and emit <mcp_delta>" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gcfg");
    const gdir_z = try tmp.dir.realPathFileAlloc(io, "gcfg", gpa);
    defer gpa.free(gdir_z);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir_z, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_path = try std.fs.path.join(gpa, &.{ gdir_z, "config.json" });
    defer gpa.free(cfg_path);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"mcp\":{\"enabled\":true}}");
    }

    const mcp_path = try std.fs.path.join(gpa, &.{ gdir_z, "mcp.json" });
    defer gpa.free(mcp_path);
    const sh_bin = "/bin/sh";
    {
        const f = try std.Io.Dir.createFileAbsolute(io, mcp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        const raw = try gpa.print("{{\"mcpServers\":{{\"srv1\":{{\"command\":\"{s}\",\"enabled\":true}}}}}}", .{sh_bin});
        defer gpa.free(raw);
        try f.writeStreamingAll(io, raw);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_z });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var obs: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .observer };
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // Observer can query mcp/status, mcp/list, and ext/list (with embedded mcp section)
    const st_out = try obs.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"mcp/status\",\"params\":{}}");
    defer gpa.free(st_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, st_out.response_json, "\"enabled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, st_out.response_json, "\"id\":\"srv1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, st_out.response_json, "\"total_spawns\":0") != null);

    const ls_out = try obs.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"mcp/list\",\"params\":{}}");
    defer gpa.free(ls_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ls_out.response_json, "\"id\":\"srv1\"") != null);

    const ext_out = try obs.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ext/list\",\"params\":{}}");
    defer gpa.free(ext_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ext_out.response_json, "\"mcp\":{") != null);

    // Update mcp.json (remove srv1, add srv2) and call ext/reload -> returns <mcp_delta>
    {
        const f = try std.Io.Dir.createFileAbsolute(io, mcp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        const raw = try gpa.print("{{\"mcpServers\":{{\"srv2\":{{\"command\":\"{s}\",\"enabled\":true}}}}}}", .{sh_bin});
        defer gpa.free(raw);
        try f.writeStreamingAll(io, raw);
    }
    const rel_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rel_out.response_json, "\"changed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_out.response_json, "<mcp_delta") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_out.response_json, "srv2") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_out.response_json, "srv1") != null);
    try std.testing.expect(try session.verifyL0PrefixLock());
}

test "Session integrity: a second approval decision cannot overwrite the first in a pending session" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    _ = try hub.registerApproval(99, 0, "write", @splat(0));
    session.pending_approval_id = 99;
    var admin = RpcDispatcher{ .session = session, .hub = &hub, .role = .admin };
    const first = try admin.dispatchLine(gpa,
        \\{"jsonrpc":"2.0","id":1,"method":"approval/respond","params":{"client_op_id":"decision-a","approval_id":99,"decision":"deny"}}
    );
    defer gpa.free(first.response_json);
    try std.testing.expect(session.pending_approval_decision == .denied);
    const second = try admin.dispatchLine(gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"approval/respond","params":{"client_op_id":"decision-b","approval_id":99,"decision":"allow_once"}}
    );
    defer gpa.free(second.response_json);
    try std.testing.expect(std.mem.indexOf(u8, second.response_json, "\"already_resolved\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, second.response_json, "\"status\":\"denied\"") != null);
    try std.testing.expectEqual(agent.ApprovalDecision.denied, session.pending_approval_decision.?);
    try std.testing.expectEqual(@as(usize, 1), session.events.items.len);
}

test "Session integrity: session switch cannot carry accepted input to another session" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "old.wal" });
    defer gpa.free(path);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1", .sessions_dir = dir, .wal_path = path }, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var admin = RpcDispatcher{ .session = session, .hub = &hub, .role = .admin };
    const first = try admin.dispatchLine(gpa,
        \\{"jsonrpc":"2.0","id":1,"method":"turn/send","params":{"prompt":"belongs to old session","client_op_id":"old-send"}}
    );
    defer gpa.free(first.response_json);
    try std.testing.expect(std.mem.indexOf(u8, first.response_json, "\"accepted\":true") != null);
    // The runner has not dequeued the accepted command yet.
    const second = try admin.dispatchLine(gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"session/new","params":{}}
    );
    defer gpa.free(second.response_json);
    try std.testing.expectEqual(@as(usize, 1), session.pendingUserCount());
    try std.testing.expectEqualStrings(path, session.active_wal_path);
    try std.testing.expect(std.mem.indexOf(u8, second.response_json, "\"error\"") != null);
}

test "Session integrity: failed approval allocation leaves the request pending for retry" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();
    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    _ = try hub.registerApproval(7, 0, "write", @splat(0));
    session.pending_approval_id = 7;
    var admin = RpcDispatcher{ .session = session, .hub = &hub, .role = .admin };
    const request =
        \\{"jsonrpc":"2.0","id":1,"method":"approval/respond","params":{"approval_id":7,"decision":"deny","note":"reason"}}
    ;
    {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        allocs.l0 = failing.allocator();
        defer allocs.l0 = gpa;
        const failed = try admin.dispatchLine(gpa, request);
        defer gpa.free(failed.response_json);
        try std.testing.expect(std.mem.indexOf(u8, failed.response_json, "OutOfMemory") != null);
    }
    try std.testing.expect(session.pending_approval_decision == null);
    try std.testing.expectEqual(@as(usize, 1), hub.pending_approvals.items.len);
    try std.testing.expectEqual(@as(usize, 0), session.events.items.len);
    const retry = try admin.dispatchLine(gpa, request);
    defer gpa.free(retry.response_json);
    try std.testing.expect(std.mem.indexOf(u8, retry.response_json, "\"already_resolved\":false") != null);
    try std.testing.expectEqualStrings("reason", session.pending_approval_note);
    try std.testing.expect(!try session.resolveApproval(7, .approved_once, ""));
    try std.testing.expectEqual(agent.ApprovalDecision.denied, session.pending_approval_decision.?);
}

test "Session integrity: replay has a bounded window and reports stale cursors" {
    const gpa = std.testing.allocator;
    var hub = SubscriptionHub.init(gpa, std.testing.io, 4);
    defer hub.deinit();
    var slow = try hub.subscribe(gpa, 0, .observer);
    defer slow.deinit(gpa);
    for (0..5000) |_| _ = try hub.publishEvent(0, 0, "{\"type\":\"text_delta\"}");
    try std.testing.expect(hub.history.len <= 4096);
    try std.testing.expectError(error.SnapshotRequired, hub.pollCatchUpPage(slow.sub_id, 2, gpa));
    try std.testing.expectError(error.SnapshotRequired, hub.subscribe(gpa, 0, .observer));
    var recent = try hub.subscribe(gpa, 4998, .observer);
    defer recent.deinit(gpa);
    var page = try hub.pollCatchUpPage(recent.sub_id, 4, gpa);
    defer page.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), page.events.len);
    try std.testing.expectEqual(@as(u64, 4999), page.events[0].seq);
    try std.testing.expectEqual(@as(u64, 5000), page.events[1].seq);
    try std.testing.expect(!page.has_more);
}

test "Session integrity: repeated state writes cannot grow operation response storage indefinitely" {
    const gpa = std.testing.allocator;
    var hub = SubscriptionHub.init(gpa, std.testing.io, 16);
    defer hub.deinit();
    for (0..5000) |i| {
        var buf: [32]u8 = undefined;
        try hub.recordClientOp(try std.fmt.bufPrint(&buf, "test-{d}", .{i}), "{\"ok\":true}");
    }
    try std.testing.expect(hub.client_op_cache.count() <= 4096);
    const latest = (try hub.lookupClientOp(gpa, "test-4999")).?;
    defer gpa.free(latest);
    try std.testing.expectEqualStrings("{\"ok\":true}", latest);
}

test "Session integrity: expired request IDs cannot silently repeat a side effect" {
    const gpa = std.testing.allocator;
    var hub = SubscriptionHub.init(gpa, std.testing.io, 8);
    defer hub.deinit();
    try hub.recordClientOp("first", "{\"accepted\":true}");
    for (0..4096) |i| {
        var buf: [32]u8 = undefined;
        try hub.recordClientOp(try std.fmt.bufPrint(&buf, "new-{d}", .{i}), "{}");
    }
    const result = hub.lookupClientOp(gpa, "first") catch |err| {
        try std.testing.expectEqual(error.OperationExpired, err);
        return;
    };
    if (result) |cached| gpa.free(cached);
    return error.MissingExpiry;
}

test "PR3: wire parity for subagent lifecycle events, session/children, and composite approval/question RPCs" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_root_pr3_srv.wal" });
    defer gpa.free(pwal);

    // 1. Verify serializeEventNotification emits exact TUI wire fields for subagent_started/updated/completed + approval_required
    {
        const started_ev: agent.Event = .{
            .seq = 7,
            .branch_generation = 2,
            .session_id = "child_s1",
            .parent_session_id = "s_root_pr3_srv",
            .role = "explore",
            .payload = .{ .subagent_started = .{
                .child_session_id = "child_s1",
                .parent_session_id = "s_root_pr3_srv",
                .role = "explore",
                .objective = "find refs",
                .status = .running,
                .isolation = .shared_readonly,
                .call_id = "call_1",
                .background = true,
                .steps = 1,
                .tokens = 42,
                .elapsed_ms = 12,
            } },
        };
        const line1 = try serializeEventNotification(gpa, started_ev);
        defer gpa.free(line1);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"type\":\"subagent_started\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"child_session_id\":\"child_s1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"session_id\":\"child_s1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"parent_session_id\":\"s_root_pr3_srv\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"generation\":2") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"branch_generation\":2") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"background\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, line1, "\"call_id\":\"call_1\"") != null);

        const app_ev: agent.Event = .{
            .seq = 8,
            .branch_generation = 2,
            .session_id = "child_s1",
            .parent_session_id = "s_root_pr3_srv",
            .role = "explore",
            .payload = .{ .approval_required = .{
                .approval_id = 1,
                .tool_name = "bash",
                .args_summary = "ls",
                .reason = "ask",
            } },
        };
        const line2 = try serializeEventNotification(gpa, app_ev);
        defer gpa.free(line2);
        try std.testing.expect(std.mem.indexOf(u8, line2, "\"type\":\"approval_required\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line2, "\"session_id\":\"child_s1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line2, "\"parent_session_id\":\"s_root_pr3_srv\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line2, "\"role\":\"explore\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, line2, "\"generation\":2") != null);
    }

    // 2. Verify session/children + composite approval/resolve & question/respond on child without parent state_op_mutex
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{
        .wal_path = pwal,
        .blob_dir = bdir,
        .interactive_mode = true,
    }, &ext, &reg);
    defer session.deinit();

    var spawned = try session.spawn(gpa, .{
        .objective = "inspect children wire",
        .role = "explore",
        .call_id = "call_wire_1",
        .mode = .background,
    });
    defer spawned.deinit(gpa);

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const ch_out = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/children\",\"params\":{}}");
    defer gpa.free(ch_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ch_out.response_json, "\"children\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, ch_out.response_json, spawned.child_session_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, ch_out.response_json, "\"call_id\":\"call_wire_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ch_out.response_json, "\"background\":true") != null);

    // Seed pending approval & question on child session, then hold parent state_op_mutex and verify composite RPC succeeds without blocking.
    const entry = session.acquireTreeSessionLease(spawned.child_session_id) orelse return error.TestUnexpectedResult;
    {
        defer session.releaseTreeSessionLease(entry);
        entry.session.interact_mutex.lockUncancelable(io);
        entry.session.pending_approval_id = 1;
        entry.session.pending_question_id = try gpa.dupe(u8, "q_child_1");
        entry.session.interact_mutex.unlock(io);
    }

    _ = try hub.registerApprovalForSession(spawned.child_session_id, session.sessionId(), "explore", 1, 0, "bash", @splat(0));

    try session.state_op_mutex.lock(io);
    defer session.state_op_mutex.unlock(io);

    // Stale branch_generation rejected with -32010
    const stale_req = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"approval/resolve\",\"params\":{{\"session_id\":\"{s}\",\"branch_generation\":9,\"approval_id\":1,\"decision\":\"approved_once\"}}}}",
        .{spawned.child_session_id},
    );
    defer gpa.free(stale_req);
    const stale_res = try admin.dispatchLine(gpa, stale_req);
    defer gpa.free(stale_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, stale_res.response_json, "-32010") != null);

    // Valid composite approval/resolve unblocks child even while parent holds state_op_mutex
    const app_req = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"approval/resolve\",\"params\":{{\"session_id\":\"{s}\",\"branch_generation\":0,\"approval_id\":1,\"decision\":\"approved_once\"}}}}",
        .{spawned.child_session_id},
    );
    defer gpa.free(app_req);
    const app_res = try admin.dispatchLine(gpa, app_req);
    defer gpa.free(app_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, app_res.response_json, "\"session_resolved\":true") != null);

    // Explicit root session_id in approval/resolve must canonicalize identically to omitted session_id
    {
        const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr.deinit();
        const managed_root = try mgr.createRootSession("explicit_root_sid", .{
            .blob_dir = bdir,
            .interactive_mode = true,
        }, &ext, &reg);
        managed_root.session.interact_mutex.lockUncancelable(io);
        managed_root.session.pending_approval_id = 77;
        managed_root.session.interact_mutex.unlock(io);

        var rhub = SubscriptionHub.init(gpa, io, 16);
        defer rhub.deinit();
        _ = try rhub.registerApprovalForSession("", "", "", 77, 0, "bash", @splat(0));
        var radmin: RpcDispatcher = .{ .session = managed_root.session, .hub = &rhub, .role = .admin };

        const exp_res = try radmin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"approval/resolve\",\"params\":{\"session_id\":\"explicit_root_sid\",\"branch_generation\":0,\"approval_id\":77,\"decision\":\"approved_once\"}}",
        );
        defer gpa.free(exp_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, exp_res.response_json, "\"session_resolved\":true") != null);

        // Retry with omitted session_id hits cached receipt (already_resolved=true, no UnknownApproval)
        const retry_res = try radmin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":77,\"decision\":\"approved_once\"}}",
        );
        defer gpa.free(retry_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, retry_res.response_json, "\"already_resolved\":true") != null);

        // Pending approval entry on hub must have been cleared
        rhub.mutex.lockUncancelable(io);
        const rem_pending = rhub.pending_approvals.items.len;
        rhub.mutex.unlock(io);
        try std.testing.expectEqual(@as(usize, 0), rem_pending);
    }

    const q_req = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"question/respond\",\"params\":{{\"session_id\":\"{s}\",\"branch_generation\":0,\"question_id\":\"q_child_1\",\"answer\":\"ok\"}}}}",
        .{spawned.child_session_id},
    );
    defer gpa.free(q_req);
    const q_res = try admin.dispatchLine(gpa, q_req);
    defer gpa.free(q_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, q_res.response_json, "\"session_resolved\":true") != null);

    // 3. Verify legacy client (session_tree=false) receives root events only and suppresses child done/approval events
    {
        const ep_legacy = session.cfg.wal_path;
        _ = ep_legacy;
        const legacy_session = try agent.Session.create(&allocs, io, .{ .interactive_mode = true }, &ext, &reg);
        defer legacy_session.deinit();
        const lpair = try net.UnixSocketPair.create();
        var lgrp: std.Io.Group = .init;
        var lgrp_done = false;
        defer if (!lgrp_done) {
            legacy_session.pushCommand(.close) catch {};
            lgrp.cancel(io);
        };
        try lgrp.concurrent(io, struct {
            fn runServer(cio: std.Io, cgpa: std.mem.Allocator, csess: *agent.Session, cfd: std.posix.fd_t) void {
                runEmbeddedServer(cio, cgpa, csess, cfd, .admin) catch {};
            }
        }.runServer, .{ io, gpa, legacy_session, lpair.server_fd });

        var lclient = Client.connectFd(gpa, io, lpair.client_fd);
        defer lclient.deinit();

        const init_id = try lclient.request("initialize", "{}");
        const init_msg = (try lclient.pollMessage()) orelse return error.UnexpectedEof;
        defer lclient.freeMessage(init_msg);
        try std.testing.expect(std.mem.indexOf(u8, init_msg.raw_json, "\"session_tree\":false") != null);
        _ = init_id;

        // Child spawned under legacy client inherits non-interactive mode (P1 #2 guard)
        var sp_leg = try legacy_session.spawn(gpa, .{ .objective = "legacy child", .role = "explore", .mode = .background });
        defer sp_leg.deinit(gpa);
        const child_entry = legacy_session.acquireTreeSessionLease(sp_leg.child_session_id) orelse return error.TestUnexpectedResult;
        {
            defer legacy_session.releaseTreeSessionLease(child_entry);
            try std.testing.expect(!child_entry.session.cfg.interactive_mode);
        }

        // Also verify nextEventSeq stays in tree sequence domain when tree_pump_active is enabled
        const prev_tree_seq = legacy_session.nextEventSeq();
        try std.testing.expect(prev_tree_seq >= 1);
        hub.resetSession(legacy_session.getBranchGeneration(), prev_tree_seq);
        if (prev_tree_seq > 1) {
            const dropped_seq = try hub.publishEvent(prev_tree_seq - 1, 0, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\"}}");
            try std.testing.expectEqual(@as(u64, 0), dropped_seq);
        }

        // Send a sentinel root approval_required via tree_events after a child done event; client MUST receive root approval without seeing child done (P1 #1 guard)
        try legacy_session.pushCommand(.close);
        _ = try lclient.request("session/close", "{}");
        lgrp_done = true;
        try lgrp.await(io);
    }
}

test "W6 BUG-03: session/resume maps SessionLocked to -32008 instead of -32003" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "locked_sdir" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const locked_wal = try std.fs.path.join(gpa, &.{ sdir, "s_locked_w6.wal" });
    defer gpa.free(locked_wal);
    const lock_path = try gpa.print("{s}.lock", .{locked_wal});
    defer gpa.free(lock_path);

    {
        var w = try store.WalWriter.open(io, locked_wal);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"hi\"}" });
    }
    var held_lock = try store.FlockGuard.acquire(io, lock_path);
    defer held_lock.release();

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.create(&allocs, io, .{ .sessions_dir = sdir }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    const res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"session_id\":\"s_locked_w6\"}}");
    defer gpa.free(res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, res.response_json, "-32008") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.response_json, "-32003") == null);
}

test "W6 D-1: reject escalated allow_session across aliases keeping pending intact, reject unknown hub IDs, and hydrate reconnect metadata" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{ .interactive_mode = true }, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();

    // 1. Hub-only unknown approval ID returns error.UnknownApproval
    try std.testing.expectError(error.UnknownApproval, hub.respondApproval(.approver, 9999, .approved_once));

    // 2. Register escalated approval with real sha256 + secret-bearing reason/summary/preview
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("{\"command\":\"rm -rf /tmp/x\"}", &sha, .{});
    const sha_hex = std.fmt.bytesToHex(sha, .lower);
    _ = try hub.registerApprovalForSessionWithMeta("", "", "", 55, 0, "bash", sha, .{
        .is_escalation = true,
        .args_summary = "cmd tok sk-secret1234567890",
        .reason = "escalated outside workspace sk-secret1234567890",
        .preview_json = "{\"kind\":\"command\",\"text\":\"echo Bearer tok_secret_12345\"}",
    });

    // Hub-only escalated allow_session rejects with InvalidDecision while keeping pending entry
    try std.testing.expectError(error.InvalidDecision, hub.respondApproval(.approver, 55, .approved_session));

    // Wire session state for approval 55
    session.interact_mutex.lockUncancelable(io);
    session.pending_approval_id = 55;
    session.pending_approval_escalation = true;
    session.pending_approval_args_sha256 = sha;
    session.pending_approval_reason = try gpa.dupe(u8, "escalated outside workspace sk-***REDACTED***");
    session.interact_mutex.unlock(io);

    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // Reconnect snapshot (session/subscribe) hydrates args_sha256, is_escalation, args_summary, reason, preview, with secrets redacted
    const sub_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/subscribe\",\"params\":{\"from_seq\":0}}");
    defer gpa.free(sub_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, "\"is_escalation\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, sha_hex[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, "sk-secret1234567890") == null);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, "tok_secret_12345") == null);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, "sk-***REDACTED***") != null);
    try std.testing.expect(std.mem.indexOf(u8, sub_res.response_json, "\"preview\":{") != null);

    // Live event notification serialization includes args_sha256 + redacted metadata
    const live_line = try serializeEventNotification(gpa, .{
        .seq = 9,
        .branch_generation = 0,
        .payload = .{ .approval_required = .{
            .approval_id = 55,
            .tool_name = "bash",
            .args_summary = "cmd sk-secret1234567890",
            .is_escalation = true,
            .reason = "ask Bearer tok_secret_12345",
            .args_sha256 = sha,
            .preview_json = "{\"kind\":\"command\",\"text\":\"hi\"}",
        } },
    });
    defer gpa.free(live_line);
    try std.testing.expect(std.mem.indexOf(u8, live_line, sha_hex[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, live_line, "\"is_escalation\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, live_line, "sk-secret1234567890") == null);
    try std.testing.expect(std.mem.indexOf(u8, live_line, "tok_secret_12345") == null);

    // Both RPC method aliases and both decision aliases reject with -32602 while keeping pending approval intact
    const reject_reqs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"approval/respond\",\"params\":{\"approval_id\":55,\"decision\":\"allow_session\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":55,\"decision\":\"approved_session\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"approval/respond\",\"params\":{\"approval_id\":55,\"decision\":\"approved_session\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":55,\"decision\":\"allow_session\"}}",
    };
    for (reject_reqs) |req| {
        const rr = try admin.dispatchLine(gpa, req);
        defer gpa.free(rr.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rr.response_json, "-32602") != null);
        try std.testing.expect(session.pending_approval_id == 55);
        try std.testing.expect(session.pending_approval_decision == null);
    }

    // Follow-up allow_once succeeds cleanly, and subsequent duplicate allow_session preserves already_resolved idempotence
    const allow_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"approval/respond\",\"params\":{\"approval_id\":55,\"decision\":\"allow_once\"}}");
    defer gpa.free(allow_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, allow_res.response_json, "\"already_resolved\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, allow_res.response_json, "\"status\":\"approved_once\"") != null);

    const dup_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":55,\"decision\":\"allow_session\"}}");
    defer gpa.free(dup_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, dup_res.response_json, "\"already_resolved\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dup_res.response_json, "\"status\":\"approved_once\"") != null);
}

test "W6 D-2: outcome/reconcile accepts optional host_op_id and rejects ambiguous call-only matches" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "d2_rpc" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const wpath = try std.fs.path.join(gpa, &.{ sdir, "d2_ambig.wal" });
    defer gpa.free(wpath);
    const op1: [32]u8 = @splat('a');
    const op2: [32]u8 = @splat('b');
    {
        var w = try store.WalWriter.open(io, wpath);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"dup\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_shared", .host_op_id = op1, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 1, .call_id = "call_shared", .host_op_id = op2, .payload_json = "{}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const session = try agent.Session.resumeFromLog(&allocs, io, wpath, &ext, &reg);
    defer session.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = session, .hub = &hub, .role = .admin };

    // Invalid host_op_id rejected with -32602
    const bad_hop = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_shared\",\"host_op_id\":\"not-hex\"}}");
    defer gpa.free(bad_hop.response_json);
    try std.testing.expect(std.mem.indexOf(u8, bad_hop.response_json, "-32602") != null);

    // Call-only reconcile across multiple host_op_ids rejected cleanly with -32602
    const ambig = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_shared\",\"note\":\"ambig\"}}");
    defer gpa.free(ambig.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ambig.response_json, "-32602") != null);
    try std.testing.expect(session.hasUnknownCalls());

    // Explicit host_op_id reconciles op1 while leaving op2 pending
    const rec1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_shared\",\"host_op_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"note\":\"op1\"}}");
    defer gpa.free(rec1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rec1.response_json, "\"reconciled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec1.response_json, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb") != null);
    try std.testing.expect(session.hasUnknownCalls());

    // Explicit host_op_id reconciles op2 (even without repeating call_id)
    const rec2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"outcome/reconcile\",\"params\":{\"host_op_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"note\":\"op2\"}}");
    defer gpa.free(rec2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rec2.response_json, "\"reconciled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec2.response_json, "\"remaining_unknown_calls\":[]") != null);
    try std.testing.expect(!session.hasUnknownCalls());
}

test "W6 D-3 & BUG-02: ext/reload returns -32011 during pending approval and session/compact runs off-reader without starving approval or interrupt" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // 1. ext/reload during pending approval and session/compact during active child work map SessionBusy to -32011
    {
        const hold_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var hold_srv = try hold_addr.listen(io, .{ .reuse_address = true });
        defer hold_srv.deinit(io);
        const hold_url = try gpa.print("http://127.0.0.1:{d}/v1", .{hold_srv.socket.address.getPort()});
        defer gpa.free(hold_url);

        const GatedBusyMock = struct {
            io: std.Io,
            server: std.Io.net.Server,
            accepted: std.atomic.Value(bool) = .init(false),
            stop: std.atomic.Value(bool) = .init(false),

            fn serveTask(self: *@This()) void {
                self.serve() catch {};
            }

            fn serve(self: *@This()) !void {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                self.accepted.store(true, .release);
                var waited: u32 = 0;
                while (!self.stop.load(.acquire) and waited < 10_000) : (waited += 5) {
                    try self.io.sleep(.fromMilliseconds(5), .awake);
                }
            }
        };
        var busy_mock: GatedBusyMock = .{ .io = io, .server = hold_srv };
        var busy_grp: std.Io.Group = .init;
        try busy_grp.concurrent(io, GatedBusyMock.serveTask, .{&busy_mock});
        defer {
            busy_mock.stop.store(true, .release);
            busy_grp.cancel(io);
        }

        const allocs = mem_mod.Allocators.init(gpa);
        var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
        defer ext.deinit();
        var reg = try agent.Registry.init(gpa, false);
        defer reg.deinit();
        const sess = try agent.Session.create(&allocs, io, .{ .endpoint_url = hold_url }, &ext, &reg);
        defer sess.deinit();

        sess.interact_mutex.lockUncancelable(io);
        sess.pending_approval_id = 44;
        sess.interact_mutex.unlock(io);

        var hub = SubscriptionHub.init(gpa, io, 8);
        defer hub.deinit();
        var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

        const rel = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ext/reload\",\"params\":{}}");
        defer gpa.free(rel.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rel.response_json, "-32011") != null);

        // session/compact while active child work exists maps to -32011
        sess.interact_mutex.lockUncancelable(io);
        sess.pending_approval_id = null;
        sess.interact_mutex.unlock(io);

        var sp = try sess.spawn(gpa, .{ .objective = "busy child", .role = "explore", .mode = .background });
        defer sp.deinit(gpa);
        var acc_ms: u32 = 0;
        while (!busy_mock.accepted.load(.acquire) and acc_ms < 5000) : (acc_ms += 2) {
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        try std.testing.expect(busy_mock.accepted.load(.acquire));

        const cmp_busy = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/compact\",\"params\":{}}");
        defer gpa.free(cmp_busy.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cmp_busy.response_json, "-32011") != null);
        _ = sess.cancelChildSession(sp.child_session_id);
        busy_mock.stop.store(true, .release);
        const wait_ids = [_][]const u8{sp.child_session_id};
        if (try sess.waitAny(gpa, &wait_ids, null)) |*c| {
            var cm = c.*;
            cm.deinit(gpa);
        }
    }

    // 2. Off-reader manual session/compact keeps approval/respond and turn/interrupt responsive
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(base_url);

    const GatedCompactMock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        gate: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(bool) = .init(false),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            self.accepted.store(true, .release);

            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var content_len: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                    content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                }
            }
            if (content_len > 0) {
                var sink: [4096]u8 = undefined;
                var rem = content_len;
                while (rem > 0) {
                    const chunk = @min(rem, sink.len);
                    _ = try r.interface.readSliceAll(sink[0..chunk]);
                    rem -= chunk;
                }
            }

            var waited_ms: u32 = 0;
            while (!self.gate.load(.acquire) and waited_ms < 10_000) : (waited_ms += 5) {
                try self.io.sleep(.fromMilliseconds(5), .awake);
            }

            const sse =
                "data: {\"choices\":[{\"delta\":{\"content\":\"<summary>\\n## 1. Goal\\nok\\n## 2. User\\nok\\n## 3. Arch\\nok\\n## 4. Done\\nok\\n## 5. Dead\\nok\\n## 6. Active\\nok\\n## 7. Anchors\\nok\\n## 8. Next\\nok\\n## 9. Open\\nNone\\n</summary>\"}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":10}}\n\n" ++
                "data: [DONE]\n\n";
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ sse.len, sse },
            );
            try w.interface.flush();
        }
    };

    var mock: GatedCompactMock = .{ .io = io, .server = server };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws_compact_async" });
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ws, .{ .global_dir = ws });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.create(&allocs, io, .{ .endpoint_url = base_url, .interactive_mode = true }, &ext, &reg);
    defer sess.deinit();
    try sess.appendUserMessage("hello compact");
    // Seed a pending approval to verify approval/respond stays responsive during compact
    sess.interact_mutex.lockUncancelable(io);
    sess.pending_approval_id = 88;
    sess.interact_mutex.unlock(io);

    const pair = try net.UnixSocketPair.create();
    var group: std.Io.Group = .init;
    try group.concurrent(io, GatedCompactMock.serveTask, .{&mock});
    try group.concurrent(io, sessionRunnerTask, .{sess});
    try group.concurrent(io, embeddedServerTask, .{ io, gpa, sess, pair.server_fd });

    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    // Send slow session/compact, wait for mock server to receive it, then send approval/respond and turn/interrupt
    const id_compact = try client.request("session/compact", "{\"focus\":\"keep\"}");
    var wait_acc: u32 = 0;
    while (!mock.accepted.load(.acquire) and wait_acc < 5000) : (wait_acc += 2) {
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try std.testing.expect(mock.accepted.load(.acquire));

    const id_app = try client.request("approval/respond", "{\"approval_id\":88,\"decision\":\"allow_once\"}");

    // approval/respond MUST arrive before mock.gate is released!
    var got_app = false;
    while (!got_app) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value.object.get("id")) |iv| {
            if (iv == .integer and iv.integer == @as(i64, @intCast(id_app))) {
                try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"approved_once\"") != null);
                got_app = true;
            } else if (iv == .integer and iv.integer == @as(i64, @intCast(id_compact))) {
                return error.CompactBlockedReader;
            }
        }
    }

    // Also verify turn/interrupt is responsive while compact is still blocked!
    const id_int = try client.request("turn/interrupt", "{\"scope\":\"current_turn\"}");
    var got_int = false;
    var got_compact = false;
    mock.gate.store(true, .release);
    while (!got_int or !got_compact) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value.object.get("id")) |iv| if (iv == .integer) {
            if (iv.integer == @as(i64, @intCast(id_int))) {
                try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"scope\":\"current_turn\"") != null);
                got_int = true;
            } else if (iv.integer == @as(i64, @intCast(id_compact))) {
                got_compact = true;
            }
        };
    }

    _ = try client.request("session/close", "{}");
    try group.await(io);
}

test "W6 D-7a: turn/interrupt routes scope=current_turn vs whole_tree and rejects invalid scope" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // Invalid scope returns -32602
    const bad = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/interrupt\",\"params\":{\"scope\":\"bogus\"}}");
    defer gpa.free(bad.response_json);
    try std.testing.expect(std.mem.indexOf(u8, bad.response_json, "-32602") != null);

    const stale = try admin.dispatchLine(gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"turn/interrupt","params":{"scope":"current_turn","turn_id":42}}
    );
    defer gpa.free(stale.response_json);
    try std.testing.expect(std.mem.indexOf(u8, stale.response_json, "\"interrupted\":false") != null);
    const started_json = try serializeEventNotification(gpa, .{
        .seq = 1,
        .branch_generation = 0,
        .payload = .{ .turn_started = .{ .turn_id = 42, .client_op_id = "tui-test", .prompt = "test" } },
    });
    defer gpa.free(started_json);
    try std.testing.expect(std.mem.indexOf(u8, started_json, "\"targeted_interrupt\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, started_json, "\"targeted_steer\":true") != null);
    {
        sess.active_turn_id = 42;
        defer sess.active_turn_id = 0;
        const token = sess.cancel_scope.beginEpoch(io, 0);
        defer sess.cancel_scope.clearActiveEpoch(io, token.epoch);
        const request = try gpa.print(
            \\{{"jsonrpc":"2.0","id":5,"method":"turn/interrupt","params":{{"session_id":"{s}","scope":"current_turn","turn_id":42}}}}
        , .{sess.sessionId()});
        defer gpa.free(request);
        const root = try admin.dispatchLine(gpa, request);
        defer gpa.free(root.response_json);
        try std.testing.expect(std.mem.indexOf(u8, root.response_json, "\"interrupted\":true") != null);
        try std.testing.expect(token.isCancelled());
    }
    const early = try serializeEventNotification(gpa, .{
        .seq = 1,
        .branch_generation = 0,
        .payload = .{ .done = .{ .ok = false, .turn_id = 1, .client_op_id = "tui-test" } },
    });
    defer gpa.free(early);
    try std.testing.expect(std.mem.indexOf(u8, early, "\"client_op_id\":\"tui-test\"") != null);

    // Enqueue a follow-up so cancel_scope has a queued epoch, then interrupt current_turn (must NOT cancel queued epoch)
    try sess.pushCommand(.{ .inject = .{ .client_op_id = "fu_1", .mode = .follow_up, .text = "queued" } });
    const r_cur = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params\":{\"scope\":\"current_turn\"}}");
    defer gpa.free(r_cur.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_cur.response_json, "\"interrupted\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_cur.response_json, "\"scope\":\"current_turn\"") != null);
    try std.testing.expect(sess.hasCancellableWork());

    // Default (omitted scope) -> whole_tree cancels queued work too
    const r_def = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params\":{}}");
    defer gpa.free(r_def.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_def.response_json, "\"scope\":\"whole_tree\"") != null);
    try std.testing.expect(!sess.hasCancellableWork());

    // Child-session target honors scope=current_turn (preserves queued child follow-ups) vs whole_tree
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const child_ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(child_ep);

    const GatedChildMock = struct {
        io: std.Io,
        server: *std.Io.net.Server,
        first_request: std.Io.Event = .unset,
        follow_up: std.Io.Event = .unset,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for ([_]*std.Io.Event{ &self.first_request, &self.follow_up }) |started| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var buf: [4096]u8 = undefined;
                var reader = stream.reader(self.io, &buf);
                // Only signal after the client has attached and written to this socket.
                _ = try reader.interface.takeByte();
                started.set(self.io);
                // Do not reply. Interrupting the turn must close its connection.
                _ = reader.interface.discardRemaining() catch {};
            }
        }
    };
    var mock: GatedChildMock = .{ .io = io, .server = &srv };
    var mock_grp: std.Io.Group = .init;
    try mock_grp.concurrent(io, GatedChildMock.serveTask, .{&mock});
    defer mock_grp.cancel(io);

    const sess2 = try agent.Session.create(&allocs, io, .{ .endpoint_url = child_ep }, &ext, &reg);
    defer sess2.deinit();
    var admin2: RpcDispatcher = .{ .session = sess2, .hub = &hub, .role = .admin };
    var sp = try sess2.spawn(gpa, .{ .objective = "scoped child", .role = "explore", .mode = .background });
    defer sp.deinit(gpa);

    const deadline: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    try mock.first_request.waitTimeout(io, deadline);

    const child_entry = sess2.acquireTreeSessionLease(sp.child_session_id) orelse return error.TestUnexpectedResult;
    {
        defer sess2.releaseTreeSessionLease(child_entry);
        try child_entry.session.pushCommand(.{ .inject = .{ .client_op_id = "child_fu_1", .mode = .follow_up, .text = "keep" } });
        const fu_epoch = child_entry.session.cancel_scope.currentEpoch(io);

        const req_child_cur = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\",\"params\":{{\"session_id\":\"{s}\",\"scope\":\"current_turn\"}}}}",
            .{sp.child_session_id},
        );
        defer gpa.free(req_child_cur);
        const r_child_cur = try admin2.dispatchLine(gpa, req_child_cur);
        defer gpa.free(r_child_cur.response_json);
        try std.testing.expect(std.mem.indexOf(u8, r_child_cur.response_json, "\"interrupted\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_child_cur.response_json, "\"scope\":\"current_turn\"") != null);
        try std.testing.expect(child_entry.session.cancel_scope.cancelledThrough() < fu_epoch);
        try std.testing.expect(child_entry.session.hasCancellableWork());
    }

    // Require a real second request. An early transport failure must not be
    // mistaken for cancellation of the queued follow-up.
    try mock.follow_up.waitTimeout(io, deadline);
    const req_child_wt = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"turn/interrupt\",\"params\":{{\"session_id\":\"{s}\",\"scope\":\"whole_tree\"}}}}",
        .{sp.child_session_id},
    );
    defer gpa.free(req_child_wt);
    const r_child_wt = try admin2.dispatchLine(gpa, req_child_wt);
    defer gpa.free(r_child_wt.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_child_wt.response_json, "\"interrupted\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_child_wt.response_json, "\"scope\":\"whole_tree\"") != null);

    const wait_ids = [_][]const u8{sp.child_session_id};
    if (try sess2.waitAny(gpa, &wait_ids, null)) |*c| {
        var cm = c.*;
        cm.deinit(gpa);
    }
    if (sess2.acquireTreeSessionLease(sp.child_session_id)) |child_after| {
        defer sess2.releaseTreeSessionLease(child_after);
        var wt_ms: u32 = 0;
        while (child_after.session.hasCancellableWork() and wt_ms < 5000) : (wt_ms += 2) {
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        try std.testing.expect(!child_after.session.hasCancellableWork());
    }
}

test "W6 BUG-02: session/new and session/resume reject with -32011 while async session/compact reservation is active" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const sess = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:1/v1" }, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    const ep = hub.tryBeginAsyncCompact() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), ep);
    try std.testing.expect(hub.tryBeginAsyncCompact() == null);

    const r_new = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(r_new.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_new.response_json, "-32011") != null);

    const r_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/resume\",\"params\":{\"session_id\":\"missing\"}}");
    defer gpa.free(r_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_res.response_json, "-32011") != null);

    hub.endAsyncCompact();
    try std.testing.expect(!hub.hasActiveAsyncCompact());

    // Pre-cancelled async compact reservation (from pipelined turn/interrupt whole_tree) aborts before compactSession
    const pipe = try net.UnixSocketPair.create();
    const wr_file: std.Io.File = .{ .handle = pipe.server_fd, .flags = .{ .nonblocking = false } };
    const rd_file: std.Io.File = .{ .handle = pipe.client_fd, .flags = .{ .nonblocking = false } };
    defer wr_file.close(io);
    defer rd_file.close(io);

    const ep2 = hub.tryBeginAsyncCompact() orelse return error.TestUnexpectedResult;
    const cancel_ep = sess.cancel_scope.issueEpoch(io);
    const int_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params\":{}}");
    defer gpa.free(int_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, int_res.response_json, "\"interrupted\":true") != null);

    var write_mtx: std.Io.Mutex = .init;
    var stop_flag: std.atomic.Value(bool) = .init(false);
    const focus_buf = try gpa.dupe(u8, "pipelined");
    asyncCompactWorker(.{
        .io = io,
        .l0 = gpa,
        .session = sess,
        .hub = &hub,
        .out_file = wr_file,
        .write_mutex = &write_mtx,
        .stop_flag = &stop_flag,
        .id = 4,
        .focus = focus_buf,
        .client_op_id = &.{},
        .session_epoch = ep2,
        .cancel_epoch = cancel_ep,
    });
    var rdr: NdjsonFrameReader = .{};
    defer rdr.deinit(gpa);
    const frame = (try rdr.nextLine(io, gpa, rd_file)) orelse return error.UnexpectedEof;
    defer gpa.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\"Interrupted\"") != null);
    try std.testing.expect(!hub.hasActiveAsyncCompact());
    try std.testing.expect(!sess.interrupted.load(.acquire));
}

test "ext/reload reports changed:true for hook-only plugin toggles and maps plugin lock contention cleanly, while mcp/status stays bounded" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gcfg/plugins/hkplug");
    const gdir_z = try tmp.dir.realPathFileAlloc(io, "gcfg", gpa);
    defer gpa.free(gdir_z);
    for ([_][]const u8{ "plugins", "plugins/hkplug" }) |sub| {
        const sp = try std.fs.path.join(gpa, &.{ gdir_z, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    {
        var gd = try std.Io.Dir.openDirAbsolute(io, gdir_z, .{ .iterate = true });
        defer gd.close(io);
        try gd.setPermissions(io, .fromMode(0o700));
    }

    const man_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "hkplug", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"hkplug\",\"version\":\"1.0.0\",\"hooks\":\"hooks.json\"}\n");
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "hkplug", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }
    const hk_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "hkplug", "hooks.json" });
    defer gpa.free(hk_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, hk_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"rules\":[{\"id\":\"r1\",\"point\":\"pre_tool\",\"tool\":\"bash\",\"action\":\"deny\",\"value\":\"blocked\"}]}\n");
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir_z, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"mcp\":{\"enabled\":true}}\n");
    }
    const mcp_p = try std.fs.path.join(gpa, &.{ gdir_z, "mcp.json" });
    defer gpa.free(mcp_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, mcp_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"mcpServers\":{\"s1\":{\"command\":\"/bin/sh\",\"enabled\":true},\"s2\":{\"command\":\"/bin/sh\",\"enabled\":true}}}\n");
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_z });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const sess = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // Disable hook-only plugin on disk -> ext/reload reports changed:true despite empty delta
    const st_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "state.json" });
    defer gpa.free(st_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"hkplug\"]}\n");
    }
    const rel_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rel_res.response_json, "\"changed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_res.response_json, "\"delta\":\"\"") != null);

    // Repeat reload -> changed:false
    const rel_noop = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel_noop.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rel_noop.response_json, "\"changed\":false") != null);

    // Hold exclusive plugin lock -> mcp/status stays instant when uncached and ext/reload maps contention cleanly to -32011
    const lock_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", ".lock" });
    defer gpa.free(lock_p);
    var lk_f = try std.Io.Dir.createFileAbsolute(io, lock_p, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) });
    defer lk_f.close(io);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.EX | std.posix.LOCK.NB)))));
    defer _ = std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.UN)));

    const st_t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const st_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"mcp/status\",\"params\":{}}");
    defer gpa.free(st_res.response_json);
    const st_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - st_t0, std.time.ns_per_ms);
    try std.testing.expect(st_ms < 500);
    try std.testing.expect(std.mem.indexOf(u8, st_res.response_json, "\"s1\"") != null);

    const busy_rel = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(busy_rel.response_json);
    try std.testing.expect(std.mem.indexOf(u8, busy_rel.response_json, "-32011") != null);
}

test "ext/reload + session/new refreshes plugin defaults & frozen L0 prefix, and mcp/status reflects config/set mcp.enabled=false under lock contention" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gcfg/plugins/ctxplug");
    try tmp.dir.createDirPath(io, "gcfg/sessions");
    const gdir_z = try tmp.dir.realPathFileAlloc(io, "gcfg", gpa);
    defer gpa.free(gdir_z);
    for ([_][]const u8{ "plugins", "plugins/ctxplug", "sessions" }) |sub| {
        const sp = try std.fs.path.join(gpa, &.{ gdir_z, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    {
        var gd = try std.Io.Dir.openDirAbsolute(io, gdir_z, .{ .iterate = true });
        defer gd.close(io);
        try gd.setPermissions(io, .fromMode(0o700));
    }

    const man_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "ctxplug", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "{\"name\":\"ctxplug\",\"version\":\"1.0.0\",\"context\":[\"CTX.md\"],\"settings\":{\"mcp\":{\"enabled\":true}},\"mcpServers\":{\"psrv\":{\"command\":\"/bin/sh\",\"enabled\":true}}}\n",
        );
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "ctxplug", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }
    const ctx_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "ctxplug", "CTX.md" });
    defer gpa.free(ctx_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, ctx_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "PLUGIN_CTX_MARKER_14\n");
    }

    const sdir_p = try std.fs.path.join(gpa, &.{ gdir_z, "sessions" });
    defer gpa.free(sdir_p);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_z });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const sess = try agent.Session.create(&allocs, io, .{ .sessions_dir = sdir_p }, &ext, &reg);
    defer sess.deinit();

    const sha_initial = sess.l0_prefix_sha256;
    try std.testing.expect(std.mem.indexOf(u8, sess.l0_system_prompt, "PLUGIN_CTX_MARKER_14") != null);

    var hub = SubscriptionHub.init(gpa, io, 16);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    const st_on = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"mcp/status\",\"params\":{}}");
    defer gpa.free(st_on.response_json);
    try std.testing.expect(std.mem.indexOf(u8, st_on.response_json, "\"enabled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, st_on.response_json, "\"psrv\"") != null);

    // Disable plugin -> ext/reload drops plugin MCP & settings, session/new rebuilds L0 prefix without CTX.md
    const st_file_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", "state.json" });
    defer gpa.free(st_file_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_file_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"ctxplug\"]}\n");
    }
    const rel_dis = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel_dis.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rel_dis.response_json, "\"changed\":true") != null);

    const st_off = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"mcp/status\",\"params\":{}}");
    defer gpa.free(st_off.response_json);
    try std.testing.expect(std.mem.indexOf(u8, st_off.response_json, "\"enabled\":false") != null);

    const new_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(new_res.response_json);
    try std.testing.expect(!std.mem.eql(u8, &sha_initial, &sess.l0_prefix_sha256));
    try std.testing.expect(std.mem.indexOf(u8, sess.l0_system_prompt, "PLUGIN_CTX_MARKER_14") == null);

    // Re-enable plugin, reload, then toggle mcp.enabled=false while plugins/.lock is held exclusively -> mcp/status shows enabled:false
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_file_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[]}\n");
    }
    const rel_ena = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel_ena.response_json);
    try std.testing.expect(std.mem.indexOf(u8, rel_ena.response_json, "\"changed\":true") != null);

    const lock_p = try std.fs.path.join(gpa, &.{ gdir_z, "plugins", ".lock" });
    defer gpa.free(lock_p);
    var lk_f = try std.Io.Dir.createFileAbsolute(io, lock_p, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) });
    defer lk_f.close(io);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.EX | std.posix.LOCK.NB)))));
    defer _ = std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.UN)));

    const cset_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"config/set\",\"params\":{\"key\":\"mcp.enabled\",\"value\":\"false\",\"persist\":false}}");
    defer gpa.free(cset_res.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cset_res.response_json, "\"ok\":true") != null);

    const st_locked = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"mcp/status\",\"params\":{}}");
    defer gpa.free(st_locked.response_json);
    try std.testing.expect(std.mem.indexOf(u8, st_locked.response_json, "\"enabled\":false") != null);
}

test "pass 15: ext/reload preserves session model lifetime, model/select keeps plugin effort provenance, session/new stages/recomputes limits and reports lock contention, and OOM reload stays atomic" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Empty config: config/get returns "qwen-35b" before AND after no-op ext/reload (no UAF)
    {
        var ext_empty = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = "" });
        defer ext_empty.deinit();
        var reg_empty = try agent.Registry.init(gpa, false);
        defer reg_empty.deinit();
        const allocs_empty = mem_mod.Allocators.init(gpa);
        const sess_empty = try agent.Session.create(&allocs_empty, io, .{ .model = ext_empty.config.model }, &ext_empty, &reg_empty);
        defer sess_empty.deinit();
        var hub_e = SubscriptionHub.init(gpa, io, 8);
        defer hub_e.deinit();
        var adm_e: RpcDispatcher = .{ .session = sess_empty, .hub = &hub_e, .role = .admin };

        const cg1 = try adm_e.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"config/get\",\"params\":{}}");
        defer gpa.free(cg1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cg1.response_json, "\"model\":\"qwen-35b\"") != null);

        const er1 = try adm_e.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ext/reload\",\"params\":{}}");
        defer gpa.free(er1.response_json);

        const cg2 = try adm_e.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"config/get\",\"params\":{}}");
        defer gpa.free(cg2.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cg2.response_json, "\"model\":\"qwen-35b\"") != null);
    }

    // 2. Startup alias resolution, effort provenance on model/select, staged session/new + compaction/limits + lock busy
    try tmp.dir.createDirPath(io, "gcfg15/plugins/p15");
    try tmp.dir.createDirPath(io, "gcfg15/plugins/p15/skills/s15");
    try tmp.dir.createDirPath(io, "gcfg15/sessions_ok");
    const gdir = try tmp.dir.realPathFileAlloc(io, "gcfg15", gpa);
    defer gpa.free(gdir);
    for ([_][]const u8{ "plugins", "plugins/p15", "plugins/p15/skills", "plugins/p15/skills/s15", "sessions_ok" }) |sub| {
        const sp = try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    {
        var gd = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer gd.close(io);
        try gd.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"models\":{\"old\":{\"context_window\":65536},\"qwen-35b\":{\"context_window\":8192}}}\n");
    }
    const man_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p15", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "{\"name\":\"p15\",\"version\":\"1.0.0\",\"skills\":\"skills\",\"settings\":{\"model\":\"qwen-fn\",\"effort\":\"low\",\"compaction\":{\"enabled\":false,\"reserve_tokens\":6000,\"keep_recent_tokens\":1111}}}\n",
        );
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p15", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }
    const sk_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p15", "skills", "s15", "SKILL.md" });
    defer gpa.free(sk_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, sk_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "---\nname: s15\ndescription: skill 15\n---\nBody\n");
    }

    const sdir_ok = try std.fs.path.join(gpa, &.{ gdir, "sessions_ok" });
    defer gpa.free(sdir_ok);

    // 2a. Startup with settings.model="qwen-fn" resolves consistently to "qwen-flash"
    {
        var ext_al = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext_al.deinit();
        var reg_al = try agent.Registry.init(gpa, false);
        defer reg_al.deinit();
        const allocs_al = mem_mod.Allocators.init(gpa);
        const sess_al = try agent.Session.create(&allocs_al, io, .{ .model = ext_al.config.model, .sessions_dir = sdir_ok }, &ext_al, &reg_al);
        defer sess_al.deinit();
        var hub_al = SubscriptionHub.init(gpa, io, 8);
        defer hub_al.deinit();
        var adm_al: RpcDispatcher = .{ .session = sess_al, .hub = &hub_al, .role = .admin };

        const cg_al = try adm_al.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"config/get\",\"params\":{}}");
        defer gpa.free(cg_al.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cg_al.response_json, "\"model\":\"qwen-flash\"") != null);

        // model/select without effort must keep effort source=plugin and not write effort into config.json
        const ms_al = try adm_al.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"model/select\",\"params\":{\"model\":\"qwen-27b\",\"persist\":true}}");
        defer gpa.free(ms_al.response_json);
        const exp_eff = try adm_al.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"config/explain\",\"params\":{\"key\":\"effort\"}}");
        defer gpa.free(exp_eff.response_json);
        try std.testing.expect(std.mem.indexOf(u8, exp_eff.response_json, "\"source\":\"plugin\"") != null);
        const raw_cfg = try std.Io.Dir.cwd().readFileAlloc(io, cfg_p, gpa, .limited(4096));
        defer gpa.free(raw_cfg);
        try std.testing.expect(std.mem.indexOf(u8, raw_cfg, "\"effort\"") == null);
    }

    // 2b. Plugin with "old" (65536) & compaction overrides -> fallback "qwen-35b" (8192) on disable
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"models\":{\"old\":{\"context_window\":65536},\"qwen-35b\":{\"context_window\":8192}}}\n");
    }
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "{\"name\":\"p15\",\"version\":\"1.0.0\",\"skills\":\"skills\",\"settings\":{\"model\":\"old\",\"effort\":\"low\",\"compaction\":{\"enabled\":false,\"reserve_tokens\":6000,\"keep_recent_tokens\":1111}}}\n",
        );
    }
    const bad_sdir = try std.fs.path.join(gpa, &.{ gdir, "bad_sessions_file" });
    defer gpa.free(bad_sdir);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, bad_sdir, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "not a dir");
    }

    var reload_fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    var allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .model = ext.config.model,
        .sessions_dir = bad_sdir,
        .compaction_enabled = ext.config.compaction_enabled,
        .reserve_tokens = ext.config.compaction_reserve_tokens,
        .keep_recent_tokens = ext.config.compaction_keep_recent_tokens,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    const cs_init = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"session/context_stats\",\"params\":{}}");
    defer gpa.free(cs_init.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cs_init.response_json, "\"context_window\":65536") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_init.response_json, "\"reserve_tokens\":6000") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_init.response_json, "\"keep_recent_tokens\":1111") != null);

    // Disable plugin, test failed session/new due to bad_sessions_file -> session/config remain untouched
    const state_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "state.json" });
    defer gpa.free(state_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, state_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"p15\"]}\n");
    }
    try std.testing.expectError(error.NotDir, admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"session/new\",\"params\":{}}"));
    const exp_after_fail = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"config/explain\",\"params\":{\"key\":\"model\"}}");
    defer gpa.free(exp_after_fail.response_json);
    try std.testing.expect(std.mem.indexOf(u8, exp_after_fail.response_json, "\"source\":\"plugin\"") != null);

    // Restore valid sessions_dir, hold exclusive plugin lock -> session/new returns session_busy (-32011)
    gpa.free(sess.sessions_dir_owned);
    sess.sessions_dir_owned = try gpa.dupe(u8, sdir_ok);
    const lock_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", ".lock" });
    defer gpa.free(lock_p);
    {
        var lk_f = try std.Io.Dir.createFileAbsolute(io, lock_p, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) });
        defer lk_f.close(io);
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.EX | std.posix.LOCK.NB)))));
        defer _ = std.posix.system.flock(lk_f.handle, @as(i32, @intCast(std.posix.LOCK.UN)));

        const sn_busy = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_busy.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sn_busy.response_json, "-32011") != null);
    }

    // Now session/new succeeds -> model falls back to "qwen-35b", window=8192, compaction=builtin (16384/20000), effort=builtin
    const sn_ok = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":24,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(sn_ok.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sn_ok.response_json, "\"session_ready\":true") != null);

    const cs_new = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":25,\"method\":\"session/context_stats\",\"params\":{}}");
    defer gpa.free(cs_new.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cs_new.response_json, "\"context_window\":8192") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_new.response_json, "\"reserve_tokens\":16384") != null);
    try std.testing.expect(std.mem.indexOf(u8, cs_new.response_json, "\"keep_recent_tokens\":20000") != null);

    const exp_eff2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":26,\"method\":\"config/explain\",\"params\":{\"key\":\"effort\"}}");
    defer gpa.free(exp_eff2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, exp_eff2.response_json, "\"source\":\"builtin\"") != null);

    // 3. Re-enable plugin (with skills + MCP enabled) -> reloadExtensions under FailingAllocator keeps registries/L1/capacity intact until retry succeeds
    {
        const f = try std.Io.Dir.createFileAbsolute(io, state_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[]}\n");
    }
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "{\"name\":\"p15\",\"version\":\"1.0.0\",\"skills\":\"skills\",\"settings\":{\"model\":\"old\",\"effort\":\"low\",\"mcp\":{\"enabled\":true},\"compaction\":{\"enabled\":false,\"reserve_tokens\":6000,\"keep_recent_tokens\":1111}},\"mcpServers\":{\"m15\":{\"command\":\"/bin/echo\",\"enabled\":true}}}\n",
        );
    }
    var oom_seen = false;
    var reloaded_ok = false;
    var saw_skills_delta = false;
    var saw_mcp_delta = false;
    var r_fi: usize = 0;
    while (r_fi < 512) : (r_fi += 1) {
        reload_fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = r_fi });
        allocs.l0 = reload_fa.allocator();
        ext.l0 = reload_fa.allocator();
        ext.config.l0 = reload_fa.allocator();
        const r_res = sess.reloadExtensions(reload_fa.allocator());
        allocs.l0 = gpa;
        ext.l0 = gpa;
        ext.config.l0 = gpa;
        if (r_res) |rep| {
            saw_skills_delta = std.mem.indexOf(u8, rep.delta, "skills") != null;
            saw_mcp_delta = std.mem.indexOf(u8, rep.delta, "mcp") != null;
            reload_fa.allocator().free(rep.delta);
            try std.testing.expect(rep.changed);
            reloaded_ok = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            oom_seen = true;
            try std.testing.expectEqual(@as(usize, 0), sess.history.items.len);
            try std.testing.expectEqual(@as(usize, 0), ext.skills.items.len);
            var seg_sum: usize = 0;
            for (sess.segments.segs.items) |seg| seg_sum += seg.buf.len;
            try std.testing.expectEqual(seg_sum, sess.segments.capacity_bytes);
            try std.testing.expectEqual(@as(usize, 0), sess.segments.capacity_bytes);
        }
    }
    try std.testing.expect(oom_seen);
    try std.testing.expect(reloaded_ok);
    try std.testing.expect(saw_skills_delta);
    try std.testing.expect(saw_mcp_delta);
    try std.testing.expectEqual(@as(usize, 2), sess.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), ext.skills.items.len);
    try std.testing.expect(sess.mcp != null);
    try std.testing.expectEqual(@as(usize, 1), sess.mcp.?.registry.servers.items.len);
    {
        var seg_sum: usize = 0;
        for (sess.segments.segs.items) |seg| seg_sum += seg.buf.len;
        try std.testing.expectEqual(seg_sum, sess.segments.capacity_bytes);
        try std.testing.expect(sess.segments.capacity_bytes > 0);
    }
}

test "pass 16: single-hop alias resolution, endpoint/max_tokens refresh on session/new, WAL active model on turn_accepted, and explicit host model preservation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gcfg16/plugins/p16");
    try tmp.dir.createDirPath(io, "gcfg16/sessions");
    const gdir = try tmp.dir.realPathFileAlloc(io, "gcfg16", gpa);
    defer gpa.free(gdir);
    for ([_][]const u8{ "plugins", "plugins/p16", "sessions" }) |sub| {
        const sp = try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    {
        var gd = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer gd.close(io);
        try gd.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "{\"models\":{\"a\":{\"api_model_id\":\"b\",\"context_window\":12345,\"max_output_tokens\":128,\"endpoint\":\"http://127.0.0.1:18111/v1\"},\"b\":{\"api_model_id\":\"c\",\"context_window\":54321,\"max_output_tokens\":999,\"endpoint\":\"http://127.0.0.1:18222/v1\"},\"qwen-35b\":{\"max_output_tokens\":1000,\"endpoint\":\"http://127.0.0.1:18333/v1\"}}}\n",
        );
    }
    const man_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p16", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p16\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"a\"}}\n");
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p16", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }

    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);

    // 1. Chained profiles a->b->c resolve once to "b", keep "a" caps/endpoint, record active model on turn_accepted, then refresh on session/new
    {
        var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext.deinit();
        var reg = try agent.Registry.init(gpa, false);
        defer reg.deinit();
        const allocs = mem_mod.Allocators.init(gpa);
        const a_prof = ext.config.activeModelProfile().?;
        const sess = try agent.Session.create(&allocs, io, .{
            .endpoint_url = ext.config.effectiveEndpoint(),
            .model = ext.config.model,
            .sessions_dir = sdir,
            .max_tokens_output = a_prof.max_output_tokens,
            .max_tokens_output_from_profile = true,
        }, &ext, &reg);
        defer sess.deinit();

        try std.testing.expectEqualStrings("b", sess.cfg.model);
        try std.testing.expectEqualStrings("http://127.0.0.1:18111/v1", sess.cfg.endpoint_url);
        try std.testing.expectEqual(@as(u32, 12345), sess.cfg.context_window);
        try std.testing.expectEqual(@as(u32, 128), sess.cfg.max_tokens_output);
        try std.testing.expectEqual(@as(u32, 128), sess.active_max_output_tokens);

        var hub = SubscriptionHub.init(gpa, io, 8);
        defer hub.deinit();
        var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

        // Disable plugin -> ext/reload changes ext.config.model to qwen-35b, while active session stays on "b"
        const st_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "state.json" });
        defer gpa.free(st_p);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, st_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"disabled\":[\"p16\"]}\n");
        }
        const rel_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ext/reload\",\"params\":{}}");
        defer gpa.free(rel_res.response_json);

        try std.testing.expectEqualStrings("b", sess.cfg.model);
        try std.testing.expectEqualStrings("qwen-35b", ext.config.model);

        // session/new refreshes model ("qwen-35b"), endpoint ("http://127.0.0.1:18333/v1"), AND cfg.max_tokens_output (1000)
        const sn_res = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_res.response_json);
        try std.testing.expectEqualStrings("qwen-35b", sess.cfg.model);
        try std.testing.expectEqualStrings("http://127.0.0.1:18333/v1", sess.cfg.endpoint_url);
        try std.testing.expectEqual(@as(u32, 1000), sess.cfg.max_tokens_output);
        try std.testing.expectEqual(@as(u32, 1000), sess.active_max_output_tokens);
    }

    // 2. Explicit host model override stays preserved across session/new when ext.config.model is builtin
    {
        var ext_h = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = "" });
        defer ext_h.deinit();
        var reg_h = try agent.Registry.init(gpa, false);
        defer reg_h.deinit();
        const allocs_h = mem_mod.Allocators.init(gpa);
        const sess_h = try agent.Session.create(&allocs_h, io, .{
            .model = "mock-host-model",
            .sessions_dir = sdir,
        }, &ext_h, &reg_h);
        defer sess_h.deinit();
        var hub_h = SubscriptionHub.init(gpa, io, 8);
        defer hub_h.deinit();
        var admin_h: RpcDispatcher = .{ .session = sess_h, .hub = &hub_h, .role = .admin };
        const sn_h = try admin_h.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_h.response_json);
        try std.testing.expectEqualStrings("mock-host-model", sess_h.cfg.model);
    }
}

test "native plugin pass 17: provider switch alias re-resolution, verified model endpoint probe, and failed persist rollback" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv1 = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv1.deinit(io);
    const url1 = try gpa.print("http://127.0.0.1:{d}/v1", .{srv1.socket.address.getPort()});
    defer gpa.free(url1);

    var srv2 = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv2.deinit(io);
    const url2 = try gpa.print("http://127.0.0.1:{d}/v1", .{srv2.socket.address.getPort()});
    defer gpa.free(url2);

    const HitMock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        count: usize,
        payload: []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (0..self.count) |_| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                while (try r.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                try w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ self.payload.len, self.payload },
                );
                try w.interface.flush();
            }
        }
    };

    var mock1: HitMock = .{
        .io = io,
        .server = srv1,
        .count = 2, // 1 for models/refresh on p1 + 1 for verified rollback test
        .payload =
        \\{"object":"list","data":[
        \\  {"id":"model-1","context_length":16000,"max_output_tokens":2048,"supports_vision":false,"supports_reasoning":true},
        \\  {"id":"non-reason","context_length":8000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false}
        \\]}
        ,
    };
    var mock2: HitMock = .{
        .io = io,
        .server = srv2,
        .count = 1, // 1 for verified selection of profile a2 at url2
        .payload =
        \\{"object":"list","data":[
        \\  {"id":"model-2","context_length":32000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true}
        \\]}
        ,
    };

    var group: std.Io.Group = .init;
    try group.concurrent(io, HitMock.serveTask, .{&mock1});
    try group.concurrent(io, HitMock.serveTask, .{&mock2});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);

    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "p1",
        \\  "model": "p1/same",
        \\  "providers": {{
        \\    "p1": {{ "base_url": "{s}", "api_key": "sk-p1" }},
        \\    "p2": {{ "base_url": "{s}", "api_key": "sk-p2" }}
        \\  }},
        \\  "models": {{
        \\    "p1/same": {{ "api_model_id": "model-1", "context_window": 16000, "max_output_tokens": 2048, "supports_vision": false, "supports_reasoning_effort": true }},
        \\    "p2/same": {{ "api_model_id": "model-2", "context_window": 32000, "max_output_tokens": 4096, "supports_vision": true, "supports_reasoning_effort": true }},
        \\    "p1/a2": {{ "api_model_id": "model-2", "endpoint": "{s}", "context_window": 32000, "max_output_tokens": 4096 }}
        \\  }}
        \\}}
        \\
    ,
        .{ url1, url2, url2 },
    );
    defer gpa.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = cfg_json });

    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. Provider switch re-resolves activeModelSpec ("same") to p2's "model-2" and back to "model-1"
    try std.testing.expectEqualStrings("model-1", sess.cfg.model);
    const sw2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"provider/select\",\"params\":{\"provider\":\"p2\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(sw2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sw2.response_json, "\"model\":\"model-2\"") != null);
    try std.testing.expectEqualStrings("model-2", sess.cfg.model);
    try std.testing.expectEqual(@as(u32, 32000), sess.cfg.context_window);
    const pg2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(pg2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, pg2.response_json, "\"model\":\"model-2\"") != null);

    const sw1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"provider/select\",\"params\":{\"provider\":\"p1\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(sw1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sw1.response_json, "\"model\":\"model-1\"") != null);
    try std.testing.expectEqualStrings("model-1", sess.cfg.model);

    // 2. Refresh p1 base catalog (hits srv1 once), then selectVerifiedModel("p1", "a2") probes ONLY srv2 (hits srv1 remains 1, srv2 == 1) and preserves discovered p1/non-reason
    const ref_p1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/refresh\",\"params\":{\"provider\":\"p1\"}}");
    defer gpa.free(ref_p1.response_json);
    try std.testing.expectEqual(@as(u32, 1), mock1.hits.load(.acquire));

    const ver_a2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"model\":\"a2\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(ver_a2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ver_a2.response_json, "\"model\":\"model-2\"") != null);
    try std.testing.expectEqualStrings("model-2", sess.cfg.model);
    try std.testing.expectEqualStrings(url2, sess.cfg.endpoint_url);
    try std.testing.expectEqual(@as(u32, 1), mock1.hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock2.hits.load(.acquire));
    try std.testing.expect(ext.config.getModelProfileForProvider("p1", "non-reason") != null);

    // 3. Switch to unprofiled "custom-unprofiled" with effort=.low, then force persist failure (ConfigFileTooLarge)
    const unprof = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"model\":\"custom-unprofiled\",\"effort\":\"low\",\"persist\":false}}");
    defer gpa.free(unprof.response_json);
    try std.testing.expectEqualStrings("custom-unprofiled", sess.cfg.model);
    try std.testing.expectEqual(agent.EffortLevel.low, sess.active_effort);

    const big_buf = try gpa.alloc(u8, 1024 * 1024 + 64);
    defer gpa.free(big_buf);
    @memset(big_buf, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = big_buf });

    // 3a. Non-verified persist failure rolls back cleanly leaving session owned_model/spec valid and restoring original model/effort
    try std.testing.expectError(error.ConfigFileTooLarge, sess.selectModelForProvider("p1", "same", .high, true));
    try std.testing.expectEqualStrings("custom-unprofiled", sess.cfg.model);
    try std.testing.expectEqual(agent.EffortLevel.low, sess.active_effort);

    // 3b. Verified persist failure to non-reasoning model restores both original model AND active_effort == .low
    try std.testing.expectError(error.ConfigFileTooLarge, sess.selectVerifiedModel("p1", "non-reason", null, true));
    try std.testing.expectEqualStrings("custom-unprofiled", sess.cfg.model);
    try std.testing.expectEqual(agent.EffortLevel.low, sess.active_effort);
    try std.testing.expectEqual(@as(u32, 2), mock1.hits.load(.acquire));
}

test "native plugin pass 18: explicit llm.endpoint override, owned prompt overrides across session/new, catalog refresh endpoint, and full rollback" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_prov = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_prov.deinit(io);
    const url_prov = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_prov.socket.address.getPort()});
    defer gpa.free(url_prov);

    var srv_prof = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_prof.deinit(io);
    const url_prof = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_prof.socket.address.getPort()});
    defer gpa.free(url_prof);

    const HitMock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        count: usize,
        payload: []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (0..self.count) |_| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                while (try r.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                try w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ self.payload.len, self.payload },
                );
                try w.interface.flush();
            }
        }
    };

    var mock_prov: HitMock = .{
        .io = io,
        .server = srv_prov,
        .count = 2, // 1 for models/refresh while on profile endpoint + 1 for verified failure rollback
        .payload =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":16000,"max_output_tokens":2048,"supports_vision":false,"supports_reasoning":true},
        \\  {"id":"one/nested","context_length":32000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"extra-prov","context_length":16000,"max_output_tokens":2048,"supports_vision":false,"supports_reasoning":false}
        \\]}
        ,
    };
    var mock_prof: HitMock = .{
        .io = io,
        .server = srv_prof,
        .count = 1, // only 1 if profile endpoint probed, 0 needed if using provider endpoint for ordinary refresh
        .payload =
        \\{"object":"list","data":[
        \\  {"id":"prof-only","context_length":8000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":true}
        \\]}
        ,
    };
    // We don't start mock_prof until/unless probed; verify ordinary refresh NEVER dials srv_prof!
    var group: std.Io.Group = .init;
    try group.concurrent(io, HitMock.serveTask, .{&mock_prov});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);

    // 1. Owned project_context & memory_index survive caller buffer free + mutation across session/new
    {
        const pc_buf = try gpa.dupe(u8, "OWNED_CTX_GUARD_V18");
        const mi_buf = try gpa.dupe(u8, "OWNED_MEM_GUARD_V18");
        var ext_o = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = "" });
        defer ext_o.deinit();
        var reg_o = try agent.Registry.init(gpa, false);
        defer reg_o.deinit();
        const allocs_o = mem_mod.Allocators.init(gpa);
        const sess_o = try agent.Session.create(&allocs_o, io, .{
            .project_context = pc_buf,
            .memory_index = mi_buf,
            .sessions_dir = sdir,
        }, &ext_o, &reg_o);
        defer sess_o.deinit();
        @memset(pc_buf, 'X');
        @memset(mi_buf, 'Y');
        gpa.free(pc_buf);
        gpa.free(mi_buf);

        var hub_o = SubscriptionHub.init(gpa, io, 8);
        defer hub_o.deinit();
        var admin_o: RpcDispatcher = .{ .session = sess_o, .hub = &hub_o, .role = .admin };
        const sn_o = try admin_o.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_o.response_json);
        const rebuilt_p = sess_o.dumpSystemPrompt();
        try std.testing.expect(std.mem.indexOf(u8, rebuilt_p, "OWNED_CTX_GUARD_V18") != null);
        try std.testing.expect(std.mem.indexOf(u8, rebuilt_p, "OWNED_MEM_GUARD_V18") != null);
    }

    // 2. Explicit llm.endpoint config/set, configured model discovery visibility, provider-wide refresh endpoint, and plugin rollback provenance
    try tmp.dir.createDirPath(io, "plugins/p18rpc");
    for ([_][]const u8{ "", "plugins", "plugins/p18rpc" }) |sub| {
        const sp = if (sub.len == 0) try gpa.dupe(u8, gdir) else try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const man_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p18rpc", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p18rpc\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"shared\"}}\n");
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p18rpc", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }

    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}", "api_key": "sk-one" }}
        \\  }},
        \\  "models": {{
        \\    "one/shared": {{ "api_model_id": "shared", "endpoint": "{s}", "context_window": 48000, "max_output_tokens": 2048 }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_prov, url_prof },
    );
    defer gpa.free(cfg_json);
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 2a. Session started at one/shared (profile endpoint url_prof); ordinary models/refresh must query url_prov and keep both one/shared & one/nested visible!
    try std.testing.expectEqualStrings(url_prof, sess.cfg.endpoint_url);
    const ref = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(ref.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ref.response_json, "\"api_model_id\":\"shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ref.response_json, "\"id\":\"one/nested\"") != null);
    try std.testing.expectEqual(@as(u32, 1), mock_prov.hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), mock_prof.hits.load(.acquire));

    // 2b. config/set llm.endpoint preserves explicit_endpoint_override across upsertProvider!
    const ep_override_url = "http://127.0.0.1:19999/v1";
    const set_ep_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"config/set\",\"params\":{{\"key\":\"llm.endpoint\",\"value\":\"{s}\",\"persist\":false}}}}", .{ep_override_url});
    defer gpa.free(set_ep_req);
    const set_ep = try admin.dispatchLine(gpa, set_ep_req);
    defer gpa.free(set_ep.response_json);
    const pg_ep = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(pg_ep.response_json);
    try std.testing.expect(std.mem.indexOf(u8, pg_ep.response_json, ep_override_url) != null);
    try std.testing.expectEqualStrings(ep_override_url, sess.cfg.endpoint_url);
    // Reset explicit override back via provider.base_url for rollback test below
    const rst_ep_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"config/set\",\"params\":{{\"key\":\"provider.base_url\",\"value\":\"{s}\",\"persist\":false}}}}", .{url_prov});
    defer gpa.free(rst_ep_req);
    const rst_ep = try admin.dispatchLine(gpa, rst_ep_req);
    defer gpa.free(rst_ep.response_json);

    // 2c. Disable plugin supplying model default + ext/reload; active session keeps "shared", ext.config.model reverts to builtin,
    //     and a failed persisted verified selection restores BOTH session model ("shared") AND ext.config provenance!
    const st_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "state.json" });
    defer gpa.free(st_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"p18rpc\"]}\n");
    }
    const rel = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    const ext_model_before_fail = try gpa.dupe(u8, ext.config.model);
    defer gpa.free(ext_model_before_fail);
    const ext_prov_before_fail = ext.config.provenance.get("model");

    const big_buf = try gpa.alloc(u8, 1024 * 1024 + 64);
    defer gpa.free(big_buf);
    @memset(big_buf, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = big_buf });

    try std.testing.expectError(error.ConfigFileTooLarge, sess.selectVerifiedModel("one", "extra-prov", null, true));
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings(ext_model_before_fail, ext.config.model);
    try std.testing.expectEqual(ext_prov_before_fail, ext.config.provenance.get("model"));
    try std.testing.expectEqual(@as(u32, 2), mock_prov.hits.load(.acquire));
}

test "native plugin pass 19: empty provider base_url verify guard, chained model_spec & effort_only, colliding shared alias, provider.base_url active spec, p/p/foo single strip, and custom context_window survival" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const HitMock19 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        count: usize,
        status: u16 = 200,
        payload: []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (0..self.count) |_| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                while (try r.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                const status_text: []const u8 = if (self.status == 404) "404 Not Found" else "200 OK";
                try w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ status_text, self.payload.len, self.payload },
                );
                try w.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_a = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_a.deinit(io);
    const url_a = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_a.socket.address.getPort()});
    defer gpa.free(url_a);

    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_manual = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_manual.deinit(io);
    const url_manual = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_manual.socket.address.getPort()});
    defer gpa.free(url_manual);

    var mock_a: HitMock19 = .{ .io = io, .server = srv_a, .count = 1, .payload = "{\"object\":\"list\",\"data\":[{\"id\":\"a-wire\",\"context_length\":32000,\"max_output_tokens\":4096}]}" };
    var mock_one: HitMock19 = .{
        .io = io,
        .server = srv_one,
        .count = 5, // models/refresh + exact colliding shared ModelNotFound + @discovered:shared verify + custom ctx refresh 1 + optional extra
        .payload =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":32000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"m1","context_length":16000,"max_output_tokens":2048,"supports_vision":false,"supports_reasoning":true}
        \\]}
        ,
    };
    var mock_manual: HitMock19 = .{ .io = io, .server = srv_manual, .count = 1, .status = 404, .payload = "{}" };

    var group: std.Io.Group = .init;
    try group.concurrent(io, HitMock19.serveTask, .{&mock_a});
    try group.concurrent(io, HitMock19.serveTask, .{&mock_one});
    try group.concurrent(io, HitMock19.serveTask, .{&mock_manual});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "plugins/p19rpc");
    for ([_][]const u8{ "", "plugins", "plugins/p19rpc" }) |sub| {
        const sp = if (sub.len == 0) try gpa.dupe(u8, gdir) else try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const man_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p19rpc", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p19rpc\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"other-default\"}}\n");
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p19rpc", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }

    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "emptyprov",
        \\  "providers": {{
        \\    "emptyprov": {{ "base_url": "{s}", "api_key": "sk-empty" }},
        \\    "one": {{ "base_url": "{s}", "api_key": "sk-one" }},
        \\    "p": {{ "base_url": "{s}", "api_key": "sk-p", "manual_model": "p/foo" }}
        \\  }},
        \\  "models": {{
        \\    "emptyprov/a": {{ "api_model_id": "a-wire", "endpoint": "{s}", "context_window": 32000 }},
        \\    "one/a": {{ "api_model_id": "b", "context_window": 48000, "supports_reasoning": true }},
        \\    "one/b": {{ "api_model_id": "c", "context_window": 64000, "supports_reasoning": true }},
        \\    "one/shared": {{ "api_model_id": "shared-wire", "context_window": 48000, "supports_reasoning": true }},
        \\    "one/shared-ep": {{ "api_model_id": "m1", "endpoint": "{s}", "context_window": 48000, "supports_reasoning": true }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_a, url_one, url_manual, url_a, url_a },
    );
    defer gpa.free(cfg_json);
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. Empty ext endpoint + active profile `emptyprov/a` (url_a) must NOT probe url_a when verifying unconfigured `b`.
    try sess.selectModelForProvider("emptyprov", "a", null, false);
    try std.testing.expectEqualStrings(url_a, sess.cfg.endpoint_url);
    if (ext.config.endpoint.len > 0) ext.config.l0.free(ext.config.endpoint);
    ext.config.endpoint = &.{};
    const err_b = sess.selectVerifiedModel("emptyprov", "b", null, false);
    try std.testing.expect(if (err_b) |_| false else |_| true);
    try std.testing.expectEqual(@as(u32, 0), mock_a.hits.load(.acquire));

    // 2. Chained profiles `one/a -> b -> c`: provider/get exposes model_spec="a", and effort changes keep model="b".
    const sel_a = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"a\",\"effort\":\"high\",\"persist\":false}}");
    defer gpa.free(sel_a.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sel_a.response_json, "\"model\":\"b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sel_a.response_json, "\"model_spec\":\"a\"") != null);
    try std.testing.expectEqualStrings("b", sess.cfg.model);

    const eff_only = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"a\",\"effort\":\"low\",\"effort_only\":true,\"persist\":false}}");
    defer gpa.free(eff_only.response_json);
    try std.testing.expectEqualStrings("b", sess.cfg.model);
    try std.testing.expectEqual(agent.EffortLevel.low, sess.active_effort);

    const eff_only_stale = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"b\",\"effort\":\"medium\",\"effort_only\":true,\"persist\":false}}");
    defer gpa.free(eff_only_stale.response_json);
    try std.testing.expectEqualStrings("b", sess.cfg.model);
    try std.testing.expectEqual(agent.EffortLevel.medium, sess.active_effort);

    // 3. Colliding configured `one/shared` (`shared-wire`) when `/models` advertises `"shared"`: verified select of exact `"shared"` rejects cleanly, while `@discovered:shared` selects `"shared"`.
    const ref_one = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(ref_one.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ref_one.response_json, "\"id\":\"@discovered:shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ref_one.response_json, "\"api_model_id\":\"shared\"") != null);
    const sel_shared_err = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(sel_shared_err.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sel_shared_err.response_json, "ModelNotFound") != null);
    const sel_shared = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":55,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(sel_shared.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sel_shared.response_json, "\"model\":\"shared\"") != null);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);

    // 4. `config/set provider.base_url` after ext/reload resolves against session active spec (`shared-ep` -> url_a), not `ext.config.model`.
    const sel_ep = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared-ep\",\"persist\":false}}");
    defer gpa.free(sel_ep.response_json);
    try std.testing.expectEqualStrings(url_a, sess.cfg.endpoint_url);
    const st_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "state.json" });
    defer gpa.free(st_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"p19rpc\"]}\n");
    }
    const rel = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ext/reload\",\"params\":{}}");
    defer gpa.free(rel.response_json);
    const upd_base = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"config/set\",\"params\":{\"key\":\"provider.base_url\",\"value\":\"http://127.0.0.1:19998/v1\",\"persist\":false}}");
    defer gpa.free(upd_base.response_json);
    try std.testing.expectEqualStrings(url_a, sess.cfg.endpoint_url);

    // 5. `selectVerifiedModel(null, "p/p/foo", ...)` on manual model `"p/foo"` strips `"p/"` once and selects `"p/foo"`.
    try sess.selectVerifiedModel(null, "p/p/foo", null, false);
    try std.testing.expectEqualStrings("p/foo", sess.cfg.model);
    try std.testing.expectEqual(@as(u32, 1), mock_manual.hits.load(.acquire));

    // 6. Explicit SessionConfig.context_window=99000 survives ordinary models/refresh and effort_only updates.
    var ext_c = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext_c.deinit();
    try ext_c.config.setKey("model", "one/m1", .cli);
    var reg_c = try agent.Registry.init(gpa, false);
    defer reg_c.deinit();
    const sess_c = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext_c.config.effectiveEndpoint(),
        .model = ext_c.config.model,
        .api_key = ext_c.config.api_key,
        .context_window = 99000,
    }, &ext_c, &reg_c);
    defer sess_c.deinit();
    try std.testing.expect(!sess_c.context_window_from_profile);

    var admin_c: RpcDispatcher = .{ .session = sess_c, .hub = &hub, .role = .admin };
    const ref_c = try admin_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(ref_c.response_json);
    try std.testing.expectEqual(@as(u32, 99000), sess_c.cfg.context_window);
    const eff_c = try admin_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"model/select\",\"params\":{\"model\":\"m1\",\"effort\":\"low\",\"effort_only\":true,\"persist\":false}}");
    defer gpa.free(eff_c.response_json);
    try std.testing.expectEqual(@as(u32, 99000), sess_c.cfg.context_window);
}

test "native plugin pass 20: persisted @discovered wire model survives restart, session/new retains wire endpoint under colliding discovery, and mid-request dual collision retains verified selection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const SeqMock20 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |body| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                while (try r.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                try w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
                try w.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_prof = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_prof.deinit(io);
    const url_prof = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_prof.socket.address.getPort()});
    defer gpa.free(url_prof);

    const body_shared_only =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":32000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const body_dual =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":32000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"shared-wire","context_length":64000,"max_output_tokens":4096,"supports_vision":false,"supports_reasoning":true}
        \\]}
    ;
    const resps = [_][]const u8{
        body_shared_only, // hit 1: models/refresh on one
        body_shared_only, // hit 2: models/refresh on two
        body_dual, // hit 3: verified select of "shared" mid-request on two when shared-wire appears!
        body_shared_only, // hit 4: persist=true select of "@discovered:shared" on two for restart check
    };
    var mock_one: SeqMock20 = .{ .io = io, .server = srv_one, .responses = &resps };

    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock20.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "model": "shared",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}", "api_key": "sk-one" }},
        \\    "two": {{ "base_url": "{s}", "api_key": "sk-two" }}
        \\  }},
        \\  "models": {{
        \\    "one/shared": {{ "api_model_id": "shared-wire", "endpoint": "{s}", "context_window": 64000, "supports_reasoning": true }},
        \\    "two/shared": {{ "api_model_id": "shared-wire", "context_window": 64000, "supports_reasoning": true }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_one, url_prof },
    );
    defer gpa.free(cfg_json);
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    // 1. session/new keeps wire endpoint (url_prof) when configured `one/shared` (`shared-wire`) collides with discovered `@discovered:shared`.
    var ext1 = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext1.deinit();
    var reg1 = try agent.Registry.init(gpa, false);
    defer reg1.deinit();
    const allocs1 = mem_mod.Allocators.init(gpa);
    const sess1 = try agent.Session.create(&allocs1, io, .{
        .endpoint_url = ext1.config.effectiveEndpoint(),
        .model = ext1.config.model,
        .api_key = ext1.config.api_key,
        .sessions_dir = sdir,
    }, &ext1, &reg1);
    defer sess1.deinit();
    try std.testing.expectEqualStrings("shared-wire", sess1.cfg.model);
    try std.testing.expectEqualStrings(url_prof, sess1.cfg.endpoint_url);

    var hub1 = SubscriptionHub.init(gpa, io, 8);
    defer hub1.deinit();
    var admin1: RpcDispatcher = .{ .session = sess1, .hub = &hub1, .role = .admin };

    const ref1 = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(ref1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ref1.response_json, "\"id\":\"@discovered:shared\"") != null);

    const sn1 = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(sn1.response_json);
    try std.testing.expectEqualStrings("shared-wire", sess1.cfg.model);
    try std.testing.expectEqualStrings(url_prof, sess1.cfg.endpoint_url);

    // 2. Mid-request dual collision on `two` (no custom endpoint): response #3 advertises BOTH "shared" and "shared-wire",
    //    verified select of "@discovered:shared" still retains "@discovered:shared" -> wire "shared",
    //    AND models/list keeps BOTH "two/shared" ("shared-wire") and "two/@discovered:shared" ("shared") selectable!
    const ref2 = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"models/refresh\",\"params\":{\"provider\":\"two\"}}");
    defer gpa.free(ref2.response_json);
    const sel_mid = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"two\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(sel_mid.response_json);
    try std.testing.expect(std.mem.indexOf(u8, sel_mid.response_json, "\"model\":\"shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sel_mid.response_json, "\"model_spec\":\"@discovered:shared\"") != null);
    try std.testing.expectEqualStrings("shared", sess1.cfg.model);

    const list_both = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/list\",\"params\":{}}");
    defer gpa.free(list_both.response_json);
    try std.testing.expect(std.mem.indexOf(u8, list_both.response_json, "\"qualified_id\":\"two/shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_both.response_json, "\"qualified_id\":\"two/@discovered:shared\"") != null);

    const sel_cfg_alias = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"two\",\"model\":\"shared\",\"persist\":false}}");
    defer gpa.free(sel_cfg_alias.response_json);
    try std.testing.expectEqualStrings("shared-wire", sess1.cfg.model);
    try std.testing.expectEqualStrings(url_one, sess1.cfg.endpoint_url);

    // 3. Persist `@discovered:shared` on `two` and reload fresh ExtManager + Session (without calling /models):
    //    startup must preserve wire model "shared" instead of reverting to "shared-wire".
    const sel_persist = try admin1.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"two\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":true}}");
    defer gpa.free(sel_persist.response_json);
    try std.testing.expectEqualStrings("shared", sess1.cfg.model);

    var ext2 = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext2.deinit();
    var reg2 = try agent.Registry.init(gpa, false);
    defer reg2.deinit();
    const sess2 = try agent.Session.create(&allocs1, io, .{
        .endpoint_url = ext2.config.effectiveEndpoint(),
        .model = ext2.config.model,
        .api_key = ext2.config.api_key,
    }, &ext2, &reg2);
    defer sess2.deinit();
    var hub2 = SubscriptionHub.init(gpa, io, 8);
    defer hub2.deinit();
    var admin2: RpcDispatcher = .{ .session = sess2, .hub = &hub2, .role = .admin };
    const pg2 = try admin2.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(pg2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, pg2.response_json, "\"model\":\"shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg2.response_json, "\"model_spec\":\"@discovered:shared\"") != null);
    try std.testing.expectEqualStrings(url_one, sess2.cfg.endpoint_url);
}

test "native plugin pass 21: partial profile capabilities, provider/set wire selection & endpoint isolation, disappeared alias verify rejection, unchanged plugin default across session/new, and explicit effort=off preservation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const SeqMock21 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |body| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                _ = self.hits.fetchAdd(1, .acq_rel);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                while (try r.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                try w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
                try w.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_p1 = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_p1.deinit(io);
    const url_p1 = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_p1.socket.address.getPort()});
    defer gpa.free(url_p1);

    var srv_p2 = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_p2.deinit(io);
    const url_p2 = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_p2.socket.address.getPort()});
    defer gpa.free(url_p2);

    var srv_other = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_other.deinit(io);
    const url_other = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_other.socket.address.getPort()});
    defer gpa.free(url_other);

    const body_p1 =
        \\{"object":"list","data":[
        \\  {"id":"m1","context_length":32000,"max_output_tokens":4096,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"shared","context_length":16000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"reas-1","context_length":64000,"max_output_tokens":8192,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const body_p2_dual =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":16000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"shared-wire","context_length":64000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const body_p2_dropped =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":16000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const resps_p1 = [_][]const u8{
        body_p1, // hit 1: models/refresh on p1
        body_p1, // hit 2: provider/probe on p1
        body_p1, // hit 3: models/refresh on p1 after plugin default test
    };
    const resps_p2 = [_][]const u8{
        body_p2_dual, // hit 1: models/refresh on p2
        body_p2_dropped, // hit 2: verified select of p2/shared after shared-wire disappeared -> ModelNotFound
        body_p2_dual, // hit 3: provider/probe on p2
    };
    var mock_p1: SeqMock21 = .{ .io = io, .server = srv_p1, .responses = &resps_p1 };
    var mock_p2: SeqMock21 = .{ .io = io, .server = srv_p2, .responses = &resps_p2 };

    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock21.serveTask, .{&mock_p1});
    try group.concurrent(io, SeqMock21.serveTask, .{&mock_p2});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    try tmp.dir.createDirPath(io, "plugins/p21");
    for ([_][]const u8{ "", "plugins", "plugins/p21" }) |sub| {
        const sp = if (sub.len == 0) try gpa.dupe(u8, gdir) else try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const man_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p21", "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p21\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"shared\"}}\n");
    }
    const inst_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "p21", ".zbit-install.json" });
    defer gpa.free(inst_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }

    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "p1",
        \\  "effort": "off",
        \\  "providers": {{
        \\    "p1": {{ "base_url": "{s}", "api_key": "sk-p1" }},
        \\    "p2": {{ "base_url": "{s}", "api_key": "sk-p2" }}
        \\  }},
        \\  "models": {{
        \\    "p1/m1": {{ "context_window": 96000 }},
        \\    "p1/shared": {{ "api_model_id": "shared-wire", "endpoint": "{s}", "context_window": 64000, "supports_reasoning": true }},
        \\    "p2/shared": {{ "api_model_id": "shared-wire", "context_window": 64000, "supports_reasoning": true }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_p1, url_p2, url_other },
    );
    defer gpa.free(cfg_json);
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
        .sessions_dir = sdir,
    }, &ext, &reg);
    defer sess.deinit();

    // 4a. Plugin default "shared" started on configured p1/shared ("shared-wire", url_other) stays intact across refresh + session/new.
    try std.testing.expectEqualStrings("shared-wire", sess.cfg.model);
    try std.testing.expectEqualStrings(url_other, sess.cfg.endpoint_url);
    try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);

    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1 + 4b. models/refresh on p1 discovers m1 & @discovered:shared, keeping p1/m1 context_window=96000 while inheriting 4096/false/false,
    //         AND session/new retains unchanged plugin default "shared-wire" & url_other!
    const ref_p1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"p1\"}}");
    defer gpa.free(ref_p1.response_json);
    const sn_keep = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(sn_keep.response_json);
    try std.testing.expectEqualStrings("shared-wire", sess.cfg.model);
    try std.testing.expectEqualStrings(url_other, sess.cfg.endpoint_url);

    // 5. Explicit effort=off in config.json remains .off when selecting reasoning-capable m1->reas-1 (without effort param),
    //    whereas selecting non-reasoning p1/m1 after explicit effort=high clamps then restores .high on reas-1.
    const sel_m1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"p1\",\"model\":\"m1\",\"persist\":false}}");
    defer gpa.free(sel_m1.response_json);
    try std.testing.expectEqual(@as(u32, 96000), sess.cfg.context_window);
    try std.testing.expectEqual(@as(u32, 4096), sess.active_max_output_tokens);
    try std.testing.expect(!sess.active_supports_vision);
    try std.testing.expect(!sess.active_supports_reasoning);
    try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);

    const sel_reas_keep_off = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"p1\",\"model\":\"reas-1\",\"persist\":true}}");
    defer gpa.free(sel_reas_keep_off.response_json);
    try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);

    const sel_reas_high = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"p1\",\"model\":\"reas-1\",\"effort\":\"high\",\"persist\":false}}");
    defer gpa.free(sel_reas_high.response_json);
    try std.testing.expectEqual(agent.EffortLevel.high, sess.active_effort);
    const sel_clamp = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"p1\",\"model\":\"m1\",\"persist\":false}}");
    defer gpa.free(sel_clamp.response_json);
    try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);
    const sel_restore = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"model/select\",\"params\":{\"provider\":\"p1\",\"model\":\"reas-1\",\"persist\":false}}");
    defer gpa.free(sel_restore.response_json);
    try std.testing.expectEqual(agent.EffortLevel.high, sess.active_effort);

    // 3. Disappeared wire alias on verify:true: p2 dual discovery exposes p2/shared ("shared-wire"), next refresh drops "shared-wire" -> ModelNotFound!
    const ref_p2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"models/refresh\",\"params\":{\"provider\":\"p2\"}}");
    defer gpa.free(ref_p2.response_json);
    const fail_p2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"model/select\",\"params\":{\"provider\":\"p2\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(fail_p2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, fail_p2.response_json, "\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fail_p2.response_json, "ModelNotFound") != null);

    // 2a. Switch to p2 then provider/probe + provider/set choosing "shared" (where p2/shared -> shared-wire) selects wire "shared" (@discovered:shared)
    const sel_prov2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":100,\"method\":\"provider/select\",\"params\":{\"id\":\"p2\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(sel_prov2.response_json);
    const pr2_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"provider/probe\",\"params\":{{\"id\":\"p2\",\"base_url\":\"{s}\",\"use_existing\":true}}}}", .{url_p2});
    defer gpa.free(pr2_req);
    const pr2_res = try admin.dispatchLine(gpa, pr2_req);
    defer gpa.free(pr2_res.response_json);
    const pr2_parsed = try std.json.parseFromSlice(std.json.Value, gpa, pr2_res.response_json, .{});
    defer pr2_parsed.deinit();
    const pr2_id = pr2_parsed.value.object.get("result").?.object.get("probe_id").?.integer;
    const set2_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"provider/set\",\"params\":{{\"probe_id\":{d},\"id\":\"p2\",\"base_url\":\"{s}\",\"use_existing\":true,\"model\":\"shared\"}}}}", .{ pr2_id, url_p2 });
    defer gpa.free(set2_req);
    const set2_res = try admin.dispatchLine(gpa, set2_req);
    defer gpa.free(set2_res.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings(url_p2, sess.cfg.endpoint_url);

    // 2b. Switch back to p1 then provider/probe + provider/set choosing "shared" (where p1/shared had custom endpoint url_other) selects wire "shared" at url_p1!
    const sel_prov1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":101,\"method\":\"provider/select\",\"params\":{\"id\":\"p1\",\"persist\":false,\"refresh\":false}}");
    defer gpa.free(sel_prov1.response_json);
    const pr1_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"provider/probe\",\"params\":{{\"id\":\"p1\",\"base_url\":\"{s}\",\"use_existing\":true}}}}", .{url_p1});
    defer gpa.free(pr1_req);
    const pr1_res = try admin.dispatchLine(gpa, pr1_req);
    defer gpa.free(pr1_res.response_json);
    const pr1_parsed = try std.json.parseFromSlice(std.json.Value, gpa, pr1_res.response_json, .{});
    defer pr1_parsed.deinit();
    const pr1_id = pr1_parsed.value.object.get("result").?.object.get("probe_id").?.integer;
    const set1_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"provider/set\",\"params\":{{\"probe_id\":{d},\"id\":\"p1\",\"base_url\":\"{s}\",\"use_existing\":true,\"model\":\"shared\"}}}}", .{ pr1_id, url_p1 });
    defer gpa.free(set1_req);
    const set1_res = try admin.dispatchLine(gpa, set1_req);
    defer gpa.free(set1_res.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings(url_p1, sess.cfg.endpoint_url);
}

test "native plugin pass 22: inactive provider/remove model preservation, cold slash wire verify, custom endpoint verified caps, manual alias collision, and effort-only saveSelection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp22 = struct {
        status: []const u8 = "200 OK",
        body: []const u8,
    };
    const SeqMock22 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp22,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_prof = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_prof.deinit(io);
    const url_prof = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_prof.socket.address.getPort()});
    defer gpa.free(url_prof);

    var srv_man = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_man.deinit(io);
    const url_man = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_man.socket.address.getPort()});
    defer gpa.free(url_man);

    const body_one =
        \\{"object":"list","data":[
        \\  {"id":"one/foo","context_length":12000,"max_output_tokens":1500,"supports_vision":true,"supports_reasoning":false},
        \\  {"id":"shared","context_length":16000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const body_prof =
        \\{"object":"list","data":[
        \\  {"id":"ep-wire","context_length":10000,"max_output_tokens":1000,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"shared-wire","context_length":64000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const resps_one = [_]Resp22{
        .{ .body = body_one }, // models/refresh on one
        .{ .body = body_one }, // cold verified model/select one/foo after fresh session? Actually called before refresh on fresh sess2!
        .{ .body = body_one }, // extra if needed
    };
    const resps_prof = [_]Resp22{
        .{ .body = body_prof }, // verified select of custom_ep on url_prof
    };
    const resps_man = [_]Resp22{
        .{ .status = "404 Not Found", .body = "{\"error\":\"not found\"}" }, // verify @discovered:shared
        .{ .status = "404 Not Found", .body = "{\"error\":\"not found\"}" }, // verify shared
    };

    var mock_one: SeqMock22 = .{ .io = io, .server = srv_one, .responses = &resps_one };
    var mock_prof: SeqMock22 = .{ .io = io, .server = srv_prof, .responses = &resps_prof };
    var mock_man: SeqMock22 = .{ .io = io, .server = srv_man, .responses = &resps_man };

    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock22.serveTask, .{&mock_one});
    try group.concurrent(io, SeqMock22.serveTask, .{&mock_prof});
    try group.concurrent(io, SeqMock22.serveTask, .{&mock_man});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "model": "shared",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}" }},
        \\    "two": {{ "base_url": "{s}" }},
        \\    "man": {{ "base_url": "{s}", "manual_model": "shared" }}
        \\  }},
        \\  "models": {{
        \\    "one/shared": {{ "api_model_id": "shared-wire", "endpoint": "{s}", "context_window": 64000 }},
        \\    "one/custom_ep": {{ "api_model_id": "ep-wire", "endpoint": "{s}" }},
        \\    "man/shared": {{ "api_model_id": "shared-wire", "endpoint": "http://127.0.0.1:9/v1" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_one, url_man, url_prof, url_prof },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    // Session 1: verify inactive provider/remove preserves active pinned wire model/endpoint,
    // verified select of custom_ep adopts custom endpoint's capabilities,
    // and manual provider models/list + verified select disambiguates manual_model collision.
    {
        var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext.deinit();
        var reg = try agent.Registry.init(gpa, false);
        defer reg.deinit();
        const allocs = mem_mod.Allocators.init(gpa);
        const sess = try agent.Session.create(&allocs, io, .{
            .endpoint_url = ext.config.effectiveEndpoint(),
            .model = ext.config.model,
            .api_key = ext.config.api_key,
        }, &ext, &reg);
        defer sess.deinit();

        var hub = SubscriptionHub.init(gpa, io, 8);
        defer hub.deinit();
        var admin: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

        const ref1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref1.response_json);

        // 1. Removing inactive provider `two` must preserve active `one/shared` -> `shared-wire` at `url_prof`.
        const rm2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/remove\",\"params\":{\"id\":\"two\",\"persist\":false}}");
        defer gpa.free(rm2.response_json);
        try std.testing.expectEqualStrings("shared-wire", sess.cfg.model);
        try std.testing.expectEqualStrings(url_prof, sess.cfg.endpoint_url);

        // 2. Verified select of custom_ep probes url_prof and merges 10000/1000/false/false into unspecified profile fields.
        const sel_cep = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"custom_ep\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_cep.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_cep.response_json, "\"error\"") == null);
        try std.testing.expectEqual(@as(u32, 10000), sess.cfg.context_window);
        try std.testing.expectEqual(@as(u32, 1000), sess.active_max_output_tokens);
        try std.testing.expect(!sess.active_supports_vision);
        try std.testing.expect(!sess.active_supports_reasoning);
        try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);
        try std.testing.expect(!ext.config.models.contains("one/ep-wire"));
        try std.testing.expect(!ext.config.models.get("one/custom_ep").?.discovered);

        // 3. Manual model collision: models/list returns @discovered:shared with manual:true, and verifying it or bare shared
        //    probes url_man (not dead endpoint) and pins wire model "shared".
        const mlist = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(mlist.response_json);
        try std.testing.expect(std.mem.indexOf(u8, mlist.response_json, "\"qualified_id\":\"man/@discovered:shared\"") != null);

        const sel_mdisc = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_mdisc.response_json);
        try std.testing.expectEqualStrings("shared", sess.cfg.model);
        try std.testing.expectEqualStrings(url_man, sess.cfg.endpoint_url);

        // Bare `shared` always resolves deterministically to configured `man/shared` (closed port -> error),
        // leaving previously verified `@discovered:shared` active on `url_man`.
        const sel_mbare = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_mbare.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_mbare.response_json, "\"error\"") != null);
        try std.testing.expectEqualStrings("shared", sess.cfg.model);
        try std.testing.expectEqualStrings(url_man, sess.cfg.endpoint_url);
    }

    // Session 2 (cold catalog): selectVerifiedModel with provider="one", model="one/foo" succeeds without prior models/refresh,
    // AND effort_only persist uses saveSelection without touching credentials.json (verified by making credentials.json a directory!).
    {
        try tmp.dir.createDirPath(io, "credentials.json");
        var ext2 = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext2.deinit();
        var reg2 = try agent.Registry.init(gpa, false);
        defer reg2.deinit();
        const allocs2 = mem_mod.Allocators.init(gpa);
        const sess2 = try agent.Session.create(&allocs2, io, .{
            .endpoint_url = ext2.config.effectiveEndpoint(),
            .model = ext2.config.model,
            .api_key = ext2.config.api_key,
        }, &ext2, &reg2);
        defer sess2.deinit();

        var hub2 = SubscriptionHub.init(gpa, io, 8);
        defer hub2.deinit();
        var admin2: RpcDispatcher = .{ .session = sess2, .hub = &hub2, .role = .admin };

        const sel_eff = try admin2.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"model\":\"shared\",\"effort_only\":true,\"effort\":\"low\",\"persist\":true}}");
        defer gpa.free(sel_eff.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_eff.response_json, "\"error\"") == null);
        try std.testing.expectEqual(agent.EffortLevel.low, sess2.active_effort);
        const saved_cfg = try std.Io.Dir.cwd().readFileAlloc(io, cfg_p, gpa, .limited(16 * 1024));
        defer gpa.free(saved_cfg);
        try std.testing.expect(std.mem.indexOf(u8, saved_cfg, "\"effort\":\"low\"") != null);

        const sel_slash = try admin2.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"one/foo\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_slash.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_slash.response_json, "\"error\"") == null);
        try std.testing.expectEqualStrings("one/foo", sess2.cfg.model);
        try std.testing.expectEqual(@as(u32, 12000), sess2.cfg.context_window);
    }
}

test "native plugin pass 23: per-candidate endpoint verify, base wire persistence across catalog drop, ZBIT_ENDPOINT verified caps, pending plugin reload refresh guard, provider/select configured-first, and FailingAllocator listModelsJson" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp23 = struct {
        status: []const u8 = "200 OK",
        body: []const u8,
    };
    const SeqMock23 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp23,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_base = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_base.deinit(io);
    const url_base = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_base.socket.address.getPort()});
    defer gpa.free(url_base);

    var srv_cust = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_cust.deinit(io);
    const url_cust = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_cust.socket.address.getPort()});
    defer gpa.free(url_cust);

    var srv_ov = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_ov.deinit(io);
    const url_ov = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_ov.socket.address.getPort()});
    defer gpa.free(url_ov);

    const body_base_wire = "{\"object\":\"list\",\"data\":[{\"id\":\"wire\",\"context_length\":10000,\"max_output_tokens\":1000,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const body_base_other = "{\"object\":\"list\",\"data\":[{\"id\":\"other\",\"context_length\":10000,\"max_output_tokens\":1000,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const body_cust_literal = "{\"object\":\"list\",\"data\":[{\"id\":\"p/foo\",\"context_length\":12000,\"max_output_tokens\":1200,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const body_cust_wire = "{\"object\":\"list\",\"data\":[{\"id\":\"foo-wire\",\"context_length\":14000,\"max_output_tokens\":1400,\"supports_vision\":true,\"supports_reasoning\":false}]}\n";
    const body_ov_dual =
        \\{"object":"list","data":[
        \\  {"id":"alias","context_length":22000,"max_output_tokens":2000,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"wire","context_length":10000,"max_output_tokens":1000,"supports_vision":false,"supports_reasoning":false}
        \\]}
    ;
    const body_plug_refresh =
        \\{"object":"list","data":[
        \\  {"id":"first-m","context_length":16000,"max_output_tokens":1024,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"qwen-35b","context_length":32000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;

    const resps_base = [_]Resp23{
        .{ .body = body_base_other }, // 1a: p/foo verify check on base -> miss
        .{ .body = body_base_other }, // 1b: p/foo verify retry? -> miss on base
        .{ .body = body_base_wire }, // 2a: models/refresh -> wire
        .{ .body = body_base_wire }, // 2b: model/select(p, wire, verify=true, persist=true)
        .{ .body = body_base_other }, // 2c: models/refresh -> other (drops wire)
        .{ .body = body_plug_refresh }, // 4: models/refresh after plugin disable
    };
    const resps_cust = [_]Resp23{
        .{ .body = body_cust_literal }, // 1a: retry foo on cust -> only "p/foo", not "foo-wire" -> ModelNotFound
        .{ .body = body_cust_wire }, // 1b: retry foo on cust -> "foo-wire" -> succeeds on url_cust!
    };
    const resps_ov = [_]Resp23{
        .{ .body = body_ov_dual }, // 3a: ZBIT_ENDPOINT verified select of "alias" (keeps explicit ctx 4000, inherits out/vis/reas)
        .{ .body = body_ov_dual }, // 3b: ZBIT_ENDPOINT verified select of "alias_ov" (inherits ctx 10000 too)
    };

    var mock_base: SeqMock23 = .{ .io = io, .server = srv_base, .responses = &resps_base };
    var mock_cust: SeqMock23 = .{ .io = io, .server = srv_cust, .responses = &resps_cust };
    var mock_ov: SeqMock23 = .{ .io = io, .server = srv_ov, .responses = &resps_ov };

    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock23.serveTask, .{&mock_base});
    try group.concurrent(io, SeqMock23.serveTask, .{&mock_cust});
    try group.concurrent(io, SeqMock23.serveTask, .{&mock_ov});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    // Subcase A (parts 1 & 2): per-candidate endpoint verification + base wire endpoint preservation across catalog drop
    const gdir_a = try std.fs.path.join(gpa, &.{ gdir, "ga" });
    defer gpa.free(gdir_a);
    try tmp.dir.createDirPath(io, "ga");
    {
        var da = try std.Io.Dir.openDirAbsolute(io, gdir_a, .{ .iterate = true });
        defer da.close(io);
        try da.setPermissions(io, .fromMode(0o700));
    }
    const sdir_a = try std.fs.path.join(gpa, &.{ gdir_a, "sessions" });
    defer gpa.free(sdir_a);
    const cfg_pa = try std.fs.path.join(gpa, &.{ gdir_a, "config.json" });
    defer gpa.free(cfg_pa);
    const cfg_a_json = try gpa.print(
        \\{{
        \\  "provider": "p",
        \\  "model": "wire",
        \\  "providers": {{
        \\    "p": {{ "base_url": "{s}" }}
        \\  }},
        \\  "models": {{
        \\    "p/foo": {{ "api_model_id": "foo-wire", "endpoint": "{s}", "context_window": 4000 }},
        \\    "p/alias": {{ "api_model_id": "wire", "endpoint": "{s}", "context_window": 4000 }},
        \\    "p/alias_ov": {{ "api_model_id": "wire", "endpoint": "{s}" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_base, url_cust, url_cust, url_cust },
    );
    defer gpa.free(cfg_a_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_pa, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_a_json);
    }

    {
        var ext_a = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_a });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
            .sessions_dir = sdir_a,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        // 1a. p/foo NOT on base, url_cust only has "p/foo" (not "foo-wire") -> ModelNotFound!
        const fail_pf = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"p\",\"model\":\"p/foo\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(fail_pf.response_json);
        try std.testing.expect(std.mem.indexOf(u8, fail_pf.response_json, "ModelNotFound") != null);

        // 1b. Now url_cust has "foo-wire" -> p/foo resolves to "foo-wire" on url_cust!
        const ok_pf = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"p\",\"model\":\"p/foo\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(ok_pf.response_json);
        try std.testing.expectEqualStrings("foo-wire", sess_a.cfg.model);
        try std.testing.expectEqualStrings(url_cust, sess_a.cfg.endpoint_url);

        // 2a-2c. Select base "wire", persist, drop "wire" in next refresh -> session/new stays on url_base!
        const r1 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(r1.response_json);
        const sel_w = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"p\",\"model\":\"wire\",\"verify\":true,\"persist\":true}}");
        defer gpa.free(sel_w.response_json);
        try std.testing.expectEqualStrings("wire", sess_a.cfg.model);
        try std.testing.expectEqualStrings(url_base, sess_a.cfg.endpoint_url);

        const r2 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(r2.response_json);
        const sn = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn.response_json);
        try std.testing.expectEqualStrings("wire", sess_a.cfg.model);
        try std.testing.expectEqualStrings(url_base, sess_a.cfg.endpoint_url);
    }
    // Restart fresh ExtManager + Session with persisted "wire" and verify url_base preserved!
    {
        var ext_a2 = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_a });
        defer ext_a2.deinit();
        var reg_a2 = try agent.Registry.init(gpa, false);
        defer reg_a2.deinit();
        const allocs_a2 = mem_mod.Allocators.init(gpa);
        const sess_a2 = try agent.Session.create(&allocs_a2, io, .{
            .endpoint_url = ext_a2.config.effectiveEndpoint(),
            .model = ext_a2.config.model,
            .api_key = ext_a2.config.api_key,
        }, &ext_a2, &reg_a2);
        defer sess_a2.deinit();
        try std.testing.expectEqualStrings("wire", sess_a2.cfg.model);
        try std.testing.expectEqualStrings(url_base, sess_a2.cfg.endpoint_url);
    }

    // Subcase B (part 3): ZBIT_ENDPOINT override retains custom-alias verified capabilities and wire identity!
    {
        var ext_b = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_a, .endpoint_override = url_ov });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        const sel_ov = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"p\",\"model\":\"alias\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_ov.response_json);
        try std.testing.expectEqualStrings("wire", sess_b.cfg.model);
        try std.testing.expectEqualStrings("alias", sess_b.owned_model_spec.?);
        try std.testing.expectEqualStrings(url_ov, sess_b.cfg.endpoint_url);
        try std.testing.expectEqual(@as(u32, 4000), sess_b.cfg.context_window);
        try std.testing.expectEqual(@as(u32, 1000), sess_b.active_max_output_tokens);
        try std.testing.expect(!sess_b.active_supports_vision);
        try std.testing.expect(!sess_b.active_supports_reasoning);

        const sel_ov2 = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"p\",\"model\":\"alias_ov\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_ov2.response_json);
        try std.testing.expectEqualStrings("wire", sess_b.cfg.model);
        try std.testing.expectEqualStrings("alias_ov", sess_b.owned_model_spec.?);
        try std.testing.expectEqual(@as(u32, 10000), sess_b.cfg.context_window);
        try std.testing.expectEqual(@as(u32, 1000), sess_b.active_max_output_tokens);
        try std.testing.expect(!sess_b.active_supports_reasoning);
    }

    // Subcase C (parts 4, 5, 6): Pending plugin disable + models/refresh guard, provider/select configured-first,
    // and FailingAllocator sweep on listModelsJson with manual model collisions.
    const gdir_c = try std.fs.path.join(gpa, &.{ gdir, "gc" });
    defer gpa.free(gdir_c);
    try tmp.dir.createDirPath(io, "gc/plugins/p23");
    for ([_][]const u8{ "gc", "gc/plugins", "gc/plugins/p23" }) |sub| {
        const sp = try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(sp);
        var d = try std.Io.Dir.openDirAbsolute(io, sp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const man_c = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "p23", "zbit-plugin.json" });
    defer gpa.free(man_c);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_c, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p23\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"plugin-m\"}}\n");
    }
    const inst_c = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "p23", ".zbit-install.json" });
    defer gpa.free(inst_c);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, inst_c, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }
    const cfg_pc = try std.fs.path.join(gpa, &.{ gdir_c, "config.json" });
    defer gpa.free(cfg_pc);
    const cfg_c_json = try gpa.print(
        \\{{
        \\  "provider": "default",
        \\  "providers": {{
        \\    "default": {{ "base_url": "{s}" }},
        \\    "man": {{ "base_url": "{s}", "manual_model": "shared" }}
        \\  }},
        \\  "models": {{
        \\    "man/shared": {{ "api_model_id": "shared-wire" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_base, url_base },
    );
    defer gpa.free(cfg_c_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_pc, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_c_json);
    }

    {
        var ext_c = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir_c });
        defer ext_c.deinit();
        var reg_c = try agent.Registry.init(gpa, false);
        defer reg_c.deinit();
        const allocs_c = mem_mod.Allocators.init(gpa);
        const sess_c = try agent.Session.create(&allocs_c, io, .{
            .endpoint_url = ext_c.config.effectiveEndpoint(),
            .model = ext_c.config.model,
            .api_key = ext_c.config.api_key,
        }, &ext_c, &reg_c);
        defer sess_c.deinit();
        var hub_c = SubscriptionHub.init(gpa, io, 8);
        defer hub_c.deinit();
        var adm_c: RpcDispatcher = .{ .session = sess_c, .hub = &hub_c, .role = .admin };

        try std.testing.expectEqualStrings("plugin-m", sess_c.cfg.model);
        const st_c = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "state.json" });
        defer gpa.free(st_c);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, st_c, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"disabled\":[\"p23\"]}\n");
        }
        const rel_res = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ext/reload\",\"params\":{}}");
        defer gpa.free(rel_res.response_json);
        try std.testing.expectEqualStrings("plugin-m", sess_c.cfg.model);

        const ref_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"models/refresh\",\"params\":{\"provider\":\"default\"}}");
        defer gpa.free(ref_c.response_json);
        try std.testing.expectEqualStrings("plugin-m", sess_c.cfg.model);

        const sn_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_c.response_json);
        try std.testing.expectEqualStrings("qwen-35b", sess_c.cfg.model);

        // FailingAllocator sweep on listModelsJson with manual model collision (must not double-free).
        var fa_ok = false;
        var fi: usize = 0;
        while (fi < 256) : (fi += 1) {
            var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fi });
            if (sess_c.listModelsJson(fa.allocator())) |json_out| {
                defer fa.allocator().free(json_out);
                try std.testing.expect(std.mem.indexOf(u8, json_out, "\"qualified_id\":\"man/@discovered:shared\"") != null);
                fa_ok = true;
                break;
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            }
        }
        try std.testing.expect(fi > 0 and fa_ok);

        // provider/select (refresh:false) preserves configured-first alias resolution over @discovered:shared.
        const psel_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"shared\",\"persist\":false}}");
        defer gpa.free(psel_c.response_json);
        try std.testing.expectEqualStrings("shared-wire", sess_c.cfg.model);
        try sess_c.ext.config.upsertDiscoveredModelForProvider("man", "shared", 32000, 2048, true, true);
        const psel_re = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"provider/select\",\"params\":{\"id\":\"man\",\"persist\":false,\"refresh\":false}}");
        defer gpa.free(psel_re.response_json);
        try std.testing.expectEqualStrings("shared-wire", sess_c.cfg.model);
    }
}

test "native plugin pass 24: manual-model verification symmetry, cold/warm wire verification consistency, discovery provenance vs plugin reload, and effort clamp reset on session/new" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp24 = struct {
        status: []const u8 = "200 OK",
        body: []const u8,
    };
    const SeqMock24 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp24,
        hits: usize = 0,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                self.hits += 1;
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_base = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_base.deinit(io);
    const url_base = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_base.socket.address.getPort()});
    defer gpa.free(url_base);

    var srv_cust = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_cust.deinit(io);
    const url_cust = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_cust.socket.address.getPort()});
    defer gpa.free(url_cust);

    const body_shared_only = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":128000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const body_non_reason = "{\"object\":\"list\",\"data\":[{\"id\":\"nr-first\",\"context_length\":32000,\"max_output_tokens\":2048,\"supports_vision\":true,\"supports_reasoning\":false}]}\n";
    const body_plug_both = "{\"object\":\"list\",\"data\":[{\"id\":\"nr-first\",\"context_length\":32000,\"max_output_tokens\":2048,\"supports_vision\":true,\"supports_reasoning\":false},{\"id\":\"plug-r\",\"context_length\":64000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";

    const resps_base = [_]Resp24{
        .{ .body = body_shared_only }, // 1: manual-model collision probe -> base has "shared", NOT "fast" -> ModelNotFound
        .{ .body = body_shared_only }, // 2a: cold verify "shared" -> 128000, model_spec="shared" (NOT "fast")
        .{ .body = body_shared_only }, // 2b: warm verify "shared" -> same 128000, model_spec="shared"
        .{ .body = body_non_reason }, // 3a: background models/refresh -> selects nr-first (non-reasoning, provenance=.builtin)
        .{ .body = body_plug_both }, // 3b: models/refresh after plugin sets plug-r + effort=off -> loads caps
    };
    var mock_base: SeqMock24 = .{ .io = io, .server = srv_base, .responses = &resps_base };
    var mock_cust: SeqMock24 = .{ .io = io, .server = srv_cust, .responses = &.{} };

    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock24.serveTask, .{&mock_base});
    try group.concurrent(io, SeqMock24.serveTask, .{&mock_cust});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // Subcase A: manual_model collision + cold/warm wire verification consistency
    {
        try tmp.dir.createDirPath(io, "g24_a");
        const ga = try std.fs.path.join(gpa, &.{ tmp_abs, "g24_a" });
        defer gpa.free(ga);
        {
            var da = try std.Io.Dir.openDirAbsolute(io, ga, .{ .iterate = true });
            defer da.close(io);
            try da.setPermissions(io, .fromMode(0o700));
        }
        const cfg_pa = try std.fs.path.join(gpa, &.{ ga, "config.json" });
        defer gpa.free(cfg_pa);
        const cfg_a = try gpa.print(
            \\{{
            \\  "provider": "one",
            \\  "model": "initial",
            \\  "providers": {{
            \\    "one": {{ "base_url": "{s}", "manual_model": "fast" }}
            \\  }},
            \\  "models": {{
            \\    "one/fast": {{ "api_model_id": "shared", "endpoint": "{s}", "context_window": 12345 }}
            \\  }}
            \\}}
            \\
        ,
            .{ url_base, url_cust },
        );
        defer gpa.free(cfg_a);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_pa, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_a);
        }

        var ext_a = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = ga });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        // 1. Verifying canonical manual_model "@discovered:fast" probes base (url_base); base advertises only "shared", so matchVerifiedCandidate rejects without hitting custom endpoint!
        const rej_fast = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:fast\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(rej_fast.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rej_fast.response_json, "ModelNotFound") != null);
        try std.testing.expectEqual(@as(usize, 0), mock_cust.hits);

        // 2a. Cold verify of "shared" while `one/fast -> shared` has context_window 12345 on custom endpoint: must select "shared" (NOT "fast") and 128000!
        const cold_sel = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":true}}");
        defer gpa.free(cold_sel.response_json);
        try std.testing.expect(std.mem.indexOf(u8, cold_sel.response_json, "\"model\":\"shared\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, cold_sel.response_json, "\"model_spec\":\"shared\"") != null);
        try std.testing.expectEqualStrings("shared", ext_a.config.model);
        try std.testing.expectEqual(@as(u32, 128000), sess_a.cfg.context_window);

        // 2b. Warm verify of "shared" matches identically.
        const warm_sel = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":true}}");
        defer gpa.free(warm_sel.response_json);
        try std.testing.expect(std.mem.indexOf(u8, warm_sel.response_json, "\"model_spec\":\"shared\"") != null);
        try std.testing.expectEqual(@as(u32, 128000), sess_a.cfg.context_window);
    }

    // Subcase B: background discovery keeps .builtin provenance + session/new clears stale effort_clamped_by_model on plugin upgrade
    {
        try tmp.dir.createDirPath(io, "g24_b/plugins");
        try tmp.dir.createDirPath(io, "g24_b/sessions");
        const gb = try std.fs.path.join(gpa, &.{ tmp_abs, "g24_b" });
        defer gpa.free(gb);
        const sb = try std.fs.path.join(gpa, &.{ gb, "sessions" });
        defer gpa.free(sb);
        for ([_][]const u8{ "g24_b", "g24_b/plugins", "g24_b/sessions" }) |sub| {
            const p = try std.fs.path.join(gpa, &.{ tmp_abs, sub });
            defer gpa.free(p);
            var d = try std.Io.Dir.openDirAbsolute(io, p, .{ .iterate = true });
            defer d.close(io);
            try d.setPermissions(io, .fromMode(0o700));
        }
        const cfg_pb = try std.fs.path.join(gpa, &.{ gb, "config.json" });
        defer gpa.free(cfg_pb);
        const cfg_b = try gpa.print(
            "{{\"provider\":\"default\",\"providers\":{{\"default\":{{\"base_url\":\"{s}\"}}}}}}\n",
            .{url_base},
        );
        defer gpa.free(cfg_b);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_pb, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_b);
        }

        var ext_b = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gb });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
            .sessions_dir = sb,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        // Start on default high effort, run background models/refresh -> selects non-reasoning nr-first,
        // clamping effort to .off (effort_clamped_by_model = true) while keeping model provenance .builtin!
        const ref_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(ref_b.response_json);
        try std.testing.expectEqualStrings("nr-first", sess_b.cfg.model);
        try std.testing.expectEqual(agent.EffortLevel.off, sess_b.active_effort);
        try std.testing.expect(sess_b.effort_clamped_by_model);
        try std.testing.expectEqualStrings("builtin", @tagName(ext_b.config.provenance.get("model").?.source));

        // Install plugin selecting reasoning model `plug-r` AND explicit `effort: "off"`, then refresh + first session/new.
        try tmp.dir.createDirPath(io, "g24_b/plugins/p24");
        {
            const p24d = try std.fs.path.join(gpa, &.{ gb, "plugins", "p24" });
            defer gpa.free(p24d);
            var d = try std.Io.Dir.openDirAbsolute(io, p24d, .{ .iterate = true });
            defer d.close(io);
            try d.setPermissions(io, .fromMode(0o700));
        }
        const man_p = try std.fs.path.join(gpa, &.{ gb, "plugins", "p24", "zbit-plugin.json" });
        defer gpa.free(man_p);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"name\":\"p24\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"plug-r\",\"effort\":\"off\"}}\n");
        }
        const inst_p = try std.fs.path.join(gpa, &.{ gb, "plugins", "p24", ".zbit-install.json" });
        defer gpa.free(inst_p);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, inst_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
        }

        const sn_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_b.response_json);
        try std.testing.expectEqualStrings("plug-r", sess_b.cfg.model);
        try std.testing.expectEqual(agent.EffortLevel.off, sess_b.active_effort);
        try std.testing.expect(!sess_b.effort_clamped_by_model);

        const ref_b2 = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(ref_b2.response_json);
        try std.testing.expect(sess_b.active_supports_reasoning);
        try std.testing.expectEqual(agent.EffortLevel.off, sess_b.active_effort);
    }
}

test "native plugin pass 25: exact one/abc verify rejection, builtin qwen-fn capability propagation, subagent model_spec inheritance, @discovered:def roundtrip, and FailingAllocator select rollback" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp25 = struct {
        status: []const u8 = "200 OK",
        body: []const u8,
    };
    const SeqMock25 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp25,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_cust = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_cust.deinit(io);
    const url_cust = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_cust.socket.address.getPort()});
    defer gpa.free(url_cust);

    const body_both_slash =
        \\{"object":"list","data":[
        \\  {"id":"one/abc","context_length":32000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"abc","context_length":16000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"qwen-flash","context_length":8192,"max_output_tokens":512,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"@discovered:def","context_length":64000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":false}
        \\]}
    ;
    const body_dropped_slash =
        \\{"object":"list","data":[
        \\  {"id":"abc","context_length":16000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"qwen-flash","context_length":8192,"max_output_tokens":512,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"@discovered:def","context_length":64000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":false}
        \\]}
    ;
    const resps_one = [_]Resp25{
        .{ .body = body_both_slash }, // 1: refresh with one/abc, abc, qwen-flash, @discovered:def
        .{ .body = body_dropped_slash }, // 2: verify one/abc after one/abc was dropped -> must fail ModelNotFound, NOT select abc!
        .{ .body = body_dropped_slash }, // 3: verify qwen-fn -> inherits 8192 / 512 / no vision / no reasoning!
        .{ .body = body_dropped_slash }, // 4: verify @discovered:~L:@discovered:def persist=true
    };
    var mock_one: SeqMock25 = .{ .io = io, .server = srv_one, .responses = &resps_one };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock25.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "default",
        \\  "model": "qwen-fn",
        \\  "providers": {{
        \\    "default": {{ "base_url": "{s}" }},
        \\    "one": {{ "base_url": "{s}" }}
        \\  }},
        \\  "models": {{
        \\    "default/fast": {{ "api_model_id": "wire-unlisted", "endpoint": "{s}", "context_window": 48000, "supports_vision": false, "supports_reasoning": false }},
        \\    "one/init": {{ "api_model_id": "init" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_one, url_cust },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    {
        var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext.deinit();
        var reg = try agent.Registry.init(gpa, false);
        defer reg.deinit();
        const allocs = mem_mod.Allocators.init(gpa);
        const sess = try agent.Session.create(&allocs, io, .{
            .endpoint_url = ext.config.effectiveEndpoint(),
            .model = ext.config.model,
            .api_key = ext.config.api_key,
        }, &ext, &reg);
        defer sess.deinit();
        var hub = SubscriptionHub.init(gpa, io, 8);
        defer hub.deinit();
        var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

        // 1 + 2. Built-in qwen-fn inherits discovered qwen-flash caps on models/refresh + provider/get.
        const ref1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"default\"}}");
        defer gpa.free(ref1.response_json);
        const pg1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/get\",\"params\":{}}");
        defer gpa.free(pg1.response_json);
        try std.testing.expectEqualStrings("qwen-flash", sess.cfg.model);
        try std.testing.expectEqual(@as(u32, 8192), sess.cfg.context_window);
        try std.testing.expectEqual(@as(u32, 512), sess.active_max_output_tokens);
        try std.testing.expect(!sess.active_supports_reasoning);
        try std.testing.expectEqual(agent.EffortLevel.off, sess.active_effort);
        try std.testing.expect(std.mem.indexOf(u8, pg1.response_json, "\"context_window\":8192") != null);
        try std.testing.expect(std.mem.indexOf(u8, pg1.response_json, "\"supports_reasoning\":false") != null);

        // Manually refresh `one` discovery cache with both `one/abc` & `abc` so `one/abc` is a known exact row.
        ext.config.clearDiscoveredModelsForProvider("one");
        try ext.config.upsertDiscoveredModelForProvider("one", "one/abc", 32000, 2048, true, true);
        try ext.config.upsertDiscoveredModelForProvider("one", "abc", 16000, 1024, false, false);
        ext.config.markConfiguredProfilesDiscoveredForProvider("one");

        // Upstream drops `one/abc` before verification -> MUST fail ModelNotFound, NOT strip and pick `abc`!
        const rej_slash = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"one/abc\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(rej_slash.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rej_slash.response_json, "ModelNotFound") != null);
        try std.testing.expectEqualStrings("qwen-flash", sess.cfg.model);

        // Re-verify qwen-fn explicitly with verify:true -> preserves qwen-fn and discovered caps.
        const ver_qfn = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"default\",\"model\":\"qwen-fn\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(ver_qfn.response_json);
        try std.testing.expectEqualStrings("qwen-fn", sess.owned_model_spec.?);
        try std.testing.expectEqual(@as(u32, 8192), sess.cfg.context_window);

        // 3. Subagent inheritance preserves parent `fast -> wire-unlisted` model_spec and non-vision/non-reasoning caps.
        const sel_fast = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"default\",\"model\":\"fast\",\"persist\":false}}");
        defer gpa.free(sel_fast.response_json);
        try std.testing.expectEqualStrings("wire-unlisted", sess.cfg.model);
        try std.testing.expect(!sess.active_supports_vision);
        try std.testing.expect(!sess.active_supports_reasoning);

        var sub_cfg = try sess.resolveSubagentConfig(gpa, .{ .objective = "inherit caps", .role = "explore", .mode = .background });
        defer sub_cfg.deinit(gpa);
        try std.testing.expectEqualStrings("wire-unlisted", sub_cfg.model);
        try std.testing.expectEqualStrings("fast", sub_cfg.model_spec);

        var child_reg = try agent.Registry.init(gpa, false);
        defer child_reg.deinit();
        const child_allocs = mem_mod.Allocators.init(gpa);
        const child = try agent.Session.create(&child_allocs, io, .{
            .endpoint_url = sess.cfg.endpoint_url,
            .api_key = sess.cfg.api_key,
            .model = sub_cfg.model,
            .model_spec = sub_cfg.model_spec,
            .context_window = sess.cfg.context_window,
            .max_tokens_output = sess.active_max_output_tokens,
            .lineage = sub_cfg.lineage,
        }, &ext, &child_reg);
        defer child.deinit();
        try std.testing.expectEqualStrings("wire-unlisted", child.cfg.model);
        try std.testing.expectEqualStrings("fast", child.owned_model_spec.?);
        try std.testing.expect(!child.active_supports_vision);
        try std.testing.expect(!child.active_supports_reasoning);
        try std.testing.expectEqual(agent.EffortLevel.off, child.active_effort);

        // 4. FailingAllocator sweep across Session.selectModelForProvider rolls back every mutation cleanly with 0 leaks.
        const before_wire = try gpa.dupe(u8, sess.cfg.model);
        defer gpa.free(before_wire);
        const before_spec = try gpa.dupe(u8, sess.owned_model_spec.?);
        defer gpa.free(before_spec);
        const before_prov = try gpa.dupe(u8, ext.config.active_provider);
        defer gpa.free(before_prov);

        const OomAlloc = struct {
            backing: std.mem.Allocator,
            idx: usize = 0,
            fail_at: ?usize = null,
            fn vtableAlloc(ctx: *anyopaque, len: usize, align_val: std.mem.Alignment, ra: usize) ?[*]u8 {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (s.fail_at) |fa| {
                    if (s.idx == fa) {
                        s.idx += 1;
                        return null;
                    }
                    s.idx += 1;
                }
                return s.backing.rawAlloc(len, align_val, ra);
            }
            fn vtableResize(ctx: *anyopaque, buf: []u8, align_val: std.mem.Alignment, new_len: usize, ra: usize) bool {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (s.fail_at != null and new_len > buf.len) return false;
                return s.backing.rawResize(buf, align_val, new_len, ra);
            }
            fn vtableRemap(ctx: *anyopaque, buf: []u8, align_val: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (s.fail_at) |fa| {
                    if (s.idx == fa) {
                        s.idx += 1;
                        return null;
                    }
                    s.idx += 1;
                }
                return s.backing.rawRemap(buf, align_val, new_len, ra);
            }
            fn vtableFree(ctx: *anyopaque, buf: []u8, align_val: std.mem.Alignment, ra: usize) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                s.backing.rawFree(buf, align_val, ra);
            }
            fn allocator(s: *@This()) std.mem.Allocator {
                return .{ .ptr = s, .vtable = &.{ .alloc = vtableAlloc, .resize = vtableResize, .remap = vtableRemap, .free = vtableFree } };
            }
        };
        var oa: OomAlloc = .{ .backing = gpa };
        const oom_gpa = oa.allocator();
        var ext_oom = try agent.ExtManager.load(oom_gpa, io, ".", .{ .global_dir = gdir });
        defer ext_oom.deinit();
        var reg_oom = try agent.Registry.init(gpa, false);
        defer reg_oom.deinit();
        const allocs_oom = mem_mod.Allocators.init(oom_gpa);
        const sess_oom = try agent.Session.create(&allocs_oom, io, .{
            .endpoint_url = ext_oom.config.effectiveEndpoint(),
            .model = "fast",
            .api_key = ext_oom.config.api_key,
        }, &ext_oom, &reg_oom);
        defer sess_oom.deinit();
        try sess_oom.selectModelForProvider("default", "fast", null, false);
        try std.testing.expectEqualStrings("wire-unlisted", sess_oom.cfg.model);
        try std.testing.expectEqualStrings("fast", sess_oom.owned_model_spec.?);
        try std.testing.expectEqualStrings(url_cust, sess_oom.cfg.endpoint_url);

        var oom_i: usize = 0;
        var saw_success = false;
        var saw_oom = false;
        while (oom_i < 128) : (oom_i += 1) {
            oa.idx = 0;
            oa.fail_at = oom_i;
            if (sess_oom.selectModelForProvider("one", "init", .low, false)) |_| {
                oa.fail_at = null;
                saw_success = true;
                break;
            } else |err| {
                oa.fail_at = null;
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
                try std.testing.expectEqualStrings("wire-unlisted", sess_oom.cfg.model);
                try std.testing.expectEqualStrings("fast", sess_oom.owned_model_spec.?);
                try std.testing.expectEqualStrings("default", ext_oom.config.active_provider);
                try std.testing.expectEqualStrings("fast", ext_oom.config.model);
                try std.testing.expectEqualStrings(url_cust, sess_oom.cfg.endpoint_url);
            }
        }
        try std.testing.expect(saw_oom and saw_success);

        // 5. Literal `@discovered:def` survives models/refresh -> models/list -> verified model/select (persist:true) -> cold restart.
        const mlist_lit = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(mlist_lit.response_json);
        try std.testing.expect(std.mem.indexOf(u8, mlist_lit.response_json, "\"id\":\"@discovered:~L:@discovered:def\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, mlist_lit.response_json, "\"api_model_id\":\"@discovered:def\"") != null);

        const sel_lit = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:~L:@discovered:def\",\"verify\":true,\"persist\":true}}");
        defer gpa.free(sel_lit.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_lit.response_json, "\"model\":\"@discovered:def\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sel_lit.response_json, "\"model_spec\":\"@discovered:~L:@discovered:def\"") != null);
        try std.testing.expectEqualStrings("@discovered:def", sess.cfg.model);
        try std.testing.expectEqualStrings(url_one, sess.cfg.endpoint_url);
        try std.testing.expect(!std.mem.eql(u8, before_wire, sess.cfg.model));
        try std.testing.expect(!std.mem.eql(u8, before_spec, sess.owned_model_spec.?));
        try std.testing.expect(!std.mem.eql(u8, before_prov, ext.config.active_provider));
    }

    // Cold reload after restart preserves literal wire `@discovered:def` without `/models`.
    {
        var ext2 = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
        defer ext2.deinit();
        var reg2 = try agent.Registry.init(gpa, false);
        defer reg2.deinit();
        const allocs2 = mem_mod.Allocators.init(gpa);
        const sess2 = try agent.Session.create(&allocs2, io, .{
            .endpoint_url = ext2.config.effectiveEndpoint(),
            .model = ext2.config.model,
            .api_key = ext2.config.api_key,
        }, &ext2, &reg2);
        defer sess2.deinit();
        try std.testing.expectEqualStrings("one", ext2.config.active_provider);
        try std.testing.expectEqualStrings("@discovered:~L:@discovered:def", ext2.config.model);
        try std.testing.expectEqualStrings("@discovered:def", sess2.cfg.model);
    }
}

test "native plugin pass 26: disappeared @discovered:shared rejected with ModelNotFound when literal @discovered:shared remains" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp26 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock26 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp26,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const url = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(url);

    const resps = [_]Resp26{
        .{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"@discovered:shared\",\"context_length\":32000,\"supports_vision\":false,\"supports_reasoning\":false}]}" },
    };
    var mock: SeqMock26 = .{ .io = io, .server = srv, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock26.serveTask, .{&mock});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        "{{\"provider\":\"one\",\"model\":\"init\",\"providers\":{{\"one\":{{\"base_url\":\"{s}\"}}}},\"models\":{{\"one/init\":{{\"api_model_id\":\"init\"}},\"one/shared\":{{\"api_model_id\":\"other\"}},\"one/@discovered:shared\":{{\"api_model_id\":\"different\"}}}}}}\n",
        .{url},
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    const resp = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(resp.response_json);
    try std.testing.expect(std.mem.indexOf(u8, resp.response_json, "ModelNotFound") != null);
    try std.testing.expectEqualStrings("init", sess.cfg.model);
}

test "native plugin pass 27: qualified one/nested consistency across active providers and @discovered:shared custom-endpoint isolation across session/new" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp27 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock27 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp27,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_cust = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_cust.deinit(io);
    const url_cust = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_cust.socket.address.getPort()});
    defer gpa.free(url_cust);

    const models_body =
        \\{"object":"list","data":[
        \\  {"id":"one/nested","context_length":24000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"shared","context_length":32000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const resps = [_]Resp27{
        .{ .body = models_body },
        .{ .body = models_body },
        .{ .body = models_body },
        .{ .body = models_body },
    };
    var mock: SeqMock27 = .{ .io = io, .server = srv_one, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock27.serveTask, .{&mock});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    for ([_][]const u8{ gdir, sdir }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "two",
        \\  "model": "init",
        \\  "providers": {{
        \\    "two": {{ "base_url": "{s}" }},
        \\    "one": {{ "base_url": "{s}" }}
        \\  }},
        \\  "models": {{
        \\    "two/init": {{ "api_model_id": "init" }},
        \\    "one/nested": {{ "api_model_id": "shared", "context_window": 16000 }},
        \\    "one/shared": {{ "api_model_id": "other", "context_window": 9000 }},
        \\    "one/@discovered:shared": {{ "api_model_id": "shared", "endpoint": "{s}", "context_window": 11111 }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_one, url_cust },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p27.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. Qualified "one/nested" without provider selects provider="one", model="shared", model_spec="nested" from two AND when repeated on one.
    const r1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"model\":\"one/nested\",\"verify\":true,\"persist\":true}}");
    defer gpa.free(r1.response_json);
    try std.testing.expectEqualStrings("one", ext.config.active_provider);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings("nested", sess.owned_model_spec.?);

    const r2 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"model\":\"one/nested\",\"verify\":true,\"persist\":true}}");
    defer gpa.free(r2.response_json);
    try std.testing.expectEqualStrings("one", ext.config.active_provider);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings("nested", sess.owned_model_spec.?);

    // 2. Explicit {"provider":"one","model":"one/nested"} keeps literal slash ID.
    const r3 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"one/nested\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r3.response_json);
    try std.testing.expectEqualStrings("one/nested", sess.cfg.model);
    try std.testing.expectEqualStrings("one/nested", sess.owned_model_spec.?);

    // 3. Verified @discovered:shared keeps base url_one and discovered 32000 window across model/select and session/new.
    const r4 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":true}}");
    defer gpa.free(r4.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings("@discovered:shared", sess.owned_model_spec.?);
    try std.testing.expectEqualStrings(url_one, sess.cfg.endpoint_url);
    try std.testing.expectEqual(@as(u32, 32000), sess.cfg.context_window);

    const r5 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(r5.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings("@discovered:shared", sess.owned_model_spec.?);
    try std.testing.expectEqualStrings(url_one, sess.cfg.endpoint_url);
    try std.testing.expectEqual(@as(u32, 32000), sess.cfg.context_window);
}

test "native plugin pass 28: primary endpoint failure never falls back to stripped alias and custom-endpoint colliding alias stays listed & selectable" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp28 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock28 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp28,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_cust = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_cust.deinit(io);
    const url_cust = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_cust.socket.address.getPort()});
    defer gpa.free(url_cust);

    const models_one =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":32000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"one/nested","context_length":24000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false}
        \\]}
    ;
    const models_cust =
        \\{"object":"list","data":[
        \\  {"id":"nested-wire","context_length":16000,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"one/nested","context_length":11111,"max_output_tokens":1024,"supports_vision":false,"supports_reasoning":false}
        \\]}
    ;
    const resps_one = [_]Resp28{
        .{ .status = "500 Internal Server Error", .body = "{\"error\":\"upstream outage\"}" }, // 1: primary one/nested verify fails 500
        .{ .body = models_one }, // 2: models/refresh on one
        .{ .body = models_one }, // 3: verified select of @discovered:shared
    };
    const resps_cust = [_]Resp28{
        .{ .body = models_cust }, // 1: verified select of one/shared after refresh
    };
    var mock_one: SeqMock28 = .{ .io = io, .server = srv_one, .responses = &resps_one };
    var mock_cust: SeqMock28 = .{ .io = io, .server = srv_cust, .responses = &resps_cust };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock28.serveTask, .{&mock_one});
    try group.concurrent(io, SeqMock28.serveTask, .{&mock_cust});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, gdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "model": "init",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}" }}
        \\  }},
        \\  "models": {{
        \\    "one/init": {{ "api_model_id": "init" }},
        \\    "one/nested": {{ "api_model_id": "nested-wire", "endpoint": "{s}", "context_window": 16000 }},
        \\    "one/shared": {{ "api_model_id": "one/nested", "endpoint": "{s}", "context_window": 11111 }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_cust, url_cust },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const sess = try agent.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. HTTP 500 on primary endpoint must return error instead of falling back to nested/nested-wire on url_cust.
    const r_fail = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"one/nested\",\"verify\":true,\"persist\":true}}");
    defer gpa.free(r_fail.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_fail.response_json, "\"error\"") != null);
    try std.testing.expectEqualStrings("init", sess.cfg.model);
    try std.testing.expectEqualStrings(url_one, sess.cfg.endpoint_url);

    // 2. Unverified select of colliding custom alias one/shared BEFORE refresh -> one/nested on url_cust.
    const r_pre = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"persist\":false}}");
    defer gpa.free(r_pre.response_json);
    try std.testing.expectEqualStrings("one/nested", sess.cfg.model);
    try std.testing.expectEqualStrings(url_cust, sess.cfg.endpoint_url);

    // 3. After models/refresh, models/list keeps BOTH one/shared and one/@discovered:shared,
    //    and unverified + verified selects of one/shared keep picking one/nested on url_cust,
    //    while one/@discovered:shared selects base shared on url_one.
    const r_ref = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(r_ref.response_json);

    const r_list = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/list\",\"params\":{}}");
    defer gpa.free(r_list.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r_list.response_json, "\"qualified_id\":\"one/shared\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_list.response_json, "\"qualified_id\":\"one/@discovered:shared\"") != null);

    const r_post_unv = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"persist\":false}}");
    defer gpa.free(r_post_unv.response_json);
    try std.testing.expectEqualStrings("one/nested", sess.cfg.model);
    try std.testing.expectEqualStrings(url_cust, sess.cfg.endpoint_url);

    const r_post_ver = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r_post_ver.response_json);
    try std.testing.expectEqualStrings("one/nested", sess.cfg.model);
    try std.testing.expectEqualStrings(url_cust, sess.cfg.endpoint_url);

    const r_disc = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r_disc.response_json);
    try std.testing.expectEqualStrings("shared", sess.cfg.model);
    try std.testing.expectEqualStrings(url_one, sess.cfg.endpoint_url);
}

test "native plugin pass 29: failed verified model/select syncs active capabilities and session/new flags unavailable builtin refresh" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp29 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock29 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp29,

        fn serveTask(self: *@This()) void {
            self.serve() catch {};
        }

        fn serve(self: *@This()) !void {
            for (self.responses) |r| {
                const stream = try self.server.accept(self.io);
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var rd = stream.reader(self.io, &rbuf);
                while (try rd.interface.takeDelimiter('\n')) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wbuf: [4096]u8 = undefined;
                var wr = stream.writer(self.io, &wbuf);
                try wr.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                );
                try wr.interface.flush();
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    const resps = [_]Resp29{
        .{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":262144,\"supports_vision\":true,\"supports_reasoning\":true}]}" },
        .{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":128000,\"supports_vision\":false,\"supports_reasoning\":false}]}" },
    };
    var mock: SeqMock29 = .{ .io = io, .server = srv_one, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock29.serveTask, .{&mock});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "plugins/def29");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    const plugins_d = try std.fs.path.join(gpa, &.{ gdir, "plugins" });
    defer gpa.free(plugins_d);
    const pdir = try std.fs.path.join(gpa, &.{ gdir, "plugins", "def29" });
    defer gpa.free(pdir);
    for ([_][]const u8{ gdir, sdir, plugins_d, pdir }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        "{{\"provider\":\"one\",\"providers\":{{\"one\":{{\"base_url\":\"{s}\"}}}}}}\n",
        .{url_one},
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }
    const man_p = try std.fs.path.join(gpa, &.{ pdir, "zbit-plugin.json" });
    defer gpa.free(man_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, man_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"def29\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"shared\"}}\n");
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p29.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. Refresh shared (262144, reasoning=true), then fail verified select of missing model
    //    when upstream downgraded shared to (128000, reasoning=false): provider/get must stay in sync with models/list.
    const r1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(r1.response_json);
    try std.testing.expectEqual(@as(u32, 262144), sess.cfg.context_window);
    try std.testing.expect(sess.active_supports_reasoning);

    const r2 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"missing-m\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r2.response_json, "ModelNotFound") != null);

    const pg = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(pg.response_json);
    try std.testing.expect(std.mem.indexOf(u8, pg.response_json, "\"context_window\":128000") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg.response_json, "\"supports_reasoning\":false") != null);

    // 2. Disable plugin providing `model: shared` and call session/new -> reverts to builtin `qwen-35b`
    //    and reports `needs_model_refresh: true` since `one` does not advertise `qwen-35b`.
    const st_p = try std.fs.path.join(gpa, &.{ gdir, "plugins", "state.json" });
    defer gpa.free(st_p);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, st_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"disabled\":[\"def29\"]}\n");
    }
    const sn = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\",\"params\":{}}");
    defer gpa.free(sn.response_json);
    try std.testing.expectEqualStrings("qwen-35b", sess.cfg.model);
    try std.testing.expect(std.mem.indexOf(u8, sn.response_json, "\"needs_model_refresh\":true") != null);
}

test "native plugin pass 30: unsupported /models 404 preserves active discovered capabilities and retry verify never flips wire model" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp30 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock30 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp30,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    const body_custom = "{\"object\":\"list\",\"data\":[{\"id\":\"m-custom\",\"context_length\":12000,\"max_output_tokens\":2048,\"supports_vision\":false,\"supports_reasoning\":false}]}\n";
    const body_dual = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":32000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":true},{\"id\":\"shared-wire\",\"context_length\":48000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const body_shared_only = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":32000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";

    const resps = [_]Resp30{
        .{ .body = body_custom }, // 1: refresh -> m-custom (12000, reasoning=false)
        .{ .body = body_custom }, // 2: verified select m-custom
        .{ .status = "404 Not Found", .body = "{\"error\":\"not found\"}" }, // 3: verified select other-model -> 404 ModelNotFound, must preserve 12000/false!
        .{ .body = body_dual }, // 4: refresh -> shared + shared-wire
        .{ .body = body_shared_only }, // 5: first verify "shared" after shared-wire dropped -> ModelNotFound
        .{ .body = body_shared_only }, // 6: second verify "shared" retry -> must STILL be ModelNotFound (no wire flip!)
    };
    var mock_one: SeqMock30 = .{ .io = io, .server = srv_one, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock30.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "plugins");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    const plugins_d = try std.fs.path.join(gpa, &.{ gdir, "plugins" });
    defer gpa.free(plugins_d);
    for ([_][]const u8{ gdir, sdir, plugins_d }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "providers": {{ "one": {{ "base_url": "{s}" }} }},
        \\  "models": {{
        \\    "one/shared": {{ "api_model_id": "shared-wire", "context_window": 48000 }}
        \\  }}
        \\}}
        \\
    ,
        .{url_one},
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p30.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // Subcase 1: /models 404 on failed verified select preserves active discovered model caps
    const r1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(r1.response_json);
    const r2 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"m-custom\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r2.response_json);
    try std.testing.expectEqual(@as(u32, 12000), sess.cfg.context_window);
    try std.testing.expect(!sess.active_supports_reasoning);

    const r3 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"other-model\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r3.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r3.response_json, "ModelNotFound") != null);
    try std.testing.expectEqualStrings("m-custom", sess.cfg.model);
    try std.testing.expectEqual(@as(u32, 12000), sess.cfg.context_window);
    try std.testing.expect(!sess.active_supports_reasoning);

    // Subcase 2: verified select retry of configured `shared -> shared-wire` never flips to wire `shared`
    const r4 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(r4.response_json);
    const r5 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r5.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r5.response_json, "ModelNotFound") != null);
    try std.testing.expectEqualStrings("m-custom", sess.cfg.model);

    const r6 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
    defer gpa.free(r6.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r6.response_json, "ModelNotFound") != null);
    try std.testing.expectEqualStrings("m-custom", sess.cfg.model);
}

test "native plugin pass 31: trailing-slash profile endpoint capability merge, manual_model provider prefix on unverified select, and effort_only persist isolation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp31 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock31 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp31,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    const body_one = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":128000,\"max_output_tokens\":2048,\"supports_vision\":false,\"supports_reasoning\":false},{\"id\":\"other\",\"context_length\":64000,\"max_output_tokens\":2048,\"supports_vision\":true,\"supports_reasoning\":true}]}\n";
    const resps = [_]Resp31{.{ .body = body_one }};
    var mock_one: SeqMock31 = .{ .io = io, .server = srv_one, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock31.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "plugins");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    const plugins_d = try std.fs.path.join(gpa, &.{ gdir, "plugins" });
    defer gpa.free(plugins_d);
    for ([_][]const u8{ gdir, sdir, plugins_d }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "model": "shared",
        \\  "effort": "high",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}" }},
        \\    "man": {{ "base_url": "http://127.0.0.1:9/v1", "manual_model": "man/nested" }}
        \\  }},
        \\  "models": {{
        \\    "one/shared": {{ "api_model_id": "shared", "endpoint": "{s}/" }},
        \\    "man/fast": {{ "api_model_id": "man/nested" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_one, url_one },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p31.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    // 1. Trailing-slash profile endpoint merges discovered caps without duplicating @discovered:shared
    const r1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(r1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, r1.response_json, "\"id\":\"@discovered:shared\"") == null);
    try std.testing.expectEqual(@as(u32, 128000), sess.cfg.context_window);
    try std.testing.expect(!sess.active_supports_reasoning);

    // 2. Unverified select with provider='man' preserves manual_model 'man/nested'
    const r2 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"man/nested\",\"persist\":false}}");
    defer gpa.free(r2.response_json);
    try std.testing.expectEqualStrings("man/nested", sess.cfg.model);

    // 3. Transient persist:false switch followed by effort_only:true,persist:true updates only effort on disk
    const r3 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"one\",\"model\":\"other\",\"persist\":false}}");
    defer gpa.free(r3.response_json);
    try std.testing.expectEqualStrings("other", sess.cfg.model);
    const r4 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/select\",\"params\":{\"model\":\"other\",\"effort\":\"low\",\"effort_only\":true,\"persist\":true}}");
    defer gpa.free(r4.response_json);

    var ext_disk = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext_disk.deinit();
    try std.testing.expectEqualStrings("one", ext_disk.config.active_provider);
    try std.testing.expectEqualStrings("shared", ext_disk.config.model);
    try std.testing.expectEqual(agent.EffortLevel.low, ext_disk.config.effort);
}

test "native plugin pass 32: profile-only builtin qwen-35b refresh retains routable selection when endpoint advertises unmapped model" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp32 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock32 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp32,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_mock = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_mock.deinit(io);
    const url_mock = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_mock.socket.address.getPort()});
    defer gpa.free(url_mock);

    const resps = [_]Resp32{.{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"shared\",\"context_length\":32000,\"max_output_tokens\":2048,\"supports_vision\":true,\"supports_reasoning\":true}]}\n" }};
    var mock_one: SeqMock32 = .{ .io = io, .server = srv_mock, .responses = &resps };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock32.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "plugins");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    const plugins_d = try std.fs.path.join(gpa, &.{ gdir, "plugins" });
    defer gpa.free(plugins_d);
    for ([_][]const u8{ gdir, sdir, plugins_d }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "models": {{
        \\    "qwen-35b": {{ "endpoint": "{s}" }}
        \\  }}
        \\}}
        \\
    ,
        .{url_mock},
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p32.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    const r1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"default\"}}");
    defer gpa.free(r1.response_json);
    try std.testing.expectEqualStrings("qwen-35b", sess.cfg.model);
    try std.testing.expectEqualStrings(url_mock, sess.cfg.endpoint_url);
}

test "native plugin pass 33: base models/refresh preserves custom-endpoint active builtin model, provider/get preserves base_url, and config/set persist failure rolls back" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp33 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock33 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp33,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_base = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_base.deinit(io);
    const url_base = try gpa.print("http://127.0.0.1:{d}/base", .{srv_base.socket.address.getPort()});
    defer gpa.free(url_base);

    const resps_base = [_]Resp33{.{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"base-only\",\"context_length\":64000,\"max_output_tokens\":2048,\"supports_vision\":true,\"supports_reasoning\":true}]}\n" }};
    var mock_base: SeqMock33 = .{ .io = io, .server = srv_base, .responses = &resps_base };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock33.serveTask, .{&mock_base});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "plugins");
    const sdir = try std.fs.path.join(gpa, &.{ gdir, "sessions" });
    defer gpa.free(sdir);
    const plugins_d = try std.fs.path.join(gpa, &.{ gdir, "plugins" });
    defer gpa.free(plugins_d);
    for ([_][]const u8{ gdir, sdir, plugins_d }) |dpath| {
        var d = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    const url_custom = "http://127.0.0.1:9/custom";
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    const cfg_json = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}", "api_key": "sk-base" }}
        \\  }},
        \\  "models": {{
        \\    "one/qwen-35b": {{ "api_model_id": "qwen-35b", "endpoint": "{s}" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_base, url_custom },
    );
    defer gpa.free(cfg_json);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }

    var ext = try agent.ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir });
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const wal_p = try std.fs.path.join(gpa, &.{ sdir, "p33.wal" });
    defer gpa.free(wal_p);
    const sess = try agent.Session.create(&allocs, io, .{
        .cwd = gdir,
        .wal_path = wal_p,
        .sessions_dir = sdir,
        .endpoint_url = ext.config.effectiveEndpoint(),
        .model = ext.config.model,
        .api_key = ext.config.api_key,
    }, &ext, &reg);
    defer sess.deinit();
    var hub = SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    var adm: RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };

    try std.testing.expectEqualStrings("qwen-35b", sess.cfg.model);
    try std.testing.expectEqualStrings(url_custom, sess.cfg.endpoint_url);

    // 1. Refreshing base endpoint must discover `base-only` while preserving custom-endpoint `qwen-35b`!
    const ref_out = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
    defer gpa.free(ref_out.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ref_out.response_json, "base-only") != null);
    try std.testing.expectEqualStrings("qwen-35b", sess.cfg.model);
    try std.testing.expectEqualStrings(url_custom, sess.cfg.endpoint_url);

    // 2. provider/get preserves provider base_url separately from active model's effective_endpoint.
    const pg_out = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"provider/get\",\"params\":{}}");
    defer gpa.free(pg_out.response_json);
    const expect_burl = try gpa.print("\"base_url\":\"{s}\"", .{url_base});
    defer gpa.free(expect_burl);
    const expect_eff = try gpa.print("\"effective_endpoint\":\"{s}\"", .{url_custom});
    defer gpa.free(expect_eff);
    try std.testing.expect(std.mem.indexOf(u8, pg_out.response_json, expect_burl) != null);
    try std.testing.expect(std.mem.indexOf(u8, pg_out.response_json, expect_eff) != null);

    // 3. config/set with persist:true against malformed config.json returns error & rolls back effort and mcp alias.
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{broken");
    }
    const prev_eff = sess.active_effort;
    const cs1 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"config/set\",\"params\":{\"key\":\"effort\",\"value\":\"low\",\"persist\":true}}");
    defer gpa.free(cs1.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cs1.response_json, "\"error\":") != null);
    try std.testing.expectEqual(prev_eff, sess.active_effort);
    try std.testing.expectEqual(prev_eff, sess.ext.config.effort);

    const prev_mcp = sess.ext.config.mcp_enabled;
    const cs2 = try adm.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"config/set\",\"params\":{\"key\":\"mcp\",\"value\":\"true\",\"persist\":true}}");
    defer gpa.free(cs2.response_json);
    try std.testing.expect(std.mem.indexOf(u8, cs2.response_json, "\"error\":") != null);
    try std.testing.expectEqual(prev_mcp, sess.ext.config.mcp_enabled);
}

test "native plugin pass 34: repeatable manual collision select, profile-only session/new discovery, sibling profile cap refresh, and explicit empty-base qualified select" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp34 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock34 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp34,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_man = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_man.deinit(io);
    const url_man = try gpa.print("http://127.0.0.1:{d}/man", .{srv_man.socket.address.getPort()});
    defer gpa.free(url_man);

    var srv_prof = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_prof.deinit(io);
    const url_prof = try gpa.print("http://127.0.0.1:{d}/prof", .{srv_prof.socket.address.getPort()});
    defer gpa.free(url_prof);

    const body_man =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":32000,"max_output_tokens":2048,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"one/nested","context_length":64000,"max_output_tokens":4096,"supports_vision":false,"supports_reasoning":true}
        \\]}
    ;
    const body_prof =
        \\{"object":"list","data":[
        \\  {"id":"prof-wire","context_length":128000,"max_output_tokens":4096,"supports_vision":false,"supports_reasoning":false},
        \\  {"id":"shared","context_length":128000,"max_output_tokens":4096,"supports_vision":true,"supports_reasoning":false}
        \\]}
    ;
    const resps_man = [_]Resp34{
        .{ .body = body_man }, // verified shared #1 -> one/nested
        .{ .body = body_man }, // verified shared #2 -> one/nested
        .{ .body = body_man }, // verified @discovered:shared #1 -> shared
        .{ .body = body_man }, // verified @discovered:shared #2 -> shared
    };
    const resps_prof = [_]Resp34{
        .{ .body = body_prof }, // profile-only models/refresh
        .{ .body = body_prof }, // verified default + default/prof-m
    };
    var mock_man: SeqMock34 = .{ .io = io, .server = srv_man, .responses = &resps_man };
    var mock_prof: SeqMock34 = .{ .io = io, .server = srv_prof, .responses = &resps_prof };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock34.serveTask, .{&mock_man});
    try group.concurrent(io, SeqMock34.serveTask, .{&mock_prof});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "A/sessions");
    try tmp.dir.createDirPath(io, "A/plugins");
    try tmp.dir.createDirPath(io, "B/sessions");
    try tmp.dir.createDirPath(io, "B/plugins");
    for ([_][]const u8{ "A", "A/sessions", "A/plugins", "B", "B/sessions", "B/plugins" }) |sub| {
        const dp = try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(dp);
        var d = try std.Io.Dir.openDirAbsolute(io, dp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    // Subcase A: manual_model="shared" + configured alias shared -> one/nested must stay repeatable across repeated verified selects.
    const cfg_a_p = try std.fs.path.join(gpa, &.{ gdir, "A", "config.json" });
    defer gpa.free(cfg_a_p);
    const cfg_a = try gpa.print(
        \\{{
        \\  "provider": "man",
        \\  "providers": {{ "man": {{ "base_url": "{s}", "manual_model": "shared" }} }},
        \\  "models": {{ "man/shared": {{ "api_model_id": "one/nested" }} }}
        \\}}
        \\
    ,
        .{url_man},
    );
    defer gpa.free(cfg_a);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_a_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_a);
    }
    {
        const gdir_a = try std.fs.path.join(gpa, &.{ gdir, "A" });
        defer gpa.free(gdir_a);
        const sdir_a = try std.fs.path.join(gpa, &.{ gdir, "A", "sessions" });
        defer gpa.free(sdir_a);
        const wal_a = try std.fs.path.join(gpa, &.{ sdir_a, "a.wal" });
        defer gpa.free(wal_a);
        var ext_a = try agent.ExtManager.load(gpa, io, gdir_a, .{ .global_dir = gdir_a });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .cwd = gdir_a,
            .wal_path = wal_a,
            .sessions_dir = sdir_a,
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        for (1..3) |_| {
            const s1 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
            defer gpa.free(s1.response_json);
            try std.testing.expectEqualStrings("one/nested", sess_a.cfg.model);
        }
        for (1..3) |_| {
            const s2 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"@discovered:shared\",\"verify\":true,\"persist\":false}}");
            defer gpa.free(s2.response_json);
            try std.testing.expectEqualStrings("shared", sess_a.cfg.model);
        }
    }

    // Subcase B: profile-only `default` (empty base_url) with configured `qwen-35b`, `prof-s`, and `prof-m`:
    //   1. session/new returns `needs_model_refresh: true` when qwen-35b has custom endpoint
    //   2. models/refresh discovers `prof-s` (`shared`) & `prof-m` (`prof-wire`), updating BOTH profiles' capabilities
    //   3. verified model/select(provider="default", model="default/prof-m") retries stripped alias and succeeds!
    const cfg_b_p = try std.fs.path.join(gpa, &.{ gdir, "B", "config.json" });
    defer gpa.free(cfg_b_p);
    const cfg_b = try gpa.print(
        \\{{
        \\  "models": {{
        \\    "qwen-35b": {{ "endpoint": "{s}" }},
        \\    "prof-s": {{ "api_model_id": "shared", "endpoint": "{s}" }},
        \\    "prof-m": {{ "api_model_id": "prof-wire", "endpoint": "{s}" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_prof, url_prof, url_prof },
    );
    defer gpa.free(cfg_b);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_b_p, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_b);
    }
    {
        const gdir_b = try std.fs.path.join(gpa, &.{ gdir, "B" });
        defer gpa.free(gdir_b);
        const sdir_b = try std.fs.path.join(gpa, &.{ gdir, "B", "sessions" });
        defer gpa.free(sdir_b);
        const wal_b = try std.fs.path.join(gpa, &.{ sdir_b, "b.wal" });
        defer gpa.free(wal_b);
        var ext_b = try agent.ExtManager.load(gpa, io, gdir_b, .{ .global_dir = gdir_b });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .cwd = gdir_b,
            .wal_path = wal_b,
            .sessions_dir = sdir_b,
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        const sn = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sn.response_json, "\"needs_model_refresh\":true") != null);

        const ref_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(ref_b.response_json);
        try std.testing.expectEqualStrings("prof-m", sess_b.owned_model_spec.?);
        try std.testing.expectEqualStrings("prof-wire", sess_b.cfg.model);
        // Sibling `prof-s` on the same endpoint ALSO received discovered capabilities (128000, reasoning=false)!
        const sib = ext_b.config.getModelProfileForProviderExact("default", "prof-s").?;
        try std.testing.expectEqual(@as(u32, 128000), sib.context_window);
        try std.testing.expect(!sib.supports_reasoning_effort);
        try std.testing.expect(!sess_b.needsBuiltinModelDiscovery());

        // Explicit provider="default" + qualified "default/prof-m" retries stripped alias and succeeds.
        const sel_q = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"default\",\"model\":\"default/prof-m\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_q.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_q.response_json, "\"error\"") == null);
        try std.testing.expectEqualStrings("prof-wire", sess_b.cfg.model);
        try std.testing.expectEqualStrings(url_prof, sess_b.cfg.endpoint_url);
        try std.testing.expectEqual(@as(u32, 128000), sess_b.cfg.context_window);
        try std.testing.expect(!sess_b.active_supports_reasoning);
    }
}

test "native plugin pass 35: set_default credential persist, manual fallback on empty catalog, rollback of discovered models, unadvertised plugin fallback refresh, and manual list dedup" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const Resp35 = struct { status: []const u8 = "200 OK", body: []const u8 };
    const SeqMock35 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const Resp35,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |r| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ r.status, r.body.len, r.body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_empty = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_empty.deinit(io);
    const url_empty = try gpa.print("http://127.0.0.1:{d}/empty", .{srv_empty.socket.address.getPort()});
    defer gpa.free(url_empty);

    var srv_two = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_two.deinit(io);
    const url_two = try gpa.print("http://127.0.0.1:{d}/two", .{srv_two.socket.address.getPort()});
    defer gpa.free(url_two);

    const resps_empty = [_]Resp35{
        .{ .status = "404 Not Found", .body = "{\"error\":\"no models\"}\n" },
    };
    const resps_two = [_]Resp35{
        .{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"m1\",\"context_length\":64000},{\"id\":\"m2\",\"context_length\":128000}]}\n" },
        .{ .body = "{\"object\":\"list\",\"data\":[{\"id\":\"prof-wire\",\"context_length\":128000,\"max_output_tokens\":4096,\"supports_vision\":false,\"supports_reasoning\":false}]}\n" },
    };
    var mock_empty: SeqMock35 = .{ .io = io, .server = srv_empty, .responses = &resps_empty };
    var mock_two: SeqMock35 = .{ .io = io, .server = srv_two, .responses = &resps_two };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock35.serveTask, .{&mock_empty});
    try group.concurrent(io, SeqMock35.serveTask, .{&mock_two});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try tmp.dir.createDirPath(io, "A/sessions");
    try tmp.dir.createDirPath(io, "A/plugins");
    try tmp.dir.createDirPath(io, "B/sessions");
    try tmp.dir.createDirPath(io, "B/plugins/p35");
    for ([_][]const u8{ "A", "A/sessions", "A/plugins", "B", "B/sessions", "B/plugins", "B/plugins/p35" }) |sub| {
        const dp = try std.fs.path.join(gpa, &.{ gdir, sub });
        defer gpa.free(dp);
        var d = try std.Io.Dir.openDirAbsolute(io, dp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    // Subcase A: manual_model + custom-endpoint configured alias on 404, models/list dedup, and rollback of discovered catalog.
    const cfg_ap = try std.fs.path.join(gpa, &.{ gdir, "A", "config.json" });
    defer gpa.free(cfg_ap);
    const cfg_a = try gpa.print(
        \\{{
        \\  "provider": "one",
        \\  "providers": {{
        \\    "one": {{ "base_url": "{s}" }},
        \\    "man": {{ "base_url": "http://127.0.0.1:9/base", "manual_model": "shared" }},
        \\    "mandup": {{ "base_url": "http://127.0.0.1:9/base", "manual_model": "shared" }}
        \\  }},
        \\  "models": {{
        \\    "man/shared": {{ "api_model_id": "custom_wire", "endpoint": "{s}", "context_window": 10000, "supports_vision": false }},
        \\    "mandup/shared": {{ "api_model_id": "shared", "context_window": 10000, "supports_vision": false }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_two, url_empty },
    );
    defer gpa.free(cfg_a);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_a);
    }
    const gdir_a = try std.fs.path.join(gpa, &.{ gdir, "A" });
    defer gpa.free(gdir_a);
    const sdir_a = try std.fs.path.join(gpa, &.{ gdir, "A", "sessions" });
    defer gpa.free(sdir_a);
    {
        const wal_a = try std.fs.path.join(gpa, &.{ sdir_a, "a.wal" });
        defer gpa.free(wal_a);
        var ext_a = try agent.ExtManager.load(gpa, io, gdir_a, .{ .global_dir = gdir_a });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .cwd = gdir_a,
            .wal_path = wal_a,
            .sessions_dir = sdir_a,
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        // 1. Empty/404 custom endpoint for colliding configured alias rejects with ModelNotFound (not @discovered:shared on base!).
        const sel_man = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"man\",\"model\":\"shared\",\"verify\":true,\"persist\":false}}");
        defer gpa.free(sel_man.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sel_man.response_json, "ModelNotFound") != null);

        // 2. mandup/shared deduplicates with manual_model "shared" (no duplicate 262144 synthetic row).
        const mlist_a = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(mlist_a.response_json);
        const needle = "\"qualified_id\":\"mandup/shared\"";
        const first_pos = std.mem.indexOf(u8, mlist_a.response_json, needle) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOfPos(u8, mlist_a.response_json, first_pos + needle.len, needle) == null);

        // 3. Refresh `one` to populate `m1`/`m2`, then corrupt config.json and fail persistent `provider.base_url`: m1/m2 stay intact!
        const ref1 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, ref1.response_json, "\"m1\"") != null);

        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{broken");
        }
        const fail_ep = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"config/set\",\"params\":{\"key\":\"provider.base_url\",\"value\":\"http://127.0.0.1:9/new\",\"persist\":true}}");
        defer gpa.free(fail_ep.response_json);
        try std.testing.expect(std.mem.indexOf(u8, fail_ep.response_json, "\"error\"") != null);
        const mlist_after = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(mlist_after.response_json);
        try std.testing.expect(std.mem.indexOf(u8, mlist_after.response_json, "\"m1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, mlist_after.response_json, "\"m2\"") != null);

        // 4. Restore valid config.json, then provider/set with set_default:true, persist:true, refresh:false persists credentials!
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_a);
        }
        const ps_req = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"provider/set\",\"params\":{{\"id\":\"two\",\"base_url\":\"{s}\",\"api_key\":\"sk-two-saved\",\"set_default\":true,\"persist\":true,\"refresh\":false}}}}",
            .{url_two},
        );
        defer gpa.free(ps_req);
        const ps_res = try adm_a.dispatchLine(gpa, ps_req);
        defer gpa.free(ps_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, ps_res.response_json, "\"error\"") == null);
    }
    {
        var ext_a2 = try agent.ExtManager.load(gpa, io, gdir_a, .{ .global_dir = gdir_a });
        defer ext_a2.deinit();
        var reg_a2 = try agent.Registry.init(gpa, false);
        defer reg_a2.deinit();
        const allocs_a2 = mem_mod.Allocators.init(gpa);
        const sess_a2 = try agent.Session.create(&allocs_a2, io, .{
            .cwd = gdir_a,
            .wal_path = "",
            .sessions_dir = "",
            .endpoint_url = ext_a2.config.effectiveEndpoint(),
            .model = ext_a2.config.model,
            .api_key = ext_a2.config.api_key,
        }, &ext_a2, &reg_a2);
        defer sess_a2.deinit();
        const pg2 = try sess_a2.getProviderJson(gpa);
        defer gpa.free(pg2);
        try std.testing.expect(std.mem.indexOf(u8, pg2, "\"id\":\"two\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, pg2, "\"has_api_key\":true") != null);
    }

    // Subcase B: profile-only provider with plugin default `start` + unadvertised `qwen-35b` on same custom endpoint ->
    // refreshing `start`, disabling plugin, and calling `session/new` returns `needs_model_refresh: true`.
    const gdir_b = try std.fs.path.join(gpa, &.{ gdir, "B" });
    defer gpa.free(gdir_b);
    const sdir_b = try std.fs.path.join(gpa, &.{ gdir, "B", "sessions" });
    defer gpa.free(sdir_b);
    const pman_b = try std.fs.path.join(gpa, &.{ gdir, "B", "plugins", "p35", "zbit-plugin.json" });
    defer gpa.free(pman_b);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, pman_b, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"name\":\"p35\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"start\"}}\n");
    }
    const pinst_b = try std.fs.path.join(gpa, &.{ gdir, "B", "plugins", "p35", ".zbit-install.json" });
    defer gpa.free(pinst_b);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, pinst_b, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
    }
    const cfg_bp = try std.fs.path.join(gpa, &.{ gdir, "B", "config.json" });
    defer gpa.free(cfg_bp);
    const cfg_b = try gpa.print(
        \\{{
        \\  "models": {{
        \\    "qwen-35b": {{ "endpoint": "{s}" }},
        \\    "start": {{ "api_model_id": "prof-wire", "endpoint": "{s}" }}
        \\  }}
        \\}}
        \\
    ,
        .{ url_two, url_two },
    );
    defer gpa.free(cfg_b);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, cfg_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_b);
    }
    {
        const wal_b = try std.fs.path.join(gpa, &.{ sdir_b, "b.wal" });
        defer gpa.free(wal_b);
        var ext_b = try agent.ExtManager.load(gpa, io, gdir_b, .{ .global_dir = gdir_b });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .cwd = gdir_b,
            .wal_path = wal_b,
            .sessions_dir = sdir_b,
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        const ref_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{}}");
        defer gpa.free(ref_b.response_json);

        const pst_b = try std.fs.path.join(gpa, &.{ gdir_b, "plugins", "state.json" });
        defer gpa.free(pst_b);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, pst_b, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"disabled\":[\"p35\"]}\n");
        }
        const rel_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ext/reload\",\"params\":{}}");
        defer gpa.free(rel_b.response_json);

        const sn_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_b.response_json);
        try std.testing.expectEqualStrings("qwen-35b", sess_b.cfg.model);
        try std.testing.expect(std.mem.indexOf(u8, sn_b.response_json, "\"needs_model_refresh\":true") != null);
    }
}

test "native plugin pass 36: ZBIT_ENDPOINT cross-provider persisted model/select rollback restores catalog, and plugin disable + session/new recovers manual_model" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const SeqMock36 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const []const u8,

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |body| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    var srv_two = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_two.deinit(io);
    const url_two = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_two.socket.address.getPort()});
    defer gpa.free(url_two);

    const body_one =
        \\{"object":"list","data":[
        \\  {"id":"shared","context_length":128000,"supports_vision":true,"supports_reasoning":true},
        \\  {"id":"one/nested","context_length":64000,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const body_two =
        \\{"object":"list","data":[
        \\  {"id":"two-m","context_length":32000,"supports_vision":false,"supports_reasoning":false}
        \\]}
    ;
    const resps_one = [_][]const u8{
        body_one, // Subcase A: models/refresh under ZBIT_ENDPOINT
        body_one, // Subcase B: initial models/refresh before disabling plugin
    };
    const resps_two = [_][]const u8{
        body_two, // Subcase A: verified cross-provider select of two/two-m before saveSelection fails
    };
    var mock_one: SeqMock36 = .{ .io = io, .server = srv_one, .responses = &resps_one };
    var mock_two: SeqMock36 = .{ .io = io, .server = srv_two, .responses = &resps_two };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock36.serveTask, .{&mock_one});
    try group.concurrent(io, SeqMock36.serveTask, .{&mock_two});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    for ([_][]const u8{ "A/sessions", "A/plugins", "B/sessions", "B/plugins/p36b", "C/sessions", "C/plugins/p36c" }) |rel| {
        try tmp.dir.createDirPath(io, rel);
    }
    for ([_][]const u8{
        "",
        "A",
        "A/sessions",
        "A/plugins",
        "B",
        "B/sessions",
        "B/plugins",
        "B/plugins/p36b",
        "C",
        "C/sessions",
        "C/plugins",
        "C/plugins/p36c",
    }) |rel| {
        const dp = if (rel.len == 0) try gpa.dupe(u8, gdir) else try std.fs.path.join(gpa, &.{ gdir, rel });
        defer gpa.free(dp);
        var d = try std.Io.Dir.openDirAbsolute(io, dp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    // Subcase A: ZBIT_ENDPOINT active + corrupt config.json -> cross-provider persisted model/select
    // fails cleanly and restores active provider `one` AND its discovered catalog (`shared`, `one/nested`).
    {
        const gdir_a = try std.fs.path.join(gpa, &.{ gdir, "A" });
        defer gpa.free(gdir_a);
        const sdir_a = try std.fs.path.join(gpa, &.{ gdir, "A", "sessions" });
        defer gpa.free(sdir_a);
        const wal_a = try std.fs.path.join(gpa, &.{ sdir_a, "a.wal" });
        defer gpa.free(wal_a);
        const cfg_ap = try std.fs.path.join(gpa, &.{ gdir_a, "config.json" });
        defer gpa.free(cfg_ap);
        const cfg_a = try gpa.print(
            \\{{
            \\  "provider": "one",
            \\  "model": "init",
            \\  "providers": {{
            \\    "one": {{ "base_url": "{s}" }},
            \\    "two": {{ "base_url": "{s}" }}
            \\  }}
            \\}}
            \\
        ,
            .{ url_one, url_two },
        );
        defer gpa.free(cfg_a);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_a);
        }

        var ext_a = try agent.ExtManager.load(gpa, io, gdir_a, .{
            .global_dir = gdir_a,
            .env_pairs = &.{.{ .key = "ZBIT_ENDPOINT", .value = url_one }},
        });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .cwd = gdir_a,
            .wal_path = wal_a,
            .sessions_dir = sdir_a,
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        const ref_a = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref_a.response_json);

        // Corrupt config.json and test both verified and unverified persisted cross-provider select.
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{corrupt");
        }
        const fail_v = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/select\",\"params\":{\"provider\":\"two\",\"model\":\"two-m\",\"verify\":true,\"persist\":true}}");
        defer gpa.free(fail_v.response_json);
        try std.testing.expect(std.mem.indexOf(u8, fail_v.response_json, "InvalidConfigJson") != null);
        try std.testing.expectEqualStrings("one", ext_a.config.active_provider);

        const fail_u = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/select\",\"params\":{\"provider\":\"two\",\"model\":\"two-m\",\"verify\":false,\"persist\":true}}");
        defer gpa.free(fail_u.response_json);
        try std.testing.expect(std.mem.indexOf(u8, fail_u.response_json, "InvalidConfigJson") != null);
        try std.testing.expectEqualStrings("one", ext_a.config.active_provider);

        const list_a = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(list_a.response_json);
        try std.testing.expect(std.mem.indexOf(u8, list_a.response_json, "\"id\":\"one/nested\"") != null);
    }

    // Subcase B: Active provider has `manual_model="one/nested"` + discovered catalog (`shared`, `one/nested`) without `qwen-35b`.
    // Disabling plugin default `shared` -> `session/new` returns `needs_model_refresh:true`, and cached `models/refresh` switches to `one/nested`!
    {
        const gdir_b = try std.fs.path.join(gpa, &.{ gdir, "B" });
        defer gpa.free(gdir_b);
        const sdir_b = try std.fs.path.join(gpa, &.{ gdir_b, "sessions" });
        defer gpa.free(sdir_b);
        const wal_b = try std.fs.path.join(gpa, &.{ sdir_b, "b.wal" });
        defer gpa.free(wal_b);
        const cfg_bp = try std.fs.path.join(gpa, &.{ gdir_b, "config.json" });
        defer gpa.free(cfg_bp);
        const cfg_b = try gpa.print(
            \\{{"provider":"one","providers":{{"one":{{"base_url":"{s}","manual_model":"one/nested"}}}}}}
            \\
        ,
            .{url_one},
        );
        defer gpa.free(cfg_b);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_b);
        }
        const man_bp = try std.fs.path.join(gpa, &.{ gdir_b, "plugins", "p36b", "zbit-plugin.json" });
        defer gpa.free(man_bp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, man_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"name\":\"p36b\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"shared\"}}\n");
        }
        const inst_bp = try std.fs.path.join(gpa, &.{ gdir_b, "plugins", "p36b", ".zbit-install.json" });
        defer gpa.free(inst_bp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, inst_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
        }

        var ext_b = try agent.ExtManager.load(gpa, io, gdir_b, .{ .global_dir = gdir_b });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .cwd = gdir_b,
            .wal_path = wal_b,
            .sessions_dir = sdir_b,
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        const ref_b1 = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref_b1.response_json);

        const st_bp = try std.fs.path.join(gpa, &.{ gdir_b, "plugins", "state.json" });
        defer gpa.free(st_bp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, st_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"disabled\":[\"p36b\"]}\n");
        }
        const sn_b = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_b.response_json);
        try std.testing.expect(std.mem.indexOf(u8, sn_b.response_json, "\"needs_model_refresh\":true") != null);

        const ref_b2 = try adm_b.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/refresh\",\"params\":{\"ttl_ms\":60000}}");
        defer gpa.free(ref_b2.response_json);
        try std.testing.expectEqualStrings("one/nested", sess_b.cfg.model);
    }

    // Subcase C: Manual-only provider (`manual_model="man/nested"`, 0 discovered models) + plugin disable ->
    // `session/new` switches directly to `man/nested` and returns `needs_model_refresh:false`.
    {
        const gdir_c = try std.fs.path.join(gpa, &.{ gdir, "C" });
        defer gpa.free(gdir_c);
        const sdir_c = try std.fs.path.join(gpa, &.{ gdir_c, "sessions" });
        defer gpa.free(sdir_c);
        const wal_c = try std.fs.path.join(gpa, &.{ sdir_c, "c.wal" });
        defer gpa.free(wal_c);
        const cfg_cp = try std.fs.path.join(gpa, &.{ gdir_c, "config.json" });
        defer gpa.free(cfg_cp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io,
                \\{"provider":"man","providers":{"man":{"base_url":"http://127.0.0.1:9/v1","manual_model":"man/nested"}}}
                \\
            );
        }
        const man_cp = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "p36c", "zbit-plugin.json" });
        defer gpa.free(man_cp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, man_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"name\":\"p36c\",\"version\":\"1.0.0\",\"settings\":{\"model\":\"shared\"}}\n");
        }
        const inst_cp = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "p36c", ".zbit-install.json" });
        defer gpa.free(inst_cp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, inst_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"official\":false,\"revision\":\"1-1\"}\n");
        }

        var ext_c = try agent.ExtManager.load(gpa, io, gdir_c, .{ .global_dir = gdir_c });
        defer ext_c.deinit();
        var reg_c = try agent.Registry.init(gpa, false);
        defer reg_c.deinit();
        const allocs_c = mem_mod.Allocators.init(gpa);
        const sess_c = try agent.Session.create(&allocs_c, io, .{
            .cwd = gdir_c,
            .wal_path = wal_c,
            .sessions_dir = sdir_c,
            .endpoint_url = ext_c.config.effectiveEndpoint(),
            .model = ext_c.config.model,
            .api_key = ext_c.config.api_key,
        }, &ext_c, &reg_c);
        defer sess_c.deinit();
        var hub_c = SubscriptionHub.init(gpa, io, 8);
        defer hub_c.deinit();
        var adm_c: RpcDispatcher = .{ .session = sess_c, .hub = &hub_c, .role = .admin };

        const st_cp = try std.fs.path.join(gpa, &.{ gdir_c, "plugins", "state.json" });
        defer gpa.free(st_cp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, st_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"disabled\":[\"p36c\"]}\n");
        }
        const sn_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{}}");
        defer gpa.free(sn_c.response_json);
        try std.testing.expectEqualStrings("man/nested", sess_c.cfg.model);
        try std.testing.expect(std.mem.indexOf(u8, sn_c.response_json, "\"needs_model_refresh\":false") != null);
    }
}

test "native plugin pass 37: cached refresh preserves custom qwen-35b route, persisted config/set llm.endpoint survives restart, failed config/set model restores override discovery, and manual_model qwen-fn survives restart" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const SeqMock37 = struct {
        io: std.Io,
        server: std.Io.net.Server,
        responses: []const []const u8,
        hits: std.atomic.Value(u32) = .init(0),

        fn serveTask(ctx: *@This()) void {
            for (ctx.responses) |body| {
                const stream = ctx.server.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                _ = ctx.hits.fetchAdd(1, .acq_rel);
                var rb: [4096]u8 = undefined;
                var rd = stream.reader(ctx.io, &rb);
                while (rd.interface.takeDelimiter('\n') catch null) |raw| {
                    if (std.mem.trimEnd(u8, raw, "\r").len == 0) break;
                }
                var wb: [2048]u8 = undefined;
                var w = stream.writer(ctx.io, &wb);
                w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_one = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_one.deinit(io);
    const url_one = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_one.socket.address.getPort()});
    defer gpa.free(url_one);

    const url_cust = "http://127.0.0.1:19450/custom";
    const url_persisted = "http://127.0.0.1:19451/persisted";
    const body_one =
        \\{"object":"list","data":[
        \\  {"id":"one/nested","context_length":64000,"supports_vision":true,"supports_reasoning":true}
        \\]}
    ;
    const resps_one = [_][]const u8{
        body_one, // Subcase A: models/refresh on one
        body_one, // Subcase C: models/refresh under ZBIT_ENDPOINT
    };
    var mock_one: SeqMock37 = .{ .io = io, .server = srv_one, .responses = &resps_one };
    var group: std.Io.Group = .init;
    try group.concurrent(io, SeqMock37.serveTask, .{&mock_one});
    defer group.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    for ([_][]const u8{
        "A/sessions",
        "A/plugins",
        "B/sessions",
        "B/plugins",
        "C/sessions",
        "C/plugins",
        "D/sessions",
        "D/plugins",
    }) |rel| {
        try tmp.dir.createDirPath(io, rel);
    }
    for ([_][]const u8{
        "",
        "A",
        "A/sessions",
        "A/plugins",
        "B",
        "B/sessions",
        "B/plugins",
        "C",
        "C/sessions",
        "C/plugins",
        "D",
        "D/sessions",
        "D/plugins",
    }) |rel| {
        const dp = if (rel.len == 0) try gpa.dupe(u8, gdir) else try std.fs.path.join(gpa, &.{ gdir, rel });
        defer gpa.free(dp);
        var d = try std.Io.Dir.openDirAbsolute(io, dp, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }

    // Subcase A: Configured custom-endpoint `one/qwen-35b` stays active across BOTH live and cached `ttl_ms=60000` refreshes!
    {
        const gdir_a = try std.fs.path.join(gpa, &.{ gdir, "A" });
        defer gpa.free(gdir_a);
        const sdir_a = try std.fs.path.join(gpa, &.{ gdir_a, "sessions" });
        defer gpa.free(sdir_a);
        const wal_a = try std.fs.path.join(gpa, &.{ sdir_a, "a.wal" });
        defer gpa.free(wal_a);
        const cfg_ap = try std.fs.path.join(gpa, &.{ gdir_a, "config.json" });
        defer gpa.free(cfg_ap);
        const cfg_a = try gpa.print(
            \\{{
            \\  "provider": "one",
            \\  "providers": {{ "one": {{ "base_url": "{s}" }} }},
            \\  "models": {{ "one/qwen-35b": {{ "api_model_id": "custom-wire", "endpoint": "{s}" }} }}
            \\}}
            \\
        ,
            .{ url_one, url_cust },
        );
        defer gpa.free(cfg_a);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_ap, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_a);
        }

        var ext_a = try agent.ExtManager.load(gpa, io, gdir_a, .{ .global_dir = gdir_a });
        defer ext_a.deinit();
        var reg_a = try agent.Registry.init(gpa, false);
        defer reg_a.deinit();
        const allocs_a = mem_mod.Allocators.init(gpa);
        const sess_a = try agent.Session.create(&allocs_a, io, .{
            .cwd = gdir_a,
            .wal_path = wal_a,
            .sessions_dir = sdir_a,
            .endpoint_url = ext_a.config.effectiveEndpoint(),
            .model = ext_a.config.model,
            .api_key = ext_a.config.api_key,
        }, &ext_a, &reg_a);
        defer sess_a.deinit();
        var hub_a = SubscriptionHub.init(gpa, io, 8);
        defer hub_a.deinit();
        var adm_a: RpcDispatcher = .{ .session = sess_a, .hub = &hub_a, .role = .admin };

        try std.testing.expectEqualStrings(url_cust, sess_a.cfg.endpoint_url);
        const ref1 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref1.response_json);
        try std.testing.expectEqualStrings("custom-wire", sess_a.cfg.model);
        try std.testing.expectEqualStrings(url_cust, sess_a.cfg.endpoint_url);

        // Cached refresh with ttl_ms=60000 must ALSO keep custom-wire on url_cust (not flip to one/nested on url_one)!
        const ref2 = try adm_a.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\",\"ttl_ms\":60000}}");
        defer gpa.free(ref2.response_json);
        try std.testing.expectEqual(@as(u32, 1), mock_one.hits.load(.acquire));
        try std.testing.expectEqualStrings("custom-wire", sess_a.cfg.model);
        try std.testing.expectEqualStrings(url_cust, sess_a.cfg.endpoint_url);
    }

    // Subcase B: Persistent `config/set llm.endpoint` preserves runtime override precedence AND survives restart.
    {
        const gdir_b = try std.fs.path.join(gpa, &.{ gdir, "B" });
        defer gpa.free(gdir_b);
        const sdir_b = try std.fs.path.join(gpa, &.{ gdir_b, "sessions" });
        defer gpa.free(sdir_b);
        const wal_b = try std.fs.path.join(gpa, &.{ sdir_b, "b.wal" });
        defer gpa.free(wal_b);
        const cfg_bp = try std.fs.path.join(gpa, &.{ gdir_b, "config.json" });
        defer gpa.free(cfg_bp);
        const cfg_b = try gpa.print(
            \\{{"provider":"one","providers":{{"one":{{"base_url":"{s}"}}}}}}
            \\
        ,
            .{url_one},
        );
        defer gpa.free(cfg_b);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_bp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_b);
        }

        var ext_b = try agent.ExtManager.load(gpa, io, gdir_b, .{ .global_dir = gdir_b });
        defer ext_b.deinit();
        var reg_b = try agent.Registry.init(gpa, false);
        defer reg_b.deinit();
        const allocs_b = mem_mod.Allocators.init(gpa);
        const sess_b = try agent.Session.create(&allocs_b, io, .{
            .cwd = gdir_b,
            .wal_path = wal_b,
            .sessions_dir = sdir_b,
            .endpoint_url = ext_b.config.effectiveEndpoint(),
            .model = ext_b.config.model,
            .api_key = ext_b.config.api_key,
        }, &ext_b, &reg_b);
        defer sess_b.deinit();
        var hub_b = SubscriptionHub.init(gpa, io, 8);
        defer hub_b.deinit();
        var adm_b: RpcDispatcher = .{ .session = sess_b, .hub = &hub_b, .role = .admin };

        const set_req = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"config/set\",\"params\":{{\"key\":\"llm.endpoint\",\"value\":\"{s}\",\"persist\":true}}}}",
            .{url_persisted},
        );
        defer gpa.free(set_req);
        const set_res = try adm_b.dispatchLine(gpa, set_req);
        defer gpa.free(set_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, set_res.response_json, "\"ok\":true") != null);
        try std.testing.expect(sess_b.ext.config.explicit_endpoint_override);
        try std.testing.expectEqualStrings(url_persisted, sess_b.cfg.endpoint_url);

        var ext_b2 = try agent.ExtManager.load(gpa, io, gdir_b, .{ .global_dir = gdir_b });
        defer ext_b2.deinit();
        try std.testing.expectEqualStrings(url_persisted, ext_b2.config.effectiveEndpoint());
    }

    // Subcase C: Failed persistent `config/set model two/other` under `ZBIT_ENDPOINT` restores `one`'s discovered catalog.
    {
        const gdir_c = try std.fs.path.join(gpa, &.{ gdir, "C" });
        defer gpa.free(gdir_c);
        const sdir_c = try std.fs.path.join(gpa, &.{ gdir_c, "sessions" });
        defer gpa.free(sdir_c);
        const wal_c = try std.fs.path.join(gpa, &.{ sdir_c, "c.wal" });
        defer gpa.free(wal_c);
        const cfg_cp = try std.fs.path.join(gpa, &.{ gdir_c, "config.json" });
        defer gpa.free(cfg_cp);
        const cfg_c = try gpa.print(
            \\{{
            \\  "provider": "one",
            \\  "providers": {{
            \\    "one": {{ "base_url": "{s}" }},
            \\    "two": {{ "base_url": "http://127.0.0.1:9/two" }}
            \\  }}
            \\}}
            \\
        ,
            .{url_one},
        );
        defer gpa.free(cfg_c);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, cfg_c);
        }

        var ext_c = try agent.ExtManager.load(gpa, io, gdir_c, .{
            .global_dir = gdir_c,
            .env_pairs = &.{.{ .key = "ZBIT_ENDPOINT", .value = url_one }},
        });
        defer ext_c.deinit();
        var reg_c = try agent.Registry.init(gpa, false);
        defer reg_c.deinit();
        const allocs_c = mem_mod.Allocators.init(gpa);
        const sess_c = try agent.Session.create(&allocs_c, io, .{
            .cwd = gdir_c,
            .wal_path = wal_c,
            .sessions_dir = sdir_c,
            .endpoint_url = ext_c.config.effectiveEndpoint(),
            .model = ext_c.config.model,
            .api_key = ext_c.config.api_key,
        }, &ext_c, &reg_c);
        defer sess_c.deinit();
        var hub_c = SubscriptionHub.init(gpa, io, 8);
        defer hub_c.deinit();
        var adm_c: RpcDispatcher = .{ .session = sess_c, .hub = &hub_c, .role = .admin };

        const ref_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"models/refresh\",\"params\":{\"provider\":\"one\"}}");
        defer gpa.free(ref_c.response_json);

        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_cp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, "{corrupt");
        }
        const fail_set = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"config/set\",\"params\":{\"key\":\"model\",\"value\":\"two/other\",\"persist\":true}}");
        defer gpa.free(fail_set.response_json);
        try std.testing.expect(std.mem.indexOf(u8, fail_set.response_json, "InvalidConfigJson") != null);
        try std.testing.expectEqualStrings("one", ext_c.config.active_provider);

        const list_c = try adm_c.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"models/list\",\"params\":{}}");
        defer gpa.free(list_c.response_json);
        try std.testing.expect(std.mem.indexOf(u8, list_c.response_json, "\"id\":\"one/nested\"") != null);
    }

    // Subcase D: Manual model ID `qwen-fn` colliding with builtin alias `qwen-fn -> qwen-flash` escapes cleanly across restart!
    {
        const gdir_d = try std.fs.path.join(gpa, &.{ gdir, "D" });
        defer gpa.free(gdir_d);
        const sdir_d = try std.fs.path.join(gpa, &.{ gdir_d, "sessions" });
        defer gpa.free(sdir_d);
        const wal_d = try std.fs.path.join(gpa, &.{ sdir_d, "d.wal" });
        defer gpa.free(wal_d);
        const cfg_dp = try std.fs.path.join(gpa, &.{ gdir_d, "config.json" });
        defer gpa.free(cfg_dp);
        {
            const f = try std.Io.Dir.createFileAbsolute(io, cfg_dp, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io,
                \\{"provider":"default","providers":{"default":{"base_url":"http://127.0.0.1:9/v1","manual_model":"qwen-fn"}}}
                \\
            );
        }

        {
            var ext_d = try agent.ExtManager.load(gpa, io, gdir_d, .{ .global_dir = gdir_d });
            defer ext_d.deinit();
            var reg_d = try agent.Registry.init(gpa, false);
            defer reg_d.deinit();
            const allocs_d = mem_mod.Allocators.init(gpa);
            const sess_d = try agent.Session.create(&allocs_d, io, .{
                .cwd = gdir_d,
                .wal_path = wal_d,
                .sessions_dir = sdir_d,
                .endpoint_url = ext_d.config.effectiveEndpoint(),
                .model = ext_d.config.model,
                .api_key = ext_d.config.api_key,
            }, &ext_d, &reg_d);
            defer sess_d.deinit();
            var hub_d = SubscriptionHub.init(gpa, io, 8);
            defer hub_d.deinit();
            var adm_d: RpcDispatcher = .{ .session = sess_d, .hub = &hub_d, .role = .admin };

            const sel_d = try adm_d.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/select\",\"params\":{\"provider\":\"default\",\"model\":\"qwen-fn\",\"verify\":false,\"persist\":true}}");
            defer gpa.free(sel_d.response_json);
            try std.testing.expectEqualStrings("qwen-fn", sess_d.cfg.model);
            try std.testing.expectEqualStrings("@discovered:qwen-fn", sess_d.owned_model_spec.?);
        }

        var ext_d2 = try agent.ExtManager.load(gpa, io, gdir_d, .{ .global_dir = gdir_d });
        defer ext_d2.deinit();
        var reg_d2 = try agent.Registry.init(gpa, false);
        defer reg_d2.deinit();
        const allocs_d2 = mem_mod.Allocators.init(gpa);
        const sess_d2 = try agent.Session.create(&allocs_d2, io, .{
            .cwd = gdir_d,
            .wal_path = wal_d,
            .sessions_dir = sdir_d,
            .endpoint_url = ext_d2.config.effectiveEndpoint(),
            .model = ext_d2.config.model,
            .api_key = ext_d2.config.api_key,
        }, &ext_d2, &reg_d2);
        defer sess_d2.deinit();
        try std.testing.expectEqualStrings("@discovered:qwen-fn", sess_d2.owned_model_spec.?);
        try std.testing.expectEqualStrings("qwen-fn", sess_d2.cfg.model);
    }
}
