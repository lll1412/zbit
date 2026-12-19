import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readFileSync, readdirSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import type { Role } from "../sdk/typescript/client";
export type { Role };
export type Grant = { role: Role; workspace: string; session?: string };
export const namePattern = /^[a-zA-Z0-9_-]{1,64}$/;
const roles = new Set(["observer", "controller", "approver", "admin"]);
const hash = (s: string) => createHash("sha256").update(s).digest("hex");

export class Fault extends Error {
  constructor(public code: number, message: string) { super(message); }
}

export function requireThat(value: unknown, message: string, code = -32602): asserts value {
  if (!value) throw new Fault(code, message);
}

export function privateDirectory(dir: string) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const st = lstatSync(dir);
  requireThat(st.isDirectory() && st.uid === process.getuid!() && !(st.mode & 0o077),
    "The gateway state directory must be private (0700)");
}

function credentialFile(dir: string, id: string) {
  requireThat(typeof id === "string" && namePattern.test(id), "Invalid credential name");
  return join(dir, id + ".token");
}

// Never put browser credentials in the child process arguments, environment,
// URLs, or console. Operators transfer the value from the private file.
export function issue(dir: string, id: string, grant: Grant) {
  requireThat(roles.has(grant.role) && namePattern.test(grant.workspace), "Invalid role or workspace");
  requireThat(grant.session === undefined || namePattern.test(grant.session), "Invalid session");
  const path = credentialFile(dir, id);
  const token = id + "." + randomBytes(32).toString("base64url");
  writeFileSync(path, JSON.stringify({ ...grant, token }) + "\n", { mode: 0o600, flag: "wx" });
  return path;
}

export function revoke(dir: string, id: string) {
  const path = credentialFile(dir, id);
  renameSync(path, path + ".revoked-" + crypto.randomUUID());
}

export function verify(dir: string, token: string): Grant | undefined {
  if (!/^[\w-]{1,64}\.[\w-]{43}$/.test(token)) return;
  try {
    const fd = openSync(credentialFile(dir, token.split(".")[0]), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const st = fstatSync(fd);
      if (st.uid !== process.getuid!() || st.mode & 0o077 || !st.isFile() || st.size > 2048) return;
      const entry = JSON.parse(readFileSync(fd, "utf8"));
      if (!roles.has(entry.role) || typeof entry.workspace !== "string" || !namePattern.test(entry.workspace)) return;
      if (entry.session !== undefined && (typeof entry.session !== "string" || !namePattern.test(entry.session))) return;
      if (!timingSafeEqual(Buffer.from(hash(entry.token)), Buffer.from(hash(token)))) return;
      return { workspace: entry.workspace, role: entry.role, session: entry.session };
    } finally { closeSync(fd); }
  } catch { return; }
}

export function listCredentials(dir: string) {
  return readdirSync(dir).filter(name => name.endsWith(".token")).map(name => name.slice(0, -6))
    .filter(id => namePattern.test(id)).sort();
}

const read = new Set([
  "session/snapshot", "session/subscribe", "session/catch_up", "session/unsubscribe",
  "session/messages", "session/children", "session/context_stats", "session/turns",
  "queue/list", "queue/receipt", "jobs/list", "jobs/tail", "session/export",
]);
const control = new Set([
  "turn/send", "turn/inject", "turn/interrupt", "question/respond", "session/compact",
  "session/rewind", "queue/edit", "queue/remove", "queue/hold", "queue/resume", "jobs/kill", "attachment/import",
  "session/rename", "session/archive", "model/select",
]);
const workspace = new Set([
  "workspace/files", "workspace/tree", "workspace/read", "workspace/status",
  "attachment/preview", "models/list", "provider/get", "provider/list", "config/get",
  "config/explain", "ext/list", "mcp/status",
]);

export function authorize(grant: Grant, method: string, params: Record<string, unknown>) {
  const { role, session } = grant;
  if (read.has(method) && !(method === "session/turns" && "preview_turn" in params)) return false;
  if (method === "approval/respond" && (role === "approver" || role === "admin")) return true;
  if (role === "controller" || role === "admin") {
    if (method === "session/turns" || (!session && workspace.has(method))) return false;
    if (control.has(method) || (!session && method === "session/fork")) return true;
    if (!session && role === "admin" && ["session/stop", "models/refresh", "outcome/reconcile", "ext/reload"].includes(method)) return true;
  }
  throw new Fault(-32003, "Method outside this grant");
}

// Presentation metadata is separate from the WAL. One atomic file per session
// avoids lost updates when two projects have the same visible session title.
export function metadata(dir: string, root: string, id: string, update?: {title?: string; archived?: boolean}) {
  const file = join(dir, hash(root + "\0" + id) + ".json");
  let value: {title?: string; archived?: boolean} = {};
  try { value = JSON.parse(readFileSync(file, "utf8")); }
  catch (error: any) { if (error.code !== "ENOENT") throw error; }
  if (update) {
    Object.assign(value, update);
    const temp = file + "." + crypto.randomUUID();
    writeFileSync(temp, JSON.stringify(value) + "\n", { flag: "wx", mode: 0o600 });
    renameSync(temp, file);
  }
  return value;
}
