// ============================================================================
//  biashara_yangu — EDGE FUNCTION « serdipay-webhook » (AUTONOME)
//  ---------------------------------------------------------------------------
//  ⚠️ FICHIER 100 % AUTONOME : aucun import local, aucun dossier `_shared`.
//     Il se colle tel quel dans le Dashboard Supabase (une seule fonction).
//
//  RÔLES
//  -----
//    POST /              → reçoit la notification SerdiPay (vérifiée).
//    GET  /              → état (aucun secret).
//    GET  /captures      → captures brutes récentes (token).
//    POST /signature     → déduit le schéma HMAC d’un échantillon réel (token).
//    POST /statut        → sonde des routes de statut candidates (token).
//    POST /replay        → rejoue une capture via la vérification normale (token).
//    POST /purger        → supprime les captures (token).
//
//  MODES (`SERDIPAY_WEBHOOK_MODE`) :
//    • `capture`     : enregistre et répond 200 SANS créditer (diagnostic) ;
//    • `hmac_sha256` : vérifie `SERDIPAY_WEBHOOK_HEADER` (hex/base64) ;
//    • `token`       : compare l’en-tête au secret partagé ;
//    • vide          : vérifie via `SERDIPAY_PATH_STATUT` (serveur-à-serveur).
//  Sans aucun de ces moyens → 503, aucun crédit.
//
//  ⚠️ Aucun secret ni donnée sensible dans les logs.
// ============================================================================

import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2';

const FONCTION = 'serdipay-webhook';
const TAILLE_MAX_CORPS = 64 * 1024;
const DELAI_FOURNISSEUR_MS = 20_000;

// ---------------------------------------------------------------------------
// 1. ENVIRONNEMENT
// ---------------------------------------------------------------------------

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';

const SERDIPAY_BASE_URL = (Deno.env.get('SERDIPAY_BASE_URL') ??
  'https://serdipay.biasharagroup.com/api')
  .trim()
  .replace(/\/+$/, '');

const SERDIPAY_API_ID = (Deno.env.get('SERDIPAY_API_ID') ?? '').trim();
const SERDIPAY_API_KEY = (Deno.env.get('SERDIPAY_API_KEY') ?? '').trim();
const SERDIPAY_CLIENT_ID = (Deno.env.get('SERDIPAY_CLIENT_ID') ?? '').trim();
const SERDIPAY_CLIENT_SECRET =
  (Deno.env.get('SERDIPAY_CLIENT_SECRET') ?? '').trim();
const SERDIPAY_EMAIL = (Deno.env.get('SERDIPAY_EMAIL') ??
  Deno.env.get('SERDIPAY_USERNAME') ?? '').trim();
const SERDIPAY_PASSWORD = (Deno.env.get('SERDIPAY_PASSWORD') ?? '').trim();
const SERDIPAY_API_PASSWORD = (Deno.env.get('SERDIPAY_API_PASSWORD') ??
  Deno.env.get('SERDIPAY_PASSWORD') ?? '').trim();

const SERDIPAY_PATH_TOKEN = Deno.env.get('SERDIPAY_PATH_TOKEN') ??
  '/public-api/v1/merchant/get-token';
const SERDIPAY_PATH_STATUT =
  (Deno.env.get('SERDIPAY_PATH_STATUT') ?? '').trim();
const SERDIPAY_TOKEN_URL = (Deno.env.get('SERDIPAY_TOKEN_URL') ?? '').trim();
const SERDIPAY_RELAIS_TOKEN =
  (Deno.env.get('SERDIPAY_RELAIS_TOKEN') ?? '').trim();
const SERDIPAY_DIAG_TOKEN =
  (Deno.env.get('SERDIPAY_DIAG_TOKEN') ?? '').trim();

// ---------------------------------------------------------------------------
// 2. OUTILS
// ---------------------------------------------------------------------------

function json(corps: unknown, statut = 200): Response {
  return new Response(JSON.stringify(corps), {
    status: statut,
    headers: { 'Content-Type': 'application/json' },
  });
}

function erreur(code: string, message: string, statut = 400): Response {
  return json({ erreur: code, message }, statut);
}

function clientService(): SupabaseClient {
  return createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

/** Journalisation sans corps, sans en-tête, sans secret, sans téléphone. */
function journaliser(
  evenement: Record<string, string | number | boolean | null>,
): void {
  try {
    console.log(JSON.stringify({ fonction: FONCTION, ...evenement }));
  } catch {
    // La journalisation ne doit jamais faire échouer une requête.
  }
}

function egalConstant(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function cheminUtile(url: URL): string {
  let p = url.pathname;
  for (const m of [`/functions/v1/${FONCTION}`, `/${FONCTION}`]) {
    if (p.startsWith(m)) {
      p = p.slice(m.length);
      break;
    }
  }
  if (p === '') p = '/';
  if (p.length > 1 && p.endsWith('/')) p = p.slice(0, -1);
  return p;
}

async function lireCorps(req: Request): Promise<Record<string, unknown>> {
  try {
    const brut = (await req.text()).trim();
    if (brut.length === 0) return {};
    const lu = JSON.parse(brut);
    return (lu && typeof lu === 'object' && !Array.isArray(lu))
      ? lu as Record<string, unknown>
      : {};
  } catch {
    return {};
  }
}

// ---------------------------------------------------------------------------
// 3. LECTURE DU WEBHOOK
// ---------------------------------------------------------------------------

type StatutPaiement = 'paye' | 'echoue' | 'annule' | 'expire';

type InfosWebhook = {
  reference: string | null;
  providerReference: string | null;
  montant: number | null;
  devise: string | null;
  statut: StatutPaiement | null;
};

const STATUTS_PAYES = new Set([
  'success', 'successful', 'succeeded', 'paid', 'paye', 'payé',
  'paiement_reussi', 'completed', 'complete', 'approved', 'confirmed',
  'confirme', 'ok', 'done', '1', 'true',
]);

const STATUTS_ECHEC = new Set([
  'failed', 'failure', 'echec', 'échec', 'cancelled', 'canceled', 'annule',
  'annulé', 'expired', 'expire', 'expiré', 'rejected', 'refused', 'declined',
  'error', '0', 'false',
]);

function texte(v: unknown): string | null {
  if (typeof v === 'string' && v.trim().length > 0) return v.trim();
  if (typeof v === 'number' && Number.isFinite(v)) return String(v);
  return null;
}

function extraireWebhook(payload: unknown): InfosWebhook {
  const racine = (payload ?? {}) as Record<string, unknown>;
  const donnees = Array.isArray(racine.data) ? racine.data[0] : racine.data;
  const d = (donnees ?? racine.transaction ?? racine.payment ??
    racine) as Record<string, unknown>;

  const reference = texte(
    d.reference ?? d.external_reference ?? d.merchant_reference ??
      d.order_reference ?? racine.reference ?? d.reference_interne,
  );

  const providerReference = texte(
    d.transaction_id ?? d.transactionId ?? d.id ?? d.txid ??
      d.provider_reference ?? racine.transaction_id,
  );

  const montantBrut = d.amount ?? d.montant ?? d.montant_recu ??
    d.paid_amount ?? d.total ?? racine.amount;
  const montant = montantBrut === undefined || montantBrut === null
    ? null
    : Number(montantBrut);

  const devise = texte(
    d.currency ?? d.devise ?? d.monnaie ?? racine.currency ?? racine.devise,
  );

  const statutBrut = String(
    d.status ?? d.statut ?? d.state ?? racine.status ?? racine.statut ??
      racine.event ?? racine.event_type ?? racine.type ?? '',
  ).trim().toLowerCase();

  let statut: StatutPaiement | null = null;
  if (
    STATUTS_PAYES.has(statutBrut) || statutBrut.includes('success') ||
    statutBrut.includes('paid')
  ) {
    statut = 'paye';
  } else if (statutBrut.includes('cancel') || statutBrut.includes('annul')) {
    statut = 'annule';
  } else if (statutBrut.includes('expir')) {
    statut = 'expire';
  } else if (
    STATUTS_ECHEC.has(statutBrut) || statutBrut.includes('fail') ||
    statutBrut.includes('echec') || statutBrut.includes('échec') ||
    statutBrut.includes('reject') || statutBrut.includes('refus')
  ) {
    statut = 'echoue';
  }

  return {
    reference,
    providerReference,
    montant: Number.isFinite(montant as number) ? montant : null,
    devise,
    statut,
  };
}

async function referenceInterne(
  svc: SupabaseClient,
  infos: InfosWebhook,
): Promise<string | null> {
  if (infos.reference) return infos.reference;
  if (!infos.providerReference) return null;
  try {
    const { data } = await svc
      .from('paiements_serdipay')
      .select('reference')
      .eq('provider_reference', infos.providerReference)
      .maybeSingle();
    const ref = (data as Record<string, unknown> | null)?.reference;
    return ref ? String(ref) : null;
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// 4. FOURNISSEUR (jeton + appel + statut)
// ---------------------------------------------------------------------------

type Jeton = { valeur: string; expireLe: number };
let jetonEnCache: Jeton | null = null;

function identifiantsFournisseur(): boolean {
  return (SERDIPAY_EMAIL.length > 0 && SERDIPAY_PASSWORD.length > 0) ||
    SERDIPAY_API_KEY.length > 0 ||
    (SERDIPAY_CLIENT_ID.length > 0 && SERDIPAY_CLIENT_SECRET.length > 0);
}

async function jetonSerdipay(): Promise<Jeton> {
  if (jetonEnCache && jetonEnCache.expireLe > Date.now() + 2_000) {
    return jetonEnCache;
  }

  const url = SERDIPAY_TOKEN_URL ||
    `${SERDIPAY_BASE_URL}${SERDIPAY_PATH_TOKEN}`;

  let corps: string;
  let typeContenu: string;

  if (SERDIPAY_API_KEY.length === 0 && SERDIPAY_CLIENT_ID.length > 0) {
    typeContenu = 'application/x-www-form-urlencoded';
    corps = new URLSearchParams({
      grant_type: 'client_credentials',
      client_id: SERDIPAY_CLIENT_ID,
      client_secret: SERDIPAY_CLIENT_SECRET,
    }).toString();
  } else {
    typeContenu = 'application/json';
    corps = JSON.stringify({
      email: SERDIPAY_EMAIL,
      password: SERDIPAY_PASSWORD,
    });
  }

  const reponse = await fetch(url, {
    method: 'POST',
    headers: {
      'Content-Type': typeContenu,
      Accept: 'application/json',
      ...(SERDIPAY_RELAIS_TOKEN
        ? { 'x-relais-token': SERDIPAY_RELAIS_TOKEN }
        : {}),
    },
    body: corps,
    signal: AbortSignal.timeout(DELAI_FOURNISSEUR_MS),
  });

  const texteReponse = await reponse.text();

  if (!reponse.ok) {
    throw new Error(`SERDIPAY_AUTH_${reponse.status}`);
  }

  let data: Record<string, unknown> = {};
  try {
    data = JSON.parse(texteReponse) as Record<string, unknown>;
    if (data && typeof data === 'object' && data.data &&
      typeof data.data === 'object') {
      data = { ...(data.data as Record<string, unknown>), ...data };
    }
  } catch {
    const brut = texteReponse.trim().replace(/^["']|["']$/g, '');
    if (brut.length >= 16 && !brut.includes(' ')) {
      jetonEnCache = { valeur: brut, expireLe: Date.now() + 30 * 60_000 };
      return jetonEnCache;
    }
    throw new Error('SERDIPAY_AUTH_REPONSE_INVALIDE');
  }

  const jeton = String(
    data.token ?? data.access_token ?? data.accessToken ?? data.jwt ?? '',
  ).trim();
  if (!jeton) throw new Error('SERDIPAY_AUTH_SANS_JETON');

  const duree = Number(
    data.expires_in ?? data.expiresIn ?? data.expiration ?? 3600,
  );
  jetonEnCache = {
    valeur: jeton,
    expireLe: Date.now() +
      (Number.isFinite(duree) && duree > 60 ? duree : 3600) * 1000,
  };
  return jetonEnCache;
}

type ReponseFournisseur = {
  ok: boolean;
  statutHttp: number;
  texte: string;
  data: unknown;
};

async function appelFournisseur(
  chemin: string,
  methode: 'GET' | 'POST',
  corps?: unknown,
): Promise<ReponseFournisseur> {
  let derniere: ReponseFournisseur = {
    ok: false,
    statutHttp: 0,
    texte: '',
    data: null,
  };

  for (let essai = 0; essai < 2; essai++) {
    const { valeur } = await jetonSerdipay();

    const reponse = await fetch(`${SERDIPAY_BASE_URL}${chemin}`, {
      method: methode,
      headers: {
        Authorization: `Bearer ${valeur}`,
        Accept: 'application/json',
        ...(SERDIPAY_RELAIS_TOKEN
          ? { 'x-relais-token': SERDIPAY_RELAIS_TOKEN }
          : {}),
        ...(corps ? { 'Content-Type': 'application/json' } : {}),
      },
      body: corps ? JSON.stringify(corps) : undefined,
      signal: AbortSignal.timeout(DELAI_FOURNISSEUR_MS),
    });

    const texteReponse = await reponse.text();
    let data: unknown = null;
    try {
      data = texteReponse ? JSON.parse(texteReponse) : null;
    } catch {
      data = null;
    }

    derniere = {
      ok: reponse.ok,
      statutHttp: reponse.status,
      texte: texteReponse,
      data,
    };

    if (reponse.status === 401 && essai === 0) {
      jetonEnCache = null;
      continue;
    }
    break;
  }

  return derniere;
}

async function verifierStatutFournisseur(
  providerReference: string | null,
): Promise<{
  ok: boolean;
  motif: string;
  statut?: StatutPaiement | null;
  montant?: number | null;
  devise?: string | null;
  providerReference?: string | null;
}> {
  if (!SERDIPAY_PATH_STATUT) {
    return { ok: false, motif: 'ROUTE_NON_CONFIGUREE' };
  }
  if (!providerReference) {
    return { ok: false, motif: 'REFERENCE_FOURNISSEUR_ABSENTE' };
  }
  if (!identifiantsFournisseur()) {
    return { ok: false, motif: 'IDENTIFIANTS_ABSENTS' };
  }

  const methode =
    (Deno.env.get('SERDIPAY_STATUT_METHOD') ?? 'GET').trim().toUpperCase() ===
        'POST'
      ? 'POST'
      : 'GET';

  const chemin = SERDIPAY_PATH_STATUT.replace(
    '{reference}',
    encodeURIComponent(providerReference),
  );

  const reponse = await appelFournisseur(
    chemin,
    methode,
    methode === 'POST' ? { reference: providerReference } : undefined,
  );

  if (!reponse.ok) {
    return { ok: false, motif: `HTTP_${reponse.statutHttp}` };
  }

  const infos = extraireWebhook(reponse.data);
  return {
    ok: true,
    motif: 'OK',
    statut: infos.statut,
    montant: infos.montant,
    devise: infos.devise,
    providerReference: infos.providerReference ?? providerReference,
  };
}

// ---------------------------------------------------------------------------
// 5. SIGNATURE
// ---------------------------------------------------------------------------

type ResultatSignature = {
  configuree: boolean;
  valide: boolean;
  motif: string;
};

async function hmac(
  secret: string,
  corps: string,
): Promise<{ hex: string; base64: string }> {
  const cle = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign(
    'HMAC',
    cle,
    new TextEncoder().encode(corps),
  );
  const octets = new Uint8Array(signature);
  return {
    hex: Array.from(octets).map((b) => b.toString(16).padStart(2, '0')).join(''),
    base64: btoa(String.fromCharCode(...octets)),
  };
}

function modeWebhook(): string {
  return (Deno.env.get('SERDIPAY_WEBHOOK_MODE') ?? '').trim().toLowerCase();
}

function signatureConfiguree(): boolean {
  const mode = modeWebhook();
  return mode === 'hmac_sha256' || mode === 'token' || mode === 'legacy';
}

function modeCapture(): boolean {
  return modeWebhook() === 'capture';
}

function jetonPorteur(req: Request): string | null {
  const brut = req.headers.get('Authorization') ??
    req.headers.get('authorization');
  if (!brut) return null;
  const m = brut.match(/^Bearer\s+(.+)$/i);
  return m ? m[1].trim() : null;
}

/**
 * Mode `legacy` : reproduit EXACTEMENT la vérification de l'ancienne fonction
 * qui a crédité les paiements déjà passés. Utile tant que le schéma exact de
 * SerdiPay n'est pas documenté.
 */
async function verifierSignatureLegacy(
  req: Request,
  corpsBrut: string,
): Promise<ResultatSignature> {
  const secrets = [
    (Deno.env.get('SERDIPAY_WEBHOOK_SECRET') ?? '').trim(),
    SERDIPAY_API_PASSWORD,
  ].filter((s, i, t) => s.length > 0 && t.indexOf(s) === i);

  if (secrets.length === 0) {
    return { configuree: true, valide: false, motif: 'SECRET_ABSENT' };
  }

  const entetesSignature = [
    'x-serdipay-signature',
    'x-signature',
    'x-webhook-signature',
    'x-serdipay-webhook-signature',
  ];

  for (const secret of secrets) {
    const { hex, base64 } = await hmac(secret, corpsBrut);
    for (const nom of entetesSignature) {
      const valeur = req.headers.get(nom);
      if (!valeur) continue;
      const propre = valeur.trim().replace(/^sha256=/i, '').replace(/\s+/g, '');
      if (
        egalConstant(propre.toLowerCase(), hex.toLowerCase()) ||
        egalConstant(propre, base64)
      ) {
        return { configuree: true, valide: true, motif: 'OK' };
      }
    }
  }

  const jetons = [
    req.headers.get('x-serdipay-token'),
    req.headers.get('x-webhook-token'),
    jetonPorteur(req),
  ];
  for (const jeton of jetons) {
    if (!jeton) continue;
    for (const secret of secrets) {
      if (egalConstant(jeton.trim(), secret)) {
        return { configuree: true, valide: true, motif: 'OK' };
      }
    }
  }

  return { configuree: true, valide: false, motif: 'SIGNATURE_INVALIDE' };
}

async function verifierSignature(
  req: Request,
  corpsBrut: string,
): Promise<ResultatSignature> {
  const mode = modeWebhook();
  if (mode === 'legacy') {
    return await verifierSignatureLegacy(req, corpsBrut);
  }
  if (mode !== 'hmac_sha256' && mode !== 'token') {
    return { configuree: false, valide: false, motif: 'MODE_NON_CONFIGURE' };
  }

  const secret = (Deno.env.get('SERDIPAY_WEBHOOK_SECRET') ?? '').trim();
  if (!secret) {
    return { configuree: true, valide: false, motif: 'SECRET_ABSENT' };
  }

  const entete = (Deno.env.get('SERDIPAY_WEBHOOK_HEADER') ??
    'x-serdipay-signature').trim().toLowerCase();
  const recu = req.headers.get(entete);
  if (!recu) {
    return { configuree: true, valide: false, motif: 'ENTETE_ABSENT' };
  }

  if (mode === 'token') {
    const valide = egalConstant(recu.trim(), secret);
    return { configuree: true, valide, motif: valide ? 'OK' : 'SIGNATURE_INVALIDE' };
  }

  const encodage = (Deno.env.get('SERDIPAY_WEBHOOK_ENCODAGE') ?? 'hex')
    .trim().toLowerCase();

  let base = corpsBrut;
  const enteteHorodatage =
    (Deno.env.get('SERDIPAY_WEBHOOK_TIMESTAMP_HEADER') ?? '').trim().toLowerCase();
  if (enteteHorodatage) {
    const horodatage = req.headers.get(enteteHorodatage) ?? '';
    if (!horodatage) {
      return { configuree: true, valide: false, motif: 'HORODATAGE_ABSENT' };
    }
    const tolerance = Number(
      Deno.env.get('SERDIPAY_WEBHOOK_TOLERANCE_SEC') ?? 300,
    );
    const secondes = Number(horodatage);
    if (
      !Number.isFinite(secondes) ||
      Math.abs(Date.now() / 1000 - secondes) > tolerance
    ) {
      return { configuree: true, valide: false, motif: 'HORODATAGE_HORS_FENETRE' };
    }
    base = `${horodatage}.${corpsBrut}`;
  }

  const { hex, base64 } = await hmac(secret, base);
  const propre = recu.trim().replace(/^sha256=/i, '').replace(/\s+/g, '');
  const valide = encodage === 'base64'
    ? egalConstant(propre, base64)
    : egalConstant(propre.toLowerCase(), hex.toLowerCase());

  return { configuree: true, valide, motif: valide ? 'OK' : 'SIGNATURE_INVALIDE' };
}

// ---------------------------------------------------------------------------
// 6. CAPTURE
// ---------------------------------------------------------------------------

function entetesEnObjet(req: Request): Record<string, string> {
  const objet: Record<string, string> = {};
  req.headers.forEach((valeur, nom) => {
    objet[nom.toLowerCase()] = valeur;
  });
  return objet;
}

async function enregistrerCapture(
  svc: SupabaseClient,
  req: Request,
  corps: string,
): Promise<string | null> {
  const entetes = entetesEnObjet(req);
  const ipBrut = req.headers.get('x-forwarded-for') ??
    req.headers.get('cf-connecting-ip') ?? '';

  try {
    const { data, error } = await svc.rpc('serdipay_webhook_capturer', {
      p_url: req.url,
      p_methode: req.method,
      p_entetes: entetes,
      p_corps: corps,
      p_ip: ipBrut.split(',')[0].trim(),
    });
    if (error) {
      journaliser({ motif: 'CAPTURE_ECHEC', code: String(error.code ?? '') });
      return null;
    }
    return data ? String(data) : null;
  } catch {
    journaliser({ motif: 'CAPTURE_EXCEPTION' });
    return null;
  }
}

// ---------------------------------------------------------------------------
// 7. DIAGNOSTIC DE SIGNATURE
// ---------------------------------------------------------------------------

type CorrespondanceSignature = {
  entete: string;
  transformation: string;
  encodage: 'hex' | 'base64' | 'token';
  secret: string;
  enteteHorodatage: string | null;
};

async function diagnostiquerSignature(
  corps: string,
  entetes: Record<string, string>,
): Promise<{
  essais: number;
  entetesCandidats: string[];
  correspondances: CorrespondanceSignature[];
  recommandation: string;
}> {
  const secrets = [
    { label: 'WEBHOOK_SECRET', valeur: (Deno.env.get('SERDIPAY_WEBHOOK_SECRET') ?? '').trim() },
    { label: 'API_PASSWORD', valeur: SERDIPAY_API_PASSWORD },
    { label: 'PASSWORD', valeur: SERDIPAY_PASSWORD },
    { label: 'API_KEY', valeur: SERDIPAY_API_KEY },
  ].filter((s) => s.valeur.length > 0);

  const entetesHorodatage = [
    'x-serdipay-timestamp', 'x-timestamp', 'x-webhook-timestamp', 'timestamp',
  ].filter((nom) => {
    const v = entetes[nom];
    return typeof v === 'string' && v.trim().length > 0;
  });

  const transformations: {
    nom: string;
    valeur: string;
    enteteHorodatage: string | null;
  }[] = [
    { nom: 'corps', valeur: corps, enteteHorodatage: null },
    ...entetesHorodatage.flatMap((nom) => ([
      {
        nom: 'horodatage.corps',
        valeur: `${entetes[nom]}.${corps}`,
        enteteHorodatage: nom,
      },
      {
        nom: 'corps.horodatage',
        valeur: `${corps}${entetes[nom]}`,
        enteteHorodatage: nom,
      },
    ])),
  ];

  const candidats = Object.entries(entetes).filter(([nom, valeur]) =>
    /signature|sign|hmac|token|secret|x-serdipay/i.test(nom) &&
    typeof valeur === 'string' && valeur.trim().length >= 8
  );

  const correspondances: CorrespondanceSignature[] = [];
  let essais = 0;

  for (const secret of secrets) {
    for (const [nom, brut] of candidats) {
      const valeur = brut.trim().replace(/^sha256=/i, '').replace(/\s+/g, '');
      essais++;
      if (egalConstant(valeur, secret.valeur)) {
        correspondances.push({
          entete: nom,
          transformation: 'jeton simple',
          encodage: 'token',
          secret: secret.label,
          enteteHorodatage: null,
        });
      }
    }

    for (const transformation of transformations) {
      const { hex, base64 } = await hmac(secret.valeur, transformation.valeur);
      for (const [nom, brut] of candidats) {
        const valeur = brut.trim().replace(/^sha256=/i, '').replace(/\s+/g, '');
        essais++;
        if (egalConstant(valeur.toLowerCase(), hex.toLowerCase())) {
          correspondances.push({
            entete: nom,
            transformation: transformation.nom,
            encodage: 'hex',
            secret: secret.label,
            enteteHorodatage: transformation.enteteHorodatage,
          });
        } else if (egalConstant(valeur, base64)) {
          correspondances.push({
            entete: nom,
            transformation: transformation.nom,
            encodage: 'base64',
            secret: secret.label,
            enteteHorodatage: transformation.enteteHorodatage,
          });
        }
      }
    }
  }

  const premiere = correspondances[0];
  let recommandation: string;
  if (!premiere) {
    recommandation =
      'Aucune signature HMAC-SHA256 ni jeton simple reconnu. Vérifiez que le ' +
      'bon secret est présent dans Supabase, ou utilisez le diagnostic de statut.';
  } else if (premiere.encodage === 'token') {
    recommandation =
      `Jeton simple reconnu dans l'en-tête "${premiere.entete}" ` +
      `(secret ${premiere.secret}). Réglez SERDIPAY_WEBHOOK_MODE=token, ` +
      `SERDIPAY_WEBHOOK_HEADER=${premiere.entete} et ` +
      `SERDIPAY_WEBHOOK_SECRET=le jeton fourni, puis rejouez la capture.`;
  } else {
    recommandation =
      `Schéma reconnu : en-tête "${premiere.entete}", ${premiere.encodage}, ` +
      `secret ${premiere.secret}, portée ${premiere.transformation}. ` +
      `Réglez SERDIPAY_WEBHOOK_MODE=hmac_sha256, ` +
      `SERDIPAY_WEBHOOK_HEADER=${premiere.entete}, ` +
      `SERDIPAY_WEBHOOK_ENCODAGE=${premiere.encodage}` +
      (premiere.enteteHorodatage
        ? `, SERDIPAY_WEBHOOK_TIMESTAMP_HEADER=${premiere.enteteHorodatage}`
        : '') +
      ', puis rejouez la capture.';
  }

  return {
    essais,
    entetesCandidats: candidats.map(([nom]) => nom),
    correspondances,
    recommandation,
  };
}

// ---------------------------------------------------------------------------
// 8. SONDES DE STATUT
// ---------------------------------------------------------------------------

const PROBES_STATUT: { methode: 'GET' | 'POST'; chemin: string }[] = [
  { methode: 'GET', chemin: '/public-api/v1/merchant/payment-merchant/{reference}' },
  { methode: 'GET', chemin: '/public-api/v1/merchant/transaction/{reference}' },
  { methode: 'GET', chemin: '/public-api/v1/merchant/transactions/{reference}' },
  { methode: 'GET', chemin: '/public-api/v1/merchant/payment/{reference}' },
  { methode: 'GET', chemin: '/public-api/v1/merchant/payments/{reference}' },
  { methode: 'POST', chemin: '/public-api/v1/merchant/payment-merchant/status' },
  { methode: 'POST', chemin: '/public-api/v1/merchant/transaction/status' },
  { methode: 'POST', chemin: '/public-api/v1/merchant/payment-status' },
];

async function sonderStatut(reference: string): Promise<unknown[]> {
  const resultats: unknown[] = [];

  for (const sonde of PROBES_STATUT) {
    const chemin = sonde.chemin.replace(
      '{reference}',
      encodeURIComponent(reference),
    );

    let reponse: ReponseFournisseur;
    try {
      reponse = await appelFournisseur(
        chemin,
        sonde.methode,
        sonde.methode === 'POST'
          ? { transactionId: reference, reference }
          : undefined,
      );
    } catch {
      resultats.push({
        methode: sonde.methode,
        chemin,
        statutHttp: 0,
        ok: false,
      });
      continue;
    }

    const infos = extraireWebhook(reponse.data);
    let cles: string[] = [];
    if (Array.isArray(reponse.data)) {
      cles = ['[array]'];
    } else if (reponse.data && typeof reponse.data === 'object') {
      cles = Object.keys(reponse.data as Record<string, unknown>).slice(0, 20);
    }

    resultats.push({
      methode: sonde.methode,
      chemin,
      statutHttp: reponse.statutHttp,
      ok: reponse.ok,
      statut: infos.statut,
      montant: infos.montant,
      devise: infos.devise,
      referenceFournisseur: infos.providerReference,
      cles,
    });

    await new Promise((r) => setTimeout(r, 150));
  }

  return resultats;
}

// ---------------------------------------------------------------------------
// 9. TRAITEMENT DU WEBHOOK
// ---------------------------------------------------------------------------

const REFUS_DEFINITIFS = new Set([
  'MONTANT_INCORRECT',
  'DEVISE_INCORRECTE',
  'REFERENCE_FOURNISSEUR_DIFFERENTE',
  'MONTANT_NON_VERIFIABLE',
  'CREDIT_IMPOSSIBLE',
]);

async function traiterWebhook(req: Request): Promise<Response> {
  let brut: string;
  try {
    brut = await req.text();
  } catch {
    return erreur('CORPS_ILLISIBLE', 'Corps de requête illisible.', 400);
  }

  if (brut.length === 0) {
    return erreur('CORPS_VIDE', 'Corps JSON attendu.', 400);
  }
  if (brut.length > TAILLE_MAX_CORPS) {
    return erreur('CORPS_TROP_GRAND', 'Notification trop volumineuse.', 413);
  }

  let svc: SupabaseClient;
  try {
    svc = clientService();
  } catch {
    return erreur('CONFIGURATION_SERVEUR', 'Configuration serveur incomplète.', 503);
  }

  // Mode capture : enregistre et répond 200 SANS créditer.
  if (modeCapture()) {
    const captureId = await enregistrerCapture(svc, req, brut);
    journaliser({
      motif: captureId ? 'CAPTURE_ENREGISTREE' : 'CAPTURE_ECHEC',
      capture: captureId,
    });
    return json({
      ok: true,
      capture: true,
      id: captureId,
      message: 'Webhook capturé pour diagnostic. Aucun abonnement crédité.',
    });
  }

  const signature = await verifierSignature(req, brut);

  let payload: unknown;
  try {
    payload = JSON.parse(brut);
  } catch {
    return erreur('CORPS_INVALIDE', 'Corps JSON invalide.', 400);
  }

  const infos = extraireWebhook(payload);

  const cheminStatutConfigure = Boolean(SERDIPAY_PATH_STATUT);

  if (!signature.valide && !cheminStatutConfigure) {
    if (!signature.configuree) {
      journaliser({ motif: 'WEBHOOK_NON_VERIFIABLE' });
      return erreur(
        'WEBHOOK_NON_VERIFIABLE',
        'Aucune vérification disponible (signature non configurée et route ' +
          'de statut fournisseur absente) : notification refusée.',
        503,
      );
    }
    journaliser({ motif: 'SIGNATURE_INVALIDE', detail: signature.motif });
    return erreur(
      'SIGNATURE_INVALIDE',
      'Signature absente ou incorrecte : appel refusé.',
      401,
    );
  }

  const reference = await referenceInterne(svc, infos);
  if (!reference) {
    journaliser({ motif: 'REFERENCE_ABSENTE' });
    return json({ ok: true, ignore: true, motif: 'Référence interne absente.' });
  }

  let ligne: Record<string, unknown> | null = null;
  try {
    const { data } = await svc
      .from('paiements_serdipay')
      .select('reference, entreprise_id, montant, devise, statut, provider_reference, objet')
      .eq('reference', reference)
      .maybeSingle();
    ligne = (data as Record<string, unknown> | null) ?? null;
  } catch {
    journaliser({ reference, motif: 'LECTURE_BASE_IMPOSSIBLE' });
    return erreur(
      'ERREUR_TEMPORAIRE',
      'Lecture du paiement impossible : réessayez.',
      503,
    );
  }

  if (!ligne) {
    journaliser({ reference, motif: 'REFERENCE_INCONNUE' });
    return json({ ok: true, ignore: true, motif: 'Référence inconnue.' });
  }

  if (String(ligne.statut ?? '') === 'paye') {
    journaliser({ reference, motif: 'DEJA_TRAITE' });
    return json({ ok: true, deja: true, reference, statut: 'paye' });
  }

  const providerReferenceEnBase = String(
    (ligne.provider_reference as string | null) ?? '',
  ).trim();

  if (
    providerReferenceEnBase.length > 0 &&
    infos.providerReference &&
    providerReferenceEnBase !== infos.providerReference
  ) {
    journaliser({ reference, motif: 'REFERENCE_FOURNISSEUR_DIFFERENTE_IGNOREE' });
  }

  let statut = infos.statut;
  let montant = infos.montant;
  let devise = infos.devise;
  let providerReference = providerReferenceEnBase.length > 0
    ? providerReferenceEnBase
    : infos.providerReference;
  let verifieFournisseur = false;

  const statutServeurPossible = Boolean(SERDIPAY_PATH_STATUT) &&
    providerReferenceEnBase.length > 0;

  if (!signature.valide && !statutServeurPossible) {
    if (!signature.configuree) {
      journaliser({ reference, motif: 'WEBHOOK_NON_VERIFIABLE' });
      return erreur(
        'WEBHOOK_NON_VERIFIABLE',
        'Aucune vérification disponible pour ce paiement : notification refusée.',
        503,
      );
    }
    journaliser({
      reference,
      motif: 'SIGNATURE_INVALIDE',
      detail: signature.motif,
    });
    return erreur(
      'SIGNATURE_INVALIDE',
      'Signature absente ou incorrecte : appel refusé.',
      401,
    );
  }

  if (statutServeurPossible) {
    let verification;
    try {
      verification = await verifierStatutFournisseur(providerReferenceEnBase);
    } catch {
      journaliser({ reference, motif: 'STATUT_FOURNISSEUR_INJOIGNABLE' });
      return erreur(
        'FOURNISSEUR_INJOIGNABLE',
        'Impossible de vérifier le paiement chez SerdiPay : réessayez.',
        503,
      );
    }

    if (!verification.ok) {
      journaliser({
        reference,
        motif: 'STATUT_NON_VERIFIABLE',
        detail: verification.motif,
      });
      return erreur(
        'STATUT_NON_VERIFIABLE',
        'Le statut du paiement ne peut pas être vérifié chez SerdiPay.',
        503,
      );
    }

    verifieFournisseur = true;
    statut = verification.statut ?? null;
    montant = verification.montant ?? null;
    devise = verification.devise ?? null;
    providerReference = verification.providerReference ?? providerReferenceEnBase;
  }

  if (!statut) {
    journaliser({ reference, motif: 'STATUT_NON_RECONNU' });
    return json({
      ok: true,
      ignore: true,
      motif: 'Statut non reconnu : aucun crédit effectué.',
    });
  }

  if (statut === 'paye' && montant === null && !verifieFournisseur) {
    journaliser({ reference, motif: 'MONTANT_NON_VERIFIABLE' });
    return erreur(
      'MONTANT_NON_VERIFIABLE',
      'Notification de paiement sans montant et sans vérification serveur : ' +
        'aucun crédit. Le montant doit être fourni ou vérifié chez SerdiPay.',
      422,
    );
  }

  const { data, error } = await svc.rpc('rpc_serdipay_confirmer', {
    p_reference: reference,
    p_statut: statut,
    p_provider_reference: providerReference,
    p_montant_recu: montant,
    p_payload: payload,
    p_devise_recue: devise,
    p_verifie_fournisseur: verifieFournisseur,
    p_source: verifieFournisseur ? 'webhook+statut' : 'webhook+signature',
  });

  if (error) {
    const brutMessage = String(error.message ?? '');

    if (brutMessage.includes('REFERENCE_INCONNUE')) {
      journaliser({ reference, motif: 'REFERENCE_INCONNUE' });
      return json({ ok: true, ignore: true, motif: 'Référence inconnue.' });
    }

    if (brutMessage.includes('STATUT_INVALIDE')) {
      return erreur('STATUT_INVALIDE', 'Statut de paiement invalide.', 400);
    }

    journaliser({
      reference,
      motif: 'ERREUR_BASE',
      code: String(error.code ?? ''),
    });
    return erreur(
      'ERREUR_TEMPORAIRE',
      'La confirmation a échoué côté serveur : réessayez.',
      503,
    );
  }

  const resultat = (data ?? {}) as Record<string, unknown>;

  if (resultat.ok === false) {
    const code = String(resultat.code ?? 'REFUS');
    journaliser({ reference, motif: code });
    if (REFUS_DEFINITIFS.has(code)) {
      return json(resultat, 422);
    }
    return json(resultat, 200);
  }

  journaliser({
    reference,
    motif: resultat.deja === true ? 'DEJA_TRAITE' : 'PAYE',
  });
  return json(resultat, 200);
}

// ---------------------------------------------------------------------------
// 10. ROUTES DE DIAGNOSTIC (protégées par x-relais-token)
// ---------------------------------------------------------------------------

function jetonDiagAttendu(): string {
  return SERDIPAY_DIAG_TOKEN || SERDIPAY_RELAIS_TOKEN;
}

function jetonDiagValide(req: Request): boolean {
  const attendu = jetonDiagAttendu();
  if (attendu.length === 0) return false;
  const recu = (req.headers.get('x-relais-token') ?? '').trim();
  return recu.length > 0 && egalConstant(recu, attendu);
}

async function routesDiagnostic(
  req: Request,
  chemin: string,
  svc: SupabaseClient,
): Promise<Response> {
  if (jetonDiagAttendu().length === 0) {
    return erreur(
      'OUTIL_NON_CONFIGURE',
      'Définissez SERDIPAY_DIAG_TOKEN (ou SERDIPAY_RELAIS_TOKEN).',
      503,
    );
  }
  if (!jetonDiagValide(req)) {
    return erreur('ACCES_REFUSE', 'En-tête x-relais-token requis.', 403);
  }

  if (chemin === '/captures') {
    if (req.method !== 'GET') {
      return erreur('METHODE_REFUSEE', 'Utilisez GET.', 405);
    }
    const limite = Number(new URL(req.url).searchParams.get('limite') ?? 20);
    const { data, error } = await svc.rpc('serdipay_webhooks_recents', {
      p_limite: Number.isFinite(limite)
        ? Math.min(Math.max(limite, 1), 100)
        : 20,
    });
    if (error) {
      return erreur('ERREUR_BASE', String(error.message ?? '').slice(0, 300), 500);
    }
    return json({
      ok: true,
      avertissement:
        'Ces corps contiennent des données de paiement. Purgez-les après diagnostic.',
      captures: data ?? [],
    });
  }

  if (chemin === '/signature') {
    if (req.method !== 'POST') {
      return erreur('METHODE_REFUSEE', 'Utilisez POST.', 405);
    }
    const corps = await lireCorps(req);
    const id = String(corps.id ?? '').trim();
    if (!id) return erreur('ID_REQUIS', 'Indiquez { "id": "…" }.');

    const { data, error } = await svc
      .from('serdipay_webhooks_bruts')
      .select('id, recu_le, entetes, corps, url')
      .eq('id', id)
      .maybeSingle();

    if (error || !data) {
      return erreur('CAPTURE_INTROUVABLE', 'Capture inconnue.', 404);
    }

    const diagnostic = await diagnostiquerSignature(
      String(data.corps ?? ''),
      (data.entetes ?? {}) as Record<string, string>,
    );

    journaliser({
      motif: 'DIAGNOSTIC_SIGNATURE',
      capture: id,
      correspondances: diagnostic.correspondances.length,
    });

    return json({
      ok: true,
      capture: { id: data.id, recu_le: data.recu_le, url: data.url },
      ...diagnostic,
    });
  }

  if (chemin === '/statut') {
    if (req.method !== 'POST') {
      return erreur('METHODE_REFUSEE', 'Utilisez POST.', 405);
    }
    const corps = await lireCorps(req);
    const reference = String(corps.reference ?? '').trim();
    if (!reference) {
      return erreur(
        'REFERENCE_REQUISE',
        'Indiquez la provider_reference d’une transaction réellement payée.',
      );
    }

    const resultats = await sonderStatut(reference);
    const gagnante = (resultats as Record<string, unknown>[]).find((r) =>
      r.ok === true && r.statut !== null && r.statut !== undefined
    );

    journaliser({
      motif: 'DIAGNOSTIC_STATUT',
      reference,
      gagnante: gagnante ? String(gagnante.chemin ?? '') : '',
    });

    return json({
      ok: true,
      reference,
      conseil: gagnante
        ? `Route exploitable : ${gagnante.methode} ${gagnante.chemin}. ` +
          `Recopiez le chemin (avec {reference}) dans SERDIPAY_PATH_STATUT et ` +
          `la méthode dans SERDIPAY_STATUT_METHOD.`
        : 'Aucune sonde n’a renvoyé un statut exploitable. Vérifiez que la ' +
          'transaction est bien payée, ou utilisez la capture des webhooks.',
      resultats,
    });
  }

  if (chemin === '/replay') {
    if (req.method !== 'POST') {
      return erreur('METHODE_REFUSEE', 'Utilisez POST.', 405);
    }
    if (modeCapture()) {
      return erreur(
        'MODE_CAPTURE_ACTIF',
        'Désactivez SERDIPAY_WEBHOOK_MODE=capture avant de rejouer.',
        409,
      );
    }
    const corps = await lireCorps(req);
    const id = String(corps.id ?? '').trim();
    if (!id) return erreur('ID_REQUIS', 'Indiquez { "id": "…" }.');

    const { data, error } = await svc
      .from('serdipay_webhooks_bruts')
      .select('id, entetes, corps')
      .eq('id', id)
      .maybeSingle();

    if (error || !data) {
      return erreur('CAPTURE_INTROUVABLE', 'Capture inconnue.', 404);
    }

    const entetes = (data.entetes ?? {}) as Record<string, string>;
    const enTetesHttp = new Headers();
    for (const [nom, valeur] of Object.entries(entetes)) {
      if (['host', 'content-length', 'connection'].includes(nom.toLowerCase())) {
        continue;
      }
      try {
        enTetesHttp.set(nom, String(valeur));
      } catch {
        // ignoré
      }
    }

    // On repasse par le VRAI traitement : vérification normale, aucun bypass.
    const requete = new Request(
      `${SUPABASE_URL}/functions/v1/${FONCTION}`,
      {
        method: 'POST',
        headers: enTetesHttp,
        body: String(data.corps ?? ''),
      },
    );

    const reponse = await traiterWebhook(requete);
    if (reponse.status === 200) {
      await svc.rpc('serdipay_webhook_marquer', {
        p_id: id,
        p_note: 'rejoue depuis le diagnostic',
      });
    }
    journaliser({ motif: 'REJEU', capture: id, statutHttp: reponse.status });
    return reponse;
  }

  if (chemin === '/purger') {
    if (req.method !== 'POST') {
      return erreur('METHODE_REFUSEE', 'Utilisez POST.', 405);
    }
    const corps = await lireCorps(req);
    const jours = Number(corps.jours ?? 7);
    const { data, error } = await svc.rpc('serdipay_webhook_purger', {
      p_jours: Number.isFinite(jours) ? Math.max(0, jours) : 7,
    });
    if (error) {
      return erreur('ERREUR_BASE', String(error.message ?? '').slice(0, 300), 500);
    }
    return json({ ok: true, supprimees: data ?? 0 });
  }

  // Liste des paiements récents : utile quand on ne peut pas faire de nouveau
  // paiement de test.
  if (chemin === '/paiements') {
    if (req.method !== 'GET') {
      return erreur('METHODE_REFUSEE', 'Utilisez GET.', 405);
    }
    const limite = Number(new URL(req.url).searchParams.get('limite') ?? 20);
    const { data, error } = await svc
      .from('paiements_serdipay')
      .select('reference, entreprise_id, montant, devise, statut, provider_reference, paye_le, created_at')
      .order('created_at', { ascending: false })
      .limit(Number.isFinite(limite) ? Math.min(Math.max(limite, 1), 100) : 20);

    if (error) {
      return erreur('ERREUR_BASE', String(error.message ?? '').slice(0, 300), 500);
    }
    return json({ ok: true, paiements: data ?? [] });
  }

  // Vérifie une transaction DÉJÀ PAYÉE auprès du fournisseur et crédite
  // l'abonnement. Aucun nouveau paiement n'est créé.
  if (chemin === '/verifier') {
    if (req.method !== 'POST') {
      return erreur('METHODE_REFUSEE', 'Utilisez POST.', 405);
    }
    if (!SERDIPAY_PATH_STATUT) {
      return erreur(
        'ROUTE_STATUT_ABSENTE',
        'Configurez d’abord SERDIPAY_PATH_STATUT (voir POST /statut).',
        409,
      );
    }

    const corps = await lireCorps(req);
    const reference = String(corps.reference ?? '').trim();
    if (!reference) {
      return erreur('REFERENCE_REQUISE', 'Indiquez { "reference": "SER-…" }.');
    }

    const { data: ligne, error } = await svc
      .from('paiements_serdipay')
      .select('reference, montant, devise, statut, provider_reference, objet')
      .eq('reference', reference)
      .maybeSingle();

    if (error || !ligne) {
      return erreur('REFERENCE_INCONNUE', 'Paiement inconnu.', 404);
    }

    if (String(ligne.statut ?? '') === 'paye') {
      return json({ ok: true, deja: true, reference, statut: 'paye' });
    }

    const providerReference = String(
      (ligne.provider_reference as string | null) ?? '',
    ).trim();
    if (providerReference.length === 0) {
      return erreur(
        'TRANSACTION_NON_CHEZ_SERDIPAY',
        'Cette transaction n’a jamais reçu de référence fournisseur : ' +
          'aucun encaissement ne peut être vérifié.',
        422,
      );
    }

    const verification = await verifierStatutFournisseur(providerReference);
    if (!verification.ok) {
      return json(
        {
          ok: false,
          motif: verification.motif,
          reference,
          provider_reference: providerReference,
        },
        503,
      );
    }

    if (!verification.statut) {
      return json({
        ok: false,
        motif: 'STATUT_NON_RECONNU',
        reference,
        provider_reference: providerReference,
      });
    }

    if (verification.statut !== 'paye') {
      return json({
        ok: false,
        motif: `NON_PAYE_${verification.statut.toUpperCase()}`,
        reference,
        provider_reference: providerReference,
      });
    }

    const { data: confirmation, error: erreurConfirmation } = await svc.rpc(
      'rpc_serdipay_confirmer',
      {
        p_reference: reference,
        p_statut: 'paye',
        p_provider_reference: verification.providerReference ?? providerReference,
        p_montant_recu: verification.montant,
        p_payload: {
          source: 'diagnostic-statut',
          reference_fournisseur: providerReference,
        },
        p_devise_recue: verification.devise,
        p_verifie_fournisseur: true,
        p_source: 'diagnostic-statut',
      },
    );

    if (erreurConfirmation) {
      return erreur(
        'ERREUR_BASE',
        String(erreurConfirmation.message ?? '').slice(0, 300),
        503,
      );
    }

    journaliser({
      motif: 'VERIFICATION_STATUT',
      reference,
      dateExpiration: String((confirmation as Record<string, unknown> | null)
        ?.date_expiration ?? ''),
    });

    return json({ ok: true, confirmation }, 200);
  }

  return erreur(
    'ROUTE_INCONNUE',
    `Route inconnue « ${chemin} ». Attendu : /captures, /signature, /statut, ` +
      '/replay, /purger.',
    404,
  );
}

// ---------------------------------------------------------------------------
// 11. POINT D'ENTRÉE
// ---------------------------------------------------------------------------

Deno.serve(async (req: Request): Promise<Response> => {
  const chemin = cheminUtile(new URL(req.url));

  try {
    // Webhook (racine et /webhook).
    if (req.method === 'POST' && (chemin === '/' || chemin === '/webhook')) {
      return await traiterWebhook(req);
    }

    if (req.method === 'GET' && (chemin === '/' || chemin === '/ping')) {
      return json({
        ok: true,
        service: FONCTION,
        actif: true,
        mode: modeCapture()
          ? 'capture'
          : (modeWebhook() || 'aucune_verification'),
        signature: signatureConfiguree() ? 'configuree' : 'non_configuree',
        statutFournisseur: Boolean(SERDIPAY_PATH_STATUT),
        diagnostic: jetonDiagAttendu().length > 0,
      });
    }

    const routesDiag = [
      '/captures',
      '/signature',
      '/statut',
      '/replay',
      '/purger',
      '/paiements',
      '/verifier',
    ];
    if (routesDiag.includes(chemin)) {
      const svc = clientService();
      return await routesDiagnostic(req, chemin, svc);
    }

    return erreur(
      'ROUTE_INCONNUE',
      `Route inconnue « ${chemin} ». Attendu : / (webhook), /captures, ` +
        '/signature, /statut, /replay, /purger, /paiements, /verifier.',
      404,
    );
  } catch (e) {
    console.error(`[${FONCTION}] erreur non gérée :`, String(e));
    return erreur(
      'ERREUR_INTERNE',
      'Erreur interne du webhook de paiement.',
      500,
    );
  }
});
