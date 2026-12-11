-- Good Pastures Crew: full database setup for a fresh Supabase project.
-- Paste this whole file into the Supabase SQL Editor and run it once.
-- It holds structure only: no people, codes or time-off records.
-- See RESTORE.md for the remaining steps.

-- ===================== Tables =====================
create table public.crew (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 40),
  pin text not null check (pin ~ '^[0-9]{4}$'),
  boss boolean not null default false,
  active boolean not null default true,
  schedule jsonb not null default '{}'::jsonb,   -- "1".."5": {start,end}; "6"/"0": {tasks:[farm,greenhouse]}
  created_at timestamptz not null default now()
);
create unique index crew_active_pin on public.crew(pin) where active;

create table public.requests (
  id uuid primary key default gen_random_uuid(),
  crew_id uuid not null references public.crew(id),
  kind text not null default 'request' check (kind in ('request','sick')),
  start_date date not null,
  end_date date not null,
  all_day boolean not null default true,
  from_time time,
  to_time time,
  note text not null default '',
  status text not null default 'pending' check (status in ('pending','approved','denied')),
  reason text not null default '',
  submitted_at timestamptz not null default now(),
  decided_by text,
  decided_at timestamptz,
  seen boolean not null default true,
  check (end_date >= start_date)
);
create index requests_crew_idx on public.requests(crew_id);
create index requests_dates_idx on public.requests(end_date);

create table public.settings (
  id int primary key default 1 check (id = 1),
  min_crew int not null default 4
);
insert into public.settings(id, min_crew) values (1, 4);

create table public.failed_logins (
  id bigserial primary key,
  ip text not null,
  at timestamptz not null default now()
);
create index failed_logins_ip_idx on public.failed_logins(ip, at);

create table public.extra_days (
  id uuid primary key default gen_random_uuid(),
  crew_id uuid not null references public.crew(id),
  day date not null,
  start_time time not null,
  end_time time not null,
  created_at timestamptz not null default now(),
  check (end_time > start_time),
  unique (crew_id, day)
);

create table public.holidays (
  id uuid primary key default gen_random_uuid(),
  day date not null unique,
  name text not null check (length(trim(name)) between 1 and 60)
);

create table public.open_shifts (
  id uuid primary key default gen_random_uuid(),
  day date not null,
  title text not null check (length(trim(title)) between 1 and 60),
  start_time time,
  end_time time,
  slots int not null default 1 check (slots between 1 and 5),
  holiday_id uuid references public.holidays(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (start_time is null or end_time is null or end_time > start_time)
);
create index open_shifts_day_idx on public.open_shifts(day);

create table public.shift_signups (
  shift_id uuid not null references public.open_shifts(id) on delete cascade,
  crew_id uuid not null references public.crew(id),
  created_at timestamptz not null default now(),
  primary key (shift_id, crew_id)
);

create table public.eggs (
  day date primary key,
  count int not null check (count between 0 and 10000),
  updated_by uuid references public.crew(id),
  updated_at timestamptz not null default now()
);

create table public.animals (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 40),
  species text not null check (species in ('sheep','alpaca')),
  sex text not null check (sex in ('male','female')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.breedings (
  id uuid primary key default gen_random_uuid(),
  female_id uuid not null references public.animals(id),
  male_id uuid not null references public.animals(id),
  bedded_down boolean not null,
  day date not null,
  logged_by uuid references public.crew(id),
  created_at timestamptz not null default now()
);
create index breedings_day_idx on public.breedings(day);

create table public.toenails (
  id uuid primary key default gen_random_uuid(),
  animal_id uuid not null references public.animals(id),
  day date not null,
  logged_by uuid references public.crew(id),
  created_at timestamptz not null default now()
);
create index toenails_day_idx on public.toenails(day);

-- Lock every table: nobody reads or writes them directly, only through the functions below.
do $$ declare t text; begin
  foreach t in array array['crew','requests','settings','failed_logins','extra_days','holidays','open_shifts',
                           'shift_signups','eggs','animals','breedings','toenails'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ===================== Private helpers =====================
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create or replace function private.err(msg text) returns jsonb
language sql immutable set search_path = '' as $$ select jsonb_build_object('error', msg) $$;

-- Who owns this 4-digit code? Returns null (and logs the miss) if nobody.
-- 10 wrong codes from one address in 15 minutes locks that address out for a while.
create or replace function private.who(p_pin text) returns public.crew
language plpgsql security definer set search_path = '' as $$
declare r public.crew; v_ip text;
begin
  v_ip := coalesce(nullif(trim(split_part((current_setting('request.headers', true)::json)->>'x-forwarded-for', ',', 1)), ''), 'unknown');
  if (select count(*) from public.failed_logins where ip = v_ip and at > now() - interval '15 minutes') >= 10 then
    raise exception 'Too many wrong codes. Wait 15 minutes and try again.';
  end if;
  select * into r from public.crew where pin = p_pin and active;
  if r.id is null then
    insert into public.failed_logins(ip) values (v_ip);
    delete from public.failed_logins where at < now() - interval '1 day';
    return null;
  end if;
  return r;
end $$;

-- Everything the app draws, shaped for the signed-in person.
-- Time-off notes and reasons go only to that person and the boss; codes only to the boss.
create or replace function private.state_base(me public.crew) returns jsonb
language sql security definer set search_path = '' as $$
  select jsonb_build_object(
    'me', jsonb_build_object('id', me.id, 'name', me.name, 'boss', me.boss),
    'crew', coalesce((select jsonb_agg(jsonb_build_object(
        'id', c.id, 'name', c.name, 'boss', c.boss, 'active', c.active,
        'pin', case when me.boss then c.pin else null end) order by c.created_at, c.name)
      from public.crew c), '[]'::jsonb),
    'schedule', coalesce((select jsonb_object_agg(c.id::text, c.schedule) from public.crew c where c.active), '{}'::jsonb),
    'requests', coalesce((select jsonb_agg(jsonb_build_object(
        'id', r.id, 'crewId', r.crew_id, 'kind', r.kind,
        'start', to_char(r.start_date, 'YYYY-MM-DD'), 'end', to_char(r.end_date, 'YYYY-MM-DD'),
        'allDay', r.all_day,
        'from', coalesce(to_char(r.from_time, 'HH24:MI'), ''), 'to', coalesce(to_char(r.to_time, 'HH24:MI'), ''),
        'note', case when me.boss or r.crew_id = me.id then r.note else '' end,
        'status', r.status,
        'reason', case when me.boss or r.crew_id = me.id then r.reason else '' end,
        'submittedAt', r.submitted_at, 'decidedBy', coalesce(r.decided_by, ''), 'decidedAt', r.decided_at,
        'seen', r.seen))
      from public.requests r
      where r.end_date >= current_date - 180
        and (me.boss or r.crew_id = me.id or r.status <> 'denied')), '[]'::jsonb),
    'extraDays', coalesce((select jsonb_agg(jsonb_build_object(
        'id', e.id, 'crewId', e.crew_id, 'day', to_char(e.day, 'YYYY-MM-DD'),
        'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI')) order by e.day)
      from public.extra_days e where e.day >= current_date - 180), '[]'::jsonb),
    'holidays', coalesce((select jsonb_agg(jsonb_build_object(
        'id', h.id, 'day', to_char(h.day, 'YYYY-MM-DD'), 'name', h.name) order by h.day)
      from public.holidays h where h.day >= current_date - 180), '[]'::jsonb),
    'openShifts', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'day', to_char(s.day, 'YYYY-MM-DD'), 'title', s.title,
        'start', coalesce(to_char(s.start_time, 'HH24:MI'), ''), 'end', coalesce(to_char(s.end_time, 'HH24:MI'), ''),
        'slots', s.slots, 'holidayId', s.holiday_id,
        'signups', coalesce((select jsonb_agg(g.crew_id order by g.created_at) from public.shift_signups g where g.shift_id = s.id), '[]'::jsonb))
        order by s.day, s.start_time nulls first, s.title)
      from public.open_shifts s where s.day >= current_date - 180), '[]'::jsonb),
    'settings', jsonb_build_object('minCrew', (select min_crew from public.settings where id = 1))
  );
$$;

create or replace function private.state(me public.crew) returns jsonb
language sql security definer set search_path = '' as $$
  select private.state_base(me) || jsonb_build_object(
    'eggs', coalesce((select jsonb_agg(jsonb_build_object('day', to_char(e.day,'YYYY-MM-DD'), 'count', e.count, 'by', e.updated_by) order by e.day)
      from public.eggs e where e.day >= current_date - 400), '[]'::jsonb),
    'animals', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'species', a.species, 'sex', a.sex, 'active', a.active) order by a.species, a.sex desc, a.created_at)
      from public.animals a), '[]'::jsonb),
    'breedings', coalesce((select jsonb_agg(jsonb_build_object('id', b.id, 'femaleId', b.female_id, 'maleId', b.male_id, 'bedded', b.bedded_down, 'day', to_char(b.day,'YYYY-MM-DD'), 'by', b.logged_by) order by b.day desc, b.created_at desc)
      from public.breedings b where b.day >= current_date - 800), '[]'::jsonb),
    'toenails', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'animalId', t.animal_id, 'day', to_char(t.day,'YYYY-MM-DD'), 'by', t.logged_by) order by t.day desc, t.created_at desc)
      from public.toenails t where t.day >= current_date - 800), '[]'::jsonb)
  );
$$;

-- ===================== Functions the app calls =====================
-- Every one takes the person's 4-digit code first and returns the fresh app state (or {error}).

create or replace function public.get_state(p_pin text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  return private.state(me);
end $$;

-- ---------- Time off ----------
create or replace function public.submit_request(p_pin text, p_start date, p_end date, p_all_day boolean, p_from text, p_to text, p_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_start is null then return private.err('Pick the first day.'); end if;
  p_end := coalesce(p_end, p_start);
  if p_end < p_start then return private.err('The last day is before the first day.'); end if;
  if p_end - p_start > 90 then return private.err('One request can cover up to 90 days.'); end if;
  if not p_all_day and (coalesce(p_from,'') = '' or coalesce(p_to,'') = '' or p_from::time >= p_to::time) then
    return private.err('The "until" time must be after the "from" time.');
  end if;
  insert into public.requests(crew_id, start_date, end_date, all_day, from_time, to_time, note)
  values (me.id, p_start, p_end, p_all_day,
          case when p_all_day then null else p_from::time end,
          case when p_all_day then null else p_to::time end,
          left(trim(coalesce(p_note, '')), 500));
  return private.state(me);
end $$;

-- Your own pending request, sick day, or approved time off that hasn't ended. The boss can delete any.
create or replace function public.cancel_request(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  delete from public.requests
   where id = p_id
     and (me.boss
          or (crew_id = me.id and (status = 'pending' or kind = 'sick'
                                   or (status = 'approved' and end_date >= current_date - 1))));
  return private.state(me);
end $$;

create or replace function public.decide_request(p_pin text, p_id uuid, p_status text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can approve or deny.'); end if;
  if p_status not in ('approved', 'denied') then return private.err('Unknown decision.'); end if;
  update public.requests
     set status = p_status,
         reason = case when p_status = 'denied' then left(trim(coalesce(p_reason, '')), 300) else '' end,
         decided_by = me.name, decided_at = now(), seen = false
   where id = p_id and status = 'pending';
  return private.state(me);
end $$;

create or replace function public.mark_seen(p_pin text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  update public.requests set seen = true where crew_id = me.id and status <> 'pending' and not seen;
  return private.state(me);
end $$;

-- Home sick: recorded right away, no approval needed
create or replace function public.report_sick(p_pin text, p_day date, p_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_day is null or p_day < current_date - 1 or p_day > current_date + 2 then
    return private.err('You can only mark today or tomorrow as a sick day.');
  end if;
  if exists (select 1 from public.requests where crew_id = me.id and kind = 'sick' and start_date = p_day) then
    return private.err('You already marked that day as a sick day.');
  end if;
  insert into public.requests(crew_id, kind, start_date, end_date, all_day, note, status, decided_by, decided_at, seen)
  values (me.id, 'sick', p_day, p_day, true, left(trim(coalesce(p_note, '')), 500), 'approved', me.name, now(), true);
  return private.state(me);
end $$;

-- ---------- Schedules ----------
create or replace function public.save_schedule(p_pin text, p_crew_id uuid, p_schedule jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_crew_id <> me.id and not me.boss then return private.err('You can only change your own schedule.'); end if;
  if jsonb_typeof(p_schedule) <> 'object' or length(p_schedule::text) > 2000 then return private.err('Schedule looks wrong.'); end if;
  update public.crew set schedule = p_schedule where id = p_crew_id and active;
  return private.state(me);
end $$;

create or replace function public.add_extra_day(p_pin text, p_crew_id uuid, p_day date, p_start text, p_end text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_crew_id <> me.id and not me.boss then return private.err('You can only add your own days.'); end if;
  if p_day is null or p_day < current_date - 1 then return private.err('Pick a day that hasn’t passed.'); end if;
  if coalesce(p_start,'') = '' or coalesce(p_end,'') = '' or p_start::time >= p_end::time then
    return private.err('The end time must be after the start time.');
  end if;
  insert into public.extra_days(crew_id, day, start_time, end_time) values (p_crew_id, p_day, p_start::time, p_end::time)
  on conflict (crew_id, day) do update set start_time = excluded.start_time, end_time = excluded.end_time;
  return private.state(me);
end $$;

create or replace function public.remove_extra_day(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  delete from public.extra_days where id = p_id and (crew_id = me.id or me.boss);
  return private.state(me);
end $$;

-- ---------- Holidays and open shifts ----------
-- A holiday comes with separate Greenhouse and Farm shifts to volunteer for
create or replace function public.add_holiday(p_pin text, p_day date, p_name text, p_slots int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew; hid uuid; n int;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can add holidays.'); end if;
  if p_day is null then return private.err('Pick a date.'); end if;
  if length(trim(coalesce(p_name,''))) = 0 then return private.err('Give the holiday a name.'); end if;
  if exists (select 1 from public.holidays where day = p_day) then return private.err('There’s already a holiday on that day.'); end if;
  n := greatest(1, least(coalesce(p_slots, 1), 5));
  insert into public.holidays(day, name) values (p_day, left(trim(p_name), 60)) returning id into hid;
  insert into public.open_shifts(day, title, slots, holiday_id) values (p_day, 'Greenhouse', n, hid), (p_day, 'Farm', n, hid);
  return private.state(me);
end $$;

create or replace function public.remove_holiday(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can remove holidays.'); end if;
  delete from public.holidays where id = p_id;
  return private.state(me);
end $$;

create or replace function public.add_open_shift(p_pin text, p_day date, p_title text, p_start text, p_end text, p_slots int, p_weeks int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew; i int;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can post shifts.'); end if;
  if p_day is null then return private.err('Pick a date.'); end if;
  if length(trim(coalesce(p_title,''))) = 0 then return private.err('Say what the shift is.'); end if;
  if coalesce(p_start,'') <> '' and coalesce(p_end,'') <> '' and p_start::time >= p_end::time then
    return private.err('The end time must be after the start time.');
  end if;
  for i in 0 .. greatest(0, least(coalesce(p_weeks, 1), 26) - 1) loop
    insert into public.open_shifts(day, title, start_time, end_time, slots)
    values (p_day + i * 7, left(trim(p_title), 60), nullif(p_start,'')::time, nullif(p_end,'')::time,
            greatest(1, least(coalesce(p_slots, 1), 5)));
  end loop;
  return private.state(me);
end $$;

create or replace function public.remove_open_shift(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can remove shifts.'); end if;
  delete from public.open_shifts where id = p_id and holiday_id is null;
  return private.state(me);
end $$;

create or replace function public.set_shift_slots(p_pin text, p_id uuid, p_slots int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew; taken int;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can change this.'); end if;
  select count(*) into taken from public.shift_signups where shift_id = p_id;
  if p_slots < greatest(1, taken) then return private.err('More people are already signed up than that.'); end if;
  update public.open_shifts set slots = least(p_slots, 5) where id = p_id;
  return private.state(me);
end $$;

-- Sign up or drop out. The boss can remove anyone.
create or replace function public.shift_signup(p_pin text, p_id uuid, p_on boolean, p_crew_id uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew; s public.open_shifts; who uuid;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  select * into s from public.open_shifts where id = p_id for update;
  if s.id is null then return private.err('That shift was removed.'); end if;
  who := coalesce(p_crew_id, me.id);
  if who <> me.id and not me.boss then return private.err('You can only sign yourself up.'); end if;
  if p_on then
    if s.day < current_date - 1 then return private.err('That shift already passed.'); end if;
    if exists (select 1 from public.shift_signups where shift_id = p_id and crew_id = who) then return private.state(me); end if;
    if (select count(*) from public.shift_signups where shift_id = p_id) >= s.slots then
      return private.err('Sorry, that shift just filled up.');
    end if;
    insert into public.shift_signups(shift_id, crew_id) values (p_id, who);
  else
    delete from public.shift_signups where shift_id = p_id and crew_id = who;
  end if;
  return private.state(me);
end $$;

-- ---------- Crew (boss only) ----------
create or replace function public.add_crew(p_pin text, p_name text, p_new_pin text, p_boss boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can add people.'); end if;
  if length(trim(coalesce(p_name, ''))) = 0 then return private.err('Enter a name.'); end if;
  if coalesce(p_new_pin, '') !~ '^[0-9]{4}$' then return private.err('The code must be exactly 4 digits.'); end if;
  if exists (select 1 from public.crew where pin = p_new_pin and active) then return private.err('Someone already has that code.'); end if;
  insert into public.crew(name, pin, boss) values (left(trim(p_name), 40), p_new_pin, coalesce(p_boss, false));
  return private.state(me);
end $$;

create or replace function public.remove_crew(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can remove people.'); end if;
  if p_id = me.id then return private.err('You can''t remove yourself.'); end if;
  update public.crew set active = false where id = p_id;
  return private.state(me);
end $$;

create or replace function public.set_code(p_pin text, p_id uuid, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can change codes.'); end if;
  if coalesce(p_new_pin, '') !~ '^[0-9]{4}$' then return private.err('The code must be exactly 4 digits.'); end if;
  if exists (select 1 from public.crew where pin = p_new_pin and active and id <> p_id) then
    return private.err('Someone else already has that code.');
  end if;
  update public.crew set pin = p_new_pin where id = p_id and active;
  return private.state(me);
end $$;

create or replace function public.set_min_crew(p_pin text, p_min int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can change this.'); end if;
  update public.settings set min_crew = greatest(0, least(coalesce(p_min, 0), 50)) where id = 1;
  return private.state(me);
end $$;

-- ---------- Eggs ----------
create or replace function public.log_eggs(p_pin text, p_day date, p_count int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_day is null or p_day > current_date + 1 then return private.err('Pick a day that isn’t in the future.'); end if;
  if p_count is null then
    delete from public.eggs where day = p_day;
  else
    if p_count < 0 or p_count > 10000 then return private.err('That number doesn’t look right.'); end if;
    insert into public.eggs(day, count, updated_by) values (p_day, p_count, me.id)
    on conflict (day) do update set count = excluded.count, updated_by = excluded.updated_by, updated_at = now();
  end if;
  return private.state(me);
end $$;

-- ---------- Animals ----------
create or replace function public.log_breeding(p_pin text, p_female uuid, p_male uuid, p_bedded boolean, p_day date)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew; f public.animals; m public.animals;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  select * into f from public.animals where id = p_female and active;
  select * into m from public.animals where id = p_male and active;
  if f.id is null or f.sex <> 'female' then return private.err('Pick a female.'); end if;
  if m.id is null or m.sex <> 'male' then return private.err('Pick a male.'); end if;
  if f.species <> m.species then return private.err('Pick a male of the same species.'); end if;
  if p_bedded is null then return private.err('Say whether they bedded down.'); end if;
  if p_day is null or p_day > current_date + 1 then return private.err('Pick a day that isn’t in the future.'); end if;
  insert into public.breedings(female_id, male_id, bedded_down, day, logged_by) values (p_female, p_male, p_bedded, p_day, me.id);
  return private.state(me);
end $$;

create or replace function public.log_toenails(p_pin text, p_animals uuid[], p_day date)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_animals is null or array_length(p_animals, 1) is null then return private.err('Pick at least one alpaca.'); end if;
  if p_day is null or p_day > current_date + 1 then return private.err('Pick a day that isn’t in the future.'); end if;
  if exists (select 1 from unnest(p_animals) x left join public.animals a on a.id = x and a.active and a.species = 'alpaca' where a.id is null) then
    return private.err('Only alpacas can be picked here.');
  end if;
  insert into public.toenails(animal_id, day, logged_by) select distinct x, p_day, me.id from unnest(p_animals) x;
  return private.state(me);
end $$;

create or replace function public.delete_animal_log(p_pin text, p_kind text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if p_kind = 'breeding' then
    delete from public.breedings where id = p_id and (logged_by = me.id or me.boss);
  elsif p_kind = 'toenails' then
    delete from public.toenails where id = p_id and (logged_by = me.id or me.boss);
  end if;
  return private.state(me);
end $$;

create or replace function public.save_animal(p_pin text, p_id uuid, p_name text, p_species text, p_sex text, p_active boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.crew;
begin
  me := private.who(p_pin);
  if me.id is null then return private.err('bad_code'); end if;
  if not me.boss then return private.err('Only the boss can change the animal list.'); end if;
  if p_id is null then
    if length(trim(coalesce(p_name,''))) = 0 then return private.err('Enter a name.'); end if;
    if p_species not in ('sheep','alpaca') or p_sex not in ('male','female') then return private.err('Pick sheep or alpaca, and male or female.'); end if;
    insert into public.animals(name, species, sex) values (left(trim(p_name), 40), p_species, p_sex);
  else
    update public.animals set
      name = case when length(trim(coalesce(p_name,''))) > 0 then left(trim(p_name), 40) else name end,
      active = coalesce(p_active, active)
    where id = p_id;
  end if;
  return private.state(me);
end $$;

-- ===================== Permissions =====================
-- Only the functions above are callable from the web, and only with a valid code.
revoke execute on all functions in schema public from public, anon, authenticated;
revoke execute on all functions in schema private from public, anon, authenticated;
grant execute on function
  public.get_state(text),
  public.submit_request(text, date, date, boolean, text, text, text),
  public.cancel_request(text, uuid),
  public.decide_request(text, uuid, text, text),
  public.mark_seen(text),
  public.report_sick(text, date, text),
  public.save_schedule(text, uuid, jsonb),
  public.add_extra_day(text, uuid, date, text, text),
  public.remove_extra_day(text, uuid),
  public.add_holiday(text, date, text, int),
  public.remove_holiday(text, uuid),
  public.add_open_shift(text, date, text, text, text, int, int),
  public.remove_open_shift(text, uuid),
  public.set_shift_slots(text, uuid, int),
  public.shift_signup(text, uuid, boolean, uuid),
  public.add_crew(text, text, text, boolean),
  public.remove_crew(text, uuid),
  public.set_code(text, uuid, text),
  public.set_min_crew(text, int),
  public.log_eggs(text, date, int),
  public.log_breeding(text, uuid, uuid, boolean, date),
  public.log_toenails(text, uuid[], date),
  public.delete_animal_log(text, text, uuid),
  public.save_animal(text, uuid, text, text, text, boolean)
to anon;

-- ===================== Starting animals =====================
insert into public.animals(name, species, sex, created_at) values
  ('Bruce','sheep','male', now()), ('George','sheep','male', now() + interval '1 s'), ('Agnar','sheep','male', now() + interval '2 s'),
  ('Edna','sheep','female', now() + interval '3 s'), ('Roz','sheep','female', now() + interval '4 s'),
  ('Finnigan','alpaca','male', now() + interval '5 s'), ('Legacy','alpaca','male', now() + interval '6 s'), ('Olaf','alpaca','male', now() + interval '7 s'),
  ('Elsa','alpaca','female', now() + interval '8 s'), ('Louisa','alpaca','female', now() + interval '9 s'), ('Hershey','alpaca','female', now() + interval '10 s'),
  ('Willow','alpaca','female', now() + interval '11 s'), ('Precious','alpaca','female', now() + interval '12 s');
