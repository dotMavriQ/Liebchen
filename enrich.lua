#!/usr/bin/env lua
-- enrich.lua: look up missing ISBNs via Open Library and write them back to CSV
local cjson = require("cjson")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")

http.TIMEOUT = 15

local OPENLIBRARY_SEARCH = "https://openlibrary.org/search.json"

local function die(msg)
    io.stderr:write("Error: " .. msg .. "\n")
    os.exit(1)
end

local function url_encode(str)
    return str:gsub("([^%w%-%.%_%~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "+")
end

local function https_get(url)
    local body = {}
    local _, status = https.request({
        url = url,
        sink = ltn12.sink.table(body),
        protocol = "any",
        options = "all",
        verify = "none",
    })
    if status ~= 200 then
        return nil, string.format("HTTP %s", tostring(status))
    end
    return table.concat(body)
end

--------------------------------------------------------------------------------
-- CSV parsing
--------------------------------------------------------------------------------
local function parse_csv_line(line)
    local fields = {}
    local pos = 1
    while pos <= #line do
        if line:sub(pos, pos) == '"' then
            local closing = pos
            repeat
                closing = line:find('"', closing + 1)
            until not closing or line:sub(closing + 1, closing + 1) ~= '"'
            if not closing then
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

local function csv_quote(s)
    if s:find('[,"\n]') then
        return '"' .. s:gsub('"', '""') .. '"'
    end
    return s
end

--------------------------------------------------------------------------------
-- Open Library lookup
--------------------------------------------------------------------------------
local function lookup_isbn(title, author)
    local query = url_encode(title)
    local url = OPENLIBRARY_SEARCH .. "?title=" .. query
    if author and author ~= "" then
        local lastname = author:match("^([^,]+)") or author
        url = url .. "&author=" .. url_encode(lastname)
    end
    url = url .. "&limit=3&fields=isbn"

    local body, err = https_get(url)
    if not body then return nil, err end

    local ok, data = pcall(cjson.decode, body)
    if not ok or type(data) ~= "table" then return nil, "parse error" end

    local docs = data.docs
    if not docs or #docs == 0 then return nil, "no results" end

    for _, doc in ipairs(docs) do
        if doc.isbn and #doc.isbn > 0 then
            -- Prefer ISBN-13
            for _, isbn in ipairs(doc.isbn) do
                if #isbn == 13 and (isbn:sub(1, 3) == "978" or isbn:sub(1, 3) == "979") then
                    return isbn
                end
            end
            -- Fallback: first 10-digit ISBN
            for _, isbn in ipairs(doc.isbn) do
                if #isbn == 10 then return isbn end
            end
            return doc.isbn[1]
        end
    end
    return nil, "no ISBN in results"
end

--------------------------------------------------------------------------------
-- Main
--------------------------------------------------------------------------------
local function main()
    local input_path = arg[1] or "./books.csv"
    local output_path = arg[2] or input_path  -- overwrite in place by default

    local f = io.open(input_path, "r")
    if not f then die("Cannot open: " .. input_path) end

    local header_line = f:read("l")
    if not header_line then die("Empty CSV") end

    local headers = parse_csv_line(header_line)
    local col = {}
    for i, name in ipairs(headers) do
        col[name:lower():gsub("^%s+", ""):gsub("%s+$", "")] = i
    end

    if not col.title then die("CSV missing 'title' column") end
    if not col.isbn and not col.isbn13 then die("CSV missing isbn columns") end

    -- Read all rows
    local rows = {}
    for line in f:lines() do
        if line:match("%S") then
            rows[#rows + 1] = parse_csv_line(line)
        end
    end
    f:close()

    -- Count what needs enrichment
    local need_lookup = 0
    local already_have = 0
    for _, fields in ipairs(rows) do
        local isbn = (col.isbn13 and fields[col.isbn13] or "") or ""
        local isbn10 = (col.isbn and fields[col.isbn] or "") or ""
        if isbn == "" and isbn10 == "" then
            need_lookup = need_lookup + 1
        else
            already_have = already_have + 1
        end
    end

    print(string.format("%d books total, %d with ISBN, %d need lookup", #rows, already_have, need_lookup))

    if need_lookup == 0 then
        print("Nothing to enrich.")
        return
    end

    -- Enrich
    local found = 0
    local failed = 0
    local count = 0

    for _, fields in ipairs(rows) do
        local isbn13 = (col.isbn13 and fields[col.isbn13] or "") or ""
        local isbn10 = (col.isbn and fields[col.isbn] or "") or ""

        if isbn13 == "" and isbn10 == "" then
            count = count + 1
            local title = fields[col.title] or ""
            local author = (col.author and fields[col.author] or "") or ""

            io.write(string.format("[%d/%d] %s... ", count, need_lookup, title:sub(1, 50)))
            io.flush()

            local isbn, err = lookup_isbn(title, author)
            if isbn then
                -- Place it in the right column
                if #isbn == 13 and col.isbn13 then
                    fields[col.isbn13] = isbn
                elseif #isbn == 10 and col.isbn then
                    fields[col.isbn] = isbn
                elseif col.isbn13 then
                    fields[col.isbn13] = isbn
                else
                    fields[col.isbn] = isbn
                end
                found = found + 1
                print(isbn)
            else
                failed = failed + 1
                print(err or "not found")
            end

            socket.sleep(1)  -- rate limit
        end
    end

    -- Write output
    local out = io.open(output_path, "w")
    if not out then die("Cannot write: " .. output_path) end

    out:write(header_line .. "\n")
    for _, fields in ipairs(rows) do
        local parts = {}
        for i, v in ipairs(fields) do
            parts[i] = csv_quote(v)
        end
        out:write(table.concat(parts, ",") .. "\n")
    end
    out:close()

    print()
    print(string.format("Done. Found %d ISBNs, %d not found. Written to %s", found, failed, output_path))
end

main()
