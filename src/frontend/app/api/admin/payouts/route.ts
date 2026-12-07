import { NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { createClient } from "@/lib/supabase/server";
import { requireAdminServer } from "@/lib/auth/utils";
import { getStripe } from "@/lib/stripe/server";
import { chfToStripeCents, MIN_PAYOUT_AMOUNT_CHF } from "@/lib/stripe/fees";

const payoutBodySchema = z.object({
  marketId: z.string().uuid(),
  sellerId: z.string().uuid(),
});

/** Postgres unique_violation: a payout for this seller and market is already REQUESTED. */
const UNIQUE_VIOLATION = "23505";

/** Stripe error types that mean "Stripe received the request and refused it". */
const DEFINITIVE_STRIPE_ERRORS = new Set([
  "StripeInvalidRequestError",
  "StripeCardError",
  "StripePermissionError",
]);
/** Never definitive: the outcome may be unknown, or the call may still be running. */
const AMBIGUOUS_STRIPE_ERRORS = new Set([
  "StripeConnectionError",
  "StripeAPIError",
  "StripeIdempotencyError",
  "StripeRateLimitError",
]);

/** True only when Stripe clearly refused the transfer, so no money moved. */
function isDefinitiveStripeRefusal(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const { type, statusCode } = error as { type?: string; statusCode?: number };
  if (type && AMBIGUOUS_STRIPE_ERRORS.has(type)) return false;
  if (type && DEFINITIVE_STRIPE_ERRORS.has(type)) return true;
  return typeof statusCode === "number" && statusCode >= 400 && statusCode < 500 && statusCode !== 409 && statusCode !== 429;
}

type OwedResult = { owed: number; error: null } | { owed: null; error: string };

async function computeSellerOwed(
  supabase: Awaited<ReturnType<typeof createClient>>,
  marketId: string,
  sellerId: string
): Promise<OwedResult> {
  const { data: sales, error: salesError } = await supabase
    .from("transactions")
    .select("seller_amount")
    .eq("market_id", marketId)
    .eq("seller_id", sellerId)
    .eq("type", "PURCHASE")
    .eq("status", "COMPLETED");

  const { data: paid, error: paidError } = await supabase
    .from("payouts")
    .select("amount")
    .eq("market_id", marketId)
    .eq("seller_id", sellerId)
    .in("status", ["REQUESTED", "PROCESSING", "COMPLETED"]);

  // A failed read must never count as zero: a failed payouts read would pay the full amount again.
  if (salesError || paidError) {
    console.error("Admin payout: could not read amounts owed:", salesError ?? paidError);
    return { owed: null, error: "Could not read sales and payouts" };
  }

  const gross = (sales ?? []).reduce((sum, r) => sum + Number(r.seller_amount), 0);
  const paidOut = (paid ?? []).reduce((sum, r) => sum + Number(r.amount), 0);
  return { owed: Math.round((gross - paidOut) * 100) / 100, error: null };
}

/** Mark a row FAILED so it stops counting as paid. A failed update is logged; the row then stays REQUESTED (safe). */
async function markPayoutFailed(supabase: Awaited<ReturnType<typeof createClient>>, payoutId: string) {
  const { error } = await supabase.from("payouts").update({ status: "FAILED" }).eq("id", payoutId);
  if (error) {
    console.error("Admin payout: could not mark payout FAILED:", payoutId, error);
  }
}

export async function POST(request: NextRequest) {
  try {
    await requireAdminServer();
    const supabase = await createClient();

    const body = payoutBodySchema.parse(await request.json());
    const { marketId, sellerId } = body;

    const owedResult = await computeSellerOwed(supabase, marketId, sellerId);
    if (owedResult.error !== null) {
      return NextResponse.json({ error: owedResult.error }, { status: 500 });
    }
    const amountOwed = owedResult.owed;

    if (amountOwed < MIN_PAYOUT_AMOUNT_CHF) {
      return NextResponse.json({ error: "Nothing to pay out for this seller" }, { status: 400 });
    }

    const { data: sellerProfile } = await supabase
      .from("profiles")
      .select(
        "first_name, last_name, iban, bank_name, account_holder_name, stripe_account_id, stripe_payouts_enabled"
      )
      .eq("id", sellerId)
      .single();

    if (!sellerProfile?.stripe_account_id || !sellerProfile.stripe_payouts_enabled) {
      return NextResponse.json({ error: "Seller Stripe account is not ready" }, { status: 400 });
    }

    // Resolve the Stripe client before the insert: a missing key must not leave a stuck REQUESTED row.
    const stripe = getStripe();

    const accountHolder =
      sellerProfile.account_holder_name ??
      `${sellerProfile.first_name} ${sellerProfile.last_name}`.trim();

    const { data: payoutRow, error: insertError } = await supabase
      .from("payouts")
      .insert({
        seller_id: sellerId,
        market_id: marketId,
        amount: amountOwed,
        status: "REQUESTED",
        iban: sellerProfile.iban ?? "STRIPE",
        bank_name: sellerProfile.bank_name ?? "Stripe Connect",
        account_holder_name: accountHolder,
      })
      .select("id")
      .single();

    if (insertError?.code === UNIQUE_VIOLATION) {
      return NextResponse.json({ error: "Payout already in progress" }, { status: 409 });
    }

    if (insertError || !payoutRow) {
      console.error("Admin payout: insert failed:", insertError);
      return NextResponse.json({ error: "Could not create payout" }, { status: 500 });
    }

    // Re-check with the new row counted: another request may have paid out between our first read and
    // the insert (the unique index only covers rows that are still REQUESTED).
    const recheck = await computeSellerOwed(supabase, marketId, sellerId);
    if (recheck.error !== null || recheck.owed < 0) {
      await markPayoutFailed(supabase, payoutRow.id);
      return recheck.error !== null
        ? NextResponse.json({ error: recheck.error }, { status: 500 })
        : NextResponse.json({ error: "Payout already in progress" }, { status: 409 });
    }

    let transfer;
    try {
      // The key is tied to the payout row, so a repeated call can never send a second transfer.
      transfer = await stripe.transfers.create(
        {
          amount: chfToStripeCents(amountOwed),
          currency: "chf",
          destination: sellerProfile.stripe_account_id,
          metadata: {
            payout_id: payoutRow.id,
            market_id: marketId,
            seller_id: sellerId,
          },
        },
        { idempotencyKey: `payout_${payoutRow.id}` }
      );
    } catch (stripeError) {
      console.error("Admin payout: Stripe transfer failed:", payoutRow.id, stripeError);
      if (!isDefinitiveStripeRefusal(stripeError)) {
        // Outcome unknown: keep the row REQUESTED so it still counts as paid and blocks a second payout.
        return NextResponse.json(
          { error: "Transfer status unknown. Check this payout in Stripe before trying again." },
          { status: 502 }
        );
      }
      await markPayoutFailed(supabase, payoutRow.id);
      return NextResponse.json({ error: "Stripe declined the transfer" }, { status: 502 });
    }

    // The transfer already went out: log a failed update, but still report success.
    const { error: updateError } = await supabase
      .from("payouts")
      .update({
        stripe_transfer_id: transfer.id,
        status: "PROCESSING",
        processed_at: new Date().toISOString(),
      })
      .eq("id", payoutRow.id);
    if (updateError) {
      console.error("Admin payout: transfer sent but row update failed:", payoutRow.id, transfer.id, updateError);
    }

    return NextResponse.json({
      data: {
        payoutId: payoutRow.id,
        transferId: transfer.id,
        amount: amountOwed,
      },
    });
  } catch (error) {
    if (error instanceof Error && error.message === "Authentication required") {
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
    }
    if (error instanceof Error && error.message === "Admin status required") {
      return NextResponse.json({ error: "Admin access required" }, { status: 403 });
    }
    console.error("Admin payout error:", error);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
