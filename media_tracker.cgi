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
import sys
import time

# --------------------------------------------------------------------------- #
# Configuration
# --------------------------------------------------------------------------- #

DATA_DIR_ENV = os.environ.get("COMPARISON_DATA_DIR", "").strip()
DEFAULT_DIR = "/home/timmccarthey/data"

# Columns that are NOT "owners" -- everything else in the header is a person.
META_COLS = {
    "Title", "Release_Date", "Year", "TMDB_ID", "Watch_Options",
    "Total_Copies", "Missing_From", "Last_Episode_Air_Date",
}

LINK_RE = re.compile(r'^=HYPERLINK\("([^"]+)","(.*)"\)\s*$', re.S)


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
                "d": date,
                "y": year,
                "o": owners,
                "c": copies,
                "m": missing,
                "w": watch,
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

  <div class="tabs" id="tabs"></div>
  <div class="stats" id="stats"></div>

  <div class="toolbar">
    <div class="search">
      <span class="ico">&#128269;</span>
      <input id="q" type="text" placeholder="Search titles or streaming services&hellip;" autocomplete="off">
    </div>
    <select class="flt" id="filter"></select>
    <span class="rescount" id="rescount"></span>
  </div>

  <div class="tablewrap">
    <table id="grid">
      <thead><tr id="thead"></tr></thead>
      <tbody id="tbody"></tbody>
    </table>
    <div class="empty" id="empty" style="display:none">
      <div class="big">&#128269;</div>No titles match your filters.
    </div>
  </div>
</div>

<script>
const DATA = __DATA__;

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
function safeUrl(u){
  return (typeof u === "string" && /^https?:\/\//i.test(u)) ? u : "";
}

function buildTabs(){
  const tabs = document.getElementById("tabs");
  tabs.innerHTML = DATA.datasets.map((d,i)=>
    `<button class="tab${i===state.ds?" active":""}" data-i="${i}">
       ${esc(d.label)} <span class="cnt">${d.rows.length}</span>
     </button>`).join("");
  tabs.querySelectorAll(".tab").forEach(b=> b.onclick = ()=>{ state.ds=+b.dataset.i; state.sort={col:"d",dir:-1}; renderAll(); });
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
    html += `<div class="stat"><div class="k"><span class="dot" style="background:${pColor(pi)}"></span>${esc(p)}</div><div class="v">${counts[pi]}</div></div>`;
  });
  document.getElementById("stats").innerHTML = html;
}

function buildFilter(){
  const d = DATA.datasets[state.ds];
  let opts = `<option value="all">All titles</option><option value="everyone">Owned by everyone</option><option value="nobody">Owned by nobody</option>`;
  d.persons.forEach((p,pi)=>{ opts += `<option value="missing:${pi}">Missing from ${esc(p)}</option>`; });
  const sel = document.getElementById("filter");
  sel.innerHTML = opts;
  sel.value = state.filter.startsWith("missing:") && +state.filter.split(":")[1] >= d.persons.length ? "all" : state.filter;
  state.filter = sel.value;
  sel.onchange = ()=>{ state.filter = sel.value; renderTable(); };
}

function visibleRows(){
  const d = DATA.datasets[state.ds];
  let rows = d.rows;
  const q = state.q.trim().toLowerCase();
  if(q){
    rows = rows.filter(r => r.t.toLowerCase().includes(q) || r.w.join(" ").toLowerCase().includes(q));
  }
  const f = state.filter;
  if(f.startsWith("missing:")){
    const pi = +f.split(":")[1];
    rows = rows.filter(r => !r.o[pi]);
  } else if(f === "everyone"){
    rows = rows.filter(r => r.o.every(Boolean));
  } else if(f === "nobody"){
    rows = rows.filter(r => r.o.every(x=>!x));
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
  h += `<th class="hide-sm">Watch Options</th>`;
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
    ? `<a href="${esc(titleUrl)}" target="_blank" rel="noopener">${esc(r.t)}</a>`
    : esc(r.t);
  const sub = [r.y ? esc(r.y) : "", titleUrl ? "TMDB" : ""].filter(Boolean).join(" &middot; ");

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
  else { miss = `<div class="miss">` + r.m.map(m=>`<span class="mipill">${esc(m)}</span>`).join("") + `</div>`; }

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
    <td class="hide-sm">${watch}</td>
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

function renderAll(){ buildTabs(); buildStats(); buildFilter(); renderTable(); }

document.addEventListener("click", e=>{
  const btn = e.target.closest(".more");
  if(btn){
    const watch = btn.closest(".watch");
    watch.classList.toggle("open");
    const n = btn.dataset.n;
    btn.textContent = watch.classList.contains("open") ? "show less" : `+${n} more`;
  }
});

let t;
document.getElementById("q").addEventListener("input", e=>{
  clearTimeout(t);
  t = setTimeout(()=>{ state.q = e.target.value; renderTable(); }, 120);
});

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
    data_dir = resolve_data_dir()
    try:
        datasets = load_datasets(data_dir)
    except Exception as exc:  # pragma: no cover - defensive
        render_error(data_dir, "Error reading CSV files: %s" % exc)
        return

    if not datasets:
        render_error(data_dir)
        return

    payload = {
        "datasets": datasets,
        "dir": data_dir,
        "generated": time.strftime("%Y-%m-%d %H:%M"),
    }
    data_json = json.dumps(payload, ensure_ascii=True).replace("</", "<\\/")

    html = (TEMPLATE
            .replace("__DATA__", data_json)
            .replace("__DIR__", data_dir)
            .replace("__TS__", time.strftime("%Y-%m-%d %H:%M:%S")))

    emit_headers()
    sys.stdout.write(html)


if __name__ == "__main__":
    main()
