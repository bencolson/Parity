# Parity Squawk Relay

Cloudflare Worker + SQLite Durable Objects relay for Parity Squawk (`relay.paritycapture.com`). It forwards end-to-end encrypted `CompanionEnvelope`s between a paired Mac and iPhone/iPad when they aren't on the same local network, and holds a short queue while one side is offline.

Rooms are named after the SHA-256 hash of a 32-byte bearer token derived from the pairing QR code; the relay never sees plaintext session, card, or backup contents.

## Prerequisites

- Node.js 22.23+, 24.22+, or 26.12+ (see `engines` in `package.json`).
- Dependencies installed in this directory:

```sh
cd relay
npm ci
```

## Local development

```sh
npm run dev
```

## Testing & checks

Format, lint, and typecheck (generates Worker types first):

```sh
npm run check
```

Run the Worker + Durable Object test suite locally against `workerd`:

```sh
npx vp test run
```

CI (`.github/workflows/ci.yml`, `relay` job) runs `npm run check` and `npx vp test run` on every push to `main`/`dev` and on every pull request.

## Deploying to Cloudflare

The Worker configuration lives in `cloudflare.config.ts` (worker name `parity-squawk-relay`, custom domain `relay.paritycapture.com`, SQLite-backed `PairingRoom` Durable Object for Workers Free plan compatibility).

1. Sign in to Cloudflare with the `cf` CLI (one-time per machine):

```sh
npx cf auth login
```

2. Run checks and unit tests first:

```sh
npm run check && npx vp test run
```

3. Deploy to `relay.paritycapture.com`:

```sh
npm run deploy
```

4. Verify the live deployment end-to-end from the Swift protocol test suite (from the repo root):

```sh
PARITY_RELAY_LIVE=1 swift test --package-path Packages/ParityCore --filter CompanionRelayTests
```

To test against a different host (e.g. a staging Worker), pass `PARITY_RELAY_HOST=staging.example.com`.

> **Note:** Changes under `relay/` are not auto-deployed by GitHub Actions. Whenever `relay/src/index.ts` or `relay/cloudflare.config.ts` changes, redeploy with `npm run deploy` and re-run the live Swift test above.
