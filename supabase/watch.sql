-- =====================================================================
-- Peasily Watch · its own database (the Watch Supabase project, NOT production)
-- Run once in the Watch project's SQL Editor (Manish), then re-run safely
-- after any update: everything here can run again without harm.
--
-- How it works: every minute the Watch database itself (pg_cron) reads
-- Peasily's health, so alerts keep going even if the Watch website is down.
--   1. watch.collect()  asks production for watch.snapshot() through dblink
--      (login peasily_watch: it can do nothing else), asks the website's
--      /api/health, and asks GitHub how the last backup and test runs went.
--   2. watch.evaluate() turns the numbers into checks: ok, early warning or
--      critical, and opens or closes alerts (one row per problem).
--   3. watch.notify()   sends Telegram (repeated every repeat_minutes for a
--      critical alert until someone presses "Seen" on the wall screen) and
--      email, through pg_net.
-- Production keys live ONLY in the Vault of this project, entered by Sandeep
-- (see the guide). Nothing here holds a password.
-- =====================================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;
create extension if not exists dblink with schema extensions;
create extension if not exists supabase_vault;

create schema if not exists watch;
revoke all on schema watch from public, anon, authenticated;

-- one row a minute: everything production told us
create table if not exists watch.snapshots (
  id     bigint generated always as identity primary key,
  at     timestamptz not null default now(),
  ok     boolean not null,            -- could we read production at all?
  data   jsonb,
  error  text
);
create index if not exists snapshots_at on watch.snapshots (at desc);

-- the outside checks (website, GitHub) sent through pg_net, and their answers
create table if not exists watch.probes (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  kind        text not null check (kind in ('health', 'backup', 'tests')),
  request_id  bigint,
  status      int,
  ms          int,
  body        jsonb,
  done        boolean not null default false
);
create index if not exists probes_kind_at on watch.probes (kind, at desc);

-- the state of every check now (one row per check)
create table if not exists watch.checks (
  key         text primary key,         -- also the runbook's file name
  title       text not null,
  level       text not null default 'ok' check (level in ('ok', 'early warning', 'critical', 'unknown')),
  detail      text,
  since       timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- an alert: opened when a check leaves ok, closed when it is ok again
create table if not exists watch.alerts (
  id            bigint generated always as identity primary key,
  check_key     text not null references watch.checks (key),
  level         text not null,
  detail        text,
  opened_at     timestamptz not null default now(),
  seen_at       timestamptz,
  seen_by       text,
  closed_at     timestamptz,
  last_sent_at  timestamptz,
  sends         int not null default 0
);
create index if not exists alerts_open on watch.alerts (check_key) where closed_at is null;
alter table watch.alerts add column if not exists fine_told_at timestamptz;  -- v3: "Fine again" sent

-- v3 · how long a background job may go without a run, from its schedule
-- (minute hour day-of-month month weekday): a day of the month or a month set
-- = monthly (32 days); a weekday set = weekly (8 days); otherwise daily or more
-- often (26 hours).
create or replace function watch.job_gap(p_schedule text) returns interval
language sql immutable set search_path = '' as $$
  select case when f[3] is distinct from '*' or f[4] is distinct from '*' then interval '32 days'
              when f[5] is distinct from '*' then interval '8 days'
              else interval '26 hours' end
    from (select regexp_split_to_array(btrim(coalesce(p_schedule, '')), '\s+') as f) x
$$;

-- small settings (no secrets): where to look and whom to tell
create table if not exists watch.settings (
  key    text primary key,
  value  text not null
);
insert into watch.settings (key, value) values
  ('health_url', 'https://app.hawksdynamics.com/api/health'),
  ('github_repo', 'HawksSandeep/hawks-dynamics-Prod'),
  ('email_to', 'support@peasily.com'),
  ('email_from', 'Peasily Watch <watch@peasily.com>'),
  ('repeat_minutes', '2'),
  ('wall_url', 'https://watch.peasily.com')
on conflict (key) do nothing;

do $$
declare t text;
begin
  foreach t in array array['snapshots', 'probes', 'checks', 'alerts', 'settings'] loop
    execute format('alter table watch.%I enable row level security', t);
    execute format('revoke all on watch.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- a secret from this project's Vault (null when Sandeep has not set it yet)
create or replace function watch.secret(p_name text) returns text
language sql stable security definer set search_path = '' as $$
  select decrypted_secret from vault.decrypted_secrets where name = p_name limit 1
$$;
create or replace function watch.setting(p_key text) returns text
language sql stable set search_path = '' as $$ select value from watch.settings where key = p_key $$;

-- ---------------------------------------------------------------------
-- 1. collect
-- ---------------------------------------------------------------------
create or replace function watch.collect() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_url  text := watch.secret('prod_watch_url');
  v_gh   text := watch.secret('github_token');
  v_json text;
  h      jsonb;
begin
  -- production's own health, read only (5 second limit on that login)
  if v_url is null then
    insert into watch.snapshots (ok, error) values (false, 'prod_watch_url is not set in the Vault yet');
  else
    begin
      select j into v_json from extensions.dblink(v_url, 'select watch.snapshot()::text') as t(j text);
      insert into watch.snapshots (ok, data) values (true, v_json::jsonb);
    exception when others then
      insert into watch.snapshots (ok, error) values (false, left(sqlerrm, 300));
    end;
  end if;

  -- the answers to last minute's outside checks
  update watch.probes p
     set status = r.status_code, done = true,
         ms = greatest(0, extract(epoch from (r.created - p.at)) * 1000)::int,
         body = case when r.content is not null and left(ltrim(r.content), 1) in ('{', '[') then r.content::jsonb end
    from net._http_response r
   where r.id = p.request_id and not p.done;
  update watch.probes set done = true, status = coalesce(status, 0) where not done and at < now() - interval '2 minutes';

  -- the website, every minute
  insert into watch.probes (kind, request_id)
  values ('health', net.http_get(url := watch.setting('health_url'), timeout_milliseconds := 10000));

  -- GitHub, every 10 minutes: the last nightly backup and the last test run
  if v_gh is not null and extract(minute from now())::int % 10 = 0 then
    h := jsonb_build_object('Authorization', 'Bearer ' || v_gh, 'Accept', 'application/vnd.github+json', 'User-Agent', 'peasily-watch');
    insert into watch.probes (kind, request_id) values
      ('backup', net.http_get(url := 'https://api.github.com/repos/' || watch.setting('github_repo') || '/actions/workflows/nightly-backup.yml/runs?per_page=1&branch=main', headers := h, timeout_milliseconds := 10000)),
      ('tests',  net.http_get(url := 'https://api.github.com/repos/' || watch.setting('github_repo') || '/actions/workflows/tests.yml/runs?per_page=1&branch=main', headers := h, timeout_milliseconds := 10000));
  end if;

  -- keep 14 days of Watch's own history
  delete from watch.snapshots where at < now() - interval '14 days';
  delete from watch.probes where at < now() - interval '14 days';
end $$;

-- ---------------------------------------------------------------------
-- 2. evaluate
-- ---------------------------------------------------------------------
create or replace function watch.set_check(p_key text, p_title text, p_level text, p_detail text) returns void
language plpgsql security definer set search_path = '' as $$
declare old text;
begin
  select level into old from watch.checks where key = p_key;
  insert into watch.checks (key, title, level, detail) values (p_key, p_title, p_level, p_detail)
  on conflict (key) do update set title = excluded.title, level = excluded.level, detail = excluded.detail, updated_at = now(),
     since = case when watch.checks.level = excluded.level then watch.checks.since else now() end;
  if p_level in ('early warning', 'critical') then
    if exists (select 1 from watch.alerts where check_key = p_key and closed_at is null) then
      -- a warning that becomes critical is sent again at once
      update watch.alerts set detail = p_detail,
             level = p_level, last_sent_at = case when level <> p_level and p_level = 'critical' then null else last_sent_at end
       where check_key = p_key and closed_at is null;
    else
      insert into watch.alerts (check_key, level, detail) values (p_key, p_level, p_detail);
    end if;
  elsif p_level = 'ok' then
    update watch.alerts set closed_at = now(), last_sent_at = null where check_key = p_key and closed_at is null;
  end if;
end $$;

create or replace function watch.evaluate() returns void
language plpgsql security definer set search_path = '' as $$
declare
  s     jsonb;
  prev  jsonb;
  c     jsonb;
  q     jsonb;
  j     jsonb;
  n     int;
  v_bad int;
  v_t   text;
  v_t2  text;
  v_lvl text;
  b     jsonb;
begin
  -- could we read production? (3 minutes in a row: critical)
  select count(*) into v_bad from (select ok from watch.snapshots order by at desc limit 3) x where not ok;
  perform watch.set_check('watch-cannot-read', 'Watch can read the Peasily database',
    case when v_bad >= 3 then 'critical' when v_bad >= 1 then 'early warning' else 'ok' end,
    case when v_bad = 0 then 'reading every minute' else (select error from watch.snapshots where not ok order by at desc limit 1) end);

  select data into s from watch.snapshots where ok order by at desc limit 1;
  select data into prev from watch.snapshots where ok and at < now() - interval '50 seconds' order by at desc limit 1;
  if s is not null then
    c := s -> 'connections';
    v_lvl := case when (c ->> 'total')::numeric >= 0.9 * (c ->> 'max')::numeric then 'critical'
                  when (c ->> 'total')::numeric >= 0.8 * (c ->> 'max')::numeric then 'early warning' else 'ok' end;
    perform watch.set_check('db-connections', 'Database connections', v_lvl, (c ->> 'total') || ' of ' || (c ->> 'max') || ' in use');

    select coalesce(max((x ->> 'waiting_s')::int), 0) into n from jsonb_array_elements(coalesce(s -> 'blocked', '[]')) x;
    perform watch.set_check('db-blocking', 'Blocked work in the database',
      case when n >= 120 then 'critical' when n >= 30 then 'early warning' else 'ok' end,
      case when n > 0 then jsonb_array_length(s -> 'blocked') || ' waiting, longest ' || n || ' seconds' else 'none' end);

    perform watch.set_check('db-long-query', 'Long-running work',
      case when (c ->> 'longest_s')::numeric >= 120 then 'critical' when (c ->> 'running_over_30_s')::int > 0 then 'early warning' else 'ok' end,
      'longest ' || (c ->> 'longest_s') || ' seconds');

    perform watch.set_check('db-open-change', 'Sessions left open inside a change',
      case when (c ->> 'open_change_over_5_min')::int > 0 then 'early warning' else 'ok' end,
      (c ->> 'open_change_over_5_min') || ' open over 5 minutes');

    if prev is not null then
      n := coalesce((s -> 'database' ->> 'deadlocks_total')::int, 0) - coalesce((prev -> 'database' ->> 'deadlocks_total')::int, 0);
      perform watch.set_check('db-deadlock', 'Deadlocks', case when n > 0 then 'early warning' else 'ok' end, n || ' in the last minute');
    end if;

    q := s -> 'queues';
    perform watch.set_check('email-slow', 'Emails waiting',
      case when (q -> 'email' ->> 'oldest_s')::int >= 1800 or (q -> 'email' ->> 'stuck_sending')::int > 0 then 'critical'
           when (q -> 'email' ->> 'oldest_s')::int >= 300 or (q -> 'email' ->> 'waiting')::int > 25 then 'early warning' else 'ok' end,
      (q -> 'email' ->> 'waiting') || ' waiting, oldest ' || (q -> 'email' ->> 'oldest_s') || ' seconds');
    perform watch.set_check('email-failed', 'Emails that failed',
      case when (q -> 'email' ->> 'failed_last_hour')::int > 0 then 'early warning' else 'ok' end,
      (q -> 'email' ->> 'failed_last_hour') || ' in the last hour');
    perform watch.set_check('telegram-stuck', 'Telegram messages waiting',
      case when (q -> 'telegram' ->> 'oldest_s')::int >= 600 then 'critical' when (q -> 'telegram' ->> 'oldest_s')::int >= 180 then 'early warning' else 'ok' end,
      (q -> 'telegram' ->> 'waiting') || ' waiting, oldest ' || (q -> 'telegram' ->> 'oldest_s') || ' seconds');
    perform watch.set_check('phone-alerts-stuck', 'Phone app alerts waiting',
      case when (q -> 'phone' ->> 'oldest_s')::int >= 600 then 'critical' when (q -> 'phone' ->> 'oldest_s')::int >= 180 then 'early warning' else 'ok' end,
      (q -> 'phone' ->> 'waiting') || ' waiting, oldest ' || (q -> 'phone' ->> 'oldest_s') || ' seconds');

    -- background jobs (only where production reports them)
    if s ? 'jobs' then
      select string_agg(x ->> 'job', ', ') into v_t from jsonb_array_elements(s -> 'jobs') x
       where (x ->> 'active')::boolean and x ->> 'last_status' = 'failed';
      perform watch.set_check('job-failed', 'Background jobs', case when v_t is null then 'ok' else 'critical' end, coalesce('failed: ' || v_t, 'all ran'));
      -- v3 (29 Nov 2026): the allowed gap follows each job's own schedule. Production
      -- only reports about the last 29 hours of runs, so a weekly or monthly job
      -- (hawks-sb-invoices runs on the 1st) usually shows no last run: that is not
      -- "missed". Daily and more often: no run in 26 hours is missed, as before.
      select string_agg(x ->> 'job', ', ') into v_t from jsonb_array_elements(s -> 'jobs') x
       where (x ->> 'active')::boolean and watch.job_gap(x ->> 'schedule') = interval '26 hours'
         and (x ->> 'last_start' is null or (x ->> 'last_start')::timestamptz < now() - interval '26 hours');
      select string_agg(x ->> 'job', ', ') into v_t2 from jsonb_array_elements(s -> 'jobs') x
       where (x ->> 'active')::boolean and watch.job_gap(x ->> 'schedule') > interval '26 hours'
         and (x ->> 'last_start')::timestamptz < now() - watch.job_gap(x ->> 'schedule');
      v_t := nullif(concat_ws(', ', v_t, v_t2), '');
      perform watch.set_check('job-missed', 'Background jobs on time', case when v_t is null then 'ok' else 'early warning' end, coalesce('late: ' || v_t, 'all on time'));
    end if;
  end if;

  -- the website: 2 of the last 3 checks failed is down; slow over 2 seconds
  select count(*) filter (where status is distinct from 200), coalesce(avg(ms), 0)::int into v_bad, n
    from (select status, ms from watch.probes where kind = 'health' and done order by at desc limit 3) x;
  perform watch.set_check('website-down', 'app.hawksdynamics.com answers',
    case when not exists (select 1 from watch.probes where kind = 'health' and done) then 'unknown'
         when v_bad >= 2 then 'critical' when v_bad = 1 then 'early warning' else 'ok' end,
    case when v_bad = 0 then 'answering' else v_bad || ' of the last 3 checks failed' end);
  perform watch.set_check('website-slow', 'Website speed', case when n > 2000 then 'early warning' else 'ok' end, n || ' ms on average');

  -- the nightly backup: the last run must be a success and less than 26 hours old
  select body -> 'workflow_runs' -> 0 into b from watch.probes where kind = 'backup' and done and status = 200 order by at desc limit 1;
  if b is not null then
    perform watch.set_check('db-backup', 'Nightly backup',
      case when b ->> 'conclusion' = 'success' and (b ->> 'created_at')::timestamptz > now() - interval '26 hours' then 'ok'
           when b ->> 'status' in ('queued', 'in_progress') then 'ok' else 'critical' end,
      'last run ' || coalesce(b ->> 'conclusion', b ->> 'status') || ' at ' || to_char((b ->> 'created_at')::timestamptz at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'));
  elsif watch.secret('github_token') is null then
    perform watch.set_check('db-backup', 'Nightly backup', 'unknown', 'github_token is not set in the Vault yet');
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 3. notify
-- ---------------------------------------------------------------------
create or replace function watch.notify() returns void
language plpgsql security definer set search_path = '' as $$
declare
  a        record;
  v_bot    text := watch.secret('telegram_bot_token');
  v_chat   text := watch.secret('telegram_chat_id');
  v_mail   text := watch.secret('resend_api_key');
  v_every  int  := coalesce(watch.setting('repeat_minutes')::int, 2);
  v_text   text;
begin
  for a in
    select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
     where al.closed_at is null and (
           al.last_sent_at is null
        or (al.level = 'critical' and al.seen_at is null and al.last_sent_at < now() - make_interval(mins => v_every)))
  loop
    v_text := case when a.level = 'critical' then '🔴 CRITICAL' else '🟡 Early warning' end || ' · ' || a.title || E'\n' || coalesce(a.detail, '')
              || E'\nRunbook: ' || watch.setting('wall_url') || '/runbook/' || a.check_key
              || case when a.sends > 0 then E'\n(repeat ' || (a.sends + 1) || ' · press Seen on the wall screen to stop)' else '' end;
    if v_bot is not null and v_chat is not null then
      perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/sendMessage',
        body := jsonb_build_object('chat_id', v_chat, 'text', v_text, 'disable_web_page_preview', true));
    end if;
    -- email once per alert (not on every repeat)
    if v_mail is not null and a.sends = 0 then
      perform net.http_post(url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || v_mail, 'Content-Type', 'application/json'),
        body := jsonb_build_object('from', watch.setting('email_from'), 'to', jsonb_build_array(watch.setting('email_to')),
                                   'subject', 'Peasily Watch: ' || a.title || ' (' || a.level || ')', 'text', v_text));
    end if;
    update watch.alerts set last_sent_at = now(), sends = sends + 1 where id = a.id;
  end loop;
  -- tell once when a critical alert is over
  for a in select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
            -- v3: told once, marked in its own column (an alert someone pressed Seen on kept
            -- its seen_by, so it was told "Fine again" twice)
            where al.closed_at > now() - interval '70 seconds' and al.level = 'critical' and al.sends > 0
              and al.fine_told_at is null and al.seen_by is distinct from 'closed-told'
  loop
    if v_bot is not null and v_chat is not null then
      perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/sendMessage',
        body := jsonb_build_object('chat_id', v_chat, 'text', '🟢 Fine again · ' || a.title));
    end if;
    update watch.alerts set fine_told_at = now(), seen_by = coalesce(seen_by, 'closed-told') where id = a.id;
  end loop;
end $$;

-- the wall screen presses "Seen": stops the repeats (the alert stays open until fixed)
create or replace function watch.seen(p_id bigint, p_by text) returns void
language sql security definer set search_path = '' as $$
  update watch.alerts set seen_at = now(), seen_by = left(p_by, 60) where id = p_id and seen_at is null
$$;

-- one call for the wall screen
create or replace function watch.wall() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'now', now(),
    'snapshot', (select jsonb_build_object('at', at, 'ok', ok, 'data', data, 'error', error) from watch.snapshots order by at desc limit 1),
    'health', (select coalesce(jsonb_agg(jsonb_build_object('at', at, 'status', status, 'ms', ms) order by at), '[]')
                 from (select at, status, ms from watch.probes where kind = 'health' and done order by at desc limit 60) x),
    'connections', (select coalesce(jsonb_agg(jsonb_build_object('at', at, 'n', (data -> 'connections' ->> 'total')::int) order by at), '[]')
                      from (select at, data from watch.snapshots where ok order by at desc limit 60) x),
    'checks', (select coalesce(jsonb_agg(to_jsonb(c) order by case c.level when 'critical' then 0 when 'early warning' then 1 when 'unknown' then 2 else 3 end, c.title), '[]') from watch.checks c),
    'alerts', (select coalesce(jsonb_agg(to_jsonb(a) order by a.opened_at desc), '[]')
                 from (select * from watch.alerts where closed_at is null or closed_at > now() - interval '24 hours' order by opened_at desc limit 30) a)
  )
$$;

create or replace function watch.tick() returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform watch.collect();
  perform watch.evaluate();
  perform watch.notify();
end $$;

revoke execute on all functions in schema watch from public, anon, authenticated;
grant usage on schema watch to service_role;
grant execute on function watch.wall(), watch.seen(bigint, text) to service_role;

-- every minute (re-running this file keeps one job)
select cron.unschedule(jobid) from cron.job where jobname = 'peasily-watch-tick';
select cron.schedule('peasily-watch-tick', '* * * * *', $$select watch.tick()$$);

-- =====================================================================
-- Version 2 · alert history, settings page, reminders, daily "alive"
-- (safe to re-run; always keep this section at the END of the file)
-- =====================================================================
alter table watch.alerts add column if not exists reminded_at timestamptz;

insert into watch.settings (key, value) values
  ('remind_seen_hours', '4'),   -- remind about a seen but unfixed critical alert (0 = off)
  ('alive_daily', 'on'),        -- one "Watch is alive" message a day
  ('alive_hour', '9'),          -- India time, 0 to 23
  ('alive_sent_on', '')         -- the date it was last sent (Watch fills this)
on conflict (key) do nothing;

-- who changed which setting from the wall, and when
create table if not exists watch.setting_changes (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  key         text not null,
  old_value   text,
  new_value   text not null,
  changed_by  text not null
);
alter table watch.setting_changes enable row level security;
revoke all on watch.setting_changes from public, anon, authenticated;

-- one Telegram message (nothing happens until the bot and chat are in the Vault)
create or replace function watch.telegram(p_text text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_bot  text := watch.secret('telegram_bot_token');
  v_chat text := watch.secret('telegram_chat_id');
begin
  if v_bot is not null and v_chat is not null then
    perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/sendMessage',
      body := jsonb_build_object('chat_id', v_chat, 'text', p_text, 'disable_web_page_preview', true));
  end if;
end $$;

-- every minute: reminders for seen-but-unfixed alerts, and the daily "alive" message
create or replace function watch.extras() returns void
language plpgsql security definer set search_path = '' as $$
declare
  a        record;
  v_hours  int := coalesce(nullif(watch.setting('remind_seen_hours'), '')::int, 0);
  v_local  timestamp := now() at time zone 'Asia/Kolkata';
  v_open   int;
  v_crit   int;
  v_last   timestamptz;
begin
  if v_hours > 0 then
    for a in select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
              where al.closed_at is null and al.level = 'critical' and al.seen_at is not null
                and coalesce(al.reminded_at, al.seen_at) < now() - make_interval(hours => v_hours)
    loop
      perform watch.telegram('⏰ Still not fixed · ' || a.title || E'\n' || coalesce(a.detail, '')
        || E'\nSeen by ' || coalesce(a.seen_by, 'someone') || ' ' || floor(extract(epoch from now() - a.seen_at) / 3600)::int || ' h ago'
        || E'\nRunbook: ' || watch.setting('wall_url') || '/runbook/' || a.check_key);
      update watch.alerts set reminded_at = now() where id = a.id;
    end loop;
  end if;

  if watch.setting('alive_daily') = 'on'
     and extract(hour from v_local)::int = coalesce(nullif(watch.setting('alive_hour'), '')::int, 9)
     and coalesce(watch.setting('alive_sent_on'), '') <> to_char(v_local, 'YYYY-MM-DD') then
    select count(*), count(*) filter (where level = 'critical') into v_open, v_crit from watch.alerts where closed_at is null;
    select max(at) into v_last from watch.snapshots where ok;
    perform watch.telegram(
      case when v_open = 0 then '🟢 Watch is alive · all checks fine'
           else '🟢 Watch is alive · ' || v_open || ' open (' || v_crit || ' critical)' end
      || E'\nLast reading of production: ' || coalesce(to_char(v_last at time zone 'Asia/Kolkata', 'DD Mon, HH12:MI am'), 'none yet')
      || E'\nWall: ' || watch.setting('wall_url'));
    update watch.settings set value = to_char(v_local, 'YYYY-MM-DD') where key = 'alive_sent_on';
  end if;
end $$;

-- the History page: alerts of the last p_days days (1 to 90) plus every open one
create or replace function watch.history(p_days int default 30) returns jsonb
language sql stable security definer set search_path = '' as $$
  with d as (select least(greatest(coalesce(p_days, 30), 1), 90) as n)
  select jsonb_build_object(
    'now', now(),
    'days', (select n from d),
    'alerts', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', a.id, 'check_key', a.check_key, 'title', coalesce(c.title, a.check_key), 'level', a.level,
               'detail', a.detail, 'opened_at', a.opened_at, 'seen_at', a.seen_at,
               'seen_by', case when a.seen_by = 'closed-told' then null else a.seen_by end,
               'closed_at', a.closed_at, 'sends', a.sends) order by a.opened_at desc)
        from (select * from watch.alerts
               where closed_at is null or opened_at > now() - make_interval(days => (select n from d))
               order by opened_at desc limit 300) a
        left join watch.checks c on c.key = a.check_key), '[]'::jsonb)
  )
$$;

-- the Settings page: the values, which outside services are connected (yes/no only), recent changes
create or replace function watch.get_settings() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'values', (select jsonb_object_agg(key, value) from watch.settings
                where key in ('repeat_minutes', 'remind_seen_hours', 'alive_daily', 'alive_hour',
                              'email_to', 'email_from', 'health_url', 'github_repo', 'wall_url')),
    'connected', jsonb_build_object(
      'telegram',   watch.secret('telegram_bot_token') is not null and watch.secret('telegram_chat_id') is not null,
      'email',      watch.secret('resend_api_key') is not null,
      'production', watch.secret('prod_watch_url') is not null,
      'github',     watch.secret('github_token') is not null),
    'changes', coalesce((select jsonb_agg(to_jsonb(x) order by x.at desc)
                           from (select at, key, old_value, new_value, changed_by from watch.setting_changes
                                  order by at desc limit 10) x), '[]'::jsonb)
  )
$$;

-- the Settings page saves one value; only these four can be changed from the wall
create or replace function watch.set_setting(p_key text, p_value text, p_by text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_old text;
  v_val text := btrim(coalesce(p_value, ''));
begin
  if p_key = 'repeat_minutes' then
    if v_val not in ('2', '5', '10', '15', '30') then raise exception 'Repeat must be 2, 5, 10, 15 or 30 minutes'; end if;
  elsif p_key = 'remind_seen_hours' then
    if v_val not in ('0', '2', '4', '8', '12') then raise exception 'Reminder must be off, 2, 4, 8 or 12 hours'; end if;
  elsif p_key = 'alive_daily' then
    if v_val not in ('on', 'off') then raise exception 'Daily message must be on or off'; end if;
  elsif p_key = 'alive_hour' then
    if v_val !~ '^[0-9]{1,2}$' or v_val::int > 23 then raise exception 'Daily message hour must be 0 to 23'; end if;
  else
    raise exception 'This setting cannot be changed from the wall';
  end if;
  select value into v_old from watch.settings where key = p_key;
  if v_old is distinct from v_val then
    insert into watch.settings (key, value) values (p_key, v_val) on conflict (key) do update set value = excluded.value;
    insert into watch.setting_changes (key, old_value, new_value, changed_by)
      values (p_key, v_old, v_val, left(coalesce(nullif(btrim(p_by), ''), 'unknown'), 60));
  end if;
end $$;

-- only the website's secret key may call the new pages' functions (never anon)
revoke execute on function watch.telegram(text), watch.extras(), watch.history(int), watch.get_settings(),
  watch.set_setting(text, text, text) from public, anon, authenticated;
grant execute on function watch.history(int), watch.get_settings(), watch.set_setting(text, text, text) to service_role;

-- every minute, as its own job (re-running this file keeps one job)
select cron.unschedule(jobid) from cron.job where jobname = 'peasily-watch-extras';
select cron.schedule('peasily-watch-extras', '* * * * *', $$select watch.extras()$$);

-- let the website's Data API see the new functions straight away
notify pgrst, 'reload schema';

-- =====================================================================
-- Version 4 (w002, 29 Nov 2026) · the Watch 0 wall, on call and the climb,
-- "I am on it" in Telegram, limits and expiry dates, deliveries and quiet time.
-- Safe to re-run; always keep this section at the END of the file.
-- =====================================================================
alter table watch.probes drop constraint if exists probes_kind_check;
alter table watch.probes add constraint probes_kind_check
  check (kind in ('health', 'backup', 'tests', 'tg', 'commits', 'artifacts', 'domain'));
alter table watch.probes add column if not exists headers jsonb;   -- GitHub tells the key's expiry date here
alter table watch.probes add column if not exists label text;      -- the domain checked; 'read' for a handled Telegram answer
alter table watch.alerts add column if not exists climbed_at timestamptz;

insert into watch.settings (key, value) values
  ('oncall_people', 'Manish,Sandeep,Rakesh'),
  ('climb_minutes', '15'),        -- nobody took a critical alert: tell the backup person
  ('quiet_minutes', '15'),        -- after a delivery reaches GitHub, new alerts wait this long
  ('quiet_until', ''),
  ('last_commit', ''),
  ('tg_offset', '0'),
  ('github_storage_mb', '500'),   -- GitHub's free storage for backups
  ('db_disk_gb', '8'),            -- production database disk included in the plan
  ('resend_day_limit', '100'),    -- email service free plan
  ('resend_month_limit', '3000'),
  ('domains', 'hawksdynamics.com,peasily.com')
on conflict (key) do nothing;
-- the wall's real address until watch.peasily.com is set up (runbook buttons in Telegram open it)
update watch.settings set value = 'https://peasily-watch.vercel.app' where key = 'wall_url' and value = 'https://watch.peasily.com';

-- who is on call: one row a weekday (India time), day 8 AM to 10 PM, night 10 PM to 8 AM
create table if not exists watch.oncall (
  day           int primary key check (day between 1 and 7),   -- 1 Monday ... 7 Sunday
  day_person    text not null,
  night_person  text not null,
  backup        text not null
);
insert into watch.oncall (day, day_person, night_person, backup) values
  (1, 'Manish', 'Sandeep', 'Rakesh'), (2, 'Manish', 'Sandeep', 'Rakesh'), (3, 'Manish', 'Sandeep', 'Rakesh'),
  (4, 'Manish', 'Sandeep', 'Rakesh'), (5, 'Manish', 'Sandeep', 'Rakesh'), (6, 'Manish', 'Sandeep', 'Rakesh'),
  (7, 'Sandeep', 'Manish', 'Rakesh')
on conflict (day) do nothing;

-- the Today timeline: deliveries, backups, who took which alert
create table if not exists watch.events (
  id    bigint generated always as identity primary key,
  at    timestamptz not null default now(),
  kind  text not null,
  text  text not null,
  ref   text unique
);
create index if not exists events_at on watch.events (at desc);

do $$
declare t text;
begin
  foreach t in array array['oncall', 'events'] loop
    execute format('alter table watch.%I enable row level security', t);
    execute format('revoke all on watch.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- who is on call right now, and until when
create or replace function watch.oncall_now() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  lt  timestamp := now() at time zone 'Asia/Kolkata';
  d   int := extract(isodow from lt)::int;
  h   int := extract(hour from lt)::int;
  r   watch.oncall;
begin
  if h >= 8 and h < 22 then
    select * into r from watch.oncall where day = d;
    return jsonb_build_object('person', r.day_person, 'backup', r.backup, 'until', '10:00 PM', 'next', r.night_person);
  elsif h >= 22 then
    select * into r from watch.oncall where day = d;
    return jsonb_build_object('person', r.night_person, 'backup', r.backup, 'until', '8:00 AM',
                              'next', (select day_person from watch.oncall where day = d % 7 + 1));
  else
    select * into r from watch.oncall where day = (d + 5) % 7 + 1;   -- yesterday's night
    return jsonb_build_object('person', r.night_person, 'backup', r.backup, 'until', '8:00 AM',
                              'next', (select day_person from watch.oncall where day = d));
  end if;
end $$;

-- the Alerts and on call page changes one weekday; names must be on the people list
create or replace function watch.set_oncall(p_day int, p_day_person text, p_night text, p_backup text, p_by text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  ppl  text[] := string_to_array(watch.setting('oncall_people'), ',');
  v_old text;
begin
  if p_day not between 1 and 7 then raise exception 'Day must be 1 to 7'; end if;
  if not (btrim(p_day_person) = any (ppl) and btrim(p_night) = any (ppl) and btrim(p_backup) = any (ppl)) then
    raise exception 'Choose people from the on-call list';
  end if;
  select day_person || ' / ' || night_person || ' / ' || backup into v_old from watch.oncall where day = p_day;
  update watch.oncall set day_person = btrim(p_day_person), night_person = btrim(p_night), backup = btrim(p_backup) where day = p_day;
  if v_old is distinct from btrim(p_day_person) || ' / ' || btrim(p_night) || ' / ' || btrim(p_backup) then
    insert into watch.setting_changes (key, old_value, new_value, changed_by)
      values ('on call, day ' || p_day, v_old, btrim(p_day_person) || ' / ' || btrim(p_night) || ' / ' || btrim(p_backup),
              left(coalesce(nullif(btrim(p_by), ''), 'unknown'), 60));
  end if;
end $$;

-- one Telegram message, with optional buttons
create or replace function watch.tg_send(p_text text, p_markup jsonb default null) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_bot  text := watch.secret('telegram_bot_token');
  v_chat text := watch.secret('telegram_chat_id');
begin
  if v_bot is null or v_chat is null then return; end if;
  perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/sendMessage',
    body := jsonb_build_object('chat_id', v_chat, 'text', p_text, 'disable_web_page_preview', true)
            || case when p_markup is null then '{}'::jsonb else jsonb_build_object('reply_markup', p_markup) end);
end $$;

-- the buttons under an alert: "I am on it" (answered by watch.tg_poll) and "What to do"
create or replace function watch.alert_buttons(p_id bigint, p_key text) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('inline_keyboard', jsonb_build_array(jsonb_build_array(
           jsonb_build_object('text', 'I am on it', 'callback_data', 'ack:' || p_id),
           jsonb_build_object('text', 'What to do', 'url', watch.setting('wall_url') || '/runbook/' || p_key))))
$$;

-- every minute: read who pressed "I am on it" (Telegram keeps the presses until asked; no web address
-- or extra key is needed), then ask again for the next ones
create or replace function watch.tg_poll() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_bot  text := watch.secret('telegram_bot_token');
  p      watch.probes;
  u      jsonb;
  v_off  bigint := coalesce(nullif(watch.setting('tg_offset'), '')::bigint, 0);
  v_id   bigint;
  v_who  text;
  v_title text;
begin
  if v_bot is null then return; end if;
  select * into p from watch.probes where kind = 'tg' and done and label is null order by at desc limit 1;
  if found then
    update watch.probes set label = 'read' where id = p.id;
    for u in select x from jsonb_array_elements(coalesce(p.body -> 'result', '[]')) x loop
      v_off := greatest(v_off, (u ->> 'update_id')::bigint + 1);
      if u -> 'callback_query' ->> 'data' like 'ack:%' then
        v_id := nullif(substring(u -> 'callback_query' ->> 'data' from 5), '')::bigint;
        v_who := left(btrim(coalesce(u -> 'callback_query' -> 'from' ->> 'first_name', '') || ' '
                            || coalesce(u -> 'callback_query' -> 'from' ->> 'last_name', '')), 60);
        update watch.alerts set seen_at = now(), seen_by = coalesce(nullif(v_who, ''), 'Telegram')
         where id = v_id and seen_at is null and closed_at is null
        returning (select title from watch.checks where key = check_key) into v_title;
        perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/answerCallbackQuery',
          body := jsonb_build_object('callback_query_id', u -> 'callback_query' ->> 'id',
                                     'text', case when v_title is null then 'Already taken or fixed' else 'Thanks, repeats stopped' end));
        if v_title is not null then
          perform watch.tg_send('🙋 ' || coalesce(nullif(v_who, ''), 'Someone') || ' is on it · ' || v_title);
          insert into watch.events (kind, text) values ('taken', coalesce(nullif(v_who, ''), 'Someone') || ' is on it: ' || v_title);
        end if;
      end if;
    end loop;
    update watch.settings set value = v_off::text where key = 'tg_offset';
  end if;
  if not exists (select 1 from watch.probes where kind = 'tg' and not done) then
    insert into watch.probes (kind, request_id) values ('tg',
      net.http_get(url := 'https://api.telegram.org/bot' || v_bot || '/getUpdates',
                   params := jsonb_build_object('offset', v_off::text, 'timeout', '0', 'allowed_updates', '["callback_query"]'),
                   timeout_milliseconds := 10000));
  end if;
end $$;

-- more outside questions: the latest deliveries (every 2 minutes), backup storage (hourly),
-- web address expiry dates (daily), and GitHub's key expiry date (read from its answers)
create or replace function watch.collect_more() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_gh  text := watch.secret('github_token');
  h     jsonb;
  d     text;
  m     int := extract(minute from now())::int;
begin
  update watch.probes p set headers = r.headers
    from net._http_response r
   where r.id = p.request_id and p.kind in ('backup', 'commits') and p.headers is null and p.at > now() - interval '1 hour';
  if v_gh is not null then
    h := jsonb_build_object('Authorization', 'Bearer ' || v_gh, 'Accept', 'application/vnd.github+json', 'User-Agent', 'peasily-watch');
    if m % 2 = 0 then
      insert into watch.probes (kind, request_id) values ('commits',
        net.http_get(url := 'https://api.github.com/repos/' || watch.setting('github_repo') || '/commits?per_page=10&sha=main', headers := h, timeout_milliseconds := 10000));
    end if;
    if m = 5 or not exists (select 1 from watch.probes where kind = 'artifacts' and at > now() - interval '61 minutes') then
      insert into watch.probes (kind, request_id) values ('artifacts',
        net.http_get(url := 'https://api.github.com/repos/' || watch.setting('github_repo') || '/actions/artifacts?per_page=100', headers := h, timeout_milliseconds := 10000));
    end if;
  end if;
  if not exists (select 1 from watch.probes where kind = 'domain' and at > now() - interval '23 hours') then
    foreach d in array string_to_array(watch.setting('domains'), ',') loop
      insert into watch.probes (kind, label, request_id) values ('domain', btrim(d),
        net.http_get(url := 'https://rdap.verisign.com/com/v1/domain/' || btrim(d), timeout_milliseconds := 10000));
    end loop;
  end if;
end $$;

-- the new checks, deliveries on the timeline and the quiet time after a delivery
create or replace function watch.evaluate_more() returns void
language plpgsql security definer set search_path = '' as $$
declare
  s       jsonb := (select data from watch.snapshots where ok order by at desc limit 1);
  b       jsonb;
  c       jsonb;
  v_exp   timestamptz;
  v_days  int;
  v_mb    numeric;
  v_lim   numeric;
  v_t     text;
  v_first text;
  v_quiet int := coalesce(nullif(watch.setting('quiet_minutes'), '')::int, 15);
begin
  -- deliveries: every commit on main (dNNN deliveries) goes on the timeline; a new one starts the quiet time
  select body into b from watch.probes where kind = 'commits' and done and status = 200 order by at desc limit 1;
  if b is not null and jsonb_typeof(b) = 'array' then
    for c in select x from jsonb_array_elements(b) x loop
      insert into watch.events (at, kind, text, ref)
      values ((c -> 'commit' -> 'committer' ->> 'date')::timestamptz, 'delivery',
              left(split_part(c -> 'commit' ->> 'message', E'\n', 1), 140), c ->> 'sha')
      on conflict (ref) do nothing;
    end loop;
    v_first := b -> 0 ->> 'sha';
    if v_first is distinct from nullif(watch.setting('last_commit'), '') then
      update watch.settings set value = v_first where key = 'last_commit';
      if (b -> 0 -> 'commit' -> 'committer' ->> 'date')::timestamptz > now() - make_interval(mins => v_quiet) then
        update watch.settings set value = (now() + make_interval(mins => v_quiet))::text where key = 'quiet_until';
      end if;
    end if;
  end if;

  -- the nightly backup on the timeline
  select body -> 'workflow_runs' -> 0 into b from watch.probes where kind = 'backup' and done and status = 200 order by at desc limit 1;
  if b is not null and b ->> 'conclusion' is not null then
    insert into watch.events (at, kind, text, ref)
    values ((b ->> 'updated_at')::timestamptz, 'backup',
            case when b ->> 'conclusion' = 'success' then 'Nightly backup finished in '
                      || greatest(1, round(extract(epoch from (b ->> 'updated_at')::timestamptz - (b ->> 'run_started_at')::timestamptz) / 60))::int || ' min'
                 else 'Nightly backup ' || (b ->> 'conclusion') end,
            'backup-' || (b ->> 'id'))
    on conflict (ref) do nothing;
  end if;

  -- Watch's GitHub key: the expiry date GitHub sends with every answer
  select coalesce(headers ->> 'github-authentication-token-expiration', headers ->> 'GitHub-Authentication-Token-Expiration') into v_t
    from watch.probes where kind in ('backup', 'commits') and headers is not null order by at desc limit 1;
  if found then
    if v_t is null then
      perform watch.set_check('token-expiry', 'Watch''s GitHub key', 'ok', 'no expiry date');
    else
      begin v_exp := v_t::timestamptz; exception when others then v_exp := null; end;
      if v_exp is not null then
        v_days := floor(extract(epoch from v_exp - now()) / 86400)::int;
        perform watch.set_check('token-expiry', 'Watch''s GitHub key',
          case when v_days <= 3 then 'critical' when v_days <= 30 then 'early warning' else 'ok' end,
          'expires in ' || v_days || ' days, ' || to_char(v_exp at time zone 'Asia/Kolkata', 'DD Mon YYYY'));
      end if;
    end if;
  end if;

  -- GitHub storage used by the kept backups
  select body into b from watch.probes where kind = 'artifacts' and done and status = 200 order by at desc limit 1;
  if b is not null then
    select coalesce(sum((x ->> 'size_in_bytes')::numeric), 0) / 1048576 into v_mb
      from jsonb_array_elements(coalesce(b -> 'artifacts', '[]')) x where not coalesce((x ->> 'expired')::boolean, false);
    v_lim := coalesce(nullif(watch.setting('github_storage_mb'), '')::numeric, 500);
    perform watch.set_check('github-storage', 'GitHub storage for backups',
      case when v_mb >= v_lim * 0.95 then 'critical' when v_mb >= v_lim * 0.8 then 'early warning' else 'ok' end,
      round(v_mb) || ' MB of ' || v_lim || ' MB used (' || round(100 * v_mb / v_lim) || '%)');
  end if;

  -- web address expiry dates (the earliest one)
  select min((e ->> 'eventDate')::timestamptz), string_agg(p.label || ' ' || to_char((e ->> 'eventDate')::timestamptz at time zone 'Asia/Kolkata', 'DD Mon YYYY'), ', ' order by p.label)
    into v_exp, v_t
    from (select distinct on (label) label, body from watch.probes where kind = 'domain' and done and status = 200 order by label, at desc) p
    cross join lateral jsonb_array_elements(coalesce(p.body -> 'events', '[]')) e
   where e ->> 'eventAction' = 'expiration';
  if v_exp is not null then
    v_days := floor(extract(epoch from v_exp - now()) / 86400)::int;
    perform watch.set_check('domain-expiry', 'Web addresses',
      case when v_days <= 7 then 'critical' when v_days <= 30 then 'early warning' else 'ok' end,
      'first expires in ' || v_days || ' days · ' || v_t);
  end if;

  if s is not null then
    -- the email service's limits (from d384 on)
    if s ? 'email_sent' then
      perform watch.set_check('email-quota', 'Email service limits',
        case when (s -> 'email_sent' ->> 'sent_today')::numeric >= watch.setting('resend_day_limit')::numeric
               or (s -> 'email_sent' ->> 'sent_month')::numeric >= watch.setting('resend_month_limit')::numeric then 'critical'
             when (s -> 'email_sent' ->> 'sent_today')::numeric >= 0.8 * watch.setting('resend_day_limit')::numeric
               or (s -> 'email_sent' ->> 'sent_month')::numeric >= 0.8 * watch.setting('resend_month_limit')::numeric then 'early warning'
             else 'ok' end,
        (s -> 'email_sent' ->> 'sent_today') || ' of ' || watch.setting('resend_day_limit') || ' today · '
          || (s -> 'email_sent' ->> 'sent_month') || ' of ' || watch.setting('resend_month_limit') || ' this month');
    end if;
    -- the production database's disk
    if s ? 'database' then
      v_mb := (s -> 'database' ->> 'size_bytes')::numeric / 1073741824;
      v_lim := coalesce(nullif(watch.setting('db_disk_gb'), '')::numeric, 8);
      perform watch.set_check('db-disk', 'Database disk',
        case when v_mb >= v_lim * 0.9 then 'critical' when v_mb >= v_lim * 0.8 then 'early warning' else 'ok' end,
        round(v_mb, 2) || ' GB of ' || v_lim || ' GB (' || round(100 * v_mb / v_lim) || '%)');
    end if;
  end if;

  delete from watch.events where at < now() - interval '14 days';
end $$;

-- the alerts: as before, plus the on-call name, the buttons, the climb and the quiet time
create or replace function watch.notify() returns void
language plpgsql security definer set search_path = '' as $$
declare
  a        record;
  v_mail   text := watch.secret('resend_api_key');
  v_every  int  := coalesce(nullif(watch.setting('repeat_minutes'), '')::int, 2);
  v_climb  int  := coalesce(nullif(watch.setting('climb_minutes'), '')::int, 15);
  v_quiet  timestamptz := nullif(watch.setting('quiet_until'), '')::timestamptz;
  oc       jsonb := watch.oncall_now();
  v_text   text;
begin
  for a in
    select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
     where al.closed_at is null and (
           (al.last_sent_at is null and (v_quiet is null or now() >= v_quiet))
        or (al.level = 'critical' and al.seen_at is null and al.last_sent_at < now() - make_interval(mins => v_every)))
  loop
    v_text := case when a.level = 'critical' then '🔴 CRITICAL' else '🟡 Early warning' end || ' · ' || a.title || E'\n' || coalesce(a.detail, '')
              || E'\nOn call: ' || coalesce(oc ->> 'person', 'nobody set')
              || case when a.sends > 0 then E'\n(repeat ' || (a.sends + 1) || ' · press "I am on it" to stop)' else '' end;
    perform watch.tg_send(v_text, watch.alert_buttons(a.id, a.check_key));
    if v_mail is not null and a.sends = 0 then
      perform net.http_post(url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || v_mail, 'Content-Type', 'application/json'),
        body := jsonb_build_object('from', watch.setting('email_from'), 'to', jsonb_build_array(watch.setting('email_to')),
                                   'subject', 'Peasily Watch: ' || a.title || ' (' || a.level || ')',
                                   'text', v_text || E'\nWhat to do: ' || watch.setting('wall_url') || '/runbook/' || a.check_key));
    end if;
    update watch.alerts set last_sent_at = now(), sends = sends + 1 where id = a.id;
  end loop;

  -- the climb: a critical alert nobody took tells the backup person once
  for a in select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
            where al.closed_at is null and al.level = 'critical' and al.seen_at is null and al.climbed_at is null
              and al.sends > 0 and al.opened_at < now() - make_interval(mins => v_climb)
  loop
    perform watch.tg_send('⬆️ Nobody has taken this for ' || v_climb || ' minutes · ' || a.title || E'\n'
                          || coalesce(oc ->> 'backup', 'Backup') || ', please look. On call: ' || coalesce(oc ->> 'person', '-'),
                          watch.alert_buttons(a.id, a.check_key));
    update watch.alerts set climbed_at = now() where id = a.id;
  end loop;

  -- tell once when a critical alert is over (v3 rule kept)
  for a in select al.*, ck.title from watch.alerts al join watch.checks ck on ck.key = al.check_key
            where al.closed_at > now() - interval '70 seconds' and al.level = 'critical' and al.sends > 0
              and al.fine_told_at is null and al.seen_by is distinct from 'closed-told'
  loop
    perform watch.tg_send('🟢 Fine again · ' || a.title);
    update watch.alerts set fine_told_at = now(), seen_by = coalesce(seen_by, 'closed-told') where id = a.id;
  end loop;
end $$;

-- one call for the Watch 0 wall: everything v1 gave, plus on call, today's timeline and the trends
create or replace function watch.wall() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'now', now(),
    'snapshot', (select jsonb_build_object('at', at, 'ok', ok, 'data', data, 'error', error) from watch.snapshots order by at desc limit 1),
    'health', (select coalesce(jsonb_agg(jsonb_build_object('at', at, 'status', status, 'ms', ms) order by at), '[]')
                 from (select at, status, ms from watch.probes where kind = 'health' and done order by at desc limit 60) x),
    'connections', (select coalesce(jsonb_agg(jsonb_build_object('at', at, 'n', (data -> 'connections' ->> 'total')::int) order by at), '[]')
                      from (select at, data from watch.snapshots where ok order by at desc limit 60) x),
    'checks', (select coalesce(jsonb_agg(to_jsonb(c) order by case c.level when 'critical' then 0 when 'early warning' then 1 when 'unknown' then 2 else 3 end, c.title), '[]') from watch.checks c),
    'alerts', (select coalesce(jsonb_agg(to_jsonb(a) order by a.opened_at desc), '[]')
                 from (select * from watch.alerts where closed_at is null or closed_at > now() - interval '24 hours' order by opened_at desc limit 30) a),
    'oncall', watch.oncall_now(),
    'quiet_until', nullif(watch.setting('quiet_until'), ''),
    'uptime_today', (select round(100.0 * count(*) filter (where status = 200) / nullif(count(*), 0), 1) from watch.probes
                      where kind = 'health' and done and at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'),
    'size_week_ago', (select (data -> 'database' ->> 'size_bytes')::bigint from watch.snapshots
                       where ok and at < now() - interval '7 days' order by at desc limit 1),
    'conn_peak_7d', (select jsonb_build_object('n', (data -> 'connections' ->> 'total')::int, 'at', at) from watch.snapshots
                      where ok and at > now() - interval '7 days' order by (data -> 'connections' ->> 'total')::int desc nulls last limit 1),
    'today', (select coalesce(jsonb_agg(jsonb_build_object('at', at, 'kind', kind, 'text', text) order by at desc), '[]') from (
                select at, kind, text from watch.events
                 where at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'
                union all
                select al.opened_at, 'alert', initcap(al.level) || ': ' || coalesce(c.title, al.check_key) from watch.alerts al
                  left join watch.checks c on c.key = al.check_key
                 where al.opened_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'
                union all
                select al.closed_at, 'fixed', 'Fine again: ' || coalesce(c.title, al.check_key) from watch.alerts al
                  left join watch.checks c on c.key = al.check_key
                 where al.closed_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'
                order by 1 desc limit 14) t),
    'rota', (select coalesce(jsonb_agg(to_jsonb(o) order by o.day), '[]') from watch.oncall o),
    'people', to_jsonb(string_to_array(watch.setting('oncall_people'), ',')),
    'services', (select coalesce(jsonb_object_agg(kind, status), '{}') from (select distinct on (kind) kind, status from watch.probes
                  where done and kind in ('health', 'commits', 'tg', 'domain') order by kind, at desc) x),
    'backup', (select jsonb_build_object('conclusion', r ->> 'conclusion', 'started', r ->> 'run_started_at', 'ended', r ->> 'updated_at')
                 from (select body -> 'workflow_runs' -> 0 as r from watch.probes where kind = 'backup' and done and status = 200 order by at desc limit 1) x)
  )
$$;

create or replace function watch.tick() returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform watch.collect();
  perform watch.collect_more();
  perform watch.evaluate();
  perform watch.evaluate_more();
  perform watch.tg_poll();
  perform watch.notify();
end $$;

revoke all on function watch.oncall_now(), watch.set_oncall(int, text, text, text, text), watch.tg_send(text, jsonb),
  watch.alert_buttons(bigint, text), watch.tg_poll(), watch.collect_more(), watch.evaluate_more() from public, anon, authenticated;
grant execute on function watch.set_oncall(int, text, text, text, text) to service_role;

notify pgrst, 'reload schema';

-- =====================================================================
-- Version 4.1 (w003, 30 Nov 2026) · "I am on it" answered at once by the Watch website
-- (Telegram calls it only when the button is pressed). Safe to re-run; keep at the END.
-- =====================================================================
-- one press of "I am on it": stops the repeats; returns the alert's title, or null if
-- someone already took it or it is fixed
create or replace function watch.telegram_ack(p_id bigint, p_who text) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_title text;
  v_who   text := coalesce(nullif(left(btrim(p_who), 60), ''), 'Telegram');
begin
  update watch.alerts set seen_at = now(), seen_by = v_who
   where id = p_id and seen_at is null and closed_at is null
  returning (select title from watch.checks where key = check_key) into v_title;
  if v_title is not null then
    insert into watch.events (kind, text) values ('taken', v_who || ' is on it: ' || v_title);
  end if;
  return v_title;
end $$;
revoke all on function watch.telegram_ack(bigint, text) from public, anon, authenticated;
grant execute on function watch.telegram_ack(bigint, text) to service_role;

-- the once-a-minute reading stays as a fallback, and stops by itself while the website
-- answers instead: Telegram refuses that reading (409) once its web address is set
create or replace function watch.tg_poll() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_bot   text := watch.secret('telegram_bot_token');
  p       watch.probes;
  u       jsonb;
  v_off   bigint := coalesce(nullif(watch.setting('tg_offset'), '')::bigint, 0);
  v_id    bigint;
  v_who   text;
  v_title text;
begin
  if v_bot is null then return; end if;
  -- the website answers the button: look again only once an hour
  if exists (select 1 from watch.probes where kind = 'tg' and done and status = 409 and at > now() - interval '1 hour') then return; end if;
  select * into p from watch.probes where kind = 'tg' and done and label is null order by at desc limit 1;
  if found then
    update watch.probes set label = 'read' where id = p.id;
    for u in select x from jsonb_array_elements(coalesce(p.body -> 'result', '[]')) x loop
      v_off := greatest(v_off, (u ->> 'update_id')::bigint + 1);
      if u -> 'callback_query' ->> 'data' like 'ack:%' then
        v_id := nullif(substring(u -> 'callback_query' ->> 'data' from 5), '')::bigint;
        v_who := btrim(coalesce(u -> 'callback_query' -> 'from' ->> 'first_name', '') || ' '
                       || coalesce(u -> 'callback_query' -> 'from' ->> 'last_name', ''));
        v_title := watch.telegram_ack(v_id, v_who);
        perform net.http_post(url := 'https://api.telegram.org/bot' || v_bot || '/answerCallbackQuery',
          body := jsonb_build_object('callback_query_id', u -> 'callback_query' ->> 'id',
                                     'text', case when v_title is null then 'Already taken or fixed' else 'Thanks, repeats stopped' end));
        if v_title is not null then
          perform watch.tg_send('🙋 ' || coalesce(nullif(left(v_who, 60), ''), 'Someone') || ' is on it · ' || v_title);
        end if;
      end if;
    end loop;
    update watch.settings set value = v_off::text where key = 'tg_offset';
  end if;
  if not exists (select 1 from watch.probes where kind = 'tg' and not done) then
    insert into watch.probes (kind, request_id) values ('tg',
      net.http_get(url := 'https://api.telegram.org/bot' || v_bot || '/getUpdates',
                   params := jsonb_build_object('offset', v_off::text, 'timeout', '0', 'allowed_updates', '["callback_query"]'),
                   timeout_milliseconds := 10000));
  end if;
end $$;

notify pgrst, 'reload schema';
