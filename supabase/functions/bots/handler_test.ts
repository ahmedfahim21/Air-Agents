import { assertEquals, assertThrows } from "@std/assert";
import { createBotHandler } from "./handler.ts";

const origin = "https://bindu.example";
function request(token = "Bearer alice", method = "GET") {
  return new Request("https://air.example/bots?owner=bob", {
    method,
    headers: { Authorization: token, Cookie: "private", apikey: "private" },
  });
}

Deno.test("bots: only forward the requesting user's token and expose id and name", async () => {
  const calls: Request[] = [];
  const handle = createBotHandler(origin, (input, init) => {
    calls.push(new Request(input, init));
    return Promise.resolve(Response.json(
      calls.length === 1
        ? [
          {
            id: "a",
            name: "Mail",
            instructions: "private",
            lastMessage: "private",
            createdAt: "today",
          },
          { id: "b", name: "Notes", avatar: {} },
        ]
        : [],
    ));
  });
  const response = await handle(request());
  assertEquals(response.status, 200);
  assertEquals(response.headers.get("cache-control"), "private, no-store");
  assertEquals(await response.json(), {
    bots: [{ id: "a", name: "Mail" }, { id: "b", name: "Notes" }],
  });
  const second = await handle(request("Bearer bob"));
  assertEquals(second.status, 200);
  assertEquals(await second.json(), { bots: [] });
  assertEquals(calls.length, 2);
  for (const [i, call] of calls.entries()) {
    assertEquals(call.url, origin + "/api/bindu/bots");
    assertEquals(call.method, "GET");
    assertEquals(call.redirect, "error");
    assertEquals(Object.fromEntries(call.headers), {
      authorization: i ? "Bearer bob" : "Bearer alice",
    });
  }
});

Deno.test("bots: reject writes and malformed credentials before contacting Bindu", async () => {
  let calls = 0;
  const handle = createBotHandler(origin, () => {
    calls++;
    throw new Error("unexpected");
  });
  for (const method of ["POST", "PATCH", "DELETE"]) {
    const res = await handle(request("Bearer alice", method));
    assertEquals(res.status, 405);
    assertEquals(res.headers.get("allow"), "GET");
    assertEquals(await res.json(), {
      error: { code: "methodNotAllowed", message: "Use GET." },
    });
  }
  for (const token of ["", "Basic abc", "Bearer abc def"]) {
    const res = await handle(request(token));
    assertEquals(res.status, 401);
    assertEquals(await res.json(), {
      error: { code: "notSignedIn", message: "Sign in to continue." },
    });
  }
  assertEquals(calls, 0);
});

Deno.test("bots: never replace upstream errors or partial lists with successful data", async () => {
  for (
    const upstream of [
      new Response("private", { status: 401 }),
      new Response("private", { status: 403 }),
      new Response("private", { status: 500 }),
      new Response("invalid"),
      Response.json({ bots: [] }),
      Response.json([{ id: "a", name: "Mail" }, { id: "b", name: " " }]),
      Response.json([{ id: 3, name: "Mail" }]),
      null,
    ]
  ) {
    const handle = createBotHandler(origin, () => {
      if (!upstream) throw new TypeError("network");
      return Promise.resolve(upstream);
    });
    const res = await handle(request());
    const auth = upstream?.status === 401 || upstream?.status === 403;
    assertEquals(res.status, auth ? 401 : 502);
    assertEquals(await res.json(), {
      error: auth
        ? { code: "notSignedIn", message: "Sign in to continue." }
        : { code: "binduUnavailable", message: "Could not load bots." },
    });
  }
});

Deno.test("bots: require a trusted origin before sending user sessions", () => {
  for (
    const value of [
      undefined,
      "http://bindu.example",
      origin + "/path",
      "https://user@bindu.example",
      origin + "?x=1",
    ]
  ) {
    assertThrows(() => createBotHandler(value));
  }
  createBotHandler("http://127.0.0.1:3001");
});
