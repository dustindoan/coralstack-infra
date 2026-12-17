# Speech, in and out: `verbatim` on the NUC, behind the AI gateway

> **Status (2026-12-17):** dictation has run on the NUC since 2026-11-30, and Open WebUI uses it.
> **Reading aloud came with `verbatim` 0.2.0.** On a box whose Open WebUI has already started it is switched
> on by hand, once ([below](#turning-on-dictation-and-reading-aloud)).
> - `verbatim` is public, tagged `v0.2.0`: <https://github.com/dustindoan/verbatim>.
> - `services/verbatim/`, its gateway route and its monitor are in this repo. The gateway itself is
>   in [AI_GATEWAY.md](AI_GATEWAY.md).
> - Rehearsed on the NUC 2026-12-17, in containers since removed: `verbatim` built from the tag, a real New
>   API that the old and then the new `setup.sh` configured, and a new Open WebUI with this repo's settings.
>   It read text aloud, and dictation wrote the same words back.
>
> **Agreed with Dustin:**
> - **2026-11-27:** images built on the box, as Coral's others are; moving Open WebUI's dictation
>   onto it.
> - **2026-11-28:** Parakeet v2.
> - **2026-11-29:** live dictation stays; `verbatim` is its own project behind a gateway; callers use
>   `ai-gateway.{BASE_DOMAIN}` with keys a *member* makes; Open WebUI goes through it too.
> - **2026-11-30:**
>   - `verbatim` settles an item with one hearing, as the dictation spike did ("option A");
>   - the NUC serves **one person at a time, as a trial host**, not production;
>   - `verbatim` is kept after a fair test against RealtimeSTT
>     ([below](#realtimestt-tested-2026-11-30));
>   - dictation moves to the gateway now, and chat later, as its own change.

> - **2026-12-17:** speech stays off the mini, and speaking is part of `verbatim`, not a service of its own;
>   Phonon speaks, not Pocket TTS.

## What and why

Coral serves a chat model: Open WebUI on the NUC, in front of oMLX on the Mac mini, at
`ai.{BASE_DOMAIN}`. It should also hear speech, so that a person can dictate into a chat instead of
typing on a phone, and speak, so that a reply can be listened to. The first caller is Perennial, which
reaches Coral only as an outside model host.
Open WebUI is the second.

A spike on an M1 Pro's CPU (Perennial's `docs/spikes/dictation.md`) settled the model and the split
of work:

- **Parakeet TDT 0.6B v2, 8-bit, through onnx-asr 0.12.0, CPU only.** It heard speech 8 to 30 times
  faster than real time. Live pieces of 3 to 10 s took 0.1 to 0.4 s. It got an uncommon surname
  right every time, and leaves out most ums by itself.
- **No tidy-up.** Small models dropped or invented words. The clinic's 27B model tidied well but
  took about 10 s per message.
- **Finding pauses and settling words belong to the service, not the client.** Hosted streaming
  services draw the same line: audio goes in, interim and final text come out.

**It runs on the NUC's CPU, not on the mini.** The mini's GPU is the chat model's, and the mini sits
outside the deploy model (see [MAC_MINI.md](MAC_MINI.md)).

**Speaking runs there too,** for the same reason, in the same container and behind the same key
([below](#reading-aloud)).

## How callers reach it

```
Perennial's model-relay ──(Dustin's New API key)──┐
a member's own app ─────(that member's key)───────┤
                                                  ├─► ai-gateway.{BASE_DOMAIN}  ──►  verbatim:8000
Open WebUI ─────────────(the open-webui key)──────┘   New API, on the NUC           (VERBATIM_API_KEY)
                         internal network                                ──►  oMLX on the mini
```

- **Members' keys live in New API,** which also routes chat to oMLX. Its sign-in, settings and
  risks are in [AI_GATEWAY.md](AI_GATEWAY.md).
- **`verbatim` accepts one key**, `VERBATIM_API_KEY`, and only New API holds it. It has no Caddy
  site and no public name. Only New API and Uptime Kuma reach it, on the internal `coralstack-speech`
  network.
- **Whole clip:** `POST https://ai-gateway.{BASE_DOMAIN}/v1/audio/transcriptions`.
- **Live:** `wss://ai-gateway.{BASE_DOMAIN}/v1/realtime?intent=transcription&model=parakeet-tdt-0.6b-v2`.
  New API picks the model server from `?model=`, so callers must include it.
- **Speech:** `POST https://ai-gateway.{BASE_DOMAIN}/v1/audio/speech`, with `"model": "phonon-31m-en"`.

*Verified in the 2026-11-29 spike:*
- New API passed the live socket both ways unchanged, **including `verbatim`'s own `…interim`
  event**, which it doesn't know.
- It passed a whole clip byte for byte.
- It forwards the query string as sent, and it stores no audio or text.

## `verbatim`: what callers get (the contract)

**Words as heard, and text as written read aloud. English. No audio or text kept.**
`verbatim`'s own README is the contract: the routes, the
events, the limits and the error codes. In short:
- **A whole clip:** `POST /v1/audio/transcriptions`, OpenAI's route and shape.
- **Live:** `/v1/realtime?intent=transcription&model=parakeet-tdt-0.6b-v2`, modelled on OpenAI's
  Realtime transcription session, plus one event of its own: `…transcription.interim`, the item's
  text so far, which may still change.

- **Speech:** `POST /v1/audio/speech`, OpenAI's route and shape: up to 4,096 characters in, MP3, WAV or
  PCM out.

**A live session is one connection.** Its audio lives only in memory, and only until its words settle.
Closing the connection drops all of it, **including a close without a close frame**: New API drops
the upstream socket that way when its client hangs up.

### Built to sit behind a gateway

- **One key,** sent as `Authorization: Bearer …` on every route but `/healthz`. There are no
  accounts. The gateway decides who may call.
- **It never learns who is calling.** New API sends its own key and nothing about the member. So:
  - `verbatim`'s limits are global: live sessions at once, and whole clips waiting.
  - Per-member limits belong to the gateway. Nothing stops one member taking every live session;
    for a household that's acceptable until it happens.
  - Logs record durations, timings and status, **never text, audio or who**. Who called is in New
    API's usage log.
- **No TLS and no browser key** (OpenAI's `openai-insecure-api-key` subprotocol). The gateway
  terminates TLS, and every caller of the gateway is a server.

`GET /healthz` needs no key. It answers 200 only once the hearing model has heard a short clip built into
the image as that clip's expected words, and has heard the voice say a sentence right. That makes it a
data-aware check, not a "process is up" check. It names each side, because dictation goes on working while
the voice is down.

## Reading aloud

**Gradium's Phonon 31m** (Apache-2.0) speaks, on one thread of the NUC's CPU. `verbatim`'s README and its
`spikes/phonon/` hold the comparison with Pocket TTS and Kokoro.

**Speed on the NUC,** measured 2026-12-17:
- A sentence of 4 to 5 s takes about 1.2 s, and one text is spoken at a time.
- Dictated words settle in 2.7 s instead of 1.6 s while it speaks without stopping. None are lost.
- **Through the gateway a clip comes whole.** New API holds it until the last byte, though `verbatim` sends it
  as it is spoken. Open WebUI asks for a sentence at a time, so a reply starts after about a second; a caller
  that sends a whole page waits for all of it (7 s for 640 characters).

**It is given words, not figures.** `verbatim` writes numbers out ("190°" becomes "one hundred and ninety
degrees") and respells a few words, because the voice misreads them and sounds sure of itself.

**The voices.** `hadley` is the default. The gateway doesn't serve `verbatim`'s list of them, so these are the
names to type:
- **Everyday:** `alfie`, `brooklyn`, `bryony`, `delia`, `easton`, `edwin`, `elodie-rose`, `everly`, `freya`,
  `hadley`, `harper`, `hugh`, `imogen`, `juniper`, `lottie`, `maeve`, `marlowe`, `micah`, `miles`, `pippa`,
  `preston`, `reuben`, `russell`, `spencer`, `sterling`, `teddy`, `tilly`, `toby`, `trevor`, `zoey`.
- **Characters,** for stories: `azgorath`, `captain-silas-blackwater`, `fairy-godmother`,
  `fennick-the-young-elf`, `grub-the-ogre`, `master-aldric`, `morwenna-of-the-deep`, `old-mortlake`,
  `sir-bramwell`, `the-snow-queen`, `the-thing-under-the-stairs`, `vyrmathrax-the-ancient`.

## Where it runs

**A container in the apps VM, in Coral's compose, like every other service.** The alternatives are
worse:

- **A VM of its own:** there are no spare cores (below), and it would need new network
  configuration on the NUC.
- **The Proxmox host itself:** the host runs no services, by design.

**The NUC is small, and that sets the capacity.** It has an i7-7567U: **2 cores, 4 threads**, with
AVX2 and FMA but no AVX-512 or VNNI. The M1 Pro the spike ran on has 8 performance cores and 2
efficiency cores. The apps VM already holds all 4 threads, overcommitted with OPNsense (2) and Atoll
(1). Measured 2026-11-27, the VM idles at a load of 0.5 with 11 GB of its 16 GB available, and its
root disk is 83% full with 16 GB free.

**The neighbour to protect is Atoll, not Jellyfin.** Jellyfin transcodes on the iGPU. Atoll's single
vCPU runs the switchboard (the household's 443) and labnet (Perennial's own network path). If speech
saturated every thread, those would slow down too. So:

- **The service hears on two workers,** each with one onnxruntime thread.
- **The container is capped at `cpus: 3`.** Measured at full load, it used about 2.3 cores, and
  neither Caddy nor Atoll noticed.

Priority among the service's own work is finals first, then whole clips, then interims. Under load
an interim is skipped, not queued, so everyone's grey text updates less often and nobody falls
behind.

**Capacity, measured on 2026-11-30** (`verbatim`'s `spikes/nuc-capacity/`):
- **One talker:** final text 1.5 / 2.4 s after the voice stops (p50 / p95), grey text every 0.7 s,
  1.3 cores, 1.3 GB.
- **Two talkers:** 1.9 / 2.7 s, and 2.2 cores.

The service refuses a third live session with `server_busy`. Those numbers are from synthetic
speech. The NUC serves one person at a time as a trial host, so nothing above two was run.

New API runs on the same VM. It's a Go process that only relays, and it wasn't part of the NUC
measurement.

## How it is deployed

- **Built on the box, as Coral's other images are.**
  - Admin-panel, backup, drift, smart, the music images and Caddy all use `build:` plus a
    `coralstack/<name>` tag, with no registry. Here the build context is `verbatim`'s repo at a
    pinned tag: `build: https://github.com/dustindoan/verbatim.git#v0.2.0`, image
    `coralstack/verbatim`.
  - `setup.sh` already builds with `--build` and `BUILDX_NO_DEFAULT_ATTESTATIONS=1`.
  - The repo is public, as Coral is, so any box can build it without a key.
  - **Bumping the tag in Coral is a hand edit.** Renovate can't see a git build context. It
    watches the module's own dependencies in the module's repo.
- **Both models and the voices are baked into the image at build time,** from pinned Hugging Face
  revisions with each sha256 checked.
  - A start needs no network, every box runs the same bytes, and the revision is a reviewed change.
  - **It contacts nothing at run time.** onnxruntime sends usage telemetry to Microsoft unless told not
    to, and v0.1.0 did, until the first deployment's traffic was watched. v0.1.1 switches it off, and
    was measured at zero outside connections.
  - Docker shows 1.87 GB, because it counts the compressed copy too. The weights are 663 MB to hear and 75 MB
    to speak.
  - **v0.1.1 can no longer be built from scratch:** the model revision it pins is gone from Hugging Face.
    v0.2.0 pins one that exists, with the same files. So keep the old image as long as it may be wanted back.
  - **The first build needs the network** and takes about two minutes on the NUC. Later runs rebuild from cache,
    but still ask GitHub what the tag points to, so `setup.sh` needs GitHub to be reachable.
- **The container:**
  - `services/verbatim/`, container name `verbatim`.
  - No published ports, and **no way out to the internet**: it is on `coralstack-speech` alone, an
    `internal` network. New API and Uptime Kuma are on it too, to reach it.
  - `read_only: true`, non-root, `no-new-privileges`. No volumes, nothing to back up.
  - No tmpfs either. Uploads are read into memory and decoded there with PyAV, including an M4A
    whose index is at the end of the file, so no audio is ever written to disk.
- **Not reached through Caddy.** No site, no name, no certificate. New API reaches it at
  `http://verbatim:8000`.
- **Its key:** `setup.sh` generates `VERBATIM_API_KEY` into `services/verbatim/.env`, and gives it to
  New API as the verbatim route (see [AI_GATEWAY.md](AI_GATEWAY.md#model-routes-channels)).
- **Monitoring:**
  - A Docker healthcheck on `/healthz`, written in Python because slim images have no curl.
  - An AutoKuma monitor on `http://verbatim:8000/healthz` over the internal network. AutoKuma
    creates monitors without alerts, so the ntfy channel is attached by hand.

### Turning on dictation and reading aloud

**A new box comes up with both on.** The compose file holds the settings as defaults, and `setup.sh` makes
the gateway key before Open WebUI's first start, because Open WebUI copies its settings from the environment
into its own database then, and reads them from there ever after.

**A box whose Open WebUI has already started: by hand, once.** Its database already holds its own values, so
the environment is ignored without an error. Coral doesn't write to another app's database, so these are set
in **Admin Settings → Audio**, after `setup.sh` has run. The same goes for changing them later:

| Field | Speech-to-text | Text-to-speech |
| --- | --- | --- |
| Engine | OpenAI | OpenAI |
| API base URL | `http://new-api:3000/v1` | `http://new-api:3000/v1` |
| API key | `AI_GATEWAY_KEY` in `services/open-webui/.env` | the same key |
| Model | `parakeet-tdt-0.6b-v2` | `phonon-31m-en` |
| Voice | | `hadley`, or another [from the list](#reading-aloud) |

- **`AI_GATEWAY_KEY`** is made by `setup.sh` in New API, under the admin account, as `open-webui`. It
  can call these two models and nothing else (*tested*: a chat model is refused).
- **Type the voice's name.** The list Open WebUI offers is OpenAI's (`alloy`, `echo` and so on), because the
  gateway has none to give it, and `verbatim` refuses those. A member can type another name for themselves in
  their own audio settings.
- **Leave the response splitting on punctuation.** A reply then starts after its first sentence is spoken.
- **`WHISPER_LANGUAGE: en`** is the one setting that does come from the environment. Without it, a
  browser set to `en-US` gets a refused first request before Open WebUI retries without a language.
- **To undo:** set the engines back to Whisper (Local) and Web API. Chat isn't affected.

**Open WebUI keeps every clip it transcribes,** with its transcript, and every sentence it reads aloud, with
its text, in `/app/backend/data/cache/audio`, under the folder that is backed up offsite. A `tmpfs` is mounted
over each of the two folders, so they go when the container restarts. A full one (256 MB) fails that side
until then. Until it goes, asking for the same sentence in the same voice again is instant.

## The model that hears

**Parakeet TDT 0.6B v2, int8** (onnx-asr's `nemo-parakeet-tdt-0.6b-v2`, `quantization="int8"`), on
onnxruntime's CPU execution provider. It's licensed CC-BY-4.0: attribution goes in the module's
README.

- **It writes punctuation and capitals itself.** It is English only.
- **Known flaw, shared by v3:** a run of repeated digits can lose one.
  - In the spike, both v2 builds dropped one of three nines in a spoken health number.
  - On the NUC's synthetic clip, v2 kept "999" and **v3 dropped one**.
  - A dropped digit still looks right, so **a dictated identifier has to be confirmed by the
    person, whatever the model.** That's the caller's UI, not something the service can fix.

**v2, not v3** (v3 int8 compared 2026-11-27):

| | v2 int8 | v3 int8 |
| --- | --- | --- |
| Speed on the NUC | 7.2 to 8.6× real time at 4 threads | the same, within noise |
| Dustin's three recorded clips (on the Mac only) | dropped a nine; left out the ums | kept the nines; wrote every um (5, 8 and 19); 4 to 8 words per clip that Whisper turbo didn't hear |
| The same synthetic clip on the NUC and the Mac | identical but for one comma | 7 differences, among them a dropped "perhaps" and "11" heard as "1" |
| The synthetic clip's drug names | amoxicillin right, ramipril as "Ramapril" | ramipril right, amoxicillin as "amoxycin" |

v2 is the steadier model, and its leaving out ums is what made the spike call its text "mostly clean
already". v3 stays a one-line switch for when a language other than English is needed.

## How live settles words

This is the service's own business and can change without any client changing. `verbatim`'s
`spikes/seams/` and `spikes/nuc-capacity/` hold the measurements.

1. **Silero VAD** marks speech and silence as audio arrives.
2. **While someone talks,** the service re-hears the item so far every 0.6 s and sends it as
   `interim`. Under load it skips interims and slows itself.
3. **A pause cuts the item:** 0.4 s, or 0.16 s once the item has run 8 s. An item with under 0.2 s of
   speech is dropped.
4. **The item is heard once more, alone,** from 0.3 s before it to the end of the silence, and that is
   `completed`. Nothing around it is included.
5. **An item that runs 15 s is cut** in its quietest moment, with 2 s of context before and 1 s after.

**Why alone.** Adding context around a pause made Parakeet drop "seven four" from a dictated number.
Heard alone, the number survived.

**Rejected, 2026-11-30:**
- **Settling by agreement of two hearings:** too slow on the NUC from three talkers.
- **One final hearing with context on both sides:** lost digits, as above.

**Cutting still has a cost, shown on 2026-11-29.** LocalAI with the same v2 cuts at every 500 ms pause
and hears each piece alone. On Dustin's 61 s clip that turned "quite nice outside" into "And quite /
Nice outside". `verbatim` shares the idea, with a shorter pause only when the item is long.

## Modules

| Module | Its one concern | Owns | Calls | Exposes |
| --- | --- | --- | --- | --- |
| **`verbatim`** (repo `dustindoan/verbatim`, public, `v0.2.0`) | Speech and text, each turned into the other | Both models, the voices and their pinned revisions; finding pauses and settling words; saying numbers right; its key and its global limits; its image | Nothing at run time (the weights are in the image) | `POST /v1/audio/transcriptions`, `WS /v1/realtime?intent=transcription`, `POST /v1/audio/speech`, `GET /v1/audio/voices`, `GET /v1/models`, `GET /healthz`; a Dockerfile Coral builds |
| **New API** (third-party, run by Coral; see [AI_GATEWAY.md](AI_GATEWAY.md)) | Members' keys, and routing to the model servers | Members' accounts and keys; its channels; its SQLite | `verbatim` and oMLX, with their keys | `https://ai-gateway.{BASE_DOMAIN}`: console, `/v1/*` |
| **Coral** (this repo) | Running both on the NUC | `services/verbatim/` (the build pinned to a tag, CPU and memory caps); `services/new-api/`; `VERBATIM_API_KEY` from `setup.sh`; Caddy's `ai-gateway.` site; the Pocket ID client; Open WebUI's speech settings and its two `tmpfs`; the Kuma monitors; this doc and [AI_GATEWAY.md](AI_GATEWAY.md) | `verbatim`'s repo, at build time | `https://ai-gateway.{BASE_DOMAIN}` |
| *Perennial's model-relay, web-chat, assistant-ui* (theirs; not built here) | Relaying for signed-in people, and the mic button | Their side of the stream; who is asking; Dustin's New API key | `ai-gateway.{BASE_DOMAIN}` | — |

`verbatim` is Python, as the spike is: onnx-asr is a Python library. Its server is Starlette on
uvicorn, for native WebSockets, with inference in a thread pool (onnxruntime releases the GIL). It is
about 1,990 lines, past the 1,500-line line; speaking is kept apart inside it (`src/verbatim/speak/`), so it
could be split out.

## Why build `verbatim` rather than run LocalAI or Speaches

### LocalAI (tested 2026-11-29)

LocalAI v5.1.0, with its parakeet.cpp engine, ran on Dustin's Mac. The clips were Dustin's three
recordings and a synthetic clip with a health number, "Qwen three" and two drug names.

- **Text while you talk needs a cache-aware streaming model.** LocalAI won't stream v2 ("loaded
  model is not a cache-aware streaming model"). Its two streaming models fall short:

  | Model | What went wrong |
  | --- | --- |
  | Nemotron 3.5 ASR streaming 0.6B | writes every um, as v3 does; dropped a nine; "Qen three", "ramiprill"; leaves `<en-US>` language tags in the text |
  | Parakeet realtime EOU 120M | no punctuation or capitals; heard "prescribe" as "proceed" and "outside" as "at side"; repeated "let's see let's see let's" |

- **v2 through LocalAI wrote the same words as v2 through onnx-asr,** including "444-999-123". But
  live it gives only a phrase at a time, after each pause, and its plain cuts break phrases (see
  [above](#how-live-settles-words)).
- **A client can't settle the text when the mic is released:** `input_audio_buffer.commit` while its
  VAD is on is `not_implemented`.
- **For Coral's pinning:**
  - it fetches its engines at first use from `latest` tags on quay.io, with no signature check (its
    own warning);
  - it reads its model gallery from LocalAI's `master` branch.
- **Speed wasn't measurable.** The Mac ran at a load of 25 to 38 on 10 cores, with an arm64 engine,
  not the NUC's x86 one. LocalAI's own figure for streaming decode is 3.8× real time at 8 threads
  on a 20-core x86 host, which leaves little room on the NUC's two cores.

### RealtimeSTT (tested 2026-11-30)

[RealtimeSTT](https://github.com/KoljaB/RealtimeSTT) 1.2.0 (Apache-2.0) hears in two passes on a CPU:
a streaming model for grey text, Parakeet v2 for the final. It was measured against `verbatim` on the
NUC, and on Dustin's recordings on the Mac (`verbatim`'s `spikes/realtimestt/`, rerun of
2026-11-30; the first run's figures were wrong).

| | RealtimeSTT, best setup | `verbatim` |
| --- | --- | --- |
| Final text, p50 / p95 | 1.8 / 2.6 s | 1.7 / 2.0 s |
| Last words first shown, p50 | 0.3 to 0.4 s | 1.6 to 1.8 s |
| Cores, memory | 1.8 to 1.9, 2.2 GB | 1.3, 1.3 GB |
| Words wrong on the recordings | 46, 48 | 46, 46 |
| Dictated nine-digit number intact | 8 of 10 runs | 6 of 6 |

- **Words tie.** Where it lost digits, the server had returned an empty final for a short piece.
- **It isn't repeatable:** it times silence by the wall clock, so cuts vary from run to run.
- **It isn't off-the-shelf here:** its server has its own protocol, no sign-in and no whole-clip route,
  and its pause detector needs a setting the server doesn't expose.
- **Limits of the test:** `verbatim` was tuned on the same recordings, so its 6 of 6 is one
  repeatable outcome, and it's one number in one recording.
- **Worth borrowing later:** its streaming grey text, over a second sooner, for about half a core and
  1 GB. `sherpa-onnx` could feed `verbatim`'s interim events without changing how finals are cut.

### Speaches

Speaches (`speaches-ai/speaches`, MIT) is an OpenAI-compatible speech server with a Realtime
transcription mode. It added Parakeet v2 and v3 through onnx-asr in September 2025, but only in its
pre-releases (the last stable is v0.8.3). Read on 2026-11-28, its docs show it falls short:

- **No interim text that can change.** Its transcription sessions document `speech_started`,
  `speech_stopped`, `committed` and `completed`, and nothing that revises earlier text.
- **Its docs say real-time needs CUDA.**
- **Its Gradio UI is unauthenticated** whenever it's enabled.

Its realtime code is still worth reading, and borrowing from under its licence.

## Measuring the NUC

This answered how many people can dictate at once, and at what hop, before anything was built. It
was a labelled spike and doesn't become the module. Its script and raw results are kept outside this
repo, to be lifted into `verbatim`'s `spikes/` once that repo exists.

**Where:** a throwaway container on the apps VM, built from `python:3.12-slim` with
`onnx-asr[cpu,hub]==0.12.0`, the same versions as the Mac spike. The model was cached in a scratch
directory on the VM. Whole clips ran uncapped, on the VM's 4 vCPUs; live ran under `--cpus 3`. The
container, the model cache and the files were deleted afterwards. It made no change to the stack,
its compose or its network.

**Clips:** synthetic speech made on the Mac with `say`, at 5, 15, 30, 60 and 120 s. It's nobody's
voice, and speed depends on length, not on the speaker. Comparing the NUC's text with the Mac's on
the same clips also checks that int8 on AVX2 hears what int8 on the Mac heard.

**What it measured:**

1. Load time and memory.
2. Whole clips: seconds per clip at each length, with 1, 2 and 4 threads, which gives the real-time
   factor.
3. Concurrency: *k* parallel hearings of a 6 s window, for *k* = 1 to 6, giving throughput and
   per-call latency.
4. Live replay: *k* simulated talkers each stream a clip in real time through the
   re-hear-every-hop loop (hops of 0.6 s and 1.0 s, window up to 15 s). It records interim lag and
   the time from a pause to its final, and finds the *k* at which it stops keeping up.
5. Neighbours: during (4) at its highest *k*, the timing of a Caddy-served request and of a ping
   through Atoll, compared with idle.
6. Parakeet v3 int8, for (2) only.

### Measured on the NUC, 2026-11-27

**Setup:**

- onnx-asr 0.12.0, onnxruntime 1.32.0, CPU execution provider, in the apps VM.
- Model revisions: `istupakov/parakeet-tdt-0.6b-v2-onnx@0bbb45a3`, `…-v3-onnx@8f23f0c0`.
- The clips are synthetic, from macOS `say`, so they're nobody's voice. Each number is the median
  of two runs.

**Whole clips** (times faster than real time; higher is better):

| Clip | M1 Pro CPU, v2 | NUC v2, 1 thread | NUC v2, **2 threads** | NUC v2, 4 threads | NUC v3, 4 threads |
| --- | --- | --- | --- | --- | --- |
| 5 s | 43× | 5.5× | **8.5×** | 7.8× | 7.5× |
| 15 s | 44× | 5.6× | **9.5×** | 7.2× | 8.4× |
| 30 s | 25× | 5.3× | **9.6×** | 8.6× | 7.9× |
| 60 s | 28× | 4.9× | **7.9×** | 7.4× | 7.8× |
| 120 s | 23× | 4.1× | **6.7×** | 6.3× | 6.2× |

- **The NUC is 3 to 5 times slower than the M1 Pro's CPU.**
- **Two threads beat four.** The i7 has two cores, and hyperthreads only contend.
- **Its ceiling is about 10 s of audio heard per second.** That held for 2 to 6 hearings at once,
  with one thread each: 10.0 to 10.5 s/s, on 2.1 to 3.7 cores.
- **Memory:** 1.2 GB once the model is loaded, 1.4 GB with six live talkers, and 2.8 GB to hear a
  whole 120 s clip at once. So a whole clip is cut into pieces of 30 s or less (about 1.6 GB), and
  the container gets `mem_limit: 3g`.
- **Load time:** 2.7 s from a warm cache.

**Live:**

- **Setup:** `cpus: 3`, two workers with one thread each, a re-hear every 0.6 s, a cut at 0.5 s of
  silence or 15 s of speech.
- **Each simulated talker talks for 60 s without stopping,** from its own point in a 100 s clip that
  has 15 pauses. That's the worst case.
- **"Final" is counted from when the pause is detected,** which is 0.5 s after the voice stops.

| Talking at once | Final, p50 / p95 / max | Grey text updates every, p50 / p95 | Interims skipped | Cores used |
| --- | --- | --- | --- | --- |
| 1 | 1.1 / 1.7 / 1.8 s | 0.7 / 1.2 s | 0 of 75 | 1.3 |
| 2 | 1.5 / 2.1 / 2.2 s | 0.8 / 1.4 s | 3 | 2.2 |
| 3 | 1.5 / 2.6 / 2.8 s | 1.2 / 2.2 s | 8 | 2.3 |
| 4 | 1.6 / 2.5 / 2.7 s | 1.6 / 3.3 s | 16 | 2.3 |
| 6 | 1.8 / 3.2 / 3.6 s | 2.4 / 4.1 s | 35 | 2.3 |

- **Nobody falls behind.** At every load, the finals' p95 in the last third of the run matches the
  run as a whole, because finals go first. Load shows up only as grey text updating less often.
- **A 1.0 s hop measured the same as 0.6 s under load.** The service slows itself, so the hop stays
  at 0.6 s for when it's quiet.

**Neighbours, at six talkers against idle:**

| | Idle | Six talkers |
| --- | --- | --- |
| The status page, from the Mac, through the switchboard and Caddy (p50 / p95 / max) | 28 / 42 / 109 ms | 28 / 36 / 151 ms |
| Atoll's ping from the Proxmox host (avg / max) | 0.15 / 0.26 ms | 0.24 / 3.1 ms |

**Text:** v2 on the NUC wrote the same words as v2 on the Mac, but for one comma. int8 on AVX2 hears
what int8 on Apple's CPU heard. (v3 didn't hold up as well; see [The model that hears](#the-model-that-hears).)

**Not measured:**

- **Real voices and real pauses.** Real dictation stops to think, so six non-stop talkers stand for
  more than six people dictating.
- **The settling algorithm itself.** Here, a final re-hears the whole piece. Settling by agreement
  reuses the last hearing, so it should cost the same or less.
- **Whole clips arriving during heavy live use.**
- **New API relaying alongside,** on the same VM.

**If more capacity is ever needed,** the levers, cheapest first:

1. A longer hop, or a shorter window.
2. Batching several sessions' windows into one call.
3. onnxruntime's OpenVINO execution provider (Intel's own CPU kernels).
4. The Iris Plus 650 through OpenVINO. It's already passed through to the apps VM for Jellyfin, but
   this would share it.
5. Hardware.

## Not now

- Word timestamps, speakers, translation, languages other than English.
- Any tidy-up of what was heard.
- Per-member limits inside `verbatim`. It can't see members; the gateway can.
- Running on the mini, or anywhere but the NUC.

## Earlier designs for who may call, superseded 2026-11-29

- **Pocket ID's client-credentials grant, with Perennial as a client** (recommended 2026-11-28).
  Dustin's objection was that a credential should belong to a member, not to an app. The design
  also needed an allowlist of clients, against CVE-2026-62662, and a second listener for Open
  WebUI.
- **Accepting a member's Open WebUI key.**
  - Open WebUI won't tell another service whose a key is.
  - Only admins can use API keys on Coral today.
  - An Open WebUI key carries all of its owner's power.
- **A static key per caller from `setup.sh`:** no front end, and the keys never expire.
- **Client certificates (mTLS) at Caddy** stay the upgrade if a caller from outside the household
  ever appears. They would sit in front of the gateway now, not in front of `verbatim`.
