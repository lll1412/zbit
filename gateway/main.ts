import { accessSync, constants, readFileSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, resolve, sep } from "node:path";
import { parseArgs } from "node:util";
import { Fault, type Grant, type Role, issue, listCredentials, namePattern, privateDirectory, requireThat, revoke, verify } from "./access";
import { maxFrame, type Options, Peer, Pool } from "./host";

type Config = Options & { host: string; port: number; origin?: string; cert?: string; key?: string };
type Connection = { token: string; grant: Grant; peer?: Peer };

function validate(opts: Config) {
  requireThat(Number.isInteger(opts.port) && opts.port >= 0 && opts.port <= 65535, "Invalid port");
  requireThat(Number.isInteger(opts.limit) && opts.limit > 0 && opts.limit <= 64, "Invalid session limit");
  requireThat(["minimal", "core", "full"].includes(opts.tools), "Invalid tool profile");
  requireThat(opts.host === "127.0.0.1" || (opts.cert && opts.key), "Only 127.0.0.1 can serve without TLS");
  requireThat(Boolean(opts.cert) === Boolean(opts.key), "Provide both TLS files");
  if (opts.origin) {
    const u = new URL(opts.origin);
    requireThat(u.origin === opts.origin && (u.protocol === "https:" ||
      (!opts.cert && u.protocol === "http:" && ["127.0.0.1", "localhost"].includes(u.hostname))), "Invalid frontend origin");
  }
  requireThat(isAbsolute(opts.state) && isAbsolute(opts.binary), "Expected absolute paths");
  accessSync(opts.binary, constants.X_OK);
  privateDirectory(opts.state);
  const state = realpathSync(opts.state);
  requireThat(opts.roots.size > 0, "Specify at least one workspace");
  for (const [name, path] of opts.roots) {
    requireThat(namePattern.test(name) && isAbsolute(path) && statSync(path).isDirectory(), "Invalid workspace");
    const root = realpathSync(path);
    requireThat(root !== sep && root !== state && !state.startsWith(root + sep) && !root.startsWith(state + sep),
      "Keep gateway state outside the workspace");
    opts.roots.set(name, root);
  }
  requireThat(new Set(opts.roots.values()).size === opts.roots.size, "Duplicate workspace");
}

export function start(opts: Config) {
  validate(opts);
  const pool = new Pool(opts);
  const clients = new Set<Bun.ServerWebSocket<Connection>>();
  const failures = new Map<string, {count: number; until: number}>();
  function valid(data: Connection) {
    const grant = verify(opts.state, data.token);
    return grant && grant.workspace === data.grant.workspace && grant.role === data.grant.role &&
      grant.session === data.grant.session;
  }
  const server = Bun.serve<Connection>({
    hostname: opts.host, port: opts.port, development: false,
    tls: opts.cert ? { cert: readFileSync(opts.cert), key: readFileSync(opts.key!) } : undefined,
    fetch(req, srv) {
      const url = new URL(req.url);
      const base = new URL((opts.cert ? "https://" : "http://") + opts.host + ":" + srv.port);
      const deny = () => new Response(null, {status: 403});
      if (req.method !== "GET" || req.headers.get("host") !== base.host || url.search) return deny();
      if (url.pathname === "/health") return Response.json({ok: true});
      if (url.pathname !== "/ws" || req.headers.get("origin") !== (opts.origin ?? base.origin)) return deny();
      const ip = srv.requestIP(req)?.address ?? "unknown";
      const last = failures.get(ip);
      if (last && last.until > Date.now() && last.count >= 10) return new Response(null, {status: 429});
      const protocols = req.headers.get("sec-websocket-protocol")?.split(",").map(t => t.trim());
      const token = protocols?.length === 2 && protocols[0] === "zbit.v1" && protocols[1].startsWith("token.")
        ? protocols[1].slice(6) : "";
      const grant = verify(opts.state, token);
      if (!grant || !opts.roots.has(grant.workspace)) {
        if (last && last.until > Date.now()) last.count++;
        else if (failures.size < 4096) failures.set(ip, {count: 1, until: Date.now() + 15000});
        return deny();
      }
      if (clients.size >= 128) return new Response(null, {status: 503});
      if (srv.upgrade(req, {data: {token, grant}, headers: {"Sec-WebSocket-Protocol": "zbit.v1"}})) return;
      return deny();
    },
    websocket: {
      perMessageDeflate: false, maxPayloadLength: maxFrame, backpressureLimit: maxFrame,
      closeOnBackpressureLimit: true, sendPings: true,
      open(ws) {
        clients.add(ws);
        ws.data.peer = new Peer(pool, ws.data.grant, frame => {
          if (ws.readyState !== WebSocket.OPEN) return;
          const json = JSON.stringify(frame);
          if (Buffer.byteLength(json) > maxFrame || ws.sendText(json) === 0) ws.close(1013);
        }, () => ws.close(1001), ws.data.token.split(".")[0]);
      },
      message(ws, raw) {
        if (typeof raw !== "string" || !valid(ws.data)) { ws.data.peer?.detach(); return ws.close(1008); }
        void ws.data.peer!.message(raw);
      },
      close(ws) { clients.delete(ws); ws.data.peer?.detach(); },
    },
  });
  const timer = setInterval(() => {
    for (const ws of clients) if (!valid(ws.data)) { ws.data.peer?.detach(); ws.close(1008); }
    for (const [key, value] of failures) if (value.until <= Date.now()) failures.delete(key);
  }, 1000);
  return {
    port: server.port!,
    async stop() {
      clearInterval(timer);
      for (const ws of clients) ws.data.peer?.detach();
      await Promise.all([pool.stop(), server.stop(true)]);
    },
  };
}

function main() {
  const {values: v, positionals} = parseArgs({
    args: process.argv.slice(2), allowPositionals: true, strict: true, options: {
      state: { type: "string", default: join(homedir(), ".config/zbit/gateway") },
      name: {type: "string"}, role: {type: "string"}, session: {type: "string"},
      workspace: {type: "string", multiple: true}, binary: {type: "string"},
      host: {type: "string", default: "127.0.0.1"}, port: {type: "string", default: "8420"},
      cert: {type: "string"}, key: {type: "string"}, origin: {type: "string"},
      limit: {type: "string", default: "8"}, tools: {type: "string", default: "core"},
      "no-sockets": {type: "boolean"},
    },
  });
  requireThat(positionals.length === 1 && ["issue","list","revoke","serve"].includes(positionals[0]),
    "Use serve, issue, list or revoke. See gateway/README.md");
  const state = v.state!;
  requireThat(isAbsolute(state), "Expected absolute state path");
  if (positionals[0] !== "serve") {
    privateDirectory(state);
    if (positionals[0] === "list") return console.log(JSON.stringify(listCredentials(state)));
    requireThat(v.name, "Specify --name");
    if (positionals[0] === "revoke") return revoke(state, v.name);
    requireThat(v.workspace?.length === 1 && v.role, "Specify --workspace ID and --role");
    console.log(issue(state, v.name, { role: v.role as Role, workspace: v.workspace[0], session: v.session }));
    return;
  }
  const roots = new Map<string, string>();
  for (const entry of v.workspace ?? []) {
    const pos = entry.indexOf("=");
    const name = entry.slice(0, pos);
    requireThat(pos > 0 && !roots.has(name), "Use unique --workspace ID=/absolute/path");
    roots.set(name, entry.slice(pos + 1));
  }
  const server = start({
    roots, state, tools: v.tools as Options["tools"], limit: Number(v.limit), sockets: !v["no-sockets"],
    binary: v.binary ?? resolve(import.meta.dir, "../zig-out/bin/zbit"),
    host: v.host!, port: Number(v.port), cert: v.cert, key: v.key, origin: v.origin,
  });
  console.log((v.cert ? "wss://" : "ws://") + v.host + ":" + server.port + "/ws");
  const stop = () => void server.stop();
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
}

if (import.meta.main) {
  try { main(); }
  catch (error) {
    console.error(error instanceof Fault ? error.message : "Gateway setup failed. Check options, credentials and paths.");
    process.exitCode = 1;
  }
}
