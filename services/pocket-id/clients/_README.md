# Declared OIDC clients

One file per client. `setup.sh` reconciles these against Pocket ID's REST API on
every run: create what is missing, wire the credentials into the consuming
service's `.env`, and leave anything already wired alone.

**Each file is sourced by bash, so quote any value with a space in it:**
`CLIENT_NAME="Open WebUI"`. Unquoted, bash runs the second word as a command,
and the variable never gets set. `setup.sh` prints a `command not found` line
and carries on. Until 2026-10-30 `open-webui.client` was unquoted, so its
`CLIENT_NAME` was empty. That was harmless only because the name is sent
solely when a client is created or its callbacks are corrected: either one
would have renamed the client in Pocket ID.

## Why this is a shell function and not a container

The AutoKuma comparison is tempting and wrong. Kuma's write path is socket.io
only and stateful, so reconciling it needs a long-running client — hence a
container reading `services/autokuma/monitors/`. Pocket ID has a plain REST API
whose primitives are already idempotent, and crucially it lets the CALLER choose
both the client id and the client secret:

- `POST /api/oidc/clients` takes an optional `id` (2–128 chars)
- `POST /api/oidc/clients/{id}/secrets` takes an optional `secret` (≥16 chars)

So nothing has to be captured from a one-time response and nothing has to be
read back — which is the whole reason this fits in `setup.sh` next to
`fill_secret` instead of needing a new runtime, a state file, or Terraform.

Prior art worth knowing: `ogglord/pocket-id-nixos` does exactly this shape
against the same API, in Nix. Upstream issue #1574 and PR #1619 are adding
native declarative secrets, at which point some of this gets simpler.

## CLIENT_ID is the real id, not a friendly name

The first three clients were created by hand in the admin UI, so Pocket ID
generated UUIDs for them, and the services' `.env` files point at those UUIDs.
Declaring friendly ids like `coralstack-jellyfin` would create DUPLICATE
clients beside the real ones while every service kept using the old UUID. So
existing clients are declared with the id they actually have, read out of
Pocket ID's database on 2026-10-15. New clients may use a readable id.

## Allowed groups are declared too

`ALLOWED_GROUPS` is a comma-separated list of group NAMES, resolved to ids at
run time via `GET /api/user-groups` and applied with
`PUT /api/oidc/clients/{id}/allowed-user-groups`.

This matters more than it looks: a client with `isGroupRestricted = true` and no
groups allowed authenticates **nobody**, so a freshly created client is useless
until the allowance is set. That was the one manual step left per client, and
it is the reason this runs BEFORE the secret is minted.

A declared group that does not exist is a **warning, never an auto-create**. A
typo would otherwise silently produce an empty group and a client that looks
configured and admits no one — which is the worst of both outcomes. The PUT is
also skipped when the current set already matches, so a steady state is silent.

## SCIM: telling a service who has left

Pocket ID can tell a service who may still use it, so that removing someone here
ends their access there too. A declaration asks for it with two lines:

- `SCIM_ENDPOINT`: the address, as Pocket ID reaches it. The two need a network in
  common (`scim` in the top-level compose file).
- `SCIM_TOKEN_KEY`: the name of the line in `TARGET_ENV` holding the token the
  service expects. `setup.sh` has to generate it, with `fill_secret`.

`setup.sh` sends both on every run, once the stack is up, and syncs straight away.
After that Pocket ID syncs some minutes after a change, and every hour. **Sync now**
on the client's page in Pocket ID does it at once.

**A client with no allowed groups tells the service that everybody has left.** Check
what a service does about that before declaring it. latchkey switches people off and
keeps their passwords, so it can be undone.

## What this does not manage

**Group membership** — who is in `members` and `admins`. That is the access
model itself, it is set in the admin UI, and it is a genuinely different
concern from wiring a client. Creating the groups is likewise a one-time act
for the whole stack, documented in docs/ONBOARDING.md §0.5, not a per-client
repetition.
