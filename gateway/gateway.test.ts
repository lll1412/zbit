import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { issue, privateDirectory, revoke, type Grant } from "./access";
import { ZbitClient, type EventParams } from "../sdk/typescript/client";
import { start } from "./main";

const tmp = mkdtempSync(join(tmpdir(), "zbit-gateway-"));
let state: string, root: string, origin: string, url: string, admin: string;
let opts: Parameters<typeof start>[0];
let server: Pick<ReturnType<typeof start>, "port" | "stop">;
const env = {...process.env};
let requests = 0;
let finish = () => {};
const mock = Bun.serve({
  hostname: "127.0.0.1", port: 0,
  async fetch(req) {
    if (req.method !== "POST") return Response.json({data: []});
    const body = await req.text();
    requests++;
    const messages = JSON.parse(body).messages;
    if (messages.at(-1).content === "request-file-write") {
      const tool_calls = [{index:0, id:"write1", type:"function", function:{name:"write",
        arguments: JSON.stringify({path:"approved.txt", content:"test"})}}];
      return new Response("data: " + JSON.stringify({choices:[{index:0, delta:{tool_calls}, finish_reason:"tool_calls"}]}) +
        "\n\ndata: [DONE]\n\n", {headers:{"Content-Type":"text/event-stream"}});
    }
    const stream = new ReadableStream({
      start(c) {
        const text = (content: string) => c.enqueue(new TextEncoder().encode("data: " + JSON.stringify({
          choices: [{index: 0, delta: {content}, finish_reason: null}],
        }) + "\n\n"));
        text(body.includes("terminal-prompt") ? "terminal-reply" : "web-reply");
        finish = () => {
          c.enqueue(new TextEncoder().encode("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"));
          c.close();
        };
        if (!body.includes("web-prompt") || body.includes("terminal-prompt")) finish();
      },
    });
    return new Response(stream, {headers: {"Content-Type": "text/event-stream"}});
  },
});
beforeEach(() => {
  requests = 0;
  const dir = mkdtempSync(join(tmp, "case-"));
  state = join(dir, "state");
  root = join(dir, "work");
  const alt = join(dir, "second");
  const home = join(dir, "home");
  privateDirectory(state);
  for (const path of [root, alt, home]) mkdirSync(path);
  execFileSync("git", ["init", "--quiet", root]);
  writeFileSync(join(root, "hello.txt"), "你好");
  Object.assign(process.env, {
    HOME: home, ZBIT_CONFIG_DIR: join(dir, "config"), ZBIT_PERMISSION_MODE: "ask",
    ZBIT_ENDPOINT: "http://127.0.0.1:" + mock.port + "/v1",
  });
  opts = {
    host: "127.0.0.1", port: 0, state, roots: new Map([["one", root], ["two", alt]]),
    binary: resolve(import.meta.dir, "../zig-out/bin/zbit"), tools: "core", sockets: true, limit: 5,
  };
  server = start(opts);
  origin = "http://127.0.0.1:" + server.port;
  url = origin.replace("http:", "ws:") + "/ws";
  admin = credential("owner", {role: "admin", workspace: "one"});
});

const clients: ZbitClient[] = [];
function credential(name: string, grant: Grant) {
  return JSON.parse(readFileSync(issue(state, name, grant), "utf8")).token as string;
}
async function connect(token = admin, source = origin) {
  const client = await ZbitClient.connect(url, token, (url, protocols) =>
    new WebSocket(url, {headers: {Origin: source, "Sec-WebSocket-Protocol": protocols.join(", ")}}));
  clients.push(client);
  return client;
}
async function until(condition: () => boolean) {
  for (let i = 0; i < 250; i++) {
    if (condition()) return;
    await Bun.sleep(20);
  }
  throw new Error("Timed out waiting for event");
}

afterEach(async () => {
  for (const c of clients.splice(0)) c.close();
  await server.stop();
});

afterAll(async () => {
  await mock.stop(true);
  for (const key of ["HOME","ZBIT_CONFIG_DIR","ZBIT_PERMISSION_MODE","ZBIT_ENDPOINT"]) {
    if (env[key] === undefined) delete process.env[key]; else process.env[key] = env[key];
  }
  rmSync(tmp, {recursive: true, force: true});
});

test("strict handshake, state permissions, TLS requirement and method boundary", async () => {
  expect(() => start({...opts, host: "0.0.0.0"})).toThrow("TLS");
  expect(statSync(join(state, "owner.token")).mode & 0o777).toBe(0o600);
  expect((await fetch(origin + "/health")).status).toBe(200);
  expect((await fetch(origin + "/health", {headers: {Host: "wrong.test"}})).status).toBe(403);
  await expect(connect("bogus")).rejects.toThrow();
  await expect(connect(admin, "http://wrong.test")).rejects.toThrow();
  const c = await connect();
  expect(await c.call("initialize")).toMatchObject({role:"admin", capabilities:{target_guard:true}});
  expect(await c.call("workspace/list")).toEqual({workspaces: ["one"], role: "admin"});
  await expect(c.call("session/open", {path:"unknown"})).rejects.toMatchObject({code:-32602});
  expect(await c.call("session/list")).toMatchObject({total:0});
  expect(await c.call("session/active")).toEqual({sessions:[]});
  const [listing, snap] = await Promise.all([c.call("session/list"), c.open()]);
  expect(listing.sessions).toBeArray();
  expect(snap.session_id).toBeTruthy();
  for (const method of ["session/resume", "session/new", "provider/set", "config/set", "session/close"]) {
    await expect(c.write(method)).rejects.toMatchObject({code: -32003});
  }
  expect(await c.call("workspace/read", {path: "hello.txt"})).toMatchObject({text: "你好"});
  expect(await c.call("workspace/status")).toEqual({changes: [{status:"??", path:"hello.txt"}]});
  await expect(c.call("turn/send", {prompt:"oops"})).rejects.toMatchObject({code:-32010});
  await expect(c.call("turn/send", {prompt:"oops", handle:snap.handle, root_session_id:snap.session_id, root_generation:9})).rejects.toMatchObject({code:-32010});
  expect(requests).toBe(0);
  expect(await c.write("session/stop")).toMatchObject({closing:true});
});

test("refresh mid-stream, tabs, RPC receipts, scoped roles, terminal, fork and restart", async () => {
  const c = await connect();
  const first = await c.open();
  const sid = first.session_id;
  const events: EventParams[] = [];
  c.onEvent = e => events.push(e);
  expect(await c.send("web-prompt", "original")).toEqual({accepted:true});
  await until(() => events.some(e => e.type === "text_delta"));
  await expect(c.write("session/stop")).rejects.toMatchObject({code:-32011});
  const reader = await connect(credential("reader", {workspace: "one", session:sid, role:"observer"}));
  await expect(reader.open("invalid")).rejects.toMatchObject({code:-32003});
  const snap = await reader.open(sid);
  expect(snap.live_events.map(e => e.type)).toContain("turn_started");
  expect(snap.live_events.at(-1)?.text).toBe("web-reply");
  await expect(reader.send("oops")).rejects.toMatchObject({code:-32003});
  await expect(reader.call("session/list")).rejects.toMatchObject({code:-32003});
  await expect(reader.call("workspace/read", {path:"hello.txt"})).rejects.toMatchObject({code:-32003});
  const sub = await reader.call("session/subscribe", {from_seq: snap.snapshot_at_seq});
  const again = await connect();
  c.close();
  expect((await again.open(sid)).handle).toBe(first.handle);
  expect(await again.send("web-prompt", "original")).toEqual({accepted:true});
  const replay: EventParams[] = [];
  again.onEvent = e => replay.push(e);
  finish();
  await until(() => replay.some(e => e.type === "done"));
  expect(requests).toBe(1);
  expect(replay.every(e => e.seq > snap.snapshot_at_seq)).toBe(true);
  const caught = await reader.call<{events: EventParams[]}>("session/catch_up", {sub_id:sub.sub_id});
  expect(caught.events.map(e => e.seq)).toEqual(replay.map(e => e.seq));
  await reader.call("session/unsubscribe", {sub_id:sub.sub_id});
  const history = [];
  for await (const event of reader.replay(snap.snapshot_at_seq)) history.push(event.seq);
  expect(history).toEqual(replay.map(e => e.seq));
  let revoked = false;
  reader.onDisconnect = () => revoked = true;
  revoke(state, "reader");
  await until(() => revoked);

  const active = await again.call<{sessions:{session_id:string; socket:string}[]}>("session/active");
  const socket = active.sessions.find(s => s.session_id === sid)!.socket;
  expect(statSync(socket).mode & 0o777).toBe(0o600);
  const pty = Bun.spawn(["python3", "-B", resolve(import.meta.dir, "attach_test.py"), socket],
    {cwd: root, stdout: "ignore", stderr: "pipe"});
  const error = await new Response(pty.stderr).text();
  if (await pty.exited !== 0) throw new Error(error);
  expect(replay.some(e => e.prompt === "terminal-prompt")).toBe(true);
  const complete = await again.refresh();
  expect(complete.messages.at(-1)?.content).toContain("terminal-reply");
  await again.write("session/rename", {title:"title"});
  await again.write("session/archive", {archived:true});
  expect(await again.call("session/list", {archived:true, query:"title"})).toMatchObject({total:1});
  expect(await again.call("session/export")).toMatchObject({format:"zbit-transcript-v1", messages:complete.messages});
  const pages = [];
  for await (const page of again.exportPages()) pages.push(page);
  expect(pages).toHaveLength(1);
  expect(pages[0].messages).toEqual(complete.messages);
  const fork = await again.write<{session_id:string}>("session/fork");
  const other = await connect();
  const copy = await other.open(fork.session_id);
  expect(copy.messages).toEqual(complete.messages);
  expect(await other.receipt("turn/send", "original")).toEqual({state:"unknown"});
  const isolated = await connect(credential("second", {role:"controller", workspace:"two"}));
  await expect(isolated.open(sid)).rejects.toMatchObject({code:-32602});
  expect((await isolated.open()).messages).toEqual([]);
  await expect(isolated.call("workspace/read", {path:"hello.txt"})).rejects.toMatchObject({code:-32602});
  await expect(isolated.write("approval/respond")).rejects.toMatchObject({code:-32003});
  const closed = asyncClosed(again);
  await again.write("session/stop");
  await until(() => replay.length > 0 && requests === 2);
  const resumed = await connect();
  await until(closed);
  expect(await resumed.call("session/list", {archived:true, query:"title"})).toMatchObject({total:1});
  const restored = await resumed.open(sid);
  expect(restored.handle).not.toBe(first.handle);
  expect(restored.messages).toEqual(complete.messages);
  await expect(resumed.call("turn/send", {handle:first.handle, root_generation:0, root_session_id:sid, prompt:"oops"})).rejects.toMatchObject({code:-32010});
}, 25000);

test("session-scoped approver resolves one real tool approval across tabs", async () => {
  const owner = await connect();
  const {session_id} = await owner.open();
  const events: EventParams[] = [];
  owner.onEvent = e => events.push(e);
  await owner.send("request-file-write");
  await until(() => events.some(e => e.type === "approval_required"));
  const approver = await connect(credential("reviewer", {role:"approver", session:session_id, workspace:"one"}));
  const view = await approver.open(session_id);
  expect(view.pending_approvals.length).toBe(1);
  await expect(approver.send("incorrect")).rejects.toMatchObject({code:-32003});
  const {approval_id} = view.pending_approvals[0];
  expect(await approver.write("approval/respond", {approval_id, decision:"allow_once"})).toMatchObject({session_resolved:true});
  await until(() => events.some(e => e.type === "done"));
  expect(events.filter(e => e.type === "approval_resolved")).toHaveLength(1);
  expect((await owner.refresh()).pending_approvals).toEqual([]);
  expect(readFileSync(join(root,"approved.txt"),"utf8")).toBe("test");
  const initial = await owner.refresh();
  await owner.write("session/rewind", {turn_idx:0});
  await expect(owner.send("stale")).rejects.toMatchObject({code:-32010});
  const rewind = await owner.refresh();
  expect(rewind.branch_generation).toBeGreaterThan(initial.branch_generation);
  expect(rewind.messages).toEqual([]);
}, 10000);

test("simultaneous resume shares one worker and shutdown releases the socket and WAL", async () => {
  const host = start({...opts, limit:1});
  const open = (port: number) => ZbitClient.connect("ws://127.0.0.1:" + port + "/ws", admin,
    (endpoint, protocols) => new WebSocket(endpoint, {
      headers: {Origin:"http://127.0.0.1:" + port, "Sec-WebSocket-Protocol": protocols.join(", ")},
    }));
  let sid: string;
  let socket: string;
  try {
    const client = await open(host.port);
    sid = (await client.open()).session_id;
    socket = (await client.call<{sessions:{socket:string}[]}>("session/active")).sessions[0].socket;
    const events: EventParams[] = [];
    client.onEvent = e => events.push(e);
    await client.send("completed before shutdown");
    await until(() => events.some(e => e.type === "done"));
  } finally { await host.stop(); }
  expect(existsSync(socket)).toBe(false);
  const next = start({...opts, limit:1});
  try {
    const tabs = await Promise.all([open(next.port), open(next.port)]);
    const views = await Promise.all(tabs.map(tab => tab.open(sid)));
    expect(views[0].handle).toBe(views[1].handle);
    expect(views[0].messages[0].content).toBe("completed before shutdown");
    await expect((await open(next.port)).open()).rejects.toMatchObject({code:-32011});
  } finally { await next.stop(); }
}, 15000);

function asyncClosed(c: ZbitClient) {
  let closed = false;
  c.onDisconnect = () => closed = true;
  return () => closed;
}

// Exercise the CLI in its own process, including teardown of in-memory
// receipts, WS connections, Unix sockets and the RPC worker on restart.
async function restartHost() {
  await server.stop();
  const child = Bun.spawn([process.execPath, "--no-env-file", resolve(import.meta.dir, "main.ts"), "serve",
    "--port", "0", "--binary", opts.binary, "--state", state, "--workspace", "one=" + root],
    {cwd:root, stdout:"pipe", stderr:"inherit", env:{
      PATH:process.env.PATH, HOME:process.env.HOME, ZBIT_CONFIG_DIR:process.env.ZBIT_CONFIG_DIR,
      ZBIT_PERMISSION_MODE:process.env.ZBIT_PERMISSION_MODE, ZBIT_ENDPOINT:process.env.ZBIT_ENDPOINT,
    }});
  const stop = async () => {
    child.kill("SIGTERM");
    await child.exited;
  };
  try {
    const {value} = await child.stdout.getReader().read();
    url = new TextDecoder().decode(value).trim();
    expect(url).toMatch(/^ws:\/\/127\.0\.0\.1:\d+\/ws$/);
    origin = new URL(url).origin.replace("ws:", "http:");
    server = {port:Number(new URL(url).port), stop};
  } catch (err) {
    await stop();
    throw err;
  }
}

test("Web queue survives a host restart and a terminal can safely resume it", async () => {
  await restartHost();
  const c = await connect();
  const {session_id} = await c.open();
  const events: EventParams[] = [];
  c.onEvent = e => events.push(e);
  await c.send("web-prompt", "request");
  await until(() => events.some(e => e.type === "text_delta"));
  const turn = (await c.refresh()).active_turn_id;
  await c.inject("held", "follow_up", turn, "inject");
  const initial = await c.queue();
  const id = initial.items[0].id;
  const edited = await c.editQueue(id, initial.version, {text:"terminal-prompt", mode:"steer"}, "edit");
  await expect(c.removeQueued(id, initial.version, "stale")).rejects.toMatchObject({code:-32010});
  expect(await c.receipt("turn/inject", "inject")).toMatchObject({state:"queued", item_id:id});
  expect(await c.receipt("turn/send", "inject")).toEqual({state:"unknown"});
  const reader = await connect(credential("reader", {workspace:"one", session:session_id, role:"observer"}));
  await reader.open(session_id);
  expect(await reader.receipt("turn/inject", "inject")).toEqual({state:"unknown"});
  await expect(reader.resumeQueue(edited.version)).rejects.toMatchObject({code:-32003});

  await restartHost();
  const resumed = await connect();
  const snapshot = await resumed.open(session_id);
  expect(snapshot.queue.paused).toBe(true);
  expect(snapshot.queue.items).toEqual(edited.items);
  expect(await resumed.receipt("turn/send", "request")).toMatchObject({state:"applied", turn_id:turn});
  await resumed.send("web-prompt", "request");
  await resumed.inject("held", "follow_up", turn, "inject");
  await expect(resumed.resumeQueue(snapshot.queue.version)).rejects.toMatchObject({code:-32011});
  expect(requests).toBe(1);

  const active = await resumed.call<{sessions:{socket:string}[]}>("session/active");
  const pty = Bun.spawn(["python3", "-B", resolve(import.meta.dir, "attach_test.py"), active.sessions[0].socket, "queue"],
    {cwd:root, stdout:"ignore", stderr:"pipe"});
  const error = await new Response(pty.stderr).text();
  if (await pty.exited !== 0) throw new Error(error);
  expect((await resumed.queue()).items).toEqual([]);
  expect(await resumed.receipt("turn/inject", "inject")).toMatchObject({state:"applied", item_id:id});
  expect(requests).toBe(2);
}, 25000);

test("review holds a follow-up across turn completion and never releases another client's stop", async () => {
  await restartHost();
  const c = await connect();
  const {session_id} = await c.open();
  const other = await connect();
  await other.open(session_id);
  const events: EventParams[] = [];
  c.onEvent = e => events.push(e);
  const mirrored: EventParams[] = [];
  other.onEvent = e => mirrored.push(e);
  await c.send("web-prompt");
  await until(() => events.some(e => e.type === "text_delta"));
  const turn = (await c.refresh()).active_turn_id;
  await c.inject("held", "follow_up", turn);
  const held = await c.holdQueue((await c.queue()).version, turn, "hold");
  expect(held.held_version).toBe(held.version);
  await expect(other.holdQueue(held.version, turn)).rejects.toMatchObject({code:-32010});
  await until(() => [events, mirrored].every(stream => stream.filter(e => e.type === "queue_changed").length === 2));
  finish();
  await until(() => events.some(e => e.type === "done"));
  expect(await other.queue()).toEqual(held);
  const edited = await c.editQueue(held.items[0].id, held.version, {text:"terminal-prompt"});
  expect(requests).toBe(1);
  await other.write("turn/interrupt");
  const stopped = await c.queue();
  expect(stopped.held_version).toBe(0);
  await expect(c.releaseQueue(stopped.version, edited.held_version)).rejects.toMatchObject({code:-32010});
  expect(requests).toBe(1);
  await other.resumeQueue(stopped.version);
  await until(() => events.filter(e => e.type === "done").length === 2);
  expect(requests).toBe(2);
}, 10000);

test("exact_id session reopen recovers rejected if_active receipt after gateway restart", async () => {
  await server.stop();
  const host = start({...opts, limit: 2});
  const openClient = () => ZbitClient.connect("ws://127.0.0.1:" + host.port + "/ws", admin,
    (endpoint, protocols) => new WebSocket(endpoint, {
      headers: {Origin: "http://127.0.0.1:" + host.port, "Sec-WebSocket-Protocol": protocols.join(", ")},
    }));
  let sid: string;
  try {
    const client = await openClient();
    sid = (await client.open()).session_id;
    const declined = await client.write<{accepted:boolean}>("turn/inject", {
      mode: "steer", if_active: true, text: "stale steer",
    }, "op_idle_rej_r7");
    expect(declined.accepted).toBe(false);
  } finally { await host.stop(); }

  const next = start({...opts, limit: 2});
  const openNext = () => ZbitClient.connect("ws://127.0.0.1:" + next.port + "/ws", admin,
    (endpoint, protocols) => new WebSocket(endpoint, {
      headers: {Origin: "http://127.0.0.1:" + next.port, "Sec-WebSocket-Protocol": protocols.join(", ")},
    }));
  try {
    const client2 = await openNext();
    const view = await client2.open(sid);
    expect(view.session_id).toBe(sid);
    const receipt = await client2.receipt("turn/inject", "op_idle_rej_r7");
    expect(receipt.state).toBe("rejected");
    const client3 = await openNext();
    await expect(client3.open("bogus_missing_id")).rejects.toMatchObject({code: -32602, message: "Unknown session"});
  } finally { await next.stop(); }
}, 15000);
