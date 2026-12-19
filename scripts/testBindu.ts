// Run only against a local Bindu dev:fixture. Uses no production credentials.
import { gateway } from "../supabase/functions/air/gateway.ts";
import assert from "node:assert/strict";
const origin = "http://127.0.0.1:3001";
const run = (path: string, method = "GET", value?: unknown, user = "alice") =>
  gateway(
    new Request("http://localhost/air/" + path, {
      method,
      body: JSON.stringify(value),
    }),
    path,
    origin,
    "Bearer fixture-" + user,
    (op, data) => {
      assert.equal(op, "bots");
      assert.ok(Array.isArray(data?.bots));
      return Promise.resolve({});
    },
    fetch,
  );
const created = await (await run("bots", "POST", {
  name: "Fixture",
  instructions: "Reply in a sentence",
})).json();
assert.equal(created.name, "Fixture");
const bots = await (await run("bots")).json();
assert.ok(bots.some((b: { id: string }) => b.id === created.id));
const path = "bots/" + created.id;
const turn = await (await run(path + "/runs", "POST", { prompt: "Hello" }))
  .json();
assert.ok(turn.id);
const events = await (await run(path + "/runs/" + turn.id + "/events")).text();
assert.match(events, /completed/);
const history = await (await run(path + "/history")).json();
assert.equal(history.runs[0].id, turn.id);
await assert.rejects(run(path + "/history", "GET", undefined, "bob"), {
  status: 404,
});
console.log("Gateway fixture integration passed");
