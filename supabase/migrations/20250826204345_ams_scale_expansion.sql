-- === AMS SCALE EXPANSION (SQL ONLY) ===
-- Assumes helpers exist; make idempotent:
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

create or replace function public.is_member_of(org uuid)
returns boolean language sql stable as $$
  select exists(select 1 from public.org_members where org_id=org and user_id=auth.uid());
$$;

create or replace function public.has_org_role(org uuid, roles text[])
returns boolean language sql stable as $$
  select exists(
    select 1 from public.org_members
    where org_id=org and user_id=auth.uid() and role::text = any(roles)
  );
$$;

-- =============== ENUMS (safe creation) =================
do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='approval_status' and n.nspname='public'
  ) then
    create type public.approval_status as enum ('pending','approved','rejected','changes_requested');
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='jobq_status' and n.nspname='public'
  ) then
    create type public.jobq_status as enum ('queued','running','succeeded','failed','canceled');
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='ticket_status' and n.nspname='public'
  ) then
    create type public.ticket_status as enum ('open','in_progress','resolved','closed');
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='ticket_priority' and n.nspname='public'
  ) then
    create type public.ticket_priority as enum ('low','medium','high','urgent');
  end if;
end $$;
-- === PREREQS: ensure core types & tables exist (idempotent) ===
do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='asset_type' and n.nspname='public'
  ) then
    create type public.asset_type as enum ('raw','render','image','doc');
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='post_status' and n.nspname='public'
  ) then
    create type public.post_status as enum ('draft','scheduled','posted','failed','canceled');
  end if;
end $$;

create table if not exists public.clients (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  display_name text not null,
  industry text,
  timezone text default 'America/New_York',
  brand_kit jsonb,
  created_at timestamptz default now(),
  created_by uuid references auth.users(id)
);

create table if not exists public.assets (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  client_id uuid references public.clients(id) on delete set null,
  type public.asset_type not null,
  storage_path text not null,
  mime_type text,
  size_bytes bigint,
  created_at timestamptz default now(),
  created_by uuid references auth.users(id)
);

create table if not exists public.scripts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  client_id uuid references public.clients(id) on delete set null,
  prompt text,
  script_text text,
  tone text,
  created_at timestamptz default now(),
  created_by uuid references auth.users(id)
);

create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  client_id uuid references public.clients(id) on delete set null,
  platform text not null,
  asset_id uuid references public.assets(id) on delete set null,
  caption text,
  scheduled_at timestamptz,
  posted_at timestamptz,
  status public.post_status not null default 'draft',
  provider_ref text,
  created_at timestamptz default now(),
  created_by uuid references auth.users(id)
);

create table if not exists public.social_accounts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  platform text not null,
  external_id text,
  meta jsonb,
  created_at timestamptz default now(),
  unique (org_id, platform, external_id)
);

-- =============== CAMPAIGNS =================
create table if not exists public.campaigns (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  client_id uuid references public.clients(id) on delete set null,
  name text not null,
  goal text,
  plan jsonb,
  status text not null default 'active',
  start_date date,
  end_date date,
  created_by uuid references auth.users(id),
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_campaigns_updated on public.campaigns;
create trigger tg_campaigns_updated before update on public.campaigns
for each row execute function public.touch_updated_at();

alter table public.campaigns enable row level security;
drop policy if exists "campaigns_member_all" on public.campaigns;
create policy "campaigns_member_all" on public.campaigns
for all using (public.is_member_of(org_id)) with check (public.is_member_of(org_id));

-- Campaign ↔ Posts link
create table if not exists public.campaign_posts (
  campaign_id uuid references public.campaigns(id) on delete cascade,
  post_id uuid references public.posts(id) on delete cascade,
  primary key (campaign_id, post_id)
);
alter table public.campaign_posts enable row level security;
drop policy if exists "campaign_posts_member_all" on public.campaign_posts;
create policy "campaign_posts_member_all" on public.campaign_posts
for all using (
  exists (select 1 from public.campaigns c
          join public.org_members m on m.org_id = c.org_id and m.user_id = auth.uid()
          where c.id = campaign_posts.campaign_id)
)
with check (
  exists (select 1 from public.campaigns c
          join public.org_members m on m.org_id = c.org_id and m.user_id = auth.uid()
          where c.id = campaign_posts.campaign_id)
);

-- =============== CONTENT TEMPLATES =================
create table if not exists public.content_templates (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  name text not null,
  scope text not null,          -- e.g., 'post','script','asset'
  variables jsonb,              -- var defs
  body text,                    -- template body
  is_active boolean default true,
  created_by uuid references auth.users(id),
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  unique (org_id, name)
);
drop trigger if exists tg_templates_updated on public.content_templates;
create trigger tg_templates_updated before update on public.content_templates
for each row execute function public.touch_updated_at();

alter table public.content_templates enable row level security;
drop policy if exists "templates_member_all" on public.content_templates;
create policy "templates_member_all" on public.content_templates
for all using (public.is_member_of(org_id)) with check (public.is_member_of(org_id));

-- =============== AI / LLM RUN LOGS =================
create table if not exists public.ai_runs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  user_id uuid references auth.users(id),
  provider text,                -- 'openai','anthropic',etc.
  model text,
  input jsonb,                  -- prompt/params
  output jsonb,                 -- completions
  tokens_prompt integer,
  tokens_completion integer,
  cost_usd numeric(10,4),
  status text default 'succeeded',
  created_at timestamptz default now()
);
alter table public.ai_runs enable row level security;
drop policy if exists "ai_runs_member_read" on public.ai_runs;
create policy "ai_runs_member_read" on public.ai_runs
for select using (public.is_member_of(org_id));
drop policy if exists "ai_runs_member_insert" on public.ai_runs;
create policy "ai_runs_member_insert" on public.ai_runs
for insert with check (public.is_member_of(org_id));

-- =============== APPROVALS =================
create table if not exists public.approvals (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  object_type text not null,    -- 'post','asset','script','campaign'
  object_id uuid not null,
  status public.approval_status not null default 'pending',
  requested_by uuid references auth.users(id),
  reviewed_by uuid references auth.users(id),
  note text,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_approvals_updated on public.approvals;
create trigger tg_approvals_updated before update on public.approvals
for each row execute function public.touch_updated_at();

alter table public.approvals enable row level security;
drop policy if exists "approvals_member_read" on public.approvals;
create policy "approvals_member_read" on public.approvals
for select using (public.is_member_of(org_id));
drop policy if exists "approvals_create_member" on public.approvals;
create policy "approvals_create_member" on public.approvals
for insert with check (public.is_member_of(org_id));
drop policy if exists "approvals_moderate" on public.approvals;
create policy "approvals_moderate" on public.approvals
for update using (
  public.has_org_role(org_id, array['owner','admin'])
  or reviewed_by = auth.uid()
)
with check (
  public.has_org_role(org_id, array['owner','admin'])
  or reviewed_by = auth.uid()
);

-- =============== COMMENTS / THREADS =================
create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  object_type text not null,    -- 'post','asset','script','campaign'
  object_id uuid not null,
  author_id uuid not null references auth.users(id) on delete cascade,
  body text not null,
  parent_id uuid references public.comments(id) on delete cascade,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_comments_updated on public.comments;
create trigger tg_comments_updated before update on public.comments
for each row execute function public.touch_updated_at();

alter table public.comments enable row level security;
drop policy if exists "comments_member_read" on public.comments;
create policy "comments_member_read" on public.comments
for select using (public.is_member_of(org_id));
drop policy if exists "comments_member_insert" on public.comments;
create policy "comments_member_insert" on public.comments
for insert with check (public.is_member_of(org_id) and author_id = auth.uid());
drop policy if exists "comments_author_or_admin_update" on public.comments;
create policy "comments_author_or_admin_update" on public.comments
for update using (author_id = auth.uid() or public.has_org_role(org_id, array['owner','admin']))
with check (author_id = auth.uid() or public.has_org_role(org_id, array['owner','admin']));
drop policy if exists "comments_author_or_admin_delete" on public.comments;
create policy "comments_author_or_admin_delete" on public.comments
for delete using (author_id = auth.uid() or public.has_org_role(org_id, array['owner','admin']));

-- =============== IN-APP NOTIFICATIONS =================
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  org_id uuid references public.organizations(id) on delete cascade,
  type text not null,           -- 'approval_requested','job_done', etc.
  payload jsonb,
  read_at timestamptz,
  created_at timestamptz default now()
);
alter table public.notifications enable row level security;
drop policy if exists "notif_self_read" on public.notifications;
create policy "notif_self_read" on public.notifications
for select using (user_id = auth.uid());
drop policy if exists "notif_self_update" on public.notifications;
create policy "notif_self_update" on public.notifications
for update using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "notif_insert_self_or_service" on public.notifications;
create policy "notif_insert_self_or_service" on public.notifications
for insert with check (user_id = auth.uid() or auth.role() = 'service_role');

-- =============== WEBHOOKS (ENDPOINTS + DELIVERY LOG) =================
create table if not exists public.webhook_endpoints (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  url text not null,
  secret text,                  -- store a hash if possible; restrict access
  events text[] not null default '{}',
  active boolean default true,
  created_by uuid references auth.users(id),
  created_at timestamptz default now()
);
alter table public.webhook_endpoints enable row level security;
drop policy if exists "wh_read_admin" on public.webhook_endpoints;
create policy "wh_read_admin" on public.webhook_endpoints
for select using (public.has_org_role(org_id, array['owner','admin']));
drop policy if exists "wh_manage_admin" on public.webhook_endpoints;
create policy "wh_manage_admin" on public.webhook_endpoints
for all using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

create table if not exists public.webhook_deliveries (
  id uuid primary key default gen_random_uuid(),
  endpoint_id uuid not null references public.webhook_endpoints(id) on delete cascade,
  org_id uuid not null references public.organizations(id) on delete cascade,
  event_type text not null,
  payload jsonb,
  status text not null default 'queued',
  response_code integer,
  error text,
  attempt integer default 1,
  next_retry_at timestamptz,
  created_at timestamptz default now()
);
alter table public.webhook_deliveries enable row level security;
drop policy if exists "wh_deliveries_member_read" on public.webhook_deliveries;
create policy "wh_deliveries_member_read" on public.webhook_deliveries
for select using (public.is_member_of(org_id));
drop policy if exists "wh_deliveries_service_write" on public.webhook_deliveries;
create policy "wh_deliveries_service_write" on public.webhook_deliveries
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

-- =============== INTEGRATIONS (OAUTH/EXTERNAL) =================
create table if not exists public.integrations (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  provider text not null,       -- 'tiktok','instagram','youtube','zapier',...
  external_account_id text,
  status text default 'connected',
  token_ref text,               -- reference to vault/secret manager (do NOT store raw token)
  meta jsonb,
  created_by uuid references auth.users(id),
  created_at timestamptz default now()
);
alter table public.integrations enable row level security;
drop policy if exists "integrations_member_read" on public.integrations;
create policy "integrations_member_read" on public.integrations
for select using (public.is_member_of(org_id));
drop policy if exists "integrations_admin_manage" on public.integrations;
create policy "integrations_admin_manage" on public.integrations
for all using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- =============== ORG API KEYS =================
create table if not exists public.org_api_keys (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  name text not null,
  hashed_key text not null,     -- only store a hash (never plain text)
  scopes text[] not null default '{}',
  last_used_at timestamptz,
  created_by uuid references auth.users(id),
  created_at timestamptz default now()
);
alter table public.org_api_keys enable row level security;
drop policy if exists "api_keys_admin_read" on public.org_api_keys;
create policy "api_keys_admin_read" on public.org_api_keys
for select using (public.has_org_role(org_id, array['owner','admin']));
drop policy if exists "api_keys_admin_manage" on public.org_api_keys;
create policy "api_keys_admin_manage" on public.org_api_keys
for all using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- =============== FEATURE FLAGS =================
create table if not exists public.feature_flags (
  key text primary key,
  description text,
  created_at timestamptz default now()
);

create table if not exists public.feature_assignments (
  org_id uuid not null references public.organizations(id) on delete cascade,
  flag_key text not null references public.feature_flags(key) on delete cascade,
  enabled boolean not null default false,
  payload jsonb,
  created_by uuid references auth.users(id),
  created_at timestamptz default now(),
  primary key (org_id, flag_key)
);
alter table public.feature_assignments enable row level security;
drop policy if exists "ff_member_read" on public.feature_assignments;
create policy "ff_member_read" on public.feature_assignments
for select using (public.is_member_of(org_id));
drop policy if exists "ff_admin_manage" on public.feature_assignments;
create policy "ff_admin_manage" on public.feature_assignments
for all using (public.has_org_role(org_id, array['owner','admin']))
with check (public.has_org_role(org_id, array['owner','admin']));

-- =============== TAGGING =================
create table if not exists public.tags (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  name text not null,
  color text,
  created_at timestamptz default now(),
  unique(org_id, name)
);
alter table public.tags enable row level security;
drop policy if exists "tags_member_all" on public.tags;
create policy "tags_member_all" on public.tags
for all using (public.is_member_of(org_id)) with check (public.is_member_of(org_id));

create table if not exists public.asset_tags (
  asset_id uuid not null references public.assets(id) on delete cascade,
  tag_id uuid not null references public.tags(id) on delete cascade,
  primary key (asset_id, tag_id)
);
alter table public.asset_tags enable row level security;
drop policy if exists "asset_tags_member_all" on public.asset_tags;
create policy "asset_tags_member_all" on public.asset_tags
for all using (
  exists (select 1 from public.tags t join public.org_members m on m.org_id=t.org_id and m.user_id=auth.uid()
          where t.id=asset_tags.tag_id)
)
with check (
  exists (select 1 from public.tags t join public.org_members m on m.org_id=t.org_id and m.user_id=auth.uid()
          where t.id=asset_tags.tag_id)
);

create table if not exists public.post_tags (
  post_id uuid not null references public.posts(id) on delete cascade,
  tag_id uuid not null references public.tags(id) on delete cascade,
  primary key (post_id, tag_id)
);
alter table public.post_tags enable row level security;
drop policy if exists "post_tags_member_all" on public.post_tags;
create policy "post_tags_member_all" on public.post_tags
for all using (
  exists (select 1 from public.tags t join public.org_members m on m.org_id=t.org_id and m.user_id=auth.uid()
          where t.id=post_tags.tag_id)
)
with check (
  exists (select 1 from public.tags t join public.org_members m on m.org_id=t.org_id and m.user_id=auth.uid()
          where t.id=post_tags.tag_id)
);

-- =============== ASSET VERSIONING =================
create table if not exists public.asset_versions (
  id uuid primary key default gen_random_uuid(),
  asset_id uuid not null references public.assets(id) on delete cascade,
  version integer not null,
  storage_path text not null,
  created_by uuid references auth.users(id),
  created_at timestamptz default now(),
  unique(asset_id, version)
);
alter table public.asset_versions enable row level security;
drop policy if exists "asset_versions_member_read" on public.asset_versions;
create policy "asset_versions_member_read" on public.asset_versions
for select using (
  exists (select 1 from public.assets a join public.org_members m on m.org_id=a.org_id and m.user_id=auth.uid()
          where a.id=asset_versions.asset_id)
);
drop policy if exists "asset_versions_member_insert" on public.asset_versions;
create policy "asset_versions_member_insert" on public.asset_versions
for insert with check (
  exists (select 1 from public.assets a join public.org_members m on m.org_id=a.org_id and m.user_id=auth.uid()
          where a.id=asset_versions.asset_id)
);

-- =============== QUOTAS / USAGE =================
create table if not exists public.org_usage (
  org_id uuid not null references public.organizations(id) on delete cascade,
  metric text not null,           -- 'ai_tokens','renders','storage_bytes', etc.
  period_start date not null,
  period_end date not null,
  used numeric not null default 0,
  updated_at timestamptz default now(),
  primary key (org_id, metric, period_start, period_end)
);
alter table public.org_usage enable row level security;
drop policy if exists "usage_admin_read" on public.org_usage;
create policy "usage_admin_read" on public.org_usage
for select using (public.has_org_role(org_id, array['owner','admin']));
drop policy if exists "usage_service_write" on public.org_usage;
create policy "usage_service_write" on public.org_usage
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

-- =============== GENERIC SCHEDULER =================
create table if not exists public.scheduled_jobs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  job_type text not null,         -- 'post_publish','sync_metrics','webhook_retry',...
  payload jsonb,
  run_at timestamptz not null,
  status public.jobq_status not null default 'queued',
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_sched_updated on public.scheduled_jobs;
create trigger tg_sched_updated before update on public.scheduled_jobs
for each row execute function public.touch_updated_at();

alter table public.scheduled_jobs enable row level security;
drop policy if exists "sched_member_read" on public.scheduled_jobs;
create policy "sched_member_read" on public.scheduled_jobs
for select using (public.is_member_of(org_id));
drop policy if exists "sched_service_manage" on public.scheduled_jobs;
create policy "sched_service_manage" on public.scheduled_jobs
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

-- =============== LOCALIZATIONS / TRANSLATIONS =================
create table if not exists public.localizations (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id) on delete cascade,
  object_type text not null,      -- 'post','script','asset'
  object_id uuid not null,
  lang_code text not null,        -- 'en','es','fr-CA',...
  fields jsonb not null,          -- localized fields payload
  created_by uuid references auth.users(id),
  created_at timestamptz default now(),
  unique(org_id, object_type, object_id, lang_code)
);
alter table public.localizations enable row level security;
drop policy if exists "loc_member_all" on public.localizations;
create policy "loc_member_all" on public.localizations
for all using (public.is_member_of(org_id)) with check (public.is_member_of(org_id));

-- =============== SUPPORT / PRIVACY =================
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  org_id uuid references public.organizations(id) on delete set null,
  user_id uuid references auth.users(id) on delete set null,
  title text not null,
  body text,
  status public.ticket_status not null default 'open',
  priority public.ticket_priority not null default 'medium',
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_tickets_updated on public.support_tickets;
create trigger tg_tickets_updated before update on public.support_tickets
for each row execute function public.touch_updated_at();

alter table public.support_tickets enable row level security;
drop policy if exists "tickets_member_read" on public.support_tickets;
create policy "tickets_member_read" on public.support_tickets
for select using (org_id is null or public.is_member_of(org_id));
drop policy if exists "tickets_submit_member" on public.support_tickets;
create policy "tickets_submit_member" on public.support_tickets
for insert with check (org_id is null or public.is_member_of(org_id));
drop policy if exists "tickets_author_or_admin_update" on public.support_tickets;
create policy "tickets_author_or_admin_update" on public.support_tickets
for update using (
  (user_id = auth.uid()) or (org_id is not null and public.has_org_role(org_id, array['owner','admin']))
)
with check (
  (user_id = auth.uid()) or (org_id is not null and public.has_org_role(org_id, array['owner','admin']))
);

do $$ begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace
    where t.typname='erasure_status' and n.nspname='public'
  ) then
    create type public.erasure_status as enum ('requested','in_progress','completed','rejected');
  end if;
end $$;

create table if not exists public.data_erasure_requests (
  id uuid primary key default gen_random_uuid(),
  org_id uuid references public.organizations(id) on delete set null,
  user_id uuid references auth.users(id) on delete set null,
  status public.erasure_status not null default 'requested',
  details jsonb,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
drop trigger if exists tg_erasure_updated on public.data_erasure_requests;
create trigger tg_erasure_updated before update on public.data_erasure_requests
for each row execute function public.touch_updated_at();

alter table public.data_erasure_requests enable row level security;
drop policy if exists "erasure_self_or_admin_read" on public.data_erasure_requests;
create policy "erasure_self_or_admin_read" on public.data_erasure_requests
for select using (
  user_id = auth.uid()
  or (org_id is not null and public.has_org_role(org_id, array['owner','admin']))
  or auth.role() = 'service_role'
);
drop policy if exists "erasure_self_request" on public.data_erasure_requests;
create policy "erasure_self_request" on public.data_erasure_requests
for insert with check (user_id = auth.uid());
drop policy if exists "erasure_admin_update" on public.data_erasure_requests;
create policy "erasure_admin_update" on public.data_erasure_requests
for update using (
  (org_id is not null and public.has_org_role(org_id, array['owner','admin']))
  or auth.role() = 'service_role'
)
with check (
  (org_id is not null and public.has_org_role(org_id, array['owner','admin']))
  or auth.role() = 'service_role'
);

-- =============== METRICS SNAPSHOTS =================
create table if not exists public.social_account_metrics (
  account_id uuid primary key references public.social_accounts(id) on delete cascade,
  day date not null,
  metrics jsonb not null,       -- followers, views, likes, etc.
  created_at timestamptz default now()
);
-- allow multiple days:
-- allow multiple days: switch PK from (account_id) → (account_id, day)
do $$
begin
  if exists (
    select 1 from information_schema.tables
    where table_schema='public' and table_name='social_account_metrics'
  ) then
    -- drop old PK if present
    begin
      alter table public.social_account_metrics
        drop constraint if exists social_account_metrics_pkey;
    exception when undefined_table then
      null;
    end;

    -- add composite PK only if none exists
    if not exists (
      select 1
      from information_schema.table_constraints
      where table_schema='public'
        and table_name='social_account_metrics'
        and constraint_type='PRIMARY KEY'
    ) then
      alter table public.social_account_metrics
        add primary key (account_id, day);
    end if;
  end if;
end$$;


alter table public.social_account_metrics enable row level security;
drop policy if exists "sam_member_read" on public.social_account_metrics;
create policy "sam_member_read" on public.social_account_metrics
for select using (
  exists (select 1 from public.social_accounts sa
          join public.org_members m on m.org_id=sa.org_id and m.user_id=auth.uid()
          where sa.id = social_account_metrics.account_id)
);
drop policy if exists "sam_service_write" on public.social_account_metrics;
create policy "sam_service_write" on public.social_account_metrics
for all using (auth.role() = 'service_role') with check (auth.role() = 'service_role');

-- =============== INDEXES =================
create index if not exists idx_campaigns_org on public.campaigns(org_id);
create index if not exists idx_campaign_posts_campaign on public.campaign_posts(campaign_id);
create index if not exists idx_content_templates_org on public.content_templates(org_id);
create index if not exists idx_ai_runs_org_created on public.ai_runs(org_id, created_at desc);
create index if not exists idx_approvals_org_status on public.approvals(org_id, status);
create index if not exists idx_comments_object on public.comments(object_type, object_id);
create index if not exists idx_notifications_user on public.notifications(user_id, created_at desc);
create index if not exists idx_webhook_endpoints_org on public.webhook_endpoints(org_id);
create index if not exists idx_webhook_deliveries_org on public.webhook_deliveries(org_id, created_at desc);
create index if not exists idx_integrations_org on public.integrations(org_id, provider);
create index if not exists idx_api_keys_org on public.org_api_keys(org_id);
create index if not exists idx_feature_assignments_org on public.feature_assignments(org_id);
create index if not exists idx_tags_org on public.tags(org_id);
create index if not exists idx_asset_versions_asset on public.asset_versions(asset_id, version desc);
create index if not exists idx_usage_org_metric on public.org_usage(org_id, metric, period_start);
create index if not exists idx_scheduler_org_runat on public.scheduled_jobs(org_id, run_at, status);
create index if not exists idx_localizations_key on public.localizations(org_id, object_type, object_id, lang_code);
create index if not exists idx_support_tickets_org on public.support_tickets(org_id, status);
create index if not exists idx_erasure_user on public.data_erasure_requests(user_id);
