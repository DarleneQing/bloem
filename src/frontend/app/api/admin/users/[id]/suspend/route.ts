import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { requireAdminServer } from "@/lib/auth/utils";
import { syncProfile as syncMarketingAudience } from "@/lib/email/audiences";
import {
  buildSuspendSummary,
  buildUnsuspendSummary,
  type SuspensionSummary,
  type UnsuspendSummary,
} from "@/lib/admin/suspension-summary";

/**
 * POST /api/admin/users/[id]/suspend
 * Toggle account suspension (reversible).
 *
 * Suspending calls the database function admin_suspend_account() (migration 066):
 * one transaction that sets the date, empties the cart, sets approved registrations
 * back to PENDING and cancels unpaid rentals. The response carries what it touched
 * (`summary`), shown once on the admin users screen and never stored.
 * Unsuspending only clears the date and restores nothing; the response lists the
 * registrations still waiting for approval.
 */
export async function POST(_request: NextRequest, props: { params: Promise<{ id: string }> }) {
  const params = await props.params;
  try {
    const admin = await requireAdminServer();
    const supabase = await createClient();

    if (admin.id === params.id) {
      return NextResponse.json(
        { success: false, error: "You cannot suspend your own account" },
        { status: 400 }
      );
    }

    const { data: target, error: fetchError } = await supabase
      .from("profiles")
      .select("id, role, suspended_at")
      .eq("id", params.id)
      .single();

    if (fetchError || !target) {
      return NextResponse.json({ success: false, error: "User not found" }, { status: 404 });
    }

    if (target.role === "ADMIN") {
      return NextResponse.json(
        { success: false, error: "Admin accounts cannot be suspended" },
        { status: 400 }
      );
    }

    const suspend = target.suspended_at == null;
    let user: { id: string; suspended_at: string | null };
    let summary: SuspensionSummary | UnsuspendSummary;

    if (suspend) {
      const { data: result, error: rpcError } = await supabase.rpc("admin_suspend_account", {
        p_user: params.id,
      });
      if (rpcError || !result) {
        return NextResponse.json(
          { success: false, error: "Failed to update suspension status" },
          { status: rpcError?.code === "22023" ? 400 : 500 }
        );
      }
      const outcome = result as Record<string, unknown>;
      user = { id: params.id, suspended_at: String(outcome.suspended_at) };
      summary = await buildSuspendSummary(supabase, params.id, outcome);
    } else {
      const { data: updated, error: updateError } = await supabase
        .from("profiles")
        .update({ suspended_at: null, updated_at: new Date().toISOString() })
        .eq("id", params.id)
        .select("id, suspended_at")
        .single();

      if (updateError || !updated) {
        return NextResponse.json(
          { success: false, error: "Failed to update suspension status" },
          { status: 500 }
        );
      }
      user = updated;
      summary = await buildUnsuspendSummary(supabase, params.id);
    }

    // Suspended users must be removed from all marketing audiences regardless
    // of consent. Re-instated users get re-added if they consented.
    // Best-effort: never let an audience sync error break the admin response.
    try {
      const { data: fresh } = await supabase
        .from("profiles")
        .select(
          "email, first_name, last_name, role, stripe_account_id, stripe_payouts_enabled, marketing_consent, marketing_unsubscribe_token, suspended_at"
        )
        .eq("id", params.id)
        .single();
      if (fresh) {
        await syncMarketingAudience(fresh);
      }
    } catch {
      // Swallow — audience sync is a projection, the suspension already persisted.
    }

    return NextResponse.json({
      success: true,
      data: {
        user,
        suspended: suspend,
        summary,
      },
    });
  } catch {
    return NextResponse.json({ success: false, error: "Internal server error" }, { status: 500 });
  }
}
