--- Git branch lookup for the session cwd. Chrome repaints on a 120 ms
--- spinner while a turn runs, so lookups are asynchronous, cached per
---directory, and never block the redraw path. Git is optional: a missing
---binary, a non-repository directory, or a detached HEAD simply means "no
---branch".
local M = {}

local TTL_SECONDS = 5
local TIMEOUT_MS = 2000

---@class NdsGitEntry
---@field value string|nil
---@field at integer last resolution time (os.time)
---@field pending boolean
---@field waiters (fun(branch: string|nil))[]

---@type table<string, NdsGitEntry>
local cache = {}

---@param entry NdsGitEntry
---@param value string|nil
local function resolve(entry, value)
  entry.value = value
  entry.pending = false
  entry.at = os.time()
  local waiters = entry.waiters
  entry.waiters = {}
  for _, cb in ipairs(waiters) do
    cb(value)
  end
end

---Resolve the current branch of the repository containing `cwd`. Results from
---the git process are delivered on the main loop, so callbacks may repaint
---windows; a cached value may be delivered synchronously to the caller.
---@param cwd string
---@param cb fun(branch: string|nil)
---@param force boolean|nil bypass the TTL cache
function M.branch(cwd, cb, force)
  if type(cwd) ~= "string" or cwd == "" then
    cb(nil)
    return
  end
  local entry = cache[cwd]
  if entry and entry.pending then
    entry.waiters[#entry.waiters + 1] = cb
    return
  end
  if entry and not force and os.time() - entry.at < TTL_SECONDS then
    cb(entry.value)
    return
  end
  if not entry then
    entry = { value = nil, at = 0, pending = false, waiters = {} }
    cache[cwd] = entry
  end
  entry.pending = true
  entry.waiters = { cb }

  if vim.fn.executable("git") ~= 1 then
    resolve(entry, nil)
    return
  end
  local ok = pcall(vim.system, { "git", "branch", "--show-current" }, {
    cwd = cwd,
    text = true,
    timeout = TIMEOUT_MS,
  }, function(obj)
    local value
    if obj and obj.code == 0 then
      value = vim.trim(obj.stdout or "")
      if value == "" then
        value = nil
      end
    end
    -- vim.system runs on_exit in a fast event context. Callers repaint the
    -- winbar, so hop back to the main loop before delivering the result.
    vim.schedule(function()
      resolve(entry, value)
    end)
  end)
  if not ok then
    resolve(entry, nil)
  end
end

return M
