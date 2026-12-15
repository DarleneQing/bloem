import type { createClient } from "@/lib/supabase/server";
import { computeSellerOwed } from "@/lib/payouts/owed";

type Db = Awaited<ReturnType<typeof createClient>>;

export interface SetBackRegistration {
  enrollmentId: string;
  marketId: string;
  marketName: string;
  startDate: string;
  endDate: string;
}

export interface RentalLine {
  rentalId: string;
  marketId: string;
  marketName: string;
  hangerCount: number;
  totalPrice: number;
}

export interface OwedLine {
  marketId: string;
  marketName: string;
  amount: number;
}

/** What one suspension touched. Shown once to the admin and never stored. */
export interface SuspensionSummary {
  itemsReturnedFromCart: number;
  registrationsSetBack: SetBackRegistration[];
  unpaidRentalsCancelled: RentalLine[];
  /** Paid rentals are left in place: the admin decides about a refund in Stripe. */
  paidRentalsLeft: RentalLine[];
  /** Money currently owed to the seller per market; null when it could not be read. */
  owed: OwedLine[] | null;
}

/** After an unsuspension: the registrations that still wait for the admin's approval. */
export interface UnsuspendSummary {
  /** null when they could not be read: unknown must not look like "none". */
  registrationsAwaitingApproval: SetBackRegistration[] | null;
}

type Json = Record<string, unknown>;
const text = (v: unknown) => String(v ?? "");

function toRegistration(r: Json): SetBackRegistration {
  return {
    enrollmentId: text(r.enrollment_id),
    marketId: text(r.market_id),
    marketName: text(r.market_name),
    startDate: text(r.start_date),
    endDate: text(r.end_date),
  };
}

function toRental(r: Json): RentalLine {
  return {
    rentalId: text(r.rental_id),
    marketId: text(r.market_id),
    marketName: text(r.market_name),
    hangerCount: Number(r.hanger_count),
    totalPrice: Number(r.total_price),
  };
}

const list = (v: unknown): Json[] => (Array.isArray(v) ? (v as Json[]) : []);

/**
 * Money currently owed to the seller per market, with the payouts list's own
 * calculation (computeSellerOwed). Only markets with something owed are listed.
 * Returns null when any read fails: "unknown" must never look like "nothing owed".
 */
async function readOwed(supabase: Db, sellerId: string): Promise<OwedLine[] | null> {
  const { data: sales, error } = await supabase
    .from("transactions")
    .select("market_id")
    .eq("seller_id", sellerId)
    .eq("type", "PURCHASE")
    .eq("status", "COMPLETED");
  if (error) {
    console.error("Suspension summary: could not read sales:", error);
    return null;
  }
  const marketIds = [...new Set((sales ?? []).map((s) => s.market_id as string | null).filter(Boolean))] as string[];
  if (marketIds.length === 0) return [];

  const { data: markets, error: marketsError } = await supabase
    .from("markets")
    .select("id, name")
    .in("id", marketIds);
  if (marketsError) {
    console.error("Suspension summary: could not read markets:", marketsError);
    return null;
  }
  const names = new Map((markets ?? []).map((m) => [m.id as string, m.name as string]));

  const lines: OwedLine[] = [];
  for (const marketId of marketIds) {
    const result = await computeSellerOwed(supabase, marketId, sellerId);
    if (result.error !== null) return null;
    if (result.owed > 0) {
      lines.push({ marketId, marketName: names.get(marketId) ?? "", amount: result.owed });
    }
  }
  return lines;
}

/** Turn admin_suspend_account()'s return value (plus the owed amounts) into the summary. */
export async function buildSuspendSummary(
  supabase: Db,
  sellerId: string,
  result: Json
): Promise<SuspensionSummary> {
  return {
    itemsReturnedFromCart: Number(result.items_returned_from_cart ?? 0),
    registrationsSetBack: list(result.registrations_set_back).map(toRegistration),
    unpaidRentalsCancelled: list(result.unpaid_rentals_cancelled).map(toRental),
    paidRentalsLeft: list(result.paid_rentals_left).map(toRental),
    owed: await readOwed(supabase, sellerId),
  };
}

/** Registrations of the user that wait for approval, for markets that have not ended. */
export async function buildUnsuspendSummary(supabase: Db, sellerId: string): Promise<UnsuspendSummary> {
  const { data, error } = await supabase
    .from("market_enrollments")
    .select("id, market_id, markets!inner(name, start_date, end_date)")
    .eq("seller_id", sellerId)
    .eq("status", "PENDING")
    .gte("markets.end_date", new Date().toISOString());
  if (error) {
    console.error("Unsuspend summary: could not read registrations:", error);
    return { registrationsAwaitingApproval: null };
  }
  return {
    registrationsAwaitingApproval: (data ?? []).map((row) => {
      const m = (Array.isArray(row.markets) ? row.markets[0] : row.markets) as Json;
      return toRegistration({
        enrollment_id: row.id,
        market_id: row.market_id,
        market_name: m?.name,
        start_date: m?.start_date,
        end_date: m?.end_date,
      });
    }),
  };
}
