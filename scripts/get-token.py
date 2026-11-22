#!/usr/bin/env python3
"""Signs you in to Keycloak (authorization code + PKCE, the same flow the Afya app uses) and prints an access token
for the Data API / FHIR gateway. Run it on YOUR LAPTOP: it opens your browser, you sign in (password + one-time code),
and the browser hands the code back to a tiny listener on localhost. Standard library only; the password never
passes through this script.

  TOKEN=$(python3 get-token.py --host 20.164.100.72 --cafile ca.crt)
  curl --cacert ca.crt -H "Authorization: Bearer $TOKEN" -H "X-Purpose-Of-Use: TREAT" \
       --data-urlencode "identifier=national-id|12345678" https://20.164.100.72:9443/fhir/Patient/_search

Only the token goes to stdout (messages go to stderr). The token lasts about 5 minutes: run it again for a fresh one.
The client's registered redirect addresses are http://localhost:3000/* (afya-app, the default), so port 3000 must be free.
"""
import argparse
import base64
import hashlib
import http.server
import json
import secrets
import ssl
import sys
import threading
import urllib.parse
import urllib.request
import webbrowser


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def pkce_pair():
    verifier = b64url(secrets.token_bytes(48))               # 64 characters, within RFC 7636's 43-128
    return verifier, b64url(hashlib.sha256(verifier.encode()).digest())


class Catcher(http.server.BaseHTTPRequestHandler):
    result: dict = {}
    done = threading.Event()

    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        if "code" in q or "error" in q:
            Catcher.result = {k: v[0] for k, v in q.items()}
            Catcher.done.set()
            body = b"Signed in. You can close this tab and go back to the terminal."
        else:
            body = b"Waiting for the sign-in to finish."
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):  # keep the codes out of any log
        pass


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default="20.164.100.72", help="server address (default 20.164.100.72)")
    ap.add_argument("--cafile", help="the server's CA certificate (certs/ca/ca.crt); without it TLS is NOT verified")
    ap.add_argument("--client", default="afya-app", help="Keycloak client (default afya-app)")
    ap.add_argument("--scope", default="openid user/*.rs", help='default "openid user/*.rs"; add hdw/*.read for datasets')
    ap.add_argument("--port", type=int, default=3000, help="local listener port; must match the client's redirect URIs")
    ap.add_argument("--timeout", type=int, default=300, help="seconds to wait for you to sign in")
    ap.add_argument("--no-browser", action="store_true", help="only print the sign-in link")
    ap.add_argument("--full", action="store_true", help="print the whole token response as JSON (includes refresh token)")
    a = ap.parse_args()

    ctx = ssl.create_default_context(cafile=a.cafile) if a.cafile else ssl._create_unverified_context()
    if not a.cafile:
        print("warning: no --cafile, so the server certificate is not verified", file=sys.stderr)
    base = f"https://{a.host}:8443/realms/hdw/protocol/openid-connect"
    redirect = f"http://localhost:{a.port}/callback"
    verifier, challenge = pkce_pair()
    state = secrets.token_urlsafe(16)

    try:
        server = http.server.HTTPServer(("127.0.0.1", a.port), Catcher)
    except OSError as e:
        print(f"cannot listen on localhost:{a.port} ({e}); free the port or pass --port", file=sys.stderr)
        return 2
    threading.Thread(target=server.serve_forever, daemon=True).start()

    url = base + "/auth?" + urllib.parse.urlencode({
        "response_type": "code", "client_id": a.client, "redirect_uri": redirect, "scope": a.scope,
        "state": state, "code_challenge": challenge, "code_challenge_method": "S256"})
    print("Sign in with this link (opening your browser):\n" + url, file=sys.stderr)
    if not a.no_browser:
        webbrowser.open(url)

    if not Catcher.done.wait(a.timeout):
        print("timed out waiting for the sign-in", file=sys.stderr)
        return 1
    server.shutdown()
    res = Catcher.result
    if "error" in res:
        print(f"sign-in refused: {res.get('error')} {res.get('error_description', '')}", file=sys.stderr)
        return 1
    if res.get("state") != state:
        print("state mismatch: ignoring the response", file=sys.stderr)
        return 1

    data = urllib.parse.urlencode({
        "grant_type": "authorization_code", "code": res["code"], "redirect_uri": redirect,
        "client_id": a.client, "code_verifier": verifier}).encode()
    try:
        with urllib.request.urlopen(urllib.request.Request(base + "/token", data=data), context=ctx, timeout=30) as r:
            tok = json.load(r)
    except urllib.error.HTTPError as e:
        print(f"token request failed: HTTP {e.code} {e.read().decode(errors='replace')[:300]}", file=sys.stderr)
        return 1
    print(f"ok: access token valid for {tok.get('expires_in', '?')} seconds", file=sys.stderr)
    print(json.dumps(tok) if a.full else tok["access_token"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
