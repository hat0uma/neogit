local M = {}

-- stylua: ignore
local colors = {
  ["30"] = "Gray",    ["1;30"] = "BoldGray",
  ["31"] = "Red",     ["1;31"] = "BoldRed",
  ["32"] = "Green",   ["1;32"] = "BoldGreen",
  ["33"] = "Yellow",  ["1;33"] = "BoldYellow",
  ["34"] = "Blue",    ["1;34"] = "BoldBlue",
  ["35"] = "Purple",  ["1;35"] = "BoldPurple",
  ["36"] = "Cyan",    ["1;36"] = "BoldCyan",
  ["37"] = "White",   ["1;37"] = "BoldWhite",
}

local find = string.find
local sub = string.sub

---Parses a string with ansi-escape codes (colors) into coalesced runs
---@param str string
function M.parse(str, opts)
  if str == "" then
    return
  end

  local graph, oid
  local sep = find(str, " \30", 1, true)
  if sep then
    graph = sub(str, 1, sep - 1)
    oid = sub(str, sep + 2)
    -- Strip trailing NUL if present
    local nul = find(oid, "\0", 1, true)
    if nul then
      oid = sub(oid, 1, nul - 1)
    end
    if oid == "" then
      oid = nil
    end
  else
    graph = str
    oid = nil
  end

  local recolor = opts and opts.recolor
  local out = {}
  local n = 0
  local pos = 1
  local len = #graph

  local function push_run(text, color)
    if text == "" then
      return
    end
    local prev = out[n]
    if prev and prev.color == color then
      prev.text = prev.text .. text
    else
      n = n + 1
      out[n] = { text = text, color = color, oid = oid }
    end
  end

  while pos <= len do
    local esc = find(graph, "\27[", pos, true)
    if not esc then
      push_run(sub(graph, pos), "Gray")
      break
    end

    if esc > pos then
      push_run(sub(graph, pos, esc - 1), "Gray")
    end

    local m_end = find(graph, "m", esc + 2, true)
    if not m_end then
      push_run(sub(graph, esc), "Gray")
      break
    end

    local code = sub(graph, esc + 2, m_end - 1)
    local reset = find(graph, "\27[m", m_end + 1, true)
    if not reset then
      push_run(sub(graph, m_end + 1), recolor and "Purple" or colors[code])
      break
    end

    local text = sub(graph, m_end + 1, reset - 1)
    local color = recolor and "Purple" or colors[code]
    push_run(text, color)
    pos = reset + 3
  end

  return out
end

return M
