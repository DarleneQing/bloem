-- Rollback for 065. Back to the 063 state: the 063 versions of the items and
-- qr_codes guards, no insert/delete guard, no link function. This re-opens the holes 065 closed: apply it
-- only to undo 065 (and revert the app PR). Safe to re-apply.

BEGIN;

DROP TRIGGER IF EXISTS guard_items_insert ON public.items;
DROP FUNCTION IF EXISTS public.guard_items_insert();
DROP TRIGGER IF EXISTS guard_items_delete ON public.items;
DROP FUNCTION IF EXISTS public.guard_items_delete();
DROP FUNCTION IF EXISTS public.link_qr_code_to_item(uuid, uuid);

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

-- Visitor (anon) write rights are NOT restored: the per-table state before 065 is not
-- recorded anywhere, and restoring it blindly would re-open tables 059-063 closed.
-- The ALTER DEFAULT PRIVILEGES (future tables) is not restored either.
-- If a public form really needs a visitor write, GRANT it on that one table.

COMMIT;
