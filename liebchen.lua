#!/usr/bin/env lua
-- Liebchen: search libgen for books and download via aria2
local cjson = require("cjson")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local sqlite3 = require("lsqlite3")

--------------------------------------------------------------------------------
-- Config
--------------------------------------------------------------------------------
local LIBGEN_SEARCH = "https://libgen.li/index.php"
local MULLVAD_CHECK = "https://am.i.mullvad.net/json"
local SEARCH_DELAY  = 2  -- seconds between searches
local FORMAT_PRIO   = { epub = 1, pdf = 2, mobi = 3 }
local DOWNLOAD_DIR  = "./downloads"
local DB_PATH       = "./liebchen.db"

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function die(msg)
    io.stderr:write("Error: " .. msg .. "\n")
    os.exit(1)
end

local function printf(fmt, ...)
    print(string.format(fmt, ...))
end

local function url_encode(str)
    return str:gsub("([^%w%-%.%_%~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "+")
end

local function https_get(url, max_redirects)
    max_redirects = max_redirects or 5
    http.TIMEOUT = 15
    for _ = 1, max_redirects + 1 do
        local body = {}
        local _, status, headers = https.request({
            url = url,
            sink = ltn12.sink.table(body),
            protocol = "any",
            options = "all",
            verify = "none",
        })
        if type(status) == "number" and status >= 300 and status < 400 and headers then
            local loc = headers["location"] or headers["Location"]
            if loc then
                url = loc
            else
                return nil, string.format("HTTP %d redirect with no location", status)
            end
        elseif status ~= 200 then
            return nil, string.format("HTTP %s for %s", tostring(status), url)
        else
            return table.concat(body)
        end
    end
    return nil, "too many redirects"
end

--------------------------------------------------------------------------------
-- Book tracking database
--------------------------------------------------------------------------------
local db

local function db_open()
    db = sqlite3.open(DB_PATH)
    db:exec([[
        CREATE TABLE IF NOT EXISTS books (
            title      TEXT NOT NULL,
            author     TEXT NOT NULL DEFAULT '',
            status     TEXT NOT NULL,  -- 'downloaded', 'not_found', 'no_format', 'search_failed'
            md5        TEXT,
            extension  TEXT,
            filename   TEXT,
            searched_at TEXT NOT NULL DEFAULT (datetime('now')),
            PRIMARY KEY (title, author)
        );
    ]])
end

local function db_close()
    if db then db:close() end
end

local function db_status(title, author)
    local stmt = db:prepare("SELECT status FROM books WHERE title = ? AND author = ?")
    stmt:bind_values(title, author)
    local row = stmt:step()
    local result = nil
    if row == sqlite3.ROW then
        result = stmt:get_value(0)
    end
    stmt:finalize()
    return result
end

local function db_set(title, author, status, md5, extension, filename)
    local stmt = db:prepare([[
        INSERT OR REPLACE INTO books (title, author, status, md5, extension, filename, searched_at)
        VALUES (?, ?, ?, ?, ?, ?, datetime('now'))
    ]])
    stmt:bind_values(title, author, status, md5 or "", extension or "", filename or "")
    stmt:step()
    stmt:finalize()
end

local function db_stats()
    local counts = {}
    for row in db:nrows("SELECT status, COUNT(*) as n FROM books GROUP BY status") do
        counts[row.status] = row.n
    end
    return counts
end

local function db_reset()
    db:exec("DELETE FROM books")
end

--------------------------------------------------------------------------------
-- VPN check
--------------------------------------------------------------------------------
local function check_vpn()
    io.write("Checking Mullvad VPN status... ")
    local body, err = https_get(MULLVAD_CHECK)
    if not body then
        die("Could not reach Mullvad check: " .. (err or "unknown error"))
    end
    local ok, data = pcall(cjson.decode, body)
    if not ok then
        die("Failed to parse Mullvad response")
    end
    if data.mullvad_exit_ip ~= true then
        die("Mullvad VPN is NOT connected. Connect first, then retry.")
    end
    printf("connected (exit: %s, %s)", data.mullvad_exit_ip_hostname or "?", data.country or "?")
end

--------------------------------------------------------------------------------
-- CSV parsing
--------------------------------------------------------------------------------
local function parse_csv_line(line)
    local fields = {}
    local pos = 1
    while pos <= #line do
        if line:sub(pos, pos) == '"' then
            -- quoted field
            local closing = pos
            repeat
                closing = line:find('"', closing + 1)
            until not closing or line:sub(closing + 1, closing + 1) ~= '"'
            if not closing then
                -- malformed, take rest
                fields[#fields + 1] = line:sub(pos + 1)
                break
            end
            local val = line:sub(pos + 1, closing - 1):gsub('""', '"')
            fields[#fields + 1] = val
            pos = closing + 1
            if line:sub(pos, pos) == "," then pos = pos + 1 end
        else
            local next_comma = line:find(",", pos)
            if next_comma then
                fields[#fields + 1] = line:sub(pos, next_comma - 1)
                pos = next_comma + 1
            else
                fields[#fields + 1] = line:sub(pos)
                break
            end
        end
    end
    return fields
end

local function load_csv(path)
    local f = io.open(path, "r")
    if not f then die("Cannot open CSV: " .. path) end

    local header_line = f:read("l")
    if not header_line then die("Empty CSV file") end

    local headers = parse_csv_line(header_line)
    -- map header names to indices
    local col = {}
    for i, name in ipairs(headers) do
        col[name:lower():gsub("^%s+", ""):gsub("%s+$", "")] = i
    end

    if not col.title then die("CSV missing 'title' column") end

    local books = {}
    for line in f:lines() do
        if line:match("%S") then
            local fields = parse_csv_line(line)
            local book = {
                title      = fields[col.title] or "",
                author     = fields[col.author] or "",
                isbn       = fields[col.isbn] or "",
                isbn13     = fields[col.isbn13] or "",
                page_count = tonumber(fields[col.page_count] or ""),
            }
            if book.title ~= "" then
                books[#books + 1] = book
            end
        end
    end
    f:close()

    -- sort: books with ISBN first, then by page_count ASC, nulls last
    table.sort(books, function(a, b)
        local a_has = (a.isbn ~= "" or a.isbn13 ~= "") and 0 or 1
        local b_has = (b.isbn ~= "" or b.isbn13 ~= "") and 0 or 1
        if a_has ~= b_has then return a_has < b_has end
        if not a.page_count and not b.page_count then return false end
        if not a.page_count then return false end
        if not b.page_count then return true end
        return a.page_count < b.page_count
    end)

    return books
end

--------------------------------------------------------------------------------
-- Libgen search (libgen.li)
--------------------------------------------------------------------------------
-- Parses search results HTML directly. Each result row contains:
--   column 0: title cell (has MD5 in an embedded string like _ID.MD5)
--   columns: author, publisher, year, language, pages, size, extension, mirrors
-- MD5s appear in mirror links: /ads.php?md5=HASH

local function parse_size(s)
    -- "661 kB" -> bytes, "1 MB" -> bytes
    local num, unit = s:match("([%d%.]+)%s*(%a+)")
    if not num then return 0 end
    num = tonumber(num) or 0
    unit = unit:lower()
    if unit == "kb" then return num * 1024
    elseif unit == "mb" then return num * 1024 * 1024
    elseif unit == "gb" then return num * 1024 * 1024 * 1024
    end
    return num
end

local function parse_results(html)
    -- Extract results by finding mirror cells with MD5, then backtrack to get ext/size
    -- Strategy: find each row's MD5 from mirror links, extension from <td>ext</td>,
    -- and size from the size column
    local results = {}
    local seen_md5 = {}

    -- Find all MD5s with their surrounding context
    -- Each result has: ads.php?md5=HASH in the mirrors column
    -- We split by table rows and parse each
    for row in html:gmatch("<tr.-</tr>") do
        local md5 = row:match('ads%.php%?md5=(%x+)')
        if md5 and not seen_md5[md5] then
            seen_md5[md5] = true
            -- Extension is in its own <td> right before the mirrors <td>
            -- Get all <td> contents
            local tds = {}
            for td in row:gmatch("<td[^>]*>(.-)</td>") do
                tds[#tds + 1] = td
            end
            -- Expected: title, author, publisher, year, lang, pages, size, ext, mirrors
            -- (9 columns based on the table headers)
            if #tds >= 8 then
                local ext = tds[#tds - 1]:gsub("<[^>]+>", ""):gsub("%s+", ""):lower()
                local size_str = tds[#tds - 2]:gsub("<[^>]+>", ""):gsub("^%s+", ""):gsub("%s+$", "")
                -- Extract title: find the longest text segment from <a> tags in title cell
                local title_raw = ""
                for text in tds[1]:gmatch('href="edition%.php[^"]*">([^<]+)') do
                    text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
                    if #text > #title_raw and not text:match("^%d") and not text:match("^%s*$") then
                        title_raw = text
                    end
                end

                results[#results + 1] = {
                    md5       = md5,
                    extension = ext,
                    filesize  = parse_size(size_str),
                    title     = title_raw,
                }
            end
        end
    end
    return results
end

local function search_libgen(query, column)
    -- column: "i" for ISBN, "t" for title, "a" for author
    -- objects: "f" = fiction+nonfiction files, topics: "l" = libgen
    local url = string.format(
        "%s?req=%s&columns%%5B%%5D=%s&objects%%5B%%5D=f&topics%%5B%%5D=l&res=25",
        LIBGEN_SEARCH, url_encode(query), column
    )
    local html, err = https_get(url)
    if not html then
        return nil, err
    end
    return parse_results(html)
end

local function pick_best(results)
    local candidates = {}
    for _, r in ipairs(results) do
        local ext = r.extension
        if FORMAT_PRIO[ext] then
            candidates[#candidates + 1] = {
                md5       = r.md5,
                title     = r.title or "",
                extension = ext,
                filesize  = r.filesize or math.huge,
                prio      = FORMAT_PRIO[ext],
            }
        end
    end
    if #candidates == 0 then return nil end
    table.sort(candidates, function(a, b)
        if a.prio ~= b.prio then return a.prio < b.prio end
        return a.filesize < b.filesize
    end)
    return candidates[1]
end

--------------------------------------------------------------------------------
-- Download link resolution
--------------------------------------------------------------------------------
local function resolve_download_url(md5)
    -- libgen.li/ads.php has a GET link to get.php?md5=...&key=...
    local url = "https://libgen.li/ads.php?md5=" .. md5
    local html, err = https_get(url)
    if not html then
        return nil, err
    end
    -- Pattern: get.php?md5=HASH&key=KEY in an <a> with GET text
    local path = html:match('href="(get%.php%?md5=' .. md5 .. '&key=[^"]+)"')
    if path then
        return "https://libgen.li/" .. path
    end
    return nil, "no download link found"
end

--------------------------------------------------------------------------------
-- Main
--------------------------------------------------------------------------------
local function usage()
    print("Usage: lua liebchen.lua [OPTIONS] [CSV_FILE]")
    print()
    print("Search libgen for books from a TEAL CSV export and download them.")
    print()
    print("Options:")
    print("  --help, -h      Show this help")
    print("  --limit N       Only process the first N books from the list")
    print("  --dry-run       Search only, don't download")
    print("  --no-vpn-check  Skip Mullvad VPN check (not recommended)")
    print("  --output DIR    Download directory (default: ./downloads)")
    print("  --retry-failed  Re-search books previously marked not found")
    print("  --reset          Clear the tracking database and start fresh")
    print("  --stats         Show database stats and exit")
    print()
    print("CSV_FILE defaults to ./books.csv")
    print("Tracks searched/downloaded books in liebchen.db to avoid repeat work.")
    print()
    print("Generate the CSV with: ./export.sh")
    os.exit(0)
end

local function main()
    local csv_path = "./books.csv"
    local dry_run = false
    local skip_vpn = false
    local limit = nil
    local retry_failed = false
    local do_reset = false
    local do_stats = false

    -- Parse args
    local i = 1
    while i <= #arg do
        local a = arg[i]
        if a == "--help" or a == "-h" then
            usage()
        elseif a == "--limit" then
            i = i + 1
            limit = tonumber(arg[i]) or die("--limit requires a number")
        elseif a == "--dry-run" then
            dry_run = true
        elseif a == "--no-vpn-check" then
            skip_vpn = true
        elseif a == "--output" then
            i = i + 1
            DOWNLOAD_DIR = arg[i] or die("--output requires a path")
        elseif a == "--retry-failed" then
            retry_failed = true
        elseif a == "--reset" then
            do_reset = true
        elseif a == "--stats" then
            do_stats = true
        elseif a:sub(1, 1) ~= "-" then
            csv_path = a
        else
            die("Unknown option: " .. a)
        end
        i = i + 1
    end

    -- Open tracking database
    db_open()

    if do_reset then
        db_reset()
        print("Database cleared.")
        db_close()
        return
    end

    if do_stats then
        local counts = db_stats()
        local total = 0
        for status, n in pairs(counts) do
            printf("  %-15s %d", status, n)
            total = total + n
        end
        printf("  %-15s %d", "TOTAL", total)
        db_close()
        return
    end

    -- Step 1: VPN check
    if not skip_vpn then
        check_vpn()
    else
        print("Skipping VPN check (--no-vpn-check)")
    end

    -- Step 2: Load CSV
    local books = load_csv(csv_path)
    local with_isbn = 0
    for _, b in ipairs(books) do
        if b.isbn ~= "" or b.isbn13 ~= "" then with_isbn = with_isbn + 1 end
    end
    printf("Found %d books (%d with ISBN, %d need lookup)", #books, with_isbn, #books - with_isbn)

    -- Filter out books we've already handled
    local skip_statuses = { downloaded = true }
    if not retry_failed then
        skip_statuses.not_found = true
        skip_statuses.no_format = true
        skip_statuses.search_failed = true
    end

    local skipped_counts = {}
    local to_process = {}
    for _, book in ipairs(books) do
        local status = db_status(book.title, book.author)
        if status and skip_statuses[status] then
            skipped_counts[status] = (skipped_counts[status] or 0) + 1
        else
            to_process[#to_process + 1] = book
        end
    end

    for status, n in pairs(skipped_counts) do
        printf("Skipping %d (%s)", n, status)
    end

    if limit then
        if limit < #to_process then
            printf("Processing first %d of %d remaining", limit, #to_process)
            local trimmed = {}
            for i = 1, limit do trimmed[i] = to_process[i] end
            to_process = trimmed
        end
    end

    printf("Will search for %d books", #to_process)
    print()

    -- Step 3: Search loop
    local resolved = {}
    local skipped = {}

    for idx, book in ipairs(to_process) do
        local label = book.title
        if book.author ~= "" then
            label = label .. " by " .. book.author
        end
        local pages_str = book.page_count and tostring(book.page_count) .. "p" or "?p"
        printf("[%d/%d] %s (%s)", idx, #to_process, label, pages_str)

        local results, err
        local isbn = book.isbn13 ~= "" and book.isbn13 or book.isbn

        -- Search by ISBN first if available
        if isbn ~= "" then
            io.write("  Searching by ISBN " .. isbn .. "... ")
            io.flush()
            results, err = search_libgen(isbn, "i")
            if results then
                printf("%d results", #results)
            else
                printf("failed: %s", err or "unknown")
            end
        end

        -- Fall back to title search
        if not results or #results == 0 then
            io.write("  Searching by title... ")
            io.flush()
            results, err = search_libgen(book.title, "t")
            if results then
                printf("%d results", #results)
            else
                printf("failed: %s", err or "unknown")
            end
        end

        if results and #results > 0 then
            local best = pick_best(results)
            if best then
                printf("  -> %s (%s, %.1f MB)", best.title, best.extension,
                       best.filesize / (1024 * 1024))
                resolved[#resolved + 1] = {
                    book = book,
                    match = best,
                }
            else
                print("  -> No epub/pdf/mobi found")
                db_set(book.title, book.author, "no_format")
                skipped[#skipped + 1] = { book = book, reason = "no supported format" }
            end
        elseif results then
            print("  -> No results")
            db_set(book.title, book.author, "not_found")
            skipped[#skipped + 1] = { book = book, reason = "not found" }
        else
            print("  -> Search failed")
            db_set(book.title, book.author, "search_failed")
            skipped[#skipped + 1] = { book = book, reason = "search failed" }
        end

        -- Rate limiting
        if idx < #to_process then
            socket.sleep(SEARCH_DELAY)
        end
    end

    -- Summary
    print()
    printf("Resolved: %d / %d", #resolved, #to_process)
    if #skipped > 0 then
        printf("Skipped:  %d", #skipped)
        for _, s in ipairs(skipped) do
            printf("  - %s (%s)", s.book.title, s.reason)
        end
    end

    if #resolved == 0 then
        print("Nothing to download.")
        db_close()
        return
    end

    if dry_run then
        print()
        print("Dry run -- not downloading.")
        db_close()
        return
    end

    -- Step 4: Resolve download URLs and download
    print()
    print("Resolving download links...")

    local download_list = {}
    for _, r in ipairs(resolved) do
        io.write(string.format("  %s... ", r.match.title:sub(1, 50)))
        local url, derr = resolve_download_url(r.match.md5)
        if url then
            print("ok")
            local filename = r.book.title:gsub('[/\\:*?"<>|]', '_') .. "." .. r.match.extension
            download_list[#download_list + 1] = {
                url = url, filename = filename,
                book = r.book, match = r.match,
            }
        else
            printf("failed (%s)", derr or "no direct link found")
        end
        socket.sleep(1)
    end

    if #download_list == 0 then
        print("No download links resolved.")
        db_close()
        return
    end

    -- Check for aria2c
    local has_aria2 = os.execute("which aria2c >/dev/null 2>&1")

    os.execute("mkdir -p " .. DOWNLOAD_DIR)

    if has_aria2 then
        -- Write aria2 input file
        local aria2_file = DOWNLOAD_DIR .. "/aria2_input.txt"
        local f = io.open(aria2_file, "w")
        for _, dl in ipairs(download_list) do
            f:write(dl.url .. "\n")
            f:write("  out=" .. dl.filename .. "\n")
        end
        f:close()
        printf("\nStarting aria2c (%d files)...", #download_list)
        os.execute(string.format("aria2c -i %s -d %s --max-concurrent-downloads=2 --file-allocation=none",
            aria2_file, DOWNLOAD_DIR))
    else
        -- Fallback to curl
        print("\naria2c not found, falling back to curl...")
        for i, dl in ipairs(download_list) do
            printf("[%d/%d] Downloading %s", i, #download_list, dl.filename)
            local outpath = DOWNLOAD_DIR .. "/" .. dl.filename
            os.execute(string.format("curl -L -o %q %q", outpath, dl.url))
        end
    end

    -- Mark successfully downloaded books
    for _, dl in ipairs(download_list) do
        local path = DOWNLOAD_DIR .. "/" .. dl.filename
        local f = io.open(path, "r")
        if f then
            f:close()
            db_set(dl.book.title, dl.book.author, "downloaded",
                   dl.match.md5, dl.match.extension, dl.filename)
        end
    end

    db_close()
    print()
    print("Done.")
end

main()
