#!/usr/bin/env bash
# Export "want to read" books from TEAL database as CSV for Liebchen
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUTPUT="${1:-./books.csv}"

podman exec teal-db psql -U teal -d teal -c "\copy (
    SELECT title, author, isbn, isbn13, page_count
    FROM books
    WHERE status = 'want_to_read'
      AND owned = false
    ORDER BY page_count ASC NULLS LAST
) TO STDOUT WITH (FORMAT csv, HEADER true)" > "$OUTPUT"

COUNT=$(tail -n +2 "$OUTPUT" | wc -l)
echo "Exported $COUNT books to $OUTPUT"
echo ""
echo "Enriching missing ISBNs via Open Library..."
lua "$SCRIPT_DIR/enrich.lua" "$OUTPUT"
