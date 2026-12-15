-- Rollback for 062. Restores the production state of 2026-12-07 for these tables:
-- the old seller write rules, the open cart_items and anon grants, the update and
-- cancel rental functions on the caller's rights, and the market-images write rules
-- for every signed-in user. This re-opens the holes 062 closed: apply it only to
-- undo 062. Safe to re-apply.

BEGIN;

-- ---- hanger_rentals -------------------------------------------------------
ALTER FUNCTION public.rpc_update_hanger_rental_quantity(uuid, int) SECURITY INVOKER RESET search_path;
ALTER FUNCTION public.rpc_cancel_hanger_rental(uuid) SECURITY INVOKER RESET search_path;

DROP POLICY IF EXISTS "Active sellers can create rentals" ON public.hanger_rentals;
CREATE POLICY "Active sellers can create rentals" ON public.hanger_rentals
  FOR INSERT TO public
  WITH CHECK ((auth.uid() = seller_id) AND current_user_is_active_seller());

DROP POLICY IF EXISTS "owner_insert" ON public.hanger_rentals;
CREATE POLICY "owner_insert" ON public.hanger_rentals
  FOR INSERT TO public
  WITH CHECK (seller_id = auth.uid());

DROP POLICY IF EXISTS "Sellers can update own rentals" ON public.hanger_rentals;
CREATE POLICY "Sellers can update own rentals" ON public.hanger_rentals
  FOR UPDATE TO authenticated
  USING (auth.uid() = seller_id) WITH CHECK (auth.uid() = seller_id);

DROP POLICY IF EXISTS "owner_update_pending" ON public.hanger_rentals;
CREATE POLICY "owner_update_pending" ON public.hanger_rentals
  FOR UPDATE TO public
  USING ((seller_id = auth.uid()) AND (status = 'PENDING'))
  WITH CHECK ((seller_id = auth.uid()) AND (status = 'PENDING'));

DROP POLICY IF EXISTS "owner_delete_pending" ON public.hanger_rentals;
CREATE POLICY "owner_delete_pending" ON public.hanger_rentals
  FOR DELETE TO public
  USING ((seller_id = auth.uid()) AND (status = 'PENDING'));

-- ---- market_enrollments ---------------------------------------------------
DROP POLICY IF EXISTS "owner_insert_enrollments" ON public.market_enrollments;
CREATE POLICY "owner_insert_enrollments" ON public.market_enrollments
  FOR INSERT TO public
  WITH CHECK (seller_id = auth.uid());

DROP POLICY IF EXISTS "owner_update_enrollments" ON public.market_enrollments;
CREATE POLICY "owner_update_enrollments" ON public.market_enrollments
  FOR UPDATE TO public
  USING (seller_id = auth.uid()) WITH CHECK (seller_id = auth.uid());

-- ---- cart_items -----------------------------------------------------------
REVOKE UPDATE (expires_at, reservation_count, last_extended_at) ON public.cart_items FROM authenticated;
GRANT INSERT, UPDATE ON public.cart_items TO anon, authenticated;

DROP POLICY IF EXISTS "Users can add to own cart" ON public.cart_items;
CREATE POLICY "Users can add to own cart" ON public.cart_items
  FOR INSERT TO public
  WITH CHECK (EXISTS (SELECT 1 FROM carts WHERE carts.id = cart_items.cart_id AND carts.user_id = auth.uid()));

-- ---- notifications --------------------------------------------------------
DROP POLICY IF EXISTS "Users can update own notifications" ON public.notifications;
CREATE POLICY "Users can update own notifications" ON public.notifications
  FOR UPDATE TO public
  USING (auth.uid() = user_id);

-- ---- market-images bucket -------------------------------------------------
DROP POLICY IF EXISTS "Admins can upload market images" ON storage.objects;
DROP POLICY IF EXISTS "Admins can update market images" ON storage.objects;
DROP POLICY IF EXISTS "Admins can delete market images" ON storage.objects;

DROP POLICY IF EXISTS "Authenticated users can upload x5l6i1_0" ON storage.objects;
CREATE POLICY "Authenticated users can upload x5l6i1_0" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK ((bucket_id = 'market-images') AND (auth.role() = 'authenticated'));

DROP POLICY IF EXISTS "Users can update own images x5l6i1_0" ON storage.objects;
CREATE POLICY "Users can update own images x5l6i1_0" ON storage.objects
  FOR UPDATE TO authenticated
  USING ((bucket_id = 'market-images') AND (auth.role() = 'authenticated'));

DROP POLICY IF EXISTS "Users can delete own images x5l6i1_0" ON storage.objects;
CREATE POLICY "Users can delete own images x5l6i1_0" ON storage.objects
  FOR DELETE TO authenticated
  USING ((bucket_id = 'market-images') AND (auth.role() = 'authenticated'));

-- ---- anon grants ----------------------------------------------------------
GRANT INSERT, UPDATE, DELETE, TRUNCATE
  ON public.hanger_rentals, public.market_enrollments, public.cart_items, public.notifications
  TO anon;

COMMIT;
