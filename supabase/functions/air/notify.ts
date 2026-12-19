import { sign } from "node:crypto";
import { Buffer } from "node:buffer";
import type { Config } from "./common.ts";

function encode(value: unknown) {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

// Never disclose tool arguments, contact names or chat content on a locked device.
export async function push(
  config: Config,
  send: typeof fetch,
  tokens: string[],
  actionId?: string,
  tier?: number,
) {
  if (!tokens.length) return;
  if (!config.team || !config.pushKey || !config.pushId) {
    throw new Error("APNs configuration missing");
  }
  const host = config.development
    ? "api.sandbox.push.apple.com"
    : "api.push.apple.com";
  const content = encode({ alg: "ES256", kid: config.pushId }) + "." +
    encode({ iss: config.team, iat: Math.floor(Date.now() / 1000) });
  const jwt = content + "." + sign("sha256", Buffer.from(content), {
    key: config.pushKey.replaceAll("\\n", "\n"),
    dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  const body = JSON.stringify({
    aps: {
      alert: actionId
        ? "An agent needs your approval."
        : "Your Mac needs your approval.",
      category: actionId ? "APPROVAL" : "MAC_RELAY",
      sound: "default",
    },
    actionId,
    tier,
  });
  const receipts = await Promise.allSettled(tokens.map(async (token) => {
    const result = await send("https://" + host + "/3/device/" + token, {
      method: "POST",
      body,
      redirect: "error",
      signal: AbortSignal.timeout(4000),
      headers: {
        authorization: "bearer " + jwt,
        "apns-topic": config.bundle,
        "apns-push-type": "alert",
        "apns-expiration": "0",
      },
    });
    await result.body?.cancel();
    if (!result.ok) throw new Error("APNs HTTP " + result.status);
  }));
  const failed = receipts.filter((r) => r.status === "rejected");
  if (failed.length) {
    throw new Error(
      "APNs failed for " + failed.length + " of " + tokens.length + " devices",
    );
  }
}

// Report only stable error categories, never request bodies, credentials or upstream URLs.
export async function report(
  config: Config,
  send: typeof fetch,
  category: string,
  error: unknown,
) {
  const name = error instanceof Error ? error.name : "unknown";
  console.error(category, name);
  if (!config.sentry) return;
  try {
    const dsn = new URL(config.sentry);
    if (
      dsn.protocol !== "https:" || !dsn.username ||
      !/^\/\d+$/.test(dsn.pathname)
    ) throw new Error("Invalid Sentry DSN");
    const response = await send(
      dsn.origin + "/api" + dsn.pathname + "/store/",
      {
        method: "POST",
        redirect: "error",
        signal: AbortSignal.timeout(1500),
        headers: {
          "content-type": "application/json",
          "x-sentry-auth": "Sentry sentry_version=7, sentry_key=" +
            dsn.username,
        },
        body: JSON.stringify({
          event_id: crypto.randomUUID().replaceAll("-", ""),
          platform: "javascript",
          level: "error",
          message: category + " " + name,
        }),
      },
    );
    await response.body?.cancel();
    if (!response.ok) console.error("Sentry HTTP", response.status);
  } catch (cause) {
    console.error(
      "Sentry delivery failed",
      cause instanceof Error ? cause.name : "unknown",
    );
  }
}
