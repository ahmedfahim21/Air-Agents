# Air Agents

Agents that work across your accounts while you get on with your day. They sit around your
head, speak from where they sit, and never act without your nod.

[Bindu](https://github.com/mittal-parth/bindu) is the agent runtime. Air Agents owns the iOS
experience and signed approval gate. The first integration lists bots. It cannot start runs,
answer Bindu approvals or execute tools. The Bedrock script remains a standalone experiment.

## List bots locally

Use Deno 2. Start Bindu with `pnpm dev:fixture` in its checkout, then run this in Air Agents.

```bash
BINDU_API_ORIGIN=http://127.0.0.1:3001 deno run --allow-env=BINDU_API_ORIGIN \
  --allow-net=0.0.0.0:8000,127.0.0.1:3001 supabase/functions/bots/index.ts
```

In another terminal, request the fixture account's bot list.

```bash
curl --fail-with-body -H 'Authorization: Bearer fixture-alice' http://localhost:8000/bots
```

`GET /bots` returns `{"bots":[{"id":"…","name":"…"}]}`. Only use fixture tokens locally.
For real accounts, set `BINDU_API_ORIGIN` to your trusted Bindu API's HTTPS origin without
a path and allow that host in Deno. Both services must use the same Supabase Auth project.
The function forwards the user's access token to [Bindu's bot endpoint](https://github.com/mittal-parth/bindu/blob/main/apps/api/src/http.ts).
[Bindu verifies the session](https://github.com/mittal-parth/bindu/blob/main/apps/api/src/auth.ts)
and selects the account. Keep bot IDs opaque and separate from local approval agent UUIDs.

Before enabling writes, Bindu needs to expose the exact pending tool arguments and enforce
the Air Agents decision before execution, including for scheduled runs. A summary alone
cannot bind a device signature to the action.

## Layout

```
ios/
  AirAgents/        the app: SwiftUI screens only
  AirAgentsCore/    Swift package, no UIKit: gestures, geo, approval client, models
  project.yml       XcodeGen spec for the app
supabase/
  functions/        edge functions (Deno) and their shared modules
.github/workflows/  CI: Swift, Deno and Postgres tests on every PR
DESIGN.md           visual, sound and gesture language
TODOS.md            deferred work
```

## Run the tests

Core package (needs Xcode with its licence accepted, or any Swift 6 toolchain that ships Swift Testing):

```bash
swift test --package-path ios/AirAgentsCore
```

Functions (needs Deno 2):

```bash
cd supabase/functions && deno test
```

Approval transitions and concurrent answers (PostgreSQL 15+ tools on PATH, run from repo root).
The script creates and removes a temporary local cluster.

```bash
bash scripts/testDb.sh
```

## Secrets

Copy `.env.example` to `.env` and fill it in. `.env` is git-ignored.

```bash
cp .env.example .env
```

Live call to the model (needs `AWS_BEARER_TOKEN_BEDROCK` and `BEDROCK_MODEL_ID` in `.env`):

```bash
deno run --env-file=.env --allow-env --allow-net scripts/tryBedrock.ts
```

## Run the app

Needs Xcode, XcodeGen and iOS 26. Set `DEVELOPMENT_TEAM` in `ios/project.yml` to your own team first.

```bash
brew install xcodegen
```

```bash
cd ios && xcodegen generate && open AirAgents.xcodeproj
```

## AI tools

Built with Claude Code.
