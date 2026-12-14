# Correctif 190 — ventes flexibles : le montant discuté devient le montant retenu

## Le symptôme constaté

> « Il y a deux panneaux d'encaissement : pour biasharagroup@gmail.com il y a
> un champ de réduction, mais pour l'entreprise de jacquesumba@biashara.com il
> n'y a que "Montant reçu" — et dès que je saisis le montant donné au client,
> "Montant insuffisant : montant attendu" : la vente ne se valide pas, alors
> que le prix a été discuté. »

## Pourquoi deux panneaux différents

Il n'y a qu'**un seul écran d'encaissement** : il s'adapte aux réglages
« Ventes flexibles » (Module 25, table `parametres_vente`).

| Boutique | Ligne `parametres_vente` | Écran obtenu |
|---|---|---|
| Biashara Group (1398f76d) | existe, tout ouvert | champ **Réduction** + négociation + cadeaux |
| Ets Elfd Ranaken Auto Parps (e4ef4634) | **absente** | seulement **Montant reçu**, total imposé |

Tant qu'aucune ligne n'existe, **tout est désactivé** (c'est la règle écrite
dans la migration 0108) : le caissier ne peut pas retenir un prix inférieur au
catalogue, le serveur refuse la vente (`MONTANT_INSUFFISANT`).

## Ce qui a été corrigé

### 1. Serveur (migration `20260916000189_conversion_devise_produit.sql`, section 5)

**Le propriétaire n'a plus à s'autoriser lui-même.**

* `boutique_parametres_vente_lire` v2 : `peut_negocier`, `peut_reduire` et
  `peut_offrir` valent **vrai pour le propriétaire** même sans réglage
  enregistré (la liste des collaborateurs autorisés continue de le borner).
* `rpc_vente_valider` : les verrous `negociation_activee`, `reduction_activee`
  et `cadeaux_actifs` ne s'appliquent plus au propriétaire
  (`v_est_patron`). Ses **collaborateurs** restent soumis au réglage et à la
  liste blanche — c'est le contrôle anti-remise sauvage.

Cette moitié fonctionne **sans mise à jour de l'application** (elle est dans la
base).

### 2. Application (`lib/pages/encaissement_page.dart`)

* Le montant remis **inférieur au total** et la réduction autorisée :
  la validation `VALIDER LA VENTE` **retient exactement ce montant** (la
  différence devient la réduction), sans ressaisie.
* Un bouton explicite apparaît aussi : « Retenir 4 500 : réduction de 500 ».
* Réduction **désactivée** : plus de simple « montant insuffisant », mais un
  message qui explique, avec un raccourci **Paramètres → Ventes flexibles**
  pour le propriétaire (retour à la caisse = droits rechargés).
* Les libellés « Montant reçu » / « Réduction » suivent la devise de
  l'entreprise (CDF ou $) au lieu de « CDF » en dur.

### 3. Données de la boutique concernée (migration `20260916000190_…`)

Crée la ligne `parametres_vente` d'**Ets Elfd Ranaken Auto Parps** :

* négociation ouverte (10 % maximum — plafond ignoré pour le propriétaire) ;
* réduction sur le panier ouverte (10 % maximum, sans plafond fixe) ;
* cadeaux **désactivés** (le patron les active s'il le souhaite) ;
* listes d'autorisation = **le propriétaire seul** : ses collaborateurs
  (jamesumba@gmail.com) doivent être ajoutés par lui dans
  `Paramètres → Ventes flexibles`.

`on conflict (owner_id) do nothing` : un réglage déjà personnalisé dans
l'application n'est **jamais** écrasé.

## Ce qui ne change pas

* Un **collaborateur** ne peut toujours ni négocier, ni réduire, ni offrir
  tant que le propriétaire ne l'a pas autorisé.
* Les plafonds (%) et le seuil de validation du responsable restent
  appliqués aux collaborateurs.
* Le prix catalogue n'est jamais réécrit : seules la vente et la caisse
  portent le montant accordé.

## Validation

* Migrations : `20260916000189` → 23/23 instructions valides ;
  `20260916000190` → 3/3 (parseurs PostgreSQL + PL/pgSQL).
* `dart analyze` sur les fichiers touchés : 0 erreur, 0 avertissement.
* `flutter test test/ventes_flexibles_test.dart test/panier_vente_test.dart
  test/permission_test.dart` : 85 tests OK.
