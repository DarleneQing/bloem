import type { createClient } from "@/lib/supabase/server";

export type OwedResult = { owed: number; error: null } | { owed: null; error: string };

/** What the seller is still owed for one market: completed sales minus payouts already requested, processing or paid. */
export async function computeSellerOwed(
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

