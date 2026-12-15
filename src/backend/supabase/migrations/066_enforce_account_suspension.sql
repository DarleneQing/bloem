-- 066: Enforce account suspension in the database (FISH7YU-52).
--
-- Until now `profiles.suspended_at` was read in one place only (the page layout).
-- From 066 the database itself refuses a suspended user. Written against the
-- production dump of 2026-12-07 (FISH7YU-35) plus 058 to 065.
--
--   A. Helpers (SECURITY DEFINER, boolean only, fixed search_path):
--        current_user_is_suspended()          the caller
--        is_user_suspended(uuid)              a given user
--        suspended_user_ids()                 the set of suspended users (read once per query)
--        suspended_owner_hides_item(item)     "hide this item from the caller?" (single lookups)
--      Admins are never suspended (as in ProtectedRoute and the suspend route).
--   B. "Fully locked" (owner answer 2B): one extra RESTRICTIVE rule on every table that
--      holds user data, for reads and writes. Added on top of the existing rules,
--      none is rewritten. A restrictive rule can only remove access.
--        carts, cart_items, favorites, hanger_rentals, items, market_enrollments,
--        notifications, payouts, transactions, qr_codes: no read, no write.
--        profiles: the user's own row stays readable (ProtectedRoute needs it for the
--        "Account suspended" screen); writes are refused.
--        storage.objects: no upload / replace / delete in the item-photo and
--        seller-application buckets.
--   C. A suspended seller's items are hidden from everyone but admins (items rule,
--      the QR scan lookup on qr_codes, and the public_profiles view behind the
--      public wardrobe). Exception (3c): an item in the caller's OWN cart stays
--      readable so the buyer can finish the purchase.
--   D. Functions with full rights get the same check (caller from auth.uid()):
--      rpc_reserve_cart_item (also refuses a suspended owner's item),
--      rpc_create_hanger_rental, rpc_update_hanger_rental_quantity,
--      rpc_cancel_hanger_rental, link_qr_code_to_item.
--      link_qr_code_to_item also now requires an APPROVED registration (M1);
--      065 only required that one exists.
--   E. admin_suspend_account(uuid): the suspension in ONE transaction: set
--      suspended_at; empty the cart (items go back to RACK through the existing
--      cart-removal trigger); APPROVED registrations for markets that have not
--      ended go back to PENDING (approved_at cleared, answers kept; this frees the
--      place); PENDING (unpaid) rentals for markets that have not ended are
--      CANCELLED (the 034 trigger lowers markets.current_vendors). PAID rentals
--      are left. Returns what it touched as jsonb (the admin screen shows it).
--      Unsuspending is a plain `suspended_at = NULL` by an admin and restores
--      nothing: listings were only hidden; registrations wait for approval.
--
-- NOT blocked: the server key (service_role bypasses RLS: Stripe webhook, cron
-- clean-ups), admins, sign-in, sign-out, the token-based email unsubscribe.
-- "Ended" = markets.end_date < now(), the same test as app/api/markets/[id]/register.
--
-- Who can call what:
--   * current_user_is_suspended(), suspended_user_ids(), suspended_owner_hides_item():
--     anon, authenticated, service_role. The rules call them as the user (visitors
--     included). They answer "am I suspended" and "which ids are suspended"; the
--     list is bare random uuids, nothing public points at them once their items are
--     hidden. is_user_suspended(uuid) is NOT callable by users or visitors (only by
--     the other definer functions, which run as their owner, and the server key).
--   * admin_suspend_account: authenticated and service_role only, and it checks
--     inside that the caller is an admin (or the server key).
--
-- Not changed on purpose: reconcile_orphaned_reserved_items() (SECURITY DEFINER,
-- callable by signed-in users; it only returns orphaned RESERVED items to RACK,
-- touches no user's data) and the invoker-rights functions (RLS applies to them).
--
-- Safe to re-apply. Rollback: rollback/066_enforce_account_suspension_down.sql
-- (also puts back 065's link function). Check: checks/066_enforce_account_suspension_checks.sql

BEGIN;

-- ============================================================================
-- A. Helpers
-- ============================================================================
CREATE OR REPLACE FUNCTION public.is_user_suspended(p_user uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(
    (SELECT p.suspended_at IS NOT NULL AND p.role <> 'ADMIN'
       FROM public.profiles p WHERE p.id = p_user),
    false);
$$;

CREATE OR REPLACE FUNCTION public.current_user_is_suspended()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.is_user_suspended(auth.uid());
$$;

-- The ids of all suspended users (admins never appear). One small set, read ONCE per
-- query by the items rule below: calling a function per item row was measured at
-- ~0.27 ms per row (a 20,000-row count went from 7 ms to 5 s). Partial index keeps
-- the lookup tiny.
CREATE INDEX IF NOT EXISTS idx_profiles_suspended ON public.profiles (id)
  WHERE suspended_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.suspended_user_ids()
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id FROM public.profiles p WHERE p.suspended_at IS NOT NULL AND p.role <> 'ADMIN';
$$;

-- Per-item version for single lookups (the QR scan rule): true when the item belongs
-- to a suspended seller AND the caller may not see it (not an admin, and the item is
-- not in the caller's own cart, 3c).
CREATE OR REPLACE FUNCTION public.suspended_owner_hides_item(p_item uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.is_user_suspended((SELECT i.owner_id FROM public.items i WHERE i.id = p_item))
     AND NOT public.is_admin()
     AND NOT EXISTS (
       SELECT 1
         FROM public.cart_items ci
         JOIN public.carts c ON c.id = ci.cart_id
        WHERE ci.item_id = p_item AND c.user_id = auth.uid());
$$;

-- The rules below call these as the user, so they need EXECUTE. is_user_suspended()
-- is only called from other SECURITY DEFINER functions (they run as their owner), so
-- it is NOT executable by signed-in users or visitors.
REVOKE EXECUTE ON FUNCTION public.is_user_suspended(uuid),
                           public.current_user_is_suspended(),
                           public.suspended_user_ids(),
                           public.suspended_owner_hides_item(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_user_suspended(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.current_user_is_suspended(),
                          public.suspended_user_ids(),
                          public.suspended_owner_hides_item(uuid)
  TO anon, authenticated, service_role;

-- ============================================================================
-- B. The lock: one restrictive rule per user-data table
-- ============================================================================
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['carts', 'cart_items', 'favorites', 'hanger_rentals', 'items',
                           'market_enrollments', 'notifications', 'payouts', 'transactions',
                           'qr_codes']
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS suspended_locked ON public.%I', t);
    EXECUTE format(
      'CREATE POLICY suspended_locked ON public.%I AS RESTRICTIVE FOR ALL TO authenticated '
      'USING (NOT (SELECT public.current_user_is_suspended())) '
      'WITH CHECK (NOT (SELECT public.current_user_is_suspended()))', t);
  END LOOP;
END $$;

-- profiles: own row stays readable, writes are refused.
DROP POLICY IF EXISTS suspended_locked ON public.profiles;
CREATE POLICY suspended_locked ON public.profiles AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (NOT (SELECT public.current_user_is_suspended()))
  WITH CHECK (NOT (SELECT public.current_user_is_suspended()));

-- storage: no writes to the item-photo and seller-application buckets.
DROP POLICY IF EXISTS suspended_locked_insert ON storage.objects;
CREATE POLICY suspended_locked_insert ON storage.objects AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (bucket_id NOT IN ('items-images-full', 'items-images-thumbnails', 'seller-application-photos')
              OR NOT (SELECT public.current_user_is_suspended()));
DROP POLICY IF EXISTS suspended_locked_update ON storage.objects;
CREATE POLICY suspended_locked_update ON storage.objects AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (bucket_id NOT IN ('items-images-full', 'items-images-thumbnails', 'seller-application-photos')
         OR NOT (SELECT public.current_user_is_suspended()))
  WITH CHECK (bucket_id NOT IN ('items-images-full', 'items-images-thumbnails', 'seller-application-photos')
              OR NOT (SELECT public.current_user_is_suspended()));
DROP POLICY IF EXISTS suspended_locked_delete ON storage.objects;
CREATE POLICY suspended_locked_delete ON storage.objects AS RESTRICTIVE FOR DELETE TO authenticated
  USING (bucket_id NOT IN ('items-images-full', 'items-images-thumbnails', 'seller-application-photos')
         OR NOT (SELECT public.current_user_is_suspended()));

-- ============================================================================
-- C. A suspended seller's items are hidden (3b), with the 3c exception
-- ============================================================================
DROP POLICY IF EXISTS suspended_seller_hidden ON public.items;
CREATE POLICY suspended_seller_hidden ON public.items AS RESTRICTIVE FOR SELECT TO public
  USING (owner_id NOT IN (SELECT public.suspended_user_ids())
         OR (SELECT public.is_admin())
         OR id IN (SELECT ci.item_id FROM public.cart_items ci
                     JOIN public.carts c ON c.id = ci.cart_id
                    WHERE c.user_id = (SELECT auth.uid())));

-- QR scan: a tag on a hidden item is not looked up either.
DROP POLICY IF EXISTS suspended_seller_hidden ON public.qr_codes;
CREATE POLICY suspended_seller_hidden ON public.qr_codes AS RESTRICTIVE FOR SELECT TO public
  USING ((SELECT public.is_admin())
         OR item_id IS NULL
         OR NOT public.suspended_owner_hides_item(item_id));

-- Public wardrobe: a suspended user is not listed (058 definition + one condition).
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
WHERE (stripe_payouts_enabled
       OR wardrobe_status = 'PUBLIC'
       OR id = auth.uid())
  AND suspended_at IS NULL;

-- ============================================================================
-- D. Functions with full rights
-- ============================================================================
CREATE OR REPLACE FUNCTION public.rpc_reserve_cart_item(p_item_id uuid)
RETURNS TABLE(cart_item_id uuid, cart_id uuid, item_id uuid, expires_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_item_status item_status;
  v_item_owner UUID;
  v_cart_id UUID;
  v_cart_item_id UUID;
  v_now TIMESTAMP WITH TIME ZONE := NOW();
  v_expires_at TIMESTAMP WITH TIME ZONE := v_now + INTERVAL '15 minutes';
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '28000';
  END IF;
  IF public.is_user_suspended(v_user_id) THEN
    RAISE EXCEPTION 'account_suspended' USING ERRCODE = '42501';
  END IF;

  SELECT status, owner_id
    INTO v_item_status, v_item_owner
  FROM items
  WHERE id = p_item_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'item_not_found' USING ERRCODE = 'P0002';
  END IF;

  -- A suspended seller's items cannot be bought: same answer as for a missing item.
  IF public.is_user_suspended(v_item_owner) THEN
    RAISE EXCEPTION 'item_not_found' USING ERRCODE = 'P0002';
  END IF;

  IF v_item_owner = v_user_id THEN
    RAISE EXCEPTION 'cannot_reserve_own_item' USING ERRCODE = '22023';
  END IF;

  -- Release stale RESERVED rows with no active cart reservation.
  IF v_item_status = 'RESERVED'
     AND NOT EXISTS (
       SELECT 1 FROM cart_items ci WHERE ci.item_id = p_item_id
     ) THEN
    UPDATE items
    SET status = 'RACK',
        updated_at = v_now
    WHERE id = p_item_id;
    v_item_status := 'RACK';
  END IF;

  IF v_item_status <> 'RACK' THEN
    RAISE EXCEPTION 'item_not_available:%', v_item_status USING ERRCODE = '22023';
  END IF;

  INSERT INTO carts (user_id, updated_at)
  VALUES (v_user_id, v_now)
  ON CONFLICT (user_id) DO UPDATE SET updated_at = v_now
  RETURNING id INTO v_cart_id;

  INSERT INTO cart_items (cart_id, item_id, reserved_at, expires_at, reservation_count)
  VALUES (v_cart_id, p_item_id, v_now, v_expires_at, 1)
  RETURNING id INTO v_cart_item_id;

  UPDATE items
  SET status = 'RESERVED', updated_at = v_now
  WHERE id = p_item_id;

  RETURN QUERY SELECT v_cart_item_id, v_cart_id, p_item_id, v_expires_at;
END;
$$;

-- 061 bodies (+ 062: update and cancel run SECURITY DEFINER) with the suspension check.
CREATE OR REPLACE FUNCTION rpc_create_hanger_rental(p_market uuid, p_count int)
RETURNS TABLE(id uuid, market_id uuid, seller_id uuid, hanger_count int, total_price numeric, status text, payment_confirmed_at timestamptz, created_at timestamptz, updated_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_hanger_price numeric;
  v_unlimited boolean;
  v_max_per_seller int;
  v_max_hangers int;
  v_current_total int;
  v_seller_total int;
  v_market_status text;
  v_now timestamptz := NOW();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
  END IF;
  IF public.is_user_suspended(v_uid) THEN
    RAISE EXCEPTION 'account_suspended' USING ERRCODE = '42501';
  END IF;
  IF NOT public.current_user_is_active_seller() THEN
    RAISE EXCEPTION 'Active seller required' USING ERRCODE = '42501';
  END IF;

  IF p_count IS NULL OR p_count <= 0 THEN
    RAISE EXCEPTION 'Invalid hanger count' USING ERRCODE = '22023';
  END IF;

  SELECT m.status
  INTO v_market_status
  FROM public.markets m
  WHERE m.id = p_market;

  IF v_market_status IS NULL THEN
    RAISE EXCEPTION 'Market not found' USING ERRCODE = '40401';
  END IF;

  IF v_market_status != 'ACTIVE' THEN
    RAISE EXCEPTION 'Market is not active' USING ERRCODE = '40401';
  END IF;

  PERFORM 1 FROM public.markets m WHERE m.id = p_market AND m.status = 'ACTIVE' FOR UPDATE;

  IF NOT EXISTS (
    SELECT 1 FROM public.market_enrollments me
    WHERE me.market_id = p_market
      AND me.seller_id = v_uid
      AND me.status = 'APPROVED'
  ) THEN
    RAISE EXCEPTION 'Seller enrollment not approved for this market' USING ERRCODE = '42501';
  END IF;

  SELECT m.hanger_price, m.unlimited_hangers_per_seller, m.max_hangers_per_seller, m.max_hangers
  INTO v_hanger_price, v_unlimited, v_max_per_seller, v_max_hangers
  FROM public.markets AS m WHERE m.id = p_market;

  IF NOT v_unlimited THEN
    SELECT COALESCE(SUM(hr.hanger_count), 0)
    INTO v_seller_total
    FROM public.hanger_rentals hr
    WHERE hr.market_id = p_market AND hr.seller_id = v_uid AND hr.status IN ('PENDING','CONFIRMED');

    IF v_seller_total + p_count > v_max_per_seller THEN
      RAISE EXCEPTION 'Per-seller hanger limit exceeded' USING ERRCODE = '23514';
    END IF;
  END IF;

  SELECT COALESCE(SUM(hr.hanger_count), 0)
  INTO v_current_total
  FROM public.hanger_rentals hr
  WHERE hr.market_id = p_market AND hr.status IN ('PENDING','CONFIRMED');

  IF v_current_total + p_count > v_max_hangers THEN
    RAISE EXCEPTION 'Market hanger capacity reached' USING ERRCODE = '23514';
  END IF;

  RETURN QUERY
  INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status, created_at, updated_at)
  VALUES (p_market, v_uid, p_count, v_hanger_price * p_count, 'PENDING', v_now, v_now)
  RETURNING hanger_rentals.id, hanger_rentals.market_id, hanger_rentals.seller_id, hanger_rentals.hanger_count,
            hanger_rentals.total_price, hanger_rentals.status, hanger_rentals.payment_confirmed_at,
            hanger_rentals.created_at, hanger_rentals.updated_at;
END;
$$;

CREATE OR REPLACE FUNCTION rpc_update_hanger_rental_quantity(p_rental uuid, p_new_count int)
RETURNS TABLE(id uuid, market_id uuid, seller_id uuid, hanger_count int, total_price numeric, status text, payment_confirmed_at timestamptz, created_at timestamptz, updated_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_market uuid;
  v_old_count int;
  v_hanger_price numeric;
  v_unlimited boolean;
  v_max_per_seller int;
  v_max_hangers int;
  v_market_current_total int;
  v_seller_total_excluding int;
  v_now timestamptz := NOW();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
  END IF;
  IF public.is_user_suspended(v_uid) THEN
    RAISE EXCEPTION 'account_suspended' USING ERRCODE = '42501';
  END IF;
  IF p_new_count IS NULL OR p_new_count <= 0 THEN
    RAISE EXCEPTION 'Invalid hanger count' USING ERRCODE = '22023';
  END IF;

  -- Fetch and lock rental row (must be owned by seller and PENDING)
  SELECT hr.market_id, hr.hanger_count
  INTO v_market, v_old_count
  FROM hanger_rentals AS hr
  WHERE hr.id = p_rental AND hr.seller_id = v_uid AND hr.status = 'PENDING'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Rental not found or not editable' USING ERRCODE = '40401';
  END IF;

  -- Lock market
  PERFORM 1 FROM public.markets AS m WHERE m.id = v_market FOR UPDATE;

  -- Fetch policy and pricing
  SELECT m.hanger_price, m.unlimited_hangers_per_seller, m.max_hangers_per_seller, m.max_hangers
  INTO v_hanger_price, v_unlimited, v_max_per_seller, v_max_hangers
  FROM public.markets AS m WHERE m.id = v_market;

  -- Per-seller limit with excluding current rental
  IF NOT v_unlimited THEN
    SELECT COALESCE(SUM(hr2.hanger_count), 0)
    INTO v_seller_total_excluding
    FROM hanger_rentals AS hr2
    WHERE hr2.market_id = v_market AND hr2.seller_id = v_uid AND hr2.status IN ('PENDING','CONFIRMED') AND hr2.id <> p_rental;

    IF v_seller_total_excluding + p_new_count > v_max_per_seller THEN
      RAISE EXCEPTION 'Per-seller hanger limit exceeded' USING ERRCODE = '23514';
    END IF;
  END IF;

  -- Market capacity check with delta
  SELECT COALESCE(SUM(hr.hanger_count), 0)
  INTO v_market_current_total
  FROM public.hanger_rentals AS hr
  WHERE hr.market_id = v_market AND hr.status IN ('PENDING','CONFIRMED');

  IF (v_market_current_total - v_old_count + p_new_count) > v_max_hangers THEN
    RAISE EXCEPTION 'Market hanger capacity reached' USING ERRCODE = '23514';
  END IF;

  -- Update
  RETURN QUERY
  UPDATE hanger_rentals AS hr
  SET hanger_count = p_new_count,
      total_price = (p_new_count * v_hanger_price),
      updated_at = v_now
  WHERE hr.id = p_rental
  RETURNING hr.id, hr.market_id, hr.seller_id, hr.hanger_count, hr.total_price, hr.status, hr.payment_confirmed_at, hr.created_at, hr.updated_at;
END;
$$;

CREATE OR REPLACE FUNCTION rpc_cancel_hanger_rental(p_rental uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
  END IF;
  IF public.is_user_suspended(v_uid) THEN
    RAISE EXCEPTION 'account_suspended' USING ERRCODE = '42501';
  END IF;
  -- Only cancel if owned and still PENDING
  UPDATE hanger_rentals AS hr
  SET status = 'CANCELLED', updated_at = NOW()
  WHERE hr.id = p_rental AND hr.seller_id = v_uid AND hr.status = 'PENDING';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Rental not found or not cancellable' USING ERRCODE = '40401';
  END IF;
END;
$$;

-- 065 body, plus: suspension check, and the registration must be APPROVED (M1).
CREATE OR REPLACE FUNCTION public.link_qr_code_to_item(p_qr_code_id uuid, p_item_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_now timestamptz := now();
  v_qr public.qr_codes%ROWTYPE;
  v_item public.items%ROWTYPE;
  v_market uuid;
  v_hangers int;
  v_linked int;
  v_existing text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  IF public.is_user_suspended(v_uid) THEN
    RAISE EXCEPTION 'account_suspended' USING ERRCODE = '42501';
  END IF;
  IF NOT public.current_user_is_active_seller() THEN
    RAISE EXCEPTION 'Active seller status required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_qr FROM public.qr_codes WHERE id = p_qr_code_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'QR code not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT b.market_id INTO v_market FROM public.qr_batches b WHERE b.id = v_qr.batch_id;
  IF v_market IS NULL THEN
    RAISE EXCEPTION 'QR code batch is not associated with a market' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.market_enrollments me
                 WHERE me.market_id = v_market AND me.seller_id = v_uid) THEN
    RAISE EXCEPTION 'You are not registered for this market' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.market_enrollments me
                 WHERE me.market_id = v_market AND me.seller_id = v_uid AND me.status = 'APPROVED') THEN
    RAISE EXCEPTION 'Your registration for this market is not approved' USING ERRCODE = '42501';
  END IF;

  -- Lock the seller's paid rentals so two links at once cannot pass the limit.
  PERFORM 1 FROM public.hanger_rentals hr
   WHERE hr.market_id = v_market AND hr.seller_id = v_uid AND hr.status = 'CONFIRMED'
   FOR UPDATE;
  SELECT COALESCE(SUM(hr.hanger_count), 0) INTO v_hangers
    FROM public.hanger_rentals hr
   WHERE hr.market_id = v_market AND hr.seller_id = v_uid AND hr.status = 'CONFIRMED';
  IF v_hangers = 0 THEN
    RAISE EXCEPTION 'You need a paid hanger rental for this market before linking items'
      USING ERRCODE = '42501';
  END IF;

  SELECT count(*) INTO v_linked FROM public.items i
   WHERE i.market_id = v_market AND i.owner_id = v_uid AND i.status = 'RACK';
  IF v_linked >= v_hangers THEN
    RAISE EXCEPTION 'You have reached your hanger limit. You have rented % hanger(s) and have already linked % item(s).',
      v_hangers, v_linked USING ERRCODE = '22023';
  END IF;

  IF v_qr.status <> 'UNUSED' THEN
    RAISE EXCEPTION 'QR code is already %', lower(v_qr.status::text) USING ERRCODE = '22023';
  END IF;
  IF v_qr.invalidated_at IS NOT NULL THEN
    RAISE EXCEPTION 'QR code has been invalidated' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_item FROM public.items WHERE id = p_item_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Item not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_item.owner_id <> v_uid THEN
    RAISE EXCEPTION 'You do not own this item' USING ERRCODE = '42501';
  END IF;
  IF v_item.status <> 'WARDROBE' THEN
    RAISE EXCEPTION 'Item must be in WARDROBE status to link QR code' USING ERRCODE = '22023';
  END IF;

  SELECT q.code INTO v_existing FROM public.qr_codes q
   WHERE q.item_id = p_item_id AND q.status = 'LINKED' LIMIT 1;
  IF v_existing IS NOT NULL THEN
    RAISE EXCEPTION 'Item is already linked to QR code %', v_existing USING ERRCODE = '22023';
  END IF;

  UPDATE public.qr_codes
     SET status = 'LINKED', item_id = p_item_id, linked_at = v_now, updated_at = v_now
   WHERE id = p_qr_code_id
   RETURNING * INTO v_qr;

  UPDATE public.items
     SET status = 'RACK', market_id = v_market, listed_at = v_now, updated_at = v_now
   WHERE id = p_item_id
   RETURNING * INTO v_item;

  RETURN jsonb_build_object(
    'qrCode', to_jsonb(v_qr),
    'item', jsonb_build_object('id', v_item.id, 'title', v_item.title,
                               'status', v_item.status, 'market_id', v_item.market_id)
  );
END;
$$;

-- ============================================================================
-- E. The suspension step
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_suspend_account(p_user uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_role user_role;
  v_suspended timestamptz;
  v_now timestamptz := now();
  v_items int := 0;
  v_set_back jsonb;
  v_cancelled jsonb;
  v_paid jsonb;
BEGIN
  -- Admin (a signed-in admin) or the server key only.
  IF NOT (public.is_admin() OR auth.role() = 'service_role') THEN
    RAISE EXCEPTION 'Admin required' USING ERRCODE = '42501';
  END IF;
  IF v_caller IS NOT NULL AND v_caller = p_user THEN
    RAISE EXCEPTION 'You cannot suspend your own account' USING ERRCODE = '22023';
  END IF;

  SELECT p.role, p.suspended_at INTO v_role, v_suspended
    FROM public.profiles p WHERE p.id = p_user FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_role = 'ADMIN' THEN
    RAISE EXCEPTION 'Admin accounts cannot be suspended' USING ERRCODE = '22023';
  END IF;
  IF v_suspended IS NOT NULL THEN
    RAISE EXCEPTION 'Account is already suspended' USING ERRCODE = '22023';
  END IF;

  -- (1) suspend
  UPDATE public.profiles SET suspended_at = v_now, updated_at = v_now WHERE id = p_user;

  -- (2) empty the cart; the existing cart-removal trigger puts the items back on RACK
  WITH gone AS (
    DELETE FROM public.cart_items ci
     USING public.carts c
     WHERE ci.cart_id = c.id AND c.user_id = p_user
    RETURNING ci.item_id
  )
  SELECT count(*) INTO v_items FROM gone;

  -- (3) approved registrations for markets that have not ended: back to PENDING
  WITH moved AS (
    UPDATE public.market_enrollments me
       SET status = 'PENDING', approved_at = NULL
      FROM public.markets m
     WHERE me.market_id = m.id AND me.seller_id = p_user
       AND me.status = 'APPROVED' AND m.end_date >= v_now
    RETURNING me.id AS enrollment_id, m.id AS market_id, m.name AS market_name,
              m.start_date, m.end_date
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(moved) ORDER BY moved.start_date), '[]'::jsonb)
    INTO v_set_back FROM moved;

  -- (4) unpaid rentals for markets that have not ended: cancelled (as rpc_cancel_hanger_rental)
  WITH cancelled AS (
    UPDATE public.hanger_rentals hr
       SET status = 'CANCELLED', updated_at = v_now
      FROM public.markets m
     WHERE hr.market_id = m.id AND hr.seller_id = p_user
       AND hr.status = 'PENDING' AND m.end_date >= v_now
    RETURNING hr.id AS rental_id, m.id AS market_id, m.name AS market_name,
              m.start_date, m.end_date, hr.hanger_count, hr.total_price
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cancelled) ORDER BY cancelled.start_date), '[]'::jsonb)
    INTO v_cancelled FROM cancelled;

  -- (5) paid rentals are left in place; report them
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'rental_id', hr.id, 'market_id', m.id, 'market_name', m.name,
           'start_date', m.start_date, 'end_date', m.end_date,
           'hanger_count', hr.hanger_count, 'total_price', hr.total_price)
         ORDER BY m.start_date), '[]'::jsonb)
    INTO v_paid
    FROM public.hanger_rentals hr
    JOIN public.markets m ON m.id = hr.market_id
   WHERE hr.seller_id = p_user AND hr.status = 'CONFIRMED' AND m.end_date >= v_now;

  RETURN jsonb_build_object(
    'suspended_at', v_now,
    'items_returned_from_cart', v_items,
    'registrations_set_back', v_set_back,
    'unpaid_rentals_cancelled', v_cancelled,
    'paid_rentals_left', v_paid
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.admin_suspend_account(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_suspend_account(uuid) TO authenticated, service_role;

COMMIT;
