// Closy agent sidecar: Claude Agent SDK sessions behind an NDJSON stdio protocol.
//
// The SDK runs the user's own Claude Code (`pathToClaudeCodeExecutable`) with the user's own key:
// the app puts exactly one credential into this process's environment (CLAUDE_CODE_OAUTH_TOKEN
// from `claude setup-token`, or ANTHROPIC_API_KEY), read from `.env`; with neither, Claude Code
// falls back to its own /login. See Sources/Closy/Credentials.swift.
//
// stdin  (one JSON per line):
//   {op:"configure", system, tiers:{fast:{model,effort,thinking?,lookup?}, deep:{...}}, claudePath, cwd, files?}
//                                      files: the plain-text mirror of the profile's folders; a tier
//                                      with lookup:true gets Read/Grep/Glob over it and nothing else
//   {op:"ask", id, tier:"fast"|"deep", content: string | ContentBlock[]}   (images: base64 JPEG blocks)
//   {op:"cancel", id}
//   {op:"reset"}                       forget the interview history, restart sessions
//   (3 s after the last configure the fast session is warmed with one silent turn, so the
//    first real question does not pay for process start and prompt-cache creation)
// stdout (one JSON per line):
//   {ev:"ready"} {ev:"session", tier, model} {ev:"delta", id, text}
//   {ev:"thinking", id, text}          summarized reasoning (tiers configured with thinking:true)
//   {ev:"lookup", id, tool, what}      a lookup tier is searching the candidate's files (allowed calls only)
//   {ev:"done", id, ms, ttft, cancelled} {ev:"error", id?, message, kind?} {ev:"log", message}
//   {ev:"limits", status, windows:{five_hour:{used, resetsAt, status}, seven_day:{...}}}
//                                      plan usage (0–1) from the rate-limit headers of the answers;
//                                      sent when it changes (also on a session's first turn)
//   kind: the SDK's assistant error ("authentication_failed", "rate_limit", "billing_error", ...)
//
// Sessions are long-lived (one per tier, prewarmed), so a question costs one turn and the model
// remembers what it already suggested. (A pool with a spare warm session was tried on 04.11.2026:
// cancel + ask on the same warm session started the next answer in 0.66–0.88 s, the pool was no
// faster, so one session per tier it is.) Every finished turn goes into a shared history; a session
// that has not seen some turns (a fresh one, or the other tier) gets them as a recap in front of
// its next message, so both tiers stay consistent with what was already said.
import { query } from '@anthropic-ai/claude-agent-sdk';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

const MAX_TURNS_PER_SESSION = 80;
const RECAP_ENTRIES = 40;
const RECAP_ENTRY_CHARS = 1500;
const IDLE_TIMEOUT_MS = 90_000;
// Lookups in the candidate's files per answer. The prompt asks for at most 3; the 4th is a margin,
// the 5th is denied with "answer now", so a search cannot eat the interviewer's patience.
const MAX_LOOKUPS = 4;
const LOOKUP_TOOLS = ['Read', 'Grep', 'Glob'];

const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\n');
const log = (message) => send({ ev: 'log', message: String(message).slice(0, 2000) });

/** Push-based async iterable used as the SDK's streaming input. */
function channel() {
  const queue = [];
  let wake = null;
  let closed = false;
  return {
    push(item) {
      if (closed) return;
      if (wake) { const w = wake; wake = null; w({ value: item, done: false }); } else queue.push(item);
    },
    close() {
      closed = true;
      if (wake) { const w = wake; wake = null; w({ value: undefined, done: true }); }
    },
    [Symbol.asyncIterator]() {
      return {
        next: () => queue.length
          ? Promise.resolve({ value: queue.shift(), done: false })
          : closed ? Promise.resolve({ value: undefined, done: true }) : new Promise((r) => { wake = r; }),
        return: () => { closed = true; return Promise.resolve({ value: undefined, done: true }); },
      };
    },
  };
}

let config = null;
/** @type {{role:'user'|'assistant', text:string, by:number}[]} */
let history = [];
const sessions = new Map(); // tier -> Session
let nextUid = 1;

class Session {
  constructor(tier, key) {
    this.uid = nextUid++;
    this.tier = tier;
    this.key = key;
    this.seen = 0; // a fresh session gets the whole history (of other sessions) as recap
    this.turns = 0;
    this.turn = null;
    this.dead = false;
    this.input = channel();
    const t = config.tiers[tier];
    // The lookup tier works in the mirror (relative paths and a bare Grep land there); the hook
    // below is what keeps it there: every call is checked, whatever the permission rules say.
    this.root = t.lookup && config.files ? realpath(config.files) : null;
    const guard = (input) => this.guard(input);
    this.q = query({
      prompt: this.input,
      options: {
        systemPrompt: config.system,
        model: t.model,
        effort: t.effort || undefined,
        // Adaptive thinking is already the default; "summarized" only makes its text visible,
        // so the overlay can show the reasoning while a slow (deep) answer is on its way.
        // false: no thinking at all. With the default adaptive thinking haiku stopped to reason
        // before behavioral stories, and the first word came 0.5–1 s later (04.11.2026).
        thinking: t.thinking === true ? { type: 'adaptive', display: 'summarized' }
          : t.thinking === false ? { type: 'disabled' } : undefined,
        tools: this.root ? LOOKUP_TOOLS : [],
        allowedTools: this.root ? LOOKUP_TOOLS : undefined,
        hooks: this.root ? { PreToolUse: [{ hooks: [guard] }] } : undefined,
        settingSources: [],
        persistSession: false,
        includePartialMessages: true,
        strictMcpConfig: true,
        permissionMode: 'dontAsk',
        cwd: this.root || config.cwd,
        pathToClaudeCodeExecutable: config.claudePath || undefined,
        env: { ...process.env, CLAUDE_CODE_DISABLE_AUTO_MEMORY: '1', ENABLE_CLAUDEAI_MCP_SERVERS: 'false' },
        stderr: (d) => { const s = String(d).trim(); if (s) log(`[${tier}] ${s}`); },
      },
    });
    this.pump();
  }

  /**
   * PreToolUse for the lookup tier: only Read/Grep/Glob, only inside the mirror, at most
   * MAX_LOOKUPS per answer. A denial's reason goes back to the model as the tool result.
   */
  async guard(input) {
    const name = input.tool_name;
    const ti = input.tool_input || {};
    const decide = (permissionDecision, reason) => {
      if (permissionDecision === 'deny') log(`[${this.tier}] denied ${name} ${JSON.stringify(ti).slice(0, 300)}: ${reason}`);
      return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision, ...(reason ? { permissionDecisionReason: reason } : {}) } };
    };
    if (!this.root || !LOOKUP_TOOLS.includes(name)) return decide('deny', 'Only Read, Grep and Glob over the candidate files are available.');
    const target = name === 'Read' ? ti.file_path : ti.path;
    const pattern = name === 'Glob' ? ti.pattern : ti.glob;
    const escapes = (p) => typeof p === 'string' && p.split(/[\\/]/).includes('..');
    if ((name === 'Read' && !target) || !inside(this.root, target) || escapes(pattern)
        || (name === 'Glob' && typeof pattern === 'string' && path.isAbsolute(pattern) && !inside(this.root, pattern))) {
      return decide('deny', `Only the candidate files under ${this.root} can be read.`);
    }
    const turn = this.turn;
    if (turn) {
      turn.lookups = (turn.lookups || 0) + 1;
      if (turn.lookups > MAX_LOOKUPS) return decide('deny', 'No more lookups for this answer. Answer now from what you already have.');
      const what = name === 'Read' ? path.relative(this.root, path.resolve(this.root, target)) : String(ti.pattern ?? '');
      if (turn.record) send({ ev: 'lookup', id: turn.id, tool: name, what: what.slice(0, 200) });
    }
    return decide('allow');
  }

  async pump() {
    try {
      for await (const m of this.q) this.onMessage(m);
      this.die('Claude session ended', 'session_ended');
    } catch (e) {
      this.die(e?.message || String(e), 'session_failed');
    }
  }

  onMessage(m) {
    if (m.type === 'system' && m.subtype === 'init') {
      send({ ev: 'session', tier: this.tier, model: m.model });
      return;
    }
    if (m.type === 'rate_limit_event') {
      sendLimits(m.rate_limit_info);
      return;
    }
    const turn = this.turn;
    if (!turn) return;
    turn.lastActivity = Date.now();
    if (m.type === 'assistant' && m.error) turn.errorKind = m.error;
    if (m.type === 'stream_event') {
      const e = m.event;
      if (e?.type === 'content_block_delta' && e.delta?.type === 'text_delta' && e.delta.text) {
        if (!turn.ttft) turn.ttft = Date.now() - turn.t0;
        turn.text += e.delta.text;
        send({ ev: 'delta', id: turn.id, text: e.delta.text });
      } else if (e?.type === 'content_block_delta' && e.delta?.type === 'thinking_delta' && e.delta.thinking && turn.record) {
        send({ ev: 'thinking', id: turn.id, text: e.delta.thinking });
      }
    } else if (m.type === 'result') {
      this.finish(m);
    }
  }

  finish(result) {
    const turn = this.turn;
    this.turn = null;
    clearInterval(turn.watchdog);
    const cancelled = turn.cancelled;
    const failed = !cancelled && result.is_error;
    if (turn.record) {
      history.push({ role: 'assistant', text: turn.text + (cancelled ? ' [interrupted]' : ''), by: this.uid });
      this.seen = history.length;
    }
    if (this.closeAfterTurn) setImmediate(() => this.close());
    const msg = (typeof result.result === 'string' && result.result.trim()) || result.subtype || 'Claude error';
    if (!turn.record) {
      // The warm-up turn at launch: its answer is thrown away, but a rejected key or an exhausted
      // limit is worth knowing before the interview starts (shown as the app's error line).
      if (failed && turn.errorKind) send({ ev: 'error', message: msg, kind: turn.errorKind });
      turn.resolve();
      return;
    }
    if (failed) {
      send({ ev: 'error', id: turn.id, message: msg, kind: turn.errorKind || undefined });
    } else {
      send({ ev: 'done', id: turn.id, ms: Date.now() - turn.t0, ttft: turn.ttft, cancelled: !!cancelled });
    }
    turn.resolve();
  }

  /**
   * `kind` tells the app what happened, so it can say it in the interface language: "idle_timeout",
   * "session_ended", "session_failed". A turn closed on purpose (reset, interrupt, quitting) ends as
   * cancelled; the warm-up turn never reports anything (a bare "closed" under the answer used to
   * confuse, 04.11.2026).
   */
  die(reason, kind = 'closed') {
    if (this.dead) return;
    this.dead = true;
    if (this.turn) {
      const turn = this.turn;
      this.turn = null;
      clearInterval(turn.watchdog);
      if (!turn.record) { /* warm-up: nothing to report */ }
      else if (!turn.cancelled) send({ ev: 'error', id: turn.id, message: reason, kind });
      else send({ ev: 'done', id: turn.id, ms: Date.now() - turn.t0, ttft: turn.ttft, cancelled: true });
      turn.resolve();
    }
    if (sessions.get(this.tier) === this) sessions.delete(this.tier);
  }

  close(reason = 'closed', kind = 'closed') {
    if (this.turn && kind === 'closed') this.turn.cancelled = true; // closed on purpose
    this.input.close();
    try { this.q.close?.(); } catch {}
    this.die(reason, kind);
  }

  async interrupt() {
    const turn = this.turn;
    if (!turn) return;
    turn.cancelled = true;
    try { await this.q.interrupt(); } catch (e) { log(`interrupt: ${e?.message || e}`); }
    // Wait for the interrupted turn's result (or the session dying), at most 5 s.
    await Promise.race([turn.done, new Promise((r) => setTimeout(r, 5000))]);
    if (this.turn === turn) this.close();
  }

  /** Turns from other sessions this one has not seen yet, as a text block. */
  recap() {
    const missed = history.slice(this.seen).filter((h) => h.by !== this.uid).slice(-RECAP_ENTRIES);
    if (!missed.length) return null;
    const lines = missed.map((h) => {
      const text = h.text.length > RECAP_ENTRY_CHARS ? h.text.slice(0, RECAP_ENTRY_CHARS) + '…' : h.text;
      return h.role === 'user' ? `<turn role="app">\n${text}\n</turn>` : `<turn role="you">\n${text}\n</turn>`;
    });
    return `<earlier_in_this_interview>\nEarlier in this interview (the app's requests and your hints). Stay consistent with them.\n${lines.join('\n')}\n</earlier_in_this_interview>`;
  }

  send(id, content, record = true) {
    const blocks = typeof content === 'string' ? [{ type: 'text', text: content }] : content;
    const recap = record ? this.recap() : null;
    const full = recap ? [{ type: 'text', text: recap }, ...blocks] : blocks;
    if (record) {
      const plain = blocks.map((b) => (b.type === 'text' ? b.text : b.type === 'image' ? '[скриншот экрана]' : '')).join('\n');
      history.push({ role: 'user', text: plain, by: this.uid });
      this.seen = history.length;
    }
    this.turns++;
    let resolve;
    const done = new Promise((r) => { resolve = r; });
    const turn = { id, t0: Date.now(), ttft: 0, text: '', cancelled: false, done, resolve, lastActivity: Date.now(), record };
    turn.watchdog = setInterval(() => {
      if (Date.now() - turn.lastActivity > IDLE_TIMEOUT_MS && this.turn === turn) {
        log(`[${this.tier}] turn ${id} idle timeout`);
        turn.cancelled = false;
        this.close(`no activity for ${IDLE_TIMEOUT_MS / 1000} s`, 'idle_timeout');
      }
    }, 5000);
    this.turn = turn;
    this.input.push({ type: 'user', message: { role: 'user', content: full }, parent_tool_use_id: null });
  }
}

/**
 * Plan usage for the overlay's meter. Claude Code reads it from the rate-limit headers of every
 * answer, so it also works with a `claude setup-token` token (whose scope does not allow the
 * /usage report). Measured 04.11.2026, Claude Code 2.1.318: `unifiedWindows` carried both windows,
 * {"five_hour":{"utilization":0.31,"resetsAt":1793820000,"status":"allowed"},"seven_day":{...}};
 * the event came on a session's first turn and then only when the numbers changed.
 */
function sendLimits(info) {
  if (!info) return;
  const windows = {};
  const add = (key, w) => {
    if (w && typeof w.utilization === 'number') windows[key] = { used: w.utilization, resetsAt: w.resetsAt ?? null, status: w.status ?? null };
  };
  if (info.unifiedWindows && typeof info.unifiedWindows === 'object') {
    for (const [key, w] of Object.entries(info.unifiedWindows)) add(key, w);
  }
  if (info.rateLimitType && !windows[info.rateLimitType]) add(info.rateLimitType, info);
  send({ ev: 'limits', status: info.status ?? null, type: info.rateLimitType ?? null, resetsAt: info.resetsAt ?? null, windows });
}

function sessionKey(tier) {
  const t = config.tiers[tier];
  return JSON.stringify([config.system, t.model, t.effort, t.thinking ?? null, config.claudePath, config.cwd,
    t.lookup && config.files ? config.files : null]);
}

function realpath(p) {
  try { return fs.realpathSync.native(p); } catch { return path.resolve(p); }
}

/** Whether `p` (relative to `root`, or absolute; empty: the tool's default, the root) stays in it. */
function inside(root, p) {
  if (p === undefined || p === null || p === '') return true;
  if (typeof p !== 'string') return false;
  const abs = path.resolve(root, p);
  const real = fs.existsSync(abs) ? realpath(abs) : abs; // a symlink cannot lead out
  return real === root || real.startsWith(root + path.sep);
}

function getSession(tier) {
  const key = sessionKey(tier);
  let s = sessions.get(tier);
  if (s && (s.dead || s.key !== key || (!s.turn && s.turns >= MAX_TURNS_PER_SESSION))) {
    if (s.turn) s.closeAfterTurn = true; else s.close();
    sessions.delete(tier);
    s = null;
  }
  if (!s) {
    s = new Session(tier, key);
    sessions.set(tier, s);
  }
  return s;
}

const WARM_TEXT = '<mode>auto</mode>\n<transcript>\n(the call has not started yet; no new lines)\n</transcript>\nIf the latest interviewer speech needs no answer from me, reply with exactly —';
let warmTimer = null;

/** Starts both tier processes; after a quiet period also runs one unrecorded turn on the fast tier. */
function prewarm() {
  for (const tier of Object.keys(config.tiers)) {
    try { getSession(tier); } catch (e) { send({ ev: 'error', message: `prewarm ${tier}: ${e?.message || e}` }); }
  }
  clearTimeout(warmTimer);
  warmTimer = setTimeout(() => {
    const s = config && getSession('fast');
    if (s && !s.turn && s.turns === 0) s.send(`warm-${s.uid}`, WARM_TEXT, false);
  }, 3000);
}

async function handle(msg) {
  switch (msg.op) {
    case 'configure': {
      config = { system: msg.system, tiers: msg.tiers, claudePath: msg.claudePath, cwd: msg.cwd, files: msg.files || null };
      clearTimeout(prewarmTimer); // a burst of edits in Settings must not spawn a process per keystroke
      prewarmTimer = setTimeout(prewarm, 800); // sessions with a stale key are replaced; history survives
      send({ ev: 'ready' });
      break;
    }
    case 'ask': {
      if (!config) { send({ ev: 'error', id: msg.id, message: 'agent not configured' }); return; }
      const tier = config.tiers[msg.tier] ? msg.tier : 'fast';
      let s = getSession(tier);
      if (s.turn) { await s.interrupt(); s = getSession(tier); }
      s.send(msg.id, msg.content);
      break;
    }
    case 'cancel': {
      for (const s of sessions.values()) if (s.turn && s.turn.id === msg.id) await s.interrupt();
      break;
    }
    case 'reset': {
      history = [];
      for (const s of [...sessions.values()]) s.close();
      sessions.clear();
      // Not at once: a profile switch sends reset, then the new profile's configure. Starting now
      // would spawn sessions with the old profile's prompt only to replace them a moment later.
      clearTimeout(prewarmTimer);
      if (config) prewarmTimer = setTimeout(prewarm, 800);
      break;
    }
    default:
      send({ ev: 'error', message: `unknown op ${msg.op}` });
  }
}

// Requests are handled strictly in order, so an ask never overtakes the cancel before it.
let chain = Promise.resolve();
let prewarmTimer = null;
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim()) return;
  let msg;
  try { msg = JSON.parse(line); } catch { send({ ev: 'error', message: 'bad json' }); return; }
  chain = chain.then(() => handle(msg)).catch((e) => send({ ev: 'error', id: msg.id, message: e?.message || String(e) }));
});
rl.on('close', () => {
  for (const s of sessions.values()) s.close();
  setTimeout(() => process.exit(0), 300);
});
process.on('uncaughtException', (e) => log(`uncaught: ${e?.stack || e}`));
process.on('unhandledRejection', (e) => log(`unhandled: ${e?.stack || e}`));
