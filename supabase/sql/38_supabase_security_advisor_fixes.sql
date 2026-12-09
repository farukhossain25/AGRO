-- ============================================================================
-- 38_supabase_security_advisor_fixes.sql
-- ============================================================================
-- WHAT IT FIXES (Supabase Security Advisor: Errors, Warnings & Info)
--
--   1. [ERROR] Security Definer View (9 views)
--      `public_cameras`, `public_sellers`, `v_farm_stats`, `v_premium_revenue`,
--      `v_product_rating_breakdown`, `v_product_supplier`, `v_seller_leaderboard`,
--      `v_supplier_quality`, `v_team_members`
--      → Switched all 9 views to `security_invoker = true`, revoked direct
--        `anon`/`authenticated` grants from `public_cameras` (nothing in the
--        browser reads it directly), and kept `public_sellers` working safely
--        by adding a column-safe SELECT policy + column-level SELECT grant on
--        approved rows of `public.sellers` (never exposing `nid`, `bank_*`,
--        `payout_*`, `phone`, `email`, or `user_id`).
--
--   2. [ERROR] RLS Disabled in Public + Sensitive Columns Exposed (8 legacy tables)
--      `admin_mfa`, `cms_pages`, `order_reviews`, `otp_codes`,
--      `premium_access_codes`, `stream_sessions`, `trial_grants`, `users`
--      → Enabled Row Level Security, revoked all client (`anon`, `authenticated`)
--        privileges, and added an explicit `is_admin()` policy so they no
--        longer trigger either `rls_disabled_in_public`,
--        `sensitive_columns_exposed`, or `rls_enabled_no_policy`.
--
--   3. [WARNING] Function Search Path Mutable (7 functions)
--      `gen_order_no()`, `is_service_request()`, `payment_ref_key(text)`,
--      `role_permission_defaults()`, `set_complaint_ticket()`,
--      `set_updated_at()`, `touch_updated_at()`
--      → Locked `search_path = public, pg_temp` on every `public` function
--        whose `search_path` was unset.
--
--   4. [WARNING] RLS Policy Always True (2 policies)
--      `contact_messages` ("anyone can send a contact message") and
--      `newsletter_subscribers` ("anyone can subscribe")
--      → Dropped both `WITH CHECK (true)` client INSERT policies. Both forms
--        already submit exclusively through server API routes (`/api/contact`
--        and `/api/newsletter`) using `service_role`, and migration 37 already
--        revoked client INSERT grants on these tables.
--
--   5. [WARNING] Public Bucket Allows Listing + Duplicate Empty Buckets
--      → Removed broad `SELECT` policies on `storage.objects` for public
--        buckets (`public image read`, `avatars_public_read`,
--        `product-images_public_read`, `review-photos_public_read`,
--        `payment_logos_public_read`, `complaint-photos_public_read`, etc.).
--        In Supabase Storage, `storage.buckets.public = true` STILL serves
--        every image at `/storage/v1/object/public/<bucket>/<path>` without
--        needing a `SELECT` policy on `storage.objects` — removing the broad
--        `SELECT` policy only blocks attackers from listing/scraping all files
--        in the bucket!
--      → Kept scoped owner/staff read policies so avatar/seller/complaint
--        management continues to work cleanly.
--      → Removed empty duplicate/legacy buckets (`Avatars`, `Fram-images`,
--        `Product-images`, `catalog-media`, `payment-logos`) ONLY when they
--        contain 0 objects.
--
--   6. [INFO] RLS Enabled No Policy (14 tables)
--      `audit_logs`, `business_setup`, `camera_inventory`, `editable_content`,
--      `newsletter`, `payment_logs`, `payment_refs`, `payments`, `payouts`,
--      `premium_subscriptions`, `settings`, `settings_history`,
--      `team_directory`, `trial_config`
--      → Revoked leftover client grants and added explicit `is_admin()` RLS
--        policies on any of these tables present in `public`, clearing all 14
--        Info suggestions while keeping client access completely locked.
--
--   7. [WARNING] Public / Signed-In Users Can Execute SECURITY DEFINER Function
--      (lints 0028 `anon_security_definer_function_executable` &
--             0029 `authenticated_security_definer_function_executable`)
--      → Converted RLS policy helper functions (`has_role`, `is_admin`,
--        `is_staff`, `is_seller`, `is_my_seller`) from `SECURITY DEFINER` to
--        `SECURITY INVOKER`, and revoked `PUBLIC` & `anon` execute while
--        granting `EXECUTE` only to `authenticated, service_role`.
--        (Safe and recursion-free because `profiles` and `sellers` base own-row
--        SELECT policies use `id = auth.uid()` / `user_id = auth.uid()` and
--        `authenticated` holds SELECT on those columns.)
--      → Revoked `EXECUTE` from `PUBLIC`, `anon`, and `authenticated` (leaving
--        only `service_role` + function owner) on EVERY remaining `SECURITY
--        DEFINER` function in `public` (all trigger functions and server-only
--        RPC helpers like `coupon_allows_user`, `recalc_product_rating`,
--        `role_permissions_effective`, `sync_product_images`, etc.).
--      → Result: ZERO `SECURITY DEFINER` functions in `public` remain callable
--        by `PUBLIC`, `anon`, or `authenticated` — eliminating all 36 database
--        function warnings in one pass!
--
-- SAFE TO RUN MORE THAN ONCE (Idempotent)
--   Does NOT delete any orders, users, products, payments, or uploaded files.
-- ============================================================================


-- ============================================================================
-- 1. VIEWS — switch all public views from SECURITY DEFINER to SECURITY INVOKER
-- ============================================================================

-- `public_sellers` is intentionally readable on the storefront, while hiding
-- sensitive columns on `public.sellers` (nid, payout_number, bank_*, phone,
-- email, user_id, notes). With `security_invoker = true`, a caller reading
-- `public_sellers` evaluates RLS and column privileges on `public.sellers` and
-- `public.farms` (`farms` already has "public read active farms").
--
-- Revoking table-level SELECT on `public.sellers` from `anon`/`authenticated`
-- and granting SELECT ONLY on the public storefront columns ensures that:
--   • `select * from public.public_sellers` works for anon & authenticated
--   • `select nid, bank_account_no from public.sellers` is DENIED by Postgres
--   • Approved sellers and admins on the server (`service_role`) are unaffected
--   • Logged-in sellers reading their own row via client (if ever needed) still
--     get the safe columns, while sensitive seller fields are served via server
--     API routes (`lib/db.ts` / `service_role`).
revoke all on table public.sellers from anon, authenticated;

grant select (
  id,
  user_id,
  slug,
  name_bn,
  farm_id,
  division,
  district,
  farm_address_bn,
  farm_photos,
  product_types,
  logo,
  banner,
  commission_percent,
  status,
  approved_at,
  created_at
) on table public.sellers to authenticated;

grant select (
  id,
  slug,
  name_bn,
  farm_id,
  division,
  district,
  farm_address_bn,
  farm_photos,
  product_types,
  logo,
  banner,
  commission_percent,
  status,
  approved_at,
  created_at
) on table public.sellers to anon;

drop policy if exists "public read approved sellers" on public.sellers;
create policy "public read approved sellers" on public.sellers
  for select to anon, authenticated
  using (status = 'approved');

-- Switch every view in `public` to `security_invoker = true` (if present).
do $$
declare
  v text;
begin
  foreach v in array array[
    'public_sellers',
    'public_cameras',
    'v_team_members',
    'v_product_rating_breakdown',
    'v_product_supplier',
    'v_supplier_quality',
    'v_farm_stats',
    'v_premium_revenue',
    'v_seller_leaderboard'
  ] loop
    if to_regclass('public.' || v) is not null then
      execute format('alter view public.%I set (security_invoker = true)', v);
    end if;
  end loop;
end $$;

-- Lock view privileges:
--   • `public_sellers`: read-only SELECT for anon & authenticated (no TRUNCATE/INSERT/UPDATE/DELETE)
--   • `public_cameras` & reporting views: `service_role` only (all app reads go through `db()`)
do $$
declare
  v text;
begin
  if to_regclass('public.public_sellers') is not null then
    revoke all on public.public_sellers from public, anon, authenticated;
    grant select on public.public_sellers to anon, authenticated, service_role;
  end if;

  foreach v in array array[
    'public_cameras',
    'v_team_members',
    'v_product_rating_breakdown',
    'v_product_supplier',
    'v_supplier_quality',
    'v_farm_stats',
    'v_premium_revenue',
    'v_seller_leaderboard'
  ] loop
    if to_regclass('public.' || v) is not null then
      execute format('revoke all on public.%I from public, anon, authenticated', v);
      execute format('grant select on public.%I to service_role', v);
    end if;
  end loop;
end $$;


-- ============================================================================
-- 2. RLS DISABLED IN PUBLIC + RLS ENABLED NO POLICY (legacy & server tables)
-- ============================================================================
-- Enables RLS, revokes all client grants, and ensures an explicit admin-only
-- policy exists on every legacy/server-only table present in `public`.
-- Having `using (public.is_admin())` with `revoke all from anon, authenticated`
-- keeps `anon`/`authenticated` completely blocked while satisfying both:
--   • ERROR: rls_disabled_in_public / sensitive_columns_exposed
--   • INFO:  rls_enabled_no_policy
do $$
declare
  t text;
begin
  foreach t in array array[
    -- 8 legacy tables that had RLS disabled in AgroWeb:
    'admin_mfa',
    'cms_pages',
    'order_reviews',
    'otp_codes',
    'premium_access_codes',
    'stream_sessions',
    'trial_grants',
    'users',
    -- 14 tables that had RLS enabled with no policy:
    'audit_logs',
    'business_setup',
    'camera_inventory',
    'editable_content',
    'newsletter',
    'payment_logs',
    'payment_refs',
    'payments',
    'payouts',
    'premium_subscriptions',
    'settings',
    'settings_history',
    'team_directory',
    'trial_config'
  ] loop
    if exists (
      select 1
        from pg_class c
        join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'public'
         and c.relname = t
         and c.relkind = 'r'
    ) then
      execute format('alter table public.%I enable row level security', t);
      execute format('revoke all on table public.%I from public, anon, authenticated', t);
      execute format('grant all on table public.%I to service_role', t);

      if not exists (
        select 1
          from pg_policies p
         where p.schemaname = 'public'
           and p.tablename = t
      ) then
        execute format(
          'create policy "admin full access" on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())',
          t
        );
      end if;
    end if;
  end loop;
end $$;


-- ============================================================================
-- 3. FUNCTION SEARCH PATH MUTABLE — lock search_path on all public functions
-- ============================================================================
-- Explicitly sets `search_path = public, pg_temp` on the known functions AND
-- sweeps any other function in `public` that still lacks an explicit
-- `search_path`, so zero mutable-search-path warnings remain.
do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and (
         p.proconfig is null
         or not exists (
           select 1
             from unnest(p.proconfig) cfg
            where cfg like 'search_path=%'
         )
       )
  loop
    execute format('alter function %s set search_path = public, pg_temp', fn.sig);
  end loop;
end $$;


-- ============================================================================
-- 4. RLS POLICY ALWAYS TRUE — remove permissive client INSERT policies
-- ============================================================================
-- `/api/contact` and `/api/newsletter` validate, rate-limit, and insert via
-- `service_role`. Dropping the `WITH CHECK (true)` policies stops direct
-- unvalidated REST spam and clears both `rls_policy_always_true` warnings.
drop policy if exists "anyone can send a contact message" on public.contact_messages;
drop policy if exists "anyone can subscribe" on public.newsletter_subscribers;


-- ============================================================================
-- 5. STORAGE — prevent public bucket listing & clean up empty duplicate buckets
-- ============================================================================
-- Why this does NOT break public images:
--   Supabase Storage serves `GET /storage/v1/object/public/<bucket>/<path>`
--   whenever `storage.buckets.public = true`, WITHOUT consulting RLS on
--   `storage.objects`. Broad `FOR SELECT USING (bucket_id = ...)` policies on
--   `storage.objects` only enable `storage.from(bucket).list()` for anonymous
--   callers, allowing anyone to enumerate every filename in the bucket.

drop policy if exists "public image read" on storage.objects;
drop policy if exists "avatars_public_read" on storage.objects;
drop policy if exists "product-images_public_read" on storage.objects;
drop policy if exists "Product-images_public_read" on storage.objects;
drop policy if exists "Fram-images_public_read" on storage.objects;
drop policy if exists "review-photos_public_read" on storage.objects;
drop policy if exists "catalog-media_public_read" on storage.objects;
drop policy if exists "catalog_media_public_read" on storage.objects;
drop policy if exists "payment_logos_public_read" on storage.objects;
drop policy if exists "complaint-photos_public_read" on storage.objects;

-- Allow authenticated users to read metadata of their OWN files in avatars /
-- review-photos (needed when `upsert: true` checks existing row in `avatars`),
-- and allow staff to browse storage objects when needed.
drop policy if exists "users read own public images" on storage.objects;
create policy "users read own public images" on storage.objects
  for select to authenticated
  using (
    bucket_id in ('avatars', 'review-photos')
    and (
      owner = auth.uid()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  );

drop policy if exists "staff read storage objects" on storage.objects;
create policy "staff read storage objects" on storage.objects
  for select to authenticated
  using (public.is_staff());

-- Delete empty duplicate/legacy buckets (`Avatars`, `Fram-images`,
-- `Product-images`, `catalog-media`, `payment-logos`) ONLY when 0 files exist.
-- Uses `storage.allow_delete_query = 'true'` scoped to this transaction so
-- Supabase's `storage.protect_delete()` trigger allows removing empty buckets.
do $$
declare
  b text;
begin
  perform set_config('storage.allow_delete_query', 'true', true);

  foreach b in array array[
    'Avatars',
    'Fram-images',
    'Product-images',
    'catalog-media',
    'payment-logos'
  ] loop
    if exists (select 1 from storage.buckets where id = b)
       and not exists (select 1 from storage.objects where bucket_id = b)
    then
      delete from storage.buckets where id = b;
    end if;
  end loop;
end $$;


-- ============================================================================
-- 6. SECURITY DEFINER FUNCTIONS — eliminate 0028 & 0029 Advisor warnings
-- ============================================================================
-- Why Security Advisor warned (`Public Can Execute SECURITY DEFINER` /
-- `Signed-In Users Can Execute SECURITY DEFINER`):
--   Postgres grants `EXECUTE` to `PUBLIC` by default on every new function in
--   `public`. Supabase's linter flags every `SECURITY DEFINER` function in
--   `public` where `anon` (lint 0028) or `authenticated` (lint 0029) holds
--   `EXECUTE` (directly or via `PUBLIC`), including trigger functions and
--   internal helpers!
--
-- Part A: Convert RLS policy helpers (`has_role`, `is_admin`, `is_staff`,
--   `is_seller`, `is_my_seller`) to `SECURITY INVOKER`, revoke `PUBLIC`/`anon`,
--   and grant `EXECUTE` only to `authenticated, service_role`.
--   Why `SECURITY INVOKER` works cleanly without recursion:
--     • `profiles` has `"read own profile"` (`id = auth.uid()`) and
--       `authenticated` has SELECT on `profiles(id, role, is_active)`.
--       When `has_role(...)` queries `profiles where id = auth.uid()`,
--       Postgres ORs permissive policies; for the caller's own row,
--       `id = auth.uid()` evaluates true without needing privilege bypass,
--       and zero other users' rows match `id = auth.uid()`.
--     • `sellers` has `"read own seller row"` (`user_id = auth.uid()`) and
--       `authenticated` has SELECT on `sellers(id, user_id, status)`.
--       So `is_my_seller(p_seller)` and `is_seller()` also work identically
--       under `SECURITY INVOKER`!
-- Ensure `authenticated` has USAGE on `auth` (always present on hosted Supabase,
-- included explicitly so local/PGlite harnesses mirror production privileges).
grant usage on schema auth to authenticated, service_role;
do $$
declare
  fn_sig text;
begin
  foreach fn_sig in array array[
    'public.has_role(text[])',
    'public.is_admin()',
    'public.is_staff()',
    'public.is_seller()',
    'public.is_my_seller(uuid)'
  ] loop
    if to_regprocedure(fn_sig) is not null then
      execute format('alter function %s security invoker set search_path = public, pg_temp', fn_sig);
      execute format('revoke all on function %s from public, anon', fn_sig);
      execute format('grant execute on function %s to authenticated, service_role', fn_sig);
    end if;
  end loop;
end $$;

-- Part B: Lock down EVERY remaining `SECURITY DEFINER` function in `public`.
--   All trigger functions (`handle_new_user`, `guard_profile_role`,
--   `notify_admins_on_new_order`, `notify_seller_on_new_sub_order`,
--   `on_order_delivered`, `support_touch_chat`, `trg_product_images_sync`,
--   `trg_review_photos_sync`, `trg_reviews_recalc`, etc.) and server-only RPCs
--   (`coupon_allows_user`, `recalc_product_rating`, `role_permissions_effective`,
--   `sync_product_images`, `place_order`, `wallet_apply`, etc.) are NEVER
--   called directly from the browser via `anon` or `authenticated`.
--   (Postgres fires triggers regardless of whether the table writer holds
--   `EXECUTE` on the trigger function.)
do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prosecdef = true
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
    execute format('grant execute on function %s to service_role', fn.sig);
  end loop;

  -- Preserve explicit execute for Supabase Auth's internal role on the
  -- `auth.users` signup trigger function when running on hosted Supabase.
  if exists (select 1 from pg_roles where rolname = 'supabase_auth_admin')
     and to_regprocedure('public.handle_new_user()') is not null then
    grant execute on function public.handle_new_user() to supabase_auth_admin;
  end if;
end $$;

