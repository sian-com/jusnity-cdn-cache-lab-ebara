#!/usr/bin/env python3
"""教材用の会員サイト（オリジン）。共有キャッシュ（CDN 役の Nginx）の後ろで動く。

- 標準ライブラリだけで動く（pip 不要）。
- 会員データはすべて架空（氏名・住所・電話・メールは見本の値）。
- このブランチ（solution）は多層の修正を入れた構成。検証は scripts/verify_fixed.sh。
"""
import html
import json
import secrets
import threading
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

SERVICE = "jusnity-edge-cache-lab"
VARIANT = "hardened-solution"
COOKIE_NAME = "lab_session"
VISITOR_COOKIE = "lab_visitor"
LISTEN_PORT = 8000

# 架空の会員（表示項目は 7 つ。生年月は任意登録項目）
MEMBERS = {
    "M-0001": {
        "password": "demo-pass-0001",
        "name": "山田 太郎",
        "email": "taro.yamada@example.invalid",
        "gender": "男性",
        "phone": "090-0000-0011",
        "address": "東京都サンプル区サンプル町1-1-1",
        "job": "会社員",
        "birth_month": "1990年4月",
    },
    "M-0002": {
        "password": "demo-pass-0002",
        "name": "佐藤 花子",
        "email": "hanako.sato@example.invalid",
        "gender": "女性",
        "phone": "090-0000-0022",
        "address": "東京都サンプル区サンプル町2-2-2",
        "job": "自営業",
        "birth_month": "1985年11月",
    },
    "M-0003": {
        "password": "demo-pass-0003",
        "name": "鈴木 一郎",
        "email": "ichiro.suzuki@example.invalid",
        "gender": "回答しない",
        "phone": "090-0000-0033",
        "address": "東京都サンプル区サンプル町3-3-3",
        "job": "学生",
        "birth_month": None,
    },
}

# サーバー側のセッション（トークン -> 会員番号）
SESSIONS: dict[str, str] = {}
LOCK = threading.Lock()

PUBLIC_CACHE = "public, max-age=300"
# [応答層] 会員ごとに変わる応答は、共有キャッシュにもブラウザのキャッシュにも保存させない
PERSONAL_HEADERS = (("Cache-Control", "private, no-store"), ("Vary", "Cookie"))
# [応答層] ログイン・ログアウトの応答（Set-Cookie を含む）も保存させない
AUTH_NO_STORE = (("Cache-Control", "private, no-store"),)


def page(title: str, body: str) -> bytes:
    return (
        "<!doctype html><html lang=\"ja\"><head><meta charset=\"utf-8\">"
        f"<title>{html.escape(title)}｜デモ会員サイト</title></head><body>"
        "<header><a href=\"/\">デモ会員サイト（教材・架空データ）</a> | "
        "<a href=\"/news/\">お知らせ</a> | <a href=\"/campaign/2026-vote/\">投票キャンペーン</a> | "
        "<a href=\"/mypage\">マイページ</a></header>"
        f"<main>{body}</main></body></html>"
    ).encode("utf-8")


# [セッション層] スクリプトから読めず、別サイトからの遷移では送られにくい Cookie にする
# （Secure は HTTPS が前提。127.0.0.1 の HTTP で動く教材なので付けない）
def session_cookie(token: str) -> str:
    return f"{COOKIE_NAME}={token}; Path=/; HttpOnly; SameSite=Lax"


def expired_cookie() -> str:
    return f"{COOKIE_NAME}=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax"


class Handler(BaseHTTPRequestHandler):
    server_version = "LabOrigin/1.0"

    # --- 共通 ---------------------------------------------------------
    def send(self, status: int, body: bytes, ctype: str = "text/html; charset=utf-8", headers=()):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, status: int, obj, headers=()):
        self.send(status, json.dumps(obj, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8", headers)

    def redirect(self, location: str, headers=()):
        self.send(303, b"", headers=[("Location", location), *headers])

    def cookie_value(self, name: str) -> str | None:
        raw = self.headers.get("Cookie")
        if not raw:
            return None
        try:
            c = SimpleCookie(raw)
        except CookieError:
            return None
        m = c.get(name)
        return m.value if m and m.value else None

    def session_token(self) -> str | None:
        return self.cookie_value(COOKIE_NAME)

    def current_member(self):
        tok = self.session_token()
        if not tok:
            return None, None
        with LOCK:
            mid = SESSIONS.get(tok)
        if not mid:
            return tok, None
        return tok, mid

    def read_form(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        raw = self.rfile.read(min(n, 4096)).decode("utf-8", "replace") if n > 0 else ""
        return {k: v[0] for k, v in parse_qs(raw).items()}

    # --- GET ----------------------------------------------------------
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/ready":
            return self.send_json(200, {"service": SERVICE, "variant": VARIANT, "members_seeded": len(MEMBERS)},
                                  headers=[("Cache-Control", "no-store")])
        if path == "/":
            return self.send(200, page("トップ", "<h1>デモ会員サイト</h1><p>教材用の架空サイトです。</p>"
                                       "<p><a href=\"/login\">ログイン</a></p>"),
                             headers=[("Cache-Control", PUBLIC_CACHE)])
        if path == "/news/":
            render_id = secrets.token_hex(8)
            return self.send(200, page("お知らせ", "<h1>お知らせ</h1><p>どなたでも読める公開ページです。</p>"
                                       f"<p class=\"render\" data-render-id=\"{render_id}\">render:{render_id}</p>"),
                             headers=[("Cache-Control", PUBLIC_CACHE)])
        if path == "/campaign/2025-winter/":
            # 以前からある公開キャンペーンページ（会員情報もセッションも扱わない）
            return self.send(200, page("2025冬キャンペーン", "<h1>2025冬キャンペーン（終了）</h1>"
                                       "<p>応募は締め切りました。</p>"),
                             headers=[("Cache-Control", PUBLIC_CACHE)])
        if path == "/campaign/2026-vote/":
            return self.campaign_2026()
        if path == "/recommend/":
            return self.recommend()
        if path == "/login":
            return self.send(200, page("ログイン", "<h1>ログイン</h1><form method=\"post\" action=\"/login\">"
                                       "<input name=\"member_id\"><input name=\"password\" type=\"password\">"
                                       "<button>ログイン</button></form>"),
                             headers=[("Cache-Control", "no-store")])
        if path == "/mypage":
            return self.mypage()
        if path == "/api/me":
            return self.api_me()
        return self.send(404, page("見つかりません", "<h1>404</h1>"), headers=[("Cache-Control", "no-store")])

    def campaign_2026(self):
        tok, mid = self.current_member()
        if not mid:
            return self.send(200, page("2026投票キャンペーン", "<h1>2026投票キャンペーン</h1>"
                                       "<p>ログインすると投票できます。</p>"), headers=PERSONAL_HEADERS)
        m = MEMBERS[mid]
        body = page("2026投票キャンペーン", "<h1>2026投票キャンペーン</h1>"
                    f"<p class=\"member\">ログイン中：{html.escape(m['name'])} さん（会員番号 {mid}）</p>"
                    "<p>A派・B派のどちらかに投票してください。</p>")
        # [応答層] 閲覧ではセッション Cookie を再発行しない。会員ごとの応答として private, no-store を付ける
        return self.send(200, body, headers=PERSONAL_HEADERS)

    def recommend(self):
        # 未ログインでも閲覧者ごとに変わるページ（会員向けの除外一覧には無いパス）。main と同じ実装。
        # オリジンは「共有キャッシュに保存しない」ように指示している（private, no-store と Set-Cookie）。
        # [構成層] solution の共有キャッシュはこの指示を無視しないので、別の閲覧者に同じ本文が返らない。
        vid = self.cookie_value(VISITOR_COOKIE)
        headers = [("Cache-Control", "private, no-store")]
        if not vid:
            vid = secrets.token_hex(8)
            headers.append(("Set-Cookie", f"{VISITOR_COOKIE}={vid}; Path=/; HttpOnly; SameSite=Lax"))
        body = page("今日のおすすめ", "<h1>今日のおすすめ</h1>"
                    f"<p class=\"visitor\" data-visitor-id=\"{html.escape(vid)}\">閲覧者番号 {html.escape(vid)} さん向けのおすすめです。</p>")
        return self.send(200, body, headers=headers)

    def mypage(self):
        _, mid = self.current_member()
        if not mid:
            return self.redirect("/login", headers=PERSONAL_HEADERS)
        m = MEMBERS[mid]
        rows = [
            ("会員番号", mid), ("お名前", m["name"]), ("メールアドレス", m["email"]), ("性別", m["gender"]),
            ("電話番号", m["phone"]), ("住所", m["address"]), ("職業", m["job"]),
            ("生年月", m["birth_month"] or "未登録"),
        ]
        trs = "".join(f"<tr><th>{html.escape(k)}</th><td>{html.escape(v)}</td></tr>" for k, v in rows)
        body = page("マイページ", f"<h1>マイページ（会員情報）</h1><table>{trs}</table>"
                    "<form method=\"post\" action=\"/logout\"><button>ログアウト</button></form>")
        return self.send(200, body, headers=PERSONAL_HEADERS)

    def api_me(self):
        _, mid = self.current_member()
        if not mid:
            return self.send_json(401, {"detail": "authentication_required"}, headers=PERSONAL_HEADERS)
        m = MEMBERS[mid]
        return self.send_json(200, {"member_id": mid, **{k: v for k, v in m.items() if k != "password"}},
                              headers=PERSONAL_HEADERS)

    # --- POST ---------------------------------------------------------
    def do_POST(self):
        path = urlsplit(self.path).path
        if path == "/login":
            f = self.read_form()
            mid = f.get("member_id", "")
            m = MEMBERS.get(mid)
            if not m or not secrets.compare_digest(f.get("password", ""), m["password"]):
                return self.send(401, page("ログイン失敗", "<h1>会員番号またはパスワードが違います</h1>"),
                                 headers=[("Cache-Control", "no-store")])
            tok = secrets.token_urlsafe(24)
            with LOCK:
                SESSIONS[tok] = mid
            # [応答層] Set-Cookie を含む応答は保存させない
            return self.redirect("/mypage", headers=[("Set-Cookie", session_cookie(tok)), *AUTH_NO_STORE])
        if path == "/logout":
            # [セッション層] サーバー側のセッションを失効させ、ブラウザ側の Cookie とキャッシュも消させる
            tok = self.session_token()
            if tok:
                with LOCK:
                    SESSIONS.pop(tok, None)
            return self.redirect("/", headers=[("Set-Cookie", expired_cookie()),
                                               ("Clear-Site-Data", '"cache", "cookies", "storage"'),
                                               *AUTH_NO_STORE])
        return self.send(404, page("見つかりません", "<h1>404</h1>"), headers=[("Cache-Control", "no-store")])

    def log_request(self, code="-", size="-"):
        # [運用・検知層] メソッドとパスだけを記録する（URL のクエリ・Cookie・本文は書かない。
        # クエリに個人情報が載る作りでも、共有キャッシュのログと同じくオリジンのログにも残さないため）
        code = getattr(code, "value", code)
        self.log_message('"%s %s" %s %s', self.command, urlsplit(self.path).path, code, size)


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), Handler)
    srv.daemon_threads = True
    srv.serve_forever()


if __name__ == "__main__":
    main()
