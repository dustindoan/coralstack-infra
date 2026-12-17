# Make one model visible to every member of Open WebUI, by giving it an entry in
# Admin -> Models that is shared with everyone. setup.sh runs this for `coral`.
#
# WHY: Open WebUI shows a model that has no entry there to admins only, and has
# no setting that changes that default. That suits `coral-trial`, which members
# must never see, and is wrong for `coral`, the model they all chat with. The
# name `coral` stays the same when the model behind it changes, so the entry is
# made once per box.
#
# IT ONLY ADDS. An entry that already exists is left exactly as it is: if
# members cannot see it, this says so and changes nothing, so a choice made in
# the admin page is never undone.
#
# RUN INSIDE THE CONTAINER, from the repo root:
#   docker compose exec -T open-webui python - coral < services/open-webui/share-model.py
# Prints at most one line. Exit 0: nothing to do, or done. Exit 1: the line is a
# warning for the admin.
#
# HOW IT SIGNS IN: as the first admin, with a five-minute token signed by the
# instance's own WEBUI_SECRET_KEY, carrying the same claims as the token Open
# WebUI makes when it runs a scheduled automation as a user
# (backend/open_webui/utils/automations.py, v0.13.5, unchanged in v0.14.1).
# Nothing new is stored and no key is pasted anywhere. If a later version
# changes what a token must carry, this stops with a warning and the entry can
# be made by hand.
#
# Standard library plus PyJWT, which Open WebUI itself depends on.

import json
import os
import sqlite3
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

import jwt

BASE = "http://localhost:8080"
DB = "/app/backend/data/webui.db"
PUBLIC_READ = {"principal_type": "user", "principal_id": "*", "permission": "read"}
BY_HAND = "Admin Panel -> Settings -> Models -> {m} -> Access -> Public"


def done(line="", code=0):
    if line:
        print(line)
    sys.exit(code)


def call(token, method, path, body=None):
    request = urllib.request.Request(
        BASE + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode(errors="replace")[:300]


def main():
    if len(sys.argv) != 2 or not sys.argv[1].strip():
        done("usage: share-model.py <model id>", 1)
    model = sys.argv[1]
    by_hand = BY_HAND.format(m=model)

    # The first admin. Read-only, and before waiting on the server: on a new box
    # nobody has signed in yet, and there is nothing to wait for.
    try:
        db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        # v0.14.1 dropped auth.active and marks a switched-off account with
        # user.archived_at instead (migration b475faffe76a). Asking for a column
        # that is gone is an error, and an error here reads as "nobody has
        # signed in", so ask for whichever this database has.
        user_columns = {column[1] for column in db.execute("PRAGMA table_info(user)")}
        live = "u.archived_at IS NULL" if "archived_at" in user_columns else "a.active"
        row = db.execute(
            "SELECT u.id, a.session_stamp FROM user u JOIN auth a ON a.id = u.id"
            f" WHERE u.role = 'admin' AND {live} ORDER BY u.created_at LIMIT 1"
        ).fetchone()
    except sqlite3.Error:
        row = None
    if not row:
        done(f"nobody has signed in as admin yet, so members cannot see {model}. "
             "Sign in once, then re-run setup.sh.", 1)
    user_id, session_stamp = row

    secret = os.environ.get("WEBUI_SECRET_KEY")
    if not secret:
        done(f"no WEBUI_SECRET_KEY in the container, so {model} was not checked. By hand: {by_hand}", 1)

    # A container this run has just started takes a while to answer.
    for _ in range(90):
        try:
            urllib.request.urlopen(BASE + "/health", timeout=5)
            break
        except Exception:
            time.sleep(2)
    else:
        done(f"not answering after 3 minutes, so {model} was not checked. Re-run setup.sh.", 1)

    now = int(time.time())
    token = jwt.encode(
        {"id": user_id, "typ": "automation", "session_stamp": session_stamp,
         "iat": now, "exp": now + 300, "jti": str(uuid.uuid4())},
        secret,
        algorithm="HS256",
    )

    status, entry = call(token, "GET", f"/api/v1/models/model?id={urllib.parse.quote(model)}")
    if status == 200:
        grants = entry.get("access_grants") or []
        if not entry.get("is_active", True):
            done(f"{model} is switched off in Admin -> Models, so nobody can chat with it. Left as it is.", 1)
        if not any(all(g.get(k) == v for k, v in PUBLIC_READ.items()) for g in grants):
            done(f"{model} has an entry in Admin -> Models that members cannot see. Left as it is; "
                 f"to share it: {by_hand}", 1)
        done()
    if status != 404:
        done(f"could not sign in or look {model} up (HTTP {status}: {entry}). By hand: {by_hand}", 1)

    status, made = call(token, "POST", "/api/v1/models/create", {
        "id": model,
        "name": model,
        "meta": {},
        "params": {},
        "access_grants": [PUBLIC_READ],
        "is_active": True,
    })
    if status != 200 or not isinstance(made, dict):
        done(f"could not make an entry for {model} (HTTP {status}: {made}). By hand: {by_hand}", 1)
    if not any(all(g.get(k) == v for k, v in PUBLIC_READ.items()) for g in made.get("access_grants") or []):
        done(f"made an entry for {model}, but Open WebUI did not share it. By hand: {by_hand}", 1)
    done(f"{model} is now visible to every member (its entry in Admin -> Models, shared with everyone)")


main()
