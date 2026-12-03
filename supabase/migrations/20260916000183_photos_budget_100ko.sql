-- 20260916000183_photos_budget_100ko.sql
--
-- 💾 PHOTOS : BUDGET DE 100 Ko PAR FICHIER (plan gratuit Supabase).
--
-- Constat mesuré en production :
--   • 97 photos de produits dans le bucket « articles » = 23,4 Mo ;
--   • poids moyen 247 Ko, maximum 1 631 Ko ;
--   • chaque modification de produit créait un NOUVEAU fichier
--     `<utilisateur>/<horodatage>.jpg` : les anciennes photos restaient.
--
-- L'application compresse désormais chaque image à 100 Ko maximum avant
-- l'envoi (redimensionnement 900 px + JPEG de qualité décroissante), et
-- réutilise le même nom de fichier par article (aucun orphelin).
--
-- Cette migration ajoute le GARDE-FOU CÔTÉ SERVEUR : même une ancienne
-- version de l'application (ou un envoi manuel) ne peut plus déposer un
-- fichier de plus de 100 Ko dans les buckets d'images.

do $$
begin
  -- Buckets concernés : photos d'articles (produits) et visuels de vitrine
  -- (logo, devanture, publications, publicités).
  update storage.buckets
  set file_size_limit = 102400, -- 100 Ko
      allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp']
  where id in ('articles', 'boutiques');

  raise notice 'Buckets « articles » et « boutiques » plafonnés à 100 Ko.';
end $$;

-- ---------------------------------------------------------------------------
-- CONTRÔLE : état actuel du stockage (informatif, ne modifie rien).
-- ---------------------------------------------------------------------------
select
  bucket_id,
  count(*)                                        as fichiers,
  round(sum((metadata->>'size')::bigint) / 1048576.0, 2) as total_mo,
  round(avg((metadata->>'size')::bigint) / 1024.0, 0)    as moyenne_ko,
  round(max((metadata->>'size')::bigint) / 1024.0, 0)    as max_ko,
  count(*) filter (where (metadata->>'size')::bigint > 102400) as au_dessus_de_100_ko
from storage.objects
where bucket_id in ('articles', 'boutiques')
group by bucket_id
order by bucket_id;
