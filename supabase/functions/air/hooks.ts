import { createHash, timingSafeEqual } from "node:crypto";
import {
  checked,
  HttpError,
  object,
  readBody,
  requireValid,
  type Row,
  type Rpc,
  string,
  uuid,
} from "./common.ts";
import tools from "./tools.json" with { type: "json" };

export function policy(tool: string, args: Row) {
  const rule = Object.hasOwn(tools, tool)
    ? tools[tool as keyof typeof tools]
    : undefined;
  const tier = rule?.tier ?? 3;
  const recipient = args.recipient_email ?? args.to ?? args.recipient;
  const target = tool.startsWith("GMAIL_") && string(recipient, 254) &&
      /^[\w.+-]+@[\w.-]+$/.test(recipient)
    ? " to " + recipient
    : "";
  return { tier, summary: (rule?.description ?? "Review " + tool) + target };
}

export async function hook(
  req: Request,
  secret: string,
  rpc: Rpc,
  notify: (tokens: string[], id: string, tier: number) => Promise<void>,
) {
  const digest = (value: string) => createHash("sha256").update(value).digest();
  if (
    !secret ||
    !timingSafeEqual(
      digest(req.headers.get("authorization") ?? ""),
      digest("Bearer " + secret),
    )
  ) {
    throw new HttpError(401, "invalidHook", "Callback authentication failed.");
  }
  const payload = await readBody(req);
  const {
    phase,
    invocationId,
    ownerId,
    botId,
    runId,
    tool,
    arguments: args,
    connectionId,
    toolVersion,
    origin,
    result,
  } = payload;
  requireValid(
    [invocationId, ownerId, botId, runId, connectionId, toolVersion].every(
      (v) => string(v),
    ) &&
      string(tool, 80) && /^[A-Za-z0-9_.-]+$/.test(tool) && object(args) &&
      (origin === "background" || origin === "conversation") &&
      (phase === "complete"
        ? ["executed", "failed", "unknown"].some((v) => v === result)
        : ((phase === "claim" || phase === "review") && result === undefined)),
  );
  const { tier, summary } = policy(tool, args);
  const reply = checked(await rpc("airHook", { payload, tier, summary }));
  if (
    !object(reply) || !uuid(reply.approvalId) ||
    !["pending", "allow", "deny"].some((v) => v === reply.decision) ||
    !Array.isArray(reply.tokens)
  ) throw new Error("Invalid approval response");
  if (reply.tokens.length) await notify(reply.tokens, reply.approvalId, tier);
  return { decision: reply.decision, approvalId: reply.approvalId };
}
