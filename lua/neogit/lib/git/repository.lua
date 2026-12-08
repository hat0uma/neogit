local a = require("neogit.lib.async")
local logger = require("neogit.logger")
local Path = require("neogit.lib.path")
local git = require("neogit.lib.git")
local ItemFilter = require("neogit.lib.item_filter")
local util = require("neogit.lib.util")
local fs_fast = require("neogit.lib.git.fs_fast")
local config = require("neogit.config")
local neogit_state = require("neogit.lib.state")

local modules = {
  "status",
  "branch",
  "stash",
  "pull",
  "push",
  "log",
  "rebase",
  "sequencer",
  "merge",
  "bisect",
  "tag",
  "hooks",
}

---@class NeogitRepoState
---@field git_path          fun(self, ...): NeogitPath
---@field worktree_git_path fun(self, ...): NeogitPath
---@field refresh           fun(self, table)
---@field worktree_root     string Absolute path to the root of the current worktree
---@field worktree_git_dir  string Absolute path to the .git/ dir of the current worktree
---@field git_dir           string Absolute path of the .git/ dir for the repository
---@field head              NeogitRepoHead
---@field upstream          NeogitRepoRemote
---@field pushRemote        NeogitRepoRemote
---@field untracked         NeogitRepoIndex
---@field unstaged          NeogitRepoIndex
---@field staged            NeogitRepoIndex
---@field stashes           NeogitRepoStash
---@field recent            NeogitRepoRecent
---@field sequencer         NeogitRepoSequencer
---@field rebase            NeogitRepoRebase
---@field merge             NeogitRepoMerge
---@field bisect            NeogitRepoBisect
---@field hooks             string[]
---
---@class NeogitRepoHead
---@field branch         string|nil
---@field oid            string|nil
---@field abbrev         string|nil
---@field detached       boolean
---@field commit_message string|nil
---@field tag            NeogitRepoHeadTag
---
---@class NeogitRepoHeadTag
---@field name           string|nil
---@field oid            string|nil
---@field distance       number|nil
---
---@class NeogitRepoRemote
---@field branch         string|nil
---@field commit_message string|nil
---@field remote         string|nil
---@field ref            string|nil
---@field abbrev         string|nil
---@field oid            string|nil
---@field unmerged       NeogitRepoIndex
---@field unpulled       NeogitRepoIndex
---
---@class NeogitRepoIndex
---@field items          StatusItem[]
---
---@class NeogitRepoStash
---@field items          StashItem[]
---
---@class NeogitRepoRecent
---@field items          CommitItem[]
---
---@class NeogitRepoSequencer
---@field items          SequencerItem[]
---@field head           string|nil
---@field head_oid       string|nil
---@field status         SequencerStatus
---
---@class NeogitRepoRebase
---@field items          RebaseItem[]
---@field onto           RebaseOnto
---@field head           string|nil
---@field head_oid       string|nil
---@field current        integer|nil
---@field status         RebaseStatus
---
---@class NeogitRepoMerge
---@field items          MergeItem[]
---@field head           string|nil
---@field msg            string
---@field branch         string|nil
---
---@class NeogitRepoBisect
---@field items          BisectItem[]
---@field finished       boolean
---@field current        CommitLogEntry

---@return NeogitRepoState
local function empty_state()
  return {
    worktree_root = "",
    worktree_git_dir = "",
    git_dir = "",
    head = {
      branch = nil,
      detached = false,
      commit_message = nil,
      abbrev = nil,
      oid = nil,
      tag = {
        name = nil,
        oid = nil,
        distance = nil,
      },
    },
    upstream = {
      branch = nil,
      commit_message = nil,
      abbrev = nil,
      remote = nil,
      ref = nil,
      oid = nil,
      unmerged = { items = {} },
      unpulled = { items = {} },
    },
    pushRemote = {
      branch = nil,
      commit_message = nil,
      abbrev = nil,
      remote = nil,
      ref = nil,
      oid = nil,
      unmerged = { items = {} },
      unpulled = { items = {} },
    },
    untracked = { items = {} },
    unstaged = { items = {} },
    staged = { items = {} },
    stashes = { items = {} },
    recent = { items = {} },
    rebase = {
      items = {},
      onto = {},
      head = nil,
      current = nil,
    },
    sequencer = {
      items = {},
      head = nil,
      head_oid = nil,
      revert = false,
      cherry_pick = false,
    },
    merge = {
      items = {},
      head = nil,
      msg = "",
      branch = nil,
    },
    bisect = {
      items = {},
      finished = false,
      current = {},
    },
    refs = {},
  }
end

---@class NeogitRepo
---@field lib               table
---@field state             NeogitRepoState
---@field worktree_root     string Project root, or  worktree
---@field worktree_git_dir  string Dir to watch for changes in worktree
---@field git_dir           string '.git/' directory for repo
---@field _refresh_task     NeogitTask|nil  Active refresh task (cancellable).
---@field tmp_state         table
---@field refresh_callbacks function[]
local Repo = {}
Repo.__index = Repo

local instances = {}
local lastDir = vim.uv.cwd()

---@param dir? string
---@param opts? { skip_refresh?: boolean }
---@return NeogitRepo
function Repo.instance(dir, opts)
  if dir and dir ~= lastDir then
    lastDir = dir
  end

  assert(lastDir, "No last dir")
  local cwd = vim.fs.normalize(lastDir)
  if not instances[cwd] then
    logger.debug("[REPO]: Registered Repository for: " .. cwd)
    instances[cwd] = Repo.new(cwd)
    if not (opts and opts.skip_refresh) then
      instances[cwd]:dispatch_refresh()
    end
  end

  return instances[cwd]
end

-- Use Repo.instance when calling directly to ensure it's registered
---@param dir string
---@return NeogitRepo
function Repo.new(dir)
  logger.debug("[REPO]: Initializing Repository")

  local discovered = fs_fast.discover(dir, config.get_git_executable())

  local instance = {
    lib = {},
    _modules_loaded = false,
    state = empty_state(),
    worktree_root = discovered.worktree_root,
    worktree_git_dir = discovered.worktree_git_dir,
    git_dir = discovered.git_dir,
    refresh_callbacks = {},
    _refresh_task = nil,
    _meta_cache = nil,
    tmp_state = util.weak_table("v"),
  }

  instance.state.worktree_root = instance.worktree_root
  instance.state.worktree_git_dir = instance.worktree_git_dir
  instance.state.git_dir = instance.git_dir

  setmetatable(instance, Repo)

  return instance
end

function Repo:_ensure_modules()
  if self._modules_loaded then
    return
  end
  self._modules_loaded = true
  for _, m in ipairs(modules) do
    require("neogit.lib.git." .. m).register(self.lib)
  end
end

function Repo:reset()
  self.state = empty_state()
  self.state.worktree_root = self.worktree_root
  self.state.worktree_git_dir = self.worktree_git_dir
  self.state.git_dir = self.git_dir
  self._meta_cache = nil
  local git_config = package.loaded["neogit.lib.git.config"]
  if git_config and git_config.invalidate then
    git_config.invalidate()
  end
  local cv = package.loaded["neogit.buffers.commit_view"]
  if cv and cv.invalidate_cache then
    cv.invalidate_cache()
  end
end

---@return NeogitPath
function Repo:worktree_git_path(...)
  return Path:new(self.worktree_git_dir):joinpath(...)
end

---@return NeogitPath
function Repo:git_path(...)
  return Path:new(self.git_dir):joinpath(...)
end

---@param raw string
---@return { branch: table, entries: table[] }
local function parse_porcelain_v2_z(raw)
  local branch = { detached = false }
  local entries = {}
  if not raw or raw == "" then
    return { branch = branch, entries = entries }
  end

  local len = #raw
  local pos = 1
  while pos <= len do
    local nul = raw:find("\0", pos, true)
    local token
    if nul then
      token = raw:sub(pos, nul - 1)
      pos = nul + 1
    else
      token = raw:sub(pos)
      pos = len + 1
    end

    if token ~= "" then
      local prefix = token:sub(1, 2)
      if prefix == "# " then
        local key, value = token:match("^# branch%.([^%s]+) (.*)$")
        if key then
          branch[key] = value
          if key == "ab" then
            local ahead, behind = value:match("^%+(%d+) %-(%d+)$")
            if ahead then
              branch.ahead = tonumber(ahead)
              branch.behind = tonumber(behind)
            end
          end
        end
      elseif prefix == "2 " then
        -- Rename/copy record: orig_path is the NEXT NUL-separated token
        local orig_nul = raw:find("\0", pos, true)
        local orig_name
        if orig_nul then
          orig_name = raw:sub(pos, orig_nul - 1)
          pos = orig_nul + 1
        else
          orig_name = raw:sub(pos)
          pos = len + 1
        end
        entries[#entries + 1] = { raw = token, orig_name = orig_name }
      else
        entries[#entries + 1] = { raw = token }
      end
    end
  end

  branch.detached = (branch.head == "(detached)")
  return { branch = branch, entries = entries }
end

---@param fn fun(): any
---@param cancel_hooks function[]
---@return fun(): any
local function make_shared_async(fn, cancel_hooks)
  local started = false
  local finished = false
  local ok_val = false
  local result_val = nil
  local waiters = {}
  local sub_task = nil

  return function()
    if finished then
      if ok_val then
        return result_val
      end
      error(result_val)
    end

    if not started then
      started = true
      sub_task = a.run(fn)
      cancel_hooks[#cancel_hooks + 1] = function()
        if sub_task then
          sub_task:cancel()
        end
      end
      sub_task:on_complete(function(cancelled, ok, res)
        finished = true
        ok_val = ok and not cancelled
        result_val = res
        local list = waiters
        waiters = {}
        for _, cb in ipairs(list) do
          cb(ok_val, result_val)
        end
      end)
    end

    local ok, val = a.wrap(function(cb)
      if finished then
        cb(ok_val, result_val)
      else
        waiters[#waiters + 1] = cb
      end
    end, 1)()

    if ok then
      return val
    end
    error(val)
  end
end

function Repo:_create_refresh_ctx()
  local prev = self._meta_cache
  local is_reftable = fs_fast.is_reftable(self.git_dir)
  local refs_fp = fs_fast.refs_fingerprint(self.git_dir, self.worktree_git_dir, self.worktree_root)
  local stash_fp = fs_fast.stash_fingerprint(self.git_dir)
  local config_fp = fs_fast.config_fingerprint(self.git_dir)
  local cancel_hooks = {}

  local ctx = {
    prev_cache = prev,
    refs_fp = refs_fp,
    stash_fp = stash_fp,
    config_fp = config_fp,
    refs_unchanged = (refs_fp ~= nil and prev ~= nil and prev.refs_fp == refs_fp),
    stash_unchanged = (not is_reftable and prev ~= nil and prev.stash_fp == stash_fp),
    _cancel_hooks = cancel_hooks,
  }

  function ctx.cancel()
    for _, hook in ipairs(cancel_hooks) do
      pcall(hook)
    end
  end

  ctx.get_status_snapshot = make_shared_async(function()
    local res = git.cli.status.null_separated.porcelain(2).branch.call {
      hidden = true,
      ignore_error = true,
      remove_ansi = false,
      trim = false,
    }
    if not res or res.code ~= 0 then
      ctx.status_failed = true
      return nil
    end
    local snap
    if res.stdout_raw ~= nil then
      snap = parse_porcelain_v2_z(res.stdout_raw)
    else
      -- Fallback if stdout_raw unavailable (e.g. mocked/jobstart path)
      local joined = table.concat(res.stdout or {}, "\0")
      snap = parse_porcelain_v2_z(joined)
    end
    ctx._status_branch = snap.branch
    return snap
  end, cancel_hooks)

  ctx.get_local_config = make_shared_async(function()
    if prev and not prev.has_external_config and prev.config_fp == config_fp and prev.local_config then
      ctx._local_config = prev.local_config
      return prev.local_config
    end

    local parsed = fs_fast.read_local_config(self.git_dir)
    if parsed then
      ctx._local_config = parsed
      return parsed
    end

    -- Includes, worktreeConfig, or legacy config syntax present: mark external so neither
    -- local_config nor history_unchanged is cached indefinitely against only .git/config.
    ctx.has_external_config = true
    local res = git.cli.config.list.show_scope.null.includes.call {
      hidden = true,
      ignore_error = true,
      remove_ansi = false,
      trim = false,
    }
    local raw = (res and res.stdout_raw) or ""
    local remotes = {}
    local seen_remote = {}
    local branch_push_remote = {}
    local branch_remote = {}

    local pos = 1
    local len = #raw
    while pos <= len do
      local s_end = raw:find("\0", pos, true)
      if not s_end then
        break
      end
      local kv_end = raw:find("\0", s_end + 1, true)
      if not kv_end then
        break
      end
      local kv = raw:sub(s_end + 1, kv_end - 1)
      local nl = kv:find("\n", 1, true)
      if nl then
        local key = kv:sub(1, nl - 1)
        local val = kv:sub(nl + 1)
        local rname = key:match("^remote%.(.+)%.url$") or key:match("^remote%.(.+)%.fetch$")
        if rname and not seen_remote[rname] then
          seen_remote[rname] = true
          remotes[#remotes + 1] = rname
        end
        local bpr = key:match("^branch%.(.+)%.pushremote$")
        if bpr then
          branch_push_remote[bpr] = val
        end
        local br = key:match("^branch%.(.+)%.remote$")
        if br then
          branch_remote[br] = val
        end
      end
      pos = kv_end + 1
    end

    local lcfg = {
      remotes = remotes,
      branch_push_remote = branch_push_remote,
      branch_remote = branch_remote,
    }
    ctx._local_config = lcfg
    return lcfg
  end, cancel_hooks)

  ctx.get_remotes = function()
    local lcfg = ctx.get_local_config()
    if lcfg and not ctx.has_external_config and lcfg.remotes then
      return lcfg.remotes
    end
    return git.remote.list()
  end

  ctx.get_push_remote_ref = function(branch)
    if not branch or branch == "(detached)" then
      return nil
    end
    local lcfg = ctx.get_local_config()
    local pr = lcfg and lcfg.branch_push_remote and lcfg.branch_push_remote[branch]
    if pr and pr ~= "" then
      return string.format("%s/%s", pr, branch)
    end
    return nil
  end

  ctx.get_recent_commits = make_shared_async(function()
    local count = config.values.status.recent_commit_count
    if count <= 0 then
      return {}
    end
    local order = neogit_state.get({ "NeogitMarginPopup", "-order" }, config.values.commit_order)
    local args = { "--max-count=" .. tostring(count) }
    if order and order ~= "" then
      table.insert(args, "--" .. order .. "-order")
    end
    -- Status UI never renders graph for recent commits; pass graph=nil to skip the extra git log --graph process.
    return git.log.list(args, nil, {}, true)
  end, cancel_hooks)

  ---Check if branch/history/upstream state is provably identical to the last completed refresh.
  ---@param status_branch table
  ---@return boolean
  function ctx.history_unchanged(status_branch)
    if not status_branch or not ctx.refs_unchanged or not prev or prev.has_external_config then
      return false
    end
    if prev.head_oid ~= status_branch.oid
      or prev.head_branch ~= status_branch.head
      or prev.upstream_ref ~= status_branch.upstream
      or prev.ab ~= status_branch.ab
      or prev.config_fp ~= config_fp
    then
      return false
    end
    -- Also compare upstream / pushRemote ref OIDs directly (guards against low-res mtime FS rewrites)
    if status_branch.upstream then
      local up_oid = fs_fast.read_ref_oid(self.git_dir, "refs/remotes/" .. status_branch.upstream)
        or fs_fast.read_ref_oid(self.git_dir, "refs/heads/" .. status_branch.upstream)
      if up_oid ~= prev.upstream_oid then
        return false
      end
    end
    if prev.push_remote_ref then
      local pr_oid = fs_fast.read_ref_oid(self.git_dir, "refs/remotes/" .. prev.push_remote_ref)
      if pr_oid ~= prev.push_remote_oid then
        return false
      end
    end
    return true
  end

  ---When HEAD is ahead of upstream by A linear non-merge commits (behind == 0) and A < #recent,
  ---derive both upstream tip commit and exact unmerged list directly from `recent` + `.git/refs`
  ---without spawning `git log @{upstream}..` or `git log -1 <upstream>`.
  ---@param status table
  ---@param remote string|nil
  ---@param branch string|nil
  ---@return CommitLogEntry|nil upstream_commit, CommitLogEntry[]|nil unmerged_commits
  function ctx.resolve_linear_upstream(status, remote, branch)
    if not status or status.behind ~= 0 or not status.ahead or status.ahead <= 0 then
      return nil, nil
    end
    if config.values.status.recent_commit_count <= status.ahead then
      return nil, nil
    end

    local full_ref
    if remote == "." and branch then
      full_ref = "refs/heads/" .. branch
    elseif status.upstream then
      full_ref = "refs/remotes/" .. status.upstream
    end
    if not full_ref then
      return nil, nil
    end

    local up_oid = fs_fast.read_ref_oid(self.git_dir, full_ref)
    if not up_oid then
      return nil, nil
    end

    local recent = ctx.get_recent_commits()
    if not recent or #recent < status.ahead + 1 then
      return nil, nil
    end
    if recent[1].oid ~= status.oid then
      return nil, nil
    end

    -- Verify strict single-parent linear chain of length `status.ahead` ending at `up_oid`
    local unmerged = {}
    local cur_oid = status.oid
    for i = 1, status.ahead do
      local c = recent[i]
      if not c or c.oid ~= cur_oid then
        return nil, nil
      end
      local parent = c.parent or ""
      if parent == "" or parent:find(" ", 1, true) then
        -- Merge commit or root: fall back to git log
        return nil, nil
      end
      unmerged[i] = c
      cur_oid = parent
    end

    local tip = recent[status.ahead + 1]
    if cur_oid ~= up_oid or not tip or tip.oid ~= up_oid then
      return nil, nil
    end

    return tip, unmerged
  end

  return ctx
end

local PRIORITY_TASKS = {
  "update_status",
  "update_recent",
  "update_tags",
  "update_branch_information",
  "update_unpulled",
  "update_unmerged",
}

function Repo:tasks(filter, state, ctx)
  self:_ensure_modules()

  local tasks = {}
  local added = {}

  for _, name in ipairs(PRIORITY_TASKS) do
    local fn = self.lib[name]
    if fn then
      added[name] = true
      table.insert(tasks, function()
        local start = vim.uv.now()
        local ok, err = pcall(fn, state, filter, ctx)
        if not ok then
          ctx.had_error = true
          logger.error(("[REPO]: Failed refreshing %s: %s"):format(name, tostring(err)))
        else
          logger.debug(("[REPO]: Refreshed %s in %d ms"):format(name, vim.uv.now() - start))
        end
      end)
    end
  end

  for name, fn in pairs(self.lib) do
    if not added[name] then
      table.insert(tasks, function()
        local start = vim.uv.now()
        local ok, err = pcall(fn, state, filter, ctx)
        if not ok then
          ctx.had_error = true
          logger.error(("[REPO]: Failed refreshing %s: %s"):format(name, tostring(err)))
        else
          logger.debug(("[REPO]: Refreshed %s in %d ms"):format(name, vim.uv.now() - start))
        end
      end)
    end
  end

  return tasks
end

function Repo:register_callback(source, fn)
  logger.debug("[REPO] Callback registered from " .. source)
  self.refresh_callbacks[source] = fn
end

function Repo:run_callbacks(id)
  for source, fn in pairs(self.refresh_callbacks) do
    logger.debug("[REPO]: (" .. id .. ") Running callback for " .. source)
    fn()
  end

  self.refresh_callbacks = {}
end

local DEFAULT_FILTER = ItemFilter.create { "*:*" }

local function timestamp()
  vim.uv.update_time()
  return vim.uv.now()
end

function Repo:current_state(id)
  if not self.tmp_state[id] then
    self.tmp_state[id] = vim.deepcopy(self.state)
  end
  return self.tmp_state[id]
end

function Repo:set_state(id)
  self.state = self:current_state(id)
end

---@return boolean
function Repo:is_refreshing()
  return self._refresh_task ~= nil and not self._refresh_task:done()
end

function Repo:refresh(opts)
  if self.worktree_root == "" then
    logger.debug("[REPO] No git root found - skipping refresh")
    return
  end

  opts = opts or {}

  local start = timestamp()

  if opts.callback then
    self:register_callback(opts.source, opts.callback)
  end

  -- Cancel any in-flight refresh.  This propagates to per-module sub-tasks
  -- which in turn kill the underlying git subprocesses (see Process:stop).
  if self:is_refreshing() then
    logger.debug("[REPO] (" .. start .. ") Cancelling in-flight refresh")
    self._refresh_task:cancel()
  end

  local filter
  if opts.partial and opts.partial.update_diffs then
    filter = ItemFilter.create(opts.partial.update_diffs)
  else
    filter = DEFAULT_FILTER
  end

  local ctx = self:_create_refresh_ctx()
  local next_state = self:current_state(start)

  local task
  task = a.util.run_all(self:tasks(filter, next_state, ctx), function()
    if task:cancelled() then
      logger.debug("[REPO]: (" .. start .. ") Refresh cancelled before completion")
      return
    end

    logger.debug("[REPO]: (" .. start .. ") Refreshes complete in " .. timestamp() - start .. " ms")
    if ctx.status_failed then
      -- Preserve last known good state and invalidate metadata cache on failed `git status`
      self._meta_cache = nil
      self.tmp_state[start] = nil
      self:run_callbacks(start)
      return
    end

    self:set_state(start)

    if ctx.had_error then
      -- Partial sub-task failure: publish completed updates, but do not cache metadata so next refresh retries
      self._meta_cache = nil
    else
      local snap_branch = ctx._status_branch
      local up_ref = snap_branch and snap_branch.upstream or next_state.upstream.ref
      local up_oid = up_ref
          and (fs_fast.read_ref_oid(self.git_dir, "refs/remotes/" .. up_ref) or fs_fast.read_ref_oid(self.git_dir, "refs/heads/" .. up_ref))
        or nil
      local pr_ref = next_state.pushRemote and next_state.pushRemote.ref or nil
      local pr_oid = pr_ref and fs_fast.read_ref_oid(self.git_dir, "refs/remotes/" .. pr_ref) or nil

      self._meta_cache = {
        refs_fp = ctx.refs_fp,
        stash_fp = ctx.stash_fp,
        config_fp = ctx.config_fp,
        has_external_config = ctx.has_external_config == true,
        local_config = not ctx.has_external_config and ctx._local_config or nil,
        head_oid = snap_branch and snap_branch.oid or next_state.head.oid,
        head_branch = snap_branch and snap_branch.head or next_state.head.branch,
        upstream_ref = up_ref,
        upstream_oid = up_oid,
        push_remote_ref = pr_ref,
        push_remote_oid = pr_oid,
        ab = snap_branch and snap_branch.ab or nil,
        recent_count = config.values.status.recent_commit_count,
        recent_order = neogit_state.get({ "NeogitMarginPopup", "-order" }, config.values.commit_order),
        recent_shortstat = neogit_state.get({ "margin", "shortstat" }, false),
        recent_date_fmt = config.values.log_date_format,
        -- Preserve previous recent-fetch timestamp when recent commits were reused so 30s TTL isn't stretched indefinitely
        timestamp_ms = (ctx._recent_reused and ctx.prev_cache and ctx.prev_cache.timestamp_ms) or vim.uv.now(),
      }
    end

    self:run_callbacks(start)
  end)
  table.insert(task._cancel_extra, ctx.cancel)
  self._refresh_task = task
end

---@return NeogitTask
function Repo:dispatch_refresh(opts)
  self:refresh(opts)
  return self._refresh_task
end

return Repo
