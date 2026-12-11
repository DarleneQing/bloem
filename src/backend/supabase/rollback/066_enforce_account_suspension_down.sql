-- Rollback for 066 (account suspension in the database).
-- Removes the suspension rules and functions and puts back the previous function
-- bodies: rpc_reserve_cart_item (production dump), the three rental functions
-- (061, with 062's SECURITY DEFINER), link_qr_code_to_item (065), and the
-- public_profiles view (058). profiles.suspended_at itself is not touched.
-- Run as postgres. Safe to re-run.

BEGIN;

DROP POLICY IF EXISTS suspended_locked ON public.carts;
DROP POLICY IF EXISTS suspended_locked ON public.cart_items;
DROP POLICY IF EXISTS suspended_locked ON public.favorites;
DROP POLICY IF EXISTS suspended_locked ON public.hanger_rentals;
DROP POLICY IF EXISTS suspended_locked ON public.items;
DROP POLICY IF EXISTS suspended_locked ON public.market_enrollments;
DROP POLICY IF EXISTS suspended_locked ON public.notifications;
DROP POLICY IF EXISTS suspended_locked ON public.payouts;
DROP POLICY IF EXISTS suspended_locked ON public.transactions;
DROP POLICY IF EXISTS suspended_locked ON public.qr_codes;
DROP POLICY IF EXISTS suspended_locked ON public.profiles;
DROP POLICY IF EXISTS suspended_seller_hidden ON public.items;
DROP POLICY IF EXISTS suspended_seller_hidden ON public.qr_codes;
DROP POLICY IF EXISTS suspended_locked_insert ON storage.objects;
DROP POLICY IF EXISTS suspended_locked_update ON storage.objects;
DROP POLICY IF EXISTS suspended_locked_delete ON storage.objects;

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

CREATE OR REPLACE FUNCTION public.rpc_reserve_cart_item(p_item_id uuid)
 RETURNS TABLE(cart_item_id uuid, cart_id uuid, item_id uuid, expires_at timestamp with time zone)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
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

  SELECT status, owner_id
    INTO v_item_status, v_item_owner
  FROM items
  WHERE id = p_item_id
  FOR UPDATE;

  IF NOT FOUND THEN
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
  -- Only cancel if owned and still PENDING
  UPDATE hanger_rentals AS hr
  SET status = 'CANCELLED', updated_at = NOW()
  WHERE hr.id = p_rental AND hr.seller_id = v_uid AND hr.status = 'PENDING';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Rental not found or not cancellable' USING ERRCODE = '40401';
  END IF;
END;
$$;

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

DROP FUNCTION IF EXISTS public.admin_suspend_account(uuid);
DROP FUNCTION IF EXISTS public.suspended_owner_hides_item(uuid);
DROP FUNCTION IF EXISTS public.suspended_user_ids();
DROP INDEX IF EXISTS public.idx_profiles_suspended;
DROP FUNCTION IF EXISTS public.current_user_is_suspended();
DROP FUNCTION IF EXISTS public.is_user_suspended(uuid);

COMMIT;
