local git = require("neogit.lib.git")
local util = require("neogit.lib.util")
local lock = require("neogit.lib.git.lock")

---@class NeogitGitPull
local M = {}

function M.pull_interactive(remote, branch, args)
  local client = require("neogit.client")
  local envs = client.get_envs_git_editor()

  local permit = lock.fetch_pull:acquire()
  local result = git.cli.pull.env(envs).args(remote or "", branch or "").arg_list(args).call { pty = true }
  permit:forget()

  return result
end

local function update_unpulled(state, _, ctx)
  local status
  if ctx and ctx.get_status_snapshot then
    local snap = ctx.get_status_snapshot()
    if not snap then
      return
    end
    status = snap.branch
  else
    status = git.branch.status()
  end

  if
    ctx
    and ctx.history_unchanged(status)
    and ctx.prev_cache.recent_shortstat == require("neogit.lib.state").get({ "margin", "shortstat" }, false)
  then
    return
  end

  state.upstream.unpulled.items = {}
  state.pushRemote.unpulled.items = {}

  if status.detached then
    return
  end

  local remotes = ctx and ctx.get_remotes() or nil
  local function present(c)
    return git.log.present_commit(c, remotes)
  end

  if status.upstream then
    if status.behind ~= 0 then
      state.upstream.unpulled.items =
        util.filter_map(git.log.list({ "..@{upstream}" }, nil, {}, true), present)
    end
  end

  local pushRemote
  if ctx then
    pushRemote = ctx.get_push_remote_ref(status.head)
  else
    pushRemote = git.branch.pushRemote_ref()
  end
  if pushRemote then
    if pushRemote == status.upstream then
      state.pushRemote.unpulled.items = state.upstream.unpulled.items
    else
      state.pushRemote.unpulled.items =
        util.filter_map(git.log.list({ string.format("..%s", pushRemote) }, nil, {}, true), present)
    end
  end
end

function M.register(meta)
  meta.update_unpulled = update_unpulled
end

return M
