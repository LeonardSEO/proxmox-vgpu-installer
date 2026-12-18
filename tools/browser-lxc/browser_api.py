#!/usr/bin/env python3
"""Loopback-only Browser Download API for the isolated vGPU browser LXC."""
import json
import os
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import unquote, urlparse

from fastapi import FastAPI, HTTPException, Query

app = FastAPI(title="vGPU Browser Download API", docs_url=None, redoc_url=None)
RUN_HOME = Path(os.environ.get("BROWSER_HOME", "/home/user"))
DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", str(RUN_HOME / "Downloads")))
PROFILE_DIR = Path(os.environ.get("CHROMIUM_PROFILE", "/tmp/vgpu-browser-profile"))
CHROMIUM_BIN = os.environ.get("CHROMIUM_BIN", "chromium-browser")
DISPLAY = os.environ.get("DISPLAY", ":99")
ALLOWED_HOSTS = {
    h.strip().lower()
    for h in os.environ.get("BROWSER_ALLOWED_HOSTS", "alist.homelabproject.cc").split(",")
    if h.strip()
}
NO_SANDBOX = os.environ.get("BROWSER_NO_SANDBOX", "0") == "1"
state = {}


def safe_filename(value: str) -> str:
    value = Path(unquote(value)).name.strip()
    if not value or value in {".", ".."} or re.search(r"[\x00-\x1f/\\\\]", value):
        raise ValueError("invalid filename")
    return value


def checked_url(url: str) -> str:
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname:
        raise ValueError("url must use https")
    if parsed.hostname.lower() not in ALLOWED_HOSTS:
        raise ValueError("host is not in BROWSER_ALLOWED_HOSTS")
    return url


def start_browser(url: str, filename: str) -> int:
    DOWNLOAD_DIR.mkdir(parents=True, exist_ok=True)
    PROFILE_DIR.mkdir(parents=True, exist_ok=True)
    prefs_dir = PROFILE_DIR / "Default"
    prefs_dir.mkdir(parents=True, exist_ok=True)
    (prefs_dir / "Preferences").write_text(
        json.dumps({"download": {"default_directory": str(DOWNLOAD_DIR), "prompt_for_download": False}}),
        encoding="utf-8",
    )
    cmd = [
        CHROMIUM_BIN,
        f"--display={DISPLAY}",
        "--disable-dev-shm-usage",
        "--disable-gpu",
        "--no-first-run",
        "--no-default-browser-check",
        f"--user-data-dir={PROFILE_DIR}",
        "--start-maximized",
        url,
    ]
    if NO_SANDBOX:
        cmd.insert(2, "--no-sandbox")
    proc = subprocess.Popen(cmd, cwd=str(RUN_HOME), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    state[filename] = {"status": "browser_started", "pid": proc.pid, "started": int(time.time())}
    return proc.pid


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/api/download")
def download(url: str = Query(...)):
    try:
        checked_url(url)
        filename = safe_filename(Path(urlparse(url).path).name or "downloaded-file")
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    pid = start_browser(url, filename)
    return JSONResponse({"ok": True, "filename": filename, "pid": pid})


@app.get("/api/check")
def check(filename: str = Query(...)):
    try:
        filename = safe_filename(filename)
    except ValueError:
        raise HTTPException(status_code=400, detail="invalid filename")
    path = DOWNLOAD_DIR / filename
    if path.is_file() and path.stat().st_size > 0:
        return {"exists": True, "status": "ready", "size": path.stat().st_size, "path": str(path)}
    return {"exists": False, "status": state.get(filename, {}).get("status", "not_found")}
