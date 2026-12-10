# scripts/

Operator-side helpers for go-jupyter. The script in this directory is
also invoked by cloud-init on the deployed instance — but it can be run
locally on a laptop for ad-hoc inspection without any project venv.

## extract_github_users.py

Reads a `users.yaml` file from `geneontology/go-site/metadata/` and
prints GitHub usernames (one per line, lowercased, sorted, deduplicated)
suitable for use as a JupyterHub `allowed_users` allowlist.

Usage:

```sh
# Ad-hoc inspection: who would the OAuth allowlist contain right now?
scripts/extract_github_users.py ../go-site/metadata/users.yaml | head
scripts/extract_github_users.py ../go-site/metadata/users.yaml | wc -l

# Pipe into a file for testing or one-off use:
scripts/extract_github_users.py ../go-site/metadata/users.yaml > /tmp/allowlist.txt
```

The script is self-bootstrapping via PEP 723 inline metadata: as long as
you have `uv` installed, running it directly (or via `uv run`) will
install `pyyaml` into a transient environment on first invocation. No
project virtualenv needed.

GitHub names are lowercased and validated against the same loose POSIX
pattern that `jupyterhub_config.py`'s `pre_spawn_hook` enforces, so the
emitted list will not contain anything the spawner would reject. Rejected
entries are printed to stderr with a reason.

## Where the allowlist actually lives on a deployed instance

**You do not need to run this script as part of any deployment workflow.**
On the box it is driven by `go-jupyter-refresh-allowlist`:

1. fetch `https://raw.githubusercontent.com/geneontology/go-site/master/metadata/users.yaml`
2. `extract_github_users.py --authorization $GO_JUPYTER_ALLOWLIST_AUTHORIZATION`
   (the variable lives in `/etc/default/go-jupyter`; empty means no filter)
3. replace `/etc/jupyterhub/github_allowed_users.txt` atomically, logging the
   names added and removed; never with an empty list, and not with one that
   lost more than half the names unless `--force`
4. `jupyterhub_config.py` reads that file **at every GitHub sign-in**, so the
   change is live at once; no restart.

It runs from cloud-init before the hub first starts, from
`go-jupyter-refresh-allowlist.timer` every half hour, and by hand.
`--dry-run` prints who would be added and removed and which removed names have
a home on the box; `--source <raw URL or file>` previews a `users.yaml` branch
before it merges. Pass `GO_JUPYTER_REPO=<checkout>` to run it from a laptop
against local files (it then uses the extractor next to itself).

## go-jupyter-sync-skills vs go-jupyter-refresh-user — which delivers what

| Template file | Reaches existing homes via | When |
|---|---|---|
| skills from `skill-sources.txt` (go-skills, go-ontology) | `go-jupyter-link-skills <user>` — links `~/.claude/skills/<skill>` into the store, `/var/lib/go-jupyter/skill-sources/<repo>` (one root-owned checkout per source; `--update-store` fetches it; `sparse=` keeps a checkout small; `exclude=` leaves skills out; `workspace` keeps a per-user clone for editing the repository; first source wins a name collision); run by `go-jupyter-sync-skills` (timer: link pass every tick, store fetch when a ref moves), `refresh-user`, and first login | ~5 min after a merge; a curator copy under a canonical name is set aside to `~/.go-jupyter/skill-overrides/`, a curator's own skill under another name is left alone |
| template-carried skills `user-templates/*/.claude/skills/**` (now only the tutorial's `exercise`, `recap`) | `go-jupyter-sync-skills` | per skill dir, never over a link; backups kept; if go-skills starts serving one, `link-skills` swaps an unmodified copy for the link (copy kept under `refresh-backups/`), then the template copy can be deleted |
| `news/**` | `go-jupyter-sync-skills` | same; shown at the next session start if changed |
| `CLAUDE.md`, `README.md`, `.bashrc`, `.mcp.json` | `sudo go-jupyter-refresh-user <user>|--all` | only when an operator runs it (`--dry-run` first: since #98 it prints one `would write` line per file a real run would replace and nothing for a home that already matches; the copy compares content, so a new mtime alone changes nothing) |

Neither restarts the hub or touches a running session. A skill change reaches a
running `claude` session on its next invoke; a `CLAUDE.md` change reaches it at
relaunch. After any template change that touches the second row, run the
refresh, or existing homes will carry a `CLAUDE.md` that contradicts their
skills (seen 2026-09-24).

## go-jupyter-update-claude

Keeps the box's global Claude Code install current, semi-automatically
([#39](https://github.com/geneontology/go-jupyter/issues/39)). Installed
to `/usr/local/sbin` by cloud-init and run hourly by
`go-jupyter-update-claude.timer`. It installs the newest npm release that
has been published for at least two days, and only while no curator
session is mid-turn; a live-but-idle session keeps running the old code
and picks the new version up at its next `claude` launch. Because the hub
hands sessions the `opus` / `sonnet` model aliases, a Claude Code update
can also move curators to newer models.

```sh
sudo go-jupyter-update-claude --dry-run     # what would happen now
sudo touch /etc/go-jupyter/hold-claude      # freeze (workshop, bad release)
sudo rm /etc/go-jupyter/hold-claude         # resume
sudo go-jupyter-update-claude --force       # skip the hold and idle gate
journalctl -t go-jupyter-update-claude      # decisions
cat /var/log/go-jupyter-claude-updates.log  # applied updates
```

## go-jupyter-reset-sessions — the session half of the reset rule

Closes Claude Code sessions that nobody has touched for
`GO_JUPYTER_RESET_DAYS` days (`/etc/default/go-jupyter`; the same number
stops idle servers and kernels through `jupyterhub_config.py`; README,
"The reset rule"). Installed to `/usr/local/sbin` by cloud-init and run
hourly by `go-jupyter-reset-sessions.timer`. It reads the status file
Claude Code keeps per running process (`~/.claude/sessions/<pid>.json`:
`status` idle, busy or waiting, `statusUpdatedAt` the last turn, `procStart` the
process start time) and closes a session only when every check passes: the
file is a regular file in a directory the account owns, the pid is a live
`claude` of that account whose start time matches the file (a reused pid
does not), the status is `idle` or `waiting` and older than the limit, and the process
has no child but its MCP server and no CPU use over a 5 s sample. A file
that fails a check is skipped with a log line; an unknown status value or
a missing field (a Claude Code version that changed the format) is logged
with the version and skipped, never acted on. Closing is SIGTERM, 60 s for
the SessionEnd hook (which writes the summary), then SIGKILL; the resume
command is appended to `~/.go-jupyter/closed-sessions.log` in the home.

```sh
sudo go-jupyter-reset-sessions --dry-run      # what would close now, and why not
sudo go-jupyter-reset-sessions --dry-run --days 1   # try another limit
sudo touch /etc/go-jupyter/hold-reset         # freeze; rm to resume
journalctl -t go-jupyter-reset-sessions       # every pass (one summary line) and every closure
cat ~/.go-jupyter/closed-sessions.log         # as the curator: what was closed, how to resume
```

Adding it to a running box (cloud-init only runs at first boot): add
`GO_JUPYTER_RESET_DAYS=7` to `/etc/default/go-jupyter`, `install -m 0755
scripts/go-jupyter-reset-sessions /usr/local/sbin/`, install the two units
from `systemd/` into `/etc/systemd/system/`, `systemctl daemon-reload`,
`systemctl enable --now go-jupyter-reset-sessions.timer`; run `--dry-run`
once and read it. The server and kernel halves arrive with
`go-jupyter-update` (it runs `uv sync`, which installs
`jupyterhub-idle-culler`, and restarts the hub).

Known gap, seen 2026-12-09: Claude Code 2.1.321 and later also write the
status `shell`. The helper does not know the value, so it logs `unknown
status 'shell'` on every pass and never resets those sessions (two at the
time). What `shell` means has not been established, and teaching the helper
depends on that; until then such a session ends only when its server does.
A status file left behind by a killed process (`no such process (stale
file, ...)`) is logged on every pass too and is harmless.

## go-jupyter-refresh-cert — the origin certificate, daily

Keeps `/etc/go-wildcard/{fullchain,privkey}.pem`, the pair Caddy serves,
current with the certbot bundle at `GO_JUPYTER_WILDCARD_CERT_S3_URI`
(`/etc/default/go-jupyter`; README, "The origin certificate"). Installed to
`/usr/local/sbin` by cloud-init and run daily by
`go-jupyter-refresh-cert.timer`. A run fetches the bundle with the instance
role into a directory under `/run`, and replaces the installed pair only
with a certificate that is in date, covers the Caddyfile's site name,
matches its key and runs later than the installed one; the replaced pair
stays as `*.previous`. Every run, replacement or not, asks Caddy on
`127.0.0.1:443` which certificate it serves and reloads it, then restarts
it, if that is not the installed one. Exit 1 or 2 (certificate within 14
days of expiry with nothing newer on offer; fetch or check failed) leaves
the unit failed, which is the only signal.

```sh
sudo go-jupyter-refresh-cert --dry-run        # fetch and check, say what would change, write nothing
sudo systemctl start go-jupyter-refresh-cert  # a run now
journalctl -u go-jupyter-refresh-cert         # one line per run; the reason when it stopped
systemctl list-timers go-jupyter-refresh-cert.timer
```

Adding it to a running box: append `GO_JUPYTER_WILDCARD_CERT_S3_URI` (the
Terraform `wildcard_cert_s3_uri`) and `GO_JUPYTER_CERT_DOMAIN` (the name
under `live/` in the bundle) to `/etc/default/go-jupyter`, `install -m 0755
scripts/go-jupyter-refresh-cert /usr/local/sbin/`, install the two units
from `systemd/` into `/etc/systemd/system/`, `systemctl daemon-reload`,
`systemctl enable --now go-jupyter-refresh-cert.timer`, then start the
service once and read its journal line. Done on GO's box on 2026-12-09.

Testing it without a box: `scripts/test-refresh-cert.sh
scripts/go-jupyter-refresh-cert` runs the helper as the current user
against a temporary directory, with certificates it generates, an `openssl
s_server` standing in for Caddy, and stubs for `aws`, `caddy` and
`systemctl` first on `PATH` (the helper's `GO_JUPYTER_CERT_*` variables
point it there). It covers the replacement, a reload that does not take, a
listener holding an older certificate than the files, and each refusal
(older bundle, key that does not match, expired, wrong name, failed fetch,
configuration Caddy rejects). On the box the replacement itself first runs
when the bundle is next renewed; until 2026-12-09 only the no-change path
had run there.

## go-jupyter-trace-sync — transcript archive, redaction and Langfuse forwarding

Installed to `/usr/local/sbin` by cloud-init and run every five minutes by
`go-jupyter-trace-sync.timer`, as root
([#28](https://github.com/geneontology/go-jupyter/issues/28)). For each
seeded account (the same set `go-jupyter-refresh-user --all` acts on) it
rsyncs `~/.claude/projects/` into `/var/lib/go-jupyter/traces/<user>/projects/`
(root-only, never deleted from; an account whose `~/.claude` or
`~/.claude/projects` is a symlink is skipped), mirrors the archive into
`.../<user>/redacted/` through `go-jupyter-redact-transcript` (credential
values masked, source mtimes kept; `go-jupyter-redact-transcript --self-test`
shows the patterns at work), and, when `/etc/go-jupyter/langfuse.env` is
present and Langfuse answers an authenticated request, runs the vendored
Langfuse hook (`/opt/go-jupyter/vendor/langfuse/langfuse_hook.py`, with
`/opt/go-jupyter/.venv/bin/python`) on every mirrored top-level transcript
whose mtime or size changed since its last successful run, with a `Stop`
payload, or once with `SessionEnd` after a day of quiet. Per-transcript
records live under `/var/lib/go-jupyter/langfuse-state/state/<user>/`; the
hook's own offsets in `langfuse_state.json` next to them. A hook run that
exits non-zero, runs past 120 s or writes to stderr is a failure: logged,
not recorded, stderr kept in `langfuse-state/hook-stderr.log`. Later ticks
look for the last turn's trace: the first look `GO_JUPYTER_LOOK_GAP_SECS`
(1800) after the forward, since Langfuse ingests asynchronously and lagged
by more than a quarter of an hour after an outage on 2026-10-18, the next
one the same gap after a miss, and only an answered, empty page from
`GET /api/public/v2/observations?traceId=<id>` counts as a miss (since #117;
the `/api/public/traces` endpoints it replaced are removed from Langfuse
Cloud on 2026-11-16, and the v2 endpoint answers 200 with no rows for a
trace it does not have, never 404); after three the transcript is logged and
written under `langfuse-state/failed/<user>/<session>`. The v2 reads come
out of Langfuse Cloud's general API bucket (30 a minute on Hobby, 100 on
Core, 1000 on Pro; ingestion has its own far larger bucket), but a run still
makes at most `GO_JUPYTER_MAX_GETS_PER_RUN` (4) of them,
`GO_JUPYTER_GET_GAP_SECS` (15) apart: first per-account listings of root
observations (`isRootObservation=true`, one row per trace, pages of up to
1000 followed by `meta.cursor`, at most 10, bounded from two days before the
oldest due record's transcript time to a day ahead) for the
`GO_JUPYTER_LISTS_PER_RUN` (3) accounts listed longest ago that have a look
due (`langfuse-state/listed/<user>` is the stamp), each of which settles
every due record it contains, then direct GETs for the due records that
remain. A refused request (429, 5xx, no connection) pauses looks for
that run; a record with no turn to look for (`turns=0`) is left alone and
holds no slot. A backlog drains over the following ticks.
A transcript over 1 MB that has never been forwarded is imported in slices of
300 lines (`GO_JUPYTER_CHUNK_MIN_BYTES`, `GO_JUPYTER_CHUNK_LINES`), because
each generation's input is the whole earlier conversation and one run over a
long history either exceeds the SDK's request limit or outruns the hook's
final flush.

The curator's `/report` records (`~/.go-jupyter/reports/*.json`, written by
the `report` skill in geneontology/go-skills,
[#25](https://github.com/geneontology/go-jupyter/issues/25)) ride the same
tick: archived to `/var/lib/go-jupyter/traces/<user>/reports/`, then each new
record is posted by `go-jupyter-report-marks` as a Langfuse score
`curator-report` on the trace of the turn it was made in (value = the
category, comment = the curator's note and the agent's context line, both
redacted, plus the issue URL if one was filed; metadata = record file, turn
uuid, skill). The turn is found by walking the archived transcript from the
record's `turn_uuid` to the user row that started the turn and reading that
row's number from the hook's state, so no API request is needed; a record
whose turn the hook has not numbered yet (or whose transcript, or turn, is
not in the archive yet) waits for a later tick, and one that is still
unplaced after a day is scored on the session instead (session scores show
in Langfuse's Sessions tab, not in the trace list). The score is posted with
the synchronous scores API, which fails loudly, and the marker under
`langfuse-state/reports/<user>/` is written only after the API accepted it;
the score id is derived from the record's file name, so a repeat after a
failure updates rather than duplicates. Only the archived copy of the records
is ever read, in a dry run too (which therefore shows the records of the
previous real run, and nothing for an account with no archive yet). A record
that can never be posted (no usable session id, not a regular file, over 1 MB,
unreadable or refused by the API once it is a day old) is marked so it is not
retried forever; `ls langfuse-state/reports/<user>/` shows which. In
Langfuse, filter traces or sessions by the score `curator-report` to find
them; the comment is the curator's note, the agent's context line and the
issue URL if one was filed.

```sh
sudo go-jupyter-trace-sync --dry-run          # what would be archived, forwarded and posted
sudo go-jupyter-trace-sync --user <name>      # one account now
sudo go-jupyter-trace-sync                    # all accounts now (what the timer runs)
journalctl -t go-jupyter-trace-sync           # one summary line per run
ls /var/lib/go-jupyter/traces                 # one directory per account
ls /var/lib/go-jupyter/langfuse-state/failed/*/   # transcripts with a delivery problem
ls /var/lib/go-jupyter/langfuse-state/reports/*/  # /report records already posted
cat /var/lib/go-jupyter/langfuse-state/langfuse_hook.log   # the hook's own log
```

### Deploying on a running box

The helper, the units and the env file are first-boot items that
`go-jupyter-update` does not install (and `go-jupyter-update` restarts the
hub, which this does not need):

```sh
sudo git -C /opt/go-jupyter pull --ff-only
sudo /usr/local/bin/uv sync --project /opt/go-jupyter          # adds langfuse to the hub venv
sudo install -m 0755 /opt/go-jupyter/scripts/go-jupyter-trace-sync /opt/go-jupyter/scripts/go-jupyter-redact-transcript /opt/go-jupyter/scripts/go-jupyter-report-marks /usr/local/sbin/
sudo install -m 0644 /opt/go-jupyter/systemd/go-jupyter-trace-sync.service /opt/go-jupyter/systemd/go-jupyter-trace-sync.timer /etc/systemd/system/
sudo install -d -m 0700 /var/lib/go-jupyter/traces /var/lib/go-jupyter/langfuse-state
sudo install -m 0600 <the operator's langfuse env file> /etc/go-jupyter/langfuse.env
# add "cleanupPeriodDays": 3650 to /etc/claude-code/managed-settings.json
sudo go-jupyter-trace-sync --dry-run
sudo go-jupyter-trace-sync --user <one account>              # then check the Langfuse project
sudo systemctl daemon-reload && sudo systemctl enable --now go-jupyter-trace-sync.timer
```

The first run on a box with history forwards every transcript of every
account; do it account by account with `--user` and watch the Langfuse
project before enabling the timer.

### Re-sending

The hook will not re-read a transcript it has advanced past, and a re-send
into an existing trace adds observations rather than replacing them (trace
ids are deterministic, span ids are not). To re-send one session: delete its
traces in Langfuse (UI, or `DELETE /api/public/traces/<id>` for each turn's
id, `sha256("<session>:<turn>")[:32]`), remove the hook's entry for that
transcript from `langfuse_state.json` (its key is `sha256("<session>::<mirror
path>")`) or the whole file for everything, remove
`langfuse-state/state/<user>/<session>`, and let the next tick run.

To run it elsewhere than the box (a laptop test against directories you
own), set `GO_JUPYTER_ACCOUNTS="<name> ..."`, which bypasses `getent` and the
root check, with `GO_JUPYTER_HOME_ROOT`, `GO_JUPYTER_TRACE_ROOT`,
`GO_JUPYTER_LF_STATE`, `GO_JUPYTER_PYTHON`, `GO_JUPYTER_HOOK`,
`GO_JUPYTER_REDACT`, `GO_JUPYTER_REPORT_MARKS`, `GO_JUPYTER_LANGFUSE_ENV`, `GO_JUPYTER_GITHUB_ALLOWLIST`,
`GO_JUPYTER_LOCK` and `GO_JUPYTER_QUIET_SECS` pointing at your own paths (see
the script header); `GO_JUPYTER_LOOK_GAP_SECS=0` makes every unverified
record due at once. `GO_JUPYTER_REDACT` must be a Python script (the mirror
step runs it as `$PYTHON -I "$REDACT" <in> <out>`): point it at the repo's
`scripts/go-jupyter-redact-transcript`, not at a `/bin/true` stand-in, or
every transcript is logged as `mirror failed` and no look runs. The Langfuse
side stubs in a few lines of `http.server`: `GET /api/public/projects` → 200
(the auth probe), `GET /api/public/v2/observations` → with `traceId` one
row `{"traceId": …}` for a known id and `{"data": []}` otherwise, with
`userId` a page whose `meta.cursor` is set when there is another page; that
plus three records (one whose trace the stub knows, one it does not, one
already verified) exercises listing, cursor paging, a found look, a miss and
an untouched record in one run (#117). Mind that a laptop test shares the
project's general API bucket with the box's tick: a 429 on either side only
pauses that run's looks.

A look is due only half an hour after a record was last written, and an
active session rewrites its record every tick, so a change to the look
logic cannot be verified on the box by waiting for the timer. Verify it
with a state-isolated run instead: copy one quiet account's
`langfuse-state/state/<user>/` into a scratch directory, rewrite its oldest
verified record's last field to `0` (and backdate the file), then run the
installed script with `GO_JUPYTER_ACCOUNTS=<user>`, `GO_JUPYTER_LF_STATE`,
`GO_JUPYTER_TRACE_ROOT` and `GO_JUPYTER_LOCK` pointing at the scratch
directory. It reads the real Langfuse project with the real key and writes
only to the scratch copy; `run done: … listed=1 gets=1 checked=1 verified=1`
and the record back at `1` is the pass. Remove the scratch directory
afterwards, since it holds a copy of the account's transcripts (2026-10-23,
#117).

## go-jupyter-session-summary — what a session did, from its transcript

Installed to `/usr/local/bin` by cloud-init, runs as the curator
([#29](https://github.com/geneontology/go-jupyter/issues/29)). It reads a
session's transcript (`~/.claude/projects/<slug>/<session>.jsonl`; the newest
one for the current directory by default, `--session <id>` or
`--transcript <path>` otherwise) and prints a Markdown summary written from
the tool calls and their results, not from the agent's narration: changes
first, in order (GO-CAM model writes with model id, operation and server,
flagged PRODUCTION when `--live` or a production host was used; `gh pr
create`, `gh issue create`, merges, comments, commits, pushes; files written
with Write/Edit/NotebookEdit and shell commands that change files; `/report`
records), then model reads, external lookups (PubMed, UniProt, AmiGO, web
fetches), counts of local reads and subagents, the prompts the curator gave,
and a footer with the transcript's path, size and sha256 at the time, which
an operator can compare with the root-side archive. Each entry carries the
time, the row uuid and whether the tool reported an error. `--write` saves
`~/.go-jupyter/summaries/<session>.md` and `.json`; `--json` prints the
JSON; `--from-hook` reads a Claude Code hook payload on stdin. The managed
settings run it as a `SessionEnd` hook (`--write --quiet --from-hook`,
timeout 30 s; the transcript can lag the last turn at that moment, so the
on-demand `/summary` skill in go-skills is the complete one). A raw minerva
request whose payload was built in a variable or a script shows as
"payload built elsewhere" and is counted as a write; a model id seen in the
tool's output is reported as such.

```sh
go-jupyter-session-summary                       # this directory's newest session
go-jupyter-session-summary --session <id> --write
sudo go-jupyter-session-summary --transcript /var/lib/go-jupyter/traces/<user>/projects/<slug>/<id>.jsonl   # an operator, from the archive
```

On a running box: `sudo install -m 0755 /opt/go-jupyter/scripts/go-jupyter-session-summary /usr/local/bin/`
and add the `hooks` entry from `terraform/user_data.sh.tpl` to
`/etc/claude-code/managed-settings.json` by hand (first-boot file); sessions
started after that run the hook.

## go-jupyter-git-identity — commit identity from the GitHub profile

`sudo go-jupyter-git-identity <user>` (or `--all`, `--dry-run`) sets `user.name`
and `user.email` in a user's `~/.gitconfig`, and only when they are unset. The
hub passes `--name` and `--email` from the profile the GitHub sign-in returned;
without them the helper asks the public GitHub API for the login (name, or the
login; public email, or GitHub's `<id>+<login>@users.noreply` address). It runs at first login from the hub's
seed hook for accounts that came in through GitHub OAuth; side-door (PAM)
accounts are skipped and logged. Together with `/etc/gitconfig` (installed from
`etc/gitconfig`: `gh` as git's credential helper for github.com, `push.autoSetupRemote`),
this means a session needs only `gh auth login` before `git push` and `gh pr
create` work (#48). The browser step of that login is #31.

### Diagnosing the gh hand-off

When a curator's `gh auth status` says they are not logged in after a GitHub
sign-in, check in this order (all as root on the box):

1. Did the sign-in go through GitHub? The hub journal shows
   `GET /hub/github/oauth_callback … -> /hub/spawn (<user>@…)`. Without that
   line the browser reused a hub session and no new token was stored.
2. Is auth state stored, and with which scopes? Decrypt it with the hub's own
   key (the venv, the env file, and `crypto.decrypt`, which returns a Future, so
   await it inside an `async def`):

   ```bash
   set -a; . /etc/jupyterhub/jupyterhub.env; set +a
   /opt/go-jupyter/.venv/bin/python - <<'EOF'
   import asyncio
   from jupyterhub import orm, crypto
   db = orm.new_session_factory("sqlite:////opt/go-jupyter/jupyterhub.sqlite")()
   u = orm.User.find(db, "USER")
   async def main(): return await crypto.decrypt(u.encrypted_auth_state)
   st = asyncio.run(main())
   print(sorted(st), st.get("scope"), (st.get("github_user") or {}).get("login"))
   EOF
   ```

   GitHub returns the granted scopes as one comma-separated string
   (`['read:org,repo,user:email']`); the hook splits it (#77). Print scopes and
   the login, never the token.
3. Run the hook's command by hand and read gh's stderr:
   `runuser -u USER -- env HOME=/home/USER gh auth login --hostname github.com --git-protocol https --with-token < tokenfile`
   (write the token to a root-only temp file from step 2, delete it after).
4. `~/.go-jupyter/no-gh-token` in the home disables the hand-off for that user.

## Testing `go-jupyter-link-skills` without a box

`--home DIR` runs it as the current user against any directory (refused as
root). Point it at a sources file whose entries are local repositories and it
exercises cloning, sparse clones, linking, collisions, exclusions and
dangling-link cleanup end to end. Two things make local repositories work as
sources: initialise them with `main` as the branch, and allow partial clones
when a line uses `sparse=`:

```bash
T=$(mktemp -d)
for r in A B; do
  mkdir -p $T/$r/skills/demo && printf -- '---\nname: demo\n---\n' > $T/$r/skills/demo/SKILL.md
  git -C $T/$r -c init.defaultBranch=main init -q
  git -C $T/$r -c user.name=t -c user.email=t@t add -A
  git -C $T/$r -c user.name=t -c user.email=t@t commit -qm init
  git -C $T/$r config uploadpack.allowFilter true
done
printf 'file://%s main skills\nfile://%s main skills exclude=nothing\n' $T/A $T/B > $T/sources
mkdir -p $T/home/.go-jupyter
scripts/go-jupyter-link-skills --home $T/home --sources $T/sources            # A wins `demo`
scripts/go-jupyter-link-skills --home $T/home --sources $T/sources --no-fetch # second run: no changes
```

Change a repository, commit, run again, and read the log lines; `--dry-run`
prints the commands instead of running them. `--template-skills DIR` stands
in for the template directory when testing the "unmodified template copy is
swapped for the link" rule.
