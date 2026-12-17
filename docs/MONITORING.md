# Monitoring & alerting

What is being watched, how a problem reaches a human, and — stated plainly —
what is still not covered.

The guiding distinction: **a dashboard is not an alert.** Uptime Kuma renders a
beautiful green grid that nobody is looking at when a drive starts failing at
3am. Everything below is arranged so that a problem *pushes* to a person.

> **A second distinction, learned the hard way: one push is not an alert
> either.** Kuma notifies on state *changes*, so a monitor left at
> `resend_interval = 0` reports a condition once and then goes quiet while it
> stays true. Measured 2026-10-14: that is exactly what the Mac mini's
> reconcile monitor did — one notification on 2026-09-17, then 28 days of a
> finding that could not self-heal, arriving nowhere. The fix is per-monitor
> and is [documented below](#the-alert-that-only-speaks-once).

Related: [HARDWARE_FAILURE.md](HARDWARE_FAILURE.md) (what to do when a finding
lands) · [RECOVERY.md](RECOVERY.md) (power loss) · [BACKUPS.md](BACKUPS.md).

## The pieces

| Piece | Where | Watches | Alerts via |
| ----- | ----- | ------- | ---------- |
| **Uptime Kuma** | apps VM, `status.${BASE_DOMAIN}` | Service reachability; receives push heartbeats | Its own notification channels |
| **Backup dead-man's-switch** | `services/backup/backup.sh` | That the nightly backup actually completed | Pushes to a Kuma **Push** monitor on success; silence = alert |
| **SMART (apps VM)** | `services/smart/` container | The TerraMaster — the disk with the photo blobs | Pushes up/down **with the reason** to a Kuma Push monitor |
| **SMART (Proxmox host)** | `services/smart/host/`, systemd timer | The NUC's internal SATA SSD — Proxmox + both VMs' disks | Same, via the public `status.` URL |
| **Deploy drift** | `services/drift/` container | That the box's checkout matches the repo — right branch, nothing uncommitted, nothing unpushed | Pushes up/down **with the reason** to a Kuma Push monitor |
| **Ollama reconcile (Mac mini)** | `host/mac-mini/`, launchd timer | That the inference host matches the repo — version pin, declared models, the LaunchAgent env | Same, via the public `status.` URL |
| **Front door** | `services/autokuma/monitors/front-door.toml.template`, only when `PROXY_PROTOCOL_FROM` is set | That the shared SNI router in front of this box (Atoll's switchboard here) accepts TCP 443 | A Kuma TCP monitor |
| **AutoKuma** | `services/autokuma/` | Nothing — it *declares* the monitor set, reconciling Kuma against `.toml` files in this repo | n/a |

Two SMART runners is not redundancy, it's coverage: **the apps VM physically
cannot see the host's internal SSD.** From inside the VM that disk is a virtio device with no
SMART data behind it. Neither runner covers the other's disks.

### Installing the host runner (there is no `git` on the Proxmox host)

`services/smart/host/install.sh` says to run it "from a checkout of this repo",
but the hypervisor has no `git` and deliberately keeps no checkout — one more
checkout is one more thing that can drift, and the drift monitor only watches
the apps VM. Copy the files it needs instead, from your workstation:

```bash
ssh proxmox 'rm -rf /tmp/coralstack-smart && mkdir -p /tmp/coralstack-smart'
scp -r services/smart/smart-check.sh services/smart/host proxmox:/tmp/coralstack-smart/
ssh proxmox 'bash /tmp/coralstack-smart/host/install.sh'
```

Then set `SMART_DEVICES` and `HEALTHCHECK_URL` in `/etc/coralstack/smart.env`
and re-run `systemctl start coralstack-smart.service`. The push URL must be the
**public** `https://status.${BASE_DOMAIN}/api/push/<token>` — the host is not on
the docker network, so the container name won't resolve. Upgrades are the same
three commands.

## Setup

Uptime Kuma is already deployed and reachable at `status.${BASE_DOMAIN}`. What
remains is configuration, which lives in Kuma's own SQLite DB — **there is no
config-as-code path for it**. That's the same limitation that got Homarr
removed from the stack (see the dashboard row in [ROADMAP.md](ROADMAP.md)), and
it's why this section is a checklist to work through in the UI rather than a
file to deploy.
That makes this database the **only** source of truth for the config you're
about to build, which is why the nightly backup dumps it through SQLite's online
`.backup` API rather than relying on a raw copy of the data directory.

**This was measured, not assumed.** On a throwaway Kuma 2.4.0 instance with two
monitors configured, copying `kuma.db` on its own — what a plain file-level
backup captures — yielded **zero monitors**. The same copy taken together with
its `-wal` sidecar had both. Kuma runs SQLite in WAL mode, and at that point the
main database was 61 KB against a 1.4 MB write-ahead log: essentially the entire
configuration was living in the file a naive copy leaves behind. Do the setup
once; the `.backup` dump is what stops you doing it twice.

### 1. A notification channel — do this first

Without one, none of the rest alerts anybody.

**Settings → Notifications → Setup Notification.** Pick something that reaches
a phone. Options that need no third-party account: **ntfy** (`ntfy.sh` with a
private random topic, or self-hosted later), or SMTP if you already have a
relay. Then **enable it as the default** and tick it on every monitor you
create below. Be aware that "default" only reaches monitors created *through
Kuma's own UI* — one built by AutoKuma is not covered, which is measured below.

Test it with Kuma's own Test button before trusting it. An untested
notification channel is the same as no notification channel.

**This step stays manual on purpose.** AutoKuma can define notifications, but
its own docs mark that support **experimental and subject to change** — and
this is the one piece of config whose silent breakage means every other alert
goes nowhere. Monitors are declarative; the channel that carries them is worth
clicking once and testing.

> **On this host: done.** Read from Kuma's DB on 2026-09-04 — one channel,
> type `ntfy`, `https://ntfy.sh`, auth `none`, active, **is_default set**.
> Note that "is_default" does **not** carry over to monitors AutoKuma creates
> — see the measured finding under *Deploy drift* below; that attachment is a
> manual step after every new `.toml`.
>
> **Attachment, re-measured 2026-10-14: all 12 monitors have exactly one
> notification each**, the channel above. The manual step has been done, and
> there is no monitor on this host wired to nothing. Worth stating plainly
> because the measured finding below — that monitor #12 *landed* unattached —
> reads forward too easily as "#12 is unattached", and once did: it sent one
> diagnosis of the mini's 28-day silence down the wrong path. The channel was
> attached, it fired, and it fired correctly. What was wrong was
> `resend_interval`, and it is [a different section](#the-alert-that-only-speaks-once).

#### How the channel is tuned — and why both priorities at 5 is a mute risk

Two properties of the channel, neither of which lives in this repo (it is
hand-clicked, for the reasons above) and both of which change how often a
phone buzzes.

**Priorities. Measured 2026-10-14: `ntfyPriority = 5` and
`ntfyPriorityDown = 5`** — ntfy's maximum, which bypasses Do Not Disturb. In
Kuma's ntfy provider `ntfyPriority` is the *base*, used for recoveries, and
`ntfyPriorityDown` overrides it when a monitor is DOWN. Both at the maximum
means a **recovery pages as urgently as a failure, so one flap pages you
twice**. The Edge (public TLS) monitor did exactly that on 2026-08-30, twice in
one evening.

That was already a nuisance. It becomes the thing that undoes the section
below: alerts now **repeat**, so a 5/5 channel is a Do-Not-Disturb-bypassing
alarm that returns every day until the finding is cleared. That is the single
most reliable way to get a channel muted, and a monitor you mute is a monitor
you don't have.

**Recommended, in the same change as the resend intervals:**

| Field | Now | Set to | Why |
| --- | --- | --- | --- |
| `ntfyPriorityDown` | 5 | **4** (high) | Still breaks through — heads-up banner, sound, vibration — but respects Do Not Disturb. Nothing in this stack is a true page: the most urgent finding here is a drive in pre-failure, whose remediation window is days. A 3am wake-up buys nothing a 7am one doesn't, and reserving 5 for nothing keeps 5 meaning something. |
| `ntfyPriority` (recovery) | 5 | **2** (low) | A recovery is a receipt, not an interruption. At 2 it lands silently in the shade, where it is still there to read. This is what stops a flap costing two urgent pushes. |

One mechanism worth knowing before touching these: `ntfyPriorityDown` is only
consulted if it is set. Blank it and Kuma derives the down priority as
`base + 1` capped at 5 — so dropping the base to 2 while clearing the down
field would quietly give you 3, not 4. Set both explicitly.

Change them in **Settings → Notifications**, edit the channel, and use Kuma's
**Test** button afterwards. The test send uses `ntfyPriority`, the base — so it
exercises the recovery priority, not the down one.

**The topic is the only credential.** `ntfy.sh` with auth `none` means anyone
who learns the topic can both read your alerts and publish fake ones. Treat it
like a push token: Tier-2, Vaultwarden.

### The alert that only speaks once

**This is the push-monitor alerting contract, and it was wrong.** Everything in
this document that says a check "pushes up/down with the reason" is accurate
about the push and silent about what happens next. What happens next is:
nothing.

Kuma sends a notification when a monitor **changes state**. While a monitor
stays down it sends nothing further, unless `resend_interval` is set. All five
push monitors shipped with `resend_interval = 0`.

**Measured 2026-10-14, from Kuma's SQLite on the apps VM.** Monitors 1 (SMART
apps VM), 2 (SMART Proxmox host), 5 (Nightly backup), 11 (Deploy drift) and 12
(Ollama reconcile) were all `interval = 172800, retry_interval = 60,
resend_interval = 0`. Monitor #12 is the proof case: **two** `important`
heartbeats in its entire history — up 2026-09-04 06:00 UTC, down 2026-09-17
13:35 UTC — followed by 41 more down beats with `important = 0`. One ntfy push
went out, 28 days before it was noticed, naming a version skew that cannot fix
itself. The reconcile ran every morning. The monitor was red every morning. The
channel was attached and working. Nobody was told twice.

This is the failure shape worth naming, because it is not the obvious one. The
check ran. The push arrived. The monitor went red. The notification fired. Every
layer did its job, once, and the aggregate behaved like a layer that wasn't
there.

**The unit is down beats, not minutes.** `resend_interval = N` re-notifies
after N consecutive down beats, from Kuma 2.4.0's own source — `++downCount`,
then `downCount >= resendInterval` notifies and resets, implemented identically
in `server/model/monitor.js` for polled monitors and
`server/routers/api-router.js` for pushed ones. Since every producer in this
repo runs daily, `N` reads as roughly *days* while the checker is alive — and
as `2N` days once it has stopped, because then the only down beats are Kuma's
own 48-hourly "no heartbeat in the time window". Chosen values, and the
reasoning for each, are in
[services/autokuma/monitors/_README.md](../services/autokuma/monitors/_README.md).

#### AutoKuma applies this in place — but only from 2.1.0-rc.2

Worth confirming rather than hoping, since the five monitors in question were
created in August and September. **AutoKuma updates them in place — and the
version decides whether that includes this field.** The source-reading below is
correct and was still not enough: the stable `:2` image drops
`resend_interval` for TCP-port and push monitors, so on the deployed 2.0.0 all
five were silently unaffected — a changed `interval` landed in under 10 seconds
while `resend_interval` stayed 0 (measured 2026-10-15). Pinning 2.1.0-rc.2 made
the same TOMLs apply in 12 seconds. Read from AutoKuma's source: its sync merges the declared entity over the current one
with `serde_merge::omerge(current, new)` — so a declared value wins — and calls
`edit_monitor` whenever the merge differs from what Kuma holds.
`resend_interval` is a first-class field on its monitor model (serialized as
`resendInterval`, with `resend_interval` accepted in TOML). No create-only
caveat and no manual step — **from 2.1.0-rc.2 onward.**

> **One non-obvious thing this leans on, flagged because the margin is
> narrow.** Kuma's `editMonitor` handler unconditionally runs
> `DELETE FROM monitor_notification WHERE monitor_id = ?` and then re-inserts
> from the `notificationIDList` in the payload. An edit that omitted that field
> would therefore **strip the channel from the monitor it just updated** —
> silently, leaving it green and mute. It does not happen here because Kuma
> includes `notificationIDList` in the monitor list AutoKuma reads, and
> `omerge` preserves fields the `.toml` does not declare, so the attachment is
> read back and written back unchanged. That was reasoned from both codebases
> rather than observed — and it has now been observed: immediately after
> 2.1.0-rc.2 edited all five push monitors, all 12 monitors still held exactly
> one notification each. The attachment survives. Run the check below after any
> AutoKuma version change regardless, because this is the failure that would
> look like success.

**Deploying a change to these fields**, and verifying it where it counts:

```bash
# On the box, after `git pull`: re-render the templates and restart AutoKuma.
./setup.sh                        # renders monitors/ into $DATA_PATH/autokuma/monitors
docker compose restart autokuma
```

Then read it back out of Kuma's DB — the file is the declaration, not the
result. There is no `sqlite3` binary on the apps VM, so use python3, read-only.
Save this as `check-resend.py` and run it with the DB path as its argument:

```python
import sqlite3, sys
c = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
q = ("select m.id, m.name, m.resend_interval, count(n.notification_id) "
     "from monitor m left join monitor_notification n on n.monitor_id = m.id "
     "where m.type = 'push' group by m.id order by m.id")
for row in c.execute(q):
    print(row)
```

```bash
python3 check-resend.py "$DATA_PATH/uptime-kuma/kuma.db"
```

Expect the chosen `resend_interval` on each push monitor **and a notification
count of 1** — that second column is the narrow margin above, checked.

> **If you restart Uptime Kuma as part of this, restart AutoKuma after it.**
> A Kuma restart leaves AutoKuma logged out and syncing nothing, container
> still `Up`, every monitor still green — the 2026-08-30 case, documented under
> *Deploy drift* below. `docker compose restart autokuma`.

### 2 & 3. The monitors — declared in this repo, not clicked

**These are config-as-code.** [services/autokuma/monitors/](../services/autokuma/monitors/)
holds the monitor set as `.toml` files; the `autokuma` service reconciles Kuma
against them. You do not create these by hand, and you do not re-create them
after a rebuild — AutoKuma puts them back.

| Monitor | Type | Target |
| ------- | ---- | ------ |
| Pocket ID | HTTP | `http://pocket-id:1411` |
| Vaultwarden | HTTP | `http://vaultwarden:80/alive` |
| Ente (museum API) | HTTP | `http://ente-museum:8080/ping` |
| Ente (web) | HTTP | `http://ente-web:3000` |
| Jellyfin | HTTP | `http://jellyfin:8096/health` |
| Open WebUI | HTTP | `http://open-webui:8080` |
| Edge TLS (Caddy, in-network) | HTTP | `https://id.${BASE_DOMAIN}` — **resolves internally to Caddy, does not leave the bridge.** See below |
| Contacts (Radicale) | HTTP | `https://dav.${BASE_DOMAIN}/uptime-kuma/`, 401 only: up, and still asking for a password. Also red when latchkey, which checks the passwords, is down |
| Leavers lose access (latchkey sync) | HTTP | `http://latchkey:8081/healthz/sync`: Pocket ID still tells latchkey who has left. Red after three hours without a sync, or when it has said that everybody left: [CONTACTS_CALENDAR.md §3](CONTACTS_CALENDAR.md#device-passwords-latchkey) |
| Admin gate: … is locked (eight) | Keyword | each `admin.${BASE_DOMAIN}` name. Green only while the gate refuses a visitor. Red means open, or no answer: look at once |
| Nightly backup | Push | dead-man's-switch |
| SMART (apps VM) | Push | dead-man's-switch |
| SMART (Proxmox host) | Push | dead-man's-switch |
| Deploy drift (apps VM) | Push | dead-man's-switch |
| Ollama reconcile (Mac mini) | Push | dead-man's-switch |

To change the monitor set, edit a file and redeploy. To add one, drop in a new
`.toml`. **Keep filenames stable** — the filename is AutoKuma's ID for the
monitor, so renaming a file orphans the old monitor and creates a new one.

#### The push tokens are pinned, which removes the copy-paste step

Push monitors normally mean: create the monitor in the UI, copy the token Kuma
generated, paste it into a config file. AutoKuma can **pin** the token instead,
so `setup.sh` generates it first and wires both ends — the monitor definition
*and* `HEALTHCHECK_URL` in [services/backup/.env](../services/backup/.env.example)
and [services/smart/.env](../services/smart/.env.example). Nothing to copy.

Some things to know:

- The token format is enforced: **exactly 32 characters, letters and digits**.
  A malformed one is not a loud failure — AutoKuma skips the monitor and logs a
  `WARN` each sync cycle, so it just never appears. If a push monitor is
  missing, read `docker logs autokuma` before anything else.
- Tokens are **secrets**. Anyone holding one can post a fake "all is well"
  heartbeat and keep a monitor green while the real job fails. That's why the
  push definitions are `.toml.template` files rendered on the box, and why
  nothing rendered is ever committed.
- `setup.sh` fills `HEALTHCHECK_URL` only when it is **blank**. If you've
  pointed one at healthchecks.io or elsewhere deliberately, it says so and
  leaves it alone rather than overwriting your choice.
- **Two hosts are wired by hand, and that isn't a hole in the automation.**
  The Proxmox hypervisor and the Mac mini are not on the coralstack docker
  network, so `http://uptime-kuma:3001` doesn't resolve there and `setup.sh`
  has no file on those boxes to write into. It prints the public
  `https://status.${BASE_DOMAIN}/api/push/<token>` form at the end of its run
  instead — steps 5 and 6 — to be pasted into `/etc/coralstack/smart.env` and
  `~/.coralstack/ollama.env`. **Leaving one blank fails quietly:** the check
  still runs and still exits non-zero on the box, but nothing is listening, so
  the finding reaches nobody and the monitor lapses into "no heartbeat" rather
  than naming the problem.

#### ⚠️ AutoKuma's `/data` volume is load-bearing

AutoKuma remembers which Kuma monitor belongs to which definition in
`/data/autokuma.db`, and **the image declares no volume of its own**. Without
the persistent mount in
[its compose file](../services/autokuma/docker-compose.yml), every `compose up`
that recreates the container forgets those mappings and creates a **second copy
of every monitor**. Measured: the count went 3 → 5 on one recreation, then held
at 5 across two more once `/data` persisted. Duplicates don't self-heal —
AutoKuma only manages what it remembers — so orphans must be deleted by hand.

### Deploy drift — the monitor that watches the deploy itself

Every other monitor here asks "is the service up?". This one asks a different
question: **is the box running what the repo says it is?**

The deploy model ([DEPLOY_ARCHITECTURE.md](DEPLOY_ARCHITECTURE.md)) is one-way —
changes flow repo → box via `git pull`, and the box is a pull-only target.
Nothing enforced that. On **2026-08-28** the box was found sitting on a feature
branch carrying three commits that existed on no other machine: the only copy of
that day's storage-incident writeup lived on the disk the incident was about. A
routine `git pull` reported success and fetched nothing, because the branch had
no upstream.

That is the shape of the failure worth naming. `DEPLOY_ARCHITECTURE.md` already
specs a deploy primitive for **merged-but-not-deployed**. This is the mirror
image — **deployed-but-not-merged** — and until now only one direction was
instrumented.

The check runs daily at 06:10 and reports drift when any of these hold:

| Finding | Why it matters |
| ------- | -------------- |
| Not on the expected branch | The 2026-08-28 case. A `git pull` here is a silent no-op. |
| Uncommitted changes to tracked files | Someone edited the box directly; the change exists nowhere else. |
| Commits not pushed | **The dangerous one.** Work that exists only on this disk. |
| Behind `origin/main` | Merged but not deployed — the other direction. |

**Except when the newer commits change only what another box runs.** Renovate
merges oMLX bumps by itself and the Mac mini installs them from `main`
([MINI_UPGRADES.md](MINI_UPGRADES.md) §9). When every file the newer commits
change is under `DRIFT_IGNORE_PATHS` (default `host/mac-mini/`), the check
stays green and says how far behind it is. It asks GitHub's compare API which
files changed, and any doubt leaves the finding in place.

Untracked files are deliberately **not** flagged: the box legitimately carries
gitignored per-service `.env` files, and alerting on those daily is how a
monitor gets muted and stops being a monitor.

**It also watches AutoKuma** — the same question one layer up. The repo declares
the monitor set; AutoKuma is what makes Kuma match it. On **2026-08-30**
AutoKuma sat disconnected for about two hours after Uptime Kuma was restarted:
~1,400 failed syncs, `WARN` every five seconds, container still `Up`, every
monitor still green. Only the declarative layer was dead, and nothing noticed.
Any Kuma restart — an update, a reboot, a power cut — reproduces it.

| Signal | Catches |
| ------ | ------- |
| **Liveness** — AutoKuma rewrites `${DATA_PATH}/autokuma/data/autokuma.db/db` every sync cycle (~10s); a stale mtime means it has stalled | A disconnected AutoKuma **even when no config change is pending** — the 2026-08-30 case |
| **Agreement** — monitor files in the repo vs monitors actually in Kuma | A monitor added by hand in the UI, a `setup.sh` never re-run after a pull, a pending change never applied |

Both are skipped cleanly when their mounts are absent, so the check still runs
on hosts with no AutoKuma. Both mounts are **read-only**, and that is
load-bearing: nothing in this container may ever write to Kuma's state.

> **Notification attachment is not AutoKuma's business.** Verified 2026-08-30:
> AutoKuma reconciles the properties its `.toml` files declare and leaves
> `monitor_notification` alone, so a channel attached in the UI survives its
> syncs.
>
> **The other half of this note was wrong, and it mattered.** It claimed that
> ticking **Default enabled** additionally means any monitor AutoKuma creates
> inherits the channel. **Measured 2026-09-04 and false.** Deploying
> `ollama-mac-mini.toml` created monitor #12 with the channel active and
> `is_default` set, and it landed with **zero** notifications attached — while
> all 11 monitors that predated it were attached. Kuma's "default enabled" is a
> *frontend* convenience: its own UI pre-ticks the box when a human opens the
> new-monitor form. AutoKuma builds the payload itself and sends no
> notification list, so nothing is attached.
>
> The 11 attached monitors are not evidence against this — they were almost
> certainly attached in one go by the notification's **Apply on all existing
> monitors** checkbox, which is a different mechanism.
>
> **So every new `.toml` lands unalerted, and looks perfectly healthy doing
> it** — green monitor, real heartbeats, no route to a phone. Until AutoKuma
> also manages the notification (its `notification_name_list` references
> *AutoKuma-managed* notifications only, and that support is the experimental
> one this repo deliberately avoids), **adding a monitor is a two-step
> operation**:
>
> 1. Add the `.toml`, deploy, confirm the monitor appears.
> 2. In Kuma, attach the channel — either tick it on the new monitor, or edit
>    the notification and use **Apply on all existing monitors**, which also
>    sweeps up anything previously missed.
>
> Worth auditing periodically: a monitor with no notification is invisible in
> the dashboard, because it looks exactly like a working one.
>
> **That audit was run on 2026-10-14, and it passed: all 12 monitors have
> exactly one notification each, #12 included.** The two-step above was done.
> This note describes what happens at *creation*; it is not a statement about
> the current state, and reading it as one has already misdirected a diagnosis
> once — the mini's 28-day silence was `resend_interval = 0`, not a missing
> channel. See [The alert that only speaks once](#the-alert-that-only-speaks-once).

It is **read-only by construction** — it never fetches, checks out, or pushes.
It reads local git state and asks origin a single `git ls-remote` question
(anonymous, the repo is public), plus, when the box is behind, GitHub's compare
API which files changed (also anonymous). The repo is mounted `:ro`. A monitor that
can mutate the deploy tree is a worse problem than the drift it watches.

The rule this encodes isn't "never commit on the box" — during a live incident
the box is often the only place the diagnosis can happen. It's **"if you commit
on the box, push before you close the session."**

#### The edge monitor never tested the edge

**Measured 2026-09-04.** This monitor was described — in its own `.toml` and in
the table above — as the one exercising the whole chain: DNS, the eero forward,
OPNsense NAT, Caddy, TLS. It does none of that.

Caddy carries every vhost as a **docker network alias** (the `aliases:` block in
the root `docker-compose.yml`). That is deliberate and correct: it lets
inter-service calls using the public FQDN — Jellyfin's SSO plugin fetching
`id.${BASE_DOMAIN}/.well-known/openid-configuration`, say — resolve internally
instead of hairpinning out through the eero and back. Uptime Kuma sits on that
same network. So `https://id.${BASE_DOMAIN}` from Kuma resolves straight to
Caddy's container IP and the probe never leaves the bridge.

Confirmed by `getent hosts id.${BASE_DOMAIN}` inside the Kuma container
returning Caddy's container address. The monitor's claim contradicted a
deliberate design documented thirty lines away in the same repo.

It is still worth having — it catches "Caddy is down", "Caddy stopped routing
this SNI", and "the certificate no longer validates". It is just not an edge
check, and the honest consequence is that **§4 below has never had a stand-in.
Nothing has ever tested the public path.**

#### Caddy recreation gives this monitor a false DOWN

Also measured 2026-09-04, deploying a Caddy rebuild. Caddy came back on a new
container IP; Kuma kept probing the old one — which docker had by then
**reassigned to another container** (`music-ingest`). The monitor was not merely
failing, it was probing an unrelated service.

**The cause is a DNS cache inside Kuma.** Its image runs `nscd`, which keeps an
address for an hour. Reproduced 2026-12-01 with the Kuma image and two throwaway
containers that swapped addresses: 40 seconds later the name still gave the old
address, and the request was answered by the **other** container. Clearing the cache
(`docker exec uptime-kuma nscd -i hosts`) fixed it at once, with no restart. Docker's
own DNS is right throughout. An earlier version of this section blamed pooled
connections; that was wrong.

It is not only Caddy, and not only false DOWNs. Both happened on 2026-12-01: Ente's
two monitors went DOWN after a deploy, and after the next one the Dispatcharr tunnel's
monitor was **UP while it was checking the other tunnel**.

`setup.sh` clears the cache after every deploy. After a hand-run `docker compose up`,
run the command above.

**It was every deploy, not every Caddy change — and the cause is Docker's
default provenance attestation.** Measured 2026-10-15. The root compose set
`pull_policy: build` on caddy ("rebuild even when already present"), and a
**fully cached** rebuild still produced a new image id, so compose recreated
the container every time. `up -d --build` does the same and is no safer.

The image content was *not* changing. Two consecutive cached builds produced a
**byte-identical config blob** and **identical layer digests**; the only
difference was build metadata. Docker attaches a provenance attestation to
every build by default, recording when and how it ran, and under the containerd
image store that rides in the image index — so the digest compose keys its
recreate decision on moves on its own.

Two plausible culprits that are NOT it, both ruled out by measurement:

- **The `created` timestamp.** It was already *identical* across two builds that
  produced different ids.
- **`SOURCE_DATE_EPOCH`.** Pinning it does clamp `created` (verified:
  `1970-01-01T00:00:01Z`) and the ids still moved.

The fix is `BUILDX_NO_DEFAULT_ATTESTATIONS=1`, which `setup.sh` exports before
`up -d --build`: three builds with it produced one id, two without it produced
two. Nothing consumes the provenance — these images are built on the box and
never pushed to a registry.

**Compose's `build.provenance: false` is not a substitute.** Compose v5.1.3
accepts the field and ignores it; ids still moved. Putting the variable in
`.env` does not work either, as compose does not pass it to the builder.

It did not self-heal in five minutes; it went DOWN and fired a real
notification. The fix:

```bash
docker compose restart uptime-kuma
docker compose restart autokuma   # NOT optional — see below
```

The second command is mandatory. Restarting Kuma is exactly what left AutoKuma
disconnected for two hours on 2026-08-30, and it reproduced here: `You are not
logged in` every five seconds, container still `Up`, every monitor still green.
Confirm recovery by checking that `autokuma.db/db`'s mtime is a few seconds old.

**Fail-closed, not fail-open** — worth stating, because the alternative would be
serious. The recycled IP has to actually answer on 443 to produce a false
*green*, and nothing else in the stack listens there. Today this costs false
alarms, not false confidence. That stops being true the moment another container
binds 443.

The durable fix is to stop Caddy's container IP from moving — an `ipam` subnet
on the network plus a fixed `ipv4_address` for Caddy. It is not applied here
because docker cannot change a network's IPAM in place: the network has to be
recreated, which means taking the whole stack down. That is a deliberate
maintenance window, not a side effect of a monitoring fix.

### 4. An external check — the one that catches a dead box

Everything above runs **on the machine it is monitoring**. If the NUC dies,
Kuma dies with it and nothing alerts. This step is the only one that survives
that, and it takes about five minutes.

Pick one:

**Option A — a free hosted monitor (simplest).** Create an account on
UptimeRobot, Better Stack, or healthchecks.io and point a check at
`https://status.${BASE_DOMAIN}` every 5 minutes, with alerts to the same phone
as everything else. Privacy cost is essentially nil: the status page is already
public by design, so the provider learns nothing that isn't.

**Option B — a cron on a machine somewhere else.** Any always-on box outside
this house — a friend's server, a cheap VPS, a future co-op member's node:

```bash
*/5 * * * * curl -fsS -m 15 https://status.<BASE_DOMAIN> >/dev/null || \
  curl -fsS -d "coralstack unreachable from $(hostname)" ntfy.sh/<your-private-topic>
```

> **The Mac mini does not count.** It's a separate box, so it survives the NUC
> dying — but its internet path is OPNsense, which runs *on* the NUC. When the
> NUC goes, the Mac mini can still see that the stack is down and has no way to
> tell you. Same failure domain for alerting purposes, despite being separate
> hardware.

Whichever you pick, **test it by actually stopping Caddy** (`docker compose
stop caddy`) and confirming the alert arrives before you start it again. An
external check you've never seen fire is a guess.

### 5. The public status page

Already live at `status.${BASE_DOMAIN}`. Keep the *member-facing* services on
it (Jellyfin, Ente, Vaultwarden, Pocket ID) and keep the SMART and backup
monitors **off** it — members don't need drive telemetry, and it's operational
detail about the host's internals.

This page exists mainly to defuse the PWA failure-state trap: Jellyfin and Ente
service workers cache failure responses and keep showing a stale error after
recovery, so a member needs somewhere independent to see "it's actually back —
restart your browser." That's the line
[MEMBER_ONBOARDING.md](MEMBER_ONBOARDING.md) points them at.

## What is still not covered

Stated explicitly, because a monitoring doc that only lists wins is how you end
up believing you have coverage you don't.

- **Nothing tests the public path.** The monitor that claimed to was resolving
  internally the whole time (measured 2026-09-04, above). Step 4 is not a
  nice-to-have on top of existing edge coverage — it is the *only* edge
  coverage, and it does not exist yet.
- **A shared front door is one more link in that path.** Since 2026-10-30 this
  household's 443 reaches Coral through Atoll's switchboard
  ([NETWORK_TOPOLOGY.md](NETWORK_TOPOLOGY.md)). When `PROXY_PROTOCOL_FROM` is
  a single address, `setup.sh` renders a **Front door** monitor, a TCP probe
  of that address's 443 that leaves the box. It catches a dead front door from
  inside, but only partly: it can't see the eero's forward, OPNsense's
  `reply-to`, or Coral's HTTP/3, and it dies with the NUC. A step-4 check on
  `status.${BASE_DOMAIN}` now covers the eero, the front door and OPNsense on
  the way to Caddy.
- **Kuma cannot alert you that Kuma is down** — until you do step 4 above.
  It runs on the apps VM, on the NUC; if the NUC dies, the monitoring dies with
  it and you find out from a family member, not a notification. Everything else
  in this document assumes the box is alive enough to tell you something is
  wrong. **Until step 4 is set up and tested, that assumption is the weakest
  link in the whole alerting story.**
- **No filesystem-level corruption detection.** SMART tells you the *drive* is
  unhealthy. It says nothing about silent bit-rot in a file, which is what
  checksumming filesystems (ZFS/btrfs) exist for and ext4 does not do. The
  partial mitigation is restic: `restic check --read-data-subset` verifies
  backed-up data end-to-end (see [BACKUPS.md](BACKUPS.md)).
- **No capacity alerting.** A disk filling up takes services down just as
  effectively as a disk dying, and nothing currently watches free space. Kuma
  can't do it natively; it needs a small push script (the same pattern as
  `smart-check.sh`) or a real metrics stack.
- **No metrics/history.** Everything here is binary up/down at a point in time.
  "Is this drive's temperature trending up over six months?" is unanswerable —
  that's the deferred Grafana/Loki item in [ROADMAP.md](ROADMAP.md). The weekly
  `--full` SMART dump in the container logs is the poor-man's substitute.
- **Nothing watches OPNsense or Proxmox themselves** beyond the host SMART
  timer — no CPU, memory, thermal, or fan monitoring on any box.
