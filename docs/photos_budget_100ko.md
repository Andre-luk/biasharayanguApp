# Photos : 100 Ko maximum par image (plan gratuit Supabase)

## Le constat mesuré en production

| Mesure (compte réel) | Valeur |
|---|---|
| Photos de produits en ligne | **97** |
| Espace occupé dans le bucket `articles` | **23,4 Mo** |
| Poids moyen d'une photo | **247 Ko** |
| Photo la plus lourde | **1 631 Ko** (1,6 Mo) |

Avec **1 Go** de stockage gratuit, ces 97 photos consommaient déjà **2,3 %**
du quota… pour une boutique. Deux causes :

1. **aucune compression** : la photo partait au serveur telle que sortie du
   téléphone (jusqu'à 4 Mo) ;
2. **un nouveau fichier à chaque modification** : le nom
   `<utilisateur>/<horodatage>.jpg` changeait à chaque envoi, donc l'ancienne
   photo restait dans le bucket **pour toujours** (fichiers orphelins).

## Ce qui a été mis en place

### 1. Compression avant envoi — `lib/services/photo_service.dart`

- redimensionnement du grand côté à **900 px** ;
- ré-encodage **JPEG** à qualité décroissante (82 → 20) jusqu'à tenir dans
  **100 Ko** ;
- en dernier recours, réduction progressive des dimensions ;
- correction de l'**orientation EXIF** (photo de téléphone non couchée) ;
- traitement dans un **isolate** (`compute`) : l'écran ne gèle pas, même sur
  un téléphone modeste.

> `PhotoService.poidsMaxOctets = 102 400` (100 Ko) — constante unique,
> vérifiée par les tests.

### 2. Réduction dès la sélection — `lib/services/image_service.dart`

`image_picker` est appelé avec `maxWidth/maxHeight: 1200` et
`imageQuality: 80` : la photo est déjà allégée **nativement** (rapide), la
compression Dart ne traite qu'une image raisonnable.

### 3. Un seul fichier par article — `ArticleService.televerserPhoto`

| Avant | Après |
|---|---|
| `<user>/1791744931671.jpg` | `<user>/article-42.jpg` |
| `upsert: false` → doublons | `upsert: true` → remplacement |

L'ancienne image est **supprimée du bucket** après l'enregistrement réussi
(jamais avant : si l'écriture en base échoue, la photo affichée reste
valide).

### 4. La page « Ajouter produit » envoie enfin une vraie URL

Avant, elle enregistrait le **chemin du téléphone**
(`/data/user/0/…/image_picker/xxx.jpg`) dans `produits.photo` : inutilisable
sur un autre appareil, et cela **écrasait** l'URL Storage existante. Elle
passe désormais par le même téléversement optimisé (repli sur le chemin local
si l'appareil est hors ligne).

### 5. Nettoyage des photos déjà en ligne

Nouveau menu **Articles → ⋮ → « Optimiser les photos »**
(`lib/services/photos_maintenance_service.dart`) :

1. télécharge chaque photo existante de vos articles ;
2. la recompresse à ≤ 100 Ko ;
3. la réenregistre sous `article-<id>.jpg` ;
4. met à jour l'URL dans `produits.photo` ;
5. supprime l'ancien fichier.

Avec les 97 photos mesurées, cela libère environ **15 Mo**. L'opération est
**idempotente** (relancée, elle ne retraite pas les photos déjà conformes) et
**sans risque de doublon** : une photo partagée par deux articles n'est
jamais supprimée.

### 6. Garde-fou côté serveur

Migration `supabase/migrations/20260916000183_photos_budget_100ko.sql` :

```sql
update storage.buckets
set file_size_limit = 102400
where id in ('articles', 'boutiques');
```

Même une ancienne version de l'application (ou un envoi manuel) ne peut plus
déposer un fichier de plus de 100 Ko. La migration affiche aussi l'état du
stockage (nombre de fichiers, Mo, poids moyen, nombre au-dessus de 100 Ko).

## Vérifications

- `test/photo_service_test.dart` — 6 cas : photo 1 600 px ramenée sous
  100 Ko, paysage plafonné à 900 px, petite image non agrandie, octets
  illisibles → `null` sans exception, budget constant, libellé lisible.
- `dart analyze` : aucune erreur.

## À faire côté Supabase

Exécuter la migration `20260916000183_photos_budget_100ko.sql` dans le
**SQL Editor** du tableau de bord Supabase (elle est idempotente).
