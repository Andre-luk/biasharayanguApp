-- ============================================================================
--  BIASHARA YANGU — MIGRATION 184
--  CRÉDIT PROPORTIONNEL D'UN PAIEMENT SERDIPAY DÉJÀ DÉBITÉ
--  Cible : « Sté Portes Ouvertes » — jeankapenga@biashara.com
--  ---------------------------------------------------------------------------
--  FAITS CONSTATÉS EN BASE (08/12/2026)
--    • 0 versement dans paiements_abonnements_laperle (montant_deja_paye = 0)
--    • 3 tentatives SerdiPay le 08/12 :
--        10:57  30 000  echoue      sans référence  → RIEN n'a été débité
--        10:58  30 000  en_attente  SD2612089CF5I   → 30 849 réellement débités
--        12:29  30 000  en_attente  SD261208KTC5K   → 30 849 réellement débités
--      ⇒ le client a donné 2 × 30 849 = 61 698 CDF
--        (les 849 CDF par opération = frais SerdiPay, à sa charge)
--    • Échéance actuelle : 12/12/2026 11:12 (3 j 21 h restants).
--      Il ANTICIPE : les jours achetés s'AJOUTENT à l'échéance.
--
--  CE QUE FAIT CE SCRIPT
--    1. Prix réel du mois = abonnement_prix_base + abonnement_supplement_
--       collaborateurs  (fonctions officielles — aucune valeur en dur).
--    2. jours = arrondi(montant / prix du mois × 30)
--    3. Insère les 2 versements réels dans l'historique, en mode « SerdiPay »
--       (le garde-fou Mobile Money de la migration 102 est donc respecté).
--    4. Fige montant_total_du = montant_deja_paye = 61 698 (solde 0),
--       statut ACTIF, échéance = max(échéance, now()) + jours.
--    5. Passe les 2 transactions SerdiPay en « paye » : un webhook tardif ne
--       pourra plus créditer une seconde fois (idempotence du moteur).
--    6. Journalise dans journal_audit et affiche le contrôle final.
--
--  ⚠️ POURQUOI PAS abonnement_crediter_paiement_serdipay (migration 131) :
--     elle s'appuie sur rpc_abonnement_prix_du_cycle qui, sur ce dossier,
--     renvoie 66 000 (prix d'INSTALLATION) parce qu'il n'existe aucun versement
--     historique. Elle ne créditerait qu'UN cycle (30 jours) pour 61 698 CDF.
--
--  ⚠️ IDEMPOTENT : relançable sans risque (garde-fou sur montant_deja_paye).
--  ⚠️ AUCUNE modification de l'application : base de données uniquement.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);


do $$
declare
  -- ─────────────────────────── PARAMÈTRES ───────────────────────────
  v_ent       uuid    := 'e699430f-2010-4ca2-af58-10074a10d695';  -- Portes Ouvertes
  v_montant   numeric := 61698;          -- 2 × 30 849 réellement débités
  v_part      numeric := 30849;          -- part de chaque transaction
  v_ref_1     text    := 'SER-20261208-71D131D4';
  v_ref_2     text    := 'SER-20261208-69BCE26A';
  v_duree     integer := 30;             -- durée d'un cycle (jours)
  -- ──────────────────────────────────────────────────────────────────

  v_e         public.entreprises%rowtype;
  v_base      numeric := 0;
  v_supp      numeric := 0;
  v_prix      numeric := 0;
  v_jours     integer := 0;
  v_depart    timestamptz;
  v_echeance  timestamptz;
  v_j1        integer := 0;
  v_j2        integer := 0;
  v_cumul     numeric := 0;
  v_type_col  text;
begin
  select * into v_e from public.entreprises where id = v_ent for update;
  if not found then
    raise exception 'ENTREPRISE_INTROUVABLE|Aucune entreprise « % ».', v_ent;
  end if;

  -- ── Idempotence ───────────────────────────────────────────────────
  if coalesce(v_e.montant_deja_paye, 0) >= v_montant - 0.01 then
    raise notice '184 — DÉJÀ CRÉDITÉ : montant_deja_paye = %. Rien à faire.',
      v_e.montant_deja_paye;
    return;
  end if;

  -- ── Prix réel du mois (fonctions officielles) ─────────────────────
  v_base := public.abonnement_prix_base(v_ent);
  v_supp := public.abonnement_supplement_collaborateurs(v_ent);
  v_prix := coalesce(nullif(v_base + v_supp, 0),
                     nullif(v_e.prix_abonnement_mensuel, 0),
                     0);
  if v_prix <= 0 then
    raise exception 'PRIX_ABSENT|Aucun prix de mois pour « % ».', v_e.nom;
  end if;

  v_jours    := round(v_montant / v_prix * v_duree)::int;
  v_j1       := round(v_part    / v_prix * v_duree)::int;
  v_j2       := v_jours - v_j1;
  v_depart   := greatest(coalesce(v_e.date_expiration, now()), now());
  v_echeance := v_depart + make_interval(days => v_jours);

  -- ── Type réel de la colonne entreprise_id (uuid ou text hérité) ───
  select c.data_type into v_type_col
    from information_schema.columns c
   where c.table_schema = 'public'
     and c.table_name   = 'paiements_abonnements_laperle'
     and c.column_name  = 'entreprise_id';

  -- ── 1er versement ────────────────────────────────────────────────
  v_cumul := v_part;
  insert into public.paiements_abonnements_laperle
    (id, entreprise_id, montant, type_paiement, mode_paiement, note,
     total_apres, solde_apres, prolongation_jours, enregistre_par, created_at)
  values
    (gen_random_uuid(),
     'e699430f-2010-4ca2-af58-10074a10d695',   -- littéral : uuid OU text
     v_part, 'RENOUVELLEMENT', 'SerdiPay',
     'SerdiPay ' || v_ref_1 || ' — 30 849 CDF débités (dont 849 frais)',
     v_montant, v_montant - v_cumul, v_j1, null, now());

  -- ── 2e versement ─────────────────────────────────────────────────
  v_cumul := v_cumul + v_part;
  insert into public.paiements_abonnements_laperle
    (id, entreprise_id, montant, type_paiement, mode_paiement, note,
     total_apres, solde_apres, prolongation_jours, enregistre_par, created_at)
  values
    (gen_random_uuid(),
     'e699430f-2010-4ca2-af58-10074a10d695',
     v_part, 'RENOUVELLEMENT', 'SerdiPay',
     'SerdiPay ' || v_ref_2 || ' — 30 849 CDF débités (dont 849 frais)',
     v_montant, greatest(v_montant - v_cumul, 0), v_j2, null, now());

  -- ── Dossier : crédit figé + échéance prolongée ───────────────────
  update public.entreprises
     set montant_total_du          = v_montant,
         montant_deja_paye         = v_montant,
         cycles_prepayes           = greatest(1, round(v_montant / v_prix)::int),
         supplement_collaborateurs = v_supp,
         statut                    = 'ACTIF'::public.statut_abonnement_enum,
         activation_etape          = 'actif',
         date_expiration           = v_echeance,
         updated_at                = now()
   where id = v_ent;

  -- ── Transactions SerdiPay : plus jamais re-créditées ─────────────
  update public.paiements_serdipay
     set statut          = 'paye',
         paye_le         = now(),
         provider_payload = coalesce(provider_payload, '{}'::jsonb)
                            || jsonb_build_object(
                                 'montant_reel_debite', v_part,
                                 'jours_credites',      v_j2,
                                 'credit_manuel_184',   true,
                                 'jour_du_credit',      now()),
         mis_a_jour_le   = now()
   where entreprise_id = v_ent
     and reference in (v_ref_1, v_ref_2)
     and statut = 'en_attente';

  -- ── Journal ──────────────────────────────────────────────────────
  begin
    insert into public.journal_audit
      (id, entreprise_id, action, utilisateur_id, details, created_at)
    values
      (gen_random_uuid(), v_ent, 'CREDIT_SERDIPAY_184', null,
       jsonb_build_object(
         'montant_credite',   v_montant,
         'references',        jsonb_build_array(v_ref_1, v_ref_2),
         'prix_du_mois',      v_prix,
         'prix_base',         v_base,
         'supplement',        v_supp,
         'jours_credites',    v_jours,
         'echeance_avant',    v_e.date_expiration,
         'echeance_apres',    v_echeance,
         'statut_avant',      v_e.statut
       ),
       now());
  exception when others then
    raise notice '184 — journal_audit non écrit (% : %).', sqlstate, sqlerrm;
  end;

  raise notice '184 — OK : % CDF, % jours, échéance % (colonne %).',
    v_montant, v_jours, v_echeance, coalesce(v_type_col, '?');
end $$;


-- ============================================================================
--  CONTRÔLE FINAL (seul résultat affiché par l'éditeur SQL)
-- ============================================================================
select ord, section, info, valeur
  from (
    select 1 as ord, 'DOSSIER' as section, 'statut' as info,
           e.statut::text as valeur
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 2, 'DOSSIER', 'prix du mois (base + collaborateurs)',
           (public.abonnement_prix_base(e.id)
            + public.abonnement_supplement_collaborateurs(e.id))::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 3, 'DOSSIER', 'collaborateurs facturés',
           public.abonnement_collaborateurs_actifs(e.id)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 4, 'DOSSIER', 'montant_total_du',   coalesce(e.montant_total_du, 0)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 5, 'DOSSIER', 'montant_deja_paye',  coalesce(e.montant_deja_paye, 0)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 6, 'DOSSIER', 'solde_restant',      coalesce(e.solde_restant, 0)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 7, 'DOSSIER', 'cycles_prepayes',    coalesce(e.cycles_prepayes, 0)::text
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 8, 'DOSSIER', 'NOUVELLE ÉCHÉANCE',
           coalesce(to_char(e.date_expiration, 'DD/MM/YYYY HH24:MI'), '-')
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 9, 'DOSSIER', 'temps restant',
           coalesce((e.date_expiration - now())::text, '-')
      from public.entreprises e
     where e.id = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 20 + row_number() over (order by p.created_at), 'VERSEMENT',
           to_char(p.created_at, 'DD/MM/YYYY HH24:MI') || ' | ' || coalesce(p.mode_paiement, '?'),
           coalesce(p.montant, 0)::text
             || ' CDF | +' || coalesce(p.prolongation_jours, 0)::text || ' j'
             || ' | solde après ' || coalesce(p.solde_apres, 0)::text
      from public.paiements_abonnements_laperle p
     where p.entreprise_id::text = 'e699430f-2010-4ca2-af58-10074a10d695'
    union all
    select 60 + row_number() over (order by s.created_at), 'SERDIPAY',
           coalesce(s.reference, '?') || ' | ' || coalesce(s.statut, '?'),
           coalesce(s.montant, 0)::text
             || ' | réf fournisseur ' || coalesce(s.provider_reference, 'AUCUNE')
             || ' | payé le ' || coalesce(to_char(s.paye_le, 'DD/MM/YYYY HH24:MI'), '-')
      from public.paiements_serdipay s
     where s.entreprise_id = 'e699430f-2010-4ca2-af58-10074a10d695'
  ) t
 order by ord;
