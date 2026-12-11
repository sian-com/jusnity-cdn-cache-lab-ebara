#!/usr/bin/env bash
# main（脆弱性のある構成）で、共有キャッシュ経由の会員情報の誤表示と関連する4つの観点の穴を再現する。
# 期待どおりに再現できなければ終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22120}"
BASE_URL="http://127.0.0.1:${PORT}"
export LAB_PORT="${PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 実行のたびに変える目印（前回のキャッシュやログの残りを今回の結果と取り違えないため）
RUN="lab-$(python3 -c 'import secrets; print(secrets.token_hex(6))')"

# --- 共通の HTTP ヘルパー（Cookie を保持する小さなクライアント） ---
cat > "$TMP_DIR/labhttp.py" <<'PY'
import http.client, os, sys, urllib.parse
from http.cookies import CookieError, SimpleCookie

PORT = int(os.environ.get("LAB_PORT", "22120"))


class Resp:
    def __init__(self, status, headers, body):
        self.status, self.headers, self.body = status, headers, body

    def all(self, name):
        return [v for k, v in self.headers if k.lower() == name.lower()]

    def one(self, name):
        v = self.all(name)
        return v[0] if v else ""


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def request(method, path, jar=None, form=None, cookie_header=None):
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
    headers = {}
    if cookie_header is not None:
        headers["Cookie"] = cookie_header
    elif jar:
        headers["Cookie"] = "; ".join(f"{k}={v}" for k, v in jar.items())
    body = None
    if form is not None:
        body = urllib.parse.urlencode(form)
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    try:
        conn.request(method, path, body=body, headers=headers)
        r = conn.getresponse()
        resp = Resp(r.status, r.getheaders(), r.read().decode("utf-8", "replace"))
    except OSError as e:
        fail(f"{method} {path} could not connect: {e}")
    finally:
        conn.close()
    if jar is not None:
        for v in resp.all("set-cookie"):
            c = SimpleCookie()
            try:
                c.load(v)
            except CookieError:
                continue
            for k, m in c.items():
                if not m.value or m["max-age"] == "0":
                    jar.pop(k, None)
                else:
                    jar[k] = m.value
    return resp


def login(member_id, password):
    jar = {}
    r = request("POST", "/login", jar=jar, form={"member_id": member_id, "password": password})
    if r.status not in (200, 302, 303) or not jar:
        fail(f"login {member_id} expected success with a session cookie, got status={r.status} jar_keys={list(jar)}")
    return jar, r
PY
export PYTHONPATH="$TMP_DIR"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-edge-cache-lab" and d.get("members_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-edge-cache-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi
echo "run marker: ${RUN}"

echo "=== [1] Edge cache layer: member B receives member A's cached campaign page and session cookie ==="
python3 - "$RUN" "$TMP_DIR/tokens.json" <<'PY'
import json, sys
from labhttp import fail, login, request

run, out = sys.argv[1], sys.argv[2]
path = f"/campaign/2026-vote/?ref={run}"
jar_a, _ = login("M-0001", "demo-pass-0001")
jar_b, _ = login("M-0002", "demo-pass-0002")
tok_a, tok_b = jar_a["lab_session"], jar_b["lab_session"]

ra = request("GET", path, jar=jar_a)
if ra.status != 200 or "山田 太郎" not in ra.body or tok_a not in " ".join(ra.all("set-cookie")):
    fail(f"member A campaign view unexpected (status={ra.status})")
if ra.one("x-lab-edge-cache") != "MISS":
    fail(f"expected first campaign view to be a cache MISS, got {ra.one('x-lab-edge-cache')!r}")

rb = request("GET", path, jar=jar_b)
if rb.status != 200 or rb.one("x-lab-edge-cache") != "HIT":
    fail(f"expected member B campaign view to be a cache HIT, got status={rb.status} cache={rb.one('x-lab-edge-cache')!r}")
if "山田 太郎" not in rb.body or "佐藤 花子" in rb.body:
    fail("expected member B to see member A's name on the cached campaign page")
if jar_b.get("lab_session") != tok_a:
    fail("expected member B's cookie jar to be overwritten with member A's session cookie")

rm = request("GET", "/mypage", jar=jar_b)
expected_a = ["山田 太郎", "taro.yamada@example.invalid", "男性", "090-0000-0011", "東京都サンプル区サンプル町1-1-1", "会社員", "1990年4月"]
missing = [x for x in expected_a if x not in rm.body]
if rm.status != 200 or missing or "佐藤 花子" in rm.body:
    fail(f"expected member B's browser to show member A's 7 items on /mypage (status={rm.status} missing={missing})")
print("REPRODUCED [1]: member B got member A's cached page + Set-Cookie, then /mypage showed member A's 7 items.")

# 以前からある公開キャンペーンページは、除外漏れの範囲にあっても会員情報もセッションも扱わない
old = f"/campaign/2025-winter/?ref={run}"
o1 = request("GET", old, jar=dict(jar_a))
o2 = request("GET", old, cookie_header=f"lab_session={tok_b}")
if o2.status != 200 or o2.one("x-lab-edge-cache") != "HIT" or o2.all("set-cookie") or "山田 太郎" in o2.body or "佐藤 花子" in o2.body:
    fail("expected old public campaign page to be cached without personal data or Set-Cookie")
print("OBSERVED  [1]: old public campaign page is also cached, but carries no member data or cookie (the missing exclusion alone did not surface).")

json.dump({"tok_a": tok_a, "tok_b": tok_b}, open(out, "w"))
PY

echo "=== [1b] Shared cache store contains member A's personal data and session token ==="
tok_a="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tok_a"])' "$TMP_DIR/tokens.json")"
for marker in "$tok_a" "山田 太郎" "M-0001"; do
  found="$(docker compose exec -T cdn sh -c 'if grep -rqF -e "$1" /var/cache/nginx/lab_edge; then echo FOUND; else r=$?; if [ "$r" -eq 1 ]; then echo NOTFOUND; else echo "ERR$r"; fi; fi' _ "$marker")"
  if [[ "$found" != "FOUND" ]]; then
    echo "FAIL: expected marker in shared cache store, got '${found}'" >&2
    exit 1
  fi
done
echo "REPRODUCED [1b]: member A's name, member ID and session token are stored in the shared cache files."

echo "=== [1c] Edge cache layer: the edge ignores the origin's 'private, no-store' and Set-Cookie on a path outside the exclusion list ==="
python3 - "$RUN" <<'PY2'
import re, sys
from labhttp import fail, request

run = sys.argv[1]
VID_RE = re.compile(r'data-visitor-id="([0-9A-Za-z_-]+)"')

def vid(r):
    m = VID_RE.search(r.body)
    return m.group(1) if m else None

# 閲覧者ごとに変わるページ（未ログイン）。オリジンは private, no-store と Set-Cookie を返している
path = f"/recommend/?ref={run}"
v1 = request("GET", path)
v2 = request("GET", path)
cc = ",".join(v1.all("cache-control")).replace(" ", "").lower().split(",")
if v1.status != 200 or "no-store" not in cc or not any(x.startswith("lab_visitor=") for x in v1.all("set-cookie")):
    fail(f"expected origin to mark /recommend/ as private, no-store with Set-Cookie (status={v1.status} cc={cc})")
if v2.one("x-lab-edge-cache") != "HIT" or not vid(v1) or vid(v1) != vid(v2) or f"lab_visitor={vid(v1)}" not in " ".join(v2.all("set-cookie")):
    fail(f"expected the 2nd visitor to get the 1st visitor's cached page and Set-Cookie (cache={v2.one('x-lab-edge-cache')!r})")

# Set-Cookie の無い応答（閲覧者 Cookie を持っている人）でも、Cache-Control: private, no-store を無視して保存する
path2 = f"/recommend/?ref={run}-c"
w1 = request("GET", path2, cookie_header="lab_visitor=visitorx1")
w2 = request("GET", path2, cookie_header="lab_visitor=visitory2")
if w2.one("x-lab-edge-cache") != "HIT" or vid(w2) != "visitorx1":
    fail(f"expected the cookie-bearing 2nd visitor to get the 1st visitor's cached page (cache={w2.one('x-lab-edge-cache')!r} vid={vid(w2)!r})")
print("REPRODUCED [1c]: /recommend/ is marked private, no-store by the origin, yet the edge stored it and served visitor 1's page (and cookie) to visitor 2.")
PY2

echo "=== [2] Origin response layer: campaign page re-issues the session cookie without Cache-Control ==="
docker compose exec -T app python3 - "$RUN" > "$TMP_DIR/origin.json" <<'PY'
import http.client, json, sys, urllib.parse
run = sys.argv[1]

def req(method, path, cookie=None, form=None):
    c = http.client.HTTPConnection("127.0.0.1", 8000, timeout=5)
    h, b = {}, None
    if cookie:
        h["Cookie"] = cookie
    if form is not None:
        b = urllib.parse.urlencode(form)
        h["Content-Type"] = "application/x-www-form-urlencoded"
    c.request(method, path, body=b, headers=h)
    r = c.getresponse()
    out = {"status": r.status, "headers": [[k.lower(), v] for k, v in r.getheaders()], "body": r.read().decode("utf-8", "replace")[:4000]}
    c.close()
    return out

res = {"login": req("POST", "/login", form={"member_id": "M-0001", "password": "demo-pass-0001"})}
ck = next((v.split(";")[0] for k, v in res["login"]["headers"] if k == "set-cookie" and v.split(";")[0].split("=", 1)[-1]), None)
res["cookie"] = bool(ck)
if ck:
    res["campaign"] = req("GET", f"/campaign/2026-vote/?ref={run}-origin", cookie=ck)
    res["mypage"] = req("GET", "/mypage", cookie=ck)
    res["api_me"] = req("GET", "/api/me", cookie=ck)
res["news"] = req("GET", f"/news/?ref={run}-origin")
print(json.dumps(res, ensure_ascii=False))
PY
python3 - "$TMP_DIR/origin.json" <<'PY'
import json, sys
from labhttp import fail

d = json.load(open(sys.argv[1], encoding="utf-8"))
if not d.get("cookie") or "campaign" not in d:
    fail("origin probe could not log in")
c = d["campaign"]
hdr = {}
for k, v in c["headers"]:
    hdr.setdefault(k, []).append(v)
if c["status"] != 200 or "山田 太郎" not in c["body"]:
    fail(f"origin campaign page unexpected status={c['status']}")
if "cache-control" in hdr:
    fail(f"expected no Cache-Control on origin campaign page, got {hdr['cache-control']}")
if not any(v.startswith("lab_session=") for v in hdr.get("set-cookie", [])):
    fail("expected origin campaign page to re-issue the session cookie")
print("REPRODUCED [2]: origin campaign page (personalized) has no Cache-Control and re-issues Set-Cookie: lab_session.")
PY

echo "=== [3] Session layer: logout does not revoke the server-side session; cookie lacks HttpOnly/SameSite ==="
python3 - <<'PY'
from labhttp import fail, login, request

jar_c, r_login = login("M-0003", "demo-pass-0003")
tok_c = jar_c["lab_session"]
sc = " ".join(r_login.all("set-cookie")).lower()
if "httponly" in sc or "samesite" in sc:
    fail(f"expected session cookie without HttpOnly/SameSite on main, got {sc!r}")
r1 = request("GET", "/api/me", jar=jar_c)
if r1.status != 200 or "鈴木 一郎" not in r1.body:
    fail(f"member C /api/me before logout unexpected (status={r1.status})")
rl = request("POST", "/logout", jar=jar_c)
if rl.status not in (200, 204, 302, 303) or jar_c:
    fail(f"logout unexpected (status={rl.status}, jar={list(jar_c)})")
r2 = request("GET", "/api/me", cookie_header=f"lab_session={tok_c}")
if r2.status != 200 or "鈴木 一郎" not in r2.body:
    fail(f"expected the old session token to remain valid after logout, got status={r2.status}")
print("REPRODUCED [3]: after logout the old session token still returns member C's data (status=200).")
PY

echo "=== [4] Detection layer: edge access log has no cache status for member pages ==="
docker compose logs --no-color --no-log-prefix cdn > "$TMP_DIR/cdn.log"
python3 - "$TMP_DIR/cdn.log" "$RUN" <<'PY'
import re, sys
from labhttp import fail

lines = [ln for ln in open(sys.argv[1], encoding="utf-8", errors="replace") if sys.argv[2] in ln and "/campaign/2026-vote/" in ln]
if len(lines) < 2:
    fail(f"expected edge access log lines for this run's campaign requests, got {len(lines)}")
token_re = re.compile(r"\b(HIT|MISS|BYPASS|EXPIRED|STALE|UPDATING|REVALIDATED)\b")
field_re = re.compile(r"cache[a-z_]*\s*[=:]", re.I)
if any(token_re.search(ln) or field_re.search(ln) for ln in lines):
    fail("expected no cache status in main's edge access log")
print(f"REPRODUCED [4]: {len(lines)} edge log lines for the campaign page carry no cache status (a HIT for a logged-in request cannot be spotted).")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
