# Mini upgrades — the runtime by itself, models from the dashboard

How the Mac mini's inference server and its model change, and how to make both
routine instead of a coding session each time.

**Status:** built and tested on the mini 2026-12-08 (§4), live since
2026-12-09; decisions in §6. The NUC's drift monitor ignores commits that
change only `host/mac-mini/` (§9).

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

**Now:**

1. **Renovate auto-merges `jundot/omlx` bumps**, after that package's existing
   7-day minimum release age. That package only; everything else stays
   human-merged. Nothing blocks the merge: `main` has no protection rules and no
   required checks, and the only workflow deploys the site. The rule sets
   `ignoreTests`, because Renovate otherwise waits for checks that never
   report, and `platformAutomerge: false`, so it merges by itself.
2. **The daily reconcile reads `OMLX_VERSION` from GitHub main** (public repo,
   read-only — pull, never push). Only that value. The signer it must carry,
   `OMLX_TEAM_ID`, still comes from the copy on the box, and changes to the
   scripts still reach the mini by the staged copy.
3. **When the pin and the installed bundle differ, it installs**, but only once
   the server is idle: no active or waiting requests and nothing loading, per
   `/admin/api/activity`, polled for up to 15 minutes, otherwise tomorrow.
   `omlx-upgrade.sh` does the work: code signature, signer pin and flag checks
   before anything changes, then a swap that keeps the old bundle as
   `oMLX.app.previous`.
4. **Smoke test, then keep or roll back.** A new server process must answer
   `/v1/models`, and `coral` must return one token within five minutes. If
   either fails, the previous bundle goes back and the server restarts on it.
   The failed version is recorded and not tried again until the pin moves or
   someone runs `install.sh --install-omlx`.
5. **It says what it did.** The push message names the version and the house
   model every morning, and after an upgrade adds "upgraded oMLX 0.8.5 →
   0.8.6rc1". A rollback is a finding, so it alerts.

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
3. **Give it the alias `coral-trial`.** It appears in Open WebUI next to `coral`,
   for admins only.
4. **Compare** in one Open WebUI chat with both models, and run the dashboard's
   benchmark for numbers.
5. **Keep it:** clear `coral` on the old model, set `coral` on the new one.
   Because an alias belongs to one model, that is two calls, with a few seconds
   between them when `coral` answers nothing.
   **Roll back:** the same move, the other way. The old model stays on disk until
   it is deliberately deleted.
6. **Record it:** on the mini, `~/.coralstack/omlx-promote.sh coral`. Commit the
   line it prints in `omlx-models.txt`, in place of the old model's. Until then
   the morning report notes that `coral` is not the declared model.
7. **Drop it:** delete it from the dashboard.

While a trial runs, the two models usually cannot both stay in memory (on
2026-12-08: 16.4 + 21.0 GB plus conversations, against a 42 GB ceiling). oMLX
swaps them, about 5 s per load, and whoever asks for the other model waits for
it.

### The repo records; it stops gating

- **The reconcile reports what `coral` points at**: "coral =
  Qwen4-35B-A3B-oQ4e-mtp@b2ba2a3" in every morning's message, plus "on trial:
  …" while something has `coral-trial`. A `coral` that resolves to nothing is a
  finding, because the house has no model; one that is not the declared model
  is a note.
- **`omlx-promote.sh coral`** reads the model behind `coral`, checks every file
  on disk against Hugging Face's hashes for the revision it was downloaded at,
  and refuses on anything missing, different or extra. Then it writes the
  revision beside the model and prints the `omlx-models.txt` line to commit,
  settings included. It changes nothing on the server. Promotion is a record,
  made after the decision, not a gate before trying.
- **The model's settings are declared** on its line in `omlx-models.txt`:
  `model_alias=coral trust_remote_code=true qwen4_ple_ssd_offload=true
  mtp_enabled=true`. `install.sh --fetch-omlx-models` applies them after a
  download and `--apply-omlx-settings` applies them alone, sending only what
  differs. The reconcile reports a model running with different settings and
  never fixes it itself, because a load-time setting unloads the model.

### What members see

**`setup.sh` no longer mirrors `/v1/models`.** It used to route every model the
mini listed, which on 2026-12-08 would have put the DFlash drafter (not a chat
model) in members' model list. It routes the two fixed names instead, whether
or not a model answers to `coral-trial` at the time.

**Members never see `coral-trial`** (decided 2026-12-08), and nothing has to be
built for it. In the Open WebUI on the NUC (0.13.5), a model with no entry
under Admin Panel → Settings → Models is shown to admins only.

**The flip side: `coral` needs one entry, shared with everyone, and `setup.sh`
makes it.** On 2026-12-08 Open WebUI had no model entries at all, and one
account, the admin's, so the first member would have found an empty model list.
Open WebUI 0.13.5 has no setting that shows models without an entry to
everyone. A one-time step in the admin page would be forgotten, so `setup.sh` runs
`services/open-webui/share-model.py coral` inside the Open WebUI container on
every run:

- **No entry:** it makes one, named `coral`, shared with everyone, with no other
  settings, so the model list looks as before.
- **An entry members can see:** nothing.
- **An entry members cannot see, or one switched off:** a warning, and no change,
  so a choice made in the admin page is never undone.
- **Nobody signed in as admin yet** (a new box): a warning to sign in and re-run.

It signs in as the first admin with a five-minute token signed by the
instance's own `WEBUI_SECRET_KEY`. The token carries the same claims as the one
Open WebUI makes when it runs a scheduled automation as a user. Nothing new is
stored or pasted. That token shape is Open WebUI's own and could change with an
upgrade; if it does, `setup.sh` warns and the entry can be made by hand in
Admin Panel → Settings → Models → `coral` → Access → Public. The entry belongs to
the name, so it survives every change of the model behind `coral`.

`BYPASS_MODEL_ACCESS_CONTROL=true` would have been one line, but it shows every
model to everyone, `coral-trial` included.

---

## 4. What was built, file by file

All inside `host/mac-mini/`, `setup.sh` and one script for Open WebUI. No new module.

| File | Change |
| --- | --- |
| `renovate.json` | auto-merge for `jundot/omlx` only, with `ignoreTests` and `platformAutomerge: false` |
| `host/mac-mini/mini-lib.sh` | **new.** The helpers the scripts share, moved out of `install.sh`: the chunked downloader, the launchd loader, the admin-API calls, the idle and smoke checks, the `omlx-models.txt` parser and settings application. Nothing in it exits, so the reconcile can use it |
| `host/mac-mini/omlx-upgrade.sh` | **new.** One version in: download, signature, signer, flag check, swap, restart, smoke test, rollback. Exit 0 / 1 nothing changed / 2 rolled back / 3 rollback failed |
| `host/mac-mini/omlx-promote.sh` | **new.** The end of a trial: verify the model behind an alias, print its line |
| `host/mac-mini/ollama-reconcile.sh` | reads the pin from main and, with `--apply`, upgrades; reports `coral`, `coral-trial` and settings drift. Not renamed: that touches the launchd label, the monitor and the docs, so it is its own change |
| `host/mac-mini/install.sh` | `--install-omlx` calls `omlx-upgrade.sh`; new `--apply-omlx-settings`; `--fetch-omlx-models` reads the new line format and applies settings; installs the new scripts; defines `warn`, which it had been calling without ever defining |
| `host/mac-mini/omlx-models.txt` | the house model's line carries its alias and three settings |
| `host/mac-mini/omlx.env.example` | `OMLX_AUTO_UPGRADE`, the off switch |
| `setup.sh` | routes `coral` and `coral-trial`; warns if the mini answers without a `coral`; makes `coral`'s shared entry in Open WebUI |
| `services/open-webui/share-model.py` | **new.** Run by `setup.sh` inside the Open WebUI container: gives a model an entry shared with everyone, once, and only reports an entry that already exists |
| `docs/MAC_MINI.md`, `docs/AI_GATEWAY.md` | the risk-table row, the file list, what the reconcile checks, the gateway's routes |

### Tested on the mini, 2026-12-08

From a staged copy of the working tree, with its monitor push removed, so the
06:35 timer kept running the installed scripts throughout.

| Test | Result |
| --- | --- |
| Reconcile, report only | green: `omlx 0.8.6rc1 serving (coral = Qwen4-35B-A3B-oQ4e-mtp@b2ba2a3)`; the pin read from GitHub main |
| Reconcile against a file declaring `mtp_enabled=false` and another alias | finding for the setting, note for `coral`; a matching `top_k` not reported |
| `omlx-promote.sh coral` | all 22 files match, in 15 s; printed the line now committed |
| The same with an extra `.py` file in the model folder | refused, nothing written |
| Settings: the real file / `is_favorite` on and off / an unknown setting / a model not on the box | nothing sent / set and cleared, the model stayed loaded / refused with the server's reason / warned |
| Reconcile `--apply`, pin 0.8.5, forced smoke failure | installed 0.8.5, `coral` replied, rolled back to 0.8.6rc1, recorded the failure. 2 min 13 s including the download |
| The same again | no attempt; a finding naming the failure |
| `omlx-upgrade.sh 0.8.5` | installed, `coral` replied, 0.8.6rc1 kept as the previous bundle. 1 min 26 s |
| Reconcile `--apply` with the real pin | `upgraded oMLX 0.8.5 → 0.8.6rc1`, green, failure record cleared. 1 min 31 s |
| After all of it | Qwen4's settings intact; a chat through the NUC's gateway answered |

The downgrade exists only to give the upgrade path a real version change to
test. Nothing here is built to support downgrades.

### Tested on the NUC, 2026-12-09

`share-model.py` against the live Open WebUI (0.13.5), the second time through
`docker compose exec -T` exactly as `setup.sh` runs it.

| Test | Result |
| --- | --- |
| First run | made the `coral` entry, shared with everyone (one grant: anyone may read) |
| Second run | nothing printed, exit 0 |
| `coral` made private through the API, then run | warning naming the admin-page fix, exit 1, entry left private |
| Shared again, then run | nothing printed, exit 0 |
| The admin's model list afterwards | `coral`, still named `coral`, now with its entry |

Not tested: a member's own view. The box has one account, the admin's. A member
seeing `coral` and not `coral-trial` rests on Open WebUI's model filter, read in
its 0.13.5 source, and on the grant shown above.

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
   **Members see `coral` without anyone remembering a step** (2026-12-09):
   `setup.sh` makes its shared entry in Open WebUI.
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

---

## 9. The NUC's drift monitor and auto-merged pins (decided 2026-12-09)

An auto-merged pin is a new commit on `main` that the NUC has not pulled. The
NUC's drift check (`services/drift/drift-check.sh`) used to report exactly
that, "1 commit(s) behind origin/main — merged but not deployed", until someone
ran `git pull` there, so every oMLX release that installed itself on the mini
would also have turned the drift monitor red.

**Decided: the drift check stays green for commits that change only
`host/mac-mini/`**, which the NUC never runs. When the box is strictly behind,
the check asks GitHub's compare API, anonymously and read-only, which files the
newer commits change. If all of them are under `host/mac-mini/`, it reports
"in sync for what this box runs", and how many commits `main` is ahead. Any
doubt keeps the old finding:

- GitHub doesn't answer.
- The box has diverged from `main`.
- A file is renamed into or out of `host/mac-mini/`.
- GitHub's list of files may be cut short (300 or more files).

The next commit that changes anything else turns the monitor red as before,
counting the mini-only commits with it. `DRIFT_IGNORE_PATHS` holds the
prefixes; set it empty to turn the rule off.

Rejected: treating the red monitor as the reminder to pull (a monitor that is
red for a non-event gets ignored), and turning auto-merge off (it was the point
of part one).
