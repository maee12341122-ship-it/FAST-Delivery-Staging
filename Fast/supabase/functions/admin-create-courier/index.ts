import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

function normalizePhone(rawPhone: string): string {
  let digits = rawPhone.replace(/\D/g, '');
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
  const anon = Deno.env.get('SUPABASE_ANON_KEY');
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !anon || !service) {
    return Response.json({ error: 'Server is not configured' }, { status: 500, headers: cors });
  }

  const authHeader = req.headers.get('Authorization') ?? '';
  if (!authHeader.startsWith('Bearer ')) {
    return Response.json({ error: 'Admin authorization required' }, { status: 401, headers: cors });
  }

  const caller = createClient(url, anon, {
    global: { headers: { Authorization: authHeader } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const { data: { user }, error: authError } = await caller.auth.getUser();
  if (authError || !user || user.app_metadata?.role !== 'admin') {
    return Response.json({ error: 'Admin authorization required' }, { status: 403, headers: cors });
  }

  let body: { name?: string; phone?: string; username?: string; password?: string };
  try {
    body = await req.json();
  } catch {
    return Response.json({ error: 'Invalid JSON' }, { status: 400, headers: cors });
  }

  const name = String(body.name ?? '').trim();
  const phone = normalizePhone(String(body.phone ?? ''));
  const username = String(body.username ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');

  if (name.length < 2 || name.length > 100) {
    return Response.json({ error: 'اسم المندوب يجب أن يكون بين 2 و 100 حرف' }, { status: 400, headers: cors });
  }
  if (!/^\d{9,15}$/.test(phone)) {
    return Response.json({ error: 'يرجى إدخال رقم هاتف صحيح' }, { status: 400, headers: cors });
  }
  if (!/^[a-z0-9_.-]{3,32}$/.test(username)) {
    return Response.json(
      { error: 'اسم المستخدم يجب أن يكون 3-32 حرفاً إنجليزياً أو أرقاماً' },
      { status: 400, headers: cors },
    );
  }
  if (password.length < 10 || password.length > 72) {
    return Response.json(
      { error: 'كلمة المرور يجب أن تكون بين 10 و 72 حرفاً' },
      { status: 400, headers: cors },
    );
  }

  const admin = createClient(url, service, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // التحقق المسبق من عدم تكرار اسم المستخدم
  const { data: existingCourier } = await admin
    .from('couriers')
    .select('id')
    .eq('username', username)
    .maybeSingle();

  if (existingCourier) {
    return Response.json({ error: 'اسم المستخدم مستخدم مسبقاً' }, { status: 409, headers: cors });
  }

  const email = `${username}@courier.fast.local`;
  const { data: created, error: createError } = await admin.auth.admin.createUser({
    email,
    password,
    email_confirm: true,
    app_metadata: { role: 'courier' },
    user_metadata: { name, phone, username },
  });

  if (createError || !created.user) {
    return Response.json({ error: 'تعذر إنشاء حساب المصادقة للمندوب' }, { status: 400, headers: cors });
  }

  const courierId = crypto.randomUUID();
  const { error: insertError } = await admin.from('couriers').insert({
    id: courierId,
    auth_user_id: created.user.id,
    delivery_man_id: courierId,
    username,
    name,
    phone,
    status: 'available',
    is_logged_in: false,
    completed_orders: 0,
  });

  if (insertError) {
    await admin.auth.admin.deleteUser(created.user.id);
    return Response.json({ error: 'تعذر حفظ بيانات المندوب في قاعدة البيانات' }, { status: 400, headers: cors });
  }

  return Response.json({ id: courierId, username }, { status: 201, headers: cors });
});
