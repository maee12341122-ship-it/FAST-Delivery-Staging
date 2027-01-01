-- Backfill existing customer notification text through the sanitizer trigger.
-- This preserves notification rows and order_id linkage, changing only visible text.
UPDATE public.notifications AS n
SET title = n.title
WHERE lower(n.recipient_role) = 'customer'
  AND (
    n.title ~ '#[[:space:]]*[0-9]+'
    OR n.body ~ '#[[:space:]]*[0-9]+'
  );
