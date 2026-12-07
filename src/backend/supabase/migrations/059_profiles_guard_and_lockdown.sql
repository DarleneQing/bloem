-- 059: lock down `profiles` (R1 security, FISH7YU-35) -- STEP 2 of 2.
-- Requires 058 (the public_profiles view) to be applied and one embed tested.
-- Apply TOGETHER with the app deploy (the app reads the view).
--   A. BEFORE UPDATE guard: a normal user cannot change privileged columns.
--   B. Drop the public read rule on `profiles`: email/phone/address/IBAN/token
--      are no longer readable by anon or other signed-in users.
--   C. "Users can view public items" reads the owner's wardrobe_status from the
--      view (the old rule looked up `profiles` and would fail after B).
--
-- BEHAVIOUR NOTE (owner decision pending): after this, members with
-- wardrobe_status = 'PUBLIC' (the default) and their WARDROBE items are visible
-- to visitors who are not signed in. Today only verified-IBAN profiles are.
--
-- Written against the PRODUCTION dump of 2026-12-07, not migration 044.
-- `is_active_seller` is deliberately untouched.
-- Rollback: rollback/058_059_profiles_lockdown_down.sql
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
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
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
-- B. Remove the public read rule on profiles
-- ============================================================================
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
