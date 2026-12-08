local git = require("neogit.lib.git")
local uv = vim.uv

---@class NeogitGitConfig
local M = {}

local config_cache = {}
local CONFIG_CACHE_TTL_MS = 5000

local function stat_sig(path)
  if not path or path == "" then
    return ""
  end
  local st = uv.fs_stat(path)
  if not st then
    return "-"
  end
  return string.format("%d:%d:%d", st.mtime.sec, st.mtime.nsec or 0, st.size)
end

local function normalize_key(key)
  local first_dot = key:find(".", 1, true)
  if not first_dot then
    return key:lower()
  end
  local last_dot = key:match(".*()%.")
  if last_dot == first_dot then
    return key:lower()
  end
  return key:sub(1, first_dot):lower() .. key:sub(first_dot + 1, last_dot) .. key:sub(last_dot + 1):lower()
end

local function config_fingerprint(git_dir, worktree_git_dir)
  local home = vim.env.HOME or vim.env.USERPROFILE or ""
  local global_cfg = vim.env.GIT_CONFIG_GLOBAL
  if not global_cfg or global_cfg == "" then
    global_cfg = home ~= "" and (home .. "/.gitconfig") or ""
  end
  local xdg_home = vim.env.XDG_CONFIG_HOME
  local xdg_cfg = (xdg_home and xdg_home ~= "") and (xdg_home .. "/git/config")
    or (home ~= "" and (home .. "/.config/git/config") or "")

  return table.concat({
    stat_sig(git_dir .. "/config"),
    stat_sig(worktree_git_dir .. "/config.worktree"),
    stat_sig(worktree_git_dir .. "/HEAD"),
    stat_sig(global_cfg),
    stat_sig(xdg_cfg),
    vim.env.GIT_CONFIG_PARAMETERS or "",
    vim.env.GIT_CONFIG_COUNT or "",
    vim.env.GIT_CONFIG_NOSYSTEM or "",
    vim.env.GIT_CONFIG_SYSTEM or "",
  }, "|")
end

---Invalidate cached git config snapshots (called on config writes and Repo:reset).
---@param cache_key? string
function M.invalidate(cache_key)
  if cache_key and cache_key ~= "" then
    config_cache[cache_key] = nil
  else
    config_cache = {}
  end
end

---@return table|nil
local function get_snapshot()
  -- When GIT_CONFIG overrides the config file, unscoped `git config --list` reads only that file
  -- instead of local/global scopes; bypass snapshot so scoped lookups match git directly.
  if vim.env.GIT_CONFIG and vim.env.GIT_CONFIG ~= "" then
    return nil
  end
  local git_dir = git.repo and git.repo.git_dir or ""
  local worktree_git_dir = git.repo and git.repo.worktree_git_dir or ""
  if git_dir == "" then
    return nil
  end
  if worktree_git_dir == "" then
    worktree_git_dir = git_dir
  end

  -- Key by worktree_git_dir so linked worktrees with extensions.worktreeConfig never collide.
  local cache_key = worktree_git_dir
  local fp = config_fingerprint(git_dir, worktree_git_dir)
  local now = uv.now()
  local cached = config_cache[cache_key]
  if cached and cached.fp == fp and (now - cached.ts) < CONFIG_CACHE_TTL_MS then
    return cached
  end

  local res = git.cli.config.list.show_scope.null.includes.call {
    hidden = true,
    ignore_error = true,
    remove_ansi = false,
    trim = false,
  }
  if not res or res.code ~= 0 then
    return nil
  end

  local raw = res.stdout_raw
  if raw == nil then
    return nil
  end

  local all = {}
  local all_values = {}
  local local_map = {}
  local global_map = {}

  local pos = 1
  local len = #raw
  local find = string.find
  local sub = string.sub

  -- `git config --list --show-scope --null` emits pairs of NUL-terminated strings:
  -- `<scope>\0<key>\n<value>\0` (or `<scope>\0<key>\0` when valueless).
  while pos <= len do
    local s_end = find(raw, "\0", pos, true)
    if not s_end then
      break
    end
    local scope = sub(raw, pos, s_end - 1)
    local kv_start = s_end + 1
    local kv_end = find(raw, "\0", kv_start, true)
    if not kv_end then
      break
    end
    local kv = sub(raw, kv_start, kv_end - 1)
    local nl = find(kv, "\n", 1, true)
    local key, val
    if nl then
      key = sub(kv, 1, nl - 1)
      val = sub(kv, nl + 1)
    else
      key = kv
      val = ""
    end

    if key ~= "" then
      all[key] = { value = val, scope = scope }
      local vals = all_values[key]
      if not vals then
        all_values[key] = { val }
      else
        vals[#vals + 1] = val
      end
      if scope == "local" then
        local_map[key] = val
      elseif scope == "global" then
        global_map[key] = val
      end
    end

    pos = kv_end + 1
  end

  local snap = {
    fp = fp,
    ts = now,
    all = all,
    all_values = all_values,
    local_map = local_map,
    global_map = global_map,
  }
  config_cache[cache_key] = snap
  return snap
end

---@class ConfigEntry
---@field value string
---@field name string
---@field scope string Scope reported by `git config --show-scope`, e.g. local/global/system/command
local ConfigEntry = {}
ConfigEntry.__index = ConfigEntry

---@param name string
---@return ConfigEntry
function ConfigEntry.new(name, value, scope)
  return setmetatable({
    name = name,
    value = value or "",
    scope = scope,
  }, ConfigEntry)
end

---@return string
function ConfigEntry:type()
  if self.value == "true" or self.value == "false" then
    return "boolean"
  elseif tonumber(self.value) then
    return "number"
  else
    return "string"
  end
end

---@return boolean
function ConfigEntry:is_set()
  return self.value ~= ""
end

---@return boolean
function ConfigEntry:is_unset()
  return not self:is_set()
end

---@return boolean|number|string|nil
function ConfigEntry:read()
  if self:is_unset() then
    return nil
  end

  if self:type() == "boolean" then
    return self.value == "true"
  elseif self:type() == "number" then
    return tonumber(self.value)
  else
    return self.value
  end
end

---@return nil
function ConfigEntry:update(value)
  if not value or value == "" then
    if self:is_set() then
      M.unset(self.name)
    end
  else
    M.set(self.name, value)
  end
end

---@return self
function ConfigEntry:refresh()
  M.invalidate()
  if self.scope == "local" then
    self.value = M.get_local(self.name).value
  elseif self.scope == "global" then
    self.value = M.get_global(self.name).value
  else
    self.value = M.get(self.name).value
  end

  return self
end

---@return table<string, ConfigEntry>
local function config()
  local snap = get_snapshot()
  if snap then
    local result = {}
    for k, v in pairs(snap.local_map) do
      result[k] = ConfigEntry.new(k, v, "local")
    end
    return result
  end

  local result = {}
  local out = vim.split(
    table.concat(git.cli.config.list.null._local.call({ hidden = true, remove_ansi = false }).stdout, "\0"),
    "\n"
  )
  for _, option in ipairs(out) do
    local key, value = unpack(vim.split(option, "\0"))

    if key ~= "" then
      result[key] = ConfigEntry.new(key, value, "local")
    end
  end

  return result
end

---@return ConfigEntry
function M.get(key)
  local snap = get_snapshot()
  if snap then
    local entry = snap.all[normalize_key(key)]
    if entry then
      return ConfigEntry.new(key, entry.value, entry.scope)
    end
    return ConfigEntry.new(key, nil, "local")
  end

  -- Unscoped lookup, so system config, `git -c` and includes apply exactly as git resolves them
  local result = git.cli.config.show_scope.get(key).call({ hidden = true, ignore_error = true }).stdout[1]
  local scope, value = (result or ""):match("^(%w+)\t(.*)$")
  return ConfigEntry.new(key, value, scope or "local")
end

---@return ConfigEntry
function M.get_global(key)
  local snap = get_snapshot()
  if snap then
    return ConfigEntry.new(key, snap.global_map[normalize_key(key)], "global")
  end

  local result =
    git.cli.config.global.includes.get(key).call({ hidden = true, ignore_error = true }).stdout[1]
  return ConfigEntry.new(key, result, "global")
end

---@return ConfigEntry
function M.get_local(key)
  local snap = get_snapshot()
  if snap then
    return ConfigEntry.new(key, snap.local_map[normalize_key(key)], "local")
  end

  local result =
    git.cli.config._local.includes.get(key).call({ hidden = true, ignore_error = true }).stdout[1]
  return ConfigEntry.new(key, result, "local")
end

function M.get_matching(pattern)
  local matches = {}
  for key, value in pairs(config()) do
    if key:match(pattern) then
      matches[key] = value
    end
  end

  return matches
end

---Returns all values set for a multi-valued key (e.g. remote.<name>.fetch).
---@param key string
---@return string[]
function M.get_all_values(key)
  local snap = get_snapshot()
  if snap then
    local vals = snap.all_values[normalize_key(key)]
    if not vals then
      return {}
    end
    local copy = {}
    for i = 1, #vals do
      copy[i] = vals[i]
    end
    return copy
  end

  return git.cli.config.get_all(key).call({ hidden = true, ignore_error = true }).stdout
end

function M.set(key, value)
  if not value or value == "" then
    M.unset(key)
  else
    git.cli.config.set(key, value).call()
    M.invalidate()
  end
end

function M.unset(key)
  -- Unsetting a value that isn't set results in an error.
  if not M.get(key):is_set() then
    return
  end

  git.cli.config.unset(key).call { ignore_error = true }
  M.invalidate()
end

return M
