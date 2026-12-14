-- ============================================================================
--  BIASHARA YANGU — MIGRATION 185
--  ABONNEMENT 100 % AUTOMATIQUE (paiement → crédit → jours), SANS INTERVENTION
--  ---------------------------------------------------------------------------
--  PROBLÈMES CONSTATÉS (dossier Portes Ouvertes, 08/12/2026)
--    1. `rpc_abonnement_prix_du_cycle` décidait « premier cycle payant » en
--       comptant les VERSEMENTS de l'historique. Un compte activé à la main (ou
--       dont l'historique est vide) se voyait donc réclamer le PRIX
--       D'INSTALLATION à chaque renouvellement (66 000 au lieu de 10 000).
--       `abonnement_prix_base`, elle, teste `date_activation is null` : les
--       deux fonctions se contredisaient.
--    2. `rpc_serdipay_ouvrir` facturait `solde_restant` tel quel : si aucun
--       cycle n'était ouvert, le montant réclamé était périmé (30 000) ou nul.
--    3. `rpc_serdipay_confirmer` REFUSAIT tout écart de montant > 0,01. Or le
--       client est débité du montant + les frais SerdiPay (30 849 pour 30 000)
--       ⇒ la confirmation échouait (ou restait `en_attente`) et l'abonnement
--       n'était jamais crédité.
--    4. Rien n'expirait les intentions de paiement ni les abonnements sans
--       intervention manuelle.
--
--  CE QUE FAIT CE SCRIPT
--    §1  Prix unifiés : `rpc_abonnement_prix_du_cycle` / `_type_cycle`
--        s'alignent sur `abonnement_prix_base` (règle `date_activation`).
--    §2  `abonnement_ouvrir_cycle_suivant()` : ouvre AUTOMATIQUEMENT le cycle
--        au tarif du moment (base + collaborateurs) dès qu'il n'y a pas de
--        solde. Idempotent, ne touche jamais un cycle déjà ouvert.
--    §3  `abonnement_ajouter_jours_proportionnels()` : transforme n'importe
--        quel montant en jours — arrondi(montant / prix du mois × 30), ajoutés
--        à l'échéance en cours. C'est la brique « autant de jours que son
--        argent ».
--    §4  `rpc_serdipay_ouvrir` : ouvre le cycle avant de chiffrer le montant.
--    §5  `rpc_serdipay_confirmer` : tolère les frais SerdiPay (montant reçu
--        ≥ attendu), crédite le cycle par le moteur habituel, puis crédite le
--        surplus en jours proportionnels. Refuse toujours un montant INFÉRIEUR.
--    §6  `abonnement_actualiser_statuts()` + planification `pg_cron` (si
--        disponible) : expiration des abonnements et des intentions SerdiPay.
--        `serdipay_a_verifier()` : liste les transactions à recontrôler.
--
--  ⚠️ Aucune modification de l'application. Rien n'est supprimé.
--  ⚠️ IDEMPOTENT : relançable sans effet de bord.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);


-- ============================================================================
--  §1. PRIX UNIFIÉS
-- ============================================================================
--  `abonnement_prix_base` (migration 109) est la référence :
--     date_activation NULL  → prix d'installation (1er mois inclus)
--     sinon                 → prix mensuel
--  On supprime la règle « 0 versement » qui faussait tout.

create or replace function public.rpc_abonnement_prix_du_cycle(
  p_entreprise uuid
)
returns numeric
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.abonnement_prix_base(p_entreprise), 0);
$$;

comment on function public.rpc_abonnement_prix_du_cycle(uuid) is
  'Prix du prochain cycle (base, hors supplément collaborateurs). '
  'Migration 185 : aligné sur abonnement_prix_base (règle date_activation), '
  'plus jamais sur le nombre de versements de l''historique.';

revoke all on function public.rpc_abonnement_prix_du_cycle(uuid) from public, anon;
grant execute on function public.rpc_abonnement_prix_du_cycle(uuid) to authenticated;


create or replace function public.rpc_abonnement_type_cycle(
  p_entreprise uuid
)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case
           when (select e.date_activation
                   from public.entreprises e
                  where e.id = p_entreprise) is null
             then 'installation'
           else 'abonnement'
         end;
$$;

comment on function public.rpc_abonnement_type_cycle(uuid) is
  'Nature du prochain cycle : installation (compte jamais activé) ou abonnement. '
  'Migration 185 : règle date_activation (plus de comptage de versements).';

revoke all on function public.rpc_abonnement_type_cycle(uuid) from public, anon;
grant execute on function public.rpc_abonnement_type_cycle(uuid) to authenticated;


-- ============================================================================
--  §2. OUVRIR AUTOMATIQUEMENT LE CYCLE SUIVANT
-- ============================================================================
--  Appelée avant toute demande de paiement. Si un solde existe déjà, elle ne
--  touche à RIEN (aucune double facturation possible).

create or replace function public.abonnement_ouvrir_cycle_suivant(
  p_entreprise uuid,
  p_mois       integer default 1
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_e    public.entreprises%rowtype;
  v_mois integer := greatest(1, least(coalesce(p_mois, 1), 12));
  v_base numeric := 0;
  v_supp numeric := 0;
  v_tot  numeric := 0;
begin
  select * into v_e from public.entreprises where id = p_entreprise for update;
  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  -- Un cycle est DÉJÀ ouvert : on n'y touche pas.
  if coalesce(v_e.solde_restant, 0) > 0.001 then
    return jsonb_build_object(
      'ok', true, 'ouvert', false, 'motif', 'DEJA_OUVERT',
      'montant', v_e.solde_restant, 'echeance', v_e.date_expiration);
  end if;

  if v_e.statut = 'SUSPENDU' then
    return jsonb_build_object('ok', true, 'ouvert', false, 'motif', 'SUSPENDU');
  end if;

  v_base := public.abonnement_prix_base(p_entreprise);
  v_supp := public.abonnement_supplement_collaborateurs(p_entreprise);

  if coalesce(v_base, 0) <= 0 then
    raise exception 'PRIX_ABSENT|Aucun prix n''est défini pour « % ».', v_e.nom;
  end if;

  v_tot := round((v_base + v_supp) * v_mois, 2);

  update public.entreprises
     set montant_total_du          = v_tot,
         montant_deja_paye         = 0,
         supplement_collaborateurs = round(v_supp * v_mois, 2),
         cycles_prepayes           = v_mois,
         statut                    = 'EN_ATTENTE_COMPLEMENT'::public.statut_abonnement_enum,
         updated_at                = now()
   where id = p_entreprise;

  begin
    insert into public.journal_audit (id, entreprise_id, action, utilisateur_id, details, created_at)
    values (gen_random_uuid(), p_entreprise, 'CYCLE_AUTO_OUVERT', auth.uid(),
            jsonb_build_object(
              'mois', v_mois, 'prix_base', v_base, 'supplement', v_supp,
              'montant', v_tot, 'echeance', v_e.date_expiration,
              'statut_avant', v_e.statut),
            now());
  exception when others then null;
  end;

  return jsonb_build_object(
    'ok', true, 'ouvert', true, 'motif', 'CYCLE_OUVERT',
    'mois', v_mois, 'prix_base', v_base, 'supplement', v_supp,
    'montant', v_tot, 'echeance', v_e.date_expiration);
end;
$$;

comment on function public.abonnement_ouvrir_cycle_suivant(uuid, integer) is
  'Migration 185 — ouvre le cycle suivant au tarif courant s''il n''y a aucun '
  'solde. Idempotent : ne modifie jamais un cycle déjà ouvert.';

revoke all on function public.abonnement_ouvrir_cycle_suivant(uuid, integer)
  from public, anon, authenticated;
grant execute on function public.abonnement_ouvrir_cycle_suivant(uuid, integer)
  to service_role;


-- ============================================================================
--  §3. AUTANT DE JOURS QUE D'ARGENT
-- ============================================================================
--  jours = arrondi(montant / prix du mois × durée du cycle)
--  Les jours S'AJOUTENT à l'échéance en cours (aucun jour payé n'est perdu).

create or replace function public.abonnement_ajouter_jours_proportionnels(
  p_entreprise uuid,
  p_montant    numeric,
  p_note       text default null,
  p_mode       text default 'SerdiPay'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_e        public.entreprises%rowtype;
  v_prix     numeric := 0;
  v_duree    integer := 30;
  v_jours    integer := 0;
  v_depart   timestamptz;
  v_echeance timestamptz;
  v_montant  numeric := round(coalesce(p_montant, 0), 2);
begin
  if v_montant <= 0.009 then
    return jsonb_build_object('ok', true, 'jours', 0, 'motif', 'MONTANT_NUL');
  end if;

  select * into v_e from public.entreprises where id = p_entreprise for update;
  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE';
  end if;

  -- Prix du mois = base officielle + supplément collaborateurs du moment.
  v_prix := public.abonnement_prix_base(p_entreprise)
            + public.abonnement_supplement_collaborateurs(p_entreprise);
  if coalesce(v_prix, 0) <= 0 then
    v_prix := coalesce(nullif(v_e.prix_abonnement_mensuel, 0), 0);
  end if;
  if coalesce(v_prix, 0) <= 0 then
    raise exception 'PRIX_ABSENT|Aucun prix de mois pour « % ».', v_e.nom;
  end if;

  select coalesce(g.duree_abonnement_jours, 30)
    into v_duree
    from public.groupes_tarifaires g
   where g.id = v_e.groupe_tarifaire_id;
  v_duree := coalesce(nullif(v_duree, 0), 30);

  v_jours := round(v_montant / v_prix * v_duree)::int;
  if v_jours <= 0 then
    return jsonb_build_object('ok', true, 'jours', 0, 'motif', 'MONTANT_INSUFFISANT',
                              'prix_du_mois', v_prix);
  end if;

  v_depart   := greatest(coalesce(v_e.date_expiration, now()), now());
  v_echeance := v_depart + make_interval(days => v_jours);

  update public.entreprises
     set date_expiration = v_echeance,
         statut = case
                    when v_e.statut = 'SUSPENDU'
                      then 'SUSPENDU'::public.statut_abonnement_enum
                    when v_echeance > now()
                      then 'ACTIF'::public.statut_abonnement_enum
                    else statut
                  end,
         activation_etape = case when v_e.statut = 'SUSPENDU'
                                 then activation_etape else 'actif' end,
         updated_at = now()
   where id = p_entreprise;

  -- Historique : mode « SerdiPay » (jamais « Mobile Money » — le garde-fou de
  -- la migration 102 exige une transaction de MÊME montant, ce qui est
  -- impossible quand le montant inclut les frais).
  -- ⚠️ `entreprise_id` peut être uuid OU text (table historique) : on insère
  --    l'identifiant comme LITTÉRAL (%L) pour que la conversion soit faite par
  --    PostgreSQL, exactement comme dans la migration 184.
  execute format($sql$
    insert into public.paiements_abonnements_laperle
      (id, entreprise_id, montant, type_paiement, mode_paiement, note,
       total_apres, solde_apres, prolongation_jours, enregistre_par, created_at)
    values
      (gen_random_uuid(), %L, $1, 'RENOUVELLEMENT', $2, $3, $4, 0, $5, null, now())
  $sql$, p_entreprise)
  using v_montant,
        coalesce(nullif(btrim(p_mode), ''), 'SerdiPay'),
        nullif(btrim(p_note), ''),
        coalesce(v_e.montant_total_du, 0),
        v_jours;

  begin
    insert into public.journal_audit (id, entreprise_id, action, utilisateur_id, details, created_at)
    values (gen_random_uuid(), p_entreprise, 'JOURS_PROPORTIONNELS', auth.uid(),
            jsonb_build_object(
              'montant', v_montant, 'prix_du_mois', v_prix, 'jours', v_jours,
              'echeance_avant', v_e.date_expiration, 'echeance_apres', v_echeance,
              'note', p_note),
            now());
  exception when others then null;
  end;

  return jsonb_build_object(
    'ok', true, 'jours', v_jours, 'montant', v_montant,
    'prix_du_mois', v_prix, 'echeance', v_echeance);
end;
$$;

comment on function public.abonnement_ajouter_jours_proportionnels(uuid, numeric, text, text) is
  'Migration 185 — crédite un montant quelconque en jours (arrondi au prorata du '
  'prix du mois), ajoutés à l''échéance en cours.';

revoke all on function public.abonnement_ajouter_jours_proportionnels(uuid, numeric, text, text)
  from public, anon, authenticated;
grant execute on function public.abonnement_ajouter_jours_proportionnels(uuid, numeric, text, text)
  to service_role;


-- ============================================================================
--  §4. OUVRIR UN PAIEMENT SERDIPAY — MONTANT TOUJOURS À JOUR
-- ============================================================================

create or replace function public.rpc_serdipay_ouvrir(
  p_objet         text,
  p_objet_id      uuid default null,
  p_telephone     text default null,
  p_operateur     text default null,
  p_entreprise_id uuid default null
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
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE';
  end if;

  v_ent := public.mon_entreprise_id();

  if p_entreprise_id is not null then
    if p_entreprise_id = v_ent then
      v_ent := p_entreprise_id;
    elsif public.est_plateforme() then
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

  -- MONTANT : toujours calculé ici, jamais fourni par le client.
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
    -- 🔧 185 : plus de montant périmé. Si aucun cycle n'est ouvert, on l'ouvre
    --    au tarif du moment AVANT de chiffrer la demande.
    if coalesce(v_ligne.solde_restant, 0) <= 0.001 then
      begin
        perform public.abonnement_ouvrir_cycle_suivant(v_ent, 1);
      exception when others then
        -- prix absent, etc. : on retombe sur le solde réel
        null;
      end;
      select * into v_ligne from public.entreprises where id = v_ent;
    end if;

    v_montant := coalesce(v_ligne.solde_restant, 0);
  else
    raise exception 'OBJET_INVALIDE';
  end if;

  if v_montant <= 0 then
    raise exception 'SOLDE_NUL';
  end if;

  v_type := case
              when coalesce(v_ligne.montant_deja_paye, 0) > 0 then 'SOLDE'
              when v_ligne.date_activation is null then 'AVANCE'
              else 'RENOUVELLEMENT'
            end;

  v_ref := public.serdipay_reference();

  insert into public.paiements_serdipay (
    reference, entreprise_id, utilisateur_id, objet, objet_id,
    montant, devise, type_paiement, telephone, operateur, statut
  ) values (
    v_ref, v_ent, v_user, v_objet, p_objet_id,
    v_montant, v_devise, v_type, v_tel, v_op, 'en_attente'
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
    'expire_le', v_expire
  );
end;
$$;

comment on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid) is
  'Ouvre une tentative de paiement SerdiPay. Montant calculé côté serveur ; '
  'migration 185 : ouvre automatiquement le cycle suivant s''il n''y a pas de solde.';

revoke all on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid)
  from public, anon;
grant execute on function public.rpc_serdipay_ouvrir(text, uuid, text, text, uuid)
  to authenticated;


-- ============================================================================
--  §5. CONFIRMER UN PAIEMENT SERDIPAY — FRAIS TOLÉRÉS, JOURS COMPLETS
-- ============================================================================

create or replace function public.rpc_serdipay_confirmer(
  p_reference          text,
  p_statut             text,
  p_provider_reference text default null,
  p_montant_recu       numeric default null,
  p_payload            jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ligne      public.paiements_serdipay%rowtype;
  v_statut     text := lower(btrim(coalesce(p_statut, 'paye')));
  v_acteur     uuid;
  v_entreprise public.entreprises%rowtype;
  v_mode       text;
  v_recu       numeric;
  v_extra      numeric := 0;
  v_surplus    jsonb := '{}'::jsonb;
begin
  if v_statut not in ('paye', 'echoue', 'annule', 'expire') then
    raise exception 'STATUT_INVALIDE';
  end if;

  select * into v_ligne
    from public.paiements_serdipay
   where reference = btrim(p_reference)
   for update;

  if not found then
    raise exception 'REFERENCE_INCONNUE';
  end if;

  if v_ligne.statut = 'paye' then
    return jsonb_build_object(
      'ok', true, 'deja', true, 'reference', v_ligne.reference,
      'statut', 'paye', 'montant', v_ligne.montant);
  end if;

  if v_statut <> 'paye' then
    update public.paiements_serdipay
       set statut          = v_statut,
           motif_echec     = case when v_statut = 'echoue'
                                  then left(coalesce(v_ligne.motif_echec, 'REFUSE_FOURNISSEUR'), 500)
                                  else motif_echec end,
           webhook_payload = coalesce(p_payload, webhook_payload),
           provider_reference = coalesce(nullif(btrim(p_provider_reference), ''), provider_reference)
     where id = v_ligne.id;

    return jsonb_build_object(
      'ok', true, 'deja', false, 'reference', v_ligne.reference, 'statut', v_statut);
  end if;

  if v_ligne.provider_reference is not null
     and nullif(btrim(p_provider_reference), '') is not null
     and v_ligne.provider_reference <> btrim(p_provider_reference) then
    raise exception 'REFERENCE_FOURNISSEUR_DIFFERENTE';
  end if;

  -- 🔧 185 : le client peut être débité du montant + FRAIS SERDIPAY.
  --    On refuse seulement un montant INFÉRIEUR ; le surplus devient des jours.
  v_recu := coalesce(p_montant_recu, v_ligne.montant);

  if v_recu < v_ligne.montant - 0.01 then
    update public.paiements_serdipay
       set statut      = 'echoue',
           motif_echec = 'MONTANT_INCORRECT',
           webhook_payload = coalesce(p_payload, webhook_payload)
     where id = v_ligne.id;

    raise exception 'MONTANT_INCORRECT|Montant reçu % % alors que % % était attendu.',
      v_recu, v_ligne.devise, v_ligne.montant, v_ligne.devise;
  end if;

  v_extra := greatest(v_recu - v_ligne.montant, 0);

  -- Acteur de confiance pour le moteur (FINANCE de la plateforme).
  select u.id into v_acteur
    from public.utilisateurs u
   where u.new_role = 'FINANCE_LAPERLE'
   order by u.id limit 1;

  if v_acteur is null then
    select u.id into v_acteur
      from public.utilisateurs u
     where u.new_role = 'SUPER_ADMIN'
     order by u.id limit 1;
  end if;

  if v_acteur is null then
    raise exception 'ACTEUR_FINANCE_INTROUVABLE';
  end if;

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

  -- Crédit du cycle attendu (facture automatique + journal + dates).
  select * into v_entreprise
    from public.rpc_abonnement_enregistrer_paiement(
      v_ligne.entreprise_id,
      v_ligne.montant,
      v_ligne.type_paiement,
      v_mode,
      'Paiement SerdiPay ' || v_ligne.reference
    );

  -- 🔧 185 : le surplus (frais SerdiPay payés par le client) devient des jours.
  if v_extra > 0.009 and v_ligne.objet = 'abonnement' then
    v_surplus := public.abonnement_ajouter_jours_proportionnels(
      v_ligne.entreprise_id,
      v_extra,
      'Frais SerdiPay inclus — ' || v_ligne.reference,
      v_mode
    );

    select * into v_entreprise from public.entreprises where id = v_ligne.entreprise_id;
  end if;

  update public.paiements_serdipay
     set statut             = 'paye',
         paye_le            = now(),
         provider_reference = coalesce(nullif(btrim(p_provider_reference), ''), provider_reference),
         provider_payload   = coalesce(provider_payload, '{}'::jsonb)
                              || jsonb_build_object(
                                   'montant_attendu', v_ligne.montant,
                                   'montant_recu',    v_recu,
                                   'surplus_credite', v_extra),
         webhook_payload    = coalesce(p_payload, webhook_payload)
   where id = v_ligne.id;

  begin
    insert into public.journal_audit (entreprise_id, action, utilisateur_id, details)
    values (
      v_ligne.entreprise_id, 'SERDIPAY_PAYE', v_acteur,
      jsonb_build_object(
        'reference', v_ligne.reference,
        'provider_reference', coalesce(nullif(btrim(p_provider_reference), ''), v_ligne.provider_reference),
        'montant', v_ligne.montant,
        'montant_recu', v_recu,
        'surplus_credite', v_extra,
        'devise', v_ligne.devise,
        'operateur', v_ligne.operateur
      )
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
    'statut_abonnement', v_entreprise.statut,
    'date_expiration', v_entreprise.date_expiration,
    'solde_restant', v_entreprise.solde_restant
  );
end;
$$;

comment on function public.rpc_serdipay_confirmer(text, text, text, numeric, jsonb) is
  'Confirme un paiement SerdiPay (webhook). Idempotent. Migration 185 : accepte '
  'un montant reçu SUPÉRIEUR (frais SerdiPay) et crédite le surplus en jours.';

revoke all on function public.rpc_serdipay_confirmer(text, text, text, numeric, jsonb)
  from public, anon, authenticated;
grant execute on function public.rpc_serdipay_confirmer(text, text, text, numeric, jsonb)
  to service_role;


-- ============================================================================
--  §6. AUTOMATISATION DES STATUTS (aucune intervention manuelle)
-- ============================================================================

-- 6.a — Transactions SerdiPay à recontrôler (webhook muet, relance)
create or replace function public.serdipay_a_verifier(
  p_age_minutes integer default 5
)
returns table (
  reference          text,
  provider_reference text,
  entreprise_id      uuid,
  montant            numeric,
  cree_le            timestamptz,
  age_minutes        integer
)
language sql
stable
security definer
set search_path = public
as $$
  select s.reference,
         s.provider_reference,
         s.entreprise_id,
         s.montant,
         s.created_at,
         (extract(epoch from (now() - s.created_at)) / 60)::int
    from public.paiements_serdipay s
   where s.statut in ('en_attente', 'expire')
     and s.provider_reference is not null
     and s.created_at < now() - make_interval(mins => greatest(coalesce(p_age_minutes, 5), 1))
   order by s.created_at;
$$;

comment on function public.serdipay_a_verifier(integer) is
  'Migration 185 — transactions SerdiPay réellement envoyées chez le fournisseur '
  'mais toujours en attente : à interroger (Edge Function / relance).';

revoke all on function public.serdipay_a_verifier(integer) from public, anon, authenticated;
grant execute on function public.serdipay_a_verifier(integer) to service_role;


-- 6.b — Expiration automatique des abonnements et des intentions
create or replace function public.abonnement_actualiser_statuts()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_expires   integer := 0;
  v_attente   integer := 0;
  v_intentions integer := 0;
begin
  -- Abonnements échus et intégralement réglés → EXPIRE
  with cible as (
    update public.entreprises
       set statut = 'EXPIRE'::public.statut_abonnement_enum,
           activation_etape = 'restreint',
           updated_at = now()
     where date_expiration is not null
       and date_expiration < now()
       and statut not in ('SUSPENDU', 'EXPIRE')
       and coalesce(solde_restant, 0) <= 0.001
    returning id
  )
  select count(*) into v_expires from cible;

  -- Échus avec un solde entamé → EN_ATTENTE_COMPLEMENT
  with cible as (
    update public.entreprises
       set statut = 'EN_ATTENTE_COMPLEMENT'::public.statut_abonnement_enum,
           activation_etape = 'restreint',
           updated_at = now()
     where date_expiration is not null
       and date_expiration < now()
       and statut not in ('SUSPENDU', 'EXPIRE', 'EN_ATTENTE_COMPLEMENT')
       and coalesce(solde_restant, 0) > 0.001
    returning id
  )
  select count(*) into v_attente from cible;

  -- Intentions SerdiPay jamais abouties (30 min) → expire.
  -- ⚠️ On ne touche JAMAIS à une intention pourvue d'une référence
  --    fournisseur : elle a réellement été créée chez SerdiPay et a pu être
  --    débitée. Elle reste `en_attente` jusqu'à confirmation ou relance
  --    (`serdipay_a_verifier`).
  with cible as (
    update public.paiements_serdipay
       set statut = 'expire',
           motif_echec = coalesce(motif_echec, 'INTENTION_EXPIREE')
     where statut = 'en_attente'
       and expire_le < now()
       and coalesce(btrim(provider_reference), '') = ''
    returning id
  )
  select count(*) into v_intentions from cible;

  return jsonb_build_object(
    'ok', true,
    'abonnements_expires', v_expires,
    'en_attente_complement', v_attente,
    'intentions_expirees', v_intentions,
    'le', now());
end;
$$;

comment on function public.abonnement_actualiser_statuts() is
  'Migration 185 — bascule les abonnements échus et périme les intentions '
  'SerdiPay abandonnées. À planifier une fois par jour (pg_cron).';

revoke all on function public.abonnement_actualiser_statuts() from public, anon, authenticated;
grant execute on function public.abonnement_actualiser_statuts() to service_role;


-- 6.c — Planification quotidienne (si pg_cron est disponible)
do $$
begin
  begin
    execute 'create extension if not exists pg_cron';
  exception when others then
    raise notice '185 — pg_cron indisponible (%).', sqlerrm;
  end;

  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin
      perform cron.unschedule('abonnement_actualiser_statuts');
    exception when others then null;
    end;

    begin
      perform cron.schedule(
        'abonnement_actualiser_statuts',
        '10 0 * * *',
        'select public.abonnement_actualiser_statuts();'
      );
      raise notice '185 — tâche quotidienne « abonnement_actualiser_statuts » planifiée.';
    exception when others then
      raise notice '185 — planification impossible (%).', sqlerrm;
    end;
  else
    raise notice '185 — pg_cron absent : appelez public.abonnement_actualiser_statuts() '
                 'depuis le tableau de bord (Database > Cron) ou l''Edge Function.';
  end if;
end $$;


-- ============================================================================
--  CONTRÔLE FINAL (seul résultat affiché par l'éditeur SQL)
-- ============================================================================
select ord, info, valeur
  from (
    select 1 as ord, 'prix du cycle (rpc_abonnement_prix_du_cycle)' as info,
           public.rpc_abonnement_prix_du_cycle(e.id)::text as valeur
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 2, 'prix de base (abonnement_prix_base)',
           public.abonnement_prix_base(e.id)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 3, 'supplément collaborateurs',
           public.abonnement_supplement_collaborateurs(e.id)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 4, 'type du prochain cycle (rpc_abonnement_type_cycle)',
           public.rpc_abonnement_type_cycle(e.id)
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 5, 'solde restant (aucun cycle à ouvrir)',
           coalesce(e.solde_restant, 0)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 6, 'échéance actuelle',
           coalesce(to_char(e.date_expiration, 'DD/MM/YYYY HH24:MI'), '-')
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 7, 'transactions SerdiPay à revérifier (> 5 min)',
           (select count(*)::text from public.serdipay_a_verifier(5))
    union all
    select 8, 'pg_cron installé',
           (select case when exists (select 1 from pg_extension where extname = 'pg_cron')
                        then 'oui' else 'non' end)
  ) t
 order by ord;
