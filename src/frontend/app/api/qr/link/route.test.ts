import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const { mockCreateClient, mockRpc, mockRequireSeller } = vi.hoisted(() => ({
  mockCreateClient: vi.fn(),
  mockRpc: vi.fn(),
  mockRequireSeller: vi.fn(),
}));
vi.mock("@/lib/supabase/server", () => ({ createClient: mockCreateClient }));
vi.mock("@/lib/auth/utils", () => ({ requireActiveSellerServer: mockRequireSeller }));

import { POST } from "./route";

const QR = "22222222-2222-4222-8222-222222222222";
const ITEM = "33333333-3333-4333-8333-333333333333";

const post = (body: unknown = { qrCodeId: QR, itemId: ITEM }) =>
  POST(new NextRequest("http://localhost/api/qr/link", { method: "POST", body: JSON.stringify(body) }));

beforeEach(() => {
  vi.clearAllMocks();
  mockRequireSeller.mockResolvedValue({ id: "seller" });
  mockCreateClient.mockResolvedValue({ rpc: mockRpc });
});

describe("POST /api/qr/link", () => {
  it("links through the database function and returns its result", async () => {
    const data = { qrCode: { id: QR, status: "LINKED" }, item: { id: ITEM, status: "RACK" } };
    mockRpc.mockResolvedValue({ data, error: null });
    const res = await post();
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ success: true, data });
    expect(mockRpc).toHaveBeenCalledWith("link_qr_code_to_item", { p_qr_code_id: QR, p_item_id: ITEM });
  });

  it.each([
    ["42501", "You need a paid hanger rental for this market before linking items", 403],
    ["42501", "You are not registered for this market", 403],
    ["42501", "You do not own this item", 403],
    ["22023", "You have reached your hanger limit. You have rented 1 hanger(s) and have already linked 1 item(s).", 400],
    ["22023", "Item must be in WARDROBE status to link QR code", 400],
    ["22023", "QR code is already linked", 400],
    ["P0002", "QR code not found", 404],
  ])("refuses (%s) with the database message: %s", async (code, message, status) => {
    mockRpc.mockResolvedValue({ data: null, error: { code, message } });
    const res = await post();
    expect(res.status).toBe(status);
    expect(await res.json()).toEqual({ success: false, error: message });
  });

  it("returns 400 for an invalid body without calling the database", async () => {
    const res = await post({ qrCodeId: "nope" });
    expect(res.status).toBe(400);
    expect(mockRpc).not.toHaveBeenCalled();
  });

  it("returns 401 when the seller check fails", async () => {
    mockRequireSeller.mockRejectedValue(new Error("Authentication required"));
    const res = await post();
    expect(res.status).toBe(401);
    expect(mockRpc).not.toHaveBeenCalled();
  });
});
