-- Migration 067: items in a buyer's cart count against the hanger limit (R7)
--
-- link_qr_code_to_item() counted only the seller's items with status RACK at the
-- market. An item in a cart is RESERVED: it keeps its market and its tag but was
-- not counted, so a seller with 1 hanger could link A, wait for a buyer to put A
-- in the cart, link B, and have both on sale once the cart expired.
--
-- Change: the count is now status IN ('RACK', 'RESERVED'). SOLD still frees the
-- hanger; items with no market ("ready to sell" without a tag) are still not counted.
-- Nothing else changes: this is the 066 body of the function, one line different.
-- Grants are kept by CREATE OR REPLACE. Safe to run twice.

-- 066 body; only the hanger count changed (067).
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
   WHERE i.market_id = v_market AND i.owner_id = v_uid AND i.status IN ('RACK', 'RESERVED');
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
