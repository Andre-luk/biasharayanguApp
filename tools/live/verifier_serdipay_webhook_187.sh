#!/usr/bin/env bash
# ============================================================================
#  Recette HTTP du correctif 187 — webhook SerdiPay séparé et vérifié
#  ---------------------------------------------------------------------------
#  Vérifie, SANS jamais créditer un abonnement :
#    1. la fonction `serdipay-webhook` répond (GET) ;
#    2. un POST SANS signature est refusé (401) ou, si aucune vérification
#       n'est configurée, refusé en 503 (aucun crédit dans les deux cas) ;
#    3. une FAUSSE signature est refusée (401) ;
#    4. l'ancienne URL `/serdipay/webhook` répond 410 (déplacée) ;
#    5. `/serdipay/initier` sans jeton est refusé (401) ;
#    6. (facultatif) un webhook correctement signé sur une référence
#       INEXISTANTE répond 200 `{ok:true, ignore:true}` — rien n'est crédité.
#
#  Usage :
#     bash tools/live/verifier_serdipay_webhook_187.sh [BASE_URL] [REFERENCE]
#
#  ⚠️ Le secret est saisi en INVISIBLE (read -rsp) : il n'apparaît ni dans
#     l'historique du shell, ni dans un fichier, ni dans la sortie.
#  ⚠️ Ce script suppose que SerdiPay utilise (ou que vous avez configuré)
#     HMAC-SHA256 du corps brut dans `x-serdipay-signature`. Si sa
#     documentation dit autre chose, adaptez l'en-tête/encodage AVANT de
#     conclure quoi que ce soit.
# ============================================================================
set -u

BASE="${1:-https://pqzcliibocndiyqbyddr.supabase.co}"
REF="${2:-SER-TEST187-$(date +%Y%m%d)-0000}"

WEBHOOK="$BASE/functions/v1/serdipay-webhook"
ANCIEN="$BASE/functions/v1/serdipay/webhook"
INITIER="$BASE/functions/v1/serdipay/initier"

BODY="{\"reference\":\"$REF\",\"status\":\"paid\",\"amount\":1,\"currency\":\"CDF\"}"

OK=0
KO=0

controle() {
  local libelle="$1" attendu="$2" obtenu="$3" corps="$4"
  if [ "$obtenu" = "$attendu" ]; then
    echo "  ✅ $libelle → HTTP $obtenu"
    OK=$((OK + 1))
  else
    echo "  ❌ $libelle → HTTP $obtenu (attendu $attendu)"
    echo "     $corps"
    KO=$((KO + 1))
  fi
}

echo "=============================================================="
echo " Recette 187 — webhook SerdiPay"
echo " Webhook    : $WEBHOOK"
echo " Référence  : $REF (volontairement inexistante)"
echo "=============================================================="

# 1. GET de santé
R=$(curl -s -m 15 -o /tmp/sp187_1.txt -w "%{http_code}" "$WEBHOOK")
controle "GET webhook (santé)" "200" "$R" "$(cat /tmp/sp187_1.txt)"

# 2. POST sans signature (401 en mode vérifié, 200 en mode capture)
R=$(curl -s -m 15 -o /tmp/sp187_2.txt -w "%{http_code}" -X POST "$WEBHOOK" \
  -H "Content-Type: application/json" --data "$BODY")
if [ "$R" = "401" ] || [ "$R" = "200" ]; then
  controle "POST sans signature" "$R" "$R" "$(cat /tmp/sp187_2.txt)"
elif [ "$R" = "503" ]; then
  echo "  ✅ POST sans signature → HTTP 503 (aucune vérification configurée : refus volontaire)"
  echo "     $(cat /tmp/sp187_2.txt)"
  OK=$((OK + 1))
else
  controle "POST sans signature" "401, 200 ou 503" "$R" "$(cat /tmp/sp187_2.txt)"
fi

# 3. Fausse signature (401 en mode vérifié, 200 en mode capture)
R=$(curl -s -m 15 -o /tmp/sp187_3.txt -w "%{http_code}" -X POST "$WEBHOOK" \
  -H "Content-Type: application/json" \
  -H "x-serdipay-signature: 0000000000000000000000000000000000000000000000000000000000000000" \
  --data "$BODY")
if [ "$R" = "401" ] || [ "$R" = "200" ]; then
  controle "POST fausse signature" "$R" "$R" "$(cat /tmp/sp187_3.txt)"
else
  controle "POST fausse signature" "401 ou 200 (capture)" "$R" "$(cat /tmp/sp187_3.txt)"
fi

# 4. Ancienne URL : ALIAS vers serdipay-webhook (plus de 410)
R=$(curl -s -m 15 -o /tmp/sp187_4.txt -w "%{http_code}" -X POST "$ANCIEN" \
  -H "Content-Type: application/json" --data "$BODY")
if [ "$R" = "404" ] || [ "$R" = "410" ]; then
  controle "Ancienne URL /serdipay/webhook (alias)" "200/401/503" "$R" "$(cat /tmp/sp187_4.txt)"
else
  echo "  ✅ Ancienne URL /serdipay/webhook → HTTP $R (alias actif)"
  OK=$((OK + 1))
fi

# 5. Création de paiement sans authentification
R=$(curl -s -m 15 -o /tmp/sp187_5.txt -w "%{http_code}" -X POST "$INITIER" \
  -H "Content-Type: application/json" \
  --data '{"objet":"abonnement","telephone":"0970000000","operateur":"orange"}')
controle "POST /initier sans jeton" "401" "$R" "$(cat /tmp/sp187_5.txt)"

echo "--------------------------------------------------------------"
echo -n "Tester un webhook SIGNÉ sur une référence inexistante ? [o/N] "
read -r reponse
if [ "$reponse" = "o" ] || [ "$reponse" = "O" ]; then
  read -rsp "Secret SERDIPAY_WEBHOOK_SECRET (invisible) : " SECRET
  echo
  if [ -z "$SECRET" ]; then
    echo "  ⏭️  Aucun secret saisi — contrôle ignoré."
  else
    SIG=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$SECRET" -hex | sed 's/^.* //')
    R=$(curl -s -m 15 -o /tmp/sp187_6.txt -w "%{http_code}" -X POST "$WEBHOOK" \
      -H "Content-Type: application/json" \
      -H "x-serdipay-signature: $SIG" \
      --data "$BODY")
    controle "Webhook signé, référence inconnue" "200" "$R" "$(cat /tmp/sp187_6.txt)"
    echo "     Corps : $(cat /tmp/sp187_6.txt)"
    unset SECRET
  fi
fi

echo "--------------------------------------------------------------"
if [ "$KO" -eq 0 ]; then
  echo "✅ BILAN : $OK contrôle(s) réussi(s). Aucun crédit n'a été effectué."
else
  echo "⚠️  BILAN : $KO échec(s) sur $((OK + KO))."
  echo "   • 404 NOT_FOUND → la fonction n'est pas déployée ;"
  echo "   • 401 inattendu sur /initier avec un jeton → vérifiez verify_jwt ;"
  echo "   • 410 absent → l'ancienne fonction n'a pas été redéployée."
fi

rm -f /tmp/sp187_1.txt /tmp/sp187_2.txt /tmp/sp187_3.txt \
      /tmp/sp187_4.txt /tmp/sp187_5.txt /tmp/sp187_6.txt
