# Architecture

## Overview

[Hindsight](https://github.com/vectorize-io/hindsight) is a persistent memory system for AI agents, exposed over MCP (Model Context Protocol). Agents call `retain`, `recall`, and `reflect` tools to write conversation facts, retrieve relevant context, and synthesize reasoned answers from prior sessions. Memory is stored in PostgreSQL with `pgvector` for embeddings, file content lives in object storage, and inference (LLM, embeddings, reranker) is delegated to a configurable backend.

This sample deploys a self-hosted Hindsight reference stack on AWS: EKS Fargate hosts the Hindsight API, worker, and control plane pods; Aurora Serverless v2 provides PostgreSQL with `pgvector`; S3 backs file storage; and Bedrock provides all model calls. Authentication is handled by Cognito — OAuth 2.1 PKCE for MCP clients, OIDC at the ALB for the dashboard, and Cognito JWT validation at the ALB for every API request. Plugins and scripts send a Cognito JWT too; there are no static API keys.

What makes this deployment notable: the ALB rejects unauthenticated API traffic before it reaches the app, so nothing on the API host (including FastAPI's `/docs` and `/metrics`) is reachable without a Cognito JWT; a Cognito-only default that requires zero external infrastructure to bring up; and a bring-your-own-domain model where the only prerequisite is a Route 53 hosted zone you control. Federation with an external SAML or OIDC IdP is fully supported but optional — see `docs/federation.md` if you want to wire your existing identity provider into the Cognito user pool.

## Component diagram

![Component diagram: client, ingress & identity, EKS workloads (Fargate or Auto Mode), storage, Bedrock, and the per-user API key lifecycle](diagrams/component-diagram.drawio.svg)

> The diagram still shows the per-user API key path (Lambdas, API Gateway, Secrets Manager). That path has been removed; all clients now authenticate with Cognito JWTs. A redraw is tracked as a follow-up issue.

## Components

### EKS compute (Fargate by default, Auto Mode optional)
- Single namespace `hindsight`
- Three pods from one Helm release: `hindsight-api`, `hindsight-worker`, `hindsight-control-plane`
- One sidecar deployment: `litellm-proxy`
- IRSA for AWS access (no static credentials in pods)

### Aurora Serverless v2
- PostgreSQL 16.4 with `pgvector`
- Auto-scales (configurable min/max ACU; default 0.5–2)

### S3
- Single bucket for file storage
- Hindsight pods access via IRSA

### ALB + Ingress
- Three ingresses share one ALB via ingress group `hindsight` (public mode):
  - `cp.<your-domain>` → Control Plane (port 3000), with ALB OIDC auth via Cognito
  - `<your-domain>/.well-known/oauth-*` → API, unauthenticated OAuth discovery
  - `<your-domain>` → API (port 8888), with ALB JWT validation against the Cognito pool
- TLS via ACM cert covering both hostnames
- AWS Load Balancer Controller v2.17.1 (Helm chart 1.17.1); `jwt-validation` needs v2.15 or later
- See [ALB rules](#alb-rules) for the order and what each rule does

### Cognito
- One user pool with two app clients:
  - **MCP client** — public, PKCE-only, used by OpenCode/Claude Code OAuth flows
  - **ALB OIDC client** — confidential, used by ALB to gate browser sessions for the Control Plane dashboard
- Federation (SAML/OIDC IdP) is optional; see `docs/federation.md`
- MCP clients discover Cognito through the API: a 401's `WWW-Authenticate` header points at `/.well-known/oauth-protected-resource` (RFC 9728), which lists Cognito as the authorization server. Clients then read Cognito's own discovery document. A legacy `/.well-known/oauth-authorization-server` document is still served for older clients.

### LiteLLM proxy
- Sidecar deployment, port 4000
- Brokers Bedrock embeddings and reranker calls with SigV4 signing via IRSA
- See "Why LiteLLM proxy" below for the rationale

### Custom auth extension
- `CognitoTenantExtension` (Python) deployed to the API pod via ConfigMap + volume mount at `/app/hindsight_cognito_auth`
- Validates Cognito JWTs against JWKS and checks the token's app client against an allow-list (see [Token allow-list](#token-allow-list))
- Also accepts the internal dataplane key, which only the Control Plane uses, in-cluster over service DNS (never through the ALB)
- Source: `infra/hindsight/extensions/hindsight_cognito_auth/`

## Data flow

### MCP request path
1. Client opens browser, completes Cognito PKCE flow.
2. Client gets a Cognito access token (12-hour validity).
3. Client sends MCP request → ALB, which validates the JWT → API pod.
4. API pod's `CognitoTenantExtension` validates the JWT against Cognito's JWKS and checks the client allow-list.
5. API pod processes retain/recall/reflect, persisting state to Aurora and reading/writing files in S3.

### Plugin and script path
1. The coding-agents plugin runs the command in `apiHeadersCommand` (scripts use `HINDSIGHT_API_TOKEN` or `HINDSIGHT_API_TOKEN_COMMAND`). By default that is `config/hindsight-token.py`, which prints a cached Cognito access token for the MCP client and refreshes it with the refresh token (12 hours).
2. The client sends `Authorization: Bearer <JWT>` → ALB, which validates the JWT → API pod.
3. The auth extension validates the JWT again and checks the allow-list.
4. On a 401 the plugin re-runs the command and retries once.

## Key design decisions

### Why Cognito JWTs only (no per-user API keys)

Earlier versions issued each user a static `Bearer` key, rotated daily by a Lambda and fetched through an API Gateway endpoint. Static bearer keys are not an acceptable way to authenticate to a publicly reachable endpoint: they are long-lived, copyable, and not tied to a sign-in. Cognito JWTs are short-lived, signed, and issued only after a Cognito (or federated IdP) sign-in, so the ALB can validate them itself. Removing the keys also removed the Lambdas, the API Gateway, the Secrets Manager secret, and the post-deploy patch that mounted the keys into the API pod. Plugins that need a token in the background get one from a command (`apiHeadersCommand`), which the plugin re-runs when the token expires.

### Why LiteLLM proxy (instead of direct Bedrock)

Hindsight's `litellm-sdk` provider passes whatever value is in `api_key` as a Bearer token on outgoing HTTP calls, which clobbers the AWS SigV4 signing that Bedrock requires. Switching to the `litellm` (proxy) provider lets us configure the model with `api_key=None` so no Bearer header gets attached, and the proxy itself handles Bedrock auth using its own IRSA credentials. The proxy is a small, stateless deployment that adds one network hop but unlocks Bedrock SigV4 transparently for all Hindsight LLM, embeddings, and reranker calls.

### Why Fargate by default (and how to use Auto Mode)

Fargate removes node management entirely — no autoscaler tuning, no AMI patching, no draining nodes for upgrades — and bills per-pod, which fits a workload that scales modestly. The tradeoff is slow pod scheduling (~2 minutes for cold starts), which is why Helm uses a 600s timeout and probes use a 120s `initialDelaySeconds`. Fargate also has no GPU support, but that's a non-issue here because all inference is delegated to Bedrock. Fargate is the **default** for this sample; Auto Mode is a fully supported, verified alternative (see below).

AWS now positions **EKS Auto Mode** as the recommended approach going forward, so it is available as an opt-in via `compute_mode = "auto"`. Auto Mode runs AWS-managed EC2 nodes (Karpenter-provisioned Bottlerocket) instead of Fargate, with faster pod scheduling and support for GPU/Spot and full Kubernetes conformance — advantages this small, Bedrock-delegated workload doesn't currently need, which is why Fargate remains the default.

Two deliberate choices keep the toggle small:

- **The self-managed AWS Load Balancer Controller is retained in both modes.** Auto Mode ships a built-in load balancer controller, but it does not support ALB OIDC authentication (`alb.ingress.kubernetes.io/auth-type: oidc`), which this stack uses to gate the Control Plane dashboard at the ALB. Keeping the self-managed controller preserves OIDC auth, the shared ingress group, and the `alb_drain` teardown logic unchanged.
- **IRSA is used for pod AWS access in both modes.** EKS Pod Identity is not supported on Fargate (its agent runs as a `hostNetwork` DaemonSet, which Fargate has no nodes for), so IRSA is the only credential mechanism that works uniformly across both compute modes. Pod Identity could be a future enhancement scoped to the Auto Mode path only.

The compute mode is chosen at cluster creation. Switching in place is not supported (disabling Auto Mode is a sticky, multi-step operation), so changing modes on an existing deployment effectively means recreating the cluster.

### Why Bedrock Rerank IAM needs `Resource: "*"`

`bedrock:InvokeModel` can be scoped to specific foundation model ARNs, but the Bedrock Rerank API does not accept any resource qualifier — the IAM policy must use `Resource: "*"`. This is an AWS Bedrock quirk, not a sample-specific choice. The IRSA role for the LiteLLM proxy reflects this: invoke and embedding actions are scoped to the model ARNs you actually use, while the rerank action is granted on `*`.

### Why one ALB for two hostnames

The AWS Load Balancer Controller's `alb.ingress.kubernetes.io/group.name` annotation lets multiple Ingress resources share a single ALB. This sample puts the API on `<your-domain>` and the Control Plane dashboard on `cp.<your-domain>` behind the same load balancer. This avoids paying for a second ALB and keeps the DNS/cert setup uniform — one ACM certificate covering both hostnames, one Route 53 alias record per hostname pointing at the same ALB.

### Why Cognito-only by default

Anyone who can run `terraform apply` against an AWS account can also run `aws cognito-idp create-user-pool`, so a plain Cognito pool is the lowest-friction default — no external IdP, no SAML metadata, no federation contracts. Adding the Route 53 hosted zone you already control gives you a working, multi-user deployment in a single `terraform apply`. If you want to plug an existing SAML or OIDC IdP into the pool (so users sign in with their company account instead of a Cognito-native one), `docs/federation.md` documents the additional resources and trust setup.

## Security boundaries

- IRSA for all pod → AWS access; no static credentials in K8s.
- Cognito JWTs verified against JWKS; signing keys cached in-memory for 10 minutes.
- With `public_endpoint = true`, every API request needs a valid Cognito JWT at the ALB, and the auth extension validates it again in the pod. Only the OAuth discovery paths are public.
- Tokens are accepted only from allow-listed app clients (see [Token allow-list](#token-allow-list)).
- ALB security group permits 443 from `alb_ingress_cidrs` (default `["0.0.0.0/0"]`), because auth is enforced at the ALB. Narrow it to restrict who can connect; set it to `[]` to remove all inbound rules, for example for incident containment. Port 80 (HTTP→HTTPS redirect) is opened only to `my_ip` when set, and is also closed when `alb_ingress_cidrs = []`.
- In local mode (`public_endpoint = false`) the ALB is internal, there is no ALB JWT validation, and you reach the services by `kubectl port-forward`. The auth extension still requires a JWT.

### ALB rules

In public mode the shared ALB's HTTPS listener evaluates rules in this order:

1. **Control Plane** (`group.order` 1): host `cp.<your-domain>`. ALB OIDC authentication via the Cognito hosted UI, then forward to the Control Plane.
2. **OAuth discovery** (`group.order` 5): host `<your-domain>`, paths `/.well-known/oauth-protected-resource`, `/.well-known/oauth-protected-resource/*` and `/.well-known/oauth-authorization-server`. No authentication, because MCP clients read these documents before they sign in.
3. **API** (`group.order` 10): host `<your-domain>`, all other paths. The `alb.ingress.kubernetes.io/jwt-validation` annotation makes the ALB check the token's signature (pool JWKS) and issuer. Requests without a valid JWT get a 401 from the ALB and never reach the app. This covers FastAPI's `/docs`, `/redoc`, `/openapi.json`, `/metrics`, `/version` and `/health`, which were previously reachable without authentication.
4. **Default action**: any other Host header, or a request by bare IP, gets a 404.

### Token allow-list

The ALB checks that a token comes from the user pool. The auth extension (`tenant.py`) then checks which app client issued it:

- Access tokens are matched on the `client_id` claim; ID tokens on `aud`. Any other `token_use` is rejected.
- The MCP client is always allowed. Extra clients from the same pool, such as a CLI that issues ID tokens, go in `cognito_allowed_client_ids` (default `[]`), passed to the pod as `HINDSIGHT_API_TENANT_COGNITO_ALLOWED_CLIENT_IDS`.
- Tokens from any other client are rejected. (Earlier versions skipped this check when a token had no `client_id`.)
- Access tokens are preferred: `config/hindsight-token.py` and MCP OAuth both send one. ID tokens are accepted for clients in `cognito_allowed_client_ids` because some CLIs only hold an ID token. An ID token is meant for the client app, not as a bearer token, so accepting it is a deliberate trade-off.
- The state file is local (`*.tfstate` is in `.gitignore`). For team deployments, configure an S3 backend with state locking. This sample does not include an S3 backend by default.

## Repo structure

```
.
├── README.md, AGENTS.md, CLAUDE.md, CONTRIBUTING.md, CODE_OF_CONDUCT.md, LICENSE
├── docs/
│   ├── architecture.md  (you are here)
│   ├── deployment.md    (step-by-step deploy)
│   └── federation.md    (optional SAML/OIDC IdP add-on)
├── infra/hindsight/     (single flat Terraform root)
│   ├── *.tf
│   ├── extensions/      (custom Cognito auth extension, deployed as ConfigMap)
│   ├── lb-controller-crds/ (vendored AWS Load Balancer Controller CRDs)
│   └── values/          (Helm values overrides)
└── config/              (bank configuration tooling)
    ├── banks/           (personal.py, shared.py — bank definitions)
    ├── apply.py
    └── hindsight-token.py (prints a Cognito access token)
```
