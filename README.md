# go-jupyter

A reproducible **JupyterHub-on-EC2** deployment that gives each user an isolated
Unix account with [Claude Code](https://www.anthropic.com/claude-code) and
JupyterLab, seeded from a starter template. The Gene Ontology project uses it to
run **agentic biocuration** workshops — curators work with an AI agent in a
browser terminal — but nothing here is GO-specific by necessity: point it at your
own fork, domain, and templates and you have your own agent workshop box.

This repository is public and self-contained. It contains **no secrets**: every
credential is supplied out-of-band at deploy time (see [Secrets](#secrets)).

## Background

GO runs this as the **GO AI Hub**, a closed beta for GO curators at
<https://jupyter.geneontology.io> (GitHub login, allowlisted from GO's
`users.yaml`). Each curator gets a Unix account with JupyterLab, a terminal, and
Claude Code preloaded with GO-CAM curation skills: Noctua access through
barista, literature and protein lookups, GO-CAM best practice, and a save path
that submits finished models to
[`go-cam-drop-box`](https://github.com/geneontology/go-cam-drop-box) for review
and promotion into production Noctua.

The approach, the training modules, and the first four-hour workshop with 37
curators are described in Carbon, Moxon, Van Auken, Gaudet and Mungall,
*Agents for Everyone: A Workshop Framework for Building Agentic AI Capabilities
in a Distributed Curation Community* (arXiv:2608.27675,
<https://arxiv.org/abs/2608.27675>, August 2026). Its conclusion is the design
brief for this repo: remove technical barriers, introduce capabilities
gradually, and ground exercises in familiar curation tasks.

## Architecture

```
        Cloudflare / DNS (optional)
                 │
          :443   ▼
        ┌─────────────────── EC2 (Ubuntu 24.04) ───────────────────┐
        │  Caddy  ──TLS──►  JupyterHub (127.0.0.1:8000)             │
        │                     │ spawns a single-user server        │
        │                     ▼   per Unix account                 │
        │  /home/<user>/  ← seeded once from user-templates/<t>/    │
        │     └─ Claude Code (anthropic | vertex backend)          │
        └───────────────────────────────────────────────────────────┘
```

- **Terraform** (`terraform/`) provisions the instance in an existing VPC/subnet,
  an Elastic IP, a security group, an instance IAM role, and (in `direct`
  fronting) a Route53 A record.
- **cloud-init** (`terraform/user_data.sh.tpl`) installs the stack, clones this
  repo, and writes the hub config. Re-running it replaces the instance, so a
  `prevent_destroy` guard protects the users' home directories.
- **JupyterHub** (`jupyterhub_config.py`) authenticates users (PAM and/or GitHub
  OAuth), spawns a per-user server, and seeds each new home from a chosen
  template.
- **Caddy** terminates TLS using a wildcard cert bundle you supply from S3
  (`wildcard_cert_s3_uri`), fetched at boot via the instance IAM role so the
  private key never touches Terraform state, and checked against the bundle
  every day after that (`go-jupyter-refresh-cert`; operating notes, "The
  origin certificate"). (Per-host Let's Encrypt is not wired in this version.)
- **Starter templates** (`user-templates/`) are plain files (skills, docs,
  dotfiles) copied into a user's home on first login. A systemd timer keeps the
  skills in sync with the repo.

## Deploy your own

Prerequisites: an AWS account with a VPC/subnet, an SSH keypair, a Route53 zone
you control, a wildcard TLS cert bundle (certbot tree, tar.gz) in an S3 bucket
you control, and an agent backend key (a Claude API key, or a GCP service
account for Vertex). `route53_zone_name` and `wildcard_cert_s3_uri` are required.
The VPC and subnet are found by their `Name` tags (`vpc_name_tag`,
`subnet_name_tag`, both default `default`); set them if yours differ.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # then edit — see the comments in it
terraform init
terraform apply
```

Point `git_repo_ssh_url` at your own fork to serve your own skills and
templates. `terraform.tfvars`, state, and any `*-inventory` files are
gitignored.

## Curator access and workshop mode

Users log in over HTTPS (PAM accounts you seed, or GitHub OAuth) and land in a
JupyterLab with a terminal. Each gets a real Unix account on a shared host.

Who may sign in with GitHub comes from go-site's `metadata/users.yaml`: with
`allowlist_authorization` set (GO uses `go-ai-hub`), the entries whose
`authorizations.<key>.allow-login` is true; with it empty, every entry that has
a GitHub handle. `go-jupyter-refresh-allowlist` rebuilds the list every half hour and
the hub reads it at every sign-in, so adding or removing someone is an edit to
`users.yaml` and nothing on the box. A removed person keeps their home and any
running server; their next sign-in is refused.

> **Workshop-mode tradeoff, stated plainly.** As shipped, the launcher and the
> seeded shell start Claude Code with `--dangerously-skip-permissions` (and the
> launcher additionally with `--trust-workspace`) so non-technical curators
> aren't stopped by per-action confirmation prompts, and the agent backend key
> is shared across users. This is appropriate only for a
> **controlled, time-boxed workshop on a disposable host with trusted
> participants**. For anything longer-lived, turn permission prompts back on
> (remove that flag in `user-templates/*/.bashrc`; the `jupyter-data/` launcher
> definition that also carries it is not installed by anything, a leftover of
> the first release) and give each user their own backend credential. Hardening this into a safe default is on the
> roadmap.

## Secrets

Nothing sensitive lives in this repo. Credentials are referenced by path in your
gitignored `terraform.tfvars`, read at plan time, and delivered to the box via
cloud-init (never committed, never in the repo's history):

- agent backend key → `/etc/anthropic-api-key` or `/etc/gcp-credentials.json`
- GitHub deploy key (only if your source repo is private) → baked into user_data
- optional NCBI E-utilities key → `NCBI_API_KEY` in `/etc/default/go-jupyter`
- JupyterHub auth-state key (`JUPYTERHUB_CRYPT_KEY`) → generated on the box at
  first boot into `/etc/jupyterhub/jupyterhub.env`; not an operator secret. It
  encrypts the GitHub OAuth token the hub keeps between sign-in and spawn so
  that `gh` can be logged in with it (see the operating notes).

## Operating notes

- **A hub restart leaves running single-user servers alone** (since
  `cleanup_servers = False`, October 2026): the hub re-adopts the units its
  database knows when it comes back, so `go-jupyter-update`,
  `go-jupyter-add-user` and `go-jupyter-remove-user` no longer end anyone's
  terminal or `claude` session. The other side of that: a change to what the
  spawner injects (environment, `isolate_tmp`, the token hand-off) reaches a
  user's server only when that server is next started. To push one to
  everyone, stop the servers deliberately, after checking who is active
  (`systemctl list-units 'jupyter-*'` says who is up; the last real turn in
  their transcripts says who is working, since Claude Code touches an idle
  transcript every couple of hours): `systemctl stop
  'jupyter-*-singleuser.service'`, or one user's unit. Files on disk are
  safe either way; a stopped server's private `/tmp` is gone.
- **Each user's server is a transient systemd unit with a private `/tmp`
  (since #95, October 2026).** `jupyterhub-systemdspawner` with `isolate_tmp`
  starts every server as `jupyter-<user>-singleuser` under `PrivateTmp`, after
  a request file one curator's session had left at `/tmp/req.json` was read and
  posted to noctua-dev by another curator's session. What follows from it:
  - A session's `/tmp` and `/var/tmp` are its own and are emptied when the
    server stops or its unit is restarted (a hub restart, or the stop button
    on the hub's control panel; logging out does not stop a server); the
    template `CLAUDE.md` tells Claude to keep anything that matters under
    the home. The host's `/tmp` keeps the old leftovers; sessions cannot see
    them, and nothing deletes them. `/dev/shm` and the home are still shared
    between a user's own sessions, which is why the template rule is `mktemp`
    everywhere, never a fixed name.
  - A user's server log is `journalctl -u jupyter-<user>-singleuser`, no longer
    the hub's journal; `systemctl list-units 'jupyter-*'` lists who is up. A
    spawn that `systemd-run` refuses (a bad property, a D-Bus failure) is not
    reported at once: the spawner polls for the unit for the full
    `start_timeout` (300 s) before the hub shows an error, and the reason is
    in `journalctl -u jupyterhub` from the moment of the click.
  - The spawner's `disable_user_sudo` is off: its `NoNewPrivileges` also
    drops file capabilities, which breaks `ping` on Ubuntu 24.04. Nothing
    about setuid changes from before; no curator has sudo anyway.
  - The hub no longer stops the units as it shuts down (`cleanup_servers`
    is off, see above) and reconnects to the ones its database knows when it
    starts. To stop them all by hand:
    `systemctl stop 'jupyter-*-singleuser.service'` (the `.service` suffix
    matters: a glob without it matches nothing and exits 0).
  - Verify after the deploying restart, once someone has spawned:
    `systemctl show jupyter-<user>-singleuser -P PrivateTmp` prints `yes`
    (`-p` prints `PrivateTmp=yes`), and
    `ls -d /tmp/systemd-private-*-jupyter-<user>-singleuser.service-*/tmp`
    is that session's private directory; the unit's full name, with
    `.service`, is part of it, and the glob must be expanded by root (a
    `sudo -i` shell, not `sudo ls`, since the directory is mode 0700).
    Verified on the first login after the deploy, 2026-10-15: the unit saw 3
    entries in `/tmp` against 1078 on the host, and the leftover
    `/tmp/req.json` was not among them.
  - Deploying it: `sudo go-jupyter-update` runs `uv sync` (which installs the
    spawner package from `uv.lock`) and restarts the hub; then
    `sudo go-jupyter-refresh-user --dry-run --all` and, when the plan reads
    right, `--all`, because the template `CLAUDE.md` rule reaches existing
    homes only that way (the `news/` entry follows by itself through the
    sync timer within minutes). Pick an idle window (next bullet) and merge
    with it. The old spawner's servers die with the hub; if the hub had
    crashed before the update, check `pgrep -af jupyterhub-singleuser` after
    it stops and end any survivor by hand, or it runs on outside any unit.
- **Idle is not the same as absent.** Curators leave JupyterLab tabs and
  `claude` processes running for days. To know whether anyone is *working*,
  read the timestamp of the last `user`/`assistant` entry in each
  `~<user>/.claude/projects/*/*.jsonl` (the files are append-only). Two signals
  that look right but are not: those files' mtimes, which idle `claude`
  processes bump every few minutes, and the hub's `last_activity`, which an
  open browser tab keeps fresh by polling.
- **The reset rule (since November 2026): anything nobody has touched for
  `GO_JUPYTER_RESET_DAYS` days is reset.** One number, in
  `/etc/default/go-jupyter` (Terraform `reset_days`, default 7), applied to
  three things by their own standard mechanisms:
  - a user server with no browser connected for that long is stopped by
    `jupyterhub-idle-culler`, a hub-managed service defined in
    `jupyterhub_config.py` with its own role (without the role JupyterHub 5
    answers 403 and nothing is culled). The curator's next visit starts a
    fresh server; terminals are gone, files are not;
  - a notebook kernel idle that long with no browser connected is shut down
    by jupyter_server's kernel culler (`c.Spawner.args`); outputs stay and
    the kernel restarts on the next run. The args reach a server when it
    next starts, so they arrive as servers cycle;
  - a Claude Code session with no turn for that long is closed by
    `go-jupyter-reset-sessions` (hourly timer; `scripts/README.md`) with the
    SIGTERM a server stop sends, so the SessionEnd hook writes the summary;
    the transcript stays and the exact `claude --resume <id>` command is
    appended to `~/.go-jupyter/closed-sessions.log` in the curator's home.
  Why: on 2026-11-02 the 16 GB box filled with 66 Claude sessions nobody had
  touched for 2 to 7 days plus 19 servers and their kernels, and hung for two
  hours. Curators never close sessions (20 of 117 endings in 17 days); the
  deploy restarts of late October had been clearing them by accident. Each
  session costs about 0.23 GB, a server about 0.2 GB plus kernels, so the
  rule bounds the box at one window's worth of use: 7 days is about 28 GB
  for 20 active curators, which is why GO's box is an r7i.xlarge (32 GB).
  The number is the only knob: lower it before adding curators, or move up
  an instance size. Changing it: edit the file, `systemctl restart
  jupyterhub` for servers and kernels; the session timer reads it hourly.
  `touch /etc/go-jupyter/hold-reset` freezes the session half;
  `go-jupyter-reset-sessions --dry-run` shows what it would close now. No
  alert is wired on purpose: the rule is meant to keep the box up silently.
  What the rule does not reach is a process that is none of the three. From
  2026-11-30 to 2026-12-09 a `yes` typed into a JupyterLab terminal ran
  unattended and held about three of the box's four CPUs (itself, the
  terminal's server reading its output, and the kernel threads between
  them); every session was slower for nine days and nothing on the box said
  so. When the hub is reported slow, look there first: `cat
  /proc/pressure/cpu` (a `some avg10` in the tens means tasks are waiting
  for a CPU), `/proc/loadavg` against `nproc`, and `ps -eo
  user,pcpu,etimes,args --sort=-pcpu | head`; a terminal command with days
  of elapsed time is the tell.
  The one other thing that used to reset everyone was an accident, now
  switched off: Ubuntu's unattended-upgrades runs needrestart after a
  library upgrade, and needrestart "restarts" each service mapping the old
  library. A user server is a transient unit, so the restart is a stop that
  takes every Claude session with it (2026-11-06, 22:24 PST: all 11 servers
  and 36 sessions, two seconds after an `apt` security update).
  `etc/needrestart/go-jupyter.conf`, installed as
  `/etc/needrestart/conf.d/go-jupyter.conf`, tells needrestart to leave
  `jupyter-*-singleuser` units alone; the hub itself may still be restarted,
  which servers survive (`cleanup_servers = False`). Check with `needrestart
  -b -r l`, which lists instead of acting.
- **Resizing the instance.** `instance_type` is an in-place change for the
  AWS provider (`terraform plan` shows "update in-place", 0 to destroy):
  AWS stops the instance, changes the type and starts it; the Elastic IP,
  the root volume and every home stay. About 5 to 10 minutes down, during
  which every user server ends (the SessionEnd hooks run, summaries are
  written, nothing on disk is touched); the hub comes back on boot and the
  next visit starts each curator's server. Sequence: pick a quiet window
  (`go-jupyter-reset-sessions --dry-run` lists sessions and how many are
  busy), set `instance_type` in `terraform.tfvars`, `terraform plan
  -out=<file>` and read it (one change in place, nothing destroyed),
  `terraform apply <file>`, then verify: ssh, `free -m` shows the new
  size, `systemctl status jupyterhub`, the login page through the edge.
- **Session traces: archive, redaction and Langfuse (since #28, October 2026).**
  Every five minutes `go-jupyter-trace-sync.timer` runs `go-jupyter-trace-sync`
  as root. Four steps per seeded account. (1) Archive: rsync of
  `~/.claude/projects/` (the Claude Code transcripts, subagent transcripts
  included) into `/var/lib/go-jupyter/traces/<user>/projects/`, root-only,
  never deleted from, in-tree symlinks only; an account whose `~/.claude` or
  `~/.claude/projects` is itself a symlink is skipped, logged and listed under
  `langfuse-state/failed/<user>/symlink`, because root must not follow a
  curator's link into someone else's files. The managed
  setting `cleanupPeriodDays: 3650` stops Claude Code from deleting the
  originals after 30 days (on a box built before #28, add it to
  `/etc/claude-code/managed-settings.json` by hand). (2) Redaction: every
  archived file is mirrored into `.../<user>/redacted/` through
  `go-jupyter-redact-transcript`, which masks credential-shaped values
  (barista and GitHub tokens, Langfuse, Anthropic and AWS keys, bearer headers,
  `KEY=value` lines whose key says token, secret, password or API key, quoted or
  not) and leaves everything else byte for byte; only the mirror is ever sent.
  (3) Forwarding, only when `/etc/go-jupyter/langfuse.env` exists
  (`LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, `LANGFUSE_BASE_URL`, all three;
  written by cloud-init from `langfuse_env_path`, or placed by hand, mode 0600,
  no restart) and one authenticated request to Langfuse succeeds: each mirrored
  transcript whose mtime or size changed since its last successful run is
  handed to Langfuse's own Claude Code hook (`vendor/langfuse/`, unmodified,
  run with the project venv's python), which sends one trace per completed
  turn (prompt, assistant text, tool inputs and outputs) with user id
  `github:<login>` for accounts in the GitHub allowlist (`local:<host>:<user>`
  otherwise) and the tags `box:<host>`, `claude-code` and any `skill:<name>`;
  a transcript quiet for a day gets one session-end payload, which flushes
  deferred subagent turns. The hook keeps a byte offset per transcript under
  `/var/lib/go-jupyter/langfuse-state`, so nothing is sent twice. No key is in
  any session, on any command line, or in the journal: the script sources the
  env file in subshells and hands curl its credentials on stdin.
  The hook is fail-open (an export it cannot deliver is reported on its
  stderr while its offset still advances), so the script treats a hook run
  with anything on stderr, a non-zero exit or a 120 s timeout as a failure,
  does not record it, and logs the reason; and later ticks look for the last
  turn's trace (ids are `sha256("<session>:<turn>")[:32]`): the first look
  half an hour after the forward, because ingestion is asynchronous and lags
  for minutes after an outage, the next half an hour after a miss, and only
  an answered, empty page from Langfuse's v2 observations API
  (`GET /api/public/v2/observations?traceId=…`, since #117; the trace
  endpoints it replaced go away on Langfuse Cloud on 2026-11-16) is a miss;
  after three misses the transcript is listed under
  `langfuse-state/failed/<user>/`. Looks come out of the general API bucket
  (30 a minute on Hobby), but a tick still makes at most four, 15 s apart:
  per-account listings of root observations (one row per trace, bounded to
  the due records' time range) for the three accounts listed longest ago that
  have a look due, which settle every record they contain, then direct GETs
  for the rest. Every generation carries
  the whole earlier conversation as its input, so a long transcript's spans
  grow with its length; a transcript over 1 MB that has never been forwarded
  is therefore shown to the hook in slices of 300 lines, text fields are
  capped at 6000 characters, and export batches are small and compressed. Turns the hook has advanced past are not
  re-sent by the script alone: see `scripts/README.md`, "Re-sending".
  (4) Reports: what a curator tells the `/report` skill (go-skills; one JSON
  record per report under `~/.go-jupyter/reports/`, #25) is archived next to
  the transcripts and posted by `go-jupyter-report-marks` as a Langfuse score
  `curator-report` on the trace of the turn it was made in (value = the
  category, comment = the curator's words and the agent's one context
  line, redacted, plus the issue URL), located from the archived transcript
  and the hook's own turn numbers, so no API read is spent; a report whose
  turn is not forwarded yet waits for a later tick, and after a day goes on
  the session instead. Filter by that score in Langfuse to read them.
  Verify with `systemctl list-timers 'go-jupyter-trace-sync*'`,
  `journalctl -t go-jupyter-trace-sync` (one summary line per run: accounts,
  archived, forwarded, reports, verified, failures), `ls /var/lib/go-jupyter/traces`
  and the Langfuse project. The box's key is project-scoped: Langfuse's
  organization-level endpoints answer it 403, and the plan, billing and
  Langfuse's own per-project migration status
  (`<region>.cloud.langfuse.com/v4-migration`) are in the UI, not the API
  (2026-10-23, #117). Deploying on a running box is by hand
  (`scripts/README.md` has the commands); `go-jupyter-update` would restart
  the hub, which this does not need. Update the vendored hook by replacing the
  file at a newer commit and recording the commit and sha256 in
  `vendor/langfuse/README.md`. Every secret baked into `user_data` (this env
  file included) is readable by any account on the box through the instance
  metadata service; that is a pre-existing property of the box tracked
  separately, and the reason the env file is better placed by hand.
- **The off-box copy of the archive (since #124, November 2026).** Until
  this existed, `/var/lib/go-jupyter/traces` had one copy, on the instance's
  disk, and Langfuse on its free tier (where GO's project sat until
  2026-11-18; it is now in an organization with a research plan) gives back
  only the last 30 days (and
  suspends ingestion past 50,000 units a month). `trace_archive_bucket` names
  an S3 bucket that Terraform creates (`terraform/archive.tf`): private,
  versioned, encrypted, with nothing ever expired. Every night at 02:30 PST
  `go-jupyter-trace-offsite.timer` runs `go-jupyter-trace-offsite`, an
  `aws s3 sync` (never `--delete`) of the archive to `s3://<bucket>/traces/`
  and of the forwarding state to `s3://<bucket>/langfuse-state/`. A transcript
  that grew is uploaded whole and the bucket keeps the version before it.
  Between runs, at most a day of transcripts exists only on the box.
  *Langfuse's own rows.* The same run calls `go-jupyter-langfuse-rows`, which
  reads the project's observations for the last 7 days and writes one file
  per UTC day, one JSON line per turn (trace id, user, session, start and end,
  Langfuse's cost, and per model the token counters and cost), to
  `s3://<bucket>/langfuse-rows/<yyyy>/<mm>/<yyyy-mm-dd>.jsonl`. The cost
  figure exists nowhere else, and Langfuse stops returning a day once it is
  older than the plan's window. The box cannot read the bucket, so nothing is
  compared with earlier exports: each night rewrites the whole file of each
  of those 7 days (the bucket keeps the earlier versions), which is also how
  a turn that reached Langfuse late gets in. A day with no rows writes no
  file, and an API failure writes none at all, so an empty or failed answer
  never replaces a day already kept. To fetch further back by hand (the first
  run, or after a gap longer than a week): `GO_JUPYTER_ROWS_DAYS=35
  go-jupyter-trace-offsite`. Without `/etc/go-jupyter/langfuse.env` the step
  is skipped and the summary line says `langfuse-rows=off`.
  *Who can do what.* The box's role may list and upload, nothing else: it
  cannot read an object back, delete one, or delete a version, so a
  compromised hub can neither read nor erase the copy. Readers are whoever
  the AWS account's own permissions let read S3. The transcripts are working
  records for the people improving the system: not secrets, not public
  (decided 2026-11-18).
  *Verify* on the box with `systemctl list-timers 'go-jupyter-trace-offsite*'`
  and `journalctl -t go-jupyter-trace-offsite` (one line per run: files
  uploaded per tree, failures); `go-jupyter-trace-offsite --dry-run` counts
  what the next run would upload. While a run uploads it holds trace-sync's
  lock, so the tree it reads is not being written; trace-sync's ticks in
  those minutes skip and catch up. The box cannot check the copy's content,
  so that is done from an operator's machine, for `traces/` and for
  `langfuse-state/`: compare
  `aws s3 ls --recursive --summarize s3://<bucket>/traces/ | tail -2`
  (objects, bytes) with `find /var/lib/go-jupyter/traces -type f | wc -l` and
  `du -sb --apparent-size /var/lib/go-jupyter/traces` on the box, then
  download one object (`aws s3 cp s3://<bucket>/traces/<path> .`) and compare
  its `sha256sum` with the file's on the box.
  *Restore* (a rebuilt box, or a lost disk). The box's role cannot read the
  bucket, so download on a machine whose credentials can, into an empty
  directory (`aws s3 sync s3://<bucket>/traces/ ./traces/`, the same for
  `langfuse-state/`), copy both to the box (`rsync -a` over ssh, to
  `/var/lib/go-jupyter/`), and there `chown -R root:root` and
  `chmod -R u=rwX,go=` on both trees. A sync returns the newest version of
  each object. Transcripts only grow, so before trusting a restore after a
  suspected compromise of the box, list versions
  (`aws s3api list-object-versions --bucket <bucket> --prefix traces/`) and
  look for any key whose newest version is smaller than an older one: that
  is an overwrite, and the older version is the good one. One earlier version
  is fetched with `aws s3api get-object --bucket <bucket> --key traces/<path>
  --version-id <id> <outfile>`.
  *A second stack* (the blue/green rebuild below) names the same bucket and
  sets `trace_archive_manage_bucket = false`: its role gets the upload grant
  and Terraform does not try to create a bucket that exists. The first
  stack's `prevent_destroy` on the bucket then stops a plain `terraform
  destroy` of that stack, on purpose. Before retiring it, hand the bucket
  over: `terraform state rm` the seven `trace_archive` bucket resources from
  the old stack, `terraform import` them into the new one, and set
  `trace_archive_manage_bucket = true` there; a plan should then show no
  change to the bucket. That is state surgery, done by a person.
  *Rebuilding usage without Langfuse.* Each assistant line of a transcript
  carries `message.model` and `message.usage` (input, output, cache read and
  cache creation tokens); summed per model and day they matched Langfuse's
  own totals when checked for one day in November 2026 (exactly for one
  model, within a few percent for the other, cause not known). Cost is those
  tokens times a price table; no dollar figure is stored in a transcript.
  The script and units are first-boot files: on a running box install them by
  hand, add `GO_JUPYTER_TRACE_ARCHIVE_BUCKET` and
  `GO_JUPYTER_TRACE_ARCHIVE_REGION` to `/etc/default/go-jupyter`, and
  `systemctl enable --now go-jupyter-trace-offsite.timer`.
- **Session summaries (#29, October 2026).** `go-jupyter-session-summary`
  (in `/usr/local/bin`, runs as the curator) turns a session's transcript
  into a Markdown record of what was done: model writes with id, operation
  and server, GitHub writes, commits and pushes, files written, `/report`
  records, then the lookups, each with its time and whether it failed, and
  the transcript's sha256 so an operator can match it against the archive.
  It reads tool calls and results, not the agent's narration. The managed
  settings run it at session end (`~/.go-jupyter/summaries/<session>.md`),
  and the `/summary` skill in go-skills runs it on demand. Adding the hook
  to a running box is a by-hand edit of `/etc/claude-code/managed-settings.json`
  (`scripts/README.md`).
- **Replacing the box (blue/green).** Bring up a second stack from a separate
  Terraform state with the same `fronting` and hostname, verify it, then on the
  new box run `go-jupyter-migrate <old-host>` (see the script header for the
  agent-forwarding form that never copies a key). The sequence that worked for
  the 2026-09-22 cutover, in order:
  1. Full `go-jupyter-migrate` while the old hub is still up. Re-running it
     later is safe: it skips accounts that already exist and adds any created
     on the old box since.
  2. In a quiet window, on the old box, `systemctl stop jupyterhub` and then
     `systemctl stop 'jupyter-*-singleuser.service'`. Since
     `cleanup_servers = False` (October 2026) the hub no longer stops the
     user units when it shuts down, so the second command is what ends every
     `claude` process (each runs inside its unit) and makes sure nothing can
     change there afterwards; `systemctl list-units --no-legend 'jupyter-*'`
     must print nothing before the next step.
  3. `go-jupyter-migrate <old-host>` again for the final delta, then
     `go-jupyter-refresh-user --all` on the new box: the rsync brings the old
     box's copies of the template-owned files (skills, `CLAUDE.md`, `.bashrc`)
     over what first-login seeding put there, and the skills-sync timer will
     not correct that because it only acts when `main` moves.
  4. Restart the new hub. Repoint the hostname at the new EIP: the Route53
     record via Terraform for `fronting = "direct"`, the CDN-side origin record
     by hand for `fronting = "cloudflare"`. Verify with a tagged request through
     the edge (`/hub/login?probe=…`) and grep the new hub's journal for it.
  5. Destroy the old stack from a saved plan (`terraform plan -destroy -out=…`,
     then `terraform apply <file>`) so the destroy count is visible before
     anything changes.
  Do not run a blanket rsync from the old box after the repoint: `rsync -a`
  copies whatever differs, so old copies would overwrite files written on the
  new box since. Copy per user, on request, if someone kept working on the old
  box through a still-open WebSocket.
- **Where skills come from, and how changes reach curators (since 2026-10-14,
  #87; per-home clones from 2026-09-28 to then).** Skills live in their own
  repositories, listed one per line in `skill-sources.txt`
  (geneontology/go-skills first, geneontology/go-ontology second). Each source
  is checked out once on the box, root-owned, under
  `/var/lib/go-jupyter/skill-sources/<repo>` (the store), and every seeded
  account's `~/.claude/skills/<skill>` is a symlink into it. Nobody edits the
  store: a skill changes by a pull request to its repository, and the merge is
  in every home within minutes. A source can be checked out blobless and
  sparse (`sparse=`: go-ontology comes as its skills plus `src/ontology`,
  about 210 MB instead of gigabytes), can leave skills out (`exclude=`: the
  two that need the ODK Docker image), and can be a `workspace` (go-ontology):
  each home then also keeps a per-user clone for editing the repository
  itself, with its skills still linked to the store. Two sources offering the
  same skill name: the first listed wins, the other is logged. Everything for
  everyone: no per-template list. The timer (`go-jupyter-sync-skills`) checks
  each source's ref with one `ls-remote` per tick; when it moved (or this
  repo's templates or sources file changed, or the store is incomplete, or
  `--force`) it fetches the store (`go-jupyter-link-skills --update-store`)
  and fast-forwards clean workspace clones. The per-home link pass
  (`go-jupyter-link-skills <user>`) runs on every tick and never fetches:
  links are made, retargeted and, for skills gone upstream, removed; a real
  directory, file or foreign link under a canonical name is moved to
  `~/.go-jupyter/skill-overrides/<timestamp>/` with a README and a one-time
  notice at the next login; a real directory under any other name is the
  curator's own skill and is never touched (experimentation is wanted; the
  pull request to go-skills is the way to share it). `exclude=` withholds the
  personal link only; inside a workspace clone the skill is still a project
  skill. Claude Code follows the links and watches the targets, so a running
  session picks up new upstream text on its next invoke of the skill. News
  still mirrors from the template (`news/`) and shows at the next session
  start. The template `CLAUDE.md`, `README.md`, `.bashrc` and `.mcp.json`
  still reach existing homes only via `sudo go-jupyter-refresh-user --all`
  (dry-run first). Verify by looking at the homes: `ls -l /home/*/.claude/skills`
  shows links into `/var/lib/go-jupyter/skill-sources/`, and
  `journalctl -t go-jupyter-link-skills` shows what was set aside or left in
  place. When a change touches both `go-jupyter-link-skills` and
  `skill-sources.txt`, install the helper on the box before merging: the timer
  runs the installed helper against the merged file within minutes.
  Skills that a template still carries as real directories (only the tutorial's
  workshop-specific `exercise` and `recap`, kept out of go-skills by decision)
  are mirrored per skill directory, never with a whole-directory delete. When
  go-skills starts serving a skill a template also carries, the next link pass
  sets each home's copy aside and links the canonical one; delete the template
  copy from the repo afterwards. The seven GO-CAM skills left the templates
  this way on 2026-09-28, under the earlier byte-identical rule.
- **The drop-box save is a two-file export from noctua-dev (since 2026-09-24).**
  The contract itself lives in
  [`geneontology/go-cam-drop-box`](https://github.com/geneontology/go-cam-drop-box)
  (README, `CLAUDE.md`, `PROMOTIONS.md`); the `save-to-drop-box` skill here must
  match it. What an operator of this box needs to know: curators build models on
  noctua-dev through barista; the gocam-py YAML is derived on the box from the
  minerva JSON returned by the m3 `get` operation, and the Turtle that actually
  enters production comes from the m3 `export` operation, both taken from the
  same **stored** state of the dev model under its dev-minted id. Storing is not
  automatic: of the first 22 submissions, 9 had never been stored and were gone
  from noctua-dev after its next restart, so no Turtle existed for them. Merged
  pairs are copied into `noctua-models` at a Noctua maintenance outage with the
  id unchanged (first batch: 12 models, 2026-09-24).
- **Signing in with GitHub also signs in `gh` (since 2026-09-29).** The hub
  requests `repo`, `read:org` and `user:email`, stores the token as encrypted
  auth state, and at every spawn runs `gh auth login --with-token` as the user
  when gh is not already logged in (and `~/.go-jupyter/no-gh-token` is absent).
  `/etc/gitconfig` makes gh git's credential helper, and the first-login seed
  sets the commit identity from the GitHub profile, so `git push` and `gh pr
  create` work with no further steps. Manual `gh auth login` remains the
  fallback (PAM accounts, revoked tokens). Rolling the scopes forward makes
  GitHub re-ask every user for consent at their next sign-in; announce it in
  `news/`.
- **Adding or removing a curator (since 2026-10-12).** One edit in go-site
  `metadata/users.yaml`: a `go-ai-hub` block under the person's
  `authorizations` (`allow-login: true`; `allow-admin: true` for drop-box
  maintainers). The hub follows within about 35 minutes (`sudo
  go-jupyter-refresh-allowlist` to apply at once) and the drop box's CI check
  reads the file live. Two things do not follow by themselves: the drop-box
  team that gives write access (`gh api -X PUT
  orgs/geneontology/teams/go-ai-hub/memberships/<login> -f role=member`, and
  `-X DELETE` to remove; the operator reconciles it by hand on each
  `users.yaml` change, by decision of 2026-10-13, because an automated sync
  would need an org-admin credential stored somewhere), and a removed
  person's existing hub session, which
  lasts until their cookie expires (14 days from sign-in) or they log out;
  rotating `/opt/go-jupyter/jupyterhub_cookie_secret` and restarting ends
  every session at once. Removal keeps the home.
- **Claude Code's version is not pinned.** Cloud-init installs the current npm
  release at first boot; after that `go-jupyter-update-claude.timer` moves it
  (hourly check, newest release at least two days old, only while no session is
  mid-turn; `touch /etc/go-jupyter/hold-claude` freezes it, see `scripts/`).
  Because sessions run on the `opus` and `sonnet` model aliases, this is also how
  curators reach newer models.
- **After a jupyterlab or jupyter-server upgrade, restart the running
  servers.** `go-jupyter-update` restarts the hub only; a single-user server
  started before the upgrade keeps the old code in memory and serves the new
  assets from disk, which JupyterLab reports as a "Build Recommended" dialog
  (every core package "changed from" the new version "to" the old). The
  dialog is turned off by `etc/jupyter/labconfig/page_config.json`
  (`buildCheck` and `buildAvailable` false; installed to
  `/etc/jupyter/labconfig/` at first boot, by hand on an older box), because
  no curator can build (the Lab directory is root-owned) and the installed
  wheel is complete. The mismatch itself is resolved by restarting the
  servers in a quiet window: check who is active, `systemctl stop
  'jupyter-*-singleuser.service'`, and the next visit starts each server on
  the new code. A curator can do their own from the Hub Control Panel (Stop
  My Server, Start My Server).
- **Keeping the box patched: unattended-upgrades covers Ubuntu's own
  archives only.** Its `Allowed-Origins` (`/etc/apt/apt.conf.d/50unattended-upgrades`)
  name the Ubuntu and ESM origins; Caddy (`dl.cloudsmith.io`), Node
  (`deb.nodesource.com`) and `gh` (`cli.github.com`) come from third-party
  repositories that are never auto-applied, so their security releases wait
  for an operator: `apt list --upgradable`, then `apt-get upgrade` in a quiet
  window (on 2026-11-06 39 upgrades had accumulated, Caddy 2.11.4→2.11.9 and
  Node 22.23.2→22.23.4 among them). needrestart runs afterwards and restarts
  daemons such as Caddy and the hub, which running servers survive; the
  server units it lists as deferred (previous bullets). The upgrades run
  between 06:00 and 07:00 UTC (`apt-daily-upgrade`), so that is when the hub
  restarts on a night that touched a library it maps (three times in the two
  weeks to 2026-12-09). Nothing reboots the box:
  `Unattended-Upgrade::Automatic-Reboot` is unset, so a kernel or `libc6`
  update waits, listed in `/var/run/reboot-required.pkgs`, until an operator
  reboots in a quiet window (on 2026-12-09: 33 days up, kernel 7.0.0-1014
  running with 7.0.0-1018 installed). The Python stack is
  pinned by `uv.lock` and never moves on its own. To check it, ask GitHub's
  advisory database per package and installed version, `gh api
  '/advisories?ecosystem=pip&affects=jupyterhub@5.3.0'` (an empty `[]` means
  nothing open; the hub, jupyterlab, jupyter-server and tornado are the ones
  that have carried advisories); to move it, raise the floors in
  `pyproject.toml`, run `uv lock`, read the lock diff, merge, `sudo
  go-jupyter-update`, then restart the servers (previous bullet). Keep
  `jupyterhub` below the next major (`<6` since 2026-11-06): a major bump is
  a config review, not a patch.
- **Port 8000 is not loopback-only.** `jupyterhub_config.py` sets no
  `bind_url`, so the proxy listens on all interfaces; only the security group
  (80/443/22) keeps it off the internet. Caddy reaches it at `127.0.0.1:8000`,
  so binding it to loopback is a safe hardening if you tighten further.
- **The origin certificate is a copy, refreshed daily.** Caddy serves
  `/etc/go-wildcard/{fullchain,privkey}.pem`, copied from the bundle at
  `wildcard_cert_s3_uri`. Nothing on the box renews that certificate; whoever
  renews it publishes a new bundle, and `go-jupyter-refresh-cert` (daily
  timer) fetches it, checks it (in date, covers the hostname, key matches,
  runs later than the installed one), puts it in place, keeps the pair it
  replaced as `*.previous`, and reloads Caddy. Every run also asks Caddy on
  `127.0.0.1:443` which certificate it serves and reloads it, then restarts
  it, if that is not the installed one. Why a timer: behind a CDN the origin
  certificate is invisible from outside (visitors get the CDN's own), so an
  expired one causes no error until the CDN starts checking it; GO's box
  served an expired certificate from 2026-11-19 to 2026-12-09 without a
  symptom. The only signal is the unit: it ends failed when the fetch or a
  check fails, or when the installed certificate is within 14 days of expiry
  and the bundle has nothing newer (`systemctl --failed`, `journalctl -u
  go-jupyter-refresh-cert`); nothing sends mail. By hand:
  `sudo go-jupyter-refresh-cert --dry-run` says what a run would do, and
  `echo | openssl s_client -connect 127.0.0.1:443 -servername <hostname>
  2>/dev/null | openssl x509 -noout -enddate` on the box reads what Caddy
  serves (a request without `-servername` gets no certificate). A box built
  before this helper needs it placed by hand: the script in
  `/usr/local/sbin`, the two units in `/etc/systemd/system`, and the
  `GO_JUPYTER_WILDCARD_CERT_S3_URI` and `GO_JUPYTER_CERT_DOMAIN` lines in
  `/etc/default/go-jupyter`.
- **The origin answers only Cloudflare (since 2026-11-06, `web_ingress =
  "cloudflare"`).** With `fronting = "cloudflare"` the hostname resolves to
  the edge, but until November 2026 the security group also let anyone who
  knew the Elastic IP and sent the hostname as SNI reach Caddy directly,
  around every edge rule (`curl --resolve jupyter.geneontology.io:443:<EIP>`
  answered 200). `web_ingress = "cloudflare"` makes 443 admit only
  Cloudflare's published IPv4 ranges, read from
  `https://www.cloudflare.com/ips-v4` at plan time (a changed list is a diff
  in the plan; a non-200 answer, a line that is not an IPv4 prefix, or fewer
  than 10 prefixes fails the plan), and removes port 80: the edge answers
  http itself and talks to the origin on 443, and nothing on the box does
  ACME HTTP-01. The box has no IPv6 address and the proxied record is an A
  record, so the IPv6 list is not needed; add it if either changes.
  `allowed_web_cidrs` has no effect while this is on, but it is what a
  rollback restores. Verify after an apply, from outside AWS: `curl -sk
  --connect-timeout 5 --resolve jupyter.geneontology.io:443:<EIP>
  https://jupyter.geneontology.io/hub/login` and `curl -s --connect-timeout 5
  http://<EIP>/` both time out (exit 28); `curl -sI
  http://jupyter.geneontology.io/` answers a 301 to https from the edge;
  `https://jupyter.geneontology.io/hub/login` is 200; ssh still works (its
  rule is separate); `aws ec2 describe-security-groups --group-ids <sg>
  --query 'SecurityGroups[0].IpPermissions'` shows 22 and 443 only; and an
  operator opens their own JupyterLab and runs a cell or a terminal command,
  which is the only check that exercises an authenticated WebSocket through
  the edge. A probe on the box against `127.0.0.1:443` tells you Caddy and
  the hub are up; it says nothing about the security group, which loopback
  never crosses. Rollback: `web_ingress = "cidrs"` in `terraform.tfvars`,
  `terraform plan -out=<file>`, `terraform apply <file>`; that restores 80
  and 443 from `allowed_web_cidrs` and needs nothing from Cloudflare. A new
  Cloudflare prefix would be dropped by the origin until someone re-plans;
  the list has been 15 prefixes for years, and no watch on it is wired.
- **The hub log does not say who.** Every request is logged as coming from
  `127.0.0.1` (Caddy proxies, and the hub has no `trusted_downstream_ips`),
  and Caddy keeps no access log, so the box cannot say where a request came
  from. The edge can: Cloudflare's analytics (the GraphQL
  `httpRequestsAdaptiveGroups` dataset, filtered on host and path; the GO
  operations repo's `docs/cloudflare-waf.md` has the account and token
  arrangement) give IP, ASN, country, user agent and bot score per request,
  sampled, about 30 days back. What that answered on 2026-11-06: the failed
  `/hub/login` POSTs the hub logs most days since 2026-10-14 as `admin`,
  `jovyan` and `jupyterhub` are one automated scanner, hosted in AWS, that
  walks every geneontology.io host with stack-aware probes. They cannot
  succeed here: the PAM side door is the only password path, and every Unix
  account on the box is locked (`passwd -S` shows `L` for all 39; sshd has
  `PasswordAuthentication no`). As of 2026-11-08 no Cloudflare rule
  challenges or rate-limits `jupyter.geneontology.io` (the account-level
  rulesets are scoped to the `.org` hosts), so the only thing between the
  internet and the hub's login form is the form itself; the origin closure
  above means any rule added at the edge now applies to every request.

## How a skill change flows

The box owns no skill text. It owns the arrows that move skills between the
source repositories and each curator's home; everything inside the go-skills
box below (writing, proposing, reviewing, merging) is go-skills' own, and the
same applies to go-ontology for its skills.

```mermaid
flowchart LR
  subgraph GS[go-skills: the content]
    U[main]
    P[pull request]
    R[CI + CODEOWNERS review]
  end
  subgraph B[the box]
    S[store: one root-owned checkout per source]
  end
  subgraph H[a curator's home on the hub]
    L[~/.claude/skills: links into the store]
    N[personal: plain directory, the curator's own]
    O[set aside: ~/.go-jupyter/skill-overrides]
  end
  U -- "timer, minutes after a merge" --> S
  S -- "link pass, every tick" --> L
  N -- "upstream adopts the name" --> O
  N -- "fork, edit, gh pr create" --> P
  L -- "issue or PR against go-skills" --> P
  P --> R
  R -- "merged" --> U
  R -- "changes requested" --> P
```

Facts the picture leaves out:

- The store is `/var/lib/go-jupyter/skill-sources/<repo>`. It is fetched when a
  source's ref moves (one `ls-remote` per source per tick) or on
  `go-jupyter-sync-skills --force`. The per-home link pass runs on every tick
  and never fetches the store (workspace clones are fetched only on a tick
  where their ref moved), so a link that was removed or replaced is back
  within about five minutes. A quiet tick logs nothing; the steady-state lines
  (personal skills, clones left in place, holds) appear only on full runs.
- Nobody can edit the store. A copy in `~/.claude/skills` under a canonical
  name, whatever it is, is moved to `~/.go-jupyter/skill-overrides/<timestamp>/`
  with a README and announced at the next login. Nothing is deleted.
- A plain directory under a name no source provides is the curator's own skill.
  The helpers never touch it; the login banner names it and points at the
  pull-request path. Experimentation is wanted; the canonical set is go-skills
  (kltm, 2026-10-14, #87).
- go-ontology is a `workspace` source: each home keeps a clone of it for editing
  the ontology (branches, pull requests to go-ontology). Its skills still link
  to the store. The clone fast-forwards on a tick where its ref moved, when it
  is on `master` with no modified tracked files; untracked files do not block.
- The per-home `~/go-skills` clones of the previous model were retired on
  2026-10-14: an untouched clone moved to `~/.go-jupyter/retired/`, one with
  work on it was left in place and logged for the operator.
- `~/.go-jupyter/hold-skills` in a home makes every run skip that account.
- The timer has only monotonic triggers (`OnBootSec`, `OnUnitActiveSec`).
  After `systemctl disable --now` and `enable --now` it shows no next elapse
  until its service has run once: `systemctl start go-jupyter-sync-skills.service`
  (a quiet run logs nothing), then `systemctl list-timers` shows the next tick
  (seen 2026-10-15).
- A skill deleted or excluded upstream loses its link at the next pass.
- `exclude=` on a source withholds the personal link only; a session started
  inside a workspace clone still sees the skill as a project skill. Likewise any
  repository a curator clones that has `.claude/skills/` provides those skills
  to sessions started inside it, and to that curator only.
- The return half of the loop is the curator's, with the agent's help: an
  issue against go-skills, or a pull request from a fork. Proposals derived
  from traces (#72), the feedback command (#25) and usage observation (#36)
  are open.

## Repo layout

| Path | What |
|---|---|
| `terraform/` | AWS provisioning (instance, EIP, SG, IAM, DNS) |
| `jupyterhub_config.py` | Hub auth, spawner, per-user env and home seeding |
| `user-templates/` | Starter homes (skills, docs, dotfiles) seeded per user |
| `scripts/` | Boot/runtime helpers (skills sync, Claude Code updater, trace sync, user add/refresh/migrate) |
| `systemd/` | Units for the hub, the skills-sync timer, the Claude Code update timer, the trace-sync timer and the nightly off-box copy of the archive |
| `vendor/` | Third-party files installed unmodified: Langfuse's Claude Code hook (`vendor/langfuse/`) |
| `etc/` | Files cloud-init installs verbatim: system `gitconfig`, the needrestart override, JupyterLab's `labconfig/page_config.json`, the ODK tool stubs |
| `justfile` | Common operator commands |

## License

See `LICENSE`.
