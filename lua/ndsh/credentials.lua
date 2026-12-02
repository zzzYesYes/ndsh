--- Credential store for :NDSHConnect. Persists per-provider entries at
--- stdpath("data")/ndsh/credentials.json with owner-only permissions; the
--- session layer merges the stored env into the runtime process at spawn.
--- Every function takes an optional explicit path for tests.
local M = {}

---@return string
local function default_path()
  return vim.fn.stdpath("data") .. "/ndsh/credentials.json"
end

---@param path string|nil
---@return table<string, { env: table<string, string>, model: string|nil }>
function M.load(path)
  path = path or default_path()
  if vim.fn.filereadable(path) ~= 1 then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(decoded) ~= "table" then
    return {}
  end
  return decoded
end

---@param store table
---@param path string|nil
function M.save(store, path)
  path = path or default_path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile({ vim.json.encode(store) }, path)
  -- Credentials are secrets; keep the file owner-only.
  vim.fn.setfperm(path, "rw-------")
end

---@param provider string
---@param path string|nil
---@return { env: table<string, string>, model: string|nil }|nil
function M.get(provider, path)
  return M.load(path)[provider]
end

---@param provider string
---@param entry { env: table<string, string>, model: string|nil }
---@param path string|nil
function M.set(provider, entry, path)
  local store = M.load(path)
  store[provider] = entry
  M.save(store, path)
end

---Environment dict the runtime should inherit for a provider, or empty.
---@param provider string
---@param path string|nil
---@return table<string, string>
function M.env_for(provider, path)
  local entry = M.get(provider, path)
  return entry and entry.env or {}
end

---Environment dict for every stored provider. A runtime can switch
---individual sessions between providers, so the process needs every key it
---might use, not just the initialize route's. Provider env var names are
---distinct (the two Moonshot routes intentionally share MOONSHOT_API_KEY);
---callers can overlay the current provider's entry when a name collides.
---@param path string|nil
---@return table<string, string>
function M.env_all(path)
  local env = {}
  for provider, entry in pairs(M.load(path)) do
    if provider ~= "_current" and type(entry) == "table" and type(entry.env) == "table" then
      for name, value in pairs(entry.env) do
        if type(name) == "string" and type(value) == "string" then
          env[name] = value
        end
      end
    end
  end
  return env
end

---The last explicitly selected route, or nil. Stored under a reserved key
---separate from credential entries.
---@param path string|nil
---@return { provider: string, model: string, reasoning_effort: string|nil }|nil
function M.current(path)
  local current = M.load(path)._current
  if type(current) == "table" and current.provider and current.model then
    return { provider = current.provider, model = current.model, reasoning_effort = current.reasoning_effort }
  end
  return nil
end

---Persist the selected route and keep the provider's model in sync.
---reasoning_effort rides along with the route; nil clears it (auto).
---@param provider string
---@param model string
---@param path string|nil
---@param reasoning_effort string|nil
function M.set_current(provider, model, path, reasoning_effort)
  local store = M.load(path)
  store._current = { provider = provider, model = model, reasoning_effort = reasoning_effort }
  local entry = store[provider]
  if type(entry) == "table" then
    entry.model = model
  end
  M.save(store, path)
end

return M
