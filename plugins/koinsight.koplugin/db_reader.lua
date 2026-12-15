local SQ3 = require("lua-ljsqlite3/init")
local DataStorage = require("datastorage")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local util = require("util")

local db_location = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
local checkpoint_path = DataStorage:getSettingsDir() .. "/koinsight-days-v1.txt"

local KoInsightDbReader = {}

-- Get the current page count from the currently opened document
-- This is more accurate than the statistics database which may be stale
function KoInsightDbReader.getCurrentDocumentPages(book_md5)
  local ReaderUI = require("apps/reader/readerui")
  local ui = ReaderUI.instance

  if not (ui and ui.document) then
    return nil
  end

  -- Get the MD5 of the currently opened document by looking up title in DB
  -- This matches the approach used in annotation_reader.lua
  local doc_props = ui.document:getProps()
  if not (doc_props and doc_props.title) then
    return nil
  end

  -- Look up MD5 by title in statistics database
  local conn = SQ3.open(db_location)

  -- Escape single quotes in title for SQL
  local safe_title = doc_props.title:gsub("'", "''")
  local query = string.format("SELECT md5 FROM book WHERE title = '%s'", safe_title)

  local result, rows = conn:exec(query)
  conn:close()

  if rows > 0 and result[1] and result[1][1] then
    local current_md5 = result[1][1]

    -- Only return page count if this is the book we're asking about
    if current_md5 == book_md5 then
      local page_count = ui.document:getPageCount()
      logger.info(
        string.format(
          "[KoInsight] Using live page count for book %s: %d",
          doc_props.title,
          page_count
        )
      )
      return page_count
    end
  end

  return nil
end

function KoInsightDbReader.bookData()
  local conn = SQ3.open(db_location)
  local result, rows = conn:exec("SELECT * FROM book")
  local books = {}

  for i = 1, rows do
    local book_md5 = result[10][i]
    local db_pages = tonumber(result[7][i])

    -- Try to get current page count from opened document
    -- Falls back to database value if book is not currently open
    local current_pages = KoInsightDbReader.getCurrentDocumentPages(book_md5)
    local pages = current_pages or db_pages

    -- Log if we're using live data vs stale database data
    if current_pages and current_pages ~= db_pages then
      logger.info(
        string.format(
          "[KoInsight] Using live page count for book %s: %d (DB has: %d)",
          result[2][i],
          current_pages,
          db_pages
        )
      )
    end

    local book = {
      id = tonumber(result[1][i]),
      title = result[2][i],
      authors = result[3][i],
      notes = tonumber(result[4][i]),
      last_open = tonumber(result[5][i]),
      highlights = tonumber(result[6][i]),
      pages = pages, -- Use live count if available, otherwise DB value
      series = result[8][i],
      language = result[9][i],
      md5 = book_md5,
      total_read_time = tonumber(result[11][i]),
      total_read_pages = tonumber(result[12][i]),
    }
    table.insert(books, book)
  end

  conn:close()
  return books
end

local function flush_statistics_to_db()
  local ok, ReaderUI = pcall(require, "apps/reader/readerui")
  if not ok or not ReaderUI or not ReaderUI.instance then
    return
  end
  local ui = ReaderUI.instance
  if ui and ui.statistics and ui.statistics.is_doc then
    local ok_flush, err = pcall(function()
      ui.statistics:insertDB()
    end)
    if ok_flush then
      logger.info("[KoInsight] Flushed statistics to DB before sync")
    else
      logger.warn("[KoInsight] Failed to flush statistics to DB: " .. tostring(err))
    end
  end
end

-- A last-sync timestamp misses edits and backfilled sessions. Compare one
-- digest per UTC day instead. Resending a day is safe: the server upserts by
-- device, book hash, page and start time. Only changed days become Lua tables.
local function readProgress(conn, server_url, device_id, incremental)
  local previous = util.readFromFile(checkpoint_path) or ""
  local scope = md5(server_url .. "\0" .. device_id) .. "\n"
  local known = {}
  if incremental and previous:sub(1, #scope) == scope then
    for day, digest in previous:gmatch("\n(%-?%d+) (%x+)") do
      known[day] = digest
    end
  end

  -- Keep the summaries and rows in the same SQLite snapshot, even if a
  -- statistics flush happens while preparing the upload.
  conn:exec("BEGIN")
  local days = conn:prepare([[
    SELECT day, group_concat(entry, '|') FROM (
      SELECT s.start_time / 86400 AS day,
             printf('%s:%s:%s:%s:%s', b.md5, s.page, s.start_time, s.duration, s.total_pages) AS entry
      FROM page_stat_data s JOIN book b ON b.id = s.id_book
      WHERE b.md5 IS NOT NULL
      ORDER BY s.start_time, b.md5, s.page
    ) GROUP BY day ORDER BY day
  ]])
  local changed, lines = {}, { scope }
  for row in days:rows() do
    local day = tostring(tonumber(row[1]))
    local digest = md5(row[2])
    lines[#lines + 1] = day .. " " .. digest .. "\n"
    if known[day] ~= digest then
      changed[#changed + 1] = day
    end
  end
  days:close()

  local results = {}
  if #changed > 0 then
    local query = [[
      SELECT b.md5, s.page, s.start_time, s.duration, s.total_pages
      FROM page_stat_data s JOIN book b ON b.id = s.id_book
      WHERE b.md5 IS NOT NULL
    ]]
    if next(known) then
      query = query .. " AND s.start_time / 86400 IN (" .. table.concat(changed, ",") .. ")"
    end
    local stats = conn:prepare(query)
    for row in stats:rows() do
      results[#results + 1] = {
        book_md5 = row[1],
        page = tonumber(row[2]),
        start_time = tonumber(row[3]),
        duration = tonumber(row[4]),
        total_pages = tonumber(row[5]),
        device_id = device_id,
      }
    end
    stats:close()
  end
  local current = table.concat(lines)
  return results, current ~= previous and current or nil
end

function KoInsightDbReader.progressData(server_url, device_id, incremental)
  flush_statistics_to_db()
  local conn = SQ3.open(db_location, "ro")
  local ok, stats, checkpoint = pcall(readProgress, conn, server_url, device_id, incremental)
  conn:close()
  if not ok then
    error(stats)
  end
  return stats, checkpoint
end

function KoInsightDbReader.saveCheckpoint(checkpoint)
  local tmp = checkpoint_path .. ".tmp"
  if not util.writeToFile(checkpoint, tmp) or not os.rename(tmp, checkpoint_path) then
    logger.warn("[KoInsight] Could not save sync checkpoint; will retry on next sync")
    os.remove(tmp)
  end
end

return KoInsightDbReader
