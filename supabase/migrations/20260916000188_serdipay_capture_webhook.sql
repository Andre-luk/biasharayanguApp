-- ============================================================================
--  BIASHARA YANGU — MIGRATION 188
--  CAPTURE DIAGNOSTIQUE DES WEBHOOKS SERDIPAY (SANS CONTACTER LE FOURNISSEUR)
--  ---------------------------------------------------------------------------
--  PROBLÈME
--    Le paiement est réellement encaissé chez SerdiPay, mais notre ligne reste
--    `en_attente` : soit le webhook n'arrive pas, soit il arrive et notre
--    vérification le refuse. Le contrat de signature n'est pas documenté.
--
--  SOLUTION
--    Stocker TEMPORAIREMENT les notifications BRUTES reçues à l'URL déjà
--    déclarée chez SerdiPay, afin de :
--      • prouver qu'elles arrivent (et avec quels en-têtes) ;
--      • retrouver le schéma de signature à partir d'un VRAI échantillon ;
--      • rejouer l'échantillon une fois le schéma configuré.
--
--  ⚠️ SÉCURITÉ
--    • Table inaccessible au client (RLS activée, AUCUNE policy, aucun grant
--      à `authenticated`/`anon`). Seul `service_role` y accède, via les
--      fonctions SECURITY DEFINER ci-dessous.
--    • Les fonctions de lecture/écriture sont réservées à `service_role`.
--    • Purge obligatoire : `serdipay_webhook_purger(jours)` — à exécuter après
--      le diagnostic. Les corps contiennent des données de paiement.
--    • Aucun crédit n'est effectué par la capture.
--
--  ⚠️ IDEMPOTENTE.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);


do $$
begin
  if to_regclass('public.paiements_serdipay') is null then
    raise exception 'Migration 79 absente : paiements_serdipay introuvable.';
  end if;
end $$;


-- ============================================================================
--  §1. TABLE DE CAPTURE
-- ============================================================================

create table if not exists public.serdipay_webhooks_bruts (
  id          uuid primary key default gen_random_uuid(),
  recu_le     timestamptz not null default now(),
  url         text,
  methode     text not null default 'POST',
  entetes     jsonb not null default '{}'::jsonb,
  corps       text not null,
  ip          text,
  user_agent  text,
  traite      boolean not null default false,
  traite_le   timestamptz,
  note        text
);

comment on table public.serdipay_webhooks_bruts is
  'Migration 188 — capture TEMPORAIRE des webhooks SerdiPay bruts pour '
  'diagnostiquer le schéma de signature. À purger après usage.';

create index if not exists serdipay_webhooks_bruts_recu_idx
  on public.serdipay_webhooks_bruts (recu_le desc);

alter table public.serdipay_webhooks_bruts enable row level security;
-- Aucune policy : la table n'est lisible que par service_role.
revoke all on table public.serdipay_webhooks_bruts
  from public, anon, authenticated;
grant select, insert, update, delete on table public.serdipay_webhooks_bruts
  to service_role;


-- ============================================================================
--  §2. ENREGISTRER UNE CAPTURE (Edge Function `serdipay-webhook`)
-- ============================================================================

create or replace function public.serdipay_webhook_capturer(
  p_url       text,
  p_methode   text,
  p_entetes   jsonb,
  p_corps     text,
  p_ip        text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  if p_corps is null or length(p_corps) = 0 then
    raise exception 'CORPS_VIDE';
  end if;

  insert into public.serdipay_webhooks_bruts (
    url, methode, entetes, corps, ip, user_agent
  ) values (
    left(coalesce(p_url, ''), 500),
    coalesce(nullif(btrim(p_methode), ''), 'POST'),
    coalesce(p_entetes, '{}'::jsonb),
    left(p_corps, 65536),
    left(coalesce(p_ip, ''), 100),
    left(coalesce(p_entetes ->> 'user-agent', ''), 300)
  )
  returning id into v_id;

  return v_id;
end;
$$;

comment on function public.serdipay_webhook_capturer(text, text, jsonb, text, text) is
  'Migration 188 — enregistre un webhook brut. Aucun crédit, aucun jugement.';

revoke all on function public.serdipay_webhook_capturer(text, text, jsonb, text, text)
  from public, anon, authenticated;
grant execute on function public.serdipay_webhook_capturer(text, text, jsonb, text, text)
  to service_role;


-- ============================================================================
--  §3. LIRE LES CAPTURES (fonction de diagnostic)
-- ============================================================================

create or replace function public.serdipay_webhooks_recents(
  p_limite integer default 20
)
returns table (
  id         uuid,
  recu_le    timestamptz,
  url        text,
  methode    text,
  entetes    jsonb,
  corps      text,
  traite     boolean,
  traite_le  timestamptz,
  note       text
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.recu_le, c.url, c.methode, c.entetes, c.corps,
         c.traite, c.traite_le, c.note
    from public.serdipay_webhooks_bruts c
   order by c.recu_le desc
   limit greatest(1, least(coalesce(p_limite, 20), 100));
$$;

comment on function public.serdipay_webhooks_recents(integer) is
  'Migration 188 — dernières captures brutes (diagnostic, service_role).';

revoke all on function public.serdipay_webhooks_recents(integer)
  from public, anon, authenticated;
grant execute on function public.serdipay_webhooks_recents(integer)
  to service_role;


-- ============================================================================
--  §4. MARQUER / PURGER
-- ============================================================================

create or replace function public.serdipay_webhook_marquer(
  p_id   uuid,
  p_note text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.serdipay_webhooks_bruts
     set traite    = true,
         traite_le = now(),
         note      = left(coalesce(p_note, note), 500)
   where id = p_id;
end;
$$;

revoke all on function public.serdipay_webhook_marquer(uuid, text)
  from public, anon, authenticated;
grant execute on function public.serdipay_webhook_marquer(uuid, text)
  to service_role;


create or replace function public.serdipay_webhook_purger(
  p_jours integer default 7
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n integer := 0;
begin
  delete from public.serdipay_webhooks_bruts
   where recu_le < now() - make_interval(days => greatest(coalesce(p_jours, 7), 0));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

comment on function public.serdipay_webhook_purger(integer) is
  'Migration 188 — supprime les captures de plus de N jours (7 par défaut).';

revoke all on function public.serdipay_webhook_purger(integer)
  from public, anon, authenticated;
grant execute on function public.serdipay_webhook_purger(integer)
  to service_role;


-- ============================================================================
--  §5. CONTRÔLE
-- ============================================================================

do $$
declare
  v_table integer;
  v_fonctions integer;
begin
  select count(*) into v_table
    from information_schema.tables
   where table_schema = 'public'
     and table_name = 'serdipay_webhooks_bruts';

  select count(*) into v_fonctions
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in (
       'serdipay_webhook_capturer',
       'serdipay_webhooks_recents',
       'serdipay_webhook_marquer',
       'serdipay_webhook_purger'
     );

  if v_table <> 1 or v_fonctions <> 4 then
    raise exception
      'Migration 188 incomplète : table=% (attendu 1), fonctions=% (attendu 4).',
      v_table, v_fonctions;
  end if;

  raise notice
    'Migration 188 OK : capture de webhooks SerdiPay + purge. Table réservée à service_role.';
end $$;
