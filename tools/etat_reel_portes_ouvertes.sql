-- ============================================================================
--  ÉTAT RÉEL — « Sté Portes Ouvertes » (e699430f-2010-4ca2-af58-10074a10d695)
--  ---------------------------------------------------------------------------
--  Supabase → SQL Editor → New query → coller → Run
--  LECTURE SEULE. Une seule instruction finale (le SQL Editor n'affiche que
--  le résultat de la dernière instruction).
--
--  Répond à : combien de collaborateurs facturés ? quel est le VRAI prix du
--  mois ? combien de versements existent ? combien de jours achètent 30 000 et
--  60 000 CDF ? quelles transactions SerdiPay sont réellement encaissées ?
-- ============================================================================

with ent as (
  select *
    from public.entreprises
   where id = 'e699430f-2010-4ca2-af58-10074a10d695'
),
tarif as (
  select e.id,
         public.abonnement_prix_base(e.id)                    as base,
         public.abonnement_supplement_collaborateurs(e.id)     as supp
    from ent e
)
select ord, section, info, valeur
  from (
    select 1 as ord, 'TARIF' as section,
           'collaborateurs_factures' as info,
           public.abonnement_collaborateurs_actifs(e.id)::text as valeur
      from ent e
    union all
    select 2, 'TARIF', 'prix_par_collaborateur',
           public.abonnement_prix_collaborateur()::text from ent e
    union all
    select 3, 'TARIF', 'prix_base_mensuel',           t.base::text from tarif t
    union all
    select 4, 'TARIF', 'supplement_collaborateurs',   t.supp::text from tarif t
    union all
    select 5, 'TARIF', 'PRIX_REEL_DU_MOIS (base+supp)', (t.base + t.supp)::text from tarif t
    union all
    select 6, 'TARIF', 'prix_du_cycle (fonction moteur)',
           public.rpc_abonnement_prix_du_cycle(e.id)::text from ent e
    union all
    select 7, 'TARIF', 'versements_historiques',
           (select count(*)
              from public.paiements_abonnements_laperle p
             where p.entreprise_id::text = e.id::text)::text
      from ent e

    -- Combien de jours achètent les montants réellement en jeu ?
    union all
    select 10, 'JOURS', 'prix_journalier',
           round((t.base + t.supp) / 30.0, 2)::text from tarif t
    union all
    select 11, 'JOURS', 'jours_pour_30000',
           round(30000 / nullif(t.base + t.supp, 0) * 30)::text from tarif t
    union all
    select 12, 'JOURS', 'jours_pour_60000',
           round(60000 / nullif(t.base + t.supp, 0) * 30)::text from tarif t
    union all
    select 13, 'JOURS', 'echeance_actuelle',
           coalesce(to_char(e.date_expiration, 'DD/MM/YYYY HH24:MI'), '-')
      from ent e
    union all
    select 14, 'JOURS', 'echeance_si_30000',
           to_char(greatest(e.date_expiration, now())
                   + make_interval(days => round(30000 / nullif(t.base + t.supp, 0) * 30)::int),
                   'DD/MM/YYYY HH24:MI')
      from ent e, tarif t
    union all
    select 15, 'JOURS', 'echeance_si_60000',
           to_char(greatest(e.date_expiration, now())
                   + make_interval(days => round(60000 / nullif(t.base + t.supp, 0) * 30)::int),
                   'DD/MM/YYYY HH24:MI')
      from ent e, tarif t

    -- Qui est rattaché à l'entreprise (patron + collaborateurs) ?
    union all
    select 20 + row_number() over (order by u.email), 'UTILISATEUR',
           coalesce(u.email, '?'),
           concat_ws(' | ',
             'new_role=' || coalesce(u.new_role::text, '-'),
             'role='    || coalesce(u.role::text, '-'),
             'valide='  || coalesce(u.valide::text, '-'),
             'ent='     || coalesce(u.entreprise_id::text, '-'),
             'parent='  || coalesce(u.parent_id::text, '-'),
             'est_patron=' || (u.id::text = e.owner_id::text)::text)
      from public.utilisateurs u, ent e
     where u.id::text = e.owner_id::text
        or u.entreprise_id::text in (e.id::text, e.owner_id::text)
        or u.parent_id::text in (e.id::text, e.owner_id::text)

    -- Transactions SerdiPay, avec tout ce qui permet de trancher « débité ou non »
    union all
    select 60 + row_number() over (order by s.created_at), 'SERDIPAY',
           coalesce(s.reference, '?') || ' | ' || coalesce(s.statut, '?'),
           coalesce(s.montant, 0)::text
             || ' | tél='      || coalesce(s.telephone, '-')
             || ' | opérateur='|| coalesce(s.operateur, '-')
             || ' | REF FOURNISSEUR=' || coalesce(s.provider_reference, 'AUCUNE')
             || ' | payé_le='  || coalesce(to_char(s.paye_le, 'DD/MM/YYYY HH24:MI'), '-')
             || ' | expire_le='|| coalesce(to_char(s.expire_le, 'DD/MM/YYYY HH24:MI'), '-')
             || ' | motif='    || coalesce(s.motif_echec, '-')
      from public.paiements_serdipay s, ent e
     where s.entreprise_id::text = e.id::text
  ) t
 order by ord;
