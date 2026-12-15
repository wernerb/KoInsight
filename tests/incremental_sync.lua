-- From KOReader's installation directory, run:
-- ./luajit /path/to/KoInsight/tests/incremental_sync.lua "$(mktemp -d)"
-- Uses KOReader's SQLite and JSON implementations, without a UI or network.
require("setupkoenv")
local root = assert(arg[0]:match("^(.*)/tests/incremental_sync.lua$"))
local dir = assert(arg[1], "Pass an empty temporary directory")
package.path = root .. "/plugins/koinsight.koplugin/?.lua;" .. package.path

local device = "reader-a"
G_reader_settings = {
  readSetting = function()
    return device
  end,
}
package.loaded.datastorage = {
  getSettingsDir = function()
    return dir
  end,
}
package.loaded.device = { model = "test" }
package.loaded["apps/reader/readerui"] = {}
package.loaded["ui/uimanager"] = {}
package.loaded["ui/widget/infomessage"] = {}
package.loaded.annotation_reader = {
  getAnnotationsByBook = function()
    return { abc = { { page = 1 } } }
  end,
  getAllBooksWithAnnotations = function()
    return {}
  end,
}

local json = require("json")
local accepted, payload = true, nil
package.loaded.call_api = function(_, url, _, body)
  if url:match("/import$") then
    payload = json.decode(body)
    return accepted, {}
  end
  return true, {}
end

local path = dir .. "/statistics.sqlite3"
assert(not io.open(path, "rb"), "Refusing to use an existing statistics database")
local db = require("lua-ljsqlite3/init").open(path)
db:exec([[
  CREATE TABLE book (id, title, authors, notes, last_open, highlights, pages,
    series, language, md5, total_read_time, total_read_pages);
  INSERT INTO book VALUES (1, 'Book', '', 0, 100000, 1, 200, '', 'en', 'abc', 10, 2);
  CREATE TABLE page_stat_data (id_book, page, start_time, duration, total_pages);
  INSERT INTO page_stat_data VALUES (1, 1, 100, 5, 200), (1, 2, 90000, 5, 200);
]])

local upload = require("upload")
local server = "https://a.example"
local function suspend(expected)
  payload = nil
  upload.syncCurrentBook(server, true)
  assert(#payload.stats == expected, "Unexpected number of page stats: " .. #payload.stats)
  assert(
    payload.device_id == device and #payload.books == 1 and payload.annotations.abc[1].page == 1
  )
  for _, stat in ipairs(payload.stats) do
    assert(stat.device_id == device and stat.book_md5 == "abc")
  end
end

suspend(2)
suspend(0)
db:exec("UPDATE page_stat_data SET duration = 7 WHERE page = 1")
accepted = false
suspend(1)
assert(payload.stats[1].duration == 7)
accepted = true
suspend(1) -- failed import must retry
suspend(0)
db:exec("INSERT INTO page_stat_data VALUES (1, 3, 90001, 4, 200)")
suspend(2) -- both rows from the changed day
upload.syncAllBooks(server)
assert(#payload.stats == 3)
suspend(0)
device = "reader-b"
suspend(3)
server = "https://b.example"
suspend(3)
suspend(0)
db:close()
print("Incremental sync passed")
