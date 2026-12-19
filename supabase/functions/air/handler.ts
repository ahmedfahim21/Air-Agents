import { Buffer } from "node:buffer";
import { createHash } from "node:crypto";
import { fail, json } from "../_shared/respond.ts";
import { relay } from "../_shared/relay.ts";
import {
  checked,
  type Config,
  type Data,
  HttpError,
  object,
  readBody,
  requireValid,
  type Rpc,
  string,
  uuid,
} from "./common.ts";
import { answer, enroll } from "./security.ts";
import { hook } from "./hooks.ts";
import { gateway, runtimeOrigin } from "./gateway.ts";
import { push, report } from "./notify.ts";

export function createHandler(config: Config, send: typeof fetch = fetch) {
  const project = new URL(config.project).origin;
  const origin = runtimeOrigin(config.origin);
  const rpc: Rpc = async (name, args) => {
    const response = await send(project + "/rest/v1/rpc/" + name, {
      method: "POST",
      headers: {
        apikey: config.secretKey,
        "content-type": "application/json",
        ...(config.secretKey.startsWith("eyJ")
          ? { authorization: "Bearer " + config.secretKey }
          : {}),
      },
      body: JSON.stringify(args),
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });
    if (!response.ok) {
      console.error("RPC failed", name, response.status);
      await response.body?.cancel();
      throw new Error("Database call failed");
    }
    return await response.json();
  };
  const notify = async (tokens: string[], id?: string, tier?: number) => {
    // A notification is advisory. The action is already durable and visible in the inbox.
    try {
      await push(config, send, tokens, id, tier);
    } catch (error) {
      await report(config, send, "NotificationFailed", error);
    }
  };
  async function route(req: Request) {
    const path = new URL(req.url).pathname.replace(
      /^\/(?:functions\/v1\/)?air\//,
      "",
    );
    const parts = path.split("/");
    const [resource, id, cmd] = parts;
    const method = req.method;
    if (path === "hooks" && method === "POST") {
      return json(await hook(req, config.hookSecret, rpc, notify));
    }
    const authorization = req.headers.get("authorization");
    if (!authorization || !/^Bearer [^\s,]+$/i.test(authorization)) {
      return fail(401, "notSignedIn", "Sign in to continue.");
    }
    const auth = await send(project + "/auth/v1/user", {
      headers: { authorization, apikey: config.publishableKey },
      redirect: "error",
      signal: AbortSignal.timeout(6000),
    });
    if (!auth.ok) {
      await auth.body?.cancel();
      if (auth.status === 401 || auth.status === 403) {
        return fail(401, "notSignedIn", "Sign in to continue.");
      }
      throw new Error("Session verification unavailable");
    }
    const user = await auth.json();
    if (!object(user) || !uuid(user.id)) throw new Error("Invalid user");
    // Inspect amr only after Auth has verified the exact bearer token.
    const encoded = authorization.split(".")[1];
    let claims;
    try {
      claims = JSON.parse(Buffer.from(encoded || "", "base64url").toString());
    } catch (error) {
      if (!(error instanceof SyntaxError)) throw error;
      return fail(401, "notSignedIn", "Sign in to continue.");
    }
    if (
      !object(claims) || claims.sub !== user.id || !Array.isArray(claims.amr) ||
      !claims.amr.some((entry: unknown) =>
        object(entry) && entry.method === "oauth"
      )
    ) {
      return fail(403, "oauthRequired", "Sign in with an OAuth provider.");
    }
    const userId = user.id;
    const runtimeOwner = createHash("sha256").update(
      JSON.stringify([project + "/auth/v1", userId]),
    ).digest("hex");
    await rpc("airSession", { userId, runtimeOwner });
    const data: Data = async (operation, data = {}) =>
      checked(await rpc("airData", { userId, operation, data }));
    if (resource === "relay") {
      return relay(req, parts.slice(1), userId, rpc, notify);
    }
    if (resource === "bots" || resource === "connections") {
      return gateway(req, path, origin, authorization, data, send);
    }
    if (
      method === "GET" &&
      ["devices", "preferences", "places", "approvals", "activity"].includes(
        path,
      )
    ) return json(await data(path));
    if (method === "POST" && path === "devices/challenge") {
      return json(await data("challenge"));
    }
    if (method === "POST" && path === "devices") {
      return json(await enroll(data, await readBody(req), config), 201);
    }
    if (
      method === "DELETE" && resource === "devices" && parts.length === 2 &&
      uuid(id)
    ) return json(await data("revoke", { deviceId: id }));
    if (method === "POST" && resource === "approvals" && parts.length === 2) {
      return json(await answer(data, id, await readBody(req)));
    }
    if (
      path === "notifications" && (method === "POST" || method === "DELETE")
    ) {
      const { token } = await readBody(req);
      requireValid(string(token) && /^[a-f0-9]{64,200}$/i.test(token));
      return json(
        await data(method === "POST" ? "register" : "unregister", {
          token: token.toLowerCase(),
        }),
      );
    }
    if (path === "preferences" && method === "PUT") {
      const value = await readBody(req);
      requireValid(
        Object.keys(value).every((key) =>
          ["agents", "gestures", "captions", "speakReplies", "publicMode"]
            .includes(key)
        ),
      );
      for (const key of ["gestures", "captions", "speakReplies"]) {
        requireValid(!(key in value) || typeof value[key] === "boolean");
      }
      requireValid(
        !("publicMode" in value) ||
          ["ask", "chime", "off"].some((mode) => mode === value.publicMode),
      );
      if ("agents" in value) {
        requireValid(object(value.agents));
        for (const [id, style] of Object.entries(value.agents)) {
          requireValid(
            string(id) && object(style) && Object.keys(style).every((k) =>
              ["angle", "color", "shape", "voice"].includes(k)
            ) &&
              typeof style.angle === "number" && Math.abs(style.angle) <= 180 &&
              typeof style.color === "number" &&
              Number.isInteger(style.color) && style.color >= 0 &&
              style.color < 8 &&
              typeof style.shape === "number" &&
              Number.isInteger(style.shape) && style.shape >= 0 &&
              style.shape < 5 &&
              (!("voice" in style) || string(style.voice)),
          );
        }
      }
      return json(await data("preferences", { value }));
    }
    if (path === "places" && method === "POST") {
      const { name, description, instructions, latitude, longitude } =
        await readBody(req);
      requireValid(
        string(name, 120) && string(description, 500) &&
          string(instructions, 20000) &&
          typeof latitude === "number" && Math.abs(latitude) <= 90 &&
          typeof longitude === "number" && Math.abs(longitude) <= 180,
      );
      return json(
        await data("publish", {
          name,
          description,
          instructions,
          latitude,
          longitude,
        }),
        201,
      );
    }
    if (resource === "places" && uuid(id)) {
      if (method === "DELETE" && parts.length === 2) {
        return json(await data("unpublish", { id }));
      }
      if (method === "POST" && cmd === "join" && parts.length === 3) {
        const template = await data("place", { id });
        if (
          !object(template) || !string(template.name, 120) ||
          !string(template.instructions, 20000)
        ) throw new Error("Invalid place");
        const reviewed = await readBody(req);
        requireValid(reviewed.instructions === template.instructions);
        return gateway(
          new Request(req.url, {
            method: "POST",
            body: JSON.stringify(template),
            signal: req.signal,
          }),
          "bots",
          origin,
          authorization,
          data,
          send,
        );
      }
    }
    return fail(404, "notFound", "Unknown API path.");
  }
  return async (req: Request) => {
    let res: Response;
    try {
      res = await route(req);
    } catch (error) {
      if (error instanceof HttpError) {
        res = fail(error.status, error.code, error.message);
      } else {
        await report(config, send, "AirRequestFailed", error);
        res = fail(
          502,
          "serviceUnavailable",
          "Could not confirm the result. Check activity before retrying.",
        );
      }
    }
    res.headers.set("cache-control", "private, no-store");
    return res;
  };
}
