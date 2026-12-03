--- ndsh-dsh-wire-plus setup: install the plugin into the sdk profile and
--- mount it in place of the stock SDK server. Idempotent; runs once on
--- setup in the background. Everything lives in ~/.dsh (the dsh profile
--- dir), never in upstream files.
local M = {}

--- wire-plus package version to install (git tag).
local VERSION = "0.5.5"
local SPEC = ("github:zzzYesYes/dsh-wire-plus#v%s"):format(VERSION)

local MARK_BEGIN = "# ndsh:wire-plus begin"
local MARK_END = "# ndsh:wire-plus end"

local MOUNT_LINES = {
  MARK_BEGIN,
  "- id: sdk-jsonrpc-server",
  "  disabled: true",
  "- insert:",
  "    - id: ndsh-wire-plus",
  '      name: "ndsh-dsh-wire-plus"',
  MARK_END,
}

---@return string
local function profile_dir()
  local home = vim.env.DSH_HOME or vim.fn.expand("~/.dsh")
  return home .. "/profiles/sdk"
end

---@return string
local function patch_path()
  return profile_dir() .. "/cordis.patch.yml"
end

local function has_marker(lines, marker)
  for _, line in ipairs(lines) do
    if line == marker then
      return true
    end
  end
  return false
end

---Append the mount block to the profile patch when absent.
---@return boolean changed
local function ensure_mount()
  local path = patch_path()
  local lines = vim.fn.filereadable(path) == 1 and vim.fn.readfile(path)
    or { "# Your patch layer for this dsh profile, applied after every bundle layer:", "[]" }
  if has_marker(lines, MARK_BEGIN) then
    return false
  end
  -- A bare "[]" placeholder is replaced once real entries exist.
  local body = {}
  for _, line in ipairs(lines) do
    if line ~= "[]" then
      body[#body + 1] = line
    end
  end
  vim.list_extend(body, MOUNT_LINES)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(body, path)
  return true
end

---@param cfg table
---@return string|nil pnpm executable under the managed node
local function pnpm_bin(cfg)
  local node_dir = vim.fn.stdpath("data") .. "/ndsh/bootstrap"
  local version = cfg.dsh.node_version
  local sys = vim.uv.os_uname()
  local plat = ({ linux = "linux", darwin = "darwin" })[sys.sysname:lower()]
  local arch = ({ x86_64 = "x64", arm64 = "arm64", aarch64 = "arm64" })[sys.machine:lower()]
  if not plat or not arch then
    return nil
  end
  local bin = ("%s/node-v%s-%s-%s/bin/pnpm"):format(node_dir, version, plat, arch)
  return vim.fn.executable(bin) == 1 and bin or nil
end

---Install pnpm into the managed node when missing (corepack is not bundled
---in the official distribution; the managed npm can self-host it).
---@param cfg table
---@param cb fun(ok: boolean, err: string|nil)
local function ensure_pnpm(cfg, cb)
  if pnpm_bin(cfg) then
    return cb(true)
  end
  local cmd = require("ndsh.runtime").resolve_cmd(cfg)
  if not cmd or not cmd[1]:find("node") then
    return cb(false, "no managed node to host pnpm")
  end
  local node = cmd[1]
  local npm = vim.fn.fnamemodify(node, ":h") .. "/../lib/node_modules/npm/bin/npm-cli.js"
  vim.notify("ndsh: installing pnpm for the managed runtime", vim.log.levels.INFO)
  vim.system({ node, npm, "install", "-g", "pnpm", "--no-audit", "--no-fund", "--loglevel=error" }, {
    env = { PATH = vim.fn.fnamemodify(node, ":h") .. ":" .. (vim.env.PATH or "") },
  }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        return cb(false, "pnpm install failed: " .. vim.trim(res.stderr or ""))
      end
      cb(pnpm_bin(cfg) ~= nil, pnpm_bin(cfg) == nil and "pnpm still missing after install" or nil)
    end)
  end)
end

---The wire-plus spec recorded in the profile's package.json, or nil.
---@return string|nil
local function installed_spec()
  local path = profile_dir() .. "/package.json"
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(decoded) ~= "table" or type(decoded.dependencies) ~= "table" then
    return nil
  end
  return decoded.dependencies["ndsh-dsh-wire-plus"]
end

---Ensure the wire-plus plugin is installed and mounted. Async, idempotent,
---quiet when already done; upgrades when the pinned version moved.
---cb(ok, err).
---@param cfg table
---@param cb fun(ok: boolean, err: string|nil)
function M.ensure(cfg, cb)
  local log = require("ndsh.log")
  local installed = vim.fn.isdirectory(profile_dir() .. "/node_modules/ndsh-dsh-wire-plus") == 1
    and installed_spec() == SPEC
  local mounted_lines = vim.fn.filereadable(patch_path()) == 1 and vim.fn.readfile(patch_path()) or {}
  local function finish(installed_now)
    ensure_mount()
    log.info("wire-plus ready (v" .. VERSION .. ")")
    if installed_now then
      vim.notify(
        "ndsh: ndsh-dsh-wire-plus v" .. VERSION .. " installed — restart to activate",
        vim.log.levels.INFO
      )
    end
    cb(true)
  end
  if installed then
    log.debug("wire-plus already installed")
    return finish(false)
  end
  ensure_pnpm(cfg, function(ok, err)
    if not ok then
      return cb(false, err)
    end
    local cmd = require("ndsh.runtime").resolve_cmd(cfg)
    if not cmd then
      return cb(false, "no dsh runtime to install wire-plus with")
    end
    -- Rewrite the dsh argv into `dsh plugin --profile sdk add <spec>`:
    -- every resolve_cmd form ends in "--profile <name>"; keep the prefix.
    local argv = {}
    for _, a in ipairs(cmd) do
      if a == "--profile" then
        break
      end
      argv[#argv + 1] = a
    end
    vim.list_extend(argv, { "plugin", "--profile", "sdk", "add", SPEC })
    vim.notify("ndsh: installing ndsh-dsh-wire-plus v" .. VERSION, vim.log.levels.INFO)
    local node = cmd[1]
    vim.system(argv, {
      env = { PATH = vim.fn.fnamemodify(node, ":h") .. ":" .. (vim.env.PATH or "") },
    }, function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          return cb(false, "wire-plus install failed: " .. vim.trim(res.stderr or res.stdout or ""))
        end
        -- Verify the pin actually landed; git-spec resolution can serve a
        -- stale cache entry with a success exit.
        if installed_spec() ~= SPEC then
          return cb(false, "wire-plus install did not reach v" .. VERSION)
        end
        finish(true)
      end)
    end)
  end)
end

return M
