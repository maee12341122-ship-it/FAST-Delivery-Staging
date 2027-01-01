-- Customer-safe random order references, consistent tracking hashes,
-- notification redaction, and push delivery when pricing changes without status changes.

CREATE OR REPLACE FUNCTION private.ensure_order_tracking_code()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_code text;
BEGIN
  v_code := upper(nullif(btrim(NEW.tracking_code), ''));

  IF v_code IS NULL OR v_code !~ '^[A-F0-9]{24}$' THEN
    LOOP
      v_code := upper(encode(gen_random_bytes(12), 'hex'));
      EXIT WHEN NOT EXISTS (
        SELECT 1
        FROM public.orders o
        WHERE o.tracking_code = v_code
          AND (TG_OP = 'INSERT' OR o.id IS DISTINCT FROM NEW.id)
      );
    END LOOP;
    NEW.tracking_code := v_code;
  ELSE
    NEW.tracking_code := v_code;
  END IF;

  NEW.tracking_code_hash :=
    encode(digest(convert_to(NEW.tracking_code, 'UTF8'), 'sha256'), 'hex');

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ensure_order_tracking_code ON public.orders;
CREATE TRIGGER trg_ensure_order_tracking_code
BEFORE INSERT OR UPDATE OF tracking_code, tracking_code_hash
ON public.orders
FOR EACH ROW
EXECUTE FUNCTION private.ensure_order_tracking_code();

CREATE UNIQUE INDEX IF NOT EXISTS orders_tracking_code_unique_idx
  ON public.orders (tracking_code)
  WHERE tracking_code IS NOT NULL AND tracking_code <> '';

CREATE UNIQUE INDEX IF NOT EXISTS orders_tracking_code_hash_unique_idx
  ON public.orders (tracking_code_hash)
  WHERE tracking_code_hash IS NOT NULL AND tracking_code_hash <> '';

-- Backfill every legacy order, without changing its internal primary key or relationships.
UPDATE public.orders
SET tracking_code = tracking_code
WHERE tracking_code IS NULL
   OR btrim(tracking_code) = ''
   OR tracking_code_hash IS NULL
   OR btrim(tracking_code_hash) = '';

COMMENT ON COLUMN public.orders.tracking_code IS
  'Random customer-visible reference; internal orders.id remains the relational key.';
COMMENT ON COLUMN public.orders.tracking_code_hash IS
  'SHA-256 digest of tracking_code used to verify customer tracking requests.';

CREATE OR REPLACE FUNCTION private.sanitize_customer_order_reference()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_tracking_code text;
BEGIN
  IF lower(coalesce(NEW.recipient_role, '')) <> 'customer' THEN
    RETURN NEW;
  END IF;

  IF NEW.order_id IS NOT NULL THEN
    SELECT o.tracking_code
      INTO v_tracking_code
    FROM public.orders o
    WHERE o.id::text = NEW.order_id::text
    LIMIT 1;
  END IF;

  IF nullif(v_tracking_code, '') IS NOT NULL THEN
    NEW.title := regexp_replace(
      coalesce(NEW.title, ''),
      '#[[:space:]]*[0-9]+',
      '#' || v_tracking_code,
      'g'
    );
    NEW.body := regexp_replace(
      coalesce(NEW.body, ''),
      '#[[:space:]]*[0-9]+',
      '#' || v_tracking_code,
      'g'
    );
  ELSE
    NEW.title := regexp_replace(coalesce(NEW.title, ''), '#[[:space:]]*[0-9]+', '', 'g');
    NEW.body := regexp_replace(coalesce(NEW.body, ''), '#[[:space:]]*[0-9]+', '', 'g');
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sanitize_customer_order_reference ON public.notifications;
CREATE TRIGGER trg_sanitize_customer_order_reference
BEFORE INSERT OR UPDATE OF title, body, order_id, recipient_role
ON public.notifications
FOR EACH ROW
EXECUTE FUNCTION private.sanitize_customer_order_reference();

CREATE OR REPLACE FUNCTION private.notify_customer_on_pricing_values_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_digits text;
  v_customer_phone text;
  v_total numeric := coalesce(NEW.total_price, NEW.total_amount, 0);
  v_fee numeric := coalesce(NEW.delivery_fee, 0);
BEGIN
  IF OLD.status IS DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;

  IF OLD.delivery_fee IS NOT DISTINCT FROM NEW.delivery_fee
     AND OLD.products_total IS NOT DISTINCT FROM NEW.products_total
     AND OLD.total_price IS NOT DISTINCT FROM NEW.total_price
     AND OLD.total_amount IS NOT DISTINCT FROM NEW.total_amount THEN
    RETURN NEW;
  END IF;

  IF NEW.status IN (
    'delivered', 'cancelled', 'canceled', 'cancelledByCustomer',
    'rejectedByCourier', 'rejected'
  ) THEN
    RETURN NEW;
  END IF;

  v_digits := regexp_replace(coalesce(NEW.phone, ''), '[^0-9]', '', 'g');
  IF v_digits LIKE '00967%' THEN
    v_customer_phone := substring(v_digits FROM 6);
  ELSIF v_digits LIKE '967%' AND length(v_digits) > 9 THEN
    v_customer_phone := substring(v_digits FROM 4);
  ELSIF v_digits LIKE '0%' AND length(v_digits) > 9 THEN
    v_customer_phone := substring(v_digits FROM 2);
  ELSE
    v_customer_phone := v_digits;
  END IF;

  IF nullif(v_customer_phone, '') IS NULL OR length(v_customer_phone) < 9 THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.notifications (
    recipient_role,
    recipient_id,
    title,
    body,
    order_id,
    event_type,
    dedupe_key,
    additional_data,
    is_read
  )
  VALUES (
    'customer',
    v_customer_phone,
    'تم تحديث تسعيرة طلبك 💰',
    'تم تحديث رسوم التوصيل إلى ' || round(v_fee)::text ||
      ' ر.ي. والإجمالي الحالي ' || round(v_total)::text ||
      ' ر.ي. افتح التطبيق لمراجعة تفاصيل السعر.',
    NEW.id::text,
    'pricing_sent',
    'order:' || NEW.id::text || ':pricing-update:' || txid_current()::text,
    jsonb_build_object(
      'status', NEW.status,
      'delivery_fee', NEW.delivery_fee,
      'products_total', NEW.products_total,
      'total_price', NEW.total_price,
      'change_source', 'pricing_values_update'
    ),
    false
  )
  ON CONFLICT (recipient_role, recipient_id, dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO NOTHING;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_notify_customer_pricing_values_change ON public.orders;
CREATE TRIGGER trg_notify_customer_pricing_values_change
AFTER UPDATE OF delivery_fee, products_total, total_price, total_amount
ON public.orders
FOR EACH ROW
WHEN (OLD.status IS NOT DISTINCT FROM NEW.status)
EXECUTE FUNCTION private.notify_customer_on_pricing_values_change();
