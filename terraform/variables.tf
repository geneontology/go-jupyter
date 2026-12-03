variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "vpc_name_tag" {
  description = "Name tag of the existing VPC to deploy into."
  type        = string
  default     = "default"
}

variable "subnet_name_tag" {
  description = "Name tag of the public subnet to launch the instance in. Must be in the VPC selected by vpc_name_tag."
  type        = string
  default     = "default"
}

variable "environment" {
  description = "Short human-readable label for this deployment (e.g. test, prod, dev). Combined with a random suffix to form the per-deployment Name tag and the user-namespace names of the key pair and security group. The random suffix lets two operators share a label without colliding."
  type        = string
  default     = "test"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,15}$", var.environment))
    error_message = "environment must be 1-16 chars, lowercase alphanumeric or hyphen, starting with a letter."
  }
}

variable "instance_type" {
  description = "EC2 instance type. A few users each running Claude Code (Node) plus JupyterLab is memory-bound; size for RAM. A memory-optimized type with swap is recommended for multi-user use."
  type        = string
  default     = "t3.large"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 100
}

variable "ssh_public_key_path" {
  description = "Path to the SSH public key to install on the instance."
  type        = string
}

variable "allowed_ssh_cidrs" {
  description = "CIDR blocks allowed to reach SSH (22). The default is open for first bring-up; tighten to a known CIDR before sharing the URL."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# The hub listens on 127.0.0.1:8000 only; the public ports are 80 and 443,
# where Caddy terminates TLS and reverse-proxies to it. See allowed_web_cidrs.

variable "allowed_web_cidrs" {
  description = "CIDR blocks allowed to reach the public web ports (80, 443) where Caddy terminates TLS and reverse-proxies to JupyterHub on localhost:8000. Used only when web_ingress = \"cidrs\"; under web_ingress = \"cloudflare\" it has no effect on the live rules, but it is what a rollback to \"cidrs\" restores, so keep it meaningful."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = length(var.allowed_web_cidrs) > 0
    error_message = "allowed_web_cidrs must not be empty: a rollback to web_ingress = \"cidrs\" would close 443 to everyone."
  }
}

# Who may reach the web ports at all. "cidrs" is the first-bring-up shape:
# 80 and 443 open to allowed_web_cidrs. "cloudflare" closes the bypass path
# of a Cloudflare-fronted box: 443 accepts only Cloudflare's published IPv4
# edge ranges (https://www.cloudflare.com/ips-v4, fetched at plan time so a
# new range shows up as a diff instead of as a silently failing edge), and
# port 80 is not open at all (the edge answers http itself and talks to the
# origin on 443; nothing on the box does ACME HTTP-01). The instance has no
# IPv6 address and the proxied record is an A record, so the IPv6 ranges are
# not needed; add https://www.cloudflare.com/ips-v6 if either changes.
variable "web_ingress" {
  description = "Source of the web ingress rules: 'cidrs' (80 and 443 from allowed_web_cidrs) or 'cloudflare' (443 from Cloudflare's published IPv4 ranges only, no port 80; requires fronting = \"cloudflare\")."
  type        = string
  default     = "cidrs"
  validation {
    condition     = contains(["cidrs", "cloudflare"], var.web_ingress)
    error_message = "web_ingress must be 'cidrs' or 'cloudflare'."
  }
}

variable "hostname_prefix" {
  description = "Subdomain prefix for the rolling iteration hostname. Combined with the random deployment suffix and route53_zone_name to form a unique hostname per destroy+apply cycle, e.g. 'jupyter-test-d5d48e4b.example.org'. A fresh name each cycle avoids Let's Encrypt's 5/week duplicate-cert limit."
  type        = string
  default     = "jupyter-test"
}

variable "hostname_override" {
  description = "If set, used verbatim as the public hostname (must be a fully-qualified name under route53_zone_name). Use this for a stable cutover, e.g. 'jupyter.example.org'. Leave null during iteration to get an auto-rolling hostname."
  type        = string
  default     = null
}

variable "route53_zone_name" {
  description = "Required. Public Route53 hosted zone the hostname lives under, set to a zone you control (e.g. 'example.org'; GO production uses 'geneontology.io'). No default: you must supply it."
  type        = string
}

variable "acme_email" {
  description = "Contact email used as the ContactEmail resource tag."
  type        = string
  default     = ""
}

# Do NOT put Caddy's basic_auth in front of JupyterHub: it renders JupyterLab as
# a blank screen after login — some of JupyterLab's fetch() / web-worker /
# WebSocket-upgrade requests don't replay the cached basic-auth credential and
# the upstream 401s silently. Solve that propagation issue first, or the lab
# breaks.

variable "git_repo_ssh_url" {
  description = "Git URL of the repo cloned onto the instance at boot (the deployment source). Defaults to this public repo over HTTPS (no deploy key needed); point it at your own fork to deploy your own skills/templates. Use an SSH URL plus deploy_key_private_path only if your source repo is private."
  type        = string
  default     = "https://github.com/geneontology/go-jupyter.git"
}

variable "git_ref" {
  description = "Branch, tag, or commit to check out."
  type        = string
  default     = "main"
}

variable "deploy_key_private_path" {
  description = "Path on the operator's machine to the private half of a read-only GitHub deploy key for git_repo_ssh_url, used when the source repo is private. Read at plan time and baked into user_data; never committed. Leave empty when cloning a public repo over HTTPS."
  type        = string
  default     = ""
}

variable "gcp_credentials_json_path" {
  description = "Path on the operator's machine to the GCP service account JSON key for the Vertex AI consumer SA. Only needed when backend = \"vertex\". Read at plan time via file() and baked into user_data; never committed. Cloud-init writes the contents to /etc/gcp-credentials.json on the box. Leave empty for the 'anthropic' backend."
  type        = string
  default     = ""
}

variable "backend" {
  description = "Model/provider backend Claude Code uses: 'anthropic' (first-party Claude API, using anthropic_api_key_path) or 'vertex' (Anthropic models on Vertex AI, using gcp_credentials_json_path). Delivered to the box at /etc/default/go-jupyter and read by the hub at startup; can also be flipped in place for testing (edit that file + `systemctl restart jupyterhub`)."
  type        = string
  default     = "anthropic"
  validation {
    condition     = contains(["anthropic", "vertex"], var.backend)
    error_message = "backend must be 'anthropic' or 'vertex'."
  }
}

variable "anthropic_api_key_path" {
  description = "Path on the operator's machine to a file containing the first-party Claude API key for the 'anthropic' backend. Only needed when backend = \"anthropic\" (the default). Read at plan time via file() and baked into user_data; the key value never lives in tfvars. Cloud-init writes the contents to /etc/anthropic-api-key (mode 0600). Leave empty when backend = 'vertex'."
  type        = string
  default     = ""
}

variable "langfuse_env_path" {
  description = "Path on the operator's machine to an env file holding LANGFUSE_PUBLIC_KEY, LANGFUSE_SECRET_KEY and LANGFUSE_BASE_URL, for forwarding curator session traces to Langfuse (#28). Read at plan time via file() and baked into user_data; never committed. Cloud-init writes the contents to /etc/go-jupyter/langfuse.env (mode 0600), which go-jupyter-trace-sync sources around each hook run. Leave empty to archive transcripts on the box without forwarding; the file can also be placed by hand on a running box."
  type        = string
  default     = ""
}

variable "local_users" {
  description = "Out-of-band local accounts created on the box at boot for the PAM (Tier B) authenticator. Each entry is created via useradd + chpasswd and added to /etc/jupyterhub/local_users.txt so PAMAuthenticator allows it; the home is seeded on first login by the spawner from the user's chosen starter template. Operators can also add users at runtime via `sudo go-jupyter-add-user <name>`. Sensitive: lives in terraform.tfvars (gitignored), terraform.tfstate, and the rendered user_data. Leave as [] to deploy with no OOB accounts."
  type = list(object({
    username = string
    password = string
  }))
  default   = []
  sensitive = true
}

variable "github_oauth_client_id" {
  description = "GitHub OAuth App Client ID for the GitHubOAuthenticator (Tier A). Not sensitive (public identifier). Leave empty to deploy with the OAuth tier disabled — only Tier B (PAM) will be available on the login page."
  type        = string
  default     = ""
}

variable "github_oauth_client_secret" {
  description = "GitHub OAuth App Client Secret. Sensitive: lives in terraform.tfvars (gitignored), terraform.tfstate, and the rendered user_data. Pair with github_oauth_client_id to enable Tier A."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tags" {
  description = "Extra tags merged into the standard tag set on all resources. The standard tags are Project, Environment, Deployment, Name, ManagedBy, Repo, ContactEmail."
  type        = map(string)
  default     = {}
}

variable "fronting" {
  description = "How the box is fronted. 'direct' (test/rolling): Terraform creates a Route53 A record for the hostname -> EIP; the box is reachable directly. 'cloudflare' (behind a CDN/WAF): no Route53 A record is created -- the hostname is a CDN CNAME whose proxied origin points at the EIP, managed out-of-band. In BOTH modes the box serves the wildcard cert on :443."
  type        = string
  default     = "direct"
  validation {
    condition     = contains(["direct", "cloudflare"], var.fronting)
    error_message = "fronting must be 'direct' or 'cloudflare'."
  }
}

variable "wildcard_cert_s3_uri" {
  description = "Required. S3 URI of a wildcard-cert bundle (a certbot tree, tar.gz) the box fetches at boot via its IAM role, so the private key never lives in Terraform state or user_data. Supply a bundle in a bucket you control, e.g. s3://your-bucket/your-domain.tar.gz (GO production uses s3://go-service-lockbox/<domain>.tar.gz). The bundle must contain live/<cert_domain>/{fullchain,privkey}.pem. Per-host Let's Encrypt is not wired in this version."
  type        = string
}

variable "cert_domain" {
  description = "The domain whose cert lives at live/<cert_domain>/ inside the wildcard_cert_s3_uri bundle. Defaults to route53_zone_name when left empty."
  type        = string
  default     = ""
}

# ---- Optional hostname forward (Route53 + CloudFront function) -------------
# Forwards redirect_hostname (e.g. "ai.geneontology.org") to redirect_target_url
# with an HTTP 302, path and query preserved. AWS-native: an ACM certificate in
# us-east-1 (DNS-validated in redirect_zone_name), a CloudFront distribution
# whose viewer-request function answers before any origin is contacted, and
# Route53 alias records. Non-permanent by design (302, no caching). Leave
# redirect_hostname null to create nothing.
variable "redirect_hostname" {
  description = "Hostname to forward, fully qualified, inside redirect_zone_name. Null disables the forward."
  type        = string
  default     = null
}

variable "redirect_target_url" {
  description = "Absolute URL the forward points at, scheme and host only, e.g. \"https://jupyter.geneontology.io\". The request path and query are appended."
  type        = string
  default     = null
}

variable "redirect_zone_name" {
  description = "Public Route53 zone that holds redirect_hostname. Defaults to route53_zone_name."
  type        = string
  default     = null
}

variable "reset_days" {
  description = "The hub's reset rule: a user server, a notebook kernel or a Claude Code session that nobody has touched for this many days is reset (server stopped, kernel shut down, session closed with its summary written; all resumable). Written to /etc/default/go-jupyter as GO_JUPYTER_RESET_DAYS; a hub restart applies a change to servers and kernels, the session timer reads it every hour. 0 turns the rule off."
  type        = number
  default     = 7
}

variable "trace_archive_bucket" {
  description = "Name of the S3 bucket that receives the nightly off-box copy of the transcript archive (/var/lib/go-jupyter/traces and the forwarding state), #124. Terraform creates it: private, versioned, encrypted, nothing ever expired; the instance role may list and upload only (no read, no delete). Written to /etc/default/go-jupyter as GO_JUPYTER_TRACE_ARCHIVE_BUCKET, which go-jupyter-trace-offsite reads. Bucket names are global: pick one of your own. Empty: no bucket, and the nightly copy does nothing."
  type        = string
  default     = ""

  validation {
    condition     = var.trace_archive_bucket == "" || can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.trace_archive_bucket))
    error_message = "trace_archive_bucket is a bare bucket name (lowercase letters, digits, dots, hyphens; 3 to 63 characters), not an s3:// URI or an ARN."
  }
}

variable "trace_archive_manage_bucket" {
  description = "Whether this stack creates and owns the trace_archive_bucket bucket (true), or only grants its instance role upload rights on a bucket that already exists (false). Set false in a second stack during a blue/green rebuild: the bucket belongs to the first stack until it is handed over (README, \"The off-box copy of the archive\")."
  type        = bool
  default     = true
}

variable "allowlist_authorization" {
  description = "Key under `authorizations` in go-site users.yaml whose `allow-login: true` admits a person to the hub (GO uses `go-ai-hub`). Empty: every users.yaml entry with a GitHub handle is admitted. Written to /etc/default/go-jupyter; `go-jupyter-refresh-allowlist` applies it every half hour and on demand, no restart."
  type        = string
  default     = ""
}
