"use server";

import { createClient } from "@/lib/supabase/server";
import { mapSuspensionRefusal } from "@/lib/auth/suspension";
import { createHangerRentalSchema, updateHangerRentalSchema, hangerRentalIdSchema } from "./validations";
import { CreateHangerRentalInput, UpdateHangerRentalInput } from "@/types/rentals";

export async function createHangerRental(input: CreateHangerRentalInput) {
  const parsed = createHangerRentalSchema.safeParse(input);
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const { marketId, hangerCount } = parsed.data;
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" } as const;

  const { data } = await supabase
    .from("market_enrollments")
    .select("id, status")
    .eq("market_id", marketId)
    .eq("seller_id", user.id)
    .maybeSingle();
  if (!data || data.status !== "APPROVED") {
    return { error: "Seller enrollment not approved for this market" } as const;
  }

  // Call RPC directly to avoid URL parsing issues in server actions
  const { data: created, error: rpcError } = await supabase
    .rpc("rpc_create_hanger_rental", { p_market: marketId, p_count: hangerCount })
    .single();

  if (rpcError) {
    const errorMsg = mapSuspensionRefusal(
      (rpcError as any).message || (rpcError as any).details || rpcError?.code || "Failed to create hanger rental"
    );
    console.error("RPC Error:", rpcError);
    return { error: errorMsg } as const;
  }
  return { success: true, data: created } as const;
}

export async function updateHangerRental(input: UpdateHangerRentalInput) {
  const parsed = updateHangerRentalSchema.safeParse(input);
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const { id, hangerCount } = parsed.data;
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" } as const;

  const { data: updated, error: rpcError } = await supabase
    .rpc("rpc_update_hanger_rental_quantity", { p_rental: id, p_new_count: hangerCount })
    .single();
  if (rpcError) return { error: mapSuspensionRefusal((rpcError as any).message || "Failed") } as const;
  return { success: true, data: updated } as const;
}

export async function cancelHangerRental(id: string) {
  const parsed = hangerRentalIdSchema.safeParse({ id });
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const { id: rentalId } = parsed.data;
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" } as const;

  const { error: rpcError } = await supabase
    .rpc("rpc_cancel_hanger_rental", { p_rental: rentalId });
  if (rpcError) return { error: mapSuspensionRefusal((rpcError as any).message || "Failed") } as const;
  return { success: true } as const;
}


