#!/usr/bin/env python3
"""本機假 LINE 伺服器：模擬授權頁、token 端點與優惠券 API，只供模擬器／除錯版驗證用（不連任何真實 LINE 端點）。

用法：  python3 scripts/fake_line_server.py [--port 8765] [--fail503 3] [--result WON] [--lifetime 3600]
App（Debug 組態）啟動參數：  --fake-line http://127.0.0.1:8765

行為
  GET  /oauth2/v2.1/authorize   假登入頁（HTML），按「以 X 登入」→ 302 到 https://coupon.line-apps.com/liff/?code=…&state=…（App 會攔截，不會真的載入）
  POST /oauth2/v2.1/token       驗證欄位形狀與 PKCE（sha256(code_verifier) 必須等於授權時的 code_challenge），回假 id_token（沒有簽章）
  GET  /api/v2/coupon/{key}     需要 Bearer 假 id_token 且未過期，否則 401；回 userStats.lotteryStatus（抽過才有值）
  POST /api/v2/coupon/{key}/draw 需要 Content-Length（沒有就回 411，模擬 Akamai）；每個（帳號,活動）前 N 次回 503，之後回結果
  GET  /__admin/state           目前收到的請求計數與紀錄（驗證用）
"""
import argparse, base64, hashlib, json, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, urlencode

EXPECTED_REDIRECT = "https://coupon.line-apps.com/liff/?liff.state=%2Fc%2F01M8XYTGFHB9CY3A6K81EQ8YWC"
NAMES = {"1": "小明", "2": "小華", "3": "Alice", "4": "陀螺玩家", "5": "Bey 太郎"}
LOCK = threading.Lock()
STATE = {"authorize": 0, "token": 0, "coupon_get": 0, "draw_posts": 0, "draw_503": 0, "draw_results": [], "errors": [], "log": [], "tokens_issued": []}
CHALLENGES = {}   # code -> code_challenge
DRAWN = {}        # (sub,key) -> status
ATTEMPTS = {}     # (sub,key) -> POST 次數

def b64u(b): return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
def make_jwt(sub, name, lifetime):
    now = int(time.time())
    return ".".join([b64u(json.dumps({"alg": "none", "typ": "JWT"}).encode()),
                     b64u(json.dumps({"iss": "https://fake.line.local", "aud": "1654883387", "sub": sub, "name": name, "iat": now, "exp": now + lifetime}).encode()), "fake"])
def parse_jwt(tok):
    try:
        p = tok.split(".")[1]; p += "=" * (-len(p) % 4)
        return json.loads(base64.urlsafe_b64decode(p))
    except Exception: return None

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    args = None
    def log_message(self, *a): pass
    def send(self, code, body="", ctype="application/json", extra=None):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + ("; charset=utf-8" if ctype.startswith("text") or ctype == "application/json" else ""))
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(data)
    def note(self, what):
        with LOCK: STATE["log"].append(f"{time.strftime('%H:%M:%S')} {self.command} {urlparse(self.path).path} {what}")

    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/oauth2/v2.1/authorize":
            with LOCK: STATE["authorize"] += 1
            required = ["app_id", "client_id", "scope", "state", "response_type", "code_challenge_method", "code_challenge", "liff_sdk_version", "type", "redirect_uri"]
            missing = [k for k in required if k not in q]
            bad = []
            if q.get("redirect_uri", [""])[0] != EXPECTED_REDIRECT: bad.append("redirect_uri")
            if q.get("client_id", [""])[0] != "1654883387" or q.get("app_id", [""])[0] != "1654883387-DxN9w07M": bad.append("ids")
            if "nonce" in q: bad.append("nonce(不應存在)")
            if q.get("code_challenge_method", [""])[0] != "S256": bad.append("method")
            if missing or bad:
                with LOCK: STATE["errors"].append(f"authorize 參數錯誤 missing={missing} bad={bad}")
            ch, st = q.get("code_challenge", [""])[0], q.get("state", [""])[0]
            links = "".join(f'<p><a id="login{i}" href="/oauth2/v2.1/consent?who={i}&state={st}&ch={ch}" style="display:block;padding:16px;margin:10px 0;background:#06c755;color:#fff;border-radius:10px;text-decoration:none;font-size:20px">以「{n}」登入（假 LINE 頁面）</a></p>' for i, n in NAMES.items() if i in ("1", "2", "3"))
            html = f'<html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body style="font-family:-apple-system;padding:24px"><h2>LINE Login（本機假頁面）</h2><p>這是 scripts/fake_line_server.py 提供的測試頁，不是 LINE。</p>{links}<p style="color:#888">授權碼會導向 coupon.line-apps.com/liff/，由 App 攔截。</p></body></html>'
            self.note(f"missing={missing} bad={bad}"); return self.send(200, html, "text/html")
        if u.path == "/oauth2/v2.1/consent":
            who, st, ch = q.get("who", ["1"])[0], q.get("state", [""])[0], q.get("ch", [""])[0]
            code = f"CODE-{who}-{int(time.time()*1000)}"
            with LOCK: CHALLENGES[code] = ch
            self.note(f"consent who={who}")
            return self.send(302, "", "text/plain", {"Location": f"https://coupon.line-apps.com/liff/?liff.state=%2Fc%2Fx&code={code}&state={st}"})
        if u.path.startswith("/api/v2/coupon/"):
            key = u.path.rsplit("/", 1)[-1]
            claims = self.auth()
            if claims is None: return
            with LOCK: STATE["coupon_get"] += 1
            st = DRAWN.get((claims["sub"], key))
            body = {"title": f"假活動 {key[:6]}…", "isLottery": True, "maxTicketPerUser": 1, "bot": {"name": "假店家"}, "userStats": {"lotteryStatus": st}}
            self.note(f"sub={claims['sub']} status={st}"); return self.send(200, json.dumps(body, ensure_ascii=False))
        if u.path == "/__admin/state":
            with LOCK: return self.send(200, json.dumps(STATE, ensure_ascii=False, indent=1))
        self.send(404, '{"message":"not found"}')

    def auth(self):
        h = self.headers.get("Authorization", "")
        claims = parse_jwt(h[7:]) if h.startswith("Bearer ") else None
        if not claims or claims.get("exp", 0) <= time.time():
            self.note("401"); self.send(401, '{"message":"Invalid idToken"}'); return None
        return claims

    def do_POST(self):
        u = urlparse(self.path)
        if u.path == "/oauth2/v2.1/token":
            n = int(self.headers.get("Content-Length", "0")); form = parse_qs(self.rfile.read(n).decode())
            f = {k: v[0] for k, v in form.items()}
            with LOCK: STATE["token"] += 1
            errs = []
            if f.get("grant_type") != "authorization_code": errs.append("grant_type")
            if f.get("client_id") != "1654883387": errs.append("client_id")
            if f.get("appId") != "1654883387-DxN9w07M": errs.append("appId(大小寫不對稱)")
            if f.get("redirect_uri") != EXPECTED_REDIRECT: errs.append("redirect_uri")
            if f.get("id_token_key_type") != "JWK": errs.append("id_token_key_type")
            if "app_id" in f: errs.append("app_id(不應存在)")
            if self.headers.get("Content-Type", "") != "application/x-www-form-urlencoded;charset=UTF-8": errs.append("content-type")
            code, ver = f.get("code", ""), f.get("code_verifier", "")
            ch = CHALLENGES.pop(code, None)
            if ch is None or b64u(hashlib.sha256(ver.encode()).digest()) != ch: errs.append("PKCE 驗證失敗")
            if errs:
                with LOCK: STATE["errors"].append("token 參數錯誤 " + ",".join(errs))
                self.note("400 " + ",".join(errs)); return self.send(400, json.dumps({"error": "invalid_request", "error_description": ",".join(errs)}))
            who = code.split("-")[1]
            tok = make_jwt(f"fake-{who}", NAMES.get(who, f"帳號{who}"), H.args.lifetime)
            with LOCK: STATE["tokens_issued"].append(f"fake-{who}")
            self.note(f"token ok who={who} PKCE ok")
            return self.send(200, json.dumps({"access_token": "NOT-USED-ACCESS", "refresh_token": "NOT-USED-REFRESH", "expires_in": 43200, "id_token": tok, "scope": "openid profile", "token_type": "Bearer"}))
        if u.path.startswith("/api/v2/coupon/") and u.path.endswith("/draw"):
            if self.headers.get("Content-Length") is None:
                self.note("411"); return self.send(411, '{"message":"Length Required"}')
            claims = self.auth()
            if claims is None: return
            key = u.path.split("/")[-2]; k = (claims["sub"], key)
            with LOCK:
                STATE["draw_posts"] += 1; ATTEMPTS[k] = ATTEMPTS.get(k, 0) + 1; n = ATTEMPTS[k]
            if n <= H.args.fail503:
                with LOCK: STATE["draw_503"] += 1
                self.note(f"503 attempt={n}"); return self.send(503, '{"message":"Service Unavailable"}')
            with LOCK:
                DRAWN[k] = H.args.result
                STATE["draw_results"].append({"sub": claims["sub"], "key": key[:8], "status": H.args.result, "attempts": n})
            self.note(f"{H.args.result} attempt={n}")
            return self.send(200, json.dumps({"lotteryStatus": H.args.result, "userTicketId": f"TK-{claims['sub']}-{key[:4]}"}))
        self.send(404, '{"message":"not found"}')

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8765); ap.add_argument("--fail503", type=int, default=0)
    ap.add_argument("--result", default="WON"); ap.add_argument("--lifetime", type=int, default=3600)
    H.args = ap.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", H.args.port), H)
    print(f"fake LINE server on http://127.0.0.1:{H.args.port}", flush=True)
    try: srv.serve_forever()
    except KeyboardInterrupt: pass
