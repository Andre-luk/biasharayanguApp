-- ============================================================================
--  BIASHARA YANGU — MIGRATION 186
--  COLLABORATEURS : DROIT D'ACCÈS CONDITIONNÉ AU PAIEMENT DU SUPPLÉMENT
--  ---------------------------------------------------------------------------
--  RÈGLE MÉTIER (demandée le 08/12/2026)
--    Une entreprise qui a payé 6 mois à 10 000 CDF n'a PAS le droit d'ajouter
--    des collaborateurs gratuitement. Chaque collaborateur ajouté coûte
--    2 500 CDF par mois restant :
--        6 mois restants → 6 × 2 500 = 15 000 CDF par collaborateur.
--    Tant que ce montant n'est pas réglé, les collaborateurs concernés sont
--    BLOQUÉS À LA CONNEXION (§8). Dès le règlement, ils entrent normalement.
--    Au renouvellement suivant, l'échéance avance : la couverture ne suffit
--    plus ⇒ il faut régler de nouveau le supplément du nouveau cycle.
--
--  TOUT EST EN BASE — aucune modification de l'application :
--    • §1  `collaborateur_couvertures`  (couvert jusqu'à quelle date)
--    • §1  `paiements_collaborateurs`   (historique des règlements)
--    • §2/§3/§4  calculs : facturable / montant dû / couvert
--    • §5  trigger `utilisateurs` : toute nouvelle fiche collaborateur démarre
--          NON COUVERTE (donc bloquée jusqu'au paiement)
--    • §6/§7  règlement (un collaborateur, ou toute l'entreprise)
--    • §8  `rpc_entreprises_de_utilisateur` : renvoie « SUSPENDU » au
--          collaborateur non couvert ⇒ l'application (qui n'est pas modifiée)
--          refuse la connexion via son middleware existant
--    • §9  vue de contrôle `v_collaborateurs_abonnement`
--
--  ⚠️ GRANDFATHERING : les collaborateurs DÉJÀ existants à l'exécution de ce
--     script sont marqués couverts jusqu'à l'échéance en cours. La règle
--     s'applique donc aux collaborateurs AJOUTÉS ENSUITE (aucune coupure
--     surprise sur les comptes en production).
--  ⚠️ Pendant l'ESSAI (ESSAI_7J), aucun supplément n'est réclamé.
--  ⚠️ IDEMPOTENT : relançable sans effet de bord.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);


-- ============================================================================
--  §1. TABLES DE COUVERTURE ET D'HISTORIQUE
-- ============================================================================

create table if not exists public.collaborateur_couvertures (
  utilisateur_id uuid primary key
                 references public.utilisateurs (id) on delete cascade,
  entreprise_id  uuid,
  -- NULL ou < échéance de l'entreprise ⇒ collaborateur NON couvert (bloqué)
  paye_jusqu_au  timestamptz,
  montant_regle  numeric(14, 2) not null default 0,
  derniere_ref   text,
  updated_at     timestamptz not null default now()
);

comment on table public.collaborateur_couvertures is
  'Migration 186 — jusqu''à quelle date le supplément collaborateur est payé. '
  'Aucune couverture suffisante ⇒ connexion du collaborateur refusée.';

alter table public.collaborateur_couvertures enable row level security;
-- Aucune policy : alimentée uniquement par les fonctions SECURITY DEFINER.


create table if not exists public.paiements_collaborateurs (
  id             uuid primary key default gen_random_uuid(),
  entreprise_id  uuid not null,
  utilisateur_id uuid not null references public.utilisateurs (id) on delete cascade,
  montant        numeric(14, 2) not null,
  mois_couverts  integer not null default 1,
  periode_fin    timestamptz,
  mode_paiement  text,
  reference      text,
  enregistre_par uuid,
  created_at     timestamptz not null default now()
);

comment on table public.paiements_collaborateurs is
  'Migration 186 — règlements du supplément collaborateur (2 500 CDF/mois).';

create index if not exists idx_paiements_collaborateurs_ent
  on public.paiements_collaborateurs (entreprise_id, created_at desc);

alter table public.paiements_collaborateurs enable row level security;


-- ============================================================================
--  §2. QUI EST UN COLLABORATEUR FACTURABLE ?
-- ============================================================================
--  Mêmes règles que `abonnement_collaborateurs_actifs`, mais SANS exclure le
--  patron par la colonne `role` : on l'écarte par `entreprises.owner_id`.

create or replace function public.collaborateur_facturable(
  p_utilisateur uuid
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.utilisateurs u
     where u.id = p_utilisateur
       and coalesce(u.valide, 1) <> 0
       -- Jamais un patron / un espace.
       and not exists (
         select 1 from public.entreprises e
          where e.id::text = u.id::text
             or e.owner_id::text = u.id::text
       )
       and coalesce(upper(btrim(u.new_role::text)), '') not in (
             'PROPRIETAIRE', 'SUPER_ADMIN', 'GESTIONNAIRE_COMPTES',
             'FINANCE_LAPERLE', 'SUPPORT', 'AGENT_TERRAIN'
           )
       and lower(coalesce(u.role::text, '')) not in ('super_admin', 'plateforme')
       and (u.entreprise_id is not null or u.parent_id is not null)
  );
$$;

comment on function public.collaborateur_facturable(uuid) is
  'Migration 186 — vrai si le compte est un collaborateur soumis au supplément.';

revoke all on function public.collaborateur_facturable(uuid) from public, anon;
grant execute on function public.collaborateur_facturable(uuid) to authenticated;


create or replace function public.collaborateur_entreprise(
  p_utilisateur uuid
)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(u.entreprise_id, p.entreprise_id)
    from public.utilisateurs u
    left join public.utilisateurs p on p.id = u.parent_id
   where u.id = p_utilisateur;
$$;

comment on function public.collaborateur_entreprise(uuid) is
  'Migration 186 — entreprise d''un collaborateur (la sienne, sinon celle du patron).';

revoke all on function public.collaborateur_entreprise(uuid) from public, anon;
grant execute on function public.collaborateur_entreprise(uuid) to authenticated;


-- ============================================================================
--  §3. COMBIEN DOIT-IL ?
-- ============================================================================
--  montant = 2 500 × nombre de MOIS restants du cycle déjà payé.
--  (6 mois restants → 6 × 2 500 = 15 000 par collaborateur.)

create or replace function public.collaborateur_montant_du(
  p_utilisateur uuid
)
returns numeric
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_e     public.entreprises%rowtype;
  v_cov   public.collaborateur_couvertures%rowtype;
  v_jours numeric;
  v_mois  integer;
begin
  if p_utilisateur is null or not public.collaborateur_facturable(p_utilisateur) then
    return 0;
  end if;

  select e.* into v_e
    from public.entreprises e
   where e.id = public.collaborateur_entreprise(p_utilisateur);

  if not found then
    return 0;
  end if;

  -- Rien à facturer : pas d'échéance, essai en cours, compte suspendu,
  -- abonnement déjà échu (le prochain cycle inclura le supplément).
  if v_e.date_expiration is null
     or v_e.statut in ('ESSAI_7J', 'SUSPENDU')
     or v_e.date_expiration <= now() then
    return 0;
  end if;

  select * into v_cov
    from public.collaborateur_couvertures c
   where c.utilisateur_id = p_utilisateur;

  if found
     and v_cov.paye_jusqu_au is not null
     and v_cov.paye_jusqu_au >= v_e.date_expiration - interval '1 minute' then
    return 0;
  end if;

  v_jours := extract(epoch from (v_e.date_expiration - now())) / 86400.0;
  v_mois  := greatest(1, round(v_jours / 30.0)::int);

  return round(public.abonnement_prix_collaborateur() * v_mois, 2);
end;
$$;

comment on function public.collaborateur_montant_du(uuid) is
  'Migration 186 — supplément dû par collaborateur : 2 500 × mois restants. '
  'Zéro s''il est déjà couvert ou si l''entreprise n''a aucun cycle payé d''avance.';

revoke all on function public.collaborateur_montant_du(uuid) from public, anon;
grant execute on function public.collaborateur_montant_du(uuid) to authenticated;


-- ============================================================================
--  §4. LE COLLABORATEUR EST-IL COUVERT ?
-- ============================================================================

create or replace function public.collaborateur_est_couvert(
  p_utilisateur uuid
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.collaborateur_montant_du(p_utilisateur), 0) <= 0.009;
$$;

comment on function public.collaborateur_est_couvert(uuid) is
  'Migration 186 — vrai si aucun supplément n''est dû (accès autorisé).';

revoke all on function public.collaborateur_est_couvert(uuid) from public, anon;
grant execute on function public.collaborateur_est_couvert(uuid) to authenticated;


-- ============================================================================
--  §5. TOUTE NOUVELLE FICHE COLLABORATEUR DÉMARRE NON COUVERTE
-- ============================================================================

create or replace function public.collaborateur_couverture_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ent uuid;
begin
  if not public.collaborateur_facturable(new.id) then
    return new;
  end if;

  v_ent := public.collaborateur_entreprise(new.id);

  insert into public.collaborateur_couvertures
    (utilisateur_id, entreprise_id, paye_jusqu_au, montant_regle, updated_at)
  values
    (new.id, v_ent, null, 0, now())
  on conflict (utilisateur_id) do update
    set entreprise_id = excluded.entreprise_id,
        updated_at    = now();

  return new;
end;
$$;

comment on function public.collaborateur_couverture_sync() is
  'Migration 186 — crée la ligne de couverture (non payée) d''un collaborateur.';

revoke all on function public.collaborateur_couverture_sync() from public, anon, authenticated;

drop trigger if exists trg_collaborateur_couverture on public.utilisateurs;
create trigger trg_collaborateur_couverture
  after insert or update of valide, parent_id, entreprise_id, new_role, role
  on public.utilisateurs
  for each row execute function public.collaborateur_couverture_sync();


-- ============================================================================
--  §6. RÉGLER LE SUPPLÉMENT D'UN COLLABORATEUR
-- ============================================================================

create or replace function public.rpc_collaborateur_regler(
  p_utilisateur uuid,
  p_montant     numeric default null,
  p_mode        text default 'Espèces',
  p_reference   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_e       public.entreprises%rowtype;
  v_du      numeric;
  v_montant numeric;
  v_mois    integer;
  v_est_owner boolean := false;
begin
  if p_utilisateur is null then
    raise exception 'UTILISATEUR_REQUIS';
  end if;

  if not public.collaborateur_facturable(p_utilisateur) then
    return jsonb_build_object('ok', true, 'du', 0,
      'message', 'Ce compte n''est pas un collaborateur facturable.');
  end if;

  select e.* into v_e from public.entreprises e
   where e.id = public.collaborateur_entreprise(p_utilisateur);

  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  -- Droit : la plateforme uniquement (finance / éditeur SQL). Un patron ne
  -- peut PAS déclarer un paiement qu'il n'a pas versé.
  if auth.uid() is not null and not public.est_plateforme() then
    raise exception
      'ACCES_REFUSE|Seule la plateforme (finance) peut encaisser le supplément collaborateur.';
  end if;

  v_du := public.collaborateur_montant_du(p_utilisateur);

  if v_du <= 0.009 then
    return jsonb_build_object('ok', true, 'deja', true, 'du', 0,
      'echeance', v_e.date_expiration);
  end if;

  v_montant := round(coalesce(p_montant, v_du), 2);

  if v_montant < v_du - 0.01 then
    raise exception
      'MONTANT_INSUFFISANT|Il faut % % (2 500 CDF × mois restants) pour ce collaborateur.',
      v_du, coalesce(v_e.devise, 'CDF');
  end if;

  v_mois := greatest(1, round(v_du / nullif(public.abonnement_prix_collaborateur(), 0))::int);

  insert into public.collaborateur_couvertures
    (utilisateur_id, entreprise_id, paye_jusqu_au, montant_regle, derniere_ref, updated_at)
  values
    (p_utilisateur, v_e.id, v_e.date_expiration, v_montant,
     nullif(btrim(p_reference), ''), now())
  on conflict (utilisateur_id) do update
    set entreprise_id = excluded.entreprise_id,
        paye_jusqu_au = excluded.paye_jusqu_au,
        montant_regle = public.collaborateur_couvertures.montant_regle + excluded.montant_regle,
        derniere_ref  = coalesce(excluded.derniere_ref, public.collaborateur_couvertures.derniere_ref),
        updated_at    = now();

  insert into public.paiements_collaborateurs
    (entreprise_id, utilisateur_id, montant, mois_couverts, periode_fin,
     mode_paiement, reference, enregistre_par)
  values
    (v_e.id, p_utilisateur, v_montant, v_mois, v_e.date_expiration,
     nullif(btrim(p_mode), ''), nullif(btrim(p_reference), ''), auth.uid());

  begin
    insert into public.journal_audit (id, entreprise_id, action, utilisateur_id, details, created_at)
    values (gen_random_uuid(), v_e.id, 'COLLABORATEUR_REGLE', auth.uid(),
            jsonb_build_object('utilisateur_id', p_utilisateur,
                               'montant', v_montant, 'mois', v_mois,
                               'couvert_jusqu_au', v_e.date_expiration,
                               'mode', p_mode, 'reference', p_reference),
            now());
  exception when others then null;
  end;

  return jsonb_build_object(
    'ok', true, 'deja', false,
    'utilisateur_id', p_utilisateur,
    'montant', v_montant, 'mois', v_mois,
    'couvert_jusqu_au', v_e.date_expiration);
end;
$$;

comment on function public.rpc_collaborateur_regler(uuid, numeric, text, text) is
  'Migration 186 — encaisse le supplément d''un collaborateur (2 500 CDF × mois '
  'restants) et l''autorise immédiatement.';

revoke all on function public.rpc_collaborateur_regler(uuid, numeric, text, text)
  from public, anon;
grant execute on function public.rpc_collaborateur_regler(uuid, numeric, text, text)
  to authenticated;


-- ============================================================================
--  §7. RÉGLER TOUS LES COLLABORATEURS D'UNE ENTREPRISE
-- ============================================================================

create or replace function public.rpc_collaborateurs_regler(
  p_entreprise uuid,
  p_montant    numeric default null,
  p_mode       text default 'Espèces',
  p_reference  text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total numeric := 0;
  v_nb    integer := 0;
  v_un    numeric;
  v_ids   uuid[] := '{}';
  v_res   jsonb := '[]'::jsonb;
  v_r     record;
begin
  if p_entreprise is null then
    raise exception 'ENTREPRISE_REQUISE';
  end if;

  if auth.uid() is not null and not public.est_plateforme() then
    raise exception
      'ACCES_REFUSE|Seule la plateforme (finance) peut encaisser le supplément collaborateur.';
  end if;

  for v_r in
    select u.id
      from public.utilisateurs u
     where public.collaborateur_facturable(u.id)
       and public.collaborateur_entreprise(u.id) = p_entreprise
     order by u.email
  loop
    v_un := public.collaborateur_montant_du(v_r.id);
    if v_un > 0.009 then
      v_total := v_total + v_un;
      v_nb    := v_nb + 1;
      v_ids   := v_ids || v_r.id;
    end if;
  end loop;

  if v_nb = 0 then
    return jsonb_build_object('ok', true, 'deja', true, 'nombre', 0, 'total', 0);
  end if;

  if p_montant is not null and round(p_montant, 2) < v_total - 0.01 then
    raise exception
      'MONTANT_INSUFFISANT|% collaborateur(s) à régler : % CDF au total.',
      v_nb, v_total;
  end if;

  -- Règlement collaborateur par collaborateur (même code que §6).
  for v_r in select unnest(v_ids) as id loop
    v_res := v_res || public.rpc_collaborateur_regler(v_r.id, null, p_mode, p_reference);
  end loop;

  return jsonb_build_object(
    'ok', true, 'deja', false,
    'nombre', v_nb, 'total', v_total,
    'details', v_res);
end;
$$;

comment on function public.rpc_collaborateurs_regler(uuid, numeric, text, text) is
  'Migration 186 — règle tous les collaborateurs non couverts d''une entreprise.';

revoke all on function public.rpc_collaborateurs_regler(uuid, numeric, text, text)
  from public, anon;
grant execute on function public.rpc_collaborateurs_regler(uuid, numeric, text, text)
  to authenticated;


-- ============================================================================
--  §8. LE VERROU DE CONNEXION (dans la fonction déjà appelée par l'application)
-- ============================================================================
--  L'application lit `rpc_entreprises_de_utilisateur` à chaque connexion.
--  Un collaborateur non couvert reçoit la ligne avec `statut = 'SUSPENDU'` :
--  le middleware existant bloque alors l'accès (aucune ligne de code à
--  changer côté Flutter).

drop function if exists public.rpc_entreprises_de_utilisateur(uuid);

create or replace function public.rpc_entreprises_de_utilisateur(
  p_user_id uuid default null
)
returns table (
  entreprise_id   uuid,
  nom             text,
  statut          text,
  date_expiration timestamptz,
  solde_restant   numeric,
  activation_etape text
)
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_cible      uuid;
  v_entreprise uuid;
  v_bloque     boolean := false;
begin
  if auth.uid() is null then
    raise exception 'ACCES_REFUSE';
  end if;

  v_cible := coalesce(p_user_id, auth.uid());

  if v_cible <> auth.uid() then
    if not exists (
      select 1 from public.utilisateurs u
      where u.id = auth.uid() and u.role = 'admin'
    ) then
      raise exception 'ACCES_REFUSE';
    end if;
  end if;

  select coalesce(utilisateur.entreprise_id, patron.entreprise_id)
    into v_entreprise
    from public.utilisateurs utilisateur
    left join public.utilisateurs patron
           on patron.id = utilisateur.parent_id
   where utilisateur.id = v_cible;

  if v_entreprise is null then
    return;
  end if;

  -- 🔒 Migration 186 : collaborateur dont le supplément n'est pas payé.
  --    On ne bloque que la personne concernée (jamais le patron).
  if v_cible = auth.uid()
     and public.collaborateur_facturable(v_cible)
     and not public.collaborateur_est_couvert(v_cible) then
    v_bloque := true;
  end if;

  return query
    select e.id,
           e.nom,
           case when v_bloque then 'SUSPENDU' else e.statut::text end,
           e.date_expiration,
           e.solde_restant,
           case when v_bloque then 'restreint' else e.activation_etape end
      from public.entreprises e
     where e.id = v_entreprise;
end;
$$;

comment on function public.rpc_entreprises_de_utilisateur(uuid) is
  'Module 1/17 + migration 186 — entreprise d''un utilisateur. Renvoie « SUSPENDU » '
  'au collaborateur dont le supplément (2 500 CDF/mois restant) n''est pas réglé.';

revoke all on function public.rpc_entreprises_de_utilisateur(uuid) from public;
revoke all on function public.rpc_entreprises_de_utilisateur(uuid) from anon;
grant execute on function public.rpc_entreprises_de_utilisateur(uuid) to authenticated;


-- ============================================================================
--  §9. VUE DE CONTRÔLE (propriétaire / plateforme)
-- ============================================================================

create or replace view public.v_collaborateurs_abonnement as
select
  u.id                                              as utilisateur_id,
  coalesce(u.email, '')                             as email,
  coalesce(nullif(btrim(u.nom), ''), u.email)       as nom,
  public.collaborateur_entreprise(u.id)             as entreprise_id,
  e.nom                                             as entreprise_nom,
  e.date_expiration,
  c.paye_jusqu_au,
  public.collaborateur_montant_du(u.id)             as montant_du,
  public.collaborateur_est_couvert(u.id)            as autorise
from public.utilisateurs u
join public.entreprises e on e.id = public.collaborateur_entreprise(u.id)
left join public.collaborateur_couvertures c on c.utilisateur_id = u.id
where public.collaborateur_facturable(u.id);

comment on view public.v_collaborateurs_abonnement is
  'Migration 186 — état de couverture de chaque collaborateur facturable.';

-- ⚠️ Réservée à la plateforme : la vue couvre TOUTES les entreprises, elle ne
--    doit jamais être lisible par un simple compte connecté.
revoke all on public.v_collaborateurs_abonnement from public, anon, authenticated;
grant select on public.v_collaborateurs_abonnement to service_role;


-- ============================================================================
--  §10. GRANDFATHERING — les collaborateurs DÉJÀ présents restent couverts
-- ============================================================================
--  Sans cela, tous les collaborateurs actifs de toutes les entreprises
--  seraient bloqués dès l'exécution du script.

insert into public.collaborateur_couvertures
  (utilisateur_id, entreprise_id, paye_jusqu_au, montant_regle, updated_at)
select u.id,
       e.id,
       e.date_expiration,
       0,
       now()
  from public.utilisateurs u
  join public.entreprises e on e.id = public.collaborateur_entreprise(u.id)
 where public.collaborateur_facturable(u.id)
   and e.date_expiration is not null
   and e.date_expiration > now()
on conflict (utilisateur_id) do nothing;


-- ============================================================================
--  CONTRÔLE FINAL (seul résultat affiché par l'éditeur SQL)
-- ============================================================================
select ord, info, valeur
  from (
    select 1 as ord, 'prix par collaborateur (CDF/mois)' as info,
           public.abonnement_prix_collaborateur()::text as valeur
    union all
    select 2, 'collaborateurs facturables (toutes entreprises)',
           (select count(*)::text from public.v_collaborateurs_abonnement)
    union all
    select 3, 'dont bloqués (supplément impayé)',
           (select count(*)::text from public.v_collaborateurs_abonnement
             where autorise = false)
    union all
    select 4, 'collaborateurs Portes Ouvertes',
           (select count(*)::text from public.v_collaborateurs_abonnement
             where entreprise_id = 'e699430f-2010-4ca2-af58-10074a10d695')
    union all
    select 5, 'montant dû Portes Ouvertes',
           (select coalesce(sum(montant_du), 0)::text
              from public.v_collaborateurs_abonnement
             where entreprise_id = 'e699430f-2010-4ca2-af58-10074a10d695')
    union all
    select 6, 'échéance Portes Ouvertes',
           (select coalesce(to_char(date_expiration, 'DD/MM/YYYY HH24:MI'), '-')
              from public.entreprises
             where id = 'e699430f-2010-4ca2-af58-10074a10d695')
  ) t
 order by ord;
