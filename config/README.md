# Hindsight Configuration

Scripts for managing Hindsight memory bank configuration.

## Prerequisites

- Python 3.10+
- For `apply.py`: a Python venv with `hindsight-client` installed via `./setup-venv.sh` (see below)
- Hindsight environment variables exported (see Setup)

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

# A command that prints a Cognito JWT (ID or access token) from your user pool
export HINDSIGHT_API_TOKEN_COMMAND="<command that prints a Cognito JWT>"
```

Don't export `HINDSIGHT_BANK_ID`. It pins the coding-agents plugin to one bank and turns off the per-repo `project-<repo>` banks.

## Authentication

`apply.py` sends a Cognito JWT from the deployment's user pool. It uses `HINDSIGHT_API_TOKEN` if set; otherwise it runs `HINDSIGHT_API_TOKEN_COMMAND` and uses its output. With `public_endpoint = true` the ALB rejects requests without a valid JWT, so there is no static API key to fall back on.

The token must come from an allow-listed app client: the MCP client (`terraform output mcp_client_id`) or one listed in `cognito_allowed_client_ids`. How you get one depends on your environment; any OIDC/PKCE CLI that signs in against the pool works. See [Authentication](../README.md#authentication) in the main README.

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

Coding agents use the `@vectorize-io/hindsight-coding-agents` plugin: one `project-<repo>` bank per repository, with settings in `~/.hindsight/coding-agent.json` (template: `terraform output -raw coding_agent_config`). It authenticates with a Cognito JWT from `apiHeadersCommand`, not `apiToken`. The `personal` and `shared` bank definitions above are for optional banks you reach over MCP.

See the main [README](../README.md#memory-client-hindsight-coding-agents-plugin) for install and configuration.
