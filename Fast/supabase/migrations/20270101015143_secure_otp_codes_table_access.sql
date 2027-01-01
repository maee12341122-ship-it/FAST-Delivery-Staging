-- Secure OTP persistence.
-- OTP rows are accessed only by the trusted WhatsApp OTP Edge Function and the
-- backend server, both configured with the Supabase service_role key.
-- Client apps must never read or write OTP hashes directly.

DROP POLICY IF EXISTS "Allow public access to otp_codes" ON public.otp_codes;
DROP POLICY IF EXISTS "deny_direct_select_otp_codes" ON public.otp_codes;
DROP POLICY IF EXISTS "otp_codes_admin_only" ON public.otp_codes;
DROP POLICY IF EXISTS "otp_codes_authenticated_all" ON public.otp_codes;

REVOKE ALL PRIVILEGES ON TABLE public.otp_codes FROM PUBLIC, anon, authenticated;
GRANT ALL PRIVILEGES ON TABLE public.otp_codes TO service_role;
