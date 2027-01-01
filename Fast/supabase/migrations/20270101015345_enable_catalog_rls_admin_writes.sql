-- Enable RLS on public catalog tables that previously had RLS disabled.
-- Preserve public read access for catalogue data; restrict writes to verified Supabase Auth admins.

ALTER TABLE public.home_projects ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.menu_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_modifiers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promo_banners ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.regions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "enable_all_for_app_home_projects" ON public.home_projects;
DROP POLICY IF EXISTS "home_projects_select_all" ON public.home_projects;
DROP POLICY IF EXISTS "home_projects_staff_write" ON public.home_projects;

DROP POLICY IF EXISTS "menu_items_select_all" ON public.menu_items;
DROP POLICY IF EXISTS "menu_items_staff_write" ON public.menu_items;

DROP POLICY IF EXISTS "enable_all_for_app_product_modifiers" ON public.product_modifiers;
DROP POLICY IF EXISTS "product_modifiers_select_all" ON public.product_modifiers;
DROP POLICY IF EXISTS "product_modifiers_staff_write" ON public.product_modifiers;

DROP POLICY IF EXISTS "enable_all_for_app_promo_banners" ON public.promo_banners;
DROP POLICY IF EXISTS "promo_banners_select_all" ON public.promo_banners;
DROP POLICY IF EXISTS "promo_banners_staff_write" ON public.promo_banners;

DROP POLICY IF EXISTS "Allow public read regions" ON public.regions;
DROP POLICY IF EXISTS "Allow regions operations" ON public.regions;
DROP POLICY IF EXISTS "Regions public read" ON public.regions;
DROP POLICY IF EXISTS "regions_select_all" ON public.regions;
DROP POLICY IF EXISTS "regions_staff_write" ON public.regions;

CREATE POLICY "home_projects_public_read" ON public.home_projects
  FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "menu_items_public_read" ON public.menu_items
  FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "product_modifiers_public_read" ON public.product_modifiers
  FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "promo_banners_public_read" ON public.promo_banners
  FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "regions_public_read" ON public.regions
  FOR SELECT TO anon, authenticated USING (true);

CREATE POLICY "home_projects_admin_insert" ON public.home_projects
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "home_projects_admin_update" ON public.home_projects
  FOR UPDATE TO authenticated USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "home_projects_admin_delete" ON public.home_projects
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY "menu_items_admin_insert" ON public.menu_items
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "menu_items_admin_update" ON public.menu_items
  FOR UPDATE TO authenticated USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "menu_items_admin_delete" ON public.menu_items
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY "product_modifiers_admin_insert" ON public.product_modifiers
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "product_modifiers_admin_update" ON public.product_modifiers
  FOR UPDATE TO authenticated USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "product_modifiers_admin_delete" ON public.product_modifiers
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY "promo_banners_admin_insert" ON public.promo_banners
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "promo_banners_admin_update" ON public.promo_banners
  FOR UPDATE TO authenticated USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "promo_banners_admin_delete" ON public.promo_banners
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY "regions_admin_insert" ON public.regions
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "regions_admin_update" ON public.regions
  FOR UPDATE TO authenticated USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "regions_admin_delete" ON public.regions
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));
