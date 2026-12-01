#!/usr/bin/env python3
"""Gofile helper adapted from sheikhmehraann/GoFile-TO-GoFile.

Uses Python stdlib + Node.js (preinstalled on GitHub runners) to:
  1. Resolve direct download URL + guest token for any gofile.io/d/<id> link in parallel.
  2. Probe Gofile storage servers in parallel (warm-RTT) to pick the fastest upload endpoints.
"""

import http.client
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

WT_URL = "https://gofile.io/js/wt.obf.js"
API_BASE = "https://api.gofile.io"
USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)


def fetch_wt_js(force_refresh: bool = False) -> str:
    cache_path = os.path.join(tempfile.gettempdir(), "gofile_wt_obf.js")
    if not force_refresh and os.path.exists(cache_path):
        if time.time() - os.path.getmtime(cache_path) < 14400:
            with open(cache_path, "r", encoding="utf-8") as f:
                return f.read()

    req = urllib.request.Request(WT_URL, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=12) as resp:
        content = resp.read().decode("utf-8")
    try:
        with open(cache_path, "w", encoding="utf-8") as f:
            f.write(content)
    except OSError:
        pass
    return content


def generate_wt(account_token: str, force_refresh: bool = False, js_source: str | None = None) -> str:
    node_bin = shutil.which("node")
    if not node_bin:
        raise RuntimeError("Node.js is required to generate Gofile website token")

    if js_source is None or force_refresh:
        js_source = fetch_wt_js(force_refresh=force_refresh)

    wrapper = f"""
var window = (typeof globalThis !== 'undefined') ? globalThis : this;
var globalThis = window;
var navigator = {{
    userAgent: {json.dumps(USER_AGENT)},
    language: 'en-US',
    languages: ['en-US', 'en'],
    platform: 'Win32'
}};
var document = {{ referrer: '', cookie: '', title: 'Gofile' }};
var location = {{ href: 'https://gofile.io', hostname: 'gofile.io', origin: 'https://gofile.io', pathname: '/', search: '', protocol: 'https:' }};

{js_source}

var generate = globalThis.generateWT || window.generateWT || (typeof generateWT !== 'undefined' ? generateWT : null);
if (typeof generate !== 'function') process.exit(1);
process.stdout.write(String(generate({json.dumps(account_token)})).trim());
"""
    with tempfile.NamedTemporaryFile(mode="w", suffix=".js", delete=False, encoding="utf-8") as tf:
        tf.write(wrapper)
        tmp_path = tf.name
    try:
        res = subprocess.run([node_bin, tmp_path], capture_output=True, text=True, timeout=12)
        out = res.stdout.strip()
        if res.returncode == 0 and len(out) == 64:
            return out
    finally:
        try:
            os.remove(tmp_path)
        except OSError:
            pass

    if not force_refresh:
        return generate_wt(account_token, force_refresh=True)
    raise RuntimeError("Failed to generate Gofile WT token")


def create_guest_token(retries: int = 3) -> str:
    req = urllib.request.Request(
        f"{API_BASE}/accounts",
        data=b"{}",
        headers={"User-Agent": USER_AGENT, "Content-Type": "application/json"},
        method="POST",
    )
    for attempt in range(1, retries + 1):
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                if data.get("status") == "ok":
                    return data["data"]["token"]
        except (urllib.error.HTTPError, urllib.error.URLError) as e:
            if attempt < retries:
                time.sleep(0.75 * attempt)
                continue
            raise RuntimeError(f"Failed to create Gofile guest account: {e}") from e
    raise RuntimeError("Failed to create Gofile guest account")


def extract_content_id(link: str) -> str:
    m = re.search(r"gofile\.io/(?:d/|\?c=)([a-zA-Z0-9_-]+)", link)
    if not m:
        raise ValueError(f"Invalid Gofile link: {link}")
    return m.group(1)


def collect_files(cid: str, token: str, js_source: str | None = None, retries: int = 3) -> list:
    files = []
    page = 1
    while True:
        data = None
        for attempt in range(1, retries + 1):
            wt = generate_wt(token, force_refresh=(attempt > 1), js_source=js_source if attempt == 1 else None)
            qs = urllib.parse.urlencode(
                {"page": str(page), "pageSize": "100", "sortField": "createTime", "sortDirection": "-1"}
            )
            url = f"{API_BASE}/contents/{urllib.parse.quote(cid)}?{qs}"
            headers = {
                "User-Agent": USER_AGENT,
                "Authorization": f"Bearer {token}",
                "X-Website-Token": wt,
                "X-BL": "en-US",
                "Origin": "https://gofile.io",
                "Referer": f"https://gofile.io/d/{cid}",
            }
            req = urllib.request.Request(url, headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=15) as resp:
                    data = json.loads(resp.read().decode("utf-8"))
                    break
            except urllib.error.HTTPError as e:
                body = e.read().decode("utf-8", errors="ignore")
                if attempt < retries and (e.code in (401, 429, 500, 502, 503, 504) or "error-notPremium" in body):
                    time.sleep(0.75 * attempt)
                    continue
                raise RuntimeError(f"Gofile API HTTP {e.code}: {body}")

        payload = data.get("data", {})
        if payload.get("type") == "file":
            files.append({"name": payload.get("name", ""), "size": payload.get("size", 0), "link": payload.get("link", "")})
            break

        for child_id, child in (payload.get("children") or {}).items():
            ctype = child.get("type")
            if ctype == "file" and child.get("link"):
                files.append({"name": child.get("name", ""), "size": child.get("size", 0), "link": child.get("link", "")})
            elif ctype == "folder":
                files.extend(collect_files(child.get("code") or child_id, token, js_source=js_source, retries=retries))

        if not (data.get("metadata") or {}).get("hasNextPage", False):
            break
        page += 1
    return files


def cmd_resolve(link: str) -> None:
    cid = extract_content_id(link)
    env_token = os.getenv("GOFILE_TOKEN", "").strip()

    # Fetch guest token and wt.obf.js concurrently to cut startup latency in half
    with ThreadPoolExecutor(max_workers=2) as pool:
        wt_fut = pool.submit(fetch_wt_js, False)
        tok_fut = None if env_token else pool.submit(create_guest_token)
        js_source = wt_fut.result()
        token = env_token or tok_fut.result()

    files = collect_files(cid, token, js_source=js_source)
    if not files:
        raise RuntimeError(f"No downloadable files found in Gofile folder: {cid}")
    best = max(files, key=lambda f: int(f.get("size") or 0))
    print(json.dumps({"token": token, "link": best["link"], "name": best["name"], "size": best["size"], "ua": USER_AGENT}))


def probe_server(name: str):
    host = f"{name}.gofile.io"
    ctx = ssl.create_default_context()
    conn = None
    try:
        conn = http.client.HTTPSConnection(host, timeout=3.0, context=ctx)
        t0 = time.perf_counter()
        conn.request("HEAD", "/", headers={"User-Agent": USER_AGENT, "Connection": "keep-alive"})
        resp = conn.getresponse()
        resp.read()
        first_ms = (time.perf_counter() - t0) * 1000.0
        # Measure warm RTT on the reused TLS socket when possible
        try:
            t1 = time.perf_counter()
            conn.request("HEAD", "/", headers={"User-Agent": USER_AGENT, "Connection": "close"})
            resp2 = conn.getresponse()
            resp2.read()
            warm_ms = (time.perf_counter() - t1) * 1000.0
            return name, warm_ms
        except Exception:
            return name, first_ms
    except Exception:
        return name, 99999.0
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def rank_servers(zone: str = "auto") -> list[str]:
    req = urllib.request.Request(f"{API_BASE}/servers", headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            servers = json.loads(resp.read().decode("utf-8")).get("data", {}).get("servers", [])
    except Exception:
        return ["upload"]

    if zone != "auto":
        filtered = [s for s in servers if s.get("zone", "").lower() == zone.lower()]
        if filtered:
            servers = filtered

    names = [s["name"] for s in servers if s.get("name")]
    if not names:
        return ["upload"]

    results = []
    with ThreadPoolExecutor(max_workers=min(24, len(names))) as pool:
        for fut in as_completed([pool.submit(probe_server, n) for n in names]):
            results.append(fut.result())
    results.sort(key=lambda x: x[1])
    good = [name for name, ms in results if ms < 99999.0]
    return good if good else names[:3]


def cmd_best_server(zone: str = "auto", count: int = 1) -> None:
    ranked = rank_servers(zone)
    for srv in ranked[:count]:
        print(srv)


def main() -> None:
    if len(sys.argv) < 2:
        print("Usage: gofile_helper.py <resolve <url> | best-server [zone] | best-servers [zone] [count]>", file=sys.stderr)
        sys.exit(1)
    cmd = sys.argv[1]
    if cmd == "resolve" and len(sys.argv) >= 3:
        cmd_resolve(sys.argv[2])
    elif cmd == "best-server":
        cmd_best_server(sys.argv[2] if len(sys.argv) >= 3 else "auto", count=1)
    elif cmd == "best-servers":
        zone = sys.argv[2] if len(sys.argv) >= 3 else "auto"
        count = int(sys.argv[3]) if len(sys.argv) >= 4 else 3
        cmd_best_server(zone, count=max(1, count))
    else:
        print("Invalid arguments", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
