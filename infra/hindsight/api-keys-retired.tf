# Per-user API keys (rotation Lambda, key-retrieval API Gateway at
# auth.<hindsight_domain>, Secrets Manager secret) were removed: with
# public_endpoint the ALB requires a Cognito JWT on every request, so static
# per-user keys can no longer reach the API. Applying this version destroys
# those resources on existing deployments.
#
# The seed secret version is dropped from state without being destroyed.
removed {
  from = aws_secretsmanager_secret_version.hindsight_api_keys_initial

  lifecycle {
    destroy = false
  }
}
