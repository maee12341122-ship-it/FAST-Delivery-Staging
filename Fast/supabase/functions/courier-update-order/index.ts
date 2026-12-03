import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': Deno.env.get('ALLOWED_ORIGIN') ?? '',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') {
    return Response.json({ error: 'Method not allowed' }, { status: 405, headers: cors });
  }

  const url = Deno.env.get('SUPABASE_URL');
  const anon = Deno.env.get('SUPABASE_ANON_KEY');
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !anon || !service) {
    return Response.json({ error: 'Server configuration missing' }, { status: 500, headers: cors });
  }

  const auth = createClient(url, anon, {
    global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const { data: { user }, error: authErr } = await auth.auth.getUser();
  if (authErr || !user || user.app_metadata?.role !== 'courier') {
    return Response.json({ error: 'Courier authorization required' }, { status: 403, headers: cors });
  }

  let b: Record<string, unknown>;
  try {
    b = await req.json();
  } catch {
    return Response.json({ error: 'Invalid JSON' }, { status: 400, headers: cors });
  }

  const orderId = String(b.orderId ?? '').trim();
  const action = String(b.action ?? '').trim();

  const transitions: Record<string, { status: string; message: string }> = {
    accept: { status: 'onTheWay', message: 'المندوب قبل الطلب وهو في الطريق' },
    reject: { status: 'rejectedByCourier', message: 'المندوب رفض الطلب' },
    arrived: { status: 'arrived', message: 'وصل المندوب إلى موقع العميل' },
    delivered: { status: 'delivered', message: 'تم التسليم وتأكيد استلام المبلغ النقدي' },
  };

  if (!orderId || !transitions[action]) {
    return Response.json({ error: 'Invalid order/action' }, { status: 400, headers: cors });
  }

  const db = createClient(url, service, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // جلب معرّف المندوب وحالته للتحقق من أنه نشط وغير موقوف
  const { data: courier, error: cErr } = await db
    .from('couriers')
    .select('id, name, status')
    .eq('auth_user_id', user.id)
    .maybeSingle();

  if (cErr || !courier) {
    return Response.json({ error: 'Courier profile not found' }, { status: 404, headers: cors });
  }

  if (courier.status && ['suspended', 'inactive', 'banned'].includes(courier.status)) {
    return Response.json({ error: 'حساب المندوب موقوف حالياً' }, { status: 403, headers: cors });
  }

  const { data: order, error: oErr } = await db
    .from('orders')
    .select('id, status, courier_id, assigned_courier, payment_status')
    .eq('id', orderId)
    .maybeSingle();

  // الاعتماد على courier_id كمعرّف أساسي، مع دعم الاسم فقط للطلبات القديمة التي لم يُسجّل لها courier_id
  const isAssignedToCourier =
    order &&
    (order.courier_id
      ? order.courier_id === courier.id
      : order.assigned_courier === courier.name);

  if (oErr || !order || !isAssignedToCourier) {
    return Response.json({ error: 'Order is not assigned to this courier' }, { status: 403, headers: cors });
  }

  const allowed: Record<string, string[]> = {
    accept: ['waitingCourierApproval'],
    reject: ['waitingCourierApproval'],
    arrived: ['onTheWay'],
    delivered: ['arrived'],
  };

  if (!allowed[action].includes(order.status)) {
    return Response.json({ error: 'Invalid order state transition' }, { status: 409, headers: cors });
  }

  if (action === 'delivered' && order.payment_status === 'collected') {
    return Response.json({ error: 'Payment already collected' }, { status: 409, headers: cors });
  }

  const now = new Date().toISOString();
  const update: Record<string, unknown> = {
    status: transitions[action].status,
    admin_message: transitions[action].message,
    updated_at: now,
  };

  if (action === 'accept' && !order.courier_id) {
    update.courier_id = courier.id;
  }

  if (action === 'reject') {
    update.assigned_courier = 'لم يتم التعيين';
    update.courier_id = null;
    update.is_fee_sent = false;
  }

  if (action === 'delivered') {
    update.payment_status = 'collected';
    update.cash_collected_by = user.id;
    update.cash_collected_at = now;
  }

  // القفل المتفائل لمنع تكرار التنفيذ المتزامن
  const { data, error } = await db
    .from('orders')
    .update(update)
    .eq('id', orderId)
    .eq('status', order.status)
    .select(
      'id,customer_name,phone,address,items_description,products_total,delivery_fee,total_price,status,date,admin_message,payment_status,assigned_courier,courier_id,updated_at',
    )
    .maybeSingle();

  if (error) {
    return Response.json({ error: 'تعذر تحديث الطلب' }, { status: 400, headers: cors });
  }
  if (!data) {
    return Response.json({ error: 'تم تحديث حالة الطلب مسبقاً' }, { status: 409, headers: cors });
  }

  await db.from('order_status_history').insert({
    order_id: data.id,
    old_status: order.status,
    new_status: data.status,
    changed_by: `courier:${courier.id}`,
  });

  return Response.json({ order: data }, { status: 200, headers: cors });
});
