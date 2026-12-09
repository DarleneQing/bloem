-- Rollback for 063. Restores the production state of 2026-12-07: no guards on
-- items, qr_codes and market_enrollments, the old qr_codes update rule, and the
-- full table rights of anon. This re-opens the holes 063 closed: apply it only to
-- undo 063 (and revert the app PR). Safe to re-apply.

BEGIN;

DROP TRIGGER IF EXISTS guard_items_update ON public.items;
DROP FUNCTION IF EXISTS public.guard_items_update();
DROP TRIGGER IF EXISTS guard_qr_codes_update ON public.qr_codes;
DROP FUNCTION IF EXISTS public.guard_qr_codes_update();
DROP TRIGGER IF EXISTS guard_market_enrollments_write ON public.market_enrollments;
DROP FUNCTION IF EXISTS public.guard_market_enrollments_write();

DROP POLICY IF EXISTS "Sellers can link qr codes to own items" ON public.qr_codes;
CREATE POLICY "Sellers can link qr codes to own items" ON public.qr_codes
  FOR UPDATE TO public
  USING ((status = 'UNUSED'::qr_code_status) OR (EXISTS (
    SELECT 1 FROM items WHERE ((items.id = qr_codes.item_id) AND (items.owner_id = auth.uid())))));

GRANT INSERT, UPDATE, DELETE, TRUNCATE ON public.items, public.qr_codes TO anon;

COMMIT;
