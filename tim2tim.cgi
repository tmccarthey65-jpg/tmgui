#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Searchable CGI dashboard for the Jellyfin/Plex comparison."""

import csv
import html
import json
import os
import re
import shlex
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlencode
from urllib.request import Request, urlopen
from urllib.error import HTTPError, URLError
from request_tracker import close_request, list_open_requests, list_requests, record_request, request_statuses, set_notification

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
CSV_ENV = os.environ.get("TIM2TIM_CSV", "").strip()
DATA_DIR_ENV = os.environ.get("COMPARISON_DATA_DIR", "").strip()
DEFAULT_CSV = "/home/timmccarthey/data/tim2tim.csv"


def find_csv():
    candidates = []
    if CSV_ENV:
        candidates.append(CSV_ENV)
    if DATA_DIR_ENV:
        candidates.append(os.path.join(DATA_DIR_ENV, "tim2tim.csv"))
    candidates.extend([
        DEFAULT_CSV,
        os.path.join(SCRIPT_DIR, "tim2tim.csv"),
        os.path.join(os.getcwd(), "tim2tim.csv"),
    ])
    for path in candidates:
        if os.path.isfile(path) and os.access(path, os.R_OK):
            return path, candidates
    return "", candidates


def esc(value):
    return html.escape(str(value or ""), quote=True)


def emit_headers(status="200 OK", content_type="text/html; charset=utf-8"):
    sys.stdout.write("Status: %s\r\n" % status)
    sys.stdout.write("Content-Type: %s\r\n" % content_type)
    sys.stdout.write("Cache-Control: no-store, no-cache, must-revalidate\r\n")
    sys.stdout.write("X-Content-Type-Options: nosniff\r\n\r\n")


def render_error(candidates):
    emit_headers("503 Service Unavailable")
    locations = "".join("<li><code>%s</code></li>" % esc(path) for path in candidates)
    sys.stdout.write("""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Jellyfin vs Plex</title>
<style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#f8fafc;color:#0f172a;margin:0;padding:32px}.box{max-width:680px;margin:8vh auto;background:#fff;border:1px solid #e2e8f0;border-radius:16px;padding:28px;box-shadow:0 8px 24px #0f172a18}h1{margin-top:0}code{background:#f1f5f9;padding:2px 6px;border-radius:6px}li{margin:8px 0}</style></head><body>
<main class="box"><h1>Comparison file not found</h1><p>Generate <code>tim2tim.csv</code> with the comparison script, or set <code>TIM2TIM_CSV</code> / <code>COMPARISON_DATA_DIR</code> for this CGI.</p><p>Checked:</p><ul>""" + locations + "</ul></main></body></html>")


def load_rows(path):
    rows = {"Movies": [], "Shows": []}
    genres_by_id = {"Movies": {}, "Shows": {}}
    data_dir = os.path.dirname(os.path.abspath(path))
    for kind, filename in (("Movies", "comparison_movies.csv"), ("Shows", "comparison_tv_shows.csv")):
        try:
            with open(os.path.join(data_dir, filename), newline="", encoding="utf-8-sig") as genre_fh:
                for record in csv.DictReader(genre_fh):
                    tmdb_id = (record.get("TMDB_ID") or "").strip()
                    genres = [item.strip() for item in (record.get("Genres") or "").split(",") if item.strip()]
                    if tmdb_id and genres:
                        genres_by_id[kind][tmdb_id] = genres
        except (OSError, UnicodeError, csv.Error):
            pass
    with open(path, newline="", encoding="utf-8-sig") as fh:
        for record in csv.DictReader(fh):
            kind = (record.get("Media_Type") or "").strip().title()
            title = (record.get("Title") or "").strip()
            if kind not in rows or not title:
                continue
            firebase = (record.get("Jellyfin") or record.get("Firebase_List") or "").strip().upper() == "YES"
            plex = (record.get("Plex") or record.get("Tim_Plex") or "").strip().upper() == "YES"
            status = (record.get("Status") or "").strip()
            if status == "Firebase only":
                status = "Jellyfin only"
            if status not in ("MATCH", "Jellyfin only", "Plex only"):
                status = "MATCH" if firebase and plex else "Jellyfin only" if firebase else "Plex only"
            try:
                tim_plex_added_at = int((record.get("Tim_Plex_Added_At") or "").strip() or 0)
            except ValueError:
                tim_plex_added_at = 0
            rows[kind].append({
                "title": title,
                "release_date": (
                    (record.get("Release_Date") or "").strip()
                    if kind == "Movies"
                    else (record.get("Last_Episode_Air_Date") or "").strip()
                ),
                "tmdb_id": (record.get("TMDB_ID") or "").strip(),
                "tim_plex_added_at": tim_plex_added_at,
                "tim_plex_seasons": (record.get("Tim_Plex_Seasons") or "").strip(),
                "genres": genres_by_id[kind].get((record.get("TMDB_ID") or "").strip(), []),
                "watch_options": [item.strip() for item in (record.get("Watch_Options") or "").split(",") if item.strip()],
                "firebase": firebase,
                "plex": plex,
                "status": status,
            })
    for values in rows.values():
        values.sort(key=lambda row: row["title"].casefold())
    return rows


def tmdb_api_key():
    key = os.environ.get("TMDB_API_KEY", "").strip()
    if key:
        return key
    paths = [os.environ.get("TMDB_API_KEY_FILE", "").strip()]
    home = os.environ.get("HOME", "").strip()
    if home:
        paths.append(os.path.join(home, ".tmdb-api-key"))
    try:
        import pwd
        paths.append(os.path.join(pwd.getpwuid(os.geteuid()).pw_dir, ".tmdb-api-key"))
    except (ImportError, KeyError, OSError, AttributeError):
        pass
    for path in paths:
        if path:
            try:
                with open(path, encoding="utf-8") as key_file:
                    key = key_file.read().strip()
                if key:
                    return key
            except (OSError, UnicodeError):
                continue
    return ""


def send_details(rows):
    query = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True)
    kind, tmdb_id = query.get("kind", [""])[0], query.get("id", [""])[0]

    def respond(status, payload):
        emit_headers(status, "application/json; charset=utf-8")
        sys.stdout.write(json.dumps(payload, ensure_ascii=True))

    if kind not in ("movie", "tv") or not tmdb_id.isdigit():
        respond("400 Bad Request", {"error": "Invalid TMDB title"})
        return
    key = tmdb_api_key()
    if not key:
        respond("503 Service Unavailable", {"error": "TMDB API key unavailable"})
        return
    url = "https://api.themoviedb.org/3/%s/%s?%s" % (
        kind, tmdb_id, urlencode({"api_key": key, "language": "en-US"}),
    )
    try:
        request = Request(url, headers={"User-Agent": "JellyfinPlex/1.0"})
        with urlopen(request, timeout=8) as response:
            info = json.loads(response.read().decode("utf-8"))
        date = info.get("release_date") or info.get("first_air_date") or ""
        respond("200 OK", {
            "poster": "https://image.tmdb.org/t/p/w300%s" % info["poster_path"] if info.get("poster_path") else "",
            "overview": str(info.get("overview") or "")[:700],
            "year": date[:4],
        })
    except (HTTPError, URLError, TimeoutError, ValueError, OSError):
        respond("502 Bad Gateway", {"error": "Unable to load title details"})


def send_open_request_list():
    """Download active Jellyfin requests in the one-title-per-line List.txt format."""
    query = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True)
    media_type = query.get("kind", [""])[0]
    if media_type not in ("movie", "tv"):
        sys.stdout.write("Status: 400 Bad Request\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nChoose kind=movie or kind=tv.\n")
        return
    try:
        requests = list_open_requests("Jellyfin", media_type)
        lines = [row["title"].strip() for row in requests if row.get("title", "").strip()]
        sys.stdout.write("Status: 200 OK\r\n")
        sys.stdout.write("Content-Type: text/plain; charset=utf-8\r\n")
        sys.stdout.write('Content-Disposition: attachment; filename="List.txt"\r\n')
        sys.stdout.write("Cache-Control: no-store\r\n\r\n")
        if lines:
            sys.stdout.write("\n".join(lines) + "\n")
    except RuntimeError as exc:
        sys.stdout.write("Status: 500 Internal Server Error\r\n")
        sys.stdout.write("Content-Type: text/plain; charset=utf-8\r\n\r\n")
        sys.stdout.write("Could not create List.txt: %s\n" % str(exc)[:240])


def telegram_config():
    settings = {
        "TELEGRAM_BOT_TOKEN": os.environ.get("TELEGRAM_BOT_TOKEN", "").strip(),
        "TELEGRAM_CHAT_ID": os.environ.get("TELEGRAM_CHAT_ID", "").strip(),
    }
    home = os.environ.get("HOME", "")
    paths = [os.environ.get("TELEGRAM_ENV_FILE", "").strip()]
    if home:
        paths.extend([
            os.path.join(home, ".config", "telegram", "telegram.env"),
            os.path.join(home, ".config", "telegram-bot", "env"),
        ])
    for path in paths:
        if not path:
            continue
        try:
            with open(path, encoding="utf-8") as env_file:
                for line in env_file:
                    line = line.strip()
                    if not line or line.startswith("#"):
                        continue
                    if line.startswith("export "):
                        line = line[7:].strip()
                    key, sep, raw_value = line.partition("=")
                    key = key.strip()
                    if sep and key in settings and not settings[key]:
                        try:
                            words = shlex.split(raw_value, comments=True)
                            settings[key] = words[0] if words else ""
                        except ValueError:
                            pass
        except (OSError, UnicodeError):
            continue
        if all(settings.values()):
            break
    return settings


def respond_json(status, payload):
    emit_headers(status, "application/json; charset=utf-8")
    sys.stdout.write(json.dumps(payload, ensure_ascii=True))


def read_post_fields():
    length = min(int(os.environ.get("CONTENT_LENGTH", "0") or 0), 8192)
    return parse_qs(sys.stdin.read(length), keep_blank_values=True)


def send_telegram_title(title, request_id, media_type, requester="", year=""):
    config = telegram_config()
    token, chat_id = config["TELEGRAM_BOT_TOKEN"], config["TELEGRAM_CHAT_ID"]
    missing = []
    if not token or "PASTE_" in token:
        missing.append("TELEGRAM_BOT_TOKEN")
    if not chat_id or "PASTE_" in chat_id:
        missing.append("TELEGRAM_CHAT_ID")
    if missing:
        return "503 Service Unavailable", "Configure %s in the CGI environment or Telegram env file" % " and ".join(missing)
    media_label = "movie" if media_type == "movie" else "TV show"
    display_title = "%s (%s)" % (title, year) if year else title
    message = "Media request #%s (Jellyfin, %s): %s" % (request_id, media_label, display_title)
    if requester:
        message += " for %s" % requester
    result = subprocess.run(
        ["curl", "-sS", "-w", "\nHTTP %{http_code}\n", "-X", "POST",
         "https://api.telegram.org/bot%s/sendMessage" % token,
         "--data-urlencode", "chat_id=%s" % chat_id,
         "--data-urlencode", "text=%s" % message],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        timeout=20, check=False,
    )
    if result.returncode != 0:
        return "502 Bad Gateway", "Could not reach Telegram"
    match = re.search(r"HTTP (\d{3})\s*$", result.stdout)
    if not match or match.group(1) != "200":
        return "502 Bad Gateway", "Telegram request failed"
    response = json.loads(result.stdout[:match.start()].strip())
    if not response.get("ok"):
        return "502 Bad Gateway", "Telegram rejected the request"
    return "200 OK", ""


def tracked_request(title, media_type, tmdb_id="", requester="", year=""):
    request_title = "%s (%s)" % (title, year) if year else title
    request_id = record_request("Jellyfin", media_type, request_title, tmdb_id, requester)
    try:
        status, error = send_telegram_title(title, request_id, media_type, requester, year)
    except Exception as exc:
        set_notification(request_id, "failed", str(exc))
        raise
    set_notification(request_id, "sent" if not error else "failed", error)
    return status, error, request_id


def normalized_title(title):
    title = re.sub(r"\s*\((?:19|20)\d{2}\)\s*$", "", str(title))
    title = re.sub(r"\b(?:19|20)\d{2}\b", "", title)
    return "".join(char for char in title.casefold() if char.isalnum())


def already_listed(rows, collection, title, tmdb_id="", year=""):
    normalized = normalized_title(title)
    if tmdb_id and any(row["tmdb_id"] == str(tmdb_id) for row in rows[collection]):
        return True
    for row in rows[collection]:
        if normalized_title(row["title"]) != normalized:
            continue
        if tmdb_id and row["tmdb_id"]:
            continue
        row_year = row["release_date"][:4]
        if year and row_year and str(year) != row_year:
            continue
        return True
    return False


def tmdb_request(kind, path, params):
    key = tmdb_api_key()
    if not key:
        raise RuntimeError("TMDB API key unavailable")
    query = dict(params)
    query.update({"api_key": key, "language": "en-US"})
    url = "https://api.themoviedb.org/3/%s?%s" % (path, urlencode(query))
    request = Request(url, headers={"User-Agent": "JellyfinPlex/1.0"})
    with urlopen(request, timeout=8) as response:
        return json.loads(response.read().decode("utf-8"))


def handle_post(rows, fields):
    action = fields.get("action", [""])[0]
    kind_key = fields.get("kind", [""])[0]
    collection = {"movies": "Movies", "shows": "Shows"}.get(kind_key)
    if not collection:
        respond_json("400 Bad Request", {"ok": False, "error": "Unknown media collection"})
        return
    kind = "movie" if collection == "Movies" else "tv"
    try:
        if action == "list_requests":
            respond_json("200 OK", {"ok": True, "requests": list_requests()})
            return
        if action == "close_request":
            request_id = fields.get("request_id", [""])[0]
            if not request_id.isdigit():
                respond_json("400 Bad Request", {"ok": False, "error": "Invalid request ID"})
                return
            close_note = fields.get("close_note", [""])[0].strip()[:1000]
            if not close_request(request_id, close_note):
                respond_json("409 Conflict", {"ok": False, "error": "Request is already closed or no longer open"})
                return
            respond_json("200 OK", {"ok": True, "request_id": int(request_id), "status": "fulfilled"})
            return

        if action == "request_title":
            title = fields.get("title", [""])[0].strip()
            matched_row = next((row for row in rows[collection]
                                if row["title"] == title and row["status"] == "Plex only"), None)
            if not title or matched_row is None:
                respond_json("400 Bad Request", {"ok": False, "error": "That Plex-only title is no longer available"})
                return
            requester = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("requester", [""])[0].strip()[:100]
            status, error, request_id = tracked_request(title, kind, matched_row["tmdb_id"], requester, matched_row["release_date"][:4])
            respond_json(status, {"ok": not error, "error": error, "title": title, "request_id": request_id})
            return

        if action == "search_tmdb":
            query = fields.get("query", [""])[0].strip()
            if len(query) < 2 or len(query) > 120:
                respond_json("400 Bad Request", {"ok": False, "error": "Enter a title between 2 and 120 characters"})
                return
            data = tmdb_request(kind, "search/%s" % kind, {"query": query, "include_adult": "false", "page": 1})
            results = []
            for item in data.get("results", [])[:8]:
                title = (item.get("title") if kind == "movie" else item.get("name")) or ""
                if not title or not item.get("id"):
                    continue
                date = item.get("release_date") if kind == "movie" else item.get("first_air_date")
                results.append({
                    "id": str(item["id"]),
                    "title": title,
                    "year": (date or "")[:4],
                    "overview": str(item.get("overview") or "")[:700],
                    "poster": "https://image.tmdb.org/t/p/w300%s" % item["poster_path"] if item.get("poster_path") else "",
                    "listed": already_listed(rows, collection, title, item["id"], (date or "")[:4]),
                })
            requested = request_statuses(kind, [item["id"] for item in results])
            for item in results:
                item["request"] = requested.get(item["id"])
            respond_json("200 OK", {"ok": True, "results": results})
            return

        if action == "request_tmdb_title":
            tmdb_id = fields.get("id", [""])[0]
            if not tmdb_id.isdigit():
                respond_json("400 Bad Request", {"ok": False, "error": "Choose a title from the TMDB results"})
                return
            item = tmdb_request(kind, "%s/%s" % (kind, tmdb_id), {})
            title = (item.get("title") if kind == "movie" else item.get("name")) or ""
            if not title:
                respond_json("404 Not Found", {"ok": False, "error": "TMDB did not return that title"})
                return
            date = item.get("release_date") if kind == "movie" else item.get("first_air_date")
            if already_listed(rows, collection, title, tmdb_id, (date or "")[:4]):
                respond_json("409 Conflict", {"ok": False, "error": "That title is already in this list"})
                return
            requester = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("requester", [""])[0].strip()[:100]
            status, error, request_id = tracked_request(title, kind, tmdb_id, requester, (date or "")[:4])
            respond_json(status, {"ok": not error, "error": error, "title": title, "request_id": request_id})
            return

        respond_json("400 Bad Request", {"ok": False, "error": "Unknown request"})
    except RuntimeError as exc:
        respond_json("503 Service Unavailable", {"ok": False, "error": str(exc)})
    except (HTTPError, URLError, TimeoutError, OSError, ValueError, json.JSONDecodeError, subprocess.TimeoutExpired):
        respond_json("502 Bad Gateway", {"ok": False, "error": "Unable to complete the request"})


TEMPLATE = r"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Jellyfin vs Plex</title>
<style>
:root{--panel:#fff;--ink:#0f172a;--muted:#64748b;--line:#e2e8f0;--line2:#eef2f7;--brand:#4f46e5;--brand2:#7c3aed;--good:#059669;--good-bg:#ecfdf5;--bad:#dc2626;--bad-bg:#fef2f2;--amber:#d97706;--amber-bg:#fffbeb;--shadow:0 1px 2px rgba(15,23,42,.06),0 8px 24px -12px rgba(15,23,42,.25)}
*{box-sizing:border-box}html,body{margin:0;padding:0}body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;color:var(--ink);background:radial-gradient(1200px 500px at 10% -10%,#eef2ff 0%,rgba(238,242,255,0) 60%),radial-gradient(1000px 500px at 110% 0%,#fdf2f8 0%,rgba(253,242,248,0) 55%),#f8fafc;min-height:100vh}
.wrap{max-width:1440px;margin:0 auto;padding:22px 20px 80px}header.top{display:flex;align-items:flex-start;justify-content:space-between;gap:16px;flex-wrap:wrap;margin-bottom:8px}.brand{display:flex;align-items:center;gap:13px}.logo{width:46px;height:46px;border-radius:13px;display:grid;place-items:center;color:#fff;font-size:22px;background:linear-gradient(135deg,var(--brand),var(--brand2));box-shadow:0 8px 20px -8px var(--brand)}h1{font-size:22px;margin:0;letter-spacing:-.02em}.sub{color:var(--muted);font-size:13px;margin-top:2px}.gen{color:var(--muted);font-size:12px;text-align:right;line-height:1.5}.gen code{background:#eef2ff;color:#4338ca;padding:1px 6px;border-radius:6px;font-size:11px}.movie-link{display:inline-flex;align-items:center;gap:7px;margin-top:8px;padding:9px 13px;border-radius:10px;background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;font-size:13px;font-weight:700;text-decoration:none;box-shadow:var(--shadow);white-space:nowrap}.movie-link:hover{filter:brightness(1.08);transform:translateY(-1px)}
.tabs{display:flex;gap:8px;margin:18px 0 4px;flex-wrap:wrap}.tab{border:1px solid var(--line);background:#fff;color:var(--ink);font-weight:600;font-size:14px;padding:9px 16px;border-radius:11px;cursor:pointer;display:flex;align-items:center;gap:9px;transition:.15s;box-shadow:var(--shadow)}.tab:hover{border-color:#c7d2fe;transform:translateY(-1px)}.tab.active{background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;border-color:transparent}.tab .cnt{font-size:11px;font-weight:700;padding:1px 8px;border-radius:20px;background:#eef2ff;color:#4338ca}.tab.active .cnt{background:rgba(255,255,255,.22);color:#fff}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin:16px 0}.stat{background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:13px 15px;box-shadow:var(--shadow)}.stat .k{font-size:12px;color:var(--muted);font-weight:600;text-transform:uppercase;letter-spacing:.04em}.stat .v{display:block;font-size:26px;font-weight:800;margin-top:5px;letter-spacing:-.02em}.stat.good .v{color:var(--good)}.stat.amber .v{color:var(--amber)}.stat.bad .v{color:var(--bad)}.mipill{display:inline-block;border:0;border-radius:20px;background:var(--bad-bg);color:var(--bad);font:inherit;font-size:11px;font-weight:700;padding:3px 9px;white-space:nowrap}.mipill.requestable{cursor:pointer}.mipill.requestable:hover{filter:brightness(.94);text-decoration:underline}.request-status{position:fixed;right:18px;bottom:18px;z-index:30;padding:10px 14px;border-radius:10px;background:#0f172a;color:#fff;box-shadow:var(--shadow);font-size:13px}
.toolbar{display:flex;gap:10px;flex-wrap:wrap;align-items:center;margin:6px 0 14px;position:sticky;top:0;z-index:20;padding:10px;background:rgba(248,250,252,.88);backdrop-filter:blur(8px);border-radius:14px}.search{flex:1 1 260px;min-width:200px;position:relative}.search input{width:100%;padding:11px 14px 11px 38px;border:1px solid var(--line);border-radius:11px;font-size:14px;background:#fff;box-shadow:var(--shadow)}.search input:focus{outline:none;border-color:var(--brand);box-shadow:0 0 0 3px rgba(79,70,229,.15)}.search .ico{position:absolute;left:12px;top:50%;transform:translateY(-50%);color:#94a3b8;font-size:15px}select.flt{padding:11px 34px 11px 13px;border:1px solid var(--line);border-radius:11px;font-size:14px;font-weight:600;background:#fff;cursor:pointer;box-shadow:var(--shadow)}.rescount{font-size:13px;color:var(--muted);font-weight:600;white-space:nowrap}
 .help-box{margin:8px 0 14px;padding:12px 16px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:var(--shadow);color:#334155;font-size:13px;line-height:1.55}.help-box summary,.table-section>summary,.request-panel summary{font-family:inherit;font-size:13px;line-height:1.55;font-weight:750;color:var(--ink);cursor:pointer}.help-box p{margin:8px 0 0}.help-link{color:var(--brand);font-weight:700}.table-section>summary{margin-bottom:12px;padding:12px 16px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:var(--shadow)}.table-section:not([open])>summary{margin-bottom:0}
.tmdb-search-button,.tmdb-request{border:0;border-radius:9px;background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;font:inherit;font-size:13px;font-weight:700;padding:10px 13px;cursor:pointer;white-space:nowrap}.tmdb-search-button:disabled,.tmdb-request:disabled{opacity:.55;cursor:wait}.tmdb-results{display:grid;gap:6px;margin:-4px 0 14px}.tmdb-result{display:flex;justify-content:space-between;align-items:center;gap:12px;border:1px solid var(--line2);border-radius:9px;padding:8px 10px;background:#fff}.tmdb-result .match-title{font-size:13px;font-weight:650}.tmdb-result .match-year{color:var(--muted);font-size:12px;margin-left:6px}.tmdb-result .already-listed{color:var(--muted);font-size:12px;font-weight:700;white-space:nowrap}.tmdb-message{color:var(--muted);font-size:13px;padding:6px 2px}
.request-panel{margin:18px 0;background:#fff;border:1px solid var(--line);border-radius:14px;padding:12px 16px;box-shadow:var(--shadow)}.request-panel summary{padding:4px 0}.request-panel .request-list{margin-top:10px}.tracked-request{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:9px 0;border-top:1px solid var(--line2)}.tracked-request .request-meta{display:block;color:var(--muted);font-size:12px;margin-top:3px}.request-state{display:inline-block;font-size:11px;font-weight:750;padding:3px 8px;border-radius:20px;background:var(--amber-bg);color:var(--amber);margin-left:6px}.request-state.closed{background:var(--good-bg);color:var(--good)}.request-close,.request-refresh{border:0;border-radius:8px;padding:7px 10px;background:#e2e8f0;color:#334155;font-weight:700;cursor:pointer;white-space:nowrap}.request-close:disabled{opacity:.55;cursor:wait}
.tablewrap{background:var(--panel);border:1px solid var(--line);border-radius:16px;box-shadow:var(--shadow);overflow:auto;max-height:calc(100vh - 40px)}table{border-collapse:separate;border-spacing:0;width:100%;font-size:14px}thead th{position:sticky;top:0;z-index:5;background:#f8fafc;text-align:left;font-size:12px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);font-weight:700;padding:12px 14px;border-bottom:1px solid var(--line);white-space:nowrap;cursor:pointer;user-select:none}thead th:hover{color:var(--brand)}thead th .arw{opacity:.35;margin-left:4px;font-size:10px}thead th.sorted .arw{opacity:1;color:var(--brand)}tbody td{padding:11px 14px;border-bottom:1px solid var(--line2);vertical-align:middle}tbody tr:hover{background:#fafbff}tbody tr:last-child td{border-bottom:none}.title{font-weight:650;line-height:1.3}.date{white-space:nowrap;color:#334155;font-variant-numeric:tabular-nums;font-size:13px}.center{text-align:center}.muted{color:#94a3b8}.badge{display:inline-flex;align-items:center;gap:6px;border-radius:20px;padding:4px 10px;font-size:11px;font-weight:800;white-space:nowrap}.badge.yes,.badge.match{background:var(--good-bg);color:var(--good)}.badge.no{background:#f1f5f9;color:#64748b}.badge.jellyfin{background:var(--amber-bg);color:var(--amber)}.badge.plex{background:var(--bad-bg);color:var(--bad)}.empty{text-align:center;padding:60px 20px;color:var(--muted)}.empty .big{font-size:38px;margin-bottom:8px}.errbox{max-width:640px;margin:60px auto;background:#fff;border:1px solid var(--line);border-radius:16px;padding:26px 28px;box-shadow:var(--shadow)}.errbox h2{margin:0 0 10px;color:var(--bad)}.errbox code{background:#f1f5f9;padding:2px 6px;border-radius:6px;font-size:13px}@media(max-width:820px){.hide-sm{display:none}}@media(max-width:600px){.wrap{padding:18px 12px 50px}.gen{text-align:left}}
.title a{color:var(--ink);font-weight:650;text-decoration:none;line-height:1.3}.title a:hover{color:var(--brand);text-decoration:underline}.title .meta{color:var(--muted);font-size:12px;font-weight:400;margin-top:3px}.media-pop{position:fixed;z-index:50;display:none;width:min(390px,calc(100vw - 24px));padding:12px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:0 12px 36px rgba(15,23,42,.25);pointer-events:none;gap:12px}.media-pop.show{display:flex}.media-pop img{width:92px;max-height:138px;object-fit:cover;border-radius:6px;flex:none}.media-pop .pop-copy{font-size:13px;line-height:1.45;color:#334155}.media-pop .pop-title{font-weight:750;color:var(--ink);margin-bottom:5px}.media-pop .pop-year{font-size:11px;color:var(--muted);margin-bottom:6px}.media-pop .pop-desc{max-height:116px;overflow:hidden}.media-pop.no-image{display:block}.watch{max-width:340px}.tags{display:flex;flex-wrap:wrap;gap:4px}.tag{font-size:11px;padding:2px 8px;border-radius:7px;background:#f1f5f9;color:#475569;white-space:nowrap}.tag.hid{display:none}.watch.open .tag.hid{display:inline-block}.more{font-size:11px;font-weight:700;color:var(--brand);cursor:pointer;background:none;border:none;padding:2px 4px;border-radius:6px}.more:hover{background:#eef2ff}
</style></head><body><div class="wrap">
<header class="top"><div class="brand"><div class="logo">&#128269;</div><div><h1>Jellyfin vs Plex</h1><div class="sub">Compare the Jellyfin list with the Plex library</div></div></div>
<div class="gen">Data folder<br><code>__DIR__</code><br>CSV updated __TS__<br><a class="movie-link" href="home_video.cgi">&#127916; New to Home Video</a></div></header>
<details class="help-box"><summary>Quick guide: how to use this comparison</summary><p>Choose Movies or TV Shows, search by title or watch option, and filter by result, genre, or the 50 most recently added to Tim's Plex. Click a column heading to sort. Jellyfin List and Plex show where each title appears; Result summarizes whether it is in both lists or only one.</p><p>Search TMDB to find and request a title. Use the request history panel to review recent requests and close fulfilled ones.</p><p><a class="help-link" href="?help=1">Open the full Jellyfin vs Plex help page →</a></p></details>
<div class="tabs" id="tabs"></div><div class="stats" id="stats"></div>
<div class="toolbar"><div class="search"><span class="ico">&#128269;</span><input id="q" type="search" maxlength="120" placeholder="Filter titles or enter a title to request…" autocomplete="off"></div><button type="button" class="tmdb-search-button" id="tmdb-search">Search TMDB</button><select class="flt" id="filter"></select><span class="rescount" id="rescount"></span></div>
<div class="tmdb-results" id="tmdb-results" aria-live="polite"></div>
<details class="table-section" id="table-section" open><summary>Title list</summary><div class="tablewrap"><table id="grid"><thead><tr id="thead"></tr></thead><tbody id="tbody"></tbody></table><div class="empty" id="empty" style="display:none"><div class="big">&#128269;</div>No titles match your filters.</div></div></details><details class="request-panel"><summary>Request history and status</summary><button type="button" class="request-refresh" id="request-refresh">Refresh</button> <a class="request-refresh" href="?action=export_open_requests&amp;kind=movie">Download movie List.txt</a> <a class="request-refresh" href="?action=export_open_requests&amp;kind=tv">Download TV List.txt</a> <label><input type="checkbox" id="hide-loop-closed" checked> Hide “Loop closed”</label><div class="request-list" id="request-list" aria-live="polite">Open this section to load recent requests.</div></details></div><div class="media-pop" id="media-pop" role="tooltip"></div>
<script>
const DATA=__DATA__;
const state={ds:0,q:"",filter:"all",sort:{col:"release_date",dir:-1}};
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
function current(){return DATA.datasets[state.ds]}
function buildTabs(){const el=document.getElementById("tabs");el.innerHTML=DATA.datasets.map((d,i)=>`<button class="tab${i===state.ds?" active":""}" data-i="${i}">${esc(d.label)} <span class="cnt">${d.rows.length}</span></button>`).join("");el.querySelectorAll(".tab").forEach(b=>b.onclick=()=>{state.ds=+b.dataset.i;state.filter="all";state.sort={col:"release_date",dir:-1};document.getElementById("tmdb-results").innerHTML="";renderAll()})}
function buildStats(){const rows=current().rows,n=rows.length,both=rows.filter(r=>r.firebase&&r.plex).length,fb=rows.filter(r=>r.firebase&&!r.plex).length,plex=rows.filter(r=>!r.firebase&&r.plex).length;document.getElementById("stats").innerHTML=`<div class="stat"><div class="k">Titles</div><div class="v">${n}</div></div><div class="stat good"><div class="k">In both lists</div><div class="v">${both}</div></div><div class="stat amber"><div class="k">Jellyfin only</div><div class="v">${fb}</div></div><div class="stat bad"><div class="k">Plex only</div><div class="v">${plex}</div></div>`}
function buildFilter(){const sel=document.getElementById("filter"),genres=[...new Set(current().rows.flatMap(r=>r.genres||[]))].sort((a,b)=>a.localeCompare(b));let options='<option value="all">All titles</option><option value="recent50">Last 50 added to Tim\'s Plex</option><option value="MATCH">In both lists</option><option value="Jellyfin only">Jellyfin only</option><option value="Plex only">Plex only</option>';if(genres.length)options+='<optgroup label="Genres">'+genres.map(g=>`<option value="genre:${esc(g)}">${esc(g)}</option>`).join("")+'</optgroup>';sel.innerHTML=options;if(state.filter.startsWith("genre:")&&!genres.includes(state.filter.slice(6)))state.filter="all";sel.value=state.filter;sel.onchange=()=>{state.filter=sel.value;renderTable()}}
function visibleRows(){const data=current().rows,q=state.q.trim().toLocaleLowerCase(),recent50=new Set(data.filter(r=>r.tim_plex_added_at>0).slice().sort((a,b)=>b.tim_plex_added_at-a.tim_plex_added_at||a.title.localeCompare(b.title)).slice(0,50)),filter=state.filter;const matchesFilter=r=>filter==="all"||(filter==="recent50"?recent50.has(r):filter.startsWith("genre:")?(r.genres||[]).some(g=>g.toLocaleLowerCase()===filter.slice(6).toLocaleLowerCase()):r.status===filter);let rows=data.filter(r=>(!q||r.title.toLocaleLowerCase().includes(q)||r.watch_options.join(" ").toLocaleLowerCase().includes(q))&&matchesFilter(r));const {col,dir}=state.sort;rows=rows.slice().sort((a,b)=>{if(filter==="recent50")return b.tim_plex_added_at-a.tim_plex_added_at||a.title.localeCompare(b.title);if(col==="release_date"&&((a.status==="Plex only")!==(b.status==="Plex only")))return a.status==="Plex only"?-1:1;let x=col==="title"?a.title.toLocaleLowerCase():col==="release_date"?a.release_date:col==="watch_options"?a.watch_options.join(", ").toLocaleLowerCase():(a[col]===true?"yes":a[col]===false?"no":a.status.toLocaleLowerCase()),y=col==="title"?b.title.toLocaleLowerCase():col==="release_date"?b.release_date:col==="watch_options"?b.watch_options.join(", ").toLocaleLowerCase():(b[col]===true?"yes":b[col]===false?"no":b.status.toLocaleLowerCase());return(x<y?-1:x>y?1:0)*dir||a.title.localeCompare(b.title)});return rows}
function buildHead(){const dateLabel=current().key==="movies"?"Release Date":"Last Episode Air Date";const cols=[["title","Title"],["release_date",dateLabel],["firebase","Jellyfin List"],["plex","Plex"],["status","Result"],["watch_options","Watch Options"]];document.getElementById("thead").innerHTML=cols.map(([c,l])=>`<th data-col="${c}" class="${state.sort.col===c?"sorted":""}">${l}<span class="arw">${state.sort.col===c?(state.sort.dir>0?"&#9650;":"&#9660;"):"&#9650;&#9660;"}</span></th>`).join("");document.querySelectorAll("#thead th").forEach(th=>th.onclick=()=>{const c=th.dataset.col;if(state.sort.col===c)state.sort.dir*=-1;else state.sort={col:c,dir:c==="title"?1:-1};renderTable()})}
function rowHtml(r){const fb=r.firebase?'<span class="badge yes">&#10003; YES</span>':'<span class="badge no">&middot; NO</span>',px=r.plex?'<span class="badge yes">&#10003; YES</span>':'<span class="badge no">&middot; NO</span>';const statusClass=r.status==="MATCH"?"match":r.status==="Jellyfin only"?"jellyfin":"plex";const type=current().key;const tmdb=/^\d+$/.test(r.tmdb_id)?r.tmdb_id:"";const title=tmdb?`<a href="https://www.themoviedb.org/${type==="movies"?"movie":"tv"}/${tmdb}" target="_blank" rel="noopener" class="media-title" data-tmdb="${tmdb}" data-kind="${type==="movies"?"movie":"tv"}" data-title="${esc(r.title)}">${esc(r.title)}</a>`:esc(r.title);let watch="<span class=muted>&mdash;</span>";if(r.watch_options.length){const tags=r.watch_options.map((item,i)=>`<span class="tag${i>=3?" hid":""}">${esc(item)}</span>`).join("");const more=r.watch_options.length>3?`<button class="more" data-n="${r.watch_options.length-3}">+${r.watch_options.length-3} more</button>`:"";watch=`<div class="watch"><div class="tags">${tags}${more}</div></div>`}const status=r.status==="Plex only"?`<button type="button" class="mipill requestable status-request" data-title="${esc(r.title)}" data-kind="${type}" title="Send this title to Telegram">Plex only</button>`:`<span class="badge ${statusClass}">${esc(r.status)}</span>`;return `<tr><td class="title"><div>${title}</div>${type==="shows"&&(tmdb||r.tim_plex_seasons)?`<div class="meta">${tmdb?"TMDB":""}${tmdb&&r.tim_plex_seasons?" &middot; ":""}${r.tim_plex_seasons?`Tim's Plex seasons: ${esc(r.tim_plex_seasons)}`:""}</div>`:""}</td><td class="date">${esc(r.release_date)||'<span class="muted">&mdash;</span>'}</td><td>${fb}</td><td>${px}</td><td>${status}</td><td>${watch}</td></tr>`}
function renderTable(){buildHead();const rows=visibleRows(),tbody=document.getElementById("tbody");tbody.innerHTML=rows.map(rowHtml).join("");document.getElementById("empty").style.display=rows.length?"none":"block";document.getElementById("rescount").textContent=`${rows.length} of ${current().rows.length}`}
function renderAll(){buildTabs();buildStats();buildFilter();renderTable()}
async function requestTitle(button){const title=button.dataset.title;if(!window.confirm(`Send “${title}” to Telegram?`))return;button.disabled=true;showRequestStatus("Sending Telegram request…");try{const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"request_title",kind:button.dataset.kind,title})});const result=await response.json();if(!response.ok||!result.ok)throw new Error(result.error||"Request failed");showRequestStatus(`Request #${result.request_id} sent: ${result.title}`)}catch(error){showRequestStatus(`Could not send request: ${error.message}`)}finally{button.disabled=false}}
let tmdbSearchSequence=0;
function clearTmdbResults(){tmdbSearchSequence++;document.getElementById("tmdb-results").innerHTML=""}
async function searchTmdb(){const query=document.getElementById("q").value.trim(),kind=current().key,button=document.getElementById("tmdb-search"),results=document.getElementById("tmdb-results");if(query.length<2){results.innerHTML='<div class="tmdb-message">Enter at least 2 characters.</div>';return}const sequence=++tmdbSearchSequence;button.disabled=true;results.innerHTML='<div class="tmdb-message">Searching TMDB…</div>';try{const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"search_tmdb",kind,query})});const data=await response.json();if(sequence!==tmdbSearchSequence)return;if(!response.ok||!data.ok)throw new Error(data.error||"TMDB search failed");if(current().key!==kind)return;if(!data.results.length){results.innerHTML='<div class="tmdb-message">No TMDB matches found.</div>';return}results.innerHTML=data.results.map(item=>`<div class="tmdb-result"><span><a class="match-title media-title" href="https://www.themoviedb.org/${kind==="movies"?"movie":"tv"}/${esc(item.id)}" target="_blank" rel="noopener noreferrer" data-tmdb="${esc(item.id)}" data-kind="${kind==="movies"?"movie":"tv"}" data-title="${esc(item.title)}" data-year="${esc(item.year)}" data-overview="${esc(item.overview)}" data-poster="${esc(item.poster)}">${esc(item.title)}</a>${item.year?`<span class="match-year">(${esc(item.year)})</span>`:""}</span>${item.listed?'<span class="already-listed">Already in this list</span>':item.request?`<span class="already-listed">${item.request.status==="fulfilled"?"Loop closed":"Already requested"} (#${item.request.request_id})</span>`:`<button type="button" class="tmdb-request" data-id="${esc(item.id)}" data-kind="${kind}" data-title="${esc(item.title)}">Request</button>`}</div>`).join("")}catch(error){if(sequence===tmdbSearchSequence)results.innerHTML=`<div class="tmdb-message">${esc(error.message)}</div>`}finally{if(sequence===tmdbSearchSequence)button.disabled=false}}
async function requestTmdbTitle(button){const title=button.dataset.title;if(!window.confirm(`Request “${title}” from TMDB?`))return;button.disabled=true;showRequestStatus("Validating title and sending request…");try{const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"request_tmdb_title",kind:button.dataset.kind,id:button.dataset.id})});const result=await response.json();if(!response.ok||!result.ok)throw new Error(result.error||"Request failed");showRequestStatus(`Request #${result.request_id} sent: ${result.title}`)}catch(error){showRequestStatus(`Could not send request: ${error.message}`)}finally{button.disabled=false}}
function showRequestStatus(message){let node=document.getElementById("request-status");if(!node){node=document.createElement("div");node.id="request-status";node.className="request-status";node.setAttribute("role","status");document.body.appendChild(node)}node.textContent=message;clearTimeout(node._timer);node._timer=setTimeout(()=>node.remove(),5000)}
async function loadRequestHistory(){const list=document.getElementById("request-list");list.textContent="Loading requests…";try{const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"list_requests",kind:current().key})});const data=await response.json();if(!response.ok||!data.ok)throw new Error(data.error||"Could not load requests");if(!data.requests.length){list.textContent="No requests recorded yet.";return}const visible=data.requests.filter(r=>!document.getElementById("hide-loop-closed").checked||r.status!=="fulfilled");if(!visible.length){list.textContent="No open requests. Uncheck Hide ‘Loop closed’ to show fulfilled requests.";return}list.innerHTML=visible.map(r=>{const closed=r.status==="fulfilled",label=closed?"Loop closed":r.status==="in_progress"?"In progress":r.status==="declined"?"Declined":"Open",details=[r.source,r.media_type==="tv"?"TV show":"Movie",r.requester?`for ${r.requester}`:"",r.created_at].filter(Boolean).join(" · ");return `<div class="tracked-request"><div><strong>#${r.id} ${esc(r.title)}</strong><span class="request-state${closed?" closed":""}">${label}</span><span class="request-meta">${esc(details)} · Telegram ${esc(r.notification_status)}</span>${closed&&r.close_note?`<span class="request-meta">Close note: ${esc(r.close_note)}</span>`:""}</div>${!closed&&r.status!=="declined"?`<button type="button" class="request-close" data-request-id="${r.id}">Close</button>`:""}</div>`}).join("")}catch(error){list.textContent=`Could not load request history: ${error.message}`}}
async function closeTrackedRequest(button){const closeNote=prompt("Add a note for closing this request (optional):","");if(closeNote===null)return;button.disabled=true;try{const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"close_request",kind:current().key,request_id:button.dataset.requestId,close_note:closeNote})});const data=await response.json();if(!response.ok||!data.ok)throw new Error(data.error||"Could not close request");showRequestStatus(`Request #${button.dataset.requestId} closed`);await loadRequestHistory()}catch(error){showRequestStatus(`Could not close request: ${error.message}`);button.disabled=false}}
document.querySelector(".request-panel").addEventListener("toggle",e=>{if(e.target.open)loadRequestHistory()});
document.getElementById("hide-loop-closed").addEventListener("change",loadRequestHistory);
document.addEventListener("click",e=>{const close=e.target.closest(".request-close");if(close){closeTrackedRequest(close);return}if(e.target.closest("#request-refresh"))loadRequestHistory()});
const popCache=new Map();let hoverTimer;async function showMediaInfo(link){const id=link.dataset.tmdb,kind=link.dataset.kind,key=kind+":"+id,pop=document.getElementById("media-pop");let info=link.dataset.overview!==undefined?{overview:link.dataset.overview,year:link.dataset.year,poster:link.dataset.poster}:popCache.get(key);if(!info){try{const url=new URL(location.href);url.searchParams.set("action","details");url.searchParams.set("kind",kind);url.searchParams.set("id",id);const response=await fetch(url);if(!response.ok)return;info=await response.json();popCache.set(key,info)}catch(_){return}}if(!link.matches(":hover"))return;pop.innerHTML=`${info.poster?`<img src="${esc(info.poster)}" alt="${esc(link.dataset.title)} poster">`:""}<div class="pop-copy"><div class="pop-title">${esc(link.dataset.title)}</div>${info.year?`<div class="pop-year">${esc(info.year)}</div>`:""}<div class="pop-desc">${esc(info.overview||"No description available.")}</div></div>`;pop.classList.toggle("no-image",!info.poster);const rect=link.getBoundingClientRect(),width=Math.min(390,innerWidth-24);pop.style.left=Math.max(12,Math.min(rect.left,innerWidth-width-12))+"px";pop.style.top=Math.min(rect.bottom+8,innerHeight-190)+"px";pop.classList.add("show")}
function hideMediaInfo(){clearTimeout(hoverTimer);document.getElementById("media-pop").classList.remove("show")}
document.addEventListener("mouseover",e=>{const link=e.target.closest(".media-title");if(link){clearTimeout(hoverTimer);hoverTimer=setTimeout(()=>showMediaInfo(link),250)}});document.addEventListener("mouseout",e=>{if(e.target.closest(".media-title"))hideMediaInfo()});document.addEventListener("click",e=>{const more=e.target.closest(".more");if(more){const watch=more.closest(".watch");watch.classList.toggle("open");more.textContent=watch.classList.contains("open")?"show less":`+${more.dataset.n} more`}});
document.addEventListener("click",e=>{const statusButton=e.target.closest(".status-request"),tmdbButton=e.target.closest(".tmdb-request");if(statusButton)requestTitle(statusButton);else if(tmdbButton)requestTmdbTitle(tmdbButton)});document.getElementById("tmdb-search").addEventListener("click",searchTmdb);document.getElementById("q").addEventListener("keydown",e=>{if(e.key==="Enter"){e.preventDefault();searchTmdb()}});document.getElementById("q").addEventListener("input",e=>{const value=e.target.value;clearTimeout(timer);timer=setTimeout(()=>{state.q=value;renderTable()},100);if(!value)clearTmdbResults()});document.getElementById("q").addEventListener("search",e=>{if(!e.target.value)clearTmdbResults()});let timer;renderAll();
</script></body></html>"""


def main():
    if parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("help", [""])[0] == "1":
        emit_headers()
        sys.stdout.write("""<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Jellyfin vs Plex Help</title><style>body{font:16px/1.6 system-ui,sans-serif;background:#f8fafc;color:#0f172a;margin:0;padding:24px}.box{max-width:820px;margin:4vh auto;background:white;padding:28px;border:1px solid #e2e8f0;border-radius:16px}h1{margin-top:0}h2{margin:24px 0 6px;font-size:19px}a{color:#4f46e5;font-weight:700}li{margin:7px 0}</style><main class=\"box\"><p><a href=\"tim2tim.cgi\">← Back to Jellyfin vs Plex</a></p><h1>Jellyfin vs Plex help</h1><p>This dashboard compares the generated Jellyfin list with Tim's Plex library to show which titles are shared and which are missing from either side.</p><h2>Browse and compare</h2><ul><li>Choose Movies or TV Shows. Summary cards count titles in both lists, Jellyfin only, and Plex only.</li><li>Search by title or watch option. The filter menu can show a result group, genre, or the 50 most recently added to Tim's Plex. Search and filters combine.</li><li>Click a column heading to sort. Plex-only titles are prioritized in date sorting so likely collection gaps are easy to spot.</li><li>Click or hover a title for TMDB details when available. Watch Options lists known places to stream or watch the title.</li></ul><h2>Request a title</h2><ul><li>Search for an existing title and select its request action, or use Search TMDB to find a title that is not in this comparison.</li><li>Enter a requester name when prompted. Requests are recorded and sent to the configured Telegram destination.</li><li>Open Request history and status to inspect recent requests. Refresh reloads the list; Close marks an active request as fulfilled.</li></ul><p>The comparison data comes from the CSV refresh process, so library changes appear after the data is regenerated.</p><p><a href=\"tim2tim.cgi\">Return to Jellyfin vs Plex →</a></p></main></html>""")
        return
    if parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("action", [""])[0] == "export_open_requests":
        send_open_request_list()
        return
    path, candidates = find_csv()
    if not path:
        render_error(candidates)
        return
    try:
        rows = load_rows(path)
    except (OSError, UnicodeError, csv.Error) as exc:
        emit_headers("500 Internal Server Error")
        sys.stdout.write("<!doctype html><title>Comparison read error</title><h1>Could not read comparison CSV</h1><p>%s</p>" % esc(exc))
        return
    if os.environ.get("REQUEST_METHOD", "GET").upper() == "POST":
        handle_post(rows, read_post_fields())
        return
    if parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("action", [""])[0] == "details":
        send_details(rows)
        return
    payload = {
        "datasets": [
            {"key": "movies", "label": "Movies", "rows": rows["Movies"]},
            {"key": "shows", "label": "TV Shows", "rows": rows["Shows"]},
        ],
    }
    data_json = json.dumps(payload, ensure_ascii=True).replace("</", "<\\/")
    timestamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(os.path.getmtime(path)))
    page = TEMPLATE.replace("__DATA__", data_json).replace("__DIR__", esc(os.path.dirname(path))).replace("__TS__", esc(timestamp))
    emit_headers()
    sys.stdout.write(page)


if __name__ == "__main__":
    main()
