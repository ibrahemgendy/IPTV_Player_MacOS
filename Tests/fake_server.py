"""Fake Xtream Codes server for testing. Usage: fake_server.py PORT MEDIA_DIR"""
import base64, json, os, re, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
PORT, MEDIA = int(sys.argv[1]), sys.argv[2]
lock = threading.Lock(); open_streams = 0; peak = 0; cut_once = set(); requests = []; api_calls = []; limited = 0; page = False; strict = 0.0; last_ok = 0.0; seen = {}
b64 = lambda s: base64.b64encode(s.encode()).decode()

def api(q):
    if q.get("username") != "demo" or q.get("password") != "p+s/1 &x": return {"user_info": {"auth": 0}}
    a, now = q.get("action"), int(time.time())
    cats = lambda *n: [{"category_id": str(i + 1), "category_name": x, "parent_id": 0} for i, x in enumerate(n)]
    if a is None:
        return {"user_info": {"auth": 1, "status": "Active", "exp_date": str(now + 86400 * 90), "max_connections": "1",
                              "allowed_output_formats": ["m3u8", "ts"]}, "server_info": {}}
    if a == "get_live_categories": return cats("News", "Sports")
    if a == "get_vod_categories": return cats("Action", "Drama")
    if a == "get_series_categories": return cats("Shows")
    if a == "get_live_streams":
        return [{"stream_id": i if i % 2 else str(i), "name": f"Test Channel {i}", "stream_icon": None if i % 3 else "", "category_id": str(1 + i % 2)} for i in range(1, 41)]
    if a == "get_vod_streams":
        names = {1: ("Sample Film MP4", "mp4"), 2: ("Sample Film MKV", "mkv"), 3: ("Mislabelled Film", "mp4"), 4: ("Dropping Film", "mkv"), 5: ("Missing Film", "mkv")}
        out = [{"stream_id": k, "name": n, "category_id": "1", "container_extension": e, "rating": "7.4"} for k, (n, e) in names.items()]
        return out + [{"stream_id": i, "name": f"Café Movie {i}", "category_id": 2, "container_extension": "mp4", "rating": 0} for i in range(100, 160)]
    if a == "get_series": return [{"series_id": 9, "name": "Sample Show", "category_id": "1", "cover": "", "plot": "A test show.", "rating": "8"}]
    if a == "get_vod_info": return {"info": {"plot": "A colourful block crosses the screen.", "genre": "Test", "duration": "00:01:00"}, "movie_data": {}}
    if a == "get_series_info":
        return {"info": {"plot": "A test show."}, "episodes": {"1": [{"id": str(20 + n), "episode_num": n, "title": f"Part {n}", "container_extension": "mp4", "info": []} for n in (1, 2)],
                "2": [{"id": 23, "episode_num": "1", "title": "Return", "container_extension": "mp4", "info": {"duration": "00:00:08"}}]}}
    if a == "get_short_epg":
        return {"epg_listings": [{"title": b64("Evening News"), "description": b64("x"), "start_timestamp": str(now - 900), "stop_timestamp": str(now + 900)},
                                 {"title": b64("Late Film"), "description": "", "start_timestamp": now + 900, "stop_timestamp": now + 6000}]}
    return []

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def body(self, data, kind, code=200):
        self.send_response(code); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        global open_streams, peak, limited, strict, last_ok, page
        u = urlparse(self.path); q = {k: v[0] for k, v in parse_qs(u.query).items()}
        if u.path == "/stats":
            with lock: d = {"peak": peak, "open": open_streams, "requests": requests[-40:], "api": api_calls}
            return self.body(json.dumps(d).encode(), "application/json")
        if u.path == "/limit": limited = int(q["n"]); page = "page" in q; strict = float(q.get("strict", 0)); api_calls.clear(); return self.body(b"ok", "text/plain")
        if u.path == "/player_api.php":
            api_calls.append(f"{time.time():.2f} {q.get('action', 'login')}")
            too_soon = strict and time.time() - last_ok < strict
            if not too_soon and limited == 0: last_ok = time.time()
            if limited > 0 or too_soon:
                limited = max(0, limited - 1)
                if page:
                    b = f"<!DOCTYPE html><html><title>Blocked</title>{self.path} p+s/1 &x p%2bs%2f1%20%26x p+s/1 &amp;x p%2Bs%2F1+%26x</html>".encode()
                    self.send_response(429); self.send_header("Content-Type", "text/html"); self.send_header("Set-Cookie", "id=secretcookie"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
                self.send_response(429); self.send_header("Retry-After", "2"); self.send_header("Content-Length", "0"); self.end_headers(); return
        if u.path == "/player_api.php": return self.body(json.dumps(api(q)).encode(), "application/json")
        if m := re.fullmatch(r"/hls/(\w+\.ts)", u.path): return self.body(open(f"{MEDIA}/hls/{m[1]}", "rb").read(), "video/mp2t")
        m = re.fullmatch(r"/(live|movie|series)/demo/p\+s%2F1%20&x/(\d+)\.(\w+)", u.path)
        if not m: return self.body(b"no", "text/plain", 404)
        kind, sid, ext = m[1], int(m[2]), m[3]
        with lock: requests.append(f"{kind}/{sid}.{ext} {self.headers.get('Range', '')}")
        if kind == "live" and ext == "m3u8":
            segs = sorted(os.listdir(f"{MEDIA}/hls")); seq = int(time.time() / 4)
            lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:5", f"#EXT-X-MEDIA-SEQUENCE:{seq}", f"#EXT-X-DISCONTINUITY-SEQUENCE:{seq // len(segs)}"]
            for i in range(seq, seq + 5):
                if i % len(segs) == 0 and i != seq: lines.append("#EXT-X-DISCONTINUITY")
                lines += ["#EXTINF:4.0,", f"/hls/{segs[i % len(segs)]}"]
            return self.body("\n".join(lines).encode(), "application/vnd.apple.mpegurl")
        if sid == 5: return self.body(b"gone", "text/plain", 404)
        if 7 <= sid <= 12 and kind == "movie": return self.download(sid)
        name = "film.ts" if kind == "live" else "short.mp4" if kind == "series" else "film_sub.mp4" if sid == 6 else "wide.mp4" if sid == 13 else "bars.mp4" if sid == 14 else "film.mkv" if sid in (2, 3, 4) else "film.mp4"
        path = f"{MEDIA}/{name}"; size = os.path.getsize(path)
        with lock:
            open_streams += 1; peak = max(peak, open_streams)
            requests[-1] += f" [open {open_streams} at {time.time() % 1000:.2f}]"
        try:
            if kind == "live":   # endless, paced, and cut after 6 s the first time channel 2 is opened
                self.send_response(200); self.send_header("Content-Type", "video/mp2t"); self.send_header("Connection", "close"); self.end_headers()
                self.close_connection = True
                data = open(path, "rb").read(); chunk = 188 * 100; start = time.time(); sent = 0; rate = size / 60
                cut = sid == 2 and "l2" not in cut_once; cut_once.add(f"l{sid}")
                while sent < size:
                    if cut and time.time() - start > 6: return
                    self.wfile.write(data[sent:sent + chunk]); sent += chunk
                    time.sleep(max(0, sent / rate - 3 - (time.time() - start)))
                return
            a, b = 0, size - 1
            if r := re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", "")): a = int(r[1]); b = min(int(r[2]) if r[2] else b, b)
            self.send_response(206 if "Range" in self.headers else 200)
            self.send_header("Content-Type", "video/mp4"); self.send_header("Accept-Ranges", "bytes"); self.send_header("Content-Length", str(b - a + 1))
            if "Range" in self.headers: self.send_header("Content-Range", f"bytes {a}-{b}/{size}")
            self.end_headers()
            with open(path, "rb") as f:
                f.seek(a); left = b - a + 1
                while left > 0:
                    if sid == 4 and "m4" not in cut_once and f.tell() > size // 3: cut_once.add("m4"); self.close_connection = True; return
                    d = f.read(min(65536, left)); self.wfile.write(d); left -= len(d)
        except (BrokenPipeError, ConnectionResetError): self.close_connection = True
        finally:
            with lock: open_streams -= 1; requests.append(f"closed {kind}/{sid} at {time.time() % 1000:.2f}")
def download(self, sid):
    """7 slow, 8 cut off twice, 9 limited first, 10 no resume support and cut once, 11 a web page, 12 file changes size"""
    global open_streams, peak
    n = seen[sid] = seen.get(sid, 0) + 1
    if sid == 9 and n == 1: self.send_response(429); self.send_header("Content-Length", "0"); self.end_headers(); return
    if sid == 11: return self.body(b"<html>blocked</html>", "text/html")
    data = open(f"{MEDIA}/film.mp4", "rb").read()
    if sid == 12 and n > 1: data = data[:500000]
    size = len(data); a = 0; r = re.match(r"bytes=(\d+)-", self.headers.get("Range", ""))
    if r and sid != 10: a = int(r[1])
    if a >= size: self.send_response(416); self.send_header("Content-Range", f"bytes */{size}"); self.send_header("Content-Length", "0"); self.end_headers(); return
    with lock: open_streams += 1; peak = max(peak, open_streams); requests.append(f"download/{sid} [open {open_streams}]")
    try:
        self.send_response(206 if a else 200); self.send_header("Content-Type", "video/mp4"); self.send_header("Content-Length", str(size - a))
        if a: self.send_header("Content-Range", f"bytes {a}-{size - 1}/{size}")
        self.end_headers(); sent = a
        limit = a + size // 3 if (sid == 8 and n <= 2) or (sid in (10, 12) and n == 1) else size
        while sent < limit:
            self.wfile.write(data[sent:min(sent + 15000, limit)]); sent += 15000
            time.sleep(0.1 if sid == 7 else 0.005)
        if limit < size: self.close_connection = True
    except (BrokenPipeError, ConnectionResetError): self.close_connection = True
    finally:
        with lock: open_streams -= 1
H.download = download
class Server(ThreadingHTTPServer):
    def handle_error(self, *a): pass   # players hang up mid-reply all the time
Server(("127.0.0.1", PORT), H).serve_forever()
