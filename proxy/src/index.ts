/**
 * Contax enrichment proxy — a thin, stateless Cloudflare Worker in front of Exa people search.
 *
 * Why it exists: the iOS app has no backend, but an Exa API key compiled into an app can be
 * extracted. This Worker holds the key and only forwards requests that come from a genuine
 * Contax install (Apple DeviceCheck) with an active Premium subscription (signed App Store
 * transaction), with a per-device daily quota.
 *
 * It stores nothing about the people being searched: queries are forwarded and discarded.
 * The only state is a per-device counter in KV that expires after a day.
 */

export interface Env {
  EXA_API_KEY: string;
  QUOTA: KVNamespace;
  /** DeviceCheck key (.p8 contents), key ID and team ID from the Apple Developer portal. */
  DEVICECHECK_PRIVATE_KEY: string;
  DEVICECHECK_KEY_ID: string;
  APPLE_TEAM_ID: string;
  BUNDLE_ID: string; // app.contax.ios
  PREMIUM_PRODUCT_IDS: string; // comma-separated
  DAILY_LIMIT?: string; // default 40
  /** "development" uses Apple's DeviceCheck sandbox endpoint. */
  APPLE_ENV?: string;
  /** Allow simulator / DeviceCheck-less requests (never in production). */
  ALLOW_UNVERIFIED_DEVICES?: string;
  /** "false" skips the Premium check (pre-launch testing, before App Store products exist). DeviceCheck still applies;
   *  all such requests share one daily quota. Must be "true" in production. */
  PREMIUM_REQUIRED?: string;
}

type ErrorCode = "bad_request" | "device_check_failed" | "not_premium" | "quota_exceeded" | "upstream";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

const fail = (code: ErrorCode, message: string, status: number) => json({ error: message, code }, status);

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (request.method !== "POST" || url.pathname !== "/v1/people") {
      return fail("bad_request", "Not found", 404);
    }

    // 1. Validate the body: only a short free-text query and a small result count are accepted.
    let body: { query?: unknown; numResults?: unknown };
    try {
      body = await request.json();
    } catch {
      return fail("bad_request", "Invalid JSON", 400);
    }
    const query = typeof body.query === "string" ? body.query.trim() : "";
    if (query.length < 3 || query.length > 300) return fail("bad_request", "Query must be 3–300 characters", 400);
    const numResults = Math.min(Math.max(Number(body.numResults) || 5, 1), 10);

    // 2. Premium: verify the signed App Store transaction (JWS) the app sends.
    const jws = request.headers.get("x-app-transaction") ?? "";
    const premium: { ok: true; originalTransactionId: string } | { ok: false; reason: string } =
      env.PREMIUM_REQUIRED === "false" ? { ok: true, originalTransactionId: "prelaunch-testing" } : await verifyPremiumTransaction(jws, env);
    if (!premium.ok) return fail("not_premium", premium.reason, 402);

    // 3. Genuine device: Apple DeviceCheck.
    const deviceToken = request.headers.get("x-device-token") ?? "";
    const deviceOK =
      (env.ALLOW_UNVERIFIED_DEVICES === "true" && deviceToken === "simulator") ||
      (deviceToken.length > 0 && (await validateDeviceToken(deviceToken, env)));
    if (!deviceOK) return fail("device_check_failed", "Couldn't verify this device", 403);

    // 4. Quota per subscription (originalTransactionId survives reinstalls) per UTC day.
    const limit = Number(env.DAILY_LIMIT ?? "40");
    const day = new Date().toISOString().slice(0, 10);
    const key = `q:${premium.originalTransactionId}:${day}`;
    const used = Number((await env.QUOTA.get(key)) ?? "0");
    if (used >= limit) return fail("quota_exceeded", "Daily limit reached", 429);
    await env.QUOTA.put(key, String(used + 1), { expirationTtl: 60 * 60 * 26 });

    // 5. Forward to Exa with server-controlled parameters.
    const upstream = await fetch("https://api.exa.ai/search", {
      method: "POST",
      headers: { "content-type": "application/json", "x-api-key": env.EXA_API_KEY },
      body: JSON.stringify({
        query,
        category: "people",
        type: "auto",
        numResults,
        contents: { text: { maxCharacters: 4000 }, highlights: true },
      }),
    });
    if (!upstream.ok) return fail("upstream", `Search provider error (${upstream.status})`, 502);

    // Pass through only the fields the app uses.
    const data = (await upstream.json()) as { results?: Array<Record<string, unknown>> };
    const results = (data.results ?? []).map((r) => ({
      title: r.title ?? null,
      url: r.url ?? null,
      text: r.text ?? null,
      highlights: r.highlights ?? [],
      image: r.image ?? null,
    }));
    return json({ results, remainingToday: Math.max(0, limit - used - 1) });
  },
};

// MARK: - App Store transaction (JWS) verification

type PremiumResult = { ok: true; originalTransactionId: string } | { ok: false; reason: string };

/**
 * Verifies a StoreKit 2 JWS transaction: ES256 signature by the leaf certificate in `x5c`, the
 * chain up to Apple's root (issuer/subject checks + signatures), then bundle, product and expiry.
 */
async function verifyPremiumTransaction(jws: string, env: Env): Promise<PremiumResult> {
  const parts = jws.split(".");
  if (parts.length !== 3) return { ok: false, reason: "Missing subscription proof" };
  const [h, p, s] = parts;
  let header: { alg?: string; x5c?: string[] };
  let payload: {
    bundleId?: string;
    productId?: string;
    expiresDate?: number;
    revocationDate?: number;
    originalTransactionId?: string;
  };
  try {
    header = JSON.parse(b64urlDecodeText(h));
    payload = JSON.parse(b64urlDecodeText(p));
  } catch {
    return { ok: false, reason: "Malformed subscription proof" };
  }
  if (header.alg !== "ES256" || !header.x5c || header.x5c.length < 3) return { ok: false, reason: "Unexpected signature format" };

  const certs = header.x5c.map((c) => base64ToBytes(c));
  // Root must be Apple Root CA - G3 (pinned by SHA-256 fingerprint).
  const rootFingerprint = await sha256Hex(certs[certs.length - 1]);
  if (rootFingerprint !== APPLE_ROOT_CA_G3_SHA256) return { ok: false, reason: "Untrusted certificate chain" };
  // Each cert must be signed by the next one in the chain.
  for (let i = 0; i < certs.length - 1; i++) {
    if (!(await verifyCertSignature(certs[i], certs[i + 1]))) return { ok: false, reason: "Invalid certificate chain" };
  }
  // JWS signature by the leaf key.
  const leafKey = await importSpkiFromCert(certs[0]);
  const signed = new TextEncoder().encode(`${h}.${p}`);
  const sig = b64urlDecodeBytes(s);
  const valid = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, leafKey, sig, signed);
  if (!valid) return { ok: false, reason: "Invalid subscription signature" };

  const products = env.PREMIUM_PRODUCT_IDS.split(",").map((x) => x.trim());
  if (payload.bundleId !== env.BUNDLE_ID) return { ok: false, reason: "Wrong app" };
  if (!payload.productId || !products.includes(payload.productId)) return { ok: false, reason: "Not a Premium product" };
  if (payload.revocationDate) return { ok: false, reason: "Subscription revoked" };
  if (payload.expiresDate && payload.expiresDate < Date.now()) return { ok: false, reason: "Subscription expired" };
  if (!payload.originalTransactionId) return { ok: false, reason: "Missing transaction id" };
  return { ok: true, originalTransactionId: payload.originalTransactionId };
}

/** SHA-256 of Apple Root CA - G3 (DER), checked against https://www.apple.com/certificateauthority/AppleRootCA-G3.cer. */
const APPLE_ROOT_CA_G3_SHA256 = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179";

// MARK: - DeviceCheck

async function validateDeviceToken(deviceToken: string, env: Env): Promise<boolean> {
  const host = env.APPLE_ENV === "development" ? "api.development.devicecheck.apple.com" : "api.devicecheck.apple.com";
  const jwt = await makeAppleJWT(env);
  const res = await fetch(`https://${host}/v1/validate_device_token`, {
    method: "POST",
    headers: { authorization: `Bearer ${jwt}`, "content-type": "application/json" },
    body: JSON.stringify({ device_token: deviceToken, transaction_id: crypto.randomUUID(), timestamp: Date.now() }),
  });
  return res.status === 200;
}

async function makeAppleJWT(env: Env): Promise<string> {
  const header = { alg: "ES256", kid: env.DEVICECHECK_KEY_ID };
  const payload = { iss: env.APPLE_TEAM_ID, iat: Math.floor(Date.now() / 1000) };
  const enc = (o: object) => b64urlEncode(new TextEncoder().encode(JSON.stringify(o)));
  const signingInput = `${enc(header)}.${enc(payload)}`;
  const pem = env.DEVICECHECK_PRIVATE_KEY.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const key = await crypto.subtle.importKey("pkcs8", base64ToBytes(pem), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(signingInput));
  return `${signingInput}.${b64urlEncode(new Uint8Array(sig))}`;
}

// MARK: - Minimal X.509 helpers (DER)

/** Reads one DER TLV at `offset`; returns [start of value, length, end]. */
function tlv(der: Uint8Array, offset: number): { tag: number; start: number; len: number; end: number; headerStart: number } {
  const tag = der[offset];
  let len = der[offset + 1];
  let start = offset + 2;
  if (len & 0x80) {
    const n = len & 0x7f;
    len = 0;
    for (let i = 0; i < n; i++) len = (len << 8) | der[start + i];
    start += n;
  }
  return { tag, start, len, end: start + len, headerStart: offset };
}

/** Splits a certificate into tbsCertificate (raw bytes), signature (DER) and the SPKI. */
function parseCert(der: Uint8Array) {
  const cert = tlv(der, 0);
  const tbs = tlv(der, cert.start);
  const tbsBytes = der.slice(tbs.headerStart, tbs.end);
  const sigAlg = tlv(der, tbs.end);
  const sigBits = tlv(der, sigAlg.end); // BIT STRING, first byte = unused bits
  const signature = der.slice(sigBits.start + 1, sigBits.end);
  // Walk tbsCertificate fields to the SubjectPublicKeyInfo (7th element, after optional [0] version).
  let p = tbs.start;
  const fields: ReturnType<typeof tlv>[] = [];
  while (p < tbs.end) {
    const f = tlv(der, p);
    fields.push(f);
    p = f.end;
  }
  const offset = fields[0].tag === 0xa0 ? 1 : 0;
  const spkiField = fields[5 + offset];
  const spki = der.slice(spkiField.headerStart, spkiField.end);
  return { tbsBytes, signature, spki };
}

async function importSpkiFromCert(der: Uint8Array): Promise<CryptoKey> {
  const { spki } = parseCert(der);
  // Apple's StoreKit chain: P-256 leaf/intermediate, P-384 root.
  for (const curve of ["P-256", "P-384"]) {
    try {
      return await crypto.subtle.importKey("spki", spki, { name: "ECDSA", namedCurve: curve }, false, ["verify"]);
    } catch {
      /* try next */
    }
  }
  throw new Error("Unsupported key");
}

async function verifyCertSignature(child: Uint8Array, issuer: Uint8Array): Promise<boolean> {
  const { tbsBytes, signature } = parseCert(child);
  const key = await importSpkiFromCert(issuer);
  const raw = derEcdsaToRaw(signature, (key.algorithm as { namedCurve: string }).namedCurve === "P-384" ? 48 : 32);
  for (const hash of ["SHA-384", "SHA-256"]) {
    if (await crypto.subtle.verify({ name: "ECDSA", hash }, key, raw, tbsBytes)) return true;
  }
  return false;
}

/** X.509 ECDSA signatures are DER SEQUENCE{r,s}; WebCrypto wants raw r||s. */
function derEcdsaToRaw(der: Uint8Array, size: number): Uint8Array {
  const seq = tlv(der, 0);
  const r = tlv(der, seq.start);
  const s = tlv(der, r.end);
  const out = new Uint8Array(size * 2);
  const copy = (src: Uint8Array, at: number) => {
    const trimmed = src[0] === 0 ? src.slice(1) : src;
    out.set(trimmed.slice(-size), at + size - Math.min(size, trimmed.length));
  };
  copy(der.slice(r.start, r.end), 0);
  copy(der.slice(s.start, s.end), size);
  return out;
}

// MARK: - Encoding helpers

function base64ToBytes(b64: string): Uint8Array {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function b64urlDecodeBytes(s: string): Uint8Array {
  const b64 = s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4);
  return base64ToBytes(b64);
}

function b64urlDecodeText(s: string): string {
  return new TextDecoder().decode(b64urlDecodeBytes(s));
}

function b64urlEncode(bytes: Uint8Array): string {
  let bin = "";
  bytes.forEach((b) => (bin += String.fromCharCode(b)));
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
