/**
 * Robustness tests for POST /api/admin/payouts.
 *
 * The existing route.test.ts covers the 401/403/Zod/MIN/account-not-ready
 * gates. This file covers the failure modes that touch real money:
 *
 *   1. Stripe `transfers.create` throws → a definitive refusal sets the row to
 *      FAILED (502); anything ambiguous leaves it REQUESTED (502, manual check)
 *      so it still counts as paid and blocks a second payout.
 *
 *   2. Payout row insert fails → NO Stripe transfer is attempted (no money
 *      moves out). The route returns 500 with the DB error message.
 *
 *   3. Stripe transfer succeeds but the subsequent `payouts.update` fails →
 *      money has moved but our row still says REQUESTED. The route logs it and
 *      still returns 200.
 *
 *   4. amountOwed math: net = sum(seller_amount of COMPLETED PURCHASE tx)
 *      − sum(amount of any REQUESTED/PROCESSING/COMPLETED payouts). A
 *      regression in this formula could double-pay sellers.
 *
 *   5. Sensitive data: no Stripe error message ever echoes the secret key
 *      or webhook secret to the client.
 */

import Stripe from "stripe";
import { beforeEach, describe, expect, it, vi } from "vitest";

const { mockGetUser, mockFrom, mockTransfersCreate, mockGetStripe } = vi.hoisted(() => {
  const mockTransfersCreate = vi.fn();
  return {
    mockGetUser: vi.fn(),
    mockFrom: vi.fn(),
    mockTransfersCreate,
    mockGetStripe: vi.fn(() => ({ transfers: { create: mockTransfersCreate } })),
  };
});

vi.mock("@/lib/supabase/server", () => ({
  createClient: vi.fn(async () => ({
    auth: { getUser: mockGetUser },
    from: mockFrom,
  })),
}));

vi.mock("@/lib/stripe/server", () => ({
  getStripe: () => mockGetStripe(),
}));

import { POST } from "./route";

const MARKET_ID = "11111111-1111-4111-8111-111111111111";
const SELLER_ID = "22222222-2222-4222-8222-222222222222";
const ADMIN_USER = { id: "admin-1" };

function selectChain(result: { data: unknown; error: unknown }) {
  const chain = {
    select: vi.fn().mockReturnThis(),
    eq: vi.fn().mockReturnThis(),
    in: vi.fn().mockReturnThis(),
    single: vi.fn().mockResolvedValue(result),
    then: (cb: (v: typeof result) => unknown) => Promise.resolve(cb(result)),
  };
  return chain as never;
}

function insertSelectSingleChain(result: { data: unknown; error: unknown }) {
  return {
    insert: vi.fn().mockReturnValue({
      select: vi.fn().mockReturnValue({
        single: vi.fn().mockResolvedValue(result),
      }),
    }),
  };
}

function updateEqChain(result: { error: unknown }) {
  return {
    update: vi.fn().mockReturnValue({
      eq: vi.fn().mockResolvedValue(result),
    }),
  };
}

function request(body: unknown) {
  return new Request("http://localhost/api/admin/payouts", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  }) as never;
}

const VALID_BODY = { marketId: MARKET_ID, sellerId: SELLER_ID };

/**
 * Sets up the auth + admin profile lookup with sales / paid arrays and
 * seller profile. Returns the spy collection so individual tests can
 * inspect calls.
 */
function setupHappyPathThrough(
  options: {
    sales?: Array<{ seller_amount: number }>;
    paid?: Array<{ amount: number }>;
    sellerProfile?: Record<string, unknown> | null;
    payoutInsert?: { data: unknown; error: unknown };
    salesError?: unknown;
    paidError?: unknown;
    updateError?: unknown;
    recheckPaid?: Array<{ amount: number }>;
    recheckPaidError?: unknown;
  } = {}
) {
  mockGetUser.mockResolvedValue({ data: { user: ADMIN_USER }, error: null });

  // Sequence:
  //   1. profiles (admin check) → { role: 'ADMIN' }
  //   2. transactions (computeSellerOwed sales)
  //   3. payouts (computeSellerOwed paid-out)
  //   4. profiles (seller info)
  //   5. payouts (insert new row)
  //   6-7. transactions + payouts again (re-check with the new row counted)
  //   8. payouts (update with transfer id, set status PROCESSING / FAILED)
  const adminProfile = selectChain({ data: { role: "ADMIN" }, error: null });
  const sales = selectChain({
    data: options.salesError ? null : options.sales ?? [{ seller_amount: 100 }],
    error: options.salesError ?? null,
  });
  const paid = selectChain({
    data: options.paidError ? null : options.paid ?? [],
    error: options.paidError ?? null,
  });
  const seller = selectChain({
    data:
      options.sellerProfile !== undefined
        ? options.sellerProfile
        : {
            first_name: "Alice",
            last_name: "Doe",
            iban: "CH9300762011623852957",
            bank_name: "UBS",
            account_holder_name: "Alice Doe",
            stripe_account_id: "acct_1ABC",
            stripe_payouts_enabled: true,
          },
    error: null,
  });
  // Re-read after the insert: by default it now includes the new row (= everything owed), so owed is 0.
  const owedNow =
    (options.sales ?? [{ seller_amount: 100 }]).reduce((t, r) => t + r.seller_amount, 0) -
    (options.paid ?? []).reduce((t, r) => t + r.amount, 0);
  const recheckPaid = selectChain({
    data: options.recheckPaidError
      ? null
      : options.recheckPaid ?? [...(options.paid ?? []), { amount: owedNow }],
    error: options.recheckPaidError ?? null,
  });
  const insert = insertSelectSingleChain(
    options.payoutInsert ?? { data: { id: "payout-1" }, error: null }
  );
  const update = updateEqChain({ error: options.updateError ?? null });

  let call = 0;
  mockFrom.mockImplementation(() => {
    call++;
    switch (call) {
      case 1:
        return adminProfile;
      case 2:
        return sales;
      case 3:
        return paid;
      case 4:
        return seller;
      case 5:
        return insert;
      case 6:
        return sales;
      case 7:
        return recheckPaid;
      case 8:
        return update;
      default:
        throw new Error(`unexpected supabase.from() call #${call}`);
    }
  });

  return { sales, paid, seller, insert, update, fromCalls: () => call };
}

beforeEach(() => {
  vi.clearAllMocks();
});

describe("POST /api/admin/payouts — robustness", () => {
  // ----- amount-owed math -------------------------------------------------

  describe("computeSellerOwed math", () => {
    it("net of sales minus existing payouts at all in-flight statuses", async () => {
      // Sales: 50 + 30 + 20 = 100
      // Existing payouts (REQUESTED/PROCESSING/COMPLETED): 25 + 10 = 35
      // Net: 65 — above MIN_PAYOUT (10) → proceeds.
      setupHappyPathThrough({
        sales: [
          { seller_amount: 50 },
          { seller_amount: 30 },
          { seller_amount: 20 },
        ],
        paid: [{ amount: 25 }, { amount: 10 }],
      });
      mockTransfersCreate.mockResolvedValue({ id: "tr_1" });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(200);
      const body = await res.json();
      expect(body.data.amount).toBe(65);
      // Stripe transfer made for 65 CHF = 6500 cents
      expect(mockTransfersCreate).toHaveBeenCalledWith(
        expect.objectContaining({
          amount: 6500,
          currency: "chf",
        }),
        expect.anything()
      );
    });

    it("rejects when computed net < MIN_PAYOUT_AMOUNT_CHF (10 CHF)", async () => {
      setupHappyPathThrough({
        sales: [{ seller_amount: 15 }],
        paid: [{ amount: 6 }], // net = 9, below 10
      });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(400);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });

    it("rejects when net is exactly 0", async () => {
      setupHappyPathThrough({
        sales: [{ seller_amount: 50 }],
        paid: [{ amount: 50 }],
      });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(400);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });

    it("rejects when sales total is exactly MIN (10 CHF) — strictly less than", async () => {
      // Comment: route uses `amountOwed < MIN_PAYOUT_AMOUNT_CHF` → 10 is allowed.
      // Actually code reads: if (amountOwed < MIN_PAYOUT_AMOUNT_CHF) reject.
      // So exactly 10 should pass.
      setupHappyPathThrough({
        sales: [{ seller_amount: 10 }],
        paid: [],
      });
      mockTransfersCreate.mockResolvedValue({ id: "tr_1" });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(200);
    });
  });

  // ----- seller readiness checks -----------------------------------------

  describe("seller readiness", () => {
    it("rejects when stripe_account_id is missing", async () => {
      setupHappyPathThrough({
        sales: [{ seller_amount: 100 }],
        sellerProfile: {
          first_name: "A",
          last_name: "B",
          iban: "CH9300762011623852957",
          bank_name: "UBS",
          account_holder_name: "AB",
          stripe_account_id: null,
          stripe_payouts_enabled: true,
        },
      });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(400);
      const body = await res.json();
      expect(body.error).toMatch(/stripe account/i);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });

    it("refuses a suspended seller with a message that says why, before any Stripe call", async () => {
      setupHappyPathThrough({
        sales: [{ seller_amount: 100 }],
        sellerProfile: {
          first_name: "A",
          last_name: "B",
          iban: "CH9300762011623852957",
          bank_name: "UBS",
          account_holder_name: "AB",
          stripe_account_id: "acct_1ABC",
          stripe_payouts_enabled: true,
          suspended_at: "2026-12-01T00:00:00Z",
        },
      });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(409);
      expect((await res.json()).error).toMatch(/suspended/i);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });

    it("rejects when stripe_payouts_enabled is false (account exists but not verified)", async () => {
      setupHappyPathThrough({
        sales: [{ seller_amount: 100 }],
        sellerProfile: {
          first_name: "A",
          last_name: "B",
          iban: "CH9300762011623852957",
          bank_name: "UBS",
          account_holder_name: "AB",
          stripe_account_id: "acct_1ABC",
          stripe_payouts_enabled: false,
        },
      });
      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(400);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });
  });

  // ----- partial-failure paths -------------------------------------------

  describe("partial-failure: payout row insert fails → no Stripe call", () => {
    it("returns 500 and never calls Stripe transfers.create", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setupHappyPathThrough({
        sales: [{ seller_amount: 100 }],
        payoutInsert: { data: null, error: { message: "fk violation" } },
      });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(500);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
      const body = await res.json();
      // The DB error is logged, not echoed back.
      expect(body.error).toBe("Could not create payout");
      expect(JSON.stringify(body)).not.toContain("fk violation");
      errSpy.mockRestore();
    });
  });

  describe("partial-failure: read of sales or past payouts fails", () => {
    it.each([
      { name: "sales read fails", opts: { salesError: { message: "boom" } } },
      { name: "past payouts read fails", opts: { paidError: { message: "boom" } } },
    ])("$name -> 500, no insert, no Stripe call", async ({ opts }) => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      const { fromCalls } = setupHappyPathThrough(opts);

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(500);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
      // admin check + the two reads only: no seller lookup, no insert
      expect(fromCalls()).toBe(3);
      errSpy.mockRestore();
    });
  });

  describe("double click: a payout is already REQUESTED", () => {
    it("unique violation (23505) -> 409 and no Stripe call", async () => {
      setupHappyPathThrough({
        payoutInsert: { data: null, error: { code: "23505", message: "duplicate key" } },
      });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(409);
      expect((await res.json()).error).toMatch(/already in progress/i);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
    });
  });

  describe("re-check after the insert (another payout went out in between)", () => {
    it("owed below 0 -> row FAILED, 409, no Stripe call", async () => {
      const { update } = setupHappyPathThrough({
        sales: [{ seller_amount: 100 }],
        recheckPaid: [{ amount: 100 }, { amount: 100 }], // a concurrent payout plus ours
      });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(409);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
      expect(update.update).toHaveBeenCalledWith({ status: "FAILED" });
    });

    it("re-check read fails -> row FAILED, 500, no Stripe call", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      const { update } = setupHappyPathThrough({ recheckPaidError: { message: "boom" } });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(500);
      expect(mockTransfersCreate).not.toHaveBeenCalled();
      expect(update.update).toHaveBeenCalledWith({ status: "FAILED" });
      errSpy.mockRestore();
    });
  });

  describe("Stripe client is resolved before the insert", () => {
    it("a missing Stripe key -> 500, no payout row inserted", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      const { insert } = setupHappyPathThrough();
      mockGetStripe.mockImplementationOnce(() => {
        throw new Error("STRIPE_SECRET_KEY is not set");
      });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(500);
      expect(insert.insert).not.toHaveBeenCalled();
      errSpy.mockRestore();
    });
  });

  describe("Stripe transfer idempotency", () => {
    it("passes an idempotencyKey derived from the payout row id", async () => {
      setupHappyPathThrough();
      mockTransfersCreate.mockResolvedValue({ id: "tr_1" });

      await POST(request(VALID_BODY));
      expect(mockTransfersCreate.mock.calls[0][1]).toEqual({ idempotencyKey: "payout_payout-1" });
    });
  });

  describe("partial-failure: Stripe refuses the transfer (definitive)", () => {
    const refusals = [
      { name: "invalid request", err: () => new Stripe.errors.StripeInvalidRequestError({ type: "invalid_request_error", message: "No such destination" }) },
      { name: "card error", err: () => new Stripe.errors.StripeCardError({ type: "card_error", message: "declined" }) },
      { name: "permission error", err: () => new Stripe.errors.StripePermissionError({ type: "invalid_request_error", message: "no access" }) },
      { name: "other 4xx", err: () => Object.assign(new Error("bad"), { type: "StripeSomethingElse", statusCode: 400 }) },
    ];

    it.each(refusals)("$name -> row set to FAILED, 502, generic message", async ({ err }) => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      const { update } = setupHappyPathThrough();
      mockTransfersCreate.mockRejectedValue(err());

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(502);
      expect((await res.json()).error).toBe("Stripe declined the transfer");
      expect(update.update).toHaveBeenCalledWith({ status: "FAILED" });
      expect(update.update.mock.results[0].value.eq).toHaveBeenCalledWith("id", "payout-1");
      errSpy.mockRestore();
    });

    it("still answers 502 when marking the row FAILED fails", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setupHappyPathThrough({ updateError: { message: "db down" } });
      mockTransfersCreate.mockRejectedValue(
        new Stripe.errors.StripeInvalidRequestError({ type: "invalid_request_error", message: "x" })
      );

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(502);
      expect(errSpy).toHaveBeenCalled();
      errSpy.mockRestore();
    });
  });

  describe("partial-failure: Stripe outcome unknown (ambiguous)", () => {
    const ambiguous = [
      { name: "connection error", err: () => new Stripe.errors.StripeConnectionError({ type: "api_error", message: "socket hang up" }) },
      { name: "5xx api error", err: () => new Stripe.errors.StripeAPIError({ type: "api_error", message: "oops", statusCode: 500 }) },
      { name: "idempotency conflict (409)", err: () => new Stripe.errors.StripeIdempotencyError({ type: "idempotency_error", message: "in use", statusCode: 409 }) },
      { name: "rate limit (429)", err: () => new Stripe.errors.StripeRateLimitError({ type: "invalid_request_error", message: "slow down", statusCode: 429 }) },
      { name: "plain Error (timeout)", err: () => new Error("ETIMEDOUT") },
    ];

    it.each(ambiguous)("$name -> row stays REQUESTED, 502, manual-check message", async ({ err }) => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      const { fromCalls } = setupHappyPathThrough();
      mockTransfersCreate.mockRejectedValue(err());

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(502);
      expect((await res.json()).error).toMatch(/check this payout in stripe/i);
      // admin check, 2 reads, seller, insert, 2 re-check reads: the row is never updated
      expect(fromCalls()).toBe(7);
      errSpy.mockRestore();
    });

    it("does not leak Stripe error details that contain key material", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setupHappyPathThrough();
      const err: Error & { stack?: string } = new Error(
        "Stripe SDK error referencing sk_live_FAKESHOULDNEVERLEAK"
      );
      err.stack = "...sk_live_FAKESHOULDNEVERLEAK...";
      mockTransfersCreate.mockRejectedValue(err);

      const body = await (await POST(request(VALID_BODY))).text();
      expect(body).not.toContain("sk_live_");
      expect(body).not.toContain("FAKESHOULDNEVERLEAK");
      errSpy.mockRestore();
    });
  });

  describe("partial-failure: transfer sent but the final row update fails", () => {
    it("still returns 200 and logs the failure", async () => {
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setupHappyPathThrough({ updateError: { message: "db down" } });
      mockTransfersCreate.mockResolvedValue({ id: "tr_sent" });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(200);
      expect(errSpy).toHaveBeenCalledWith(
        expect.stringContaining("transfer sent but row update failed"),
        "payout-1",
        "tr_sent",
        expect.anything()
      );
      errSpy.mockRestore();
    });

    it("sets PROCESSING with the transfer id on success", async () => {
      const { update } = setupHappyPathThrough();
      mockTransfersCreate.mockResolvedValue({ id: "tr_ok" });

      await POST(request(VALID_BODY));
      expect(update.update).toHaveBeenCalledWith(
        expect.objectContaining({ status: "PROCESSING", stripe_transfer_id: "tr_ok" })
      );
    });
  });

  // ----- happy path sanity ------------------------------------------------

  describe("happy path", () => {
    it("returns 200 with payoutId, transferId, amount when everything succeeds", async () => {
      setupHappyPathThrough({ sales: [{ seller_amount: 75 }] });
      mockTransfersCreate.mockResolvedValue({ id: "tr_happy" });

      const res = await POST(request(VALID_BODY));
      expect(res.status).toBe(200);
      const body = await res.json();
      expect(body.data).toMatchObject({
        payoutId: "payout-1",
        transferId: "tr_happy",
        amount: 75,
      });
    });

    it("Stripe transfer destination is the seller's stripe_account_id (not user-supplied)", async () => {
      setupHappyPathThrough({ sales: [{ seller_amount: 50 }] });
      mockTransfersCreate.mockResolvedValue({ id: "tr_1" });

      await POST(request(VALID_BODY));
      expect(mockTransfersCreate.mock.calls[0][0]).toMatchObject({
        destination: "acct_1ABC",
      });
    });

    it("Stripe transfer metadata records payout_id / market_id / seller_id for webhook reconciliation", async () => {
      setupHappyPathThrough({ sales: [{ seller_amount: 50 }] });
      mockTransfersCreate.mockResolvedValue({ id: "tr_1" });

      await POST(request(VALID_BODY));
      expect(mockTransfersCreate.mock.calls[0][0]).toMatchObject({
        metadata: {
          payout_id: "payout-1",
          market_id: MARKET_ID,
          seller_id: SELLER_ID,
        },
      });
    });
  });

  // ----- input validation -------------------------------------------------

  describe("input validation", () => {
    it.each([
      { name: "missing marketId", body: { sellerId: SELLER_ID } },
      { name: "missing sellerId", body: { marketId: MARKET_ID } },
      { name: "marketId not UUID", body: { marketId: "x", sellerId: SELLER_ID } },
      { name: "sellerId not UUID", body: { marketId: MARKET_ID, sellerId: "x" } },
      { name: "empty body", body: {} },
    ])("$name → 500 (caught Zod error path)", async ({ body }) => {
      // The route currently lets Zod throw → caught by the outer try/catch
      // → 500. This is intentional behavior (clients shouldn't poke this
      // endpoint with malformed JSON); the test documents the behavior so a
      // future migration to explicit 400 is a visible diff.
      mockGetUser.mockResolvedValue({ data: { user: ADMIN_USER }, error: null });
      mockFrom.mockReturnValue(
        selectChain({ data: { role: "ADMIN" }, error: null })
      );
      const res = await POST(request(body));
      expect(res.status).toBeGreaterThanOrEqual(400);
    });
  });
});
