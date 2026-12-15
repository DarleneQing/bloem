"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { requireActiveSellerServer } from "@/lib/auth/utils";
import { qrCodeLinkingSchema } from "./validations";
import { linkQrCode } from "@/lib/supabase/qr-link";
import type { QRCodeLinkingInput } from "@/types/qr-codes";

/**
 * Link QR code to item
 * Requires:
 * - User is active seller
 * - User is enrolled in the market associated with QR code batch
 * - QR code is UNUSED
 * - Item is in WARDROBE status and belongs to user
 * - Item will be updated to RACK status and assigned to market
 */
export async function linkQRCodeToItem(input: QRCodeLinkingInput) {
  try {
    const validated = qrCodeLinkingSchema.parse(input);
    await requireActiveSellerServer();
    const supabase = await createClient();

    // The database function does every check and both writes (migration 065).
    const result = await linkQrCode(supabase, validated.qrCodeId, validated.itemId);
    if ("error" in result) {
      return { error: result.error } as const;
    }

    revalidatePath("/qr/link");
    revalidatePath("/wardrobe");

    return { data: result.data } as const;
  } catch (error: any) {
    if (error.message === "Authentication required" || error.message === "Active seller status required") {
      return { error: error.message } as const;
    }
    return { error: error.message || "Failed to link QR code" } as const;
  }
}

