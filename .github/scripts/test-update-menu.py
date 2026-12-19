import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import sys
import threading


app, feed = map(Path, sys.argv[1:])
served = threading.Event()


class FeedHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?")[0] != "/appcast.xml":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/rss+xml")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(feed.read_bytes())
        served.set()


def launch(bundle, phase):
    print(f"Checking updater menu: {phase}", flush=True)
    result = subprocess.run(
        [bundle / "Contents/MacOS/PullList", "-AppleLanguages", "(en)"],
        env={
            "HOME": os.environ["HOME"],
            "PATH": os.environ["PATH"],
            "DYLD_INSERT_LIBRARIES": str(Path("menu.dylib").resolve()),
            "MENU_TEST": phase,
            "PULL_LIST_SCREENSHOTS": os.environ.get("PULL_LIST_SCREENSHOTS", ""),
        },
        timeout=45,
        check=True,
        stdout=subprocess.PIPE,
    )
    if b"Menu test passed" not in result.stdout.splitlines():
        raise RuntimeError(f"App exited before completing {phase}")


launch(Path("manual.app"), "manual")
with HTTPServer(("127.0.0.1", 0), FeedHandler) as server:
    url = f"http://127.0.0.1:{server.server_port}/appcast.xml"
    subprocess.run(["plutil", "-replace", "SUFeedURL", "-string", url, app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    launch(app, "disable")
    served.clear()
    launch(app, "check")
    if not served.is_set():
        raise RuntimeError("Manual check did not request the signed feed")
