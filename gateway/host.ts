import { createHash } from "node:crypto";
import { execFile, spawn } from "node:child_process";
import { createServer, type Server } from "node:net";
import { chmodSync, mkdtempSync, rmdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { authorize, Fault, type Grant, metadata, namePattern, requireThat } from "./access";

type Data = Record<string, any>;
type Listener = { event: (message: Data) => void; close: () => void };
type Pending = { resolve: (result: Data) => void; reject: (err: Error) => void };
export const maxFrame = 16 * 1024 * 1024;
const success = (id: number, result: unknown) => ({ jsonrpc: "2.0", id, result });
export function failure(id: number, err: unknown) {
  const { code, message } = err instanceof Fault ? err : new Fault(-32603, "Gateway operation failed");
  return { jsonrpc: "2.0", id, error: { code, message } };
}

export type Options = {
  binary: string; tools: "core" | "full" | "minimal"; state: string;
  roots: Map<string, string>; limit: number; sockets: boolean;
};

// A process owns exactly one root WAL for its entire lifetime. Only this
// class touches stdio. A peer leaving never closes the child or locks.
class Worker {
  readonly handle = crypto.randomUUID();
  readonly listeners = new Set<Listener>();
  readonly pending = new Map<number, Pending>();
  readonly child;
  readonly exited: Promise<void>;
  private seq = 0;
  private closed = false;
  private server?: Server;
  socket?: string;
  id = "";

  constructor(readonly opts: Options, readonly workspace: string, readonly root: string, readonly onExit: () => void) {
    const proc = this.child = spawn(opts.binary, ["rpc", "-C", root, "--tools", opts.tools], {
      cwd: root, stdio: ["pipe", "pipe", "ignore"],
    });
    this.exited = new Promise(resolve => {
      proc.once("close", () => {
        this.stop();
        this.onExit();
        resolve();
      });
    });
    proc.once("error", () => this.stop());
    proc.stdin.on("error", () => this.stop());
    proc.stdout.on("error", () => this.stop());
    proc.stdout.setEncoding("utf8");
    let buffer = "";
    proc.stdout.on("data", (chunk: string) => {
      if (this.closed) return;
      buffer += chunk;
      let start = 0;
      for (;;) {
        const end = buffer.indexOf("\n", start);
        if (end < 0) break;
        const frame = buffer.slice(start, end);
        start = end + 1;
        if (Buffer.byteLength(frame) > maxFrame) return this.stop();
        try { this.receive(JSON.parse(frame)); } catch { return this.stop(); }
      }
      buffer = buffer.slice(start);
      if (buffer.length > maxFrame) this.stop();
    });
  }

  private receive(frame: Data) {
    if (frame.method === "event") {
      for (const peer of this.listeners) peer.event(frame);
      return;
    }
    const task = this.pending.get(frame.id);
    if (!task) return;
    this.pending.delete(frame.id);
    if (frame.error) task.reject(new Fault(frame.error.code, frame.error.message));
    else task.resolve(frame.result);
  }

  get available() { return !this.closed && this.id.length > 0; }

  async call(method: string, params: Data = {}): Promise<Data> {
    requireThat(!this.closed, "Session process stopped", -32008);
    requireThat(this.pending.size < 128 && this.child.stdin.writableLength < maxFrame, "RPC busy", -32011);
    const id = ++this.seq;
    const frame = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
    requireThat(Buffer.byteLength(frame) <= maxFrame, "Frame too large");
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      try { this.child.stdin.write(frame); }
      catch { this.stop(); }
    });
  }

  async init(session?: string) {
    await this.call("initialize", { capabilities: { session_tree: true } });
    if (session) {
      // The core also supports fuzzy titles and arbitrary WAL paths. Never
      // expose those resolution modes to a network peer.
      requireThat(namePattern.test(session), "Invalid session");
      const resumed = await this.call("session/resume", { session_id: session, exact_id: true }).catch((err: unknown) => {
        if (err instanceof Fault && err.message === "session not found") {
          throw new Fault(-32602, "Unknown session");
        }
        throw err;
      });
      requireThat(resumed.session_id === session, "Session identity changed", -32010);
    }
    const sid = (await this.call("session/snapshot")).session_id;
    if (this.opts.sockets) await this.listen();
    requireThat(!this.closed, "Session stopped", -32008);
    this.id = sid;
  }

  private async listen() {
    const dir = mkdtempSync(join(tmpdir(), "zbit-"));
    chmodSync(dir, 0o700);
    const path = join(dir, "rpc.sock");
    const server = this.server = createServer(client => {
      const send = (frame: Data) => {
        if (client.destroyed) return;
        if (client.writableLength > maxFrame) return void client.destroy();
        client.write(JSON.stringify(frame) + "\n");
      };
      client.on("error", () => client.destroy());
      client.setEncoding("utf8");
      let synced = false;
      let generation = 0;
      let backlog: Data[] = [];
      let buffered = 0;
      const peer: Listener = {
        close: () => client.destroy(),
        event: frame => {
          if (synced) send(frame);
          else if (backlog.length >= 512 || (buffered += Buffer.byteLength(JSON.stringify(frame))) > maxFrame) client.destroy();
          else backlog.push(frame);
        },
      };
      this.listeners.add(peer);
      client.once("close", () => this.listeners.delete(peer));
      let buffer = "";
      const request = async ({method, params = {}, id}: Data) => {
        try {
          if (method === "session/close") return void client.end();
          if (method === "session/subscribe") {
            const snap = await this.call("session/snapshot");
            generation = snap.branch_generation;
            const {live_events, pending_questions, ...base} = snap;
            send(success(id, base));
            for (const p of [...live_events.filter((e: Data) => !["approval_required","approval_resolved","question_required","question_resolved"].includes(e.type)), ...pending_questions]) {
              send({ jsonrpc: "2.0", method: "event", params: p });
            }
            for (const frame of backlog) if (frame.params.seq > snap.snapshot_at_seq) send(frame);
            backlog = [];
            synced = true;
            return;
          }
          requireThat(!["session/new", "session/resume", "session/catch_up", "session/unsubscribe"].includes(method), "Socket bound to one session", -32003);
          if (method === "initialize") return send(success(id, { protocol_version: 1, capabilities: {session_tree: true} }));
          const result = await this.call(method, { ...params, root_session_id: this.id, root_generation: generation });
          if (method === "session/rewind" && result.ok) generation = result.branch_generation;
          send(success(id, result));
        } catch (err) { send(failure(id, err)); }
      };
      let chain = Promise.resolve();
      let count = 0;
      client.on("data", chunk => {
        buffer += chunk;
        while (buffer.includes("\n")) {
          const index = buffer.indexOf("\n");
          if (index > maxFrame || ++count > 64) return client.destroy();
          const line = buffer.slice(0, index);
          buffer = buffer.slice(index + 1);
          chain = chain.then(async () => { count--; if (!client.destroyed) await request(JSON.parse(line)); })
            .catch(() => { client.destroy(); });
        }
        if (buffer.length > maxFrame) client.destroy();
      });
    });
    server.once("close", () => { try { rmdirSync(dir); } catch {} });
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(path, () => { chmodSync(path, 0o600); this.socket = path; resolve(); });
    });
  }

  stop() {
    if (this.closed) return;
    this.closed = true;
    this.server?.close();
    this.child.stdin.end();
    for (const peer of this.listeners) peer.close();
    for (const p of this.pending.values()) p.reject(new Fault(-32008, "Session process stopped"));
    this.pending.clear();
  }
}

export class Pool {
  private workers = new Map<string, Worker>();
  private loading = new Map<string, Promise<Worker>>();
  private listings = new Map<string, Promise<Data[]>>();
  private stopped = false;
  constructor(readonly opts: Options) {}

  active(grant: Grant) {
    return [...this.workers.values()].filter(w => w.available && w.workspace === grant.workspace &&
      (!grant.session || w.id === grant.session));
  }

  // Listing before the first connection must not create an empty WAL.
  async list(workspace: string) {
    const existing = this.listings.get(workspace);
    if (existing) return existing;
    const result = promisify(execFile)(this.opts.binary, ["session", "list", "--workspace", "--json"],
      {cwd: this.opts.roots.get(workspace), timeout: 10000, maxBuffer: maxFrame})
      .then(({stdout}) => JSON.parse(stdout).sessions as Data[])
      .finally(() => this.listings.delete(workspace));
    this.listings.set(workspace, result);
    return result;
  }

  async open(grant: Grant, id?: string): Promise<Worker> {
    requireThat(!this.stopped, "Gateway shutting down", -32008);
    const root = this.opts.roots.get(grant.workspace);
    requireThat(root && (!grant.session || grant.session === id), "Unknown workspace or session", -32003);
    requireThat(id === undefined || typeof id === "string" && namePattern.test(id), "Invalid session ID");
    const current = this.active(grant).find(w => w.id === id);
    if (current) return current;
    requireThat(grant.role === "controller" || grant.role === "admin", "Session is not active", -32003);
    const key = grant.workspace + "/" + (id || crypto.randomUUID());
    if (this.loading.has(key)) return this.loading.get(key)!;
    requireThat(this.workers.size < this.opts.limit, "Active session limit", -32011);
    const worker = new Worker(this.opts, grant.workspace, root, () => this.workers.delete(worker.handle));
    this.workers.set(worker.handle, worker);
    const ready = worker.init(id).then(() => worker).catch(async err => {
      worker.stop();
      await worker.exited;
      throw err;
    })
      .finally(() => this.loading.delete(key));
    this.loading.set(key, ready);
    return ready;
  }

  async stop() {
    this.stopped = true;
    const workers = [...this.workers.values()];
    for (const worker of workers) worker.stop();
    // Only child exit guarantees that the old process no longer owns the WAL.
    await Promise.allSettled([...workers.map(w => w.exited), ...this.loading.values(), ...this.listings.values()]);
  }
}

async function gitStatus(root: string) {
  const { stdout } = await promisify(execFile)("git", [
    "--no-optional-locks", "-c", "core.fsmonitor=false", "status", "--porcelain=v1",
    "--ignore-submodules=all", "--no-renames", "--untracked-files=normal", "-z",
  ], { cwd: root, env: { PATH: process.env.PATH, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_CEILING_DIRECTORIES: join(root, "..") }, timeout: 5000, maxBuffer: 1024 * 1024 });
  return { changes: stdout.split("\0").filter(Boolean).map(line => ({ status: line.slice(0, 2), path: line.slice(3) })) };
}

export class Peer implements Listener {
  private worker?: Worker;
  private subscribed?: number;
  private opening = false;
  private ready = false;
  private backlog: Data[] = [];
  private buffered = 0;
  private closed = false;
  private count = 0;

  constructor(readonly pool: Pool, readonly grant: Grant, readonly send: (frame: Data) => void,
    readonly close: () => void, readonly principal: string) {}

  detach() {
    if (this.closed) return;
    this.closed = true;
    this.worker?.listeners.delete(this);
    if (this.subscribed && this.subscribed > 0) void this.worker?.call("session/unsubscribe", {sub_id: this.subscribed}).catch(() => {});
    this.backlog = [];
  }

  event(frame: Data) {
    if (this.ready) this.send(frame);
    else if (this.backlog.length >= 512 || (this.buffered += Buffer.byteLength(JSON.stringify(frame))) > maxFrame) this.close();
    else this.backlog.push(frame);
  }

  async message(raw: string) {
    if (this.closed) return;
    let id = 0;
    if (++this.count > 32) { this.count--; return this.close(); }
    try {
      const req = JSON.parse(raw);
      requireThat(req?.jsonrpc === "2.0" && Number.isSafeInteger(req.id) && typeof req.method === "string", "Invalid RPC");
      id = req.id;
      const params = req.params ?? {};
      requireThat(typeof params === "object" && !Array.isArray(params), "Invalid parameters");
      const result = await this.dispatch(req.method, params);
      if (this.closed) return;
      this.send(success(id, result));
      if (req.method === "session/open") {
        this.ready = true;
        for (const frame of this.backlog) if (frame.params.seq > result.snapshot_at_seq) this.send(frame);
        this.backlog = [];
      }
    } catch (err) {
      if (!this.closed) this.send(failure(id, err instanceof SyntaxError ? new Fault(-32700, "Invalid JSON") : err));
    } finally { this.count--; }
  }

  private async dispatch(method: string, p: Data): Promise<Data> {
    const grant = this.grant;
    const opts = this.pool.opts;
    if (method === "initialize") return {
      protocol_version: 1, schema_ver: 1, role: grant.role, workspace: grant.workspace,
      session_id: grant.session, tools: opts.tools, max_frame_bytes: maxFrame,
      capabilities: {session_tree: true, session_snapshot: true, jobs_tail: true, queue: true, durable_queue: true, target_guard: true},
    };
    if (method === "workspace/list") return { workspaces: [grant.workspace], role: grant.role };
    if (method === "session/active") return { sessions: this.pool.active(grant).map(w =>
      ({ session_id: w.id, ...(!grant.session && grant.role === "admin" ? { socket: w.socket } : {}) })) };
    if (method === "session/open") {
      requireThat(!Object.hasOwn(p, "path") && !Object.hasOwn(p, "workspace"), "Only an exact session ID is allowed");
      requireThat(!this.worker && !this.opening, "Already attached or opening", -32011);
      this.opening = true;
      try {
        const worker = await this.pool.open(grant, p.session_id);
        requireThat(!this.closed, "Detached");
        this.worker = worker;
        worker.listeners.add(this);
        const snap = await worker.call("session/snapshot");
        return { ...snap, handle: worker.handle, role: grant.role };
      } catch (err) {
        this.worker?.listeners.delete(this);
        this.worker = undefined;
        this.backlog = [];
        this.buffered = 0;
        throw err;
      } finally { this.opening = false; }
    }
    const w = this.worker;
    if (method === "session/list") {
      requireThat(!grant.session, "Session scoped credential", -32003);
      const root = opts.roots.get(grant.workspace)!;
      const items: Data[] = w ? (await w.call("session/list")).sessions : await this.pool.list(grant.workspace);
      const q = String(p.query ?? "").toLowerCase();
      const sessions = items.map(({path, ...item}) => ({...item, ...metadata(opts.state, root, item.id)} as Data))
        .filter(item => Boolean(item.archived) === (p.archived === true) &&
          (!q || item.title.toLowerCase().includes(q) || item.id.includes(q)));
      const start = p.offset ?? 0, limit = p.limit ?? 50;
      requireThat(Number.isSafeInteger(start) && start >= 0 && Number.isSafeInteger(limit) && limit > 0 && limit <= 500, "Invalid page");
      return { sessions: sessions.slice(start, start + limit), total: sessions.length, has_more: start + limit < sessions.length };
    }
    requireThat(w && this.ready, "Open a session first");
    const write = authorize(grant, method, p);
    if (write) {
      requireThat(p.handle === w.handle && p.root_session_id === w.id && Number.isSafeInteger(p.root_generation),
        "Missing or stale session target", -32010);
    }
    if (method === "workspace/status") return gitStatus(w.root);
    if (method === "approval/respond" || method === "question/respond" || method === "turn/interrupt") {
      requireThat(p.session_id === undefined || typeof p.session_id === "string", "Invalid target");
      for (const value of [p.branch_generation, p.generation]) {
        requireThat(value === undefined || Number.isSafeInteger(value) && value >= 0, "Invalid generation");
      }
      if (p.session_id && p.session_id !== w.id) requireThat(p.branch_generation !== undefined, "Missing child generation");
    }
    if (method === "approval/respond") {
      requireThat(Number.isSafeInteger(p.approval_id) && ["allow_once","allow_session","deny"].includes(p.decision),
        "Expected approval ID and decision");
    }
    if (method === "question/respond") {
      requireThat(typeof p.question_id === "string" && p.question_id && (p.cancelled === true || typeof p.answer === "string"),
        "Expected question ID and answer or cancellation");
    }
    if (method === "session/rewind") {
      requireThat([p.turn_idx, p.restore_seq].filter(x => x !== undefined).length === 1 &&
        Number.isSafeInteger(p.turn_idx ?? p.restore_seq) && (p.turn_idx ?? p.restore_seq) >= 0, "Expected a rewind target");
    }
    if (method === "turn/send" || method === "turn/inject" || (method === "queue/edit" && p.text !== undefined)) {
      const text = method === "turn/send" ? p.prompt : p.text;
      requireThat(typeof text === "string" && Buffer.byteLength(text) <= 256 * 1024, "Invalid message or too large");
    }
    if (method === "session/rename" || method === "session/archive") {
      requireThat(p.root_generation === (await w.call("initialize")).branch_generation, "Stale generation", -32010);
      if (method === "session/archive") {
        requireThat(typeof p.archived === "boolean", "Expected archived flag");
        return metadata(opts.state, w.root, w.id, {archived: p.archived});
      }
      requireThat(typeof p.title === "string" && p.title.trim() && p.title.length <= 256, "Expected title");
      return metadata(opts.state, w.root, w.id, {title: p.title.trim()});
    }
    if (method === "session/stop") {
      const snap = await w.call("session/snapshot");
      requireThat(snap.branch_generation === p.root_generation, "Stale generation", -32010);
      requireThat(!snap.running && !snap.queue.items.length, "Session busy", -32011);
      return w.call("session/close", {root_session_id: w.id, root_generation: p.root_generation, if_idle: true});
    }
    if (method === "session/export") {
      const page = await w.call("session/messages", { cursor: p.cursor, session_id: w.id, branch_generation: p.branch_generation, limit_turns: 200 });
      return { ...page, format: "zbit-transcript-v1" };
    }
    if (method === "session/subscribe") {
      requireThat(!this.subscribed, "Already subscribed");
      this.subscribed = -1;
      try {
        const result = await w.call(method, { from_seq: p.from_seq });
        this.subscribed = result.sub_id;
        if (this.closed) await w.call("session/unsubscribe", {sub_id: result.sub_id});
        return result;
      } catch (err) { this.subscribed = undefined; throw err; }
    }
    if (method === "session/catch_up" || method === "session/unsubscribe") {
      requireThat(this.subscribed && this.subscribed > 0 && p.sub_id === this.subscribed, "Unknown subscription");
      if (method === "session/unsubscribe") this.subscribed = undefined;
    }
    if (method === "model/select") {
      p.persist = false;
      if (grant.role !== "admin") p.verify = false;
    }
    if (method === "session/messages" && (p.cursor || p.session_id && p.session_id !== w.id)) {
      const children = (await w.call("session/children")).children;
      const allowed = new Set([w.id, ...children.map((c: Data) => c.session_id)]);
      p.session_id ??= w.id;
      requireThat(allowed.has(p.session_id), "Unknown child");
    }
    requireThat(!this.closed, "Detached");
    const scopeOperation = (name: string, id: unknown) => {
      requireThat(typeof id === "string" && namePattern.test(id), "Invalid operation ID");
      const prefix = createHash("sha256").update(this.principal + "\0" + name).digest("hex").slice(0, 24);
      return prefix + "." + id;
    };
    if (method === "queue/receipt") {
      requireThat(["turn/send","turn/inject","turn/interrupt","queue/edit","queue/remove","queue/hold","queue/resume"].includes(p.method), "Invalid receipt method");
      p.operation_id = scopeOperation(p.method, p.operation_id);
    }
    if (!write) delete p.client_op_id;
    else if (p.client_op_id !== undefined) p.client_op_id = scopeOperation(method, p.client_op_id);
    return w.call(method, p);
  }
}
