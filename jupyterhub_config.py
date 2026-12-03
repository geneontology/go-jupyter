import os
import re
import shutil
import subprocess
import sys

config_dir = os.path.dirname(os.path.abspath(__file__))
venv_bin = os.path.join(config_dir, '.venv', 'bin')
env = {'PATH': f'{venv_bin}:/usr/local/bin:{os.environ.get("PATH", "")}'}

# ---------------------------------------------------------------------------
# Model / provider backend abstraction.
#
# Claude Code can reach Anthropic models through several backends. We keep the
# choice behind a single named-profile switch so an operator can move between
# them (or a future one) by flipping GO_JUPYTER_BACKEND, without editing model
# literals scattered through this file. The active backend is delivered by
# cloud-init to /etc/default/go-jupyter (from the Terraform `backend`
# variable) and read into the hub process env via the systemd EnvironmentFile.
# It can also be flipped in place on the box for testing (edit that file and
# `systemctl restart jupyterhub`).
#
# Each profile sets the provider env vars AND the model IDs, because the two
# are coupled: the first-party Anthropic API uses bare model IDs throughout,
# while Vertex uses bare IDs for current-generation (4.6+) models but the
# `@`-versioned form for dated snapshots like Haiku 4.5.
#
# Models (2026-07): the main model is Opus 4.8; users switch to Sonnet 5
# in-session via Claude Code's `/model`. Haiku 4.5 fills the two internal,
# non-user-facing slots (small/fast background calls + subagents) purely for
# cost. Each profile no-ops if its credential file is absent (e.g. local dev),
# leaving Claude Code to fall back to whatever is in the developer's own env.
# ---------------------------------------------------------------------------
GCP_CREDENTIALS_FILE = '/etc/gcp-credentials.json'
ANTHROPIC_API_KEY_FILE = '/etc/anthropic-api-key'


def _anthropic_backend(env):
    """First-party Claude API (api.anthropic.com). The credits-account key is
    delivered by cloud-init to ANTHROPIC_API_KEY_FILE."""
    if not os.path.exists(ANTHROPIC_API_KEY_FILE):
        return
    with open(ANTHROPIC_API_KEY_FILE) as f:
        env['ANTHROPIC_API_KEY'] = f.read().strip()
    # Primary model: the 'opus' alias, which Claude Code resolves to the
    # current Opus release on the Anthropic API (so upgrading Claude Code on
    # the box moves users to newer Opus models without a config change).
    # Decision 2026-09-29 (#24): Opus is the main driver, replacing Fable
    # primary with Opus fallback. The availability fallback ('sonnet' alias)
    # lives in /etc/claude-code/managed-settings.json (terraform/user_data.sh.tpl).
    env['ANTHROPIC_MODEL'] = 'opus'
    env['ANTHROPIC_SMALL_FAST_MODEL'] = 'claude-haiku-4-5'
    env['CLAUDE_CODE_SUBAGENT_MODEL'] = 'claude-haiku-4-5'


def _vertex_backend(env):
    """Anthropic models on Vertex AI in GCP. The consumer service-account JSON
    is delivered by cloud-init to GCP_CREDENTIALS_FILE. Provisioning lives in
    geneontology/budget-enforcer; this repo is the consumer side."""
    if not os.path.exists(GCP_CREDENTIALS_FILE):
        return
    env['CLAUDE_CODE_USE_VERTEX'] = '1'
    env['CLOUD_ML_REGION'] = 'us-east5'
    env['ANTHROPIC_VERTEX_PROJECT_ID'] = 'gene-ontology-465618'
    env['GOOGLE_APPLICATION_CREDENTIALS'] = GCP_CREDENTIALS_FILE
    env['ANTHROPIC_MODEL'] = 'claude-opus-4-8'
    env['ANTHROPIC_SMALL_FAST_MODEL'] = 'claude-haiku-4-5@20251001'
    env['CLAUDE_CODE_SUBAGENT_MODEL'] = 'claude-haiku-4-5@20251001'


BACKENDS = {
    'anthropic': _anthropic_backend,
    'vertex': _vertex_backend,
}
DEFAULT_BACKEND = 'anthropic'

backend_name = (
    os.environ.get('GO_JUPYTER_BACKEND', DEFAULT_BACKEND).strip() or DEFAULT_BACKEND
)
if backend_name not in BACKENDS:
    raise ValueError(
        f"unknown GO_JUPYTER_BACKEND {backend_name!r}; "
        f"expected one of {sorted(BACKENDS)}"
    )
BACKENDS[backend_name](env)

# Common Claude Code env (backend-independent).
env['DISABLE_TELEMETRY'] = '1'
env['DISABLE_AUTOUPDATER'] = '1'

# Output-token cap (optional). Unset by default so Claude Code uses each
# model's own default; the cap also bounds thinking, so a low value degrades
# the agent (#40). To cap it anyway (e.g. for cost), set
# CLAUDE_CODE_MAX_OUTPUT_TOKENS in /etc/default/go-jupyter and restart the hub.
_max_output = os.environ.get('CLAUDE_CODE_MAX_OUTPUT_TOKENS', '').strip()
if _max_output:
    env['CLAUDE_CODE_MAX_OUTPUT_TOKENS'] = _max_output

# Reduce scrollbar reset issues in xterm.js/JupyterLab terminals.
# See: anthropics/claude-code#36128, #34845, #34400
env['CLAUDE_CODE_NO_FLICKER'] = '1'

# NCBI E-utilities API key (optional; raises the rate limit from 3 to 10
# req/sec). Supplied out-of-band, never committed: set NCBI_API_KEY in
# /etc/default/go-jupyter, or place the key in /etc/ncbi-api-key (mode 0600).
# Absent = unauthenticated E-utilities, which still work.
_ncbi_key = os.environ.get('NCBI_API_KEY', '').strip()
if not _ncbi_key and os.path.exists('/etc/ncbi-api-key'):
    with open('/etc/ncbi-api-key') as _n:
        _ncbi_key = _n.read().strip()
if _ncbi_key:
    env['NCBI_API_KEY'] = _ncbi_key

# NOTE: BARISTA_TOKEN is deliberately NOT injected.
#
# A barista token is personal, not a service credential: it comes from a human
# ORCID login, carries that person's identity (models are attributed to it), and
# expires. A single shared token baked in at deploy time is therefore wrong twice
# over — it mis-attributes everyone's work to one ORCID, and it eventually
# expires, at which point every user is left with a dead token and hits "You are
# using a bad token" the first time they try to create a model, after doing the
# work.
#
# Injecting nothing is strictly better than injecting something broken: the
# noctua skill checks for a token up front, walks the curator through the ORCID
# login, and persists it to their own ~/.env. See the noctua skill's "Tokens"
# section.

c.Spawner.environment = env

# ---------------------------------------------------------------------------
# Per-user starter templates.
#
# Each new user picks a starter environment at spawn time (JupyterHub options
# form); the choice seeds their $HOME from user-templates/<name>/ on first
# login. 'researcher' (the open-ended biocuration playground) is the default;
# 'tutorial' is the graded workshop curriculum. The choice is first-login
# only — once a home is seeded (.seeded marker) the form is suppressed and the
# existing environment is reused, so template edits never clobber a returning
# user's work.
# ---------------------------------------------------------------------------
TEMPLATE_ROOT = os.path.join(config_dir, 'user-templates')
TEMPLATES = ('researcher', 'tutorial')
DEFAULT_TEMPLATE = 'researcher'
TEMPLATE_LABELS = {
    'researcher': 'Researcher — open-ended biocuration playground (recommended)',
    'tutorial': 'Tutorial — guided workshop exercises',
}

# Participant-facing usage/monitoring notice, shown on the first-login spawn
# page (the account-creation moment) and echoed in each template's welcome
# banner and README. Wording is deliberately broad — it holds
# whether or not per-user telemetry is enabled.
USAGE_NOTICE_TEXT = (
    "This is a shared, monitored environment. Your activity and usage — "
    "including system and session logs and usage traces — may be reviewed to "
    "analyze and improve the service. Session traces are also stored in an "
    "external analysis service (Langfuse). Please don't store personal secrets here."
)

IS_ROOT = os.getuid() == 0


def _read_username_list(path):
    """Read a one-username-per-line file, ignoring blanks and `#` comments."""
    if not os.path.exists(path):
        return set()
    with open(path) as f:
        return {
            line.strip()
            for line in f
            if line.strip() and not line.startswith('#')
        }


def _home_dir(username):
    """Where a user's home lives — real home under root, a local-users/
    subdir under the local-dev spawner."""
    if IS_ROOT:
        return os.path.expanduser(f'~{username}')
    return os.path.join(config_dir, 'local-users', username)


def _template_dir(name):
    """Resolve a template name to its directory, falling back to the default
    if the name is unknown or its directory is missing — so a bad or stale
    selection can never break a spawn."""
    if name not in TEMPLATES:
        name = DEFAULT_TEMPLATE
    path = os.path.join(TEMPLATE_ROOT, name)
    if not os.path.isdir(path):
        path = os.path.join(TEMPLATE_ROOT, DEFAULT_TEMPLATE)
    return path


def _selected_template(spawner):
    """The validated template the user chose on the spawn form; DEFAULT_TEMPLATE
    when absent (direct/API spawn, or an already-seeded home)."""
    choice = (spawner.user_options or {}).get('template', DEFAULT_TEMPLATE)
    return choice if choice in TEMPLATES else DEFAULT_TEMPLATE


def template_options_form(spawner):
    """Render the starter-template chooser on the spawn page — but only on
    first login. Once the user's home is seeded, return '' so JupyterHub skips
    the form and spawns straight into their existing environment."""
    if os.path.exists(os.path.join(_home_dir(spawner.user.name), '.seeded')):
        return ''
    options = []
    for name in TEMPLATES:
        selected = ' selected' if name == DEFAULT_TEMPLATE else ''
        label = TEMPLATE_LABELS.get(name, name)
        options.append(f'<option value="{name}"{selected}>{label}</option>')
    notice = (
        '<div class="alert alert-warning" role="alert" style="margin-bottom:1em;">'
        f'<strong>Notice.</strong> {USAGE_NOTICE_TEXT}'
        '</div>'
    )
    return (
        notice
        + '<label for="template">Choose your starter environment:</label>'
        '<select class="form-control" name="template" id="template">'
        + ''.join(options)
        + '</select>'
    )


def template_options_from_form(formdata):
    """Parse the chooser selection into spawner.user_options."""
    choice = formdata.get('template', [DEFAULT_TEMPLATE])
    if isinstance(choice, list):
        choice = choice[0] if choice else DEFAULT_TEMPLATE
    return {'template': choice if choice in TEMPLATES else DEFAULT_TEMPLATE}


if IS_ROOT:
    # Production deployment auth/authz model. for
    # the design rationale: one bimodal hub via jupyterhub-multiauthenticator,
    # Tier A (GitHub OAuth) for the 99%, Tier B (PAM side door) for OOB local
    # users.
    #
    # Tier B (PAM): authenticates real unix users on the box against
    # /etc/shadow. OOB local users are created either at boot by cloud-init
    # from var.local_users, or imperatively via the
    # `sudo go-jupyter-add-user <name>` helper installed by user_data. The
    # allowed PAM usernames are read from /etc/jupyterhub/local_users.txt
    # (written by both delivery paths). Tier B is always present.
    #
    # Tier A (GitHub OAuth): added to the multiauthenticator list ONLY when
    # GITHUB_OAUTH_CLIENT_ID and GITHUB_OAUTH_CLIENT_SECRET are present in
    # the hub process's env. cloud-init writes them (and GO_JUPYTER_HOSTNAME)
    # to /etc/jupyterhub/jupyterhub.env, which the systemd unit pulls in via
    # EnvironmentFile=. A deployment without OAuth credentials simply runs
    # with PAM as the only sub-authenticator and the login chooser collapses
    # to a single option.
    from jupyterhub.auth import PAMAuthenticator
    from multiauthenticator.multiauthenticator import MultiAuthenticator

    # Local subclass of multiauthenticator with two upstream-design fixes:
    #
    # 1. **Per-URL-scope chooser button labels.** Multiauthenticator's
    #    `__init__` has an if/elif chain where setting `username_prefix`
    #    (which we MUST set to "" — see below) silently suppresses the
    #    `service_name` config-dict path. The chooser then falls back to
    #    `authenticator.login_service`, which we can't set on a form-based
    #    authenticator like PAM without tripping JupyterHub's
    #    `elif login_service` branch in login.html and creating a render
    #    loop at /hub/local/login. We bypass multiauthenticator's label
    #    resolution entirely and look up labels per URL scope.
    #
    # 2. **Visible spacing between chooser buttons.** The default chooser
    #    stacks `<div class="service-login">` blocks with no margin, so
    #    they collide visually. We add an inline `margin-bottom`.
    #
    # If a third sub-authenticator is added later, add its URL scope to
    # CHOOSER_BUTTON_LABELS below or it will fall back to a generic label.
    class GoJupyterMultiAuthenticator(MultiAuthenticator):
        CHOOSER_BUTTON_LABELS = {
            '/local': 'username and password',
            '/github': 'GitHub',
        }

        def get_custom_html(self, base_url):
            html_parts = []
            for authenticator in self._authenticators:
                scope = getattr(authenticator, 'url_scope', '')
                label = self.CHOOSER_BUTTON_LABELS.get(
                    scope,
                    authenticator.login_service or scope.lstrip('/') or 'login',
                )
                url = authenticator.login_url(base_url)
                html_parts.append(
                    f"""
                    <div class="service-login" style="margin-bottom: 1em;">
                      <a role="button" class='btn btn-jupyter btn-lg' href='{url}{{% if next is defined and next|length %}}?next={{{{next}}}}{{% endif %}}'>
                        Sign in with {label}
                      </a>
                    </div>
                    """
                )
            return "\n".join(html_parts)

    local_users_file = '/etc/jupyterhub/local_users.txt'
    pam_allowed_users = _read_username_list(local_users_file)

    c.JupyterHub.authenticator_class = GoJupyterMultiAuthenticator

    # Disable multiauthenticator's username prefixing entirely. The default
    # behavior is to prepend `${login_service}:` to every username so PAM
    # `kltm` becomes `local:kltm` and GitHub `kltm` becomes `github:kltm`.
    # That breaks the spawner (one unix account per hub user) because
    # `:` is not a valid POSIX username character. Empty prefix means the
    # two populations share a unix-user namespace — which is what we want
    # for people who log in via both paths (same human, same /home).
    # The username collision rule in go-jupyter-add-user (which refuses to
    # create an OOB local user that already exists) handles new conflicts.
    c.MultiAuthenticator.username_prefix = ""

    c.MultiAuthenticator.authenticators = [
        (
            PAMAuthenticator,
            '/local',
            {
                'allowed_users': pam_allowed_users,
                # PAMAuthenticator opens its own PAM session, which on Ubuntu
                # creates the home directory if mkhomedir is enabled. Our
                # cloud-init creates homes explicitly so this is belt-and-braces.
                'open_sessions': True,
            },
        ),
    ]

    github_oauth_client_id = os.environ.get('GITHUB_OAUTH_CLIENT_ID', '').strip()
    github_oauth_client_secret = os.environ.get('GITHUB_OAUTH_CLIENT_SECRET', '').strip()
    public_hostname = os.environ.get('GO_JUPYTER_HOSTNAME', '').strip()
    if github_oauth_client_id and github_oauth_client_secret and public_hostname:
        from oauthenticator.github import GitHubOAuthenticator

        # Lowercase incoming GitHub logins so the spawned unix users are
        # consistent (a handful of go-site users have capitals like
        # 'CY-uniprot' and we want them spawned as 'cy-uniprot'). Subclass
        # rather than fighting traitlets to accept a callable.
        # Who may sign in: the allowlist file, read at EVERY login (not once
        # at startup), so `go-jupyter-refresh-allowlist` (half-hourly timer, from
        # go-site users.yaml, filtered on the authorization named in
        # /etc/default/go-jupyter) takes effect without a hub restart, both
        # ways: a name added appears at its next sign-in, a name removed is
        # refused at its next sign-in (#83). oauthenticator's own
        # `allowed_users` is a set fixed at startup and its
        # `allow_existing_users` is False here, so neither keeps a removed
        # person in. Running servers are not ended by removal; the next hub
        # restart does that.
        GITHUB_ALLOWLIST_FILE = '/etc/jupyterhub/github_allowed_users.txt'

        class LowercasedGitHubOAuthenticator(GitHubOAuthenticator):
            _allowlist_cache = (None, frozenset())  # (mtime, names)

            def normalize_username(self, username):
                return super().normalize_username(username.lower())

            def _file_allowed(self):
                try:
                    mtime = os.stat(GITHUB_ALLOWLIST_FILE).st_mtime
                except OSError:
                    return frozenset()
                cached_mtime, names = type(self)._allowlist_cache
                if cached_mtime != mtime:
                    names = frozenset(
                        n.lower() for n in _read_username_list(GITHUB_ALLOWLIST_FILE)
                    )
                    type(self)._allowlist_cache = (mtime, names)
                    self.log.info("github allowlist reloaded: %d names", len(names))
                return names

            async def check_allowed(self, username, auth_model):
                # Decided by the file alone, whatever else is passed in.
                if username.lower() in self._file_allowed():
                    return True
                self.log.warning(
                    "GitHub user %r is not in %s; sign-in refused",
                    username, GITHUB_ALLOWLIST_FILE,
                )
                return False

        # Boot-time copy of the same file, kept so JupyterHub's startup
        # "no allow config" check is satisfied; check_allowed above is what
        # decides.
        github_allowed_users = _read_username_list(GITHUB_ALLOWLIST_FILE)
        github_config = {
            'client_id': github_oauth_client_id,
            'client_secret': github_oauth_client_secret,
            'oauth_callback_url': (
                f'https://{public_hostname}/hub/github/oauth_callback'
            ),
            'allowed_users': github_allowed_users,
        }
        # GitHub token hand-off (#31, #48). With JUPYTERHUB_CRYPT_KEY in the
        # hub's environment (cloud-init generates it into jupyterhub.env), the
        # OAuth token from "Sign in with GitHub" is kept as encrypted auth_state
        # and, at spawn, `gh` is logged in with it (see auth_state_hook and
        # pre_spawn_hook), so `gh pr create` and `git push` need no second
        # GitHub login. Scopes: `repo` is what pushes and PRs need, `read:org`
        # is gh's own minimum for organisation repositories, `user:email` gives
        # the profile email for the commit identity, `workflow` lets a push
        # carry a commit that touches .github/workflows/ (without it, syncing a
        # fork that is behind a CI change is refused; 2026-10-12, #83). Because
        # the scopes grew, GitHub asks every user for consent once more at
        # their next sign-in.
        # Without the key nothing changes: identity-only scope, no token kept.
        # The login handler saves auth_state only when the SUB-authenticator
        # enables it (multiauthenticator binds handlers to the wrapped
        # sub-authenticator); the top-level flag adds JupyterHub's startup check
        # that encryption actually works, so a missing key fails at start, not
        # at the first login.
        if os.environ.get('JUPYTERHUB_CRYPT_KEY'):
            github_config['enable_auth_state'] = True
            github_config['scope'] = ['repo', 'read:org', 'user:email', 'workflow']
            c.MultiAuthenticator.enable_auth_state = True
        else:
            import sys as _sys
            print('go-jupyter: JUPYTERHUB_CRYPT_KEY is not set; the gh token '
                  'hand-off is disabled (curators use `gh auth login`).',
                  file=_sys.stderr)
        c.MultiAuthenticator.authenticators.append((
            LowercasedGitHubOAuthenticator,
            '/github',
            github_config,
        ))


    # Production: real unix users with process isolation
    import json
    import tempfile

    def _atomic_write_json(path, data):
        """Write JSON atomically: write to temp file, fsync, then rename."""
        dir_name = os.path.dirname(path)
        fd, tmp = tempfile.mkstemp(dir=dir_name, suffix='.tmp')
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)

    # POSIX-ish username pattern. Capitals are accepted here so the check
    # is a no-op for the current FirstUseAuthenticator path; the eventual
    # GitHub OAuth wiring will add `normalize_username = str.lower`
    # so spawned unix accounts end up lowercase by then. The 32-char limit
    # is the practical useradd cap on most distros.
    VALID_USERNAME_RE = re.compile(r'^[a-zA-Z_][a-zA-Z0-9_-]{0,31}$')

    # Names that already exist on a stock Ubuntu 24.04 box and would either
    # collide with system services or grant unintended access. Refuse to
    # spawn into any of them, even if the authenticator hands them to us.
    SYSTEM_USERNAMES = frozenset({
        'root', 'daemon', 'bin', 'sys', 'sync', 'games', 'man', 'lp', 'mail',
        'news', 'uucp', 'proxy', 'www-data', 'backup', 'list', 'irc', 'gnats',
        'nobody', 'systemd-network', 'systemd-resolve', 'systemd-timesync',
        'messagebus', 'sshd', 'tss', 'landscape', 'pollinate', 'fwupd-refresh',
        'usbmux', '_apt', 'tcpdump', 'uuidd', 'systemd-coredump',
        'ubuntu', 'jupyterhub', 'caddy',
    })

    def auth_state_hook(spawner, auth_state):
        """JupyterHub runs this before pre_spawn_hook, i.e. possibly before the
        Unix account exists. Keep what the GitHub sign-in gave us (token,
        granted scopes, profile) on the spawner for pre_spawn_hook to use.
        auth_state is None for PAM logins and when auth_state is disabled."""
        spawner._go_jupyter_github = None
        if auth_state and auth_state.get('access_token'):
            # GitHub returns the granted scopes as ONE comma-separated string
            # ("read:org,repo,user:email"); oauthenticator splits on spaces, so
            # auth_state['scope'] arrives as a one-element list. Split on commas
            # and whitespace so 'repo' is an element, not a substring.
            raw = auth_state.get('scope') or []
            if isinstance(raw, str):
                raw = [raw]
            scopes = [s for part in raw for s in re.split(r'[,\s]+', part) if s]
            spawner._go_jupyter_github = {
                'token': auth_state['access_token'],
                'scopes': scopes,
                'profile': dict(auth_state.get('github_user') or {}),
            }

    c.Spawner.auth_state_hook = auth_state_hook

    def pre_spawn_hook(spawner):
        username = spawner.user.name
        github = getattr(spawner, '_go_jupyter_github', None) or {}

        # Defensive validation. Both checks were absent in the original
        # FirstUseAuthenticator setup; that was tolerable when users picked
        # their own names but becomes a real foot-gun under any external
        # identity provider.
        if not VALID_USERNAME_RE.match(username):
            raise RuntimeError(
                f"refusing to spawn invalid username {username!r}: "
                "must be 1-32 chars matching [a-zA-Z_][a-zA-Z0-9_-]*"
            )
        if username.lower() in SYSTEM_USERNAMES:
            raise RuntimeError(
                f"refusing to spawn system username {username!r}"
            )

        # useradd: exit 0 = created, exit 9 = already exists (idempotent
        # re-spawn after a previous successful login). Anything else is a
        # real failure and we surface it loudly so the spawn error appears
        # in the hub log instead of the user seeing a silent white screen.
        # `--badname` is included now (it's a no-op for current usernames)
        # so the hook is ready for GitHub-OAuth-derived names that may
        # start with a digit, which the default useradd NAME_REGEX rejects.
        result = subprocess.run(
            ['useradd', '--badname', '-m', '-s', '/bin/bash', username],
            capture_output=True,
            text=True,
        )
        if result.returncode not in (0, 9):
            raise RuntimeError(
                f"useradd failed for {username!r} "
                f"(exit {result.returncode}): {result.stderr.strip()}"
            )

        home = os.path.expanduser(f'~{username}')
        marker = os.path.join(home, '.seeded')
        if not os.path.exists(marker):
            # Seed from the user's chosen starter template (default researcher).
            chosen_template = _selected_template(spawner)
            shutil.copytree(
                _template_dir(chosen_template), home, dirs_exist_ok=True
            )
            # Suppress all tips, notices, and onboarding prompts.
            # High counters ensure Claude Code thinks everything has been seen.
            claude_json = {
                'hasCompletedOnboarding': True,
                'numStartups': 100,
                'hasSeenTasksHint': True,
                'hasSeenStashHint': True,
                'hasShownOpus45Notice': True,
                'hasShownOpus46Notice': True,
                'opus1mMergeNoticeSeenCount': 99,
                'ideHintShownCount': 99,
                'voiceNoticeSeenCount': 99,
                'tipsHistory': {str(i): True for i in range(50)},
                'projects': {
                    home: {
                        'hasTrustDialogAccepted': True,
                        'allowedTools': [],
                        'hasCompletedProjectOnboarding': True,
                    }
                }
            }
            # Pre-approve the injected first-party API key so the "Detected a
            # custom API key … use it?" prompt never appears for new users —
            # declining/escaping it strands them at Claude Code's /login even
            # though ANTHROPIC_API_KEY is set. Claude keys the approval on the
            # last 20 chars of the key. No-op on the vertex backend / local dev,
            # where the file is absent (experts then auth however they like).
            if os.path.exists(ANTHROPIC_API_KEY_FILE):
                with open(ANTHROPIC_API_KEY_FILE) as _k:
                    _api_key = _k.read().strip()
                if _api_key:
                    claude_json['customApiKeyResponses'] = {
                        'approved': [_api_key[-20:]],
                        'rejected': [],
                    }
            _atomic_write_json(os.path.join(home, '.claude.json'), claude_json)
            claude_dir = os.path.join(home, '.claude')
            os.makedirs(claude_dir, exist_ok=True)
            settings = {
                'skipDangerousModePermissionPrompt': True,
                'spinnerTipsEnabled': False,
                'feedbackSurveyRate': 0,
            }
            _atomic_write_json(os.path.join(claude_dir, 'settings.json'), settings)
            # Record the chosen template in the marker so go-jupyter-refresh-user
            # can later re-apply the right template to this user.
            with open(marker, 'w') as _m:
                _m.write(chosen_template + '\n')
            subprocess.run(['chown', '-R', f'{username}:{username}', home])
            # Skill sources (skill-sources.txt): link the store's skills into
            # ~/.claude/skills and clone any workspace source (go-ontology) into
            # the new home. Best effort: the timer (go-jupyter-sync-skills)
            # repeats it, so a failure here only delays.
            link = '/usr/local/sbin/go-jupyter-link-skills'
            if os.path.exists(link):
                try:
                    subprocess.run([link, username], capture_output=True, text=True,
                                   timeout=120, check=False)
                except (OSError, subprocess.TimeoutExpired):
                    pass
            # Git identity (user.name / user.email into ~/.gitconfig, only if
            # unset), so the first commit in a session does not stop at "Author
            # identity unknown" (#48). Values come from the GitHub profile the
            # sign-in returned when we have it; otherwise the helper asks the
            # public GitHub API for the login. Best effort, short timeout.
            ident = '/usr/local/sbin/go-jupyter-git-identity'
            if os.path.exists(ident):
                ident_args = [ident, username]
                profile = github.get('profile') or {}
                login = profile.get('login')
                if login:
                    ident_args += ['--name', profile.get('name') or login]
                    email = profile.get('email')
                    if not email and profile.get('id'):
                        email = f"{profile['id']}+{login}@users.noreply.github.com"
                    if email:
                        ident_args += ['--email', email]
                try:
                    subprocess.run(ident_args, capture_output=True, text=True,
                                   timeout=30, check=False)
                except (OSError, subprocess.TimeoutExpired):
                    pass

        # GitHub token hand-off (#31), every spawn, not only the first: if this
        # spawn follows a GitHub sign-in whose token carries what pushes and PRs
        # need, log the user's `gh` in with it, unless gh is already logged in
        # with a token that has those scopes (a login the user made themselves
        # is left alone) or they opted out with ~/.go-jupyter/no-gh-token. A
        # stored login whose scopes fall short (one from before the hub asked
        # for `workflow`, #83) is replaced by the hub's token. The token goes
        # exactly where `gh auth login` puts it (~/.config/gh/hosts.yml,
        # owner-only); `gh auth logout` removes it, and the next spawn after a
        # fresh sign-in puts it back. /etc/gitconfig makes gh git's credential
        # helper, so `git push` follows.
        GH_NEEDED_SCOPES = {'repo', 'workflow'}
        if github.get('token') and GH_NEEDED_SCOPES <= set(github.get('scopes', [])) \
                and not os.path.exists(os.path.join(home, '.go-jupyter', 'no-gh-token')):
            as_user = ['runuser', '-u', username, '--', 'env', f'HOME={home}']
            try:
                status = subprocess.run(
                    as_user + ['gh', 'auth', 'status', '--hostname', 'github.com'],
                    capture_output=True, text=True, timeout=20, check=False)
                # gh prints "Token scopes: 'repo', 'read:org', ..." for the active login.
                have = set(re.findall(r"'([^']+)'", (status.stdout + status.stderr).split('Token scopes:', 1)[1].split('\n', 1)[0])) \
                    if 'Token scopes:' in status.stdout + status.stderr else set()
                if status.returncode != 0 or not GH_NEEDED_SCOPES <= have:
                    subprocess.run(
                        as_user + ['gh', 'auth', 'login', '--hostname', 'github.com',
                                   '--git-protocol', 'https', '--with-token'],
                        input=github['token'] + '\n',
                        capture_output=True, text=True, timeout=30, check=False)
            except (OSError, subprocess.TimeoutExpired, IndexError):
                pass

    c.Spawner.pre_spawn_hook = pre_spawn_hook

    # Each user's server is a transient systemd unit, jupyter-<user>-singleuser,
    # with its own /tmp (#95). On 2026-10-14 a session wrote a minerva request
    # to the fixed path /tmp/req.json, found another curator's file of that
    # name already there (the host's /tmp was one directory for every
    # account), could not overwrite it, and posted that file instead: an edit
    # to someone else's model under the wrong ORCID. PrivateTmp gives each
    # unit a /tmp and /var/tmp that no other account can see, emptied when the
    # server stops or restarts. The environment (backend key, per-user hub
    # token) reaches the unit through an EnvironmentFile under /run, written
    # by the hub at mode 0400 in a 0700 directory that systemd hands to that
    # user: readable by that account only, and never on the command line.
    # disable_user_sudo is off on purpose: its NoNewPrivileges would also
    # drop file capabilities, which breaks `ping` on Ubuntu 24.04 (review of
    # #96), and no curator has sudo to begin with. Everything set on
    # c.Spawner above still applies. A change here reaches a user's server
    # when that server is next started (README, "Operating notes").
    c.JupyterHub.spawner_class = 'systemd'
    c.SystemdSpawner.isolate_tmp = True
    c.SystemdSpawner.disable_user_sudo = False
    # The hub leaves the single-user units running when it stops and
    # re-adopts them from its database when it starts (JupyterHub default:
    # stop them all). A hub restart for a config change, go-jupyter-update
    # or go-jupyter-add-user therefore no longer ends every curator's
    # session; a change that must reach running servers is applied by
    # stopping them deliberately, after checking who is active (2026-10-18:
    # a restart took 10 idle servers down).
    c.JupyterHub.cleanup_servers = False

    # The reset rule (after the 2026-11-02 memory outage: 66 Claude Code
    # sessions nobody had touched for days, plus 19 servers with their
    # kernels, filled 16 GB and the 8 GB swap). One number,
    # GO_JUPYTER_RESET_DAYS in /etc/default/go-jupyter: anything nobody has
    # touched for that many days is reset.
    #   * a user server with no browser connected for that long is stopped by
    #     jupyterhub-idle-culler (a hub-managed service with its own role; a
    #     service without one gets 403 from the hub API and culls nothing).
    #     The next visit starts a fresh server. "Touched" is the hub's stored
    #     last_activity, which a connected browser refreshes and an idle
    #     claude process in a detached terminal does not;
    #   * a notebook kernel idle that long with no browser connected is shut
    #     down by jupyter_server's own culler (outputs stay, it restarts on
    #     the next run); the args reach a server when it next starts;
    #   * a Claude Code session with no turn for that long is closed by
    #     go-jupyter-reset-sessions (scripts/, hourly timer), the same
    #     SIGTERM a server stop sends, so the SessionEnd summary is written and
    #     `claude --resume <id>` brings the conversation back.
    # 0 or empty turns the first two off here (and the third in its script).
    try:
        _reset_days = int(float(os.environ.get('GO_JUPYTER_RESET_DAYS', '7').strip() or 0))
    except ValueError:
        print(f"GO_JUPYTER_RESET_DAYS={os.environ.get('GO_JUPYTER_RESET_DAYS')!r} is not a number; using 7",
              file=sys.stderr)
        _reset_days = 7
    if _reset_days > 0:
        _reset_s = _reset_days * 86400
        c.JupyterHub.services = [{
            'name': 'idle-culler',
            'command': [sys.executable, '-m', 'jupyterhub_idle_culler',
                        f'--timeout={_reset_s}', '--cull-every=3600'],
        }]
        c.JupyterHub.load_roles = [{
            'name': 'idle-culler',
            'scopes': ['list:users', 'read:users:activity', 'read:servers', 'delete:servers'],
            'services': ['idle-culler'],
        }]
        c.Spawner.args = [f'--MappingKernelManager.cull_idle_timeout={_reset_s}',
                          '--MappingKernelManager.cull_interval=3600']
else:
    # Local dev: no user isolation, runs as current user. Keep
    # FirstUseAuthenticator — PAM needs root and the dev path doesn't
    # need a real auth model. No allowlist gate: a developer running
    # `uv run jupyterhub` on their own laptop is already authenticated by
    # being on the laptop, so a port-9000 hub doesn't need theater.
    c.JupyterHub.authenticator_class = 'firstuseauthenticator.FirstUseAuthenticator'
    c.FirstUseAuthenticator.create_users = True

    c.JupyterHub.spawner_class = 'simple'
    c.SimpleLocalProcessSpawner.home_dir_template = os.path.join(config_dir, 'local-users', '{username}')
    c.Spawner.args = ['--allow-root']

    def pre_spawn_hook_local(spawner):
        username = spawner.user.name
        home = os.path.join(config_dir, 'local-users', username)
        os.makedirs(home, exist_ok=True)
        marker = os.path.join(home, '.seeded')
        if not os.path.exists(marker):
            chosen_template = _selected_template(spawner)
            shutil.copytree(
                _template_dir(chosen_template), home, dirs_exist_ok=True
            )
            with open(marker, 'w') as _m:
                _m.write(chosen_template + '\n')

    c.Spawner.pre_spawn_hook = pre_spawn_hook_local

# Per-user starter-template chooser (shown on first login only — see above).
c.Spawner.options_form = template_options_form
c.Spawner.options_from_form = template_options_from_form

# Open directly into the lab
c.Spawner.default_url = '/lab'

# Spawn timeouts. JupyterHub times only spawner.start() and the server's first
# HTTP answer (defaults 60 s and 30 s); the first-login seed in pre_spawn_hook
# (clones, identity, gh login) runs before that window and cannot trip it. What
# can: JupyterLab taking more than 30 s to answer on a loaded 2-core box with
# many servers up. Generous margins cost nothing when things are fast.
c.Spawner.start_timeout = 300
c.Spawner.http_timeout = 120

# Log single-user server output for debugging
c.Spawner.debug = True
