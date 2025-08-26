-- 1) Fix NOT NULL vs ON DELETE SET NULL
alter table public.organizations
  alter column created_by drop not null;

-- 2) FK for profiles.current_org_id (idempotent)
do $$
begin
  if not exists (
    select 1 from pg_constraint where conname = 'profiles_current_org_fk'
  ) then
    alter table public.profiles
      add constraint profiles_current_org_fk
      foreign key (current_org_id) references public.organizations(id)
      on delete set null;
  end if;
end$$;

-- 3) Owner/Admin update rights for orgs
create or replace function public.has_org_role(org uuid, roles text[])
returns boolean language sql stable as $$
  select exists(
    select 1 from public.org_members
    where org_id = org and user_id = auth.uid() and role::text = any(roles)
  );
$$;

drop policy if exists "orgs_member_update" on public.organizations;
create policy "orgs_owner_admin_update" on public.organizations
for update
using (public.has_org_role(id, array['owner','admin']))
with check (public.has_org_role(id, array['owner','admin']));

-- 4) org_members management
drop policy if exists "org_members_owner_admin_insert" on public.org_members;
create policy "org_members_owner_admin_insert" on public.org_members
for insert
with check (public.has_org_role(org_id, array['owner','admin']));

drop policy if exists "org_members_owner_admin_update" on public.org_members;
create policy "org_members_owner_admin_update" on public.org_members
for update
using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

drop policy if exists "org_members_self_delete" on public.org_members;
create policy "org_members_self_delete" on public.org_members
for delete
using (user_id = auth.uid() or public.has_org_role(org_id, array['owner','admin']));

-- 5) Storage helpers + strict policies
create or replace function public.path_org_id(p text)
returns uuid language sql immutable as $$
  select nullif(split_part(p, '/', 2), '')::uuid;
$$;

-- uploads
drop policy if exists "uploads_rw_by_member" on storage.objects;
create policy "uploads_select_member" on storage.objects
for select using (
  bucket_id = 'uploads' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "uploads_insert_member" on storage.objects
for insert with check (
  bucket_id = 'uploads' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "uploads_update_member" on storage.objects
for update using (
  bucket_id = 'uploads' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
) with check (
  bucket_id = 'uploads' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "uploads_delete_member" on storage.objects
for delete using (
  bucket_id = 'uploads' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

-- renders
drop policy if exists "renders_rw_by_member" on storage.objects;
create policy "renders_select_member" on storage.objects
for select using (
  bucket_id = 'renders' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "renders_insert_member" on storage.objects
for insert with check (
  bucket_id = 'renders' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "renders_update_member" on storage.objects
for update using (
  bucket_id = 'renders' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
) with check (
  bucket_id = 'renders' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);
create policy "renders_delete_member" on storage.objects
for delete using (
  bucket_id = 'renders' and exists (
    select 1 from public.org_members m
    where m.org_id = public.path_org_id(name) and m.user_id = auth.uid()
  )
);

-- avatars: public read + user-scoped write (avatars/<uid>/...)
drop policy if exists "avatars_public_read" on storage.objects;
create policy "avatars_public_read" on storage.objects
for select using (bucket_id = 'avatars');

drop policy if exists "avatars_user_rw" on storage.objects;
create policy "avatars_user_rw" on storage.objects
for all
using (bucket_id = 'avatars' and split_part(name, '/', 1) = auth.uid()::text)
with check (bucket_id = 'avatars' and split_part(name, '/', 1) = auth.uid()::text);

-- 6) Harden SECURITY DEFINER functions
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (user_id, full_name, avatar_url)
  values (new.id, new.raw_user_meta_data->>'name', new.raw_user_meta_data->>'avatar_url')
  on conflict (user_id) do nothing;
  return new;
end;
$$;

create or replace function public.rpc_create_org(org_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare new_org_id uuid;
begin
  insert into public.organizations (name, created_by)
  values (org_name, auth.uid())
  returning id into new_org_id;

  insert into public.org_members (org_id, user_id, role)
  values (new_org_id, auth.uid(), 'owner')
  on conflict do nothing;

  update public.profiles set current_org_id = new_org_id where user_id = auth.uid();

  insert into public.onboarding_steps (org_id, code, label) values
    (new_org_id, 'connect_synthesia', 'Connect Synthesia'),
    (new_org_id, 'upload_brand_kit', 'Upload brand kit'),
    (new_org_id, 'connect_socials', 'Connect social accounts')
  on conflict do nothing;

  return new_org_id;
end;
$$;

create or replace function public.rpc_set_current_org(org uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists(select 1 from public.org_members where org_id = org and user_id = auth.uid()) then
    raise exception 'not a member of this org';
  end if;
  update public.profiles set current_org_id = org where user_id = auth.uid();
  return true;
end;
$$;

-- 7) Ensure post_analytics exists and trigger is set, but only if posts exists
do $$
begin
  if exists (
    select 1 from information_schema.tables
    where table_schema='public' and table_name='posts'
  ) then
    create table if not exists public.post_analytics (
      post_id uuid primary key references public.posts(id) on delete cascade,
      data jsonb,
      updated_at timestamptz default now()
    );
  end if;
end$$;

do $$
begin
  if exists (
    select 1 from information_schema.tables
    where table_schema='public' and table_name='post_analytics'
  ) then
    drop trigger if exists post_analytics_set_updated_at on public.post_analytics;
    create trigger post_analytics_set_updated_at
    before update on public.post_analytics
    for each row execute function public.touch_updated_at();
  end if;
end$$;

