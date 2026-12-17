# Contacts & Calendar

How contacts and calendars come into CoralStack, and how the admin's own data gets
out of Google and Apple and into it.

**Status:** contacts are built and tested in a throwaway copy of the stack, 2026-12-16:
the server ([services/radicale](../services/radicale/docker-compose.yml)), a password for
each device ([services/latchkey](../services/latchkey/docker-compose.yml)) and the web app
([services/natel](../services/natel/docker-compose.yml)). No real phone has used them yet
and no real contacts have moved. Calendars wait.

**Contacts come first; calendar is secondary** (decided 2026-12-16). The goal is one
self-hosted address book that every device and a browser share. Today the admin's
contacts are split between Google and iCloud, and each new phone has to be connected
to Google separately. Radicale serves calendars too, so they cost nothing extra to add
later, but nothing here waits for them.

The phones decide how much setup that takes. **iPhone** has CardDAV built in: one
account in Settings, no app. **Android**, the original trigger for this doc, has no
native CalDAV or CardDAV support at all and needs a sync app. Either way there has to
be a server in the stack. Until this one is in use, [SITE_COPY.md](SITE_COPY.md) keeps saying so
out loud: *"Not yet. Keep iCloud for these, or self-host Baikal/Radicale alongside."*

---

## 1. The constraint that shapes everything: no SSO on devices

**CalDAV and CardDAV clients speak HTTP Basic auth and nothing else.** This is not a
Radicale limitation, it is the shape of the ecosystem:

- DAVx⁵ (the Android client — there is no real alternative) supports
  **login/password only** for a generic server. Its OAuth support is hard-wired to
  Google and Fastmail specifically, because those two forced it. The maintainers'
  stated position on generic OIDC is that bearer-token support across DAV servers
  isn't good enough to justify implementing it.
- Apple's native Calendar/Contacts accounts on macOS and iOS are username +
  password. Thunderbird is the same.

So **Pocket ID cannot be the login on a device.** Worth being precise about why,
because Radicale *appears* to offer a way out and doesn't:

| Radicale auth type | Why it doesn't give us SSO |
| --- | --- |
| `oauth2` (3.5.0+) | Relays the **password** the client sent to an OAuth2 server. Pocket ID is passkey-only with no password fallback — there is no password to relay. Structurally impossible, not merely awkward. (We do use this type, pointed at latchkey instead.) |
| `http_x_remote_user` / `http_remote_user` | Trusts a header the reverse proxy sets after an **interactive browser** OIDC flow. A DAV client cannot complete one: it has no browser and no redirect handling. Would break every client in exchange for nothing. |
| `ldap` / `dovecot` / `imap` / `pam` | We run none of these. Adding an LDAP directory to serve one service inverts the cost. |

**Decision: a password for each device, made by the person themselves behind their
passkey** (2026-12-16). It works like iCloud's app-specific passwords: sign in to a page
with Pocket ID, name the device, and the page shows a password for it once. Losing a phone
means removing that phone. Nothing else has to change.

An earlier draft had one password per member, made on the box and kept in Vaultwarden.
That was a third sign-in to look after, beside the Ente password and the Vaultwarden
master passphrase, with the admin as its help desk. Device passwords remove both problems:
Pocket ID decides who can make one, and nobody needs to keep one.

The page is **latchkey**, a module with
[a repo of its own](https://github.com/dustindoan/latchkey). How Radicale uses it is in
[§3](#device-passwords-latchkey).

> **Onboarding consequence.** Each device still needs a server, a username and a password
> typed or pasted in, on top of 2–3 hours of onboarding. Apple can take all three from a
> setup file, which latchkey doesn't make yet (§9).

---

## 2. Server choice: Radicale

**`ghcr.io/kozea/radicale:3.9.3`** — one container, no database, no PHP runtime.

Upstream is healthy: 3.9.3 shipped 2026-12-05, the repo had commits the day this was
written, and the project itself publishes multi-arch images on GHCR and Docker Hub
with proper semver tags (`3.9.3`, `3.9`, `3`, `stable`) — so Renovate can pin and bump
it like everything else here. The image already runs as uid 1000, which matches the
`PUID`/`PGID` convention, and it ships the extra its `oauth2` sign-in needs, so nothing
has to be added to it.

### Why Radicale and not Baïkal

Both are maintained and both would work. The case for Radicale is made almost
entirely out of lessons this repo has already paid for:

1. **No first-run setup wizard.** Baïkal and Davis both boot into an unauthenticated
   install wizard that claims the admin account. That is precisely
   [SEC-2](SECURITY_PASS.md) — Kuma's unclaimed setup page was publicly reachable on
   2026-08-25, and every new public vhost since has had to be either claimed in the
   same session or kept on loopback. Radicale has no wizard and no bootstrap state:
   with no device passwords made, every request for data is refused. So the vhost is
   safe to publish the moment it comes up. **This service introduces no claim window.**
2. **It has no users of its own.** Radicale asks something else whether a sign-in is good
   and makes a person's folder the first time they arrive, so Pocket ID stays the only list
   of people. Baïkal keeps its users in SQLite behind a web UI, and each would have to be
   made there by hand.
3. **Plain-file storage, which the backup already covers.** Radicale stores one
   `.ics`/`.vcf` file per item under a directory per collection. `${DATA_PATH}/radicale`
   therefore rides the existing nightly `data` stream with **no change to
   `backup.sh`** — unlike the SQLite services, which each needed a dump step. Restore
   is a file copy, and the on-disk state is greppable and diffable, which also makes
   migration verification trivial (§7).
4. **No second moving part.** Baïkal is PHP-FPM plus a web server plus a DB file;
   Radicale is one Python process on port 5232.

### Rejected

| Option | Why not |
| --- | --- |
| **Baïkal** 0.13.0 | Install wizard (claim window), users in SQLite. Its one real edge is fuller sabre/dav scheduling — see §4. |
| **Davis** v5.6.3 | Same sabre/dav core and the nicest admin UI of the three, same wizard and DB-state objections, plus a Symfony stack to carry. |
| **Xandikos** v0.4.10 | Git-backed storage is genuinely appealing, but it has **no authentication of its own** — it delegates entirely to the proxy, which §1 just established cannot authenticate a DAV client. |
| **Nextcloud** | Settled positioning: CoralStack is composed best-of-breed, not a monolith. It would also be the single heaviest thing in the stack, to serve two features. |
| **EteSync / Etebase** | Philosophically the best fit — E2E encrypted contacts and calendar, the Ente/Vaultwarden posture applied here. Rejected on maintenance: `etesync/server` last saw a commit **2024-07-12**. It also requires its own client app and gives up native macOS/iOS accounts. Revisit only if it comes back to life. |
| **SOGo** | Full groupware, wants LDAP, far past the size of the problem. |

---

## 3. Service shape in this repo

```
services/radicale/
  docker-compose.yml   # uid 1000, read-only, no published port
  config/config        # who may see what, where it's stored, who to ask about passwords
services/latchkey/
  docker-compose.yml   # built from latchkey's repo at a pinned tag
```

- **Address**: `dav.${BASE_DOMAIN}`, through Caddy. Not behind the passkey gate, because
  phones couldn't sign in (§1).
- **Network**: Radicale, latchkey and Natel are on a network of their own, `contacts`, with
  no way out to the internet. Only Caddy is on it as well, and it answers to Pocket ID's
  name there, which is how latchkey signs people in. latchkey is on one more, `scim`, where
  Pocket ID tells it who has left (§3).
- **Discovery**: typing `dav.${BASE_DOMAIN}` is enough. Radicale answers
  `/.well-known/carddav` itself, and the bare domain redirects there too. The matching
  `caldav` redirect waits for calendars.
- **Address book**: everyone gets one called "Contacts", made the first time they sign in.
- **No web page of its own** (`[web] type = none`). Natel is the web app, and Radicale's
  login page would only be one more thing for strangers to find.
- **Backups**: the contacts need nothing, per §2.3. There is no dump step, so a snapshot
  taken mid-write could catch one torn contact file, not a corrupt database. latchkey's
  small database is dumped like the others. Without it every device would need a new
  password, but no contact would be lost.
- **Monitoring**: the *Contacts (Radicale)* monitor asks for a made-up person's contacts
  through the public name and accepts **only 401**, which proves the server is up **and**
  still asking for a password. Tested with password checking turned off: it stopped
  being green at the next check.

### Device passwords: latchkey

Sign in at `https://passwords.admin.${BASE_DOMAIN}`, name the device, and enter what the
page shows on it. The password appears **once**. If it's lost, remove the device and add it
again. Anything that signs in counts as a device, Natel (§5) included.

- **How it fits.** Radicale asks latchkey about the username and password on every request,
  over the `contacts` network. That is a built-in setting (`type = oauth2`), not a plugin.
  Contacts never pass through latchkey, and a removed device is refused on its next request.
- **Passwords are always generated,** 16 random characters, because `dav.` faces the internet
  with nothing else in front. Radicale delays wrong guesses (1 to 3 s) but never locks
  anyone out. latchkey keeps only hashes.
- **Whose contacts.** The first time someone signs in, their Pocket ID username becomes the
  name of their folder, and stays tied to their permanent Pocket ID account. People can
  change their own username in Pocket ID. Doing so neither loses their contacts nor opens
  anyone else's.
- **The page is behind the passkey gate** while the admin is the only user, and it signs
  people in with Pocket ID itself as well. It moves out with Natel when someone else joins (§5).
- **If latchkey is down,** nobody syncs until it's back, and the *Contacts (Radicale)* monitor
  goes red. Caddy asks latchkey's health check first, so phones hear "unavailable". Without
  that they would hear "wrong password", because that is all Radicale can say.

**When someone leaves,** remove them in Pocket ID: delete or disable them, or take them out of
the group that may use Device passwords. Pocket ID tells latchkey
([SCIM](https://pocket-id.org/docs/configuration/scim)), and their devices stop working. Their
contacts stay on disk.

**It takes a few minutes. To end it at once,** open the *Device passwords* client in Pocket ID and
press **Sync now** under *SCIM Provisioning*. Pocket ID means to sync five minutes after a change,
but its timer often runs late: it took 5 to 13 minutes in testing. It syncs every hour as well.

- **Pocket ID switches access off. It never deletes a password.** Put someone back and their
  devices work again, with nothing to type. If the client's allowed groups are ever emptied,
  Pocket ID says that *everybody* has left. All syncing stops, the monitor below goes red, and
  putting the group back restores it.
- **To delete their passwords for good,** run `docker exec latchkey latchkey revoke NAME`, after
  removing them. It can't be undone, and it works without Pocket ID. `latchkey people` lists who
  there is, and whose access is off.
- **The *Leavers lose access* monitor** goes red when Pocket ID hasn't synced for three hours.
  Nothing else would look wrong, while people who had left kept their access. Start with
  `docker logs pocket-id | grep SCIM`.
- **How it's wired.** `setup.sh` gives Pocket ID the address and a token on every run, from
  `services/pocket-id/clients/latchkey.client`. The two talk over a network of their own, `scim`,
  which Uptime Kuma is on too. Nothing of it is reachable from outside.

Radicale logs a warning that its built-in web server is "meant for local testing". The
official image includes no other, and Caddy is in front of it. The limit that matters is
8 connections at a time, which is plenty for a household, though a stranger could tie
them up. That would stop syncing for a while. It wouldn't expose anything.

---

## 4. What this does and does not do

Being explicit, because the gaps are the kind that surface three weeks in.

**Works:** calendars and address books synced to Android, iOS, macOS and Thunderbird;
multiple calendars per person; recurring events; attachments; tasks (VTODO) and
reminders in clients that support them; free/busy — Radicale implements the free-busy
REPORT, and 3.9 adds a read-only `?view=freebusy` URL and a `f` rights permission for
"see that I'm busy, not what I'm doing".

**Does not work, and the honest framing:**

- **Meeting invitations are mostly not a thing.** Radicale 3.9.0 added *opt-in* iTIP
  (RFC 5546) scheduling over email (iMIP) — it will send `REQUEST`/`CANCEL` messages
  when you add attendees. But it is explicitly **not a complete CalDAV scheduling
  implementation**: incoming attendee replies and RFC 6638 inbox/outbox handling are
  not provided, only single-`VEVENT` resources are supported, and delivery is
  best-effort with no queue or retries. It also needs SMTP, and **the stack has no
  SMTP relay at all today** — adding one is a stack-wide decision, not a Radicale
  setting.

  **Recommendation: leave iTIP off for now.** Invitations that arrive *by email* still
  work fine, because the client app parses them and writes the event. What won't work
  is originating an invite from your own calendar and having guests RSVP. For a
  household calendar that is a shrug; if it turns out to matter, the options are an
  SMTP relay plus iTIP, or Baïkal's fuller sabre/dav scheduling.
- **No calendar in a browser.** Radicale's own web UI only manages collections; it does
  not render a calendar or a contact list. Contacts get a web app
  of their own, [§5](#5-contacts-on-the-web-natel). For calendars, this is not a Radicale
  deficiency — **there is no maintained browser-based CalDAV client in 2026.** The
  reference one, InfCloud/CalDavZAP, last shipped 0.13.1 in **September 2015**.
  Baïkal and Davis don't fix this either; their web UIs are admin surfaces too. Only
  Nextcloud and SOGo have real web calendars, and both are rejected above. So: access
  is via native apps on each device, and "check my calendar from someone else's
  laptop" is a genuine gap that no lightweight option closes.

---

## 5. Contacts on the web: Natel

**[Natel](https://github.com/KewinDousse/natel)** is a small web app for the contacts on
a CardDAV server: list, search, edit, photos, groups, `.vcf` import and export. It keeps
no contacts of its own. Radicale stays the only copy, so dropping Natel later costs
nothing.

| Option (checked 2026-12-16) | Verdict |
| --- | --- |
| **Natel** 0.8.0, MIT | **Chosen.** Versioned releases that Renovate can pin, images with a verifiable build attestation, runs as an unprivileged user, ~16 MB of RAM. Its own checks cover Radicale with a real iPhone (iOS 26.6.1): photos, notes, groups, deletion, conflicts. |
| **GUIVCard**, GPL-3.0 | Works with Radicale and is the fallback. Passed over because it publishes only `latest` and commit tags, runs as root, and its README says it is for trusted networks only. |
| **Roundcube** + RCMCardDAV | Mature and maintained, but a whole webmail client with a database, to show an address book. |
| InfCloud / CardDavMATE | Last release 2015. |

### What was tried

Natel 0.8.0 against Radicale 3.9.3 in a throwaway setup with no internet access, using
400 made-up contacts shaped like Google and Apple exports:

- The whole `.vcf` uploaded in one request and every card arrived, including cards with
  colliding or missing UIDs (the case Stage D worries about).
- Search matched part of a phone number. Google labels and an Apple group card both
  showed up as groups. The list works at phone size.
- Editing one phone number changed that line only. Fields Natel doesn't show (a custom
  `X-` field, a Signal handle, an Apple "Sister" relation) were still there.
- A card changed elsewhere during an edit was **not** overwritten. Natel showed both
  versions field by field and offered a merge.
- It runs with a read-only filesystem and no Linux capabilities.

Then the built version, behind the real gate (Caddy, oauth2-proxy and Pocket ID):

- Signed out, every path is refused, Natel's own `/dav` included. A Pocket ID member who
  isn't in `admins` is refused too.
- When the gate's 24 hours run out during an edit, Natel says the session expired and
  keeps what was typed. Sign in again in another tab, then press Save again.
- Neither container can reach the internet.

**Not tried:** a real iPhone or Mac.

### The risk, plainly

Natel is **two months old, beta, one maintainer, and by its own account mostly written
by AI agents.** Earlier releases had bugs that altered unusual fields on save; the known
ones are fixed. Three things make that acceptable: the contacts are plain files in the
nightly backup, the passkey gate stands in front of it, and the phones don't depend on
it. Keep the Stage B exports until it has earned trust.

### Signing in

1. **Now: behind the passkey gate**, at `contacts.admin.${BASE_DOMAIN}`. The passkey
   first, then a device password, which Natel remembers for up to 7 days. Add the browser
   as a device in latchkey, and let the browser or Vaultwarden save its password. It meets
   the gate's rule ([ADMIN_ACCESS.md](ADMIN_ACCESS.md#the-passkey-gate)): it has a login
   of its own. This suits one user who is also the admin.
2. **Next: the passkey alone.** Natel's `main` branch can take the user from a header
   set by a proxy such as our oauth2-proxy (merged 2026-12-07, not in a release yet).
   That would be real Pocket ID sign-in for contacts on the web, which §1 rules out for
   phones. The cost: Natel needs a file on the box holding a device password for each
   person in the clear, which §3 otherwise avoids.
3. **When someone else joins:** they can't pass a gate that admits only `admins`, so
   Natel and latchkey's page move to names outside `admin.`, with a gate for a members'
   group. That means `ALLOWED_GROUPS` in `services/pocket-id/clients/latchkey.client` too,
   and the same change by hand in Pocket ID, because `setup.sh` applies that line only when
   it first wires a client.

`dav.${BASE_DOMAIN}` can't go behind the gate in any of these, because phones can't
complete a passkey sign-in (§1). Device passwords are the only lock there (§3).

### Shape

```
services/natel/
  docker-compose.yml        # no published port, read-only, no capabilities
```

- `CARDDAV_URL=http://radicale:5232` (inside the Docker network, never leaves the box),
  `NATEL_HTTPS_ONLY_COOKIE=true`.
- `NATEL_UPDATE_CHECKS=false`: otherwise it asks its author's site about new versions.
  Renovate already does that.
- One matcher in the *Admin names* block of `caddy/Caddyfile`, one Caddy alias, one
  `admin-gate-contacts` monitor, one Homepage tile. No secrets of its own.

---

## 6. Sharing and multi-household

Default `rights_backend = owner_only`: each user gets their own collections under
`/USERNAME/` and sees nothing else. That is the right Phase 1 default and needs no
configuration.

For a **shared household calendar**, Radicale 3.7.0+ has real sharing (not the old
symlink trick): a config store — `csv` is the reviewable one — with `token` shares
(no auth, for a published read-only calendar) and `map` shares (authenticated, maps a
virtual collection to another user's). 3.8.0 added share-by-group and share-by-realm,
so a household can be a group rather than N pairwise shares. There is also a `bday`
conversion that projects an address book's birthdays into a read-only calendar, which
is a nice touch for free.

**Phase 2 note:** unlike Ente, this needs **no per-household instance**. `owner_only`
plus group shares already scopes it, and the data is small enough that one Radicale
serves every household. Add a row to the multi-tenancy thinking when it's promoted:
contacts/calendar stays shared-instance, like Jellyfin and Vaultwarden.

---

## 7. The migration — getting the admin's own data in

The hard part isn't the server; it's that the data is in two places and overlaps.

Duplicates come from two things, and the steps below are ordered to avoid both: merging
the two sets badly (Stage C), and leaving two accounts switched on that hold the same
people (Stage G). The merge happens on the Mac alone. The phone keeps its iCloud contacts
until the merged set is on the server, and iCloud and Google are never changed.

### Stage A — inventory first, and decide what's authoritative

Before exporting anything, answer: **which store has the better contacts?** Likely a
Google set with years of accumulated Gmail auto-adds (large, noisy, many
address-only entries) and an iCloud set that matches what's actually on the iPhone
(smaller, cleaner). The better one is imported first in Stage C, so the other is compared
against it.

### Stage B — export

**Google** (both are web-only; the Android apps can't do calendar export):
- Contacts — `contacts.google.com` → Export → **vCard**. Not Google CSV: vCard is what
  CardDAV speaks. Export *all contacts*, and separately note which labels matter, since
  labels become vCard `CATEGORIES` and round-trip imperfectly.
- Calendar — `calendar.google.com` → Settings → **Import & export** → Export. Yields a
  **zip with one `.ics` per calendar**, which maps cleanly onto one Radicale collection
  per calendar.

**Apple** — prefer the Mac over iCloud.com; the desktop apps export more faithfully:
- Contacts — Contacts.app, **while iCloud contacts are still on** → select all → File →
  Export → Export vCard. The iCloud.com
  path works too, but Apple documents that **vCard export drops lists**; if lists are
  load-bearing, take a Contacts Archive as well so nothing is lost before cutover.
- Calendar — Calendar.app → File → Export, **once per calendar**. iCloud.com only
  downloads a calendar it considers shareable, which is a narrower path.
- Belt and braces: Apple's *Archive or make copies of the information you store in
  iCloud* (support article 108306) gives a full copy to keep as the pre-migration
  snapshot.

### Stage C — merge on the Mac, with nothing connected

1. Have both exports from Stage B saved somewhere safe.
2. On the Mac, turn off Contacts for iCloud, for any Google account, and for ours if it
   was added for testing (§9). If it asks what to do with the contacts already there,
   remove them from the Mac. Each service keeps its own copy.
3. Open Contacts.app. **It should be empty, with no accounts in the sidebar.** If
   it isn't, stop: an import could land in iCloud and reach every device.
4. File → Import the better set first, then the other. Contacts says when it finds
   duplicates: choose **Review Duplicates**, not Import, and merge or keep each one.
5. Card → **Look for Duplicates**, for any left over.
6. Skim the list for what matching can't catch: the same person under two names ("Mum" and
   her full name), and two people who share a name merged into one card.
7. Select all → File → Export → Export vCard. That is the **one clean `.vcf`**.

With iCloud left on, this would go wrong quietly: the import could sync to the phone, and
people report that Contacts doesn't spot duplicates across accounts. Calendars don't need
this step. They're per-calendar files with no overlap.

### Stage D — import

In Natel: Settings → **Import a .vcf file**. Keep the tab open until it reports the
result: the browser does the work, and closing it stops partway (300 contacts took about
a minute on a busy laptop). Delete any test contacts first.

**Import the file once.** Natel recognises a contact by its internal ID (UID), not by name.
Importing the same file twice was harmless when the cards had IDs, but doubled everyone
when they didn't (tested 2026-12-16). To see which kind a file is, compare
`grep -c '^UID' contacts-merged.vcf` with the count in Stage E.

It finishes with counts and names every card it left out. When two cards carry the same
ID, only the first goes in. Add the others by hand.

### Stage E — verify by counting

This is where plain-file storage earns its place. The source file and the server are
both countable, so the import either matches or it doesn't:

```bash
grep -c '^BEGIN:VCARD' contacts-merged.vcf
ls -1 "${DATA_PATH}/radicale/collections/collection-root/<user>/contacts/" | grep -c '\.vcf$'
```

Same shape for events with `BEGIN:VEVENT` and `*.ics`. Mind one subtlety: a recurring
event is **one** file with an `RRULE`, so count masters, not occurrences.

### Stage F — wire the clients

- **iPhone** — nothing to install. Settings → Apps → Contacts → Contacts Accounts → Add
  Account → Other → **Add CardDAV Account**, then the server, username and password that
  latchkey shows (§3). Then set **Default Account** on the same Contacts page to this one,
  or new contacts keep going to iCloud. A new phone needs this one account and nothing from
  Google. (Menu path as documented for iOS 26; not yet tried against our server.) The
  order for switching over is in Stage G.
- **Android** — DAVx⁵. The OSE build on F-Droid is free (v4.5.21-ose, 2026-10-15); the
  Play Store build is the paid one and funds the project. Add account → server address
  `https://dav.${BASE_DOMAIN}` → username and device password. Two things to do immediately
  or sync will look broken: **exempt DAVx⁵ from battery optimization**, and set the sync
  interval explicitly.
- **macOS** — System Settings → Internet Accounts → Add Other → CardDAV account (and
  CalDAV, if calendars come too), server `dav.${BASE_DOMAIN}`.
- **Any browser** — Natel (§5).
- **Desktop** — Thunderbird speaks both and is the easiest place to eyeball the whole
  dataset after import.

### Stage G — cut over, one device at a time

**Never leave two accounts on that hold the same people.** That alone makes everyone
appear twice, and Google Contacts sync on Android re-adds Google's copies behind you.
Start only once the import is verified (Stages D–E).

**iPhone**

1. Add our account (Stage F) and check that the contacts appear. Until step 2 they may
   show twice.
2. Settings → your name → iCloud → turn off **Contacts**. When it asks about the contacts
   already on the phone, **delete them from the iPhone**. Keeping them leaves a second copy
   of everyone. iCloud still has its own.
3. Set **Default Account** to ours.
4. Never turn on Contacts for a Google account on this phone. Mail is fine.

**Mac**

1. In Contacts.app, delete the cards left from Stage C, **before** adding our account.
   Afterwards, a select-all and delete could also remove everyone from the server, and so
   from the phone.
2. Add our account. Leave iCloud and Google contacts off.

**Android and anything else:** add our account, then turn off contacts sync for Google.

Accounts stay on for mail, and the calendar switches stay as they are until calendars
move too. Leave iCloud and Google **untouched for a few weeks**, with the Stage B exports
kept somewhere safe. Deleting from them is a separate, later decision, not part of the
migration.

The Phase 1 trial state is expendable, but *this* data isn't — it predates the stack
and isn't re-derivable. Hence leaving the originals alone, which is cheap, and hence
Stage B's archives, which are the real backup until the first verified restic snapshot includes
`${DATA_PATH}/radicale`.

---

## 8. Open decisions

Flagging these rather than guessing:

1. **Which store has the better contacts?** (Stage A.) It gets imported first.
2. **Shared household calendar now, or own-collections-only first?** Shipping
   `owner_only` and adding a `csv` share store later is strictly less to get wrong
   on day one.
3. **Who else gets contacts at install time** — just the admin, or the household? Anyone
   else means moving the two pages out from behind the admin gate first (§5).
4. **SMTP for the stack** — out of scope here, but iTIP invitations, and arguably
   Vaultwarden and Kuma, all want it. Worth deciding as its own thing rather than as a
   Radicale footnote.
5. **Passkey alone for web contacts, once Natel releases it?** (§5.) One sign-in instead
   of two, in exchange for a file of device passwords in the clear on the box.

## 9. Sequencing

1. ~~Build Radicale, latchkey, Natel, the addresses and the monitors.~~ Done 2026-12-16.
2. Deploy. The box builds latchkey from its public repo, so a new version needs its tag pushed
   before `setup.sh` runs.
3. Make a device password for the iPhone and one for the Mac, and connect them. Prove two-way
   sync with a handful of contacts, a photo and a group, and look at them in Natel.
4. Only then run the real export/merge/import (§7), against a server already proven to
   sync, so a problem is unambiguously a data problem.
5. Passkey-only sign-in for Natel once it is released, if wanted (§8).
6. An Apple setup file from latchkey, so an iPhone or Mac needs nothing typed. After a
   typed-in account is known to work.
7. Calendars, if and when they're wanted: the same server and the same device passwords.
8. Update [ROADMAP.md](ROADMAP.md), and **then** the outward-facing claims in
   [SITE_COPY.md](SITE_COPY.md) and `site/index.html` that currently say contacts and
   calendar aren't covered. Note that `site/**` merging to `main` **auto-deploys** the
   public site — that edit is an outward-facing act and belongs in its own PR, after
   the thing is actually true.
