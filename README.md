# Liebchen

<p align="center">
  <img src="liebchencropped.png" alt="Liebchen" width="200">
</p>

> **Disclaimer:** This tool interacts with Library Genesis. It is intended solely for downloading books that are in the public domain or otherwise legally available for free distribution. The author does not condone copyright infringement or the unauthorized distribution of copyrighted material. You are responsible for ensuring that your use of this tool complies with all applicable laws in your jurisdiction. Use at your own risk.

A Lua-based book downloader that searches [Library Genesis](https://libgen.li) for books and batch-downloads them via [aria2](https://aria2.github.io/) (with a curl fallback).

I built this to grab my "want to read" backlog from [TEAL](https://github.com/dotMavriQ/teal), my media tracking app. A shell script exports the list as CSV from TEAL's PostgreSQL database, enriches missing ISBNs via Open Library, and then Liebchen searches Libgen and downloads what it finds.

## How it works

1. `export.sh` pulls your reading list from a TEAL database as CSV and runs `enrich.lua` to fill in missing ISBNs via the [Open Library API](https://openlibrary.org/developers/api)
2. `liebchen.lua` reads the CSV, checks Mullvad VPN status, searches Libgen (by ISBN first, then title), picks the best format (epub > pdf > mobi), resolves download links, and hands them off to aria2
3. A local SQLite database tracks what has already been searched/downloaded so you can resume without re-doing work

## Dependencies

- Lua 5.x
- LuaRocks packages: `luasocket`, `luasec`, `lua-cjson`, `lsqlite3`
- [aria2](https://aria2.github.io/) (optional, falls back to curl)
- [Mullvad VPN](https://mullvad.net/) (checked by default, skip with `--no-vpn-check`)

## Usage

```
# Export your reading list from TEAL (requires TEAL's PostgreSQL container running)
./export.sh

# Search and download
lua liebchen.lua

# Dry run (search only, no downloads)
lua liebchen.lua --dry-run

# Limit to first 10 books
lua liebchen.lua --limit 10

# Retry previously failed searches
lua liebchen.lua --retry-failed

# Skip VPN check
lua liebchen.lua --no-vpn-check

# Check stats
lua liebchen.lua --stats

# Use a different CSV
lua liebchen.lua my_books.csv
```

## CSV format

The input CSV needs at minimum a `title` column. Optional columns: `author`, `isbn`, `isbn13`, `page_count`. Books with ISBNs get searched first (more accurate hits), then it falls back to title search.

## Files

- `liebchen.lua` -- main script
- `enrich.lua` -- ISBN enrichment via Open Library
- `export.sh` -- exports reading list from TEAL's database
- `books.csv` -- your book list (not tracked in git)
- `liebchen.db` -- search/download tracking database (not tracked in git)
- `downloads/` -- where books end up (not tracked in git)
