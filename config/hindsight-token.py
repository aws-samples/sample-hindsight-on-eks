#!/usr/bin/env python3
"""Print a Cognito access token for Hindsight, refreshing it silently.

The public Hindsight endpoint only accepts a Cognito JWT from the deployment's
user pool. This helper gets one with the MCP app client's PKCE flow (no client
secret) and caches the tokens in ~/.hindsight/cognito-tokens.json (mode 0600).

Usage:
    hindsight-token.py login   # opens a browser once; caches access + refresh tokens
    hindsight-token.py         # prints a valid access token (refreshes if needed)

The default mode never opens a browser, so it is safe to call from
non-interactive tools such as the coding-agents plugin's apiHeadersCommand.
When the refresh token has expired too, it exits 1 and asks you to run `login`.

Required environment variables (values from `terraform output` in infra/hindsight):
    HINDSIGHT_COGNITO_DOMAIN     - cognito_hosted_ui_domain
    HINDSIGHT_COGNITO_CLIENT_ID  - mcp_client_id

Optional:
    HINDSIGHT_AUTH_CALLBACK_PORT - defaults to 19876 (must be in the client's callback URLs)
    HINDSIGHT_TOKEN_CACHE        - defaults to ~/.hindsight/cognito-tokens.json
"""

import base64
import hashlib
import http.server
import json
import os
import secrets
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser

COGNITO_DOMAIN = os.environ.get("HINDSIGHT_COGNITO_DOMAIN", "")
CLIENT_ID = os.environ.get("HINDSIGHT_COGNITO_CLIENT_ID", "")
CALLBACK_PORT_RAW = os.environ.get("HINDSIGHT_AUTH_CALLBACK_PORT", "19876")
CACHE_FILE = os.path.expanduser(os.environ.get("HINDSIGHT_TOKEN_CACHE", "~/.hindsight/cognito-tokens.json"))
SCOPES = "openid email profile"
REFRESH_MARGIN = 300  # refresh when fewer than this many seconds remain


def fail(msg):
    print(f"hindsight-token: {msg}", file=sys.stderr)
    sys.exit(1)


def check_env():
    missing = [n for n, v in (("HINDSIGHT_COGNITO_DOMAIN", COGNITO_DOMAIN), ("HINDSIGHT_COGNITO_CLIENT_ID", CLIENT_ID)) if not v]
    if missing:
        fail(f"{', '.join(missing)} not set (see `terraform output` in infra/hindsight)")
    try:
        return int(CALLBACK_PORT_RAW)
    except ValueError:
        fail(f"HINDSIGHT_AUTH_CALLBACK_PORT must be an integer (got {CALLBACK_PORT_RAW!r})")


def jwt_exp(token):
    """Return the exp claim of a JWT without verifying it (the server verifies)."""
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        return int(json.loads(base64.urlsafe_b64decode(payload))["exp"])
    except (IndexError, KeyError, ValueError):
        return 0


def load_cache():
    try:
        with open(CACHE_FILE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_cache(cache):
    # A unique temp file per write: the plugin may run this concurrently, and
    # two refreshes sharing one temp name would race on os.replace.
    directory = os.path.dirname(CACHE_FILE)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".cognito-tokens-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(cache, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, CACHE_FILE)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def token_request(fields):
    """POST to the Cognito token endpoint; return the JSON response or raise HTTPError."""
    url = f"https://{COGNITO_DOMAIN}/oauth2/token"
    if urllib.parse.urlparse(url).scheme != "https":
        fail(f"refusing non-HTTPS token URL: {url}")
    req = urllib.request.Request(
        url,
        data=urllib.parse.urlencode({"client_id": CLIENT_ID, **fields}).encode(),
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:  # nosec B310 (HTTPS enforced above)
        return json.loads(resp.read())


def refresh(cache):
    """Use the cached refresh token; return an updated cache or None if it's no longer valid."""
    rt = cache.get("refresh_token")
    if not rt:
        return None
    try:
        tokens = token_request({"grant_type": "refresh_token", "refresh_token": rt})
    except urllib.error.HTTPError as e:
        if e.code in (400, 401):  # invalid_grant: expired or revoked
            return None
        fail(f"token refresh failed: {e.code} {e.read().decode()[:300]}")
    except urllib.error.URLError as e:
        fail(f"token refresh failed: {e.reason}")
    # Cognito does not return a new refresh token on refresh; keep the old one.
    return {**cache, "access_token": tokens["access_token"], "id_token": tokens.get("id_token", "")}


def current_token():
    """Print-mode: return a valid access token without user interaction."""
    check_env()
    cache = load_cache()
    at = cache.get("access_token", "")
    if at and jwt_exp(at) - time.time() > REFRESH_MARGIN:
        return at
    cache = refresh(cache)
    if not cache:
        fail("not signed in or session expired; run: hindsight-token.py login")
    save_cache(cache)
    return cache["access_token"]


def _callback_server(port, expected_state, result):
    class Handler(http.server.BaseHTTPRequestHandler):
        # Bound reads so an empty browser preconnect socket can't block forever.
        timeout = 5

        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/callback":  # preconnects, favicon, ...
                self.send_response(204)
                self.end_headers()
                return
            params = urllib.parse.parse_qs(parsed.query)
            if params.get("state", [None])[0] != expected_state:
                result["error"] = "state mismatch"
            elif "error" in params:
                result["error"] = params["error"][0]
            else:
                result["code"] = params.get("code", [None])[0]
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.end_headers()
            ok = b"<h2>Signed in to Hindsight.</h2><p>You can close this tab.</p>"
            self.wfile.write(ok if result.get("code") else b"<h2>Sign-in failed.</h2>")

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", port), Handler)
    server.timeout = 5
    return server


def login():
    port = check_env()
    redirect_uri = f"http://localhost:{port}/callback"
    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(16)
    result = {}
    server = _callback_server(port, state, result)
    query = urllib.parse.urlencode({
        "response_type": "code", "client_id": CLIENT_ID, "redirect_uri": redirect_uri,
        "scope": SCOPES, "state": state, "code_challenge": challenge, "code_challenge_method": "S256",
    })
    print("Opening browser to sign in...", file=sys.stderr)
    webbrowser.open(f"https://{COGNITO_DOMAIN}/oauth2/authorize?{query}")
    deadline = time.monotonic() + 120
    try:
        while not result:
            if time.monotonic() >= deadline:
                fail("timed out waiting for the browser callback")
            server.handle_request()
    finally:
        server.server_close()
    if result.get("error"):
        fail(f"sign-in failed: {result['error']}")
    try:
        tokens = token_request({
            "grant_type": "authorization_code", "code": result["code"],
            "redirect_uri": redirect_uri, "code_verifier": verifier,
        })
    except urllib.error.HTTPError as e:
        fail(f"token exchange failed: {e.code} {e.read().decode()[:300]}")
    save_cache({k: tokens.get(k, "") for k in ("access_token", "id_token", "refresh_token")})
    print(f"Signed in. Tokens cached in {CACHE_FILE}", file=sys.stderr)


def main():
    args = sys.argv[1:]
    if args == ["login"]:
        login()
    elif not args:
        print(current_token())
    else:
        fail("usage: hindsight-token.py [login]")


if __name__ == "__main__":
    main()
