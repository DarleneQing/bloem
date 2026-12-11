import { describe, expect, it, vi } from "vitest";
import { linkQrCode } from "./qr-link";
import { ACCOUNT_SUSPENDED_MESSAGE } from "@/lib/auth/suspension";

const run = (res: { data: unknown; error: { code: string; message: string } | null }) =>
  linkQrCode({ rpc: vi.fn().mockResolvedValue(res) } as never, "q", "i");

describe("linkQrCode", () => {
  it("returns the function's result and calls it with the two ids", async () => {
    const rpc = vi.fn().mockResolvedValue({ data: { qrCode: { id: "q" }, item: { id: "i" } }, error: null });
    expect(await linkQrCode({ rpc } as never, "q", "i")).toEqual({ data: { qrCode: { id: "q" }, item: { id: "i" } } });
    expect(rpc).toHaveBeenCalledWith("link_qr_code_to_item", { p_qr_code_id: "q", p_item_id: "i" });
  });

  it.each([
    ["P0002", "Item not found", 404],
    ["22023", "You have reached your hanger limit.", 400],
    ["42501", "You need a paid hanger rental for this market before linking items", 403],
    ["42501", "You are not registered for this market", 403],
    ["42501", "You do not own this item", 403],
    ["42501", "Authentication required", 401],
    ["42501", "Your registration for this market is not approved", 403],
  ])("maps %s '%s' to %i and keeps the message", async (code, message, status) => {
    expect(await run({ data: null, error: { code, message } })).toEqual({ error: message, status });
  });

  it("shows the shared account-suspended message when the database refuses a suspended user", async () => {
    expect(await run({ data: null, error: { code: "42501", message: "account_suspended" } })).toEqual({
      error: ACCOUNT_SUSPENDED_MESSAGE,
      status: 403,
    });
  });

  it("hides an unknown database error behind a generic 500", async () => {
    expect(await run({ data: null, error: { code: "XX000", message: "secret internals" } })).toEqual({
      error: "Failed to link QR code",
      status: 500,
    });
  });
});
