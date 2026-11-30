--- Session navigator (:NDSHSessions): telescope picker when available,
--- vim.ui.select otherwise. Lists every conversation, most recently active
--- first, with status and unread markers.
local M = {}

local STATUS_ICON = { running = "⠋", idle = "✓" }

---@param conv table
---@return string
local function display(conv)
  local icon = STATUS_ICON[conv.status] or "○"
  local unread = conv.unread and " ●" or ""
  return ("%s %s%s"):format(icon, conv.name, unread)
end

---Open the navigator. opts.on_select(conv) fires on selection. opts.on_delete
---(telescope path only) is asked to delete the highlighted conversation via
---<C-d>; its done() continuation refreshes the list in place. opts.get_lines
---supplies transcript lines for the preview pane. opts.active is the active
---conversation, used to close the picker before an active-session delete so
---the fallback panel reopens in a clean tab.
---@param conversations table[] most-recently-active first
---@param opts { on_select: fun(conv: table), on_delete: fun(conv: table, done: fun())|nil, get_lines: fun(conv: table): string[]|nil, active: table|nil }
function M.open(conversations, opts)
  local on_select = opts.on_select
  local on_delete = opts.on_delete
  local ok, pickers = pcall(require, "telescope.pickers")
  if not ok then
    vim.ui.select(conversations, {
      prompt = "ndsh: sessions",
      format_item = display,
    }, function(conv)
      if conv then
        on_select(conv)
      end
    end)
    return
  end
  local finders = require("telescope.finders")
  local previewers = require("telescope.previewers")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local results = conversations
  local function make_finder()
    return finders.new_table({
      results = results,
      entry_maker = function(conv)
        return { value = conv, display = display(conv), ordinal = conv.name }
      end,
    })
  end
  pickers
    .new({}, {
      prompt_title = "ndsh sessions",
      finder = make_finder(),
      sorter = conf.generic_sorter({}),
      previewer = previewers.new_buffer_previewer({
        title = "transcript tail",
        define_preview = function(self, entry)
          local pbuf = self.state.bufnr
          local lines = (opts.get_lines and opts.get_lines(entry.value)) or { "(no transcript)" }
          vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, lines)
          pcall(vim.treesitter.start, pbuf, "markdown")
          -- Preview the tail: the recent messages matter most. Telescope
          -- swaps a fresh preview buffer into the preview window on a later
          -- tick, so moving the cursor here would aim at whatever buffer the
          -- window still shows (often a one-line scratch buffer) and fail
          -- with "Invalid cursor line". Land the jump after the swap; a
          -- newer selection (which schedules its own jump) or a closed
          -- picker is skipped.
          local lnum = math.max(1, math.min(#lines, vim.api.nvim_buf_line_count(pbuf)))
          vim.schedule(function()
            local win = self.state and self.state.winid
            if not (win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(pbuf)) then
              return
            end
            if vim.api.nvim_win_get_buf(win) ~= pbuf then
              return
            end
            pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
          end)
        end,
      }),
      attach_mappings = function(prompt_bufnr, map)
        actions.select_default:replace(function()
          local entry = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if entry then
            on_select(entry.value)
          end
        end)
        if on_delete then
          map({ "i", "n" }, "<C-d>", function()
            local entry = action_state.get_selected_entry()
            if not entry then
              return
            end
            local deleting_active = opts.active ~= nil and entry.value == opts.active
            if deleting_active then
              -- The fallback reopens the panel after the delete; close the
              -- picker first so the layout is chosen in a clean tab (open
              -- floats force docked layout and break the takeover).
              actions.close(prompt_bufnr)
            end
            on_delete(entry.value, function()
              for i, c in ipairs(results) do
                if c == entry.value then
                  table.remove(results, i)
                  break
                end
              end
              if deleting_active then
                return
              end
              -- Refresh only when the picker is still alive.
              local picker = action_state.get_current_picker(prompt_bufnr)
              if picker then
                picker:refresh(make_finder(), { reset_prompt = false })
              end
            end)
          end)
        end
        return true
      end,
    })
    :find()
end

return M
