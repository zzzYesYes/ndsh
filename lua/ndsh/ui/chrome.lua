--- Winbar composition for the transcript pane. Pure string work so it stays
--- testable without windows: statusline escaping, display-width truncation,
--- and a width budget shared by the session cwd and git branch.
local M = {}

local ELLIPSIS = "…"

---Display width of a string in cells (wide characters count 2).
---@param s string
---@return integer
local function width(s)
  return vim.fn.strdisplaywidth(s)
end

---Escape statusline syntax so a literal `%` survives the winbar expression.
---@param s string
---@return string
function M.escape(s)
  return (s:gsub("%%", "%%%%"))
end

---Truncate to `max` display cells, marking the cut with a trailing ellipsis.
---Never splits a character.
---@param s string
---@param max integer
---@return string
function M.truncate(s, max)
  if max <= 0 then
    return ""
  end
  if width(s) <= max then
    return s
  end
  if max <= width(ELLIPSIS) then
    return ELLIPSIS
  end
  local budget = max - width(ELLIPSIS)
  local out = {}
  local used = 0
  for i = 1, vim.fn.strchars(s) do
    local ch = vim.fn.strcharpart(s, i - 1, 1)
    local w = width(ch)
    if used + w > budget then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out) .. ELLIPSIS
end

---Truncate to `max` display cells, keeping both ends and eliding the middle.
---Useful for branch names, whose head and tail both carry meaning
---(`user/feature-1234`).
---@param s string
---@param max integer
---@return string
function M.truncate_middle(s, max)
  if max <= 0 then
    return ""
  end
  if width(s) <= max then
    return s
  end
  if max <= width(ELLIPSIS) then
    return ELLIPSIS
  end
  local budget = max - width(ELLIPSIS)
  local left_budget = math.floor(budget / 2)
  local right_budget = budget - left_budget
  local n = vim.fn.strchars(s)
  local left = {}
  local used = 0
  local last_left = 0
  for i = 1, n do
    local ch = vim.fn.strcharpart(s, i - 1, 1)
    local w = width(ch)
    if used + w > left_budget then
      break
    end
    left[#left + 1] = ch
    used = used + w
    last_left = i
  end
  local right = {}
  used = 0
  for i = n, last_left + 1, -1 do
    local ch = vim.fn.strcharpart(s, i - 1, 1)
    local w = width(ch)
    if used + w > right_budget then
      break
    end
    table.insert(right, 1, ch)
    used = used + w
  end
  return table.concat(left) .. ELLIPSIS .. table.concat(right)
end

---Shorten a path to `max` display cells, keeping its tail. Dropped leading
---components are marked with a leading `…/`; a single overlong component is
---middle-truncated.
---@param path string
---@param max integer
---@return string
function M.shorten_path(path, max)
  if max <= 0 then
    return ""
  end
  if width(path) <= max then
    return path
  end
  if max <= width(ELLIPSIS) then
    return ELLIPSIS
  end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  if #parts == 0 then
    return M.truncate_middle(path, max)
  end
  local keep = { parts[#parts] }
  local idx = #parts - 1
  while idx >= 1 do
    local candidate = { parts[idx] }
    for _, part in ipairs(keep) do
      candidate[#candidate + 1] = part
    end
    if width("…/" .. table.concat(candidate, "/")) > max then
      break
    end
    keep = candidate
    idx = idx - 1
  end
  local tail = table.concat(keep, "/")
  local dropped = idx >= 1
  local res = (dropped and "…/" or "") .. tail
  if width(res) <= max then
    return res
  end
  local budget = max - (dropped and width("…/") or 0)
  return (dropped and "…/" or "") .. M.truncate_middle(tail, math.max(1, budget))
end

---Build the transcript winbar: session name (+ unread dot, + "↓ new" while
---streamed output sits below the reading position) on the left, the session
---cwd and git branch right-aligned within `width` display cells. Overflowing
---names truncate with a trailing ellipsis, the branch is dropped before the
---path, and the path keeps its tail.
---@param o { width: integer, name: string, unread: boolean|nil, pending: boolean|nil, cwd: string|nil, branch: string|nil }
---@return string
function M.transcript_winbar(o)
  local win_width = math.max(1, math.floor(o.width or 80))
  local name_max = math.max(4, math.min(math.floor(win_width * 0.5), win_width - 4))
  local name = M.truncate(o.name or "", name_max)
  local left_plain = " " .. name .. (o.unread and "  ●" or "") .. (o.pending and "  ↓ new" or "")
  local left = " " .. M.escape(name) .. (o.unread and "  ●" or "")
  if o.pending then
    left = left .. "%#NDSHNewOutput#  ↓ new%*"
  end
  local room = win_width - width(left_plain) - 2
  if room < 6 then
    return left
  end

  local cwd = o.cwd or ""
  local branch = o.branch
  local has_branch = type(branch) == "string" and branch ~= ""
  local branch_text
  if has_branch then
    branch_text = M.truncate_middle(branch, math.min(24, math.max(8, math.floor(room * 0.4))))
  end
  -- Budget the path with the branch's real width, not its maximum: a short
  -- branch leaves more room for the directory.
  local branch_used = branch_text and (width(branch_text) + 3) or 0
  local cwd_max = room - branch_used
  if cwd_max < 6 and branch_text then
    -- Too narrow for both: the directory is the primary chrome.
    branch_text = nil
    branch_used = 0
    cwd_max = room
  end

  local parts = {}
  if cwd ~= "" and cwd_max >= 4 then
    parts[#parts + 1] = M.escape(M.shorten_path(cwd, cwd_max))
  end
  if branch_text then
    parts[#parts + 1] = "%#NDSHBranch#" .. M.escape(branch_text) .. "%*"
  end
  if #parts == 0 then
    return left
  end
  return left .. "%=" .. table.concat(parts, " · ") .. " "
end

return M
