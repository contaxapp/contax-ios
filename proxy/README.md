# Contax enrichment proxy

A ~250-line, stateless Cloudflare Worker that lets the Contax app use Exa people search without shipping the Exa API key inside the app.

**Each request is checked for:**
1. **A valid body:** a 3–300 character query, at most 10 results. Category and content options are fixed on the server.
2. **Premium:** the app sends its StoreKit 2 signed transaction. The Worker checks the ES256 signature and the certificate chain up to Apple Root CA G3 (pinned by fingerprint), then the bundle ID, product, expiry and revocation.
3. **A genuine device:** Apple DeviceCheck's `validate_device_token`.
4. **Quota:** 40 lookups a day per subscription by default, keyed on `originalTransactionId`, so reinstalling doesn't reset it.

Requests are forwarded to `https://api.exa.ai/search` with `category: "people"`. Only `title`, `url`, `text`, `highlights` and `image` are returned. Nothing about the people being searched is stored.

## Deploy

```bash
npm install
npx wrangler kv namespace create QUOTA        # paste the id into wrangler.toml
npx wrangler secret put EXA_API_KEY
npx wrangler secret put DEVICECHECK_PRIVATE_KEY   # contents of the .p8 key from developer.apple.com (Keys → DeviceCheck)
npx wrangler secret put DEVICECHECK_KEY_ID
npx wrangler secret put APPLE_TEAM_ID             # 53V77FW565
npx wrangler deploy
```

For local testing with the simulator, set `ALLOW_UNVERIFIED_DEVICES = "true"` and `APPLE_ENV = "development"` in a dev environment only.

## Errors (JSON `{ error, code }`)

| HTTP | code | Meaning |
|---|---|---|
| 400 | bad_request | Invalid body |
| 402 | not_premium | Missing, invalid or expired subscription proof |
| 403 | device_check_failed | DeviceCheck failed |
| 429 | quota_exceeded | Daily limit reached |
| 502 | upstream | Exa error |
