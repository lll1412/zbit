/** Browser-only transport. No Bun APIs or dependencies. Each tab owns its socket. */
export type Role = "observer" | "controller" | "approver" | "admin";
export interface EventParams {
  type: string; seq: number; session_id?: string; branch_generation?: number;
  turn_id?: number; text?: string; prompt?: string; client_op_id?: string;
  [key: string]: unknown;
}
export interface Transcript {
  session_id: string; branch_generation: number; before_cursor?: string | null;
  messages: {role: string; content: string; display?: unknown; duration_ms?: number; call_id?: string}[];
}
export type QueueMethod = "turn/send" | "turn/inject" | "turn/interrupt" | "queue/edit" | "queue/remove" | "queue/hold" | "queue/resume";
export type QueueMode = "steer" | "follow_up";
export interface QueueView {
  items: {id: number; text: string; mode: QueueMode; client_op_id: string}[];
  version: number;
  paused: boolean;
  held_version: number;
  interrupted_turn_id: number;
}
export type QueueReceipt = {state: "unknown"} | {
  state: "queued" | "applied" | "removed" | "rejected" | "committed";
  item_id: number; turn_id: number; branch_generation: number;
};
export interface Snapshot extends Transcript {
  snapshot_at_seq: number; running: boolean; active_turn_id: number;
  live_events: EventParams[]; live_truncated: boolean;
  pending_questions: EventParams[]; pending_approvals: {approval_id: number; session_id?: string}[];
  queue: QueueView;
}
export type Opened = Snapshot & { handle: string; role: Role };
type Params = Record<string, unknown>;
type Target = {handle: string; root_session_id: string; root_generation: number};
type Pending = {resolve: (x: any) => void; reject: (e: Error) => void; timer: ReturnType<typeof setTimeout>};

export class RpcError extends Error {
  constructor(readonly code: number, message: string) { super(message); }
}

/** No implicit retry of writes. Reconnect with the previous session_id and
 * replace the view with the returned snapshot before applying new events. */
export class ZbitClient {
  private readonly pending = new Map<number, Pending>();
  private id = 0;
  private seq = 0;
  private target?: Target;
  onEvent?: (event: EventParams) => void;
  onDisconnect?: () => void;

  static async connect(url: string, token: string, makeSocket = (url: string, protocols: string[]) => new WebSocket(url, protocols)) {
    const ws = makeSocket(url, ["zbit.v1", "token." + token]);
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => { ws.close(); fail(); }, 10000);
      const fail = () => { clearTimeout(timer); reject(new Error("Gateway unavailable or access denied")); };
      ws.onopen = () => { clearTimeout(timer); resolve(); };
      ws.onclose = ws.onerror = fail;
    });
    return new ZbitClient(ws);
  }

  private constructor(private readonly socket: WebSocket) {
    socket.onclose = () => {
      for (const p of this.pending.values()) {
        clearTimeout(p.timer);
        p.reject(new Error("Disconnected. Refresh the session before retrying."));
      }
      this.pending.clear();
      this.onDisconnect?.();
    };
    socket.onmessage = e => {
      const msg = JSON.parse(e.data);
      if (msg.method === "event") {
        if (msg.params.seq <= this.seq) return;
        this.seq = msg.params.seq;
        this.onEvent?.(msg.params);
        return;
      }
      const p = this.pending.get(msg.id);
      if (!p) return;
      clearTimeout(p.timer);
      this.pending.delete(msg.id);
      if (msg.error) p.reject(new RpcError(msg.error.code, msg.error.message));
      else p.resolve(msg.result);
    };
  }

  close() { this.socket.close(); }

  async open(session_id?: string): Promise<Opened> {
    const view = await this.call<Opened>("session/open", {session_id});
    this.target = {handle: view.handle, root_session_id: view.session_id, root_generation: view.branch_generation};
    this.seq = view.snapshot_at_seq;
    return view;
  }

  async refresh(): Promise<Snapshot> {
    const view = await this.call<Snapshot>("session/snapshot");
    if (this.target) this.target.root_generation = view.branch_generation;
    this.seq = Math.max(view.snapshot_at_seq, this.seq);
    return view;
  }

  send(prompt: string, operationId: string = crypto.randomUUID()) {
    return this.write<{accepted: boolean}>("turn/send", {prompt}, operationId);
  }

  /** Query an ambiguous write before retrying. Unknown is not proof of non-delivery. */
  receipt(method: QueueMethod, operationId: string) {
    return this.call<QueueReceipt>("queue/receipt", {method, operation_id: operationId});
  }

  queue() { return this.call<QueueView>("queue/list"); }

  inject(text: string, mode: QueueMode, expectedTurn?: number, operationId?: string) {
    return this.write<{accepted: boolean; mode: QueueMode}>("turn/inject",
      expectedTurn === undefined ? {text, mode} : {text, mode, expected_turn: expectedTurn}, operationId);
  }

  editQueue(id: number, version: number, change: {text?: string; mode?: QueueMode}, operationId?: string) {
    return this.write<QueueView>("queue/edit", {...change, id, expected_version: version}, operationId);
  }

  removeQueued(id: number, version: number, operationId?: string) {
    return this.write<QueueView>("queue/remove", {id, expected_version: version}, operationId);
  }

  holdQueue(version: number, expectedTurn: number, operationId?: string) {
    return this.write<QueueView>("queue/hold", {expected_version: version, expected_turn: expectedTurn}, operationId);
  }

  releaseQueue(version: number, heldVersion: number, operationId?: string) {
    return this.write<QueueView>("queue/resume", {expected_version: version, expected_hold: heldVersion}, operationId);
  }

  resumeQueue(version: number, operationId?: string) {
    return this.write<QueueView>("queue/resume", {expected_version: version}, operationId);
  }

  /** Recover an event range within a single worker. Bound it to the
   * subscription cut so a busy stream cannot make inspection run forever.
   * Live delivery continues independently, deduplicate by seq when merging. */
  async *replay(from_seq: number): AsyncGenerator<EventParams> {
    const sub = await this.call<{sub_id: number; snapshot_at_seq: number}>("session/subscribe", {from_seq});
    try {
      let cursor = from_seq;
      while (cursor < sub.snapshot_at_seq) {
        const page = await this.call<{cursor:number; events:{seq:number; payload:{params:EventParams}}[]}>(
          "session/catch_up", {sub_id:sub.sub_id, limit:32});
        if (page.cursor <= cursor) throw new RpcError(-32010, "Refresh the snapshot");
        for (const event of page.events) {
          if (event.seq > sub.snapshot_at_seq) return;
          yield event.payload.params;
        }
        cursor = page.cursor;
      }
    } finally {
      await this.call("session/unsubscribe", {sub_id:sub.sub_id}).catch(() => {});
    }
  }

  /** One page at a time. Older pages precede the previous page. */
  async *exportPages(): AsyncGenerator<Transcript> {
    if (!this.target) throw new Error("Open a session before exporting");
    const branch_generation = this.target.root_generation;
    let cursor: string | null | undefined;
    do {
      const page: Transcript = await this.call<Transcript>("session/export", {cursor, branch_generation});
      yield page;
      cursor = page.before_cursor;
    } while (cursor);
  }

  write<T = Params>(method: string, params: Params = {}, operationId: string = crypto.randomUUID()) {
    if (!this.target) throw new Error("Open a session before writing");
    return this.call<T>(method, {...params, ...this.target, client_op_id: operationId});
  }

  async call<T = Params>(method: string, params: Params = {}): Promise<T> {
    if (this.socket.readyState !== WebSocket.OPEN) throw new Error("Disconnected");
    const id = ++this.id;
    const frame = JSON.stringify({jsonrpc: "2.0", method, params, id});
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error("RPC timeout. Operation status unknown."));
      }, 60000);
      this.pending.set(id, {resolve, reject, timer});
      try { this.socket.send(frame); }
      catch (err) { clearTimeout(timer); this.pending.delete(id); reject(err); }
    });
  }
}
