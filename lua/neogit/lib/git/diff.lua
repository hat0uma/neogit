local a = require("neogit.lib.async")
local git = require("neogit.lib.git")
local util = require("neogit.lib.util")
local config = require("neogit.config")
local logger = require("neogit.logger")

local insert = table.insert
local sha256 = vim.fn.sha256

---@class NeogitGitDiff
---@field parse fun(raw_diff: string[], raw_stats: string[]): Diff
---@field build fun(section: string, file: StatusItem)
---@field staged_stats fun(): DiffStagedStats
---
---@class Diff
---@field kind string
---@field lines string[]
---@field file string
---@field info table
---@field stats table
---@field hunks Hunk
---@field pager_contents string[]
---
---@class DiffStats
---@field additions number
---@field deletions number
---
---@class Hunk
---@field file string
---@field index_from number
---@field index_len number
---@field disk_from number
---@field disk_len number
---@field diff_from number
---@field diff_to number
---@field length number
---@field hash string
---@field first number First line number in buffer
---@field last number Last line number in buffer
---@field lines string[]
---
---@class DiffStagedStats
---@field summary string
---@field files DiffStagedStatsFile
---
---@class DiffStagedStatsFile
---@field path string|nil
---@field changes string|nil
---@field insertions string|nil
---@field deletions string|nil

---@param raw string|string[]
---@return DiffStats
local function parse_diff_stats(raw)
  if type(raw) == "string" then
    raw = vim.split(raw, ", ")
  end
  local stats = {
    additions = 0,
    deletions = 0,
  }

  -- local matches raw:match('1 file changed, (%d+ insertions?%(%+%))?(, )?(%d+ deletions?%(%-%))?')
  for _, part in ipairs(raw) do
    part = util.trim(part)
    local additions = part:match("(%d+) insertion.*")
    local deletions = part:match("(%d+) deletion.*")

    if additions then
      stats.additions = tonumber(additions)
    end

    if deletions then
      stats.deletions = tonumber(deletions)
    end
  end

  return stats
end

---@param output string[]
---@return string[], number
local function build_diff_header(output)
  local header = {}
  local start_idx = 1

  for i = start_idx, #output do
    local line = output[i]
    if line:match("^@@@*.*@@@*") then
      start_idx = i
      break
    end

    insert(header, line)
  end

  return header, start_idx
end

---@param header string[]
---@param kind string
---@return string
local function build_file(header, kind)
  if kind == "modified" then
    return header[3]:match("%-%-%- ./(.*)")
  elseif kind == "renamed" then
    return ("%s -> %s"):format(header[3]:match("rename from (.*)"), header[4]:match("rename to (.*)"))
  elseif kind == "new file" then
    return header[5]:match("%+%+%+ b/(.*)")
  elseif kind == "deleted file" then
    return header[4]:match("%-%-%- a/(.*)")
  else
    return ""
  end
end

---@param header string[]
---@return string, string[]
local function build_kind(header)
  local kind = ""
  local info = {}
  local header_count = #header

  if header_count >= 4 and header[2]:match("^similarity index") then
    kind = "renamed"
    info = { header[3], header[4] }
  elseif header_count == 4 then
    kind = "modified"
  elseif header_count == 5 then
    kind = header[2]:match("(.*) mode %d+") or header[3]:match("(.*) mode %d+")
  else
    logger.debug(vim.inspect(header))
  end

  return kind, info
end

---@param output string[]
---@param start_idx number
---@return string[]
local function build_lines(output, start_idx)
  local lines = {}

  if start_idx == 1 then
    lines = output
  else
    for i = start_idx, #output do
      insert(lines, output[i])
    end
  end

  return lines
end

---@param content string[]
---@return string
local function hunk_hash(content)
  return sha256(table.concat(content, "\n"))
end

---@param lines string[]
---@return Hunk
local function build_hunks(lines)
  local hunks = {}
  local hunk = nil
  local hunk_content = {}

  for i = 1, #lines do
    local line = lines[i]
    if not line:match("^%+%+%+") then
      local index_from, index_len, disk_from, disk_len

      if line:match("^@@@") then
        -- Combined diff header
        index_from, index_len, disk_from, disk_len = line:match("^@@@* %-(%d+),?(%d*) .* %+(%d+),?(%d*) @@@*")
      else
        -- Normal diff header
        index_from, index_len, disk_from, disk_len = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      end

      if index_from then
        if hunk ~= nil then
          hunk.hash = hunk_hash(hunk_content)
          hunk_content = {}
          insert(hunks, hunk)
        end

        hunk = {
          index_from = tonumber(index_from),
          index_len = tonumber(index_len) or 1,
          disk_from = tonumber(disk_from),
          disk_len = tonumber(disk_len) or 1,
          line = line,
          diff_from = i,
          diff_to = i,
        }
      else
        insert(hunk_content, line)

        if hunk then
          hunk.diff_to = hunk.diff_to + 1
        end
      end
    end
  end

  if hunk then
    hunk.hash = hunk_hash(hunk_content)
    insert(hunks, hunk)
  end

  for _, hunk in ipairs(hunks) do
    hunk.lines = {}
    for i = hunk.diff_from + 1, hunk.diff_to do
      insert(hunk.lines, lines[i])
    end

    hunk.length = hunk.diff_to - hunk.diff_from
  end

  return hunks
end

---@param diff_header string[]
---@param lines string[]
---@param hunks Hunk[]
---@return string[][]
local function build_pager_contents(diff_header, lines, hunks)
  local res = {}
  local jobs = {}
  vim.iter(hunks):each(function(hunk)
    local header = lines[hunk.diff_from]
    local content = vim.list_slice(lines, hunk.diff_from + 1, hunk.diff_to)
    if config.values.log_pager == nil then
      insert(res, content)
      return
    end

    local job = vim.system(config.values.log_pager, { stdin = true })
    for _, part in ipairs { diff_header, { header }, content } do
      for _, line in ipairs(part) do
        job:write(line .. "\n")
      end
    end
    job:write()
    insert(jobs, job)
  end)

  if config.values.log_pager ~= nil then
    vim.iter(jobs):each(function(job)
      local content = vim.split(job:wait().stdout, "\n")
      insert(res, content)
    end)
  end

  return res
end

---@param hunks Hunk[]
---@return DiffStats
local function compute_stats_from_hunks(hunks)
  local additions = 0
  local deletions = 0
  for i = 1, #hunks do
    local hunk = hunks[i]
    local prefix_len = 1
    if hunk.line and hunk.line:sub(1, 3) == "@@@" then
      local at_signs = hunk.line:match("^(@+)")
      if at_signs then
        prefix_len = #at_signs - 1
      end
    end
    local hlines = hunk.lines
    for j = 1, #hlines do
      local l = hlines[j]
      if prefix_len == 1 then
        local c = l:sub(1, 1)
        if c == "+" then
          additions = additions + 1
        elseif c == "-" then
          deletions = deletions + 1
        end
      else
        local p = l:sub(1, prefix_len)
        if p:find("+", 1, true) then
          additions = additions + 1
        elseif p:find("-", 1, true) then
          deletions = deletions + 1
        end
      end
    end
  end
  return { additions = additions, deletions = deletions }
end

---@param raw_diff string[]
---@param raw_stats string[]|nil
---@return Diff
local function parse_diff(raw_diff, raw_stats)
  local header, start_idx = build_diff_header(raw_diff)
  local lines = build_lines(raw_diff, start_idx)
  local hunks = build_hunks(lines)
  local pager_contents = build_pager_contents(header, lines, hunks)
  local kind, info = build_kind(header)
  local file = build_file(header, kind)
  local stats = raw_stats ~= nil and parse_diff_stats(raw_stats) or compute_stats_from_hunks(hunks)

  util.map(hunks, function(hunk)
    hunk.file = file
    return hunk
  end)

  return { ---@type Diff
    kind = kind,
    lines = lines,
    file = file,
    info = info,
    stats = stats,
    hunks = hunks,
    pager_contents = pager_contents,
  }
end

---Batch-fetch diffs for all unloaded tracked files in a section in one git diff call.
---@param section "unstaged"|"staged"
local function prefetch_section_diffs(section)
  local section_state = git.repo.state and git.repo.state[section]
  local items = section_state and section_state.items
  if not items or #items < 2 or #items > 32 then
    return
  end

  local by_name = {}
  local pending_names = {}
  local pending_count = 0
  local total_bytes = 0
  local max_batch_file_bytes = 256 * 1024
  local max_batch_total_bytes = 512 * 1024

  for i = 1, #items do
    local it = items[i]
    if
      rawget(it, "diff") == nil
      and it.mode ~= "R"
      and it.mode ~= "D"
      and not (it.mode and it.mode:match("^[UAD][UAD]"))
      and not it.submodule
    then
      local st = it.absolute_path and vim.uv.fs_stat(it.absolute_path) or nil
      if not st or not st.size or st.size > max_batch_file_bytes then
        -- Skip files with unknown size or huge lockfiles/generated blobs from batch prefetch
      elseif total_bytes + st.size <= max_batch_total_bytes then
        total_bytes = total_bytes + st.size
        by_name[it.name] = it
        pending_count = pending_count + 1
        pending_names[pending_count] = it.name
      end
    end
  end

  if pending_count < 2 then
    return
  end

  local ok_diff, res = pcall(function()
    if section == "staged" then
      return git.cli.diff.no_ext_diff.cached.files(unpack(pending_names)).call { hidden = true }
    else
      return git.cli.diff.no_ext_diff.files(unpack(pending_names)).call { hidden = true }
    end
  end)
  if not ok_diff or not res then
    return
  end

  local stdout = res.stdout
  if not stdout or #stdout == 0 then
    return
  end

  local blocks = {}
  local cur_block = nil
  for i = 1, #stdout do
    local line = stdout[i]
    if line:sub(1, 5) == "diff " then
      if cur_block then
        blocks[#blocks + 1] = cur_block
      end
      cur_block = { line }
    elseif cur_block then
      cur_block[#cur_block + 1] = line
    end
  end
  if cur_block then
    blocks[#blocks + 1] = cur_block
  end

  for i = 1, #blocks do
    local blk = blocks[i]
    if blk[1] and blk[1]:sub(1, 11) == "diff --git " then
      local parsed = parse_diff(blk, nil)
      local target = parsed.file ~= "" and by_name[parsed.file] or nil
      if not target then
        local b_path = blk[1]:match("^diff %-%-git a/.+ b/(.+)$")
        if b_path then
          target = by_name[b_path]
        end
      end
      if target and rawget(target, "diff") == nil then
        target.diff = parsed
      end
    end
  end
end

local function build_metatable(f, raw_output_fn, section)
  setmetatable(f, {
    __index = function(self, method)
      if method == "diff" then
        self.diff = a.util.block_on(function()
          if section == "unstaged" or section == "staged" then
            prefetch_section_diffs(section)
            local prefetched = rawget(self, "diff")
            if prefetched then
              return prefetched
            end
          end
          logger.debug("[DIFF] Loading diff for: " .. f.name)
          local raw_diff, raw_stats = unpack(raw_output_fn())
          return parse_diff(raw_diff, raw_stats)
        end)

        return self.diff
      end
    end,
  })
end

-- Doing a git-diff with untracked files will exit(1) if a difference is observed, which we can ignore.
---@param name string
---@return fun(): table
local function raw_untracked(name)
  return function()
    local diff = git.cli.diff.no_ext_diff.no_index
      .files("/dev/null", name)
      .call({ hidden = true, ignore_error = true }).stdout

    return { diff, {} }
  end
end

---@param name string
---@return fun(): table
local function raw_unstaged(name)
  return function()
    local diff = git.cli.diff.no_ext_diff.files(name).call({ hidden = true }).stdout

    return { diff, nil }
  end
end

---@param name string
---@return fun(): table
local function raw_staged_unmerged(name)
  return function()
    local diff = git.cli.diff.no_ext_diff.files(name).call({ hidden = true }).stdout

    return { diff, nil }
  end
end

---@param name string
---@return fun(): table
local function raw_staged(name)
  return function()
    local diff = git.cli.diff.no_ext_diff.cached.files(name).call({ hidden = true }).stdout

    return { diff, nil }
  end
end

---@param name string
---@return fun(): table
local function raw_staged_renamed(name, original)
  return function()
    local diff = git.cli.diff.no_ext_diff.cached.files(name, original).call({ hidden = true }).stdout

    return { diff, nil }
  end
end

---@param section string
---@param file StatusItem
local function build(section, file)
  if section == "untracked" then
    build_metatable(file, raw_untracked(file.name), section)
  elseif section == "unstaged" then
    build_metatable(file, raw_unstaged(file.name), section)
  elseif section == "staged" and file.mode == "R" then
    build_metatable(file, raw_staged_renamed(file.name, file.original_name), section)
  elseif section == "staged" and file.mode:match("^[UAD][UAD]") then
    build_metatable(file, raw_staged_unmerged(file.name), section)
  elseif section == "staged" then
    build_metatable(file, raw_staged(file.name), section)
  else
    error("Unknown section: " .. vim.inspect(section))
  end
end

---@return DiffStagedStats
local function staged_stats()
  local raw = git.cli.diff.no_ext_diff.cached.stat.call({ hidden = true }).stdout
  local files = {}
  local summary

  local idx = 1
  local function advance()
    idx = idx + 1
  end

  local function peek()
    return raw[idx]
  end

  while true do
    local line = peek()
    if not line then
      break
    end

    if line:match("^ %d+ file[s ]+changed,") then
      summary = vim.trim(line)
      break
    else
      local file = { ---@type DiffStagedStatsFile
        path = vim.trim(line:match("^ ([^ ]+)")),
        changes = line:match("|%s+(%d+)"),
        insertions = line:match("|%s+%d+ (%+*)"),
        deletions = line:match("|%s+%d+ %+*(%-*)$"),
      }

      insert(files, file)
      advance()
    end
  end

  return {
    summary = summary,
    files = files,
  }
end

return { ---@type NeogitGitDiff
  parse = parse_diff,
  staged_stats = staged_stats,
  build = build,
}
