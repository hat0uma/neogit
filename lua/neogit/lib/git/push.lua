local git = require("neogit.lib.git")
local util = require("neogit.lib.util")

---@class NeogitGitPush
local M = {}

---Pushes to the remote and handles password questions
---@param remote string?
---@param branch string?
---@param args string[]
---@return ProcessResult
function M.push_interactive(remote, branch, args)
  return git.cli.push.args(remote or "", branch or "").arg_list(args).call { pty = true }
end

---@param branch string|nil
---@return boolean
function M.auto_setup_remote(branch)
  if not branch then
    return false
  end

  local push_autoSetupRemote = git.config.get("push.autoSetupRemote"):read()
  local push_default = git.config.get("push.default"):read()
  local branch_remote = git.config.get_local("branch." .. branch .. ".remote"):read()

  return (
    push_autoSetupRemote
    and (push_default == "current" or push_default == "simple" or push_default == "upstream")
    and not branch_remote
  ) == true
end

local function update_unmerged(state, _, ctx)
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

  state.upstream.unmerged.items = {}
  state.pushRemote.unmerged.items = {}

  if status.detached then
    return
  end

  local remotes = ctx and ctx.get_remotes() or nil
  local function present(c)
    return git.log.present_commit(c, remotes)
  end

  if status.upstream then
    if status.ahead ~= 0 then
      local linear_unmerged
      if ctx then
        local lcfg = ctx.get_local_config()
        local cfg_remote = lcfg and lcfg.branch_remote and status.head and lcfg.branch_remote[status.head]
        local remote, branch
        if cfg_remote == "." then
          remote = "."
          branch = status.upstream
        end
        _, linear_unmerged = ctx.resolve_linear_upstream(status, remote, branch)
      end

      local list = linear_unmerged or git.log.list({ "@{upstream}.." }, nil, {}, true)
      state.upstream.unmerged.items = util.filter_map(list, present)
    end
  end

  local pushRemote
  if ctx then
    pushRemote = ctx.get_push_remote_ref(status.head)
  else
    pushRemote = require("neogit.lib.git").branch.pushRemote_ref()
  end
  if pushRemote then
    if pushRemote == status.upstream then
      state.pushRemote.unmerged.items = state.upstream.unmerged.items
    else
      state.pushRemote.unmerged.items =
        util.filter_map(git.log.list({ pushRemote .. ".." }, nil, {}, true), present)
    end
  end
end

function M.register(meta)
  meta.update_unmerged = update_unmerged
end

return M
