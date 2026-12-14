-- ============================================================================
--  DIAGNOSTIC (LECTURE SEULE) — « Portes Ouvertes » / jeankapenga
--  ---------------------------------------------------------------------------
--  Où l'exécuter : Supabase → SQL Editor → New query → coller → Run
--  Aucune écriture : uniquement des SELECT. L'application n'est pas touchée.
--
--  ⚠️ Le SQL Editor n'affiche que le résultat de la DERNIÈRE instruction :
--     tout tient donc dans un seul SELECT final (table unique section/info).
-- ============================================================================

select set_config('search_path', 'public, extensions', true);

with cible as (
  select e.id
    from public.entreprises e
   where lower(regexp_replace(e.nom, '[^[:alnum:]]', '', 'g'))
         like '%portesouvertes%'
   order by e.created_at
   limit 1
),
ent as (
  select e.*
    from public.entreprises e
    join cible c on c.id = e.id
),
pay as (
  select p.*
    from public.paiements_abonnements_laperle p
    join ent e on p.entreprise_id::text = e.id::text
),
ser as (
  select s.*
    from public.paiements_serdipay s
    join ent e on s.entreprise_id::text = e.id::text
),
coll as (
  select count(*)::int as nb
    from public.utilisateurs u
    join ent e
      on (u.entreprise_id::text = e.id::text
          or (u.entreprise_id is null
              and u.parent_id::text = e.owner_id::text))
   -- ⚠️ utilisateurs.valide est un ENTIER dans cette base (pas un boolean)
   where coalesce(u.valide, 1) <> 0
     and u.id::text <> e.owner_id::text
),
patron as (
  select u.id, u.email,
         coalesce(u.nom, '') || ' ' || coalesce(u.prenom, '') as nom_complet
    from public.utilisateurs u
    join ent e on u.id::text = e.owner_id::text
   limit 1
),
prix as (
  select public.rpc_abonnement_prix_du_cycle(e.id) as cycle
    from ent e
),
agg as (
  select count(*)::int                      as nb,
         coalesce(sum(montant), 0)           as total,
         max(created_at)                     as dernier
    from pay
)
select ord, section, info, valeur
  from (
    select 10 as ord, 'ENTREPRISE' as section, 'id' as info, e.id::text as valeur from ent e
    union all select 11, 'ENTREPRISE', 'nom',                e.nom from ent e
    union all select 12, 'ENTREPRISE', 'statut',             e.statut::text from ent e
    union all select 13, 'ENTREPRISE', 'activation_etape',   coalesce(e.activation_etape::text, '') from ent e
    union all select 14, 'ENTREPRISE', 'date_activation',
                   coalesce(to_char(e.date_activation, 'DD/MM/YYYY HH24:MI'), '') from ent e
    union all select 15, 'ENTREPRISE', 'date_expiration',
                   coalesce(to_char(e.date_expiration, 'DD/MM/YYYY HH24:MI'), '') from ent e
    union all select 16, 'ENTREPRISE', 'temps_restant',
                   coalesce((e.date_expiration - now())::text, '') from ent e
    union all select 17, 'ENTREPRISE', 'devise',             coalesce(e.devise, 'CDF') from ent e

    union all select 20, 'MONTANTS', 'prix_installation',    coalesce(e.prix_installation, 0)::text from ent e
    union all select 21, 'MONTANTS', 'prix_abonnement_mensuel',
                   coalesce(e.prix_abonnement_mensuel, 0)::text from ent e
    union all select 22, 'MONTANTS', 'montant_total_du (cycle en cours)',
                   coalesce(e.montant_total_du, 0)::text from ent e
    union all select 23, 'MONTANTS', 'montant_deja_paye',
                   coalesce(e.montant_deja_paye, 0)::text from ent e
    union all select 24, 'MONTANTS', 'solde_restant',
                   coalesce(e.solde_restant, 0)::text from ent e
    union all select 25, 'MONTANTS', 'cycles_prepayes',
                   coalesce(e.cycles_prepayes, 0)::text from ent e
    union all select 26, 'MONTANTS', 'supplement_collaborateurs',
                   coalesce(e.supplement_collaborateurs, 0)::text from ent e

    union all select 30, 'TARIF', 'prix_du_cycle (rpc_abonnement_prix_du_cycle)',
                   coalesce((select cycle from prix), 0)::text
    union all select 31, 'TARIF', 'collaborateurs_factures',
                   (select nb from coll)::text
    union all select 32, 'TARIF', 'duree_cycle_jours',
                   coalesce((select g.duree_abonnement_jours
                               from public.groupes_tarifaires g
                              limit 1), 30)::text

    union all select 40, 'PATRON', 'email',       coalesce((select email from patron), '')
    union all select 41, 'PATRON', 'nom_complet', coalesce((select nom_complet from patron), '')

    union all select 50, 'PAIEMENTS', 'nombre',            (select nb from agg)::text
    union all select 51, 'PAIEMENTS', 'total_encaisse',     (select total from agg)::text
    union all select 52, 'PAIEMENTS', 'dernier_paiement',
                   coalesce(to_char((select dernier from agg), 'DD/MM/YYYY HH24:MI'), '')
    union all select 53, 'PAIEMENTS', 'total_especes',
                   coalesce((select sum(montant) from pay
                              where lower(coalesce(mode_paiement, '')) like '%esp%'), 0)::text
    union all select 54, 'PAIEMENTS', 'total_mobile_money',
                   coalesce((select sum(montant) from pay
                              where lower(coalesce(mode_paiement, '')) like '%mobile%'), 0)::text

    union all select 60, 'SERDIPAY', 'nombre_transactions',  (select count(*) from ser)::text
    union all select 61, 'SERDIPAY', 'montant_paye',
                   coalesce((select sum(montant) from ser where statut = 'paye'), 0)::text
    union all select 62, 'SERDIPAY', 'montant_en_attente',
                   coalesce((select sum(montant) from ser where statut = 'en_attente'), 0)::text

    -- Détail des versements (un par ligne)
    union all
    select 100 + row_number() over (order by p.created_at),
           'DETAIL PAIEMENT',
           to_char(p.created_at, 'DD/MM/YYYY HH24:MI')
             || ' | ' || coalesce(p.mode_paiement, '?')
             || ' | ' || coalesce(p.type_paiement, '?'),
           p.montant::text
             || '  (cumul ' || coalesce(p.total_apres, 0)::text
             || ' / solde ' || coalesce(p.solde_apres, 0)::text || ')'
             || case when coalesce(p.note, '') <> '' then ' — ' || p.note else '' end
      from pay p

    -- Détail des transactions SerdiPay (un par ligne)
    union all
    select 300 + row_number() over (order by s.created_at),
           'DETAIL SERDIPAY',
           to_char(s.created_at, 'DD/MM/YYYY HH24:MI')
             || ' | ' || coalesce(s.statut, '?')
             || ' | ' || coalesce(s.reference, '?'),
           s.montant::text
             || case when coalesce(s.provider_reference, '') <> ''
                     then '  (ref fournisseur ' || s.provider_reference || ')'
                     else '  (AUCUNE référence fournisseur)' end
      from ser s
  ) t
 order by ord;
