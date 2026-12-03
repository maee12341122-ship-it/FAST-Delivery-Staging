import { serve } from "https://deno.land/std@0.192.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") ?? "",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

function normalizePhone(rawPhone: string): string {
  let digits = rawPhone.replace(/\D/g, "");
  if (digits.startsWith("00")) {
    digits = digits.slice(2);
  }
  // توحيد الأرقام المحلية اليمنية (9 أرقام تبدأ بـ 7) إلى الصيغة الدولية 967
  if (digits.length === 9 && digits.startsWith("7")) {
    digits = "967" + digits;
  }
  return digits;
}

function generateSixDigitOtp(): string {
  const num = crypto.getRandomValues(new Uint32Array(1))[0] % 900000;
  return String(100000 + num);
}

async function hashOtp(otp: string, phone: string, pepper: string): Promise<string> {
  const data = new TextEncoder().encode(`${phone}:${otp}:${pepper}`);
  const hashBuffer = await crypto.subtle.digest("SHA-256", data);
  return Array.from(new Uint8Array(hashBuffer))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function jsonResponse(payload: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
    const whatsappToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN") ?? "";
    const phoneNumberId = Deno.env.get("WHATSAPP_PHONE_NUMBER_ID") ?? "";
    const templateName = Deno.env.get("WHATSAPP_OTP_TEMPLATE") ?? "otp_verification";
    const templateLang = Deno.env.get("WHATSAPP_OTP_LANG") ?? "ar";
    const otpPepper = Deno.env.get("OTP_PEPPER") ?? serviceRoleKey;

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ ok: false, error: "خطأ في إعدادات الخادم" }, 500);
    }

    const supabase = createClient(supabaseUrl, serviceRoleKey);
    const body = await req.json();

    const action = String(body?.action ?? "").trim();
    const cleanPhone = normalizePhone(String(body?.phone_number ?? body?.phone ?? ""));

    if (!cleanPhone || cleanPhone.length < 10 || cleanPhone.length > 15) {
      return jsonResponse({ ok: false, error: "يرجى إدخال رقم هاتف صحيح بالصيغة الدولية" }, 400);
    }

    // =========================
    // الحالة الأولى: إرسال رمز OTP
    // =========================
    if (action === "send") {
      if (!whatsappToken || !phoneNumberId) {
        return jsonResponse({ ok: false, error: "خدمة الإرسال غير مهيأة" }, 500);
      }

      // 1. منع إعادة الإرسال قبل مرور 60 ثانية على آخر رمز
      const sixtySecondsAgo = new Date(Date.now() - 60 * 1000).toISOString();
      const { data: recentCode } = await supabase
        .from("otp_codes")
        .select("id")
        .eq("phone_number", cleanPhone)
        .gte("created_at", sixtySecondsAgo)
        .limit(1);

      if (recentCode && recentCode.length > 0) {
        return jsonResponse({ ok: false, error: "يرجى الانتظار 60 ثانية قبل طلب رمز جديد" }, 429);
      }

      // 2. حد أقصى 5 رموز في الساعة لنفس الرقم لمنع استنزاف الرصيد
      const oneHourAgo = new Date(Date.now() - 60 * 60 * 1000).toISOString();
      const { count: hourlyCount } = await supabase
        .from("otp_codes")
        .select("id", { count: "exact", head: true })
        .eq("phone_number", cleanPhone)
        .gte("created_at", oneHourAgo);

      if ((hourlyCount ?? 0) >= 5) {
        return jsonResponse({ ok: false, error: "تجاوزت الحد المسموح لطلبات التحقق، حاول بعد ساعة" }, 429);
      }

      const otpCode = generateSixDigitOtp();
      const otpHash = await hashOtp(otpCode, cleanPhone, otpPepper);
      const expiresAt = new Date(Date.now() + 5 * 60 * 1000).toISOString();

      await supabase
        .from("otp_codes")
        .update({ is_used: true })
        .eq("phone_number", cleanPhone)
        .eq("is_used", false);

      const { error: insertError } = await supabase.from("otp_codes").insert({
        phone_number: cleanPhone,
        otp_code: otpHash, // تخزين التجزئة المشفرة بدلاً من النص الصريح
        expires_at: expiresAt,
        is_used: false,
        attempts: 0,
      });

      if (insertError) {
        return jsonResponse({ ok: false, error: "تعذر إنشاء رمز التحقق" }, 500);
      }

      const waResponse = await fetch(
        `https://graph.facebook.com/v21.0/${phoneNumberId}/messages`,
        {
          method: "POST",
          headers: {
            Authorization: `Bearer ${whatsappToken}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            messaging_product: "whatsapp",
            recipient_type: "individual",
            to: cleanPhone,
            type: "template",
            template: {
              name: templateName,
              language: { code: templateLang },
              components: [
                { type: "body", parameters: [{ type: "text", text: otpCode }] },
                {
                  type: "button",
                  sub_type: "url",
                  index: "0",
                  parameters: [{ type: "text", text: otpCode }],
                },
              ],
            },
          }),
        },
      );

      if (!waResponse.ok) {
        return jsonResponse({ ok: false, error: "فشل إرسال الرسالة عبر واتساب" }, 502);
      }

      return jsonResponse({
        ok: true,
        message: "تم إرسال رمز التحقق عبر واتساب بنجاح",
        expires_at: expiresAt,
      });
    }

    // =========================
    // الحالة الثانية: التحقق من OTP
    // =========================
    if (action === "verify") {
      const codeInput = String(body?.otp_code ?? body?.code ?? "").trim();

      if (!/^\d{6}$/.test(codeInput)) {
        return jsonResponse({ ok: false, error: "يرجى إدخال رمز تحقق مكون من 6 أرقام" }, 400);
      }

      const { data: rows, error: selectError } = await supabase
        .from("otp_codes")
        .select("id, otp_code, expires_at, attempts")
        .eq("phone_number", cleanPhone)
        .eq("is_used", false)
        .order("created_at", { ascending: false })
        .limit(1);

      if (selectError || !rows || rows.length === 0) {
        return jsonResponse({ ok: false, error: "لا يوجد رمز تحقق نشط لهذا الرقم" }, 400);
      }

      const latestOtp = rows[0];

      // التحقق من انتهاء الصلاحية
      if (new Date(latestOtp.expires_at).getTime() < Date.now()) {
        await supabase.from("otp_codes").update({ is_used: true }).eq("id", latestOtp.id);
        return jsonResponse({ ok: false, error: "انتهت صلاحية رمز التحقق، اطلب رمزاً جديداً" }, 400);
      }

      // حظر الرمز بعد 5 محاولات خاطئة
      const currentAttempts = Number(latestOtp.attempts ?? 0);
      if (currentAttempts >= 5) {
        await supabase.from("otp_codes").update({ is_used: true }).eq("id", latestOtp.id);
        return jsonResponse({ ok: false, error: "تم إبطال الرمز لتجاوز عدد المحاولات المسموحة" }, 429);
      }

      const inputHash = await hashOtp(codeInput, cleanPhone, otpPepper);

      if (latestOtp.otp_code !== inputHash) {
        const nextAttempts = currentAttempts + 1;
        await supabase
          .from("otp_codes")
          .update({
            attempts: nextAttempts,
            is_used: nextAttempts >= 5,
          })
          .eq("id", latestOtp.id);

        return jsonResponse({ ok: false, error: "رمز التحقق غير صحيح" }, 400);
      }

      // تحديث ذري لمنع استخدام الرمز مرتين في نفس اللحظة (Race Condition)
      const { data: updatedRows, error: updateError } = await supabase
        .from("otp_codes")
        .update({ is_used: true })
        .eq("id", latestOtp.id)
        .eq("is_used", false)
        .select("id");

      if (updateError || !updatedRows || updatedRows.length === 0) {
        return jsonResponse({ ok: false, error: "تم استخدام هذا الرمز مسبقاً" }, 400);
      }

      // مهم: يجب هنا إصدار جلسة Supabase Auth أو توكن JWT موقّع للعميل بدلاً من الاكتفاء بـ verified: true
      return jsonResponse({
        ok: true,
        verified: true,
        phone_number: cleanPhone,
        message: "تم التحقق من الرقم بنجاح",
      });
    }

    return jsonResponse({ ok: false, error: "قيمة action غير مدعومة" }, 400);
  } catch {
    return jsonResponse({ ok: false, error: "حدث خطأ غير متوقع في الخادم" }, 500);
  }
});
