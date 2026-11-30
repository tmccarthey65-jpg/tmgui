#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Portable CGI edition of the weekly US home-video release page.

Python 3.7+ standard library only. Configure TMDB_API_KEY in the CGI
environment, or put the key in ~/.tmdb-api-key for the account running CGI.
"""

from datetime import date, datetime, timedelta
from html import escape
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, quote
from urllib.request import Request, urlopen
import json
import os
import sys

API = "https://api.themoviedb.org/3"
IMAGE = "https://image.tmdb.org/t/p/w300"
LOGO = "https://image.tmdb.org/t/p/w45"
TIMEOUT = 12
MAX_PER_WEEK = 12


def get_api_key():
    key = os.environ.get("TMDB_API_KEY", "").strip()
    if key:
        return key
    # HOME and passwd lookups can point to different places under Apache, so
    # allow an explicit path and then try the effective CGI account's home.
    candidates = []
    configured = os.environ.get("TMDB_API_KEY_FILE", "").strip()
    if configured:
        candidates.append(configured)
    home = os.environ.get("HOME", "").strip()
    if home:
        candidates.append(os.path.join(home, ".tmdb-api-key"))
    try:
        import pwd
        account_home = pwd.getpwuid(os.geteuid()).pw_dir
        if account_home:
            candidates.append(os.path.join(account_home, ".tmdb-api-key"))
    except (ImportError, KeyError, OSError, AttributeError):
        pass
    for path in candidates:
        try:
            with open(path, encoding="utf-8") as fh:
                key = fh.read().strip()
            if key:
                return key
        except OSError:
            pass
    return ""


TMDB_KEY = get_api_key()
_genre_cache = None
_provider_cache = {}


def tmdb(path, params=None):
    if not TMDB_KEY:
        return {}
    query = dict(params or {})
    query["api_key"] = TMDB_KEY
    req = Request(API + path + "?" + urlencode(query),
                  headers={"User-Agent": "HomeVideoCGI/1.0"})
    try:
        with urlopen(req, timeout=TIMEOUT) as response:
            return json.loads(response.read().decode("utf-8"))
    except (HTTPError, URLError, TimeoutError, ValueError, OSError):
        return {}


def genres():
    global _genre_cache
    if _genre_cache is None:
        _genre_cache = {g["id"]: g["name"] for g in
                        tmdb("/genre/movie/list", {"language": "en-US"}).get("genres", [])}
    return _genre_cache


def week_bounds(offset):
    today = date.today()
    monday = today - timedelta(days=today.weekday()) + timedelta(weeks=offset)
    return monday, monday + timedelta(days=6)


def releases(start, end):
    params = {
        "sort_by": "popularity.desc",
        "release_date.gte": start.isoformat(), "release_date.lte": end.isoformat(),
        "with_release_type": "2|3|4|5|6", "region": "US", "watch_region": "US",
        "language": "en-US", "with_original_language": "en", "page": 1,
    }
    movies = tmdb("/discover/movie", params).get("results", [])
    if not movies:
        params.pop("release_date.gte", None)
        params.pop("release_date.lte", None)
        params.pop("watch_region", None)
        params["primary_release_date.gte"] = start.isoformat()
        params["primary_release_date.lte"] = end.isoformat()
        movies = tmdb("/discover/movie", params).get("results", [])
    return movies[:MAX_PER_WEEK]


def providers(movie_id):
    if movie_id not in _provider_cache:
        us = tmdb("/movie/%s/watch/providers" % quote(str(movie_id))).get("results", {}).get("US", {})
        items, seen = [], set()
        for item in us.get("flatrate", []) + us.get("rent", [])[:2]:
            name = item.get("provider_name", "")
            if name and name not in seen:
                items.append({"name": name, "logo": item.get("logo_path", ""),
                              "rent": item in us.get("rent", [])})
                seen.add(name)
        _provider_cache[movie_id] = items[:5]
    return _provider_cache[movie_id]


def e(value):
    return escape(str(value or ""), quote=True)


def movie_card(movie):
    title = str(movie.get("title") or "Unknown")
    summary = str(movie.get("overview") or "")
    summary = summary[:110] + ("…" if len(summary) > 110 else "")
    try:
        rating = float(movie.get("vote_average") or 0)
    except (TypeError, ValueError):
        rating = 0
    try:
        votes = int(movie.get("vote_count") or 0)
    except (TypeError, ValueError):
        votes = 0
    color = "#6ee7b7" if rating >= 7.5 else "#f5c842" if rating >= 6 else "#f87171" if rating else "#777"
    rating_label = "%.1f" % rating if votes > 10 else "NR"
    release = str(movie.get("release_date") or "")
    try:
        shown_date = datetime.strptime(release, "%Y-%m-%d").strftime("%b/%d")
        year = release[:4]
    except ValueError:
        shown_date, year = release, ""
    genre_map = genres()
    genre_names = [genre_map[g] for g in movie.get("genre_ids", []) if g in genre_map]
    mid = movie.get("id")
    tmdb_url = "https://www.themoviedb.org/movie/%s" % quote(str(mid)) if mid else "#"
    watch_url = "https://www.justwatch.com/us/search?q=" + quote(title)
    poster = movie.get("poster_path")
    poster_html = ('<img class="poster" src="%s%s" alt="%s poster" loading="lazy">' %
                   (IMAGE, e(poster), e(title))) if poster else '<div class="no-poster">🎬</div>'
    badges = []
    if mid:
        for provider in providers(mid):
            name = provider["name"]
            label = name + (" (rent)" if provider["rent"] else "")
            if provider["logo"]:
                badges.append('<img class="provider" src="%s%s" alt="%s" title="%s">' %
                              (LOGO, e(provider["logo"]), e(name), e(label)))
            else:
                badges.append('<span class="badge" title="%s">%s%s</span>' %
                              (e(label), e(name[:10]), " 🔑" if provider["rent"] else ""))
    return ("<article class=\"card\"><a href=\"%s\" target=\"_blank\" rel=\"noopener\">%s</a>"
            "<div class=\"rating\" style=\"color:%s\">★ %s</div><div class=\"title\">%s</div>"
            "<div class=\"meta\">%s (Theater: %s)<br>Genres: %s</div>"
            "<div class=\"providers\">%s</div><div class=\"overview\">%s</div>"
            "<a class=\"watch-link\" href=\"%s\" target=\"_blank\" rel=\"noopener\">Where to watch →</a></article>" %
            (e(tmdb_url), poster_html, color, rating_label, e(title), e(year), e(shown_date),
             e(", ".join(genre_names)), "".join(badges) or "<span class=\"muted\">No provider data</span>",
             e(summary), e(watch_url)))


CSS = """
*{box-sizing:border-box}body{margin:0;padding:28px 18px;background:#1a1a2e;color:#e0e0e0;font-family:Georgia,serif}
.container{max-width:1100px;margin:auto}header{text-align:center;margin:0 0 30px}h1{color:#f5c842;font-size:2.35em;margin:0 0 8px}header p{color:#aaa;font-style:italic;margin:0}
.legend{display:flex;gap:10px;justify-content:center;flex-wrap:wrap;margin:22px 0 34px;font:12px sans-serif}.legend span{background:#16213e;padding:7px 11px;border-radius:20px}
.section{margin:0 0 42px}.week-title{color:#f5c842;border-bottom:2px solid #f5c842;padding:10px 0;margin-bottom:16px;font:bold 17px sans-serif}.week-title.next{color:#60a5fa;border-color:#3b82f6}.week-title.prev{color:#9ca3af;border-color:#4b5563;display:flex;justify-content:space-between;align-items:center;gap:12px}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(160px,1fr));gap:15px}.card{background:#16213e;border:1px solid #2a2a4a;border-radius:10px;padding:13px;min-width:0}.poster{width:100%;border-radius:6px;margin-bottom:9px}.no-poster{height:160px;display:grid;place-items:center;background:#0d1626;border-radius:6px;margin-bottom:9px;font-size:30px}
.rating,.title{font:bold 14px sans-serif;margin-bottom:5px}.title{color:#eee;line-height:1.35}.meta,.overview{font:12px/1.45 sans-serif;color:#9ca3af;margin-bottom:7px}.providers{min-height:24px;margin:6px 0;display:flex;align-items:center;flex-wrap:wrap;gap:4px}.provider{height:20px;border-radius:3px}.badge{font:11px sans-serif;background:#344155;padding:4px 6px;border-radius:4px}.muted,.empty{color:#778}.watch-link{font:12px sans-serif;color:#60a5fa;text-decoration:none}.watch-link:hover{text-decoration:underline}
.select{background:#16213e;color:#eee;border:1px solid #4b5563;padding:6px 8px;border-radius:6px}.prevweek{margin-top:14px}footer{text-align:center;color:#778;font:13px sans-serif;margin:28px 0}footer b{color:#f5c842}footer a{color:#60a5fa}
@media(max-width:600px){body{padding:16px 11px}h1{font-size:1.8em}.grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:9px}.card{padding:9px}}
"""


def section(label, css_class, start, end):
    movies = releases(start, end)
    date_label = "%s – %s" % (start.strftime("%b %-d"), end.strftime("%b %-d"))
    cards = "".join(movie_card(m) for m in movies)
    body = '<div class="grid">%s</div>' % cards if cards else '<div class="empty">No releases found for this period.</div>'
    return '<section class="section"><div class="week-title %s">%s <small>(%s)</small></div>%s</section>' % (
        css_class, label, date_label, body)


def page():
    today = date.today()
    parts = [section("🎬 This Week", "", *week_bounds(0)),
             section("⏭ Coming Next Week", "next", *week_bounds(1))]
    options, weeks = [], []
    for offset in range(1, 7):
        start, end = week_bounds(-offset)
        value = "week-%d" % offset
        options.append('<option value="%s">%d Week%s Ago (%s – %s)</option>' % (
            value, offset, "s" if offset > 1 else "", start.strftime("%b %-d"), end.strftime("%b %-d")))
        cards = "".join(movie_card(m) for m in releases(start, end))
        content = '<div class="grid">%s</div>' % cards if cards else '<div class="empty">No releases found for this period.</div>'
        weeks.append('<div class="prevweek" id="%s" style="display:%s">%s</div>' %
                     (value, "block" if offset == 1 else "none", content))
    parts.append('<section class="section"><div class="week-title prev">⏮ Previous Weeks'
                 '<select class="select" id="prev-select">%s</select></div>%s</section>' %
                 ("".join(options), "".join(weeks)))
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>New to Home Video</title><style>%s</style></head><body><main class="container">'
            '<header><h1>🎬 New to Home Video</h1><p>🇺🇸 US Releases · All Streaming Services · Updated %s</p></header>'
            '<div class="legend"><span>★ 7.5+ Great</span><span>★ 6.0–7.4 Good</span><span>★ Below 6.0</span>'
            '<span>NR = Not enough votes</span><span>🔑 = Rent/Buy only</span></div>%s'
            '<footer>Data from <b>TMDB</b> · <a href="https://www.justwatch.com">JustWatch</a></footer>'
            '</main><script>document.getElementById("prev-select").addEventListener("change",function(){'
            'document.querySelectorAll(".prevweek").forEach(function(x){x.style.display="none";});'
            'document.getElementById(this.value).style.display="block";});</script></body></html>') % (
                CSS, today.strftime("%B %-d, %Y"), "".join(parts))


def emit(status, body, content_type="text/html; charset=utf-8"):
    raw = body.encode("utf-8")
    sys.stdout.write("Status: %s\r\n" % status)
    sys.stdout.write("Content-Type: %s\r\n" % content_type)
    sys.stdout.write("Cache-Control: no-store\r\n")
    sys.stdout.write("X-Content-Type-Options: nosniff\r\n")
    sys.stdout.write("Content-Length: %d\r\n\r\n" % len(raw))
    sys.stdout.flush()
    sys.stdout.buffer.write(raw)


def main():
    if not TMDB_KEY:
        emit("503 Service Unavailable", "TMDB API key is not readable by CGI. Set TMDB_API_KEY or TMDB_API_KEY_FILE in Apache, or put .tmdb-api-key in the CGI account's home directory.\n",
             "text/plain; charset=utf-8")
        return
    try:
        emit("200 OK", page())
    except Exception:
        emit("502 Bad Gateway", "Unable to load movie data from TMDB. Please try again later.\n",
             "text/plain; charset=utf-8")


if __name__ == "__main__":
    main()
