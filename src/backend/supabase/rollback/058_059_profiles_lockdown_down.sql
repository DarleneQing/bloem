-- Rollback for 058 + 059 (safe if only 058 was applied).
-- Restores the PRODUCTION state dumped on 2026-12-07
-- (original 002 rules; NOT migration 044's version).
-- Order matters: the items policy must stop using the view before it is dropped.

DROP POLICY IF EXISTS "Users can view public items" ON public.items;
CREATE POLICY "Users can view public items"
  ON public.items FOR SELECT
  USING (
    (status = 'RACK')
    OR ((status = 'WARDROBE') AND EXISTS (
      SELECT 1 FROM profiles
      WHERE profiles.id = items.owner_id
        AND profiles.wardrobe_status = 'PUBLIC'
    ))
    OR (auth.uid() = owner_id)
  );

DROP POLICY IF EXISTS "Public can view seller basic info" ON public.profiles;
CREATE POLICY "Public can view seller basic info"
  ON public.profiles FOR SELECT
  USING (iban_verified_at IS NOT NULL);

DROP VIEW IF EXISTS public.public_profiles;
DROP TRIGGER IF EXISTS guard_profiles_update ON public.profiles;
DROP FUNCTION IF EXISTS public.guard_profiles_update();
