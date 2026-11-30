#!/usr/bin/env python3

import requests
import csv
import xml.etree.ElementTree as ET
import os
import json
import urllib.request
from datetime import datetime
from moms_plex_config import PLEX_IP, PLEX_TOKEN, TMDB_API_KEY, OUTPUT_DIR, LIBRARIES, GOOGLE_SHEET_WEBAPP_URL

BASE_URL = f'http://{PLEX_IP}:32400'

def get_library(key, name):
    # includeGuids=1 makes Plex return <Guid id="tmdb://..."> child elements
    url = f'{BASE_URL}/library/sections/{key}/all?includeGuids=1&X-Plex-Token={PLEX_TOKEN}'
    resp = requests.get(url)
    resp.raise_for_status()
    return ET.fromstring(resp.content)

def get_tmdb_id(element):
    for guid in element.findall('Guid'):
        gid = guid.get('id', '')
        if gid.startswith('tmdb://'):
            return gid[len('tmdb://'):]
    return ''

def get_genres(element):
    return ', '.join(g.get('tag', '') for g in element.findall('Genre') if g.get('tag'))

def tmdb_url(kind, tmdb_id):
    # kind is 'movie' or 'tv'; TMDB resolves the id without the title slug
    return f'https://www.themoviedb.org/{kind}/{tmdb_id}' if tmdb_id else ''

def title_hyperlink(title, url):
    if not url:
        return title
    escaped = title.replace('"', '""')
    return f'=HYPERLINK("{url}","{escaped}")'

def fetch_last_air_date(tmdb_id):
    """Fetch the last_air_date for a TV show from TMDB. Returns '' on failure."""
    if not tmdb_id:
        return ''
    url = f'https://api.themoviedb.org/3/tv/{tmdb_id}?api_key={TMDB_API_KEY}'
    try:
        r = requests.get(url, timeout=10)
        r.raise_for_status()
        return r.json().get('last_air_date', '')
    except Exception:
        return ''

def export_movies(key, name):
    print(f"Fetching {name}...")
    root = get_library(key, name)
    rows = []
    for video in root.findall('Video'):
        media = video.find('Media')
        part = media.find('Part') if media is not None else None
        file_path = part.get('file', '') if part is not None else ''
        rows.append({
            'Title':    video.get('title', ''),
            'Year':     video.get('year', ''),
            'Rating':   video.get('audienceRating') or video.get('rating', ''),
            'Genre':    get_genres(video),
            'Added':    datetime.fromtimestamp(int(video.get('addedAt', 0))).strftime('%Y-%m-%d'),
            'Path':     file_path,
            'Filename': os.path.basename(file_path) if file_path else '',
            'Studio':   video.get('studio', ''),
            'TMDB_URL': tmdb_url('movie', get_tmdb_id(video)),
        })
    rows.sort(key=lambda r: r['Title'].lower())
    rows.sort(key=lambda r: r['Added'], reverse=True)
    filename = f"{OUTPUT_DIR}/moms_plex_{name.replace(' ', '_').lower()}.csv"
    with open(filename, 'w', newline='') as f:
        # extrasaction='ignore' keeps TMDB_URL out of the local CSV (used by the copier scripts)
        writer = csv.DictWriter(f, fieldnames=['Title', 'Year', 'Rating', 'Genre', 'Added', 'Path', 'Filename', 'Studio'], extrasaction='ignore')
        writer.writeheader()
        writer.writerows(rows)
    print(f"  Saved {len(rows)} titles -> {filename}")
    return rows

def export_shows(key, name):
    print(f"Fetching {name}...")
    root = get_library(key, name)
    rows = []
    for show in root.findall('Directory'):
        rating_key = show.get('ratingKey')
        seasons_list = []
        if rating_key:
            try:
                c_url = f"{BASE_URL}/library/metadata/{rating_key}/children?X-Plex-Token={PLEX_TOKEN}"
                c_resp = requests.get(c_url)
                c_resp.raise_for_status()
                c_root = ET.fromstring(c_resp.content)
                for child in c_root.findall('Directory'):
                    c_title = child.get('title')
                    if c_title and c_title.lower() != 'all episodes':
                        seasons_list.append(c_title)
            except Exception as e:
                print(f"  Error fetching seasons for {show.get('title')}: {e}")

        tmdb_id = get_tmdb_id(show)
        rows.append({
            'Title':          show.get('title', ''),
            'Genre':          get_genres(show),
            'Year':           show.get('year', ''),
            'Premiere Date':  show.get('originallyAvailableAt', ''),
            'Last Aired':     fetch_last_air_date(tmdb_id),
            'Rating':         show.get('audienceRating') or show.get('rating', ''),
            'Season Count':   show.get('childCount', ''),
            'Episodes':       show.get('leafCount', ''),
            'Added':          datetime.fromtimestamp(int(show.get('addedAt', 0))).strftime('%Y-%m-%d'),
            'Seasons':        ':'.join(seasons_list),
            'TMDB_URL':       tmdb_url('tv', tmdb_id),
        })
    rows.sort(key=lambda r: r['Title'].lower())
    rows.sort(key=lambda r: r['Last Aired'], reverse=True)
    filename = f"{OUTPUT_DIR}/moms_plex_{name.replace(' ', '_').lower()}.csv"
    with open(filename, 'w', newline='') as f:
        # extrasaction='ignore' keeps TMDB_URL out of the local CSV (used by the copier scripts)
        writer = csv.DictWriter(f, fieldnames=['Title', 'Genre', 'Year', 'Premiere Date', 'Last Aired', 'Rating', 'Season Count', 'Episodes', 'Added', 'Seasons'], extrasaction='ignore')
        writer.writeheader()
        writer.writerows(rows)
    print(f"  Saved {len(rows)} titles -> {filename}")
    return rows

def upload_to_sheets(rows, data_type):
    if not GOOGLE_SHEET_WEBAPP_URL:
        print(f"Skipping Google Sheets upload for {data_type} (GOOGLE_SHEET_WEBAPP_URL is not set).")
        return

    print(f"Uploading {data_type} to Google Sheets...")
    try:
        # Embed the TMDB link in the Title column as a =HYPERLINK() formula.
        # TMDB_URL is dropped from the payload once folded into Title.
        data = []
        for row in rows:
            out = {k: v for k, v in row.items() if k != 'TMDB_URL'}
            out['Title'] = title_hyperlink(row.get('Title', ''), row.get('TMDB_URL', ''))
            data.append(out)

        payload = json.dumps({
            'type': data_type,
            'data': data
        }).encode('utf-8')
        
        req = urllib.request.Request(
            GOOGLE_SHEET_WEBAPP_URL,
            data=payload,
            headers={'Content-Type': 'application/json'}
        )
        
        with urllib.request.urlopen(req) as response:
            res = response.read().decode('utf-8')
            print(f"  Sheets API Response: {res}")
    except Exception as e:
        print(f"  Failed to upload {data_type}: {e}")

if __name__ == '__main__':
    # You may need to change these library IDs (10 and 18) for Mom's Plex server.
    movie_rows = export_movies('7', 'Movies')
    show_rows = export_shows('8', 'TV Shows')

    # Upload to Google Sheets (Title column carries the TMDB hyperlink)
    upload_to_sheets(movie_rows, 'mom movies')
    upload_to_sheets(show_rows, 'mom shows')

    print("Done.")
