// Generated clients use fetch; no runtime package or global authentication state.
export type Outcome<T, E> =
  | { kind: "pending"; runId: string; retryAfter: number }
  | { kind: "completed"; result: T }
  | { kind: "rejected"; error: E }
  | { kind: "declined" }
  | { kind: "failed"; message: string }
  | { kind: "conflict"; body: unknown }
  | { kind: "transport_error"; status: number; body: unknown };
export type Invocation<I> =
  | { submit: I; key: string; at?: number; signal?: AbortSignal }
  | { resume: string; signal?: AbortSignal };
export type ClientOptions = {
  baseUrl: string;
  token: string | (() => string | Promise<string>);
  fetch?: typeof fetch;
};

function transport(options: ClientOptions) {
  const base = new URL(options.baseUrl);
  if (!['http:', 'https:'].includes(base.protocol) || base.username || base.password || base.search || base.hash)
    throw new Error("Expected an HTTP(S) base URL without credentials, query or fragment");
  return async <T, E>(operation: string, call: Invocation<unknown> | { input: unknown; signal?: AbortSignal }): Promise<Outcome<T, E>> => {
    const resuming = "resume" in call;
    const url = new URL(encodeURIComponent(operation), base.href.replace(/\/?$/, "/"));
    if (resuming) url.searchParams.set("run_id", call.resume);
    const headers = new Headers({ Authorization: "Bearer " +
      (typeof options.token === "function" ? await options.token() : options.token) });
    if (!resuming) headers.set("Content-Type", "application/json");
    if ("submit" in call) {
      headers.set("Idempotency-Key", call.key);
      if (call.at !== undefined) headers.set("X-UF-Run-At", String(call.at));
    }
    const response = await (options.fetch ?? fetch)(url, {
      method: resuming ? "GET" : "POST", headers, signal: call.signal,
      redirect: "error", // Never forward credentials or replay a submission on redirect.
      body: resuming ? undefined : JSON.stringify("submit" in call ? call.submit : call.input),
    });
    if (response.status === 202) {
      const location = response.headers.get("Location");
      const next = location ? new URL(location, url) : null;
      const runId = next?.searchParams.get("run_id");
      if (!next || !runId || next.origin !== url.origin || next.pathname !== url.pathname)
        throw new Error("Invalid UF resume Location");
      const seconds = Number(response.headers.get("Retry-After") ?? 1);
      return { kind: "pending", runId, retryAfter: Number.isFinite(seconds) && seconds >= 0 ? seconds : 1 };
    }
    const raw = await response.text();
    let body: unknown;
    try { body = JSON.parse(raw); } catch {
      if (response.status === 200 || response.status === 422) throw new Error("Invalid UF JSON response");
      body = raw;
    }
    const payload = body && typeof body === "object" ? body as Record<string, unknown> : {};
    if (response.status === 200) return { kind: "completed", result: body as T };
    if (response.status === 422 && "error" in payload)
      return { kind: "rejected", error: payload.error as E };
    if (response.status === 409)
      return payload.code === "approval_declined" ? { kind: "declined" } : { kind: "conflict", body };
    if (response.status === 503 && payload.code === "run_failed")
      return { kind: "failed", message: String(payload.error) };
    return { kind: "transport_error", status: response.status, body };
  };
}

function pause(ms: number, signal?: AbortSignal): Promise<void> {
  signal?.throwIfAborted();
  return new Promise((resolve, reject) => {
    const abort = () => { clearTimeout(timer); reject(signal!.reason); };
    const timer = setTimeout(() => { signal?.removeEventListener("abort", abort); resolve(); }, ms);
    signal?.addEventListener("abort", abort, { once: true });
  });
}

// Poll only a known run. Submission is never retried automatically.
export async function waitFor<T, E>(
  resume: (runId: string, signal?: AbortSignal) => Promise<Outcome<T, E>>,
  pending: Extract<Outcome<T, E>, { kind: "pending" }>,
  options: { signal?: AbortSignal; maxPolls?: number; retries?: number } = {},
): Promise<Outcome<T, E>> {
  let delay = pending.retryAfter * 1000;
  let failures = 0;
  const maxPolls = options.maxPolls ?? 60, retries = options.retries ?? 2;
  if (!Number.isInteger(maxPolls) || maxPolls < 1 || !Number.isInteger(retries) || retries < 0)
    throw new Error("Expected a positive maxPolls and nonnegative retries");
  for (let n = 0; n < maxPolls; n++) {
    await pause(Math.min(Math.max(delay, 50), 30000), options.signal);
    let outcome: Outcome<T, E>;
    try { outcome = await resume(pending.runId, options.signal); }
    catch (error) {
      options.signal?.throwIfAborted();
      if (failures++ >= retries) throw error;
      delay = 250 * 2 ** Math.min(failures, 6); continue;
    }
    if (outcome.kind === "transport_error" && [429, 502, 503, 504].includes(outcome.status)) {
      if (failures++ >= retries) return outcome;
      delay = 250 * 2 ** Math.min(failures, 6); continue;
    }
    failures = 0;
    if (outcome.kind !== "pending") return outcome;
    if (outcome.runId !== pending.runId) throw new Error("UF returned a different run ID");
    delay = outcome.retryAfter * 1000;
  }
  throw new Error("UF polling limit reached; resume the same run later");
}
