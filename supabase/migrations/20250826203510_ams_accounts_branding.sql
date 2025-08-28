-- === AMS: Accounts, Settings, Branding, Invites, Billing (SQL ONLY) ===

-- Helpers (idempotent)
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

-- is_member_of helper (used by RLS)
create or replace function public.is_member_of(org uuid)
returns boolean language sql stable as $$
  select exists(select 1 from public.org_members where org_id = org and user_id = auth.uid());
$$;

-- has_org_role helper (owner/admin checks)
create or replace function public.has_org_role(org uuid, roles text[])
returns boolean language sql stable as $$
  select exists(
    select 1 from public.org_members
    where org_id = org and user_id = auth.uid() and role::text = any(roles)
  );
$$;

-- Extract org_id from a storage path convention: 'org/<org_id>/...'
create or replace function public.path_org_id(p text)
returns uuid language sql immutable as $$
  select nullif(split_part(p, '/', 2), '')::uuid;
$$;

-- ===================== USER ACCOUNT SETTINGS =====================
create table if not exists public.user_account_settings (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  timezone   text default 'America/New_York',
  locale     text default 'en-US',
  theme      text default 'system',      -- light | dark | system
  marketing_emails boolean default false,
  onboarding_complete boolean default false,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_uas_updated on public.user_account_settings;
create trigger tg_uas_updated
before update on public.user_account_settings
for each row execute function public.touch_updated_at();

alter table public.user_account_settings enable row level security;

drop policy if exists "uas_self_read" on public.user_account_settings;
create policy "uas_self_read" on public.user_account_settings
for select using (user_id = auth.uid());

drop policy if exists "uas_self_upsert" on public.user_account_settings;
create policy "uas_self_upsert" on public.user_account_settings
for insert with check (user_id = auth.uid());
create policy "uas_self_update" on public.user_account_settings
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Auto-create settings row on signup
create or replace function public.handle_new_user_settings()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.user_account_settings(user_id) values (new.id) on conflict do nothing;
  return new;
end$$;

drop trigger if exists on_auth_user_created_settings on auth.users;
create trigger on_auth_user_created_settings
after insert on auth.users for each row execute function public.handle_new_user_settings();

-- ===================== ORG SETTINGS & BRANDING =====================

create table if not exists public.org_settings (
  org_id    uuid primary key references public.organizations(id) on delete cascade,
  timezone  text default 'America/New_York',
  locale    text default 'en-US',
  website   text,
  logo_path text,                -- storage path (e.g., logos/org/<org_id>/logo.png)
  brand_colors jsonb,            -- { primary: "#...", secondary: "#..." }
  typography  jsonb,             -- { font_family: "...", weights: [...] }
  social_links jsonb,            -- { twitter: "...", instagram: "...", ... }
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_org_settings_updated on public.org_settings;
create trigger tg_org_settings_updated
before update on public.org_settings
for each row execute function public.touch_updated_at();

-- Create default settings on org creation
create or replace function public.handle_org_created_settings()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.org_settings(org_id) values (new.id) on conflict do nothing;
  return new;
end$$;

drop trigger if exists on_org_created_settings on public.organizations;
create trigger on_org_created_settings
after insert on public.organizations for each row execute function public.handle_org_created_settings();

alter table public.org_settings enable row level security;
drop policy if exists "org_settings_member_read" on public.org_settings;
create policy "org_settings_member_read" on public.org_settings
for select using (public.is_member_of(org_id));

drop policy if exists "org_settings_owner_admin_write" on public.org_settings;
create policy "org_settings_owner_admin_write" on public.org_settings
for update using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- Brand asset kinds
do $$
begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid = t.typnamespace
    where t.typname = 'brand_asset_kind' and n.nspname = 'public'
  ) then
    create type public.brand_asset_kind as enum ('logo','font','color_palette','image','doc');
  end if;
end$$;

create table if not exists public.org_brand_assets (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  kind public.brand_asset_kind not null,
  storage_path text not null,        -- e.g., brand/org/<org_id>/...
  meta jsonb,                        -- extra info (e.g., font names, palette)
  created_by uuid references auth.users(id),
  created_at timestamptz default now()
);

alter table public.org_brand_assets enable row level security;
drop policy if exists "org_brand_assets_member_read" on public.org_brand_assets;
create policy "org_brand_assets_member_read" on public.org_brand_assets
for select using (public.is_member_of(org_id));
drop policy if exists "org_brand_assets_member_write" on public.org_brand_assets;
create policy "org_brand_assets_member_write" on public.org_brand_assets
for insert with check (public.is_member_of(org_id));
create policy "org_brand_assets_member_update" on public.org_brand_assets
for update using (public.is_member_of(org_id)) with check (public.is_member_of(org_id));
create policy "org_brand_assets_member_delete" on public.org_brand_assets
for delete using (public.is_member_of(org_id));

-- ===================== INVITATIONS =====================

do $$
begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid = t.typnamespace
    where t.typname = 'invitation_status' and n.nspname = 'public'
  ) then
    create type public.invitation_status as enum ('pending','accepted','revoked','expired');
  end if;
end$$;

create table if not exists public.org_invitations (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  email text not null,
  role public.org_role not null default 'member',
  token uuid not null default gen_random_uuid(),
  status public.invitation_status not null default 'pending',
  invited_by uuid references auth.users(id),
  accepted_user_id uuid references auth.users(id),
  expires_at timestamptz default (now() + interval '7 days'),
  created_at timestamptz default now()
);

alter table public.org_invitations enable row level security;
-- Owner/Admin can manage invites
drop policy if exists "invites_owner_admin_manage" on public.org_invitations;
create policy "invites_owner_admin_manage" on public.org_invitations
for all using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- ===================== BILLING =====================

create table if not exists public.org_billing (
  org_id uuid primary key references public.organizations(id) on delete cascade,
  provider text default 'stripe',
  customer_id text,         -- e.g., Stripe customer id
  subscription_id text,
  status text,              -- active, past_due, canceled, trialing, etc.
  current_plan text,        -- mirror/augment plan_tier
  current_period_end timestamptz,
  metadata jsonb,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_org_billing_updated on public.org_billing;
create trigger tg_org_billing_updated
before update on public.org_billing
for each row execute function public.touch_updated_at();

alter table public.org_billing enable row level security;
drop policy if exists "billing_owner_admin_read" on public.org_billing;
create policy "billing_owner_admin_read" on public.org_billing
for select using (public.has_org_role(org_id, array['owner','admin']));
drop policy if exists "billing_owner_admin_write" on public.org_billing;
create policy "billing_owner_admin_write" on public.org_billing
for insert with check (public.has_org_role(org_id, array['owner','admin']));
create policy "billing_owner_admin_update" on public.org_billing
for update using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- Allow service role to manage billing/invites regardless of RLS
-- (RLS still evaluated but service_role bypasses via auth.role() check if you add it)
-- Example: add explicit policy if you prefer not to rely on bypass
drop policy if exists "billing_service_role" on public.org_billing;
create policy "billing_service_role" on public.org_billing
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

drop policy if exists "invites_service_role" on public.org_invitations;
create policy "invites_service_role" on public.org_invitations
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

-- ===================== STORAGE BUCKETS & POLICIES =====================

-- Buckets:
--  - logos: public-read company logos at 'logos/org/<org_id>/...'
--  - brand: private brand assets at 'brand/org/<org_id>/...'
insert into storage.buckets (id, name, public) values ('logos','logos', true)
on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('brand','brand', false)
on conflict (id) do nothing;

-- Public read for logos
drop policy if exists "logos_public_read" on storage.objects;
create policy "logos_public_read" on storage.objects
for select using (bucket_id = 'logos');

-- Writes to logos only by owner/admin of that org
drop policy if exists "logos_owner_admin_write" on storage.objects;
create policy "logos_owner_admin_write" on storage.objects
for all
using (
  bucket_id = 'logos'
  and public.has_org_role(public.path_org_id(name), array['owner','admin'])
)
with check (
  bucket_id = 'logos'
  and public.has_org_role(public.path_org_id(name), array['owner','admin'])
);

-- Brand bucket: org members can read/write files under their org
drop policy if exists "brand_member_select" on storage.objects;
create policy "brand_member_select" on storage.objects
for select using (
  bucket_id = 'brand'
  and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

drop policy if exists "brand_member_insert" on storage.objects;
create policy "brand_member_insert" on storage.objects
for insert with check (
  bucket_id = 'brand'
  and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

drop policy if exists "brand_member_update" on storage.objects;
create policy "brand_member_update" on storage.objects
for update using (
  bucket_id = 'brand'
  and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
) with check (
  bucket_id = 'brand'
  and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

drop policy if exists "brand_member_delete" on storage.objects;
create policy "brand_member_delete" on storage.objects
for delete using (
  bucket_id = 'brand'
  and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

-- ===================== INDEXES =====================
create index if not exists idx_org_settings_org on public.org_settings(org_id);
create index if not exists idx_brand_assets_org on public.org_brand_assets(org_id);
create index if not exists idx_org_invitations_org on public.org_invitations(org_id);
create index if not exists idx_org_invitations_email on public.org_invitations(email);
create index if not exists idx_org_billing_org on public.org_billing(org_id);
