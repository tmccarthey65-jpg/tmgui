#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Family Media Tracker -- a self-contained CGI script.

Reads every comparison_*.csv in a data directory and serves a friendly,
searchable, sortable web page (Movies / TV Shows).

Requirements: Python 3.7+. Standard library only. Nothing to install.

Data directory resolution (first that contains comparison_*.csv wins):
  1. $COMPARISON_DATA_DIR
  2. /home/timmccarthey/data
  3. <script_dir>/data
  4. <script_dir>
  5. current working directory

Deploy: drop this file into Apache's cgi-bin (e.g. /var/www/cgi-bin/tracker.cgi),
chmod +x, and make sure cgi-bin is enabled. See the bottom of this file.
"""

import csv
import glob
import json
import os
import re
import shlex
import subprocess
import sys
import time
from urllib.parse import parse_qs
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from urllib.error import HTTPError, URLError
from request_tracker import close_request, list_requests, record_request, request_statuses, set_notification

# --------------------------------------------------------------------------- #
# Configuration
# --------------------------------------------------------------------------- #

DATA_DIR_ENV = os.environ.get("COMPARISON_DATA_DIR", "").strip()
DEFAULT_DIR = "/home/timmccarthey/data"

# Columns that are NOT "owners" -- everything else in the header is a person.
META_COLS = {
    "Title", "Release_Date", "Year", "TMDB_ID", "Tim_Plex_Added_At", "Tim_Plex_Seasons", "Genres", "Watch_Options",
    "Total_Copies", "Missing_From", "Last_Episode_Air_Date",
}

LINK_RE = re.compile(r'^=HYPERLINK\("([^"]+)","(.*)"\)\s*$', re.S)
TMDB_API = "https://api.themoviedb.org/3"


# --------------------------------------------------------------------------- #
# Data loading
# --------------------------------------------------------------------------- #

def script_dir():
    try:
        return os.path.dirname(os.path.abspath(__file__))
    except NameError:
        return os.getcwd()


def resolve_data_dir():
    candidates = []
    if DATA_DIR_ENV:
        candidates.append(DATA_DIR_ENV)
    candidates.append(DEFAULT_DIR)
    candidates.append(os.path.join(script_dir(), "data"))
    candidates.append(script_dir())
    candidates.append(os.getcwd())

    for d in candidates:
        if d and glob.glob(os.path.join(d, "comparison_*.csv")):
            return d

    # Nothing found: report the primary place we looked.
    return candidates[1] if len(candidates) > 1 else (candidates[0] if candidates else DEFAULT_DIR)


def clean_title(raw, tmdb_id, kind):
    """Extract (title, url) from an Excel HYPERLINK formula or a plain title."""
    raw = (raw or "").strip()
    m = LINK_RE.match(raw)
    if m:
        return m.group(2).strip(), m.group(1).strip()
    # Plain title (not a formula). Some cells wrap the title in literal quotes.
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        raw = raw[1:-1].replace('""', '"').strip()
    url = ""
    if tmdb_id:
        url = "https://www.themoviedb.org/%s/%s" % (kind, tmdb_id.strip())
    return raw, url


def label_for(filename):
    low = filename.lower()
    if "movie" in low:
        return "movie", "Movies"
    if "tv" in low or "show" in low:
        return "tv", "TV Shows"
    base = os.path.splitext(os.path.basename(filename))[0]
    if base.startswith("comparison_"):
        base = base[len("comparison_"):]
    return "tv", base.replace("_", " ").title()


def load_file(path):
    kind, label = label_for(os.path.basename(path))
    rows = []
    persons = []
    with open(path, newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        header = reader.fieldnames or []
        persons = [h for h in header if h not in META_COLS]
        for rec in reader:
            title, url = clean_title(rec.get("Title"), rec.get("TMDB_ID"), kind)
            if not title:
                continue
            date = (rec.get("Release_Date") or rec.get("Last_Episode_Air_Date") or "").strip()
            year = (rec.get("Year") or "").strip()
            watch = [w.strip() for w in (rec.get("Watch_Options") or "").split(",") if w.strip()]
            genres = [g.strip() for g in (rec.get("Genres") or "").split(",") if g.strip()]
            try:
                tim_plex_added_at = int((rec.get("Tim_Plex_Added_At") or "").strip() or 0)
            except ValueError:
                tim_plex_added_at = 0
            owners = [(rec.get(p, "").strip().upper() == "YES") for p in persons]
            try:
                copies = int((rec.get("Total_Copies") or "0").strip() or 0)
            except ValueError:
                copies = sum(owners)
            missing_raw = (rec.get("Missing_From") or "").strip()
            missing = [m.strip() for m in missing_raw.split(",") if m.strip()]
            rows.append({
                "t": title,
                "u": url,
                "id": (rec.get("TMDB_ID") or "").strip(),
                "d": date,
                "y": year,
                "o": owners,
                "c": copies,
                "m": missing,
                "w": watch,
                "g": genres,
                "ta": tim_plex_added_at,
                "ts": (rec.get("Tim_Plex_Seasons") or "").strip(),
            })
    return {
        "key": kind,
        "label": label,
        "kind": kind,
        "file": os.path.basename(path),
        "persons": persons,
        "rows": rows,
    }


def load_datasets(data_dir):
    files = sorted(glob.glob(os.path.join(data_dir, "comparison_*.csv")))
    datasets = [load_file(f) for f in files]
    # Movies before TV for a tidy default order.
    datasets.sort(key=lambda d: (0 if d["kind"] == "movie" else 1, d["label"]))
    return datasets


def load_storage_report(data_dir):
    """Read the filesystem usage report copied alongside the comparison CSVs."""
    try:
        with open(os.path.join(data_dir, "plex_media_storage.json"), encoding="utf-8") as fh:
            report = json.load(fh)
    except (OSError, ValueError):
        return {}
    volumes = report.get("volumes", {}) if isinstance(report, dict) else {}
    storage = {}
    for person in ("tim", "mike", "mom", "dennis"):
        # Movies and shows usually share a filesystem; count that volume once.
        volume = volumes.get(person + "-movies") or volumes.get(person + "-shows") or {}
        try:
            used, total = int(volume.get("used_bytes", 0)), int(volume.get("total_bytes", 0))
        except (TypeError, ValueError):
            continue
        if used >= 0 and total > 0:
            storage[person] = {"used": used, "total": total,
                               "percent": min(100, max(0, used * 100 / total))}
    return storage


# --------------------------------------------------------------------------- #
# Page template
# --------------------------------------------------------------------------- #

TEMPLATE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Family Media Tracker</title>
<style>
  :root{
    --bg:#0f172a; --panel:#ffffff; --ink:#0f172a; --muted:#64748b;
    --line:#e2e8f0; --line2:#eef2f7; --brand:#4f46e5; --brand2:#7c3aed;
    --good:#059669; --good-bg:#ecfdf5; --bad:#dc2626; --bad-bg:#fef2f2;
    --amber:#d97706; --amber-bg:#fffbeb; --shadow:0 1px 2px rgba(15,23,42,.06),0 8px 24px -12px rgba(15,23,42,.25);
    --p0:#0d9488; --p1:#4f46e5; --p2:#db2777; --p3:#ea580c; --p4:#0891b2; --p5:#7c3aed;
  }
  *{box-sizing:border-box}
  html,body{margin:0;padding:0}
  body{
    font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;
    color:var(--ink);
    background:
      radial-gradient(1200px 500px at 10% -10%, #eef2ff 0%, rgba(238,242,255,0) 60%),
      radial-gradient(1000px 500px at 110% 0%, #fdf2f8 0%, rgba(253,242,248,0) 55%),
      #f8fafc;
    min-height:100vh;
  }
  .wrap{max-width:1440px;margin:0 auto;padding:22px 20px 80px}
  header.top{display:flex;align-items:flex-start;justify-content:space-between;gap:16px;flex-wrap:wrap;margin-bottom:8px}
  .brand{display:flex;align-items:center;gap:13px}
  .logo{width:46px;height:46px;border-radius:13px;display:grid;place-items:center;color:#fff;font-size:22px;
    background:linear-gradient(135deg,var(--brand),var(--brand2));box-shadow:0 8px 20px -8px var(--brand)}
  h1{font-size:22px;margin:0;letter-spacing:-.02em}
  .sub{color:var(--muted);font-size:13px;margin-top:2px}
  .gen{color:var(--muted);font-size:12px;text-align:right;line-height:1.5}
  .gen code{background:#eef2ff;color:#4338ca;padding:1px 6px;border-radius:6px;font-size:11px}
  .movie-link{display:inline-flex;align-items:center;gap:7px;margin-top:8px;padding:9px 13px;border-radius:10px;
    background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;font-size:13px;font-weight:700;
    text-decoration:none;box-shadow:var(--shadow);white-space:nowrap}
  .movie-link:hover{filter:brightness(1.08);transform:translateY(-1px)}

  .tabs{display:flex;gap:8px;margin:18px 0 4px;flex-wrap:wrap}
  .tab{border:1px solid var(--line);background:#fff;color:var(--ink);font-weight:600;font-size:14px;
    padding:9px 16px;border-radius:11px;cursor:pointer;display:flex;align-items:center;gap:9px;transition:.15s;box-shadow:var(--shadow)}
  .tab:hover{border-color:#c7d2fe;transform:translateY(-1px)}
  .tab.active{background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;border-color:transparent}
  .tab .cnt{font-size:11px;font-weight:700;padding:1px 8px;border-radius:20px;background:#eef2ff;color:#4338ca}
  .tab.active .cnt{background:rgba(255,255,255,.22);color:#fff}

  .stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin:16px 0}
  .stat{background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:13px 15px;box-shadow:var(--shadow)}
  .stat .k{font-size:12px;color:var(--muted);font-weight:600;display:flex;align-items:center;gap:7px;text-transform:uppercase;letter-spacing:.04em}
  .stat .v{font-size:26px;font-weight:800;margin-top:5px;letter-spacing:-.02em}
  .stat .disk{margin-top:10px}
  .disk-label{display:flex;justify-content:space-between;gap:8px;color:var(--muted);font-size:11px;font-weight:600;margin-bottom:5px}
  .disk-track{height:8px;background:#e2e8f0;border-radius:999px;overflow:hidden}
  .disk-fill{height:100%;border-radius:inherit;background:linear-gradient(90deg,#10b981,#4f46e5)}
  .dot{width:9px;height:9px;border-radius:50%;display:inline-block}

  .toolbar{display:flex;gap:10px;flex-wrap:wrap;align-items:center;margin:6px 0 14px;position:sticky;top:0;z-index:20;
    padding:10px;background:rgba(248,250,252,.85);backdrop-filter:blur(8px);border-radius:14px}
  .search{flex:1 1 260px;min-width:200px;position:relative}
  .search input{width:100%;padding:11px 14px 11px 38px;border:1px solid var(--line);border-radius:11px;font-size:14px;background:#fff;box-shadow:var(--shadow)}
  .search input:focus{outline:none;border-color:var(--brand);box-shadow:0 0 0 3px rgba(79,70,229,.15)}
  .search .ico{position:absolute;left:12px;top:50%;transform:translateY(-50%);color:#94a3b8;font-size:15px}
  select.flt{padding:11px 34px 11px 13px;border:1px solid var(--line);border-radius:11px;font-size:14px;font-weight:600;background:#fff;cursor:pointer;box-shadow:var(--shadow);appearance:none;
    background-image:url("data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='12' height='12' viewBox='0 0 24 24' fill='none' stroke='%2364748b' stroke-width='3'><path d='M6 9l6 6 6-6'/></svg>");background-repeat:no-repeat;background-position:right 12px center}
  .rescount{font-size:13px;color:var(--muted);font-weight:600;white-space:nowrap}
  .help-box{margin:8px 0 14px;padding:12px 16px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:var(--shadow);color:#334155;font-size:13px;line-height:1.55}
  .help-box summary,.table-section>summary,.request-panel summary{font-family:inherit;font-size:13px;line-height:1.55;font-weight:750;color:var(--ink);cursor:pointer}
  .help-box p{margin:8px 0 0}.help-link{color:var(--brand);font-weight:700}
  .table-section>summary{margin-bottom:12px;padding:12px 16px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:var(--shadow)}
  .table-section:not([open])>summary{margin-bottom:0}

  .tmdb-search-button,.tmdb-request{border:0;border-radius:9px;padding:10px 13px;background:linear-gradient(135deg,var(--brand),var(--brand2));color:#fff;font-weight:700;cursor:pointer;white-space:nowrap}
  .tmdb-search-button:disabled,.tmdb-request:disabled{opacity:.55;cursor:wait}
  .tmdb-results{max-width:680px;margin:-4px 0 14px}.tmdb-result{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:9px 10px;background:#fff;border:1px solid var(--line2);border-radius:9px;margin-bottom:6px}
  .tmdb-result a{color:var(--brand);font-weight:650}.tmdb-result .result-meta{font-size:12px;color:var(--muted)}.tmdb-result .listed{font-size:12px;color:var(--good);font-weight:700}
  .request-panel{margin:18px 0;background:#fff;border:1px solid var(--line);border-radius:14px;padding:12px 16px;box-shadow:var(--shadow)}
  .request-panel summary{padding:4px 0}.request-panel .request-list{margin-top:10px}
  .tracked-request{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:9px 0;border-top:1px solid var(--line2)}
  .tracked-request .request-meta{display:block;color:var(--muted);font-size:12px;margin-top:3px}
  .request-state{display:inline-block;font-size:11px;font-weight:750;padding:3px 8px;border-radius:20px;background:var(--amber-bg);color:var(--amber);margin-left:6px}
  .request-state.closed{background:var(--good-bg);color:var(--good)}
  .request-close,.request-refresh{border:0;border-radius:8px;padding:7px 10px;background:#e2e8f0;color:#334155;font-weight:700;cursor:pointer;white-space:nowrap}
  .request-close:hover,.request-refresh:hover{filter:brightness(.96)}.request-close:disabled{opacity:.55;cursor:wait}

  .tablewrap{background:var(--panel);border:1px solid var(--line);border-radius:16px;box-shadow:var(--shadow);overflow:auto;max-height:calc(100vh - 40px)}
  table{border-collapse:separate;border-spacing:0;width:100%;font-size:14px}
  thead th{position:sticky;top:0;z-index:5;background:#f8fafc;text-align:left;font-size:12px;text-transform:uppercase;letter-spacing:.04em;
    color:var(--muted);font-weight:700;padding:12px 14px;border-bottom:1px solid var(--line);white-space:nowrap;cursor:pointer;user-select:none}
  thead th:hover{color:var(--brand)}
  thead th .arw{opacity:.35;margin-left:4px;font-size:10px}
  thead th.sorted .arw{opacity:1;color:var(--brand)}
  tbody td{padding:11px 14px;border-bottom:1px solid var(--line2);vertical-align:top}
  tbody tr:hover{background:#fafbff}
  tbody tr:last-child td{border-bottom:none}

  .title a{color:var(--ink);font-weight:650;text-decoration:none;line-height:1.3}
  .title a:hover{color:var(--brand);text-decoration:underline}
  .title .meta{color:var(--muted);font-size:12px;margin-top:3px}
  .media-pop{position:fixed;z-index:50;display:none;width:min(390px,calc(100vw - 24px));padding:12px;background:#fff;border:1px solid var(--line);border-radius:12px;box-shadow:0 12px 36px rgba(15,23,42,.25);pointer-events:none;gap:12px}
  .media-pop.show{display:flex}.media-pop img{width:92px;max-height:138px;object-fit:cover;border-radius:6px;flex:none}.media-pop .pop-copy{font-size:13px;line-height:1.45;color:#334155}.media-pop .pop-title{font-weight:750;color:var(--ink);margin-bottom:5px}.media-pop .pop-year{font-size:11px;color:var(--muted);margin-bottom:6px}.media-pop .pop-desc{max-height:116px;overflow:hidden}.media-pop.no-image{display:block}
  .date{white-space:nowrap;color:#334155;font-variant-numeric:tabular-nums;font-size:13px}

  .owncell{display:flex;gap:5px;justify-content:center}
  .own{width:23px;height:23px;border-radius:8px;display:grid;place-items:center;font-size:12px;font-weight:800}
  .own.y{color:#fff}
  .own.n{background:#f1f5f9;color:#cbd5e1}
  td.pcol{text-align:center;width:46px}

  .copies{display:inline-block;min-width:26px;text-align:center;font-weight:800;padding:3px 9px;border-radius:9px;font-size:13px}
  .copies.full{background:var(--good-bg);color:var(--good)}
  .copies.some{background:var(--amber-bg);color:var(--amber)}
  .copies.none{background:var(--bad-bg);color:var(--bad)}

  .miss{display:flex;flex-wrap:wrap;gap:4px}
  .mipill{font-size:11px;font-weight:700;padding:2px 8px;border-radius:20px;background:var(--bad-bg);color:var(--bad);white-space:nowrap}
  button.mipill{border:0;cursor:pointer;font:inherit}
  button.mipill:hover{filter:brightness(.94);text-decoration:underline}
  .request-status{position:fixed;right:18px;bottom:18px;z-index:30;padding:10px 14px;border-radius:10px;background:#0f172a;color:#fff;box-shadow:var(--shadow);font-size:13px}
  .mipill.none{background:var(--good-bg);color:var(--good)}

  .watch{max-width:340px}
  .tags{display:flex;flex-wrap:wrap;gap:4px}
  .tag{font-size:11px;padding:2px 8px;border-radius:7px;background:#f1f5f9;color:#475569;white-space:nowrap}
  .tag.hid{display:none}
  .watch.open .tag.hid{display:inline-block}
  .more{font-size:11px;font-weight:700;color:var(--brand);cursor:pointer;background:none;border:none;padding:2px 4px;border-radius:6px}
  .more:hover{background:#eef2ff}
  .muted{color:#94a3b8}

  .empty{text-align:center;padding:60px 20px;color:var(--muted)}
  .empty .big{font-size:38px;margin-bottom:8px}
  .errbox{max-width:640px;margin:60px auto;background:#fff;border:1px solid var(--line);border-radius:16px;padding:26px 28px;box-shadow:var(--shadow)}
  .errbox h2{margin:0 0 10px;color:var(--bad)}
  .errbox code{background:#f1f5f9;padding:2px 6px;border-radius:6px;font-size:13px}
  .errbox ul{color:#334155;line-height:1.7}
  @media(max-width:820px){ .hide-sm{display:none} .watch{max-width:220px} }
</style>
</head>
<body>
<div class="wrap">
  <header class="top">
    <div class="brand">
      <div class="logo">&#127916;</div>
      <div>
        <h1>Family Media Tracker</h1>
        <div class="sub">Who owns what &mdash; across the whole collection</div>
      </div>
    </div>
    <div class="gen">Data folder<br><code>__DIR__</code><br>generated __TS__<br>
      <a class="movie-link" href="home_video.cgi">&#127916; New to Home Video</a>
    </div>
  </header>

  <details class="help-box"><summary>Quick guide: how to use the Media Tracker</summary>
    <p>Choose Movies or TV Shows, then search by title or watch option. Use the filter menu for genres, ownership gaps, titles everyone owns, or the 50 most recently added to Tim's Plex. Click a column heading to sort.</p>
    <p>Each owner's column shows whether that person has a copy. The copy count summarizes the family collection; missing-owner labels show who could add a copy. Click a title to open its TMDB page. Click a missing-owner label to start a request, or search for a title and use TMDB search to request something outside the list. Open Request history and status to review or close requests.</p>
    <p><a class="help-link" href="?help=1">Open the full Media Tracker help page →</a></p>
  </details>

  <div class="tabs" id="tabs"></div>
  <div class="stats" id="stats"></div>

  <div class="toolbar">
    <div class="search">
      <span class="ico">&#128269;</span>
      <input id="q" type="search" maxlength="120" placeholder="Filter titles or enter a title to request&hellip;" autocomplete="off">
    </div>
    <button type="button" class="tmdb-search-button" id="tmdb-search" hidden>Search TMDB</button>
    <select class="flt" id="filter"></select>
    <span class="rescount" id="rescount"></span>
  </div>
  <div class="tmdb-results" id="tmdb-results" aria-live="polite"></div>

  <details class="table-section" id="table-section" open>
    <summary>Title list</summary>
    <div class="tablewrap">
      <table id="grid">
        <thead><tr id="thead"></tr></thead>
        <tbody id="tbody"></tbody>
      </table>
      <div class="empty" id="empty" style="display:none">
        <div class="big">&#128269;</div>No titles match your filters.
      </div>
    </div>
  </details>
  <details class="request-panel"><summary>Request history and status</summary><button type="button" class="request-refresh" id="request-refresh">Refresh</button> <label><input type="checkbox" id="hide-loop-closed" checked> Hide “Loop closed”</label><div class="request-list" id="request-list" aria-live="polite">Open this section to load recent requests.</div></details>
</div>
<div class="media-pop" id="media-pop" role="tooltip"></div>

<script>
const DATA = __DATA__;
const REQUESTER = __REQUESTER__;

const PALETTE = ["--p0","--p1","--p2","--p3","--p4","--p5"];
const state = { ds:0, q:"", filter:"all", sort:{col:"d", dir:-1} };

function cssVar(name){ return getComputedStyle(document.documentElement).getPropertyValue(name).trim(); }
const PALETTE_VALS = PALETTE.map(cssVar);
function pColor(i){ return PALETTE_VALS[i % PALETTE_VALS.length]; }

function fmtDate(s){
  if(!s) return "";
  const d = new Date(s + "T00:00:00");
  if(isNaN(d)) return s;
  return d.toLocaleDateString(undefined,{year:"numeric",month:"short",day:"numeric"});
}
function esc(s){
  return String(s).replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
}
function formatBytes(value){
  if(!Number.isFinite(value) || value < 0) return "—";
  if(value < 1024) return `${value} B`;
  const units=["KB","MB","GB","TB","PB"];
  let n=value, i=-1;
  do { n/=1024; i++; } while(n>=1024 && i<units.length-1);
  return `${n.toFixed(1)} ${units[i]}`;
}
function safeUrl(u){
  return (typeof u === "string" && /^https?:\/\//i.test(u)) ? u : "";
}
const popCache = new Map();
let hoverTimer;
async function showMediaInfo(link){
  const id = link.dataset.tmdb, kind = link.dataset.kind;
  if(!id) return;
  const pop = document.getElementById("media-pop");
  const key = kind + ":" + id;
  let info = link.dataset.overview !== undefined
    ? {overview:link.dataset.overview, year:link.dataset.year, poster:link.dataset.poster}
    : popCache.get(key);
  if(!info){
    try { const res = await fetch(`${location.pathname}${location.search}${location.search ? "&" : "?"}action=details&kind=${encodeURIComponent(kind)}&id=${encodeURIComponent(id)}`); if(!res.ok) return; info = await res.json(); popCache.set(key,info); }
    catch(_) { return; }
  }
  if(!link.matches(":hover")) return;
  pop.innerHTML = `${info.poster?`<img src="${esc(info.poster)}" alt="${esc(link.dataset.title)} poster">`:""}<div class="pop-copy"><div class="pop-title">${esc(link.dataset.title)}</div>${info.year?`<div class="pop-year">${esc(info.year)}</div>`:""}<div class="pop-desc">${esc(info.overview || "No description available.")}</div></div>`;
  pop.classList.toggle("no-image",!info.poster);
  const rect=link.getBoundingClientRect(), width=Math.min(390,innerWidth-24);
  pop.style.left=Math.max(12,Math.min(rect.left,innerWidth-width-12))+"px";
  pop.style.top=Math.min(rect.bottom+8,innerHeight-190)+"px";
  pop.classList.add("show");
}
function hideMediaInfo(){ clearTimeout(hoverTimer); document.getElementById("media-pop").classList.remove("show"); }

function buildTabs(){
  const tabs = document.getElementById("tabs");
  tabs.innerHTML = DATA.datasets.map((d,i)=>
    `<button class="tab${i===state.ds?" active":""}" data-i="${i}">
       ${esc(d.label)} <span class="cnt">${d.rows.length}</span>
     </button>`).join("");
  tabs.querySelectorAll(".tab").forEach(b=> b.onclick = ()=>{ state.ds=+b.dataset.i; state.sort={col:"d",dir:-1}; clearTmdbSearch(); renderAll(); });
}

function buildStats(){
  const d = DATA.datasets[state.ds];
  const persons = d.persons;
  const n = d.rows.length;
  const counts = persons.map((p,pi)=> d.rows.filter(r=>r.o[pi]).length);
  const everyone = d.rows.filter(r=> r.o.every(Boolean)).length;
  let html = `<div class="stat"><div class="k">Titles</div><div class="v">${n}</div></div>`;
  html += `<div class="stat"><div class="k">Owned by everyone</div><div class="v">${everyone}</div></div>`;
  persons.forEach((p,pi)=>{
    const disk = DATA.storage[(p || "").trim().toLowerCase()];
    const diskHtml = disk ? `<div class="disk" title="${formatBytes(disk.used)} used of ${formatBytes(disk.total)} total"><div class="disk-label"><span>${formatBytes(disk.used)} used</span><span>${disk.percent.toFixed(1)}%</span></div><div class="disk-track" role="progressbar" aria-label="${esc(p)} disk usage" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${disk.percent.toFixed(1)}"><div class="disk-fill" style="width:${disk.percent}%"></div></div></div>` : "";
    html += `<div class="stat"><div class="k"><span class="dot" style="background:${pColor(pi)}"></span>${esc(p)}</div><div class="v">${counts[pi]}</div>${diskHtml}</div>`;
  });
  document.getElementById("stats").innerHTML = html;
}

function buildFilter(){
  const d = DATA.datasets[state.ds];
  let opts = `<option value="all">All titles</option><option value="recent50">Last 50 added to Tim's Plex</option><option value="everyone">Owned by everyone</option><option value="nobody">Owned by nobody</option>`;
  d.persons.forEach((p,pi)=>{ opts += `<option value="missing:${pi}">Missing from ${esc(p)}</option>`; });
  const genres = [...new Set(d.rows.flatMap(r => r.g || []))].sort((a,b)=>a.localeCompare(b));
  if(genres.length){
    opts += `<optgroup label="Genres">` + genres.map(g=>`<option value="genre:${esc(g)}">${esc(g)}</option>`).join("") + `</optgroup>`;
  }
  const sel = document.getElementById("filter");
  sel.innerHTML = opts;
  const validGenre = !state.filter.startsWith("genre:") || genres.includes(state.filter.slice(6));
  sel.value = (state.filter.startsWith("missing:") && +state.filter.split(":")[1] >= d.persons.length) || !validGenre ? "all" : state.filter;
  state.filter = sel.value;
  sel.onchange = ()=>{ state.filter = sel.value; renderTable(); };
}

function visibleRows(){
  const d = DATA.datasets[state.ds];
  let rows = d.rows;
  const recent50 = new Set(d.rows.filter(r => r.ta > 0).slice().sort((a,b)=>b.ta-a.ta || a.t.localeCompare(b.t)).slice(0,50));
  const q = state.q.trim().toLowerCase();
  if(q){
    rows = rows.filter(r => r.t.toLowerCase().includes(q) || r.w.join(" ").toLowerCase().includes(q));
  }
  const f = state.filter;
  if(f === "recent50"){
    rows = rows.filter(r => recent50.has(r));
  } else if(f.startsWith("missing:")){
    const pi = +f.split(":")[1];
    rows = rows.filter(r => !r.o[pi]);
  } else if(f === "everyone"){
    rows = rows.filter(r => r.o.every(Boolean));
  } else if(f === "nobody"){
    rows = rows.filter(r => r.o.every(x=>!x));
  } else if(f.startsWith("genre:")){
    const genre = f.slice(6).toLowerCase();
    rows = rows.filter(r => (r.g || []).some(g => g.toLowerCase() === genre));
  }
  const {col,dir} = state.sort;
  const timIndex = d.persons.findIndex(p => p.toLowerCase() === "tim");
  const val = r => {
    if(col==="t") return r.t.toLowerCase();
    if(col==="d") return r.d || "";
    if(col==="c") return r.c;
    if(col==="m") return (r.m.join(", ")).toLowerCase();
    if(col.startsWith("o")) return r.o[+col.slice(1)] ? 1 : 0;
    return 0;
  };
  rows = rows.slice().sort((a,b)=>{
    if(f === "recent50") return b.ta-a.ta || a.t.localeCompare(b.t);
    // The default date view puts Tim's titles first, then sorts each group by date.
    if(col==="d" && timIndex >= 0 && a.o[timIndex] !== b.o[timIndex]){
      return a.o[timIndex] ? -1 : 1;
    }
    const av=val(a), bv=val(b);
    if(av<bv) return -1*dir;
    if(av>bv) return 1*dir;
    return a.t.localeCompare(b.t);
  });
  return rows;
}

function buildHead(){
  const d = DATA.datasets[state.ds];
  const {col,dir} = state.sort;
  const arw = c => state.sort.col===c ? `<span class="arw">${dir>0?"&#9650;":"&#9660;"}</span>` : `<span class="arw">&#9650;&#9660;</span>`;
  const cls = c => state.sort.col===c ? " class=\"sorted\"" : "";
  let h = `<th data-col="t"${cls("t")}>Title${arw("t")}</th>`;
  h += `<th data-col="d"${cls("d")}>Date${arw("d")}</th>`;
  d.persons.forEach((p,pi)=>{
    h += `<th class="pcol" data-col="o${pi}"${cls("o"+pi)} title="Has a copy: ${esc(p)}">${esc(p)}</th>`;
  });
  h += `<th data-col="c"${cls("c")}>Copies${arw("c")}</th>`;
  h += `<th data-col="m"${cls("m")}>Missing From${arw("m")}</th>`;
  h += `<th>Watch Options</th>`;
  const thead = document.getElementById("thead");
  thead.innerHTML = h;
  thead.querySelectorAll("th[data-col]").forEach(th=>{
    th.onclick = ()=>{
      const c = th.dataset.col;
      if(state.sort.col===c){ state.sort.dir *= -1; }
      else { state.sort = {col:c, dir: (c==="d"||c==="c") ? -1 : 1}; }
      renderTable();
    };
  });
}

function rowHtml(r, d){
  const total = d.persons.length;
  const titleUrl = safeUrl(r.u);
  const titleInner = titleUrl
    ? `<a href="${esc(titleUrl)}" target="_blank" rel="noopener" data-tmdb="${esc(r.id||"")}" data-kind="${esc(d.kind)}" data-title="${esc(r.t)}" class="media-title">${esc(r.t)}</a>`
    : esc(r.t);
  const seasonTag = d.kind === "tv" && r.ts ? `Tim's Plex seasons: ${esc(r.ts)}` : "";
  const sub = [r.y ? esc(r.y) : "", titleUrl ? "TMDB" : "", seasonTag].filter(Boolean).join(" &middot; ");

  const ownCells = d.persons.map((p,pi)=>{
    const has = r.o[pi];
    const inner = has
      ? `<div class="own y" style="background:${pColor(pi)}" title="${esc(p)} has a copy">&#10003;</div>`
      : `<div class="own n" title="${esc(p)} does not have a copy">&middot;</div>`;
    return `<td class="pcol"><div class="owncell">${inner}</div></td>`;
  }).join("");

  let copiesCls = r.c<=0 ? "none" : (r.c>=total ? "full" : "some");

  let miss;
  if(r.m.length===0){ miss = `<span class="mipill none">all copies</span>`; }
  else { miss = `<div class="miss">` + r.m.map(m=>{
    if(!REQUESTER || m.toLowerCase()===REQUESTER.toLowerCase()){
      const target = REQUESTER ? "for you" : `for ${esc(m)}`;
      return `<button type="button" class="mipill request-btn" data-ds="${state.ds}" data-title="${esc(r.t)}" data-person="${esc(m)}" title="Send a request for ${esc(r.t)} ${target}">${esc(m)}</button>`;
    }
    const title = REQUESTER ? `Only ${esc(REQUESTER)} can be selected with this link` : "Open your personal requester link to send a request";
    return `<span class="mipill" title="${title}">${esc(m)}</span>`;
  }).join("") + `</div>`; }

  let watch;
  if(!r.w.length){ watch = `<span class="muted">&mdash;</span>`; }
  else {
    const LIMIT = 3;
    const tags = r.w.map((w,i)=>`<span class="tag${i>=LIMIT?" hid":""}">${esc(w)}</span>`).join("");
    const more = r.w.length>LIMIT ? `<button class="more" data-n="${r.w.length-LIMIT}">+${r.w.length-LIMIT} more</button>` : "";
    watch = `<div class="watch"><div class="tags">${tags}${more}</div></div>`;
  }

  return `<tr>
    <td class="title"><div>${titleInner}</div>${sub?`<div class="meta">${sub}</div>`:""}</td>
    <td class="date">${fmtDate(r.d)||"<span class=muted>&mdash;</span>"}</td>
    ${ownCells}
    <td><span class="copies ${copiesCls}">${r.c}/${total}</span></td>
    <td>${miss}</td>
    <td>${watch}</td>
  </tr>`;
}

function renderTable(){
  const d = DATA.datasets[state.ds];
  buildHead();
  const rows = visibleRows();
  const tbody = document.getElementById("tbody");
  tbody.innerHTML = rows.map(r=> rowHtml(r,d)).join("");
  document.getElementById("empty").style.display = rows.length ? "none" : "block";
  document.getElementById("rescount").textContent = `${rows.length} of ${d.rows.length}`;
}

function renderAll(){ buildTabs(); buildStats(); buildFilter(); renderTable(); updateRequesterMode(); }
function updateRequesterMode(){
  const button=document.getElementById("tmdb-search"), people=DATA.datasets[state.ds].persons;
  const allowed=!!REQUESTER && people.some(name=>name.toLocaleLowerCase()===REQUESTER.toLocaleLowerCase());
  button.hidden=!allowed;
  document.getElementById("q").placeholder=allowed?"Filter titles or enter a title to request…":"Search titles or streaming services…";
}

document.addEventListener("click", e=>{
  const customRequest = e.target.closest(".tmdb-request");
  if(customRequest){ requestUnlistedTitle(customRequest); return; }
  if(e.target.closest("#tmdb-search")){ searchUnlistedTitle(); return; }
  const request = e.target.closest(".request-btn");
  if(request){
    requestRequest(request);
    return;
  }
  const btn = e.target.closest(".more");
  if(btn){
    const watch = btn.closest(".watch");
    watch.classList.toggle("open");
    const n = btn.dataset.n;
    btn.textContent = watch.classList.contains("open") ? "show less" : `+${n} more`;
  }
});
document.addEventListener("mouseover", e=>{ const link=e.target.closest(".media-title"); if(link){clearTimeout(hoverTimer);hoverTimer=setTimeout(()=>showMediaInfo(link),250);} });
document.addEventListener("mouseout", e=>{ if(e.target.closest(".media-title")) hideMediaInfo(); });

async function requestRequest(button){
  const title = button.dataset.title;
  const person = button.dataset.person;
  if(!window.confirm(`Request “${title}” for ${person}?`)) return;
  button.disabled = true;
  showRequestStatus("Sending request…");
  try{
    const body = new URLSearchParams({action:"request", dataset:button.dataset.ds, title:button.dataset.title, person:button.dataset.person});
    const response = await fetch(location.pathname + location.search, {method:"POST", headers:{"Content-Type":"application/x-www-form-urlencoded"}, body});
    const result = await response.json();
    if(!response.ok || !result.ok) throw new Error(result.error || "Request failed");
    showRequestStatus(`Request #${result.request_id} sent for ${button.dataset.title} to ${button.dataset.person}`);
  } catch(err){
    showRequestStatus(`Could not send request: ${err.message}`);
  } finally { button.disabled = false; }
}

let tmdbSearchSequence=0;
function clearTmdbSearch(){ tmdbSearchSequence++; document.getElementById("tmdb-results").innerHTML=""; }
async function searchUnlistedTitle(){
  const query=document.getElementById("q").value.trim(), results=document.getElementById("tmdb-results");
  if(query.length<2){ results.textContent="Enter at least two characters."; return; }
  const sequence=++tmdbSearchSequence;
  results.textContent="Searching TMDB…";
  try{
    const body=new URLSearchParams({action:"tmdb_search",dataset:String(state.ds),query});
    const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body});
    const data=await response.json(); if(sequence!==tmdbSearchSequence)return; if(!response.ok||!data.ok) throw new Error(data.error||"TMDB search failed");
    if(!data.results.length){results.textContent="No matching titles found.";return;}
    results.innerHTML=data.results.map(item=>`<div class="tmdb-result"><div><a class="media-title" href="${esc(item.url)}" target="_blank" rel="noopener noreferrer" data-tmdb="${esc(item.id)}" data-kind="${esc(DATA.datasets[state.ds].kind)}" data-title="${esc(item.title)}" data-year="${esc(item.year)}" data-overview="${esc(item.overview)}" data-poster="${esc(item.poster)}">${esc(item.title)}</a>${item.year?` <span class="result-meta">(${esc(item.year)})</span>`:""}</div>${item.listed?`<span class="listed">Already in this collection</span>`:item.request?`<span class="listed">${item.request.status==="fulfilled"?"Loop closed":"Already requested"} (#${item.request.request_id})</span>`:`<button type="button" class="tmdb-request" data-id="${esc(item.id)}">Request</button>`}</div>`).join("");
  }catch(err){if(sequence===tmdbSearchSequence)results.textContent=`Could not search TMDB: ${err.message}`;}
}

async function requestUnlistedTitle(button){
  button.disabled=true; showRequestStatus("Sending title request…");
  try{
    const body=new URLSearchParams({action:"tmdb_title",dataset:String(state.ds),id:button.dataset.id});
    const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body});
    const data=await response.json(); if(!response.ok||!data.ok) throw new Error(data.error||"Request failed");
    showRequestStatus(`Request #${data.request_id} sent for ${data.title}`); button.textContent="Requested";
  }catch(err){showRequestStatus(`Could not send request: ${err.message}`);button.disabled=false;}
}

async function loadRequestHistory(){
  const list=document.getElementById("request-list"); list.textContent="Loading requests…";
  try{
    const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({action:"list_requests"})});
    const data=await response.json(); if(!response.ok||!data.ok)throw new Error(data.error||"Could not load requests");
    if(!data.requests.length){list.textContent="No requests recorded yet.";return;}
    const visible=data.requests.filter(r=>!document.getElementById("hide-loop-closed").checked||r.status!=="fulfilled");
    if(!visible.length){list.textContent="No open requests. Uncheck Hide “Loop closed” to show fulfilled requests.";return;}
    list.innerHTML=visible.map(r=>{const closed=r.status==="fulfilled",label=closed?"Loop closed":r.status==="in_progress"?"In progress":r.status==="declined"?"Declined":"Open",date=closed?`closed ${r.updated_at}`:r.created_at;const details=[r.source,r.media_type==="tv"?"TV show":"Movie",r.requester?`for ${r.requester}`:"",date].filter(Boolean).join(" · ");return `<div class="tracked-request"><div><strong>#${r.id} ${esc(r.title)}</strong><span class="request-state${closed?" closed":""}">${label}</span><span class="request-meta">${esc(details)} · Telegram ${esc(r.notification_status)}</span>${closed&&r.close_note?`<span class="request-meta">Close note: ${esc(r.close_note)}</span>`:""}</div>${!closed&&r.status!=="declined"?`<button type="button" class="request-close" data-request-id="${r.id}">Close</button>`:""}</div>`}).join("");
  }catch(err){list.textContent=`Could not load request history: ${err.message}`;}
}

async function closeTrackedRequest(button){
  const closeNote=prompt("Add a note for closing this request (optional):","");
  if(closeNote===null)return;
  button.disabled=true;
  try{
    const body=new URLSearchParams({action:"close_request",request_id:button.dataset.requestId,close_note:closeNote});
    const response=await fetch(location.pathname+location.search,{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body});
    const data=await response.json(); if(!response.ok||!data.ok)throw new Error(data.error||"Could not close request");
    showRequestStatus(`Request #${button.dataset.requestId} closed`); await loadRequestHistory();
  }catch(err){showRequestStatus(`Could not close request: ${err.message}`);button.disabled=false;}
}

function showRequestStatus(message){
  let status = document.getElementById("request-status");
  if(!status){ status = document.createElement("div"); status.id="request-status"; status.className="request-status"; status.setAttribute("role","status"); document.body.appendChild(status); }
  status.textContent = message;
  clearTimeout(status._timer);
  status._timer = setTimeout(()=>status.remove(), 5000);
}

let t;
document.getElementById("q").addEventListener("input", e=>{
  clearTimeout(t);
  t = setTimeout(()=>{ state.q = e.target.value; renderTable(); }, 120);
  clearTmdbSearch();
});
document.getElementById("q").addEventListener("search", e=>{if(!e.target.value)clearTmdbSearch();});
document.getElementById("q").addEventListener("keydown", e=>{if(e.key==="Enter"&&!document.getElementById("tmdb-search").hidden){e.preventDefault();searchUnlistedTitle();}});
document.addEventListener("click", e=>{
  if(e.target.closest("#tmdb-search")){searchUnlistedTitle();return;}
  const close=e.target.closest(".request-close"); if(close){closeTrackedRequest(close);return;}
  if(e.target.closest("#request-refresh")){loadRequestHistory();return;}
});
document.getElementById("hide-loop-closed").addEventListener("change",loadRequestHistory);
document.querySelector(".request-panel").addEventListener("toggle",e=>{if(e.target.open)loadRequestHistory();});

if(!DATA.datasets.length){
  document.querySelector(".wrap").innerHTML =
    '<div class="errbox"><h2>No data found</h2><p>No <code>comparison_*.csv</code> files were found in <code>__DIR__</code>.</p></div>';
} else {
  renderAll();
}
</script>
</body>
</html>
"""


# --------------------------------------------------------------------------- #
# CGI rendering
# --------------------------------------------------------------------------- #

def emit_headers(extra=None):
    sys.stdout.write("Content-Type: text/html; charset=utf-8\r\n")
    sys.stdout.write("Cache-Control: no-store, no-cache, must-revalidate\r\n")
    sys.stdout.write("X-Content-Type-Options: nosniff\r\n")
    if extra:
        sys.stdout.write(extra + "\r\n")
    sys.stdout.write("\r\n")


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
                with open(path, encoding="utf-8") as fh:
                    key = fh.read().strip()
                if key:
                    return key
            except OSError:
                pass
    return ""


def send_details(datasets):
    query = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True)
    kind, tmdb_id = query.get("kind", [""])[0], query.get("id", [""])[0]
    def respond(status, body):
        sys.stdout.write("Status: %s\r\n" % status)
        sys.stdout.write("Content-Type: application/json; charset=utf-8\r\nCache-Control: public, max-age=3600\r\n\r\n")
        sys.stdout.write(json.dumps(body))
    if kind not in ("movie", "tv") or not tmdb_id.isdigit():
        respond("400 Bad Request", {"error": "Invalid TMDB title"})
        return
    key = tmdb_api_key()
    if not key:
        respond("503 Service Unavailable", {"error": "TMDB API key unavailable"})
        return
    url = "%s/%s/%s?%s" % (TMDB_API, kind, tmdb_id, urlencode({"api_key": key, "language": "en-US"}))
    try:
        request = Request(url, headers={"User-Agent": "FamilyMediaTracker/1.0"})
        with urlopen(request, timeout=8) as response:
            info = json.loads(response.read().decode("utf-8"))
        date = info.get("release_date") or info.get("first_air_date") or ""
        respond("200 OK", {"poster": "https://image.tmdb.org/t/p/w300%s" % info["poster_path"] if info.get("poster_path") else "",
                            "overview": str(info.get("overview") or "")[:700], "year": date[:4]})
    except (HTTPError, URLError, TimeoutError, ValueError, OSError):
        respond("502 Bad Gateway", {"error": "Unable to load title details"})


def telegram_config():
    """Read Telegram settings from CGI environment or a private env file."""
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
                    if sep and key.strip() in settings and not settings[key.strip()]:
                        try:
                            words = shlex.split(raw_value, comments=True)
                            settings[key.strip()] = words[0] if words else ""
                        except ValueError:
                            continue
        except (OSError, UnicodeError):
            continue
        if all(settings.values()):
            break
    return settings


def normalize_media_title(title):
    title = re.sub(r"\s*\((?:19|20)\d{2}\)\s*$", "", str(title))
    title = re.sub(r"\b(?:19|20)\d{2}\b", "", title)
    return "".join(ch for ch in title.casefold() if ch.isalnum())


def tmdb_request(kind, path, params):
    key = tmdb_api_key()
    if not key:
        raise RuntimeError("TMDB API key unavailable")
    query = dict(params)
    query.update({"api_key": key, "language": "en-US"})
    url = "%s/%s?%s" % (TMDB_API, path, urlencode(query))
    request = Request(url, headers={"User-Agent": "FamilyMediaTracker/1.0"})
    with urlopen(request, timeout=8) as response:
        return json.loads(response.read().decode("utf-8"))


def title_is_listed(dataset, title, tmdb_id="", year=""):
    normalized = normalize_media_title(title)
    if tmdb_id and any(row["id"] == str(tmdb_id) for row in dataset["rows"]):
        return True
    for row in dataset["rows"]:
        if normalize_media_title(row["t"]) != normalized:
            continue
        # A known, different TMDB ID identifies a different title even when
        # the display names match. For rows without IDs, use the year when
        # both sides provide one to distinguish remakes.
        if tmdb_id and row["id"]:
            continue
        row_year = row["y"] or row["d"][:4]
        if year and row_year and str(year) != str(row_year)[:4]:
            continue
        return True
    return False


def send_unlisted_request(title, requester, request_id, kind, chat_id, token, year=""):
    label = "movie" if kind == "movie" else "TV show"
    display_title = "%s (%s)" % (title, year) if year else title
    message = "Media request #%s (%s): %s for %s" % (request_id, label, display_title, requester)
    result = subprocess.run(
        ["curl", "-sS", "-w", "\nHTTP %{http_code}\n", "-X", "POST",
         "https://api.telegram.org/bot%s/sendMessage" % token,
         "--data-urlencode", "chat_id=%s" % chat_id,
         "--data-urlencode", "text=%s" % message],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        timeout=20, check=False,
    )
    if result.returncode != 0:
        raise RuntimeError("curl could not reach Telegram: %s" % (result.stderr.strip() or "request failed")[:240])
    match = re.search(r"HTTP (\d{3})\s*$", result.stdout)
    if not match or match.group(1) != "200":
        raise RuntimeError("Telegram returned HTTP %s" % (match.group(1) if match else "unknown"))
    response = json.loads(result.stdout[:match.start()].strip())
    if not response.get("ok"):
        raise RuntimeError("Telegram rejected the request")


def handle_unlisted_request(action, fields, datasets, respond):
    try:
        dataset_index = int(fields.get("dataset", [""])[0])
        if dataset_index < 0 or dataset_index >= len(datasets):
            respond("400 Bad Request", {"ok": False, "error": "Unknown collection"})
            return True
        dataset = datasets[dataset_index]
        kind = dataset["kind"]
        if kind not in ("movie", "tv"):
            respond("400 Bad Request", {"ok": False, "error": "Unsupported media type"})
            return True
        query = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True)
        requester = query.get("requester", [""])[0].strip()
        person_by_key = {name.casefold(): name for name in dataset["persons"]}
        if not requester or requester.casefold() not in person_by_key:
            respond("403 Forbidden", {"ok": False, "error": "Open a valid personal requester link to use title requests"})
            return True
        requester = person_by_key[requester.casefold()]

        if action == "tmdb_search":
            query = fields.get("query", [""])[0].strip()
            if len(query) < 2 or len(query) > 120:
                respond("400 Bad Request", {"ok": False, "error": "Enter a title between 2 and 120 characters"})
                return True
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
                    "url": "https://www.themoviedb.org/%s/%s" % (kind, item["id"]),
                    "listed": title_is_listed(dataset, title, item["id"], (date or "")[:4]),
                })
            requested = request_statuses(kind, [item["id"] for item in results])
            for item in results:
                item["request"] = requested.get(item["id"])
            respond("200 OK", {"ok": True, "results": results})
            return True

        tmdb_id = fields.get("id", [""])[0]
        if not tmdb_id.isdigit():
            respond("400 Bad Request", {"ok": False, "error": "Choose a title from the TMDB results"})
            return True
        item = tmdb_request(kind, "%s/%s" % (kind, tmdb_id), {})
        title = (item.get("title") if kind == "movie" else item.get("name")) or ""
        if not title:
            respond("404 Not Found", {"ok": False, "error": "TMDB did not return that title"})
            return True
        date = item.get("release_date") if kind == "movie" else item.get("first_air_date")
        if title_is_listed(dataset, title, tmdb_id, (date or "")[:4]):
            respond("409 Conflict", {"ok": False, "error": "That title is already in this collection"})
            return True

        request_title = "%s (%s)" % (title, (date or "")[:4]) if (date or "")[:4] else title
        request_id = record_request("media_tracker", kind, request_title, tmdb_id, requester)

        config = telegram_config()
        token, chat_id = config["TELEGRAM_BOT_TOKEN"], config["TELEGRAM_CHAT_ID"]
        missing = [name for name, value in (("TELEGRAM_BOT_TOKEN", token), ("TELEGRAM_CHAT_ID", chat_id))
                   if not value or "PASTE_" in value]
        if missing:
            set_notification(request_id, "failed", "Missing " + ", ".join(missing))
            respond("503 Service Unavailable", {
                "ok": False,
                "error": "Configure %s in the CGI environment or a Telegram env file readable by CGI" % " and ".join(missing),
            })
            return True
        try:
            send_unlisted_request(title, requester, request_id, kind, chat_id, token, (date or "")[:4])
            set_notification(request_id, "sent")
        except (RuntimeError, OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
            set_notification(request_id, "failed", str(exc))
            raise
        respond("200 OK", {"ok": True, "title": title, "request_id": request_id})
        return True
    except (RuntimeError, HTTPError, URLError, TimeoutError, ValueError, OSError,
            subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        respond("502 Bad Gateway", {"ok": False, "error": str(exc)[:240] or "Unable to complete the request"})
        return True


def send_request(datasets):
    """Validate a clicked Missing From name and forward the request to Telegram."""
    def respond(status, body):
        sys.stdout.write("Status: %s\r\n" % status)
        sys.stdout.write("Content-Type: application/json; charset=utf-8\r\n")
        sys.stdout.write("Cache-Control: no-store\r\n\r\n")
        sys.stdout.write(json.dumps(body))

    try:
        length = min(int(os.environ.get("CONTENT_LENGTH", "0") or 0), 16384)
        fields = parse_qs(sys.stdin.read(length), keep_blank_values=True)
        value = lambda key: fields.get(key, [""])[0]
        action = value("action")
        if action == "list_requests":
            respond("200 OK", {"ok": True, "requests": list_requests()})
            return
        if action == "close_request":
            request_id = value("request_id")
            if not request_id.isdigit():
                respond("400 Bad Request", {"ok": False, "error": "Invalid request ID"})
                return
            close_note = value("close_note").strip()[:1000]
            if not close_request(request_id, close_note):
                respond("409 Conflict", {"ok": False, "error": "Request is already closed or no longer open"})
                return
            respond("200 OK", {"ok": True, "request_id": int(request_id), "status": "fulfilled"})
            return
        if action in ("tmdb_search", "tmdb_title"):
            handle_unlisted_request(action, fields, datasets, respond)
            return
        dataset_index = int(value("dataset"))
        if dataset_index < 0 or dataset_index >= len(datasets):
            raise ValueError("Unknown collection")
        title, person = value("title"), value("person")
        dataset = datasets[dataset_index]
        query = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True)
        requester = query.get("requester", [""])[0].strip()
        valid_persons = {name.casefold() for name in dataset["persons"]}
        if requester and requester.casefold() not in valid_persons:
            respond("403 Forbidden", {"ok": False, "error": "Open a valid personal requester link to send requests"})
            return
        if requester and person.casefold() != requester.casefold():
            respond("403 Forbidden", {"ok": False, "error": "This link can only send requests for %s" % requester})
            return
        if not title or not person or not any(row["t"] == title and person in row["m"] for row in dataset["rows"]):
            raise ValueError("That request is no longer available")
        matched_row = next(row for row in dataset["rows"] if row["t"] == title and person in row["m"])
        year = matched_row["y"] or matched_row["d"][:4]
        request_title = "%s (%s)" % (title, year) if year else title
        request_id = record_request("media_tracker", dataset["kind"], request_title, matched_row["id"], person)
        config = telegram_config()
        token = config["TELEGRAM_BOT_TOKEN"]
        chat_id = config["TELEGRAM_CHAT_ID"]
        missing_config = []
        if not token or "PASTE_" in token:
            missing_config.append("TELEGRAM_BOT_TOKEN")
        if not chat_id or "PASTE_" in chat_id:
            missing_config.append("TELEGRAM_CHAT_ID")
        if missing_config:
            set_notification(request_id, "failed", "Missing " + ", ".join(missing_config))
            respond("503 Service Unavailable", {
                "ok": False,
                "error": "Configure valid %s in the CGI environment or a Telegram env file readable by CGI" % " and ".join(missing_config),
            })
            return
        requester_ip = os.environ.get("REMOTE_ADDR", "").strip() or "unavailable"
        display_title = "%s (%s)" % (title, year) if year else title
        message = "Media request #%s (%s): %s for %s.\nRequested by IP: %s" % (
            request_id, dataset["kind"], display_title, person, requester_ip)
        result = subprocess.run(
            ["curl", "-sS", "-w", "\\nHTTP %{http_code}\\n", "-X", "POST",
             "https://api.telegram.org/bot%s/sendMessage" % token,
             "--data-urlencode", "chat_id=%s" % chat_id,
             "--data-urlencode", "text=%s" % message],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
            timeout=20, check=False)
        if result.returncode != 0:
            set_notification(request_id, "failed", result.stderr.strip() or "Telegram connection failed")
            respond("502 Bad Gateway", {"ok": False, "error": "curl could not reach Telegram: %s" % (result.stderr.strip() or "request failed")[:240]})
            return
        match = re.search(r"HTTP (\d{3})\s*$", result.stdout)
        if not match or match.group(1) != "200":
            status = match.group(1) if match else "unknown"
            set_notification(request_id, "failed", "Telegram returned HTTP %s" % status)
            respond("502 Bad Gateway", {"ok": False, "error": "Telegram returned HTTP %s" % status})
            return
        response_json = result.stdout[:match.start()].strip()
        telegram_response = json.loads(response_json)
        if not telegram_response.get("ok"):
            description = str(telegram_response.get("description", "request rejected"))[:200]
            set_notification(request_id, "failed", description)
            respond("502 Bad Gateway", {"ok": False, "error": "Telegram rejected the request: %s" % description})
            return
        set_notification(request_id, "sent")
        respond("200 OK", {"ok": True, "request_id": request_id})
    except (ValueError, IndexError) as exc:
        respond("400 Bad Request", {"ok": False, "error": str(exc) or "Invalid request"})
    except (RuntimeError, OSError, subprocess.TimeoutExpired):
        respond("502 Bad Gateway", {"ok": False, "error": "Unable to start or complete the Telegram request"})


def render_error(data_dir, detail=""):
    html = """<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<title>Media Tracker - setup needed</title>
<style>body{font-family:-apple-system,Segoe UI,Roboto,Arial,sans-serif;background:#f8fafc;color:#0f172a;margin:0;padding:40px}
.errbox{max-width:680px;margin:30px auto;background:#fff;border:1px solid #e2e8f0;border-radius:16px;padding:26px 30px;box-shadow:0 8px 24px -12px rgba(15,23,42,.25)}
h2{margin:0 0 10px;color:#dc2626}code{background:#f1f5f9;padding:2px 6px;border-radius:6px}
ul{line-height:1.8;color:#334155}a{color:#4f46e5}</style></head><body>
<div class="errbox"><h2>No comparison data found</h2>
<p>The tracker looked for <code>comparison_*.csv</code> in:</p>
<p><code>%s</code></p>
<p>To fix this, either:</p>
<ul>
<li>Put the CSV files in that folder, or</li>
<li>Point the script at the right folder by setting <code>COMPARISON_DATA_DIR</code>
    (e.g. in the Apache config: <code>SetEnv COMPARISON_DATA_DIR /path/to/data</code>),
    or edit <code>DEFAULT_DIR</code> near the top of the script.</li>
</ul>
%s</div></body></html>""" % (data_dir, ("<p><em>%s</em></p>" % detail) if detail else "")
    emit_headers()
    sys.stdout.write(html)


def main():
    if parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("help", [""])[0] == "1":
        emit_headers()
        sys.stdout.write("""<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Media Tracker Help</title><style>body{font:16px/1.6 system-ui,sans-serif;background:#f8fafc;color:#0f172a;margin:0;padding:24px}.box{max-width:820px;margin:4vh auto;background:white;padding:28px;border:1px solid #e2e8f0;border-radius:16px}h1{margin-top:0}h2{margin:24px 0 6px;font-size:19px}a{color:#4f46e5;font-weight:700}li{margin:7px 0}.guide-figure{margin:14px 0 20px;padding:12px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:14px}.guide-figure svg{display:block;width:100%;height:auto;max-height:180px}.guide-caption{margin:8px 2px 0;color:#475569;font-size:14px}@media(max-width:560px){body{padding:12px}.box{padding:19px 16px}.guide-figure{padding:8px}}</style><main class=\"box\"><p><a href=\"media_tracker.cgi\">← Back to Media Tracker</a></p><h1>Family Media Tracker help</h1><p>This page shows which family members have each movie or TV show and helps you find gaps in the shared collection.</p><h2>Browse and search</h2><figure class=\"guide-figure\"><svg viewBox=\"0 0 720 160\" role=\"img\" aria-labelledby=\"browse-title browse-desc\" xmlns=\"http://www.w3.org/2000/svg\"><title id=\"browse-title\">Choose a library and narrow the list</title><desc id=\"browse-desc\">Movies and TV tabs, a title search, a genre filter, and a matching result row.</desc><rect x=\"14\" y=\"14\" width=\"692\" height=\"132\" rx=\"14\" fill=\"white\" stroke=\"#cbd5e1\"/><rect x=\"32\" y=\"29\" width=\"112\" height=\"34\" rx=\"9\" fill=\"#4f46e5\"/><text x=\"88\" y=\"51\" text-anchor=\"middle\" fill=\"white\" font-family=\"sans-serif\" font-size=\"14\" font-weight=\"700\">Movies</text><rect x=\"150\" y=\"29\" width=\"112\" height=\"34\" rx=\"9\" fill=\"#eef2ff\"/><text x=\"206\" y=\"51\" text-anchor=\"middle\" fill=\"#4338ca\" font-family=\"sans-serif\" font-size=\"14\">TV Shows</text><rect x=\"32\" y=\"76\" width=\"330\" height=\"34\" rx=\"8\" fill=\"#fff\" stroke=\"#cbd5e1\"/><circle cx=\"49\" cy=\"92\" r=\"6\" fill=\"none\" stroke=\"#64748b\" stroke-width=\"2\"/><path d=\"m54 97 5 5\" stroke=\"#64748b\" stroke-width=\"2\"/><text x=\"69\" y=\"97\" fill=\"#64748b\" font-family=\"sans-serif\" font-size=\"13\">Search titles or watch options</text><rect x=\"378\" y=\"76\" width=\"170\" height=\"34\" rx=\"8\" fill=\"#fff\" stroke=\"#cbd5e1\"/><text x=\"394\" y=\"97\" fill=\"#334155\" font-family=\"sans-serif\" font-size=\"13\">Genre: Animation</text><path d=\"m528 89 6 6 6-6\" fill=\"none\" stroke=\"#64748b\" stroke-width=\"2\"/><rect x=\"566\" y=\"76\" width=\"120\" height=\"34\" rx=\"8\" fill=\"#ecfdf5\"/><text x=\"626\" y=\"97\" text-anchor=\"middle\" fill=\"#047857\" font-family=\"sans-serif\" font-size=\"13\" font-weight=\"700\">12 matches</text><path d=\"M33 124h652\" stroke=\"#e2e8f0\"/><text x=\"45\" y=\"139\" fill=\"#334155\" font-family=\"sans-serif\" font-size=\"12\">Example: selected tab + search + filter work together</text></svg><figcaption class=\"guide-caption\">Pick a library, then combine a search with a filter to narrow the results.</figcaption></figure><ul><li>Switch between Movies and TV Shows with the tabs. Counts show the number of titles in each list.</li><li>Type part of a title or a watch option in the search box. Search and the selected filter work together.</li><li>Use the filter menu to show titles by genre, ownership pattern, or the 50 newest additions to Tim's Plex. The recent list is sorted newest first.</li><li>Click a column heading to change the sort order. Click a title to open its TMDB page; hover details may show a poster and synopsis.</li></ul><h2>Understand the collection</h2><figure class=\"guide-figure\"><svg viewBox=\"0 0 720 150\" role=\"img\" aria-labelledby=\"owners-title owners-desc\" xmlns=\"http://www.w3.org/2000/svg\"><title id=\"owners-title\">Read an ownership row</title><desc id=\"owners-desc\">A title with two owners, one missing family member, and two total copies.</desc><rect x=\"14\" y=\"14\" width=\"692\" height=\"122\" rx=\"14\" fill=\"white\" stroke=\"#cbd5e1\"/><text x=\"34\" y=\"48\" fill=\"#0f172a\" font-family=\"sans-serif\" font-size=\"16\" font-weight=\"700\">Example Movie</text><text x=\"34\" y=\"75\" fill=\"#64748b\" font-family=\"sans-serif\" font-size=\"12\">TITLE</text><rect x=\"250\" y=\"30\" width=\"105\" height=\"35\" rx=\"17\" fill=\"#dcfce7\"/><text x=\"302\" y=\"52\" text-anchor=\"middle\" fill=\"#166534\" font-family=\"sans-serif\" font-size=\"14\" font-weight=\"700\">✓ Tim</text><rect x=\"370\" y=\"30\" width=\"105\" height=\"35\" rx=\"17\" fill=\"#dcfce7\"/><text x=\"422\" y=\"52\" text-anchor=\"middle\" fill=\"#166534\" font-family=\"sans-serif\" font-size=\"14\" font-weight=\"700\">✓ Alex</text><rect x=\"490\" y=\"30\" width=\"150\" height=\"35\" rx=\"17\" fill=\"#fff7ed\" stroke=\"#fed7aa\"/><text x=\"565\" y=\"52\" text-anchor=\"middle\" fill=\"#c2410c\" font-family=\"sans-serif\" font-size=\"13\" font-weight=\"700\">Missing: Sam</text><circle cx=\"659\" cy=\"48\" r=\"18\" fill=\"#eef2ff\"/><text x=\"659\" y=\"53\" text-anchor=\"middle\" fill=\"#4338ca\" font-family=\"sans-serif\" font-size=\"14\" font-weight=\"700\">2</text><text x=\"659\" y=\"91\" text-anchor=\"middle\" fill=\"#64748b\" font-family=\"sans-serif\" font-size=\"11\">copies</text><path d=\"M34 105h650\" stroke=\"#e2e8f0\"/><text x=\"34\" y=\"124\" fill=\"#475569\" font-family=\"sans-serif\" font-size=\"12\">The missing-owner label is also a request action.</text></svg><figcaption class=\"guide-caption\">Owner marks show who has a copy. Select a missing-owner label to request one for them.</figcaption></figure><ul><li>Each person's column marks whether that person has the title. The copy count totals the owners shown in the row.</li><li>Missing-owner labels identify family members who do not have a copy. A zero-copy title is missing from everyone.</li><li>Watch Options list services where the title can be watched, when that information is available.</li></ul><h2>Request titles</h2><figure class=\"guide-figure\"><svg viewBox=\"0 0 720 130\" role=\"img\" aria-labelledby=\"request-title request-desc\" xmlns=\"http://www.w3.org/2000/svg\"><title id=\"request-title\">Request a title and track it</title><desc id=\"request-desc\">Three steps: choose a missing owner or TMDB result, send the request, and track its status.</desc><rect x=\"14\" y=\"14\" width=\"692\" height=\"102\" rx=\"14\" fill=\"white\" stroke=\"#cbd5e1\"/><g font-family=\"sans-serif\"><circle cx=\"66\" cy=\"64\" r=\"22\" fill=\"#eef2ff\"/><text x=\"66\" y=\"70\" text-anchor=\"middle\" fill=\"#4338ca\" font-size=\"17\" font-weight=\"700\">1</text><text x=\"101\" y=\"59\" fill=\"#0f172a\" font-size=\"14\" font-weight=\"700\">Choose a title</text><text x=\"101\" y=\"79\" fill=\"#64748b\" font-size=\"12\">Missing label or TMDB</text><path d=\"M274 64h40m-8-8 8 8-8 8\" fill=\"none\" stroke=\"#94a3b8\" stroke-width=\"2\"/><circle cx=\"358\" cy=\"64\" r=\"22\" fill=\"#eef2ff\"/><text x=\"358\" y=\"70\" text-anchor=\"middle\" fill=\"#4338ca\" font-size=\"17\" font-weight=\"700\">2</text><text x=\"393\" y=\"59\" fill=\"#0f172a\" font-size=\"14\" font-weight=\"700\">Send request</text><text x=\"393\" y=\"79\" fill=\"#64748b\" font-size=\"12\">Choose the recipient</text><path d=\"M548 64h32m-8-8 8 8-8 8\" fill=\"none\" stroke=\"#94a3b8\" stroke-width=\"2\"/><circle cx=\"622\" cy=\"64\" r=\"22\" fill=\"#ecfdf5\"/><text x=\"622\" y=\"70\" text-anchor=\"middle\" fill=\"#047857\" font-size=\"17\" font-weight=\"700\">3</text><text x=\"657\" y=\"59\" fill=\"#0f172a\" font-size=\"13\" font-weight=\"700\">Track</text><text x=\"657\" y=\"79\" fill=\"#64748b\" font-size=\"11\">status</text></g></svg><figcaption class=\"guide-caption\">Use Request history and status to refresh the list or close fulfilled requests.</figcaption></figure><ul><li>Click a missing-owner label to request that title for that person.</li><li>To request a title that is not in the list, search for it, choose Search TMDB, then select the result and send the request.</li><li>Open Request history and status to see recent requests. Refresh reloads the list; Close marks a request as fulfilled.</li></ul><h2>Open your Media Tracker</h2><p>Choose your personal view:</p><ul><li><a href=\"https://4mccfam.duckdns.org/cgi-bin/media_tracker.cgi?requester=mom\">Mom’s Media Tracker</a></li><li><a href=\"https://4mccfam.duckdns.org/cgi-bin/media_tracker.cgi?requester=dennis\">Dennis’s Media Tracker</a></li><li><a href=\"https://4mccfam.duckdns.org/cgi-bin/media_tracker.cgi?requester=mike\">Mike’s Media Tracker</a></li></ul><p><a href=\"media_tracker.cgi\">Return to the Media Tracker →</a></p></main></html>""")
        return
    data_dir = resolve_data_dir()
    try:
        datasets = load_datasets(data_dir)
    except Exception as exc:  # pragma: no cover - defensive
        render_error(data_dir, "Error reading CSV files: %s" % exc)
        return

    if os.environ.get("REQUEST_METHOD", "GET").upper() == "POST":
        send_request(datasets)
        return

    if parse_qs(os.environ.get("QUERY_STRING", "")).get("action", [""])[0] == "details":
        send_details(datasets)
        return

    if not datasets:
        render_error(data_dir)
        return

    payload = {
        "datasets": datasets,
        "storage": load_storage_report(data_dir),
        "dir": data_dir,
        "generated": time.strftime("%Y-%m-%d %H:%M"),
    }
    data_json = json.dumps(payload, ensure_ascii=True).replace("</", "<\\/")

    requester = parse_qs(os.environ.get("QUERY_STRING", ""), keep_blank_values=True).get("requester", [""])[0].strip()
    html = (TEMPLATE
            .replace("__DATA__", data_json)
            .replace("__REQUESTER__", json.dumps(requester, ensure_ascii=True))
            .replace("__DIR__", data_dir)
            .replace("__TS__", time.strftime("%Y-%m-%d %H:%M:%S")))

    emit_headers()
    sys.stdout.write(html)


if __name__ == "__main__":
    main()
