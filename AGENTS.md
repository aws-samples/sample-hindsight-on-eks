# AGENTS.md

## Project

Self-hosted [Hindsight](https://github.com/vectorize-io/hindsight) (persistent AI agent memory via MCP) on AWS EKS — Fargate by default, EKS Auto Mode optional. Infrastructure-only repo — no application code, no tests, no CI.

## Stack

Terraform → EKS (Fargate or Auto Mode) → Aurora Serverless v2 (PostgreSQL 16.4 + pgvector) + S3 + Bedrock (via LiteLLM proxy) + Cognito (auth) + ALB + Route 53

## Layout

```
infra/hindsight/          # Terraform root module — all infra lives here
  extensions/             # Custom Python auth extension (deployed via ConfigMap)
  lb-controller-crds/     # Vendored AWS Load Balancer Controller CRDs (applied before Helm upgrade)
  values/                 # Helm values overrides
config/                   # Bank config (apply.py), bank definitions
  banks/                  # Bank definitions (personal.py, shared.py)
docs/                     # architecture.md, deployment.md, federation.md
```

## Commands

All Terraform commands run from `infra/hindsight/`:

```sh
terraform init
terraform validate
terraform plan -out=tfplan
terraform apply tfplan
terraform output coding_agent_config   # ~/.hindsight/coding-agent.json template (coding-agents plugin)
terraform output opencode_mcp_config   # optional MCP config snippet for opencode.json
```

Kubernetes access:
```sh
aws eks update-kubeconfig --name $(terraform -chdir=infra/hindsight output -raw eks_cluster_name) --profile <your-profile> --region <your-region>
kubectl port-forward -n hindsight svc/hindsight-control-plane 3000:3000
```

## Architecture Boundaries

- Single namespace: `hindsight` on Fargate
- Ingresses share one ALB (ingress group `hindsight`), evaluated by `group.order` (public mode):
  - 1: `cp.hindsight.example.com` → Control Plane (port 3000), ALB OIDC via Cognito hosted UI
  - 5: `hindsight.example.com/.well-known/oauth-*` → API, no auth (MCP OAuth discovery)
  - 10: `hindsight.example.com` → API (port 8888), ALB `jwt-validation` against the Cognito pool (401 without a valid JWT)
  - Any other host or bare IP → ALB default 404
- LiteLLM proxy (port 4000) brokers Bedrock calls with SigV4 via IRSA — needed because Hindsight's litellm-sdk provider's Bearer token overwrites SigV4 signing
- Auth: Cognito with two app clients (public PKCE for MCP, confidential for ALB OIDC → your IdP). Every API client sends a Cognito JWT; there are no static API keys. The auth extension allow-lists token clients: MCP client plus `cognito_allowed_client_ids`
- Extensions are Python source deployed via ConfigMap + volume mount at `/app/hindsight_cognito_auth`

## Key Quirks

- **No remote backend** — Terraform state is local (gitignored). Don't look for S3 backend config.
- **No CI/CD** — all deploys are manual `terraform apply`.
- **No automated tests** — validation is `terraform validate` + manual smoke tests.
- **Worker port conflict** — K8s service injection clobbers `HINDSIGHT_API_PORT`; worker env must explicitly set port `8889`.
- **Fargate pod scheduling is slow** (~2 min). Helm timeout is 600s, probes have 120s initialDelay.
- **Cognito access tokens lack `aud` claim** — extension skips PyJWT audience checks (`verify_aud: False`) and matches access tokens on `client_id`, ID tokens on `aud`, against the allow-list; other `token_use` values are rejected.
- **Bedrock Rerank IAM** needs `Resource: "*"` (can't scope to model ARNs).
- **AWS profile** — set in `terraform.tfvars` (no default; required).
- **`.terraform.lock.hcl` is gitignored** — intentional choice.
- **`kubectl` in Terraform provisioners is self-contained** — `local-exec` steps (`lb_controller_crds`, `alb_drain`) run `aws eks update-kubeconfig` into a `mktemp` file using `aws_profile`/`aws_region`, so they never touch the caller's `KUBECONFIG`. Keep new provisioners to this pattern; a bare `kubectl` targets whatever cluster the shell's kubeconfig points at.
- **Hindsight image is pinned** — `values/hindsight.yaml` pins `hindsight-api` (API and worker) to a release tag, not `latest-slim`. The auth extension depends on Hindsight's extension interfaces, so upgrade deliberately: bump both tags, then re-check MCP OAuth discovery and login.
- **hindsight-client SDK** — installed from PyPI via `config/setup-venv.sh` (`hindsight-client>=0.7.2`).
- **No per-user API keys** — they were removed (Lambdas, API Gateway, Secrets Manager secret). `api-keys-retired.tf` only holds a `removed { destroy = false }` block for the old seed secret version. The internal dataplane key is used only by the Control Plane in-cluster, never through the ALB.
- **LB controller CRDs** — Helm never upgrades CRDs, so `null_resource.lb_controller_crds` applies the vendored `lb-controller-crds/crds-<chart>.yaml` before the chart upgrade. When bumping the chart version, vendor the matching CRDs file. `jwt-validation` needs controller >= v2.15 (currently chart 1.17.1 / v2.17.1).
- **Compute mode is set at creation** — `compute_mode = "fargate"` (default) or `"auto"` (EKS Auto Mode). Switching in place is unsupported: disabling Auto Mode requires an explicit `enabled = false` apply before the block can be removed, so changing modes on a live cluster effectively means recreating it.
- **Self-managed LB controller is kept in Auto Mode** — Auto Mode's built-in load balancer controller cannot do ALB OIDC auth (which gates the dashboard), so the Helm `aws-load-balancer-controller` is deployed in both modes.
- **IRSA everywhere (not Pod Identity)** — Pod Identity is unsupported on Fargate (hostNetwork DaemonSet), so IRSA is used in both modes to keep AWS access identical across the toggle.

## Conventions

- Commit style: `feat(infra):`, `fix(auth):`, `docs:`, `style(infra):`
- All IaC in one flat Terraform module (no child modules) — files are split by concern (vpc, eks, rds, alb, etc.)
- IRSA for all AWS access from pods — no static credentials anywhere
- See `docs/architecture.md` for system context before non-trivial changes

## When Modifying the Auth Extension

The Python files in `infra/hindsight/extensions/hindsight_cognito_auth/` are loaded into Terraform via `file()` and deployed as a ConfigMap. After editing:
1. Run `terraform plan` — you'll see the ConfigMap data change
2. Apply — pods need restart to pick up the new mount content
