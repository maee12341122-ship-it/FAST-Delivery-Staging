import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': Deno.env.get('ALLOWED_ORIGIN') ?? '',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const sha256 = async (value: string) =>
  Array.from(
    new Uint8Array(
      await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value)),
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

  const phone = normalizePhone(String(b.phone ?? ''));
  const token = String(b.trackingCode ?? b.tracking_code ?? '').trim().toUpperCase();

  if (phone.length < 9 || !/^[A-F0-9]{24}$/.test(token)) {
    return Response.json({ error: 'بيانات المتابعة أو رمز التتبع غير صحيحة' }, { status: 400, headers: cors });
  }

  const db = createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // الرمز العشوائي عالي العشوائية هو مفتاح البحث؛ لا يحتاج العميل إلى معرفة رقم الطلب التسلسلي.
  const expectedHash = await sha256(token);
  const { data, error } = await db
    .from('orders')
    .select(
      'id,customer_name,phone,address,items_description,products_total,delivery_fee,total_price,status,date,admin_message,payment_status,assigned_courier,tracking_code_hash,tracking_code',
    )
    .eq('tracking_code_hash', expectedHash)
    .maybeSingle();

  if (
    error ||
    !data ||
    !data.tracking_code_hash ||
    !timingSafeEqual(data.tracking_code_hash, expectedHash) ||
    normalizePhone(String(data.phone ?? '')) !== phone
  ) {
    return Response.json(
      { error: 'بيانات الطلب أو رمز المتابعة غير صحيحة' },
      { status: 403, headers: cors },
    );
  }

  const { tracking_code_hash: _hash, ...safeOrder } = data;
  return Response.json({ order: safeOrder }, { status: 200, headers: cors });
});
