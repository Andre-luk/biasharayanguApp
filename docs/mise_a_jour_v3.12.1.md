# Mise à jour v3.12.1 — notes pour les stores et les utilisateurs

**Date :** 18 décembre 2026
**Version :** 3.12.1 (build 68)

## En une phrase

Facture **imprimable en A5** (en plus du A4), **en-tête propre** avec
téléphone(s), e-mail et adresse **sans doublon**.

## Nouveautés et correctifs

### 🧾 Impression de la facture en A5
- Au moment d'imprimer / d'exporter une facture de vente, on choisit le
  **format** : **A4** (21 × 29,7 cm — standard) ou **A5** (14,8 × 21 cm —
  demi-page, économique : un seul feuillet par vente).
- Le A5 contient **toutes les informations** du A4 : en-tête de la boutique,
  coordonnées, parties (client / vendeur), lignes détaillées, cadeaux,
  récapitulatif TVA/remise, total et pied de page — avec des marges et des
  corps de texte adaptés pour rester lisible.

### 📍 En-tête de l'entreprise nettoyé
- Le **nom** de l'établissement s'affiche en haut à gauche, suivi des
  **téléphones** (tous, sur une seule ligne « Tél : +243 … / +243 … »),
  de l'**e-mail** et de l'**adresse** sur une seule ligne propre.
- L'**adresse n'est plus dupliquée** (avant : « 57, Av. Mwepu … 57, Av. Mwepu
  … ») : le numéro, l'avenue et le complément sont recollés et dédoublonnés.
- Les **numéros de téléphone** sont remis au format international
  (`0812345678` → `+243 812345678`) et acceptés en plusieurs exemplaires
  séparés par `,`, `;`, `/` ou `|`.
- La fiche « Identité de l'établissement » propose désormais un champ
  **Téléphone(s)** (multi-numéros) et un **Complément d'adresse** clairement
  distincts de l'adresse principale.
- Pays affiché : **R.D.Congo**, ajouté automatiquement s'il manque à la ville.

### 🗄️ Base de données (à exécuter dans Supabase → SQL Editor)
- `20260916000191_facture_adresse_propre.sql` — corrigé : la table `espaces`
  n'a pas de colonne `owner_id` (sélection par espace actif / UUID patron /
  entreprise). Ajoute `espaces.telephone`, nettoie les adresses dupliquées et
  met à jour les coordonnées de *Sté PORTES OUVERTES*.
- Rappel : `20260916000189_conversion_devise_produit.sql` (corrigée, paramètre
  `double precision`) et `20260916000190_ventes_flexibles_elfd_ranaken.sql`
  doivent également être exécutées si ce n'est pas déjà fait.

## Côté technique
- `FactureVenteService.construire(d, {format})` + classe interne `_Gabarit`
  (marges, tailles, colonnes selon A4/A5).
- `Etablissement.adresseLigne`, `lignesAdresse`, `telephones`, `ligneTelephone`
  (dédoublonnage + formatage).
- Tests : `test/facture_vente_test.dart` (A4/A5, adresse, téléphones
  multiples) ; garde-fou de version `test/version_test.dart`.
