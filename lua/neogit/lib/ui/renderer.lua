---@source component.lua

local strdisplaywidth = vim.fn.strdisplaywidth
local concat = table.concat

local SPACES = setmetatable({}, {
  __index = function(t, n)
    local s = (" "):rep(n)
    t[n] = s
    return s
  end,
})

local function pad_str(p)
  if not p or p == 0 then
    return ""
  end
  if type(p) == "string" then
    return p
  end
  return SPACES[p]
end

---@class RendererIndex
---@field index table
---@field items table
---@field oid_index table
local RendererIndex = {}
RendererIndex.__index = RendererIndex

---@param line number
---@return Component[]
function RendererIndex:find_by_line(line)
  return self.index[line] or {}
end

---@param oid string
---@return Component|nil
function RendererIndex:find_by_oid(oid)
  return self.oid_index[oid]
end

---@param node Component
function RendererIndex:add(node)
  if not self.index[node.position.row_start] then
    self.index[node.position.row_start] = {}
  end

  table.insert(self.index[node.position.row_start], node)
end

---For tracking item locations within status buffer. Needed to make selections.
---@param name string
---@param first number
---@param last number
function RendererIndex:add_section(name, first, last)
  self.items[#self.items].name = name
  self.items[#self.items].first = first
  self.items[#self.items].last = last
  table.insert(self.items, { items = {} })
end

---@param item table
---@param first number
---@param last number
function RendererIndex:add_item(item, first, last)
  self.items[#self.items].last = last

  item.first = first
  item.last = last
  table.insert(self.items[#self.items].items, item)

  if item.oid then
    self.oid_index[item.oid] = item
  end
end

function RendererIndex.new()
  return setmetatable({
    index = {},
    oid_index = {},
    items = {
      { items = {} }, -- First section
    },
  }, RendererIndex)
end

---@class RendererBuffer
---@field line string[]
---@field highlight table[]
---@field line_highlight table[]
---@field diff_highlight table[]
---@field ansi_highlight table[]
---@field extmark table[]
---@field fold table[]

---@class RendererFlags
---@field in_row boolean
---@field in_nested_row boolean

---@class RendererHighlight
---@field from integer
---@field to integer
---@field name string

---@class Renderer
---@field buffer RendererBuffer
---@field flags RendererFlags
---@field namespace integer
---@field layout table
---@field current_column number
---@field index table
local Renderer = {}
Renderer.__index = Renderer

---@param layout table
---@param buffer Buffer
---@return Renderer
function Renderer:new(layout, buffer)
  local obj = {
    namespace = buffer:create_namespace("VirtualText"),
    layout = layout,
    buffer = {
      line = {},
      highlight = {},
      fast_highlight = {},
      line_highlight = {},
      diff_highlight = {},
      ansi_highlight = {},
      extmark = {},
      fold = {},
    },
    index = RendererIndex.new(),
    flags = {
      in_row = false,
      in_nested_row = false,
    },
  }

  setmetatable(obj, self)

  return obj
end

---@return Renderer
function Renderer:render()
  self:_render(self.layout, self.layout.children, 0)

  return self
end

---@return RendererIndex
function Renderer:node_index()
  return self.index
end

---@return RendererIndex
function Renderer:item_index()
  return self.index.items
end

---@param child Component
---@param parent Component
---@param index integer
function Renderer:_build_child(child, parent, index)
  child.parent = parent
  child.index = index
  child.position = {
    row_start = #self.buffer.line + 1,
    row_end = self.flags.in_row and #self.buffer.line + 1 or -1,
    col_start = 0,
    col_end = -1,
  }
end

---@param parent Component
---@param children Component[]
---@param column integer
function Renderer:_render(parent, children, column)
  if self.flags.in_row then
    local col_start = column
    local col_end
    local highlights = {}
    local text = {}
    local row_pad = self.flags.in_nested_row and "" or parent:get_padding_left()
    local row_hl = parent:get_highlight()

    for index = 1, #children do
      local child = children[index]
      self:_build_child(child, parent, index)
      col_start = self:_render_child_in_row(child, index, col_start, col_end, highlights, text, row_pad, row_hl)
    end

    if self.flags.in_nested_row then
      return { text = concat(text), highlights = highlights }
    end

    local buf_lines = self.buffer.line
    local line_idx = #buf_lines
    buf_lines[line_idx + 1] = concat(text)

    local buf_hl = self.buffer.highlight
    local hl_n = #buf_hl
    for i = 1, #highlights do
      local h = highlights[i]
      hl_n = hl_n + 1
      buf_hl[hl_n] = { line_idx, h.from, h.to, h.name }
    end
  else
    for index = 1, #children do
      local child = children[index]
      self:_build_child(child, parent, index)
      self:_render_child(child)
    end
  end
end

---@param child Component
function Renderer:_render_child(child)
  if child.tag == "fast_lines" then
    self:_render_fast_lines(child)
    child.position.row_end = #self.buffer.line
    return
  elseif child.tag == "text" then
    self:_render_text(child)
  elseif child.tag == "col" then
    self:_render_col(child)
  elseif child.tag == "row" then
    self:_render_row(child)
  end

  child.position.row_end = #self.buffer.line

  if child.options.section then
    self.index:add_section(child.options.section, child.position.row_start, child.position.row_end)
  end

  if child.options.item then
    child.options.item.folded = child.options.folded
    self.index:add_item(child.options.item, child.position.row_start, child.position.row_end)
  end

  local line_hl = child:get_line_highlight()
  if line_hl then
    table.insert(self.buffer.line_highlight, { #self.buffer.line - 1, line_hl })
  end

  if child.options.ansi_hl then
    table.insert(self.buffer.ansi_highlight, {
      #self.buffer.line - (child.position.row_end - child.position.row_start),
      #self.buffer.line,
    })
  end

  if child.options.virtual_text then
    table.insert(self.buffer.extmark, {
      self.namespace,
      #self.buffer.line - 1,
      0,
      {
        hl_mode = "combine",
        virt_text = child.options.virtual_text,
        virt_text_pos = "right_align",
      },
    })
  end

  if child.options.filepath then
    table.insert(self.buffer.diff_highlight, {
      first_line = #self.buffer.line - (child.position.row_end - child.position.row_start),
      last_line = #self.buffer.line,
      filepath = child.options.filepath,
    })
  end

  if child.options.foldable then
    table.insert(self.buffer.fold, {
      #self.buffer.line - (child.position.row_end - child.position.row_start),
      #self.buffer.line,
      not child.options.folded,
      child.options.tag,
    })
  end
end

---@param child Component
function Renderer:_render_row(child)
  self.flags.in_row = true
  self:_render(child, child.children, 0)
  self.flags.in_row = false
end

---@param child Component
function Renderer:_render_col(child)
  self:_render(child, child.children, 0)
end

---@param child table
function Renderer:_render_fast_lines(child)
  local lines = child.lines
  local buf_lines = self.buffer.line
  local fast_hl = self.buffer.fast_highlight
  local extmarks = self.buffer.extmark
  local idx_map = self.index.index
  local ns = self.namespace
  local line_n = #buf_lines
  local ext_n = #extmarks

  for i = 1, #lines do
    local spec = lines[i]
    local line_idx = line_n
    line_n = line_n + 1
    buf_lines[line_n] = spec[1]
    local bucket = idx_map[line_n]
    if not bucket then
      idx_map[line_n] = { child }
    else
      bucket[#bucket + 1] = child
    end
    local hls = spec[2]
    if hls and #hls > 0 then
      fast_hl[line_idx] = hls
    end
    local vt = spec[3]
    if vt then
      ext_n = ext_n + 1
      extmarks[ext_n] = {
        ns,
        line_idx,
        0,
        {
          hl_mode = "combine",
          virt_text = vt,
          virt_text_pos = "right_align",
        },
      }
    end
  end
end

---@param child Component
function Renderer:_render_text(child)
  local highlight = child:get_highlight()
  if highlight then
    table.insert(self.buffer.highlight, {
      #self.buffer.line,
      child.position.col_start,
      child.position.col_end,
      highlight,
    })
  end

  local line_highlight = child:get_line_highlight()
  if line_highlight then
    table.insert(self.buffer.line_highlight, { #self.buffer.line, line_highlight })
  end

  table.insert(self.buffer.line, table.concat { child:get_padding_left(), child.value })
  self.index:add(child)
end

---@param child Component
---@param i integer index of child in parent.children
---@param col_start integer
---@param col_end integer|nil
---@param highlights RendererHighlight[]
---@param text string[]
---@param row_pad string
---@param row_hl string|nil
function Renderer:_render_child_in_row(child, i, col_start, col_end, highlights, text, row_pad, row_hl)
  if child.tag == "text" then
    return self:_render_in_row_text(child, i, col_start, highlights, text, row_pad, row_hl)
  elseif child.tag == "row" then
    return self:_render_in_row_row(child, highlights, text, col_start, col_end)
  else
    error("The row component does not support having a `" .. child.tag .. "` as a child")
  end
end

---@param child Component
---@param index integer index of child in parent.children
---@param col_start integer
---@param highlights RendererHighlight[]
---@param text string[]
---@param row_pad string
---@param row_hl string|nil
function Renderer:_render_in_row_text(child, index, col_start, highlights, text, row_pad, row_hl)
  local opts = child.options
  local own_pad = pad_str(opts.padding_left)
  local padding_left
  if self.flags.in_nested_row then
    padding_left = ""
  elseif index == 1 then
    if own_pad == "" then
      padding_left = row_pad
    elseif row_pad == "" then
      padding_left = own_pad
    else
      padding_left = own_pad .. row_pad
    end
  else
    padding_left = own_pad
  end

  if padding_left ~= "" then
    if index == 1 then
      text[#text + 1] = padding_left
    else
      table.insert(text, 1, padding_left)
    end
    col_start = col_start + #padding_left
  end

  local val = child.value
  local val_str = type(val) == "string" and val or tostring(val)
  local val_len = #val_str
  local align_right = opts.align_right
  local col_end = col_start + (align_right or val_len)

  child.position.col_start = col_start
  child.position.col_end = col_end - 1

  text[#text + 1] = val_str
  if align_right then
    local diff = align_right - val_len
    if diff > 0 then
      text[#text + 1] = SPACES[diff]
    end
  end

  local highlight = opts.highlight or row_hl
  if highlight then
    local prev = highlights[#highlights]
    if prev and prev.name == highlight and prev.to == col_start then
      prev.to = col_end
    else
      highlights[#highlights + 1] = { from = col_start, to = col_end, name = highlight }
    end
  end

  self.index:add(child)
  return col_end
end

---@param child Component
---@param highlights RendererHighlight[]
---@param text string[]
---@param col_start integer
---@param col_end integer|nil
function Renderer:_render_in_row_row(child, highlights, text, col_start, col_end)
  self.flags.in_nested_row = true
  local res = self:_render(child, child.children, col_start)
  self.flags.in_nested_row = false

  table.insert(text, res.text)

  for _, h in ipairs(res.highlights) do
    table.insert(highlights, h)
  end

  col_end = col_start + strdisplaywidth(res.text)
  child.position.col_start = col_start
  child.position.col_end = col_end

  return col_end
end

return Renderer
