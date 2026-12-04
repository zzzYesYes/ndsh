--- Pure projection from session events to writer operations.
--- Kept free of buffer/window access so it is testable and so the live
--- protocol layer and the dev harness share exactly one rendering path.
--- Event shapes follow the dsh SessionEvent envelope: { type, seq, time, data }.
local M = {}

---Extract display text from string or content-block content.
---@param content string|table[]
---@return string
local function text_of(content)
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    local parts = {}
    for _, block in ipairs(content) do
      if block.type == "text" then
        parts[#parts + 1] = block.text or ""
      end
    end
    return table.concat(parts, "\n")
  end
  return ""
end

---One-line summary of a raw arguments JSON string for the tool header.
---@param raw string
---@return string
local function summarize_arguments(raw)
  local line = raw:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #line > 80 then
    return line:sub(1, 79) .. "…"
  end
  return line
end

---Extract readable reasoning text from content blocks. Encrypted or empty
---reasoning carries nothing renderable and is skipped.
---@param content table[]|nil
---@return string|nil
local function reasoning_of(content)
  if type(content) ~= "table" then
    return nil
  end
  local parts = {}
  for _, block in ipairs(content) do
    if block.type == "reasoning" and type(block.text) == "string" and block.text:find("%S") then
      parts[#parts + 1] = block.text
    end
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "\n")
end

---Project one session event into ordered writer operations.
---Unknown event types project to nothing.
---@param event table SessionEvent envelope
---@param replay boolean|nil true when rebuilding from wire history
---@return table[]
function M.project(event, replay)
  local t = event.type
  local d = event.data or {}
  if t == "user/message" then
    -- Live, user prompts are echoed locally at send time: the wire only
    -- commits user/message when a step admits the input, so rendering it
    -- here would both duplicate the echo and leave failed turns silent.
    -- On REPLAY (history rebuild) the echo never happened — render real
    -- user input (source kind "user"); synthetic user-role context
    -- (agent.inject, skill content) stays hidden.
    if replay and type(d.source) == "table" and d.source.kind == "user" then
      return {
        { op = "begin_message", role = "user" },
        { op = "append", text = text_of(d.content) },
        { op = "end_message" },
      }
    end
    return {}
  elseif t == "assistant/message" then
    local message = d.message or {}
    local ops = {}
    local reasoning = reasoning_of(message.content)
    if reasoning then
      ops[#ops + 1] = { op = "reasoning", text = reasoning }
    end
    -- Tool-only steps carry no text; rendering their header would show a
    -- bare "● ndsh" plus blank lines before the tool line. Skip them.
    local text = text_of(message.content)
    if text:match("%S") then
      ops[#ops + 1] = { op = "begin_message", role = "assistant" }
      ops[#ops + 1] = { op = "append", text = text }
      ops[#ops + 1] = { op = "end_message" }
    end
    if d.usage then
      -- inputTokens is the UNCACHED prompt: billed input each call and the
      -- only part that shrinks on a prefix-cache hit. The context-window
      -- meter needs the FULL prompt, i.e. cached + uncached. totalTokens
      -- includes output; subtract it when the adapter preserved a total.
      local input = d.usage.inputTokens or 0
      local output = d.usage.outputTokens or 0
      local cached = (d.usage.cacheReadTokens or 0) + (d.usage.cacheWriteTokens or 0)
      local prompt = d.usage.totalTokens
          and math.max(0, d.usage.totalTokens - output)
        or (input + cached)
      ops[#ops + 1] = {
        op = "usage",
        input = input,
        output = output,
        cached = cached,
        prompt = prompt,
      }
    end
    return ops
  elseif t == "model/selection" then
    -- A per-session route choice (live switch or a first-prompt route).
    -- The harness applies it to the next step; the winbar follows at once.
    -- Absent effort is an explicit adapter default ("auto").
    if type(d.provider) ~= "string" or type(d.model) ~= "string" then
      return {}
    end
    return {
      { op = "route", provider = d.provider, model = d.model, effort = d.reasoningEffort, effort_set = true },
    }
  elseif t == "request/header" then
    -- The exact route a request used, including the effort the adapter
    -- defaulted. This is the authoritative post-resume chrome.
    local header = d.header or {}
    local c = header.config or {}
    if type(c.provider) ~= "string" or type(c.model) ~= "string" then
      return {}
    end
    local effort = c.reasoningEffort
    if type(header.adapterDefaults) == "table" and header.adapterDefaults.reasoningEffort == true then
      effort = nil
    end
    return {
      { op = "route", provider = c.provider, model = c.model, effort = effort, effort_set = true },
    }
  elseif t == "request/context" then
    -- Route metadata, logged when route or capacity changes; carries the
    -- model's advertised context window for the usage meter.
    return {
      { op = "route", provider = d.provider, model = d.model, window = d.contextWindow },
    }
  elseif t == "tool/call" then
    return {
      { op = "tool_begin", id = d.callId, name = d.name, summary = summarize_arguments(d.arguments or ""), arguments = d.arguments },
    }
  elseif t == "tool/result" then
    local message = d.message or {}
    return {
      { op = "tool_end", id = message.toolCallId, ok = not message.isError, output = text_of(message.content) },
    }
  elseif t == "turn/start" then
    return { { op = "status", text = "running" } }
  elseif t == "plan/mode" then
    -- Plan-mode toggle (e.g. /plan): winbar chrome only, no transcript noise.
    return { { op = "mode", active = d.active == true } }
  elseif t == "sandbox/mode" then
    -- Session enforcement: winbar chrome only.
    if type(d.mode) ~= "string" then
      return {}
    end
    return { { op = "sandbox", mode = d.mode } }
  elseif t == "approval/policy" then
    if type(d.policy) ~= "string" then
      return {}
    end
    return { { op = "approval", policy = d.policy } }
  elseif t == "working-directory/change" then
    -- The agent moved the session itself (working_directory tool): the
    -- winbar and registry must follow the SESSION's directory, not stay on
    -- the one it was resumed from. Relative paths are not a session cwd.
    if type(d.cwd) ~= "string" or not d.cwd:match("^/") then
      return {}
    end
    return { { op = "cwd", path = d.cwd } }
  elseif t == "turn/end" then
    local ops = { { op = "status", text = "idle" } }
    -- A failed turn commits no messages; surface the reason visibly.
    local reason = d.reason
    if type(reason) == "table" and reason.kind == "error" then
      local message = (type(reason.error) == "table" and reason.error.message) or "unknown error"
      ops[#ops + 1] = { op = "error", text = "turn failed: " .. message }
    elseif type(reason) == "table" and reason.kind == "aborted" then
      -- session/cancel (or dsh's own abort): note it without error styling.
      ops[#ops + 1] = { op = "notice", text = "turn cancelled" }
    end
    return ops
  end
  return {}
end

return M
