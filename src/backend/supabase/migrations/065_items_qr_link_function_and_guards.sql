-- 065: Leftovers of 063 (R6 security, FISH7YU-48).
--
--   1. items: BEFORE INSERT guard. A normal signed-in user inserts only their own
--      row, status WARDROBE, no buyer, no sold date, no market, no listed date
--      (what uploadItem writes).
--   2. items: BEFORE DELETE guard. Only while the item is WARDROBE (take it off the
--      rack first, which also frees the tag). Closes "delete an item that sits in
--      a buyer's cart".
--   3a. link_qr_code_to_item(): ONE function that does the whole tag link (checks
--      owner, WARDROBE, tag unused, enrolment, paid CONFIRMED rental, hanger limit;
--      writes tag and item together, all or nothing). The guards below then refuse
--      the by-hand path: a seller moving a tag UNUSED>LINKED, or setting an item's
--      market_id to a market.
--      Also: no WARDROBE<>RACK move by hand while a LINKED tag points at the item.
--   3b. NOT changed: WARDROBE>RACK with no market and no tag ("ready to sell" at
--      upload, moveItemToRack) keeps working (owner decision 2026-12-09).
--   4. qr_codes guard looks at the item: a tag becomes SOLD only when its item is
--      SOLD; it is unlinked only when its item is not RESERVED or SOLD.
--   5. anon (visitors) loses INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER on every
--      table in public. SELECT is untouched. The app writes as a signed-in user or
--      with the server key (invite codes, newsletter unsubscribe, signup all do).
--
-- WHO IS RESTRICTED: as in 063, only roles authenticated/anon and not admins. The
-- guard functions stay SECURITY INVOKER (current_user is the caller). The link
-- function is SECURITY DEFINER: it runs as its owner, so the guards let it
-- through; it therefore checks EVERYTHING itself, takes the caller from auth.uid()
-- (never a parameter), sets search_path, and is executable by `authenticated` only.
--
-- ORDER: apply 065 and deploy the app PR close together. Between the two, linking
-- a tag from the old app is refused (the by-hand writes are blocked) with a
-- message; nothing is damaged. Deleting a non-WARDROBE item shows the database
-- message until the app is deployed.
-- Safe to re-apply. Rollback: rollback/065_items_qr_link_function_and_guards_down.sql
-- Check:    checks/065_items_qr_link_function_and_guards_checks.sql

BEGIN;

-- ============================================================================
-- 1 + 3a. items update guard (063 body, plus: no market_id set by hand)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_items_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_move text := OLD.status::text || '>' || NEW.status::text;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') OR is_admin() THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS DISTINCT FROM OLD.owner_id THEN
    RAISE EXCEPTION 'items: you may only change your own items' USING ERRCODE = '42501';
  END IF;

  IF OLD.status IN ('RESERVED', 'SOLD') AND to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN
    RAISE EXCEPTION 'items: this item is % and cannot be changed', OLD.status
      USING ERRCODE = '42501';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.owner_id IS DISTINCT FROM OLD.owner_id
     OR NEW.buyer_id IS DISTINCT FROM OLD.buyer_id
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
  THEN
    RAISE EXCEPTION 'items: you may not change this field' USING ERRCODE = '42501';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status
     AND v_move NOT IN ('WARDROBE>RACK', 'RACK>WARDROBE', 'RACK>SOLD')
  THEN
    RAISE EXCEPTION 'items: status change % is not allowed', v_move USING ERRCODE = '42501';
  END IF;

  IF NEW.sold_at IS DISTINCT FROM OLD.sold_at AND v_move <> 'RACK>SOLD' THEN
    RAISE EXCEPTION 'items: sold_at can only be set when marking an item sold'
      USING ERRCODE = '42501';
  END IF;

  -- A market rack is entered only through link_qr_code_to_item(): a seller may not
  -- set a market, nor move WARDROBE>RACK with one already set (an item that left
  -- the rack keeping its market would otherwise re-enter it without a tag), and
  -- leaving the rack must clear it. 3b (no market) is unaffected.
  IF NEW.market_id IS NOT NULL
     AND (NEW.market_id IS DISTINCT FROM OLD.market_id OR v_move = 'WARDROBE>RACK')
  THEN
    RAISE EXCEPTION 'items: an item goes onto a market rack only by linking a QR tag'
      USING ERRCODE = '42501';
  END IF;
  IF v_move = 'RACK>WARDROBE' AND NEW.market_id IS NOT NULL THEN
    RAISE EXCEPTION 'items: leaving the rack clears the market' USING ERRCODE = '42501';
  END IF;

  -- Moving between wardrobe and rack by hand is refused while a tag is still linked
  -- to the item (otherwise a tagged item could be re-listed with "ready to sell"
  -- and its tag reused for a second item on the same hanger). removeFromRack frees
  -- the tag first, so it passes; 3b acts on tag-free wardrobe items.
  IF v_move IN ('WARDROBE>RACK', 'RACK>WARDROBE')
     AND EXISTS (SELECT 1 FROM public.qr_codes q WHERE q.item_id = NEW.id AND q.status = 'LINKED')
  THEN
    RAISE EXCEPTION 'items: this item still has a linked QR tag; remove it from the rack through the app'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

-- ============================================================================
-- 1. items insert guard
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_items_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') OR is_admin() THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS DISTINCT FROM NEW.owner_id THEN
    RAISE EXCEPTION 'items: you may only add items to your own wardrobe' USING ERRCODE = '42501';
  END IF;

  IF NEW.status IS DISTINCT FROM 'WARDROBE'
     OR NEW.buyer_id IS NOT NULL
     OR NEW.sold_at IS NOT NULL
     OR NEW.market_id IS NOT NULL
     OR NEW.listed_at IS NOT NULL
  THEN
    RAISE EXCEPTION 'items: a new item starts in the wardrobe, with no buyer, market or sold date'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_items_insert ON public.items;
CREATE TRIGGER guard_items_insert
  BEFORE INSERT ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.guard_items_insert();

-- ============================================================================
-- 2. items delete guard
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_items_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') OR is_admin() THEN
    RETURN OLD;
  END IF;

  IF OLD.status <> 'WARDROBE' THEN
    RAISE EXCEPTION 'items: only an item in the wardrobe can be deleted (take it off the rack first)'
      USING ERRCODE = '42501';
  END IF;

  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS guard_items_delete ON public.items;
CREATE TRIGGER guard_items_delete
  BEFORE DELETE ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.guard_items_delete();

-- ============================================================================
-- 3a + 4. qr_codes guard (063 body, plus: no UNUSED>LINKED by hand; item-aware)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_qr_codes_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_item_status item_status;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') OR is_admin() THEN
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.code IS DISTINCT FROM OLD.code
     OR NEW.batch_id IS DISTINCT FROM OLD.batch_id
     OR NEW.prefix IS DISTINCT FROM OLD.prefix
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
     OR NEW.invalidated_at IS DISTINCT FROM OLD.invalidated_at
     OR NEW.invalidation_reason IS DISTINCT FROM OLD.invalidation_reason
  THEN
    RAISE EXCEPTION 'qr_codes: you may not change this field' USING ERRCODE = '42501';
  END IF;

  IF OLD.status = 'INVALID' OR NEW.status = 'INVALID' THEN
    RAISE EXCEPTION 'qr_codes: an invalid code cannot be used or set by a seller'
      USING ERRCODE = '42501';
  END IF;

  -- Two moves left for the seller: unlink and mark sold. Linking is done only by
  -- link_qr_code_to_item().
  IF NEW.status IS DISTINCT FROM OLD.status
     AND OLD.status::text || '>' || NEW.status::text NOT IN ('LINKED>UNUSED', 'LINKED>SOLD')
  THEN
    RAISE EXCEPTION 'qr_codes: status change %>% is not allowed (a code is linked only through the link function)',
      OLD.status, NEW.status USING ERRCODE = '42501';
  END IF;

  IF OLD.item_id IS NOT NULL AND NEW.item_id IS NOT NULL AND NEW.item_id <> OLD.item_id THEN
    RAISE EXCEPTION 'qr_codes: a code cannot be moved to another item' USING ERRCODE = '42501';
  END IF;

  IF NEW.item_id IS NOT NULL AND OLD.item_id IS NULL THEN
    RAISE EXCEPTION 'qr_codes: a code is linked only through the link function' USING ERRCODE = '42501';
  END IF;

  IF NEW.linked_at IS DISTINCT FROM OLD.linked_at AND NEW.item_id IS NOT DISTINCT FROM OLD.item_id THEN
    RAISE EXCEPTION 'qr_codes: linked_at can only change when the code is linked or unlinked'
      USING ERRCODE = '42501';
  END IF;

  -- The item decides: sold only when it is sold; unlinked only when it is not in
  -- a cart or sold. (The app writes the item first, then the tag.)
  IF NEW.status IS DISTINCT FROM OLD.status AND OLD.item_id IS NOT NULL THEN
    SELECT i.status INTO v_item_status FROM public.items i WHERE i.id = OLD.item_id;
    IF NEW.status = 'SOLD' AND v_item_status IS DISTINCT FROM 'SOLD' THEN
      RAISE EXCEPTION 'qr_codes: a code is marked sold only when its item is sold'
        USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'UNUSED' AND v_item_status IN ('RESERVED', 'SOLD') THEN
      RAISE EXCEPTION 'qr_codes: a code cannot be unlinked while its item is % ', v_item_status
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- ============================================================================
-- 3a. The link function
-- ============================================================================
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

REVOKE EXECUTE ON FUNCTION public.link_qr_code_to_item(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.link_qr_code_to_item(uuid, uuid) TO authenticated;

-- ============================================================================
-- 5. visitors never write to public tables
-- ============================================================================
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON ALL TABLES IN SCHEMA public FROM anon;

-- Tables created later by `postgres` (SQL editor, migrations) do not hand visitors
-- write rights again. The default for tables created by `supabase_admin` cannot be
-- changed by `postgres`; migrations here run as postgres.
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLES FROM anon;

COMMIT;
