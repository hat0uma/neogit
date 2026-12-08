local git = require("neogit.lib.git")
local util = require("neogit.lib.util")
local config = require("neogit.config")
local record = require("neogit.lib.record")
local state = require("neogit.lib.state")
local a = require("neogit.lib.async")
local fs_fast = require("neogit.lib.git.fs_fast")

---@class NeogitGitLog
local M = {}

local commit_header_pat = "([| ]*)(%*?)([| ]*)commit (%w+)"

---@class CommitLogEntry
---@field oid string the object id of the commit
---@field message string commit message
---@field level number the depth of the commit in the graph
---@field graph string the graph string
---@field author_name string the name of the author
---@field author_email string the email of the author
---@field author_date string when the author committed
---@field committer_name string the name of the committer
---@field committer_email string the email of the committer
---@field committer_date string when the committer committed
---@field description string[] a list of lines
---@field commit_arg string the passed argument of the git command
---@field subject string
---@field parent string
---@field diffs any[]
---@field ref_name string
---@field abbreviated_commit string
---@field body string
---@field verification_flag string?
---@field rel_date string
---@field log_date string
---@field unix_date string

---Parses the provided list of lines into a CommitLogEntry
---@param raw string[]
---@return CommitLogEntry[]
function M.parse(raw)
  local commits = {}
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

    local commit = {}
    local s1, s2, star

    s1, star, s2, commit.oid = line:match(commit_header_pat)

    if not commit.oid or commit.oid == "" then
      error("Failed to parse line: " .. line)
      return {}
    end

    -- Consume this line
    advance()

    local start_idx = #s1 + #s2 + #star

    local function lpeek()
      return raw[idx] and raw[idx]:sub(start_idx + 1, -1) or nil
    end

    local map = {
      Merge = function()
        commit.merge = line:match("Merge:%s*(%w+) (%w+)")
      end,
      Author = function(line)
        commit.author_name, commit.author_email = line:match("Author:%s*(.+) <(.+)>")
      end,
      AuthorDate = function(line)
        commit.author_date = line:match("AuthorDate:%s*(.+)")
      end,
      Commit = function(line)
        commit.committer_name, commit.committer_email = line:match("Commit:%s*(.+) <(.+)>")
      end,
      CommitDate = function(line)
        commit.committer_date = line:match("CommitDate:%s*(.+)")
      end,
    }

    while true do
      line = lpeek()

      if not line or line:find("^%s*$") then
        break
      end

      local w = line:match("%w+")
      local handler = map[w]
      if handler then
        handler(line)
      else
        error(string.format("Unhandled git log header: %q at %q", w, line))
      end

      advance()
    end

    commit.description = {}
    commit.diffs = {}

    -- Consume initial whitespace
    advance()

    while true do
      line = lpeek()

      -- The commit message is indented or No commit message - go straight to diff
      if not line or not line:match("^    ") or line:match("^diff") then
        break
      end

      local msg = line:gsub("^%s*", "")
      table.insert(commit.description, msg)
      advance()
    end

    -- Skip the whitespace after the status if there was a description
    if commit.description[1] then
      advance()
    end

    -- Read diffs
    local current_diff = {}
    local in_diff = false

    while true do
      line = lpeek()

      -- Parse the last diff, if any, and begin a new one
      if not line or vim.startswith(line, "diff") then
        -- There was a previous diff, parse it
        if in_diff then
          table.insert(commit.diffs, git.diff.parse(current_diff, {}))
          current_diff = {}
        end

        in_diff = true
      elseif line == "" then -- A blank line signifies end of diffs
        -- Parse the last diff, consume the blankline, and exit
        if in_diff then
          table.insert(commit.diffs, git.diff.parse(current_diff, {}))
          current_diff = {}
        end

        advance()
        break
      end

      -- Collect each diff separately
      if line and in_diff then
        table.insert(current_diff, line)
      else
        -- If not in a diff, then the log does not contain diffs
        break
      end

      advance()
    end

    table.insert(commits, commit)
  end

  return commits
end

local SIGNATURE_HEADER_SKIP = {
  Merge = true,
  Author = true,
  AuthorDate = true,
  Commit = true,
  CommitDate = true,
}

---Parse combined `git show --no-color --format=fuller --stat --patch [--show-signature]` output
---into `(commit_info, commit_overview, commit_signature)` in a single pass (1 git process instead of 3).
---@param raw string[]
---@param with_signature? boolean
---@return CommitLogEntry|nil, CommitOverview, string[]
function M.parse_show_combined(raw, with_signature)
  local overview_parser = require("neogit.buffers.commit_view.parsing")
  local n = #raw
  local idx = 1

  -- Skip optional annotated tag header lines (`tag <name>`, `Tagger:`, etc.) before `commit <full-oid>`
  while idx <= n and not raw[idx]:match("^commit %x%x%x%x%x%x%x+%s*$") do
    idx = idx + 1
  end
  if idx > n then
    return nil, { summary = "", files = {} }, {}
  end

  local line = raw[idx]
  local commit = {}
  local s1, star, s2
  s1, star, s2, commit.oid = line:match(commit_header_pat)
  if not commit.oid or commit.oid == "" then
    return nil, { summary = "", files = {} }, {}
  end

  idx = idx + 1
  local start_idx = #s1 + #s2 + #star
  local function lpeek()
    local l = raw[idx]
    if not l then
      return nil
    end
    return start_idx > 0 and l:sub(start_idx + 1) or l
  end

  -- Collect optional `--show-signature` output appearing between `commit <oid>` and standard commit headers
  local signature = {}
  if with_signature then
    while idx <= n do
      local l = lpeek()
      if not l or l:find("^%s*$") then
        break
      end
      local key = l:match("^(%w+):")
      if key and SIGNATURE_HEADER_SKIP[key] then
        break
      end
      signature[#signature + 1] = l
      idx = idx + 1
    end
  end

  -- Parse commit headers (`Merge:`, `Author:`, `AuthorDate:`, `Commit:`, `CommitDate:`)
  while idx <= n do
    local l = lpeek()
    if not l or l:find("^%s*$") or l == "---" then
      break
    end
    local w = l:match("^(%w+):")
    if w == "Merge" then
      commit.merge = l:match("Merge:%s*(%w+) (%w+)")
    elseif w == "Author" then
      commit.author_name, commit.author_email = l:match("Author:%s*(.+) <(.+)>")
    elseif w == "AuthorDate" then
      commit.author_date = l:match("AuthorDate:%s*(.+)")
    elseif w == "Commit" then
      commit.committer_name, commit.committer_email = l:match("Commit:%s*(.+) <(.+)>")
    elseif w == "CommitDate" then
      commit.committer_date = l:match("CommitDate:%s*(.+)")
    else
      -- Stop before non-header content (e.g. stat block on empty-message commits)
      break
    end
    idx = idx + 1
  end

  commit.description = {}
  commit.diffs = {}

  -- Consume blank line after headers
  if idx <= n and lpeek() == "" then
    idx = idx + 1
  end

  -- Parse indented commit message lines
  while idx <= n do
    local l = lpeek()
    if not l or not l:match("^    ") or vim.startswith(l, "diff") then
      break
    end
    commit.description[#commit.description + 1] = l:gsub("^%s*", "")
    idx = idx + 1
  end

  -- Skip separator line (`---` for normal `--stat --patch`, or blank line for merge/empty commits)
  while idx <= n do
    local l = lpeek()
    if l == "" or l == "---" then
      idx = idx + 1
    else
      break
    end
  end

  -- Collect `--stat` overview lines (indented by a single space) before `diff --git` / `diff --cc`
  local stat_lines = {}
  while idx <= n do
    local l = lpeek()
    if not l or l == "" or vim.startswith(l, "diff ") then
      break
    end
    stat_lines[#stat_lines + 1] = l
    idx = idx + 1
  end

  local overview
  if #stat_lines > 0 then
    -- `parse_commit_overview` expects raw[1] to be the `--oneline` header and parses 2..#raw-1 + summary raw[#raw]
    local wrapped = { commit.oid }
    for i = 1, #stat_lines do
      wrapped[i + 1] = stat_lines[i]
    end
    overview = overview_parser.parse_commit_overview(wrapped)
  else
    overview = { summary = "", files = {} }
  end

  -- Skip blank lines between stat block and patch diffs
  while idx <= n and lpeek() == "" do
    idx = idx + 1
  end

  -- Parse patch diff blocks
  local current_diff = {}
  local in_diff = false
  while idx <= n do
    local l = lpeek()
    if not l or vim.startswith(l, "diff ") then
      if in_diff then
        commit.diffs[#commit.diffs + 1] = git.diff.parse(current_diff, {})
        current_diff = {}
      end
      in_diff = true
    elseif l == "" then
      if in_diff then
        commit.diffs[#commit.diffs + 1] = git.diff.parse(current_diff, {})
        current_diff = {}
      end
      break
    end

    if l and in_diff then
      current_diff[#current_diff + 1] = l
    else
      break
    end
    idx = idx + 1
  end
  if in_diff and #current_diff > 0 then
    commit.diffs[#commit.diffs + 1] = git.diff.parse(current_diff, {})
  end

  return commit, overview, signature
end

local function make_commit(entry, graph)
  entry.graph = graph
  entry.description = { entry.subject, entry.body }

  if entry.rel_date then
    entry.rel_date, _ = entry.rel_date:gsub(" ago$", "")
  end

  return entry
end

---@param output table
---@param graph  table parsed ANSI graph table
---@return CommitLogEntry[]
local function parse_log(output, graph)
  local commits = {}

  if vim.tbl_isempty(graph) then
    for i = 1, #output do
      table.insert(commits, make_commit(output[i]))
    end
  else
    local total_commits = #output
    local current_commit = 0

    local commit_lookup = {}
    for i = 1, #output do
      commit_lookup[output[i]["oid"]] = output[i]
    end

    for i = 1, #graph do
      if current_commit == total_commits then
        break
      end

      local oid = graph[i][1].oid
      if oid then
        local commit = commit_lookup[oid]
        if commit then
          table.insert(commits, make_commit(commit, graph[i]))
          current_commit = current_commit + 1
        else
          table.insert(commits, { graph = graph[i] })
        end
      else
        table.insert(commits, { graph = graph[i] })
      end
    end
  end

  return commits
end

--- Ensure a max is passed to the list function to prevent accidentally getting thousands of results.
---@param options table
---@return table
local function ensure_max(options)
  if
    not vim.tbl_contains(options, function(item)
      return item:match("%-%-max%-count=%d+")
    end, { predicate = true })
  then
    table.insert(options, "--max-count=256")
  end

  return options
end

--- Checks to see if `--max-count` exceeds 256
---@param options table Arguments
---@return boolean Exceeds 256 or not
local function exceeds_max_default(options)
  for _, v in ipairs(options) do
    local count = tonumber(v:match("%-%-max%-count=(%d+)"))
    if count ~= nil and count > 256 then
      return true
    end
  end
  return false
end

--- Ensure a max is passed to the list function to prevent accidentally getting thousands of results.
---@param options table
---@return table, boolean
local function show_signature(options)
  local show_signature = false
  if vim.tbl_contains(options, "--show-signature") then
    -- Do not show signature when count > 256
    if not exceeds_max_default(options) then
      show_signature = true
    end

    util.remove_item_from_table(options, "--show-signature")
  end

  return options, show_signature
end

--- When no order is specified, and a graph is built, --topo-order needs to be used to match the default graph ordering.
--- @param options table
--- @param graph table|nil
--- @return table, string|nil
local function determine_order(options, graph)
  if
    graph
    and not vim.tbl_contains(options, "--date-order")
    and not vim.tbl_contains(options, "--author-date-order")
    and not vim.tbl_contains(options, "--topo-order")
  then
    table.insert(options, "--topo-order")
  end

  return options
end

--- Specifies date format when not using relative dates
--- @param options table
--- @return table, string|nil
local function set_date_format(options)
  if config.values.log_date_format ~= nil then
    table.insert(options, "--date=format:" .. config.values.log_date_format)
  end

  return options
end

local function parse_ansi_graph_output(stdout, color)
  local ansi = require("neogit.lib.ansi")
  local recolor = not color
  local out = {}
  local n = 0
  for i = 1, #stdout do
    local line = util.trim(stdout[i])
    if line ~= "" then
      local parsed = ansi.parse(line, { recolor = recolor })
      if parsed then
        n = n + 1
        out[n] = parsed
      end
    end
  end
  return out
end

---@param options table|nil
---@param files? table
---@param color? boolean
---@return table
M.graph = util.memoize(function(options, files, color)
  options = ensure_max(vim.deepcopy(options or {}))
  files = files or {}

  local result = git.cli.log
    .format("%x1E%H%x00").graph.color
    .arg_list(options)
    .files(unpack(files))
    .call({ ignore_error = true, hidden = true, remove_ansi = false }).stdout

  return parse_ansi_graph_output(result, color)
end)

-- Ordered positional fields avoid repeating 21 field names per commit in git stdout and
-- allow linear decoding without regex gmatch over key-value pairs.
local BASE_FIELD_NAMES = {
  "oid",
  "abbreviated_commit",
  "tree",
  "abbreviated_tree",
  "parent",
  "abbreviated_parent",
  "ref_name",
  "encoding",
  "subject",
  "sanitized_subject_line",
  "body",
  "commit_notes",
  "author_name",
  "author_email",
  "author_date",
  "committer_name",
  "committer_email",
  "committer_date",
  "rel_date",
  "log_date",
  "unix_date",
}

local SIG_FIELD_NAMES = vim.list_extend(vim.deepcopy(BASE_FIELD_NAMES), {
  "signer",
  "signer_key",
  "verification_flag",
})

local BASE_FORMAT = table.concat({
  "%H", "%h", "%T", "%t", "%P", "%p", "%D", "%e", "%s", "%f", "%b", "%N",
  "%aN", "%aE", "%aD", "%cN", "%cE", "%cD", "%cr", "%cd", "%ct",
}, "%x1F") .. "%x1E"

local SIG_FORMAT = BASE_FORMAT:sub(1, -5) .. "%x1F%GS%x1F%GK%x1F%G?%x1E"

local function decode_positional_log(res, with_sig)
  local raw = res.stdout_raw
  if raw == nil then
    if not res.stdout or not res.stdout[1] then
      return {}
    end
    raw = table.concat(res.stdout, "")
  elseif raw == "" then
    return {}
  end

  -- Match existing record.decode behavior (strip line endings between records; keep body cleanly)
  local field_names = with_sig and SIG_FIELD_NAMES or BASE_FIELD_NAMES
  local nfields = #field_names
  local commits = {}
  local cidx = 0
  local pos = 1
  local len = #raw
  local find = string.find
  local sub = string.sub

  while pos <= len do
    local rec_end = find(raw, "\30", pos, true)
    local rec_last = rec_end and (rec_end - 1) or len
    -- Skip leading newlines/CR between git records
    while pos <= rec_last do
      local b = raw:byte(pos)
      if b == 10 or b == 13 then
        pos = pos + 1
      else
        break
      end
    end

    if pos <= rec_last then
      local entry = {}
      local fpos = pos
      for fi = 1, nfields do
        local fsep = find(raw, "\31", fpos, true)
        local val
        if fsep and fsep <= rec_last then
          val = sub(raw, fpos, fsep - 1)
          fpos = fsep + 1
        elseif fpos <= rec_last then
          val = sub(raw, fpos, rec_last)
          fpos = rec_last + 1
        else
          val = ""
        end
        -- Preserve record.decode semantics for multiline body/notes (newlines collapsed as in record.decode)
        if val:find("\n", 1, true) then
          val = val:gsub("\r?\n", "")
        end
        entry[field_names[fi]] = val
      end
      if entry.oid and entry.oid ~= "" then
        cidx = cidx + 1
        commits[cidx] = entry
      end
    end

    if not rec_end then
      break
    end
    pos = rec_end + 1
  end

  return commits
end

local log_list_cache = {}
local LOG_CACHE_MAX_AGE_MS = 30000

local MUTABLE_PSEUDOREFS = {
  "ORIG_HEAD",
  "FETCH_HEAD",
  "MERGE_HEAD",
  "CHERRY_PICK_HEAD",
  "REVERT_HEAD",
  "BISECT_HEAD",
}

local function has_uncacheable_log_flag(options)
  for i = 1, #options do
    local o = options[i]
    if type(o) == "string" then
      if
        o == "-g"
        or o == "--walk-reflogs"
        or o:find("@{", 1, true)
        or o:sub(1, 7) == "--since"
        or o:sub(1, 7) == "--after"
        or o:sub(1, 7) == "--until"
        or o:sub(1, 8) == "--before"
      then
        return true
      end
      for j = 1, #MUTABLE_PSEUDOREFS do
        if o:find(MUTABLE_PSEUDOREFS[j], 1, true) then
          return true
        end
      end
    end
  end
  return false
end

local function clone_commit_list(list)
  local out = {}
  for i = 1, #list do
    local src = list[i]
    local copy = {}
    for k, v in pairs(src) do
      copy[k] = v
    end
    out[i] = copy
  end
  return out
end

---@param options? string[]
---@param graph? table
---@param files? table
---@param hidden? boolean Hide from git history
---@param graph_color? boolean Render ascii graph in color
---@return CommitLogEntry[]
function M.list(options, graph, files, hidden, graph_color)
  files = files or {}

  local opts = vim.deepcopy(options or {})
  local signature = false

  opts = ensure_max(opts)
  opts = determine_order(opts, graph)
  opts, signature = show_signature(opts)
  opts = set_date_format(opts)

  local graph_style = config.values.graph_style
  local date_fmt = config.values.log_date_format
  local git_dir = git.repo.git_dir
  local wt_git_dir = git.repo.worktree_git_dir
  local wt_root = git.repo.worktree_root

  local can_cache = git_dir ~= "" and not has_uncacheable_log_flag(opts)
  local refs_fp = can_cache and fs_fast.refs_fingerprint(git_dir, wt_git_dir, wt_root) or nil
  local cache_key
  if refs_fp then
    cache_key = table.concat({
      wt_root,
      table.concat(opts, "\0"),
      graph and "1" or "0",
      table.concat(files, "\0"),
      graph_color and "1" or "0",
      graph_style or "",
      date_fmt or "",
      signature and "1" or "0",
    }, "\1")

    local cached = log_list_cache[cache_key]
    if cached and cached.refs_fp == refs_fp then
      local age = vim.uv.now() - cached.ts
      if age < LOG_CACHE_MAX_AGE_MS then
        return clone_commit_list(cached.result)
      end
    end
  end

  local log_res
  local graph_res
  local need_ascii_graph = graph and graph_style == "ascii"

  if need_ascii_graph then
    -- Run metadata log and ASCII color graph IN PARALLEL instead of sequentially!
    local graph_opts = vim.deepcopy(opts)
    util.remove_item_from_table(graph_opts, "--show-signature")

    local ok_par = pcall(function()
      a.wrap(function(cb)
        local par_task = a.util.run_all({
          function()
            log_res = git.cli.log
              .format(signature and SIG_FORMAT or BASE_FORMAT)
              .args("--no-patch")
              .arg_list(opts)
              .files(unpack(files))
              .call { hidden = hidden, ignore_error = hidden, trim = false, remove_ansi = false }
          end,
          function()
            graph_res = git.cli.log
              .format("%x1E%H%x00").graph.color
              .arg_list(graph_opts)
              .files(unpack(files))
              .call { ignore_error = true, hidden = true, remove_ansi = false }
          end,
        }, cb)
        return function()
          par_task:cancel()
        end
      end, 1)()
    end)

    if not ok_par or not log_res or not graph_res then
      if not log_res then
        log_res = git.cli.log
          .format(signature and SIG_FORMAT or BASE_FORMAT)
          .args("--no-patch")
          .arg_list(opts)
          .files(unpack(files))
          .call { hidden = hidden, ignore_error = hidden, trim = false, remove_ansi = false }
      end
      if not graph_res then
        graph_res = git.cli.log
          .format("%x1E%H%x00").graph.color
          .arg_list(graph_opts)
          .files(unpack(files))
          .call { ignore_error = true, hidden = true, remove_ansi = false }
      end
    end
  else
    log_res = git.cli.log
      .format(signature and SIG_FORMAT or BASE_FORMAT)
      .args("--no-patch")
      .arg_list(opts)
      .files(unpack(files))
      .call { hidden = hidden, ignore_error = hidden, trim = false, remove_ansi = false }
  end

  local commits = decode_positional_log(log_res, signature) ---@type CommitLogEntry[]
  if #commits == 0 then
    return {}
  end

  local graph_output
  if graph then
    if graph_style == "unicode" then
      graph_output = require("neogit.lib.graph.unicode").build(commits)
    elseif graph_style == "kitty" then
      graph_output = require("neogit.lib.graph.kitty").build(commits, graph_color)
    elseif graph_style == "ascii" then
      graph_output = parse_ansi_graph_output((graph_res and graph_res.stdout) or {}, graph_color)
    end
  else
    graph_output = {}
  end

  local parsed = parse_log(commits, graph_output)

  if cache_key and refs_fp then
    -- Keep cache bounded
    if vim.tbl_count(log_list_cache) > 32 then
      log_list_cache = {}
    end
    log_list_cache[cache_key] = {
      refs_fp = refs_fp,
      ts = vim.uv.now(),
      result = clone_commit_list(parsed),
    }
  end

  return parsed
end

---Determines if commit a is an ancestor of commit b
---@param ancestor string commit hash
---@param descendant string commit hash
---@return boolean
function M.is_ancestor(ancestor, descendant)
  return git.cli["merge-base"].is_ancestor
    .args(ancestor, descendant)
    .call({ ignore_error = true, hidden = true })
    :success()
end

---Finds parent commit of a commit. If no parent exists, will return nil
---@param commit string
---@return string|nil
function M.parent(commit)
  return vim.split(
    git.cli["rev-list"].max_count(1).parents.args(commit).call({ hidden = true }).stdout[1],
    " "
  )[2]
end

function M.register(meta)
  meta.update_recent = function(repo_state, _, ctx)
    local count = config.values.status.recent_commit_count
    local order = state.get({ "NeogitMarginPopup", "-order" }, config.values.commit_order)
    local is_shortstat = state.get({ "margin", "shortstat" }, false)
    local date_fmt = config.values.log_date_format

    if ctx and ctx.refs_unchanged then
      local snap = ctx.get_status_snapshot()
      local status = snap and snap.branch or nil
      local prev = ctx.prev_cache
      if
        status
        and ctx.history_unchanged(status)
        and prev.recent_count == count
        and prev.recent_order == order
        and prev.recent_shortstat == is_shortstat
        and prev.recent_date_fmt == date_fmt
        and (vim.uv.now() - (prev.timestamp_ms or 0)) < LOG_CACHE_MAX_AGE_MS
      then
        ctx._recent_reused = true
        return
      end
    end

    repo_state.recent = { items = {} }

    if count > 0 then
      local list
      if ctx and ctx.get_recent_commits then
        list = ctx.get_recent_commits()
      else
        local args = { "--max-count=" .. tostring(count) }
        if order and order ~= "" then
          table.insert(args, "--" .. order .. "-order")
        end
        list = M.list(args, nil, {}, true)
      end

      local remotes = ctx and ctx.get_remotes() or git.remote.list()
      repo_state.recent.items = util.filter_map(list, function(c)
        return M.present_commit(c, remotes)
      end)
    end
  end
end

---@param from string
---@param to string
function M.update_ref(from, to)
  git.cli["update-ref"].message(string.format("reset: moving to %s", to)).args(from, to).call()
end

function M.message(commit)
  return git.cli.log.max_count(1).format("%s").args(commit).call({ hidden = true }).stdout[1]
end

function M.full_message(commit)
  return git.cli.log.max_count(1).format("%B").args(commit).call({ hidden = true, trim = false }).stdout
end

---@class CommitItem
---@field name string
---@field oid string
---@field decoration CommitBranchInfo
---@field commit CommitLogEntry[]

---@param commit CommitLogEntry
---@param remotes? string[]
---@return nil|CommitItem
function M.present_commit(commit, remotes)
  if not commit.oid then
    return
  end

  local is_shortstat = state.get({ "margin", "shortstat" }, false)
  local shortstat
  if is_shortstat then
    shortstat = git.cli.show.format("").shortstat.args(commit.oid).call().stdout[1]
  end

  return {
    name = string.format("%s %s", commit.abbreviated_commit, commit.subject or "<empty>"),
    decoration = M.branch_info(commit.ref_name, remotes or git.remote.list()),
    oid = commit.oid,
    commit = commit,
    shortstat = shortstat,
  }
end

--- Runs `git verify-commit`
---@param commit string Hash of commit
---@return string[] The stderr output of the command
function M.verify_commit(commit)
  return git.cli["verify-commit"].args(commit).call({ hidden = true, ignore_error = true }).stderr
end

---@class CommitBranchInfo
---@field head string? The name of the local branch, which is currently checked out (if any)
---@field locals table<string,boolean> Set of local branch names
---@field remotes table<string, string[]> table<string, string[]> Mapping from (local) branch names to list of remotes where this branch is present
---@field tags string[] List of tags placed on this commit

---Parse information of branches, tags and remotes from a given commit's ref output
---@param ref string comma separated list of branches, tags and remotes, e.g.:
---   * "origin/main, main, origin/HEAD, tag: 1.2.3, fork/develop"
---   * "HEAD -> main, origin/main, origin/HEAD, tag: 1.2.3, fork/develop"
---@param remotes string[] list of remote names, e.g. by calling `require("neogit.lib.git").remote.list()`
---@return CommitBranchInfo
M.branch_info = util.memoize(function(ref, remotes)
  local parts = vim.split(ref, ", ")
  local result = {
    head = nil,
    locals = {},
    remotes = {},
    tags = {},
  }

  for _, name in pairs(parts) do
    local skip = false
    if name:match("^tag: .*") ~= nil then
      local tag = name:gsub("tag: ", "")
      table.insert(result.tags, tag)
      skip = true
    end

    if name:match("HEAD %-> ") then
      name = name:gsub("HEAD %-> ", "")
      result.head = name
    end

    local remote = nil
    for _, r in ipairs(remotes) do
      if not skip then
        if name:match("^" .. r .. "/") then
          name = name:gsub("^" .. r .. "/", "")
          if name == "HEAD" then
            skip = true
          else
            remote = r
          end
        end
      end
    end

    if not skip then
      if remote ~= nil then
        if result.remotes[name] == nil then
          result.remotes[name] = {}
        end
        table.insert(result.remotes[name], remote)
      else
        if name == "HEAD" then
          result.locals["@"] = true
        elseif name ~= "" then
          result.locals[name] = true
        end
      end
    end
  end

  return result
end)

function M.log_message(skip)
  return git.cli.log
    .format("%B")
    .max_count(1)
    .args("--no-merges", "--skip=" .. tostring(skip))
    .call({ ignore_error = true }).stdout
end

local abbrev_size_memo = util.memoize(function()
  local commits = M.list({ "HEAD", "--max-count=1" }, nil, {}, true)
  if vim.tbl_isempty(commits) then
    return 7
  else
    return string.len(commits[1].abbreviated_commit)
  end
end, { timeout = math.huge })

function M.abbreviated_size()
  local abbrev = git.repo.state.head and git.repo.state.head.abbrev
  if abbrev and abbrev ~= "" and abbrev ~= "(initial)" then
    return #abbrev
  end
  return abbrev_size_memo()
end

function M.decorate(oid)
  local result = git.cli.log.format("%D").max_count(1).args(oid).call().stdout

  if result[1] == nil then
    return oid
  else
    local decorated_ref = vim.split(result[1], ",")[1]
    if decorated_ref:match("%->") or decorated_ref:match("tag: ") then
      return oid
    else
      return decorated_ref
    end
  end
end

return M
