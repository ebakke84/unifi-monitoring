#!/usr/bin/env python3
"""
unifimon_auth.py - innlogging med skjema for samlesiden (erstatter basic auth-popup).

Kjører bak nginx (auth_request) som en liten tjeneste på 127.0.0.1, kun Python-standardbibliotek.

  serve        start tjenesten (brukes av systemd: unifimon-auth.service)
  hash         les et passord fra stdin, skriv en scrypt-hash (for brukerfilen)

Endepunkter (nginx videresender hit):
  GET  /auth     204 = gyldig økt, 401 = ikke innlogget  (nginx auth_request)
  GET  /login    innloggingsskjema
  POST /login    sjekk brukernavn/passord, sett økt-cookie, send til /
  GET  /logout   slett økt-cookie

Sikkerhet:
  * passord lagres som scrypt (n=2^14, r=8, p=1) med tilfeldig salt
  * økten er en HMAC-SHA256-signert cookie (HttpOnly, SameSite=Strict, Secure ved HTTPS)
    med utløp; den inneholder et fingeravtrykk av passord-hashen, så et nytt passord
    logger ut brukerens gamle økter. Ny hemmelig nøkkel logger ut alle.
  * maks 5 feilede forsøk per IP per 5 minutter
  * brukerfil og nøkkel leses fra systemd-credentials ($CREDENTIALS_DIRECTORY)

Miljø: LISTEN=127.0.0.1:8099  SESSION_DAYS=30  COOKIE_SECURE=0|1  TITLE="UniFi NOC"
"""
import base64, hashlib, hmac, html, http.server, json, os, secrets, sys, threading, time, urllib.parse

COOKIE = "unifimon_session"
SCRYPT = dict(n=2 ** 14, r=8, p=1, dklen=32)
MAX_FAILS, FAIL_WINDOW = 5, 300


def b64e(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def b64d(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def make_hash(pw):
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(pw.encode(), salt=salt, **SCRYPT)
    return f"scrypt${SCRYPT['n']}${SCRYPT['r']}${SCRYPT['p']}${b64e(salt)}${b64e(dk)}"


def check_hash(pw, stored):
    try:
        kind, n, r, p, salt, dk = stored.split("$")
        if kind != "scrypt":
            return False
        got = hashlib.scrypt(pw.encode(), salt=b64d(salt), n=int(n), r=int(r), p=int(p), dklen=len(b64d(dk)))
        return hmac.compare_digest(got, b64d(dk))
    except (ValueError, TypeError):
        return False


def cred_path(name, fallback):
    d = os.environ.get("CREDENTIALS_DIRECTORY")
    return os.path.join(d, name) if d else fallback


def load_users():
    users = {}
    with open(cred_path("users", "/etc/unifimon/web-users"), encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and ":" in line:
                u, h = line.split(":", 1)
                users[u] = h
    return users


def load_secret():
    with open(cred_path("secret", "/etc/unifimon/web-secret"), "rb") as f:
        key = f.read().strip()
    if len(key) < 32:
        sys.exit("web-secret er for kort")
    return key


LOGIN_HTML = """<!DOCTYPE html><html lang="no"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Logg inn - {title}</title>
<style>
:root{{--bg:#0b0c0e;--card:#1b1c20;--line:#2a2c32;--fg:#eceef1;--mut:#8d929b;--blue:#006fff;--crit:#f04438}}
*{{box-sizing:border-box}}html,body{{height:100%}}
body{{margin:0;display:grid;place-items:center;background:var(--bg);color:var(--fg);
font:16px/1.45 Inter,"SF Pro Display",-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;-webkit-font-smoothing:antialiased}}
form{{width:min(380px,92vw);background:var(--card);border:1px solid var(--line);border-radius:14px;padding:28px 28px 24px}}
.top{{display:flex;align-items:center;gap:12px;margin-bottom:22px}}
.mark{{width:42px;height:42px;border-radius:11px;background:var(--blue);display:grid;place-items:center;flex:none}}
.mark svg{{width:24px;height:24px}}
h1{{font-size:19px;margin:0;font-weight:600}}.sub{{color:var(--mut);font-size:13px}}
label{{display:block;font-size:13px;color:var(--mut);margin:14px 0 6px}}
input{{width:100%;padding:11px 12px;border-radius:9px;border:1px solid var(--line);background:#121316;color:var(--fg);font:inherit}}
input:focus{{outline:none;border-color:var(--blue);box-shadow:0 0 0 3px rgba(0,111,255,.25)}}
button{{width:100%;margin-top:22px;padding:11px;border:0;border-radius:9px;background:var(--blue);color:#fff;font:inherit;font-weight:600;cursor:pointer}}
button:hover{{filter:brightness(1.1)}}
.err{{margin:-6px 0 6px;padding:10px 12px;border-radius:9px;background:rgba(240,68,56,.15);color:var(--crit);font-size:14px}}
.foot{{margin-top:16px;color:var(--mut);font-size:12px;text-align:center}}
</style></head><body>
<form method="post" action="/login" autocomplete="on">
<div class="top"><div class="mark"><svg viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round"><path d="M2 9a15 15 0 0 1 20 0"/><path d="M5.5 12.5a10 10 0 0 1 13 0"/><path d="M9 16a5 5 0 0 1 6 0"/><circle cx="12" cy="19.5" r="1.2" fill="#fff" stroke="none"/></svg></div>
<div><h1>{title}</h1><div class="sub">Logg inn for å se enhetsstatus</div></div></div>
{error}
<label for="u">Brukernavn</label><input id="u" name="username" autocomplete="username" required autofocus value="{user}">
<label for="p">Passord</label><input id="p" name="password" type="password" autocomplete="current-password" required>
<button type="submit">Logg inn</button>
<div class="foot">Du forblir innlogget i {days} dager på denne enheten.</div>
</form></body></html>"""

HEADERS = {
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; img-src data:; form-action 'self'; "
                               "base-uri 'none'; frame-ancestors 'none'",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "Cache-Control": "no-store",
}


class App:
    def __init__(self):
        self.users = load_users()
        self.key = load_secret()
        self.days = int(os.environ.get("SESSION_DAYS", "30"))
        self.secure = os.environ.get("COOKIE_SECURE", "0") == "1"
        self.title = os.environ.get("TITLE", "UniFi NOC")
        self.fails = {}
        self.lock = threading.Lock()

    def fp(self, user):  # passordbytte = ny fingeravtrykk = gamle økter ugyldige
        return hashlib.sha256(self.users.get(user, "").encode()).hexdigest()[:16]

    def token(self, user):
        payload = b64e(json.dumps({"u": user, "exp": int(time.time()) + self.days * 86400,
                                   "fp": self.fp(user)}, separators=(",", ":")).encode())
        sig = b64e(hmac.new(self.key, payload.encode(), hashlib.sha256).digest())
        return f"{payload}.{sig}"

    def valid(self, tok):
        try:
            payload, sig = tok.split(".", 1)
            want = b64e(hmac.new(self.key, payload.encode(), hashlib.sha256).digest())
            if not hmac.compare_digest(sig, want):
                return None
            d = json.loads(b64d(payload))
            if d["exp"] < time.time() or d["u"] not in self.users or d["fp"] != self.fp(d["u"]):
                return None
            return d["u"]
        except (ValueError, KeyError, TypeError):
            return None

    def blocked(self, ip):
        with self.lock:
            now = time.time()
            self.fails[ip] = [t for t in self.fails.get(ip, []) if now - t < FAIL_WINDOW]
            return len(self.fails[ip]) >= MAX_FAILS

    def failed(self, ip):
        with self.lock:
            self.fails.setdefault(ip, []).append(time.time())


APP = None


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "unifimon-auth"
    sys_version = ""

    def log_message(self, fmt, *args):  # bare innlogginger logges (se under)
        pass

    def ip(self):
        return self.headers.get("X-Real-IP") or self.client_address[0]

    def cookie(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == COOKIE:
                return v
        return ""

    def send(self, code, body=b"", ctype="text/html; charset=utf-8", extra=None):
        self.send_response(code)
        for k, v in {**HEADERS, **(extra or {})}.items():
            self.send_header(k, v)
        if body:
            self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def page(self, code=200, error="", user=""):
        err = f'<div class="err">{html.escape(error)}</div>' if error else ""
        body = LOGIN_HTML.format(title=html.escape(APP.title), error=err, user=html.escape(user), days=APP.days)
        self.send(code, body.encode())

    def set_cookie(self, value, max_age):
        flags = f"Path=/; HttpOnly; SameSite=Strict; Max-Age={max_age}" + ("; Secure" if APP.secure else "")
        return {"Set-Cookie": f"{COOKIE}={value}; {flags}"}

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/auth":
            return self.send(204 if APP.valid(self.cookie()) else 401)
        if path == "/login":
            if APP.valid(self.cookie()):
                return self.send(302, extra={"Location": "/"})
            return self.page()
        if path == "/logout":
            return self.send(302, extra={"Location": "/login", **self.set_cookie("", 0)})
        self.send(404)

    do_HEAD = do_GET

    def do_POST(self):
        if urllib.parse.urlsplit(self.path).path != "/login":
            return self.send(405)
        n = int(self.headers.get("Content-Length") or 0)
        if n > 4096:
            return self.send(413)
        form = urllib.parse.parse_qs(self.rfile.read(n).decode("utf-8", "replace"))
        user = (form.get("username") or [""])[0].strip()
        pw = (form.get("password") or [""])[0]
        ip = self.ip()
        if APP.blocked(ip):
            print(f"login blocked ip={ip} user={user!r}", file=sys.stderr, flush=True)
            return self.page(429, "For mange forsøk. Vent noen minutter og prøv igjen.", user)
        stored = APP.users.get(user)
        ok = check_hash(pw, stored) if stored else check_hash(pw, make_hash("x")) and False  # lik tidsbruk
        if not ok:
            APP.failed(ip)
            print(f"login failed ip={ip} user={user!r}", file=sys.stderr, flush=True)
            return self.page(401, "Feil brukernavn eller passord.", user)
        print(f"login ok ip={ip} user={user!r}", file=sys.stderr, flush=True)
        self.send(302, extra={"Location": "/", **self.set_cookie(APP.token(user), APP.days * 86400)})


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "hash":
        pw = sys.stdin.readline().rstrip("\r\n")
        if len(pw) < 8:
            sys.exit("passordet må ha minst 8 tegn")
        print(make_hash(pw))
        return
    if cmd == "serve":
        global APP
        APP = App()
        host, _, port = os.environ.get("LISTEN", "127.0.0.1:8099").rpartition(":")
        srv = http.server.ThreadingHTTPServer((host or "127.0.0.1", int(port)), Handler)
        srv.daemon_threads = True
        print(f"unifimon-auth lytter på {host}:{port}, {len(APP.users)} bruker(e)", file=sys.stderr, flush=True)
        srv.serve_forever()
        return
    sys.exit(__doc__)


if __name__ == "__main__":
    main()
