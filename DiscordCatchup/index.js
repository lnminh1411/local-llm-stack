// Discord Catch-up: replays Discord messages that arrived while the OpenClaw gateway was stopped.
//
// With GATEWAY_ON_DEMAND=true the Local AI Host service (Service/DiscordWatcher.cs) keeps the bot online on its own
// light Discord session and appends every human MESSAGE_CREATE payload, raw, to <state>/queue.jsonl while OpenClaw
// is down; it starts the gateway when a message is for the bot. This plugin then:
//   1. finds OpenClaw's Discord gateway socket by wrapping EventEmitter.prototype.emit (the one built-in every `ws`
//      copy inherits): a "message" event on an emitter whose .url is a discord.gg gateway is that socket. OpenClaw
//      loads plugins through its own module loader, so neither the Discord plugin's gateway registry nor its `ws`
//      class is reachable by import or require from here;
//   2. records the id of every MESSAGE_CREATE OpenClaw receives live (seen-ids.txt, kept across restarts);
//   3. after READY/RESUMED on that socket, writes live.json {pid} so the watcher stops queueing, then replays the
//      queue in order by emitting each payload on that socket as a dispatch frame: the same path Discord's own
//      events take, so allowlists, mention rules, sessions and replies behave as if live. Ids seen live are
//      skipped. It keeps draining for 2 minutes to catch the watcher's last appends.
// Only active in the gateway process the service starts (LOCALAI_DISCORD_STATE set, argv "gateway").
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { EventEmitter } from "node:events";

const DIR = process.env.LOCALAI_DISCORD_STATE;
const QUEUE = DIR && path.join(DIR, "queue.jsonl");
const LIVE = DIR && path.join(DIR, "live.json");
const SEEN = DIR && path.join(DIR, "seen-ids.txt");
const LOG = DIR && path.join(DIR, "catchup.log");
const KEEP_SEEN = 500;
// READY arrives a few seconds before the Discord plugin's runtime is set; a replay inside that gap fails with
// "Discord runtime not initialized" (OpenClaw's ingress spool retries it with backoff, but the reply is late).
const READY_DELAY_MS = 15_000;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
function log(...a) {
  const line = `${new Date().toISOString()} ${a.join(" ")}`;
  console.log("[discord-catchup]", ...a);
  try {
    fs.appendFileSync(LOG, line + "\n");
  } catch {
    /* ignore */
  }
}

const seen = new Set();
function loadSeen() {
  try {
    fs.readFileSync(SEEN, "utf8").split("\n").filter(Boolean).forEach((x) => seen.add(x));
  } catch {
    /* first run */
  }
}
function markSeen(id) {
  if (!id || seen.has(id)) return;
  seen.add(id);
  try {
    fs.appendFileSync(SEEN, id + "\n");
    if (seen.size > KEEP_SEEN * 2) {
      const keep = [...seen].slice(-KEEP_SEEN);
      fs.writeFileSync(SEEN, keep.join("\n") + "\n");
      seen.clear();
      keep.forEach((x) => seen.add(x));
    }
  } catch {
    /* dedupe stays in memory */
  }
}

const state = { socket: null, ready: false };

function hookSockets() {
  const emit = EventEmitter.prototype.emit;
  if (emit.__discordCatchup) return;
  const wrapped = function (event, data, ...rest) {
    try {
      if (event === "message" && typeof this.url === "string" && this.url.includes("discord.gg") && !this.__catchupInjecting) {
        if (state.socket !== this) {
          state.socket = this;
          state.ready = false;
        }
        const text = Buffer.isBuffer(data) ? data.toString("utf8") : String(data);
        if (text.includes('"t":"MESSAGE_CREATE"')) markSeen(JSON.parse(text)?.d?.id);
        else if (text.includes('"t":"READY"') || text.includes('"t":"RESUMED"')) setTimeout(() => (state.ready = true), READY_DELAY_MS);
      }
    } catch {
      /* never break the real handler */
    }
    return emit.call(this, event, data, ...rest);
  };
  wrapped.__discordCatchup = true;
  EventEmitter.prototype.emit = wrapped;
}

function takeQueue() {
  const left = fs.readdirSync(DIR).find((f) => f.startsWith("queue.") && f.endsWith(".draining"));
  if (left) return path.join(DIR, left);   // a crash mid-replay: finish that file first
  if (!fs.existsSync(QUEUE)) return null;
  const to = path.join(DIR, `queue.${Date.now()}.draining`);
  for (let i = 0; i < 10; i++) {
    try {
      fs.renameSync(QUEUE, to);
      return to;
    } catch {
      /* the watcher is appending */
    }
  }
  return null;
}

async function drainOnce() {
  const file = takeQueue();
  if (!file) return 0;
  let n = 0;
  for (const line of fs.readFileSync(file, "utf8").split("\n").filter(Boolean)) {
    let d;
    try {
      d = JSON.parse(line);
    } catch {
      continue;
    }
    if (!d?.id || seen.has(d.id)) continue;
    const socket = state.socket;
    if (!socket || socket.readyState !== 1) {
      fs.appendFileSync(QUEUE, line + "\n");   // socket went away: keep it for the next session
      continue;
    }
    markSeen(d.id);   // before dispatch: a crash mid-turn must not replay it twice
    socket.__catchupInjecting = true;
    try {
      socket.emit("message", Buffer.from(JSON.stringify({ op: 0, t: "MESSAGE_CREATE", s: null, d })), false);
      n++;
    } finally {
      socket.__catchupInjecting = false;
    }
    await sleep(250);   // keep arrival order through the handler's async queue
  }
  fs.rmSync(file, { force: true });
  return n;
}

async function run() {
  fs.mkdirSync(DIR, { recursive: true });
  loadSeen();
  hookSockets();
  const deadline = Date.now() + 10 * 60_000;
  let note = Date.now();
  while (!(state.socket && state.ready) && Date.now() < deadline) {
    await sleep(500);
    if (Date.now() - note > 20_000) { note = Date.now(); log(`waiting: socket ${!!state.socket}, ready ${state.ready}`); }
  }
  if (!state.ready) return log("Discord session not ready after 10 min; queue left for the next start");

  fs.writeFileSync(LIVE, JSON.stringify({ pid: process.pid, since: new Date().toISOString() }));
  log(`live (pid ${process.pid})`);
  let total = 0;
  const until = Date.now() + 2 * 60_000;
  while (Date.now() < until) {
    const n = await drainOnce();
    if (n) log(`replayed ${n} queued message(s)`);
    total += n;
    await sleep(2000);
  }
  log(`catch-up done, ${total} replayed`);
}

let started = false;

export default {
  id: "discord-catchup",
  name: "Discord Catch-up",
  description: "Replays Discord messages queued while the gateway was stopped.",
  register() {
    if (started || !DIR || !process.argv.includes("gateway")) return;
    started = true;
    run().catch((e) => log(`failed: ${e?.stack ?? e}`));
  },
};
