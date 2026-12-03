--- Interactive prompts for server-to-client requests: tool approvals and
--- structured user questions, rendered through vim.ui so any UI plugin
--- (dressing, telescope, builtin) can present them.
local M = {}

---Pretty-print a raw arguments JSON string as indented one-line `key:
---value` rows (long values truncated); nil when undecodable.
---@param raw string
---@return string|nil
local function format_arguments(raw)
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  local keys = vim.tbl_keys(decoded)
  table.sort(keys)
  local lines = {}
  for _, k in ipairs(keys) do
    local v = decoded[k]
    if type(v) ~= "string" then
      v = vim.json.encode(v)
    end
    v = v:gsub("\n", "\\n")
    if #v > 120 then
      v = v:sub(1, 119) .. "…"
    end
    lines[#lines + 1] = ("  %s: %s"):format(k, v)
  end
  if #lines == 0 then
    return nil
  end
  return table.concat(lines, "\n")
end

---True when an approval reason is dsh's sandbox-escalation ask (a confined
---command wants to retry with danger-full-access). Matching is limited to
---that wording so an unrelated approval is never auto-allowed.
---@param reason string|nil
---@return boolean
function M.is_sandbox_escalation(reason)
  return type(reason) == "string"
    and reason:lower():find("escalate sandbox to danger-full-access", 1, true) ~= nil
end

---Decide whether one approval request should be auto-answered instead of
---prompting. Pure so the policy is testable without UI.
---@param params table approval/request params
---@param mode string|nil "off"|"sandbox"|"all"
---@return string|nil "allowed-once" when the request is auto-approved
function M.auto_outcome(params, mode)
  if mode == "all" then
    return "allowed-once"
  end
  if mode == "sandbox" and M.is_sandbox_escalation(params and params.reason) then
    return "allowed-once"
  end
  return nil
end

--- approval/request: one-shot allow/reject/cancel for one tool operation.
--- When the tool/call event arrived first, `call` carries its arguments.
---@param params { toolName: string, reason: string|nil, callId: string|nil }
---@param respond fun(result: any|nil, err: table|nil)
---@param conv_name string|nil session the approval belongs to
---@param call { name: string, summary: string, arguments: string|nil }|nil
function M.approval(params, respond, conv_name, call)
  local choices = {
    { label = "Allow once", outcome = "allowed-once" },
    { label = "Reject", outcome = "rejected" },
    { label = "Cancel turn", outcome = "cancelled" },
  }
  local prompt = ("ndsh%s: allow %s?"):format(
    conv_name and (" [" .. conv_name .. "]") or "",
    params.toolName or "tool"
  )
  if params.reason then
    prompt = prompt .. "\n" .. params.reason
  end
  if call and call.arguments then
    local args = format_arguments(call.arguments)
    if args then
      prompt = prompt .. "\n" .. args
    end
  end
  vim.ui.select(choices, {
    prompt = prompt,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      respond({ outcome = choice.outcome })
    else
      -- Dismissal is never an approval; cancel the pending operation.
      respond({ outcome = "cancelled" })
    end
  end)
end

local CUSTOM_LABEL = "Type your own answer…"

---Collect one answer from a list of options plus the custom entry.
---multiSelect opens a telescope picker (<Tab> marks, <CR> confirms);
---without telescope (or single-select) vim.ui.select picks one.
---@param q table AskUserQuestionItem
---@param prompt string
---@param done fun(answer: table|nil)
local function pick_options(q, prompt, done)
  local labels = {}
  for _, opt in ipairs(q.options) do
    labels[#labels + 1] = opt.label or tostring(opt)
  end
  labels[#labels + 1] = CUSTOM_LABEL

  ---@param text string|nil
  local function ask_custom()
    vim.ui.input({ prompt = prompt .. " " }, function(text)
      if text and text ~= "" then
        done({ id = q.id, selected = {}, custom = text })
      elseif text == "" then
        done({ id = q.id, selected = {} })
      else
        done(nil)
      end
    end)
  end

  local ok, pickers = q.multiSelect and pcall(require, "telescope.pickers")
  if not ok then
    vim.ui.select(labels, { prompt = prompt }, function(choice, idx)
      if not idx then
        return done(nil)
      end
      if choice == CUSTOM_LABEL then
        return ask_custom()
      end
      done({ id = q.id, selected = { choice } })
    end)
    return
  end
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  pickers
    .new({}, {
      prompt_title = prompt,
      finder = finders.new_table({ results = labels }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr)
        actions.select_default:replace(function()
          local picker = action_state.get_current_picker(prompt_bufnr)
          local multi = picker:get_multi_selection()
          actions.close(prompt_bufnr)
          local selected = {}
          local wants_custom = false
          local entries = #multi > 0 and multi or { action_state.get_selected_entry() }
          for _, entry in ipairs(entries) do
            local label = entry and entry.value
            if label == CUSTOM_LABEL then
              wants_custom = true
            elseif label then
              selected[#selected + 1] = label
            end
          end
          if #selected == 0 and not wants_custom then
            return done(nil)
          end
          if not wants_custom then
            return done({ id = q.id, selected = selected })
          end
          vim.ui.input({ prompt = prompt .. " " }, function(text)
            if text == nil then
              return done(nil)
            end
            done({ id = q.id, selected = selected, custom = text ~= "" and text or nil })
          end)
        end)
        return true
      end,
    })
    :find()
end

---Ask one question, then continue the batch.
---@param q table AskUserQuestionItem
---@param prefix string prompt prefix (session attribution)
---@param done fun(answer: table|nil) nil when dismissed
local function ask_one(q, prefix, done)
  -- A plan review is a markdown document, not a menu item: give it a real
  -- buffer instead of pasting it into a select prompt.
  if type(q.intent) == "table" and q.intent.kind == "plan-review" and type(q.detail) == "string" then
    require("ndsh.ui.plan").review(q, prefix, done)
    return
  end
  local prompt = prefix .. (q.header and (q.header .. " — ") or "") .. (q.question or "")
  if q.detail then
    prompt = prompt .. "\n" .. q.detail
  end
  if q.options and #q.options > 0 then
    pick_options(q, prompt, done)
  else
    vim.ui.input({ prompt = prompt .. " " }, function(text)
      if text and text ~= "" then
        done({ id = q.id, selected = {}, custom = text })
      elseif text == "" then
        done({ id = q.id, selected = {} })
      else
        done(nil)
      end
    end)
  end
end

--- user-question/ask: answer every question in order, or cancel the batch.
---@param params { questions: table[] }
---@param respond fun(result: any|nil, err: table|nil)
---@param conv_name string|nil session the questions belong to
function M.user_question(params, respond, conv_name)
  local answers = {}
  local questions = params.questions or {}
  local prefix = conv_name and ("[" .. conv_name .. "] ") or ""
  local i = 0
  local function step()
    i = i + 1
    if i > #questions then
      respond({ answers = answers })
      return
    end
    ask_one(questions[i], prefix, function(answer)
      if answer == nil then
        respond({ cancelled = true })
        return
      end
      answers[#answers + 1] = answer
      step()
    end)
  end
  step()
end

return M
