# Air Agents

Air Agents is an iPhone client for [our Bindu fork](https://github.com/ahmedfahim21/bindu/tree/codex/pre-execution-approval).
Bindu owns bots, schedules, model calls, connected accounts and conversation history.
Air Agents owns spatial audio, captions, places, device trust, notifications and the approval ledger.
The Bindu PWA can also start conversations. When external review is enabled it defers tool decisions to the configured authority.

## Run the checks

Use Deno 2, Postgres 17 tools on PATH, Swift 6, Node 24 and the fork's pinned pnpm.
Run from the Air-Agents root. The Postgres script uses a temporary cluster and removes it on exit.

```bash
(cd supabase/functions && deno check air/index.ts && deno lint air && deno test)
bash scripts/testDb.sh
deno run --allow-read=ios scripts/toolRegistry.ts --check
swift test --package-path ios/AirAgentsCore
swift test --package-path mac
swift build -c release --package-path mac
```

The SQL suite runs access, expiry, recovery and concurrency cases. Its integration test drives the
HTTP handler through a real Postgres database using a local psql transport and simulated sign-in.
The Apple-only relay tests run on macOS.

## Run with Bindu

Keep the independent checkout in the ignored `bindu/` directory. Skip cloning if already present.

```bash
git clone --branch codex/pre-execution-approval https://github.com/ahmedfahim21/bindu.git bindu
cd bindu
pnpm install --frozen-lockfile
```

For a local fixture, set `BINDU_APPROVAL_HOOK_URL=http://127.0.0.1:8000/air/hooks`
and a disposable `BINDU_APPROVAL_HOOK_SECRET` in the Bindu shell, then run `pnpm dev:fixture`.
From the Air-Agents root run `deno run --allow-net=127.0.0.1:3001 scripts/testBindu.ts`.
It creates a fixture bot, streams a conversation and checks that a second account cannot read it.
This test exercises the gateway with Bindu fixture identities. It does not use live Supabase sessions.

For real accounts, copy `.env.example` to `.env` only if you do not already have one.
Keep all credentials out of Git. Configure the same Supabase Auth project for Bindu and Air Agents.
Enable Google OAuth with the redirect `airagents://auth/callback`. Apply the SQL migrations in order
to a fresh development project. The API uses Supabase Auth and service-only PostgREST procedures.
Set `BINDU_API_ORIGIN` to the trusted API origin, without a path. On Bindu set
`BINDU_APPROVAL_HOOK_URL` to the reachable Air function URL ending in `/air/hooks` and configure
the same high-entropy hook secret in both server environments. Bindu needs its own provider settings.
Keep external review enabled for the full lifetime of runs and schedules.

```bash
cd supabase/functions
deno run --env-file=../../.env --allow-env --allow-net air/index.ts
```

The direct server listens on port 8000 under `/air`. The app uses `/functions/v1/air` on its
Supabase project. In local containers, loopback refers to the container itself.
The legacy read-only `/bots` function is separate. The Bedrock script is an independent experiment.

## Run the iPhone app

Use Xcode with the iOS 26 SDK or later and XcodeGen. Set your signing team in `ios/project.yml`.
Enable App Attest, push notifications and the required app and extension identifiers for your team.
Use a separate development project with `APPLE_ENVIRONMENT=development` for Debug builds.

```bash
cd ios
xcodegen generate
open AirAgents.xcodeproj
```

Enter the project URL and publishable key, sign in and enroll the first phone in Settings → Devices.
For a second phone, sign the displayed code on an existing device. Enable notifications on each phone.
Use Settings for captions, gestures, speech and connected apps. Review full details before approving.
The Lock Screen opens the review for approvals. External actions need Face ID on an enrolled device.
Always location access is optional for background arrivals. Private coordinates stay on the phone.
Published locations and instructions are visible to other signed-in users. Inspect the instructions before importing.

## Approval lifecycle

The hook reviews the exact owner, bot, run, tool, version, connection and arguments. Review is repeatable.
Only the successful claim authorizes dispatch. An uncertain attempt is never automatically replayed.
A later receipt can resolve an unknown outcome. Interactive requests expire in ten minutes, background
requests in a day and browser reviews in five minutes. Activity and approval reads reconcile deadlines.
Use the service-owned `engine."sweepActions"()` for scheduled housekeeping when clients are offline.

The policy is in `supabase/functions/air/tools.json`. Unknown tools require a signed decision.
After editing the registry run `deno run --allow-write=ios scripts/toolRegistry.ts`.
The API checks the OAuth session before accepting user requests. Only the hook accepts a server bearer secret.
APNs delivery is best effort. The inbox remains authoritative if a notification fails.

If every phone is lost, the administrator must independently verify identity and the replacement
phone's displayed enrollment code. Only then can the database owner call
`engine."authorizeRecovery"(userId, challenge, publicKey)` with the UUID and the two parts of the code.
Finish recovery on that phone within five minutes. Successful recovery revokes every former device
and removes push registrations. Re-enable notifications afterward.

## Mac relay

The optional macOS command handles Claude Code PreToolUse requests. Set `AIR_OWNER_ID` to the
Supabase user UUID, `AIR_API_URL` to the HTTPS Air function URL and `AIR_ACCESS_TOKEN` to a fresh
OAuth access token in the hook's environment. Refresh the access token when it expires. Never put
the token in a settings file.

```bash
swift build --package-path mac -c release
mac/.build/release/air-relay pair
```

Open Settings → Mac relay on the phone. Exchange the two public codes directly and compare both
fingerprints before approving anything. Configure a Claude Code command hook for PreToolUse with
the absolute path to `air-relay` followed by `hook` and a 120-second timeout. The CLI waits up to
100 seconds. A missing or invalid response denies the tool. The server receives encrypted payloads
and routing metadata. Use `air-relay unpair` and unpair on the phone to remove the shared key.

## Device checks still required

Exercise real Apple attestation and APNs, AirPods and microphone interruptions, geofence delivery,
a real connected-app action, and a scheduled run with the phone locked. Check that a second attempt
cannot execute the same request. Verify the paired hook inside Claude Code before relying on it.
