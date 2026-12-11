import { beforeEach, describe, expect, it, vi } from "vitest";

const { mockRpc, mockRequireSeller } = vi.hoisted(() => ({ mockRpc: vi.fn(), mockRequireSeller: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => ({ rpc: mockRpc }) }));
vi.mock("@/lib/auth/utils", () => ({ requireActiveSellerServer: mockRequireSeller }));
vi.mock("next/cache", () => ({ revalidatePath: vi.fn() }));

import { linkQRCodeToItem } from "./actions";

const input = { qrCodeId: "22222222-2222-4222-8222-222222222222", itemId: "33333333-3333-4333-8333-333333333333" };

beforeEach(() => {
  vi.clearAllMocks();
  mockRequireSeller.mockResolvedValue({ id: "seller" });
});

describe("linkQRCodeToItem", () => {
  it("returns the database function's result", async () => {
    const data = { qrCode: { id: "q" }, item: { id: "i" } };
    mockRpc.mockResolvedValue({ data, error: null });
    expect(await linkQRCodeToItem(input)).toEqual({ data });
  });

  it.each([
    ["42501", "You need a paid hanger rental for this market before linking items"],
    ["42501", "You are not registered for this market"],
    ["22023", "You have reached your hanger limit. You have rented 1 hanger(s) and have already linked 1 item(s)."],
    ["22023", "Item must be in WARDROBE status to link QR code"],
  ])("shows the refusal message (%s): %s", async (code, message) => {
    mockRpc.mockResolvedValue({ data: null, error: { code, message } });
    expect(await linkQRCodeToItem(input)).toEqual({ error: message });
  });

  it("does not call the database when the seller check fails", async () => {
    mockRequireSeller.mockRejectedValue(new Error("Active seller status required"));
    expect(await linkQRCodeToItem(input)).toEqual({ error: "Active seller status required" });
    expect(mockRpc).not.toHaveBeenCalled();
  });
});
