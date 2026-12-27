#!/usr/bin/env python3
"""A web server that behaves badly on purpose, for testing network playback.

test-server.py FOLDER [--rate BYTES_PER_SECOND] [--drop-after BYTES] [--no-ranges] [--quit-after SECONDS]
Prints its port. Supports ranges, unless told not to. --drop-after cuts every connection after that many bytes."""
import argparse, http.server, os, re, sys, threading, time

args = argparse.ArgumentParser()
args.add_argument("folder"); args.add_argument("--rate", type=float); args.add_argument("--drop-after", type=int); args.add_argument("--no-ranges", action="store_true"); args.add_argument("--quit-after", type=float)
args = args.parse_args()

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def do_GET(self):
        path = os.path.join(args.folder, os.path.basename(self.path))
        if not os.path.isfile(path): return self.send_error(404)
        size = os.path.getsize(path)
        match = re.match(r"bytes=(\d+)-(\d*)", "" if args.no_ranges else self.headers.get("Range", ""))
        start = int(match[1]) if match else 0
        end = int(match[2]) if match and match[2] else size - 1
        if start >= size: return self.send_error(416)
        self.send_response(206 if match else 200)
        self.send_header("Content-Length", str(end - start + 1))
        if not args.no_ranges: self.send_header("Accept-Ranges", "bytes")
        if match: self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        began, sent = time.time(), 0
        with open(path, "rb") as f:
            f.seek(start)
            while start + sent <= end:
                if args.drop_after and sent >= args.drop_after:
                    self.close_connection = True
                    return self.connection.close()
                block = f.read(min(16384, end - start - sent + 1))
                try: self.wfile.write(block)
                except OSError: return
                sent += len(block)
                if args.rate: time.sleep(max(0, sent / args.rate - (time.time() - began)))

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(server.server_port, flush=True)
if args.quit_after: threading.Timer(args.quit_after, lambda: os._exit(0)).start()
server.serve_forever()
