--- Plan review: dsh delivers `exit_plan_mode` as a user question tagged
--- `intent.kind = "plan-review"` whose `detail` is the plan markdown. A
--- select prompt is the wrong surface for a document, so this shows the plan
--- in a read-only markdown window and binds the decision keys there.
local M = {}

local seq = 0

---Windows whose closure dismisses the review (e.g. :q in the float).
---@type table<integer, fun()>
local active = {}

local group = vim.api.nvim_create_augroup("ndsh_plan_review", { clear = true })
vim.api.nvim_create_autocmd("WinClosed", {
  group = group,
  callback = function(ev)
    local finish = active[tonumber(ev.match)]
    if finish then
      finish()
    end
  end,
})

---Centered review geometry, leaving the message line and a margin visible.
---@return integer width, integer height, integer row, integer col
local function geometry()
  local cols, rows = vim.o.columns, vim.o.lines
  local width = math.min(110, math.max(10, cols - 8))
  local height = math.min(math.max(6, rows - 6), math.max(6, math.floor(rows * 0.8)))
  local row = math.max(0, math.floor((rows - height) / 2) - 1)
  local col = math.max(0, math.floor((cols - width) / 2))
  return width, height, row, col
end

---@param opt table|string
---@return string
local function label_of(opt)
  if type(opt) == "table" then
    return tostring(opt.label or tostring(opt))
  end
  return tostring(opt)
end

---One-line winbar listing the decision keys. The approving option gets the
---`a` shortcut and is left out of the numbered list, so it is offered once.
---@param options table[]
---@param approve string|nil
---@return string
local function hint(options, approve)
  local parts = {}
  if approve then
    parts[#parts + 1] = "[a] " .. approve:gsub("%%", "%%%%")
  end
  local n = 0
  for _, opt in ipairs(options) do
    local label = label_of(opt)
    if label ~= approve then
      n = n + 1
      if n > 9 then
        break
      end
      -- winbar is a statusline expression; literal labels must escape '%'.
      parts[#parts + 1] = ("[%d] %s"):format(n, label:gsub("%%", "%%%%"))
    end
  end
  parts[#parts + 1] = "[c] feedback"
  parts[#parts + 1] = "[q] dismiss"
  return " " .. table.concat(parts, "  ") .. " "
end

---Present one plan review. Calls done(answer_item) with the chosen option or
---typed feedback, or done(nil) when the review is dismissed or its window is
---closed. done is scheduled so a batched next question can open its own UI
---after this window is gone.
---@param q table AskUserQuestionItem with intent.kind == "plan-review"
---@param prefix string session attribution for the window title
---@param done fun(answer: table|nil)
function M.review(q, prefix, done)
  local options = type(q.options) == "table" and q.options or {}
  local approve = type(q.intent) == "table" and q.intent.approve or nil
  -- The intent names the approving option; tolerate a tag that names none by
  -- falling back to the numbered choices alone.
  local approve_label
  for _, opt in ipairs(options) do
    if opt.label == approve then
      approve_label = approve
      break
    end
  end

  seq = seq + 1
  local plan = tostring(q.detail or ""):gsub("\r\n", "\n")
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, ("ndsh://plan/%s-%d"):format(q.id or "review", seq))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(plan, "\n", { plain = true }))
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("filetype", "markdown", { buf = buf })
  -- Soft dependency: markdown highlighting when the parser is installed.
  pcall(vim.treesitter.start, buf, "markdown")

  local width, height, row, col = geometry()
  local title = (prefix or "") .. tostring(q.question or q.header or "plan review"):gsub("%s+", " ")
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
  })
  local win_opts = {
    wrap = true,
    linebreak = true,
    breakindent = true,
    number = false,
    relativenumber = false,
    signcolumn = "no",
    cursorline = false,
    foldenable = false,
    spell = false,
    -- Conceal markdown links/emphasis so the plan reads like rendered text.
    conceallevel = 2,
    concealcursor = "n",
    winbar = hint(options, approve_label),
  }
  for k, v in pairs(win_opts) do
    vim.api.nvim_set_option_value(k, v, { win = win })
  end

  local finished = false
  local function close()
    active[win] = nil
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  local function finish(item)
    if finished then
      return
    end
    finished = true
    close()
    vim.schedule(function()
      if item then
        item.id = q.id
        done(item)
      else
        done(nil)
      end
    end)
  end
  -- :q / <C-w>c on the float is a dismissal, never a silent hang.
  active[win] = function()
    finish(nil)
  end

  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, desc = desc })
  end
  if approve_label then
    local function approve_plan()
      finish({ selected = { approve_label } })
    end
    map("a", approve_plan, "Approve plan")
    map("<CR>", approve_plan, "Approve plan")
  end
  local n = 0
  for _, opt in ipairs(options) do
    local label = label_of(opt)
    if label ~= approve_label then
      n = n + 1
      if n > 9 then
        break
      end
      map(tostring(n), function()
        finish({ selected = { label } })
      end, "Choose plan option")
    end
  end
  map("c", function()
    vim.ui.input({ prompt = "Plan feedback: " }, function(text)
      if type(text) == "string" and text:find("%S") then
        finish({ selected = {}, custom = vim.trim(text) })
      end
    end)
  end, "Send plan feedback")
  map("q", function()
    finish(nil)
  end, "Dismiss plan review")
  map("<Esc>", function()
    finish(nil)
  end, "Dismiss plan review")
end

return M
