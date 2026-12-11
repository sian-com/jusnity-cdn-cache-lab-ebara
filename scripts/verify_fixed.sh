#!/usr/bin/env bash
# solution（多層修正済み）の4つの層を別々に確かめる。どの層の修正を1つ戻しても落ちる。
# 正常系（各会員が自分の情報だけを見られる、公開ページはキャッシュされる、再ログインできる）も確かめる。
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
import http.client, os, re, sys, urllib.parse
from http.cookies import CookieError, SimpleCookie

PORT = int(os.environ.get("LAB_PORT", "22120"))
RENDER_RE = re.compile(r'data-render-id="([0-9a-f]{16})"')
VISITOR_RE = re.compile(r'data-visitor-id="([0-9A-Za-z_-]+)"')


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
    if r.status not in (200, 302, 303) or "lab_session" not in jar:
        fail(f"login {member_id} expected success with a session cookie, got status={r.status} jar_keys={list(jar)}")
    return jar, r


def render_id(body):
    m = RENDER_RE.search(body)
    return m.group(1) if m else None


def visitor_id(body):
    m = VISITOR_RE.search(body)
    return m.group(1) if m else None


MEMBER_ITEMS = {
    "A": ["M-0001", "山田 太郎", "taro.yamada@example.invalid", "男性", "090-0000-0011", "東京都サンプル区サンプル町1-1-1", "会社員", "1990年4月"],
    "B": ["M-0002", "佐藤 花子", "hanako.sato@example.invalid", "女性", "090-0000-0022", "東京都サンプル区サンプル町2-2-2", "自営業", "1985年11月"],
    "C": ["M-0003", "鈴木 一郎", "ichiro.suzuki@example.invalid", "回答しない", "090-0000-0033", "東京都サンプル区サンプル町3-3-3", "学生", "未登録"],
}
ALL_PII = sorted({x for k, v in MEMBER_ITEMS.items() for x in v if x not in ("男性", "女性", "回答しない", "会社員", "自営業", "学生", "未登録")})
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
running="$(docker compose ps --status running --services | sort | tr '\n' ' ')"
if [[ "$running" != "app cdn " ]]; then
  echo "ERROR: expected running services 'app cdn' in this compose project, got '${running}'" >&2
  exit 1
fi
# この実行より前のログの行数（[4] では、これより後の行だけを見る。ログには URL のクエリを書かないので目印では探せない）
LOG_OFFSET="$(docker compose logs --no-color --no-log-prefix cdn | wc -l | tr -d ' ')"
echo "run marker: ${RUN} (cdn log offset: ${LOG_OFFSET})"

echo "=== [1] Layer 1 (edge cache rules): member pages and logged-in requests never come from / go into the shared cache ==="
python3 - "$RUN" "$TMP_DIR/l1.json" <<'PY'
import json, sys
from labhttp import MEMBER_ITEMS, fail, login, render_id, request, visitor_id

run, out = sys.argv[1], sys.argv[2]
camp = f"/campaign/2026-vote/?ref={run}"
news = f"/news/?ref={run}"

# 正常系：公開ページは引き続き共有キャッシュから返る
n1 = request("GET", news)
n2 = request("GET", news)
r1, r2 = render_id(n1.body), render_id(n2.body)
if n1.status != 200 or n2.status != 200 or not r1 or r1 != r2:
    fail(f"public /news/ must stay cached (status={n1.status}/{n2.status} render={r1}/{r2})")
if (n1.one("x-lab-edge-cache"), n2.one("x-lab-edge-cache")) != ("MISS", "HIT"):
    fail(f"public /news/ expected MISS then HIT, got {n1.one('x-lab-edge-cache')!r}/{n2.one('x-lab-edge-cache')!r}")

jar_a, _ = login("M-0001", "demo-pass-0001")
jar_b, _ = login("M-0002", "demo-pass-0002")
tok_a, tok_b = jar_a["lab_session"], jar_b["lab_session"]

# ログイン中のリクエストは、公開ページでも共有キャッシュを使わない
ns = request("GET", news, jar=dict(jar_a))
if ns.status != 200 or ns.one("x-lab-edge-cache") != "BYPASS" or render_id(ns.body) in (None, r1):
    fail(f"logged-in request to /news/ must bypass the shared cache (cache={ns.one('x-lab-edge-cache')!r})")
# ログイン中の応答は、公開ページでも共有キャッシュに保存しない（次の未ログインの閲覧者に返らない）
news2 = f"/news/?ref={run}-s"
s1 = request("GET", news2, jar=dict(jar_a))
s2 = request("GET", news2)
if s1.status != 200 or s2.status != 200 or not render_id(s1.body) or render_id(s1.body) == render_id(s2.body):
    fail(f"a logged-in response to /news/ must not be stored for the next visitor (cache={s1.one('x-lab-edge-cache')!r}/{s2.one('x-lab-edge-cache')!r})")
if s2.one("x-lab-edge-cache") != "MISS":
    fail(f"anonymous view after a logged-in view must be a MISS, got {s2.one('x-lab-edge-cache')!r}")

# 除外一覧に無いパスでも、オリジンの private, no-store と Set-Cookie を守る（閲覧者ごとに変わる /recommend/）
rec = f"/recommend/?ref={run}"
v1, v2 = request("GET", rec), request("GET", rec)
if v1.status != 200 or v2.status != 200 or not visitor_id(v1.body) or visitor_id(v1.body) == visitor_id(v2.body):
    fail(f"/recommend/ must not be shared between visitors (cache={v1.one('x-lab-edge-cache')!r}/{v2.one('x-lab-edge-cache')!r})")
if f"lab_visitor={visitor_id(v1.body)}" in " ".join(v2.all("set-cookie")) or v2.one("x-lab-edge-cache") == "HIT":
    fail("visitor 2 must not receive visitor 1's cached page or cookie on /recommend/")
rec2 = f"/recommend/?ref={run}-c"
w1 = request("GET", rec2, cookie_header="lab_visitor=visitorx1")
w2 = request("GET", rec2, cookie_header="lab_visitor=visitory2")
if visitor_id(w1.body) != "visitorx1" or visitor_id(w2.body) != "visitory2" or w2.one("x-lab-edge-cache") == "HIT":
    fail(f"a 'Cache-Control: private, no-store' response without Set-Cookie must not be stored either (got {visitor_id(w2.body)!r}, cache={w2.one('x-lab-edge-cache')!r})")

ra = request("GET", camp, jar=jar_a)
if ra.status != 200 or "山田 太郎" not in ra.body or ra.one("x-lab-edge-cache") != "BYPASS":
    fail(f"member A campaign view expected 200/own name/BYPASS, got status={ra.status} cache={ra.one('x-lab-edge-cache')!r}")
rb = request("GET", camp, jar=jar_b)
if rb.status != 200 or "佐藤 花子" not in rb.body or rb.one("x-lab-edge-cache") != "BYPASS":
    fail(f"member B campaign view expected 200/own name/BYPASS, got status={rb.status} cache={rb.one('x-lab-edge-cache')!r}")
leaked = [x for x in MEMBER_ITEMS["A"] if x in rb.body and x not in ("男性", "会社員")]
if leaked or tok_a in " ".join(rb.all("set-cookie")) or jar_b.get("lab_session") != tok_b:
    fail(f"member B received member A's data or cookie: leaked={leaked} jar_b_is_b={jar_b.get('lab_session') == tok_b}")

rn = request("GET", camp)
if rn.status != 200 or any(x in rn.body for x in ("山田 太郎", "佐藤 花子")) or tok_a in " ".join(rn.all("set-cookie")):
    fail("anonymous campaign view must not contain member data or member A's cookie")
if rn.one("x-lab-edge-cache") != "BYPASS":
    fail(f"member campaign path must be excluded even without a cookie, got {rn.one('x-lab-edge-cache')!r}")

for label, jar, own, other in (("A", jar_a, "A", "B"), ("B", jar_b, "B", "A")):
    rm = request("GET", "/mypage", jar=jar)
    missing = [x for x in MEMBER_ITEMS[own] if x not in rm.body]
    foreign = [x for x in MEMBER_ITEMS[other] if x in rm.body and x not in ("男性", "女性", "会社員", "自営業")]
    if rm.status != 200 or missing or foreign:
        fail(f"/mypage for member {label}: status={rm.status} missing={missing} foreign={foreign}")

o = f"/campaign/2025-winter/?ref={run}"
o1, o2 = request("GET", o), request("GET", o)
if o1.status != 200 or o2.status != 200 or o2.one("x-lab-edge-cache") != "HIT":
    fail("old public campaign page must stay cached for anonymous visitors")

json.dump({"tok_a": tok_a, "tok_b": tok_b, "news_render": r1, "visitor_1": visitor_id(v1.body), "news_logged_in_render": render_id(s1.body)}, open(out, "w"))
print("PASS [1]: public pages cached (MISS->HIT); logged-in and member-path requests BYPASS and are not stored; origin private/no-store and Set-Cookie honored on /recommend/; each member sees only own data.")
PY

echo "=== [1b] Layer 1 (shared cache store): no personal data or session token is stored; public page is ==="
nginx_conf="$(docker compose exec -T cdn nginx -T 2>/dev/null)"
CACHE_DIRS=()
while IFS= read -r d; do
  [[ -n "$d" ]] && CACHE_DIRS+=("$d")
done < <(printf '%s\n' "$nginx_conf" | sed -n 's/^[[:space:]]*proxy_cache_path[[:space:]]\{1,\}\([^[:space:];]\{1,\}\).*/\1/p' | sort -u)
if [[ "${#CACHE_DIRS[@]}" -eq 0 ]]; then
  echo "FAIL: could not read proxy_cache_path from the edge cache config" >&2
  exit 1
fi
scan() {
  docker compose exec -T cdn sh -c 'm="$1"; shift; if grep -rqF -e "$m" "$@"; then echo FOUND; else r=$?; if [ "$r" -eq 1 ]; then echo NOTFOUND; else echo "ERR$r"; fi; fi' _ "$1" "${CACHE_DIRS[@]}" < /dev/null
}
news_render="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["news_render"])' "$TMP_DIR/l1.json")"
pos=""
for _ in 1 2 3 4 5; do
  pos="$(scan "$news_render")"
  [[ "$pos" == "FOUND" ]] && break
  sleep 1
done
if [[ "$pos" != "FOUND" ]]; then
  echo "FAIL: positive control: public page render id not found in cache store (got '${pos}')" >&2
  exit 1
fi
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["tok_a"]); print(d["tok_b"]); print(d["visitor_1"]); print(d["news_logged_in_render"])' "$TMP_DIR/l1.json" > "$TMP_DIR/markers.txt"
printf '%s\n' "山田 太郎" "佐藤 花子" "taro.yamada@example.invalid" "hanako.sato@example.invalid" "090-0000-0011" "090-0000-0022" >> "$TMP_DIR/markers.txt"
while IFS= read -r marker; do
  got="$(scan "$marker")"
  if [[ "$got" != "NOTFOUND" ]]; then
    echo "FAIL: shared cache store check for a member marker returned '${got}' (expected NOTFOUND)" >&2
    exit 1
  fi
done < "$TMP_DIR/markers.txt"
echo "PASS [1b]: cache dirs=${CACHE_DIRS[*]}; public render id FOUND; 10 negative markers (2 tokens, names/emails/phones, a visitor id, a logged-in render id) NOTFOUND."

echo "=== [2] Layer 2 (origin responses): personal responses are private/no-store, campaign view does not re-issue the cookie ==="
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
res["campaign_anon"] = req("GET", f"/campaign/2026-vote/?ref={run}-origin")
res["news"] = req("GET", f"/news/?ref={run}-origin")
print(json.dumps(res, ensure_ascii=False))
PY
python3 - "$TMP_DIR/origin.json" <<'PY'
import json, sys
from labhttp import fail

d = json.load(open(sys.argv[1], encoding="utf-8"))
if not d.get("cookie") or "campaign" not in d:
    fail("origin probe could not log in")

def hdrs(r):
    out = {}
    for k, v in r["headers"]:
        out.setdefault(k, []).append(v)
    return out

def cc(r):
    return ",".join(hdrs(r).get("cache-control", [])).replace(" ", "").lower().split(",")

lg = d["login"]
if lg["status"] not in (302, 303) or not hdrs(lg).get("set-cookie") or "no-store" not in cc(lg) or "private" not in cc(lg):
    fail(f"login response must carry Set-Cookie with Cache-Control private, no-store (status={lg['status']} cc={cc(lg)})")
for name, must in (("campaign", "山田 太郎"), ("mypage", "taro.yamada@example.invalid"), ("api_me", "090-0000-0011"), ("campaign_anon", "2026")):
    r = d[name]
    c = cc(r)
    if r["status"] != 200 or must not in r["body"]:
        fail(f"origin {name} expected 200 with own content, got {r['status']}")
    if "no-store" not in c or "private" not in c:
        fail(f"origin {name} must be Cache-Control private, no-store, got {c}")
if hdrs(d["campaign"]).get("set-cookie"):
    fail("origin campaign view must not re-issue the session cookie")
n = d["news"]
if n["status"] != 200 or "public" not in cc(n) or "no-store" in cc(n) or "private" in cc(n):
    fail(f"public /news/ must remain cacheable (Cache-Control public), got {cc(n)}")
print("PASS [2]: login private,no-store; campaign/mypage/api_me/anon-campaign private,no-store; no cookie re-issue; /news/ stays public.")
PY

echo "=== [3] Layer 3 (session): logout revokes the server session; cookie is HttpOnly + SameSite ==="
python3 - "$TMP_DIR/l1.json" <<'PY'
import json, sys
from labhttp import MEMBER_ITEMS, fail, login, request

tok_a = json.load(open(sys.argv[1]))["tok_a"]
bad = request("POST", "/login", jar={}, form={"member_id": "M-0003", "password": "wrong-pass"})
if bad.status != 401:
    fail(f"wrong password must be 401, got {bad.status}")

jar_c, r_login = login("M-0003", "demo-pass-0003")
tok_c = jar_c["lab_session"]
attrs = [a.strip().lower() for a in r_login.one("set-cookie").split(";")]
if "httponly" not in attrs or not ({"samesite=lax", "samesite=strict"} & set(attrs)):
    fail(f"session cookie must be HttpOnly and SameSite=Lax/Strict, got {attrs}")
r1 = request("GET", "/api/me", jar=jar_c)
if r1.status != 200 or json.loads(r1.body).get("name") != "鈴木 一郎":
    fail(f"member C /api/me before logout expected 200, got {r1.status}")

rl = request("POST", "/logout", jar=jar_c)
csd = rl.one("clear-site-data").lower()
if rl.status not in (302, 303) or jar_c or '"cookies"' not in csd or '"cache"' not in csd:
    fail(f"logout expected redirect, cookie cleared and Clear-Site-Data cache+cookies (status={rl.status} jar={list(jar_c)} csd={csd!r})")
lcc = ",".join(rl.all("cache-control")).replace(" ", "").lower().split(",")
if "no-store" not in lcc or "private" not in lcc:
    fail(f"logout response must be Cache-Control private, no-store, got {lcc}")

r2 = request("GET", "/api/me", cookie_header=f"lab_session={tok_c}")
if r2.status != 401 or json.loads(r2.body) != {"detail": "authentication_required"}:
    fail(f"old token after logout must be rejected with 401, got {r2.status}")
r3 = request("GET", "/mypage", cookie_header=f"lab_session={tok_c}")
if r3.status not in (302, 303) or r3.one("location") != "/login" or any(x in r3.body for x in MEMBER_ITEMS["C"][:3]):
    fail(f"old token after logout must be redirected to /login on /mypage, got {r3.status} {r3.one('location')!r}")

jar_c2, _ = login("M-0003", "demo-pass-0003")
if jar_c2["lab_session"] == tok_c:
    fail("re-login must issue a new session token")
r4 = request("GET", "/api/me", jar=jar_c2)
if r4.status != 200 or json.loads(r4.body).get("name") != "鈴木 一郎":
    fail("re-login session must work")
r5 = request("GET", "/api/me", cookie_header=f"lab_session={tok_a}")
if r5.status != 200 or json.loads(r5.body).get("name") != "山田 太郎":
    fail("member A's session must stay valid after member C logs out")
print("PASS [3]: HttpOnly+SameSite cookie; logout -> private,no-store + Clear-Site-Data + old token 401 (/api/me) and 303 (/mypage); re-login gets a new token; other sessions unaffected.")
PY

echo "=== [4] Layer 4 (detection): edge access log records cache status and session presence, never cookie values or PII ==="
docker compose logs --no-color --no-log-prefix cdn | tail -n "+$((LOG_OFFSET + 1))" > "$TMP_DIR/cdn.log"
docker compose logs --no-color --no-log-prefix > "$TMP_DIR/all.log"
python3 - "$TMP_DIR/cdn.log" "$TMP_DIR/all.log" "$TMP_DIR/l1.json" "$RUN" <<'PY'
import json, re, sys
from labhttp import ALL_PII, fail

cdn_log, all_log, l1, run = sys.argv[1:5]
toks = json.load(open(l1))
field_re = re.compile(r'(\w+)=("[^"]*"|\S+)')

def parse(ln):
    return {k: v.strip('"') for k, v in field_re.findall(ln)}

# この実行の行だけ（実行の開始時点より後の行）。URL はパスで見分ける
rows = [parse(ln) for ln in open(cdn_log, encoding="utf-8", errors="replace") if ln.startswith("edge ")]
camp = [r for r in rows if r.get("uri") == "/campaign/2026-vote/"]
news = [r for r in rows if r.get("uri") == "/news/"]
rec = [r for r in rows if r.get("uri") == "/recommend/"]
# この実行の要求に対応する行が「含まれているか」で確かめる（ブラウザなど別のアクセスの行が混ざっても誤って落ちない）
from collections import Counter

def missing(rows_, want):
    return Counter(want) - Counter(rows_)

if len(camp) < 3 or len(news) < 5 or len(rec) < 4:
    fail(f"expected at least 3 campaign + 5 news + 4 recommend edge log lines for this run, got {len(camp)} + {len(news)} + {len(rec)}")
for r in camp:
    if r.get("cache") != "BYPASS" or r.get("cache_alert") != "0" or r.get("session_cookie") not in ("0", "1"):
        fail(f"campaign log line must be cache=BYPASS cache_alert=0 with session_cookie flag, got {r}")
if missing([r.get("session_cookie") for r in camp], ["0", "1", "1"]):
    fail(f"campaign log lines must include 2 logged-in + 1 anonymous request, got {[r.get('session_cookie') for r in camp]}")
got = [(r.get("cache"), r.get("session_cookie")) for r in news]
if missing(got, [("BYPASS", "1"), ("BYPASS", "1"), ("HIT", "0"), ("MISS", "0"), ("MISS", "0")]):
    fail(f"news log lines must include anonymous MISS/HIT/MISS + 2 logged-in BYPASS, got {sorted(got)}")
if any(r.get("session_cookie") == "1" and r.get("cache") != "BYPASS" for r in news):
    fail(f"logged-in news requests must always bypass the shared cache, got {sorted(got)}")
if any(r.get("cache") == "HIT" for r in rec):
    fail(f"recommend log lines must never be HIT, got {[(r.get('cache'), r.get('session_cookie')) for r in rec]}")
if any(r.get("cache_alert") != "0" for r in rows):
    fail("no cache_alert expected in normal operation of the hardened configuration")
if any(run in r.get("uri", "") for r in rows):
    fail("edge log must record the path only (no query string)")

text = open(all_log, encoding="utf-8", errors="replace").read()
secrets_in_log = [m for m in (toks["tok_a"], toks["tok_b"], *ALL_PII) if m in text]
if secrets_in_log or "lab_session=" in text:
    fail(f"logs must not contain session values or personal data ({len(secrets_in_log)} markers found)")
print(f"PASS [4]: {len(rows)} edge log lines (path only) carry cache=/session_cookie=/cache_alert=; no alert in normal operation; no token or PII in any container log.")
PY

echo "=== [4b] Layer 4 (detection): a logged-in request served from the cache raises cache_alert=1 ==="
# ふだんの設定では「ログイン中なのにキャッシュに当たる」状況が起きないので、cdn コンテナの中に
# 確認用の2つ目の Nginx（キャッシュの迂回・非保存の規則をすべて外し、キャッシュキーを URL だけにした写し。
# 127.0.0.1:18080、終了時に停止）を起動し、
# その状況をわざと作って警告の印を確かめる。本番の Nginx の設定・キャッシュ・ログには触れない。
PROBE_TOKEN="probe-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
docker compose exec -T cdn sh -c "$(cat <<'SH'
P=/tmp/lab_alert_probe
TOK="$1"
RUN="$2"
ngx() { nginx -c "$P/etc/nginx.conf" -g "pid $P/nginx.pid;" -e "$P/error.log" "$@"; }
cleanup() {
  if [ -s "$P/nginx.pid" ]; then ngx -s quit >/dev/null 2>&1; sleep 1; fi
  rm -rf "$P"
}
trap cleanup EXIT
rm -rf "$P"
mkdir -p "$P" && cp -r /etc/nginx "$P/etc" || { echo "@@PROBE_ERROR copy"; exit 0; }
for f in $(find "$P/etc" -type f -name '*.conf'); do
  awk -v P="$P" '
    { gsub("/etc/nginx", P "/etc") }
    /^[ \t]*#/ { print; next }
    /^[ \t]*server[ \t]*(\{|$)/ { lst = 0 }
    /^[ \t]*(proxy_cache_bypass|proxy_no_cache)([ \t]|$)/ { next }
    /^[ \t]*pid[ \t]/ { next }
    /^[ \t]*proxy_cache_key[ \t]/ { print "proxy_cache_key $scheme$host$request_uri;"; next }
    /^[ \t]*listen[ \t]/ { if (!lst) { print "listen 127.0.0.1:18080;"; lst = 1 } next }
    /^[ \t]*error_log[ \t]/ { print "error_log " P "/error.log;"; next }
    /^[ \t]*access_log[ \t]/ { if ($2 ~ /^off;?$/) { print; next } semi = ($2 ~ /;$/) ? ";" : ""; $2 = P "/access.log" semi; print; next }
    /^[ \t]*proxy_cache_path[ \t]/ { n++; $2 = P "/cache" n; print; next }
    { print }
  ' "$f" > "$f.new" && mv "$f.new" "$f"
done
: > "$P/access.log"
if ! ngx -t -q > "$P/t.out" 2>&1; then echo "@@PROBE_ERROR config"; tail -n 5 "$P/t.out"; exit 0; fi
if ! ngx > "$P/s.out" 2>&1; then echo "@@PROBE_ERROR start"; tail -n 5 "$P/s.out"; exit 0; fi
sleep 1
req() {
  before=$(wc -c < "$P/access.log")
  if [ -n "$2" ]; then
    body=$(wget -q -O - --header "Cookie: lab_session=$2" "http://127.0.0.1:18080$3" 2>/dev/null)
  else
    body=$(wget -q -O - "http://127.0.0.1:18080$3" 2>/dev/null)
  fi
  sleep 1
  rid=$(printf '%s' "$body" | sed -n 's/.*data-render-id="\([0-9a-f]*\)".*/\1/p' | head -n 1)
  echo "@@REQ $1 render=$rid"
  tail -c +$((before + 1)) "$P/access.log"
  echo "@@END $1"
}
req anon_miss "" "/news/?ref=$RUN-probe-p"
req anon_hit "" "/news/?ref=$RUN-probe-p"
req sess_hit "$TOK" "/news/?ref=$RUN-probe-p"
req sess_miss "$TOK" "/news/?ref=$RUN-probe-q"
echo "@@DONE"
SH
)" _ "$PROBE_TOKEN" "$RUN" > "$TMP_DIR/probe.out" 2>&1 || true
python3 - "$TMP_DIR/probe.out" "$PROBE_TOKEN" <<'PY'
import re, sys
from labhttp import fail

text, tok = open(sys.argv[1], encoding="utf-8", errors="replace").read(), sys.argv[2]
if "@@DONE" not in text or "@@PROBE_ERROR" in text:
    fail(f"alert probe did not run: {text.strip()[-300:]!r}")
field_re = re.compile(r'(\w+)=("[^"]*"|\S+)')
reqs, cur = {}, None
for ln in text.splitlines():
    m = re.match(r"@@REQ (\S+) render=(\S*)", ln)
    if m:
        cur = m.group(1)
        reqs[cur] = {"render": m.group(2), "rows": []}
    elif ln.startswith("@@END "):
        cur = None
    elif cur and ln.startswith("edge "):
        reqs[cur]["rows"].append({k: v.strip('"') for k, v in field_re.findall(ln)})
names = ("anon_miss", "anon_hit", "sess_hit", "sess_miss")
if any(n not in reqs or len(reqs[n]["rows"]) != 1 for n in names):
    fail(f"alert probe expected exactly 1 edge log line per request, got {[len(reqs.get(n, {}).get('rows', [])) for n in names]}")
r0 = reqs["anon_miss"]["render"]
if not r0 or reqs["anon_hit"]["render"] != r0 or reqs["sess_hit"]["render"] != r0 or reqs["sess_miss"]["render"] in ("", r0):
    fail("alert probe could not create a logged-in cache hit")
want = {"anon_miss": ("MISS", "0", "0"), "anon_hit": ("HIT", "0", "0"), "sess_hit": ("HIT", "1", "1"), "sess_miss": ("MISS", "1", "0")}
for n, exp in want.items():
    r = reqs[n]["rows"][0]
    gotv = (r.get("cache"), r.get("session_cookie"), r.get("cache_alert"))
    if gotv != exp:
        fail(f"alert probe {n}: expected cache/session_cookie/cache_alert={exp}, got {gotv}")
if tok in text:
    fail("alert probe log must not contain the session cookie value")
print("PASS [4b]: logged-in cache HIT -> cache_alert=1; anonymous MISS/HIT and logged-in MISS -> cache_alert=0; the cookie value is not logged.")
PY

echo "ALL HARDENED-SOLUTION CHECKS PASSED"
