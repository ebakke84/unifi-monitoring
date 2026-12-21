#!/usr/bin/env python3
"""
check_unifi_devices.py - UniFi device up/down check for Opsview (Nagios plugin).

Target: UniFi OS Server (self-hosted) / UniFi OS consoles.
Auth:   local-only admin (View Only on Network) via username/password.
API:    classic Network API (/proxy/network/api/...), Python stdlib only.

Opsview Secure Args (stdin):
  Run with NO command-line arguments and the plugin reads ONE line of JSON from stdin,
  {"cmd": ["-H", "...", "-u", "...", "-p", "...", ...]}, and uses "cmd" as its arguments.
  Import the plugin with Execution Style "Secure Args" and pass the password with -p from
  an encrypted variable argument - it then never appears in the process list or on disk.
  Manual test:  ./check_unifi_devices.py <<< $(ov_cmd_split -H host:11443 -u user -p pass -s all)

Password sources, in order:
  1. -p / --password VALUE         (only with Secure Args/stdin - on a real command line it is visible in ps)
  2. -P / --password-file FILE     (first line; chmod 600) - for cron
  3. env var UNIFI_PASSWORD        (or the name given with --password-env)
  4. interactive prompt            (only when run by hand in a terminal)

Examples
  Opsview/Nagios, one site (site description as shown in the UI):
    UNIFI_PASSWORD=xxx check_unifi_devices.py -H unifi.example.net:11443 -u svc-monitoring -s "Oslo HQ"
  All sites in one check:
    ... -s all
  List sites (name/description) to find what to put in -s:
    ... --list-sites
  Ignore devices that are offline on purpose (naming standard):
    ... -s all --ignore '^(STAGED|SPARE|DECOM|RMA)-'

Device states (classic API):
  1 connected -> OK
  4 upgrading, 5 provisioning, 7 adopting, 2 pending adoption, 6 heartbeat missed -> WARNING
  0 disconnected, 9 adoption failed, 10 isolated, other -> offline:
      offline for less than --fresh minutes (default 30) -> CRITICAL  ("new")
      offline longer                                     -> WARNING   ("known")
  "Offline for" = the longer of (a) now - last_seen from the controller and (b) how long this
  check has seen the device offline (remembered in --state-dir, default /var/tmp). (b) covers
  devices without last_seen and ADOPTION_FAILED/ISOLATED devices that still talk to the controller.
  Opsview only notifies on state changes. Because known outages drop back to WARNING,
  a new outage anywhere flips the check to CRITICAL again and triggers a new notification.
  --fresh 0 disables this (every offline device stays CRITICAL).
Disabled devices are skipped.

Exit codes (Nagios): 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN.
"""
import argparse, datetime, html, http.cookiejar, json, os, re, ssl, sys, time, urllib.error, urllib.request

STATE_NAMES = {
    0: "DISCONNECTED", 1: "CONNECTED", 2: "PENDING_ADOPTION", 4: "UPGRADING",
    5: "PROVISIONING", 6: "HEARTBEAT_MISSED", 7: "ADOPTING", 9: "ADOPTION_FAILED",
    10: "ISOLATED", 11: "RF_SCANNING",
}
OK_STATES = {1}
WARN_STATES = {2, 4, 5, 6, 7, 11}
TYPE_NAMES = {"uap": "AP", "usw": "Switch", "ugw": "Gateway", "udm": "Gateway",
              "uxg": "Gateway", "ubb": "Bridge", "uck": "CloudKey"}


HTML_CSS = """
:root{--bg:#0b0c0e;--card:#1b1c20;--fg:#eceef1;--mut:#8d929b;--line:#2a2c32;--blue:#006fff;
--ok:#2fbf71;--okb:rgba(47,191,113,.13);--warn:#f5a524;--warnb:rgba(245,165,36,.13);
--crit:#f04438;--critb:rgba(240,68,56,.15);--unk:#8d929b;--unkb:rgba(141,146,155,.15)}
*{box-sizing:border-box}body{margin:0;font:14px/1.45 Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;background:var(--bg);color:var(--fg)}
main{max-width:1200px;margin:0 auto;padding:20px}
.top{display:flex;align-items:center;gap:12px;margin-bottom:16px}
.mark{width:38px;height:38px;border-radius:10px;background:var(--blue);display:grid;place-items:center;flex:none}.mark svg{width:22px;height:22px}
h1{font-size:20px;margin:0 0 2px;font-weight:600}.sub{color:var(--mut);font-size:13px}
.banner{border-radius:10px;padding:14px 16px;margin-bottom:16px;font-weight:600}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:10px;margin-bottom:18px}
.tile{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:10px 12px}
.tile b{display:block;font-size:22px;font-variant-numeric:tabular-nums}.tile span{color:var(--mut);font-size:12px}
.site{background:var(--card);border:1px solid var(--line);border-radius:10px;margin-bottom:10px;overflow:hidden}
.site h2{font-size:15px;margin:0;padding:10px 14px;display:flex;gap:10px;align-items:center;border-bottom:1px solid var(--line)}
.site h2 .cnt{margin-left:auto;color:var(--mut);font-weight:400;font-variant-numeric:tabular-nums}
table{width:100%;border-collapse:collapse;table-layout:fixed}th:nth-child(1){width:100px}th:nth-child(3){width:20%}th:nth-child(4){width:16%}th:nth-child(5){width:17%}th:nth-child(6){width:70px}td{overflow-wrap:anywhere}td,th{padding:6px 14px;text-align:left;border-bottom:1px solid var(--line);font-size:13px}
th{color:var(--mut);font-weight:500}tr:last-child td{border-bottom:0}td.num{font-variant-numeric:tabular-nums;white-space:nowrap}
.b{display:inline-block;white-space:nowrap;border-radius:999px;padding:1px 9px;font-size:12px;font-weight:700}
.CRITICAL,.NEW{color:var(--crit);background:var(--critb)}.WARNING,.KNOWN,.WARN{color:var(--warn);background:var(--warnb)}
.OK{color:var(--ok);background:var(--okb)}.UNKNOWN{color:var(--unk);background:var(--unkb)}
details{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:10px 14px}
summary{cursor:pointer;color:var(--mut)}.okl{columns:3 220px;margin:8px 0 0;padding:0;list-style:none}.okl li{padding:2px 0}
#stale{display:none}footer{color:var(--mut);font-size:12px;margin-top:18px}
"""
LOGO = ('<div class="mark"><svg viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round">'
        '<path d="M2 9a15 15 0 0 1 20 0"/><path d="M5.5 12.5a10 10 0 0 1 13 0"/><path d="M9 16a5 5 0 0 1 6 0"/>'
        '<circle cx="12" cy="19.5" r="1.2" fill="#fff" stroke="none"/></svg></div>')


def render_html(path, title, host, status, headline, generated, sites=None, counts=None, error=None, refresh=60):
    """Write a self-contained status page atomically. sites: list of dicts (see main)."""
    e = html.escape
    ts = datetime.datetime.fromtimestamp(generated).strftime("%Y-%m-%d %H:%M:%S")
    out = [f'<!DOCTYPE html><html lang="no"><head><meta charset="utf-8">'
           f'<meta name="viewport" content="width=device-width,initial-scale=1">'
           f'<meta http-equiv="refresh" content="{refresh}"><title>{e(status)} - {e(title)}</title>'
           f'<style>{HTML_CSS}</style></head><body><main>'
           f'<div class="top">{LOGO}<div><h1>{e(title)}</h1>'
           f'<div class="sub">Controller {e(host)} &middot; oppdatert {ts}</div></div></div>'
           f'<div id="stale" class="banner UNKNOWN">Siden er ikke oppdatert på over {3 * refresh // 60} min '
           f'- sjekken kjører ikke eller kan ikke skrive filen.</div>'
           f'<div class="banner {e(status)}">{e(headline)}</div>']
    if error:
        out.append(f'<div class="site"><table><tr><td>{e(error)}</td></tr></table></div>')
    if counts:
        out.append('<div class="tiles">' + "".join(
            f'<div class="tile"><b>{v}</b><span>{e(k)}</span></div>' for k, v in counts) + '</div>')
    ok_sites = []
    for st in sites or []:
        if st["status"] == "OK":
            ok_sites.append(st)
            continue
        out.append(f'<div class="site"><h2><span class="b {st["status"]}">{st["status"]}</span>{e(st["name"])}'
                   f'<span class="cnt">{st["online"]}/{st["total"]} online</span></h2><table>'
                   '<tr><th></th><th>Enhet</th><th>Type / modell</th><th>IP</th><th>Tilstand</th><th>Nede</th></tr>')
        for d in st["devices"]:
            out.append(f'<tr><td><span class="b {d["cat"]}">{d["cat"]}</span></td><td>{e(d["name"])}</td>'
                       f'<td>{e(d["type"])} {e(d["model"])}</td><td class="num">{e(d["ip"])}</td>'
                       f'<td>{e(d["state"])}</td><td class="num">{e(d["down"])}</td></tr>')
        out.append('</table></div>')
    if ok_sites:
        out.append(f'<details><summary>{len(ok_sites)} site(r) OK - '
                   f'{sum(s["online"] for s in ok_sites)} enheter online</summary><ul class="okl">'
                   + "".join(f'<li><span class="b OK">OK</span> {e(s["name"])} '
                             f'<span style="color:var(--mut)">{s["online"]}/{s["total"]}</span></li>' for s in ok_sites)
                   + '</ul></details>')
    out.append(f'<footer>check_unifi_devices.py &middot; laster inn på nytt hvert {refresh}. sekund</footer></main>'
               f'<script>if(Date.now()/1000-{int(generated)}>{3 * refresh})'
               f'document.getElementById("stale").style.display="block";</script></body></html>')
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("".join(out))
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


class UniFi:
    def __init__(self, host, insecure, timeout):
        self.base = f"https://{host}"
        self.timeout = timeout
        ctx = ssl._create_unverified_context() if insecure else ssl.create_default_context()
        self.opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),  # never route monitoring via env proxies
            urllib.request.HTTPSHandler(context=ctx),
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()),
        )
        self.csrf = None

    def _req(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if self.csrf:
            req.add_header("X-CSRF-Token", self.csrf)
        with self.opener.open(req, timeout=self.timeout) as r:
            tok = r.headers.get("X-Updated-CSRF-Token") or r.headers.get("X-CSRF-Token")
            if tok:
                self.csrf = tok
            raw = r.read()
        return json.loads(raw) if raw else {}

    def login(self, user, pw):
        try:
            self._req("POST", "/api/auth/login",
                      {"username": user, "password": pw, "rememberMe": False})
        except urllib.error.HTTPError as e:
            if e.code in (400, 401, 403):
                raise RuntimeError(f"login failed for '{user}' (HTTP {e.code})")
            if e.code == 429:
                raise RuntimeError("login rate-limited by controller (HTTP 429) - poll less often")
            raise

    def logout(self):
        try:
            self._req("POST", "/api/auth/logout", {})
        except Exception:
            pass  # best effort; avoids piling up sessions

    def get(self, path):
        j = self._req("GET", "/proxy/network" + path)
        meta = j.get("meta", {})
        if meta.get("rc") not in (None, "ok"):
            raise RuntimeError(f"{path}: {meta.get('msg', meta)}")
        return j.get("data", [])


def secure_args():
    """Opsview Secure Args: no argv -> read one JSON line {"cmd": [...]} from stdin.
    Returns (args, from_stdin). With argv present, argv is used unchanged (cron, terminal)."""
    if len(sys.argv) > 1 or sys.stdin is None or sys.stdin.isatty():
        return sys.argv[1:], False
    line = sys.stdin.readline()
    if not line.strip():
        return [], False  # nothing on stdin: argparse reports the missing arguments
    try:
        cmd = json.loads(line)["cmd"]
        if not isinstance(cmd, list) or not all(isinstance(x, str) for x in cmd):
            raise ValueError("'cmd' is not a list of strings")
    except (ValueError, KeyError, TypeError) as e:
        print(f"UNKNOWN - could not parse secure args from stdin: {e}")
        sys.exit(3)
    return cmd, True


def main():
    class Parser(argparse.ArgumentParser):
        def error(self, message):  # bad arguments = UNKNOWN (3), not CRITICAL (2)
            print(f"UNKNOWN - {message} (try -h)")
            sys.exit(3)

    p = Parser(description="UniFi device up/down check (Opsview/Nagios)")
    p.add_argument("-H", "--host", required=True, help="host[:port], UniFi OS Server default port 11443")
    p.add_argument("-u", "--user", required=True, help="local admin username")
    p.add_argument("-p", "--password", help="password - use only via Opsview Secure Args (stdin)")
    p.add_argument("--password-env", default="UNIFI_PASSWORD", help="env var holding the password")
    p.add_argument("-P", "--password-file", help="file with the password on line 1 (chmod 600)")
    p.add_argument("-s", "--site", default="all", help="site description, site name/id, or 'all'")
    p.add_argument("--ignore", help="regex on device name to skip (lab/spare gear)")
    p.add_argument("--insecure", action="store_true", help="skip TLS verification (self-signed cert)")
    p.add_argument("--timeout", type=int, default=15)
    p.add_argument("--state-dir", default="/var/tmp",
                   help="where to remember when devices went offline (default /var/tmp)")
    p.add_argument("--debug", action="store_true", help="print raw data for every device that is not online")
    p.add_argument("--fresh", type=int, default=30, metavar="MIN",
                   help="offline < MIN minutes = CRITICAL (new), older = WARNING (known); 0 = always CRITICAL")
    p.add_argument("--list-sites", action="store_true", help="print sites and exit")
    p.add_argument("--html", metavar="FILE", help="also write a status page (HTML) to FILE on every run")
    p.add_argument("--html-title", default="UniFi enhetsstatus", help="title on the HTML page / name in JSON")
    p.add_argument("--json", metavar="FILE", help="also write status as JSON to FILE (for unifi-dashboard.html)")
    p.add_argument("-v", "--verbose", action="store_true", help="with -s all: list every site, not only failing ones")
    p.add_argument("--site-perf", action="store_true", help="with -s all: add per-site perfdata (Nagios long-output perf)")
    argv, from_stdin = secure_args()
    a = p.parse_args(argv)
    if a.password and not from_stdin:
        print("warning: --password on the command line is visible in the process list; "
              "use --password-file, or Opsview Secure Args", file=sys.stderr)

    def write_html(stats=None, events=None, **kw):
        """publish status page (--html) and/or JSON for the combined dashboard (--json)"""
        gen = time.time()
        if a.html:
            try:
                render_html(a.html, a.html_title, a.host, generated=gen, **kw)
            except OSError as e:
                print(f"(could not write HTML {a.html}: {e})", file=sys.stderr)
        if a.json:
            doc = {"version": 1, "name": a.html_title, "host": a.host, "generated": int(gen),
                   "fresh_min": a.fresh, "status": kw.get("status"), "headline": kw.get("headline"),
                   "error": kw.get("error"), "stats": stats or {}, "sites": kw.get("sites") or [],
                   "events": list(reversed((events or [])[-100:]))}  # newest first
            try:
                tmp = f"{a.json}.tmp{os.getpid()}"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(doc, f, ensure_ascii=False)
                os.chmod(tmp, 0o644)
                os.replace(tmp, a.json)
            except OSError as e:
                print(f"(could not write JSON {a.json}: {e})", file=sys.stderr)

    def fail(msg):
        print(f"UNKNOWN - {msg}")
        write_html(status="UNKNOWN", headline=f"UNKNOWN - {msg}",
                   error="Sjekken fikk ikke data fra controlleren. Status for enhetene er ukjent.")
        sys.exit(3)

    pw = a.password or None
    if not pw and a.password_file:
        try:
            with open(a.password_file, encoding="utf-8") as f:
                pw = f.readline().rstrip("\r\n")
        except OSError as e:
            fail(f"cannot read password file: {e}")
    if not pw:
        pw = os.environ.get(a.password_env)
    if not pw and sys.stdin.isatty():
        import getpass  # interactive testing only
        pw = getpass.getpass(f"Password for {a.user}: ")
    if not pw:
        fail(f"no password: use --password-file or set env var {a.password_env}")

    u = UniFi(a.host, a.insecure, a.timeout)
    rows = []  # (site_desc, name, type, model, ip, state_code, last_seen, mac)
    try:
        u.login(a.user, pw)
        try:
            sites = u.get("/api/self/sites")
            if a.list_sites:
                for s in sites:
                    print(f"{s.get('name'):<12} {s.get('desc')}")
                sys.exit(0)
            if a.site != "all":
                sites = [s for s in sites if a.site in (s.get("desc"), s.get("name"), s.get("_id"))]
                if not sites:
                    raise RuntimeError(f"site '{a.site}' not found or no access for '{a.user}' (try --list-sites)")
            ign = re.compile(a.ignore, re.I) if a.ignore else None
            site_names = [x.get("desc") or x["name"] for x in sites]
            for s in sites:
                for d in u.get(f"/api/s/{s['name']}/stat/device"):
                    if d.get("disabled"):
                        continue
                    name = d.get("name") or d.get("mac", "?")
                    if ign and ign.search(name):
                        continue
                    rows.append((s.get("desc") or s["name"], name,
                                 TYPE_NAMES.get(d.get("type"), d.get("type", "?")),
                                 d.get("model", "?"), d.get("ip", "?"), d.get("state", -1),
                                 d.get("last_seen"), d.get("mac") or name))
        finally:
            u.logout()
    except SystemExit:
        raise
    except urllib.error.URLError as e:
        fail(f"cannot reach {a.host}: {getattr(e, 'reason', e)}")
    except Exception as e:
        fail(f"API error: {e}")

    def label(name):  # Nagios perf label: quoted, no quotes/equals inside
        return "'" + re.sub(r"['=]", "", name) + "'"

    now = time.time()
    DOWN = lambda r: r[5] not in OK_STATES and r[5] not in WARN_STATES

    # Remember when each device was first seen offline by this check. last_seen from
    # the controller is not enough on its own: it can be missing, and devices in
    # ADOPTION_FAILED/ISOLATED keep talking to the controller so last_seen stays fresh.
    # one file per controller/site/OS user, so a manual CLI run as root never blocks the opsview user
    key = re.sub(r"[^A-Za-z0-9_.-]+", "_", f"{a.host}_{a.site}_{a.user}_uid{os.getuid()}")
    state_file = os.path.join(a.state_dir, f"check_unifi_devices_{key}.json")
    had_state = os.path.exists(state_file)
    try:
        with open(state_file, encoding="utf-8") as f:
            prev_down = {k: float(v) for k, v in json.load(f).items()}
    except (OSError, ValueError, AttributeError):
        prev_down = {}
    def down_since(r):
        """when the device went down: last_seen from the controller if it has one, else now"""
        try:
            ts = float(r[6])
            ts = ts / 1000 if ts > 1e12 else ts
            return ts if 0 < ts <= now else now
        except (TypeError, ValueError):
            return now
    # keep only devices that are down now; new ones start at their last_seen
    first_down = {r[7]: prev_down.get(r[7], down_since(r)) for r in rows if DOWN(r)}
    try:
        tmp = state_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(first_down, f)
        os.replace(tmp, state_file)
    except OSError:
        pass  # without state we fall back to last_seen only

    def last_seen_age(r):
        try:
            ts = float(r[6])
        except (TypeError, ValueError):
            return None
        if ts <= 0:
            return None
        if ts > 1e12:  # milliseconds
            ts /= 1000
        return max(0.0, (now - ts) / 60)

    def age_min(r):
        """minutes offline: the longer of controller last_seen and our own first-seen-down"""
        ages = [x for x in (last_seen_age(r),
                            (now - first_down[r[7]]) / 60 if r[7] in first_down else None) if x is not None]
        return max(ages) if ages else None

    # Event log (down / back up) for the dashboard. Kept next to the state file, 7 days / 300 events.
    # No "down" events on the very first run, so existing outages do not flood the log.
    events_file = os.path.join(a.state_dir, f"check_unifi_devices_{key}.events.json")
    try:
        with open(events_file, encoding="utf-8") as f:
            events = json.load(f)
        if not isinstance(events, list):
            events = []
    except (OSError, ValueError):
        events = []
    by_mac = {r[7]: r for r in rows}

    def ev(kind, r, ts, **extra):
        e = {"ts": int(ts), "type": kind, "site": r[0], "name": r[1], "dev": r[2], "model": r[3], "ip": r[4]}
        e.update(extra)
        return e

    if had_state:
        for mac, since in first_down.items():
            if mac not in prev_down:  # went down since the last run
                events.append(ev("down", by_mac[mac], since))
        for mac, since in prev_down.items():
            r = by_mac.get(mac)
            if r is not None and not DOWN(r):  # back (online or upgrading/adopting)
                events.append(ev("up", r, now, down_min=round((now - since) / 60, 1)))
    cutoff = now - 7 * 86400
    events = sorted((e for e in events if e.get("ts", 0) >= cutoff), key=lambda e: e["ts"])[-300:]
    try:
        tmp = events_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(events, f, ensure_ascii=False)
        os.replace(tmp, events_file)
    except OSError:
        pass

    def cls(r):
        if r[5] in OK_STATES:
            return "ok"
        if r[5] in WARN_STATES:
            return "warn"
        if a.fresh > 0:
            age = age_min(r)
            if age is not None and age >= a.fresh:
                return "old"
        return "new"

    if a.debug:
        for r in rows:
            if r[5] in OK_STATES:
                continue
            ls = last_seen_age(r)
            fd = (now - first_down[r[7]]) / 60 if r[7] in first_down else None
            print(f"DEBUG {r[0]} | {r[1]} | mac={r[7]} state={r[5]}/{STATE_NAMES.get(r[5], '?')} "
                  f"last_seen={r[6]!r} ({'-' if ls is None else f'{ls:.0f}m'}) "
                  f"first_down={'-' if fd is None else f'{fd:.0f}m'} -> {cls(r)}")
        print(f"DEBUG state file: {state_file}")

    K = ("ok", "warn", "new", "old")
    by = {k: [r for r in rows if cls(r) == k] for k in K}
    online, warn, new, old = by["ok"], by["warn"], by["new"], by["old"]

    # Nagios perfdata: 'label'=value[UOM];[warn];[crit];[min];[max] - every metric gets all four ';'
    def metric(lbl, val, warn="", crit="", mn="0", mx=""):
        return f"{lbl}={val};{warn};{crit};{mn};{mx}"
    perf = " ".join([metric("online", len(online)),
                     metric("offline", len(new) + len(old), crit="0"),
                     metric("offline_new", len(new), crit="0"),
                     metric("offline_known", len(old), warn="0"),
                     metric("transitional", len(warn), warn="0"),
                     metric("total", len(rows))])

    if not rows:
        print(f"UNKNOWN - no devices found (check site/permissions) | {perf}")
        write_html(status="UNKNOWN", headline="UNKNOWN - no devices found (check site/permissions)")
        sys.exit(3)

    # per-site buckets; sites without devices (e.g. 'Default') are left out
    per_site = {n: {k: [] for k in K} for n in site_names}
    for r in rows:
        per_site.setdefault(r[0], {k: [] for k in K})[cls(r)].append(r)
    active = {n: st for n, st in per_site.items() if any(st[k] for k in K)}
    multi = len(active) > 1 or a.site == "all"

    def dur(m):
        if m is None:
            return "?"
        return f"{m:.0f}m" if m < 60 else f"{m / 60:.0f}h" if m < 2880 else f"{m / 1440:.0f}d"

    def short(r):
        state = STATE_NAMES.get(r[5], f"STATE_{r[5]}")
        base = f"{r[1]} ({r[2]} {r[3]}, {r[4]})"
        if r[5] in OK_STATES or r[5] in WARN_STATES:
            return f"{base} {state}"
        extra = "" if state == "DISCONNECTED" else f" {state}"
        return f"{base}{extra} down {dur(age_min(r))}"

    def site_status(st):
        return "CRITICAL" if st["new"] else "WARNING" if st["old"] or st["warn"] else "OK"

    def grouped(devs, limit=3):
        """All-or-nothing: up to `limit` devices are named in the headline (and then not repeated
        in the details). Above that the headline only names sites, and every device is listed
        in the per-site detail lines - so a device is never split away from its site."""
        if len(devs) <= limit:
            parts = []
            for r in devs:
                if multi and parts and parts[-1][0] == r[0]:
                    parts[-1][1].append(short(r))
                else:
                    parts.append((r[0], [short(r)]))
            txt = "; ".join((f"{n}: " if multi else "") + ", ".join(d) for n, d in parts)
            return txt, set(map(id, devs))
        if not multi:
            return "see details", set()
        cnt = {}
        for r in devs:
            cnt[r[0]] = cnt.get(r[0], 0) + 1
        names = [f"{n} ({c})" for n, c in cnt.items()]
        more = f", +{len(names) - 4} more sites" if len(names) > 4 else ""
        return ", ".join(names[:4]) + more, set()

    n_sites = lambda key: sum(1 for st in active.values() if st[key])
    at = lambda key: f" at {n_sites(key)}/{len(active)} sites" if multi else ""

    if new:
        hl, in_head = grouped(new)
        head = f"CRITICAL - {len(new)} {'new offline' if a.fresh > 0 else 'offline'}{at('new')}: {hl}"
        if old:
            head += f" (+{len(old)} known offline > {a.fresh}m)"
        rc = 2
    elif old:
        hl, in_head = grouped(old)
        head = f"WARNING - {len(old)} known offline > {a.fresh}m{at('old')}: {hl}"
        if warn:
            head += f" (+{len(warn)} transitional)"
        rc = 1
    elif warn:
        hl, in_head = grouped(warn)
        head = f"WARNING - {len(warn)} transitional: {hl}"
        rc = 1
    else:
        in_head = set()
        head = f"OK - all {len(rows)} devices online" + (f" at {len(active)} sites" if multi else "")
        rc = 0
    out = []  # long output lines; perfdata goes LAST (after these), per the Nagios perfdata format

    # long output ($LONGSERVICEOUTPUT$): only what the headline did not already show
    def rest(st):
        parts = []
        for key, lbl in (("new", "NEW"), ("old", "KNOWN"), ("warn", "WARN")):
            devs = [r for r in st[key] if id(r) not in in_head]
            if devs:
                parts.append(f"{lbl}: " + "; ".join(short(r) for r in devs))
        return parts

    order = {"CRITICAL": 0, "WARNING": 1, "OK": 2}
    if multi:
        good = []
        for n, st in sorted(active.items(), key=lambda x: order[site_status(x[1])]):
            stat = site_status(st)
            if stat == "OK" and not a.verbose:
                good.append(st)
                continue
            tot = sum(len(st[k]) for k in K)
            line = f"[{stat}] {n}: {len(st['ok'])}/{tot} online"
            extra = rest(st)
            out.append(line + (", " + ", ".join(extra) if extra else ""))
        if good:
            other = " other" if rc else ""
            out.append(f"[OK] {len(good)}{other} site(s), {sum(len(st['ok']) for st in good)} devices online")
        if a.site_perf:
            perf += " " + " ".join(metric(label(n + "_offline"), len(st["new"]) + len(st["old"]), crit="0") + " "
                                   + metric(label(n + "_online"), len(st["ok"])) for n, st in active.items())
    else:
        for st in active.values():
            out.extend(rest(st))

    # status line first, then the long output, then the perfdata on its own last line.
    # A '|' in a site or device name would start perfdata early, so it is replaced.
    head = head.replace("|", "/")
    out = [line.replace("|", "/") for line in out]
    if out:
        print(head)
        for line in out:
            print(line)
        print(f"| {perf}")
    else:
        print(f"{head} | {perf}")
    if a.html or a.json:
        cat_lbl = {"new": "NEW", "old": "KNOWN", "warn": "WARN"}
        sites_out = []
        for n, st in sorted(active.items(), key=lambda x: (order[site_status(x[1])], x[0].lower())):
            devs = []
            for k in ("new", "old", "warn"):
                for r in sorted(st[k], key=lambda r: -(age_min(r) or 0) if k == "old" else 0):
                    devs.append({"cat": cat_lbl[k], "name": r[1], "type": r[2], "model": r[3], "ip": r[4],
                                 "state": STATE_NAMES.get(r[5], f"STATE_{r[5]}"),
                                 "down": "" if k == "warn" else dur(age_min(r)),
                                 "down_min": None if k == "warn" or age_min(r) is None else round(age_min(r), 1)})
            sites_out.append({"name": n, "status": site_status(st), "online": len(st["ok"]),
                              "total": sum(len(st[k]) for k in K), "devices": devs})
        write_html(status=["OK", "WARNING", "CRITICAL"][rc], headline=head, sites=sites_out,
                   counts=[("Online", len(online)), ("Nye feil", len(new)), (f"Kjente feil (> {a.fresh} min)", len(old)),
                           ("Overgang", len(warn)), ("Siter med feil", sum(1 for st in active.values() if st["new"] or st["old"])),
                           ("Siter totalt", len(active))],
                   stats={"online": len(online), "new": len(new), "known": len(old), "transitional": len(warn),
                          "total": len(rows), "sites_bad": sum(1 for st in active.values() if st["new"] or st["old"]),
                          "sites_total": len(active)},
                   events=events)
    sys.exit(rc)


if __name__ == "__main__":
    main()
