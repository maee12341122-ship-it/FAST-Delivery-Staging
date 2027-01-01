import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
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

function toEnglishDigits(str: string): string {
  return str
    .replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)));
}

// توحيد الرقم لـ 9 أرقام يبدأ بـ 7 لأغراض فحص الحد فقط، مع حفظ الرقم كما أرسله التطبيق ليتوافق مع شاشاتك
function normalizeYemenKey(rawPhone: string): string {
  let digits = toEnglishDigits(rawPhone).replace(/\D/g, '');
  if (digits.startsWith('00967') && digits.length > 9) digits = digits.slice(5);
  else if (digits.startsWith('967') && digits.length > 9) digits = digits.slice(3);
  else if (digits.startsWith('0') && digits.length > 9) digits = digits.slice(1);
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

  // دعم الصيغتين camelCase و snake_case لضمان التوافق الكامل مع التطبيق
  const name = String(b.customerName ?? b.customer_name ?? '').trim();
  const rawPhone = toEnglishDigits(String(b.phone ?? '')).replace(/\s/g, '');
  const phoneKey = normalizeYemenKey(rawPhone);
  const address = String(b.address ?? '').trim();
  const description = String(
    b.itemsDesc ?? b.items_desc ?? b.items_description ?? '',
  ).trim();
  const subtotal = Number(b.productsTotal ?? b.products_total);
  const rawPaymentMethod = String(
    b.paymentMethod ?? b.payment_method ?? 'cash_on_delivery',
  ).trim();
  const paymentMethod =
    rawPaymentMethod === '' || rawPaymentMethod === 'cash'
      ? 'cash_on_delivery'
      : rawPaymentMethod;
  const paymentAccount = String(
    b.paymentAccount ?? b.payment_account ?? '',
  ).trim();
  const notes = String(b.notes ?? '').trim();

  if (
    name.length < 2 ||
    name.length > 100 ||
    phoneKey.length < 9 ||
    rawPhone.length > 16 ||
    address.length < 4 ||
    address.length > 300 ||
    description.length < 2 ||
    !Number.isFinite(subtotal) ||
    subtotal < 0 ||
    subtotal > 100000000
  ) {
    return Response.json(
      {
        error: 'بيانات الطلب غير مكتملة أو غير صحيحة',
        details: {
          nameLength: name.length,
          phoneLength: phoneKey.length,
          addressLength: address.length,
          descriptionLength: description.length,
          subtotal,
        },
      },
      { status: 400, headers: cors },
    );
  }

  const db = createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // التحقق من حالة فتح المتجر
  const { data: storeCfg } = await db
    .from('store_settings')
    .select('is_open')
    .limit(1)
    .maybeSingle();

  if (storeCfg && storeCfg.is_open === false) {
    return Response.json(
      { error: 'عذراً، الخدمة مغلقة حالياً خارج أوقات الدوام' },
      { status: 403, headers: cors },
    );
  }

  // فحص حد الطلبات باستخدام الرقم الموحّد لمنع التحايل بصيغ +967 و 00967
  const since = new Date(Date.now() - 60 * 60 * 1000).toISOString();
  const { count, error: countError } = await db
    .from('order_request_limits')
    .select('id', { count: 'exact', head: true })
    .eq('phone', phoneKey)
    .gte('created_at', since);

  if (countError) {
    return Response.json(
      { error: 'تعذر التحقق من حد الطلبات', dbError: countError.message },
      { status: 500, headers: cors },
    );
  }
  if ((count ?? 0) >= 3) {
    return Response.json(
      { error: 'وصلت إلى الحد المؤقت للطلبات. حاول بعد ساعة.' },
      { status: 429, headers: cors },
    );
  }

  const token = Array.from(crypto.getRandomValues(new Uint8Array(12)))
    .map((x) => x.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();

  const order = {
    customer_name: name,
    phone: rawPhone,
    address,
    items_description: description,
    products_total: Math.round(subtotal),
    delivery_fee: 0,
    total_price: Math.round(subtotal),
    payment_method: paymentMethod,
    payment_status: 'unpaid',
    payment_account: paymentAccount,
    assigned_courier: 'لم يتم التعيين',
    status: 'waitingForPricing',
    is_fee_sent: false,
    admin_message: 'طلب جديد؛ السعر المرسل تقديري ويحتاج مراجعة المشرف وتأكيده',
    date: new Date().toISOString().slice(0, 10),
    notes,
    tracking_code: token,
    tracking_code_hash: await sha256(token),
  };

  const { data, error } = await db.from('orders').insert(order).select().single();
  if (error || !data) {
    return Response.json(
      {
        error: 'تعذر إنشاء الطلب، يرجى المحاولة مرة أخرى',
        dbError: error?.message ?? 'Unknown database insert error',
      },
      { status: 400, headers: cors },
    );
  }

  // حفظ أصناف الطلب في جدول order_items إن وُجدت (بدون تعطيل الطلب عند عدم تطابق الأعمدة)
  if (Array.isArray(b.items) && b.items.length > 0 && data.id != null) {
    try {
      const itemRows = b.items
        .filter((it): it is Record<string, unknown> => Boolean(it && typeof it === 'object'))
        .map((it) => ({
          order_id: data.id,
          product_name: String(it.name ?? '').trim(),
          quantity: Number(it.quantity ?? 1) || 1,
          unit_price: Number(it.unit_price ?? 0) || 0,
        }))
        .filter((r) => r.product_name.length > 0);

      if (itemRows.length > 0) {
        await db.from('order_items').insert(itemRows);
      }
    } catch (_) {
      // تجاهل أخطاء الجدول الفرعي الاختياري
    }
  }

  // تسجيل المحاولة في جدول الحدود بعد نجاح حفظ الطلب
  await db.from('order_request_limits').insert({ phone: phoneKey });

  const { tracking_code_hash: _hash, ...safeOrder } = data;
  return Response.json(
    {
      order: safeOrder,
      trackingCode: token,
      tracking_code: token,
      message: 'تم استلام الطلب وهو بانتظار مراجعة المشرف',
    },
    { status: 201, headers: cors },
  );
});
