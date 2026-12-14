-- ============================================================================
--  BIASHARA YANGU — MIGRATION 187
--  WEBHOOK SERDIPAY : CONFIRMATION ATOMIQUE, IDEMPOTENTE ET COUVERTURE DES
--  COLLABORATEURS INCLUS DANS LE PAIEMENT
--  ---------------------------------------------------------------------------
--  DIAGNOSTIC (11/12/2026)
--    Un paiement réellement encaissé par SerdiPay est resté `en_attente`
--    malgré une `provider_reference` présente, et l'abonnement a dû être
--    rattrapé à la main. Causes identifiées dans le code livré :
--
--      A. `rpc_serdipay_ouvrir` existe en DEUX versions (5 et 6 arguments).
--         L'Edge Function envoie toujours `p_montant` : PostgREST choisit donc
--         la version de la migration 92, qui n'ouvre PAS le cycle suivant et
--         accepte n'importe quelle avance. Le correctif 185 était contourné :
--         le montant enregistré pouvait être inférieur au cycle attendu, et la
--         confirmation échouait (`MONTANT_INCORRECT`).
--
--      B. La migration 185 a RÉINTRODUIT la régression corrigée par 130 :
--         l'acteur emprunté est choisi sur `new_role = 'FINANCE_LAPERLE'` sans
--         exiger l'ancien `role = 'admin'`, pourtant requis par le moteur.
--         → `ACCES_REFUSE`, transaction annulée, paiement `en_attente` à
--         chaque rejeu, en silence.
--
--      C. En cas de montant incorrect, la fonction faisait
--         `update … statut = 'echoue'` PUIS `raise exception`. PostgreSQL
--         annule l'update : le refus n'était jamais enregistré.
--
--      D. Aucune couverture de collaborateur n'était écrite. Depuis 186,
--         chaque renouvellement avance `date_expiration` sans avancer
--         `collaborateur_couvertures` : tous les collaborateurs seraient
--         bloqués au cycle suivant.
--
--      E. Le montant reçu n'était pas conservé (`montant_recu` inexistant) et
--         la devise n'était jamais comparée.
--
--  CE QUE FAIT CETTE MIGRATION
--    §1  Colonnes d'instantané sur `paiements_serdipay` (supplément, liste des
--        collaborateurs inclus, montant/devise réellement reçus, couverture).
--    §2  `abonnement_collaborateurs_ids()` : MÊME règle que
--        `abonnement_collaborateurs_actifs()` (migration 145), mais renvoie
--        les identifiants — indispensable pour couvrir exactement ceux qui
--        sont facturés. `_actifs()` devient un simple comptage de cette liste.
--    §3  `rpc_serdipay_ouvrir` : UNE SEULE signature (6 arguments), avec la
--        logique 185 (ouverture du cycle au tarif courant) et l'instantané.
--    §4  `rpc_serdipay_confirmer` : réécrite.
--          • verrou `for update` + idempotence (déjà payé → `deja:true`) ;
--          • transitions autorisées : `en_attente`/`expire` → `paye` ;
--            `echoue`/`annule` → JAMAIS crédité ;
--          • comparaison MONTANT (refus si inférieur), DEVISE et RÉFÉRENCE
--            FOURNISSEUR ; le refus est PERSISTÉ (plus de `raise` qui annule) ;
--          • crédit par le moteur existant `rpc_abonnement_enregistrer_paiement`
--            (aucun calcul de cycle réécrit) ;
--          • acteur emprunté conforme au moteur (correctif 130 CONSERVÉ) ;
--          • surplus (frais SerdiPay) → jours, comme en 185 ;
--          • couverture des collaborateurs inclus, dans LA MÊME TRANSACTION,
--            et seulement si le cycle est intégralement réglé ;
--          • audit complet (sans téléphone ni secret).
--    §5  Droits : confirmation réservée à `service_role`.
--    §6  Contrôles finaux.
--
--  ⚠️ PRÉREQUIS : migrations 79, 115, 130, 185 et 186 exécutées.
--  ⚠️ AUCUN PRIX EN DUR : les montants viennent de `abonnement_prix_base`,
--     `abonnement_supplement_collaborateurs` et `abonnement_prix_collaborateur`.
--  ⚠️ AUCUN BACKFILL : cette migration ne modifie aucun abonnement existant.
--  ⚠️ IDEMPOTENTE : relançable sans effet de bord.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);


-- ============================================================================
--  §0. PRÉREQUIS
-- ============================================================================

do $$
begin
  if to_regclass('public.paiements_serdipay') is null then
    raise exception
      'Migration 79 absente : la table paiements_serdipay est introuvable.';
  end if;

  if to_regclass('public.collaborateur_couvertures') is null then
    raise exception
      'Migration 186 absente : collaborateur_couvertures est introuvable. '
      'Exécutez 20260916000186_collaborateurs_supplement_obligatoire.sql AVANT 187.';
  end if;

  if to_regproc('public.collaborateur_facturable') is null
     or to_regproc('public.collaborateur_entreprise') is null then
    raise exception
      'Migration 186 incomplète : collaborateur_facturable / collaborateur_entreprise manquants.';
  end if;

  if to_regproc('public.abonnement_prix_base') is null
     or to_regproc('public.abonnement_supplement_collaborateurs') is null
     or to_regproc('public.abonnement_prix_collaborateur') is null then
    raise exception
      'Fonctions de tarification absentes : exécutez les migrations 109, 128 et 145.';
  end if;

  if to_regproc('public.abonnement_ouvrir_cycle_suivant') is null
     or to_regproc('public.abonnement_ajouter_jours_proportionnels') is null then
    raise exception
      'Migration 185 absente : abonnement_ouvrir_cycle_suivant / '
      'abonnement_ajouter_jours_proportionnels introuvables. Exécutez '
      '20260916000185_abonnement_100_pourcent_automatique.sql AVANT 187.';
  end if;

  if to_regproc('public.rpc_abonnement_enregistrer_paiement') is null then
    raise exception
      'Moteur d''abonnement absent : exécutez la migration 0115 (ou plus récente).';
  end if;
end $$;


-- ============================================================================
--  §1. INSTANTANÉ DU PAIEMENT
-- ============================================================================
--  Ce qui a été facturé au moment de l'ouverture ne doit pas être recalculé à
--  la confirmation : le tarif ou l'équipe peut avoir changé entre-temps.

alter table public.paiements_serdipay
  add column if not exists montant_supplement numeric(14, 2) not null default 0,
  add column if not exists collaborateurs_inclus uuid[] not null default '{}',
  add column if not exists montant_recu numeric(14, 2),
  add column if not exists devise_recue text,
  add column if not exists couverture_maj jsonb;

comment on column public.paiements_serdipay.montant_supplement is
  'Migration 187 — part « collaborateurs » incluse dans le montant facturé (0 = aucune).';
comment on column public.paiements_serdipay.collaborateurs_inclus is
  'Migration 187 — collaborateurs facturés dans ce paiement. Seuls ceux-là peuvent être couverts.';
comment on column public.paiements_serdipay.montant_recu is
  'Migration 187 — montant réellement confirmé par SerdiPay (frais éventuels inclus).';
comment on column public.paiements_serdipay.devise_recue is
  'Migration 187 — devise confirmée par SerdiPay, si fournie par le fournisseur.';
comment on column public.paiements_serdipay.couverture_maj is
  'Migration 187 — collaborateurs couverts et échéance appliquée lors de la confirmation.';


-- ============================================================================
--  §2. LA LISTE DES COLLABORATEURS FACTURÉS (une seule source de vérité)
-- ============================================================================
--  Reprise EXACTE de la règle de `abonnement_collaborateurs_actifs`
--  (migration 145) : mêmes exclusions, mêmes comparaisons en texte.
--  L'intérêt : facturer N collaborateurs et en couvrir N — jamais N+1 ni N-1.

create or replace function public.abonnement_collaborateurs_ids(
  p_entreprise uuid
)
returns uuid[]
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_patron uuid;
  v_ids    uuid[] := '{}';
begin
  if p_entreprise is null then
    return '{}'::uuid[];
  end if;

  select coalesce(e.owner_id, p_entreprise)
    into v_patron
    from public.entreprises e
   where e.id = p_entreprise;

  if v_patron is null then
    return '{}'::uuid[];
  end if;

  select coalesce(array_agg(distinct u.id), '{}'::uuid[])
    into v_ids
    from public.utilisateurs u
   where coalesce(u.valide, 1) <> 0
     -- Le patron n'est JAMAIS un collaborateur facturé.
     and u.id <> v_patron
     and u.id <> p_entreprise
     and lower(coalesce(u.role::text, '')) not in (
           'admin', 'super_admin', 'plateforme'
         )
     and (
       u.entreprise_id::text = p_entreprise::text
       -- Repli historique : rattaché au patron sans entreprise.
       or (u.entreprise_id is null and u.parent_id::text = v_patron::text)
     );

  return coalesce(v_ids, '{}'::uuid[]);
end;
$$;

comment on function public.abonnement_collaborateurs_ids(uuid) is
  'Migration 187 — identifiants des collaborateurs facturables (même règle que '
  'abonnement_collaborateurs_actifs, migration 145).';

revoke all on function public.abonnement_collaborateurs_ids(uuid)
  from public, anon;
grant execute on function public.abonnement_collaborateurs_ids(uuid)
  to authenticated;


-- Le comptage devient un simple cardinal de la MÊME liste : impossible de
-- facturer un collaborateur qui ne serait pas dans la liste couverte.
create or replace function public.abonnement_collaborateurs_actifs(
  p_entreprise uuid
)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
           cardinality(public.abonnement_collaborateurs_ids(p_entreprise)),
           0
         );
$$;

comment on function public.abonnement_collaborateurs_actifs(uuid) is
  'Module 26 / 187 — nombre de collaborateurs facturables (cardinal de '
  'abonnement_collaborateurs_ids, donc strictement la même liste).';

revoke all on function public.abonnement_collaborateurs_actifs(uuid)
  from public, anon;
grant execute on function public.abonnement_collaborateurs_actifs(uuid)
  to authenticated;


-- ============================================================================
--  §3. OUVRIR UN PAIEMENT — UNE SEULE SIGNATURE
-- ============================================================================
--  ⚠️ L'ancienne version à 5 arguments est SUPPRIMÉE. Sinon PostgREST peut
--     choisir l'une ou l'autre selon les clés envoyées, et deux comportements
--     de tarification coexistent (cause A du diagnostic).

drop function if exists public.rpc_serdipay_ouvrir(
  text, uuid, text, text, uuid
);

create or replace function public.rpc_serdipay_ouvrir(
  p_objet         text,
  p_objet_id      uuid default null,
  p_telephone     text default null,
  p_operateur     text default null,
  p_entreprise_id uuid default null,
  p_montant       numeric default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user     uuid := auth.uid();
  v_ent      uuid;
  v_ligne    public.entreprises%rowtype;
  v_objet    text := lower(btrim(coalesce(p_objet, 'abonnement')));
  v_montant  numeric := 0;
  v_devise   text := 'CDF';
  v_type     text := 'SOLDE';
  v_tel      text;
  v_op       text;
  v_ref      text;
  v_id       uuid;
  v_expire   timestamptz;
  v_supp     numeric := 0;
  v_ids      uuid[] := '{}';
  v_statut_av text;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE';
  end if;

  -- Entreprise : celle de l'espace actif, ou une entreprise explicitement
  -- autorisée (la sienne, plateforme, ou agent rattaché au dossier).
  v_ent := public.mon_entreprise_id();

  if p_entreprise_id is not null then
    if p_entreprise_id = v_ent then
      v_ent := p_entreprise_id;
    elsif public.est_plateforme() then
      v_ent := p_entreprise_id;
    elsif public.agent_de_entreprise(p_entreprise_id) then
      v_ent := p_entreprise_id;
    else
      raise exception 'ENTREPRISE_REFUSEE';
    end if;
  end if;

  if v_ent is null then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  select * into v_ligne from public.entreprises where id = v_ent;
  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  v_devise := coalesce(nullif(btrim(v_ligne.devise), ''), 'CDF');

  v_tel := nullif(regexp_replace(coalesce(p_telephone, ''), '[^0-9]', '', 'g'), '');
  if v_tel is null or length(v_tel) < 9 or length(v_tel) > 15 then
    raise exception 'TELEPHONE_INVALIDE';
  end if;

  v_op := nullif(lower(btrim(coalesce(p_operateur, ''))), '');

  -- MONTANT : toujours calculé ici, jamais dicté par le client.
  if v_objet = 'facture' then
    if p_objet_id is null then
      raise exception 'OBJET_REQUIS';
    end if;

    select coalesce(f.solde_restant, 0)
      into v_montant
      from public.factures_abonnement f
     where f.id = p_objet_id
       and f.entreprise_id = v_ent;

    if v_montant is null then
      raise exception 'FACTURE_INTROUVABLE';
    end if;

  elsif v_objet = 'abonnement' then
    -- Correctif 185 : plus de montant périmé. Si aucun cycle n'est ouvert,
    -- on l'ouvre au tarif du moment (base + collaborateurs) AVANT de chiffrer.
    if coalesce(v_ligne.solde_restant, 0) <= 0.001 then
      v_statut_av := v_ligne.statut::text;
      begin
        perform public.abonnement_ouvrir_cycle_suivant(v_ent, 1);
      exception when others then
        -- Prix absent, compte suspendu… : on retombe sur le solde réel.
        null;
      end;
      select * into v_ligne from public.entreprises where id = v_ent;

      -- 187 : ouvrir un cycle à encaisser ne doit PAS couper l'accès en cours.
      -- Si l'échéance est encore future, on CONSERVE le statut d'avant
      -- (ACTIF, ESSAI_7J…) : le solde restant suffit à signaler le paiement dû.
      if v_statut_av is not null
         and v_statut_av <> 'SUSPENDU'
         and v_ligne.date_expiration is not null
         and v_ligne.date_expiration > now()
         and v_ligne.statut <> 'SUSPENDU' then
        update public.entreprises
           set statut = v_statut_av::public.statut_abonnement_enum,
               updated_at = now()
         where id = v_ent;
        v_ligne.statut := v_statut_av::public.statut_abonnement_enum;
      end if;
    end if;

    v_montant := coalesce(v_ligne.solde_restant, 0);

    -- AVANCE : le client peut payer une PARTIE du solde, jamais plus.
    if p_montant is not null and p_montant > 0 then
      if p_montant > v_montant + 0.01 then
        raise exception 'MONTANT_INCORRECT';
      end if;
      v_montant := round(p_montant, 2);
    end if;

  else
    raise exception 'OBJET_INVALIDE';
  end if;

  if v_montant <= 0 then
    raise exception 'SOLDE_NUL';
  end if;

  -- Type attendu par le moteur d'abonnement.
  v_type := case
              when coalesce(v_ligne.montant_deja_paye, 0) > 0 then 'SOLDE'
              when v_montant < coalesce(v_ligne.solde_restant, 0) - 0.01 then 'AVANCE'
              when v_ligne.date_activation is null then 'AVANCE'
              else 'RENOUVELLEMENT'
            end;

  -- INSTANTANÉ : ce qui est facturé maintenant sera couvert à la confirmation.
  -- Le supplément n'est retenu que s'il fait réellement partie du cycle ouvert.
  if v_objet = 'abonnement'
     and coalesce(v_ligne.supplement_collaborateurs, 0) > 0.009 then
    v_supp := round(v_ligne.supplement_collaborateurs, 2);
    v_ids  := public.abonnement_collaborateurs_ids(v_ent);
  end if;

  v_ref := public.serdipay_reference();

  insert into public.paiements_serdipay (
    reference, entreprise_id, utilisateur_id, objet, objet_id,
    montant, devise, type_paiement, telephone, operateur, statut,
    montant_supplement, collaborateurs_inclus
  ) values (
    v_ref, v_ent, v_user, v_objet, p_objet_id,
    v_montant, v_devise, v_type, v_tel, v_op, 'en_attente',
    v_supp, coalesce(v_ids, '{}'::uuid[])
  )
  returning id, expire_le into v_id, v_expire;

  begin
    insert into public.journal_audit (entreprise_id, action, utilisateur_id, details)
    values (
      v_ent, 'SERDIPAY_INITIE', v_user,
      jsonb_build_object(
        'reference', v_ref,
        'objet', v_objet,
        'montant', v_montant,
        'devise', v_devise,
        'supplement_collaborateurs', v_supp,
        'collaborateurs_inclus', coalesce(cardinality(v_ids), 0),
        'operateur', v_op
      )
    );
  exception when others then null;
  end;

  return jsonb_build_object(
    'id', v_id,
    'reference', v_ref,
    'entreprise_id', v_ent,
    'objet', v_objet,
    'objet_id', p_objet_id,
    'montant', v_montant,
    'devise', v_devise,
    'type_paiement', v_type,
    'telephone', v_tel,
    'operateur', v_op,
    'statut', 'en_attente',
    'expire_le', v_expire,
    'supplement_collaborateurs', v_supp,
    'collaborateurs_inclus', coalesce(cardinality(v_ids), 0)
  );
end;
$$;

comment on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid, numeric) is
  'Migration 187 — ouvre un paiement SerdiPay. Une seule signature : montant '
  'calculé en base, cycle ouvert au tarif courant si besoin, instantané du '
  'supplément et des collaborateurs facturés.';

revoke all on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid, numeric)
  from public, anon;
grant execute on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid, numeric)
  to authenticated;


-- ============================================================================
--  §4. CONFIRMER UN PAIEMENT — ATOMIQUE, IDEMPOTENT, SANS DOUBLE CRÉDIT
-- ============================================================================
--  ⚠️ L'ancienne version à 5 arguments est SUPPRIMÉE : avec des paramètres
--     supplémentaires, `create or replace` créerait une SURCHARGE, et les
--     appels à 5 clés continueraient d'utiliser l'ancien code (cause B/C).
--     Les appels existants (migration 131, route /statut) utilisent les valeurs
--     par défaut de la nouvelle signature.

drop function if exists public.rpc_serdipay_confirmer(
  text, text, text, numeric, jsonb
);

create or replace function public.rpc_serdipay_confirmer(
  p_reference            text,
  p_statut               text,
  p_provider_reference   text default null,
  p_montant_recu         numeric default null,
  p_payload              jsonb default null,
  p_devise_recue         text default null,
  p_verifie_fournisseur  boolean default false,
  p_source               text default 'webhook'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ligne        public.paiements_serdipay%rowtype;
  v_statut       text := lower(btrim(coalesce(p_statut, 'paye')));
  v_acteur       uuid;
  v_e            public.entreprises%rowtype;
  v_mode         text;
  v_recu         numeric;
  v_extra        numeric := 0;
  v_surplus      jsonb := '{}'::jsonb;
  v_echeance_av  timestamptz;
  v_ids          uuid[] := '{}';
  v_couverts     uuid[] := '{}';
  v_prix_collab  numeric := 0;
  v_mois         integer := 1;
  v_couverture   jsonb := '{}'::jsonb;
begin
  if v_statut not in ('paye', 'echoue', 'annule', 'expire') then
    raise exception 'STATUT_INVALIDE';
  end if;

  -- ── Verrou : deux webhooks simultanés ne créditent jamais deux fois ──────
  select * into v_ligne
    from public.paiements_serdipay
   where reference = btrim(p_reference)
   for update;

  if not found then
    raise exception 'REFERENCE_INCONNUE';
  end if;

  -- ── Déjà payé : idempotence stricte ─────────────────────────────────────
  if v_ligne.statut = 'paye' then
    select * into v_e from public.entreprises where id = v_ligne.entreprise_id;
    return jsonb_build_object(
      'ok', true,
      'deja', true,
      'reference', v_ligne.reference,
      'statut', 'paye',
      'montant', v_ligne.montant,
      'date_expiration', v_e.date_expiration,
      'collaborateurs_couverts', coalesce(v_ligne.couverture_maj -> 'collaborateurs', '[]'::jsonb)
    );
  end if;

  -- ── Statut NON payé : on enregistre, on ne crédite RIEN ────────────────
  if v_statut <> 'paye' then
    if v_ligne.statut in ('echoue', 'annule', 'expire') then
      return jsonb_build_object(
        'ok', true,
        'deja', true,
        'reference', v_ligne.reference,
        'statut', v_ligne.statut
      );
    end if;

    update public.paiements_serdipay
       set statut          = v_statut,
           motif_echec     = case when v_statut in ('echoue', 'expire')
                                  then 'REFUSE_FOURNISSEUR'
                                  else motif_echec end,
           webhook_payload = coalesce(p_payload, webhook_payload),
           provider_reference = coalesce(
             nullif(btrim(p_provider_reference), ''), provider_reference)
     where id = v_ligne.id;

    return jsonb_build_object(
      'ok', true,
      'deja', false,
      'reference', v_ligne.reference,
      'statut', v_statut
    );
  end if;

  -- ── Un paiement échoué ou annulé ne peut PAS être réactivé par un rejeu ──
  --    (l'argent encaissé est traité par l'opérateur, jamais par le webhook).
  if v_ligne.statut in ('echoue', 'annule') then
    return jsonb_build_object(
      'ok', false,
      'deja', false,
      'code', 'PAIEMENT_TERMINE',
      'reference', v_ligne.reference,
      'statut', v_ligne.statut,
      'message', 'Ce paiement est déjà terminal (échoué ou annulé) : aucun crédit automatique.'
    );
  end if;

  -- `en_attente` et `expire` (intention expirée mais payée ensuite) sont OK.

  -- ── Référence fournisseur : le fournisseur ne peut pas la changer ──────
  if v_ligne.provider_reference is not null
     and nullif(btrim(p_provider_reference), '') is not null
     and v_ligne.provider_reference <> btrim(p_provider_reference) then
    return jsonb_build_object(
      'ok', false,
      'deja', false,
      'code', 'REFERENCE_FOURNISSEUR_DIFFERENTE',
      'reference', v_ligne.reference,
      'message', 'La référence fournisseur ne correspond pas à celle enregistrée : aucun crédit.'
    );
  end if;

  -- ── Montant : jamais crédité sur la foi d'un corps non vérifié ─────────
  if p_montant_recu is null and not coalesce(p_verifie_fournisseur, false) then
    return jsonb_build_object(
      'ok', false,
      'deja', false,
      'code', 'MONTANT_NON_VERIFIABLE',
      'reference', v_ligne.reference,
      'message', 'Montant absent et paiement non vérifié chez SerdiPay : aucun crédit.'
    );
  end if;

  v_recu := round(coalesce(p_montant_recu, v_ligne.montant), 2);

  -- ── Devise (si le fournisseur la communique) ────────────────────────────
  if nullif(btrim(p_devise_recue), '') is not null
     and upper(btrim(p_devise_recue)) <> upper(v_ligne.devise) then
    -- On PERSISTE le refus : plus de `raise` qui annulerait l'update.
    update public.paiements_serdipay
       set statut          = 'echoue',
           motif_echec     = 'DEVISE_INCORRECTE',
           devise_recue    = left(btrim(p_devise_recue), 12),
           montant_recu    = v_recu,
           webhook_payload = coalesce(p_payload, webhook_payload)
     where id = v_ligne.id;

    return jsonb_build_object(
      'ok', false,
      'deja', false,
      'code', 'DEVISE_INCORRECTE',
      'reference', v_ligne.reference,
      'attendu', v_ligne.devise,
      'recu', btrim(p_devise_recue),
      'message', 'La devise reçue ne correspond pas à celle du paiement : aucun crédit.'
    );
  end if;

  -- ── Montant INFÉRIEUR : refus persisté (le surplus, lui, est accepté) ──
  if v_recu < v_ligne.montant - 0.01 then
    update public.paiements_serdipay
       set statut          = 'echoue',
           motif_echec     = 'MONTANT_INCORRECT',
           montant_recu    = v_recu,
           devise_recue    = nullif(btrim(p_devise_recue), ''),
           webhook_payload = coalesce(p_payload, webhook_payload)
     where id = v_ligne.id;

    return jsonb_build_object(
      'ok', false,
      'deja', false,
      'code', 'MONTANT_INCORRECT',
      'reference', v_ligne.reference,
      'attendu', v_ligne.montant,
      'recu', v_recu,
      'devise', v_ligne.devise,
      'message', 'Le montant reçu est inférieur au montant attendu : aucun crédit.'
    );
  end if;

  v_extra := greatest(v_recu - v_ligne.montant, 0);

  -- ── Acteur de confiance (correctif 130 CONSERVÉ) ────────────────────────
  --    Le moteur exige l'ANCIEN rôle `role = 'admin'` : on ne peut pas
  --    emprunter un compte qui ne le satisfait pas.
  select u.id into v_acteur
    from public.utilisateurs u
   where lower(coalesce(u.role::text, '')) = 'admin'
     and coalesce(u.new_role::text, '') = 'FINANCE_LAPERLE'
   order by u.id
   limit 1;

  if v_acteur is null then
    select u.id into v_acteur
      from public.utilisateurs u
     where lower(coalesce(u.role::text, '')) = 'admin'
     order by (case when coalesce(u.new_role::text, '') = 'SUPER_ADMIN'
                    then 0 else 1 end),
              u.id
     limit 1;
  end if;

  if v_acteur is null then
    raise exception
      'ACTEUR_FINANCE_INTROUVABLE|Aucun compte dont l''ancien rôle est « admin » : impossible de créditer un paiement SerdiPay. Corrigez le rôle du compte FINANCE puis rejouez.';
  end if;

  select * into v_e
    from public.entreprises
   where id = v_ligne.entreprise_id
   for update;

  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  v_echeance_av := v_e.date_expiration;

  v_mode := case
              when v_ligne.operateur is null then 'SerdiPay'
              else 'SerdiPay · ' || v_ligne.operateur
            end;

  -- Le moteur lit `auth.uid()` : on l'emprunte le temps de la transaction.
  perform set_config('request.jwt.claim.sub', v_acteur::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_acteur::text, 'role', 'authenticated')::text,
    true
  );

  -- Crédit du cycle attendu (dates, facture automatique, journal).
  -- Toute exception du moteur annule la transaction : la ligne reste dans son
  -- état d'origine et le fournisseur peut rejouer.
  --
  -- ⚠️ Exception : les refus MÉTIER du moteur (montant supérieur au cycle,
  --    prix absent) ne se corrigent pas en réessayant. On les persiste et on
  --    répond un refus définitif, pour que l'opérateur traite le dossier.
  begin
    select * into v_e
      from public.rpc_abonnement_enregistrer_paiement(
        v_ligne.entreprise_id,
        v_ligne.montant,
        v_ligne.type_paiement,
        v_mode,
        'Paiement SerdiPay ' || v_ligne.reference
      );
  exception
    when others then
      if position('MONTANT_SUPERIEUR' in sqlerrm) > 0
         or position('PRIX_MENSUEL_ABSENT' in sqlerrm) > 0
         or position('MONTANT_TOTAL_INCONNU' in sqlerrm) > 0
         or position('PRIX_ABSENT' in sqlerrm) > 0 then
        update public.paiements_serdipay
           set statut          = 'echoue',
               motif_echec     = left(sqlerrm, 500),
               montant_recu    = v_recu,
               devise_recue    = nullif(btrim(p_devise_recue), ''),
               webhook_payload = coalesce(p_payload, webhook_payload)
         where id = v_ligne.id;

        return jsonb_build_object(
          'ok', false,
          'deja', false,
          'code', 'CREDIT_IMPOSSIBLE',
          'reference', v_ligne.reference,
          'message', left(sqlerrm, 300)
        );
      end if;
      raise;
  end;

  -- Surplus (frais SerdiPay payés par le client) → jours proportionnels.
  if v_extra > 0.009 and v_ligne.objet = 'abonnement' then
    v_surplus := public.abonnement_ajouter_jours_proportionnels(
      v_ligne.entreprise_id,
      v_extra,
      'Frais SerdiPay inclus — ' || v_ligne.reference,
      v_mode
    );
    select * into v_e from public.entreprises where id = v_ligne.entreprise_id;
  end if;

  -- ── COUVERTURE DES COLLABORATEURS INCLUS ───────────────────────────────
  --  Conditions cumulatives :
  --    • le paiement est un abonnement ;
  --    • un supplément collaborateurs a réellement été facturé ;
  --    • le cycle est INTÉGRALEMENT réglé et l'échéance a avancé ;
  --    • chaque collaborateur est encore facturable, rattaché et actif.
  if v_ligne.objet = 'abonnement'
     and coalesce(v_ligne.montant_supplement, 0) > 0.009
     and coalesce(cardinality(v_ligne.collaborateurs_inclus), 0) > 0
     and coalesce(v_e.solde_restant, 0) <= 0.009
     and v_e.date_expiration is not null
     and v_e.date_expiration > coalesce(v_echeance_av, to_timestamp(0)) then

    -- Nombre de mois payés pour le supplément, déduit du montant facturé
    -- (jamais des jours, pour ne pas compter un surplus en jours).
    v_prix_collab := coalesce(public.abonnement_prix_collaborateur(), 0);
    if v_prix_collab > 0 then
      v_mois := greatest(
        1,
        round(
          v_ligne.montant_supplement
          / (v_prix_collab * greatest(cardinality(v_ligne.collaborateurs_inclus), 1))
        )::int
      );
    end if;

    select coalesce(array_agg(distinct t.c), '{}'::uuid[])
      into v_ids
      from unnest(v_ligne.collaborateurs_inclus) as t(c)
     where t.c = any(public.abonnement_collaborateurs_ids(v_ligne.entreprise_id))
       and public.collaborateur_facturable(t.c)
       and public.collaborateur_entreprise(t.c)::text = v_ligne.entreprise_id::text;

    if coalesce(cardinality(v_ids), 0) > 0 then
      insert into public.collaborateur_couvertures (
        utilisateur_id, entreprise_id, paye_jusqu_au, montant_regle,
        derniere_ref, updated_at
      )
      select t.c,
             v_ligne.entreprise_id,
             v_e.date_expiration,
             round(v_prix_collab * v_mois, 2),
             v_ligne.reference,
             now()
        from unnest(v_ids) as t(c)
      on conflict (utilisateur_id) do update
        set entreprise_id = excluded.entreprise_id,
            paye_jusqu_au = greatest(
              coalesce(public.collaborateur_couvertures.paye_jusqu_au, excluded.paye_jusqu_au),
              excluded.paye_jusqu_au
            ),
            montant_regle = public.collaborateur_couvertures.montant_regle
                            + excluded.montant_regle,
            derniere_ref = excluded.derniere_ref,
            updated_at   = now();

      v_couverts := v_ids;
      v_couverture := jsonb_build_object(
        'collaborateurs', to_jsonb(v_ids),
        'paye_jusqu_au', v_e.date_expiration,
        'mois', v_mois,
        'montant_supplement', v_ligne.montant_supplement
      );
    end if;
  end if;

  -- ── État final du paiement (même transaction que le crédit) ─────────────
  update public.paiements_serdipay
     set statut             = 'paye',
         paye_le            = now(),
         provider_reference = coalesce(
           nullif(btrim(p_provider_reference), ''), provider_reference),
         montant_recu       = v_recu,
         devise_recue       = coalesce(nullif(btrim(p_devise_recue), ''), devise_recue),
         couverture_maj     = case
                                when v_couverture = '{}'::jsonb then couverture_maj
                                else v_couverture
                              end,
         provider_payload   = coalesce(provider_payload, '{}'::jsonb)
                              || jsonb_build_object(
                                   'montant_attendu', v_ligne.montant,
                                   'montant_recu',    v_recu,
                                   'surplus_credite', v_extra,
                                   'source',          coalesce(p_source, 'webhook')
                                 ),
         webhook_payload    = coalesce(p_payload, webhook_payload)
   where id = v_ligne.id;

  -- ── Audit (aucun téléphone, aucun secret) ───────────────────────────────
  begin
    insert into public.journal_audit (
      id, entreprise_id, action, utilisateur_id, details, created_at
    ) values (
      gen_random_uuid(), v_ligne.entreprise_id, 'SERDIPAY_PAYE', v_acteur,
      jsonb_build_object(
        'reference', v_ligne.reference,
        'provider_reference', coalesce(nullif(btrim(p_provider_reference), ''),
                                       v_ligne.provider_reference),
        'montant', v_ligne.montant,
        'montant_recu', v_recu,
        'surplus_credite', v_extra,
        'devise', v_ligne.devise,
        'operateur', v_ligne.operateur,
        'supplement_collaborateurs', v_ligne.montant_supplement,
        'collaborateurs_couverts', coalesce(cardinality(v_couverts), 0),
        'date_expiration', v_e.date_expiration,
        'source', coalesce(p_source, 'webhook')
      ),
      now()
    );
  exception when others then null;
  end;

  return jsonb_build_object(
    'ok', true,
    'deja', false,
    'reference', v_ligne.reference,
    'statut', 'paye',
    'montant', v_ligne.montant,
    'montant_recu', v_recu,
    'surplus', v_surplus,
    'devise', v_ligne.devise,
    'entreprise_id', v_ligne.entreprise_id,
    'statut_abonnement', v_e.statut,
    'date_expiration', v_e.date_expiration,
    'solde_restant', v_e.solde_restant,
    'collaborateurs_couverts', coalesce(cardinality(v_couverts), 0),
    'couverture', v_couverture
  );
end;
$$;

comment on function public.rpc_serdipay_confirmer(text, text, text, numeric, jsonb, text, boolean, text) is
  'Migration 187 — confirmation SerdiPay atomique et idempotente : verrou, '
  'montant/devise/référence vérifiés, refus persistés, crédit par le moteur '
  'd''abonnement existant, puis couverture des collaborateurs réellement payés.';

revoke all on function public.rpc_serdipay_confirmer(
  text, text, text, numeric, jsonb, text, boolean, text
) from public, anon, authenticated;
grant execute on function public.rpc_serdipay_confirmer(
  text, text, text, numeric, jsonb, text, boolean, text
) to service_role;


-- ============================================================================
--  §5. CONTRE-VÉRIFICATIONS (lecture seule)
-- ============================================================================

-- 5.a — Paiements ouverts dont le supplément a été facturé mais dont la
--       couverture n'a pas été écrite (doit rester vide après un cycle payé).
select s.reference,
       e.nom                                    as entreprise,
       s.statut,
       s.montant,
       s.montant_supplement,
       coalesce(cardinality(s.collaborateurs_inclus), 0) as collaborateurs,
       s.paye_le,
       s.couverture_maj
  from public.paiements_serdipay s
  join public.entreprises e on e.id = s.entreprise_id
 where s.montant_supplement > 0.009
   and s.statut = 'paye'
   and s.couverture_maj is null
 order by s.paye_le desc nulls last
 limit 20;

-- 5.b — Versions de `rpc_serdipay_ouvrir` encore présentes (doit être 1).
select p.proname,
       pg_get_function_identity_arguments(p.oid) as arguments
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in ('rpc_serdipay_ouvrir', 'rpc_serdipay_confirmer')
 order by p.proname, arguments;


-- ============================================================================
--  §6. CONTRÔLE FINAL
-- ============================================================================

do $$
declare
  v_cols     integer;
  v_ouvrir   integer;
  v_confirmer integer;
  v_def      text;
begin
  select count(*) into v_cols
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'paiements_serdipay'
     and column_name in (
       'montant_supplement', 'collaborateurs_inclus',
       'montant_recu', 'devise_recue', 'couverture_maj'
     );

  if v_cols <> 5 then
    raise exception
      'Migration 187 incomplète : % colonne(s) sur 5 ajoutée(s).', v_cols;
  end if;

  select count(*) into v_ouvrir
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rpc_serdipay_ouvrir';

  if v_ouvrir <> 1 then
    raise exception
      'Migration 187 : % version(s) de rpc_serdipay_ouvrir subsistent (attendu 1).',
      v_ouvrir;
  end if;

  select count(*) into v_confirmer
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rpc_serdipay_confirmer';

  if v_confirmer <> 1 then
    raise exception
      'Migration 187 : % version(s) de rpc_serdipay_confirmer subsistent (attendu 1).',
      v_confirmer;
  end if;

  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname = 'rpc_serdipay_confirmer';

  if position('collaborateur_couvertures' in v_def) = 0 then
    raise exception
      'Migration 187 incomplète : la confirmation n''écrit pas la couverture des collaborateurs.';
  end if;

  if position('role::text' in v_def) = 0 then
    raise exception
      'Migration 187 incomplète : l''acteur emprunté ne satisfait pas le moteur (role = admin).';
  end if;

  raise notice
    'Migration 187 OK : confirmation atomique, refus persistés, une seule signature de RPC, couverture des collaborateurs inclus.';
end $$;
