# Mise à jour v3.11.0 — notes pour les stores et les utilisateurs

**Date :** 14 décembre 2026
**Version :** 3.11.0 (build 67)

## En une phrase

Ventes au **prix discuté**, articles **prixés en dollars**, abonnements et
paiements **SerdiPay** fiabilisés, équipe facturée correctement.

## Nouveautés et correctifs

### 💵 Un article peut être vendu au prix discuté
- Le **propriétaire** peut toujours négocier le prix d'une ligne, accorder une
  réduction sur le panier ou offrir un produit — même si aucun réglage
  « Ventes flexibles » n'a encore été enregistré.
- À l'encaissement, si le montant remis est **inférieur** au total, la
  différence devient la réduction : le montant discuté avec le client est
  **retenu**, plus de « montant insuffisant ».
- Les **collaborateurs** restent encadrés par les plafonds du patron
  (Paramètres → Ventes flexibles).

### 💱 La devise de l'article vaut aussi à la vente
- Un article prixé en **dollars** dans une boutique tenue en francs était
  enregistré « 2 » au lieu de 5 600 CDF : la facture, la caisse, le tableau de
  bord et les rapports sont désormais **convertis au taux du jour**.
- Le coût des marchandises est converti de la même façon : les **marges**
  redeviennent justes.
- Le prix catalogue reste celui que le commerçant a saisi.

### 💳 Paiements SerdiPay
- Confirmation **atomique et idempotente** des paiements (un encaissement
  réellement effectué ne reste plus `en_attente`).
- Diagnostic des webhooks **sans contacter le fournisseur** (capture des
  appels reçus, vérification de signature tolérante).
- Crédit proportionnel d'un paiement déjà débité (dossier Portes Ouvertes).

### 🔁 Abonnement
- Activation **100 % automatique** : paiement → crédit → jours, sans
  intervention manuelle ; le prix du cycle n'est plus recalculé sur un
  historique vide.

### 👥 Équipe
- Ajouter un collaborateur exige le **supplément** correspondant (2 500 CDF
  par mois restant) : plus d'ajout gratuit après un forfait de 6 mois.
- Isolation des ventes entre les entreprises d'un même patron.

### 🌍 Web
- L'application web est reconstruite à chaque publication et publiée sur la
  branche `gh-pages`.

## Migrations à exécuter (SQL Editor)

Dans l'ordre : `0184` → `0185` → `0186` → `0187` → `0188` → `0189` → `0190`.

> `0189` apporte aussi la règle « le patron peut toujours ajuster son prix » et
> `0190` ouvre les ventes flexibles d'**Ets Elfd Ranaken Auto Parps**.

## Rappel d'installation

- **Android** : `biashara-yangu.apk` (signé avec la clé officielle — la mise à
  jour s'installe par-dessus la version précédente).
- **Windows** : `biashara-yangu-setup.exe` (ou le zip).
- **Linux** : `biashara-yangu-linux.tar.gz` (extraire puis lancer
  `biashara_yangu`).
- **Web** : `biashara-yangu-web.zip` joint au release + site servi depuis
  `gh-pages`.
