-- xipay schema. Paste into Supabase: SQL Editor > New query > Run.
create extension if not exists pgcrypto with schema extensions;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null default 'User',
  phone text unique not null,
  balance numeric(12,2) not null default 0 check (balance >= 0),
  pin_hash text,
  has_pin boolean not null default false,
  pin_fails int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now()
);

create table public.contacts (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 16),
  phone text not null check (phone ~ '^[6-9][0-9]{9}$'),
  created_at timestamptz not null default now(),
  unique (owner, phone)
);

create table public.transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  other_name text not null,
  amount numeric(12,2) not null check (amount > 0),
  kind text not null check (kind in ('in','out')),
  note text not null default '',
  created_at timestamptz not null default now()
);
create index on public.transactions (user_id, created_at desc);

-- Unique random 10-digit mobile number per user, created at sign-up
create or replace function public.gen_phone() returns text language plpgsql as $$
declare p text;
begin
  loop
    p := (6 + floor(random()*4))::int::text || lpad(floor(random()*1e9)::bigint::text, 9, '0');
    exit when not exists (select 1 from public.profiles where phone = p);
  end loop;
  return p;
end $$;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, name, phone)
  values (new.id,
          left(coalesce(nullif(trim(new.raw_user_meta_data->>'name'), ''), 'User'), 16),
          public.gen_phone());
  return new;
end $$;

create trigger on_auth_user_created
after insert on auth.users for each row execute function public.handle_new_user();

-- Row level security: users only see their own rows
alter table public.profiles enable row level security;
alter table public.contacts enable row level security;
alter table public.transactions enable row level security;

create policy "read own profile" on public.profiles for select using (id = auth.uid());
create policy "rename own profile" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());
create policy "own contacts" on public.contacts for all using (owner = auth.uid()) with check (owner = auth.uid());
create policy "read own transactions" on public.transactions for select using (user_id = auth.uid());

-- Column-level grants: the app can never write balance, PIN or transactions directly
revoke all on public.profiles from anon, authenticated;
grant select (id, name, phone, balance, has_pin, created_at) on public.profiles to authenticated;
grant update (name) on public.profiles to authenticated;
revoke all on public.contacts from anon, authenticated;
grant select, insert, delete on public.contacts to authenticated;
revoke all on public.transactions from anon, authenticated;
grant select on public.transactions to authenticated;

-- PIN is set once and stored hashed
create or replace function public.set_pin(p_pin text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  if p_pin !~ '^[0-9]{4}$' then raise exception 'PIN must be 4 digits'; end if;
  update public.profiles set pin_hash = crypt(p_pin, gen_salt('bf')), has_pin = true
   where id = auth.uid() and pin_hash is null;
  if not found then raise exception 'PIN already set'; end if;
end $$;

-- Atomic money transfer with PIN check and lockout after 5 wrong tries
create or replace function public.send_money(p_phone text, p_amount numeric, p_note text, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.profiles; r public.profiles; rid uuid;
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
  return json_build_object('balance', s.balance - p_amount, 'txn', gen_random_uuid());
end $$;

revoke execute on function public.set_pin(text) from public, anon;
revoke execute on function public.send_money(text, numeric, text, text) from public, anon;
revoke execute on function public.handle_new_user() from public, anon, authenticated;
grant execute on function public.set_pin(text) to authenticated;
grant execute on function public.send_money(text, numeric, text, text) to authenticated;

-- Live updates for the history list
alter publication supabase_realtime add table public.transactions;
