create extension if not exists "pgcrypto";
create extension if not exists "uuid-ossp";

create table if not exists public.organizations (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  plan_tier text not null default 'free',
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz default now()
);

do $$
begin
  if not exists (
    select 1 from pg_type t
    join pg_namespace n on n.oid = t.typnamespace
    where t.typname = 'org_role' and n.nspname = 'public'
  ) then
    create type public.org_role as enum ('owner','admin','member');
  end if;
end$$;


create table if not exists public.org_members (
  org_id uuid not null references public.organizations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role public.org_role not null default 'member',
  created_at timestamptz default now(),
  primary key (org_id, user_id)
);

create or replace function public.is_member_of(org uuid)
returns boolean language sql stable as $$
  select exists(
    select 1 from public.org_members
    where org_id = org and user_id = auth.uid()
  );
$$;

alter table public.organizations enable row level security;
alter table public.org_members enable row level security;
