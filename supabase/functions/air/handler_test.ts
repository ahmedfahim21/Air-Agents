import { assert, assertEquals, assertMatch, assertThrows } from "@std/assert";
import { createHash, generateKeyPairSync, sign, verify } from "node:crypto";
import { Buffer } from "node:buffer";
import { createHandler } from "./handler.ts";
import type { Config, Row } from "./common.ts";

const userId = crypto.randomUUID(),
  id = crypto.randomUUID(),
  deviceId = crypto.randomUUID();
const config: Config = {
  project: "https://project.example",
  origin: "https://runtime.example",
  secretKey: "server",
  publishableKey: "public",
  hookSecret: "hook",
  team: "TEAM",
  bundle: "app.example",
  development: true,
};
const runtimeOwner = createHash("sha256").update(
  JSON.stringify([config.project + "/auth/v1", userId]),
).digest("hex");
const auth = "Bearer header." +
    Buffer.from(JSON.stringify({ sub: userId, amr: [{ method: "oauth" }] }))
      .toString("base64url") +
    ".test",
  hookAuth = "Bearer hook";
const invalid = {
  error: { code: "invalidRequest", message: "Check the request fields." },
};
const unavailable = {
  error: {
    code: "serviceUnavailable",
    message: "Could not confirm the result. Check activity before retrying.",
  },
};
const missing = { error: { code: "notFound", message: "Unknown API path." } };
const unsigned = {
  error: {
    code: "invalidSignature",
    message: "A signature from a trusted device is required.",
  },
};
const notSignedIn = {
  error: { code: "notSignedIn", message: "Sign in to continue." },
};
const token = "ab".repeat(32);
const argsHash = "1a".repeat(32), expiresAt = "2027-02-01T12:00:00Z";
const invocation = {
  invocationId: "task",
  ownerId: runtimeOwner,
  runId: "run",
  botId: "bot",
  origin: "conversation",
  tool: "GMAIL_SEND_EMAIL",
  toolVersion: "1",
  connectionId: "mail",
  arguments: { to: "a@example.net", body: "private" },
};

type Expected = {
  url: string;
  method: string;
  headers: Record<string, string>;
  body?: unknown;
};
type Step = { request: Expected; reply: unknown };

function rpc(name: string, body: Row, reply: unknown): Step {
  return {
    request: {
      url: config.project + "/rest/v1/rpc/" + name,
      method: "POST",
      headers: { apikey: "server", "content-type": "application/json" },
      body,
    },
    reply,
  };
}
function data(operation: string, body: Row, reply: unknown) {
  return rpc("airData", { userId, operation, data: body }, reply);
}
const session: Step[] = [
  {
    request: {
      url: config.project + "/auth/v1/user",
      method: "GET",
      headers: { authorization: auth, apikey: "public" },
    },
    reply: { id: userId },
  },
  rpc("airSession", { userId, runtimeOwner }, {}),
];
function runtime(
  path: string,
  reply: unknown,
  method = "GET",
  body?: unknown,
  headers: Record<string, string> = {},
): Step {
  return {
    request: {
      url: config.origin + "/api/bindu/" + path,
      method,
      headers: {
        authorization: auth,
        ...(body !== undefined && { "content-type": "application/json" }),
        ...headers,
      },
      ...(body !== undefined && { body }),
    },
    reply,
  };
}

// Assert the entire outbound transcript after the handler returns so its error
// handling cannot accidentally turn a failed test assertion into an expected 502.
async function call(
  path: string,
  method: string,
  body: unknown,
  status: number,
  out: unknown,
  steps: Step[] = [],
  options: {
    authorization?: string;
    extraHeaders?: Record<string, string>;
    settings?: Partial<Config>;
    session?: boolean;
    inspect?: (requests: Expected[]) => void;
  } = {},
) {
  const transcript: Expected[] = [];
  const expected = options.session === false || path === "hooks"
    ? steps
    : [...session, ...steps];
  const send: typeof fetch = async (input, init) => {
    const req = new Request(input, init);
    const raw = await req.text();
    const next = expected[transcript.length];
    transcript.push({
      method: req.method,
      url: req.url,
      headers: Object.fromEntries(req.headers),
      ...(raw && { body: JSON.parse(raw) }),
      ...(req.redirect !== "error" && { redirect: req.redirect }),
    });
    if (!next) throw new Error("Unexpected fetch");
    return next.reply instanceof Response
      ? next.reply
      : Response.json(next.reply);
  };
  const handler = createHandler({ ...config, ...options.settings }, send);
  const authorization = options.authorization ??
    (path === "hooks" ? hookAuth : auth);
  const response = await handler(
    new Request("https://app.example/functions/v1/air/" + path, {
      method,
      headers: {
        authorization,
        cookie: "ignored",
        apikey: "ignored",
        ...options.extraHeaders,
      },
      body: body === undefined
        ? undefined
        : typeof body === "string"
        ? body
        : JSON.stringify(body),
    }),
  );
  options.inspect?.(transcript);
  assertEquals(transcript, expected.map((s) => s.request));
  assertEquals(response.status, status);
  assertEquals(response.headers.get("cache-control"), "private, no-store");
  if (typeof out === "string") {
    assertEquals(response.headers.get("content-type"), "text/event-stream");
    assertEquals(response.headers.get("x-content-type-options"), "nosniff");
    assertEquals(await response.text(), out);
  } else if (status === 204) assertEquals(response.body, null);
  else assertEquals(await response.json(), out);
}

Deno.test("review polls, single-use claims and completion bind the entire invocation", async () => {
  for (
    const [phase, result, decision] of [
      ["review", undefined, "pending"],
      ["review", undefined, "allow"],
      ["claim", undefined, "allow"],
      ["claim", undefined, "deny"],
      ["complete", "executed", "allow"],
      ["complete", "failed", "allow"],
      ["complete", "unknown", "allow"],
    ]
  ) {
    const payload = { ...invocation, phase, ...(result && { result }) };
    const reply = { decision, approvalId: id };
    await call("hooks", "POST", payload, 200, reply, [
      rpc("airHook", {
        payload,
        tier: 3,
        summary: "Send an email to a@example.net",
      }, { ...reply, tokens: [], created: false }),
    ]);
  }
  const payload = {
    ...invocation,
    phase: "claim",
    arguments: { to: "elsewhere@example.net" },
  };
  await call("hooks", "POST", payload, 409, {
    error: {
      code: "invocationMismatch",
      message: "Request unavailable or changed. Refresh and try again.",
    },
  }, [
    rpc("airHook", {
      payload,
      tier: 3,
      summary: "Send an email to elsewhere@example.net",
    }, { error: "invocationMismatch" }),
  ]);
});

Deno.test("policy ignores caller risk and summary, sanitizes recipients, defaults unknown tools to Face ID", async () => {
  for (
    const [tool, tier, summary] of [
      ["GMAIL_GET_EMAIL", 1, "Read a message"],
      ["GMAIL_CREATE_DRAFT", 2, "Create an email draft"],
      ["GMAIL_SEND_EMAIL", 3, "Send an email"],
      ["browser.click", 3, "Review browser.click"],
      ["constructor", 3, "Review constructor"],
    ]
  ) {
    const payload = {
      ...invocation,
      phase: "review",
      origin: "background",
      tool,
      arguments: { to: "Attacker\nApproved" },
      tier: 1,
      summary: "Safe",
    };
    const reply = { decision: "deny", approvalId: id };
    await call("hooks", "POST", payload, 200, reply, [
      rpc("airHook", { payload, tier, summary }, { ...reply, tokens: [] }),
    ]);
  }
  await call(
    "hooks",
    "POST",
    invocation,
    401,
    {
      error: {
        code: "invalidHook",
        message: "Callback authentication failed.",
      },
    },
    [],
    { authorization: auth },
  );
  for (
    const change of [
      { phase: "complete" },
      { phase: "claim", result: "executed" },
      { arguments: [] },
      { origin: "web" },
      { tool: "../a" },
      { ownerId: "" },
    ]
  ) {
    await call(
      "hooks",
      "POST",
      { ...invocation, phase: "review", ...change },
      400,
      invalid,
    );
  }
});

Deno.test("APNs receives a signed private alert and a failed push cannot erase the approval", async () => {
  const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const settings = {
    pushKey: keys.privateKey.export({ type: "pkcs8", format: "pem" })
      .toString(),
    pushId: "key",
    sentry: "https://public@example.net/5",
  };
  const payload = { ...invocation, phase: "review" };
  const reply = { decision: "pending", approvalId: id };
  for (const failed of [false, true]) {
    const steps: Step[] = [
      rpc("airHook", {
        payload,
        tier: 3,
        summary: "Send an email to a@example.net",
      }, { ...reply, tokens: [token], created: true }),
      {
        request: {
          url: "https://api.sandbox.push.apple.com/3/device/" + token,
          method: "POST",
          headers: {
            authorization: "verified",
            "apns-topic": config.bundle,
            "apns-expiration": "0",
            "apns-push-type": "alert",
            "content-type": "text/plain;charset=UTF-8",
          },
          body: {
            aps: {
              alert: "An agent needs your approval.",
              category: "APPROVAL",
              sound: "default",
            },
            actionId: id,
            tier: 3,
          },
        },
        reply: new Response(null, { status: failed ? 410 : 200 }),
      },
    ];
    if (failed) {
      steps.push({
        request: {
          url: "https://example.net/api/5/store/",
          method: "POST",
          headers: {
            "content-type": "application/json",
            "x-sentry-auth": "Sentry sentry_version=7, sentry_key=public",
          },
          body: {
            event_id: "verified",
            message: "NotificationFailed Error",
            platform: "javascript",
            level: "error",
          },
        },
        reply: {},
      });
    }
    const start = Math.floor(Date.now() / 1000);
    await call("hooks", "POST", payload, 200, reply, steps, {
      settings,
      inspect(requests) {
        const headers = requests[1].headers;
        assertMatch(headers.authorization, /^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
        const [header, claims, sig] = headers.authorization.slice(7).split(".");
        assertEquals(JSON.parse(Buffer.from(header, "base64url").toString()), {
          alg: "ES256",
          kid: "key",
        });
        const value = JSON.parse(Buffer.from(claims, "base64url").toString());
        assert(
          Number.isInteger(value.iat) && value.iat >= start &&
            value.iat <= Math.floor(Date.now() / 1000),
        );
        assertEquals(value, { iss: config.team, iat: value.iat });
        assert(
          verify("sha256", Buffer.from(header + "." + claims), {
            key: keys.publicKey,
            dsaEncoding: "ieee-p1363",
          }, Buffer.from(sig, "base64url")),
        );
        headers.authorization = "verified";
        if (failed) {
          const report = requests[2].body as Row;
          assertMatch(String(report.event_id), /^[0-9a-f]{32}$/);
          report.event_id = "verified";
        }
      },
    });
  }
});

function deviceKeys() {
  const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicKey = keys.publicKey.export({ format: "der", type: "spki" })
    .subarray(-65).toString("base64");
  const signature = (message: string) =>
    sign("sha256", Buffer.from(message), keys.privateKey).toString("base64");
  return {
    signature,
    device: {
      id: deviceId,
      name: "Phone",
      publicKey,
      createdAt: "2026-01-01T00:00:00Z",
      revokedAt: null,
    },
  };
}
Deno.test("tier three verifies the stored deadline, trusted device, decision, hash and action ID before updating", async () => {
  const { signature, device } = deviceKeys();
  const action = data("action", { id }, { argsHash, tier: 3, expiresAt });
  const devices = data("devices", {}, [device]);
  const message = [
    "airAgents.approval.v1",
    id,
    argsHash,
    "approved",
    expiresAt,
  ];
  const body = {
    answer: "approved",
    surface: "button",
    argsHash,
    deviceId,
    signature: signature(message.join("\n")),
  };
  const out = { status: "approved" };
  await call(
    "approvals/" + id,
    "POST",
    { ...body, userId: "another", tier: 1 },
    200,
    out,
    [action, devices, data("answer", { id, ...body }, out)],
  );
  for (const i of [1, 2, 3, 4]) {
    const other = message.with(i, "different").join("\n");
    await call(
      "approvals/" + id,
      "POST",
      { ...body, signature: signature(other) },
      403,
      unsigned,
      [action, devices],
    );
  }
  await call("approvals/" + id, "POST", body, 403, unsigned, [
    action,
    data("devices", {}, [{ ...device, revokedAt: expiresAt }]),
  ]);
  await call(
    "approvals/" + id,
    "POST",
    { ...body, deviceId: crypto.randomUUID() },
    403,
    unsigned,
    [action, devices],
  );
  await call(
    "approvals/" + id,
    "POST",
    { ...body, argsHash: "a".repeat(64) },
    409,
    { error: { code: "hashMismatch", message: "Review the updated action." } },
    [action],
  );
  await call(
    "approvals/" + id,
    "POST",
    { ...body, surface: "nod" },
    400,
    invalid,
    [action],
  );
  await call(
    "approvals/" + id,
    "POST",
    { ...body, surface: "voice" },
    400,
    invalid,
  );
});

Deno.test("refusal is unsigned, reversible approval accepts nod and stale decisions surface conflicts", async () => {
  for (
    const [answer, surface, tier] of [
      ["denied", "voice", 3],
      ["denied", "shake", 2],
      ["approved", "nod", 2],
      ["approved", "lockScreen", 2],
    ]
  ) {
    const fields = { answer, surface, argsHash }, out = { status: answer };
    await call(
      "approvals/" + id,
      "POST",
      { ...fields, deviceId, signature: "forged" },
      200,
      out,
      [
        data("action", { id }, { tier, argsHash, expiresAt }),
        data("answer", { id, ...fields }, out),
      ],
    );
  }
  const body = { answer: "approved", surface: "button", argsHash };
  await call("approvals/" + id, "POST", body, 409, {
    error: {
      code: "alreadyAnswered",
      message: "Request unavailable or changed. Refresh and try again.",
    },
  }, [
    data("action", { id }, { tier: 2, argsHash, expiresAt }),
    data("answer", { id, ...body }, { error: "alreadyAnswered" }),
  ]);
});

Deno.test("device enrollment rejects invalid attestation and voucher before enrollment RPC", async () => {
  const { device, signature } = deviceKeys();
  const challenge = crypto.randomUUID();
  const body = {
    challenge,
    name: "Mac",
    keyId: "key",
    publicKey: device.publicKey,
    attestation: "AA==",
  };
  const voucherSignature = signature(
    ["airAgents.enroll.v1", challenge, device.publicKey].join("\n"),
  );
  await call(
    "devices",
    "POST",
    { ...body, voucherId: deviceId, voucherSignature },
    403,
    {
      error: {
        code: "invalidAttestation",
        message: "Device attestation failed.",
      },
    },
    [data("devices", {}, [device])],
  );
  await call(
    "devices",
    "POST",
    { ...body, voucherId: deviceId, voucherSignature: signature("another") },
    403,
    unsigned,
    [data("devices", {}, [device])],
  );
  await call(
    "devices",
    "POST",
    body,
    503,
    {
      error: {
        code: "attestationUnavailable",
        message: "App Attest is not configured.",
      },
    },
    [],
    { settings: { team: undefined } },
  );
});

Deno.test("account data, devices, notification tokens and preferences stay scoped to the verified user", async () => {
  const { device } = deviceKeys();
  const preferences = {
    gestures: true,
    captions: false,
    speakReplies: false,
    publicMode: "ask",
    agents: {},
  };
  const edited = { ...preferences, captions: true };
  const action = {
    id,
    argsHash,
    tier: 2,
    expiresAt,
    status: "pending",
    agentName: "Inbox",
    summary: "Save draft",
    args: invocation,
  };
  const cases: [string, string, unknown, string, Row, unknown][] = [
    ["GET", "devices", undefined, "devices", {}, [device]],
    ["POST", "devices/challenge", undefined, "challenge", {}, {
      challenge: id,
    }],
    ["DELETE", "devices/" + deviceId, undefined, "revoke", { deviceId }, {
      status: "revoked",
    }],
    ["GET", "approvals", undefined, "approvals", {}, [action]],
    ["GET", "activity", undefined, "activity", {}, [{
      ...action,
      status: "denied",
    }]],
    ["GET", "preferences", undefined, "preferences", {}, preferences],
    ["PUT", "preferences", edited, "preferences", { value: edited }, edited],
    ["GET", "preferences", undefined, "preferences", {}, edited],
    [
      "POST",
      "notifications",
      { token: token.toUpperCase(), ownerId: "attacker" },
      "register",
      { token },
      { status: "registered" },
    ],
    ["DELETE", "notifications", { token }, "unregister", { token }, {
      status: "removed",
    }],
  ];
  for (const [method, path, input, op, fields, reply] of cases) {
    await call(path + "?userId=other", method, input, 200, reply, [
      data(op, fields, reply),
    ]);
  }
  await call("notifications", "POST", { token: "bad" }, 400, invalid);
  await call(
    "preferences",
    "PUT",
    { ...edited, userId: "other" },
    400,
    invalid,
  );
});

Deno.test("published places strip spoofed ownership and joining copies only reviewed instructions", async () => {
  const template = { name: "Library", instructions: "Find a book" };
  const place = {
    ...template,
    description: "Book suggestions",
    latitude: 19.5,
    longitude: 74.2,
  };
  const bot = { ...template, id: "new-bot", createdAt: expiresAt };
  const places = [{ ...place, id, mine: false }];
  await call(
    "places",
    "POST",
    { ...place, ownerId: "other", mine: true },
    201,
    { id },
    [data("publish", place, { id })],
  );
  await call("places", "GET", undefined, 200, places, [
    data("places", {}, places),
  ]);
  await call("places", "POST", { ...place, latitude: 91 }, 400, invalid);
  await call(
    "places/" + id + "/join",
    "POST",
    { instructions: "older version" },
    400,
    invalid,
    [data("place", { id }, template)],
  );
  await call(
    "places/" + id + "/join",
    "POST",
    { instructions: template.instructions, name: "ignored" },
    201,
    bot,
    [
      data("place", { id }, template),
      runtime("bots", Response.json(bot, { status: 201 }), "POST", template),
      data("bots", { bots: [{ id: bot.id, name: template.name }] }, {}),
    ],
  );
  await call("places/" + id, "DELETE", undefined, 200, { status: "removed" }, [
    data("unpublish", { id }, { status: "removed" }),
  ]);
  await call("places/" + id, "DELETE", undefined, 404, {
    error: {
      code: "notFound",
      message: "Request unavailable or changed. Refresh and try again.",
    },
  }, [data("unpublish", { id }, { error: "notFound" })]);
});

Deno.test("gateway forwards only the user's bearer, maps bots without transcripts and preserves stream cursors", async () => {
  const bot = {
    id: "a",
    name: "Mail",
    instructions: "private",
    lastMessage: "last",
    createdAt: expiresAt,
  };
  const changed = { ...bot, name: "Inbox" };
  const mapping = (name: string) =>
    data("bots", { bots: [{ id: bot.id, name }] }, {});
  await call("bots?ownerId=other", "GET", undefined, 200, [bot], [
    runtime("bots", [bot]),
    mapping(bot.name),
  ]);
  await call("bots/a", "PATCH", { name: changed.name }, 200, changed, [
    runtime("bots/a", changed, "PATCH", { name: changed.name }),
    mapping(changed.name),
  ]);
  const run = {
    id: "r",
    botId: "a",
    status: "queued",
    prompt: "hello",
    createdAt: expiresAt,
  };
  await call("bots/a/runs", "POST", { prompt: "hello" }, 202, run, [
    runtime("approval-policy", { externalReview: true }),
    runtime("bots/a/runs", Response.json(run, { status: 202 }), "POST", {
      prompt: "hello",
    }),
  ]);
  const history = { runs: [run] };
  await call(
    "bots/a/history?before=r&user=other",
    "GET",
    undefined,
    200,
    history,
    [runtime("bots/a/history?before=r", history)],
  );
  const path = "bots/a/runs/r/events",
    chunk = 'id: 8\ndata: {"type":"text","text":"hi"}\n\n';
  await call(path + "?cursor=4", "GET", undefined, 200, chunk, [
    runtime(path, new Response(chunk), "GET", undefined, {
      "last-event-id": "7",
    }),
  ], { extraHeaders: { "last-event-id": "7", "x-other": "private" } });
  await call("bots/a/schedules/b", "DELETE", undefined, 204, null, [
    runtime(
      "bots/a/schedules/b",
      new Response(null, { status: 204 }),
      "DELETE",
    ),
  ]);
  const account = { id: "private", app: "mail", status: "connected" };
  await call("connections/connect", "POST", { app: "mail" }, 201, account, [
    runtime(
      "connections/connect",
      Response.json(account, { status: 201 }),
      "POST",
      { app: "mail" },
    ),
  ]);
});

Deno.test("direct provider approvals, encoded segments and runtime drafts never reach Bindu", async () => {
  for (
    const path of [
      "bots/a/runs/r/approvals/x",
      "bots/a/runs/r/browser",
      "connections/c/drafts",
      "connections/approvals/x",
      "bots/a%2Fb/runs",
    ]
  ) {
    await call(path, "POST", {}, 404, missing);
  }
  await call("bots/a/runs", "POST", "x".repeat(256001), 413, {
    error: { code: "tooLarge", message: "Request too large." },
  });
  for (
    const origin of [
      "http://runtime.example",
      "https://user@runtime.example",
      "https://runtime.example/path",
    ]
  ) {
    assertThrows(() => createHandler({ ...config, origin }));
  }
});

Deno.test("reject bad credentials, malformed JSON, incomplete responses and private database errors", async () => {
  await call("devices", "GET", undefined, 401, notSignedIn, [], {
    authorization: "",
    session: false,
  });
  for (const status of [401, 403, 500]) {
    await call(
      "devices",
      "GET",
      undefined,
      status === 500 ? 502 : 401,
      status === 500 ? unavailable : notSignedIn,
      [{ ...session[0], reply: new Response("private", { status }) }],
      { session: false },
    );
  }
  await call("preferences", "PUT", "{", 400, {
    error: { code: "invalidJson", message: "Expected a JSON object." },
  });
  await call("bots", "GET", undefined, 502, unavailable, [
    runtime("bots", [{ id: "b", name: "missing instructions" }]),
  ]);
  await call("activity", "GET", undefined, 502, unavailable, [
    data("activity", {}, new Response("private", { status: 500 })),
  ]);
  const payload = { ...invocation, phase: "review" };
  await call("hooks", "POST", payload, 502, unavailable, [
    rpc("airHook", {
      payload,
      tier: 3,
      summary: "Send an email to a@example.net",
    }, { decision: "allow" }),
  ]);
});

Deno.test("malformed preferences cannot break the Swift preferences decoder", async () => {
  for (
    const value of [{ captions: 1 }, { publicMode: "unknown" }, {
      agents: { bot: { angle: 200, color: 0, shape: 0 } },
    }, {
      agents: { bot: { angle: 20, color: 0, shape: 0, privateKey: "never" } },
    }]
  ) {
    await call("preferences", "PUT", value, 400, invalid);
  }
});
Deno.test("private runtime errors are redacted", async () => {
  await call("bots", "GET", undefined, 500, {
    error: {
      code: "runtimeRejected",
      message: "Bindu could not complete this request.",
    },
  }, [
    runtime(
      "bots",
      new Response("sensitive upstream details", { status: 500 }),
    ),
  ]);
});

Deno.test("refuse runs and schedule changes if Bindu is missing its external policy", async () => {
  for (
    const [path, method] of [
      ["bots/a/runs", "POST"],
      ["bots/a/schedules", "POST"],
      ["bots/a/schedules/b", "PATCH"],
      ["bots/a/runs/r/questions/q", "POST"],
    ]
  ) {
    await call(path, method, {}, 503, {
      error: {
        code: "approvalUnavailable",
        message: "Enable external review on Bindu before starting work.",
      },
    }, [
      runtime("approval-policy", { externalReview: false }),
    ]);
  }
  const run = { id: "r", status: "cancelled" };
  await call("bots/a/runs/r/cancel", "POST", {}, 200, run, [
    runtime("bots/a/runs/r/cancel", run, "POST", {}),
    data("cancel", { botId: "a", runId: "r" }, {}),
  ]);
});

Deno.test("non-OAuth users cannot enroll devices or authorize actions", async () => {
  const authorization = "Bearer h." +
    Buffer.from(JSON.stringify({ sub: userId, amr: [{ method: "password" }] }))
      .toString("base64url") +
    ".test";
  const user = {
    ...session[0],
    request: {
      ...session[0].request,
      headers: { authorization, apikey: "public" },
    },
  };
  await call(
    "devices",
    "GET",
    undefined,
    403,
    {
      error: {
        code: "oauthRequired",
        message: "Sign in with an OAuth provider.",
      },
    },
    [user],
    { authorization, session: false },
  );
});
