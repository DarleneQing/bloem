import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import {
  USER_VISIBLE_MARKET_STATUS,
  userVisibleMarketsEndDateMin,
} from "@/lib/markets/user-visibility";
import { marketHoursFromDb } from "@/lib/markets/schedule-format";
import { sanitizeSearchTerm } from "@/lib/search";
import { logger } from "@/lib/logger";

// Reads cookies/request.url, so it is always dynamic; stops next build trying to prerender it (and logging the bail-out as an error).
export const dynamic = "force-dynamic";

// Public market listing
export async function GET(request: NextRequest) {
  try {
    const { searchParams } = new URL(request.url);

    const statusParam = (searchParams.get("status") || "ACTIVE").toUpperCase();
    const allowedStatuses = ["ACTIVE", "ALL"] as const;
    if (!allowedStatuses.includes(statusParam as (typeof allowedStatuses)[number])) {
      return NextResponse.json(
        { success: false, error: "Invalid status parameter" },
        { status: 400 }
      );
    }

    const page = Math.max(parseInt(searchParams.get("page") || "1", 10), 1);
    const limit = Math.min(Math.max(parseInt(searchParams.get("limit") || "20", 10), 1), 50);
    const offset = (page - 1) * limit;

    const search = searchParams.get("search")?.trim();
    const sortBy = (searchParams.get("sortBy") || "start_date").toLowerCase();
    const sortOrder = (searchParams.get("sortOrder") || "asc").toLowerCase();

    const allowedSortFields = ["start_date", "created_at"];
    const allowedSortOrders = ["asc", "desc"];
    if (!allowedSortFields.includes(sortBy) || !allowedSortOrders.includes(sortOrder)) {
      return NextResponse.json(
        { success: false, error: "Invalid sort parameters" },
        { status: 400 }
      );
    }

    const supabase = await createClient();

    let query = supabase
      .from("markets")
      .select("id,name,description,picture_url,location_name,location_address,location_lat,location_lng,start_date,end_date,opening_time,closing_time,max_vendors,current_vendors,max_hangers,current_hangers,hanger_price,unlimited_hangers_per_seller,max_hangers_per_seller,status,created_at,updated_at", { count: "exact" });

    // Public listings: ACTIVE markets that have not ended
    query = query
      .eq("status", USER_VISIBLE_MARKET_STATUS)
      .gte("end_date", userVisibleMarketsEndDateMin());

    if (search) {
      // Basic search on name/location
      const safeSearch = sanitizeSearchTerm(search);
      if (safeSearch) {
        query = query.or(
          `name.ilike.%${safeSearch}%,location_name.ilike.%${safeSearch}%,location_address.ilike.%${safeSearch}%`
        );
      }
    }

    query = query.order(sortBy as any, { ascending: sortOrder === "asc" }).range(offset, offset + limit - 1);

    const { data: markets, error, count } = await query;
    if (error) {
      logger.error("Error fetching markets:", error);
      return NextResponse.json(
        { success: false, error: "Failed to fetch markets" },
        { status: 500 }
      );
    }

    // Calculate live vendor counts by counting enrollments
    const marketIds = (markets || []).map(m => m.id);
    let vendorsMap: Record<string, number> = {};
    let hangersMap: Record<string, number> = {};
    
    if (marketIds.length > 0) {
      const [{ data: enrollments, error: enrollmentsError }, { data: rentals, error: rentalsError }] = await Promise.all([
        supabase
          .from("market_enrollments")
          .select("market_id, status")
          .in("market_id", marketIds)
          .eq("status", "APPROVED"),
        supabase.from("hanger_rentals").select("market_id,hanger_count,status").in("market_id", marketIds)
      ]);
      
      if (enrollmentsError) {
        logger.error("Error fetching enrollments:", enrollmentsError);
      }

      if (rentalsError) {
        logger.error("Error fetching rentals:", rentalsError);
      }
      
      // Count vendors by market_id
      if (enrollments && Array.isArray(enrollments)) {
        enrollments.forEach((e: any) => {
          if (e && e.market_id) {
            vendorsMap[e.market_id] = (vendorsMap[e.market_id] || 0) + 1;
          }
        });
      }
      
      // Sum hangers by market_id for PENDING or CONFIRMED rentals
      if (rentals && Array.isArray(rentals)) {
        rentals.forEach((r: any) => {
          if (r && r.market_id && (r.status === "PENDING" || r.status === "CONFIRMED")) {
            const count = Number(r.hanger_count) || 0;
            hangersMap[r.market_id] = (hangersMap[r.market_id] || 0) + count;
          }
        });
      }
    }

    const formatted = (markets || []).map((m) => {
      const pictureUrl = (m as any).picture_url;

      const maxVendors = Math.max(0, Number(m.max_vendors ?? 0) || 0);
      // Always use live count from enrollments (0 if no enrollments found)
      const currentVendors = Math.max(0, vendorsMap[m.id] ?? 0);
      
      const maxHangers = Math.max(0, Number((m as any).max_hangers ?? 0) || 0);
      // Always use live count from rentals (0 if no rentals found)
      const currentHangers = Math.max(0, hangersMap[m.id] ?? 0);
      
      return {
      id: m.id,
      name: m.name,
      description: m.description,
      pictureUrl: pictureUrl || "/assets/images/brand-transparent.png",
      location: {
        name: m.location_name,
        address: m.location_address,
        lat: m.location_lat,
        lng: m.location_lng,
      },
      dates: {
        start: m.start_date,
        end: m.end_date,
      },
      hours: marketHoursFromDb(
        (m as { opening_time?: string | null }).opening_time,
        (m as { closing_time?: string | null }).closing_time
      ),
      capacity: {
        maxVendors,
        currentVendors,
        availableSpots: Math.max(0, maxVendors - currentVendors),
        maxHangers,
        currentHangers,
        availableHangers: Math.max(0, maxHangers - currentHangers),
      },
      pricing: {
        hangerPrice: m.hanger_price,
      },
      policy: {
        unlimitedHangersPerSeller: (m as any).unlimited_hangers_per_seller || false,
        maxHangersPerSeller: (m as any).max_hangers_per_seller || 20,
      },
      status: m.status,
      createdAt: m.created_at,
      updatedAt: m.updated_at,
    };
    });

    return NextResponse.json({ success: true, data: { markets: formatted, page, limit, total: count ?? 0 } });
  } catch (err: any) {
    logger.error("Markets route error:", err);
    return NextResponse.json(
      { success: false, error: "Failed to fetch markets" },
      { status: 500 }
    );
  }
}


