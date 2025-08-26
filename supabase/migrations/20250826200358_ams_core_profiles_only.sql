-- Ensure helper exists
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

-- Profiles table (matches your schema)
create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  full_name  text,
  avatar_url text,
  current_org_id uuid,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

-- Trigger to keep updated_at fresh
drop trigger if exists profiles_set_updated_at on public.profiles;
create trigger profiles_set_updated_at
before update on public.profiles
for each row execute function public.touch_updated_at();

-- RLS + basic policies
alter table public.profiles enable row level security;

drop policy if exists "profiles_read_own"   on public.profiles;
drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_read_own"   on public.profiles for select using (auth.uid() = user_id);
create policy "profiles_update_own" on public.profiles for update using (auth.uid() = user_id);
