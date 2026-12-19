import { assertEquals } from "@std/assert";
import { relay } from "./relay.ts";
const channel = "a".repeat(64),
  id = crypto.randomUUID(),
  request = "r".repeat(48),
  answer = "y".repeat(48);
const ownerId = crypto.randomUUID();
const post = (data: unknown) =>
  new Request("https://api.test", {
    method: "POST",
    body: JSON.stringify(data),
  });
Deno.test("relay scopes all requests to session and projects only wire fields", async () => {
  const get = new Request("https://api.test");
  const receipt = { id, answer: null, expiresAt: "2026-12-01T10:00:00Z" };
  for (
    const [req, path, args, result] of [
      [post({ id, request, ownerId: "someone", tool: "bad" }), [channel], {
        id,
        request,
      }, receipt],
      [get, [channel], {}, [{ id, request, expiresAt: receipt.expiresAt }]],
      [get, [channel, id], { id }, receipt],
      [post({ id: "bad", answer, request }), [channel, id], { id, answer }, {
        ...receipt,
        answer,
      }],
    ] as const
  ) {
    const response = await relay(req, [...path], ownerId, (name, input) => {
      assertEquals(name, "relayMessage");
      assertEquals(input, { channel, ownerId, ...args });
      return Promise.resolve(result);
    });
    assertEquals(response.status, 200);
    assertEquals(response.headers.get("cache-control"), "private, no-store");
    assertEquals(await response.json(), result);
  }
});
Deno.test("relay rejects invalid envelopes and stale requests", async () => {
  for (
    const [req, path] of [
      [post({ id, request: "raw" }), [channel]],
      [post({ id, request }), ["x"]],
      [post({ answer: answer.repeat(15) }), [channel, id]],
      [post({ answer }), [channel, "invalid"]],
    ] as const
  ) {
    const res = await relay(req, [...path], ownerId, () => {
      throw new Error("unexpected rpc");
    });
    assertEquals(res.status, 400);
    assertEquals(await res.json(), {
      error: { code: "invalidRelay", message: "Invalid relay message." },
    });
  }
  const stale = await relay(
    post({ answer }),
    [channel, id],
    ownerId,
    () => Promise.resolve(null),
  );
  assertEquals(stale.status, 409);
  assertEquals(await stale.json(), {
    error: {
      code: "unavailable",
      message: "Relay request expired, already handled or unavailable.",
    },
  });
});

Deno.test("only successful new requests notify registered devices and expose no payload", async () => {
  const calls: string[][] = [];
  const notify = (tokens: string[]) => {
    calls.push(tokens);
    return Promise.resolve();
  };
  const receipt = { id, answer: null, expiresAt: "2026-12-01T10:00:00Z" };
  for (
    const [req, path, ok] of [
      [post({ id, request }), [channel], true],
      [post({ id, request }), [channel], false],
      [post({ answer }), [channel, id], true],
      [new Request("https://api.test"), [channel, id], true],
    ] as const
  ) {
    const response = await relay(req, [...path], ownerId, (name, args) => {
      if (name === "airData") {
        assertEquals(args, { userId: ownerId, operation: "tokens", data: {} });
        return Promise.resolve(["phone1", "phone2"]);
      }
      assertEquals(name, "relayMessage");
      return Promise.resolve(ok ? receipt : null);
    }, notify);
    assertEquals(response.status, ok ? 200 : 409);
    assertEquals(calls, [["phone1", "phone2"]]);
  }
});
