#!/bin/bash
set -euxo pipefail

# cloud-init runs as root. All steps below assume that.

REPO_URL="${git_repo_ssh_url}"
REPO_REF="${git_ref}"
REPO_DIR=/opt/go-jupyter

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
    git curl ca-certificates openssh-client \
    python3 python3-venv python3-pip \
    build-essential

# Swap. The box is memory-bound under concurrent workshop load — several users
# each running Claude Code (Node) + JupyterLab can exhaust the 8 GB of RAM, and
# with no swap the kernel livelocks in memory reclaim and the whole instance
# hard-hangs (no clean OOM-kill — just an unresponsive box needing a reboot). An
# 8 GB swapfile turns that
# into survivable pressure: the OOM-killer can act, or the box thrashes-but-lives
# and stays reachable. swappiness=10 keeps swap out of the way during normal use.
# Idempotent: skip if a swapfile is already active.
if ! swapon --show 2>/dev/null | grep -q '/swapfile'; then
    fallocate -l 8G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=8192 status=none
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
fi
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
printf 'vm.swappiness=10\n' > /etc/sysctl.d/99-go-jupyter-swap.conf
sysctl -w vm.swappiness=10

# Stock Ubuntu 24.04's /etc/pam.d/login references pam_lastlog.so, but
# that module was removed from libpam-modules and no replacement package
# is in the archive. The `optional` keyword means PAM continues without
# it, but on every PAM auth call (e.g. via PAMAuthenticator) the journal
# logs:
#   PAM unable to dlopen(pam_lastlog.so): ... cannot open shared object file
#   PAM adding faulty module: pam_lastlog.so
# Comment out that line so the warning goes away. /etc/pam.d/login is a
# dpkg conffile; the system's --force-confold policy preserves this edit
# across `apt upgrade`. The sed is idempotent (matches an uncommented line
# only), so re-running cloud-init or the same step on any deployment is safe.
if grep -q '^session.*pam_lastlog.so' /etc/pam.d/login; then
    sed -i 's|^session\(.*\)pam_lastlog.so|# &  # disabled by go-jupyter cloud-init: pam_lastlog.so removed from libpam-modules in Ubuntu 24.04|' /etc/pam.d/login
fi

# Node.js 22.x for Claude Code + configurable-http-proxy.
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs
npm install -g @anthropic-ai/claude-code configurable-http-proxy

# Claude Code managed settings (fleet-wide, not overridable by users):
#   * disable auto-updates (users can't write to /usr/lib/node_modules, and
#     mid-workshop updates are undesirable);
#   * fallbackModel: when the primary model (ANTHROPIC_MODEL, set in
#     jupyterhub_config.py; the 'opus' alias since 2026-09-29, #24) is
#     overloaded or unavailable, retry the turn on the current Sonnet release
#     (the 'sonnet' alias tracks it). Claude Code shows a notice when it does.
#   * cleanupPeriodDays: Claude Code deletes transcripts under ~/.claude/projects
#     after 30 days by default; ten years keeps them for the archive that
#     go-jupyter-trace-sync takes (#28).
#   * hooks.SessionEnd: go-jupyter-session-summary writes the session's
#     summary (what was changed, what was looked up) under
#     ~/.go-jupyter/summaries/ when a session ends (#29); the default
#     SessionEnd budget is 1.5 s, hence the explicit timeout (seconds).
# NOTE: this file is only written at first boot. To change it on a running
# box, edit /etc/claude-code/managed-settings.json in place as well; editing
# only this template changes user_data, which Terraform treats as an instance
# replacement (blocked by prevent_destroy).
mkdir -p /etc/claude-code
cat > /etc/claude-code/managed-settings.json <<'MANAGED_SETTINGS_EOF'
{"autoUpdatesDisabled": true, "fallbackModel": ["sonnet"], "cleanupPeriodDays": 3650,
 "hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": "go-jupyter-session-summary --write --quiet --from-hook", "timeout": 30}]}]}}
MANAGED_SETTINGS_EOF

# uv, system-wide.
curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# GitHub CLI (gh), from the official apt repo. Used by the researcher template's
# save-to-drop-box skill: users authenticate with `gh auth login` (device flow)
# and the agent opens a PR to geneontology/go-cam-drop-box on their behalf.
mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null
chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
apt-get update
apt-get install -y gh

# GitHub deploy key (read-only) — only when the source repo is private and a key
# was supplied. A public repo cloned over HTTPS needs none of this.
%{ if deploy_key_private != "" ~}
mkdir -p /root/.ssh
chmod 700 /root/.ssh
cat > /root/.ssh/id_ed25519_go_jupyter <<'DEPLOY_KEY_EOF'
${deploy_key_private}
DEPLOY_KEY_EOF
chmod 600 /root/.ssh/id_ed25519_go_jupyter
ssh-keyscan -t ed25519,rsa github.com >> /root/.ssh/known_hosts 2>/dev/null
chmod 644 /root/.ssh/known_hosts
cat > /root/.ssh/config <<'SSH_CONFIG_EOF'
Host github.com
    HostName github.com
    User git
    IdentityFile /root/.ssh/id_ed25519_go_jupyter
    IdentitiesOnly yes
SSH_CONFIG_EOF
chmod 600 /root/.ssh/config
%{ endif ~}

# Clone the repo.
if [ ! -d "$REPO_DIR" ]; then
    git clone "$REPO_URL" "$REPO_DIR"
fi
cd "$REPO_DIR"
git fetch --all --tags
git checkout "$REPO_REF"
git pull --ff-only || true

# Install Python deps into the project venv (jupyterhub_config.py expects .venv/).
uv sync

# GCP service account JSON for Vertex AI. Mode 0644 because the spawned
# single-user processes (running as the workshop user, not root) need to
# read it via GOOGLE_APPLICATION_CREDENTIALS. This is a slight relaxation
# vs the previous CBORG token posture (which lived only in /proc/<pid>/environ
# behind process-isolation); a per-user-copy hardening option is possible later.
%{ if gcp_credentials_json != "" ~}
install -m 0644 /dev/null /etc/gcp-credentials.json
cat > /etc/gcp-credentials.json <<'GCP_CREDS_EOF'
${gcp_credentials_json}
GCP_CREDS_EOF
%{ endif ~}

# Barista token: deliberately NOT written. Barista tokens are personal (ORCID
# login, per-person attribution) and expire, so a shared one baked in at deploy
# both mis-attributes work and is guaranteed to go stale. Each curator supplies
# their own via the noctua skill, stored in their ~/.env.

# Model/provider backend selection, read by jupyterhub_config.py through the
# systemd EnvironmentFile. Written from the Terraform `backend` var, but also
# editable in place for testing (edit + `systemctl restart jupyterhub`) so a
# backend flip doesn't require an instance replacement.
install -m 0644 /dev/null /etc/default/go-jupyter
cat > /etc/default/go-jupyter <<'BACKEND_ENV_EOF'
GO_JUPYTER_BACKEND=${backend}
# Which `authorizations.<key>.allow-login` in go-site users.yaml admits a
# person (empty: every entry with a GitHub handle). Read by
# go-jupyter-refresh-allowlist; change + run it to apply.
GO_JUPYTER_ALLOWLIST_AUTHORIZATION="${allowlist_authorization}"
# The reset rule: a user server, a notebook kernel or a Claude Code session
# nobody has touched for this many days is reset. Read by jupyterhub_config.py
# (servers, kernels; hub restart to apply) and go-jupyter-reset-sessions
# (sessions; hourly). 0 turns it off.
GO_JUPYTER_RESET_DAYS=${reset_days}
# The off-box copy of the transcript archive (#124): the S3 bucket
# go-jupyter-trace-offsite uploads to every night, and its region. Empty
# bucket: the nightly copy does nothing.
GO_JUPYTER_TRACE_ARCHIVE_BUCKET="${trace_archive_bucket}"
GO_JUPYTER_TRACE_ARCHIVE_REGION="${trace_archive_region}"
# The origin certificate: the S3 bundle Caddy's certificate is copied from and
# the certbot name inside it. Read by go-jupyter-refresh-cert (daily).
GO_JUPYTER_WILDCARD_CERT_S3_URI="${wildcard_cert_s3_uri}"
GO_JUPYTER_CERT_DOMAIN="${cert_domain}"
BACKEND_ENV_EOF

# First-party Claude API key for the 'anthropic' backend (only written when
# the terraform var is non-empty). Mode 0600: the hub reads it as root at
# startup and injects ANTHROPIC_API_KEY into each spawned user's env, so —
# unlike the Vertex creds file — it never needs to be world-readable.
%{ if anthropic_api_key != "" ~}
install -m 0600 /dev/null /etc/anthropic-api-key
cat > /etc/anthropic-api-key <<'ANTHROPIC_KEY_EOF'
${anthropic_api_key}
ANTHROPIC_KEY_EOF
%{ endif ~}

# JupyterHub working dir for sqlite/db files.
mkdir -p /srv/jupyterhub

# JupyterHub config dir for runtime config files (allowlist, env file).
mkdir -p /etc/jupyterhub

# Per-deployment env file consumed by the systemd unit's
# EnvironmentFile= directive. Holds the public hostname and (optionally)
# the GitHub OAuth client id/secret. Mode 0600 because the secret half
# is sensitive; the systemd EnvironmentFile read happens before the unit
# drops privileges (it doesn't, in our case — root throughout — but the
# file mode reflects intent).
install -m 0600 /dev/null /etc/jupyterhub/jupyterhub.env
cat > /etc/jupyterhub/jupyterhub.env <<'JHUB_ENV_EOF'
GO_JUPYTER_HOSTNAME=${hostname}
GITHUB_OAUTH_CLIENT_ID=${github_oauth_client_id}
GITHUB_OAUTH_CLIENT_SECRET=${github_oauth_client_secret}
JHUB_ENV_EOF
# Key for JupyterHub's encrypted auth_state: the GitHub OAuth token kept between
# sign-in and spawn so `gh` can be logged in with it (jupyterhub_config.py, #31).
# Generated here and never leaves the box; a rebuilt box gets a new one and
# users simply sign in again.
echo "JUPYTERHUB_CRYPT_KEY=$(openssl rand -hex 32)" >> /etc/jupyterhub/jupyterhub.env

# GitHub OAuth allowlist: who may sign in, from geneontology/go-site
# metadata/users.yaml, filtered on GO_JUPYTER_ALLOWLIST_AUTHORIZATION (above).
# go-jupyter-refresh-allowlist fetches, extracts, and replaces
# /etc/jupyterhub/github_allowed_users.txt atomically (refusing an empty or
# sharply shrunken list); the hub reads that file at every login, so the
# half-hourly timer below keeps access in step with users.yaml with no restart.
# First run here, before the hub starts; a failure leaves the list empty and
# OAuth rejects everyone until the timer succeeds.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-refresh-allowlist" /usr/local/sbin/go-jupyter-refresh-allowlist
install -m 0644 /dev/null /etc/jupyterhub/github_allowed_users.txt
set -a; . /etc/default/go-jupyter; set +a
/usr/local/sbin/go-jupyter-refresh-allowlist --force || echo "allowlist refresh failed at first boot; OAuth rejects all until the timer succeeds" >&2

install -m 0644 /dev/null /etc/jupyterhub/local_users.txt
cat > /etc/jupyterhub/local_users.txt <<'LOCAL_USERS_HEADER_EOF'
# OOB local users authorized to log in via the username/password chooser
# on the JupyterHub login page (PAMAuthenticator). One username per line.
# Lines starting with # are ignored. Edit via the helpers below — manual
# edits drift the box from Terraform's view, which is OK for the runtime
# add-user case but should be re-synced via `terraform apply` soon after.
LOCAL_USERS_HEADER_EOF

# Pre-create OOB local users from var.local_users at boot, if any.
%{ for u in local_users ~}
useradd --badname -m -s /bin/bash '${u.username}' || true
echo '${u.username}:${u.password}' | chpasswd
echo '${u.username}' >> /etc/jupyterhub/local_users.txt
%{ endfor ~}

# Runtime helper for adding an OOB local user without a Terraform apply.
# Drifts the box from Terraform's view (the new user is in /etc/passwd
# and /etc/jupyterhub/local_users.txt but NOT in var.local_users), which
# is a deliberate carve-out for the workshop / debugging case. Re-sync by
# adding the user to
# terraform.tfvars and re-applying when convenient.
install -m 0755 /dev/null /usr/local/sbin/go-jupyter-add-user
cat > /usr/local/sbin/go-jupyter-add-user <<'ADD_USER_EOF'
#!/usr/bin/env bash
# Usage: sudo go-jupyter-add-user <username>
# Creates a unix user, prompts for a password, adds the name to
# /etc/jupyterhub/local_users.txt, restarts JupyterHub. The home directory is
# seeded on first login by the spawner from the chosen starter template.
set -euo pipefail
if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (try: sudo $0 $*)" >&2
    exit 1
fi
if [ $# -ne 1 ]; then
    echo "usage: $0 <username>" >&2
    exit 1
fi
user="$1"
if ! [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,31}$ ]]; then
    echo "invalid username (must be 1-32 chars, [a-zA-Z_][a-zA-Z0-9_-]*)" >&2
    exit 2
fi
if id "$user" >/dev/null 2>&1; then
    echo "user $user already exists; refusing to overwrite" >&2
    exit 3
fi
useradd --badname -m -s /bin/bash "$user"
passwd "$user"   # interactive
# Home is seeded on first login by the spawner's pre_spawn_hook, from the
# starter template the user picks on the spawn page (default: researcher).
echo "$user" >> /etc/jupyterhub/local_users.txt
logger -t go-jupyter-add-user "operator=$${SUDO_USER:-root} action=create user=$user"
systemctl restart jupyterhub
echo "added local user $user; jupyterhub restarted"
ADD_USER_EOF

# Companion remove helper.
install -m 0755 /dev/null /usr/local/sbin/go-jupyter-remove-user
cat > /usr/local/sbin/go-jupyter-remove-user <<'REMOVE_USER_EOF'
#!/usr/bin/env bash
# Usage: sudo go-jupyter-remove-user <username>
# Removes a unix user (with home), drops them from local_users.txt,
# restarts JupyterHub. Refuses to touch users tagged via Terraform —
# those should be removed by editing terraform.tfvars and re-applying.
set -euo pipefail
if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (try: sudo $0 $*)" >&2
    exit 1
fi
if [ $# -ne 1 ]; then
    echo "usage: $0 <username>" >&2
    exit 1
fi
user="$1"
if ! id "$user" >/dev/null 2>&1; then
    echo "user $user does not exist" >&2
    exit 3
fi
# Kill any of the user's processes first — userdel refuses to remove a
# user with active processes (notably, a JupyterHub-spawned single-user
# server). pkill returns 1 if no processes matched, which is fine.
pkill -KILL -u "$user" || true
sleep 1
# userdel -r removes the home dir; -f forces removal even if mail spool
# or login session lingers. We DO want loud failures here, so the
# default `set -e` propagates the exit code rather than silencing it.
userdel -rf "$user"
sed -i "/^$user\$/d" /etc/jupyterhub/local_users.txt
logger -t go-jupyter-remove-user "operator=$${SUDO_USER:-root} action=remove user=$user"
systemctl restart jupyterhub
echo "removed local user $user; jupyterhub restarted"
REMOVE_USER_EOF

# Runtime helper: pull the latest repo state and restart the hub WITHOUT
# replacing the instance, so user home directories persist across config /
# template / backend-code iteration. Drifts the box from Terraform's view in
# the same bounded way as the add/remove-user helpers; re-sync on the next
# `terraform apply`.
install -m 0755 /dev/null /usr/local/sbin/go-jupyter-update
cat > /usr/local/sbin/go-jupyter-update <<'UPDATE_EOF'
#!/usr/bin/env bash
# Usage: sudo go-jupyter-update [git-ref]
# Fetches and checks out /opt/go-jupyter (default: current branch), re-syncs
# Python deps, and restarts JupyterHub. Home directories are NOT touched, so
# users keep their work. NOTE: the restart briefly drops active sessions
# (~5s) — same caveat as the add/remove-user helpers; avoid mid-workshop.
set -euo pipefail
if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (try: sudo $0 $*)" >&2
    exit 1
fi
cd /opt/go-jupyter
git fetch --all --tags
if [ $# -ge 1 ]; then
    git checkout "$1"
fi
git pull --ff-only || true
/usr/local/bin/uv sync
logger -t go-jupyter-update "operator=$${SUDO_USER:-root} action=update ref=$${1:-<current>}"
systemctl restart jupyterhub
echo "go-jupyter updated and restarted"
UPDATE_EOF

# On-demand user-migration helper (ships in the repo). Installed to PATH so it's
# available as `sudo go-jupyter-migrate <old-host>` after a fresh standup.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-migrate" /usr/local/sbin/go-jupyter-migrate

# On-demand template-refresh helper (ships in the repo). Pushes updated skills/
# config into already-seeded users' homes without destroying their work; any
# changed file's previous version is preserved under a dated backup dir.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-refresh-user" /usr/local/sbin/go-jupyter-refresh-user

# systemd unit.
install -m 0644 "$REPO_DIR/systemd/jupyterhub.service" /etc/systemd/system/jupyterhub.service
systemctl daemon-reload
systemctl enable --now jupyterhub.service

# Skills delivery (#87): the sources in skill-sources.txt are checked out once,
# root-owned, under /var/lib/go-jupyter/skill-sources (the store), and every home's
# ~/.claude/skills/<skill> links into it. The store is created here so the first
# login finds it; the sync timer (installed below, ~5 min) keeps it current.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-link-skills" /usr/local/sbin/go-jupyter-link-skills
/usr/local/sbin/go-jupyter-link-skills --update-store || echo "WARN: skill store clone failed at first boot; the sync timer retries" >&2
# Allowlist refresh timer (half-hourly; the script is installed above, before the hub starts).
install -m 0644 "$REPO_DIR/systemd/go-jupyter-refresh-allowlist.service" /etc/systemd/system/go-jupyter-refresh-allowlist.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-refresh-allowlist.timer" /etc/systemd/system/go-jupyter-refresh-allowlist.timer
systemctl daemon-reload
systemctl enable --now go-jupyter-refresh-allowlist.timer
# `just`, the command runner ai4curation/ai-gene-review drives its steps with
# (gene-review skill; #57). Its bootstrap would otherwise install a private copy
# per user.
apt-get install -y just
# Tools the go-ontology skills (second entry in skill-sources.txt) call by name,
# installed system-wide like any other command on the box (#60 item 6):
#   * runoak (OAK) as a uv tool under /opt/uv-tools, command in /usr/local/bin;
#   * obo-scripts (obo-grep.pl and friends, Perl) from cmungall/obo-scripts.
# The ODK Docker image is deliberately absent; the two skills that need it are
# excluded in skill-sources.txt.
UV_TOOL_DIR=/opt/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin /usr/local/bin/uv tool install --python 3.12 oaklib || echo "WARN: oaklib install failed; go-ontology skills that call runoak will not work"
if [ ! -d /opt/obo-scripts ]; then
    git clone -q --depth 1 https://github.com/cmungall/obo-scripts.git /opt/obo-scripts || echo "WARN: obo-scripts clone failed"
fi
for s in obo-grep.pl obo-checkout.pl obo-checkin.pl; do
    [ -f "/opt/obo-scripts/$s" ] && ln -sfn "/opt/obo-scripts/$s" "/usr/local/bin/$s"
done
# Until the ODK container can run here (#74): stand-ins for `docker` and `robot`
# that explain the situation and fail cleanly, instead of "command not found".
# REMOVE when Docker is installed (they would shadow /usr/bin/docker).
if ! command -v docker >/dev/null 2>&1; then
    install -m 0755 "$REPO_DIR/etc/stubs/docker" /usr/local/bin/docker
fi
install -m 0755 "$REPO_DIR/etc/stubs/robot" /usr/local/bin/robot
# Git on the box: pushes to GitHub authenticate through gh, first pushes set
# their upstream, and each OAuth account's commit identity is seeded from its
# GitHub profile at first login (#48).
install -m 0644 "$REPO_DIR/etc/gitconfig" /etc/gitconfig
# Ubuntu's unattended-upgrades runs needrestart after a library upgrade, and
# needrestart "restarts" every service that maps the old library. The curators'
# servers are transient units, so a restart only stops them, and every Claude
# Code session inside ends (2026-11-06: all 11 servers at once). The only
# housekeeping here is the reset rule; needrestart leaves those units alone.
install -d -m 0755 /etc/needrestart/conf.d
install -m 0644 "$REPO_DIR/etc/needrestart/go-jupyter.conf" /etc/needrestart/conf.d/go-jupyter.conf
# JupyterLab's "Build Recommended" dialog is never useful here: the Lab
# directory is root-owned, so no curator can build, and the installed wheel
# ships a complete bundle. It appears only when a server started before a
# jupyterlab upgrade reads the newer assets, and the answer to that is a
# server restart, not a build. Read by every server at start.
install -d -m 0755 /etc/jupyter/labconfig
install -m 0644 "$REPO_DIR/etc/jupyter/labconfig/page_config.json" /etc/jupyter/labconfig/page_config.json
install -m 0755 "$REPO_DIR/scripts/go-jupyter-git-identity" /usr/local/sbin/go-jupyter-git-identity
install -m 0755 "$REPO_DIR/scripts/go-jupyter-sync-skills" /usr/local/sbin/go-jupyter-sync-skills
install -m 0644 "$REPO_DIR/systemd/go-jupyter-sync-skills.service" /etc/systemd/system/go-jupyter-sync-skills.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-sync-skills.timer" /etc/systemd/system/go-jupyter-sync-skills.timer
systemctl daemon-reload
systemctl enable --now go-jupyter-sync-skills.timer

# Semi-automatic Claude Code updates (go-jupyter#39): an hourly timer installs
# the newest npm release that has been published for >= 2 days, only while no
# curator session is mid-turn. Freeze with `touch /etc/go-jupyter/hold-claude`.
# With the fable/opus model aliases, this is also how curators reach newer models.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-update-claude" /usr/local/sbin/go-jupyter-update-claude
install -m 0644 "$REPO_DIR/systemd/go-jupyter-update-claude.service" /etc/systemd/system/go-jupyter-update-claude.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-update-claude.timer" /etc/systemd/system/go-jupyter-update-claude.timer
mkdir -p /etc/go-jupyter
systemctl daemon-reload
systemctl enable --now go-jupyter-update-claude.timer

# The session half of the reset rule (GO_JUPYTER_RESET_DAYS above): close
# Claude Code sessions nobody has touched for that many days. The server and
# kernel halves are in jupyterhub_config.py. Hourly; `touch
# /etc/go-jupyter/hold-reset` freezes it.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-reset-sessions" /usr/local/sbin/go-jupyter-reset-sessions
install -m 0644 "$REPO_DIR/systemd/go-jupyter-reset-sessions.service" /etc/systemd/system/go-jupyter-reset-sessions.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-reset-sessions.timer" /etc/systemd/system/go-jupyter-reset-sessions.timer
systemctl daemon-reload
systemctl enable --now go-jupyter-reset-sessions.timer

# Session traces (#28): every account's ~/.claude/projects is archived under
# /var/lib/go-jupyter/traces (root-only), and completed turns are forwarded to
# Langfuse through the vendored hook when /etc/go-jupyter/langfuse.env exists.
# The env file is written here from the terraform langfuse_env_path var when
# one was given; on a running box it can be placed by hand (mode 0600) and the
# next tick picks it up. The script sources the keys only around the hook,
# never into a session's or the unit's environment.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-trace-sync" /usr/local/sbin/go-jupyter-trace-sync
install -m 0755 "$REPO_DIR/scripts/go-jupyter-redact-transcript" /usr/local/sbin/go-jupyter-redact-transcript
install -m 0755 "$REPO_DIR/scripts/go-jupyter-report-marks" /usr/local/sbin/go-jupyter-report-marks
# Session summaries (#29): run by curators (/summary) and by the SessionEnd
# hook in the managed settings above; reads the transcript only.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-session-summary" /usr/local/bin/go-jupyter-session-summary
install -m 0644 "$REPO_DIR/systemd/go-jupyter-trace-sync.service" /etc/systemd/system/go-jupyter-trace-sync.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-trace-sync.timer" /etc/systemd/system/go-jupyter-trace-sync.timer
install -d -m 0700 /var/lib/go-jupyter/traces /var/lib/go-jupyter/langfuse-state
mkdir -p /etc/go-jupyter
%{ if langfuse_env != "" ~}
install -m 0600 /dev/null /etc/go-jupyter/langfuse.env
cat > /etc/go-jupyter/langfuse.env <<'LANGFUSE_ENV_EOF'
${langfuse_env}
LANGFUSE_ENV_EOF
%{ endif ~}
# The nightly off-box copy of that archive (#124). Does nothing until
# GO_JUPYTER_TRACE_ARCHIVE_BUCKET in /etc/default/go-jupyter names a bucket.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-trace-offsite" /usr/local/sbin/go-jupyter-trace-offsite
# The same nightly run also keeps Langfuse's per-turn rows (cost included),
# one file per day, when /etc/go-jupyter/langfuse.env exists.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-langfuse-rows" /usr/local/sbin/go-jupyter-langfuse-rows
install -m 0644 "$REPO_DIR/systemd/go-jupyter-trace-offsite.service" /etc/systemd/system/go-jupyter-trace-offsite.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-trace-offsite.timer" /etc/systemd/system/go-jupyter-trace-offsite.timer
systemctl daemon-reload
systemctl enable --now go-jupyter-trace-sync.timer

# Caddy: TLS termination + reverse proxy to JupyterHub on localhost:8000.
# The cloudsmith repo is the official Caddy apt source.
apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    > /etc/apt/sources.list.d/caddy-stable.list
apt-get update
apt-get install -y caddy

# TLS cert: a wildcard cert bundle fetched from S3 via the instance's IAM role
# (NOT per-box Let's Encrypt). This is the GO house pattern and is required
# behind a CDN/WAF, where per-box ACME HTTP-01 challenges get intercepted at the
# edge. The bundle is a certbot tree (tar.gz) whose live/${cert_domain}/ holds
# fullchain.pem + privkey.pem; we resolve those symlinks to flat, caddy-owned
# files so Caddy needs no symlink traversal. Supply it via wildcard_cert_s3_uri.
# AWS CLI v2 (Ubuntu 24.04 has no installable apt 'awscli' package).
apt-get install -y unzip
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o /tmp/awscliv2.zip
unzip -q /tmp/awscliv2.zip -d /tmp
/tmp/aws/install
rm -rf /tmp/awscliv2.zip /tmp/aws
# The nightly off-box copy of the archive needs the CLI installed just above.
systemctl enable --now go-jupyter-trace-offsite.timer
CERT_TMP="$(mktemp -d)"
/usr/local/bin/aws s3 cp ${wildcard_cert_s3_uri} - | tar xz -C "$CERT_TMP"
mkdir -p /etc/go-wildcard
install -m 0644 -o caddy -g caddy "$(readlink -f "$CERT_TMP/live/${cert_domain}/fullchain.pem")" /etc/go-wildcard/fullchain.pem
install -m 0600 -o caddy -g caddy "$(readlink -f "$CERT_TMP/live/${cert_domain}/privkey.pem")" /etc/go-wildcard/privkey.pem
rm -rf "$CERT_TMP"

cat > /etc/caddy/Caddyfile <<'CADDYFILE_EOF'
${hostname} {
    tls /etc/go-wildcard/fullchain.pem /etc/go-wildcard/privkey.pem
    reverse_proxy 127.0.0.1:8000
}
CADDYFILE_EOF

systemctl reload caddy || systemctl restart caddy

# The bundle in S3 is renewed on its own schedule; the copy above happens once.
# This timer repeats it daily and reloads Caddy only when the certificate changed.
install -m 0755 "$REPO_DIR/scripts/go-jupyter-refresh-cert" /usr/local/sbin/go-jupyter-refresh-cert
install -m 0644 "$REPO_DIR/systemd/go-jupyter-refresh-cert.service" /etc/systemd/system/go-jupyter-refresh-cert.service
install -m 0644 "$REPO_DIR/systemd/go-jupyter-refresh-cert.timer" /etc/systemd/system/go-jupyter-refresh-cert.timer
systemctl daemon-reload
systemctl enable --now go-jupyter-refresh-cert.timer
