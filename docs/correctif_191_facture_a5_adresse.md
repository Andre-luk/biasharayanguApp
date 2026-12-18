# Correctif 191 — Facture A5 et adresse sans doublon

## 1. Ce qui n'allait pas

Sur la facture de **Sté Portes Ouvertes, Papeterie et Divers**, l'adresse du
haut de page s'imprimait ainsi :

```
57, Mwepu, makomeno, 57, Mwepu, makomeno, N°57, Avenue Mwepu, Batiment
Mulongo, Ville de Lubumbashi, bâtiment mulongo
```

Trois causes cumulées :

1. `etablissement_fiche()` renvoyait une adresse **recomposée**
   (`numero` + `avenue` + `quartier` + `adresse` + `point_repere`) ;
2. le formulaire *Paramètres → Identité de l'établissement* réaffichait cette
   valeur dans le champ « Adresse (rue) » et la **réenregistrait** telle
   quelle dans `espaces.adresse` ;
3. au réenregistrement suivant, l'adresse libre (devenue un doublon) était
   reprise une seconde fois dans la composition — et ainsi de suite.

Il n'existait par ailleurs **aucun format A5** : la facture sortait toujours
en A4, quel que soit le papier chargé dans l'imprimante.

## 2. Ce qui a été fait

### 2.1 Base de données — `20260916000191_facture_adresse_propre.sql`

| Étape | Effet |
|---|---|
| `alter table espaces add column if not exists telephone` | la colonne utilisée par l'identité (et la facture) existait dans les fonctions mais n'était créée nulle part |
| nettoyage `espaces.adresse` | une adresse libre qui répète déjà le n° ET l'avenue est remise à `null` (l'adresse imprimée est recomposée proprement) |
| `etablissement_fiche` v2 | renvoie **deux** champs : `adresse` (texte libre du commerçant, pour le formulaire) et `adresse_ligne` (ligne propre prête à imprimer) |
| sélection de l'espace | `espaces` n'a **pas** de colonne `owner_id` (module 15 : l'espace par défaut porte l'UUID du patron + `utilisateurs.espace_actif_id`) — les deux fonctions filtrent désormais par espace actif / UUID du patron / entreprise |
| `etablissement_identite_enregistrer` v2 | le téléphone saisi est aussi recopié dans `telephone_public` |
| coordonnées Portes Ouvertes | `+243 978461459, +243 992321607` et `porteouverte@gmail.com` (modifiables dans l'application) |

`adresse_ligne` est construite dans cet ordre : **numéro**, **avenue**
(préfixée « Av. » si elle ne porte pas déjà av./rue/bd/…), **point de
repère** ; les morceaux de l'éventuel texte libre qui ne répètent ni le n°,
ni l'avenue, ni le quartier, ni le repère, ni la ville sont ajoutés ; le
résultat est enfin dédoublonné (comparaison insensible à la casse).

Résultat pour Portes Ouvertes : `57, Av. Mwepu, bâtiment mulongo`.

### 2.2 Application

* `lib/models/etablissement.dart`
  * nouveau champ `adresseLigne` (issu du serveur) ;
  * `lignesAdresse` : rue = `adresseLigne` sinon `adresse`, morceaux répétés
    retirés ; puis la ville suivie du pays (`Lubumbashi-R.D.Congo`) ;
  * `telephones` / `ligneTelephone` : un ou plusieurs numéros séparés par
    `,` `/` `;` `|` ou « et », normalisés en `+243 …` et dédoublonnés ;
  * `Etablissement.pays = 'R.D.Congo'`.
* `lib/services/facture_vente_service.dart`
  * `enum FormatFacture { a4, a5 }` ;
  * classe `_Gabarit` : marges, logo, polices et largeurs de colonnes
    calculés pour chaque format ;
  * en-tête repensé pour la **colonne de gauche** : nom commercial en
    majuscules, `Tél : …`, `E-mail : …`, adresse (rue puis ville-pays),
    mentions légales ;
  * `imprimer(d, {format})`.
* `lib/widgets/actions_facture.dart` — le bouton **IMPRIMER (A4 ou A5)**
  ouvre un choix : *A4 — standard (21 × 29,7 cm)* ou *A5 — demi-page
  (14,8 × 21 cm, économique)*.
* `lib/pages/identite_etablissement_page.dart` — le champ téléphone accepte
  désormais `, / . ; -` (plusieurs numéros), et le champ adresse devient
  « Complément d'adresse (facultatif) » avec une aide expliquant de le
  laisser vide lorsque N°, Avenue et Point de repère sont remplis : c'est ce
  qui supprime définitivement les doublons.

## 3. Mode d'emploi

1. Supabase → **SQL Editor** → exécuter, dans l'ordre :
   `20260916000189_conversion_devise_produit.sql`,
   `20260916000190_ventes_flexibles_elfd_ranaken.sql`,
   `20260916000191_facture_adresse_propre.sql`.
2. Application → **Ventes** → ouvrir une facture → **IMPRIMER (A4 ou A5)** →
   choisir le format.
3. Pour modifier les coordonnées : **Paramètres → Identité de l'établissement**
   (téléphones séparés par une virgule, e-mail, N°, Avenue, Point de repère).

## 4. Vérifications

* `dart analyze lib test` : aucune erreur ni avertissement sur les fichiers
  touchés.
* `flutter test` : suite complète au vert (dont 26 tests de facture, avec
  adresse dédoublonnée, téléphones multiples et formats A4/A5).
* Migration 0191 : 13/13 instructions valides (parseur SQL + PL/pgSQL).
* Migration 0191 **exécutée pour de vrai** sur un PostgreSQL local avec le jeu
  de données réel de Portes Ouvertes : `adresse_ligne` = `57, Av. Mwepu,
  bâtiment mulongo`, `adresse` remise à `null`, téléphones et e-mail mis à
  jour, `etablissement_identite_enregistrer` fonctionnel, réexécution
  idempotente.
