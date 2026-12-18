"""Local data and media operations for the MPV learning menu."""
import csv
import fcntl
import hashlib
import html
import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

TOOLS = Path(__file__).parent
DATA = Path(os.environ.get("MPV_LEARNING_DATA") or
            Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local/share")) / "mpv-learning")
FIELDS = ("English", "Persian", "Movie", "Timestamp", "Vocabulary")
AI_DEFAULTS = {
    "baseUrl": "",
    "apiKey": "",
    "model": "",
    "reasoningEffort": "",
}
VALID_EFFORTS = ("", "none", "minimal", "low", "medium", "high")


def lookup(word):
    key = "_".join(word.lower().split())
    db_path = TOOLS / "dictionary/lookup.sqlite"
    with sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True) as db:
        bases = [row[0] for row in db.execute(
            "SELECT DISTINCT base FROM analogy WHERE word = ?", (key,))]
        if key.endswith(("s", "ed", "ing")):
            for ending in ("s", "es", "ies", "ed", "ing"):
                if key.endswith(ending):
                    stem = key[:-len(ending)]
                    bases.extend([stem, stem + "e", stem + "y", stem[:-1]])
        entries = []
        for candidate in dict.fromkeys([key, *bases]):
            translations = db.execute(
                "SELECT sense, gloss FROM translation WHERE word = ? LIMIT 7", (candidate,)).fetchall()
            definitions = db.execute(
                "SELECT pos, gloss FROM definition WHERE word = ? LIMIT 7", (candidate,)).fetchall()
            if translations or definitions:
                entries.append(candidate.replace("_", " ") + "\n" + "\n".join(
                    gloss + ("  " + sense if sense else "") for sense, gloss in translations) +
                    ("\n\n" if translations and definitions else "") +
                    "\n".join(f"[{pos}] {gloss}" for pos, gloss in definitions))
                if len(entries) >= 3 or candidate == key:
                    break
    if entries:
        return "\n\n".join(entries)
    online = _lookup_online_fallback(word)
    return online or "No offline entry found."


def _google_translate_fa(text, timeout=4):
    from urllib.parse import urlencode
    from urllib.request import Request, urlopen

    clean = " ".join((text or "").split())
    if not clean:
        return ""
    query = urlencode({"client": "gtx", "sl": "en", "tl": "fa", "dt": "t", "q": clean[:800]})
    req = Request(
        "https://translate.googleapis.com/translate_a/single?" + query,
        headers={"User-Agent": "Mozilla/5.0"},
    )
    with urlopen(req, timeout=timeout) as resp:
        data = json.load(resp)
    if isinstance(data, list) and data and isinstance(data[0], list):
        return "".join(seg[0] for seg in data[0] if isinstance(seg, list) and seg and seg[0]).strip()
    return ""


def _lookup_online_fallback(word):
    """Lightweight non-AI fallback (Free Dictionary API + Google Translate) when offline SQLite has no entry."""
    from urllib.parse import quote
    from urllib.request import Request, urlopen

    clean = re.sub(r"[^a-zA-Z' -]", "", (word or "").strip())
    if not clean:
        return ""
    parts = []
    fa = ""
    try:
        fa = _google_translate_fa(clean, timeout=3)
    except Exception:
        fa = ""
    if " " not in clean:
        try:
            req = Request(
                f"https://api.dictionaryapi.dev/api/v2/entries/en/{quote(clean.lower())}",
                headers={"User-Agent": "MPVLearning/1.0"},
            )
            with urlopen(req, timeout=3) as resp:
                data = json.load(resp)
            if isinstance(data, list) and data:
                entry = data[0]
                phonetic = entry.get("phonetic") or next(
                    (p.get("text") for p in entry.get("phonetics", []) if p.get("text")), ""
                )
                header = f"{entry.get('word', clean)}  {phonetic}".strip()
                parts.append(header + "  (online)")
                if fa and re.search(r"[\u0600-\u06ff]", fa):
                    parts.append(fa)
                defs = []
                for m in entry.get("meanings", [])[:3]:
                    pos = m.get("partOfSpeech", "")
                    for d in m.get("definitions", [])[:2]:
                        if d.get("definition"):
                            defs.append(f"[{pos}] {d['definition']}" if pos else d["definition"])
                if defs:
                    parts.append("\n".join(defs))
        except Exception:
            pass
    if not parts and fa and re.search(r"[\u0600-\u06ff]", fa):
        parts.append(f"{clean}  (online)\n{fa}")
    return "\n\n".join(parts)


def translate_sentence(text):
    import textwrap
    from urllib.parse import urlencode
    from urllib.request import urlopen

    text = " ".join(text.split())
    if not text:
        raise ValueError("No sentence to translate.")
    # Fast, higher-quality non-AI translation first (Google Translate)
    try:
        fa = _google_translate_fa(text, timeout=5)
        if fa and re.search(r"[\u0600-\u06ff]", fa):
            return fa
    except Exception:
        pass
    # Fallback to MyMemory
    chunks = [text] if len(text.encode("utf-8")) <= 500 else textwrap.wrap(text, width=125)
    translated = []
    for chunk in chunks:
        query = urlencode({"q": chunk, "langpair": "en|fa"})
        with urlopen("https://api.mymemory.translated.net/get?" + query, timeout=7) as response:
            result = json.load(response)
        if str(result.get("responseStatus")) != "200":
            raise ValueError("The translation service could not translate this sentence.")
        sentence = html.unescape(result.get("responseData", {}).get("translatedText") or "").strip()
        if not re.search(r"[\u0600-\u06ff]", sentence):
            raise ValueError("The translation service returned no Persian text.")
        translated.append(sentence)
    return " ".join(translated)


def save(record):
    DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = DATA / "sentences.csv"
    with path.open("a+", encoding="utf-8", newline="") as file:
        fcntl.flock(file, fcntl.LOCK_EX)
        file.seek(0, os.SEEK_END)
        writer = csv.writer(file)
        if file.tell() == 0:
            file.write("\ufeff")
            writer.writerow(FIELDS)
        writer.writerow([record.get(field.lower(), "") for field in FIELDS])
    return str(path)


def write_json(path, record, mode=None):
    DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
    temp = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=DATA,
                                         prefix=f"{path.stem}-", delete=False) as file:
            temp = Path(file.name)
            json.dump(record, file, ensure_ascii=False, indent=2 if mode else None)
        if mode is not None:
            os.chmod(temp, mode)
        temp.replace(path)
    finally:
        if temp is not None:
            temp.unlink(missing_ok=True)


def _load_ai_config():
    cfg = dict(AI_DEFAULTS)
    path = DATA / "ai.json"
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                cfg.update({k: v for k, v in loaded.items() if k in AI_DEFAULTS})
        except Exception:
            pass
    if not (cfg.get("apiKey") or "").strip():
        cfg["apiKey"] = os.environ.get("MPV_AI_API_KEY", "").strip() or os.environ.get("OPENAI_API_KEY", "").strip()
    cfg["baseUrl"] = (cfg.get("baseUrl") or "").strip().rstrip("/")
    cfg["model"] = (cfg.get("model") or "").strip()
    effort = (cfg.get("reasoningEffort") or "").strip()
    cfg["reasoningEffort"] = effort if effort in VALID_EFFORTS else ""
    cfg["apiKey"] = (cfg.get("apiKey") or "").strip()
    return cfg


def ai_config_get(_record=None):
    cfg = _load_ai_config()
    is_local = cfg["baseUrl"].startswith(("http://localhost", "http://127.0.0.1"))
    return json.dumps({
        "baseUrl": cfg["baseUrl"],
        "model": cfg["model"],
        "reasoningEffort": cfg["reasoningEffort"],
        "hasApiKey": bool(cfg["apiKey"] or is_local),
    }, ensure_ascii=False)


def ai_config_set(record):
    record = record or {}
    cfg = _load_ai_config()
    # Don't accidentally persist env var unless user explicitly sets apiKey
    path = DATA / "ai.json"
    stored_key = ""
    if path.is_file():
        try:
            stored_key = str(json.loads(path.read_text(encoding="utf-8")).get("apiKey") or "").strip()
        except Exception:
            stored_key = ""
    cfg["apiKey"] = stored_key
    if "baseUrl" in record and isinstance(record["baseUrl"], str):
        cfg["baseUrl"] = record["baseUrl"].strip().rstrip("/")
    if "model" in record and isinstance(record["model"], str):
        cfg["model"] = record["model"].strip()
    if "reasoningEffort" in record and record["reasoningEffort"] in VALID_EFFORTS:
        cfg["reasoningEffort"] = record["reasoningEffort"]
    if record.get("clearApiKey"):
        cfg["apiKey"] = ""
    elif "apiKey" in record and isinstance(record["apiKey"], str) and record["apiKey"].strip():
        cfg["apiKey"] = record["apiKey"].strip()
    write_json(path, cfg, mode=0o600)
    return ai_config_get()


def ai_cache_clear(_record=None):
    (DATA / "ai_cache.json").unlink(missing_ok=True)
    return "Cleared"


def ai_explain(record):
    from urllib.error import HTTPError
    from urllib.request import Request, urlopen

    text = " ".join(str((record or {}).get("text") or "").split())
    if not text:
        return json.dumps({"ok": False, "error": "No sentence to explain."})
    text = text[:800]
    cfg = _load_ai_config()
    is_local = cfg["baseUrl"].startswith(("http://localhost", "http://127.0.0.1"))
    if not cfg["baseUrl"] or not cfg["model"] or (not cfg["apiKey"] and not is_local):
        return json.dumps({"ok": False, "error": "no-key"})

    cache_path = DATA / "ai_cache.json"
    cache_key = f"{cfg['model']}:{cfg['reasoningEffort']}:{text.lower()}"
    cache = {}
    if cache_path.is_file():
        try:
            cache = json.loads(cache_path.read_text(encoding="utf-8"))
            if not isinstance(cache, dict):
                cache = {}
        except Exception:
            cache = {}
    if cache_key in cache and isinstance(cache[cache_key], dict):
        hit = dict(cache[cache_key])
        hit["ok"] = True
        hit["cached"] = True
        return json.dumps(hit, ensure_ascii=False)

    payload = {
        "model": cfg["model"],
        "max_tokens": 420,
        "messages": [
            {
                "role": "system",
                "content": (
                    "You are a concise English movie dialogue tutor. "
                    "Explain the given subtitle sentence clearly for a Persian-speaking learner. "
                    "Reply ONLY with valid JSON (no markdown fences): "
                    '{"en": "short plain-English explanation/paraphrase of what the speaker means (1-2 sentences)", '
                    '"fa": "natural, accurate Persian translation/explanation of the sentence (1-2 sentences)", '
                    '"note": "optional 1-line idiom/grammar/nuance tip in English, or empty string"}.'
                ),
            },
            {"role": "user", "content": text},
        ],
    }
    if cfg["reasoningEffort"]:
        payload["reasoning_effort"] = cfg["reasoningEffort"]
    if cfg["reasoningEffort"] in ("", "none"):
        payload["temperature"] = 0.3

    headers = {"Content-Type": "application/json", "User-Agent": "MPVLearning/1.0"}
    if cfg["apiKey"]:
        headers["Authorization"] = f"Bearer {cfg['apiKey']}"
    req = Request(
        f"{cfg['baseUrl']}/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urlopen(req, timeout=25) as resp:
            raw = json.load(resp)
    except HTTPError as err:
        if err.code == 401:
            return json.dumps({"ok": False, "error": "Invalid API key (401)."})
        if err.code in (402, 429):
            return json.dumps({"ok": False, "error": f"Rate limit or insufficient credit ({err.code})."})
        body = ""
        try:
            body = err.read().decode("utf-8", errors="ignore")[:160].strip()
        except Exception:
            pass
        return json.dumps({"ok": False, "error": f"API error {err.code}" + (f": {body}" if body else "")})
    except Exception as err:
        return json.dumps({"ok": False, "error": f"Connection failed: {err}"})

    try:
        content = (raw["choices"][0]["message"]["content"] or "").strip()
    except Exception:
        return json.dumps({"ok": False, "error": "Unexpected API response."})

    fenced = re.sub(r"^```(?:json)?\s*|\s*```$", "", content, flags=re.IGNORECASE | re.DOTALL).strip()
    result = None
    try:
        parsed = json.loads(fenced)
        if isinstance(parsed, dict) and (parsed.get("en") or parsed.get("fa")):
            result = {
                "en": str(parsed.get("en") or "").strip(),
                "fa": str(parsed.get("fa") or "").strip(),
                "note": str(parsed.get("note") or "").strip(),
                "model": cfg["model"],
            }
    except Exception:
        pass
    if not result:
        result = {"en": fenced or content, "fa": "", "note": "", "model": cfg["model"]}

    # Keep cache bounded to 250 entries
    if len(cache) >= 250:
        for old_k in list(cache.keys())[:50]:
            cache.pop(old_k, None)
    cache[cache_key] = result
    try:
        write_json(cache_path, cache)
    except Exception:
        pass

    out = dict(result)
    out["ok"] = True
    out["cached"] = False
    return json.dumps(out, ensure_ascii=False)


def save_preferences(record):
    write_json(DATA / "appearance.json", record)
    return "Saved"


def save_resume(request):
    DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = DATA / "resume.json"
    with (DATA / "resume.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            records = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            records = {}
        key = request["path"]
        if request.get("profile") is None:
            if key not in records:
                return "Saved"
            del records[key]
        else:
            records[key] = request["profile"]
        write_json(path, records)
    return "Saved"


def timestamp(value):
    hours, seconds = divmod(float(value), 3600)
    minutes, seconds = divmod(seconds, 60)
    return f"{int(hours):02}:{int(minutes):02}:{seconds:06.3f}"


def convert_subtitles(record):
    source = Path(record["path"])
    if not source.is_file():
        raise ValueError("Full transcript requires a local text subtitle or video.")
    command = ["ffmpeg", "-nostdin", "-v", "error"]
    if record.get("encoding") not in (None, "auto", "utf-8"):
        command += ["-sub_charenc", record["encoding"].removeprefix("+")]
    mapping = f"0:{record['stream']}" if record.get("stream") is not None else "0:s:0"
    with open(os.devnull, "rb") as null:
        result = subprocess.run(command + ["-i", str(source.resolve()), "-map", mapping,
                                "-f", "srt", "pipe:1"], stdin=null, capture_output=True, timeout=40)
    if result.returncode:
        raise ValueError(result.stderr.decode(errors="replace").strip() or "Could not read subtitles.")

    def seconds(stamp):
        hh, mm, ss, ms = map(int, re.split("[:,]", stamp))
        return hh * 3600 + mm * 60 + ss + ms / 1000

    entries = []
    for block in re.split(r"\n\s*\n", result.stdout.decode("utf-8-sig").strip()):
        fields = block.splitlines()
        if len(fields) < 3:
            continue
        bounds = re.match(r"(\d+:\d\d:\d\d,\d\d\d) --> (\d+:\d\d:\d\d,\d\d\d)", fields[1])
        if bounds:
            text = html.unescape(re.sub(r"<[^>]+>|\{\\[^}]*\}", "", "\n".join(fields[2:])))
            entries.append({"start": seconds(bounds[1]), "end": seconds(bounds[2]), "text": text})
    return json.dumps(entries, ensure_ascii=False)


def make_card(record):
    sys.path.insert(0, str(TOOLS / "vendor"))
    import genanki

    source = Path(record["path"]).resolve(strict=True)
    if not source.is_file():
        raise ValueError("Anki media export needs a local video file.")
    start = max(0, float(record["start"]))
    duration = min(30, float(record["end"]) - start)
    if duration <= 0:
        raise ValueError("The dialogue has no usable duration.")
    identity = (str(source), round(start, 3), record["english"])
    digest = hashlib.sha256(repr(identity).encode()).hexdigest()[:20]
    target = DATA / "Anki"
    target.mkdir(mode=0o700, parents=True, exist_ok=True)
    base = ["ffmpeg", "-nostdin", "-v", "error", "-threads", "2"]
    with tempfile.TemporaryDirectory(prefix="mpv-card-", dir=target) as temp:
        working = Path(temp)
        audio = working / f"mpv-{digest}.mp3"
        picture = working / f"mpv-{digest}.jpg"
        audio_stream = f"0:{record['audio']}" if record.get("audio") is not None else "0:a:0"
        subprocess.run(base + ["-ss", str(start), "-i", str(source), "-t", str(duration),
                               "-map", audio_stream, "-vn", "-c:a", "libmp3lame",
                               "-q:a", "5", str(audio)], check=True, timeout=45, capture_output=True)
        frame = str(start + min(duration / 2, 0.8))
        video_stream = f"0:{record['video']}" if record.get("video") is not None else "0:v:0"
        subprocess.run(base + ["-ss", frame, "-i", str(source), "-map", video_stream,
                               "-frames:v", "1", "-vf", "scale=min(720\\,iw):-2",
                               "-threads", "2", "-update", "1", str(picture)],
                       check=True, timeout=45, capture_output=True)
        model = genanki.Model(
            1468081765, "MPV Film Dialogue",
            fields=[{"name": field} for field in (*FIELDS, "Audio", "Picture")],
            templates=[{"name": "Dialogue", "qfmt": "{{English}}<br>{{Audio}}",
                        "afmt": "{{FrontSide}}<hr id=answer>{{Picture}}<br>"
                                "<div dir=auto>{{Persian}}</div>{{Vocabulary}}<br>"
                                "<small>{{Movie}} · {{Timestamp}}</small>"}],
            css=".card{font-family:sans-serif;font-size:22px;text-align:center}img{max-width:100%}",
        )
        record["timestamp"] = timestamp(start)
        values = [html.escape(str(record.get(field.lower(), ""))).replace("\n", "<br>")
                  for field in FIELDS]
        values += [f"[sound:{audio.name}]", f'<img src="{picture.name}">']
        deck = genanki.Deck(1958932204, "MPV Film Dialogue")
        deck.add_note(genanki.Note(model=model, fields=values, guid=genanki.guid_for(*identity)))
        package = genanki.Package(deck, media_files=[str(audio), str(picture)])
        output = target / f"dialogue-{digest}.apkg"
        staged = working / output.name
        package.write_to_file(str(staged))
        os.replace(staged, output)
    return str(output)


def sync_studio(record):
    """Launch a temporary local side-by-side Subtitle Sync Studio UI talking live to mpv via cmd_file."""
    import http.server
    import socketserver
    import threading
    import time

    record = record or {}
    cmd_path = Path(record["cmd_file"])
    html_bytes = (TOOLS / "sync_studio.html").read_bytes()
    data_bytes = json.dumps({
        "primary": record.get("primary") or [],
        "secondary": record.get("secondary") or [],
        "primary_name": record.get("primary_name") or "Primary",
        "secondary_name": record.get("secondary_name") or "Secondary",
        "primary_delay": float(record.get("primary_delay") or 0),
        "secondary_delay": float(record.get("secondary_delay") or 0),
        "time_pos": float(record.get("time_pos") or 0),
    }, ensure_ascii=False).encode("utf-8")

    state_lock = threading.Lock()
    seq = [0]
    done = threading.Event()
    last_touch = [time.monotonic()]

    class ThreadedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def _send(self, code, ctype, body):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            try:
                self.wfile.write(body)
            except BrokenPipeError:
                pass

        def do_GET(self):
            last_touch[0] = time.monotonic()
            if self.path in ("/", "/index.html"):
                self._send(200, "text/html; charset=utf-8", html_bytes)
            elif self.path == "/api/data":
                self._send(200, "application/json; charset=utf-8", data_bytes)
            else:
                self.send_error(404)

        def do_POST(self):
            last_touch[0] = time.monotonic()
            if self.path != "/api/cmd":
                self.send_error(404)
                return
            length = int(self.headers.get("Content-Length", "0") or 0)
            raw = self.rfile.read(min(length, 65536)) if length > 0 else b"{}"
            try:
                cmd = json.loads(raw.decode("utf-8"))
            except Exception:
                cmd = {}
            with state_lock:
                seq[0] += 1
                cmd["seq"] = seq[0]
                tmp = cmd_path.with_suffix(".tmp")
                tmp.write_text(json.dumps(cmd, ensure_ascii=False), encoding="utf-8")
                os.replace(tmp, cmd_path)
            self._send(200, "application/json; charset=utf-8", b'{"ok":true}')
            if cmd.get("close"):
                done.set()

    server = ThreadedServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()

    url = f"http://127.0.0.1:{port}/"
    try:
        subprocess.Popen(["xdg-open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass

    try:
        while not done.is_set():
            if time.monotonic() - last_touch[0] > 1800:
                break
            done.wait(0.25)
        time.sleep(0.2)
    finally:
        server.shutdown()
        server.server_close()
    return "Closed"


def main():
    action = sys.argv[1]
    record = json.load(sys.stdin) if action != "folder" else None
    if action == "folder":
        DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
        subprocess.run(["xdg-open", str(DATA)], check=True, timeout=12)
        return
    handlers = {"lookup": lambda value: lookup(value["word"]), "save": save,
                "transcript": convert_subtitles, "card": make_card,
                "preferences": save_preferences, "resume": save_resume,
                "translate": lambda value: translate_sentence(value["text"]),
                "ai-config-get": ai_config_get, "ai-config-set": ai_config_set,
                "ai-cache-clear": ai_cache_clear, "ai-explain": ai_explain,
                "sync-studio": sync_studio}
    print(handlers[action](record))


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        print((error.stderr or b"").decode(errors="replace"), file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, subprocess.TimeoutExpired, sqlite3.Error) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
