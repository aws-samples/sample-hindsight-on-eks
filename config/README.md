# Hindsight Configuration

Scripts for managing Hindsight memory bank configuration.

## Prerequisites

- Python 3.10+
- For `apply.py`: a Python venv with `hindsight-client` installed via `./setup-venv.sh` (see below)
- For `hindsight-token.py`: nothing extra (standard library only, no venv)
- Hindsight environment variables exported (see Setup)

## Scripts

| Script | Purpose |
|--------|---------|
| `apply.py` | Applies bank configuration from `banks/` |
| `hindsight-token.py` | Prints a Cognito access token (MCP client PKCE login, silent refresh) |
| `setup-venv.sh` | Creates the venv for `apply.py` |

## Setup

After running `terraform apply`, retrieve your deployment's endpoints:

```bash
cd infra/hindsight
terraform output
```

Add the values to your `~/.zshrc` (substitute `<your-domain>` with `var.hindsight_domain`):

```bash
# Hindsight API endpoint
export HINDSIGHT_API_URL="https://<your-domain>"

# Cognito settings for hindsight-token.py
export HINDSIGHT_COGNITO_DOMAIN="<terraform output cognito_hosted_ui_domain>"
export HINDSIGHT_COGNITO_CLIENT_ID="<terraform output mcp_client_id>"

# Token command for apply.py
export HINDSIGHT_API_TOKEN_COMMAND="python3 /path/to/repo/config/hindsight-token.py"
```

Then sign in once: `python3 config/hindsight-token.py login`.

Don't export `HINDSIGHT_BANK_ID`. It pins the coding-agents plugin to one bank and turns off the per-repo `project-<repo>` banks.

## Authentication

`apply.py` sends a Cognito JWT from the deployment's user pool. It uses `HINDSIGHT_API_TOKEN` if set; otherwise it runs `HINDSIGHT_API_TOKEN_COMMAND` and uses its output. An old `hsk_*` key in `HINDSIGHT_API_TOKEN` is ignored with a warning. If the command fails, `apply.py` prints its stderr and exit code. With `public_endpoint = true` the ALB rejects requests without a valid JWT, so there is no static API key to fall back on.

`hindsight-token.py` gets an access token with the MCP client's PKCE flow:

- `python3 hindsight-token.py login` opens a browser once and caches the access, ID and refresh tokens in `~/.hindsight/cognito-tokens.json` (mode 0600; override with `HINDSIGHT_TOKEN_CACHE`).
- `python3 hindsight-token.py` prints a valid access token. It refreshes when fewer than 5 minutes remain and never opens a browser. When the refresh token (12 hours) has expired it exits 1 with `run: hindsight-token.py login`.
- `HINDSIGHT_AUTH_CALLBACK_PORT` (default `19876`) must be in the MCP client's callback URLs. MCP clients use the same port, so don't run `login` during an MCP sign-in.

Any other command that prints a JWT from an allow-listed app client also works: the MCP client (`terraform output mcp_client_id`) or one listed in `cognito_allowed_client_ids`. See [Authentication](../README.md#authentication) in the main README.

If you also use the optional MCP servers, re-authenticate them when their 12-hour tokens expire: `opencode mcp auth <server>`.

## Applying Bank Config

```bash
cd config
./setup-venv.sh            # first time only — installs hindsight-client from PyPI
source venv/bin/activate
python apply.py personal   # configure your personal bank (optional, used over MCP)
python apply.py shared     # configure the shared bank (optional, used over MCP)
```

Options:
- `--dry-run` — show what would change without applying
- `--force` — delete extra directives without prompting
- `--alias NAME` — override the alias (default: `whoami`)
- `--list` — show available bank configurations

## Editing Bank Config

Bank definitions are in `config/banks/`:
- `personal.py` — missions, dispositions, entity labels, directives, mental models
- `shared.py` — same structure for the team shared bank

Edit these files and re-run `python apply.py <bank>` to update.

## Memory Plugin

Coding agents use the `@vectorize-io/hindsight-coding-agents` plugin: one `project-<repo>` bank per repository, with settings in `~/.hindsight/coding-agent.json` (template: `terraform output -raw coding_agent_config`). It authenticates with a Cognito JWT from `apiHeadersCommand` (which runs `hindsight-token.py`), not `apiToken`. The `personal` and `shared` bank definitions above are for optional banks you reach over MCP.

See the main [README](../README.md#memory-client-hindsight-coding-agents-plugin) for install and configuration.
