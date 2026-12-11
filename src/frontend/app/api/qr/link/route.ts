import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { requireActiveSellerServer } from "@/lib/auth/utils";
import { qrCodeLinkingSchema } from "@/lib/validations/schemas";
import { linkQrCode } from "@/lib/supabase/qr-link";

/**
 * POST /api/qr/link
 * Link a QR code to an item
 * Requires active seller authentication
 */
export async function POST(request: NextRequest) {
  try {
    await requireActiveSellerServer();
    const body = await request.json();
    const validation = qrCodeLinkingSchema.safeParse(body);

    if (!validation.success) {
      return NextResponse.json(
        {
          success: false,
          error: "Validation failed",
          details: validation.error.issues.map((issue) => ({
            field: issue.path.join("."),
            message: issue.message,
          })),
        },
        { status: 400 }
      );
    }

    const { qrCodeId, itemId } = validation.data;
    const supabase = await createClient();

    // The database function checks owner, item status, tag, enrolment, paid rental
    // and hanger limit, and writes tag and item together (migration 065).
    const result = await linkQrCode(supabase, qrCodeId, itemId);
    if ("error" in result) {
      return NextResponse.json({ success: false, error: result.error }, { status: result.status });
    }

    return NextResponse.json({ success: true, data: result.data });
  } catch (error: any) {
    console.error("QR code linking error:", error);

    if (error.message === "Authentication required" || error.message === "Active seller status required") {
      return NextResponse.json(
        {
          success: false,
          error: error.message,
        },
        { status: 401 }
      );
    }

    return NextResponse.json(
      {
        success: false,
        error: "Failed to link QR code",
        details: process.env.NODE_ENV === "development" ? error.message : undefined,
      },
      { status: 500 }
    );
  }
}

