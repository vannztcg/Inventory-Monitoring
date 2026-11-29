-- Inventory Monitoring : essai Pro automatique de 7 jours pour chaque nouveau compte
-- À coller dans Supabase → SQL Editor → New query → Run. Peut être relancé sans danger.
-- Le propriétaire l'active ou le coupe dans la console : Réglages › Compte › Console VannzTCG › Réglages › Essai gratuit.

-- Un seul essai par courriel, même après suppression du compte. On garde seulement une empreinte (md5) du courriel, pas le courriel.
create table if not exists public.trial_claims (h text primary key, at timestamptz default now());
alter table public.trial_claims enable row level security;   -- aucune politique : seule la fonction ci-dessous y écrit

create or replace function public.auto_trial_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare cfg jsonb; d int; em text := lower(coalesce(new.email, '')); t date := (now() at time zone 'America/Toronto')::date;
begin
  if em = '' then return new; end if;
  select value into cfg from public.app_settings where key = 'auto_trial';
  if cfg is null or not coalesce((cfg->>'on')::boolean, false) then return new; end if;
  d := greatest(1, least(60, coalesce((cfg->>'days')::int, 7)));
  if exists (select 1 from public.members where lower(email) = em) then return new; end if;
  if exists (select 1 from public.trial_claims where h = md5(em)) then return new; end if;
  insert into public.members (email, plan, price, currency, started, next_due, status, note)
  values (em, 'monthly', 0, 'CAD', t, t + (d - 1), 'trial', 'Essai automatique')
  on conflict (email) do nothing;
  insert into public.trial_claims (h) values (md5(em)) on conflict do nothing;
  return new;
exception when others then
  return new;   -- l'inscription ne doit jamais échouer à cause de l'essai
end $$;

drop trigger if exists auto_trial_on_signup on auth.users;
create trigger auto_trial_on_signup after insert on auth.users
for each row execute function public.auto_trial_new_user();

-- Activé dès maintenant (le propriétaire peut le couper dans la console)
insert into public.app_settings (key, value) values ('auto_trial', jsonb_build_object('on', true, 'days', 7, 'at', now()))
on conflict (key) do update set value = excluded.value, updated_at = now();

-- Vérification
select tgname from pg_trigger where tgname = 'auto_trial_on_signup';
