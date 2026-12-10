# go-jupyter — notes for an agent working in this repo

This repo deploys a JupyterHub-on-EC2 box that gives each user an isolated Unix
account with Claude Code + JupyterLab, seeded from a starter template. If you are
an agent helping someone fork and run their own, start with `README.md`, then
this file for the operating rules.

## What lives where

- `terraform/` — the AWS deployment. `variables.tf` is the full input surface;
  `terraform.tfvars.example` is the copy-and-edit starting point. `main.tf`
  provisions the instance/EIP/SG/IAM/DNS; `user_data.sh.tpl` is the cloud-init
  script rendered at apply time.
- `jupyterhub_config.py` — hub auth (PAM and/or GitHub OAuth), the spawner, the
  per-user environment, and first-login home seeding from `user-templates/`.
- `user-templates/<template>/` — a starter home. Files here are copied into a
  user's `/home` once, on first login. Edit these to change what curators get.
  Delivery to *existing* homes is split: `news/` follows `main` automatically
  (skills-sync timer, ~5 min); `CLAUDE.md`, `README.md`, `.bashrc`, `.mcp.json`
  reach existing homes only when an operator runs `go-jupyter-refresh-user
  --all`. A template change is not delivered until both have happened (see the
  README's operating notes).
- `skill-sources.txt` — the skill repositories (geneontology/go-skills first,
  geneontology/go-ontology second as a blobless sparse clone of its skills and
  `src/ontology`, two ODK-bound skills excluded from the personal links, though
  a session started inside `~/go-ontology` still sees them as project skills;
  first listed wins a name collision). Skills are NOT authored in this repo, and not edited on the box
  either (2026-10-14, #87): each source is checked out once, root-owned, under
  `/var/lib/go-jupyter/skill-sources/<repo>` (the store), and
  `~/.claude/skills/<skill>` links into it (`scripts/go-jupyter-link-skills`,
  run by the timer on every tick, by `refresh-user`, and at first login;
  `--update-store` is the fetch). A curator's copy under a canonical name is
  set aside to `~/.go-jupyter/skill-overrides/`, never deleted; a curator's own
  skill under another name is left alone by decision. `workspace` sources
  (go-ontology) also keep a per-user clone, for editing the repository, not
  the skills. The only skill directories left under
  `user-templates/*/.claude/skills/` are the tutorial's workshop-specific ones
  (`exercise`, `recap`), which stay out of go-skills for now by decision
  (2026-09-28). Should another skill ever need to move out of a template: land
  it in go-skills, let the link pass run (it sets each home's copy aside and
  links the canonical one), verify the homes show links, then delete the
  template copy.
- `scripts/`, `systemd/` — boot and runtime helpers (skills sync timer, trace
  sync timer, user add/refresh/migrate).
- `vendor/` — third-party files kept unmodified, with their license and the
  commit they came from in a README next to them: `vendor/langfuse/` is
  Langfuse's Claude Code hook, which `go-jupyter-trace-sync` runs as root
  against the archived transcripts (#28). Update by replacing the file at a
  newer commit; never edit it here.
- `etc/` — files cloud-init installs verbatim: `gitconfig` (system-wide git:
  gh as credential helper), `needrestart/go-jupyter.conf` (needrestart must
  not "restart" the curators' transient server units; see the operating
  rules), `jupyter/labconfig/page_config.json` (turns off JupyterLab's
  "Build Recommended" dialog and Build button, which no curator can act on
  here) and `stubs/` (`docker`, `robot` stand-ins that explain the missing
  ODK toolchain; delete them when Docker arrives, #74).

## Operating rules

- **Secrets are out-of-band, always.** Credentials are referenced by path in the
  gitignored `terraform.tfvars`, read at plan time, and delivered via cloud-init.
  Never write a key, token, or password into a tracked file. If you need a new
  secret, add a variable that takes a *path*, not the value.
- **Tighten the security group before sharing a URL.** `allowed_ssh_cidrs` and
  `allowed_web_cidrs` default to `0.0.0.0/0` for first bring-up. A
  Cloudflare-fronted box sets `web_ingress = "cloudflare"` (GO's box since
  2026-11-06): 443 admits only Cloudflare's published IPv4 edge ranges,
  fetched at plan time, and port 80 is closed, so the only way to the hub is
  through the edge and its rules. The plan refuses to proceed if the range
  list does not answer 200, has a line that is not an IPv4 prefix, or parses
  to fewer than 10 prefixes. Rollback is `web_ingress = "cidrs"`, plan,
  apply. The verification list and its limits (a loopback probe on the box
  does not test the security group) are in the README, "The origin answers
  only Cloudflare".
- **`prevent_destroy` guards the instance** because a replacement wipes every
  user's `/home` (there is no standing backup). The AMI and `user_data` are
  `ignore_changes` (first-boot-only inputs; cloud-init runs once), so a plain
  `terraform plan` stays clean as the template and Canonical's images move on.
  Anything else that forces replacement (subnet, key pair, a CPU architecture
  change, which needs a different AMI) turns the plan into an error — read it.
  `instance_type` within x86 is an in-place change (stop, modify, start; the
  r7i.large→r7i.xlarge resize of 2026-11-06 was one, "1 to change, 0 to
  destroy"; README, "Resizing the instance"). A rebuild is a deliberate blue/green:
  second stack, `scripts/go-jupyter-migrate`, repoint, retire (README).
- **First boot writes things `go-jupyter-update` never touches.** The helpers
  in `/usr/local/sbin`, the systemd units, `/etc/claude-code/managed-settings.json`,
  `/etc/gitconfig` (from `etc/gitconfig`), `/etc/needrestart/conf.d/go-jupyter.conf`
  (from `etc/needrestart/`), `/etc/jupyter/labconfig/page_config.json` (from
  `etc/jupyter/labconfig/`), `/etc/jupyterhub/jupyterhub.env`
  (including the generated `JUPYTERHUB_CRYPT_KEY`), `/etc/default/go-jupyter`
  (backend, `GO_JUPYTER_ALLOWLIST_AUTHORIZATION` and `GO_JUPYTER_RESET_DAYS`),
  `go-jupyter-reset-sessions` with its service and timer, `go-jupyter-trace-offsite` (and `go-jupyter-langfuse-rows`, which it calls) with its service and timer
  (and its `GO_JUPYTER_TRACE_ARCHIVE_BUCKET` / `_REGION` lines in `/etc/default/go-jupyter`), `go-jupyter-refresh-cert` with its service and timer
  (and its `GO_JUPYTER_WILDCARD_CERT_S3_URI` / `GO_JUPYTER_CERT_DOMAIN` lines in `/etc/default/go-jupyter`), `go-jupyter-trace-sync`, `go-jupyter-redact-transcript` and
  `go-jupyter-report-marks` with the trace-sync service and timer, `go-jupyter-session-summary` and the
  SessionEnd hook that runs it (in the managed settings), `/etc/go-jupyter/langfuse.env` (from
  `langfuse_env_path`; placed by hand on a running box) and the
  `cleanupPeriodDays` key in the managed settings (#28), the system tools the skills call (`runoak` under `/opt/uv-tools`, obo-scripts under
  `/opt/obo-scripts`, and until #74 the `docker`/`robot` stand-ins from `etc/stubs/`) and
  the global Claude Code npm install are all written by cloud-init once.
  `go-jupyter-update` pulls the repo and restarts the hub; it does not reinstall
  any of them. To change one on a running box, change it in the repo *and* put
  the file in place by hand. Edits to `user_data.sh.tpl` reach only boxes built
  after them; the running instance ignores `user_data` drift (see above).
- **The origin certificate is a copy of an S3 bundle, and its expiry cannot
  be seen from outside.** Caddy serves `/etc/go-wildcard/`; the certificate is
  renewed elsewhere and published to `wildcard_cert_s3_uri`, and
  `go-jupyter-refresh-cert` (daily timer) copies a newer one in and reloads
  Caddy. Cloudflare answers visitors with its own certificate, so a lapsed
  origin certificate shows no symptom (2026-11-19 to 2026-12-09 on GO's box,
  before the helper existed). When asked whether the box is healthy, read the
  served certificate on the box and the unit's last result; do not infer
  either from the site answering (README, "The origin certificate").
- **One housekeeping rule, one number (since 2026-11): anything nobody has
  touched for `GO_JUPYTER_RESET_DAYS` days is reset.** Servers (idle-culler,
  a hub service with its own role), notebook kernels (`c.Spawner.args`) and
  Claude sessions (`go-jupyter-reset-sessions`, hourly) all read that one
  value from `/etc/default/go-jupyter`; README, "The reset rule", has the
  why and the arithmetic (0.23 GB per session; 7 days is about 28 GB for 20
  curators, hence the 32 GB instance). Decided by kltm on 2026-11-02 after
  the memory outage, against per-curator caps, pressure valves, cgroup
  limits and alerts: the box is meant to stay up silently, and the only
  tuning is lowering the number or raising the instance size. Do not add
  a second mechanism or an alert without that decision being revisited.
  One case for that revisit is on record: the rule covers servers, kernels
  and Claude sessions, not other processes, and a runaway command in a
  curator's terminal held three of the four CPUs for nine days unnoticed
  (2026-11-30 to 2026-12-09; README, "The reset rule").
  The accidental second mechanism, needrestart stopping every transient
  server unit (and the sessions in it) after a library security update, is
  switched off by `etc/needrestart/go-jupyter.conf` (2026-11-06); keep it.
  The session helper acts only on what it can verify (pid, owner, start
  time, a known status value); anything else is logged and skipped, so a
  Claude Code format change makes it do nothing rather than the wrong thing.
  That has happened once: Claude Code 2.1.321 and later report a status
  `shell` the helper does not know, so those sessions are logged, skipped
  and never reset (seen 2026-12-09; `scripts/README.md`).
- **The transcript archive has an off-box copy, and the box can only add to
  it (#124, 2026-11).** `go-jupyter-trace-offsite` syncs
  `/var/lib/go-jupyter/traces` and the forwarding state to the S3 bucket in
  `terraform/archive.tf` every night. The instance role may list and upload;
  it has no read, no delete, and the bucket is versioned with nothing
  expired, so do not add `--delete` to the sync, a lifecycle expiry to the
  bucket, or read or delete rights to the role. The bucket is `prevent_destroy`
  and is meant to outlive the instance: a rebuild restores from it (README,
  "The off-box copy of the archive"). Readers are the account's developers by
  decision (kltm, 2026-11-18: working records, not secrets, not public), so
  no named-reader policy; keep transcript content and account names out of
  issues and PRs all the same.
- **Which Langfuse organization the hub's project is in decides what you can
  see (2026-11-18).** GO's traces go to the project `go-ai-hub` on Langfuse
  Cloud (US host), in the organization "Gene Ontology (Pro)", which holds a
  research plan. Until that day the project sat in a second organization on
  the free plan (now "Hobby GO", empty), and two things followed that looked
  like data loss and were not: the API returned only the last 30 days, and at
  50,000 units in a billing month Langfuse announced it would suspend
  ingestion. Moving the project between organizations (kltm, in the Langfuse
  UI) changed nothing on the box: the key kept working, forwarding did not
  stop, and history back to July 2026 was returned again. So before
  concluding that Langfuse has lost or dropped something, ask the key where
  it lives (`GET /api/public/projects` names the project and its
  organization) and what plan that organization has. The plan, its unit
  allowance, credits and billing are visible only in the Langfuse UI:
  organization-scoped API keys exist on the Enterprise plan only, so a
  project key answers organization endpoints with 403. The archive and the
  nightly `langfuse-rows/` export (above) are what make the record
  independent of any of this.
- **A flagged delivery check is not yet a known loss (open, 2026-11-18).**
  `go-jupyter-trace-sync` lists a session under
  `/var/lib/go-jupyter/langfuse-state/failed/` after three looks that did not
  find the trace of the last turn the hook reported. On 2026-11-18, 95 of
  about 750 session records were listed; Langfuse had every one of those
  sessions but not that turn. One was measured and is a real gap (the day's
  turns are in the archive and not in Langfuse); whether the rest are lost
  turns or a difference in how turns are counted is not established (#124).
  Langfuse's totals may therefore run slightly under the archive's. Measured
  over the 30 days to 2026-12-03 they did not: 5.67 billion tokens counted
  from the archive (one count per API request, subagent files included)
  against Langfuse's 5.68 billion, and $3,887 against $3,902 at list price.
  Claude Code's own cost figure (`cost-state` entries in a transcript) is not
  a third source for totals: it ran about 13% above list price and stops at
  the last time the session wrote it.
- **A jupyterlab or jupyter-server upgrade is finished by restarting the
  running servers.** `go-jupyter-update` installs the new lock and restarts
  the hub, but each running single-user server keeps the old Python code in
  memory while it serves the new static assets from disk; on 2026-11-06 that
  showed up as JupyterLab's "Build Recommended" dialog listing every core
  package "changed from ~4.6.6 to ~4.5.6" (now suppressed by
  `etc/jupyter/labconfig/page_config.json`, since no curator can build and
  the dialog had no useful answer). The fix is the server restart, in a
  quiet window after checking who is active (`go-jupyter-reset-sessions
  --dry-run` lists busy sessions): `systemctl stop
  'jupyter-*-singleuser.service'` ends the old servers and their Claude
  sessions (summaries written); the next visit starts a server on the new
  code. Say so in NEWS when the upgrade is user-visible.
- **A helper ships before the change that feeds it.** The timer runs whatever
  `go-jupyter-link-skills` is installed in `/usr/local/sbin`, within five
  minutes of a merge. If a merge changes both the helper and its input
  (`skill-sources.txt`), install the new helper on the box first, then merge;
  the other order runs the old helper on the new input (2026-09-29: it would
  have full-cloned go-ontology into every home). Same rule for the seed hook
  in `jupyterhub_config.py`, which needs a hub restart to change. When the
  wrong pairing would act on homes (2026-10-14: the store-model helper on the
  old sources file would have retired every untouched `~/go-ontology` clone),
  take the timer out first: `systemctl disable --now` (a plain `stop` does
  not survive a reboot), merge, pull and install together, dry-run the
  helper on one account and then all, re-enable, and start the service once
  by hand (a re-enabled timer with only monotonic triggers has no next
  elapse until its service has run; README).
- **Skill documentation has two homes, and a review checks placement first.**
  This repo documents delivery: sources, clones, links, helper runs, template
  exceptions (README, "How a skill change flows"). go-skills documents writing
  and proposing a skill (its CONTRIBUTING), go-ontology its own. A docs change
  here that explains authoring belongs there; one in go-skills that explains
  the box belongs here. When reviewing such text, settle which side each
  sentence is on before checking the sentences, and check them against the
  helpers as installed, not from memory (2026-09-30: a review got the
  placement wrong and two helper defects were found only by the second pass).
- **One PR at a time, based on `main`.** Merges here are done by hand and the
  base branch is not always deleted; a PR stacked on another branch then merges
  into that branch instead of `main` (it happened twice on 2026-09-29). Rebase
  the next PR onto `main` after each merge rather than stacking.
- **Apply only what you have read.** `terraform plan -out=<file>` first, then
  `terraform apply <file>` as a separate step; never `-auto-approve`, and never
  chain plan and apply in one command. A plan that destroys anything is a
  decision for the operator, not a detail to scroll past.
- **Workshop mode is an explicit choice, not a default to leave unexamined.**
  The shipped config runs Claude Code with `--dangerously-skip-permissions` and a
  shared backend key so non-technical curators aren't blocked mid-task. That is
  safe only on a disposable, trusted-participant, time-boxed workshop host. For
  anything else, restore permission prompts and per-user credentials (see the
  README's "Workshop mode" note).
- **Nothing on the box writes to production Noctua, and nothing on it holds
  a production credential (kltm, 2026-10-14).** Not a default to be argued
  per case: a prohibition. Reviewing a production model is read-only through
  Noctua's public download route (`http://noctua.geneontology.org/download/
  gomodel:<id>/owl`, Turtle despite the name; `/gpad`; no token; HTTP only;
  the same route on noctua-dev), which is what the go-skills `gocam-review`
  skill uses. Reading production is permissible in general (kltm,
  2026-12-03): curators review production models from the hub, and sessions
  also use barista's model search. The `geneontology/noctua-models`
  repository on GitHub is not a current copy: commits land every 5 minutes
  and raw files are cached for 5 more, and a review run on it has reported
  on a version the curator had already changed (go-skills#37).
  The curator's own writes go to noctua-dev with their own token (the `noctua`
  skill); edits to a production model are the author's, in Noctua, outside the
  hub. Enforcement on the box is #3; whether production editing could ever be
  allowed is #49 and stays open.
- **A model on noctua-dev that another session touched by mistake is put
  back with minerva's undo, never with an edit (#95, 2026-10-15).** Minerva
  stamps the token holder's ORCID and the day onto a model on every
  annotation edit, `remove-annotation` included, so an operator's edit swaps
  one wrong contributor for another; only the author's own token leaves a
  clean list that way. `undo`, `redo`, `store` and `reset-model` do not
  stamp. The per-model undo stack lives in minerva's memory (one event per
  batch request; only changes that took effect, inverted in reverse order),
  so the sequence is: `get-undo-redo` (privileged, so it needs a token) to
  see the events and their owners, `undo` once per event with an export and
  a diff after each, `store`, then a diff of the public download against the
  drop-box copy of the model. `reset-model` reloads the stored copy and
  clears the history: the backout of last resort, and the end of the undo
  route. A `redo` seen on 2026-10-15 did not restore one declaration axiom,
  so it is not the backout. The method and the first repair are on #95. An
  operator's noctua-dev token is needed; it is not on the box and stays out
  of the repo.
- **Barista keeps its sessions in the barista process (noctua-dev and
  production alike; `barista.js`, no store), so a barista restart logs every
  curator out at once.** On the hub that looks like every curator's
  `noctua barista` commands answering `You are using a bad token; please
  remove it.` within the same hour; the remedy is each curator fetching a
  new token from the noctua-dev landing page (the `noctua` skill's token
  section), not anything on the box. Until noctua#1143 (dev, 2026-10-15) and
  noctua#1142 (master, 2026-10-22) an authenticated call to an API namespace
  the barista was not configured for, such as `minerva_public` on dev, the
  mix-up the skill warns about, crashed barista and caused exactly that.
- **The drop-box contract is owned by `geneontology/go-cam-drop-box`; the
  skills (in geneontology/go-skills) implement it.** Since 2026-09-24 a submission is `<dev id>.yaml`
  + `<dev id>.ttl` exported from the stored noctua-dev model; the model's state
  is the curator's, and work in progress is a draft PR. When that contract
  moves, change all of these in the same push, or curators get contradictory
  instructions: `save-to-drop-box/SKILL.md`, the noctua skill's store/export
  section, the template `CLAUDE.md` (skill list and the "where is my work
  safe" table), and `news/NEWS.md`. The drop-box CI rejects a newly added
  legacy-style (single YAML, `gcdb-` id) file with a message pointing at a
  stale session, so a mismatch fails loudly rather than merging.
- **The GitHub sign-in is also the `gh` login (#31, since 2026-09-29).** The
  hub asks GitHub for `repo`, `read:org`, `user:email`, keeps the token as
  encrypted auth_state (key generated on the box), and at spawn logs the user's
  `gh` in with it unless gh is already logged in or `~/.go-jupyter/no-gh-token`
  exists. The token then lives where a manual `gh auth login` would put it, so
  `gh auth logout` and the manual login keep working as the fallback. This is
  a convenience, not a narrowing: the token can do what the curator can, in
  every process of their session. Changing the scopes makes GitHub re-ask
  every user for consent at their next sign-in.
- **Who may sign in is `users.yaml`, filtered on one authorization, read at
  every login (#83).** `go-jupyter-refresh-allowlist` (half-hourly timer, and by
  hand) rebuilds `/etc/jupyterhub/github_allowed_users.txt` from go-site's
  `metadata/users.yaml`, keeping entries whose
  `authorizations.<GO_JUPYTER_ALLOWLIST_AUTHORIZATION>.allow-login` is true
  (`go-ai-hub` on GO's box; empty admits every GitHub handle). The hub checks
  that file at each sign-in, so a change in `users.yaml` is live within about
  35 minutes, no restart; a removed person keeps their home, is refused at their
  next sign-in, and keeps a running server until the next hub restart. The
  script never writes an empty list and refuses one that lost more than half
  the names unless `--force`; `--dry-run --source <raw URL of a branch>`
  previews a `users.yaml` change before it merges. The check runs only at a
  GitHub sign-in: a hub cookie (14 days) survives restarts and skips sign-in,
  so neither a removal nor a new OAuth scope reaches a person until their
  cookie lapses or they log out. Do not report a gate or scope change as
  "live for everyone" before then.
- **Each user is a real Unix account on a shared host.** The hub runs
  privileged to create accounts; treat a hub compromise as a host compromise and
  keep the box disposable. That account boundary is the only isolation between
  curators: their GitHub token (from the hub sign-in) sits in the home, and the
  planned Docker access for the ODK toolchain (#74) is root-equivalent by
  design of the `docker` group. Accepted for now; #75 collects the options.
  Since #95 each user's server is a transient systemd unit with a private
  `/tmp` (`jupyterhub-systemdspawner`, `isolate_tmp`), after a leftover
  `/tmp/req.json` from one curator was posted to noctua-dev by another's
  session. The account boundary itself is unchanged (`disable_user_sudo` is
  off: its `NoNewPrivileges` breaks `ping`). Since 2026-10-18 the hub keeps
  running servers across its own restarts (`cleanup_servers = False`), so a
  spawner change reaches a server only when it is next started; to push one
  to everyone, stop the units deliberately after checking who is active
  (README, "Operating notes").

## Backends

Claude Code talks to either the first-party Claude API (`backend = "anthropic"`,
using an API key file) or Anthropic models on Vertex AI (`backend = "vertex"`,
using a GCP service-account key). The choice is written to
`/etc/default/go-jupyter` and can be flipped in place with a hub restart.

Model policy (2026-09-29, #24): sessions get `ANTHROPIC_MODEL=opus` and the
managed setting `fallbackModel: ["sonnet"]`, Claude Code's aliases for the
current Opus and Sonnet releases, so no model ID is pinned in the repo. Opus is
the main driver by decision (it replaced Fable primary with Opus fallback, the
2026-09-22 policy). Claude Code resolves the aliases per version, which makes
`go-jupyter-update-claude` (hourly timer, newest npm release at least two days
old, idle-gated, frozen by `/etc/go-jupyter/hold-claude`) the path by which
curators reach newer models. Changing the primary model is two edits, the env
in `jupyterhub_config.py` (hub restart) and the managed settings file (in the
template and, by hand, on the box), plus a NEWS entry.
