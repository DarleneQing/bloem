-- 062: Close the owner-write holes on hanger_rentals, market_enrollments,
-- cart_items, notifications and the market-images bucket. Access rules only;
-- the app is unchanged (it already writes rentals and cart rows through
-- database functions and enrolments only as PENDING).
--
--   hanger_rentals      Sellers could insert/update/delete their own rental rows
--                       directly (e.g. mark one CONFIRMED without paying). All five
--                       seller write rules go. Create, change quantity and cancel
--                       go through the three rpc_* functions, which now all run
--                       with full rights (SECURITY DEFINER) after checking
--                       auth.uid() and PENDING themselves (061). Admin and read
--                       rules are untouched.
--   market_enrollments  A seller can only create a PENDING row, and only edit
--                       (resubmit) their own PENDING or REJECTED row, back to
--                       PENDING. Approving stays with the admin. Owner delete stays.
--   cart_items          No direct inserts (rpc_reserve_cart_item is SECURITY
--                       DEFINER). Updates are limited by column grants to the three
--                       columns the "extend" route writes, so reserved_at, item_id
--                       and cart_id can no longer be changed and the live 1-hour
--                       trigger (trigger_enforce_cart_item_reservation_max_duration)
--                       holds.
--   notifications       The update rule gets an explicit WITH CHECK (a missing one
--                       already falls back to USING; this just says so).
--   market-images       Upload, replace and delete are admin-only.
--   anon                Loses INSERT/UPDATE/DELETE/TRUNCATE on the four tables.
--
-- Written against the production dump of 2026-12-07 (rule names are production's).
-- ORDER: any; the app needs no change. Safe to re-apply.
-- Rollback: rollback/062_owner_write_policies_down.sql
-- Check:    checks/062_owner_write_policies_checks.sql

BEGIN;

-- ---- hanger_rentals -------------------------------------------------------
DROP POLICY IF EXISTS "Active sellers can create rentals" ON public.hanger_rentals;
DROP POLICY IF EXISTS "owner_insert" ON public.hanger_rentals;
DROP POLICY IF EXISTS "Sellers can update own rentals" ON public.hanger_rentals;
DROP POLICY IF EXISTS "owner_update_pending" ON public.hanger_rentals;
DROP POLICY IF EXISTS "owner_delete_pending" ON public.hanger_rentals;

-- Same search_path as rpc_create_hanger_rental. Bodies and grants are unchanged.
ALTER FUNCTION public.rpc_update_hanger_rental_quantity(uuid, int)
  SECURITY DEFINER SET search_path = public, extensions;
ALTER FUNCTION public.rpc_cancel_hanger_rental(uuid)
  SECURITY DEFINER SET search_path = public, extensions;

-- ---- market_enrollments ---------------------------------------------------
DROP POLICY IF EXISTS "owner_insert_enrollments" ON public.market_enrollments;
CREATE POLICY "owner_insert_enrollments" ON public.market_enrollments
  FOR INSERT TO authenticated
  WITH CHECK (seller_id = auth.uid() AND status = 'PENDING');

DROP POLICY IF EXISTS "owner_update_enrollments" ON public.market_enrollments;
CREATE POLICY "owner_update_enrollments" ON public.market_enrollments
  FOR UPDATE TO authenticated
  USING (seller_id = auth.uid() AND status IN ('PENDING', 'REJECTED'))
  WITH CHECK (seller_id = auth.uid() AND status = 'PENDING');

-- ---- cart_items -----------------------------------------------------------
DROP POLICY IF EXISTS "Users can add to own cart" ON public.cart_items;

REVOKE INSERT, UPDATE ON public.cart_items FROM anon, authenticated;
GRANT UPDATE (expires_at, reservation_count, last_extended_at) ON public.cart_items TO authenticated;

-- ---- notifications --------------------------------------------------------
DROP POLICY IF EXISTS "Users can update own notifications" ON public.notifications;
CREATE POLICY "Users can update own notifications" ON public.notifications
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- ---- market-images bucket: admin-only writes ------------------------------
DROP POLICY IF EXISTS "Authenticated users can upload x5l6i1_0" ON storage.objects;
DROP POLICY IF EXISTS "Users can update own images x5l6i1_0" ON storage.objects;
DROP POLICY IF EXISTS "Users can delete own images x5l6i1_0" ON storage.objects;
DROP POLICY IF EXISTS "Admins can upload market images" ON storage.objects;
DROP POLICY IF EXISTS "Admins can update market images" ON storage.objects;
DROP POLICY IF EXISTS "Admins can delete market images" ON storage.objects;

CREATE POLICY "Admins can upload market images" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'market-images' AND public.is_admin());
CREATE POLICY "Admins can update market images" ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id = 'market-images' AND public.is_admin())
  WITH CHECK (bucket_id = 'market-images' AND public.is_admin());
CREATE POLICY "Admins can delete market images" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'market-images' AND public.is_admin());

-- ---- visitors who are not signed in never write to these tables ------------
REVOKE INSERT, UPDATE, DELETE, TRUNCATE
  ON public.hanger_rentals, public.market_enrollments, public.cart_items, public.notifications
  FROM anon;

COMMIT;
