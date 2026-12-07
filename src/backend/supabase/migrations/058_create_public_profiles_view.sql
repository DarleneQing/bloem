-- 058: `public_profiles` view (R1 security, FISH7YU-35) -- STEP 1 of 2.
-- ADDITIVE ONLY: creates the view and its grants. Nothing existing changes, so
-- the currently deployed app keeps working. Apply this first, test one embed
-- (see the PR description), then apply 059.
--
-- Requires Postgres 15+ (`security_invoker` view option). Check first:
--   select version();
--
-- Written against the PRODUCTION state dumped on 2026-12-07 (migration 044 is
-- NOT applied in production).
--
-- security_invoker = false (explicit): the view runs with its OWNER's rights
-- (postgres, which bypasses RLS), so it does not apply the caller's `profiles`
-- policies; the WHERE clause is the only filter. It exposes 7 harmless columns.
-- A signed-in user also always sees their own row (id = auth.uid()), so embeds
-- of their own profile never come back null.
--
-- NOTE: the Supabase Security Advisor flags this view as `security_definer_view`.
-- That warning is EXPECTED. Do NOT "fix" it by switching to security_invoker = true:
-- the view would then apply the caller's `profiles` rules and be empty for anon.
--
-- BEHAVIOUR NOTE (owner decision pending): once 059 is applied, members with
-- wardrobe_status = 'PUBLIC' (the default) and their WARDROBE items become
-- visible to visitors who are not signed in. Today only profiles with a
-- verified IBAN are.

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
