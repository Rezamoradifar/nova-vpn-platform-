# Nova VPN Platform

Backend for a VPN selling platform: **wallet + Zarinpal payments + a Telegram bot**, built with NestJS, Prisma, PostgreSQL, Redis, and Docker.

This is **Phase 1** of a larger platform (see [Roadmap](#roadmap)). It is a real, working vertical slice — not a mockup: a Telegram user can deposit Toman via Zarinpal, get their wallet credited automatically once payment is verified, and an admin can look up any user's balance/transactions through a JWT-protected REST endpoint.

## What's in Phase 1

- **Wallet**: one wallet per Telegram user, balance tracked in Toman (integer, no floating-point money bugs).
- **Zarinpal payments**: `/deposit <amount>` in the bot creates a Zarinpal payment request; the user pays; Zarinpal redirects back to `GET /wallet/callback`, which verifies the payment server-side and credits the wallet — **exactly once**, even under duplicate/concurrent callbacks (guarded by a DB status check + a Redis lock around verification).
- **Telegram bot** (Telegraf): `/start`, `/wallet`, `/deposit <amount>`.
- **Admin API**: JWT-protected `GET /wallet/admin/:userId` for balance + transaction history lookups. Admin accounts live in Postgres (bcrypt-hashed passwords), seeded via `npm run prisma:seed`.
- **Security**: Helmet, global rate limiting (`@nestjs/throttler`), `class-validator` input validation on every DTO, Prisma parameterized queries (no raw SQL injection surface).
- **Docs**: Swagger UI at `/docs`.
- Full Jest unit test coverage of the payment-verification and wallet-crediting logic, including the idempotency and lock-contention cases.

## Architecture

```
Telegram user ──/deposit 50000──▶ TelegramService ──▶ WalletService ──▶ ZarinpalService ──▶ Zarinpal
                                                                                              │
                                          user's browser ◀── payment page ◀───────────────────┘
                                                │
                                                ▼ (after payment)
                                     GET /wallet/callback?Authority=...&Status=OK
                                                │
                                                ▼
                                  WalletService.handleCallback()
                                  ── verify with Zarinpal (idempotent, Redis-locked)
                                  ── Prisma transaction: mark COMPLETED + credit wallet
```

| Module | Responsibility |
|---|---|
| `src/prisma` | `PrismaService` — DB client lifecycle |
| `src/redis` | Redis client + `RedisLockService` (verify-once locking) |
| `src/users` | Telegram user → `User` row mapping |
| `src/payments/zarinpal` | Zarinpal v4 REST client (request/verify) |
| `src/wallet` | Wallet balance, deposit requests, callback handling, admin lookup endpoint |
| `src/auth` | JWT admin login (`POST /auth/login`) |
| `src/telegram` | Telegraf bot wiring |

## Prerequisites

- Node.js 20+
- Docker + Docker Compose (recommended path), **or** local Postgres 16 + Redis 7
- A Telegram bot token from [@BotFather](https://t.me/BotFather)
- A Zarinpal merchant ID — start with the sandbox (test payments, no real money) before going live

## Environment variables

Copy `.env.example` to `.env` and fill in:

| Variable | Required | Notes |
|---|:---:|---|
| `DATABASE_URL` | ✅ | Postgres connection string |
| `REDIS_URL` | ✅ | Redis connection string |
| `BOT_TOKEN` | ✅ | From @BotFather |
| `JWT_SECRET` | ✅ | `openssl rand -hex 32` |
| `JWT_EXPIRES_IN` | ❌ | Default `1d` |
| `ZARINPAL_MERCHANT_ID` | ✅ | From your Zarinpal dashboard |
| `ZARINPAL_SANDBOX` | ❌ | `true` (default) = sandbox, `false` = production |
| `ZARINPAL_CALLBACK_URL` | ✅ | Public HTTPS URL, e.g. `https://your-domain/wallet/callback` — Zarinpal will not accept a bare IP |
| `THROTTLE_TTL` / `THROTTLE_LIMIT` | ❌ | Rate limit window (seconds) / max requests per window |
| `ADMIN_USERNAME` / `ADMIN_PASSWORD` | only for seeding | Used once by `npm run prisma:seed`, never read by the running app |

## Local development

```bash
npm install
cp .env.example .env   # fill in the values above

# Postgres + Redis for local dev (skip if you already have them running)
docker run -d --name nova-postgres -e POSTGRES_USER=nova -e POSTGRES_PASSWORD=nova -e POSTGRES_DB=nova_vpn -p 5432:5432 postgres:16-alpine
docker run -d --name nova-redis -p 6379:6379 redis:7-alpine

npx prisma migrate dev --name init
npm run prisma:seed        # creates the admin account from ADMIN_USERNAME/ADMIN_PASSWORD

npm run start:dev
```

API docs: `http://localhost:3000/docs`. Health check: `http://localhost:3000/health`.

## Testing

```bash
npm test
```

17 Jest tests cover: Zarinpal request/verify response handling (success, already-verified, failure), wallet deposit creation, callback handling (unknown authority, already-completed short-circuit, failed payment, successful credit, **double-callback idempotency**, **concurrent-lock contention**), and admin JWT login (correct/incorrect credentials). Everything is tested against mocked Prisma/Redis/HTTP clients — no test hits a real database, Redis instance, or the Zarinpal API.

## Domain & HTTPS

Zarinpal requires a public **HTTPS** callback URL — a bare IP will not work. Until you have a domain:

1. Point a domain's DNS `A` record at your server's IP.
2. Get a certificate:
   ```bash
   docker run --rm -p 80:80 \
     -v $(pwd)/docker/certbot-www:/var/www/certbot \
     -v $(pwd)/docker/certbot-conf:/etc/letsencrypt \
     certbot/certbot certonly --standalone -d your-domain.example.com
   ```
3. Replace `__DOMAIN__` in `docker/nginx.conf` with your real domain.
4. Set `ZARINPAL_CALLBACK_URL=https://your-domain.example.com/wallet/callback` in `.env`.

Until then, you can still develop and run everything locally over plain HTTP — you just won't be able to complete a real Zarinpal payment (sandbox included) without a working HTTPS callback.

## Docker Compose deployment

```bash
docker compose up -d --build
docker compose exec app npx prisma migrate deploy   # first run only, if not using start:prod's auto-migrate
docker compose exec app npm run prisma:seed
```

The `app` service's `start:prod` script already runs `prisma migrate deploy` before starting, so schema changes on redeploy are applied automatically.

## Admin API

```bash
curl -X POST http://localhost:3000/auth/login \
  -H 'Content-Type: application/json' \
  -d '{"username":"admin","password":"your-admin-password"}'
# => { "accessToken": "..." }

curl http://localhost:3000/wallet/admin/<userId> \
  -H 'Authorization: Bearer <accessToken>'
```

## Security notes

- `BOT_TOKEN`, `JWT_SECRET`, `ZARINPAL_MERCHANT_ID`, and DB/Redis credentials are read only from environment variables — never hard-code or log them.
- Admin passwords are bcrypt-hashed (cost 12) before storage; plaintext only ever exists transiently in `prisma/seed.ts`'s process memory.
- `/wallet/callback` is intentionally unauthenticated (Zarinpal must be able to reach it), but it only *reads* the authority/status query params and re-verifies server-side with Zarinpal before crediting anything — it never trusts the redirect alone.
- Run `npm audit` periodically. The initial NestJS/Angular-devkit CLI toolchain currently reports several moderate/high advisories in *build-time* tooling (`@nestjs/cli` and its `@angular-devkit/*` dependencies) that require a major-version bump to clear; none are in the production runtime dependency tree. Track and upgrade deliberately rather than `--force`-fixing blind.

## Roadmap

Phase 1 (this repo, as delivered) covers wallet + real Zarinpal payments end-to-end. Planned next phases, each to be built and tested incrementally rather than all at once:

- **Phase 2**: Plans/Orders (VPN service catalog), admin endpoints for managing them, purchase flow that debits the wallet.
- **Phase 3**: Referral system, support tickets, broadcast messaging.
- **Phase 4**: Multi-server VPN provisioning, usage/traffic reporting, 2FA for admin accounts, audit log.

## Disclaimer

This software is provided "as is". Operating a payment-processing and VPN service may be subject to local laws and regulations depending on your jurisdiction — you are responsible for complying with them, and for completing Zarinpal's own merchant verification requirements before taking real payments.
