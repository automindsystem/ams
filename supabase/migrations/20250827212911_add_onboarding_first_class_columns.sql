-- === Add first-class columns for Typeform intake (safe, idempotent) ===

-- Ensure table exists (matches your repo schema; no-op if already there)
create table if not exists public.onboarding_intake (
  id           uuid primary key default gen_random_uuid(),
  created_at   timestamptz not null default now(),
  source       text default 'typeform',
  form_id      text,
  form_title   text,
  response_id  text,
  org_id       uuid,
  email        text,
  full_name    text,
  company      text,
  phone        text,
  website      text,
  fields       jsonb,
  raw          jsonb
);

-- Idempotency index (partial)
create unique index if not exists onboarding_intake_response_uidx
  on public.onboarding_intake (response_id) where response_id is not null;

-- RLS policy for service role (if not present already)
alter table public.onboarding_intake enable row level security;

do $$
begin
  begin
    create policy "intake_service_all"
      on public.onboarding_intake
      for all
      to service_role
      using (true)
      with check (true);
  exception when duplicate_object then null;
  end;
end $$;

-- === New first-class columns (NULLable first for zero-downtime) ===
alter table public.onboarding_intake add column if not exists main_goal         text;
alter table public.onboarding_intake add column if not exists ai_avatar_consent boolean;
alter table public.onboarding_intake add column if not exists posts_per_week    smallint;
alter table public.onboarding_intake add column if not exists video_types       text[];
alter table public.onboarding_intake add column if not exists platforms         text[];

-- === Trigger to keep columns in sync with JSON `fields` ===
create or replace function public.onboarding_intake_sync_fields()
returns trigger
language plpgsql
as $$
begin
  -- Only attempt if fields JSON exists
  if new.fields is not null then
    -- Strings / numbers / booleans
    if new.main_goal is null then
      new.main_goal := new.fields->>'main_goal';
    end if;

    if new.ai_avatar_consent is null then
      new.ai_avatar_consent :=
        coalesce(
          nullif(new.fields->>'ai_avatar_consent','')::boolean,
          nullif(new.fields->>'ai_avatar','')::boolean
        );
    end if;

    if new.posts_per_week is null then
      new.posts_per_week := nullif(new.fields->>'posts_per_week','')::smallint;
    end if;

    -- Arrays
    if new.video_types is null and (new.fields ? 'video_types') then
      select coalesce(array_agg(x), '{}') into new.video_types
      from jsonb_array_elements_text(new.fields->'video_types') t(x);
    end if;

    if new.platforms is null and (new.fields ? 'platforms') then
      select coalesce(array_agg(x), '{}') into new.platforms
      from jsonb_array_elements_text(new.fields->'platforms') t(x);
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_onboarding_intake_sync on public.onboarding_intake;
create trigger trg_onboarding_intake_sync
before insert or update of fields
on public.onboarding_intake
for each row
execute function public.onboarding_intake_sync_fields();

-- === Backfill existing rows ===
-- (touch rows so the BEFORE trigger runs and fills columns)
update public.onboarding_intake
   set fields = fields
 where fields is not null;

-- (Optional later) Add stricter checks after you see data flowing consistently:
-- alter table public.onboarding_intake
--   add constraint onboarding_video_types_max3
--   check (coalesce(array_length(video_types,1),0) <= 3);
