--- Session registry persistence: conversations survive nvim restarts.
--- Stored as sessions.json beside the credentials store (or next to
--- store_path when overridden). Wire resume requires the ORIGINAL session
--- id, so ids are persisted verbatim.
local M = {}

---@param cfg table resolved ndsh config
---@return string
local function store_path(cfg)
  if cfg.store_path then
    return vim.fn.fnamemodify(cfg.store_path, ":h") .. "/sessions.json"
  end
  return vim.fn.stdpath("data") .. "/ndsh/sessions.json"
end

---@param cfg table
---@return string directory holding the store and transcripts
local function store_dir(cfg)
  return vim.fn.fnamemodify(store_path(cfg), ":h")
end

---@class NdsStoredSession
---@field id string wire session id (resume address)
---@field name string display name
---@field created integer epoch seconds
---@field last_active integer epoch seconds
---@field cwd string|nil working directory the wire session lives in
---@field plan_active boolean|nil last known plan-mode state (nil: unknown)
---@field route { provider: string, model: string }|nil desired per-session route
---@field effort string|nil desired per-session effort ("auto" = adapter default)

---@param cfg table
---@return NdsStoredSession[]
function M.load(cfg)
  local path = store_path(cfg)
  if vim.fn.filereadable(path) ~= 1 then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(decoded) ~= "table" or type(decoded.sessions) ~= "table" then
    return {}
  end
  return decoded.sessions
end

---@param cfg table
---@param sessions NdsStoredSession[]
function M.save(cfg, sessions)
  local path = store_path(cfg)
  -- No placeholder files for a registry of only provisional sessions; an
  -- existing file still updates (e.g. empty after deleting the last one).
  if #sessions == 0 and vim.fn.filereadable(path) ~= 1 then
    return
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile({ vim.json.encode({ sessions = sessions }) }, path)
  -- Session metadata is not secret, but keep the store owner-only anyway.
  vim.fn.setfperm(path, "rw-------")
end

---Transcripts are the rendered chat buffer lines, one markdown file per
---session, so a restored session reopens with its conversation visible.
---@param cfg table
---@param id string session id
---@return string
local function transcript_path(cfg, id)
  -- A NUL in a path would turn the String into a Blob; ids come off the wire.
  return ("%s/transcripts/%s.md"):format(store_dir(cfg), (tostring(id):gsub("%z", "")))
end

---Coerce rendered lines to something writefile() accepts. It takes only
---Strings and Integers; everything else aborts the whole save and silently
---loses the transcript. Measured against writefile():
---  String containing a NUL  -> E974 (the Lua->Vim conversion yields a Blob)
---  Float                    -> E805      Boolean -> E5299
---  List                     -> E745      Funcref -> E703
---Newlines, CR, tabs, ESC, DEL and invalid UTF-8 all write fine, so NUL is
---the only hostile byte inside a String. Transcripts are text: drop NULs and
---stringify anything else rather than trusting the caller.
---@param lines any[]
---@return string[]
local function to_lines(lines)
  local out, bad = {}, {}
  for i, v in ipairs(lines) do
    if type(v) == "string" then
      if v:find("\0", 1, true) then
        bad[#bad + 1] = ("%d:nul"):format(i)
        out[i] = (v:gsub("%z", ""))
      else
        out[i] = v
      end
    else
      bad[#bad + 1] = ("%d:%s"):format(i, type(v))
      local ok, s = pcall(tostring, v)
      out[i] = ok and s or ""
    end
  end
  if #bad > 0 then
    require("ndsh.log").warn("transcript: sanitized lines: " .. table.concat(bad, ","))
  end
  return out
end

---@param cfg table
---@param id string
---@param lines string[]
function M.save_transcript(cfg, id, lines)
  local path = transcript_path(cfg, id)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(to_lines(lines), path)
  vim.fn.setfperm(path, "rw-------")
end

---@param cfg table
---@param id string
---@return string[]|nil
function M.load_transcript(cfg, id)
  local path = transcript_path(cfg, id)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  return vim.fn.readfile(path)
end

---@param cfg table
---@param id string
function M.delete_transcript(cfg, id)
  vim.fn.delete(transcript_path(cfg, id))
end

return M
