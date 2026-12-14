-- ============================================================================
--  biashara_yangu — CORRECTIF 190 : VENTES FLEXIBLES D'ETS ELFD RANAKEN
--  ---------------------------------------------------------------------------
--  DEMANDE DU PROPRIÉTAIRE
--    « Quand je vends dans l'entreprise de jacquesumba@biashara.com, il n'y a
--      que "Montant reçu" : dès que le prix est discuté, l'application répond
--      "Montant insuffisant : montant attendu" et la vente ne se valide pas. »
--
--  POURQUOI
--    La flexibilité commerciale (Module 25) n'existe par boutique que si une
--    ligne `parametres_vente` est enregistrée. Tant qu'elle est absente, TOUT
--    est désactivé (négociation, réduction, cadeaux) : l'écran d'encaissement
--    masque le champ « Réduction » et exige le prix catalogue complet.
--    ETS ELFD RANAKEN AUTO PAPS (espace e4ef4634…, propriétaire
--    jacquesumba@biashara.com) n'avait AUCUNE ligne.
--
--  CE QUE FAIT CE SCRIPT
--    Crée la ligne de réglages de cette boutique :
--      • négociation ouverte (10 % maximum pour un collaborateur, plafond
--        ignoré pour le propriétaire) ;
--      • réduction sur le panier ouverte (10 % maximum, sans plafond fixe) ;
--      • cadeaux DÉSACTIVÉS (à activer par le patron s'il le souhaite) ;
--      • listes d'autorisation = le PROPRIÉTAIRE seulement : ses
--        collaborateurs devront être ajoutés par lui dans
--        « Paramètres → Ventes flexibles ».
--
--  ⚠️ `on conflict do nothing` : si la boutique a déjà été réglée (dans
--     l'application ou par une exécution précédente), RIEN n'est modifié.
--  ⚠️ IDEMPOTENT : peut être relancé sans effet de bord.
--
--  OÙ L'EXÉCUTER
--    Supabase Dashboard → SQL Editor → New query → coller → Run
-- ============================================================================

select set_config('search_path', 'public, extensions', true);

do $$
declare
  v_owner  uuid := 'e4ef4634-6d74-4a26-9413-dfc9ce190304';
  v_nom    text;
begin
  if to_regclass('public.parametres_vente') is null then
    raise exception
      'Table public.parametres_vente introuvable : exécutez d''abord 20260916000108_module25_flexibilite_commerciale.sql.';
  end if;

  -- Contrôle : l'identifiant doit bien être celui du propriétaire.
  select u.nom into v_nom
    from public.utilisateurs u
   where u.id = v_owner;

  if v_nom is null then
    raise exception
      'Propriétaire % introuvable : vérifiez l''identifiant avant d''ouvrir les ventes flexibles.', v_owner;
  end if;

  insert into public.parametres_vente (
    owner_id,
    negociation_activee,
    negociation_max_pct,
    negociation_prix_min,
    negociation_collaborateurs,
    reduction_activee,
    reduction_max_pct,
    reduction_max_montant,
    reduction_collaborateurs,
    cadeaux_actifs,
    cadeau_collaborateurs,
    updated_at
  ) values (
    v_owner,
    true,
    10,
    null,
    array[v_owner]::uuid[],
    true,
    10,
    null,
    array[v_owner]::uuid[],
    false,
    '{}'::uuid[],
    now()
  )
  on conflict (owner_id) do nothing;
end $$;


-- ============================================================================
--  VÉRIFICATION
-- ============================================================================

select p.owner_id,
       u.email,
       p.negociation_activee,
       p.negociation_max_pct,
       p.reduction_activee,
       p.reduction_max_pct,
       p.cadeaux_actifs,
       p.updated_at
  from public.parametres_vente p
  left join public.utilisateurs u on u.id = p.owner_id
 where p.owner_id = 'e4ef4634-6d74-4a26-9413-dfc9ce190304';
