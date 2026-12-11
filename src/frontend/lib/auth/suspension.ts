import type { SupabaseClient } from "@supabase/supabase-js";
import type { Profile } from "@/types/database";

export function isProfileSuspended(
  profile: Pick<Profile, "suspended_at"> | null | undefined
): boolean {
  return profile?.suspended_at != null;
}

export const ACCOUNT_SUSPENDED_MESSAGE =
  "Your account has been suspended. Contact support if you believe this is a mistake.";

/**
 * Read the caller's own suspension flag. A suspended user can still read their own
 * `profiles` row (migration 066 keeps it readable for the "Account suspended"
 * screen). Throws on a failed read: callers must not treat "unknown" as "fine".
 */
export async function isUserSuspended(
  supabase: Pick<SupabaseClient, "from">,
  userId: string
): Promise<boolean> {
  const { data, error } = await supabase
    .from("profiles")
    .select("suspended_at")
    .eq("id", userId)
    .maybeSingle();
  if (error) {
    throw new Error(`Could not read suspension status: ${error.message}`);
  }
  return isProfileSuspended(data);
}

/**
 * Migration 066's database functions refuse a suspended caller with the message
 * `account_suspended`. One shared mapping: show the account-suspended message in
 * its place, and leave every other database message untouched.
 */
export function mapSuspensionRefusal(message: string): string {
  return message.includes("account_suspended") ? ACCOUNT_SUSPENDED_MESSAGE : message;
}
