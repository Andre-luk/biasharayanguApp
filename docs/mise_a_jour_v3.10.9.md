# Mise à jour v3.10.9 (build 66)

**Correctif 181 — une vente de plusieurs articles reste une seule vente.**

## Le défaut constaté

> « Il a fait lui-même une vente de 3 articles qui coûte 2 500 FC, mais c'est
> seulement un seul article qui a été pris en compte (500 FC). Quand on veut
> une seule vente par article, ça passe ; quand on sélectionne plusieurs
> articles, c'est seulement le premier qui s'enregistre, les autres non :
> leurs quantités restent intactes. »

## La cause réelle

L'écran **« Nouvelle Vente »** (`lib/pages/new_sale_page.dart`) et l'écran
**Panier** ne faisaient pas la même chose :

| Écran | Ce qui partait au serveur |
|---|---|
| Panier (`VenteService.validerVente`) | **un seul appel** `rpc_vente_valider` avec **toutes** les lignes → 1 vente, 1 numéro, un `vente_uuid` commun |
| Nouvelle Vente (`_save`) | **une ligne locale par article**, puis la synchronisation envoyait **chaque ligne séparément** → 3 articles = 3 ventes distinctes |

Conséquences observées en boutique :

- un panier de 3 articles devenait **3 ventes séparées** (3 numéros
  `VTE-…`), donc des totaux faux dans le tableau de bord ;
- si la 2ᵉ ligne était refusée (stock serveur, prix, réseau), seule la
  première restait enregistrée — exactement « les autres quantités restent
  intactes » ;
- la facture portait un numéro calculé en local, différent du numéro de la
  vente réellement enregistrée.

**Preuve en base :** sur les 40 dernières lignes de vente des deux
entreprises testées, **aucune** vente multi-lignes (`vente_uuid` partagé)
n'existait — chaque vente ne contenait qu'un article.

## Ce qui change

1. **Nouvelle Vente passe par le même chemin que le Panier** :
   `VenteService.instance.validerVente(...)` → **un seul** `rpc_vente_valider`
   avec toutes les lignes du panier. C'est une transaction serveur :
   **toutes les lignes sont enregistrées, ou aucune**. Le stock est vérifié
   par le serveur article par article avant écriture.
2. **Un seul numéro / un seul `vente_uuid`** par vente : le tableau de bord,
   l'historique et les rapports comptent la vente une seule fois, avec tous
   ses articles.
3. **La facture utilise le numéro du serveur** (`VTE-AAAAMMJJ-NNNN`) et ses
   lignes exactes, avec négociation, réduction et cadeaux relus du serveur.
4. **Hors ligne : écriture atomique.** `VenteService._enregistrerVenteHorsLigne`
   regroupe désormais toutes les lignes dans **une seule transaction SQLite**
   (`insertMultipleVentesWithStockUpdate`) : un refus de stock sur le 2ᵉ
   article n'enregistre plus le 1ᵉʳ tout seul.
5. **Le format vendu est conservé hors ligne** (`conditionnement_id`,
   `quantite_vendue`) : une farde de 12 n'est plus rejouée au prix de
   l'unité × 12 avec un stock déduit en emballages.
6. **Codes de paiement traduits** (`cash` → `especes`, `m-pesa` →
   `mobile_money`, dette → `credit`) : les rapports par mode de paiement et
   le calcul du rendu restent justes.
7. En cas de refus, le panier **reste intact** et le message est explicite
   (stock, droits, abonnement) : le vendeur corrige et recommence, sans
   demi-vente.

## Vérifications

- `dart analyze` : aucune erreur.
- `flutter test` : suite complète verte, dont le nouveau
  `test/vente_multi_articles_test.dart` (3 articles = 3 lignes, total juste,
  carton + bouteilles du même article = 2 lignes, unités de base correctes).
- Contrôle serveur : après une vente multi-articles, les lignes partagent le
  même `vente_uuid` et un seul `numero_vente`.

## À faire côté serveur

Aucune nouvelle migration n'est nécessaire : `rpc_vente_valider` accepte déjà
plusieurs lignes (chemin utilisé par le Panier depuis le Module 8).

---

# 💾 Photos : 100 Ko maximum (plan gratuit Supabase)

Mesure réelle sur le compte de production : **97 photos = 23,4 Mo** dans le
bucket `articles` (moyenne 247 Ko, maximum 1 631 Ko), avec un **nouveau
fichier créé à chaque modification** — les anciennes photos restaient.

Détail complet : [`docs/photos_budget_100ko.md`](photos_budget_100ko.md).

- **Compression automatique** avant envoi : 900 px de grand côté + JPEG de
  qualité décroissante jusqu'à tenir dans **100 Ko** (`PhotoService`), dans un
  isolate pour ne pas figer l'écran.
- **Sélection déjà allégée** (`image_picker` : 1200 px, qualité 80).
- **Un seul fichier par article** (`<user>/article-42.jpg`, `upsert`) ;
  l'ancienne image est supprimée du bucket après l'enregistrement réussi.
- **« Ajouter produit »** envoie enfin une URL publique au lieu du chemin du
  téléphone (qui écrasait la photo existante).
- **Nouveau menu** : Articles → ⋮ → « Optimiser les photos » recompresse les
  photos déjà en ligne et libère l'espace (~15 Mo sur le compte mesuré).
- **Garde-fou serveur** : migration `20260916000183_photos_budget_100ko.sql`
  (buckets `articles` et `boutiques` plafonnés à 100 Ko) — **à exécuter**.

