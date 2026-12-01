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

local state = {
  level = LEVELS.off, ---@type integer until setup()
  handle = nil, ---@type file*|nil
  file = nil, ---@type string|nil
  size = 0,
  capped = false,
}

---Truncate a value for logging: strings to ~n chars, tables via inspect.
---@param v any
---@param n integer|nil
---@return string
function M.short(v, n)
  n = n or 200
  local s = type(v) == "string" and v or vim.inspect(v)
  if #s > n then
    s = s:sub(1, n - 1) .. "…"
  end
  return (s:gsub("\n", "\\n"))
end

---@param level integer
---@param ... any
local function emit(level, ...)
  if level > state.level or not state.handle or state.capped then
    return
  end
  local parts = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...) -- one value; select() in call position would splat
    parts[#parts + 1] = M.short(v)
  end
  local line = ("%s [%s] %s\n"):format(os.date("%H:%M:%S"), LEVEL_NAME[level], table.concat(parts, " "))
  state.handle:write(line)
  state.handle:flush()
  state.size = state.size + #line
  if state.size > MAX_FILE_BYTES then
    state.handle:write(("%s [WRN] log capped at %d bytes\n"):format(os.date("%H:%M:%S"), MAX_FILE_BYTES))
    state.handle:flush()
    state.capped = true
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
