-- onboarding_intake idempotency support
alter table public.onboarding_intake
  add column if not exists response_id text;

-- at-most-once per Typeform response (NULLs allowed)
create unique index if not exists onboarding_intake_response_uidx
  on public.onboarding_intake (response_id)
  where response_id is not null;
