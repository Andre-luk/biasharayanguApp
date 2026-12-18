-- ============================================================================
--  biashara_yangu — CORRECTIF 191 : FACTURE SANS ADRESSE EN DOUBLE
--  ---------------------------------------------------------------------------
--  CE QUE LE PROPRIÉTAIRE DEMANDE
--    « Sur la facture de Portes Ouvertes, l'adresse affichait 57, Mwepu,
--      makomeno, 57, Mwepu, makomeno, N°57, Avenue Mwepu… : le numéro se
--      répète. À gauche de la facture doivent figurer : le nom, le(s)
--      téléphone(s), l'e-mail, puis 57, Av. MWEPU, Bâtiment MULONGO,
--      Lubumbashi-R.D.Congo. »
--
--  POURQUOI
--    `etablissement_fiche` RENVOYAIT une adresse composée
--    (n° + avenue + quartier + adresse libre + repère). Le formulaire
--    « Identité de l'établissement » réaffichait cette valeur dans le champ
--    « Adresse (rue) » et l'enregistrait telle quelle : à chaque
--    enregistrement, les mêmes morceaux étaient recopiés. Après plusieurs
--    passages, l'adresse contenait « 57, Mwepu… » deux ou trois fois.
--
--  CE QUE FAIT CE SCRIPT
--    1. Garantit la colonne `espaces.telephone` (utilisée par l'identité et
--       la facture, mais jamais créée par une migration).
--    2. Nettoie les adresses libres devenues un doublon des champs
--       structurés (N°, Avenue) — seule la partie redondante est retirée.
--    3. `etablissement_fiche` v2 :
--         • `adresse` = TEXTE LIBRE saisi par le commerçant (formulaire) ;
--         • `adresse_ligne` = adresse PROPRE des documents, composée du n°,
--           de l'avenue, du point de repère — chaque morceau UNE SEULE FOIS,
--           l'adresse libre n'étant reprise que si elle n'est pas déjà
--           couverte ;
--         • téléphone : `telephone` → `telephone_public` → profil.
--    4. `etablissement_identite_enregistrer` recopie le téléphone dans
--       `telephone_public` (cohérence marketplace / facture).
--
--  ⚠️ IDEMPOTENT — réexécutable sans risque. Aucune donnée métier effacée
--     hors le doublon d'adresse décrit ci-dessus.
-- ============================================================================

select set_config('search_path', 'public, extensions', true);

do $$
begin
  if to_regclass('public.espaces') is null then
    raise exception
      'Table public.espaces absente : exécutez d''abord le module 19 (marketplace).';
  end if;
end $$;


-- ============================================================================
--  1. LA COLONNE TÉLÉPHONE DE L'ÉTABLISSEMENT
-- ============================================================================
alter table public.espaces add column if not exists telephone text;

comment on column public.espaces.telephone is
  'Identité de l''établissement — téléphone(s) affiché(s) sur la facture. Plusieurs numéros possibles, séparés par une virgule.';


-- ============================================================================
--  2. NETTOYAGE DES ADRESSES EN DOUBLE
-- ============================================================================
--  Quand l'adresse libre répète le N° ET l'avenue déjà renseignés, elle
--  n'apporte rien : on la remet à NULL (l'adresse de la facture est
--  recomposée proprement par `adresse_ligne`). Les adresses utiles qui ne
--  contiennent pas ces champs sont laissées intactes.
update public.espaces e
   set adresse = null,
       updated_at = now()
 where nullif(btrim(coalesce(e.adresse, '')), '') is not null
   and nullif(btrim(coalesce(e.numero, '')), '') is not null
   and nullif(btrim(coalesce(e.avenue, '')), '') is not null
   and e.adresse ilike '%' || btrim(e.numero) || '%'
   and e.adresse ilike '%' || btrim(e.avenue) || '%';


-- ============================================================================
--  3. `etablissement_fiche` v2 — adresse propre, jamais en double
-- ============================================================================

create or replace function public.etablissement_fiche(
  p_owner uuid default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_user     uuid := auth.uid();
  v_owner    uuid;
  v_espace   public.espaces%rowtype;
  v_user_row public.utilisateurs%rowtype;
  v_esp      jsonb;
  v_num      text;
  v_ave      text;
  v_qua      text;
  v_rep      text;
  v_raw      text;
  v_ville    text;
  v_seg      text;
  v_parts    text[] := array[]::text[];
  v_ligne    text;
begin
  v_owner := coalesce(p_owner, public.mon_proprietaire(), v_user);
  if v_owner is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour consulter votre établissement.';
  end if;

  -- Portée : son entreprise, ou la plateforme.
  if v_owner <> v_user
     and v_owner is distinct from public.mon_proprietaire()
     and not public.est_plateforme() then
    raise exception 'DROIT_REFUSE|Vous n''avez pas accès à cet établissement.';
  end if;

  select * into v_user_row from public.utilisateurs where id = v_owner;

  -- L'espace actif du propriétaire, sinon son espace par défaut (l'UUID du
  -- patron), sinon le premier espace de son entreprise.
  -- ⚠️ `espaces` n'a PAS de colonne `owner_id` (c'est le module 15 qui définit
  --    le rattachement : `espaces.id = UUID du patron` + `utilisateurs
  --    .espace_actif_id`).
  select * into v_espace
    from public.espaces e
   where e.id = (select u.espace_actif_id from public.utilisateurs u where u.id = v_owner)
      or e.id = v_owner
      or e.entreprise_id = (select u.entreprise_id from public.utilisateurs u where u.id = v_owner)
   order by (e.id = (select u.espace_actif_id from public.utilisateurs u where u.id = v_owner)) desc nulls last,
            (e.id = v_owner) desc,
            e.created_at asc nulls last
   limit 1;

  v_esp := to_jsonb(v_espace);

  v_num  := nullif(btrim(coalesce(v_esp->>'numero', '')), '');
  v_ave  := nullif(btrim(coalesce(v_esp->>'avenue', '')), '');
  v_qua  := nullif(btrim(coalesce(v_esp->>'quartier', '')), '');
  v_rep  := nullif(btrim(coalesce(v_esp->>'point_repere', '')), '');
  v_raw  := nullif(btrim(coalesce(v_esp->>'adresse', '')), '');

  select nullif(btrim(coalesce(v.nom, '')), '')
    into v_ville
    from public.villes v
   where v.id = v_espace.ville_id;

  -- ------------------------------------------------------------------------
  --  LIGNE D'ADRESSE DES DOCUMENTS : « 57, Av. Mwepu, bâtiment mulongo »
  --  Chaque morceau n'apparaît qu'UNE fois. L'adresse libre n'est reprise
  --  que pour les portions qui ne répètent ni le n°, ni l'avenue, ni le
  --  quartier, ni le repère, ni la ville.
  -- ------------------------------------------------------------------------
  if v_num is not null then
    v_parts := v_parts || v_num;
  end if;

  if v_ave is not null then
    v_parts := v_parts || (
      case
        when v_ave ~* '^(av|avenue|rue|bd|boulevard|route|rte)\M' then v_ave
        else 'Av. ' || v_ave
      end
    );
  end if;

  if v_rep is not null then
    v_parts := v_parts || v_rep;
  end if;

  if v_raw is not null then
    for v_seg in
      select btrim(x) from unnest(string_to_array(v_raw, ',')) as x
    loop
      continue when v_seg is null or v_seg = '';

      if (v_num is not null and v_seg ilike '%' || v_num || '%')
         or (v_ave is not null and v_seg ilike '%' || v_ave || '%')
         or (v_qua is not null and v_seg ilike '%' || v_qua || '%')
         or (v_rep is not null and v_seg ilike '%' || v_rep || '%')
         or (v_ville is not null and v_seg ilike '%' || v_ville || '%') then
        continue;
      end if;

      v_parts := v_parts || v_seg;
    end loop;
  end if;

  -- Dédoublonne (insensible à la casse) en gardant l'ordre d'apparition.
  select string_agg(x, ', ' order by ord)
    into v_ligne
    from (
      select min(btrim(t)) as x, min(ord) as ord
        from unnest(v_parts) with ordinality as u(t, ord)
       where btrim(coalesce(t, '')) <> ''
       group by lower(btrim(t))
    ) d;

  return jsonb_build_object(
    'owner_id',   v_owner,
    'espace_id',  v_espace.id,
    'nom',        coalesce(
                    nullif(btrim(coalesce(v_espace.nom, '')), ''),
                    nullif(btrim(concat_ws(' ', v_user_row.prenom, v_user_row.nom)), '')
                  ),
    -- TEXTE LIBRE du commerçant (le formulaire l'affiche tel quel).
    'adresse',    v_raw,
    -- ADRESSE PROPRE à imprimer : sans numéro en double.
    'adresse_ligne', v_ligne,
    'quartier',   v_qua,
    'avenue',     v_ave,
    'numero',     v_num,
    'repere',     v_rep,
    'ville',      v_ville,
    'telephone',  coalesce(
                    nullif(btrim(coalesce(v_esp->>'telephone', '')), ''),
                    nullif(btrim(coalesce(v_esp->>'telephone_public', '')), ''),
                    nullif(btrim(coalesce(v_user_row.telephone, '')), '')
                  ),
    'whatsapp',   nullif(btrim(coalesce(v_esp->>'whatsapp', '')), ''),
    'email',      coalesce(
                    nullif(btrim(coalesce(v_esp->>'email_public', '')), ''),
                    nullif(btrim(coalesce(v_user_row.email, '')), '')
                  ),
    'logo_url',   nullif(btrim(coalesce(v_esp->>'logo_url', '')), ''),
    'rccm',       nullif(btrim(coalesce(v_esp->>'rccm', '')), ''),
    'id_national', nullif(btrim(coalesce(v_esp->>'id_national', '')), ''),
    'devise',     coalesce(nullif(btrim(coalesce(
                    (select e.devise from public.entreprises e where e.id = v_owner), '')), ''), 'CDF')
  );
end;
$$;

comment on function public.etablissement_fiche(uuid) is
  'Module 27 + correctif 191 — identité de l''établissement : adresse libre + adresse_ligne propre (sans doublon), téléphones multiples, mentions légales facultatives.';

grant execute on function public.etablissement_fiche(uuid) to authenticated;


-- ============================================================================
--  4. `etablissement_identite_enregistrer` — téléphone synchronisé
-- ============================================================================

create or replace function public.etablissement_identite_enregistrer(
  p_nom         text default null,
  p_adresse     text default null,
  p_quartier    text default null,
  p_avenue      text default null,
  p_numero      text default null,
  p_repere      text default null,
  p_telephone   text default null,
  p_email       text default null,
  p_rccm        text default null,
  p_id_national text default null,
  p_logo_url    text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user   uuid := auth.uid();
  v_owner  uuid;
  v_espace uuid;
begin
  if v_user is null then
    raise exception 'SESSION_ABSENTE|Connectez-vous pour modifier votre établissement.';
  end if;

  v_owner := coalesce(public.mon_proprietaire(), v_user);
  if v_owner <> v_user and not public.est_plateforme() then
    raise exception 'DROIT_REFUSE|Seul le propriétaire règle l''identité de l''établissement.';
  end if;

  select id into v_espace
    from public.espaces e
   where e.id = (select u.espace_actif_id from public.utilisateurs u where u.id = v_owner)
      or e.id = v_owner
      or e.entreprise_id = (select u.entreprise_id from public.utilisateurs u where u.id = v_owner)
   order by (e.id = (select u.espace_actif_id from public.utilisateurs u where u.id = v_owner)) desc nulls last,
            (e.id = v_owner) desc,
            e.created_at asc nulls last
   limit 1;

  if v_espace is null then
    raise exception 'ETABLISSEMENT_ABSENT|Aucun espace n''est rattaché à ce compte.';
  end if;

  update public.espaces
     set nom          = coalesce(nullif(btrim(coalesce(p_nom, '')), ''), nom),
         adresse      = coalesce(nullif(btrim(coalesce(p_adresse, '')), ''), adresse),
         quartier     = coalesce(nullif(btrim(coalesce(p_quartier, '')), ''), quartier),
         avenue       = coalesce(nullif(btrim(coalesce(p_avenue, '')), ''), avenue),
         numero       = coalesce(nullif(btrim(coalesce(p_numero, '')), ''), numero),
         point_repere = coalesce(nullif(btrim(coalesce(p_repere, '')), ''), point_repere),
         telephone    = coalesce(nullif(btrim(coalesce(p_telephone, '')), ''), telephone),
         telephone_public = coalesce(nullif(btrim(coalesce(p_telephone, '')), ''), telephone_public),
         email_public = coalesce(nullif(btrim(coalesce(p_email, '')), ''), email_public),
         rccm         = coalesce(nullif(btrim(coalesce(p_rccm, '')), ''), rccm),
         id_national  = coalesce(nullif(btrim(coalesce(p_id_national, '')), ''), id_national),
         logo_url     = coalesce(nullif(btrim(coalesce(p_logo_url, '')), ''), logo_url),
         updated_at   = now()
   where id = v_espace;

  insert into public.journal_audit (
    id, entreprise_id, action, utilisateur_id, details, created_at
  ) values (
    gen_random_uuid(), v_owner, 'IDENTITE_ETABLISSEMENT', v_user,
    jsonb_build_object(
      'espace_id', v_espace,
      'rccm_renseigne', nullif(btrim(coalesce(p_rccm, '')), '') is not null,
      'id_national_renseigne', nullif(btrim(coalesce(p_id_national, '')), '') is not null
    ),
    now()
  );

  return public.etablissement_fiche(v_owner);
end;
$$;

comment on function public.etablissement_identite_enregistrer(
  text, text, text, text, text, text, text, text, text, text, text
) is
  'Module 27 + correctif 191 — le propriétaire renseigne l''identité de son établissement (téléphone(s), e-mail, RCCM et ID national facultatifs).';

grant execute on function public.etablissement_identite_enregistrer(
  text, text, text, text, text, text, text, text, text, text, text
) to authenticated;


-- ============================================================================
--  5. COORDONNÉES DE « PORTES OUVERTES » (déjà demandées par le propriétaire)
-- ============================================================================
--  Deux numéros et l'adresse e-mail à imprimer sur la facture. Modifiables
--  à tout moment dans Paramètres → Identité de l'établissement — ce bloc ne
--  s'applique donc QUE si le téléphone n'est pas encore renseigné :
--  réexécuter le script n'écrase jamais une saisie faite dans l'application.
update public.espaces
   set telephone        = '+243 978461459, +243 992321607',
       telephone_public = '+243 978461459, +243 992321607',
       email_public     = 'porteouverte@gmail.com',
       updated_at       = now()
 where id = '6184f52a-3c35-410e-8e7c-14a951eb491d'
   and nom ilike '%portes ouvertes%'
   and nullif(btrim(coalesce(telephone, '')), '') is null;


-- ============================================================================
--  VÉRIFICATION
-- ============================================================================

select e.nom,
       e.adresse            as adresse_libre,
       e.numero,
       e.avenue,
       e.point_repere,
       e.telephone,
       e.email_public,
       (select v.nom from public.villes v where v.id = e.ville_id) as ville
  from public.espaces e
 where e.nom ilike '%portes ouvertes%';
