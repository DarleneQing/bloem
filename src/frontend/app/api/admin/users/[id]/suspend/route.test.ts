import { beforeEach, describe, expect, it, vi } from "vitest";
import { POST } from "./route";

const mockFrom = vi.fn();
const mockRpc = vi.fn();
const requireAdminServerMock = vi.fn();

vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({ from: mockFrom, rpc: mockRpc })),
}));

vi.mock("@/lib/auth/utils", () => ({
  requireAdminServer: () => requireAdminServerMock(),
}));

// The mailing-list sync is a best-effort projection, covered elsewhere.
vi.mock("@/lib/email/audiences", () => ({ syncProfile: vi.fn() }));

/** Awaitable, filter-friendly query mock: any chain of select/eq/in/gte resolves to `result`. */
function rows(result: { data: unknown; error: unknown }) {
  const c: Record<string, unknown> = {};
  for (const m of ["select", "eq", "in", "gte"]) c[m] = vi.fn(() => c);
  c.single = vi.fn().mockResolvedValue(result);
  c.then = (resolve: (v: unknown) => unknown) => Promise.resolve(result).then(resolve);
  return c;
}

function buildUpdateChain(result: { data: unknown; error: unknown }) {
  // .update(…).eq(…).select(…).single() pattern.
  return {
    update: vi.fn().mockReturnValue({
      eq: vi.fn().mockReturnValue({
        select: vi.fn().mockReturnValue({
          single: vi.fn().mockResolvedValue(result),
        }),
      }),
    }),
  };
}

const TARGET_ID = "22222222-2222-4222-8222-222222222222";
const ADMIN_ID = "11111111-1111-4111-8111-111111111111";
const MARKET_ID = "33333333-3333-4333-8333-333333333333";

/** profiles: first read is the target lookup; `later` answers anything after it. */
function mockTables(opts: {
  target: unknown;
  targetError?: unknown;
  profilesLater?: unknown;
  transactions?: (cols: string) => unknown;
  payouts?: unknown[];
  markets?: unknown[];
  enrollments?: { data: unknown; error: unknown };
}) {
  let profileCalls = 0;
  mockFrom.mockImplementation((table: string) => {
    if (table === "profiles") {
      profileCalls += 1;
      if (profileCalls === 1) {
        return rows({ data: opts.target, error: opts.targetError ?? null });
      }
      return opts.profilesLater ?? rows({ data: null, error: null });
    }
    if (table === "transactions") {
      return {
        select: (cols: string) => rows({ data: opts.transactions?.(cols) ?? [], error: null }),
      };
    }
    if (table === "payouts") return rows({ data: opts.payouts ?? [], error: null });
    if (table === "markets") return rows({ data: opts.markets ?? [], error: null });
    if (table === "market_enrollments") {
      return rows(opts.enrollments ?? { data: [], error: null });
    }
    throw new Error(`unexpected table ${table}`);
  });
}

beforeEach(() => {
  vi.clearAllMocks();
  requireAdminServerMock.mockResolvedValue({ id: ADMIN_ID, role: "ADMIN" });
});

function makeRequest() {
  return new Request("http://localhost/api/admin/users/x/suspend", {
    method: "POST",
  }) as never;
}

const call = () => POST(makeRequest(), { params: Promise.resolve({ id: TARGET_ID }) });
const activeUser = { id: TARGET_ID, role: "USER", suspended_at: null };

const RPC_RESULT = {
  suspended_at: "2026-12-11T10:00:00Z",
  items_returned_from_cart: 2,
  registrations_set_back: [
    { enrollment_id: "e1", market_id: MARKET_ID, market_name: "Spring", start_date: "2026-12-20", end_date: "2026-12-21" },
  ],
  unpaid_rentals_cancelled: [
    { rental_id: "r1", market_id: MARKET_ID, market_name: "Spring", hanger_count: 2, total_price: 20 },
  ],
  paid_rentals_left: [
    { rental_id: "r2", market_id: "m2", market_name: "Summer", hanger_count: 3, total_price: 30 },
  ],
};

describe("POST /api/admin/users/[id]/suspend", () => {
  it("rejects suspending your own account", async () => {
    const response = await POST(makeRequest(), {
      params: Promise.resolve({ id: ADMIN_ID }),
    });
    expect(response.status).toBe(400);
    const body = await response.json();
    expect(body.error).toMatch(/own account/i);
  });

  it("returns 500 when admin gate throws", async () => {
    requireAdminServerMock.mockRejectedValue(new Error("not admin"));
    const response = await call();
    // Route catches and returns 500 generic error.
    expect(response.status).toBe(500);
  });

  it("returns 404 when target user not found", async () => {
    mockTables({ target: null, targetError: { message: "no rows" } });
    const response = await call();
    expect(response.status).toBe(404);
  });

  it("refuses to suspend an ADMIN target", async () => {
    mockTables({ target: { id: TARGET_ID, role: "ADMIN", suspended_at: null } });
    const response = await call();
    expect(response.status).toBe(400);
    const body = await response.json();
    expect(body.error).toMatch(/admin/i);
    expect(mockRpc).not.toHaveBeenCalled();
  });

  it("suspends through the database function, not a direct profile update, and returns the summary", async () => {
    mockRpc.mockResolvedValue({ data: RPC_RESULT, error: null });
    mockTables({
      target: activeUser,
      transactions: (cols) =>
        cols === "market_id"
          ? [{ market_id: MARKET_ID }]
          : [{ seller_amount: 50 }, { seller_amount: 40 }],
      payouts: [{ amount: 30 }],
      markets: [{ id: MARKET_ID, name: "Spring" }],
    });

    const response = await call();
    expect(response.status).toBe(200);
    expect(mockRpc).toHaveBeenCalledWith("admin_suspend_account", { p_user: TARGET_ID });

    const body = await response.json();
    expect(body.success).toBe(true);
    expect(body.data.suspended).toBe(true);
    expect(body.data.user).toEqual({ id: TARGET_ID, suspended_at: "2026-12-11T10:00:00Z" });
    const s = body.data.summary;
    expect(s.itemsReturnedFromCart).toBe(2);
    expect(s.registrationsSetBack).toEqual([
      { enrollmentId: "e1", marketId: MARKET_ID, marketName: "Spring", startDate: "2026-12-20", endDate: "2026-12-21" },
    ]);
    expect(s.unpaidRentalsCancelled[0]).toMatchObject({ marketName: "Spring", hangerCount: 2, totalPrice: 20 });
    expect(s.paidRentalsLeft[0]).toMatchObject({ marketName: "Summer", hangerCount: 3, totalPrice: 30 });
    // sales 90 minus a payout of 30: the same number the payouts list shows
    expect(s.owed).toEqual([{ marketId: MARKET_ID, marketName: "Spring", amount: 60 }]);
  });

  it("an account with nothing to report gets an empty summary", async () => {
    mockRpc.mockResolvedValue({
      data: {
        suspended_at: "2026-12-11T10:00:00Z",
        items_returned_from_cart: 0,
        registrations_set_back: [],
        unpaid_rentals_cancelled: [],
        paid_rentals_left: [],
      },
      error: null,
    });
    mockTables({ target: activeUser });

    const body = await (await call()).json();
    expect(body.data.summary).toEqual({
      itemsReturnedFromCart: 0,
      registrationsSetBack: [],
      unpaidRentalsCancelled: [],
      paidRentalsLeft: [],
      owed: [],
    });
  });

  it("reports owed as unknown (null), not zero, when the sales cannot be read", async () => {
    mockRpc.mockResolvedValue({ data: RPC_RESULT, error: null });
    mockFrom.mockImplementation((table: string) =>
      table === "profiles"
        ? rows({ data: activeUser, error: null })
        : rows({ data: null, error: { message: "boom" } })
    );
    const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    const body = await (await call()).json();
    expect(body.success).toBe(true);
    expect(body.data.summary.owed).toBeNull();
    errSpy.mockRestore();
  });

  it("returns 500 and no summary when the suspension function fails", async () => {
    mockRpc.mockResolvedValue({ data: null, error: { code: "XX000", message: "boom" } });
    mockTables({ target: activeUser });

    const response = await call();
    expect(response.status).toBe(500);
    expect((await response.json()).summary).toBeUndefined();
  });

  it("un-suspends a user, restores nothing, and lists the registrations still waiting", async () => {
    mockTables({
      target: { id: TARGET_ID, role: "USER", suspended_at: "2026-05-19T00:00:00Z" },
      profilesLater: buildUpdateChain({ data: { id: TARGET_ID, suspended_at: null }, error: null }),
      enrollments: {
        data: [
          {
            id: "e1",
            market_id: MARKET_ID,
            markets: { name: "Spring", start_date: "2026-12-20", end_date: "2026-12-21" },
          },
        ],
        error: null,
      },
    });

    const response = await call();
    expect(response.status).toBe(200);
    expect(mockRpc).not.toHaveBeenCalled();
    const body = await response.json();
    expect(body.data.suspended).toBe(false);
    expect(body.data.summary.registrationsAwaitingApproval).toEqual([
      { enrollmentId: "e1", marketId: MARKET_ID, marketName: "Spring", startDate: "2026-12-20", endDate: "2026-12-21" },
    ]);
  });

  it("returns 500 on DB update error when un-suspending", async () => {
    mockTables({
      target: { id: TARGET_ID, role: "USER", suspended_at: "2026-05-19T00:00:00Z" },
      profilesLater: buildUpdateChain({ data: null, error: { message: "constraint" } }),
    });

    const response = await call();
    expect(response.status).toBe(500);
  });
});
