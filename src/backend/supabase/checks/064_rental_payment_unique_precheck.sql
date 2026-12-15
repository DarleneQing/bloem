-- Pre-check for migration 064. Read-only. Run in the Supabase SQL editor BEFORE 064.
-- Expected: 0 rows. Any row is a Stripe payment recorded more than once as a
-- RENTAL transaction; 064 refuses to run until these are resolved by hand.
-- Keep the transaction that hanger_rentals.transaction_id points to (column
-- "referenced_by_rental") and review the others against the Stripe Dashboard
-- before deleting anything.
SELECT t.stripe_payment_intent_id,
       t.id AS transaction_id,
       t.created_at,
       t.total_amount,
       (SELECT h.id FROM public.hanger_rentals h WHERE h.transaction_id = t.id) AS referenced_by_rental
FROM public.transactions t
WHERE t.type = 'RENTAL' AND t.item_id IS NULL AND t.stripe_payment_intent_id IS NOT NULL
  AND t.stripe_payment_intent_id IN (
    SELECT stripe_payment_intent_id
    FROM public.transactions
    WHERE type = 'RENTAL' AND item_id IS NULL AND stripe_payment_intent_id IS NOT NULL
    GROUP BY stripe_payment_intent_id
    HAVING count(*) > 1
  )
ORDER BY t.stripe_payment_intent_id, t.created_at, t.id;
