import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";
import { chain } from "@/tests/helpers/postgrest-chain";

const { mockCreateClient, mockFrom } = vi.hoisted(() => ({ mockCreateClient: vi.fn(), mockFrom: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({ createClient: mockCreateClient }));
vi.mock("@/lib/auth/utils", () => ({
  requireActiveSellerServer: vi.fn().mockResolvedValue({ id: "11111111-1111-4111-8111-111111111111" }),
}));

import { POST } from "./route";

const SELLER = "11111111-1111-4111-8111-111111111111";
const QR = "22222222-2222-4222-8222-222222222222";
const ITEM = "33333333-3333-4333-8333-333333333333";
const MARKET = "44444444-4444-4444-8444-444444444444";

const post = () =>
  POST(new NextRequest("http://localhost/api/qr/link", { method: "POST", body: JSON.stringify({ qrCodeId: QR, itemId: ITEM }) }));

type Results = Record<string, unknown[]>;

/** Each table returns its queued results in call order; filters are recorded per table. */
function setup(results: Results) {
  const filters: Record<string, string[][]> = {};
  mockFrom.mockImplementation((table: string) => {
    filters[table] ??= [];
    const next = () => ({ ...chain(results[table].shift(), filters[table]) });
    return { select: next, update: next };
  });
  mockCreateClient.mockResolvedValue({ from: mockFrom });
  return filters;
}

const ok = (data: unknown) => ({ data, error: null });
const happy = (): Results => ({
  qr_codes: [
    ok({ id: QR, status: "UNUSED", invalidated_at: null, qr_batches: { market_id: MARKET } }),
    { data: null, error: null }, // existing link lookup
    ok({ id: QR, status: "LINKED" }), // link update
  ],
  market_enrollments: [ok({ id: "e" })],
  hanger_rentals: [ok({ id: "r", hanger_count: 5, status: "CONFIRMED" })],
  items: [
    { count: 0, error: null }, // rack count
    ok({ id: ITEM, owner_id: SELLER, status: "WARDROBE", title: "t" }),
    ok({ id: ITEM, title: "t", status: "RACK", market_id: MARKET }),
  ],
});

beforeEach(() => vi.clearAllMocks());

describe("POST /api/qr/link", () => {
  it("looks only for a CONFIRMED rental (a PENDING one is not enough)", async () => {
    const filters = setup(happy());
    const res = await post();
    expect(res.status).toBe(200);
    expect(filters.hanger_rentals).toContainEqual(["eq", "status", "CONFIRMED"]);
  });

  it("refuses with 403 when there is no confirmed rental", async () => {
    const r = happy();
    r.hanger_rentals = [{ data: null, error: { message: "no rows" } }];
    setup(r);
    const res = await post();
    expect(res.status).toBe(403);
    expect((await res.json()).error).toMatch(/paid hanger rental/);
  });

  it("maps a database guard refusal (42501) on the code update to 403 with a clear message", async () => {
    const r = happy();
    r.qr_codes[2] = { data: null, error: { code: "42501", message: "qr_codes: you may not change this field" } };
    setup(r);
    const res = await post();
    expect(res.status).toBe(403);
    expect((await res.json()).error).toMatch(/QR code can.t be changed this way/);
  });
});
