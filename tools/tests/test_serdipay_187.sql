-- ============================================================================
--  BIASHARA YANGU — TESTS DE LA MIGRATION 187 (SERDIPAY)
--  ---------------------------------------------------------------------------
--  ⚠️ À EXÉCUTER SUR UN ENVIRONNEMENT DE RECETTE (jamais en production) :
--     le script crée des comptes et une entreprise de test, puis fait
--     `ROLLBACK`. Aucune donnée réelle n'est modifiée.
--
--  PRÉREQUIS
--    • migrations 79, 115, 130, 185, 186 et 187 exécutées ;
--    • exécuter ce fichier d'un seul bloc dans le SQL Editor (le ROLLBACK
--      final doit s'appliquer à toutes les assertions).
--
--  CE QUI EST VÉRIFIÉ
--    1. paiement réussi → une seule prolongation + activation ;
--    2. webhook rejoué → `deja:true`, aucune seconde prolongation ;
--    3. montant inférieur → refus PERSISTÉ, aucune activation ;
--    4. devise différente → refus PERSISTÉ, aucune activation ;
--    5. paiement échoué → aucune activation ;
--    6. collaborateurs inclus → couverture écrite jusqu'à la nouvelle
--       échéance, ET SEULEMENT s'ils sont encore actifs ;
--    7. aucun supplément facturé → aucune couverture accordée.
-- ============================================================================

begin;

do $test$
declare
  v_owner      uuid := gen_random_uuid();
  v_finance    uuid := gen_random_uuid();
  v_collab1    uuid := gen_random_uuid();
  v_collab2    uuid := gen_random_uuid();
  v_ent        uuid := gen_random_uuid();
  v_fk_auth    boolean := false;

  v_ouverture  jsonb;
  v_ref        text;
  v_res        jsonb;

  v_exp_avant  timestamptz;
  v_exp_apres  timestamptz;
  v_cov1       timestamptz;
  v_cov2       timestamptz;
  v_statut     text;
  v_supp       numeric;
  v_nb_ids     integer;
begin
  -- ── FIXTURES ────────────────────────────────────────────────────────────
  -- Certaines bases ont `public.utilisateurs.id references auth.users(id)`.
  -- Dans ce cas, on crée d'abord des comptes Auth (mot de passe vide : ils ne
  -- servent qu'à porter une fiche) ; le trigger de la migration 138 crée la
  -- fiche, que l'on aligne ensuite. Sinon, on insère les fiches directement.
  select exists (
    select 1
      from pg_constraint c
      join pg_class t on t.oid = c.conrelid
      join pg_namespace n on n.oid = t.relnamespace
     where n.nspname = 'public'
       and t.relname = 'utilisateurs'
       and c.contype = 'f'
       and pg_get_constraintdef(c.oid) ilike '%auth.users%'
  ) into v_fk_auth;

  if v_fk_auth then
    insert into auth.users (
      id, instance_id, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, aud, role, created_at, updated_at
    ) values
      (v_owner, '00000000-0000-0000-0000-000000000000',
       'test187-owner@example.invalid', '', now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       '{"nom":"TEST187","prenom":"Patron"}'::jsonb,
       'authenticated', 'authenticated', now(), now()),
      (v_finance, '00000000-0000-0000-0000-000000000000',
       'test187-finance@example.invalid', '', now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       '{"nom":"TEST187","prenom":"Finance"}'::jsonb,
       'authenticated', 'authenticated', now(), now()),
      (v_collab1, '00000000-0000-0000-0000-000000000000',
       'test187-c1@example.invalid', '', now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       '{"nom":"TEST187","prenom":"Collab1"}'::jsonb,
       'authenticated', 'authenticated', now(), now()),
      (v_collab2, '00000000-0000-0000-0000-000000000000',
       'test187-c2@example.invalid', '', now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       '{"nom":"TEST187","prenom":"Collab2"}'::jsonb,
       'authenticated', 'authenticated', now(), now())
    on conflict (id) do nothing;

    -- Le trigger peut avoir créé les fiches : on les aligne sur le scénario.
    insert into public.utilisateurs (
      id, email, nom, prenom, telephone, role, new_role, valide,
      parent_id, entreprise_id
    ) values
      (v_owner, 'test187-owner@example.invalid', 'TEST187', 'Patron',
       '0970000001', 'admin', 'PROPRIETAIRE'::public.role_utilisateur_enum, 1,
       null, null),
      (v_finance, 'test187-finance@example.invalid', 'TEST187', 'Finance',
       '0970000002', 'admin', 'FINANCE_LAPERLE'::public.role_utilisateur_enum, 1,
       null, null),
      (v_collab1, 'test187-c1@example.invalid', 'TEST187', 'Collab1',
       '0970000003', 'collaborateur', 'VENDEUR'::public.role_utilisateur_enum, 1,
       v_owner, null),
      (v_collab2, 'test187-c2@example.invalid', 'TEST187', 'Collab2',
       '0970000004', 'collaborateur', 'VENDEUR'::public.role_utilisateur_enum, 1,
       v_owner, null)
    on conflict (id) do update
      set role = excluded.role,
          new_role = excluded.new_role,
          valide = 1,
          telephone = coalesce(public.utilisateurs.telephone, excluded.telephone),
          parent_id = excluded.parent_id;

  else
    insert into public.utilisateurs
      (id, email, nom, prenom, telephone, role, new_role, valide,
       parent_id, entreprise_id)
    values
      (v_owner, 'test187-owner@example.invalid', 'TEST187', 'Patron',
       '0970000001', 'admin', 'PROPRIETAIRE'::public.role_utilisateur_enum, 1,
       null, null);

    insert into public.utilisateurs
      (id, email, nom, prenom, telephone, role, new_role, valide,
       parent_id, entreprise_id)
    values
      (v_finance, 'test187-finance@example.invalid', 'TEST187', 'Finance',
       '0970000002', 'admin', 'FINANCE_LAPERLE'::public.role_utilisateur_enum, 1,
       null, null),
      (v_collab1, 'test187-c1@example.invalid', 'TEST187', 'Collab1',
       '0970000003', 'collaborateur', 'VENDEUR'::public.role_utilisateur_enum, 1,
       v_owner, null),
      (v_collab2, 'test187-c2@example.invalid', 'TEST187', 'Collab2',
       '0970000004', 'collaborateur', 'VENDEUR'::public.role_utilisateur_enum, 1,
       v_owner, null);
  end if;

  insert into public.entreprises (
    id, nom, owner_id, devise, statut, activation_etape,
    date_activation, date_expiration,
    prix_installation, prix_abonnement_mensuel,
    montant_total_du, montant_deja_paye, solde_restant,
    cycles_prepayes, supplement_collaborateurs
  ) values (
    v_ent, 'ENTREPRISE TEST 187', v_owner, 'CDF',
    'ACTIF'::public.statut_abonnement_enum, 'actif',
    now() - interval '1 day', now() + interval '10 days',
    0, 10000,
    10000, 10000, 0,
    1, 0
  );

  -- Rattachement à l'entreprise de test.
  -- ⚠️ Le PATRON doit lui aussi porter l'entreprise dans `entreprise_id` :
  --    c'est la colonne que lit `mon_entreprise_id()`. Sans cela,
  --    `rpc_serdipay_ouvrir` répond ENTREPRISE_REFUSEE (entreprise demandée
  --    différente de l'entreprise active).
  update public.utilisateurs
     set entreprise_id = v_ent
   where id = v_owner;

  update public.utilisateurs
     set entreprise_id = v_ent
   where id in (v_collab1, v_collab2);

  -- Session « propriétaire » (auth.uid() lit ces réglages).
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  -- Contrôle du contexte AVANT l'appel : c'est ce qui a produit
  -- ENTREPRISE_REFUSEE quand le patron n'était pas rattaché.
  if public.mon_entreprise_id() is distinct from v_ent then
    raise exception
      'TEST 187 — PREPARATION : mon_entreprise_id() = % au lieu de % (auth.uid() = %). Rattachez le patron à l''entreprise de test.',
      public.mon_entreprise_id(), v_ent, auth.uid();
  end if;

  -- La liste facturée doit contenir les 2 collaborateurs.
  if coalesce(cardinality(public.abonnement_collaborateurs_ids(v_ent)), 0) <> 2 then
    raise exception
      'TEST 187 — PREPARATION : 2 collaborateurs attendus dans abonnement_collaborateurs_ids, obtenu %.',
      coalesce(cardinality(public.abonnement_collaborateurs_ids(v_ent)), 0);
  end if;

  -- ═══════════════════════════════════════════════════════════════════════
  --  1. PAIEMENT RÉUSSI : UNE SEULE PROLONGATION, ACTIVATION, COUVERTURE
  -- ═══════════════════════════════════════════════════════════════════════
  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;

  v_ref := v_ouverture ->> 'reference';

  if v_ref is null then
    raise exception 'TEST 187 — 1 : rpc_serdipay_ouvrir n''a pas renvoyé de référence.';
  end if;

  -- Le montant doit inclure 2 × 2 500 de supplément, sans prix en dur ici.
  if (v_ouverture ->> 'montant')::numeric
     <> (10000 + public.abonnement_supplement_collaborateurs(v_ent)) then
    raise exception
      'TEST 187 — 1 : montant ouvert % alors que base + supplément = %.',
      (v_ouverture ->> 'montant')::numeric,
      (10000 + public.abonnement_supplement_collaborateurs(v_ent));
  end if;

  select date_expiration into v_exp_avant
    from public.entreprises where id = v_ent;

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-1',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if coalesce((v_res ->> 'ok')::boolean, false) is not true
     or coalesce((v_res ->> 'deja')::boolean, false) is true then
    raise exception 'TEST 187 — 1 : confirmation inattendue : %', v_res;
  end if;

  select statut::text, date_expiration into v_statut, v_exp_apres
    from public.entreprises where id = v_ent;

  if v_statut <> 'ACTIF' then
    raise exception 'TEST 187 — 1 : statut % au lieu de ACTIF.', v_statut;
  end if;

  if v_exp_apres <= v_exp_avant then
    raise exception
      'TEST 187 — 1 : échéance non prolongée (% → %).', v_exp_avant, v_exp_apres;
  end if;

  select paye_jusqu_au into v_cov1
    from public.collaborateur_couvertures where utilisateur_id = v_collab1;
  select paye_jusqu_au into v_cov2
    from public.collaborateur_couvertures where utilisateur_id = v_collab2;

  if v_cov1 is null or v_cov1 < v_exp_apres - interval '1 second'
     or v_cov2 is null or v_cov2 < v_exp_apres - interval '1 second' then
    raise exception
      'TEST 187 — 1 : couverture collaborateurs incorrecte (c1=%, c2=%, échéance=%).',
      v_cov1, v_cov2, v_exp_apres;
  end if;

  if (select statut from public.paiements_serdipay where reference = v_ref) <> 'paye' then
    raise exception 'TEST 187 — 1 : le paiement n''est pas marqué payé.';
  end if;

  -- ═══════════════════════════════════════════════════════════════════════
  --  2. REJEU DU MÊME WEBHOOK : AUCUNE SECONDE PROLONGATION
  -- ═══════════════════════════════════════════════════════════════════════
  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-1',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric,
    p_payload             => '{"test":true,"rejeu":1}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if coalesce((v_res ->> 'deja')::boolean, false) is not true then
    raise exception 'TEST 187 — 2 : le rejeu n''a pas répondu « déjà traité » : %', v_res;
  end if;

  if (select date_expiration from public.entreprises where id = v_ent) <> v_exp_apres then
    raise exception 'TEST 187 — 2 : le rejeu a prolongé une seconde fois.';
  end if;

  -- ═══════════════════════════════════════════════════════════════════════
  --  3. MONTANT INFÉRIEUR : REFUS PERSISTÉ, AUCUNE ACTIVATION
  -- ═══════════════════════════════════════════════════════════════════════
  -- ⚠️ La confirmation précédente a emprunté l'identité de l'acteur Finance
  --    (set_config local à la transaction). On restaure la session du patron.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;
  v_ref := v_ouverture ->> 'reference';
  v_exp_avant := v_exp_apres;

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-3',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric - 1000,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if (v_res ->> 'code') <> 'MONTANT_INCORRECT' then
    raise exception 'TEST 187 — 3 : refus attendu MONTANT_INCORRECT, obtenu %', v_res;
  end if;

  if (select statut from public.paiements_serdipay where reference = v_ref) <> 'echoue' then
    raise exception
      'TEST 187 — 3 : le refus n''a PAS été persisté (la ligne reste %).',
      (select statut from public.paiements_serdipay where reference = v_ref);
  end if;

  if (select date_expiration from public.entreprises where id = v_ent) <> v_exp_avant then
    raise exception 'TEST 187 — 3 : une activation a eu lieu malgré le mauvais montant.';
  end if;

  -- Le refus n'a pas soldé le cycle : on remet le dossier à « cycle soldé »
  -- pour que le scénario suivant ouvre un NOUVEL instantané.
  update public.entreprises
     set montant_deja_paye = montant_total_du,
         solde_restant = 0,
         statut = 'ACTIF'::public.statut_abonnement_enum,
         updated_at = now()
   where id = v_ent;

  -- ═══════════════════════════════════════════════════════════════════════
  --  4. MAUVAISE DEVISE : REFUS PERSISTÉ, AUCUNE ACTIVATION
  -- ═══════════════════════════════════════════════════════════════════════
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;
  v_ref := v_ouverture ->> 'reference';

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-4',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'USD',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if (v_res ->> 'code') <> 'DEVISE_INCORRECTE' then
    raise exception 'TEST 187 — 4 : refus attendu DEVISE_INCORRECTE, obtenu %', v_res;
  end if;

  if (select statut from public.paiements_serdipay where reference = v_ref) <> 'echoue' then
    raise exception 'TEST 187 — 4 : le refus de devise n''a pas été persisté.';
  end if;

  if (select date_expiration from public.entreprises where id = v_ent) <> v_exp_avant then
    raise exception 'TEST 187 — 4 : une activation a eu lieu malgré la mauvaise devise.';
  end if;

  -- Même remise à zéro que pour le test 3.
  update public.entreprises
     set montant_deja_paye = montant_total_du,
         solde_restant = 0,
         statut = 'ACTIF'::public.statut_abonnement_enum,
         updated_at = now()
   where id = v_ent;

  -- ═══════════════════════════════════════════════════════════════════════
  --  5. PAIEMENT ÉCHOUÉ : AUCUNE ACTIVATION
  -- ═══════════════════════════════════════════════════════════════════════
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;
  v_ref := v_ouverture ->> 'reference';

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'echoue',
    p_provider_reference  => 'PROV-TEST-187-5',
    p_montant_recu        => null,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if (select statut from public.paiements_serdipay where reference = v_ref) <> 'echoue' then
    raise exception 'TEST 187 — 5 : le paiement échoué n''est pas marqué echoue.';
  end if;

  if (select date_expiration from public.entreprises where id = v_ent) <> v_exp_avant then
    raise exception 'TEST 187 — 5 : une activation a eu lieu pour un paiement échoué.';
  end if;

  -- Même remise à zéro : le test 6 doit ouvrir un cycle avec la NOUVELLE
  -- liste de collaborateurs (un seul actif).
  update public.entreprises
     set montant_deja_paye = montant_total_du,
         solde_restant = 0,
         statut = 'ACTIF'::public.statut_abonnement_enum,
         updated_at = now()
   where id = v_ent;

  -- ═══════════════════════════════════════════════════════════════════════
  --  6. UN SEUL COLLABORATEUR ACTIF : LA COUVERTURE SUIT LA FACTURATION
  -- ═══════════════════════════════════════════════════════════════════════
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  update public.utilisateurs set valide = 0 where id = v_collab2;

  -- On mémorise l'ancienne couverture de c2 : elle ne doit PAS avancer.
  select paye_jusqu_au into v_cov2
    from public.collaborateur_couvertures where utilisateur_id = v_collab2;

  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;
  v_ref := v_ouverture ->> 'reference';

  v_supp   := (v_ouverture ->> 'supplement_collaborateurs')::numeric;
  v_nb_ids := (v_ouverture ->> 'collaborateurs_inclus')::int;

  if v_nb_ids <> 1 then
    raise exception 'TEST 187 — 6 : % collaborateur(s) inclus au lieu de 1.', v_nb_ids;
  end if;

  if v_supp <> public.abonnement_prix_collaborateur() then
    raise exception
      'TEST 187 — 6 : supplément % au lieu de % (1 collaborateur).',
      v_supp, public.abonnement_prix_collaborateur();
  end if;

  v_exp_avant := v_exp_apres;

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-6',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if coalesce((v_res ->> 'ok')::boolean, false) is not true then
    raise exception 'TEST 187 — 6 : confirmation refusée : %', v_res;
  end if;

  select date_expiration into v_exp_apres from public.entreprises where id = v_ent;

  select paye_jusqu_au into v_cov1
    from public.collaborateur_couvertures where utilisateur_id = v_collab1;

  if v_cov1 < v_exp_apres - interval '1 second' then
    raise exception
      'TEST 187 — 6 : le collaborateur actif n''est pas couvert jusqu''à % (obtenu %).',
      v_exp_apres, v_cov1;
  end if;

  if (select paye_jusqu_au from public.collaborateur_couvertures
       where utilisateur_id = v_collab2) is distinct from v_cov2 then
    raise exception
      'TEST 187 — 6 : un collaborateur DÉSACTIVÉ a été couvert par le paiement.';
  end if;

  -- ═══════════════════════════════════════════════════════════════════════
  --  7. AUCUN SUPPLÉMENT FACTURÉ → AUCUNE COUVERTURE
  -- ═══════════════════════════════════════════════════════════════════════
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  update public.utilisateurs set valide = 0 where id = v_collab1;

  select public.rpc_serdipay_ouvrir(
           'abonnement', null, '0970000001', 'orange', v_ent, null
         ) into v_ouverture;
  v_ref := v_ouverture ->> 'reference';

  if (v_ouverture ->> 'supplement_collaborateurs')::numeric <> 0
     or (v_ouverture ->> 'collaborateurs_inclus')::int <> 0 then
    raise exception
      'TEST 187 — 7 : supplément/collaborateurs non nuls sans collaborateur actif : %',
      v_ouverture;
  end if;

  v_exp_avant := v_exp_apres;

  v_res := public.rpc_serdipay_confirmer(
    p_reference           => v_ref,
    p_statut              => 'paye',
    p_provider_reference  => 'PROV-TEST-187-7',
    p_montant_recu        => (v_ouverture ->> 'montant')::numeric,
    p_payload             => '{"test":true}'::jsonb,
    p_devise_recue        => 'CDF',
    p_verifie_fournisseur => true,
    p_source              => 'test'
  );

  if coalesce((v_res ->> 'ok')::boolean, false) is not true then
    raise exception 'TEST 187 — 7 : confirmation refusée : %', v_res;
  end if;

  if (select coalesce((v_res ->> 'collaborateurs_couverts')::int, -1)) <> 0 then
    raise exception
      'TEST 187 — 7 : % collaborateur(s) couvert(s) alors que le supplément est nul.',
      (v_res ->> 'collaborateurs_couverts');
  end if;

  raise notice
    'TESTS 187 OK : paiement unique, rejeu idempotent, refus persistés (montant/devise/échec), couverture limitée aux collaborateurs facturés et actifs.';
end
$test$;

-- ⚠️ Aucune donnée de test ne doit rester : tout est annulé.
rollback;

select 'TESTS 187 — ROLLBACK EFFECTUÉ (aucune donnée conservée)' as resultat;
