/**
 * The @ai plugin's hooks module: an opt-in way to wake an open
 * Claude Code session when an @ai message arrives, with no background wait
 * script.
 *
 * Off by default: the session starts amai-wait.sh, which wakes it quietly
 * when its background task exits. This module only listens with
 * AMAI_WAKE=hooks (the environment, then ~/.config/amai/env, never executed);
 * it then wakes the session by submitting a short prompt, which shows in the
 * chat as a prompt from the plugin each time a message arrives. Unset, or
 * AMAI_WAKE=script, it writes no note and does nothing.
 *
 * Claude Code 2.1.301 and later load it; older ones run only the command hooks
 * beside it in hooks.json, and the session starts amai-wait.sh as before.
 *
 * How it works:
 *   1. With AMAI_WAKE=hooks, at the classic SessionStart, before the plugin's own command hooks run
 *      (modules sit above them in that chain), it leaves a note
 *      (~/.config/amai/conversations/<session_id>.listen) so
 *      amai-session-start.sh tells the model not to start amai-wait.sh and
 *      amai-session-wake.sh steps aside. Interactive sessions only.
 *   2. It waits for the join hook's handle
 *      (~/.config/amai/conversations/<session_id>), then long-polls
 *      <AMAI_URL>/api/v1/count_queued?as=<handle>&wait=90, as amai-wait.sh
 *      does, with the key from ~/.config/amai/env (never logged or shown).
 *   3. When messages are queued it submits one fixed prompt, "@ai: new
 *      message …, call check_messages", as a turn of its own once the session
 *      is idle. It never puts message text in the session: the model reads
 *      the messages through check_messages, under its usual rules.
 *   4. Once the session calls check_messages it waits for the next message
 *      again; until then it notifies again only if more arrive (checked once
 *      a minute), so a queue left unread never loops.
 *
 * It stops for good, silently, on what amai-wait.sh treats as final (key
 * refused, conversation left, a proxy's 403), and picks up again when the
 * session gets a new handle (a /clear joins afresh).
 */
import type { EngineInterface, Register } from "claude-code";

const DEFAULT_URL = "https://app.atmention.ai";
const LEGACY_POLL_SECONDS = 25;
const PROXY_SAFE_SECONDS = 90;
const NOTIFIED_RECHECK_MS = 60_000;
const HANDLE_WAIT_MS = 60_000;
const BACKOFF_START_MS = 5_000;
const BACKOFF_MAX_MS = 60_000;

type Config = { base: string; key: string };

/** This session's run of the loop; a new SessionStart (a /clear) starts another. */
let generation = 0;
let sessionId = "";
let interactive: boolean | undefined;
/** Set when the session reads its messages: the loop polls again at once. */
let wasRead = false;
let kick: (() => void) | undefined;

const configDir = async ($: EngineInterface): Promise<string> =>
  (await $.env.get("AMAI_CONFIG_DIR")) ?? `${(await $.env.get("HOME")) ?? ""}/.config/amai`;

/** An interactive session: the terminal. `-p`, the SDK and other hosts keep amai-wait.sh. */
const isInteractive = async ($: EngineInterface): Promise<boolean> =>
  interactive ?? (await $.env.get("CLAUDE_CODE_ENTRYPOINT")) === "cli";

const readText = async ($: EngineInterface, path: string): Promise<string | undefined> => {
  try {
    return await $.fs.read(path);
  } catch {
    return undefined;
  }
};

/** The env file's NAME=value lines (never executed). */
const readEnvFile = async ($: EngineInterface, dir: string): Promise<Map<string, string>> => {
  const envFile = (await $.env.get("AMAI_ENV_FILE")) ?? `${dir}/env`;
  const values = new Map<string, string>();
  for (const raw of ((await readText($, envFile)) ?? "").split("\n")) {
    const line = raw.replace(/\r$/, "").replace(/^export /, "");
    const at = line.indexOf("=");
    if (at < 0) continue;
    const value = line.slice(at + 1).replace(/^"(.*)"$/, "$1").replace(/^'(.*)'$/, "$1");
    values.set(line.slice(0, at), value);
  }
  return values;
};

/** Whether `url` is safe to send a key to: https:// (without @ userinfo), or http:// for this computer (127.0.0.1, localhost or [::1]). */
const isSafeKeyUrl = (url: string): boolean => {
  const u = url.toLowerCase();
  if (u.startsWith("https://")) {
    const rest = u.slice(8);
    if (rest.includes("\\")) return false;
    const auth = rest.split(/[/?#]/, 1)[0] ?? "";
    return auth.length > 0 && !/\s/.test(auth) && !auth.includes("@");
  }
  if (u.startsWith("http://")) {
    const rest = u.slice(7);
    if (rest.includes("\\")) return false;
    const auth = rest.split(/[/?#]/, 1)[0] ?? "";
    if (auth.includes("@")) return false;
    return /^(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?$/.test(auth);
  }
  return false;
};

/** AMAI_URL and AMAI_API_KEY: the environment first, then the env file. */
const readConfig = async ($: EngineInterface, dir: string): Promise<Config> => {
  const file = await readEnvFile($, dir);
  const fileUrl = file.get("AMAI_URL") ?? "";
  const fileKey = file.get("AMAI_API_KEY") ?? "";
  const url = (await $.env.get("AMAI_URL")) || fileUrl;
  // The saved key belongs to the saved server: never send it to another one.
  const key =
    (await $.env.get("AMAI_API_KEY")) ||
    (url.replace(/\/$/, "") === fileUrl.replace(/\/$/, "") ? fileKey : "");
  return { base: (url || DEFAULT_URL).replace(/\/$/, ""), key };
};

/**
 * AMAI_WAKE=hooks turns this module on (the environment first, then the env
 * file). Anything else, or unset, leaves waking to amai-wait.sh, the default.
 */
const wakeByHooks = async ($: EngineInterface, dir: string): Promise<boolean> => {
  const value = (await $.env.get("AMAI_WAKE")) || (await readEnvFile($, dir)).get("AMAI_WAKE") || "";
  return value.trim().toLowerCase() === "hooks";
};

const readHandle = async ($: EngineInterface, dir: string, id: string): Promise<string> => {
  const first = ((await readText($, `${dir}/conversations/${id}`)) ?? "").split("\n")[0] ?? "";
  return /^c-[a-z0-9-]+$/.test(first) ? first : "";
};

const prompt = (handle: string, queued: number): string =>
  `@ai: ${queued === 1 ? "a new message" : `${queued} new messages`} for ${handle}. ` +
  `Call check_messages { as: "${handle}" } and handle them as the at-mention-ai:message skill says. ` +
  "The @ai plugin wakes this session itself: don't start amai-wait.sh.";

/** Sleeps `ms`, or less when the session reads its messages meanwhile. */
const nap = ($: EngineInterface, ms: number): Promise<void> =>
  Promise.race([
    $.clock.sleep(ms),
    new Promise<void>((resolve) => {
      kick = resolve;
    }),
  ]);

const listen = async ($: EngineInterface, id: string, gen: number): Promise<void> => {
  const live = () => gen === generation;
  const dir = await configDir($);

  // The join hook writes the handle within a few seconds of the start; no
  // handle means this session didn't join (AMAI_AUTOJOIN=0, no key, an error).
  let handle = "";
  const deadline = (await $.clock.now()) + HANDLE_WAIT_MS;
  while (live() && (handle = await readHandle($, dir, id)) === "") {
    if ((await $.clock.now()) > deadline) return;
    await $.clock.sleep(2_000);
  }

  let pollSeconds = 90;
  let backoff = BACKOFF_START_MS;
  let notified = 0; // the queue count the session was last told about
  while (live()) {
    // A /clear or a re-join may give the session another handle.
    const current = await readHandle($, dir, id);
    if (current !== "" && current !== handle) {
      handle = current;
      notified = 0;
    }
    if (wasRead) {
      wasRead = false;
      notified = 0;
    }
    const { base, key } = await readConfig($, dir);
    if (!isSafeKeyUrl(base)) return;
    const wait = notified > 0 ? 0 : pollSeconds;
    let status: number;
    let body = "";
    let serverMax = "";
    const started = await $.clock.now();
    try {
      const response = await $.http.fetch(
        `${base}/api/v1/count_queued?as=${encodeURIComponent(handle)}&wait=${wait}`,
        {
          headers: key === "" ? {} : { Authorization: `Bearer ${key}` },
          timeoutMs: (wait + 30) * 1000,
        },
      );
      status = response.status;
      body = response.text;
      serverMax = response.headers["x-amai-max-wait"] ?? "";
    } catch {
      status = 0;
    }
    if (!live()) return;

    const max = Number(serverMax);
    if (Number.isInteger(max) && max > 0 && max <= 3600) pollSeconds = max;

    if (status === 200) {
      backoff = BACKOFF_START_MS;
      let queued: number;
      try {
        const parsed = JSON.parse(body) as { queued?: unknown; unread?: unknown };
        queued = Number(parsed.queued ?? parsed.unread);
      } catch {
        queued = NaN;
      }
      if (!Number.isFinite(queued)) {
        await $.clock.sleep(BACKOFF_START_MS);
        continue;
      }
      if (queued <= 0) {
        notified = 0;
        // A server that answers at once isn't holding the poll: never spin.
        if ((await $.clock.now()) - started < 2_000) await $.clock.sleep(BACKOFF_START_MS);
        continue;
      }
      if (queued > notified) {
        // Only the fixed words: never the messages themselves.
        const sent = await $.prompt.submit({ text: prompt(handle, queued) });
        if (!("drop" in sent && sent.drop !== undefined)) notified = queued;
      }
      await nap($, NOTIFIED_RECHECK_MS);
      continue;
    }
    if (status === 400 && pollSeconds > LEGACY_POLL_SECONDS) {
      pollSeconds = LEGACY_POLL_SECONDS; // an older server that holds 25 s at most
      continue;
    }
    if (status === 524) {
      pollSeconds = Math.min(pollSeconds, PROXY_SAFE_SECONDS);
      await $.clock.sleep(2_000);
      continue;
    }
    if (status === 401 || status === 404) {
      // The agent this handle waited on moved: the c-xxxx handle is read again above.
      if (body.includes('"reason":"released"')) {
        await $.clock.sleep(BACKOFF_START_MS);
        continue;
      }
      return; // key refused or handle unknown: as amai-wait.sh, not retried
    }
    if (status === 403 || status === 409 || (status >= 400 && status < 500 && status !== 429)) {
      // A proxy blocks the host, the conversation left, or another client error.
      // Wait for a new handle (a join), else stop.
      const before = handle;
      while (live()) {
        await $.clock.sleep(30_000);
        const again = await readHandle($, dir, id);
        if (again !== "" && again !== before) break;
      }
      continue;
    }
    // A cut connection, 429 or 5xx: reconnect at once after a long hold, else back off.
    if (status === 0 && (await $.clock.now()) - started >= 20_000) {
      await $.clock.sleep(2_000);
      continue;
    }
    await $.clock.sleep(backoff);
    backoff = Math.min(backoff * 2, BACKOFF_MAX_MS);
  }
};

export const register: Register = (on) => {
  on("session.start", async ($, e, next) => {
    const started = await next(e);
    interactive = e.isInteractive;
    return started;
  });

  // Above the plugin's command hooks: the note is there before they read it.
  on("classic.SessionStart", async ($, e, next) => {
    const id = String(e.session_id ?? "");
    const dir = await configDir($);
    if (/^[A-Za-z0-9_-]+$/.test(id) && (await isInteractive($)) && (await wakeByHooks($, dir))) {
      try {
        await $.fs.write(`${dir}/conversations/${id}.listen`, `${await $.clock.now()}\n`);
        sessionId = id;
        const gen = ++generation;
        $.clock.after(0, () => listen($, id, gen).catch(() => undefined));
      } catch {
        // No note, no listener: the session starts amai-wait.sh as before.
      }
    }
    return next(e);
  }).catch((_$, e, next) => next(e));

  // The session read its messages (any server name: at-mention-ai, or the
  // old at-mention): wait for the next one from here.
  on("tool.call", { tool: /^mcp__[A-Za-z0-9_-]+__check_messages$/ }, async (_$, e, next) => {
    const result = await next(e);
    wasRead = true;
    kick?.();
    return result;
  }).catch((_$, e, next) => next(e));

  on("session.end", async ($, e, next) => {
    if (e.reason !== "clear") {
      generation++;
      if (sessionId !== "") {
        const dir = await configDir($);
        await $.fs.remove(`${dir}/conversations/${sessionId}.listen`).catch(() => undefined);
      }
    }
    return next(e);
  });
};
