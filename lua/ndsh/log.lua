--- Client-side logging: one file per nvim process under
--- stdpath("state")/ndsh/logs/, pruned to the newest few, so a bug report
--- is "the log from when it happened". Levels: off < error < warn < info <
--- debug (debug adds full wire frames). Secret hygiene: API keys are never
--- logged — callers log provider ids and URLs, never credential values.
local M = {}

local LEVELS = { off = 0, error = 1, warn = 2, info = 3, debug = 4 }
local LEVEL_NAME = { [1] = "ERR", [2] = "WRN", [3] = "INF", [4] = "DBG" }

local MAX_FILE_BYTES = 4 * 1024 * 1024
local KEEP_FILES = 10

---Flush cadence for buffered lines. Writes are batched because a busy wire
---stream at debug level would otherwise pay a file write + flush per frame,
---inline in the job callback. Error lines flush eagerly; VimLeavePre and
---:NDSHLog flush the tail. A crash can lose up to one interval of lines.
local FLUSH_MS = 250

local state = {
  level = LEVELS.off, ---@type integer until setup()
  handle = nil, ---@type file*|nil
  file = nil, ---@type string|nil
  size = 0,
  capped = false,
  pending = {}, ---@type string[] formatted lines not yet written
  timer = nil, ---@type uv_timer_t|nil
}

---Bounded serialization budget: table nesting depth, per-string length, and
---total output characters. vim.inspect has no budget, so inspecting a wire
---frame that carries a 20 KB tool result allocates the whole rendering
---before the caller truncates it to 200 chars — on every frame.
local MAX_DEPTH = 2
local MAX_FIELD_STRING = 160
local MAX_TOTAL = 1024

---Serialize one value into `out` (string parts). `budget` is a one-element
---list shared by the whole serialization so nested values draw it down.
local function ser(out, budget, v, depth)
  if budget[1] <= 0 then
    return
  end
  local t = type(v)
  if t == "string" then
    if #v > MAX_FIELD_STRING then
      v = v:sub(1, MAX_FIELD_STRING - 1) .. "…"
    end
    local q = ('"%s"'):format(v)
    out[#out + 1] = q
    budget[1] = budget[1] - #q
  elseif t == "table" then
    if depth <= 0 then
      out[#out + 1] = "{…}"
      budget[1] = budget[1] - 4
      return
    end
    local keys = {}
    for k in pairs(v) do
      keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    out[#out + 1] = "{ "
    for _, k in ipairs(keys) do
      if budget[1] <= 0 then
        out[#out + 1] = "… "
        break
      end
      if type(k) ~= "number" then
        local ks = tostring(k) .. " = "
        out[#out + 1] = ks
        budget[1] = budget[1] - #ks
      end
      ser(out, budget, v[k], depth - 1)
      out[#out + 1] = ", "
    end
    out[#out + 1] = "}"
  else
    local s = tostring(v)
    out[#out + 1] = s
    budget[1] = budget[1] - #s
  end
end

---Truncate a value for logging: strings to ~n chars, tables via the bounded
---serializer (depth/field/total caps), then truncated to ~n chars.
---@param v any
---@param n integer|nil
---@return string
function M.short(v, n)
  n = n or 200
  local s
  if type(v) == "string" then
    s = v
  else
    local out = {}
    ser(out, { MAX_TOTAL }, v, MAX_DEPTH)
    s = table.concat(out)
  end
  if #s > n then
    s = s:sub(1, n - 1) .. "…"
  end
  return (s:gsub("\n", "\\n"))
end

---Write every buffered line to the log file. Exported so VimLeavePre,
---:NDSHLog and tests can force the tail out before reading or exiting.
function M.flush()
  if not state.handle or #state.pending == 0 then
    return
  end
  local chunk = table.concat(state.pending)
  state.pending = {}
  local ok = pcall(function()
    state.handle:write(chunk)
    state.handle:flush()
  end)
  if not ok then
    return
  end
  state.size = state.size + #chunk
  if state.size > MAX_FILE_BYTES then
    pcall(function()
      state.handle:write(("%s [WRN] log capped at %d bytes\n"):format(os.date("%H:%M:%S"), MAX_FILE_BYTES))
      state.handle:flush()
    end)
    state.capped = true
  end
end

---@param level integer
---@param ... any
local function emit(level, ...)
  -- Gate before ANY formatting: callers pass raw values, and a disabled
  -- level must cost zero serialization work on the frame path.
  if level > state.level or not state.handle or state.capped then
    return
  end
  local parts = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...) -- one value; select() in call position would splat
    parts[#parts + 1] = M.short(v)
  end
  state.pending[#state.pending + 1] = ("%s [%s] %s\n"):format(os.date("%H:%M:%S"), LEVEL_NAME[level], table.concat(parts, " "))
  if level <= LEVELS.error then
    -- Errors are rare and the most likely lines to matter before a crash.
    M.flush()
  end
end

---@param cfg table resolved ndsh config
function M.setup(cfg)
  if state.handle then
    return -- one file per process, even across re-setup
  end
  local level = LEVELS[cfg.log and cfg.log.level or "info"] or LEVELS.info
  state.level = level
  if level == LEVELS.off then
    return
  end
  local dir = vim.fn.stdpath("state") .. "/ndsh/logs"
  vim.fn.mkdir(dir, "p")
  local files = vim.fn.globpath(dir, "ndsh-*.log", true, true)
  table.sort(files)
  while #files >= KEEP_FILES do
    vim.fn.delete(table.remove(files, 1))
  end
  state.file = ("%s/ndsh-%s-%d.log"):format(dir, os.date("%Y%m%d-%H%M%S"), vim.fn.getpid())
  state.handle = io.open(state.file, "a")
  state.timer = vim.uv.new_timer()
  state.timer:start(FLUSH_MS, FLUSH_MS, vim.schedule_wrap(function()
    if #state.pending > 0 then
      M.flush()
    end
  end))
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("ndsh_log", { clear = true }),
    callback = M.flush,
  })
  M.info("log started (level " .. (cfg.log and cfg.log.level or "info") .. ")")
end

---The current log file path, for :NDSHLog and bug reports.
---@return string|nil
function M.current_file()
  return state.file
end

---@param ... any
function M.error(...)
  emit(LEVELS.error, ...)
end

---@param ... any
function M.warn(...)
  emit(LEVELS.warn, ...)
end

---@param ... any
function M.info(...)
  emit(LEVELS.info, ...)
end

---@param ... any
function M.debug(...)
  emit(LEVELS.debug, ...)
end

return M
