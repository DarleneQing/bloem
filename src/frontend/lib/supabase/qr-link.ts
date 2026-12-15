import type { SupabaseClient } from "@supabase/supabase-js";
import { mapSuspensionRefusal } from "@/lib/auth/suspension";

type LinkResult =
  | { data: { qrCode: Record<string, unknown>; item: Record<string, unknown> } }
  | { error: string; status: number };

/**
 * Link a QR tag to an item through the database function from migration 065.
 * The function does every check (owner, WARDROBE, tag unused, enrolment, paid
 * rental, hanger limit) and writes tag and item together, so both callers
 * (POST /api/qr/link and the linkQRCodeToItem action) share this one path.
 * Its refusals carry a readable message; the SQLSTATE picks the HTTP status.
 * Migration 066 adds two refusals: `account_suspended` (shown as the shared
 * suspended message) and "Your registration for this market is not approved".
 */
export async function linkQrCode(
  supabase: Pick<SupabaseClient, "rpc">,
  qrCodeId: string,
  itemId: string
): Promise<LinkResult> {
  const { data, error } = await supabase.rpc("link_qr_code_to_item", {
    p_qr_code_id: qrCodeId,
    p_item_id: itemId,
  });

  if (!error && data) return { data };

  switch (error?.code) {
    case "P0002":
      return { error: error.message, status: 404 };
    case "22023":
      return { error: error.message, status: 400 };
    case "42501":
      return {
        error: mapSuspensionRefusal(error.message),
        status: error.message === "Authentication required" ? 401 : 403,
      };
    default:
      return { error: "Failed to link QR code", status: 500 };
  }
}
