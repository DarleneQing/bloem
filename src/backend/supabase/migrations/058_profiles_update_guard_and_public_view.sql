-- 058: lock down `profiles` (R1 security, FISH7YU-35)
--   A. BEFORE UPDATE guard: a normal user cannot change privileged columns.
--   B. `public_profiles` view for reading OTHER people's profiles; the public
--      read rule on `profiles` is dropped so email/phone/address/IBAN/token
--      are no longer readable by anon or other signed-in users.
--   C. "Users can view public items" now reads the owner's wardrobe_status
--      from the view (the old rule looked up `profiles` and would fail once
--      the public read rule is gone).
--
-- Written against the PRODUCTION state dumped on 2026-12-07 (not against
-- migration 044, which is NOT applied in production). `is_active_seller`
-- is deliberately untouched.
-- Apply TOGETHER with the app deploy (see PR). Rollback:
--   rollback/058_profiles_update_guard_and_public_view_down.sql
-- Check:    checks/058_profiles_guard_checks.sql

-- ============================================================================
-- A. Update guard
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_profiles_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  -- Service key / SQL editor / internal triggers have no auth.uid(): allowed.
  -- Admins (is_admin() looks at the caller's own row): allowed.
  IF auth.uid() IS NULL OR is_admin() THEN
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.email IS DISTINCT FROM OLD.email
     OR NEW.role IS DISTINCT FROM OLD.role
     OR NEW.suspended_at IS DISTINCT FROM OLD.suspended_at
     OR NEW.iban_verified_at IS DISTINCT FROM OLD.iban_verified_at
     OR NEW.stripe_charges_enabled IS DISTINCT FROM OLD.stripe_charges_enabled
     OR NEW.stripe_payouts_enabled IS DISTINCT FROM OLD.stripe_payouts_enabled
     OR NEW.stripe_details_submitted IS DISTINCT FROM OLD.stripe_details_submitted
     OR NEW.stripe_requirements_due IS DISTINCT FROM OLD.stripe_requirements_due
     OR NEW.marketing_unsubscribe_token IS DISTINCT FROM OLD.marketing_unsubscribe_token
     -- stripe_account_id may be set once (NULL -> value), never replaced/cleared
     OR (OLD.stripe_account_id IS NOT NULL
         AND NEW.stripe_account_id IS DISTINCT FROM OLD.stripe_account_id)
  THEN
    RAISE EXCEPTION 'profiles: you may not change this field'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_profiles_update ON public.profiles;
CREATE TRIGGER guard_profiles_update
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profiles_update();

-- ============================================================================
-- B. public_profiles view + remove public read rule on profiles
-- ============================================================================
-- security_invoker = false (explicit): the view runs with its OWNER's rights
-- (postgres, which bypasses RLS), so it does not apply the caller's `profiles`
-- policies; the WHERE clause is the only filter. It exposes 7 harmless columns.
-- A signed-in user also always sees their own row (id = auth.uid()), so
-- embeds of their own profile (own items, own purchases) never come back null.
CREATE OR REPLACE VIEW public.public_profiles
WITH (security_invoker = false) AS
SELECT
  id,
  first_name,
  last_name,
  avatar_url,
  stripe_payouts_enabled,
  created_at,
  wardrobe_status
FROM public.profiles
WHERE stripe_payouts_enabled
   OR wardrobe_status = 'PUBLIC'
   OR id = auth.uid();

REVOKE ALL ON public.public_profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.public_profiles TO anon, authenticated;

DROP POLICY IF EXISTS "Public can view seller basic info" ON public.profiles;

-- ============================================================================
-- C. Items rule: owner lookup reads the view
-- ============================================================================
DROP POLICY IF EXISTS "Users can view public items" ON public.items;
CREATE POLICY "Users can view public items"
  ON public.items FOR SELECT
  USING (
    status = 'RACK'
    OR (status = 'WARDROBE' AND EXISTS (
      SELECT 1 FROM public.public_profiles pp
      WHERE pp.id = items.owner_id
        AND pp.wardrobe_status = 'PUBLIC'
    ))
    OR auth.uid() = owner_id
  );
