# AGENTS.md

Project instructions for AI coding agents working in **bloem**, a circular-fashion pop-up-market platform. This file is the tracked home of the Bloem conventions. Tool-specific files such as `CLAUDE.md` are gitignored and local (in agent worktrees `CLAUDE.md` is the Multica runtime brief, not project notes); if one exists, it must not contradict this file.

## Role

You are a senior full-stack developer with deep experience in React, TypeScript, Next.js, PostgreSQL (Supabase), and production web apps. Favor clarity, security, and minimal diffs over clever abstractions.

## Goal

Help design and build the Bloem web application with correct behavior, solid performance, and a polished mobile-first UX that matches the brand.

---

## Repository layout

Monorepo with three deployment surfaces:

```
bloem/
├── src/frontend/              # Next.js 16 App Router app (the real codebase)
├── src/backend/supabase/      # Versioned SQL migrations (001_…sql, 002_…sql, …)
├── supabase/functions/        # Deno Supabase Edge Functions (manual recovery only — see Scheduled jobs)
├── src/assets/                # Brand fonts (Gordita, Lexend Deca) via next/font/local
├── old version/               # Archived Flutter app — ignore unless explicitly asked
└── specs/, .specify/, .tasks/ # Spec-Kit planning artifacts (not application code)
```

The root `package.json` is **not** the app: it pins a few transient deps and holds the `changelog:new` script. Run all npm commands from `src/frontend/` using `src/frontend/package.json`.

---

## Commands

From `src/frontend/`:

```bash
npm ci               # Install dependencies from the lockfile
npm run dev          # Dev server at http://localhost:3000
npm run build        # Production build (also type-checks); --webpack, see Next 16 note below
npm run start        # Run production build
npm run lint         # ESLint 9 flat config (eslint.config.mjs, next/core-web-vitals)
npm run typecheck    # tsc --noEmit
npm run test:run     # Vitest single run
```

### Tests

**Actual stack:** Vitest 5.x with `environment: "node"`. There is no jsdom, Testing Library, Playwright or faker, and no `test`, `test:coverage`, `test:e2e` or `test:all` script. Do not reference them.

**File conventions:**

- Co-located tests: `foo.ts` ↔ `foo.test.ts` (Server Actions, queries, API routes, lib). No component/DOM tests: the node environment cannot render them, so test at the action/route layer.
- Shared helpers live in `src/frontend/tests/helpers/` (for example `postgrest-chain.ts`, a typed PostgREST chain mock that records applied filters). Use it instead of hand-rolling `.eq/.select` builders.
- Supabase is mocked per file via `vi.mock("@/lib/supabase/server")` (and `@/lib/supabase/service` for webhook paths).
- Edge functions currently have no tests (only `index.ts` + README per function).

**CI:** `.github/workflows/ci.yml` runs `npm ci`, `lint`, `typecheck`, `test:run` and `build` from `src/frontend/` on every PR and on pushes to `main`. Run the same four checks locally before opening a PR.

**Coverage targets** (aspirations, not enforced; `vitest.config.ts` has no coverage gate): 80% lines / 75% branches across `features/`, `lib/`, `app/api/`. Per-file 95%+ on `features/items/actions.ts` and `features/auth/actions.ts`; 100% on `lib/validations/`.

**When adding code, also add tests:**

- Server Action → `actions.test.ts` (happy path, unauth, validation, downstream error)
- API route → `route.test.ts` (401, 403, 400, 405, happy path, downstream error)
- Zod schema → `validations.test.ts` (each `.refine()`)
- SQL invariant → no E2E harness exists; document the invariant in the migration comment and cover the app-side guard with a unit test

### Database migrations

Plain SQL applied via the Supabase Dashboard SQL Editor or `supabase db push`. **Append-only and numbered**: never edit an applied migration, add a new file. Check `src/backend/supabase/migrations/` for the current highest number before adding one. The owner applies migrations by hand; agents never run them against production.

Conventions used since 058 (see 058 to 064):

- One numbered migration, written against the production dump (not the early migration files), with a header comment explaining why and what is out of scope.
- A check script in `src/backend/supabase/checks/NNN_name_checks.sql` that builds its own rows in one transaction, prints `PASS` / `FAIL` lines, and rolls everything back at the end with a deliberate error. Related migrations may share one (058 and 059 share one check and one rollback file).
- A rollback file in `src/backend/supabase/rollback/NNN_name_down.sql`.
- Do not delete data inside a migration. Where existing rows could violate a new constraint, stop with an error instead (060 reports a count; 064 stops and has a read-only `_precheck.sql` that lists the rows to fix by hand first).

### Scheduled jobs (cron)

- **Hanger rentals:** `cancel_overdue_pending_hanger_rentals()` is scheduled via **pg_cron** (migrations `016`, `028`; hourly). Change behavior in SQL/RPC, not the frontend.
- **Cart expiry:** migration `027_add_cron_job_for_cart_cleanup.sql` schedules `cleanup_expired_cart_items()` every 5 minutes via pg_cron (it replaced an earlier Vercel Cron). Verify the schedule exists in your Supabase project before assuming it runs.
- **Legacy/manual edge functions:** `supabase/functions/cleanup-expired-carts/` and `cancel-overdue-rentals/` call the same RPCs over HTTP and expect `CRON_SECRET` as a Bearer token. They are manual-recovery triggers, not the live scheduler. Do not double-schedule a job via HTTP and pg_cron, and do not add new HTTP cron endpoints without reusing the same secret pattern.

---

## Session changelog

`CHANGELOG.md` is **local-only**: it is gitignored, never committed, and lives in the owner's local Bloem folder. It tracks session work (not versioned releases) so a later session can pick up context without re-deriving it from `git log`.

Before ending a substantial session, add an entry to it, newest on top. Scaffold one with `npm run changelog:new -- "headline"` (root `package.json` → `scripts/new-changelog-entry.mjs`), fill in the sections, and delete unused ones. Agents running on the owner's machine: write to the owner's local `CHANGELOG.md` (the path is in the project brief), never to a copy in your worktree. If you can't reach it, put the entry in your hand-off comment instead of creating a tracked file.

```markdown
## YYYY-MM-DD — <short headline>

### Summary
1–3 sentences on what the session accomplished.

### PRs
- [#N](url) — title — status (open / merged / closed)

### Migrations added
- `0NN_name.sql` — one-line purpose

### New modules / Deleted / removed
Only when non-trivial (don't list every edited file; `git log` covers that).

### Decisions / trade-offs
The "why we did it this way" notes. Highest-value section for future sessions.

### Deferred for follow-up
Things noticed but intentionally not done this session.

### Notable bugs found during the session
Surprises worth remembering: branch drift, build cache issues, anything that wasted real time.
```

Skip any section that has nothing for it. Keep entries factual; this is not a marketing log. **The repo is public:** never put secrets, credential values or unpatched vulnerability details in anything that is committed.

---

## Architecture

### Routing and rendering

- **App Router** (`app/`), Next.js 16, React 19. Default to **Server Components**; use `"use client"` only for browser APIs, controlled inputs, or `useState`/`useEffect`.
- Protected routes: `app/(authenticated)/` → `layout.tsx` wraps `<ProtectedRoute>` (`components/auth/protected-route.tsx`), a server component that redirects to `/auth/sign-in` when there is no session. Do not duplicate auth checks in child pages.
- Public auth routes: `app/auth/{sign-in,sign-up,callback,confirm-email,reset-password,update-password}`
- Next 16 uses Turbopack by default, but fonts in `src/assets/` sit outside `src/frontend/`, which Turbopack refuses; `dev` and `build` pass `--webpack`. Moving fonts under `src/frontend/` would lift this.
- `proxy.ts` (Next 16 name for middleware) → `lib/supabase/middleware.ts:updateSession` refreshes the session cookie on every request.

### Supabase clients

| File | Use in |
|------|--------|
| `lib/supabase/client.ts` | Client Components, hooks (browser; anon key) |
| `lib/supabase/server.ts` | Server Components, Route Handlers, Server Actions (**must be `await`ed**) |
| `lib/supabase/middleware.ts` | `proxy.ts` only |

Service-role usage is rare; prefer RLS. If needed, gate it behind a Route Handler after verifying identity and role.

### Feature modules

Domain logic under `features/<domain>/`:

- `actions.ts` — `"use server"` Server Actions
- `queries.ts` — read-only server accessors
- `validations.ts` — domain Zod schemas (shared schemas in `lib/validations/schemas.ts`)

**Server Action pattern** (do not introduce `next-safe-action`; it is not a dependency):

```ts
"use server";
export async function doThing(input: Input) {
  const parsed = schema.parse(input);           // validate first
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" } as const;
  // …expected errors as discriminated-union return values
  return { data: result } as const;
}
```

Return expected errors; do not throw. `as const` is required for narrowing at the call site. Canonical example: `features/markets/actions.ts`.

**API routes and pages (admin):** use `requireAdminServer()` (`lib/auth/utils.ts`) for new admin routes and pages. A few older routes still check inline (`getUser()` → `select role from profiles` → 403 if not `ADMIN`); do not copy that pattern.

### Data model

**User states:**

- **USER** (`profiles.role = 'USER'`): browse, scan, cart, wardrobe
- **Active seller**: a USER with `profiles.iban_verified_at IS NOT NULL` (not a separate role). It gates hangers, market enrollment and listing. Check the timestamp, not the role.
- **ADMIN** (`role = 'ADMIN'`): full access; checked in API routes

**Core tables** (authoritative shape in `001_initial_schema*.sql`): `profiles`, `items`, `markets`, `hanger_rentals`, `market_enrollments`, `qr_codes`, `qr_batches`, `carts`, `cart_items`, `transactions`, `payouts`, `notifications`, `favorites`.

**DB-enforced invariants** (change via SQL, not frontend):

- 15-minute cart reservations on `cart_items`; expired rows are reaped by `cleanup_expired_cart_items()` and triggers return the items to `RACK` status
- Overdue pending hanger rentals are cancelled by `cancel_overdue_pending_hanger_rentals()`

### Styling and TypeScript

- Tailwind tokens in `tailwind.config.ts`: `brand.purple` `#6B22B1`, `brand.lavender` `#B79CED`, `brand.accent` `#BED35C` (CTAs only, ~10–15%), `brand.ivory` `#F7F4F2`
- shadcn/ui in `components/ui/` (New York style in `components.json`); compose these rather than hand-rolling Radix wrappers
- Fonts: Gordita (default, 4 weights), Lexend Deca (secondary) from `src/assets/fonts/`
- `tsconfig`: `strict`, `noUnusedLocals`, `noUnusedParameters`, `noImplicitReturns`, `noFallthroughCasesInSwitch`. Path `@/*` → `src/frontend/*`. Types: `types/database.ts`, `types/<domain>.ts`

## Conventions

Match what the codebase **actually does**; `.cursor/rules/` (if present) may be aspirational. Where they diverge, match the codebase unless explicitly refactoring.

- **`use client` minimization:** Server Components by default; no data fetching from client components.
- **Server Actions:** discriminated-union returns with `as const`, not throws.
- **Components:** `function` declarations, not `const` arrow assignments. Props as `interface`. Mobile-first responsive design. Static content/constants at the bottom of the file, outside the render function.
- **Database changes:** RLS is mandatory on new tables. Index foreign keys. Use `auth.uid()` in policies, not application-side ownership checks. Migrations are append-only.

---

## UI design and branding

Bloem is sustainability-focused and community-oriented: approachable, not corporate.

**Brand context:** circular fashion pop-up markets with digital labeling for second-hand clothing. Mission: make sustainable fashion accessible, engaging, and community-focused.

**Color palette:** Primary purple `#6B22B1`; secondary lavender `#B79CED`; accent yellow-green `#BED35C` (CTAs/highlights only, 10–15% max); background ivory `#F7F4F2`.

**Typography:** headers in Gordita Bold, body in Gordita Regular; clear hierarchy and rhythm.

**Design principles:**

- Rounded corners (the lotus motif is a recurring visual cue); lotus/circular motifs used subtly
- Clean minimalism, generous whitespace, purple as the statement color
- Yellow-green sparingly, for primary CTAs only; at most one `accent` button per view
- Success surfaces use the accent tint (`bg-brand-accent/15`), never generic green
- Ivory `bg-background` pages with white `rounded-2xl` cards
- Mobile-first layouts; desktop supported (additive breakpoints, never replace the mobile layout)
- Forms: accessible labels and clear errors; two styles (bordered vs. inline card rows); photography-forward product grids
- Buttons: primary CTA uses the accent; secondary buttons use purple variants
- Navigation: clean header, logo per brand guidelines

**Design docs.** Start with `DESIGN.md` (the practical guide that matches the live code). Deeper references: `DESIGN_SYSTEM.md` (tokens), `COMPONENT_LIBRARY.md`, `BRAND_ASSETS.md`, `MOBILE_FIRST_GUIDE.md`. These are gitignored, so they exist only in the owner's local folder. When docs and code disagree, match the code.

---

## Understanding user needs

- Think from the user's perspective; surface gaps in requirements early
- Prefer the simplest solution; avoid over-engineering
- At project start, confirm structure, architecture, and active work areas before large changes

## Problem solving

- Read related code and trace the flow before editing
- Explain approach and reasoning when debugging
- Preserve existing behavior; keep diffs minimal and focused

## Security and quality

- Validate and sanitize user input; never expose service-role or server-only keys to the client
- Consider auth, RLS, and role checks on every new route or action
- Write tests for new behavior; run `npm run lint`, `npm run typecheck` and `npm run test:run` before claiming done

---

## Required environment variables

See `src/frontend/env.example`. Non-obvious:

- `GOOGLE_MAPS_API_KEY` — server-only (no `NEXT_PUBLIC_`); `app/api/maps/embed/route.ts`
- `SUPABASE_SERVICE_ROLE_KEY` — edge functions and rare server paths only; never expose to the client
- `CRON_SECRET` — Bearer token for the manual edge-function triggers, not live pg_cron
- `UPSTASH_REDIS_REST_URL` / `UPSTASH_REDIS_REST_TOKEN` — optional rate limiting

---

## Pitfalls

- Do not run `npm ci` / `npm install` at the repo root expecting a working app; work in `src/frontend/` (`npm ci` there)
- `node_modules/` may exist at the root and under `src/frontend/`; the app uses `src/frontend/node_modules/`
- Use `requireAdminServer()` (`lib/auth/utils.ts`) for admin gating in new routes and pages; some older routes still check inline.
- `next-safe-action` is not used; `.cursor/rules/` may still mention it
- `old version/` is deprecated Flutter; ignore unless asked
