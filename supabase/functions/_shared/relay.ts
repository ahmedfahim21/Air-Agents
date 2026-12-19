import { fail, json } from "./respond.ts";

const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
function sealed(value: unknown, limit: number): value is string {
  return typeof value === "string" && value.length >= 40 &&
    value.length <= limit &&
    value.length % 4 === 0 && /^[a-zA-Z0-9+/]+={0,2}$/.test(value);
}

/** Owner comes from the validated session. Only the paired endpoints can open messages. */
export async function relay(
  request: Request,
  path: string[],
  ownerId: string,
  rpc: (name: string, args: Record<string, unknown>) => Promise<unknown>,
  notify?: (tokens: string[]) => Promise<void>,
): Promise<Response> {
  const [channel, id] = path;
  const invalid = () => fail(400, "invalidRelay", "Invalid relay message.");
  if (
    path.length < 1 || path.length > 2 || !/^[a-f0-9]{64}$/.test(channel) ||
    (id !== undefined && !uuid.test(id))
  ) return invalid();
  const args: Record<string, unknown> = { ownerId, channel };
  if (id) args.id = id;
  if (request.method === "POST") {
    let body;
    try {
      body = await request.json();
    } catch (error) {
      if (error instanceof SyntaxError) return invalid();
      throw error;
    }
    if (!body || typeof body !== "object") return invalid();
    if (id) {
      if (!sealed(body.answer, 512)) return invalid();
      args.answer = body.answer;
    } else {
      if (
        typeof body.id !== "string" || !uuid.test(body.id) ||
        !sealed(body.request, 131072)
      ) return invalid();
      args.id = body.id;
      args.request = body.request;
    }
  } else if (request.method !== "GET") {
    return fail(405, "methodNotAllowed", "Use GET or POST.");
  }
  const data = await rpc("relayMessage", args);
  if (data === null) {
    return fail(
      409,
      "unavailable",
      "Relay request expired, already handled or unavailable.",
    );
  }
  if (notify && args.request !== undefined) {
    const tokens = await rpc("airData", {
      userId: ownerId,
      operation: "tokens",
      data: {},
    });
    if (
      !Array.isArray(tokens) ||
      !tokens.every((token) => typeof token === "string")
    ) {
      throw new TypeError("Invalid notification token list");
    }
    if (tokens.length) await notify(tokens);
  }
  const response = json(data);
  response.headers.set("Cache-Control", "private, no-store");
  return response;
}
