local Ui = require("neogit.lib.ui")
local Component = require("neogit.lib.ui.component")
local util = require("neogit.lib.util")
local config = require("neogit.config")
local git = require("neogit.lib.git")

local text = Ui.text
local col = Ui.col
local row = Ui.row
local map = util.map
local flat_map = util.flat_map
local filter = util.filter
local intersperse = util.intersperse

local M = {}

M.EmptyLine = Component.new(function()
  return col { row { text("") } }
end)

---@param diff Diff
M.Diff = Component.new(function(diff)
  return col.tag("Diff")({
    text(string.format("%s %s", diff.kind, diff.file), { line_hl = "NeogitDiffHeader" }),
    M.DiffHunks(diff),
  }, { foldable = true, folded = false, context = true, diff = diff })
end)

---@param diff Diff
M.DiffHunks = Component.new(function(diff)
  local hunk_props = {}
  for i, hunk in ipairs(diff.hunks) do
    table.insert(hunk_props, {
      header = diff.lines[hunk.diff_from],
      content = diff.pager_contents[i],
      hunk = hunk,
      folded = hunk._folded,
      filepath = diff.file,
    })
  end

  return col.tag("DiffContent") {
    col.tag("DiffInfo")(map(diff.info, text)),
    col.tag("HunkList")(map(hunk_props, M.Hunk)),
  }
end)

local byte = string.byte
local BYTE_PLUS = 43
local BYTE_MINUS = 45
local BYTE_LT = 60
local BYTE_EQ = 61
local BYTE_GT = 62
local BYTE_PIPE = 124

local function compute_hunk_prefix_length(hunk)
  if hunk and hunk.line then
    local l = hunk.line
    if byte(l, 1) == 64 and byte(l, 2) == 64 and byte(l, 3) == 64 then
      local at_signs = string.match(l, "^(@+)")
      if at_signs then
        return #at_signs - 1
      end
    end
  end
  return 1
end

local function hunk_line_hl(line, prefix_length)
  local b3 = byte(line, 3)
  if
    (b3 == BYTE_LT and line:sub(3, 9) == "<<<<<<<")
    or (b3 == BYTE_PIPE and line:sub(3, 9) == "|||||||")
    or (b3 == BYTE_EQ and line:sub(3, 9) == "=======")
    or (b3 == BYTE_GT and line:sub(3, 9) == ">>>>>>>")
  then
    return "NeogitHunkMergeHeader"
  end

  if prefix_length == 1 then
    local b1 = byte(line, 1)
    if b1 == BYTE_PLUS then
      return "NeogitDiffAdd"
    elseif b1 == BYTE_MINUS then
      return "NeogitDiffDelete"
    else
      return "NeogitDiffContext"
    end
  end

  local prefix = string.sub(line, 1, prefix_length)
  if prefix:find("+", 1, true) then
    return "NeogitDiffAdd"
  elseif prefix:find("-", 1, true) then
    return "NeogitDiffDelete"
  else
    return "NeogitDiffContext"
  end
end

M.Hunk = Component.new(function(props)
  local prefix_length = compute_hunk_prefix_length(props.hunk)
  local content = props.content
  local line_nodes = {}
  for i = 1, #content do
    local line = content[i]
    line_nodes[i] = text(line, { line_hl = hunk_line_hl(line, prefix_length) })
  end

  return col.tag("Hunk")({
    text.line_hl("NeogitHunkHeader")(props.header),
    col.tag("HunkContent")(line_nodes),
  }, {
    ansi_hl = config.values.log_pager ~= nil,
    foldable = true,
    folded = props.folded or false,
    context = true,
    hunk = props.hunk,
    filepath = props.filepath,
  })
end)

M.List = Component.new(function(props)
  local children = filter(props.items, function(x)
    return type(x) == "table"
  end)

  if props.separator then
    children = intersperse(children, text(props.separator))
  end

  local container = col

  if props.horizontal then
    container = row
  end

  return container.tag("List")(children)
end)

local DOT_CHARS = { [""] = true, [""] = true, [""] = true, [""] = true, ["•"] = true }
local GRAPH_HL = setmetatable({}, {
  __index = function(t, color)
    local hl = "NeogitGraph" .. tostring(color)
    t[color] = hl
    return hl
  end,
})

local SPACES = setmetatable({}, {
  __index = function(t, n)
    local s = (" "):rep(n)
    t[n] = s
    return s
  end,
})

local FAST_LINE_OPTS = { foldable = false, folded = false }

---Pre-bake a graph into a single string + relative highlight spans `{ col_start, col_end, hl_group }`.
---@param graph table|string
---@param base_col integer
---@param remove_dots boolean
---@return string, table[]
local function bake_graph(graph, base_col, remove_dots)
  if type(graph) == "table" then
    local parts = {}
    local spans = {}
    local col = base_col
    local n_parts = 0
    local n_spans = 0
    local cur_hl = nil
    local cur_start = base_col

    for i = 1, #graph do
      local g = graph[i]
      local ch = g.text
      if remove_dots and DOT_CHARS[ch] then
        ch = ""
      end
      n_parts = n_parts + 1
      parts[n_parts] = ch
      local hl = GRAPH_HL[g.color]
      local next_col = col + #ch
      if hl == cur_hl then
        spans[n_spans][2] = next_col
      else
        n_spans = n_spans + 1
        spans[n_spans] = { col, next_col, hl }
        cur_hl = hl
        cur_start = col
      end
      col = next_col
    end

    local _ = cur_start
    return table.concat(parts), spans
  else
    local s = tostring(graph or "")
    if s == "" then
      return "", {}
    end
    return s, { { base_col, base_col + #s, "Include" } }
  end
end

local function append_spans(base_spans, extra1, extra2, extra3)
  local n = #base_spans
  local out = {}
  for i = 1, n do
    out[i] = base_spans[i]
  end
  if extra1 then
    n = n + 1
    out[n] = extra1
  end
  if extra2 then
    n = n + 1
    out[n] = extra2
  end
  if extra3 then
    n = n + 1
    out[n] = extra3
  end
  return out
end
---@return Component[]
local function build_graph(graph, opts)
  local remove_dots = opts and opts.remove_dots

  if type(graph) == "table" then
    local out = {}
    local n = 0
    local cur_color = nil
    local cur_parts = nil

    for i = 1, #graph do
      local g = graph[i]
      local char = g.text
      if remove_dots and DOT_CHARS[char] then
        char = ""
      end
      local color = g.color
      if color == cur_color and cur_parts then
        cur_parts[#cur_parts + 1] = char
      else
        if cur_parts then
          n = n + 1
          out[n] = text(#cur_parts == 1 and cur_parts[1] or table.concat(cur_parts), {
            highlight = GRAPH_HL[cur_color],
          })
        end
        cur_color = color
        cur_parts = { char }
      end
    end

    if cur_parts then
      n = n + 1
      out[n] = text(#cur_parts == 1 and cur_parts[1] or table.concat(cur_parts), {
        highlight = GRAPH_HL[cur_color],
      })
    end

    return out
  else
    return { text(graph, { highlight = "Include" }) }
  end
end

-- - '%G?': show "G" for a good (valid) signature,
--   "B" for a bad signature,
--   "U" for a good signature with unknown validity,
--   "X" for a good signature that has expired,
--   "Y" for a good signature made by an expired key,
--   "R" for a good signature made by a revoked key,
--   "E" if the signature cannot be checked (e.g. missing key)
--   and "N" for no signature
local highlight_for_signature = {
  G = "NeogitSignatureGood",
  B = "NeogitSignatureBad",
  U = "NeogitSignatureGoodUnknown",
  X = "NeogitSignatureGoodExpired",
  Y = "NeogitSignatureGoodExpiredKey",
  R = "NeogitSignatureGoodRevokedKey",
  E = "NeogitSignatureMissing",
  N = "NeogitSignatureNone",
}

---@param commit CommitLogEntry
---@param remotes string[]
---@param args table
M.CommitEntry = Component.new(function(commit, remotes, args)
  local info = { head = nil, locals = {}, remotes = {}, tags = {} }
  local abbrev = commit.abbreviated_commit or ""
  local abbrev_len = #abbrev

  local header_parts = { abbrev, " " }
  local header_spans = {
    {
      0,
      abbrev_len,
      commit.verification_flag and highlight_for_signature[commit.verification_flag] or "NeogitObjectId",
    },
  }
  local hcol = abbrev_len + 1
  local hp_n = 2
  local hs_n = 1

  if args.graph then
    local g_text, g_spans = bake_graph(commit.graph, hcol, false)
    if g_text ~= "" then
      hp_n = hp_n + 1
      header_parts[hp_n] = g_text
      hcol = hcol + #g_text
      for i = 1, #g_spans do
        hs_n = hs_n + 1
        header_spans[hs_n] = g_spans[i]
      end
    end
  end

  hp_n = hp_n + 1
  header_parts[hp_n] = " "
  hcol = hcol + 1

  -- Parse out ref names
  if args.decorate and commit.ref_name ~= "" then
    info = git.log.branch_info(commit.ref_name, remotes)

    local ref_last_parts
    local ref_last_hls

    -- Render local only branches first
    for name, _ in pairs(info.locals) do
      if name:match("^refs/") then
        ref_last_parts = ref_last_parts or {}
        ref_last_hls = ref_last_hls or {}
        ref_last_parts[#ref_last_parts + 1] = name
        ref_last_hls[#ref_last_hls + 1] = "NeogitGraphGray"
      elseif info.remotes[name] == nil then
        local branch_highlight = info.head == name and "NeogitBranchHead" or "NeogitBranch"
        hp_n = hp_n + 1
        header_parts[hp_n] = name
        hs_n = hs_n + 1
        header_spans[hs_n] = { hcol, hcol + #name, branch_highlight }
        hcol = hcol + #name
        hp_n = hp_n + 1
        header_parts[hp_n] = " "
        hcol = hcol + 1
      end
    end

    -- Render tracked (local+remote) branches next
    for name, rlist in pairs(info.remotes) do
      if #rlist == 1 then
        local rtxt = rlist[1] .. "/"
        hp_n = hp_n + 1
        header_parts[hp_n] = rtxt
        hs_n = hs_n + 1
        header_spans[hs_n] = { hcol, hcol + #rtxt, "NeogitRemote" }
        hcol = hcol + #rtxt
      elseif #rlist > 1 then
        local rtxt = "{" .. table.concat(rlist, ",") .. "}/"
        hp_n = hp_n + 1
        header_parts[hp_n] = rtxt
        hs_n = hs_n + 1
        header_spans[hs_n] = { hcol, hcol + #rtxt, "NeogitRemote" }
        hcol = hcol + #rtxt
      end
      local branch_highlight = info.head == name and "NeogitBranchHead" or "NeogitBranch"
      local locally = info.locals[name] ~= nil
      hp_n = hp_n + 1
      header_parts[hp_n] = name
      hs_n = hs_n + 1
      header_spans[hs_n] = { hcol, hcol + #name, locally and branch_highlight or "NeogitRemote" }
      hcol = hcol + #name
      hp_n = hp_n + 1
      header_parts[hp_n] = " "
      hcol = hcol + 1
    end

    -- Render tags
    for _, tag in pairs(info.tags) do
      hp_n = hp_n + 1
      header_parts[hp_n] = tag
      hs_n = hs_n + 1
      header_spans[hs_n] = { hcol, hcol + #tag, "NeogitTagName" }
      hcol = hcol + #tag
      hp_n = hp_n + 1
      header_parts[hp_n] = " "
      hcol = hcol + 1
    end

    if ref_last_parts then
      for i = 1, #ref_last_parts do
        local name = ref_last_parts[i]
        hp_n = hp_n + 1
        header_parts[hp_n] = name
        hs_n = hs_n + 1
        header_spans[hs_n] = { hcol, hcol + #name, ref_last_hls[i] }
        hcol = hcol + #name
        hp_n = hp_n + 1
        header_parts[hp_n] = " "
        hcol = hcol + 1
      end
    end
  end

  local subject = commit.subject or ""
  hp_n = hp_n + 1
  header_parts[hp_n] = subject

  local rel_date = commit.rel_date or ""
  if rel_date:match(" years?,") then
    rel_date = rel_date:gsub(" years?,", "y") .. " "
  elseif rel_date:match("^%d ") then
    rel_date = " " .. rel_date
  end

  local date = (config.values.log_date_format == nil and rel_date or commit.log_date)
  local author_name = commit.author_name or ""

  local all_lines = {
    {
      table.concat(header_parts),
      header_spans,
      {
        { " ", "Constant" },
        {
          util.str_clamp(author_name, 30 - (#date > 10 and #date or 10)),
          "NeogitGraphAuthor",
        },
        { util.str_min_width(date, 10), "Special" },
      },
    },
  }

  if args.details then
    local pad_len = abbrev_len + 1
    local pad = SPACES[pad_len]
    local g_text, g_spans
    if args.graph then
      g_text, g_spans = bake_graph(commit.graph, pad_len, true)
    else
      g_text, g_spans = "", {}
    end

    local prefix = pad .. g_text
    local after_g = #prefix
    local author_email = commit.author_email or ""
    local committer_name = commit.committer_name or ""
    local committer_email = commit.committer_email or ""

    all_lines[2] = {
      prefix .. " Author:     " .. author_name .. " <" .. author_email .. ">",
      append_spans(
        g_spans,
        { after_g + 1, after_g + 13, "NeogitSubtleText" },
        { after_g + 13, after_g + 13 + #author_name, "NeogitGraphAuthor" }
      ),
    }
    all_lines[3] = {
      prefix .. " AuthorDate: " .. (commit.author_date or ""),
      append_spans(g_spans, { after_g + 1, after_g + 13, "NeogitSubtleText" }),
    }
    all_lines[4] = {
      prefix .. " Commit:     " .. committer_name .. " <" .. committer_email .. ">",
      append_spans(g_spans, { after_g + 1, after_g + 13, "NeogitSubtleText" }),
    }
    all_lines[5] = {
      prefix .. " CommitDate: " .. (commit.committer_date or ""),
      append_spans(g_spans, { after_g + 1, after_g + 13, "NeogitSubtleText" }),
    }
    all_lines[6] = { prefix, g_spans }

    local dn = 6
    for s_idx = 1, 2 do
      local src = (s_idx == 1 and subject or commit.body) or ""
      if not src:find("\\n", 1, true) then
        local full = prefix .. " " .. src
        dn = dn + 1
        all_lines[dn] = {
          full,
          append_spans(g_spans, { after_g, #full, "NeogitCommitViewDescription" }),
        }
      else
        local lines = vim.split(src, "\\n")
        local lcount = #lines
        if lcount > 1 then
          dn = dn + 1
          all_lines[dn] = { prefix, g_spans }
        end
        for i = 1, lcount do
          local full = prefix .. " " .. lines[i]
          dn = dn + 1
          all_lines[dn] = {
            full,
            append_spans(g_spans, { after_g, #full, "NeogitCommitViewDescription" }),
          }
        end
        if lcount > 2 then
          dn = dn + 1
          all_lines[dn] = { prefix, g_spans }
        end
      end
    end
  end

  return col.tag("commit")({
    {
      tag = "fast_lines",
      lines = all_lines,
      options = FAST_LINE_OPTS,
    },
  }, {
    item = commit,
    oid = commit.oid,
    foldable = args.details == true,
    folded = true,
    remote = info.remotes[1],
  })
end)

M.CommitGraph = Component.new(function(commit, padding)
  local pad = SPACES[padding or 0]
  local g_text, g_spans = bake_graph(commit.graph, #pad, false)
  return col.tag("graph") {
    {
      tag = "fast_lines",
      lines = { { pad .. g_text, g_spans } },
      options = FAST_LINE_OPTS,
    },
  }
end)

M.Grid = Component.new(function(props)
  props = vim.tbl_extend("force", {
    -- Gap between columns
    gap = 0,
    columns = true, -- whether the items represents a list of columns instead of a list of row
    items = {},
  }, props)

  --- Transpose
  if props.columns then
    local new_items = {}
    local row_count = 0
    for i = 1, #props.items do
      local l = #props.items[i]

      if l > row_count then
        row_count = l
      end
    end
    for _ = 1, row_count do
      table.insert(new_items, {})
    end
    for i = 1, #props.items do
      for j = 1, row_count do
        local x = props.items[i][j] or text("")
        table.insert(new_items[j], x)
      end
    end
    props.items = new_items
  end

  local rendered = {}
  local column_widths = {}

  for i = 1, #props.items do
    local children = {}

    local r = props.items[i]

    for j = 1, #r do
      local item = r[j]
      local c = props.render_item(item)

      if c.tag ~= "text" and c.tag ~= "row" then
        error("Grid component only supports text and row components for now")
      end

      local c_width = c:get_width()
      children[j] = c

      -- Compute the maximum element width of each column to pad all columns to the same vertical line
      if c_width > (column_widths[j] or 0) then
        column_widths[j] = c_width
      end
    end

    rendered[i] = row(children)
  end

  for i = 1, #rendered do
    -- current row
    local r = rendered[i]

    -- Draw each column of the current row
    for j = 1, #r.children do
      local item = r.children[j]
      local gap_str = ""
      local column_width = column_widths[j] or 0

      -- Intersperse each column item with a gap
      if j ~= 1 then
        gap_str = string.rep(" ", props.gap)
      end

      if item.tag == "text" then
        item.value = gap_str .. string.format("%" .. column_width .. "s", item.value)
      elseif item.tag == "row" then
        table.insert(item.children, 1, text(gap_str))
        local width = item:get_width()
        local remaining_width = column_width - width + props.gap
        table.insert(item.children, text(string.rep(" ", remaining_width)))
      else
        error("TODO")
      end
    end
  end

  return col(rendered)
end)

return M
