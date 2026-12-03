import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': Deno.env.get('ALLOWED_ORIGIN') ?? '',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const sha256 = async (v: string) =>
  Array.from(
    new Uint8Array(
      await crypto.subtle.digest('SHA-256', new TextEncoder().encode(v)),
    ),
  )
    .map((x) => x.toString(16).padStart(2, '0'))
    .join('');

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function normalizePhone(rawPhone: string): string {
  let digits = rawPhone.replace(/\D/g, '');
  if (digits.startsWith('00')) digits = digits.slice(2);
  if (digits.length === 9 && digits.startsWith('7')) digits = '967' + digits;
  return digits;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') {
    return Response.json({ error: 'Method not allowed' }, { status: 405, headers: cors });
  }

  const url = Deno.env.get('SUPABASE_URL');
  const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !key) {
    return Response.json({ error: 'Server configuration missing' }, { status: 500, headers: cors });
  }

  let b: Record<string, unknown>;
  try {
    b = await req.json();
  } catch {
    return Response.json({ error: 'Invalid JSON' }, { status: 400, headers: cors });
  }

  const id = String(b.orderId ?? '').trim();
  const phone = normalizePhone(String(b.phone ?? ''));
  const token = String(b.trackingCode ?? '').trim().toUpperCase();
  const action = String(b.action ?? '').trim();

  if (!id || phone.length < 10 || !/^[A-F0-9]{24}$/.test(token) || !['approve', 'cancel'].includes(action)) {
    return Response.json({ error: 'Invalid request' }, { status: 400, headers: cors });
  }

  const db = createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const { data: o, error } = await db
    .from('orders')
    .select('id,phone,status,tracking_code_hash')
    .eq('id', id)
    .eq('phone', phone)
    .maybeSingle();

  const expectedHash = await sha256(token);
  if (error || !o || !o.tracking_code_hash || !timingSafeEqual(o.tracking_code_hash, expectedHash)) {
    return Response.json({ error: 'Order verification failed' }, { status: 403, headers: cors });
  }

  if (action === 'approve' && o.status !== 'pricingSentToCustomer') {
    return Response.json({ error: 'Order is not awaiting price approval' }, { status: 409, headers: cors });
  }

  // السماح بالإلغاء الذاتي فقط قبل خروج المندوب بالطلب
  const cancellableStatuses = ['waitingForPricing', 'pricingSentToCustomer', 'waitingCourierApproval'];
  if (action === 'cancel' && !cancellableStatuses.includes(o.status)) {
    return Response.json(
      { error: 'لا يمكن إلغاء الطلب بعد تحرك المندوب، يرجى التواصل مع الدعم' },
      { status: 409, headers: cors },
    );
  }

  const now = new Date().toISOString();
  const update =
    action === 'approve'
      ? {
          status: 'waitingCourierApproval',
          admin_message: 'وافق العميل على السعر المحدد',
          customer_pricing_approved: true,
          customer_pricing_approved_at: now,
          updated_at: now,
        }
      : {
          status: 'cancelledByCustomer',
          admin_message: 'ألغى العميل الطلب',
          updated_at: now,
        };

  // القفل المتفائل: التأكد من أن الحالة لم تتغير في جزء من الثانية أثناء المعالجة
  const { data, error: updateError } = await db
    .from('orders')
    .update(update)
    .eq('id', id)
    .eq('status', o.status)
    .select(
      'id,customer_name,phone,address,items_description,products_total,delivery_fee,total_price,status,date,admin_message,payment_status,assigned_courier,updated_at',
    )
    .maybeSingle();

  if (updateError) {
    return Response.json({ error: 'تعذر تحديث حالة الطلب' }, { status: 400, headers: cors });
  }
  if (!data) {
    return Response.json({ error: 'تغيرت حالة الطلب للتو، يرجى التحديث' }, { status: 409, headers: cors });
  }

  await db.from('order_status_history').insert({
    order_id: data.id,
    old_status: o.status,
    new_status: data.status,
    changed_by: `customer:${phone}`,
  });

  return Response.json({ order: data }, { status: 200, headers: cors });
});
