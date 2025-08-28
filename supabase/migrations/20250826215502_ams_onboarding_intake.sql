create table if not exists public.onboarding_intake (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz default now(),
  source text not null default 'typeform',
  form_id text,
  form_title text,
  email text not null,
  full_name text,
  company text,
  phone text,
  website text,
  org_id uuid references public.organizations(id) on delete set null,
  fields jsonb,
  raw jsonb
);
alter table public.onboarding_intake enable row level security;

drop policy if exists "intake_member_read" on public.onboarding_intake;
create policy "intake_member_read" on public.onboarding_intake
for select using (org_id is null or public.is_member_of(org_id));

drop policy if exists "intake_service_all" on public.onboarding_intake;
create policy "intake_service_all" on public.onboarding_intake
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

create index if not exists idx_onboarding_intake_email on public.onboarding_intake(email);
create index if not exists idx_onboarding_intake_created on public.onboarding_intake(created_at desc);
