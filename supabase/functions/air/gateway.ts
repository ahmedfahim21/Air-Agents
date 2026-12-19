import { type Data, HttpError, object, string } from "./common.ts";

// Positive list: the runtime's own approval, draft and browser controls must never
// become a second way to authorize tools through this client.
const paths: Record<string, RegExp[]> = {
  GET: [
    /^bots$/,
    /^bots\/[^/]+\/(history|runs|schedules)$/,
    /^bots\/[^/]+\/runs\/[^/]+\/events$/,
    /^connections(\/apps)?$/,
  ],
  POST: [
    /^bots$/,
    /^bots\/[^/]+\/(runs|schedules)$/,
    /^bots\/[^/]+\/runs\/[^/]+\/(cancel|questions\/[^/]+)$/,
    /^connections\/(connect|[^/]+\/revoke)$/,
  ],
  PATCH: [/^bots\/[^/]+(\/schedules\/[^/]+)?$/],
  DELETE: [/^bots\/[^/]+\/schedules\/[^/]+$/],
};

export function runtimeOrigin(value: string) {
  const url = new URL(value);
  if (
    url.username || url.password || url.pathname !== "/" || url.search ||
    url.hash ||
    (url.protocol !== "https:" &&
      !(url.protocol === "http:" &&
        ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)))
  ) {
    throw new Error("Invalid BINDU_API_ORIGIN");
  }
  return url.origin;
}

export async function gateway(
  req: Request,
  path: string,
  origin: string,
  authorization: string,
  data: Data,
  send: typeof fetch,
) {
  if (
    !path.split("/").every((part) => /^[a-zA-Z0-9_:-]+$/.test(part)) ||
    !paths[req.method]?.some((p) => p.test(path))
  ) throw new HttpError(404, "notFound", "Unknown API path.");
  const url = new URL("/api/bindu/" + path, runtimeOrigin(origin));
  const incoming = new URL(req.url);
  const headers = new Headers({ authorization });
  let body;
  if (req.method === "POST" || req.method === "PATCH") {
    body = await req.text();
    if (body.length > 256000) {
      throw new HttpError(413, "tooLarge", "Request too large.");
    }
  }
  const [resource, botId, sub, runId, action] = path.split("/");
  if (
    resource === "bots" && (sub === "runs" || sub === "schedules") &&
    (req.method === "POST" || req.method === "PATCH") && action !== "cancel"
  ) {
    const check = await send(new URL("/api/bindu/approval-policy", url), {
      headers,
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });
    const policy = check.ok ? await check.json() : null;
    if (!check.ok) await check.body?.cancel();
    if (!object(policy) || policy.externalReview !== true) {
      throw new HttpError(
        503,
        "approvalUnavailable",
        "Enable external review on Bindu before starting work.",
      );
    }
  }
  const stream = path.endsWith("/events");
  if (stream) {
    const cursor = req.headers.get("last-event-id");
    if (cursor) headers.set("last-event-id", cursor);
  }
  if (path.endsWith("/history")) {
    for (const key of ["before", "after"]) {
      const val = incoming.searchParams.get(key);
      if (val) url.searchParams.set(key, val);
    }
  }
  if (body !== undefined) headers.set("content-type", "application/json");
  const response = await send(url, {
    method: req.method,
    body,
    headers,
    redirect: "error",
    signal: stream
      ? req.signal
      : AbortSignal.any([req.signal, AbortSignal.timeout(20000)]),
  });
  if (!response.ok) {
    await response.body?.cancel();
    throw new HttpError(
      response.status >= 400 ? response.status : 502,
      "runtimeRejected",
      response.status === 429
        ? "Agent usage limit reached."
        : "Bindu could not complete this request.",
    );
  }
  if (
    (path === "bots" || (/^bots\/[^/]+$/.test(path) && req.method === "PATCH"))
  ) {
    const value = await response.json();
    const bots = req.method === "GET" ? value : [value];
    if (
      !Array.isArray(bots) ||
      !bots.every((bot) =>
        object(bot) && string(bot.id) && string(bot.name, 120) &&
        typeof bot.instructions === "string"
      )
    ) {
      throw new Error("Invalid runtime bot response");
    }
    if (bots.length) {
      await data("bots", { bots: bots.map(({ id, name }) => ({ id, name })) });
    }
    return Response.json(value, { status: response.status });
  }
  if (action === "cancel" && req.method === "POST") {
    await data("cancel", { botId, runId });
  }
  return new Response(response.body, {
    status: response.status,
    headers: {
      "content-type": stream && response.ok
        ? "text/event-stream"
        : "application/json",
      "x-content-type-options": "nosniff",
    },
  });
}
