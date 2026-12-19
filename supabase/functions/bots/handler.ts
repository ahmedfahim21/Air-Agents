import { fail, json } from "../_shared/respond.ts";

function botSummary(value: unknown) {
  if (
    !value || typeof value !== "object" ||
    !("id" in value) || typeof value.id !== "string" || !value.id.trim() ||
    !("name" in value) || typeof value.name !== "string" || !value.name.trim()
  ) {
    throw new TypeError("Invalid Bindu bot");
  }
  return { id: value.id, name: value.name };
}

export function createBotHandler(origin: string | undefined, send = fetch) {
  if (!origin) throw new Error("BINDU_API_ORIGIN is required");
  const url = new URL(origin);
  const local = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  if (
    (url.protocol !== "https:" && !(local && url.protocol === "http:")) ||
    url.username || url.password || url.pathname !== "/" || url.search ||
    url.hash
  ) {
    throw new Error("Expected an HTTPS Bindu origin or local HTTP origin");
  }
  url.pathname = "/api/bindu/bots";

  return async (request: Request): Promise<Response> => {
    if (request.method !== "GET") {
      const response = fail(405, "methodNotAllowed", "Use GET.");
      response.headers.set("Allow", "GET");
      return response;
    }
    const authorization = request.headers.get("Authorization");
    if (!authorization || !/^Bearer [^\s,]+$/i.test(authorization)) {
      return fail(401, "notSignedIn", "Sign in to continue.");
    }

    // Bindu verifies this user's session and selects their owner actor.
    const timeout = AbortSignal.timeout(10000);
    try {
      const upstream = await send(url.href, {
        method: "GET",
        headers: { Authorization: authorization },
        redirect: "error",
        signal: AbortSignal.any([timeout, request.signal]),
      });
      if (upstream.status !== 200) {
        await upstream.body?.cancel();
        if (upstream.status === 401 || upstream.status === 403) {
          return fail(401, "notSignedIn", "Sign in to continue.");
        }
        console.error("Bindu bot list HTTP status", upstream.status);
        return fail(502, "binduUnavailable", "Could not load bots.");
      }
      const data: unknown = await upstream.json();
      if (!Array.isArray(data)) throw new TypeError("Expected a bot list");
      const response = json({ bots: data.map(botSummary) });
      response.headers.set("Cache-Control", "private, no-store");
      return response;
    } catch (error) {
      console.error(
        "Bindu bot list failed",
        error instanceof Error ? error.name : "unknown",
      );
      if (timeout.aborted) {
        return fail(504, "binduTimeout", "Loading bots timed out.");
      }
      return fail(502, "binduUnavailable", "Could not load bots.");
    }
  };
}
