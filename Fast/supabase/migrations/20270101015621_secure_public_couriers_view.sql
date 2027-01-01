-- Make the public courier view honor the invoking role's privileges and RLS.
-- Keep its existing SELECT shape for compatibility but remove client write grants.
ALTER VIEW public.public_couriers_view SET (security_invoker = true);
REVOKE ALL PRIVILEGES ON TABLE public.public_couriers_view FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.public_couriers_view TO anon, authenticated;
