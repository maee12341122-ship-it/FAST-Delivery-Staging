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

function normalizePhone(rawPhone: string): string {
  let digits = rawPhone.replace(/\D/g, '');
  if (digits.startsWith('00')) {
    digits = digits.slice(2);
  }
  if (digits.length === 9 && digits.startsWith('7')) {
    digits = '967' + digits;
  }
  return digits;
}

function jsonResp(body: Record<string, unknown>, status = 200) {
  return Response.json(body, { status, headers: cors });
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return jsonResp({ error: 'Method not allowed' }, 405);

  const url = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  if (!url || !serviceKey || !anonKey) {
    return jsonResp({ error: 'Server configuration missing' }, 500);
  }

  // 1. التحقق من جلسة المستخدم الموثقة (يجب ربط whatsapp-otp بإصدار جلسة Auth)
  const authHeader = req.headers.get('Authorization') ?? '';
  if (!authHeader.startsWith('Bearer ')) {
    return jsonResp({ error: 'يجب تسجيل الدخول والتحقق من رقم الهاتف أولاً' }, 401);
  }

  const userClient = createClient(url, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const { data: authData, error: authError } = await userClient.auth.getUser();
  if (authError || !authData?.user) {
    return jsonResp({ error: 'جلسة الدخول غير صالحة أو منتهية' }, 401);
  }

  // استخراج رقم الهاتف الموثق من حساب المستخدم في Auth
  const verifiedPhone = normalizePhone(
    String(authData.user.phone ?? authData.user.user_metadata?.phone ?? ''),
  );
  if (!verifiedPhone || verifiedPhone.length < 10) {
    return jsonResp({ error: 'لا يوجد رقم هاتف موثق مرتبط بهذا الحساب' }, 403);
  }

  let b: Record<string, unknown>;
  try {
    b = await req.json();
  } catch {
    return jsonResp({ error: 'Invalid JSON' }, 400);
  }

  const name = String(b.customerName ?? '').trim();
  const address = String(b.address ?? '').trim();
  const description = String(b.itemsDesc ?? '').trim();
  const notes = String(b.notes ?? '').trim().slice(0, 500);
  const restaurantId = b.restaurantId ? String(b.restaurantId).trim() : null;
  const rawItems = Array.isArray(b.items) ? b.items : [];

  if (name.length < 2 || name.length > 100 || address.length < 4 || address.length > 300) {
    return jsonResp({ error: 'بيانات الاسم أو العنوان غير صحيحة' }, 400);
  }

  const db = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // 2. التحقق من أن المتجر مفتوح حالياً
  const { data: storeCfg } = await db
    .from('store_settings')
    .select('is_open')
    .limit(1)
    .maybeSingle();

  if (storeCfg && storeCfg.is_open === false) {
    return jsonResp({ error: 'عذراً، الخدمة مغلقة حالياً خارج أوقات الدوام' }, 403);
  }

  // 3. التحقق من حد الطلبات باستخدام الرقم الموثق الموحّد
  const since = new Date(Date.now() - 60 * 60 * 1000).toISOString();
  const { count, error: countError } = await db
    .from('order_request_limits')
    .select('id', { count: 'exact', head: true })
    .eq('phone', verifiedPhone)
    .gte('created_at', since);

  if (countError) return jsonResp({ error: 'تعذر التحقق من حد الطلبات' }, 500);
  if ((count ?? 0) >= 3) {
    return jsonResp({ error: 'وصلت إلى الحد المؤقت للطلبات (3 طلبات في الساعة).' }, 429);
  }

  // 4. حساب أسعار المنتجات من قاعدة البيانات مباشرة (عدم الوثوق بسعر العميل)
  let calculatedSubtotal = 0;
  const validatedOrderItems: Array<{
    product_name: string;
    price: number;
    quantity: number;
    total_price: number;
  }> = [];

  if (rawItems.length > 0) {
    if (rawItems.length > 50) {
      return jsonResp({ error: 'عدد الأصناف يتجاوز الحد المسموح' }, 400);
    }

    const productIds = rawItems.map((i: Record<string, unknown>) => String(i.productId ?? ''));
    const { data: dbProducts, error: prodErr } = await db
      .from('products')
      .select('id, name, price, available')
      .in('id', productIds);

    if (prodErr || !dbProducts) {
      return jsonResp({ error: 'تعذر التحقق من بيانات المنتجات' }, 500);
    }

    const productMap = new Map(dbProducts.map((p) => [p.id, p]));

    for (const item of rawItems as Array<Record<string, unknown>>) {
      const pid = String(item.productId ?? '');
      const qty = Number(item.quantity);
      const dbProd = productMap.get(pid);

      if (!dbProd || !dbProd.available || !Number.isInteger(qty) || qty <= 0 || qty > 100) {
        return jsonResp({ error: 'أحد المنتجات غير متوفر أو الكمية غير صالحة' }, 400);
      }

      const unitPrice = Number(dbProd.price ?? 0);
      const lineTotal = Math.round(unitPrice * qty);
      calculatedSubtotal += lineTotal;

      validatedOrderItems.push({
        product_name: dbProd.name,
        price: unitPrice,
        quantity: qty,
        total_price: lineTotal,
      });
    }
  } else if (description.length < 2) {
    return jsonResp({ error: 'يرجى تحديد الأصناف المطلوبة أو كتابة وصف الطلب' }, 400);
  }

  const token = Array.from(crypto.getRandomValues(new Uint8Array(12)))
    .map((x) => x.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();

  const order = {
    customer_name: name,
    phone: verifiedPhone,
    address,
    items_description: description || validatedOrderItems.map((i) => `${i.product_name} × ${i.quantity}`).join('، '),
    products_total: calculatedSubtotal,
    delivery_fee: 0,
    total_price: calculatedSubtotal,
    total_amount: calculatedSubtotal,
    restaurant_id: restaurantId,
    payment_method: 'cash_on_delivery',
    payment_status: 'unpaid',
    payment_account: '',
    assigned_courier: 'لم يتم التعيين',
    status: 'waitingForPricing',
    is_fee_sent: false,
    admin_message: 'طلب جديد؛ السعر المرسل تقديري ويحتاج مراجعة المشرف وتأكيده',
    date: new Date().toISOString().slice(0, 10),
    notes,
    tracking_code_hash: await sha256(token),
  };

  const { data, error } = await db.from('orders').insert(order).select().single();
  if (error || !data) {
    return jsonResp({ error: 'تعذر إنشاء الطلب، يرجى المحاولة لاحقاً' }, 400);
  }

  // تسجيل الأصناف في order_items وتسجيل الحد بعد نجاح إنشاء الطلب
  if (validatedOrderItems.length > 0) {
    await db.from('order_items').insert(
      validatedOrderItems.map((item) => ({ ...item, order_id: data.id })),
    );
  }
  await db.from('order_request_limits').insert({ phone: verifiedPhone });

  const { tracking_code_hash: _hash, ...safeOrder } = data;
  return jsonResp(
    {
      order: safeOrder,
      trackingCode: token,
      message: 'تم استلام الطلب وهو بانتظار مراجعة المشرف',
    },
    201,
  );
});
