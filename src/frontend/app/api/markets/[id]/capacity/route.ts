import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import {
  isMarketVisibleToUsers,
  userVisibleMarketsEndDateMin,
  USER_VISIBLE_MARKET_STATUS,
} from "@/lib/markets/user-visibility";

export async function GET(_request: NextRequest, props: { params: Promise<{ id: string }> }) {
  const params = await props.params;
  try {
    const supabase = await createClient();
    const { data: m, error } = await supabase
      .from("markets")
      .select("id,status,end_date,max_vendors,current_vendors,max_hangers,current_hangers")
      .eq("id", params.id)
      .eq("status", USER_VISIBLE_MARKET_STATUS)
      .gte("end_date", userVisibleMarketsEndDateMin())
      .single();

    if (error || !m || !isMarketVisibleToUsers(m)) {
      return NextResponse.json({ success: false, error: "Market not found" }, { status: 404 });
    }

    // Live vendor occupancy: count enrollments for this market
    const { count: vendorsCurrentCount } = await supabase
      .from("market_enrollments")
      .select("id", { count: "exact", head: true })
      .eq("market_id", params.id)
      .eq("status", "APPROVED");

    const vendorsMax = Math.max(0, Number(m.max_vendors ?? 0) || 0);
    // Always use live count from enrollments (0 if no enrollments found)
    const vendorsCurrent = Math.max(0, Number(vendorsCurrentCount ?? 0) || 0);
    
    const hangersMax = Math.max(0, Number((m as any).max_hangers ?? 0) || 0);
    // Live hangers occupancy: sum PENDING + CONFIRMED rentals for this market
    const { data: hangerSums, error: hangerSumsError } = await supabase
      .from("hanger_rentals")
      .select("hanger_count")
      .eq("market_id", params.id)
      .in("status", ["PENDING", "CONFIRMED"]);
    
    if (hangerSumsError) {
      console.error("Error fetching hanger sums:", hangerSumsError);
    }
    
    // Always use live count from rentals (0 if no rentals found)
    const hangersCurrent = Math.max(0, Array.isArray(hangerSums)
      ? hangerSums.reduce((sum: number, r: any) => sum + Number(r.hanger_count || 0), 0)
      : 0);

    const vendors = {
      max: vendorsMax,
      current: vendorsCurrent,
      available: Math.max(0, vendorsMax - vendorsCurrent),
    };
    const hangers = {
      max: hangersMax,
      current: hangersCurrent,
      available: Math.max(0, hangersMax - hangersCurrent),
    };

    return NextResponse.json({ success: true, data: { vendors, hangers } });
  } catch (_err: any) {
    return NextResponse.json({ success: false, error: "Failed to fetch capacity" }, { status: 500 });
  }
}


