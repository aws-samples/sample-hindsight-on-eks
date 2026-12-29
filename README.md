# sample-hindsight-on-eks

A reference deployment of [Hindsight](https://github.com/vectorize-io/hindsight) — a self-hosted persistent memory system for AI agents — on AWS EKS (Fargate by default, EKS Auto Mode optional), with Aurora Serverless v2 + pgvector, S3, Bedrock-backed LLM and embeddings, and Cognito authentication.

> **Disclaimer:** This is sample code for educational purposes and is not intended for production use without security review. Costs incurred from deploying this sample are your responsibility. Review the IAM policies, security groups, and Cognito configuration against your organization's standards before deploying.

## What this deploys

- **EKS** running the Hindsight API, worker, and Control Plane pods — on **Fargate** by default, or **EKS Auto Mode** via `compute_mode = "auto"`
- **Aurora Serverless v2 (PostgreSQL + pgvector)** for memory storage, scales to near-zero when idle
- **S3** bucket for file uploads
- **Application Load Balancer** with two hostnames (API + dashboard) and TLS via ACM; the ALB validates Cognito JWTs on every API request
- **Cognito** user pool for authentication (PKCE for MCP clients, OIDC for the dashboard)
- **Bedrock** as the LLM, embeddings, and reranker provider, brokered through a LiteLLM proxy for SigV4 auth

For a deeper walkthrough of components and design decisions, see [`docs/architecture.md`](docs/architecture.md).
For step-by-step deployment, see [`docs/deployment.md`](docs/deployment.md).
For optional SAML/OIDC federation setup, see [`docs/federation.md`](docs/federation.md).

## Prerequisites

- AWS CLI configured with appropriate credentials (`aws configure`)
- Terraform >= 1.7.0
- kubectl
- Python 3 (for `config/apply.py`)
- A Cognito User Pool with an identity provider configured (e.g., your IdP)
- A Route 53 hosted zone for your domain
- An AWS account with Bedrock model access enabled for:
  - `amazon.titan-embed-text-v2:0`
  - `cohere.rerank-v3-5:0`
  - Your chosen LLM model (e.g., `openai.gpt-oss-120b-1:0`)

## Deploying the Infrastructure

```bash
cd infra/hindsight
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with your values
terraform init
terraform plan
terraform apply
```

Deployment takes ~10 minutes (Fargate pod scheduling is slow). To deploy on EKS Auto Mode instead, set `compute_mode = "auto"` in `terraform.tfvars` before the first apply — the mode is chosen at cluster creation and cannot be switched in place.

## Authentication

Every API request needs a Cognito JWT from the deployment's user pool. With `public_endpoint = true` the ALB checks the token before the request reaches Hindsight, and the auth extension checks it again in the pod.

| Client | Token | How it gets one |
|--------|-------|-----------------|
| **MCP clients** (optional, see [MCP Servers (Optional)](#mcp-servers-optional)) | Cognito access token (OAuth2/PKCE, 12 hours) | `opencode mcp auth <server>`, or `/mcp` in Claude Code |
| **Coding-agents plugin** | Cognito access token | `apiHeadersCommand` in `~/.hindsight/coding-agent.json` runs `config/hindsight-token.py` (see [Configure](#configure)) |
| **Scripts** (`config/apply.py`, `curl`) | Cognito access token | `HINDSIGHT_API_TOKEN_COMMAND` running `config/hindsight-token.py`, or `HINDSIGHT_API_TOKEN` |

All of them sign in through Cognito (federated to your IdP if configured). Static API keys are not supported.

### Getting a token

`config/hindsight-token.py` (Python standard library only, no venv) prints a Cognito access token using the MCP client's PKCE flow:

```bash
export HINDSIGHT_COGNITO_DOMAIN="$(terraform -chdir=infra/hindsight output -raw cognito_hosted_ui_domain)"
export HINDSIGHT_COGNITO_CLIENT_ID="$(terraform -chdir=infra/hindsight output -raw mcp_client_id)"

python3 config/hindsight-token.py login   # once: opens a browser, caches the tokens
python3 config/hindsight-token.py         # prints a valid access token
```

- `login` caches the access, ID and refresh tokens in `~/.hindsight/cognito-tokens.json` (mode 0600; override with `HINDSIGHT_TOKEN_CACHE`).
- Without arguments it never opens a browser. It refreshes the token when fewer than 5 minutes remain, and exits 1 with `run: hindsight-token.py login` once the refresh token has expired. The MCP client's refresh token lasts 12 hours, so you sign in about once a day.
- `HINDSIGHT_AUTH_CALLBACK_PORT` (default `19876`) must be one of the MCP client's callback URLs (`http://localhost:19876/callback` is included). MCP clients use the same port for their OAuth callback, so don't run `hindsight-token.py login` while an MCP sign-in is in progress; it fails to bind the port.

Any other command that prints a Cognito JWT from an allow-listed client also works. The auth extension accepts tokens from an explicit allow-list of app clients in the pool:

- the MCP client (`terraform output mcp_client_id`), always
- any client ID in `cognito_allowed_client_ids` (default `[]`)

Access tokens are matched on their `client_id` claim and ID tokens on `aud`. Tokens from other clients, or with any other `token_use`, are rejected. Prefer access tokens (`hindsight-token.py` or MCP OAuth). ID tokens are accepted only for clients in `cognito_allowed_client_ids`, because some CLIs only hold an ID token. ID tokens are meant for the client app, not as bearer tokens, so accepting them is a deliberate trade-off.

### Shell Environment

For scripts and direct API calls, add this to your `~/.zshrc`:

```bash
export HINDSIGHT_API_URL="https://<your-domain>"
export HINDSIGHT_COGNITO_DOMAIN="<terraform output cognito_hosted_ui_domain>"
export HINDSIGHT_COGNITO_CLIENT_ID="<terraform output mcp_client_id>"
# Used by config/apply.py
export HINDSIGHT_API_TOKEN_COMMAND="python3 /path/to/repo/config/hindsight-token.py"
```

> **Do not export `HINDSIGHT_API_TOKEN` in your shell profile** (for example from `~/.hindsight/token`). The plugin reads it
> as `apiToken`, which overrides `apiHeadersCommand` and causes 401s.

> **Do not export `HINDSIGHT_BANK_ID`.** The coding-agents plugin treats it as a fixed bank, so
> every repo ends up writing to that one bank instead of its own.

## Memory Client: hindsight-coding-agents Plugin

Coding agents reach memory through upstream's
[`@vectorize-io/hindsight-coding-agents`](https://github.com/vectorize-io/hindsight/tree/main/hindsight-integrations/coding-agents)
plugin. It works with OpenCode (1.x and 2.x), Claude Code, Codex CLI, Cursor CLI and other agents,
and replaces the older per-agent `@vectorize-io/opencode-hindsight` and `hindsight-memory` plugins.
The old OpenCode plugin does not load on OpenCode 2.x.

### What it does

- **One bank per repo.** The bank is `project-<repo>`, where `<repo>` is the folder name of the
  main worktree. Worktrees of a repo share its bank, and every agent you use in that repo shares it too.
- **Seeds itself.** The first time a repo is opened, its bank is seeded from recent commits and a
  read-only survey of the codebase. Each session start then adds new commits and conversations in
  the background and keeps a set of knowledge pages up to date.
- **Injects memory automatically.** On a session's first prompt it adds memory to the context. By
  default that's a short `reflect` synthesis over the bank. The agent doesn't need to call a tool.
- **Writes back.** Session transcripts are retained into the bank automatically.
- **Tools.** The agent also gets `hindsight_search_knowledge_pages`, `hindsight_read_knowledge_page`,
  `hindsight_reflect`, `hindsight_ingest_document`, `hindsight_capture_initiative` and
  `hindsight_diagnose`. On OpenCode they are native tools; on hook-based agents they come from
  a local MCP server that the installer registers.

### Configure

All settings live in one file, `~/.hindsight/coding-agent.json`. Terraform prints a template:

```bash
cd infra/hindsight
mkdir -p ~/.hindsight
terraform output -raw coding_agent_config | python3 -m json.tool > ~/.hindsight/coding-agent.json
chmod 600 ~/.hindsight/coding-agent.json
```

The script path is filled in from the clone you ran Terraform in; change it if the plugin runs on another machine. Sign in once with `python3 config/hindsight-token.py login` (see [Getting a token](#getting-a-token)). The result looks like this:

```json
{
  "serverMode": "self-hosted",
  "apiUrl": "https://<your-domain>",
  "apiHeadersCommand": {
    "Authorization": "printf 'Bearer %s' \"$(HINDSIGHT_COGNITO_DOMAIN=<prefix>.auth.<region>.amazoncognito.com HINDSIGHT_COGNITO_CLIENT_ID=<mcp client id> python3 /path/to/sample-hindsight-on-eks/config/hindsight-token.py)\""
  },
  "bankIdTemplate": "project-{gitProject}",
  "dynamicBankId": true
}
```

| Field | Why it's set this way |
|-------|-----------------------|
| `serverMode: self-hosted` | Use this deployment rather than Hindsight Cloud or a local daemon |
| `apiHeadersCommand.Authorization` | The plugin runs the command on the first request and again after a 401, so an expired token is replaced without a restart. The Cognito variables are inline because the plugin runs the command without your shell profile. Any other command that prints a JWT from an allow-listed client also works (see [Getting a token](#getting-a-token)). |
| `bankIdTemplate: project-{gitProject}` | Upstream's default is `coding-agent::{gitProject}`. The `project-` prefix matches the shared-bank naming in the auth extension (`tenant.py`). |
| `dynamicBankId: true` | Resolve the bank per repo, not as one fixed bank |

Don't set `apiToken`. The plugin uses it for its own `Authorization` header, which conflicts with the one from `apiHeadersCommand`, and static keys are no longer accepted.

Other settings worth knowing about (the defaults are fine to start with):

| Field | Default | Notes |
|-------|---------|-------|
| `autoInject` | `"reflect"` | What gets injected on the first prompt: `reflect`, `pages`, `recall` or `none` |
| `reflectBudget` | `"high"` | Budget for the `hindsight_reflect` tool: `low`, `mid` or `high` |
| `codebaseSurvey` | `true` | The first time a repo is opened, a read-only survey runs through an agent CLI, which costs tokens. Set `false` to skip it. |
| `retainSessions` | `true` | Write session transcripts back to the bank |
| `autoUpdate` | `true` | Once a day, re-downloads a newer plugin runtime into `~/.hindsight/coding-agents`. It never edits your agent's config. |

The old plugins' settings (`autoRecall`, `autoRetain`, `recallBudget`, `retainEveryNTurns`,
`hindsightApiUrl`, `hindsightApiToken`, …) are not read by this plugin. The full settings reference is
in the [plugin README](https://github.com/vectorize-io/hindsight/tree/main/hindsight-integrations/coding-agents).

### Install

Pick the agent(s) to wire. `--server self-hosted` answers the installer's "where should memory
live" question up front:

```bash
npx @vectorize-io/hindsight-coding-agents install opencode2 --server self-hosted     # OpenCode 2.x
npx @vectorize-io/hindsight-coding-agents install opencode --server self-hosted      # OpenCode 1.x
npx @vectorize-io/hindsight-coding-agents install claude-code --server self-hosted   # Claude Code
npx @vectorize-io/hindsight-coding-agents install all --server self-hosted           # every agent it detects
```

The installer puts the runtime in `~/.hindsight/coding-agents` and wires each agent.

> **OpenCode 2.x:** the installer writes the 1.x `plugin` key. If your config uses the 2.x
> `plugins` list, move the entry there yourself and delete the `plugin` key, or the plugin
> loads twice:
>
> ```jsonc
> { "plugins": ["/Users/<you>/.hindsight/coding-agents"] }
> ```

Restart the agent afterwards. If OpenCode runs as a background service (`opencode service restart`),
start it from a shell that does **not** export `HINDSIGHT_BANK_ID`.

### Verify

In a session inside a git repo, ask the agent to run `hindsight_diagnose`. You should see:

- `bank_id: project-<repo>` (not a personal alias or the bank from `HINDSIGHT_BANK_ID`)

If the bank is wrong, check the agent process's environment for a stale `HINDSIGHT_BANK_ID`. If
requests get a 401, run the token command by hand: it must print a current JWT from an allow-listed
client of the pool. A failing token command doesn't show up as its own error: `printf` still sends
`Bearer ` with an empty token, and the plugin only sees the 401. If the command asks you to log in,
run `hindsight-token.py login`. Also check the agent's environment for a stale `HINDSIGHT_API_TOKEN`,
which overrides `apiHeadersCommand`.

### Caveats

- **Banks are named after the folder, not the remote.** Two unrelated repos checked out under
  the same folder name share a bank. If that matters, use `mapPathToBank` in the plugin config.
- **Bank listing isn't per-user.** All banks live in one schema, so `GET /v1/default/banks`
  shows every bank on the server.
- **Bank access isn't enforced yet.** `_check_bank_access` in the auth extension currently allows
  every bank, and it only runs on `/mcp/...` paths. Any authenticated user can reach any bank.

## MCP Servers (Optional)

The plugin covers day-to-day memory without MCP. MCP is still useful for reaching a specific bank
outside the current repo, such as a personal or team bank (see [Bank Configuration](#bank-configuration)).
The server exposes per-bank MCP endpoints with OAuth2/PKCE.

### OpenCode

```bash
cd infra/hindsight
terraform output opencode_mcp_config
```

That prints an `mcp` block for `opencode.json` with two remote servers: `hindsight`
(`https://<your-domain>/mcp/<your-alias>/`) and `hindsight-shared` (`https://<your-domain>/mcp/shared/`).
Each has `oauth.clientId`, `scope: "openid email profile"` and `callbackPort: 19876`. Replace
`<your-alias>` with your Cognito username, then authenticate each server once:

```bash
opencode mcp auth hindsight
opencode mcp auth hindsight-shared
```

OpenCode prefixes each server's tools with its name, so the agent sees `hindsight_recall` (personal)
and `hindsight-shared_recall` (team). If you also run the plugin, rename the personal server
(for example `hindsight-personal`): its `hindsight_reflect` tool would otherwise have the same name
as the plugin's.

### Claude Code

```bash
claude mcp add --transport http hindsight-shared https://<your-domain>/mcp/shared/ \
  --client-id <COGNITO_CLIENT_ID> --callback-port 19876 --scope user
claude mcp add --transport http hindsight-personal https://<your-domain>/mcp/<your-alias>/ \
  --client-id <COGNITO_CLIENT_ID> --callback-port 19876 --scope user
```

Then run `/mcp` inside a session to authenticate. `terraform output mcp_client_id` gives the client ID.

### Notes

- `callbackPort` keeps the local OAuth callback on a port Cognito accepts. OpenCode 2.x otherwise
  picks a random port, and Cognito rejects the login with `redirect_mismatch`.
- If auth fails with `Issuer mismatch in authorization server metadata (RFC 8414 §3.3)`, see
  [`docs/deployment.md`](docs/deployment.md#oauth-issuer-mismatch-in-authorization-server-metadata).
- MCP tools are only called when the agent decides to, so they recall far less than the plugin's
  automatic injection does.

## Bank Configuration

Bank settings (missions, directives, mental models, entity labels) are version-controlled in `config/banks/` and applied idempotently via `config/apply.py`.

> These definitions are for the optional personal (`<your-alias>`) and team (`shared`) banks, which
> you reach over [MCP](#mcp-servers-optional). The per-repo `project-*` banks are created and
> configured by the coding-agents plugin from its own bank manifest. `apply.py` doesn't manage them.

### First-Time Setup

```bash
cd config
./setup-venv.sh              # creates venv, installs hindsight-client
source venv/bin/activate
```

### Applying Configuration

```bash
# With HINDSIGHT_COGNITO_DOMAIN and HINDSIGHT_COGNITO_CLIENT_ID exported (see Getting a token)
export HINDSIGHT_API_TOKEN_COMMAND="python3 /path/to/repo/config/hindsight-token.py"
export HINDSIGHT_API_URL="https://<your-domain>"

# Apply your personal bank config
python apply.py personal

# Apply the shared team bank config
python apply.py shared
```

Options:
- `--dry-run` — show what would change without applying
- `--force` — delete extra directives without prompting
- `--alias NAME` — override the alias (default: `whoami`)
- `--list` — show available bank configurations

### Editing Bank Config

Bank definitions are in `config/banks/`:

| File | Bank ID | Purpose |
|------|---------|---------|
| `personal.py` | `<your-alias>` | Individual memory: preferences, decisions, project context |
| `shared.py` | `shared` | Team knowledge: standards, architecture decisions, runbooks |

Each file defines:
- **CONFIG** — missions, dispositions, entity labels, extraction mode
- **DIRECTIVES** — rules the memory engine follows (e.g., "never store secrets")
- **MENTAL_MODELS** — living summaries that auto-refresh (e.g., "Current Projects")

Edit these files and re-run `python apply.py <bank>` to update.

## Dashboard (Control Plane)

The control plane provides a web UI for browsing memory banks, entities, documents, and testing recall queries interactively.

Access it directly via the ALB (authenticates through Cognito/your IdP):

```
https://cp.<your-domain>
```

## Structure

```
.
├── config/
│   ├── apply.py            # Bank configuration script
│   ├── hindsight-token.py  # Prints a Cognito access token (PKCE login, silent refresh)
│   ├── setup-venv.sh       # Virtual env setup for apply.py
│   ├── requirements.txt    # Python deps (hindsight-client>=0.7.2 from PyPI)
│   └── banks/
│       ├── personal.py     # Personal bank definition
│       └── shared.py       # Shared bank definition
├── infra/
│   └── hindsight/          # Terraform root module
│       ├── main.tf         # Providers, locals, data sources
│       ├── vpc.tf          # VPC, subnets, NAT
│       ├── eks.tf          # EKS Fargate cluster, CoreDNS addon
│       ├── rds.tf          # Aurora Serverless v2 PostgreSQL
│       ├── s3.tf           # S3 bucket, IAM policies (S3 + Bedrock)
│       ├── alb.tf          # AWS Load Balancer Controller (+ CRD upgrade step)
│       ├── auth.tf         # Cognito app clients (MCP + ALB OIDC)
│       ├── dns.tf          # ACM certificate, Route 53 records
│       ├── hindsight.tf    # Hindsight Helm release, ingresses, IRSA, K8s secret
│       ├── api-keys-retired.tf  # removed {} block for the retired API-key seed secret
│       ├── litellm-proxy.tf # LiteLLM proxy (Bedrock auth via IRSA)
│       ├── outputs.tf      # API URL, coding-agent.json template, OpenCode MCP config
│       ├── variables.tf
│       ├── extensions/
│       │   └── hindsight_cognito_auth/  # Custom Python auth extension
│       ├── lb-controller-crds/  # Vendored AWS Load Balancer Controller CRDs
│       └── values/
│           └── hindsight.yaml  # Helm values override
└── docs/
    ├── architecture.md     # System overview and design decisions
    ├── deployment.md       # Step-by-step deploy walkthrough
    └── federation.md       # Optional SAML/OIDC IdP add-on
```

## Teardown

```bash
cd infra/hindsight
terraform destroy
```

## Related

- [Hindsight upstream](https://github.com/vectorize-io/hindsight) — source code, Helm chart, docs
- [Hindsight documentation](https://hindsight.vectorize.io)
- [hindsight-coding-agents plugin](https://github.com/vectorize-io/hindsight/tree/main/hindsight-integrations/coding-agents)
- [Hindsight MCP server docs](https://hindsight.vectorize.io/developer/mcp-server)
- [OpenCode MCP server docs](https://opencode.ai/docs/mcp-servers/)
- [Model Context Protocol](https://modelcontextprotocol.io)

## Security

If you discover a potential security issue in this sample, please notify AWS Security via [aws-security@amazon.com](mailto:aws-security@amazon.com). Please do **not** create a public GitHub issue.

## License

This sample is licensed under the MIT-0 License. See [LICENSE](LICENSE).
