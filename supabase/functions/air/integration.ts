// Invoked only by the disposable PostgreSQL harness. Replace network transport
// with psql, keeping authentication boundaries, policies and procedures real.
import { createHandler } from "./handler.ts";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { signedMessage } from "../_shared/deviceSignature.ts";
import assert from "node:assert/strict";

const userId = crypto.randomUUID();
const session = "h." +
  btoa(JSON.stringify({ sub: userId, amr: [{ method: "oauth" }] })) + ".test";
const project = "https://project.example";
const ownerId = createHash("sha256").update(
  JSON.stringify([project + "/auth/v1", userId]),
).digest("hex");
const key = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const point = key.publicKey.export({ format: "der", type: "spki" }).subarray(
  -65,
).toString("hex");
async function sql(query: string) {
  const { success, stdout, stderr } = await new Deno.Command("psql", {
    args: ["-XqAt", "-v", "ON_ERROR_STOP=1", "-c", query],
  }).output();
  assert(success, new TextDecoder().decode(stderr));
  return new TextDecoder().decode(stdout).trim();
}
const deviceId = await sql(`insert into auth.users(id) values ('${userId}');
 insert into public.devices("ownerId",name,"publicKey") values ('${userId}','test',decode('${point}','hex')) returning id`);
const handle = createHandler({
  project,
  origin: "https://bindu.example",
  secretKey: "test",
  publishableKey: "test",
  hookSecret: "hook",
  bundle: "test",
  development: false,
}, async (url, init) => {
  const path = new URL(String(url)).pathname;
  if (path === "/auth/v1/user") return Response.json({ id: userId });
  const args = JSON.parse(String(init?.body));
  const name = path.split("/").at(-1)!;
  assert(["airData", "airSession", "airHook"].includes(name));
  const params = Object.entries(args).map(([key, value]) => {
    assert(/^[a-zA-Z]+$/.test(key));
    const literal = typeof value === "string" ? value : JSON.stringify(value);
    return '"' + key + '" => ' + "'" + literal.replaceAll("'", "''") + "'";
  });
  const result = await sql(
    'set role service_role; select public."' + name + '"(' + params.join(",") +
      ")",
  );
  return new Response(result);
});
async function api(path: string, body?: unknown) {
  const res = await handle(
    new Request(project + "/functions/v1/air/" + path, {
      method: body ? "POST" : "GET",
      headers: {
        Authorization: "Bearer " + (path === "hooks" ? "hook" : session),
      },
      body: JSON.stringify(body),
    }),
  );
  const result = await res.json();
  assert(res.ok, JSON.stringify(result));
  return result;
}
assert.deepEqual(await api("approvals"), []);
const request = {
  ownerId,
  botId: "inbox",
  invocationId: "i",
  runId: "daily",
  connectionId: "mail",
  toolVersion: "1",
  origin: "background",
  tool: "GMAIL_SEND_EMAIL",
  arguments: { to: "a@example.com", body: "What's new?" },
};
const hook = (phase: string, result?: string) =>
  api("hooks", { ...request, phase, result });
const { approvalId, decision } = await hook("review");
assert.equal(decision, "pending");
const [item] = await api("approvals");
assert.equal(item.id, approvalId);
assert.equal(item.tier, 3);
assert.deepEqual(item.args, request);
const signature = sign(
  "sha256",
  signedMessage({
    actionId: item.id,
    argsHash: item.argsHash,
    expiresAt: item.expiresAt,
    answer: "approved",
  }),
  key.privateKey,
).toString("base64");
assert.deepEqual(
  await api("approvals/" + approvalId, {
    argsHash: item.argsHash,
    answer: "approved",
    surface: "button",
    signature,
    deviceId,
  }),
  { status: "approved" },
);
assert.deepEqual(await hook("review"), { approvalId, decision: "allow" });
const claims = await Promise.all([hook("claim"), hook("claim")]);
assert.deepEqual(claims.map((c) => c.decision).sort(), ["allow", "deny"]);
assert.deepEqual(await hook("complete", "executed"), {
  approvalId,
  decision: "allow",
});
assert.deepEqual(await api("approvals"), []);
const [final] = await api("activity");
assert.deepEqual(final, { ...item, status: "executed" });
console.log("signed HTTP approval and competing execution claims: ok");
