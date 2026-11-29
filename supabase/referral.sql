-- Inventory Monitoring : programme de parrainage
-- À coller dans Supabase → SQL Editor → New query → Run, APRÈS plans.sql et auto-trial.sql. Peut être relancé sans danger.
--
-- Règles :
--   • Chaque membre a un lien d'invitation : inventorymonitoring.ca/?ref=CODE
--   • Le filleul doit créer un nouveau compte avec ce lien (compte de moins de 3 jours, jamais payé).
--   • Récompense seulement quand le filleul fait son PREMIER paiement.
--   • Maximum 6 récompenses par parrain sur 12 mois.
--   • Parrain sans abonnement Stripe : 1 mois de Pro gratuit ajouté automatiquement.
--   • Parrain abonné par Stripe : récompense « crédit » appliquée automatiquement par la fonction stripe-webhook
--     (mensuel : coupon 100 % sur la prochaine facture ; annuel : crédit d’un mois au solde). Si Stripe refuse,
--     elle reste dans la console pour le faire à la main
--     (Clients › le client › Solde › Ajuster le solde : crédit d'un mois), puis « Appliquée » dans la console.

create table if not exists public.ref_codes (
  user_id    uuid primary key references auth.users on delete cascade,
  code       text unique not null,
  created_at timestamptz default now()
);
create table if not exists public.ref_links (
  referee_email text primary key,
  referrer      uuid not null references auth.users on delete cascade,
  created_at    timestamptz default now(),
  paid_at       timestamptz,
  result        text            -- month | credit | cap | none
);
create table if not exists public.ref_rewards (
  id         bigserial primary key,
  referrer   uuid references auth.users on delete cascade,
  kind       text not null,     -- month (appliqué automatiquement) | credit (à appliquer dans Stripe)
  created_at timestamptz default now(),
  applied_at timestamptz
);
alter table public.ref_codes   enable row level security;
alter table public.ref_links   enable row level security;
alter table public.ref_rewards enable row level security;
drop policy if exists ref_owner on public.ref_links;
create policy ref_owner on public.ref_links for select using (public.is_owner());
drop policy if exists rew_owner on public.ref_rewards;
create policy rew_owner on public.ref_rewards for select using (public.is_owner());

-- Mon code et mes résultats
create or replace function public.my_ref() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c text; i int := 0;
begin
  if uid is null then return null; end if;
  select code into c from public.ref_codes where user_id = uid;
  while c is null and i < 5 loop
    begin
      c := upper(substr(md5(uid::text || clock_timestamp()::text || random()::text), 1, 6));
      insert into public.ref_codes (user_id, code) values (uid, c);
    exception when unique_violation then c := null; end;
    i := i + 1;
  end loop;
  return jsonb_build_object(
    'code',   c,
    'signed', (select count(*) from public.ref_links where referrer = uid),
    'paid',   (select count(*) from public.ref_links where referrer = uid and paid_at is not null),
    'months', (select count(*) from public.ref_rewards where referrer = uid),
    'cap',    6);
end $$;

-- Le filleul relie son nouveau compte au code reçu
create or replace function public.claim_ref(c text) returns text
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); em text := lower(coalesce(auth.jwt()->>'email', '')); r uuid; made timestamptz;
begin
  if uid is null or em = '' then return 'auth'; end if;
  select user_id into r from public.ref_codes where code = upper(trim(coalesce(c, '')));
  if r is null then return 'bad'; end if;
  if r = uid then return 'self'; end if;
  select created_at into made from auth.users where id = uid;
  if made < now() - interval '3 days' then return 'old'; end if;
  if exists (select 1 from public.payments where lower(email) = em) then return 'old'; end if;
  insert into public.ref_links (referee_email, referrer) values (em, r) on conflict do nothing;
  return 'ok';
end $$;

-- Premier paiement du filleul : récompense du parrain
create or replace function public.ref_on_payment() returns trigger
language plpgsql security definer set search_path = public as $$
declare l public.ref_links%rowtype; rem text; m public.members%rowtype; t date := (now() at time zone 'America/Toronto')::date;
begin
  if coalesce(new.amount, 0) <= 0 then return new; end if;
  select * into l from public.ref_links where referee_email = lower(new.email) and paid_at is null for update;
  if not found then return new; end if;
  if (select count(*) from public.ref_rewards where referrer = l.referrer and created_at > now() - interval '365 days') >= 6 then
    update public.ref_links set paid_at = now(), result = 'cap' where referee_email = l.referee_email; return new;
  end if;
  select lower(email) into rem from auth.users where id = l.referrer;
  if rem is null then update public.ref_links set paid_at = now(), result = 'none' where referee_email = l.referee_email; return new; end if;
  select * into m from public.members where lower(email) = rem;
  if m.plan in ('lifetime', 'beta') or m.status = 'suspended' then
    update public.ref_links set paid_at = now(), result = 'none' where referee_email = l.referee_email; return new;
  end if;
  if m.stripe_sub is not null and m.status = 'active' and m.plan in ('monthly', 'yearly') then
    insert into public.ref_rewards (referrer, kind) values (l.referrer, 'credit');
    update public.ref_links set paid_at = now(), result = 'credit' where referee_email = l.referee_email;
  else
    if m.email is null then
      insert into public.members (email, plan, price, currency, started, next_due, status, note)
      values (rem, 'monthly', 0, 'CAD', t, t + 29, 'trial', 'Récompense parrainage');
    elsif m.status = 'trial' and m.next_due >= t then
      update public.members set next_due = next_due + 30, updated_at = now() where email = m.email;
    elsif m.plan in ('monthly', 'yearly') and m.status = 'active' and m.next_due >= t then
      update public.members set next_due = (next_due + interval '1 month')::date, updated_at = now() where email = m.email;
    else
      update public.members set plan = 'monthly', price = 0, status = 'trial', next_due = t + 29, note = 'Récompense parrainage', updated_at = now() where email = m.email;
    end if;
    insert into public.ref_rewards (referrer, kind, applied_at) values (l.referrer, 'month', now());
    update public.ref_links set paid_at = now(), result = 'month' where referee_email = l.referee_email;
  end if;
  return new;
exception when others then
  return new;   -- un paiement ne doit jamais échouer à cause du parrainage
end $$;
drop trigger if exists ref_on_payment on public.payments;
create trigger ref_on_payment after insert on public.payments
for each row execute function public.ref_on_payment();

-- Console : récompenses Stripe à appliquer à la main
create or replace function public.owner_ref_rewards() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when public.is_owner() then coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'email', u.email, 'at', r.created_at, 'kind', r.kind,
    'cust', (select stripe_customer from public.members m where lower(m.email) = lower(u.email)))
    order by r.created_at), '[]'::jsonb) end
  from public.ref_rewards r join auth.users u on u.id = r.referrer
  where r.kind = 'credit' and r.applied_at is null
$$;
create or replace function public.owner_ref_done(rid bigint) returns void
language sql security definer set search_path = public as $$
  update public.ref_rewards set applied_at = now() where id = rid and public.is_owner();
$$;

-- Vérification
select tgname from pg_trigger where tgname = 'ref_on_payment';
