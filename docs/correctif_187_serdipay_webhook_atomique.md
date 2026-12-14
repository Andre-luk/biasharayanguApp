# Correctif 187 — Webhook SerdiPay : confirmation atomique et couverture des collaborateurs

**Date :** 11 décembre 2026
**Portée :** Edge Functions `serdipay` / `serdipay-webhook`, migration SQL **187**.
**Statut :** code prêt, **non déployé**. Aucune donnée de production n'a été
modifiée.

---

## 1. Symptôme constaté

Un paiement réellement encaissé par SerdiPay est resté `en_attente`, avec une
`provider_reference` présente, et l'abonnement a dû être crédité à la main.

Une `provider_reference` non nulle prouve que :

1. `POST /initier` a bien créé la ligne (`rpc_serdipay_ouvrir`) ;
2. SerdiPay a bien créé la transaction (`payment-merchant`) ;
3. `rpc_serdipay_definir_lien` a enregistré son identifiant.

Le maillon qui a échoué est donc **la confirmation** : webhook jamais reçu,
refusé, ignoré, ou refusé par la base. Voici les causes identifiées **dans le
code livré**.

---

## 2. Diagnostic

| # | Cause | Preuve dans le code | Effet |
|---|---|---|---|
| **A** | **Deux versions de `rpc_serdipay_ouvrir`** (5 et 6 arguments). L'Edge Function envoie toujours `p_montant`, donc PostgREST choisit la version de la migration **92**, qui n'ouvre pas le cycle suivant et accepte n'importe quelle avance. | `supabase/functions/serdipay/index.ts` (`p_montant: montantDemande`) + migrations 92 / 185 | Le correctif 185 était **contourné** : montant périmé ou partiel, puis `MONTANT_INCORRECT` à la confirmation. |
| **B** | **Régression du correctif 130** : la migration 185 choisit l'acteur `new_role = 'FINANCE_LAPERLE'` **sans** exiger l'ancien `role = 'admin'`, pourtant contrôlé par le moteur. | migration 185 §5 vs migration 130 | `ACCES_REFUSE` → transaction annulée → `en_attente` à chaque rejeu, **en silence**. |
| **C** | En cas de mauvais montant, la RPC faisait `update … statut='echoue'` **puis** `raise exception`. PostgreSQL annule l'`update`. | migration 185 §5 | Le refus **n'était jamais persisté** : la ligne restait `en_attente` indéfiniment. |
| **D** | **Aucune couverture collaborateur** n'était écrite à la confirmation. Depuis 186, l'échéance avance mais pas `collaborateur_couvertures`. | migration 185 §5 (aucune référence à `collaborateur_couvertures`) | Au cycle suivant, **tous** les collaborateurs seraient bloqués. |
| **E** | Le montant réellement reçu n'était pas conservé et la **devise n'était jamais comparée**. | table `paiements_serdipay` (pas de `montant_recu`) | Impossible de prouver un encaissement ou de détecter une devise erronée. |
| **F** | **Le format du webhook SerdiPay n'est documenté nulle part** dans le dépôt. La vérification HMAC actuelle est une **hypothèse** (en-tête `x-serdipay-signature`, HMAC du corps brut). | `docs/passerelle_serdipay.md` §2.4 : « à demander à SerdiPay » | Si SerdiPay signe autrement (horodatage, autre en-tête, pas de signature), **tous** les webhooks sont refusés en 401. |
| **G** | Aucun rappel : `SERDIPAY_PATH_STATUT` est vide (SerdiPay n'a pas fourni de route de statut) et `serdipay_a_verifier()` n'est pas planifié. | migration 185 §6 | Un webhook perdu n'est **jamais** rattrapé automatiquement. |
| **H** | **Sécurité** : toute la fonction `serdipay` était en `verify_jwt = false`, et `/diag-*` était protégé par un **jeton écrit en dur dans le dépôt**. La vérification de signature journalisait aussi des en-têtes et 600 caractères du corps. | `index.ts` (valeur `7ab3fb…`), `signatureValide` | N'importe qui lisant le dépôt pouvait appeler `/diag-paiement` (appels fournisseur avec nos identifiants) ; journaux contenant des données de paiement. |

---

## 3. ⚠️ Ce qu'il faut obtenir de SerdiPay (rien n'est deviné)

Le mécanisme ci-dessous **doit être fourni par écrit** par SerdiPay. Tant qu'il
manque, le nouveau webhook **refuse** les notifications (503) plutôt que de
créditer sur la foi du corps reçu :

1. **Signature des webhooks**
   - algorithme exact (HMAC-SHA256 ? autre ?) ;
   - **nom exact de l'en-tête** ;
   - encodage (hexadécimal / base64) et préfixe éventuel (`sha256=`) ;
   - la signature porte-t-elle sur le **corps brut**, ou sur
     `horodatage.corps` ? Y a-t-il un en-tête d'horodatage et une tolérance ?
   - secret utilisé (secret webhook dédié, ou mot de passe d'API ?).
2. **Route d'interrogation d'un paiement** (statut), si elle existe :
   - méthode (`GET`/`POST`), chemin, paramètre (id de transaction ?) ;
   - champs de la réponse : statut, montant, devise, identifiant.
3. **Payload de notification** : un exemple réel pour chaque statut
   (réussi, échoué, annulé, expiré), avec les **noms exacts** des champs
   (référence marchande, identifiant de transaction, montant, devise).
4. **Unité du montant** : francs entiers ? centimes ? frais inclus ou déduits ?
5. **Comportement en cas d'erreur** : SerdiPay rejoue-t-il sur `5xx` ? combien
   de fois ? avec quel délai ?

**Ce qui est déjà certain :** `merchantCode`, `api_id`, `api_password`,
`merchant_pin`, `clientPhone`, `telecom`, `amount`, `currency` pour
`payment-merchant` ; `email` + `password` pour `get-token` (docs §2.2-2.3).
Cela ne dit **rien** du webhook.

---

## 4. Fichiers modifiés / ajoutés

| Fichier | Rôle |
|---|---|
| `supabase/functions/serdipay-webhook/index.ts` | **Nouveau.** Seul point d'entrée public. Vérifie la signature **ou** le statut serveur-à-serveur, puis appelle la RPC. |
| `supabase/functions/serdipay-webhook/index.ts` | **Nouveau, autonome.** Jeton, appel fournisseur, extracteurs, signature configurable, vérification de statut, journalisation sans donnée sensible, capture/diagnostic (correctif 188). Aucun import local : collable dans le Dashboard. |
| `supabase/functions/serdipay/index.ts` | Le webhook est retiré du traitement direct et devient un **alias** vers `serdipay-webhook` (correctif 188 : l'URL déjà connue de SerdiPay reste valable). Plus de jeton de relais codé en dur. Plus de journalisation du corps. `/statut` transmet devise + `p_verifie_fournisseur`. |
| `supabase/config.toml` | `serdipay` → `verify_jwt = true` ; nouvelle `serdipay-webhook` → `verify_jwt = false`. |
| `supabase/migrations/20260916000187_serdipay_webhook_atomique.sql` | Colonnes d'instantané, `abonnement_collaborateurs_ids`, `rpc_serdipay_ouvrir` unique, `rpc_serdipay_confirmer` atomique + couverture. |
| `tools/tests/test_serdipay_187.sql` | Tests SQL (transaction + rollback) des 7 scénarios. |
| `tools/live/verifier_serdipay_webhook_187.sh` | Recette HTTP (sans crédit) : signature absente/fausse, ancienne URL, `/initier` sans jeton. |
| `docs/correctif_187_serdipay_webhook_atomique.md` | Ce document. |

---

## 5. Ce que fait la migration 187

### 5.1 Instantané à l'ouverture

`paiements_serdipay` gagne :

| Colonne | Sens |
|---|---|
| `montant_supplement` | part « collaborateurs » réellement facturée (0 = aucune) |
| `collaborateurs_inclus` | **identifiants** des collaborateurs facturés dans ce paiement |
| `montant_recu` | montant confirmé par SerdiPay (frais éventuels inclus) |
| `devise_recue` | devise confirmée, si le fournisseur la donne |
| `couverture_maj` | collaborateurs couverts + échéance appliquée |

La liste est produite par `abonnement_collaborateurs_ids()`, dont la règle est
**exactement** celle de `abonnement_collaborateurs_actifs()` (migration 145).
`_actifs()` devient le cardinal de cette liste : **on facture N, on couvre N**.

### 5.2 `rpc_serdipay_ouvrir` — une seule signature

L'ancienne version 5 arguments est supprimée. Il ne reste que
`(p_objet, p_objet_id, p_telephone, p_operateur, p_entreprise_id, p_montant)`,
avec :

- ouverture automatique du cycle au tarif courant si aucun solde (logique 185) ;
- avance partielle toujours plafonnée au solde ;
- instantané du supplément et des collaborateurs inclus.

### 5.3 `rpc_serdipay_confirmer` — atomique et idempotente

Ordre d'exécution, **dans une seule transaction** :

1. `select … for update` sur la ligne de paiement ;
2. `statut = 'paye'` → **`deja:true`**, aucun recrédit ;
3. un statut non payé est enregistré (aucun crédit) ; `echoue`/`annule` sont
   **terminaux** — un webhook ultérieur ne peut pas les transformer en `paye` ;
4. contrôle de la **référence fournisseur** enregistrée ;
5. montant : refus si **inférieur** ; le surplus (frais SerdiPay) est accepté
   et converti en jours ;
6. devise : refus si différente (quand le fournisseur la communique) ;
7. **les refus sont PERSISTÉS** (`statut='echoue'`, `motif_echec`) : plus de
   `raise` qui annule l'UPDATE ;
8. crédit par le moteur existant `rpc_abonnement_enregistrer_paiement`
   (aucune formule de cycle réécrite), avec l'acteur conforme au moteur
   (correctif 130 **conservé**) ;
9. **couverture** : les collaborateurs de l'instantané sont couverts jusqu'à
   la nouvelle échéance, **seulement si** :
   - le paiement est un abonnement ;
   - un supplément a été facturé ;
   - le cycle est **intégralement** réglé et l'échéance a avancé ;
   - chaque collaborateur est **encore facturable, rattaché et actif** ;
10. audit `SERDIPAY_PAYE` (référence, montants, supplément, nombre de
    collaborateurs couverts, échéance — **jamais** le téléphone).

> **Aucun prix n'est codé en dur** : tout passe par `abonnement_prix_base`,
> `abonnement_supplement_collaborateurs` et `abonnement_prix_collaborateur`.

---

## 6. Modèle de sécurité du nouveau webhook

| Contrôle | Comportement |
|---|---|
| Signature | vérifiée **si** `SERDIPAY_WEBHOOK_MODE=hmac_sha256` (en-tête, encodage et horodatage configurables). |
| Statut serveur-à-serveur | utilisé **si** `SERDIPAY_PATH_STATUT` est fourni ; les valeurs du **fournisseur** priment alors sur le corps reçu. L'identifiant interrogé est celui **enregistré en base**, jamais celui de l'appelant. |
| Aucune des deux | **503** `WEBHOOK_NON_VERIFIABLE` — aucun crédit. |
| Signature fausse | **401**, aucun crédit. |
| Référence inconnue | **200** `{ignore:true}` (pas de tempête de réessais). |
| Montant/Devise/Référence fournisseur | **422** (refus définitif, persisté si la ligne existe). |
| Erreur technique (base, fournisseur) | **503** → SerdiPay rejoue. |
| Succès | **200 seulement après le COMMIT** de la RPC. |
| Journalisation | référence interne, statut, code — **jamais** corps, en-tête, signature, téléphone ni montant. |

Secrets utilisés (aucune valeur par défaut dans le code) :

```
SERDIPAY_WEBHOOK_MODE=hmac_sha256          # seulement si documenté par SerdiPay
SERDIPAY_WEBHOOK_HEADER=x-serdipay-signature
SERDIPAY_WEBHOOK_ENCODAGE=hex|base64
SERDIPAY_WEBHOOK_SECRET=<secret fourni par SerdiPay>
# facultatif si SerdiPay signe « horodatage.corps » :
SERDIPAY_WEBHOOK_TIMESTAMP_HEADER=<en-tête>
SERDIPAY_WEBHOOK_TOLERANCE_SEC=300
# facultatif : vérification serveur-à-serveur
SERDIPAY_PATH_STATUT=/public-api/v1/merchant/payment-merchant/{reference}
SERDIPAY_STATUT_METHOD=GET
# obligatoire pour le relais à IP fixe (ancienne valeur révoquée)
SERDIPAY_RELAIS_TOKEN=<nouvelle valeur>
```

> 🔴 L'ancien jeton de relais `7ab3fb…` était **écrit dans le dépôt**. Il doit
> être **révoqué** côté relais (`relais.php`) puis recréé comme secret.

---

## 7. Tests

### 7.1 Déjà exécutés (sur le dépôt, sans déploiement)

| Vérification | Résultat |
|---|---|
| Syntaxe SQL + PL/pgSQL de la migration 187 (`tools/verifier_sql.js`, parseur PostgreSQL) | **29/29 instructions valides** |
| Syntaxe du script de test SQL | **4/4 instructions valides** |
| Compilation TypeScript des deux Edge Functions (esbuild) | **OK** (`serdipay` 33,3 ko ; `serdipay-webhook` 19,5 ko) |
| `bash -n` du script de recette | **OK** |

### 7.2 À exécuter sur un environnement de recette

1. Exécuter la migration **186**, puis la **187**.
2. Exécuter `tools/tests/test_serdipay_187.sql` **en entier** (le `rollback`
   final annule tout). Il vérifie :
   - paiement réussi → une seule prolongation, statut `ACTIF`, couverture des
     collaborateurs inclus ;
   - rejeu → `deja:true`, échéance inchangée ;
   - montant inférieur → `MONTANT_INCORRECT` **persisté**, aucune activation ;
   - devise différente → `DEVISE_INCORRECTE` **persisté**, aucune activation ;
   - paiement échoué → aucune activation ;
   - collaborateur désactivé → **non couvert**, et le supplément ne le compte
     plus ;
   - aucun collaborateur actif → supplément 0 et **aucune couverture**.

> **Deux prérequis du script** (ils ont produit `ENTREPRISE_REFUSEE` lors du
> premier essai) :
> 1. le **patron de test** doit porter l'entreprise dans
>    `utilisateurs.entreprise_id` — c'est ce que lit `mon_entreprise_id()` ;
> 2. `rpc_serdipay_confirmer` **emprunte l'identité du compte Finance**
>    (`set_config(..., true)`). Dans un même bloc `DO`, cette identité reste
>    active : le script **restaure la session du patron** avant chaque nouvelle
>    ouverture. En production, chaque RPC est une transaction distincte, donc
>    ce point ne concerne que le test.
3. Déployer `serdipay-webhook`, puis lancer
   `tools/live/verifier_serdipay_webhook_187.sh <URL>`.
4. Avec un vrai paiement de test : vérifier qu'un **seul** crédit est écrit
   dans `paiements_abonnements_laperle` et une seule avancée d'échéance.

---

## 8. Ordre de déploiement (à faire après validation explicite)

> ⚠️ Ne rien déployer sans accord. L'ordre évite une fenêtre où plus aucun
> webhook n'aboutit.

1. **Sauvegarde / fenêtre** : exécuter la migration **187** (après 186).
   Elle est idempotente et ne touche à aucune donnée existante.
2. **Secrets** : créer `SERDIPAY_RELAIS_TOKEN` (nouvelle valeur), puis, selon
   la documentation SerdiPay, `SERDIPAY_WEBHOOK_MODE` + en-tête + encodage et,
   si disponible, `SERDIPAY_PATH_STATUT`.
3. **Déployer `serdipay-webhook`** (`verify_jwt = false`). À ce stade, la
   fonction `serdipay` déployée reste **inchangée** : son ancien webhook
   continue de recevoir les notifications.
4. **Déclarer la nouvelle URL chez SerdiPay** :
   `https://pqzcliibocndiyqbyddr.supabase.co/functions/v1/serdipay-webhook`
   puis attendre sa confirmation.
5. **Déployer `serdipay`** avec `verify_jwt = true` (l'application envoie son
   JWT ; `/diag-*` exigent en plus `x-relais-token`). À partir de ce moment :
   - les **nouveaux** paiements portent la nouvelle URL de rappel
     (`construireCorpsInitier`) ;
   - l'ancienne URL `/serdipay/webhook` reste un **alias** : elle transmet la
     requête brute à `serdipay-webhook` (correctif 188). Aucune modification
     d’URL n’est nécessaire chez SerdiPay.
6. Vérifier avec le script de recette, puis avec un paiement de recette.

> ⚠️ **Transactions en vol** : avec le correctif 188, l'ancienne URL reste un
> alias fonctionnel, donc il n'y a plus de fenêtre de perte. Les paiements
> ouverts avant le déploiement sont traités par le même chemin.

**Retour arrière :** redéployer l'ancienne version de `serdipay` avec
`verify_jwt = false` et re-pointer l'URL chez SerdiPay. La migration 187 reste
compatible avec les anciennes routes (les colonnes ont des valeurs par défaut).

---

## 9. Vérifications après déploiement

```sql
-- Une seule version de chaque RPC
select p.proname, pg_get_function_identity_arguments(p.oid)
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in ('rpc_serdipay_ouvrir','rpc_serdipay_confirmer');

-- Paiements confirmés dont la couverture n'a pas été écrite (doit rester vide)
select s.reference, s.statut, s.montant_supplement, s.couverture_maj
  from public.paiements_serdipay s
 where s.montant_supplement > 0.009
   and s.statut = 'paye'
   and s.couverture_maj is null;

-- Paiements bloqués en attente (à recontrôler, PAS à créditer à l'aveugle)
select reference, entreprise_id, montant, devise, provider_reference, created_at
  from public.paiements_serdipay
 where statut = 'en_attente'
 order by created_at desc;
```

> Le rattrapage d'un paiement déjà encaissé reste **manuel et tracé** :
> `abonnement_crediter_paiement_serdipay(reference)` (migration 131), réservée à
> la plateforme et refusée pour une transaction sans référence fournisseur.

---

## 10. Point à trancher (hors périmètre de ce correctif)

La migration **145** exclut de la facturation tout compte dont l'**ancien rôle**
vaut `admin` — or un collaborateur créé par le patron reçoit souvent ce rôle
(`docs/mise_a_jour_v3.7.1.md` §1.3). La migration **186**, elle, le considère
facturable. Résultat : un collaborateur peut être « facturable » pour 186 mais
absent de la liste facturée par 145.

Le correctif 187 ne change **aucun prix** : il couvre exactement les
collaborateurs effectivement facturés. Aligner les deux règles (et donc les
prix) demande une décision produit explicite — à traiter dans un correctif
dédié.
