# Correctif 188 — Faire fonctionner SerdiPay **sans contacter le fournisseur**

**Date :** 11 décembre 2026
**Portée :** migration **188**, fonctions `serdipay` (alias webhook) et `serdipay-webhook` (webhook + diagnostic).
**Statut :** code livré, **non déployé**.

---

## 1. Le problème

Le paiement est réellement encaissé chez SerdiPay, mais notre ligne reste
`en_attente`. Deux causes possibles, indistinguables sans observation :

- **A.** le webhook n’arrive pas (URL, réseau, ou SerdiPay n’en envoie pas) ;
- **B.** il arrive, mais notre vérification le refuse (schéma de signature
  inconnu, en-tête différent, corps re-sérialisé…).

Le contrat SerdiPay n’est pas documenté. On ne le devine pas : on **observe**
ce que leur serveur envoie réellement, puis on s’aligne dessus.

---

## 2. Ce qui a été ajouté

| Élément | Rôle |
|---|---|
| `serdipay/webhook` (alias) | L’URL **déjà déclarée chez SerdiPay** transmet la requête brute à `serdipay-webhook`. **Aucun changement d’URL à demander au fournisseur.** |
| `SERDIPAY_WEBHOOK_MODE=capture` | `serdipay-webhook` enregistre la notification brute et répond `200` **sans créditer**. |
| Table `serdipay_webhooks_bruts` | Captures temporaires, accessibles **uniquement** par `service_role`. |
| `serdipay-webhook` (routes `/captures`, `/signature`, `/statut`, `/replay`, `/purger`) | Outil protégé par `x-relais-token` : lister les captures, déduire le schéma de signature, sonder une route de statut, rejouer une capture, purger. |
| Mode `token` | Si SerdiPay n’utilise pas de HMAC mais un simple jeton partagé, le webhook sait le vérifier. |

> ⚠️ `serdipay` reste public (`verify_jwt = false`) **à cause de l’alias**.
> Les routes privées se protègent elles-mêmes : `/initier` et `/statut`
> vérifient le JWT ; `/diag-*` exigent `x-relais-token` (plus de valeur en
> dur). Aucun crédit n’est décidé par l’alias.

---

## 3. Procédure (aucun contact avec SerdiPay)

### 3.1 Déployer

1. Exécuter la migration **188** (après 186/187).
2. Créer le secret `SERDIPAY_RELAIS_TOKEN` (valeur neuve, à reporter dans
   `relais.php` ; l’ancienne `7ab3fb…` est compromise). Créer aussi, de
   préférence, un secret **distinct** `SERDIPAY_DIAG_TOKEN` pour l’outil de
   diagnostic (sinon `SERDIPAY_RELAIS_TOKEN` sert de repli).
3. Déployer :
   - `serdipay-webhook` (`verify_jwt = false`, code autonome) ;
   - `serdipay` (nouveau code, `verify_jwt = false`).
4. Régler **temporairement** :
   ```
   SERDIPAY_WEBHOOK_MODE=capture
   ```

### 3.2 Capturer une vraie notification

Faites un petit paiement réel (ou attendez le prochain). Le webhook est reçu à
l’URL **inchangée** `…/functions/v1/serdipay/webhook`, transmis à
`serdipay-webhook`, puis stocké.

### 3.3 Regarder ce qui est arrivé

```bash
BASE="https://pqzcliibocndiyqbyddr.supabase.co"
TOKEN="<SERDIPAY_RELAIS_TOKEN>"

curl -s -H "x-relais-token: $TOKEN" \
  "$BASE/functions/v1/serdipay-webhook/captures?limite=5"
```

**Deux cas.**

#### Cas A — des captures apparaissent

Le webhook arrive. On cherche le schéma de signature sur l’échantillon réel :

```bash
curl -s -X POST -H "x-relais-token: $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"id":"<id-de-capture>"}' \
  "$BASE/functions/v1/serdipay-webhook/signature"
```

La réponse contient `correspondances` et une `recommandation` du type :

```
SERDIPAY_WEBHOOK_MODE=hmac_sha256
SERDIPAY_WEBHOOK_HEADER=x-serdipay-signature
SERDIPAY_WEBHOOK_ENCODAGE=hex
```

ou, si c’est un simple jeton :

```
SERDIPAY_WEBHOOK_MODE=token
SERDIPAY_WEBHOOK_HEADER=<nom exact>
SERDIPAY_WEBHOOK_SECRET=<le jeton>
```

Appliquez ces secrets, **puis rejouez la capture** :

```bash
curl -s -X POST -H "x-relais-token: $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"id":"<id-de-capture>"}' \
  "$BASE/functions/v1/serdipay-webhook/replay"
```

Le rejeu passe par la **vérification normale** (aucun contournement). S’il
répond `ok:true`, l’abonnement est crédité et le paiement passe `paye`.

> Si la signature couvre un horodatage, la capture peut être trop ancienne :
> élargissez temporairement `SERDIPAY_WEBHOOK_TOLERANCE_SEC` (ex. `604800`)
> le temps du rejeu, puis remettez `300`.

#### Cas B — aucune capture

Le webhook n’arrive pas (ou pas à cette URL). On cherche une route de statut
avec une transaction **réellement payée** (sa `provider_reference` est dans
`paiements_serdipay`) :

```bash
curl -s -X POST -H "x-relais-token: $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"reference":"SD…"}' \
  "$BASE/functions/v1/serdipay-webhook/statut"
```

- Une sonde renvoie `ok:true` avec `statut / montant / devise` → recopiez son
  chemin dans `SERDIPAY_PATH_STATUT` (avec `{reference}`) et sa méthode dans
  `SERDIPAY_STATUT_METHOD`. La vérification serveur-à-serveur est alors
  active : `/statut` et le webhook peuvent confirmer sans signature.
- Aucune sonde ne répond → conservez `SERDIPAY_WEBHOOK_MODE=capture` le temps
  d’obtenir le contrat, et créditez les paiements déjà encaissés via
  `abonnement_crediter_paiement_serdipay(reference)` (après vérification dans
  le back-office SerdiPay).

### 3.4 Sortir du mode capture

Une fois le schéma appliqué (ou la route de statut configurée), remplacez :

```
SERDIPAY_WEBHOOK_MODE=capture
```

par le mode réel (`hmac_sha256` ou `token`). Le webhook crédite alors
normalement, **à l’URL d’origine**.

### 3.5 Purger les captures

```bash
curl -s -X POST -H "x-relais-token: $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jours":0}' \
  "$BASE/functions/v1/serdipay-webhook/purger"
```

Les corps contiennent des données de paiement : ne les laissez pas traîner.

---

## 4. Paiements déjà bloqués

Pour chaque `en_attente` avec une `provider_reference` :

1. vérifier dans le back-office SerdiPay que l’argent est encaissé ;
2. exécuter :
   ```sql
   select public.abonnement_crediter_paiement_serdipay('SER-…');
   ```
3. contrôler qu’une **seule** ligne d’historique a été créée et que
   l’échéance a avancé d’un seul cycle.

Ne créditez jamais une transaction sans référence fournisseur.

---

## 5. Sécurité

- La table de capture est invisible pour `anon`/`authenticated` ; seule la
  clé `service_role` y accède.
- Les routes de diagnostic de `serdipay-webhook` exigent `x-relais-token` ; sans ce secret, elles répondent `503`. Utilisez de préférence `SERDIPAY_DIAG_TOKEN`, distinct du jeton du relais.
- Aucun secret n’est renvoyé ni journalisé.
- `SERDIPAY_WEBHOOK_MODE=capture` **ne crédite rien** : il ne peut pas être
  exploité pour s’offrir un abonnement.
- Pensez à **révoquer** l’ancien jeton relais `7ab3fb…` (présent dans
  l’historique du dépôt) et à purger les captures.
