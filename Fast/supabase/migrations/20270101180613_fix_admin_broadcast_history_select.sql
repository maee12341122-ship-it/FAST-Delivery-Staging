CREATE OR REPLACE FUNCTION public.admin_list_broadcasts()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path TO public, private, pg_temp
AS $function$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح: سجل الإشعارات للمشرف فقط.'
      USING ERRCODE = '42501';
  END IF;

  RETURN COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', b.id,
          'audience', b.audience,
          'title', b.title,
          'body', b.body,
          'recipient_count', b.recipient_count,
          'created_at', b.created_at
        )
        ORDER BY b.created_at DESC
      )
      FROM (
        SELECT
          id,
          audience,
          title,
          body,
          recipient_count,
          created_at
        FROM public.admin_broadcasts
        ORDER BY created_at DESC
        LIMIT 40
      ) b
    ),
    '[]'::jsonb
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_list_broadcasts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_broadcasts() TO authenticated;
ALTER FUNCTION public.admin_list_broadcasts()
  SET search_path TO public, private, pg_temp;
