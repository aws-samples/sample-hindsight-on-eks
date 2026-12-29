# Deployment

This walkthrough takes a fresh AWS account from zero to a working Hindsight deployment in approximately 20 minutes (10 minutes of `terraform apply` time).

The **default** path is fully self-contained: Terraform creates a sample Cognito user pool for you, and you reach the deployment over `kubectl port-forward`. **No public domain and no pre-existing Cognito pool are required.** Two optional paths — [going public](#going-public-optional) and [bringing your own Cognito pool / IdP](#bring-your-own-cognito-pool--idp-optional) — are covered after the main walkthrough.

## Prerequisites

- AWS account with admin-level credentials (an IAM role with `AdministratorAccess` is sufficient for the initial apply; you can scope it down afterward).
- AWS CLI configured: `aws configure --profile <your-profile>`
- Terraform >= 1.7.0
- `kubectl` >= 1.28 (Terraform also runs it during apply, for example to apply the Load Balancer Controller CRDs)
- macOS or Linux (the sample's helper scripts assume Bash; Windows users can use WSL2).

You do **not** need:

- A public domain or Route 53 hosted zone — only required for the optional [public endpoint](#going-public-optional).
- A pre-existing Cognito user pool — Terraform creates one by default (`create_identity_provider = true`).
- A manual Bedrock "model access" step — serverless foundation models auto-enable on first invocation (the model-access console page has been retired). The default model `openai.gpt-oss-120b-1:0` needs no manual opt-in. (Some Anthropic models may ask first-time users to submit use-case details, and Marketplace models require one initial invocation, but the default OpenAI OSS model just works.)

## Step 1: Configure tfvars

```bash
cd infra/hindsight
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars` and set just three values for the self-contained path:

| Variable | What to set it to |
|---|---|
| `aws_region` | The region where you want resources (e.g., `us-east-1`). Must support Bedrock. |
| `aws_profile` | Your AWS CLI profile name (admin-level for the first apply). |
| `db_password` | A strong random value: `openssl rand -hex 24` (avoid `/`, `@`, `"`, and spaces — RDS rejects them in master passwords). Save this somewhere — Terraform won't show it again. |

`bedrock_model_id` defaults to `openai.gpt-oss-120b-1:0` and can be left as-is. Leave the optional `public_endpoint`, bring-your-own-pool, and `federation` blocks commented out for now.

## Step 2: Apply Terraform

```bash
cd infra/hindsight
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

Expected:
- `terraform init` downloads providers (one-time, ~2 minutes).
- `terraform plan` reports ~50–60 resources to add. Review for surprises.
- `terraform apply` takes 8–12 minutes. Most time is spent on Aurora cluster creation (~5 minutes), EKS cluster creation (~3 minutes), and Fargate pod scheduling (~2 minutes per pod).

If apply fails partway through (rare but possible), `terraform apply` again is safe and idempotent.

## Step 3: Configure kubectl

```bash
aws eks update-kubeconfig \
  --name $(terraform -chdir=infra/hindsight output -raw eks_cluster_name) \
  --profile <your-profile> \
  --region <your-region>

kubectl get pods -n hindsight
```

This writes credentials to `~/.kube/config` (the default location); pass `--kubeconfig <path>` to keep a separate file per cluster. `terraform apply` does not depend on this step: the `kubectl` calls it makes during apply and destroy build a temporary kubeconfig for this cluster from `aws_profile` and `aws_region`, and never read or modify your `KUBECONFIG`.

Expected: `hindsight-api`, `hindsight-worker`, `hindsight-control-plane`, and `litellm-proxy` pods all `Running`. Initial scheduling can take 2 minutes per pod on Fargate; if any pod is `Pending` for longer than 5 minutes, `kubectl describe pod -n hindsight <pod>` will show why (commonly: insufficient subnet capacity or wrong subnet tags).

### Deploying on EKS Auto Mode (optional)

By default this sample runs on Fargate. To use EKS Auto Mode instead, set `compute_mode = "auto"` in `terraform.tfvars` before the first `terraform apply`. The mode is chosen at cluster creation; switching an existing cluster between modes is not supported and requires recreating it.

In Auto Mode the cluster runs AWS-managed EC2 nodes instead of Fargate. After apply, smoke-test the Auto Mode path:

```sh
# Pods should land on EC2 instances (node names start with "i-"), not "fargate-*".
kubectl get pods -n hindsight -o wide

# Confirm the managed node pools exist and are Ready.
kubectl get nodepool

# Confirm the ALB/ingress still came up (the self-managed LB controller runs in both modes).
kubectl get ingress -n hindsight

# Confirm the dashboard still enforces Cognito OIDC: browsing to cp.<your-domain>
# should redirect to the Cognito hosted UI before the Control Plane loads.
```

Both compute modes are verified end-to-end (apply, workload health, and a clean `terraform destroy`). After an Auto Mode deploy, run the four checks above to confirm the cluster came up on EC2 nodes with the dashboard's OIDC gate intact.

## Step 4: Port-forward the API and Control Plane

In the self-contained (internal) deployment the ALB is internal-only, so you reach the services through `kubectl port-forward`. Terraform emits ready-to-paste commands:

```bash
cd infra/hindsight
terraform output port_forward_commands
```

This prints the two commands to run (each in its own terminal):

```bash
kubectl port-forward -n hindsight svc/hindsight-api 8888:8888
kubectl port-forward -n hindsight svc/hindsight-control-plane 3000:3000
```

While the port-forwards are running:
- The API is at `http://localhost:8888` (see the `hindsight_api_url` output, which reports the localhost URL in internal mode).
- The Control Plane dashboard is at `http://localhost:3000` (see the `control_plane_url` output).

## Step 5: Create a Cognito user

Terraform created a sample user pool. Create a user in it and set a permanent password:

```bash
cd infra/hindsight
POOL_ID=$(terraform output -raw cognito_user_pool_id)

aws cognito-idp admin-create-user \
  --user-pool-id "$POOL_ID" \
  --username you@example.com \
  --user-attributes Name=email,Value=you@example.com Name=email_verified,Value=true \
  --message-action SUPPRESS \
  --profile <your-profile> \
  --region <your-region>

aws cognito-idp admin-set-user-password \
  --user-pool-id "$POOL_ID" \
  --username you@example.com \
  --password 'ChangeMeStrongPassword1!' \
  --permanent \
  --profile <your-profile> \
  --region <your-region>
```

The Cognito hosted-UI domain for this pool is available via:

```bash
terraform output -raw cognito_hosted_ui_domain
```

## Step 6: Smoke test

With the API port-forward from Step 4 still running:

```bash
curl -s http://localhost:8888/health
```

Expected: `{"status":"ok"}` or similar.

You can also browse the Control Plane dashboard at `http://localhost:3000` (Control Plane port-forward must be running).

## Step 7: Connect coding agents

Write the coding-agents plugin config from the Terraform template (it emits a `localhost` URL in internal mode):

```bash
cd infra/hindsight
mkdir -p ~/.hindsight
terraform output -raw coding_agent_config | python3 -m json.tool > ~/.hindsight/coding-agent.json
chmod 600 ~/.hindsight/coding-agent.json
```

`apiHeadersCommand.Authorization` already points at `config/hindsight-token.py` in this clone (change the path if the plugin runs elsewhere). The command already sets the Cognito domain and MCP client ID inline, because the plugin runs it without your shell profile. Sign in once:

```bash
HINDSIGHT_COGNITO_DOMAIN="$(terraform output -raw cognito_hosted_ui_domain)" \
HINDSIGHT_COGNITO_CLIENT_ID="$(terraform output -raw mcp_client_id)" \
  python3 ../../config/hindsight-token.py login
```

The refresh token lasts 12 hours, so you sign in about once a day. Any other command that prints a JWT from the MCP client or a client in `cognito_allowed_client_ids` also works (see [Authentication](../README.md#authentication)). Don't set `apiToken`, and don't export `HINDSIGHT_API_TOKEN`: the plugin reads it as `apiToken`, which overrides `apiHeadersCommand`.

Install the plugin for your agent(s), then restart them:

```bash
npx @vectorize-io/hindsight-coding-agents install opencode2 --server self-hosted   # or opencode, claude-code, all
```

On OpenCode 2.x, move the entry the installer adds under `plugin` into your `plugins` list (see the [README](../README.md#install)). In a session inside a git repo, `hindsight_diagnose` should report `bank_id: project-<repo>`.

**Optional: MCP.** To reach a specific bank (such as a personal or shared bank) over MCP, add the output of `terraform output opencode_mcp_config` to your OpenCode config and authenticate each server with `opencode mcp auth <server>`. For Claude Code, add the servers with the URLs from the output and run `/mcp` inside a session. See [MCP Servers (Optional)](../README.md#mcp-servers-optional).

## Step 8: Initialize bank configurations (optional)

These are the optional personal and shared banks you reach over MCP. The coding-agents plugin creates and configures its own `project-*` banks.

`apply.py` needs `HINDSIGHT_API_URL` and a Cognito JWT, either in `HINDSIGHT_API_TOKEN` or from the command in `HINDSIGHT_API_TOKEN_COMMAND`. The simplest setup is `export HINDSIGHT_API_TOKEN_COMMAND="python3 /path/to/repo/config/hindsight-token.py"` with `HINDSIGHT_COGNITO_DOMAIN` and `HINDSIGHT_COGNITO_CLIENT_ID` exported (see [`config/README.md`](../config/README.md)).

```bash
cd config
./setup-venv.sh
source venv/bin/activate
python apply.py personal
python apply.py shared
```

Expected: each command prints "Done!" after creating/updating the bank profile, directives, and mental models. See `config/banks/personal.py` and `config/banks/shared.py` for the bank definitions.

## Going public (optional)

To expose Hindsight on the public internet with TLS, set the following in `terraform.tfvars` and re-apply:

```hcl
public_endpoint  = true
hosted_zone_id   = "Z0123456789ABCDEF"      # aws route53 list-hosted-zones
hindsight_domain = "hindsight.example.com"
```

```bash
cd infra/hindsight
terraform plan -out=tfplan
terraform apply tfplan
```

Setting `public_endpoint = true` provisions:

- **ACM certificates**, DNS-validated automatically via Route 53 records in your hosted zone. ACM validation can take a few minutes — `terraform apply` waits for it.
- An **internet-facing ALB** in place of the internal one.
- The **Control Plane behind Cognito OIDC** at `cp.<hindsight_domain>`.
- The **API custom domain** at your `hindsight_domain`. The ALB rejects any API request without a valid Cognito JWT from the pool (401); only the OAuth discovery paths under `/.well-known/` are public. Requests with another Host header, or by bare IP, get a 404. See [ALB rules](architecture.md#alb-rules).

Related variables:

- `alb_ingress_cidrs` (default `["0.0.0.0/0"]`): CIDRs allowed on 443. Set it to `[]` to remove all inbound rules, for example to contain an incident.
- `my_ip`: when set, also opens port 80 (HTTP→HTTPS redirect) to that CIDR only.
- `cognito_allowed_client_ids` (default `[]`): extra app clients in the pool whose tokens the API accepts, besides the MCP client.

In public mode the `hindsight_api_url`, `control_plane_url`, `coding_agent_config`, and `opencode_mcp_config` outputs report the public HTTPS URLs instead of localhost, and `kubectl port-forward` is no longer required for normal use.

## Bring your own Cognito pool / IdP (optional)

To use an existing Cognito user pool instead of letting Terraform create one, set:

```hcl
create_identity_provider = false
cognito_user_pool_id     = "us-east-1_xxxxxxxxx"
cognito_domain_prefix    = "my-hindsight-pool"
# cognito_idp_name       = "MyCorpIdP"   # only if the pool already federates to a SAML/OIDC IdP
```

When `create_identity_provider = false`, Terraform references your pool by ID and does not manage it. If your existing pool federates to a SAML or OIDC IdP, set `cognito_idp_name` to the IdP's `provider_name` so the Cognito app clients list the IdP and users can sign in through it.

If you instead want Terraform to create the pool **and** attach your corporate IdP, leave `create_identity_provider = true` and use the `federation` variable — see [federation.md](federation.md).

## Upgrading an existing deployment

Applying this version to a deployment created by an earlier version of the sample:

- **AWS Load Balancer Controller** moves from Helm chart 1.8.4 (controller v2.8.3) to 1.17.1 (v2.17.1), which the ALB `jwt-validation` annotation requires. Helm never upgrades CRDs, so Terraform first applies the vendored CRDs (`lb-controller-crds/crds-1.17.1.yaml`) with `kubectl apply --server-side`, then upgrades the chart. The existing IRSA policy already covers v2.17.1.
- **Per-user API keys are removed.** The plan destroys the key rotation Lambda, the key-retrieval API Gateway at `auth.<hindsight_domain>`, the `hindsight/api-keys` Secrets Manager secret, the Lambda layer, and the Lambda's EKS access entry. The old seed secret version is dropped from state without being destroyed (`api-keys-retired.tf`). Follow the steps below. `~/.hindsight/token` is no longer used and can be deleted.
- Optionally set `coredns_addon_version` to pin the CoreDNS add-on. Left at `null` it tracks the EKS default, which can show up as a diff in later plans.

Upgrade steps:

1. **Before `terraform apply`, move clients to Cognito tokens.** Plugin users switch to `apiHeadersCommand` from the new `coding_agent_config` output and remove `apiToken` (see [Step 7](#step-7-connect-coding-agents)). Scripts switch to `HINDSIGHT_API_TOKEN_COMMAND` with `config/hindsight-token.py`. Remove any `export HINDSIGHT_API_TOKEN=$(cat ~/.hindsight/token)` line from shell profiles: the plugin reads `HINDSIGHT_API_TOKEN` as `apiToken`, which overrides `apiHeadersCommand` and causes 401s. A running agent service (for example `opencode serve`) keeps its old environment, so restart it from a fresh shell.
2. **Apply in a quiet window.** The apply replaces the ALB security group's inbound rules (block syntax becomes attribute syntax, with new descriptions). AWS removes and re-adds the 443 rule, which can briefly drop connections.
3. **After apply, remove the old key mount and secret.** The old `patch_api_envfrom` step added `envFrom: secretRef hindsight-api-keys` to the `hindsight-api` deployment with `kubectl patch`. Helm may keep that field. The secret was created by the rotation Lambda, not Terraform, so it survives the apply and still holds every user's old keys.

   ```bash
   kubectl get deploy hindsight-api -n hindsight -o jsonpath='{.spec.template.spec.containers[0].envFrom}'
   # if hindsight-api-keys is listed, note its index N (0-based) and remove it:
   kubectl patch deploy hindsight-api -n hindsight --type=json \
     -p '[{"op":"remove","path":"/spec/template/spec/containers/0/envFrom/N"}]'
   kubectl rollout status deploy/hindsight-api -n hindsight
   kubectl delete secret hindsight-api-keys -n hindsight
   ```

   Delete the secret only after the reference is gone. Otherwise new API pods fail with `CreateContainerConfigError`.
4. **Secret name reuse.** The `hindsight/api-keys` Secrets Manager secret is deleted with a 30-day recovery window, so the same name can't be reused for 30 days.

## Teardown

```bash
cd infra/hindsight
terraform destroy
```

Notes:
- The S3 bucket may need manual emptying if Hindsight stored files. Force-empty: `aws s3 rm s3://<bucket-name> --recursive`.
- If you used `create_identity_provider = false`, `terraform destroy` does NOT delete your pre-existing Cognito user pool (it's only referenced by ID, not managed). Delete it manually if no longer needed: `aws cognito-idp delete-user-pool --user-pool-id <pool-id>`. When Terraform created the pool (the default), `terraform destroy` removes it.
- Teardown automatically drains the shared ALB first (a destroy-time step deletes the ingresses and waits for the AWS Load Balancer Controller to remove the ALB before the controller itself is torn down). If that step is interrupted or times out, see "terraform destroy hangs on an ingress / orphaned ALB" below.

## Troubleshooting

### Pods stuck `Pending` longer than 5 minutes

Fargate scheduling is slow but not THAT slow. Run:

```bash
kubectl describe pod -n hindsight <pod-name>
```

Common causes:
- Subnet missing the required tag `kubernetes.io/role/elb=1` — Terraform tags the public subnets but if you've imported existing subnets, verify.
- Insufficient subnet IP capacity — each Fargate pod consumes one IP. Use larger subnets or add additional ones.
- Fargate profile selector mismatch — ensure the namespace `hindsight` is included in the `selectors` of the Fargate profile.

### OAuth "redirect_uri_mismatch" error

Confirm the callback URLs in the Cognito MCP app client match what your client uses. Default callback URLs supported by this sample:
- `http://localhost:19876/callback`
- `http://localhost:19876/mcp/oauth/callback`
- `http://localhost:8080/callback`

If your client uses a different port, add it to `aws_cognito_user_pool_client.hindsight_mcp.callback_urls` in `auth.tf` and re-apply.

OpenCode 2.x picks a random callback port unless `callbackPort` is set, which also produces this error (`redirect_mismatch`). The `opencode_mcp_config` output sets `"callbackPort": 19876`; add it to existing configs and re-run `opencode mcp auth`.

### OAuth "Issuer mismatch in authorization server metadata"

`opencode mcp auth` fails with `Issuer mismatch in authorization server metadata (RFC 8414 §3.3): expected "https://<hindsight_domain>/", received "https://cognito-idp.<region>.amazonaws.com/<pool-id>"`.

MCP clients that enforce RFC 8414 §3.3, including OpenCode 2.x, require the API to publish RFC 9728 protected resource metadata naming Cognito as the authorization server. The auth extension serves it at `/.well-known/oauth-protected-resource` and advertises it in the `WWW-Authenticate` header of every 401. Deployments created before this was added serve only the legacy `/.well-known/oauth-authorization-server` document, which strict clients reject. Re-apply Terraform and restart the API pods (see [AGENTS.md](../AGENTS.md#when-modifying-the-auth-extension)), then confirm:

```bash
curl -s https://<hindsight_domain>/.well-known/oauth-protected-resource
# {"resource":"https://<hindsight_domain>","authorization_servers":["https://cognito-idp.<region>.amazonaws.com/<pool-id>"],...}
```

### `bedrock:Rerank AccessDenied`

Bedrock Rerank uses a serverless model that enables on first invocation. If you see a persistent `AccessDenied` for `cohere.rerank-v3-5:0`, confirm your IAM role/IRSA policy grants `bedrock:Rerank` (the sample scopes this to `Resource: "*"`, which Rerank requires) and that the model is available in your region.

### Worker pod `CrashLoopBackOff`

Most often a `HINDSIGHT_API_PORT` collision. The Helm values explicitly set the worker's port to `8889` to avoid the K8s service-injection issue. If you've customized values, verify:

```bash
kubectl get deployment -n hindsight hindsight-worker -o yaml | grep HINDSIGHT_API_PORT
```
Should show `value: "8889"`.

### API requests return 401 from the ALB

In public mode the ALB rejects any API request without a valid Cognito JWT from the pool. Check that the client sends `Authorization: Bearer <JWT>`, that the token hasn't expired, and that it was issued by the deployment's user pool. If the ALB lets the request through but the API still returns 401, the token's app client isn't allow-listed: use the MCP client or add the client ID to `cognito_allowed_client_ids`.

### `terraform destroy` hangs on an ingress / orphaned ALB

The ingresses share one ALB via the ingress group, and the ALB's lifecycle is managed by the AWS Load Balancer Controller through a finalizer (`group.ingress.k8s.aws/hindsight`). If the controller stops reconciling during teardown (for example it loses leader election while its Fargate pods are being recycled), the ingresses get stuck `Terminating`, the finalizer is never cleared, and the ALB is orphaned. `terraform destroy` then fails with `Ingress (hindsight/...) still exists`.

The deployment includes an automatic destroy-time drain step (`null_resource.alb_drain`) that deletes the ingresses and waits for the ALB to be removed *before* the controller is torn down, which prevents this in the normal case. If you still hit a hang (interrupted destroy, controller already gone, etc.), recover manually:

```bash
# 1. Point kubectl at the cluster (if not already configured)
aws eks update-kubeconfig --name <project_name>-cluster --region <your-region> --profile <your-profile>

# 2. Delete the orphaned ALB directly (find its ARN first)
aws elbv2 describe-load-balancers --region <your-region> \
  --query "LoadBalancers[?contains(LoadBalancerName, 'k8s-hindsight')].LoadBalancerArn" --output text
aws elbv2 delete-load-balancer --region <your-region> --load-balancer-arn <arn>

# 3. Force-remove the stuck finalizers so the ingresses can delete
kubectl patch ingress <name> -n hindsight -p '{"metadata":{"finalizers":[]}}' --type=merge

# 4. Re-run terraform destroy
terraform destroy
```

If the EKS cluster itself is already gone but `kubernetes_*` resources remain in state, remove them from state so destroy can finish: `terraform state rm kubernetes_namespace.hindsight` (and any other unreachable `kubernetes_*` entries), then `terraform destroy` again.
