-- xipay rewards migration. Run ONCE in Supabase SQL Editor, after schema.sql.

alter table public.profiles
  add column ref_code text unique,
  add column referred_by uuid references public.profiles(id),
  add column ref_paid boolean not null default false,
  add column streak int not null default 0,
  add column last_claim date;

-- Log of every reward paid, so you can track total spend
create table public.rewards_log (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('daily','referrer','referee')),
  amount numeric(12,2) not null,
  created_at timestamptz not null default now()
);
create index on public.rewards_log (user_id, kind);
alter table public.rewards_log enable row level security;
revoke all on public.rewards_log from anon, authenticated;

create or replace function public.gen_ref() returns text language plpgsql as $$
declare c text;
begin
  loop
    c := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));
    exit when not exists (select 1 from public.profiles where ref_code = c);
  end loop;
  return c;
end $$;

-- Backfill existing users, then require a code
do $$ declare r record; begin
  for r in select id from public.profiles where ref_code is null loop
    update public.profiles set ref_code = public.gen_ref() where id = r.id;
  end loop;
end $$;
alter table public.profiles alter column ref_code set not null;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, name, phone, ref_code)
  values (new.id,
          left(coalesce(nullif(trim(new.raw_user_meta_data->>'name'), ''), 'User'), 16),
          public.gen_phone(), public.gen_ref());
  return new;
end $$;

grant select (ref_code, referred_by, ref_paid, streak, last_claim) on public.profiles to authenticated;

-- Daily check-in: Day 1..7 pays ₹2..₹8, then the cycle restarts. Missing a day resets to Day 1.
create or replace function public.claim_daily() returns json
language plpgsql security definer set search_path = public as $$
declare p public.profiles; today date := (now() at time zone 'Asia/Kolkata')::date; n int; amt numeric;
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  select * into p from public.profiles where id = auth.uid() for update;
  if p.last_claim = today then raise exception 'Already claimed today'; end if;
  n := case when p.last_claim = today - 1 then p.streak + 1 else 1 end;
  if n > 7 then n := 1; end if;
  amt := n + 1;
  update public.profiles set balance = balance + amt, streak = n, last_claim = today where id = p.id;
  insert into public.transactions (user_id, other_name, amount, kind, note)
    values (p.id, 'Daily reward', amt, 'in', 'Day ' || n || ' streak');
  insert into public.rewards_log (user_id, kind, amount) values (p.id, 'daily', amt);
  return json_build_object('amount', amt, 'streak', n, 'balance', p.balance + amt);
end $$;

-- Enter a friend's code. Only before your first payment, only once.
create or replace function public.redeem_referral(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare p public.profiles; rid uuid;
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  select * into p from public.profiles where id = auth.uid() for update;
  if p.referred_by is not null then raise exception 'You already used a referral code'; end if;
  if exists (select 1 from public.transactions where user_id = p.id and kind = 'out') then
    raise exception 'Codes can only be added before your first payment';
  end if;
  select id into rid from public.profiles where ref_code = upper(trim(p_code));
  if rid is null then raise exception 'Invalid code'; end if;
  if rid = p.id then raise exception 'That''s your own code'; end if;
  update public.profiles set referred_by = rid where id = p.id;
end $$;

-- send_money, now also paying the ₹50 + ₹50 referral bonus on the referee's first payment of ₹10+
-- (a referrer can earn from at most 10 referrals)
create or replace function public.send_money(p_phone text, p_amount numeric, p_note text, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.profiles; r public.profiles; rid uuid; bonus numeric := 0;
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000 or scale(p_amount) > 2 then
    raise exception 'Invalid amount';
  end if;
  select id into rid from public.profiles where phone = p_phone;
  if rid is null then raise exception 'No xipay user with that number'; end if;
  if rid = auth.uid() then raise exception 'You can''t pay yourself'; end if;

  perform 1 from public.profiles where id in (auth.uid(), rid) order by id for update;
  select * into s from public.profiles where id = auth.uid();
  select * into r from public.profiles where id = rid;

  if s.pin_hash is null then raise exception 'Create a PIN first'; end if;
  if s.locked_until is not null and s.locked_until > now() then
    return json_build_object('error', 'Too many wrong PINs. Try again later.');
  end if;
  if s.pin_hash <> crypt(p_pin, s.pin_hash) then
    update public.profiles
       set pin_fails = pin_fails + 1,
           locked_until = case when pin_fails + 1 >= 5 then now() + interval '15 minutes' else null end
     where id = s.id;
    return json_build_object('error', 'Wrong PIN');
  end if;
  if s.balance < p_amount then raise exception 'Not enough balance'; end if;

  update public.profiles set balance = balance - p_amount, pin_fails = 0, locked_until = null where id = s.id;
  update public.profiles set balance = balance + p_amount where id = r.id;
  insert into public.transactions (user_id, other_name, amount, kind, note)
    values (s.id, r.name, p_amount, 'out', left(coalesce(p_note, ''), 30));
  insert into public.transactions (user_id, other_name, amount, kind, note)
    values (r.id, s.name, p_amount, 'in', left(coalesce(p_note, ''), 30));

  if s.referred_by is not null and not s.ref_paid and p_amount >= 10
     and (select count(*) from public.rewards_log where user_id = s.referred_by and kind = 'referrer') < 10 then
    bonus := 50;
    update public.profiles set balance = balance + bonus, ref_paid = true where id = s.id;
    update public.profiles set balance = balance + bonus where id = s.referred_by;
    insert into public.transactions (user_id, other_name, amount, kind, note)
      values (s.id, 'Referral bonus', bonus, 'in', 'Welcome reward'),
             (s.referred_by, 'Referral bonus', bonus, 'in', 'Friend joined');
    insert into public.rewards_log (user_id, kind, amount)
      values (s.id, 'referee', bonus), (s.referred_by, 'referrer', bonus);
  end if;

  return json_build_object('balance', s.balance - p_amount + bonus, 'bonus', bonus, 'txn', gen_random_uuid());
end $$;

revoke execute on function public.claim_daily() from public, anon;
revoke execute on function public.redeem_referral(text) from public, anon;
grant execute on function public.claim_daily() to authenticated;
grant execute on function public.redeem_referral(text) to authenticated;
