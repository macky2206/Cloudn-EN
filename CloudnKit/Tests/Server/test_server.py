#!/usr/bin/env python3
"""Local server for download engine integration tests: Range, no Range, slow, HLS."""
import http.server, re, sys, time, socketserver

def payload(size):
    return bytes((i * 7 + 3) % 251 for i in range(size))

CACHE = {}

def data_for(size):
    if size not in CACHE:
        CACHE[size] = payload(size)
    return CACHE[size]

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send_bytes(self, status, body, extra=None):
        self.send_response(status)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            slow = "slow=1" in self.path
            step = 64 * 1024
            for i in range(0, len(body), step):
                try:
                    self.wfile.write(body[i:i + step])
                except (BrokenPipeError, ConnectionResetError):
                    return
                if slow:
                    time.sleep(0.05)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = self.path.split("?")[0]
        m = re.match(r"^/(file|norange)/(\d+)$", path)
        if m:
            data = data_for(int(m.group(2)))
            rng = self.headers.get("Range")
            if m.group(1) == "file" and rng:
                r = re.match(r"bytes=(\d+)-(\d*)", rng)
                start = int(r.group(1))
                end = int(r.group(2)) if r.group(2) else len(data) - 1
                end = min(end, len(data) - 1)
                if start >= len(data):
                    return self.send_bytes(416, b"", {"Content-Range": f"bytes */{len(data)}"})
                return self.send_bytes(206, data[start:end + 1], {
                    "Content-Range": f"bytes {start}-{end}/{len(data)}", "Accept-Ranges": "bytes",
                    "Content-Type": "application/octet-stream"})
            return self.send_bytes(200, data, {"Content-Type": "application/octet-stream"})
        # The old link can only serve the first segment. The replacement can
        # only serve the second, so a successful join proves reuse on disk.
        renewed = re.fullmatch(r"/stream/(oldsignature|newsignature)/video/\d{10}/123456/(master.m3u8|a.ts|b.ts)", path)
        if renewed:
            old = renewed.group(1) == "oldsignature"
            part = renewed.group(2)
            if part == "master.m3u8":
                return self.send_bytes(200, b"#EXTM3U\n#EXTINF:4,\na.ts\n#EXTINF:4,\nb.ts\n#EXT-X-ENDLIST\n")
            if (part == "a.ts") != old:
                return self.send_bytes(404, b"gone")
            return self.send_bytes(200, (b"G" + part[0].encode() * 187) * 5)
        if path == "/hls/burst.m3u8":
            if self.headers.get("Cache-Control") == "no-cache":
                return self.send_bytes(404, b"playlist expired")
            lines = ["#EXTM3U"] + [f"#EXTINF:4,\nburst{i}.ts" for i in range(10)] + ["#EXT-X-ENDLIST"]
            return self.send_bytes(200, "\n".join(lines).encode())
        m = re.match(r"^/hls/burst(\d+)\.ts$", path)
        if m:
            i = int(m.group(1))
            if i in (4, 7) and self.headers.get("Accept-Encoding") != "identity":
                return self.send_bytes(200, b"busy", {"Content-Type": "text/plain"})
            return self.send_bytes(200, (bytes([0x47]) + bytes([i]) * 187) * 5)
        if path in ("/hls/expired.m3u8", "/hls/error-page.m3u8", "/hls/always-bad.m3u8"):
            # A revalidated playlist replaces stale CDN URLs. Also change
            # segment zero to exercise resuming across a shifted playlist.
            fresh = self.headers.get("Cache-Control") == "no-cache"
            first, second = "seg0.ts", "missing.ts" if path == "/hls/expired.m3u8" else "error.ts"
            if fresh and path != "/hls/always-bad.m3u8":
                first, second = "seg2.ts", "seg3.ts"
            return self.send_bytes(200, f"#EXTM3U\n#EXTINF:4,\n{first}\n#EXTINF:4,\n{second}\n#EXT-X-ENDLIST\n".encode())
        if path == "/hls/error.ts":
            return self.send_bytes(200, b"<!doctype html><html>Expired</html>")
        if path == "/hls/master.m3u8":
            body = b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100000\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nmedia.m3u8\n"
            return self.send_bytes(200, body, {"Content-Type": "application/vnd.apple.mpegurl"})
        if path == "/hls/media.m3u8":
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:0"]
            for i in range(5):
                lines += ["#EXTINF:4.0,", f"seg{i}.ts"]
            lines.append("#EXT-X-ENDLIST")
            return self.send_bytes(200, ("\n".join(lines) + "\n").encode())
        m = re.match(r"^/hls/seg(\d+)\.ts$", path)
        if m:
            # 5 TS packets (sync byte 0x47 + segment number) per segment
            return self.send_bytes(200, (bytes([0x47]) + bytes([int(m.group(1))]) * 187) * 5)
        if path == "/1/clouddrive/share/sharepage/detail":
            q = self.path
            assert "stoken=ST%2B%2F%3D" in q, q
            files = [{"fid": "d1", "file_name": "目录", "dir": True, "pdir_fid": "0"},
                     {"fid": "f1", "file_name": "a.mp4", "size": 10, "dir": False, "pdir_fid": "0", "share_fid_token": "tok1"}]
            return self.send_json({"status": 200, "data": {"list": files}})
        if path == "/1/clouddrive/file/sort":
            assert "pdir_fid=0" in self.path, self.path
            files = [{"fid": "d9", "file_name": "我的文件夹", "dir": True}, {"fid": "f9", "file_name": "a.txt", "dir": False}]
            return self.send_json({"status": 200, "data": {"list": files}})
        if path == "/1/clouddrive/task":
            assert "task_id=t1" in self.path, self.path
            return self.send_json({"status": 200, "data": {"status": 2, "finished_at": 1, "save_as": {"save_as_top_fids": ["n1"]}}})
        if path == "/forbidden":
            return self.send_bytes(403, b"no")
        self.send_bytes(404, b"not found")

    def do_POST(self):
        import json
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        path = self.path.split("?")[0]
        if path == "/1/clouddrive/share/sharepage/token":
            if body.get("passcode") != "abcd":
                return self.send_json({"status": 400, "code": 41008, "message": "提取码错误"})
            return self.send_json({"status": 200, "data": {"stoken": "ST+/=", "title": "测试分享"}})
        if path == "/1/clouddrive/file/download":
            if body.get("fids_token") != ["tok1"] or body.get("stoken") != "ST+/=":
                return self.send_json({"status": 400, "code": 41020, "message": "bad token"})
            if "Cookie" in self.headers and "__pus=" in self.headers["Cookie"]:
                return self.send_json({"status": 200, "data": [{"fid": "f1", "file_name": "a.mp4", "download_url": "https://cdn/login", "size": 10}]},
                                      {"Set-Cookie": "__puus=renewed; Path=/; Domain=127.0.0.1"})
            return self.send_json({"status": 200, "data": [{"fid": "f1", "file_name": "a.mp4", "download_url": "https://cdn/guest", "size": 10}]},
                                  {"Set-Cookie": "__pugs=guest123; Path=/; Expires=Wed, 21 Oct 2026 07:28:00 GMT; HttpOnly"})
        if path == "/1/clouddrive/share/sharepage/save":
            ok = (body.get("fid_list") == ["f1"] and body.get("fid_token_list") == ["tok1"] and body.get("to_pdir_fid") == "d9"
                  and body.get("stoken") == "ST+/=" and body.get("pdir_fid") == "0")
            if not ok:
                return self.send_json({"status": 400, "code": 1, "message": "bad save body: %s" % json.dumps(body)})
            return self.send_json({"status": 200, "data": {"task_id": "t1"}})
        self.send_bytes(404, b"")

    def send_json(self, obj, extra=None):
        import json
        headers = {"Content-Type": "application/json"}
        headers.update(extra or {})
        self.send_bytes(200, json.dumps(obj).encode(), headers)

class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    Server(("127.0.0.1", port), Handler).serve_forever()
