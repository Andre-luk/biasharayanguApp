# Correctif 189 — la devise de l'article vaut aussi à la vente

## Le symptôme constaté

> « Un produit coûte 2 $ ; quand je le vends, la facture, le tableau de bord et
> le rapport affichent **2 CDF** au lieu du montant converti en francs. »

Vérifié en base le 14/12/2026 (entreprise *Biashara Group*, devise **CDF**) :

| Article | Devise | Prix saisi | Vente enregistrée |
|---|---|---|---|
| `Azur` (id 1039) | USD | 2,00 | `ventes.prix = 2` et `4` (2 × 2 $) |

Attendu : `5 600` et `11 200` (taux par défaut 2 800).

## Pourquoi

* Le **Module 29** a ajouté `produits.devise` : un article peut être prixé en
  dollars dans une boutique tenue en francs. Le prix catalogue reste **tel que
  le commerçant l'a saisi** (aucune conversion à l'enregistrement).
* L'**application** convertissait déjà (panier, écran de caisse, ticket) :
  c'est pour cela que le caissier voyait 5 600 CDF et rendait la monnaie
  correctement.
* Le **serveur** (`rpc_vente_valider`) relisait `produits.prix_vente` sans
  regarder `produits.devise` : il enregistrait `2` dans `ventes.prix`, puis
  `2` dans `caisse.montant_total`. La facture, le tableau de bord et les
  rapports se contentant d'additionner ces colonnes, tout affichait « 2 CDF ».

## Ce que fait la migration `20260916000189_conversion_devise_produit.sql`

1. **Deux helpers**
   * `devise_de_travail(espace)` — espace → entreprise → plateforme (miroir
     exact de `rpc_devise_etat` et de `DeviseService` côté Dart) ;
   * `montant_en_devise_entreprise(montant, devise_article, espace)` —
     conversion au taux du jour, francs arrondis à l'unité.
2. **`rpc_vente_valider`** — le prix unitaire (et celui de l'emballage) est
   converti **avant** le calcul du total, de la négociation et des cadeaux.
   `ventes.prix`, `ventes.prix_catalogue`, `caisse.montant_total`, les dettes
   créées par une vente à crédit et la réponse envoyée à l'application sont
   donc dans la devise de l'entreprise. La tolérance de comparaison
   « prix négocié = prix catalogue » s'adapte à la devise (1 franc, ou
   un demi-centime en dollars) pour ne pas créer de fausse négociation quand
   le téléphone a chargé un taux légèrement différent.
3. **`rpc_commande_ligne_ajouter`** (restaurant) — même conversion, pour que
   l'addition d'une table soit juste.
4. **Coût des marchandises** — `produits.prix_achat` est saisi dans la devise
   de l'article : il est converti partout où la marge est calculée
   (`finance_stats_periode`, `rpc_finance_tableau_bord`, `rpc_finance_rapport`,
   `rpc_rapport_entreprise`, `analyse_lignes_ventes`). Sans cela, la marge
   d'un article en dollars serait 2 800 fois trop belle. Le rapport « État du
   stock » affiche aussi les prix et la valeur du stock dans la devise de
   l'entreprise.

## Ce qui ne change pas

* Le **prix catalogue** (`produits.prix_vente`, `produits.prix_achat`) reste
  celui que le commerçant a saisi, dans la devise de l'article : le catalogue,
  l'étiquette QR et la fiche article continuent d'afficher « 2 $ ≈ 5 600 CDF ».
* **Aucune donnée existante n'est réécrite.** Les ventes déjà enregistrées
  gardent leurs montants.
* Les montants de la **plateforme** (abonnements, quotas IA) restent en CDF.

## Réparer les ventes déjà saisies (optionnel)

Le fichier de migration se termine par un bloc **commenté** qui remet les
ventes passées dans la devise de l'entreprise (taux actuel). À n'exécuter que
si le commerce a réellement vendu des articles en dollars avant le correctif.

## Côté application

`StockCalculs.valeurAchat` accepte désormais un convertisseur optionnel :
l'écran **Stock → Valeur stock** additionne des prix d'achat ramenés dans la
devise de l'entreprise (`lib/pages/stock_gestion_page.dart`). Le tableau de
bord, la facture et les rapports, eux, n'avaient besoin d'aucun changement :
ils lisent les montants calculés par le serveur.

## Validation

* Migration : `19/19` instructions valides (parseurs PostgreSQL + PL/pgSQL).
* `dart analyze` sur les fichiers touchés : aucune remarque.
* `flutter test test/stock_test.dart test/panier_vente_test.dart` : 64 tests OK
  (dont un nouveau cas « 2 $ l'unité → 56 000 CDF pour 10 unités »).
