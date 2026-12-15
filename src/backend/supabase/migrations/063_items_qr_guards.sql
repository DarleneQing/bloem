-- 063: Guards for `items` and `qr_codes`, and a guard for `market_enrollments`
-- (R4-B security, FISH7YU-47). Written against the production dump of 2026-12-07.
--
--   A. items: BEFORE UPDATE guard. A normal signed-in user may only make the three
--      status moves the app makes (WARDROBE>RACK, RACK>WARDROBE, RACK>SOLD).
--      Nothing changes while the item is RESERVED (in a buyer's cart) or SOLD.
--      id, owner_id, buyer_id, created_at never change; sold_at is set only with
--      RACK>SOLD. Title, price etc. stay editable in WARDROBE and RACK.
--   B. qr_codes: the old rule (no "signed in" check, no check on the result) is
--      replaced; a guard keeps code, batch, prefix and invalidation fields fixed,
--      refuses any change to or from INVALID, and allows only UNUSED>LINKED,
--      LINKED>UNUSED and LINKED>SOLD (never item > another item).
--   C. market_enrollments: a seller can no longer move their own enrolment to
--      another market or set approved_at (insert or update).
--   D. anon loses INSERT/UPDATE/DELETE/TRUNCATE on items and qr_codes.
--
-- WHO IS RESTRICTED: only the database roles `authenticated` and `anon` (what the
-- app's user session runs as) and, among them, not admins. The database's own
-- SECURITY DEFINER functions (rpc_reserve_cart_item,
-- return_item_to_rack_on_cart_removal, cleanup, ...) run as their owner, so
-- current_user is not authenticated/anon and they pass. That is deliberate: they
-- change the SELLER's item while auth.uid() is the BUYER. The guard functions are
-- therefore SECURITY INVOKER; do not make them SECURITY DEFINER. The server key
-- (service_role), the SQL editor and pg_cron are not restricted either.
--
-- ORDER: apply 063 and merge the app PR close together (the app now requires a
-- CONFIRMED rental to link a QR tag).
-- Rollback: rollback/063_items_qr_guards_down.sql
-- Check:    checks/063_items_qr_guards_checks.sql

BEGIN;

-- ============================================================================
-- A. items guard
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

  -- A no-op update of a locked row is harmless; any real change is refused.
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

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_items_update ON public.items;
CREATE TRIGGER guard_items_update
  BEFORE UPDATE ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.guard_items_update();

-- ============================================================================
-- B. qr_codes rule and guard
-- ============================================================================
DROP POLICY IF EXISTS "Sellers can link qr codes to own items" ON public.qr_codes;
CREATE POLICY "Sellers can link qr codes to own items" ON public.qr_codes
  FOR UPDATE TO authenticated
  USING (
    status = 'UNUSED'
    OR EXISTS (SELECT 1 FROM public.items i
               WHERE i.id = qr_codes.item_id AND i.owner_id = auth.uid())
  )
  WITH CHECK (
    (status = 'UNUSED' AND item_id IS NULL)
    OR (status IN ('LINKED', 'SOLD')
        AND EXISTS (SELECT 1 FROM public.items i
                    WHERE i.id = qr_codes.item_id AND i.owner_id = auth.uid()))
  );

CREATE OR REPLACE FUNCTION public.guard_qr_codes_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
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

  -- Only an admin voids a code or touches a void one.
  IF OLD.status = 'INVALID' OR NEW.status = 'INVALID' THEN
    RAISE EXCEPTION 'qr_codes: an invalid code cannot be used or set by a seller'
      USING ERRCODE = '42501';
  END IF;

  -- The three moves the app makes: link, unlink, mark sold.
  IF NEW.status IS DISTINCT FROM OLD.status
     AND OLD.status::text || '>' || NEW.status::text
         NOT IN ('UNUSED>LINKED', 'LINKED>UNUSED', 'LINKED>SOLD')
  THEN
    RAISE EXCEPTION 'qr_codes: status change %>% is not allowed', OLD.status, NEW.status
      USING ERRCODE = '42501';
  END IF;

  -- item_id goes empty > item or item > empty, never item > another item.
  IF OLD.item_id IS NOT NULL AND NEW.item_id IS NOT NULL AND NEW.item_id <> OLD.item_id THEN
    RAISE EXCEPTION 'qr_codes: a code cannot be moved to another item' USING ERRCODE = '42501';
  END IF;

  IF NEW.linked_at IS DISTINCT FROM OLD.linked_at AND NEW.item_id IS NOT DISTINCT FROM OLD.item_id THEN
    RAISE EXCEPTION 'qr_codes: linked_at can only change when the code is linked or unlinked'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_qr_codes_update ON public.qr_codes;
CREATE TRIGGER guard_qr_codes_update
  BEFORE UPDATE ON public.qr_codes
  FOR EACH ROW EXECUTE FUNCTION public.guard_qr_codes_update();

-- ============================================================================
-- C. market_enrollments guard
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_market_enrollments_write()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') OR is_admin() THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND (
       NEW.market_id IS DISTINCT FROM OLD.market_id
    OR NEW.seller_id IS DISTINCT FROM OLD.seller_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at)
  THEN
    RAISE EXCEPTION 'market_enrollments: you may not change this field' USING ERRCODE = '42501';
  END IF;

  -- Only an admin approves; a seller's row never carries an approval date.
  NEW.approved_at := NULL;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_market_enrollments_write ON public.market_enrollments;
CREATE TRIGGER guard_market_enrollments_write
  BEFORE INSERT OR UPDATE ON public.market_enrollments
  FOR EACH ROW EXECUTE FUNCTION public.guard_market_enrollments_write();

-- ============================================================================
-- D. visitors who are not signed in never write to these tables
-- ============================================================================
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.items, public.qr_codes FROM anon;

COMMIT;
