"""Process startup: the launcher's entrypoint.

`main` loads the secret tokens (importing the package has no side effects;
SIGHUP re-reads them), starts the background sweeps that keep the on-disk
audio/screenshot/voice caches bounded, and serves the HTTP handler on a
threaded server. `cleanup_old_files` and `daily_voice_purge` are the sweep
bodies; both run as daemon threads for the life of the process.
"""
import os
import signal
import threading
import time
from datetime import datetime, timedelta
from http.server import ThreadingHTTPServer

from . import auth
from .config import (
    GATE_PASSWORD,
    HOST,
    PERLA_AUDIO_DIR,
    PERLA_FILES_DIR,
    PERLA_SCREENSHOT_DIR,
    PERLA_SENT_FILES_DIR,
    PERLA_VOICE_DIR,
    PORT,
    VOICE_FILE_RE,
)
from .web import CompanionHandler


def cleanup_old_files(directory, max_age_seconds, check_interval=300):
    while True:
        time.sleep(check_interval)
        now = time.time()
        try:
            for f in os.listdir(directory):
                path = os.path.join(directory, f)
                if os.path.isfile(path) and now - os.path.getmtime(path) > max_age_seconds:
                    os.unlink(path)
        except FileNotFoundError:
            pass  # directory not created yet — nothing to clean
        except Exception as e:
            print(f"ERROR: cleanup failed for {directory}: {e}", flush=True)


def daily_voice_purge():
    """Sweep user voice messages once per day, at local midnight — the same
    beat as the perla-promote memory timer, so chat/history voice bubbles live
    for a day and are never referenced after the audio is gone (history then
    falls back to the stored transcript text). Runs once on startup too, so a
    daemon that was off over midnight still converges on the next boot."""
    while True:
        today_midnight = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0)
        try:
            for f in os.listdir(PERLA_VOICE_DIR):
                if not VOICE_FILE_RE.match(f):
                    continue
                path = os.path.join(PERLA_VOICE_DIR, f)
                try:
                    if datetime.fromtimestamp(os.path.getmtime(path)) < today_midnight:
                        os.unlink(path)
                except OSError:
                    pass
        except FileNotFoundError:
            pass
        except Exception as e:
            print(f"ERROR: voice purge failed: {e}", flush=True)
        # Sleep until just after the next midnight.
        now = datetime.now()
        next_midnight = (now + timedelta(days=1)).replace(hour=0, minute=0, second=30, microsecond=0)
        time.sleep(max(60, (next_midnight - now).total_seconds()))


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    # Tokens are read HERE, not at import: importing the package (or any of
    # its modules) must have no side effects. SIGHUP re-reads them so a
    # secrets change takes effect without a restart.
    auth.load_tokens()
    signal.signal(signal.SIGHUP, lambda *_: auth.load_tokens())

    os.makedirs(PERLA_AUDIO_DIR, exist_ok=True)
    os.makedirs(PERLA_SCREENSHOT_DIR, exist_ok=True)
    os.makedirs(PERLA_FILES_DIR, exist_ok=True)
    # PERLA_SENT_FILES_DIR is deliberately NOT swept by cleanup_old_files
    # the way screenshots/audio are — a file Perla sent should stay
    # downloadable for as long as it appears in History (days/weeks), not
    # vanish after 15 minutes like a screenshot.
    os.makedirs(PERLA_SENT_FILES_DIR, exist_ok=True)

    if not GATE_PASSWORD:
        print("FATAL: PERLA_GATE_PASSWORD not set. Exiting.", flush=True)
        return

    threading.Thread(
        target=cleanup_old_files, args=(PERLA_AUDIO_DIR, 3600), daemon=True
    ).start()
    # Screenshots are more sensitive than TTS audio (a live picture of the
    # desktop) — kept for a shorter window, just long enough to view/replay
    # in the chat before being wiped.
    threading.Thread(
        target=cleanup_old_files, args=(PERLA_SCREENSHOT_DIR, 900), daemon=True
    ).start()
    # User voice messages: kept for the day, swept at local midnight (same
    # beat as perla-promote). Runs on boot too so late restarts converge.
    os.makedirs(PERLA_VOICE_DIR, exist_ok=True)
    threading.Thread(target=daily_voice_purge, daemon=True).start()

    # ThreadingHTTPServer, NOT HTTPServer: /api/text blocks its thread in the
    # whole OpenCode round-trip (call_opencode, up to 300s). If the model then
    # calls the view_screen MCP tool mid-message, that tool's POST to
    # /api/internal/screenshot must be served concurrently — a single-threaded
    # server would starve it behind the very message it's helping to answer,
    # and the MCP client would time out. SessionTokenStore/SessionManager are
    # already mutex-guarded, and captures write unique files, so threading is
    # safe here.
    server = ThreadingHTTPServer((HOST, PORT), CompanionHandler)
    print(f"Perla companion listening on {HOST}:{PORT}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("Shutting down.", flush=True)
        server.server_close()


if __name__ == "__main__":
    main()
