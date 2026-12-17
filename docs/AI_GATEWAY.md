# AI gateway: New API at `ai-gateway.{BASE_DOMAIN}`

One door to Coral's models, and the place where a member makes a key for an app they run.

**Status:** deployed 2026-11-30, with the speech route. Not yet checked live: a member's sign-in, the
zero-balance and slow-first-byte checks below.
- `services/new-api/` and `setup.sh`'s New API step are on the `claude/ai-gateway` branch.
- A spike on 2026-11-29 tested everything below marked *verified*. It ran New API on Dustin's Mac
  against a recording stub and LocalAI, with a temporary Pocket ID client deleted afterwards. Its
  harness and results are kept outside this repo.
- `setup.sh`'s step was then run twice against a fresh New API, with a stand-in for oMLX. The first
  run claimed it and applied everything; the second changed nothing. A member with no balance got
  past the quota check.

**Agreed with Dustin, 2026-11-29:**
- New API fronts chat as well as speech;
- the name `ai-gateway.{BASE_DOMAIN}`;
- a credential belongs to a *member*: they make it under their own Coral account and hand it to an
  app they run. It is never an account for the app;
- Open WebUI reaches the models through the gateway too, for chat, dictation and reading aloud (see
  [Open WebUI](#open-webui)).

---

## What and why

Coral serves a chat model (oMLX on the Mac mini, see [MAC_MINI.md](MAC_MINI.md)) and, once it's
built, speech (`verbatim` on the NUC, see [SPEECH.md](SPEECH.md)). Both are model servers
of the usual kind: they accept **one fixed key** and expect something in front to issue keys to
people. Until now Open WebUI has played that part for chat, so Perennial holds an **Open WebUI
admin key**. That key can read every member's chats and install server-side code.

[New API](https://github.com/QuantumNous/new-api) (`QuantumNous/new-api`, AGPL-3.0) is a
purpose-built gateway:

- Members sign in with Pocket ID and create their own keys in its console.
- It routes each request to the model server that serves the model named in it.
- It speaks OpenAI's routes, including `/v1/audio/transcriptions` and the `/v1/realtime`
  WebSocket.

It's Go with SQLite, one container.

**What it is not, here:** a billing system. New API is built for reselling access, with balances,
prices and top-ups. Coral switches all of that off (see [Settings](#settings-learned-in-the-spike)).

### Callers

| Caller | Key | Reaches |
| --- | --- | --- |
| Perennial's model-relay | Dustin's own key, made in the console | chat and speech, at `https://ai-gateway.{BASE_DOMAIN}/v1` |
| Any member's own app | that member's key | the same |
| Open WebUI | two keys owned by the gateway's admin account, `open-webui` (speech models only) and `open-webui-chat` (the mini's models only) | dictation, reading aloud and chat, at `http://new-api:3000/v1` on the internal network |

Browsers reach only the console, for signing in and managing keys.

---

## Sign-in: Pocket ID

*Verified 2026-11-29.* Dustin signed in with his passkey through a temporary client:

- The first sign-in **created the account**: username `dustindoan` and display name "Dustin Doan",
  both from Pocket ID.
- It is an ordinary user with **no password** and a balance of 0.
- That account made a key in the console, and the key listed the models.

- **The Pocket ID client** is declared like the others, in
  `services/pocket-id/clients/new-api.client`:
  - `CALLBACK_URLS=https://ai-gateway.${BASE_DOMAIN}/oauth/oidc`
  - `ALLOWED_GROUPS=members`, `GROUP_RESTRICTED=true`
  - `PKCE=false` (as tested)

  Pocket ID enforces the group, so New API never sees a non-member.
- **New API keeps its OIDC settings in its database, not in `.env`.**
  - `setup.sh` creates the client and writes its id and secret into `services/new-api/.env`, as for
    every client.
  - After the stack is up, it copies them into New API's `oidc.*` settings through the admin API.
- **The callback comes from New API's `ServerAddress` setting:** `{ServerAddress}/oauth/oidc`.
  It must be set to `https://ai-gateway.{BASE_DOMAIN}`. Its default is `http://localhost:3000`,
  which is what the spike used.
- **Passwords:**
  - Password sign-up is off.
  - Password *login* stays on, because the root account is the only one with a password. Members
    created through Pocket ID have none.
  - Root's password stays in `services/new-api/.env`. Root should also add New API's own passkey
    or 2FA (not tested).

---

## Settings learned in the spike

| Setting | Value | Why |
| --- | --- | --- |
| `SelfUseModeEnabled` (first-run setup) | `true` | Accepts models that have no price set |
| `ModelPrice` | every Coral model at `0` | Makes them free |
| `quota_setting.enable_free_model_pre_consume` | `false` | **Without this, a member with a balance of 0 is refused even a free model** (`insufficient_user_quota`). The default is `true`. *Verified:* with this off and prices at 0, a zero-balance member's chat, whole clip and live session all worked, and their balance stayed at 0. Setting `ModelRatio` to 0 was not needed. |
| `RegisterEnabled` / `PasswordRegisterEnabled` | `true` / `false` | First sign-in through Pocket ID creates the account; nobody can sign up with a password |
| `oidc.enabled`, `oidc.client_id`, `oidc.client_secret`, `oidc.well_known`, `oidc.authorization_endpoint`, `oidc.token_endpoint`, `oidc.user_info_endpoint` | Pocket ID's discovery values | Sign-in |
| `ServerAddress` | `https://ai-gateway.{BASE_DOMAIN}` | Builds the OIDC callback |
| env `SESSION_COOKIE_SECURE` | `true` | The console is served over HTTPS (from New API's docs; not tested) |
| env `ERROR_LOG_ENABLED` | `false` (the default) | Not tested for content; leave it off |
| env `TRUSTED_PROXIES` | the default | See [How it is deployed](#how-it-is-deployed) |
| env `STREAMING_TIMEOUT` | `1800` | **The default, 300 s, can cut a cold read.** It's an idle timer, restarted by each chunk, and the mini sends nothing until it has read the whole prompt, at about 100 tokens a second. Perennial's agents open with about 3,600 tokens (half a minute), but a conversation read cold after it has grown is longer: Perennial's spike saw one reach 26,600 tokens after 18 turns, about 4 to 5 minutes. Perennial's own relay waits up to 30 minutes. *Verified with a stub that sent its headers and then waited before its first chunk:* when the timer ran out, New API **ended the stream as an empty success** (HTTP 200, a usage chunk with no content, `[DONE]`), not an error. With a longer limit the same call came through whole. |
| env `RELAY_RESPONSE_HEADER_TIMEOUT` | `1800` (the default, pinned) | Bounds the wait for response headers on calls that aren't streamed |
| env `RELAY_TIMEOUT` | `0` (the default, pinned) | A limit on the whole request. Any value would also cut long streams. |
| env `MAX_REQUEST_BODY_MB` | `25` | OpenAI's limit for audio; chat prompts are far smaller (the default is 128) |

A self-hosted gateway priced at zero is not what New API is built for. **After every version bump,
rerun three checks**, because defaults can move between releases:
- **Zero balance:** a member with a balance of 0 calls each model, and their balance doesn't move.
- **WebM clips:** a WebM file (what a browser records) must come back 200, not 500
  `count_token_failed`. `CountToken: "false"` in the compose file is what allows it. Its cost: a clip's
  token figure in the usage log is 0, and the account's request count doesn't move. Who, key and
  model are still logged.
- **Slow first byte:** a streamed call whose upstream waits longer than 300 s before its first chunk
  still arrives whole.

---

## Model routes ("channels")

| Channel | Type | Base URL | Key | Models |
| --- | --- | --- | --- | --- |
| oMLX | OpenAI | `http://${MAC_MINI_IP}:8000` | `OMLX_API_KEY` | `coral`, `coral-trial` |
| verbatim | OpenAI | `http://verbatim:8000` | `VERBATIM_API_KEY` | `parakeet-tdt-0.6b-v2`, `phonon-31m-en` |

Channels also live in New API's database, so `setup.sh` reconciles them on every run.
- **oMLX:** built. It routes two fixed names, both priced at zero: `coral`, the house model, and
  `coral-trial`, a model on trial. They are aliases the mini's models answer to, so changing the
  house model is moving an alias on the mini, with nothing to re-run here, and a model downloaded
  there reaches no one until it has one of these names. `coral-trial` stays admin-only in Open
  WebUI, and `setup.sh` gives `coral` the entry that shows it to members
  ([MINI_UPGRADES.md](MINI_UPGRADES.md), "What members see"). The key is the `OMLX_API_KEY` Open
  WebUI already holds.
- **verbatim:** built, when the box runs `services/verbatim/`. Its key comes from
  `services/verbatim/.env`; its models' names, one that hears and one that speaks, are fixed by
  `verbatim`'s contract.

**What passes through, verified against a stub that recorded every byte:**
- **Chat:** the forwarded JSON had the same content, streamed or not. In one case the order of
  top-level keys changed. oMLX's prefix cache keys on the rendered prompt, which that doesn't
  change. *To verify on deploy:* an agent switch on the mini still hits the cache.
- **Whole clips:** the multipart audio arrived byte for byte, with every field. The upstream's
  response came back as it was.
- **The live socket:**
  - Events go both ways unchanged, **including event types New API doesn't know**, such as
    verbatim's `…transcription.interim`.
  - The query string arrives as sent.
  - New API picks the channel from `?model=`, so callers must include it.
  - When a client hangs up, New API drops the upstream socket without a close frame.
- **The upstream sees the channel's key, never the member's,** and nothing that says which member
  is calling. Who called is in New API's usage log, not the model server's.

---

## What it keeps

*Verified:* after chat, whole clips and live sessions, the database, its write-ahead log and the
log files held **no prompt, transcript or audio**.

- **Usage rows:** model, key name, token counts and billing ratios.
- **Log lines:** path, model, key name, client address and timing.

It is still worth backing up. It holds members' accounts and keys: losing it means every member
makes a new key, and root sets up again.

---

## How it is deployed

- **`services/new-api/`:**
  - **The image:** `calciumion/new-api` pinned to a tag. Its releases are all release candidates
    (`v1.0.0-rc.52`, 2026-11-27, roughly weekly), so a bump is a hand edit, reviewed.
  - **Storage:** SQLite at `${DATA_PATH}/new-api/new-api.db`.
  - **No log files** (`--log-dir=`). By default it writes them under `/data`, which is backed up.
    Its logs go to `docker logs`.
  - **The network:** the `coralstack` network, and `127.0.0.1:3010` on the host only, for
    `setup.sh`, as Pocket ID's `1411` is.
  - **`.env`:** `setup.sh` generates `SESSION_SECRET`, `CRYPTO_SECRET` and
    `NEW_API_ROOT_PASSWORD`.
    - They stay in that file. Nothing needs copying into Vaultwarden: the nightly backup's `/config`
      stream carries it, with the database, so both are restored together.
    - `CRYPTO_SECRET` signs (an HMAC) and encrypts nothing at rest (read in New API's source, rc.52).
      Changing it invalidates cached entries and short-lived links, not stored data.
    - Root's password can't be recovered from the database: if the `.env` is lost, restore it from the
      backup.
- **`setup.sh`'s New API step,** after `docker compose up` and before the Caddy reload, on every run:
  1. **Claim the first-run setup** if it hasn't been: root, self-use mode on.
  2. **Sign in as root, then set what differs:** `ServerAddress`, sign-up through Pocket ID only,
     pre-consume for free models off, and the seven `oidc.*` settings.
  3. **Reconcile the oMLX and verbatim routes,** and price their models at zero. If oMLX is down it
     warns and carries on, so the speech route and the rest still happen.
  4. **Make Open WebUI's two keys,** once, into `services/open-webui/.env`, and keep the chat key's
     models in step with the mini's (see [Open WebUI](#open-webui)).
- **Caddy:**
  - A new site, `ai-gateway.{BASE_DOMAIN}`, with `import tls_cloudflare`,
    `request_body { max_size 25MB }` and `reverse_proxy new-api:3000`. The body cap keeps oversized
    requests off New API; whole clips fit under it. WebSockets pass through as they are.
  - `ai-gateway.${BASE_DOMAIN}` is added to Caddy's network aliases in `docker-compose.yml`, as
    the comment there asks for every new site.
  - The switchboard and the Cloudflare wildcard already cover the name. It needs its own DNS-01
    certificate, so allow a few minutes.
- **The first-run setup is claimed before the site goes public.**
  - New API's `/api/setup` creates the root account and needs no authentication until it has run,
    like Uptime Kuma's unclaimed setup page in August
    ([SEC-2](SECURITY_PASS.md#sec-2-medium--unclaimed-first-run-setup-wizard-on-a-public-vhost)).
  - `setup.sh` claims it over loopback before it reloads Caddy, so on a running box `ai-gateway`
    isn't routed yet.
  - On a new box the site has no certificate for its first minutes anyway.
- **`TRUSTED_PROXIES`:**
  - Left unset, New API trusts `X-Forwarded-For` from any private address.
  - With no published port, only containers on the `coralstack` network can reach it at all. So
    in practice it trusts those containers, which affects only log addresses and per-address
    limits.
  - Pin it to Caddy if Caddy ever gets a fixed address. That needs a full down/up, see the design
    note on Caddy's address.
- **Backups:**
  - `services/backup/backup.sh` dumps New API's database with `sqlite_backup`, beside Vaultwarden
    and Pocket ID, to `new-api.sqlite`. That uses SQLite's online backup on the same host, which is
    safe while it runs.
  - **Never read its live database file from outside the container's host.** In the spike,
    reading it from macOS through Docker Desktop's file sharing corrupted it.
- **Monitoring:**
  - `services/autokuma/monitors/new-api.toml` watches `http://new-api:3000/api/status`, with the
    ntfy channel named as the other monitors name it.
  - The container's own healthcheck also checks the answer says `"success":true`.
- **Offboarding:**
  - Removing someone from Pocket ID stops new sign-ins, but **their New API account and keys keep
    working**. Open WebUI has the same gap.
  - Disabling them under Users in the console is a manual step. Coral has no offboarding checklist
    yet; this belongs in one when it's written.

### Deploying it, once merged

1. **Pull on the box and run `./setup.sh`.** It generates the secrets, wires the Pocket ID client,
   starts New API, claims it, applies the settings, adds the oMLX route, and reloads Caddy.
2. **Check the certificate** for `ai-gateway.{BASE_DOMAIN}` in `docker compose logs caddy`. DNS-01
   can take minutes on this zone.
3. **Sign in** at `https://ai-gateway.{BASE_DOMAIN}` with Pocket ID, and make a key.
4. **Before relying on it, run the two checks above** (zero balance, slow first byte) against the
   live gateway, and an agent switch on the mini for the prefix cache.
5. **Perennial switches** its model-relay to the gateway (below).

## Open WebUI

**A new box comes up with chat, dictation and reading aloud through the gateway.** One that has already started
keeps its own settings, so its admin sets them once in the admin pages: audio in
[SPEECH.md](SPEECH.md#turning-on-dictation-and-reading-aloud), chat below.

- **Two keys,** both made by `setup.sh` under the gateway's admin account: `open-webui` for speech
  (the speech models only) and `open-webui-chat` for chat (the mini's models only). They are separate so
  members' model list doesn't offer the speech models. The chat key's limit follows the mini's model list
  on every run.
- **A new box** starts with them, because Open WebUI copies its settings from the environment on its
  first start. If the mini is down then, it starts talking to the mini directly, and the same settings
  by hand move it later.

### Chat on a box that has already started

In **Admin Settings → Connections → OpenAI API**, set:

| Field | Value |
| --- | --- |
| URL | `http://new-api:3000/v1` |
| Key | `AI_GATEWAY_CHAT_KEY` in `services/open-webui/.env` |

**To undo,** set them back to `http://${MAC_MINI_IP}:8000/v1` and `OMLX_API_KEY`.

### What changes by going through the gateway

- **If New API is down, chat is down.** Kuma watches it.
- **Stopping a reply stops the mini,** as it does directly (measured with the mini: a hang-up 3 s into a
  5,800-token read left both at the same point). Only a call that isn't streamed runs on after its caller
  has gone.
- **Thinking text, tool calls, usage and the ordinary settings pass through.** New API drops request
  settings it doesn't know. Of 47 tried, 13 didn't reach the model
  (`keep_alive`, `options`, `cache_prompt`, `id_slot`, `n_predict`, `repeat_penalty`, `typical_p`,
  `guided_json`, `session_id`, `thinking_budget`, `reasoning`, `service_tier`, `safety_identifier`).
- **The mini's prompt cache still works** through it: the same 4,096 tokens cached as a direct call.
- **Every call is logged as `open-webui-chat`,** not as the member: Open WebUI makes them with one key.

## Perennial

Perennial's side, in its own repo:
- point model-relay at `https://ai-gateway.{BASE_DOMAIN}/v1`, for chat and speech;
- swap the Open WebUI admin key for Dustin's New API key;
- then revoke the Open WebUI key.

The relay checks `/v1/models` before it keeps a host, and New API answers it with the models that
key may use (*verified*).

---

## Risks

- **Its maturity.** Every release is a release candidate. It has about 800 open issues and 700
  open PRs, and it's built for resellers, so new billing behaviour can arrive in a minor bump.
  Pin the version, and rerun the zero-balance check on every bump.
- **One point of failure** for every model caller, if Open WebUI goes through it.
- **Licence:** AGPL-3.0 with added attribution terms. Coral runs it unmodified, so nothing extra
  applies.
- **Not tested:** passkey or 2FA for root; `SESSION_COOKIE_SECURE` behind Caddy; whether
  `RegisterEnabled=false` really blocks first sign-in (its docs say so).

## Considered and not chosen

- **Pocket ID's client-credentials grant, with Perennial as a client.** It makes the app an account
  in Coral, when the credential should be a member's.
- **Accepting Open WebUI's keys at the speech service.** Open WebUI won't tell another service
  whose a key is, and an Open WebUI key carries all of its owner's power.
- **LiteLLM's proxy:**
  - SSO is free for only 5 users;
  - it needs Postgres;
  - its realtime auth has an open bug;
  - its releases were hijacked to ship credential-stealing malware twice in 2026.
- **A key page built by us.** That's a second concern to build and run, when New API already does
  it.
