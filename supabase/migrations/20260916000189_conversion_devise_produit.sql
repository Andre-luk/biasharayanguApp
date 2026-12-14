-- ============================================================================
--  biashara_yangu — CORRECTIF 189 : LA DEVISE DE L'ARTICLE VAUT AUSSI À LA VENTE
--  ---------------------------------------------------------------------------
--  LE BUG (constaté par le propriétaire)
--    « Un produit coûte 2 $ ; quand je le vends, la facture, le tableau de
--      bord et le rapport affichent 2 CDF au lieu de 2 $ convertis. »
--
--  POURQUOI
--    Le Module 29 a ajouté `produits.devise` : un article peut être prixé en
--    dollars dans une boutique tenue en francs. L'APPLICATION (panier, écran
--    de caisse) convertissait déjà au taux du jour — c'est pour cela que le
--    caissier voyait 5 600 CDF et rendait la monnaie correctement.
--    Mais le SERVEUR (`rpc_vente_valider`) relisait `produits.prix_vente`
--    SANS tenir compte de `produits.devise` : il enregistrait « 2 » dans
--    `ventes.prix` et dans `caisse.montant_total`. La facture, le tableau de
--    bord et tous les rapports — qui se contentent d'additionner ces
--    colonnes — affichaient donc 2 CDF.
--
--  CE QUE FAIT CE SCRIPT
--    1. Deux helpers :
--         • `devise_de_travail(espace)` = espace → entreprise → plateforme
--           (miroir exact de `rpc_devise_etat` / `DeviseService`) ;
--         • `montant_en_devise_entreprise(montant, devise_article, espace)`
--           = conversion au taux du jour (francs arrondis à l'unité).
--    2. `rpc_vente_valider` : le prix unitaire (et le prix d'emballage) est
--       converti AVANT le calcul du total, de la négociation et des cadeaux.
--       `ventes.prix`, `ventes.prix_catalogue`, `caisse.montant_total` et la
--       réponse à l'application sont donc exprimés dans la devise de
--       l'entreprise — une seule monnaie pour additionner et encaisser.
--    3. `rpc_commande_ligne_ajouter` (restaurant) : même conversion, pour que
--       l'addition d'une table soit juste elle aussi.
--    4. Coût des marchandises : `produits.prix_achat` est saisi dans la
--       devise de l'article ; il est converti partout où la marge est
--       calculée (`finance_stats_periode`, `rpc_finance_tableau_bord`,
--       `rpc_finance_rapport`, `rpc_rapport_entreprise`,
--       `analyse_lignes_ventes`) — sinon la marge d'un article en dollars
--       serait 2 800 fois trop belle.
--
--    5. Ventes flexibles : le PROPRIÉTAIRE peut toujours négocier, réduire
--       et offrir (même sans réglage enregistré). Avant, la négociation et
--       la réduction étaient masquées tant qu'aucun réglage n'existait : il
--       était impossible de vendre au prix DISCUTÉ (« montant insuffisant »).
--       Les collaborateurs restent soumis au réglage du patron.
--
--  ⚠️ CE QUI NE CHANGE PAS
--    • Le prix catalogue (`produits.prix_vente`, `produits.prix_achat`) reste
--      CELUI QUE LE COMMERÇANT A SAISI, dans la devise de l'article.
--    • Aucune donnée n'est réécrite : les ventes déjà enregistrées gardent
--      leurs montants. (Un bloc de réparation OPTIONNEL est fourni en fin de
--      fichier, commenté.)
--    • Les rôles de la plateforme (abonnements, quotas IA) restent en CDF.
--
--  OÙ L'EXÉCUTER
--    Supabase Dashboard → SQL Editor → New query → coller → Run
--
--  ⚠️ IDEMPOTENT : peut être relancé sans effet de bord.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);

-- Garde : la colonne `produits.devise` vient du Module 29 (migration 0114).
do $$
begin
  if not exists (
    select 1
      from information_schema.columns c
     where c.table_schema = 'public'
       and c.table_name = 'produits'
       and c.column_name = 'devise'
  ) then
    raise exception
      'Colonne public.produits.devise absente : exécutez d''abord 20260916000114_devise_par_produit.sql.';
  end if;
end $$;


-- ============================================================================
--  1. HELPERS — DEVISE DE TRAVAIL ET CONVERSION D'UN MONTANT D'ARTICLE
-- ============================================================================
--  Miroir SQL de `DeviseService` (Dart) : espace actif → entreprise →
--  plateforme. Tous les TOTAUX de l'application (vente, panier, facture,
--  caisse, tableau de bord, rapports) sont tenus dans CETTE devise.

create or replace function public.devise_de_travail(p_espace uuid)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_ent    uuid;
  v_devise text;
  v_esp    text;
  v_defaut text := 'CDF';
begin
  v_ent := public.entreprise_de_proprietaire(p_espace);

  if v_ent is not null then
    select nullif(upper(btrim(coalesce(e.devise, ''))), '') into v_devise
      from public.entreprises e
     where e.id = v_ent;
  end if;

  -- Devise propre à l'espace de travail (prioritaire).
  if p_espace is not null then
    select nullif(upper(btrim(coalesce(s.devise, ''))), '') into v_esp
      from public.espaces s
     where s.id = p_espace;
    v_devise := coalesce(v_esp, v_devise);
  end if;

  begin
    select coalesce(nullif(btrim(x.value ->> 'devise_defaut'), ''), 'CDF')
      into v_defaut
      from public.app_settings x
     where x.key = 'devises';
  exception when others then
    v_defaut := 'CDF';
  end;

  return coalesce(nullif(v_devise, ''), v_defaut, 'CDF');
end;
$$;

comment on function public.devise_de_travail(uuid) is
  'Module 29 — devise de travail d''un espace : espace → entreprise → plateforme (miroir de rpc_devise_etat).';

revoke all on function public.devise_de_travail(uuid) from public, anon;
grant execute on function public.devise_de_travail(uuid) to authenticated;


-- ⚠️ Les prix de la base sont en `real` (`produits.prix_vente`, `prix_achat`,
--    `conditionnements.prix_vente`) et PostgreSQL n'applique PAS la conversion
--    implicite real → numeric dans un appel de fonction : sans le paramètre
--    `double precision` ci-dessous, tout appel répondait
--    « function public.montant_en_devise_entreprise(real, text, uuid) does
--    not exist ». `numeric` reste accepté (conversion implicite vers float8).
--    On supprime l'ancienne signature pour ne pas laisser deux surcharges.
drop function if exists public.montant_en_devise_entreprise(numeric, text, uuid);

create or replace function public.montant_en_devise_entreprise(
  p_montant double precision,
  p_devise  text,
  p_espace  uuid
)
returns numeric
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_source text := nullif(upper(btrim(coalesce(p_devise, ''))), '');
  v_cible  text := public.devise_de_travail(p_espace);
  v_taux   numeric;
  v_res    numeric;
begin
  if p_montant is null then
    return null;
  end if;

  -- Article sans devise (ou devise identique) → montant inchangé.
  if v_source is null or v_source = v_cible then
    return round(coalesce(p_montant, 0)::numeric, 2);
  end if;

  v_taux := public.taux_change_effectif(
    public.entreprise_de_proprietaire(p_espace)
  );
  if v_taux is null or v_taux <= 0 then
    v_taux := 2800;
  end if;

  if v_source = 'USD' and v_cible = 'CDF' then
    v_res := p_montant::numeric * v_taux;
  elsif v_source = 'CDF' and v_cible = 'USD' then
    v_res := p_montant::numeric / v_taux;
  else
    -- Devise inconnue : on ne devine pas, on laisse le montant tel quel.
    return round(coalesce(p_montant, 0)::numeric, 2);
  end if;

  -- Le franc n'a pas de centimes : arrondi à l'unité.
  if v_cible = 'CDF' then
    return round(v_res, 0);
  end if;
  return round(v_res, 2);
end;
$$;

comment on function public.montant_en_devise_entreprise(double precision, text, uuid) is
  'Module 29 — convertit un montant exprimé dans la devise d''un ARTICLE vers la devise de travail de l''entreprise (taux du jour).';

revoke all on function public.montant_en_devise_entreprise(double precision, text, uuid) from public, anon;
grant execute on function public.montant_en_devise_entreprise(double precision, text, uuid) to authenticated;

-- ============================================================================
--  boutique_parametres_vente_lire — version corrigée (droits du propriétaire)
-- ============================================================================
--  💡 LE PATRON N'A PAS À S'AUTORISER LUI-MÊME.
--    Tant qu'aucun réglage n'était enregistré (ce qui est le cas de la
--    plupart des boutiques), l'application cachait la négociation ET la
--    réduction au propriétaire : il ne pouvait PAS vendre au prix discuté
--    avec le client — « Montant insuffisant : montant attendu ».
--    Désormais, le propriétaire peut toujours négocier, réduire et offrir ;
--    ses COLLABORATEURS restent soumis au réglage et à la liste blanche
--    (`negociation_collaborateurs` / `reduction_collaborateurs`).
-- ============================================================================

create or replace function public.boutique_parametres_vente_lire()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_user      uuid := auth.uid();
  v_owner     uuid;
  v_param     jsonb;
  v_est_patron boolean;
  v_neg_collabs jsonb;
  v_red_collabs jsonb;
  v_cad_collabs jsonb;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour vendre.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  select to_jsonb(p) into v_param
    from public.parametres_vente p
   where p.owner_id = v_owner;

  if v_param is null then
    v_param := jsonb_build_object(
      'negociation_activee', false,
      'negociation_max_pct', 10,
      'negociation_prix_min', null,
      'negociation_collaborateurs', '[]'::jsonb,
      'reduction_activee', false,
      'reduction_max_pct', 10,
      'reduction_max_montant', null,
      'reduction_collaborateurs', '[]'::jsonb,
      'cadeaux_actifs', false,
      'cadeau_collaborateurs', '[]'::jsonb,
      'validation_seuil', null
    );
  end if;

  v_neg_collabs := coalesce(v_param->'negociation_collaborateurs', '[]'::jsonb);
  v_red_collabs := coalesce(v_param->'reduction_collaborateurs', '[]'::jsonb);
  v_cad_collabs := coalesce(v_param->'cadeau_collaborateurs', '[]'::jsonb);
  v_est_patron := (v_user = v_owner) or public.est_plateforme();

  return v_param || jsonb_build_object(
    'owner_id',         v_owner,
    'est_proprietaire', v_est_patron,
    -- Droits EFFECTIFS du demandeur, calculés une seule fois ici :
    'peut_negocier', (coalesce((v_param->>'negociation_activee')::boolean, false)
      or v_est_patron) and (
      v_est_patron
      or jsonb_array_length(v_neg_collabs) = 0
      or v_neg_collabs ? (v_user::text)
    ),
    'peut_reduire', (coalesce((v_param->>'reduction_activee')::boolean, false)
      or v_est_patron) and (
      v_est_patron
      or jsonb_array_length(v_red_collabs) = 0
      or v_red_collabs ? (v_user::text)
    ),
    'peut_offrir', (coalesce((v_param->>'cadeaux_actifs')::boolean, false)
      or v_est_patron) and (
      v_est_patron
      or jsonb_array_length(v_cad_collabs) = 0
      or v_cad_collabs ? (v_user::text)
    )
  );
end;
$$;
comment on function public.boutique_parametres_vente_lire() is
  'Module 25 + correctif 189 — réglages de vente flexible + droits effectifs : le propriétaire peut toujours négocier/réduire/offrir, les collaborateurs seulement si le patron l''a autorisé.';

revoke all on function public.boutique_parametres_vente_lire() from public, anon;
grant execute on function public.boutique_parametres_vente_lire() to authenticated;




-- ============================================================================
--  rpc_vente_valider — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.rpc_vente_valider(
  p_lignes             jsonb,
  p_mode_paiement      text default 'especes',
  p_montant_recu       numeric default null,
  p_numero_transaction text default null,
  p_client_id          bigint default null,
  p_remise             numeric default 0,
  p_remise_type        text default null,
  p_cadeaux            jsonb default null,
  p_reference_locale   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user        uuid := auth.uid();
  v_owner       uuid;
  v_mode        text := coalesce(nullif(btrim(lower(coalesce(p_mode_paiement, ''))), ''), 'especes');
  v_numero      text;
  v_vente_uuid  uuid := gen_random_uuid();
  v_ligne       jsonb;
  v_produit_id  bigint;
  v_produit     record;
  v_cond_id     uuid;
  -- ⚠️ `v_cond` est un `record` : on ne le LIT JAMAIS directement dans une
  -- expression (plpgsql lie ses champs AVANT d'exécuter l'expression, même
  -- dans une branche `case` non prise → « record "v_cond" is not assigned
  -- yet »). On recopie donc son libellé dans un texte, systématiquement.
  v_cond        record;
  v_cond_libelle text;
  v_qte_base    numeric;
  v_qte_vendue  numeric;
  v_prix_unit   numeric;
  v_prix_ligne  numeric;
  v_total       numeric := 0;
  v_total_cat   numeric := 0;
  v_negociation numeric := 0;
  v_lignes_retour jsonb := '[]'::jsonb;

  -- Module 25
  v_param       jsonb;
  v_neg_activee boolean := false;
  v_neg_max_pct numeric := 0;
  v_neg_prix_min numeric;
  v_neg_collabs jsonb := '[]'::jsonb;
  v_red_activee boolean := false;
  v_red_max_pct numeric := 0;
  v_red_max_montant numeric;
  v_red_collabs jsonb := '[]'::jsonb;
  v_cad_actifs  boolean := false;
  v_cad_collabs jsonb := '[]'::jsonb;
  v_bonus_auto  jsonb := '[]'::jsonb;
  v_auto        jsonb := '[]'::jsonb;
  v_regle       jsonb;
  v_valid_seuil numeric;
  v_est_patron  boolean;
  v_prix_nego   numeric;
  v_prix_cat    numeric;
  v_ecart       numeric;
  v_remise      numeric := 0;
  v_remise_type text;
  v_remise_taux numeric;
  v_cadeaux_in  jsonb := coalesce(p_cadeaux, '[]'::jsonb);
  v_cadeau      jsonb;
  v_cadeau_qte  numeric;
  v_cadeau_base numeric;
  v_cadeau_prix numeric;
  v_cadeau_val  numeric := 0;
  v_cadeau_cout numeric := 0;
  v_cadeau_cout_ligne numeric;
  v_cadeaux_retour jsonb := '[]'::jsonb;
  v_cout_cadeaux_complet boolean := true;
  v_reference   text := nullif(btrim(coalesce(p_reference_locale, '')), '');
  v_deja        record;
  v_validation  boolean := false;
  -- 💵 Module 29 — tolérance de comparaison des prix (voir plus bas).
  v_tolerance   numeric := 0.005;
begin
  -- 0. IDEMPOTENCE HORS LIGNE -------------------------------------------
  --  Une vente rejouée (réponse perdue, synchronisation relancée) ne doit
  --  jamais créer une deuxième vente, ni une deuxième sortie de stock.
  if v_reference is not null then
    select v2.numero_vente, v2.vente_uuid into v_deja
      from public.ventes v2
     where v2.reference_locale = v_reference
       and v2.owner_id = coalesce(public.mon_proprietaire(), auth.uid())
     limit 1;
    if found then
      return jsonb_build_object(
        'numero_vente',  v_deja.numero_vente,
        'vente_uuid',    v_deja.vente_uuid,
        'deja_enregistree', true,
        'total', (select coalesce(sum(x.prix), 0) from public.ventes x
                   where x.vente_uuid = v_deja.vente_uuid),
        'mode_paiement', v_mode,
        'date', now(),
        'lignes', coalesce((
          select jsonb_agg(jsonb_build_object(
                   'produit_id',    x.produit_id,
                   'nom',           p.nom,
                   'quantite_vendue', x.quantite,
                   'quantite_base', x.quantite,
                   'prix_unitaire', case when x.quantite > 0
                                         then round(x.prix / x.quantite, 2)
                                         else x.prix end,
                   'prix_catalogue', x.prix_catalogue,
                   'prix_negocie',  x.prix_negocie,
                   'total',         x.prix
                 ))
            from public.ventes x
            left join public.produits p on p.id = x.produit_id
           where x.vente_uuid = v_deja.vente_uuid
        ), '[]'::jsonb)
      );
    end if;
  end if;

  -- 1.a Session et rôle ------------------------------------------------
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour encaisser.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  if not (public.peut('caisse', 'creer') or public.est_plateforme()) then
    raise exception 'DROIT_REFUSE|Votre rôle ne permet pas d''encaisser une vente.';
  end if;

  -- 1.b Panier -----------------------------------------------------------
  if p_lignes is null
     or jsonb_typeof(p_lignes) <> 'array'
     or jsonb_array_length(p_lignes) = 0 then
    raise exception 'PANIER_VIDE|Le panier est vide : ajoutez au moins un article.';
  end if;

  -- 1.c Réglages de la boutique -----------------------------------------
  select to_jsonb(p) into v_param
    from public.parametres_vente p
   where p.owner_id = v_owner;

  if v_param is null then
    -- Aucun réglage : négociation, réduction et cadeaux sont DÉSACTIVÉS.
    v_param := '{}'::jsonb;
  end if;

  v_neg_activee := coalesce((v_param->>'negociation_activee')::boolean, false);
  v_neg_max_pct := coalesce((v_param->>'negociation_max_pct')::numeric, 0);
  v_neg_prix_min := nullif(v_param->>'negociation_prix_min', '')::numeric;
  v_neg_collabs := coalesce(v_param->'negociation_collaborateurs', '[]'::jsonb);
  v_red_activee := coalesce((v_param->>'reduction_activee')::boolean, false);
  v_red_max_pct := coalesce((v_param->>'reduction_max_pct')::numeric, 0);
  v_red_max_montant := nullif(v_param->>'reduction_max_montant', '')::numeric;
  v_red_collabs := coalesce(v_param->'reduction_collaborateurs', '[]'::jsonb);
  v_cad_actifs := coalesce((v_param->>'cadeaux_actifs')::boolean, false);
  v_cad_collabs := coalesce(v_param->'cadeau_collaborateurs', '[]'::jsonb);
  v_bonus_auto := coalesce(v_param->'bonus_auto', '[]'::jsonb);
  v_valid_seuil := nullif(v_param->>'validation_seuil', '')::numeric;
  v_est_patron := (v_user = v_owner) or public.est_plateforme();

  -- 💵 MODULE 29 — le franc n'a pas de centimes : on tolère une unité
  --  d'arrondi, car le client convertit avec le taux chargé sur SON appareil.
  v_tolerance := case when public.devise_de_travail(v_owner) = 'CDF'
                      then 1 else 0.005 end;

  -- 2 et 3. Vérification du stock (sous verrou) et relecture des prix ----
  --  On verrouille AUSSI les produits offerts : un cadeau consomme du stock.
  perform p.id
     from public.produits p
    where p.id in (
      select distinct (l->>'produit_id')::bigint
        from jsonb_array_elements(p_lignes) as l
      union
      select distinct (c->>'produit_id')::bigint
        from jsonb_array_elements(
               case when jsonb_typeof(v_cadeaux_in) = 'array'
                    then v_cadeaux_in else '[]'::jsonb end
             ) as c
    )
    order by p.id
      for update;

  for v_ligne in select * from jsonb_array_elements(p_lignes)
  loop
    v_produit_id := nullif(v_ligne->>'produit_id', '')::bigint;
    if v_produit_id is null then
      raise exception 'LIGNE_INVALIDE|Une ligne du panier n''a pas d''article.';
    end if;

    v_qte_base := coalesce((v_ligne->>'quantite')::numeric, 0);
    if v_qte_base <= 0 then
      raise exception 'LIGNE_INVALIDE|Quantité invalide pour l''article %.', v_produit_id;
    end if;

    v_qte_vendue := coalesce((v_ligne->>'quantite_vendue')::numeric, v_qte_base);

    -- Verrou : toute vente concurrente sur le même article attend ici.
    select p.id, p.nom, p.owner_id, p.quantite, p.prix_vente,
           p.unite_mesure, p.prix_achat,
           -- 💵 MODULE 29 — devise du prix de CET article.
           p.devise,
           -- ♾️ MODULE 31 — article vendu SANS suivi de stock.
           coalesce(p.stock_illimite, false) as stock_illimite
      into v_produit
      from public.produits p
     where p.id = v_produit_id
       for update;

    if not found then
      raise exception 'PRODUIT_INTROUVABLE|Article n° % introuvable : il a peut-être été supprimé.', v_produit_id;
    end if;

    if v_produit.owner_id is distinct from v_owner
       and not public.est_plateforme() then
      raise exception 'HORS_BOUTIQUE|L''article % n''appartient pas à votre boutique.', v_produit.nom;
    end if;

    -- ♾️ MODULE 31 — un article NON COMPTABLE (eau au robinet, service,
    --  fabrication à la demande) se vend toujours : aucun contrôle de stock.
    if not coalesce(v_produit.stock_illimite, false)
       and coalesce(v_produit.quantite, 0) < v_qte_base then
      raise exception 'STOCK_INSUFFISANT|Stock insuffisant pour % : % disponible(s), % demandé(s).',
        v_produit.nom, v_produit.quantite, v_qte_base;
    end if;

    -- Prix de référence : conditionnement (Module 5) ou unité de base.
    v_cond_id := nullif(v_ligne->>'conditionnement_id', '')::uuid;

    -- 💵 MODULE 29 — CONVERSION : le prix est saisi dans la devise de
    --  l'ARTICLE, la vente est tenue dans celle de l'ENTREPRISE. Sans cette
    --  conversion, un article à 2 $ était enregistré « 2 CDF » sur la
    --  facture, dans la caisse et dans les rapports.
    v_prix_unit := public.montant_en_devise_entreprise(
      coalesce(v_produit.prix_vente, 0), v_produit.devise, v_owner);
    v_cond_libelle := null;

    if v_cond_id is not null then
      select c.id, c.libelle, c.quantite_unites_base, c.prix_vente
        into v_cond
        from public.conditionnements c
       where c.id = v_cond_id
         and c.produit_id = v_produit_id;

      if not found then
        raise exception 'CONDITIONNEMENT_INVALIDE|Le conditionnement choisi pour % n''existe plus.', v_produit.nom;
      end if;

      v_cond_libelle := v_cond.libelle;
      -- L'emballage partage la devise de son article.
      v_prix_unit := public.montant_en_devise_entreprise(
        coalesce(v_cond.prix_vente, 0), v_produit.devise, v_owner);
    end if;

    v_prix_cat := round(v_prix_unit * v_qte_vendue, 2);

    -- 🔻 MODULE 25 — NÉGOCIATION DU PRIX DE LA LIGNE ---------------------
    --  Le prix catalogue reste intact : on n'écrit que le prix accepté.
    v_prix_nego := null;
    if v_ligne ? 'prix_negocie'
       and nullif(v_ligne->>'prix_negocie', '') is not null then
      v_prix_nego := (v_ligne->>'prix_negocie')::numeric;

      if v_prix_nego <= 0 then
        raise exception 'NEGOCIATION_HORS_LIMITE|Le prix négocié de % doit être supérieur à zéro.', v_produit.nom;
      end if;

      -- Prix identique au catalogue = pas une négociation (on ignore).
      -- 💵 Le client convertit avec le taux chargé sur SON appareil : on
      --  tolère un arrondi (1 franc, un demi-centime en dollars) pour ne pas
      --  créer une fausse négociation.
      if abs(v_prix_nego - v_prix_unit) <= v_tolerance then
        v_prix_nego := null;
      else
        -- Négociation vers le haut : jamais acceptée (c'est une erreur).
        if v_prix_nego > v_prix_unit then
          raise exception 'NEGOCIATION_HORS_LIMITE|Le prix négocié de % (%) dépasse le prix catalogue (%).',
            v_produit.nom, v_prix_nego, v_prix_unit;
        end if;

        -- 💡 Le PROPRIÉTAIRE n'a pas à s'autoriser lui-même : même sans
        --  réglage enregistré, il peut ajuster le prix qu'il a fixé. Les
        --  colaborateurs restent soumis au réglage et à la liste blanche.
        if not v_neg_activee and not v_est_patron then
          raise exception 'NEGOCIATION_INTERDITE|La négociation des prix est désactivée pour votre boutique.';
        end if;

        if not v_est_patron
           and jsonb_array_length(v_neg_collabs) > 0
           and not (v_neg_collabs ? (v_user::text)) then
          raise exception 'NEGOCIATION_INTERDITE|Votre compte n''est pas autorisé à négocier les prix.';
        end if;

        v_ecart := round(((v_prix_unit - v_prix_nego) / nullif(v_prix_unit, 0)) * 100, 2);
        if not v_est_patron
           and v_ecart > v_neg_max_pct + 0.001 then
          raise exception 'NEGOCIATION_HORS_LIMITE|Remise négociée de % %% sur % : la limite est de % %%.',
            v_ecart, v_produit.nom, coalesce(v_neg_max_pct, 0);
        end if;

        if v_neg_prix_min is not null
           and v_prix_nego < v_neg_prix_min - 0.001
           and not v_est_patron then
          raise exception 'NEGOCIATION_HORS_LIMITE|Prix minimum autorisé pour % : %.',
            v_produit.nom, v_neg_prix_min;
        end if;

        v_prix_ligne := round(v_prix_nego * v_qte_vendue, 2);
        v_negociation := v_negociation + (v_prix_cat - v_prix_ligne);
      end if;
    end if;

    if v_prix_nego is null then
      v_prix_ligne := v_prix_cat;
    end if;

    v_total := v_total + v_prix_ligne;
    v_total_cat := v_total_cat + v_prix_cat;

    -- Ligne insérée dans `ventes` : le trigger du stock retire `v_qte_base`.
    insert into public.ventes (
      produit_id, quantite, prix, mode_paiement, date,
      owner_id, seller_id, client_id, conditionnement_id,
      numero_vente, vente_uuid,
      prix_catalogue, prix_negocie, est_cadeau, reference_locale
    ) values (
      v_produit_id,
      v_qte_base,
      v_prix_ligne,
      v_mode,
      now(),
      v_owner,
      v_user,
      p_client_id,
      v_cond_id,
      null,          -- numéro attribué juste après (une seule fois)
      v_vente_uuid,
      v_prix_cat,
      v_prix_nego,
      false,
      v_reference
    );

    -- La clé d'idempotence n'est écrite qu'une fois, sur la première ligne.
    if v_reference is not null then
      v_reference := null;
    end if;

    v_lignes_retour := v_lignes_retour || jsonb_build_object(
      'produit_id',      v_produit_id,
      'nom',             v_produit.nom,
      'conditionnement', v_cond_libelle,
      'unite',           coalesce(v_cond_libelle, v_produit.unite_mesure),
      'quantite_vendue', v_qte_vendue,
      'quantite_base',   v_qte_base,
      'prix_unitaire',   coalesce(v_prix_nego, v_prix_unit),
      'prix_catalogue',  v_prix_cat,
      'prix_negocie',    v_prix_nego,
      'total',           v_prix_ligne
    );
  end loop;

  -- 🎁 MODULE 25 — CADEAUX COMMERCIAUX ------------------------------------
  --  Un cadeau est une ligne de vente à 0 : le stock sort réellement, la
  --  caisse n'encaisse rien et le chiffre d'affaires ne bouge pas.

  --  BONUS AUTOMATIQUES : le propriétaire peut attacher un cadeau à un seuil
  --  d'achat. Chaque règle ne s'applique qu'UNE fois par vente — un client ne
  --  peut donc pas recevoir deux fois le même bonus.
  if v_cad_actifs and jsonb_typeof(v_bonus_auto) = 'array' then
    for v_regle in select * from jsonb_array_elements(v_bonus_auto)
    loop
      if coalesce((v_regle->>'actif')::boolean, true)
         and coalesce((v_regle->>'produit_id')::bigint, 0) > 0
         and v_total >= coalesce((v_regle->>'seuil_montant')::numeric, 0) then
        v_auto := v_auto || jsonb_build_object(
          'produit_id', coalesce((v_regle->>'produit_id')::bigint, 0),
          'quantite', greatest(coalesce((v_regle->>'quantite')::numeric, 1), 1),
          'source', 'auto',
          'regle_seuil', coalesce((v_regle->>'seuil_montant')::numeric, 0)
        );
      end if;
    end loop;

    if jsonb_array_length(v_auto) > 0 then
      v_cadeaux_in := coalesce(v_cadeaux_in, '[]'::jsonb) || v_auto;
    end if;
  end if;

  if jsonb_typeof(v_cadeaux_in) = 'array'
     and jsonb_array_length(v_cadeaux_in) > 0 then

    -- Les contrôles d'autorisation ne concernent que les cadeaux CHOISIS par
    -- le vendeur : un bonus automatique est décidé par le propriétaire, il
    -- s'applique donc sans liste blanche.
    if jsonb_typeof(coalesce(p_cadeaux, '[]'::jsonb)) = 'array'
       and jsonb_array_length(coalesce(p_cadeaux, '[]'::jsonb)) > 0 then

      -- 💡 Le propriétaire peut toujours offrir un produit de sa boutique.
      if not v_cad_actifs and not v_est_patron then
        raise exception 'CADEAU_INTERDIT|Les cadeaux commerciaux sont désactivés pour votre boutique.';
      end if;

      if not v_est_patron
         and jsonb_array_length(v_cad_collabs) > 0
         and not (v_cad_collabs ? (v_user::text)) then
        raise exception 'CADEAU_INTERDIT|Votre compte n''est pas autorisé à offrir un produit.';
      end if;
    end if;

    for v_cadeau in select * from jsonb_array_elements(v_cadeaux_in)
    loop
      v_produit_id := nullif(v_cadeau->>'produit_id', '')::bigint;
      v_cadeau_qte := coalesce((v_cadeau->>'quantite')::numeric, 1);
      if v_produit_id is null or v_cadeau_qte <= 0 then
        raise exception 'LIGNE_INVALIDE|Un cadeau a une quantité invalide.';
      end if;

      select p.id, p.nom, p.owner_id, p.quantite, p.prix_vente,
             p.unite_mesure, p.prix_achat, p.devise
        into v_produit
        from public.produits p
       where p.id = v_produit_id
         for update;

      if not found then
        raise exception 'PRODUIT_INTROUVABLE|Article offert n° % introuvable.', v_produit_id;
      end if;

      if v_produit.owner_id is distinct from v_owner and not public.est_plateforme() then
        raise exception 'HORS_BOUTIQUE|L''article offert % n''appartient pas à votre boutique.', v_produit.nom;
      end if;

      v_cond_id := nullif(v_cadeau->>'conditionnement_id', '')::uuid;
      v_cadeau_base := v_cadeau_qte;
      v_cadeau_prix := public.montant_en_devise_entreprise(
        coalesce(v_produit.prix_vente, 0), v_produit.devise, v_owner);
      v_cond_libelle := null;

      if v_cond_id is not null then
        select c.id, c.libelle, c.quantite_unites_base, c.prix_vente
          into v_cond
          from public.conditionnements c
         where c.id = v_cond_id and c.produit_id = v_produit_id;
        if not found then
          raise exception 'CONDITIONNEMENT_INVALIDE|Le conditionnement offert pour % n''existe plus.', v_produit.nom;
        end if;
        v_cond_libelle := v_cond.libelle;
        v_cadeau_base := v_cadeau_qte * coalesce(v_cond.quantite_unites_base, 1);
        v_cadeau_prix := case when v_cond.prix_vente is not null
          then public.montant_en_devise_entreprise(
                 v_cond.prix_vente, v_produit.devise, v_owner)
          else v_cadeau_prix end;
      else
        v_cadeau_base := coalesce((v_cadeau->>'quantite_base')::numeric, v_cadeau_qte);
      end if;

      if coalesce(v_produit.quantite, 0) < v_cadeau_base then
        raise exception 'CADEAU_STOCK|Impossible d''offrir % : % en stock, % demandé(s).',
          v_produit.nom, v_produit.quantite, v_cadeau_base;
      end if;

      -- Valeur au prix catalogue (ce que le cadeau aurait coûté au client).
      v_cadeau_val := v_cadeau_val + round(v_cadeau_prix * v_cadeau_qte, 2);
      -- Coût réel, seulement s'il est connu : sinon on ne l'invente pas.
      v_cadeau_cout_ligne := null;
      if coalesce(v_produit.prix_achat, 0) > 0 then
        v_cadeau_cout_ligne := round(public.montant_en_devise_entreprise(
          coalesce(v_produit.prix_achat, 0), v_produit.devise, v_owner)
          * v_cadeau_base, 2);
        v_cadeau_cout := coalesce(v_cadeau_cout, 0) + v_cadeau_cout_ligne;
      else
        -- Un seul cadeau sans prix d'achat suffit à rendre le coût inconnu.
        v_cout_cadeaux_complet := false;
      end if;

      insert into public.ventes (
        produit_id, quantite, prix, mode_paiement, date,
        owner_id, seller_id, client_id, conditionnement_id,
        numero_vente, vente_uuid,
        prix_catalogue, prix_negocie, est_cadeau, reference_locale
      ) values (
        v_produit_id,
        v_cadeau_base,
        0,
        v_mode,
        now(),
        v_owner,
        v_user,
        p_client_id,
        v_cond_id,
        null,
        v_vente_uuid,
        round(v_cadeau_prix * v_cadeau_qte, 2),
        null,
        true,
        null
      );

      v_cadeaux_retour := v_cadeaux_retour || jsonb_build_object(
        'produit_id',     v_produit_id,
        'nom',            v_produit.nom,
        'conditionnement', v_cond_libelle,
        'quantite',       v_cadeau_qte,
        'quantite_base',  v_cadeau_base,
        'valeur',         round(v_cadeau_prix * v_cadeau_qte, 2),
        'cout',           v_cadeau_cout_ligne,
        'source',         coalesce(v_cadeau->>'source', 'manuel')
      );
    end loop;
  end if;

  -- 🔻 MODULE 25 — RÉDUCTION SUR LE TOTAL DU PANIER -----------------------
  v_remise_type := lower(btrim(coalesce(p_remise_type, 'montant')));
  if v_remise_type not in ('montant', 'pourcentage') then
    raise exception 'VALEUR_INVALIDE|Type de réduction inconnu : utilisez « montant » ou « pourcentage ».';
  end if;

  if coalesce(p_remise, 0) < 0 then
    raise exception 'REMISE_HORS_LIMITE|Une réduction ne peut pas être négative.';
  end if;

  if coalesce(p_remise, 0) > 0 then
    -- 💡 Le propriétaire peut toujours retenir le montant discuté avec le
    --  client : une réduction accordée par le patron ne se refuse pas.
    if not v_red_activee and not v_est_patron then
      raise exception 'REMISE_INTERDITE|Les réductions sont désactivées pour votre boutique.';
    end if;

    if not v_est_patron
       and jsonb_array_length(v_red_collabs) > 0
       and not (v_red_collabs ? (v_user::text)) then
      raise exception 'REMISE_INTERDITE|Votre compte n''est pas autorisé à accorder une réduction.';
    end if;

    if v_remise_type = 'pourcentage' then
      if p_remise > 100 then
        raise exception 'REMISE_HORS_LIMITE|Une réduction en pourcentage ne peut pas dépasser 100 %%.';
      end if;
      if not v_est_patron
         and p_remise > v_red_max_pct + 0.001 then
        raise exception 'REMISE_HORS_LIMITE|Réduction de % %% : la limite est de % %%.',
          p_remise, coalesce(v_red_max_pct, 0);
      end if;
      v_remise_taux := p_remise;
      v_remise := round(v_total * p_remise / 100, 2);
    else
      v_remise := round(p_remise, 2);
      v_remise_taux := case when v_total > 0
                            then round(v_remise / v_total * 100, 2)
                            else 0 end;
      if not v_est_patron
         and v_remise_taux > v_red_max_pct + 0.001 then
        raise exception 'REMISE_HORS_LIMITE|Réduction de % %% : la limite est de % %%.',
          v_remise_taux, coalesce(v_red_max_pct, 0);
      end if;
    end if;

    if v_red_max_montant is not null
       and not v_est_patron
       and v_remise > v_red_max_montant + 0.001 then
      raise exception 'REMISE_HORS_LIMITE|Réduction de % : le plafond est de %.',
        v_remise, v_red_max_montant;
    end if;

    if v_remise > v_total + 0.001 then
      raise exception 'REMISE_HORS_LIMITE|La réduction (%) dépasse le total du panier (%).',
        v_remise, v_total;
    end if;
  end if;

  -- Seuil de validation du responsable : au-delà, le collaborateur ne peut
  -- pas conclure seul la vente.
  if v_valid_seuil is not null
     and v_valid_seuil > 0
     and (v_remise + v_negociation) > v_valid_seuil + 0.001 then
    v_validation := true;
    if not v_est_patron then
      raise exception 'VALIDATION_REQUISE|Remise totale de % (négociation + réduction) : au-delà de % le responsable doit valider.',
        round(v_remise + v_negociation, 2), v_valid_seuil;
    end if;
  end if;

  v_total := greatest(round(v_total - v_remise, 2), 0);

  -- 4. Numéro de vente unique (compteur journalier par boutique) ---------
  v_numero := public.prochain_numero_vente(v_owner);

  -- Le numéro n'est écrit qu'une fois toutes les lignes validées.
  update public.ventes
     set numero_vente = v_numero
   where vente_uuid = v_vente_uuid
     and numero_vente is null;

  -- 4.b Contrôle du montant reçu (espèces) AVANT l'encaissement.
  if v_mode = 'especes'
     and p_montant_recu is not null
     and p_montant_recu < v_total then
    raise exception 'MONTANT_INSUFFISANT|Montant reçu insuffisant : % attendu, % reçu.',
      v_total, p_montant_recu;
  end if;

  -- 5. Encaissement (caisse) ---------------------------------------------
  insert into public.caisse (
    vente_uuid, numero_vente, owner_id, seller_id, client_id,
    montant_total, mode_paiement, montant_recu, rendu, numero_transaction,
    montant_initial, remise_montant, remise_type, remise_taux
  ) values (
    v_vente_uuid,
    v_numero,
    v_owner,
    v_user,
    p_client_id,
    v_total,
    v_mode,
    p_montant_recu,
    case
      when p_montant_recu is null then null
      else greatest(round(p_montant_recu - v_total, 2), 0)
    end,
    p_numero_transaction,
    v_total_cat,
    v_remise,
    case when v_remise > 0 then v_remise_type else null end,
    case when v_remise > 0 then v_remise_taux else null end
  );

  -- 5.b Trace de la flexibilité commerciale ------------------------------
  if v_negociation > 0 or v_remise > 0
     or jsonb_array_length(v_cadeaux_retour) > 0 then
    insert into public.ventes_flexibilite (
      vente_uuid, owner_id, seller_id, numero_vente,
      total_initial, montant_negociation, remise_montant, remise_type,
      remise_taux, valeur_cadeaux, cout_cadeaux, cout_complet, cadeaux,
      total_final, validation_requise, date
    ) values (
      v_vente_uuid, v_owner, v_user, v_numero,
      v_total_cat, round(v_negociation, 2), v_remise,
      case when v_remise > 0 then v_remise_type else null end,
      case when v_remise > 0 then v_remise_taux else null end,
      round(v_cadeau_val, 2), v_cadeau_cout, v_cout_cadeaux_complet,
      v_cadeaux_retour,
      v_total, v_validation, now()
    )
    on conflict (vente_uuid) do nothing;
  end if;

  -- 6. Journal d'audit -----------------------------------------------------
  insert into public.journal_audit (
    id, entreprise_id, action, utilisateur_id, details, created_at
  ) values (
    gen_random_uuid(),
    null,
    'VENTE',
    v_user,
    jsonb_build_object(
      'numero_vente',  v_numero,
      'vente_uuid',    v_vente_uuid,
      'boutique',      v_owner,
      'total',         v_total,
      'total_catalogue', v_total_cat,
      'negociation',   round(v_negociation, 2),
      'remise',        v_remise,
      'cadeaux',       jsonb_array_length(v_cadeaux_retour),
      'mode_paiement', v_mode,
      'nb_lignes',     jsonb_array_length(p_lignes)
    ),
    now()
  );

  -- 7. Récapitulatif renvoyé à l'application -------------------------------
  return jsonb_build_object(
    'numero_vente',  v_numero,
    'vente_uuid',    v_vente_uuid,
    'total',         v_total,
    'total_initial', v_total_cat,
    'negociation',   round(v_negociation, 2),
    'remise',        v_remise,
    'remise_type',   case when v_remise > 0 then v_remise_type else null end,
    'valeur_cadeaux', round(v_cadeau_val, 2),
    'cadeaux',       v_cadeaux_retour,
    'mode_paiement', v_mode,
    'montant_recu',  p_montant_recu,
    'rendu', case
      when p_montant_recu is null then null
      else greatest(round(p_montant_recu - v_total, 2), 0)
    end,
    'date',   now(),
    'lignes', v_lignes_retour
  );
end;
$$;



-- ============================================================================
--  rpc_commande_ligne_ajouter — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.rpc_commande_ligne_ajouter(
  p_commande_id uuid,
  p_produit_id  bigint,
  p_quantite    numeric default 1
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user    uuid := auth.uid();
  v_owner   uuid;
  v_commande public.commandes%rowtype;
  v_produit public.produits%rowtype;
  v_quantite numeric := coalesce(p_quantite, 0);
  v_total_ligne real;
  v_ligne   public.lignes_commande%rowtype;
  v_total   real := 0;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour prendre une commande.';
  end if;

  if not public.peut('commandes', 'creer') then
    raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de modifier une commande.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  if p_produit_id is null then
    raise exception 'PRODUIT_OBLIGATOIRE|Choisissez un article.';
  end if;

  if v_quantite <= 0 then
    raise exception 'QUANTITE_INVALIDE|La quantité doit être supérieure à zéro.';
  end if;

  select * into v_commande
    from public.commandes c
   where c.id = p_commande_id
     for update;

  if not found then
    raise exception 'COMMANDE_INTROUVABLE|Commande introuvable.';
  end if;

  if v_commande.owner_id is distinct from v_owner and not public.est_plateforme() then
    raise exception 'HORS_BOUTIQUE|Cette commande n''appartient pas à votre boutique.';
  end if;

  if v_commande.statut in ('encaissee', 'annulee') then
    raise exception 'STATUT_INVALIDE|Cette commande est close : impossible d''y ajouter un article.';
  end if;

  select * into v_produit
    from public.produits p
   where p.id = p_produit_id;

  if not found then
    raise exception 'PRODUIT_INTROUVABLE|Article n° % introuvable.', p_produit_id;
  end if;

  if v_produit.owner_id is distinct from v_owner and not public.est_plateforme() then
    raise exception 'HORS_BOUTIQUE|L''article % n''appartient pas à votre boutique.',
      v_produit.nom;
  end if;

  -- 💵 La commande est tenue dans la devise de l'entreprise : un article
  --  prixé en dollars est converti au taux du jour (le catalogue reste intact).
  v_total_ligne := round((v_quantite * public.montant_en_devise_entreprise(
    coalesce(v_produit.prix_vente, 0), v_produit.devise, v_owner))::numeric, 2);

  insert into public.lignes_commande (
    commande_id, produit_id, libelle, quantite, quantite_vendue,
    prix_unitaire, total
  ) values (
    p_commande_id, p_produit_id, v_produit.nom, v_quantite, v_quantite,
    public.montant_en_devise_entreprise(
      coalesce(v_produit.prix_vente, 0), v_produit.devise, v_owner),
    v_total_ligne
  )
  returning * into v_ligne;

  select coalesce(sum(l.total), 0)
    into v_total
    from public.lignes_commande l
   where l.commande_id = p_commande_id;

  -- Un nouvel article doit repartir en cuisine.
  update public.commandes
     set montant_total = v_total,
         statut = case when statut = 'ouverte' then statut else 'ouverte' end,
         updated_at = now()
   where id = p_commande_id
   returning * into v_commande;

  return jsonb_build_object(
    'ok', true,
    'ligne', to_jsonb(v_ligne),
    'commande', to_jsonb(v_commande)
  );
end;
$$;



-- ============================================================================
--  finance_stats_periode — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.finance_stats_periode(
  p_owner uuid,
  p_debut date,
  p_fin   date
)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with perim as (
    select public.perimetre_entreprise(p_owner) as ids
  ),
  ventes_agg as (
    select coalesce(sum(coalesce(v.prix, 0)::numeric), 0) as ca,
           coalesce(sum(coalesce(v.quantite, 0)::numeric
                        * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v.owner_id)::numeric), 0) as cout,
           count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)) as nb_ventes
      from public.ventes v
      cross join perim
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id::text = any(perim.ids)
       -- ⚠️ Bornes en HEURE LOCALE (Lubumbashi) : la journée commence à
       -- minuit en boutique, pas à 02:00.
       and (v.date::timestamptz at time zone 'Africa/Lubumbashi') >= p_debut::timestamp
       and (v.date::timestamptz at time zone 'Africa/Lubumbashi') <  (p_fin + 1)::timestamp
  ),
  depenses_agg as (
    select coalesce(sum(coalesce(dp.montant, 0)::numeric), 0) as total,
           count(*) as nb
      from public.depenses dp
      cross join perim
     where dp.owner_id::text = any(perim.ids)
       and (dp.date::timestamptz at time zone 'Africa/Lubumbashi') >= p_debut::timestamp
       and (dp.date::timestamptz at time zone 'Africa/Lubumbashi') <  (p_fin + 1)::timestamp
  )
  select jsonb_build_object(
    'debut',            p_debut,
    'fin',              p_fin,
    'chiffre_affaires', va.ca,
    'cout_marchandises', va.cout,
    'marge_brute',      va.ca - va.cout,
    'depenses',         da.total,
    'benefice_net',     va.ca - va.cout - da.total,
    'nb_ventes',        va.nb_ventes,
    'nb_depenses',      da.nb
  )
  from ventes_agg va, depenses_agg da;
$$;



-- ============================================================================
--  rpc_finance_rapport — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.rpc_finance_rapport(
  p_groupe text,
  p_debut  date default null,
  p_fin    date default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user   uuid := auth.uid();
  v_owner  uuid;
  v_perim  text[];
  v_groupe text := lower(btrim(coalesce(p_groupe, '')));
  -- 📅 Période par défaut calée sur la date du SERVEUR (Lubumbashi).
  v_debut  date := coalesce(p_debut, public.jour_local() - 29);
  v_fin    date := coalesce(p_fin, public.jour_local());
  v_lignes jsonb := '[]'::jsonb;
  v_stats  jsonb;
  v_jour   date;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour consulter les rapports.';
  end if;

  if public.finance_role_plateforme_bloque() then
    raise exception 'ACCES_REFUSE|La finance d''une entreprise est privée : le personnel de la plateforme n''y a pas accès.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  if not public.acces_finance_entreprise(v_owner) then
    raise exception 'ACCES_REFUSE|Vous n''êtes pas membre de cette entreprise.';
  end if;

  if not (public.peut('rapports', 'voir') or public.peut('finance', 'voir')) then
    raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports financiers.';
  end if;

  if v_debut > v_fin then
    raise exception 'PERIODE_INVALIDE|La date de début doit précéder la date de fin.';
  end if;

  if (v_fin - v_debut) > 366 then
    raise exception 'PERIODE_INVALIDE|Période trop longue : 366 jours maximum.';
  end if;

  -- 🎯 Périmètre commun (espaces + utilisateurs + propriétaire).
  v_perim := public.perimetre_entreprise(v_owner);

  v_stats := public.finance_stats_periode(v_owner, v_debut, v_fin);

  case v_groupe
    -- ------------------------------------------------------------------ articles
    when 'article' then
      select coalesce(jsonb_agg(x), '[]'::jsonb)
        into v_lignes
        from (
          select jsonb_build_object(
                   'produit_id', v.produit_id,
                   'nom',        coalesce(pr.nom, 'Article supprimé'),
                   'quantite',   sum(coalesce(v.quantite, 0)::numeric),
                   'ca',         sum(coalesce(v.prix, 0)::numeric),
                   'cout',       sum(coalesce(v.quantite, 0)::numeric
                                     * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v.owner_id)::numeric),
                   'marge',      sum(coalesce(v.prix, 0)::numeric)
                                 - sum(coalesce(v.quantite, 0)::numeric
                                       * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v.owner_id)::numeric)
                 ) as x
            from public.ventes v
            left join public.produits pr on pr.id = v.produit_id
           where v.owner_id::text = any(v_perim)
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') >= v_debut::timestamp
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') <  (v_fin + 1)::timestamp
           group by v.produit_id, pr.nom
           order by sum(coalesce(v.prix, 0)::numeric) desc
        ) s;

    -- ------------------------------------------------------------------ vendeurs
    when 'vendeur' then
      select coalesce(jsonb_agg(x), '[]'::jsonb)
        into v_lignes
        from (
          select jsonb_build_object(
                   'seller_id', v.seller_id,
                   'nom',       coalesce(nullif(btrim(u.nom), ''), u.email, 'Vendeur non attribué'),
                   'nb_ventes', count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)),
                   'ca',        sum(coalesce(v.prix, 0)::numeric)
                 ) as x
            from public.ventes v
            left join public.utilisateurs u on u.id::text = v.seller_id::text
           where v.owner_id::text = any(v_perim)
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') >= v_debut::timestamp
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') <  (v_fin + 1)::timestamp
           group by v.seller_id, u.nom, u.email
           order by sum(coalesce(v.prix, 0)::numeric) desc
        ) s;

    -- -------------------------------------------------------------------- modes
    when 'mode' then
      select coalesce(jsonb_agg(x), '[]'::jsonb)
        into v_lignes
        from (
          select jsonb_build_object(
                   'mode',      lower(btrim(coalesce(v.mode_paiement, 'especes'))),
                   'nb_ventes', count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)),
                   'ca',        sum(coalesce(v.prix, 0)::numeric)
                 ) as x
            from public.ventes v
           where v.owner_id::text = any(v_perim)
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') >= v_debut::timestamp
             and (v.date::timestamptz at time zone 'Africa/Lubumbashi') <  (v_fin + 1)::timestamp
           group by 1
           order by sum(coalesce(v.prix, 0)::numeric) desc
        ) s;

    -- ----------------------------------------------------- dépenses par catégorie
    when 'categorie_depense' then
      select coalesce(jsonb_agg(x), '[]'::jsonb)
        into v_lignes
        from (
          select jsonb_build_object(
                   'categorie', lower(coalesce(dp.categorie, 'autre')),
                   'nb',        count(*),
                   'montant',   sum(coalesce(dp.montant, 0)::numeric)
                 ) as x
            from public.depenses dp
           where dp.owner_id::text = any(v_perim)
             and (dp.date::timestamptz at time zone 'Africa/Lubumbashi') >= v_debut::timestamp
             and (dp.date::timestamptz at time zone 'Africa/Lubumbashi') <  (v_fin + 1)::timestamp
           group by 1
           order by sum(coalesce(dp.montant, 0)::numeric) desc
        ) s;

    -- --------------------------------------------------------------- par jour
    when 'jour' then
      v_jour := v_debut;
      while v_jour <= v_fin loop
        v_lignes := v_lignes || (
          (select public.finance_stats_periode(v_owner, v_jour, v_jour)
                  - 'debut' - 'fin')
          || jsonb_build_object('jour', v_jour)
        );
        v_jour := v_jour + 1;
      end loop;

    else
      raise exception 'GROUPE_INVALIDE|Groupe inconnu : « article », « vendeur », « mode », « categorie_depense » ou « jour ».';
  end case;

  return jsonb_build_object(
    'groupe', v_groupe,
    'debut',  v_debut,
    'fin',    v_fin,
    'lignes', v_lignes,
    'totaux', v_stats
  );
end;
$$;



-- ============================================================================
--  rpc_finance_tableau_bord — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.rpc_finance_tableau_bord(p_ref date default current_date)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user    uuid := auth.uid();
  v_owner   uuid;
  v_ref     date := coalesce(p_ref, current_date);
  v_serie7  jsonb := '[]'::jsonb;
  v_serie30 jsonb := '[]'::jsonb;
  v_stats   jsonb;
  v_top     jsonb := '[]'::jsonb;
  i         integer;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour consulter la finance.';
  end if;

  if public.finance_role_plateforme_bloque() then
    raise exception 'ACCES_REFUSE|La finance d''une entreprise est privée : le personnel de la plateforme n''y a pas accès.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  if not public.acces_finance_entreprise(v_owner) then
    raise exception 'ACCES_REFUSE|Vous n''êtes pas membre de cette entreprise.';
  end if;

  if not public.peut('finance', 'voir') then
    raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter la finance.';
  end if;

  if v_ref > current_date then
    raise exception 'DATE_INVALIDE|La date de référence ne peut pas être dans le futur.';
  end if;

  -- Séries pour graphiques ------------------------------------------------------
  for i in reverse 6..0 loop
    v_stats := public.finance_stats_periode(v_owner, v_ref - i, v_ref - i);
    v_serie7 := v_serie7 || jsonb_build_object(
      'jour',              v_ref - i,
      'chiffre_affaires',  (v_stats->>'chiffre_affaires')::numeric,
      'cout_marchandises', (v_stats->>'cout_marchandises')::numeric,
      'depenses',          (v_stats->>'depenses')::numeric,
      'benefice_net',      (v_stats->>'benefice_net')::numeric,
      'nb_ventes',         (v_stats->>'nb_ventes')::numeric
    );
  end loop;

  for i in reverse 29..0 loop
    v_stats := public.finance_stats_periode(v_owner, v_ref - i, v_ref - i);
    v_serie30 := v_serie30 || jsonb_build_object(
      'jour',              v_ref - i,
      'chiffre_affaires',  (v_stats->>'chiffre_affaires')::numeric,
      'cout_marchandises', (v_stats->>'cout_marchandises')::numeric,
      'depenses',          (v_stats->>'depenses')::numeric,
      'benefice_net',      (v_stats->>'benefice_net')::numeric,
      'nb_ventes',         (v_stats->>'nb_ventes')::numeric
    );
  end loop;

  -- Top 5 articles (30 jours) ----------------------------------------------------
  select coalesce(jsonb_agg(x), '[]'::jsonb)
    into v_top
    from (
      select jsonb_build_object(
               'produit_id', v.produit_id,
               'nom',        coalesce(pr.nom, 'Article supprimé'),
               'quantite',   sum(v.quantite),
               'ca',         sum(v.prix),
               'marge',      sum(v.prix) - sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v.owner_id))
             ) as x
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner
         and v.date >= (v_ref - 29)::timestamptz
         and v.date <  (v_ref + 1)::timestamptz
       group by v.produit_id, pr.nom
       order by sum(v.prix) desc
       limit 5
    ) s;

  return jsonb_build_object(
    'ref',          v_ref,
    'jour',         public.finance_stats_periode(v_owner, v_ref, v_ref),
    'semaine',      public.finance_stats_periode(v_owner, date_trunc('week', v_ref)::date, v_ref),
    'mois',         public.finance_stats_periode(v_owner, date_trunc('month', v_ref)::date, v_ref),
    'series_7',     v_serie7,
    'series_30',    v_serie30,
    'top_articles', v_top
  );
end;
$$;



-- ============================================================================
--  rpc_rapport_entreprise — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.rpc_rapport_entreprise(
  p_type    text,
  p_debut   date default null,
  p_fin     date default null,
  p_filtres jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user         uuid := auth.uid();
  v_owner        uuid;
  v_type         text := lower(btrim(coalesce(p_type, '')));
  v_filtres      jsonb := coalesce(p_filtres, '{}'::jsonb);
  v_debut        date;
  v_fin          date;
  v_d0           timestamptz;
  v_d1           timestamptz;
  v_groupe       text;
  v_unite        text;
  v_limite       integer;
  v_categorie    text;
  v_statut       text;
  v_detail       boolean;
  v_alerte       boolean;
  v_finance      boolean;
  v_depenses_ok  boolean;
  v_titre        text := 'Rapport';
  v_colonnes     jsonb := '[]'::jsonb;
  v_lignes       jsonb := '[]'::jsonb;
  v_totaux       jsonb := '{}'::jsonb;
  v_resume       jsonb := '[]'::jsonb;
  v_parametres   jsonb := '{}'::jsonb;
  v_ca           numeric := 0;
  v_cout         numeric := 0;
  v_nb           integer := 0;
  v_total        numeric := 0;
  v_reste        numeric := 0;
  v_solde        numeric := 0;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour générer un rapport.';
  end if;

  if public.finance_role_plateforme_bloque() then
    raise exception 'ACCES_REFUSE|La finance d''une entreprise est privée : le personnel de la plateforme n''y a pas accès.';
  end if;

  v_owner := public.mon_proprietaire();
  if v_owner is null then
    v_owner := v_user;
  end if;

  if not public.acces_finance_entreprise(v_owner) then
    raise exception 'ACCES_REFUSE|Vous n''êtes pas membre de cette entreprise.';
  end if;

  -- Période (30 derniers jours par défaut, bornes incluses, UTC).
  v_debut := coalesce(p_debut, current_date - 29);
  v_fin   := coalesce(p_fin, current_date);

  if v_debut > v_fin then
    raise exception 'PERIODE_INVALIDE|La date de début doit précéder la date de fin.';
  end if;
  if (v_fin - v_debut) > 366 then
    raise exception 'PERIODE_INVALIDE|Période trop longue : 366 jours maximum.';
  end if;

  v_d0 := v_debut::timestamptz;
  v_d1 := (v_fin + 1)::timestamptz;

  v_finance     := public.peut('finance', 'voir') or public.peut('depenses', 'voir');
  v_depenses_ok := public.peut('depenses', 'voir');

  case v_type

  -- ===================================================================== ventes
  when 'ventes' then
    if not public.peut('rapports', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports.';
    end if;

    v_groupe := coalesce(nullif(lower(btrim(coalesce(v_filtres->>'groupe', ''))), ''), 'jour');
    if v_groupe not in ('jour', 'semaine', 'mois') then
      raise exception 'GROUPE_INVALIDE|Regroupement inconnu : « jour », « semaine » ou « mois ».';
    end if;

    -- Correctif 26 — `date_trunc` n'accepte QUE les unités anglaises
    -- ('day', 'week', 'month') : l'unité française faisait échouer le
    -- rapport dès qu'il contenait AU MOINS UNE ligne de données
    -- (« unit "jour" not recognized »), alors qu'un rapport vide passait.
    v_unite := case v_groupe
                 when 'jour'    then 'day'
                 when 'semaine' then 'week'
                 else 'month'
               end;

    v_titre := case v_groupe
                 when 'jour'    then 'Ventes par jour'
                 when 'semaine' then 'Ventes par semaine'
                 else 'Ventes par mois'
               end;
    v_parametres := jsonb_build_object('groupe', v_groupe);

    with agg as (
      select date_trunc(v_unite, v.date)::date as periode,
             count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)) as nb_ventes,
             coalesce(sum(v.quantite), 0) as quantite,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner
         and v.date >= v_d0 and v.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'periode',    case when v_groupe = 'mois'
                                then to_char(a.periode, 'MM/YYYY')
                                else to_char(a.periode, 'DD/MM/YYYY') end,
             'nb_ventes',  a.nb_ventes,
             'quantite',   a.quantite,
             'ca',         a.ca,
             'cout',       a.cout,
             'marge',      a.ca - a.cout
           ) order by a.periode), '[]'::jsonb)
      into v_lignes
      from agg a;

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0),
           count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)),
           coalesce(sum(v.quantite), 0)
      into v_ca, v_cout, v_nb, v_total
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner
       and v.date >= v_d0 and v.date < v_d1;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'periode',   'libelle', case when v_groupe = 'mois' then 'Mois' when v_groupe = 'semaine' then 'Semaine (début)' else 'Jour' end, 'type', 'texte'),
      jsonb_build_object('cle', 'nb_ventes', 'libelle', 'Ventes',            'type', 'nombre'),
      jsonb_build_object('cle', 'quantite',  'libelle', 'Quantité',          'type', 'nombre'),
      jsonb_build_object('cle', 'ca',        'libelle', 'Chiffre d''affaires', 'type', 'montant')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'cout',  'libelle', 'Coût',  'type', 'montant'),
        jsonb_build_object('cle', 'marge', 'libelle', 'Marge', 'type', 'montant')
      );
    end if;

    v_totaux := jsonb_build_object(
      'nb_ventes', v_nb,
      'quantite',  v_total,
      'ca',        v_ca
    );
    if v_finance then
      v_totaux := v_totaux
        || jsonb_build_object('cout', v_cout, 'marge', v_ca - v_cout);
    end if;

    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca, 'type', 'montant'),
      jsonb_build_object('libelle', 'Ventes', 'valeur', v_nb, 'type', 'nombre'),
      jsonb_build_object('libelle', 'Panier moyen',
                         'valeur', case when v_nb > 0 then round((v_ca / v_nb)::numeric, 0) else 0 end,
                         'type', 'montant')
    );
    if v_finance then
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Marge brute', 'valeur', v_ca - v_cout, 'type', 'montant')
      );
    end if;

  -- =========================================================== ventes_article
  when 'ventes_article' then
    if not public.peut('rapports', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports.';
    end if;

    v_titre := 'Ventes par article';

    with tot as (
      select coalesce(sum(v.prix), 0) as t
        from public.ventes v
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
    ),
    agg as (
      select coalesce(pr.nom, 'Article supprimé') as libelle,
             coalesce(sum(v.quantite), 0) as quantite,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'article',  a.libelle,
             'quantite', a.quantite,
             'ca',       a.ca,
             'part',     coalesce(round((100.0 * a.ca / nullif(t.t, 0))::numeric, 1), 0),
             'cout',     a.cout,
             'marge',    a.ca - a.cout
           ) order by a.ca desc, a.libelle), '[]'::jsonb)
      into v_lignes
      from agg a, tot t;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'article',  'libelle', 'Article',             'type', 'texte'),
      jsonb_build_object('cle', 'quantite', 'libelle', 'Quantité',            'type', 'nombre'),
      jsonb_build_object('cle', 'ca',       'libelle', 'Chiffre d''affaires', 'type', 'montant'),
      jsonb_build_object('cle', 'part',     'libelle', 'Part',                'type', 'pourcentage')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'cout',  'libelle', 'Coût',  'type', 'montant'),
        jsonb_build_object('cle', 'marge', 'libelle', 'Marge', 'type', 'montant')
      );
    end if;

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0),
           count(distinct v.produit_id),
           coalesce(sum(v.quantite), 0)
      into v_ca, v_cout, v_nb, v_total
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1;

    v_totaux := jsonb_build_object('ca', v_ca, 'quantite', v_total, 'nb_articles', v_nb);
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca,   'type', 'montant'),
      jsonb_build_object('libelle', 'Articles vendus',     'valeur', v_nb,   'type', 'nombre'),
      jsonb_build_object('libelle', 'Quantité totale',     'valeur', v_total, 'type', 'nombre')
    );
    if v_finance then
      v_totaux := v_totaux || jsonb_build_object('cout', v_cout, 'marge', v_ca - v_cout);
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Marge brute', 'valeur', v_ca - v_cout, 'type', 'montant')
      );
    end if;

  -- ========================================================= ventes_categorie
  when 'ventes_categorie' then
    if not public.peut('rapports', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports.';
    end if;

    v_titre := 'Ventes par catégorie';

    with tot as (
      select coalesce(sum(v.prix), 0) as t
        from public.ventes v
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
    ),
    agg as (
      select coalesce(nullif(btrim(pr.categorie), ''), 'Non classé') as libelle,
             coalesce(sum(v.quantite), 0) as quantite,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'categorie', a.libelle,
             'quantite',  a.quantite,
             'ca',        a.ca,
             'part',      coalesce(round((100.0 * a.ca / nullif(t.t, 0))::numeric, 1), 0),
             'cout',      a.cout,
             'marge',     a.ca - a.cout
           ) order by a.ca desc, a.libelle), '[]'::jsonb)
      into v_lignes
      from agg a, tot t;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'categorie', 'libelle', 'Catégorie',           'type', 'texte'),
      jsonb_build_object('cle', 'quantite',  'libelle', 'Quantité',            'type', 'nombre'),
      jsonb_build_object('cle', 'ca',        'libelle', 'Chiffre d''affaires', 'type', 'montant'),
      jsonb_build_object('cle', 'part',      'libelle', 'Part',                'type', 'pourcentage')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'cout',  'libelle', 'Coût',  'type', 'montant'),
        jsonb_build_object('cle', 'marge', 'libelle', 'Marge', 'type', 'montant')
      );
    end if;

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0),
           count(distinct coalesce(nullif(btrim(pr.categorie), ''), 'Non classé')),
           coalesce(sum(v.quantite), 0)
      into v_ca, v_cout, v_nb, v_total
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1;

    v_totaux := jsonb_build_object('ca', v_ca, 'quantite', v_total, 'nb_categories', v_nb);
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca,    'type', 'montant'),
      jsonb_build_object('libelle', 'Catégories',          'valeur', v_nb,    'type', 'nombre'),
      jsonb_build_object('libelle', 'Quantité totale',     'valeur', v_total, 'type', 'nombre')
    );
    if v_finance then
      v_totaux := v_totaux || jsonb_build_object('cout', v_cout, 'marge', v_ca - v_cout);
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Marge brute', 'valeur', v_ca - v_cout, 'type', 'montant')
      );
    end if;

  -- =========================================================== ventes_vendeur
  when 'ventes_vendeur' then
    if not public.peut('rapports', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports.';
    end if;

    v_titre := 'Ventes par vendeur';

    with tot as (
      select coalesce(sum(v.prix), 0) as t
        from public.ventes v
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
    ),
    agg as (
      select coalesce(nullif(btrim(u.nom), ''), nullif(btrim(u.email), ''), 'Vendeur non attribué') as libelle,
             count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)) as nb_ventes,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.utilisateurs u on u.id = v.seller_id
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'vendeur',   a.libelle,
             'nb_ventes', a.nb_ventes,
             'ca',        a.ca,
             'part',      coalesce(round((100.0 * a.ca / nullif(t.t, 0))::numeric, 1), 0),
             'cout',      a.cout,
             'marge',     a.ca - a.cout
           ) order by a.ca desc, a.libelle), '[]'::jsonb)
      into v_lignes
      from agg a, tot t;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'vendeur',   'libelle', 'Vendeur',             'type', 'texte'),
      jsonb_build_object('cle', 'nb_ventes', 'libelle', 'Ventes',              'type', 'nombre'),
      jsonb_build_object('cle', 'ca',        'libelle', 'Chiffre d''affaires', 'type', 'montant'),
      jsonb_build_object('cle', 'part',      'libelle', 'Part',                'type', 'pourcentage')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'cout',  'libelle', 'Coût',  'type', 'montant'),
        jsonb_build_object('cle', 'marge', 'libelle', 'Marge', 'type', 'montant')
      );
    end if;

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0),
           count(distinct v.seller_id)
      into v_ca, v_cout, v_nb
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1;

    v_totaux := jsonb_build_object('ca', v_ca, 'nb_vendeurs', v_nb);
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca, 'type', 'montant'),
      jsonb_build_object('libelle', 'Vendeurs actifs',     'valeur', v_nb, 'type', 'nombre')
    );
    if v_finance then
      v_totaux := v_totaux || jsonb_build_object('cout', v_cout, 'marge', v_ca - v_cout);
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Marge brute', 'valeur', v_ca - v_cout, 'type', 'montant')
      );
    end if;

  -- ============================================================= top_produits
  when 'top_produits' then
    if not public.peut('rapports', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les rapports.';
    end if;

    v_limite := case when coalesce(v_filtres->>'limite', '') ~ '^[0-9]+$'
                     then (v_filtres->>'limite')::int else 10 end;
    v_limite := least(greatest(v_limite, 1), 50);

    v_titre := 'Articles les plus vendus';
    v_parametres := jsonb_build_object('limite', v_limite);

    with agg as (
      select coalesce(pr.nom, 'Article supprimé') as libelle,
             coalesce(sum(v.quantite), 0) as quantite,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
       group by 1
       order by quantite desc, ca desc
       limit v_limite
    ),
    classe as (
      -- Correctif 22 — le rang est calculé AVANT l'agrégation jsonb
      -- (corrige « aggregate function calls cannot contain window function calls »).
      select a.*,
             row_number() over (order by a.quantite desc, a.ca desc) as rang
        from agg a
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'rang',     c.rang,
             'article',  c.libelle,
             'quantite', c.quantite,
             'ca',       c.ca,
             'cout',     c.cout,
             'marge',    c.ca - c.cout
           ) order by c.rang), '[]'::jsonb)
      into v_lignes
      from classe c;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'rang',     'libelle', 'N°',                  'type', 'nombre'),
      jsonb_build_object('cle', 'article',  'libelle', 'Article',             'type', 'texte'),
      jsonb_build_object('cle', 'quantite', 'libelle', 'Quantité vendue',     'type', 'nombre'),
      jsonb_build_object('cle', 'ca',       'libelle', 'Chiffre d''affaires', 'type', 'montant')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'cout',  'libelle', 'Coût',  'type', 'montant'),
        jsonb_build_object('cle', 'marge', 'libelle', 'Marge', 'type', 'montant')
      );
    end if;

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0),
           count(distinct v.produit_id)
      into v_ca, v_cout, v_nb
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1;

    v_totaux := jsonb_build_object('ca', v_ca, 'nb_articles', v_nb);
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca, 'type', 'montant'),
      jsonb_build_object('libelle', 'Articles vendus',     'valeur', v_nb, 'type', 'nombre')
    );
    if v_finance then
      v_totaux := v_totaux || jsonb_build_object('cout', v_cout, 'marge', v_ca - v_cout);
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Marge brute', 'valeur', v_ca - v_cout, 'type', 'montant')
      );
    end if;

  -- ==================================================================== finance
  when 'finance' then
    if not public.peut('finance', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter la finance.';
    end if;

    v_titre := 'Chiffre d''affaires, dépenses et bénéfice';

    with jours as (
      select generate_series(v_debut, v_fin, interval '1 day')::date as jour
    ),
    v_agg as (
      select date(v.date) as jour,
             count(distinct coalesce(v.vente_uuid::text, 'L' || v.id)) as nb_ventes,
             coalesce(sum(v.prix), 0) as ca,
             coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0) as cout
        from public.ventes v
        left join public.produits pr on pr.id = v.produit_id
       where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1
       group by 1
    ),
    d_agg as (
      select date(dp.date) as jour,
             coalesce(sum(dp.montant), 0) as montant,
             count(*) as nb
        from public.depenses dp
       where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'periode',           to_char(j.jour, 'DD/MM/YYYY'),
             'chiffre_affaires',  coalesce(va.ca, 0),
             'cout_marchandises', coalesce(va.cout, 0),
             'marge_brute',       coalesce(va.ca, 0) - coalesce(va.cout, 0),
             'depenses',          coalesce(da.montant, 0),
             'benefice_net',      coalesce(va.ca, 0) - coalesce(va.cout, 0) - coalesce(da.montant, 0),
             'nb_ventes',         coalesce(va.nb_ventes, 0)
           ) order by j.jour), '[]'::jsonb)
      into v_lignes
      from jours j
      left join v_agg va on va.jour = j.jour
      left join d_agg da on da.jour = j.jour;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'periode',           'libelle', 'Jour',                'type', 'texte'),
      jsonb_build_object('cle', 'chiffre_affaires',  'libelle', 'Chiffre d''affaires', 'type', 'montant'),
      jsonb_build_object('cle', 'cout_marchandises', 'libelle', 'Coût marchandises',   'type', 'montant'),
      jsonb_build_object('cle', 'marge_brute',       'libelle', 'Marge brute',         'type', 'montant'),
      jsonb_build_object('cle', 'depenses',          'libelle', 'Dépenses',            'type', 'montant'),
      jsonb_build_object('cle', 'benefice_net',      'libelle', 'Bénéfice net',        'type', 'montant'),
      jsonb_build_object('cle', 'nb_ventes',         'libelle', 'Ventes',              'type', 'nombre')
    );

    select coalesce(sum(v.prix), 0),
           coalesce(sum(v.quantite * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner)), 0)
      into v_ca, v_cout
      from public.ventes v
      left join public.produits pr on pr.id = v.produit_id
     where v.owner_id = v_owner and v.date >= v_d0 and v.date < v_d1;

    select coalesce(sum(dp.montant), 0), count(*)
      into v_total, v_nb
      from public.depenses dp
     where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1;

    v_totaux := jsonb_build_object(
      'chiffre_affaires',  v_ca,
      'cout_marchandises', v_cout,
      'marge_brute',       v_ca - v_cout,
      'depenses',          v_total,
      'benefice_net',      v_ca - v_cout - v_total
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Chiffre d''affaires', 'valeur', v_ca,                 'type', 'montant'),
      jsonb_build_object('libelle', 'Marge brute',         'valeur', v_ca - v_cout,        'type', 'montant'),
      jsonb_build_object('libelle', 'Dépenses',            'valeur', v_total,              'type', 'montant'),
      jsonb_build_object('libelle', 'Bénéfice net',        'valeur', v_ca - v_cout - v_total, 'type', 'montant')
    );

  -- ====================================================================== stock
  when 'stock' then
    if not (public.peut('rapports', 'voir') or public.peut('stock', 'voir')) then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter le stock.';
    end if;

    v_categorie := nullif(btrim(coalesce(v_filtres->>'categorie', '')), '');
    v_alerte    := lower(coalesce(v_filtres->>'alerte_seulement', 'false')) in ('true', '1', 'oui', 'vrai');

    v_titre := 'État du stock';
    v_parametres := jsonb_build_object(
      'categorie', coalesce(v_categorie, ''),
      'alerte_seulement', v_alerte
    );

    with agg as (
      select pr.id,
             pr.nom as libelle,
             coalesce(nullif(btrim(pr.categorie), ''), 'Non classé') as categorie,
             coalesce(pr.quantite, 0) as quantite,
             coalesce(pr.seuil_alerte, 0) as seuil,
             case when coalesce(pr.quantite, 0) <= 0 then 'rupture'
                  when coalesce(pr.quantite, 0) <= coalesce(pr.seuil_alerte, 0) then 'faible'
                  else 'ok' end as statut,
             public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner) as prix_achat,
             public.montant_en_devise_entreprise(coalesce(pr.prix_vente, 0), pr.devise, v_owner) as prix_vente,
             coalesce(pr.quantite, 0) * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner) as valeur_achat,
             coalesce(pr.quantite, 0) * public.montant_en_devise_entreprise(coalesce(pr.prix_vente, 0), pr.devise, v_owner) as valeur_vente
        from public.produits pr
       where pr.owner_id = v_owner
         and (v_categorie is null or lower(coalesce(pr.categorie, '')) = lower(v_categorie))
         and (not v_alerte or coalesce(pr.quantite, 0) <= coalesce(pr.seuil_alerte, 0))
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'article',      a.libelle,
             'categorie',    a.categorie,
             'quantite',     a.quantite,
             'seuil',        a.seuil,
             'statut',       a.statut,
             'prix_achat',   a.prix_achat,
             'prix_vente',   a.prix_vente,
             'valeur_achat', a.valeur_achat,
             'valeur_vente', a.valeur_vente
           ) order by case a.statut when 'rupture' then 0 when 'faible' then 1 else 2 end,
                      a.libelle), '[]'::jsonb)
      into v_lignes
      from agg a;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'article',      'libelle', 'Article',         'type', 'texte'),
      jsonb_build_object('cle', 'categorie',    'libelle', 'Catégorie',       'type', 'texte'),
      jsonb_build_object('cle', 'quantite',     'libelle', 'Stock (base)',    'type', 'nombre'),
      jsonb_build_object('cle', 'seuil',        'libelle', 'Seuil alerte',    'type', 'nombre'),
      jsonb_build_object('cle', 'statut',       'libelle', 'Statut',          'type', 'texte'),
      jsonb_build_object('cle', 'valeur_achat', 'libelle', 'Valeur d''achat', 'type', 'montant')
    );
    if v_finance then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'prix_achat', 'libelle', 'Prix d''achat', 'type', 'montant'),
        jsonb_build_object('cle', 'prix_vente', 'libelle', 'Prix de vente', 'type', 'montant'),
        jsonb_build_object('cle', 'valeur_vente', 'libelle', 'Valeur de vente', 'type', 'montant')
      );
    end if;

    select count(*),
           count(*) filter (where a.statut <> 'ok'),
           count(*) filter (where a.statut = 'rupture'),
           coalesce(sum(a.valeur_achat), 0),
           coalesce(sum(a.valeur_vente), 0)
      into v_nb, v_total, v_ca, v_cout, v_reste
      from (
        select case when coalesce(pr.quantite, 0) <= 0 then 'rupture'
                    when coalesce(pr.quantite, 0) <= coalesce(pr.seuil_alerte, 0) then 'faible'
                    else 'ok' end as statut,
               coalesce(pr.quantite, 0) * public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner) as valeur_achat,
               coalesce(pr.quantite, 0) * public.montant_en_devise_entreprise(coalesce(pr.prix_vente, 0), pr.devise, v_owner) as valeur_vente
          from public.produits pr
         where pr.owner_id = v_owner
           and (v_categorie is null or lower(coalesce(pr.categorie, '')) = lower(v_categorie))
           and (not v_alerte or coalesce(pr.quantite, 0) <= coalesce(pr.seuil_alerte, 0))
      ) a;

    -- v_total = nb alertes, v_ca = nb ruptures, v_cout = valeur achat,
    -- v_reste = valeur vente (réutilisation volontaire des variables).
    v_totaux := jsonb_build_object(
      'nb_articles',  v_nb,
      'nb_alerte',    v_total,
      'nb_rupture',   v_ca,
      'valeur_achat', v_cout,
      'valeur_vente', v_reste
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Articles',        'valeur', v_nb,     'type', 'nombre'),
      jsonb_build_object('libelle', 'En alerte',       'valeur', v_total,  'type', 'nombre'),
      jsonb_build_object('libelle', 'En rupture',      'valeur', v_ca,     'type', 'nombre'),
      jsonb_build_object('libelle', 'Valeur du stock', 'valeur', v_cout,   'type', 'montant')
    );

  -- ===================================================================== caisse
  when 'caisse' then
    if not (public.peut('caisse', 'voir') or public.peut('finance', 'voir')) then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter la caisse.';
    end if;

    v_titre := 'Caisse — entrées et sorties';

    with jours as (
      select generate_series(v_debut, v_fin, interval '1 day')::date as jour
    ),
    ent as (
      select date(c.date) as jour, c.montant_total as montant
        from public.caisse c
       where c.owner_id = v_owner and c.date >= v_d0 and c.date < v_d1
      union all
      select date(v.date), v.prix
        from public.ventes v
       where v.owner_id = v_owner
         and v.numero_vente is null
         and lower(btrim(coalesce(v.mode_paiement, 'especes'))) <> 'dette'
         and v.date >= v_d0 and v.date < v_d1
      union all
      select date(p.date_paiement), p.montant
        from public.paiements_dette p
        join public.dettes d on d.id = p.dette_id
       where coalesce(p.owner_id, d.owner_id) = v_owner
         and p.date_paiement >= v_d0 and p.date_paiement < v_d1
    ),
    ent_agg as (
      select jour, coalesce(sum(montant), 0) as entrees, count(*) as nb
        from ent group by 1
    ),
    sor_agg as (
      select date(dp.date) as jour, coalesce(sum(dp.montant), 0) as sorties, count(*) as nb
        from public.depenses dp
       where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'periode',  to_char(j.jour, 'DD/MM/YYYY'),
             'entrees',  coalesce(e.entrees, 0),
             'sorties',  case when v_depenses_ok then coalesce(s.sorties, 0) else null end,
             'net',      coalesce(e.entrees, 0)
                         - case when v_depenses_ok then coalesce(s.sorties, 0) else 0 end,
             'nb_operations', coalesce(e.nb, 0)
                              + case when v_depenses_ok then coalesce(s.nb, 0) else 0 end
           ) order by j.jour), '[]'::jsonb)
      into v_lignes
      from jours j
      left join ent_agg e on e.jour = j.jour
      left join sor_agg s on s.jour = j.jour;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'periode',  'libelle', 'Jour',       'type', 'texte'),
      jsonb_build_object('cle', 'entrees',  'libelle', 'Entrées',    'type', 'montant')
    );
    if v_depenses_ok then
      v_colonnes := v_colonnes || jsonb_build_array(
        jsonb_build_object('cle', 'sorties', 'libelle', 'Sorties', 'type', 'montant')
      );
    end if;
    v_colonnes := v_colonnes || jsonb_build_array(
      jsonb_build_object('cle', 'net', 'libelle', 'Net', 'type', 'montant'),
      jsonb_build_object('cle', 'nb_operations', 'libelle', 'Opérations', 'type', 'nombre')
    );

    -- Totaux de la période.
    with ent as (
      select c.montant_total as montant
        from public.caisse c
       where c.owner_id = v_owner and c.date >= v_d0 and c.date < v_d1
      union all
      select v.prix
        from public.ventes v
       where v.owner_id = v_owner
         and v.numero_vente is null
         and lower(btrim(coalesce(v.mode_paiement, 'especes'))) <> 'dette'
         and v.date >= v_d0 and v.date < v_d1
      union all
      select p.montant
        from public.paiements_dette p
        join public.dettes d on d.id = p.dette_id
       where coalesce(p.owner_id, d.owner_id) = v_owner
         and p.date_paiement >= v_d0 and p.date_paiement < v_d1
    )
    select coalesce(sum(montant), 0), count(*) into v_ca, v_nb from ent;

    select coalesce(sum(dp.montant), 0) into v_total
      from public.depenses dp
     where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1;

    v_totaux := jsonb_build_object(
      'entrees', coalesce(v_ca, 0),
      'sorties', case when v_depenses_ok then coalesce(v_total, 0) else null end,
      'net',     coalesce(v_ca, 0) - case when v_depenses_ok then coalesce(v_total, 0) else 0 end,
      'nb_operations', coalesce(v_nb, 0)
    );

    -- Solde global (tout l'historique), comme le Module 10.
    select
      (select coalesce(sum(c.montant_total), 0)
         from public.caisse c where c.owner_id = v_owner)
      + (select coalesce(sum(v.prix), 0)
           from public.ventes v
          where v.owner_id = v_owner
            and v.numero_vente is null
            and lower(btrim(coalesce(v.mode_paiement, 'especes'))) <> 'dette')
      + (select coalesce(sum(p.montant), 0)
           from public.paiements_dette p
           join public.dettes d on d.id = p.dette_id
          where coalesce(p.owner_id, d.owner_id) = v_owner)
      - (select coalesce(sum(dp.montant), 0)
           from public.depenses dp where dp.owner_id = v_owner)
      into v_solde;

    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Entrées de la période', 'valeur', coalesce(v_ca, 0), 'type', 'montant'),
      jsonb_build_object('libelle', 'Net de la période',
                         'valeur', coalesce(v_ca, 0) - case when v_depenses_ok then coalesce(v_total, 0) else 0 end,
                         'type', 'montant'),
      jsonb_build_object('libelle', 'Solde global de caisse', 'valeur', coalesce(v_solde, 0), 'type', 'montant')
    );
    if v_depenses_ok then
      -- Correctif 22 — « jsonb subscript does not support slices » :
      -- reconstruction explicite (Entrées, Sorties, Net, Solde global).
      v_resume := jsonb_build_array(
        v_resume->0,
        jsonb_build_object('libelle', 'Sorties de la période', 'valeur', coalesce(v_total, 0), 'type', 'montant'),
        v_resume->1,
        v_resume->2
      );
    end if;

  -- =================================================================== depenses
  when 'depenses' then
    if not public.peut('depenses', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les dépenses.';
    end if;

    v_detail := lower(coalesce(v_filtres->>'detail', 'false')) in ('true', '1', 'oui', 'vrai');
    v_parametres := jsonb_build_object('detail', v_detail);

    if v_detail then
      v_titre := 'Détail des dépenses';

      with base as (
        select dp.date, dp.motif, lower(coalesce(dp.categorie, 'autre')) as categorie, dp.montant
          from public.depenses dp
         where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
         order by dp.date desc
         limit 500
      )
      select coalesce(jsonb_agg(jsonb_build_object(
               'date',      to_char(b.date, 'DD/MM/YYYY'),
               'motif',     b.motif,
               'categorie', b.categorie,
               'montant',   b.montant
             )), '[]'::jsonb)
        into v_lignes
        from base b;

      v_colonnes := jsonb_build_array(
        jsonb_build_object('cle', 'date',      'libelle', 'Date',      'type', 'texte'),
        jsonb_build_object('cle', 'motif',     'libelle', 'Motif',     'type', 'texte'),
        jsonb_build_object('cle', 'categorie', 'libelle', 'Catégorie', 'type', 'texte'),
        jsonb_build_object('cle', 'montant',   'libelle', 'Montant',   'type', 'montant')
      );
    else
      v_titre := 'Dépenses par catégorie';

      with tot as (
        select coalesce(sum(dp.montant), 0) as t
          from public.depenses dp
         where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
      ),
      agg as (
        select lower(coalesce(dp.categorie, 'autre')) as libelle,
               count(*) as nb,
               coalesce(sum(dp.montant), 0) as montant
          from public.depenses dp
         where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
         group by 1
      )
      select coalesce(jsonb_agg(jsonb_build_object(
               'categorie', a.libelle,
               'nb',        a.nb,
               'montant',   a.montant,
               'part',      coalesce(round((100.0 * a.montant / nullif(t.t, 0))::numeric, 1), 0)
             ) order by a.montant desc, a.libelle), '[]'::jsonb)
        into v_lignes
        from agg a, tot t;

      v_colonnes := jsonb_build_array(
        jsonb_build_object('cle', 'categorie', 'libelle', 'Catégorie', 'type', 'texte'),
        jsonb_build_object('cle', 'nb',        'libelle', 'Nombre',    'type', 'nombre'),
        jsonb_build_object('cle', 'montant',   'libelle', 'Montant',   'type', 'montant'),
        jsonb_build_object('cle', 'part',      'libelle', 'Part',      'type', 'pourcentage')
      );
    end if;

    select coalesce(sum(dp.montant), 0), count(*)
      into v_total, v_nb
      from public.depenses dp
     where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1;

    select lower(coalesce(dp.categorie, 'autre')), coalesce(sum(dp.montant), 0)
      into v_categorie, v_ca
      from public.depenses dp
     where dp.owner_id = v_owner and dp.date >= v_d0 and dp.date < v_d1
     group by 1
     order by 2 desc
     limit 1;

    v_totaux := jsonb_build_object('montant', coalesce(v_total, 0), 'nb', coalesce(v_nb, 0));
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Total des dépenses', 'valeur', coalesce(v_total, 0), 'type', 'montant'),
      jsonb_build_object('libelle', 'Nombre',             'valeur', coalesce(v_nb, 0),    'type', 'nombre')
    );
    if v_categorie is not null then
      v_resume := v_resume || jsonb_build_array(
        jsonb_build_object('libelle', 'Principale catégorie', 'valeur', v_categorie, 'type', 'texte'),
        jsonb_build_object('libelle', 'Montant catégorie',    'valeur', coalesce(v_ca, 0), 'type', 'montant')
      );
    end if;

  -- ====================================================================== dettes
  when 'dettes' then
    if not (public.peut('caisse', 'voir') or public.peut('finance', 'voir')) then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les dettes.';
    end if;

    v_statut := nullif(lower(btrim(coalesce(v_filtres->>'statut', ''))), '');
    if v_statut is not null and v_statut not in ('non_paye', 'partiel', 'paye') then
      raise exception 'STATUT_INVALIDE|Statut inconnu : « non_paye », « partiel » ou « paye ».';
    end if;

    v_titre := 'Dettes clients';
    v_parametres := jsonb_build_object('statut', coalesce(v_statut, ''));

    with base as (
      select d.id, d.client_id, d.montant_total, d.montant_paye, d.statut,
             d.date_creation, d.date_echeance,
             greatest(coalesce(d.montant_total, 0) - coalesce(d.montant_paye, 0), 0) as restant,
             c.nom as client_nom, c.telephone as client_tel
        from public.dettes d
        left join public.clients c on c.id = d.client_id
       where d.owner_id = v_owner
         and (v_statut is null or lower(coalesce(d.statut, 'non_paye')) = v_statut)
       order by (lower(coalesce(d.statut, 'non_paye')) = 'paye'), d.date_creation asc
       limit 500
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'client',        coalesce(nullif(btrim(b.client_nom), ''), 'Client ' || b.client_id),
             'telephone',     b.client_tel,
             'montant_total', b.montant_total,
             'montant_paye',  b.montant_paye,
             'restant',       b.restant,
             'statut',        lower(coalesce(b.statut, 'non_paye')),
             'jours',         greatest(current_date - b.date_creation::date, 0),
             'echeance',      case when b.date_echeance is null then null
                                   else to_char(b.date_echeance, 'DD/MM/YYYY') end
           )), '[]'::jsonb)
      into v_lignes
      from base b;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'client',        'libelle', 'Client',        'type', 'texte'),
      jsonb_build_object('cle', 'telephone',     'libelle', 'Téléphone',     'type', 'texte'),
      jsonb_build_object('cle', 'montant_total', 'libelle', 'Montant total', 'type', 'montant'),
      jsonb_build_object('cle', 'montant_paye',  'libelle', 'Déjà payé',     'type', 'montant'),
      jsonb_build_object('cle', 'restant',       'libelle', 'Restant dû',    'type', 'montant'),
      jsonb_build_object('cle', 'statut',        'libelle', 'Statut',        'type', 'texte'),
      jsonb_build_object('cle', 'jours',         'libelle', 'Ancienneté (j)', 'type', 'nombre'),
      jsonb_build_object('cle', 'echeance',      'libelle', 'Échéance',      'type', 'texte')
    );

    select count(*),
           count(*) filter (where lower(coalesce(d.statut, 'non_paye')) <> 'paye'),
           coalesce(sum(d.montant_total), 0),
           coalesce(sum(d.montant_paye), 0),
           coalesce(sum(greatest(coalesce(d.montant_total, 0) - coalesce(d.montant_paye, 0), 0)), 0),
           count(*) filter (
             where d.date_echeance is not null
               and d.date_echeance < current_date
               and lower(coalesce(d.statut, 'non_paye')) <> 'paye'
           )
      into v_nb, v_total, v_ca, v_cout, v_reste, v_limite
      from public.dettes d
     where d.owner_id = v_owner
       and (v_statut is null or lower(coalesce(d.statut, 'non_paye')) = v_statut);

    -- v_nb lignes, v_total non soldées, v_ca total dû, v_cout payé,
    -- v_reste restant, v_limite en retard (réutilisation volontaire).
    v_totaux := jsonb_build_object(
      'nb',            v_nb,
      'nb_non_soldees', v_total,
      'total_du',      v_ca,
      'total_paye',    v_cout,
      'total_restant', v_reste,
      'nb_en_retard',  v_limite
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Dettes ouvertes', 'valeur', v_total,  'type', 'nombre'),
      jsonb_build_object('libelle', 'Restant dû',      'valeur', v_reste,  'type', 'montant'),
      jsonb_build_object('libelle', 'En retard',       'valeur', v_limite, 'type', 'nombre')
    );

  -- ================================================================ expirations
  when 'expirations' then
    -- 🧩 MODULE 16 (C1) — PHARMACIE : lots & dates de péremption.
    if not public.peut('articles', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les articles.';
    end if;

    v_limite := case when coalesce(v_filtres->>'jours', '') ~ '^[0-9]+$'
                     then (v_filtres->>'jours')::int else 90 end;
    v_limite := least(greatest(v_limite, 1), 365);

    v_titre := 'Produits expirés ou proches de la péremption';
    v_parametres := jsonb_build_object('jours', v_limite);

    with base as (
      select pr.nom as libelle,
             coalesce(nullif(btrim(pr.categorie), ''), 'Non classé') as categorie,
             pr.lot_numero,
             pr.date_expiration,
             coalesce(pr.quantite, 0) as quantite,
             public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner) * coalesce(pr.quantite, 0) as valeur,
             (pr.date_expiration < current_date) as expire,
             (pr.date_expiration - current_date) as jours_restants
        from public.produits pr
       where pr.owner_id = v_owner
         and pr.date_expiration is not null
         and pr.date_expiration <= (current_date + v_limite)
       order by pr.date_expiration asc, pr.nom
       limit 500
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'article',        b.libelle,
             'categorie',      b.categorie,
             'lot',            b.lot_numero,
             'expiration',     to_char(b.date_expiration, 'DD/MM/YYYY'),
             'jours_restants', b.jours_restants,
             'statut',         case when b.expire then 'expire' else 'proche' end,
             'quantite',       b.quantite,
             'valeur',         b.valeur
           )), '[]'::jsonb)
      into v_lignes
      from base b;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'article',        'libelle', 'Article',         'type', 'texte'),
      jsonb_build_object('cle', 'categorie',      'libelle', 'Catégorie',       'type', 'texte'),
      jsonb_build_object('cle', 'lot',            'libelle', 'Lot',             'type', 'texte'),
      jsonb_build_object('cle', 'expiration',     'libelle', 'Expiration',      'type', 'texte'),
      jsonb_build_object('cle', 'jours_restants', 'libelle', 'Jours restants',  'type', 'nombre'),
      jsonb_build_object('cle', 'statut',         'libelle', 'Statut',          'type', 'texte'),
      jsonb_build_object('cle', 'quantite',       'libelle', 'Quantité',        'type', 'nombre'),
      jsonb_build_object('cle', 'valeur',         'libelle', 'Valeur d''achat', 'type', 'montant')
    );

    select count(*),
           count(*) filter (where pr.date_expiration < current_date),
           coalesce(sum(public.montant_en_devise_entreprise(coalesce(pr.prix_achat, 0), pr.devise, v_owner) * coalesce(pr.quantite, 0)), 0)
      into v_nb, v_total, v_ca
      from public.produits pr
     where pr.owner_id = v_owner
       and pr.date_expiration is not null
       and pr.date_expiration <= (current_date + v_limite);

    -- v_nb = produits suivis, v_total = déjà expirés, v_ca = valeur d'achat.
    v_totaux := jsonb_build_object(
      'nb_produits', v_nb,
      'nb_expires',  v_total,
      'valeur',      v_ca
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Produits suivis',  'valeur', v_nb,    'type', 'nombre'),
      jsonb_build_object('libelle', 'Déjà expirés',     'valeur', v_total, 'type', 'nombre'),
      jsonb_build_object('libelle', 'Valeur concernée', 'valeur', v_ca,    'type', 'montant')
    );

  -- ==================================================== occupation_chambres
  when 'occupation_chambres' then
    -- 🏨 MODULE 16 C2 — hôtel : occupation, arrivées et départs par jour.
    if not public.peut('chambres', 'voir') then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les chambres.';
    end if;

    v_titre := 'Occupation des chambres';

    with jours as (
      select generate_series(v_debut, v_fin, interval '1 day')::date as jour
    ),
    occ as (
      select j.jour,
             (select count(distinct r.chambre_id)
                from public.reservations r
               where r.owner_id = v_owner
                 and r.statut <> 'annulee'
                 and r.date_arrivee <= j.jour
                 and r.date_depart > j.jour) as occupees,
             (select count(*)
                from public.reservations r
               where r.owner_id = v_owner
                 and r.statut <> 'annulee'
                 and r.date_arrivee = j.jour) as arrivees,
             (select count(*)
                from public.reservations r
               where r.owner_id = v_owner
                 and r.statut <> 'annulee'
                 and r.date_depart = j.jour) as departs
        from jours j
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'periode',  to_char(o.jour, 'DD/MM/YYYY'),
             'occupees', o.occupees,
             'taux',     case
                           when (select count(*) from public.chambres c
                                  where c.owner_id = v_owner and c.actif) > 0
                           then round((100.0 * o.occupees
                               / (select count(*) from public.chambres c
                                   where c.owner_id = v_owner and c.actif))::numeric, 1)
                           else 0
                         end,
             'arrivees', o.arrivees,
             'departs',  o.departs
           ) order by o.jour), '[]'::jsonb)
      into v_lignes
      from occ o;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'periode',  'libelle', 'Jour',              'type', 'texte'),
      jsonb_build_object('cle', 'occupees', 'libelle', 'Chambres occupées', 'type', 'nombre'),
      jsonb_build_object('cle', 'taux',     'libelle', 'Taux',              'type', 'pourcentage'),
      jsonb_build_object('cle', 'arrivees', 'libelle', 'Arrivées',          'type', 'nombre'),
      jsonb_build_object('cle', 'departs',  'libelle', 'Départs',           'type', 'nombre')
    );

    select count(*),
           coalesce(sum(r.date_depart - r.date_arrivee), 0),
           coalesce(sum(r.montant_total), 0),
           coalesce(sum(r.montant_paye), 0)
      into v_nb, v_total, v_ca, v_cout
      from public.reservations r
     where r.owner_id = v_owner
       and r.statut <> 'annulee'
       and r.date_arrivee <= v_fin
       and r.date_depart > v_debut;

    v_totaux := jsonb_build_object(
      'nb_sejours',    v_nb,
      'nuits_vendues', v_total,
      'ca_sejours',    v_ca,
      'encaisse',      v_cout
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Séjours',       'valeur', v_nb,    'type', 'nombre'),
      jsonb_build_object('libelle', 'Nuits vendues', 'valeur', v_total, 'type', 'nombre'),
      jsonb_build_object('libelle', 'CA séjours',    'valeur', v_ca,    'type', 'montant'),
      jsonb_build_object('libelle', 'Encaissé',      'valeur', v_cout,  'type', 'montant')
    );

  -- ======================================================= arrivees_departs
  when 'arrivees_departs' then
    -- 🏨 MODULE 16 C2 — hôtel : liste des séjours de la période.
    if not (public.peut('reservations', 'voir') or public.peut('reception', 'voir')) then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les séjours.';
    end if;

    v_titre := 'Arrivées & départs (séjours)';

    with base as (
      select coalesce(nullif(btrim(r.client_nom), ''), 'Client') as client,
             c.numero as chambre,
             r.date_arrivee,
             r.date_depart,
             (r.date_depart - r.date_arrivee) as nuits,
             r.nb_personnes,
             r.statut,
             r.montant_total,
             r.montant_paye,
             greatest(r.montant_total - r.montant_paye, 0) as solde
        from public.reservations r
        join public.chambres c on c.id = r.chambre_id
       where r.owner_id = v_owner
         and r.statut <> 'annulee'
         and r.date_arrivee <= v_fin
         and r.date_depart > v_debut
       order by r.date_arrivee, c.numero
       limit 500
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'client',        b.client,
             'chambre',       b.chambre,
             'arrivee',       to_char(b.date_arrivee, 'DD/MM/YYYY'),
             'depart',        to_char(b.date_depart, 'DD/MM/YYYY'),
             'nuits',         b.nuits,
             'personnes',     b.nb_personnes,
             'statut',        b.statut,
             'montant_total', b.montant_total,
             'solde',         b.solde
           )), '[]'::jsonb)
      into v_lignes
      from base b;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'client',        'libelle', 'Client',    'type', 'texte'),
      jsonb_build_object('cle', 'chambre',       'libelle', 'Chambre',   'type', 'texte'),
      jsonb_build_object('cle', 'arrivee',       'libelle', 'Arrivée',   'type', 'texte'),
      jsonb_build_object('cle', 'depart',        'libelle', 'Départ',    'type', 'texte'),
      jsonb_build_object('cle', 'nuits',         'libelle', 'Nuits',     'type', 'nombre'),
      jsonb_build_object('cle', 'personnes',     'libelle', 'Personnes', 'type', 'nombre'),
      jsonb_build_object('cle', 'statut',        'libelle', 'Statut',    'type', 'texte'),
      jsonb_build_object('cle', 'montant_total', 'libelle', 'Montant',   'type', 'montant'),
      jsonb_build_object('cle', 'solde',         'libelle', 'Solde',     'type', 'montant')
    );

    select count(*),
           coalesce(sum(r.date_depart - r.date_arrivee), 0),
           coalesce(sum(r.montant_total), 0),
           coalesce(sum(greatest(r.montant_total - r.montant_paye, 0)), 0)
      into v_nb, v_total, v_ca, v_cout
      from public.reservations r
     where r.owner_id = v_owner
       and r.statut <> 'annulee'
       and r.date_arrivee <= v_fin
       and r.date_depart > v_debut;

    v_totaux := jsonb_build_object(
      'nb_sejours',    v_nb,
      'nuits_vendues', v_total,
      'ca_sejours',    v_ca,
      'solde_restant', v_cout
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Séjours',       'valeur', v_nb,    'type', 'nombre'),
      jsonb_build_object('libelle', 'Nuits vendues', 'valeur', v_total, 'type', 'nombre'),
      jsonb_build_object('libelle', 'CA séjours',    'valeur', v_ca,    'type', 'montant'),
      jsonb_build_object('libelle', 'Solde restant', 'valeur', v_cout,  'type', 'montant')
    );

  -- ======================================================== commandes_jour
  when 'commandes_jour' then
    -- 🍽️ MODULE 16 C3 — restaurant : commandes par jour.
    if not (public.peut('commandes', 'voir')
            or public.peut('cuisine', 'voir')
            or public.peut('tables', 'voir')) then
      raise exception 'DROIT_REFUSE|Votre rôle ne permet pas de consulter les commandes.';
    end if;

    v_titre := 'Commandes du restaurant par jour';

    with agg as (
      select date(c.created_at) as jour,
             count(*) as nb,
             count(*) filter (where c.statut = 'encaissee') as encaissees,
             count(*) filter (where c.statut = 'annulee') as annulees,
             coalesce(sum(c.montant_total) filter (where c.statut = 'encaissee'), 0) as montant
        from public.commandes c
       where c.owner_id = v_owner
         and c.created_at >= v_d0 and c.created_at < v_d1
       group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'periode',    to_char(a.jour, 'DD/MM/YYYY'),
             'commandes',  a.nb,
             'encaissees', a.encaissees,
             'annulees',   a.annulees,
             'montant',    a.montant
           ) order by a.jour), '[]'::jsonb)
      into v_lignes
      from agg a;

    v_colonnes := jsonb_build_array(
      jsonb_build_object('cle', 'periode',    'libelle', 'Jour',       'type', 'texte'),
      jsonb_build_object('cle', 'commandes',  'libelle', 'Commandes',  'type', 'nombre'),
      jsonb_build_object('cle', 'encaissees', 'libelle', 'Encaissées', 'type', 'nombre'),
      jsonb_build_object('cle', 'annulees',   'libelle', 'Annulées',   'type', 'nombre'),
      jsonb_build_object('cle', 'montant',    'libelle', 'Montant',    'type', 'montant')
    );

    select count(*),
           count(*) filter (where c.statut = 'encaissee'),
           coalesce(sum(c.montant_total) filter (where c.statut = 'encaissee'), 0)
      into v_nb, v_total, v_ca
      from public.commandes c
     where c.owner_id = v_owner
       and c.created_at >= v_d0 and c.created_at < v_d1;

    v_totaux := jsonb_build_object(
      'commandes',  v_nb,
      'encaissees', v_total,
      'montant',    v_ca
    );
    v_resume := jsonb_build_array(
      jsonb_build_object('libelle', 'Commandes',        'valeur', v_nb,    'type', 'nombre'),
      jsonb_build_object('libelle', 'Encaissées',       'valeur', v_total, 'type', 'nombre'),
      jsonb_build_object('libelle', 'Montant encaissé', 'valeur', v_ca,    'type', 'montant')
    );

  else
    raise exception 'TYPE_INVALIDE|Type de rapport inconnu : « % ».', v_type;
  end case;

  return public.rapport_enveloppe(
    v_type, v_titre, 'entreprise',
    v_debut, v_fin,
    v_colonnes, v_lignes, v_totaux, v_resume, v_parametres
  );
end;
$$;



-- ============================================================================
--  analyse_lignes_ventes — version corrigée (conversion devise)
-- ============================================================================

create or replace function public.analyse_lignes_ventes(
  p_entreprise_id uuid,
  p_debut         date,
  p_fin           date
)
returns table (
  source      text,
  ref         text,
  nom         text,
  quantite    numeric,
  prix        numeric,
  prix_achat  numeric,
  local_date  timestamp
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_eid   uuid := public.resoudre_entreprise(p_entreprise_id);
  v_perim text[] := public.perimetre_entreprise(p_entreprise_id);
begin
  -- 1. Ventes d'articles (boutique, pharmacie, dépôt, distribution…).
  return query
  select 'boutique'::text,
         v.produit_id::text,
         coalesce(nullif(btrim(coalesce(p.nom, '')), ''), 'Article supprimé'),
         coalesce(v.quantite, 0)::numeric,
         coalesce(v.prix, 0)::numeric,
         public.montant_en_devise_entreprise(coalesce(p.prix_achat, 0), p.devise, v.owner_id)::numeric,
         (v.date::timestamptz at time zone 'Africa/Lubumbashi')
    from public.ventes v
    left join public.produits p on p.id = v.produit_id
   where v.owner_id::text = any(v_perim)
     -- ⚠️ Comparaison en HEURE LOCALE (Lubumbashi) : une vente de 23 h 30
     -- reste bien le jour même, quel que soit le réglage du téléphone.
     and (v.date::timestamptz at time zone 'Africa/Lubumbashi')
           >= p_debut::timestamp
     and (v.date::timestamptz at time zone 'Africa/Lubumbashi')
           <  (p_fin + 1)::timestamp;

  -- 2. Prestations du pressing (un pressing ne remplit pas `ventes`).
  if to_regclass('public.pressing_lignes') is not null
     and to_regclass('public.pressing_commandes') is not null then
    return query execute $q$
      select 'pressing'::text,
             l.prestation_id::text,
             coalesce(nullif(btrim(coalesce(l.prestation_nom, '')), ''),
                      nullif(btrim(coalesce(l.designation, '')), ''),
                      'Prestation'),
             coalesce(l.quantite, 1)::numeric,
             coalesce(l.prix, 0)::numeric,
             0::numeric,
             (c.date_depot::timestamptz at time zone 'Africa/Lubumbashi')
        from public.pressing_lignes l
        join public.pressing_commandes c on c.id = l.commande_id
       where c.entreprise_id::text = $1::text
         and coalesce(c.statut, '') <> 'ANNULEE'
         and (c.date_depot::timestamptz at time zone 'Africa/Lubumbashi')
               >= ($2::date)::timestamp
         and (c.date_depot::timestamptz at time zone 'Africa/Lubumbashi')
               <  (($3::date) + 1)::timestamp
    $q$ using v_eid, p_debut, p_fin;
  end if;
end;
$$;


-- ============================================================================
--  VÉRIFICATION
-- ============================================================================

select p.proname,
       pg_get_function_identity_arguments(p.oid) as arguments
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in (
     'devise_de_travail',
     'montant_en_devise_entreprise',
     'rpc_vente_valider',
     'rpc_commande_ligne_ajouter',
     'finance_stats_periode',
     'rpc_finance_rapport',
     'rpc_finance_tableau_bord',
     'rpc_rapport_entreprise',
     'analyse_lignes_ventes'
   )
 order by p.proname;


-- ============================================================================
--  (OPTIONNEL) RÉPARER LES VENTES DÉJÀ ENREGISTRÉES EN DOLLARS
-- ============================================================================
--  ⚠️ À n'exécuter QUE si le commerce a réellement vendu des articles prixés
--     dans une autre devise AVANT ce correctif : leurs montants sont restés
--     dans la devise de l'article (2 au lieu de 5 600, par exemple).
--  ⚠️ Le taux appliqué est le taux ACTUEL (on ne connaît pas celui du jour de
--     la vente). Décommentez, lisez, puis exécutez.
--
--  begin;
--    with cible as (
--      select v.id,
--             v.vente_uuid,
--             v.prix                  as ancien_prix,
--             v.quantite,
--             v.prix_catalogue        as ancien_catalogue,
--             v.prix_negocie          as ancien_negocie,
--             public.montant_en_devise_entreprise(
--               v.prix, pr.devise, v.owner_id) as nouveau_prix,
--             public.montant_en_devise_entreprise(
--               coalesce(v.prix_catalogue, v.prix), pr.devise, v.owner_id) as nouveau_catalogue,
--             case when v.prix_negocie is null then null
--                  else public.montant_en_devise_entreprise(
--                         v.prix_negocie, pr.devise, v.owner_id) end as nouveau_negocie
--        from public.ventes v
--        join public.produits pr on pr.id = v.produit_id
--       where nullif(upper(btrim(coalesce(pr.devise, ''))), '') is not null
--         and upper(btrim(pr.devise)) <> public.devise_de_travail(v.owner_id)
--    )
--    update public.ventes v
--       set prix           = c.nouveau_prix,
--           prix_catalogue = c.nouveau_catalogue,
--           prix_negocie   = c.nouveau_negocie
--      from cible c
--     where v.id = c.id;
--
--    -- Caisse : `montant_recu` et `rendu` sont DÉJÀ dans la devise de
--    -- l'entreprise (le caissier a encaissé le bon montant) : on ne réécrit
--    -- que le total de la vente, et le rendu est recalculé.
--    update public.caisse c
--       set montant_total   = t.total,
--           montant_initial = t.catalogue
--      from (
--        select vente_uuid,
--               sum(prix) as total,
--               sum(coalesce(prix_catalogue, prix)) as catalogue
--          from public.ventes
--         where vente_uuid is not null
--         group by vente_uuid
--      ) t
--     where c.vente_uuid = t.vente_uuid;
--
--    update public.caisse c
--       set rendu = case when c.montant_recu is null then null
--                        else greatest(round(c.montant_recu - c.montant_total, 2), 0) end;
--  commit;
--
--  select count(*) as ventes_encore_dans_une_autre_devise
--    from public.ventes v
--    join public.produits pr on pr.id = v.produit_id
--   where nullif(upper(btrim(coalesce(pr.devise, ''))), '') is not null
--     and upper(btrim(pr.devise)) <> public.devise_de_travail(v.owner_id);
