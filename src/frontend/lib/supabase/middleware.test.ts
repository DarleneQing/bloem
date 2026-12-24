import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

type CookieToSet = { name: string; value: string; options: Record<string, unknown> };
type Adapter = {
  setAll: (cookies: CookieToSet[], headers: Record<string, string>) => void;
};

// What the mocked getUser() makes Supabase hand to setAll (a token refresh), if anything.
let refresh: { cookies: CookieToSet[]; headers: Record<string, string> } | null = null;

vi.mock("@supabase/ssr", () => ({
  createServerClient: (_url: string, _key: string, opts: { cookies: Adapter }) => ({
    auth: {
      getUser: async () => {
        if (refresh) opts.cookies.setAll(refresh.cookies, refresh.headers);
        return { data: { user: null } };
      },
    },
  }),
}));

const REFRESHED: CookieToSet = {
  name: "sb-test-auth-token",
  value: "new-token",
  options: { path: "/", maxAge: 400 * 24 * 60 * 60, httpOnly: true, sameSite: "lax" },
};
const NO_STORE = { "Cache-Control": "private, no-cache, no-store, must-revalidate, max-age=0" };

async function run(path: string, cookie?: string) {
  process.env.INVITE_COOKIE_SECRET = "test-secret-must-be-at-least-sixteen-chars";
  process.env.NEXT_PUBLIC_SUPABASE_URL = "http://localhost";
  process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = "anon";
  const { updateSession } = await import("./middleware");
  const req = new NextRequest(`http://localhost${path}`, {
    headers: cookie ? { cookie } : {},
  });
  return updateSession(req);
}

async function validInviteCookie() {
  const { signInvitePayload, INVITE_COOKIE_NAME } = await import("@/lib/invite/cookie-crypto");
  process.env.INVITE_COOKIE_SECRET = "test-secret-must-be-at-least-sixteen-chars";
  return `${INVITE_COOKIE_NAME}=${await signInvitePayload("BLOEM2026")}`;
}

beforeEach(() => {
  refresh = null;
});

describe("updateSession session cookies", () => {
  it("puts refreshed cookies, with their options, on the response", async () => {
    refresh = { cookies: [REFRESHED], headers: NO_STORE };
    const res = await run("/");
    const c = res.cookies.get(REFRESHED.name);
    expect(c?.value).toBe("new-token");
    expect(c?.path).toBe("/");
    expect(c?.maxAge).toBe(400 * 24 * 60 * 60);
    expect(c?.httpOnly).toBe(true);
    expect(c?.sameSite).toBe("lax");
  });

  it("sets the no-store headers ssr passes to setAll", async () => {
    refresh = { cookies: [REFRESHED], headers: NO_STORE };
    const res = await run("/");
    expect(res.headers.get("Cache-Control")).toBe(NO_STORE["Cache-Control"]);
  });

  it("forwards refreshed cookies on the request so server components see them", async () => {
    refresh = { cookies: [REFRESHED], headers: NO_STORE };
    const res = await run("/", "sb-test-auth-token=old-token");
    expect(res.headers.get("x-middleware-request-cookie")).toContain("sb-test-auth-token=new-token");
  });

  it("passes through without setting cookies when the session did not change", async () => {
    const res = await run("/", "sb-test-auth-token=old-token");
    expect(res.status).toBe(200);
    expect(res.cookies.getAll()).toEqual([]);
    expect(res.headers.get("Cache-Control")).toBeNull();
  });
});

describe("updateSession invite gate", () => {
  it.each(["/auth/sign-in", "/auth/sign-up"])("redirects %s without an invite cookie", async (path) => {
    const res = await run(`${path}?x=1`);
    expect(res.status).toBe(307);
    const loc = new URL(res.headers.get("location")!);
    expect(loc.pathname).toBe("/invite");
    expect(loc.searchParams.get("next")).toBe(`${path}?x=1`);
  });

  it("redirects when the invite cookie is invalid", async () => {
    const res = await run("/auth/sign-in", "bloem_invite=forged");
    expect(res.status).toBe(307);
  });

  it("lets a valid invite cookie through", async () => {
    const res = await run("/auth/sign-in", await validInviteCookie());
    expect(res.status).toBe(200);
    expect(res.headers.get("location")).toBeNull();
  });

  it("does not gate other paths", async () => {
    const res = await run("/auth/callback");
    expect(res.status).toBe(200);
  });
});
