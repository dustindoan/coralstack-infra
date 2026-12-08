# Mini upgrades — the runtime by itself, models from the dashboard

How the Mac mini's inference server and its model change, and how to make both
routine instead of a coding session each time.

**Status:** proposed 2026-12-08; decisions taken the same day (§6). Nothing built
yet, except that Qwen4 became the house model by hand ahead of the build (§4).

---

## 1. Why

Every oMLX release and every new Qwen model has so far been a working session:
a PR, a staged copy of `host/mac-mini/`, SSH, `install.sh`, a fetch, a before
and after measurement. The Qwen4 trial on 2026-12-08 is the example. At heart it
was *download a model, set three options, compare, decide*. It took a
session because the repo's model path (`omlx-models.txt` →
`install.sh --fetch-omlx-models` → revision check) treats every model as
production from the first byte.

oMLX now does most of that work itself. Verified on 0.8.6rc1, in its source and
on the box:

| What we need | What oMLX provides | Checked how |
| --- | --- | --- |
| Download a model | Hugging Face downloader in the dashboard and the admin API; 35.2 GB in 318 s | Qwen4 trial |
| Know which revision is on disk | Downloads record the commit and each file's SHA-256 (`.cache/huggingface/download/*.metadata` in the model folder) | read on the box |
| Per-model options (Trust Remote Code, offload, MTP) | Model settings, applied without a restart | Qwen4 trial |
| A stable name for clients | `model_alias`. `/v1/models` lists the alias **instead of** the folder name; the folder name still works in requests. An alias can belong to one model only | `server.py`, `admin/routes.py` |
| Keep helpers out of the list | `is_hidden` per model, and a hide-helpers setting for drafters | `server.py` |
| Two models, one memory budget | Loads on demand, unloads the least recently used | Qwen4 trial |
| Numbers | Throughput, long-context and accuracy benchmarks in the dashboard | admin API doc (not yet run) |

What it does **not** provide: knowing which model the household is meant to be
on, a record in this repo, and a fit check for brand-new models. Its "fits this
Mac" list covers only its author's own builds, and had no Qwen4 in release week.

So the proposal is to stop rebuilding what oMLX has, and keep the repo for what
only the repo can do: say what is intended, and notice when the box disagrees.

---

## 2. Part one — oMLX upgrades apply themselves

**Today:** Renovate opens a PR → a human merges → stage `host/mac-mini/` from
main → `install.sh --install-omlx` → the reconcile goes green.

**Proposed:**

1. **Renovate auto-merges `jundot/omlx` bumps**, after that package's existing
   7-day minimum release age. That package only; everything else stays
   human-merged. Nothing blocks the merge: `main` has no protection rules and no
   required checks, and the only workflow deploys the site.
2. **The daily reconcile reads `versions.env` from GitHub main** (public repo,
   read-only — pull, never push). Only that file. Changes to the scripts still
   reach the mini by the staged copy, so only the version number flows
   automatically.
3. **When the pin and the installed bundle differ, it installs**, but only when
   the server is idle (no active or waiting requests on `/admin/api/activity`).
   It uses the existing install path unchanged: code signature, signer pin and
   flag checks. It keeps the previous bundle as `oMLX.app.previous`.
4. **Smoke test, then keep or roll back.** `/v1/models` must answer and a
   one-token completion to `coral` (part two) must return. If either fails, it
   restores the previous bundle, restarts, and pushes `down` with the reason.
5. **It says what it did.** The push monitor's message carries the old and new
   version and the smoke-test result, so a quiet success is still visible.

**What the Renovate PRs become.** Renovate still notices the release and opens
the PR; nobody has to merge it. The PRs stay useful as a record and a brake:
every upgrade is a merged PR in history, closing one holds that version, and
reverting one rolls back. Merging by hand remains the way to take a release
sooner than the wait allows, as #157 did for Qwen4.

**What still guards the mini** is the signer check, unchanged: the download must
carry oMLX's developer signature or it is not installed. Auto-merge removes only
the step where a person reads a one-line version bump.

This **reverses one row** of the risk table in [MAC_MINI.md](MAC_MINI.md)
("upgrade the runtime: report + alert only") for oMLX only. Ollama, the dormant
rollback runtime, stays manual. The grading that justifies it is unchanged:
[HARDWARE_FAILURE.md](HARDWARE_FAILURE.md) puts the mini at "AI chat only,
nothing else depends on it". What is trusted does not change either; only who
presses the button does.

Measured twice, on 2026-12-01 and 2026-12-08: an upgrade reuses the SSD cache
(46,307 of 46,312 tokens cached on the first call after it) and decode does not
move. So an unattended upgrade costs the household a restart of a few seconds,
not a round of cold prefills.

---

## 3. Part two — models are tried in the dashboard, behind two names

### The two names

| Name | Means | Who calls it |
| --- | --- | --- |
| `coral` | the house model | Open WebUI members, the agents, the smoke test |
| `coral-trial` | whatever is being tried; unset when nothing is | you, side by side with `coral` |

Both are oMLX aliases, so they move between models without any client
changing. Nothing outside the mini ever names a model folder again.

### Trying a model: no PR, no SSH, no NUC run

1. **Download it** from the dashboard (`/admin` on the mini).
2. **Set its options** from its model card. For Qwen4 that was Trust Remote Code,
   SSD N-gram Offload and MTP.
3. **Give it the alias `coral-trial`.** It appears in Open WebUI next to `coral`.
4. **Compare** in one Open WebUI chat with both models, and run the dashboard's
   benchmark for numbers.
5. **Keep it:** clear `coral` on the old model, set `coral` on the new one.
   Because an alias belongs to one model, that is two calls, with a few seconds
   between them when `coral` answers nothing.
   **Roll back:** the same move, the other way. The old model stays on disk until
   it is deliberately deleted.
6. **Drop it:** delete it from the dashboard.

While a trial runs, the two models usually cannot both stay in memory (on
2026-12-08: 16.4 + 21.0 GB plus conversations, against a 42 GB ceiling). oMLX
swaps them, about 5 s per load, and whoever asks for the other model waits for
it.

### The repo records; it stops gating

- **The reconcile reports what `coral` points at**: "coral →
  Qwen4-35B-A3B-oQ4e-mtp @ b2ba2a33, pinned / not pinned". A `coral` that
  resolves to nothing is a finding, because the house has no model.
- **A promote verb** (`install.sh --promote coral`) reads the model behind
  `coral`, checks the files on disk against the SHA-256s Hugging Face lists for
  the recorded revision, and prints two things to commit: the
  `omlx-models.txt` line and that model's settings. Promotion is a record, made
  after the decision, not a gate before trying.
- **The model's settings become declared.** Today none are. The current model's
  MTP and KV-cache settings exist only in oMLX's own settings file on the mini,
  so a rebuilt mini would serve it with defaults. A declared settings file that
  `--fetch-omlx-models` applies through the admin API closes that gap.

### What members see

**`setup.sh` stops mirroring `/v1/models`.** Today it routes every model the
mini lists, which on 2026-12-08 would have put the DFlash drafter (not a chat
model) in members' model list. It routes the two declared names instead.
**Members never see `coral-trial`** (decided 2026-12-08): it reaches admins only,
through Open WebUI's per-model access control.

---

## 4. What changes, file by file

All inside the existing `host/mac-mini/` scripts and the New API block of
`setup.sh`. No new module.

| File | Change |
| --- | --- |
| `renovate.json` | auto-merge rule for `jundot/omlx` only |
| `host/mac-mini/ollama-reconcile.sh` | read the pin from main; apply an oMLX upgrade when idle, smoke-test and roll back; report `coral`'s model and revision. About +150 lines on 504, so worth renaming it `mini-reconcile.sh` while it is open |
| `host/mac-mini/install.sh` | the oMLX install becomes a function the reconcile can call; new `--promote`; `--fetch-omlx-models` applies declared settings and aliases |
| `host/mac-mini/omlx-models.txt` | each line gains its alias; plus a settings file next to it |
| `setup.sh` | route `coral` and `coral-trial`, not whatever `/v1/models` lists |
| `docs/MAC_MINI.md` | risk-table row, and this doc folded in once built |

**Done by hand ahead of the build, 2026-12-08:** Qwen4 became the house model
under the alias `coral`, Qwen3.8 was deleted from the mini, and
`omlx-models.txt` declares Qwen4. Open WebUI had no per-model settings and no
member defaults naming the old model, so nothing there needed moving. Members'
past chats keep their history; continuing one means picking `coral` in it once.
The agents are not built yet, so they start on `coral`.

---

## 5. Where the agent fits

[AGENT.md](AGENT.md)'s first example of what the agent is for is *"update
yourself to Qwen 3.x"*. With this in place that request is a short list of
admin-API calls: download, apply the model card's settings, set
`coral-trial`, run the benchmark, report. Moving `coral` waits for an approval.
Nothing here needs the agent, but the agent needs this, and none of it is
agent-specific: the dashboard steps above are the same calls made by hand.

---

## 6. Decisions (2026-12-08)

1. **oMLX upgrades install themselves**, with smoke test and rollback. Yes.
2. **The names** are `coral` and `coral-trial`.
3. **Members never see `coral-trial`**; admins only.
4. **No copy of the house model off the mini.** The question arose because
   Qwen3.8's pinned revision (`49c1d60`) was deleted upstream, leaving the mini's
   16 GB as the only copy. It became moot when Qwen3.8 was retired the same day.
   The lesson stands in `omlx-models.txt`: a pin records what was chosen; it
   cannot bring it back.

---

## 7. The measurements this rests on (2026-12-08)

Same scripts, same day, oMLX 0.8.6rc1, M4 Pro 48 GB.

| | Qwen3.8-27B (house) | Qwen4-35B-A3B, MTP |
| --- | --- | --- |
| Memory, weights loaded | 16.4 GB | 21.0 GB (n-gram table on SSD) |
| Decode, short prose | 26–29 tok/s | 75–79 tok/s |
| Decode, prose after a 12k-token prompt | 21–23 tok/s | 69–72 tok/s |
| Cold read of a 46k-token conversation | 418 s | 58 s |
| Back to a conversation / after a restart | 1 s / 6 s | 1 s / 7 s |

**Long conversations, Qwen4 with MTP, about 231k tokens:**

| | Result |
| --- | --- |
| Cold read | 310 s (about 40 minutes on the house model, estimated from its 46k rate; not run) |
| Next turn | 8 s |
| Back to it after another 231k conversation | 4 s |
| After a restart | 9 s |
| Peak memory during the run | 36.9 GB of the 42 GB ceiling; no memory errors |

One conversation of that size fits. Two at once probably would not, so long
contexts still need the agents' context windows set below the model's limit.

**Several requests at once, Qwen4 with MTP:**

| | Result |
| --- | --- |
| One chat alone (512 tokens) | 8.4 s, 71.5 tok/s |
| The same chat while two cold 46k prompts are read | **50.9 s**, 11.5 tok/s; the prompts took 113 s and 134 s |
| Three chats at once | 35–40 tok/s each, 88.8 tok/s in total |

A member's chat still waits while an agent reads a cold prompt, as it did on the
house model (58 s behind one 46k read, October). What changed is how long that
lasts: about two minutes for two cold 46k reads, instead of about fourteen.

**DFlash**, the alternative to MTP: slower on prose for one request (66–71
tok/s), and only 5% ahead with three chats at once (93.7 tok/s in total). Not
worth its extra download and its network fetch at load time on this box.

Two behaviours found along the way that the build has to respect:

- **Changing a load-time setting on a loaded model unloads it**, and requests
  that arrive before it reloads are refused (`409 … unload is pending`).
  Trust Remote Code, MTP and DFlash are load-time settings; per the source, an
  alias is not. So set a model's options before it carries `coral`, never on the
  house model while it is in use.
- **All models share one SSD cache limit** (300 GB, since oMLX 0.8.4). A trial
  model's long conversations push out the house model's cached ones.

---

## 8. Not in scope

- What is trusted. The signer pin, signature check and flag check stay as they
  are.
- Speculative-decoding choices per model. They are model settings, set from the
  model card and measured, not a repo concern.
- Ollama. It stays installed, stopped and manual.
