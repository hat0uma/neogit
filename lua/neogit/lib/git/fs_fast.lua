local Path = require("neogit.lib.path")

local uv = vim.uv
local is_win = vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1

local M = {}

---@type table<string, string>
local fast_exe_cache = {}

---On Windows, `git` on PATH is typically `...\cmd\git.exe`, a wrapper executable that
---spawns the actual `...\ucrt64\bin\git.exe` or `...\mingw64\bin\git.exe`, adding ~7-8ms
---overhead per invocation. For safe read-only commands we can invoke the real binary directly.
---@param exe string
---@return string
function M.resolve_fast_git_exe(exe)
  if not is_win or exe ~= "git" then
    return exe
  end

  local cached = fast_exe_cache[exe]
  if cached then
    return cached
  end

  local resolved = vim.fn.exepath(exe)
  if not resolved or resolved == "" then
    return exe
  end

  local norm = resolved:gsub("\\", "/")
  local lower_prefix = norm:lower():match("^(.*)/cmd/git%.exe$")
  if lower_prefix then
    local prefix = norm:sub(1, #lower_prefix)
    for _, arch in ipairs { "ucrt64", "mingw64", "mingw32" } do
      local candidate = prefix .. "/" .. arch .. "/bin/git.exe"
      local st = uv.fs_stat(candidate)
      if st and st.type == "file" then
        fast_exe_cache[exe] = candidate
        return candidate
      end
    end
  end

  fast_exe_cache[exe] = resolved
  return resolved
end

---@param path string
---@return string|nil
local function read_file(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local st = uv.fs_fstat(fd)
  if not st or st.type ~= "file" then
    uv.fs_close(fd)
    return nil
  end
  local data = st.size > 0 and uv.fs_read(fd, st.size, 0) or ""
  uv.fs_close(fd)
  return data
end

---@param p string
---@return boolean
local function is_abs(p)
  if p:sub(1, 1) == "/" then
    return true
  end
  if is_win and (p:match("^%a:[/\\]") or p:sub(1, 2) == "\\\\") then
    return true
  end
  return false
end

---@param base string
---@param rel string
---@return string
local function resolve_rel(base, rel)
  local combined = is_abs(rel) and rel or (base .. "/" .. rel)
  local real = uv.fs_realpath(combined)
  return Path:new(real or combined):absolute()
end

---@class GitDiscovery
---@field is_inside_worktree boolean
---@field worktree_root string
---@field worktree_git_dir string
---@field git_dir string

local function normalize_drive_letter(p)
  if is_win and type(p) == "string" then
    return (p:gsub("^(%a:)", string.upper))
  end
  return p
end

local function has_dir_entries(dir)
  local h = uv.fs_scandir(dir)
  if not h then
    return false
  end
  return uv.fs_scandir_next(h) ~= nil
end

local function looks_like_bare_repo(start_dir)
  local cur = start_dir:gsub("\\", "/")
  if #cur > 1 and cur:sub(-1) == "/" and not cur:match("^%a:/$") then
    cur = cur:sub(1, -2)
  end
  while cur and cur ~= "" do
    local head_st = uv.fs_stat(cur .. "/HEAD")
    if head_st and head_st.type == "file" then
      local obj_st = uv.fs_stat(cur .. "/objects")
      if obj_st and obj_st.type == "directory" then
        return true
      end
    end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    cur = parent:gsub("\\", "/")
    if #cur > 1 and cur:sub(-1) == "/" and not cur:match("^%a:/$") then
      cur = cur:sub(1, -2)
    end
  end
  return false
end

---@param start_dir string
---@return GitDiscovery|nil, boolean broken_gitfile
local function walk_up_for_git(start_dir)
  local cur = normalize_drive_letter(start_dir:gsub("\\", "/"))
  if #cur > 1 and cur:sub(-1) == "/" and not cur:match("^%a:/$") then
    cur = cur:sub(1, -2)
  end

  while cur and cur ~= "" do
    if cur:match("/%.git$") or cur:match("/%.git/") then
      return nil, false
    end

    local dotgit = cur .. "/.git"
    local st = uv.fs_stat(dotgit)
    if st then
      if st.type == "directory" then
        if uv.fs_stat(dotgit .. "/HEAD") then
          local wt_root = normalize_drive_letter(Path:new(cur):absolute())
          local wt_git_dir = normalize_drive_letter(Path:new(dotgit):absolute())
          local common_file = read_file(dotgit .. "/commondir")
          local common_dir = wt_git_dir
          if common_file then
            local rel = vim.trim(common_file)
            if rel ~= "" then
              common_dir = normalize_drive_letter(resolve_rel(dotgit, rel))
            end
          end
          return {
            is_inside_worktree = true,
            worktree_root = wt_root,
            worktree_git_dir = wt_git_dir,
            git_dir = common_dir,
          }, false
        end
      elseif st.type == "file" then
        local content = read_file(dotgit)
        local gd = content and content:match("^gitdir:%s*(.-)%s*$")
        if gd and gd ~= "" then
          local wt_git_dir = normalize_drive_letter(resolve_rel(cur, gd))
          -- Validate target gitdir actually exists and contains HEAD; otherwise bail out to git
          if not uv.fs_stat(wt_git_dir .. "/HEAD") then
            return nil, true
          end
          local wt_root = normalize_drive_letter(Path:new(cur):absolute())
          local common_file = read_file(wt_git_dir .. "/commondir")
          local common_dir = wt_git_dir
          if common_file then
            local rel = vim.trim(common_file)
            if rel ~= "" then
              common_dir = normalize_drive_letter(resolve_rel(wt_git_dir, rel))
            end
          end
          -- Validate common_dir also has an objects directory (matches git's repo validity check)
          local obj_st = uv.fs_stat(common_dir .. "/objects")
          if not obj_st or obj_st.type ~= "directory" then
            return nil, true
          end
          return {
            is_inside_worktree = true,
            worktree_root = wt_root,
            worktree_git_dir = wt_git_dir,
            git_dir = common_dir,
          }, false
        end
        return nil, true
      end
    end

    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    cur = normalize_drive_letter(parent:gsub("\\", "/"))
    if #cur > 1 and cur:sub(-1) == "/" and not cur:match("^%a:/$") then
      cur = cur:sub(1, -2)
    end
  end

  return nil, false
end

---Discover git repository layout via direct libuv filesystem calls, avoiding 4-5 blocking
---`git rev-parse` subprocesses on startup. Falls back to a single combined `git rev-parse`
---when GIT_DIR / GIT_WORK_TREE / GIT_CEILING_DIRECTORIES env vars are set or layout is non-standard.
---@param dir string
---@param git_exe string
---@return GitDiscovery
function M.discover(dir, git_exe)
  local env_git_dir = vim.env.GIT_DIR
  local env_work_tree = vim.env.GIT_WORK_TREE
  local env_ceiling = vim.env.GIT_CEILING_DIRECTORIES
  local has_env_override = (env_git_dir and env_git_dir ~= "")
    or (env_work_tree and env_work_tree ~= "")
    or (env_ceiling and env_ceiling ~= "")

  if not has_env_override then
    local target = (dir == nil or dir == "" or dir == ".") and uv.cwd() or dir
    local abs_target = target and normalize_drive_letter(Path:new(target):absolute()) or nil
    local real = target and uv.fs_realpath(target) or nil
    local norm_real = real and normalize_drive_letter(real:gsub("\\", "/")) or nil
    local norm_abs = abs_target and abs_target:gsub("\\", "/") or nil

    local is_symlink_or_junction = false
    if norm_real and norm_abs then
      if is_win then
        is_symlink_or_junction = norm_real:lower() ~= norm_abs:lower()
      else
        is_symlink_or_junction = norm_real ~= norm_abs
      end
    end

    local broken_gitfile = false
    if is_symlink_or_junction then
      -- When traversing a symlink/junction (e.g. link inside Repo A pointing into Repo B),
      -- check both physical and logical ancestors; if they disagree, defer to `git rev-parse`.
      local found_real, broken_r = walk_up_for_git(norm_real)
      local found_abs, broken_a = walk_up_for_git(norm_abs)
      broken_gitfile = broken_r or broken_a
      if not broken_gitfile then
        if found_real and found_abs then
          -- Compare both common git_dir and worktree_git_dir so links between sibling linked worktrees defer to Git
          local same_git = is_win
              and (
                found_real.git_dir:lower() == found_abs.git_dir:lower()
                and found_real.worktree_git_dir:lower() == found_abs.worktree_git_dir:lower()
              )
            or (found_real.git_dir == found_abs.git_dir and found_real.worktree_git_dir == found_abs.worktree_git_dir)
          if same_git then
            return found_abs
          end
          -- Physical and logical ancestors point to different repos/worktrees: let Git decide authoritatively.
          broken_gitfile = true
        elseif found_real then
          return found_real
        elseif found_abs then
          -- Logical ancestor is a repo, physical target is outside it: let Git decide.
          broken_gitfile = true
        end
      end
    elseif abs_target and uv.fs_stat(abs_target) then
      local found, broken = walk_up_for_git(abs_target)
      broken_gitfile = broken
      if found then
        return found
      end
    end

    if not broken_gitfile and norm_real then
      if
        not norm_real:match("/%.git$")
        and not norm_real:match("/%.git/")
        and not looks_like_bare_repo(norm_real)
      then
        return {
          is_inside_worktree = false,
          worktree_root = "",
          worktree_git_dir = "",
          git_dir = "",
        }
      end
    end
  end

  -- Fallback: single combined `git rev-parse` call for GIT_DIR / GIT_WORK_TREE / bare / inside-.git layouts
  local exe = M.resolve_fast_git_exe(git_exe)
  local res = vim
    .system({
      exe,
      "-C",
      dir,
      "rev-parse",
      "--is-inside-work-tree",
      "--show-toplevel",
      "--git-dir",
      "--git-common-dir",
    }, { text = true })
    :wait()

  if res.code ~= 0 then
    -- Check if inside `.git` directory or bare repo (where --show-toplevel fails but --is-inside-work-tree succeeds)
    local check = vim
      .system({ exe, "-C", dir, "rev-parse", "--is-inside-work-tree", "--git-dir", "--git-common-dir" }, { text = true })
      :wait()
    if check.code == 0 then
      local clines = vim.split(vim.trim(check.stdout or ""), "\r?\n")
      return {
        is_inside_worktree = clines[1] == "true",
        worktree_root = "",
        worktree_git_dir = clines[2] and clines[2] ~= "" and resolve_rel(dir, clines[2]) or "",
        git_dir = clines[3] and clines[3] ~= "" and resolve_rel(dir, clines[3]) or "",
      }
    end
    return {
      is_inside_worktree = false,
      worktree_root = "",
      worktree_git_dir = "",
      git_dir = "",
    }
  end

  local lines = vim.split(vim.trim(res.stdout or ""), "\r?\n")
  local inside = lines[1] == "true"
  local toplevel = lines[2] and lines[2] ~= "" and Path:new(lines[2]):absolute() or ""
  local gd = lines[3] and lines[3] ~= "" and resolve_rel(dir, lines[3]) or ""
  local gcd = lines[4] and lines[4] ~= "" and resolve_rel(dir, lines[4]) or gd

  return {
    is_inside_worktree = inside,
    worktree_root = toplevel,
    worktree_git_dir = gd,
    git_dir = gcd,
  }
end

---Check if repository uses reftable storage (if so, skip direct loose/packed-refs shortcuts).
---@param git_dir string
---@return boolean
function M.is_reftable(git_dir)
  if not git_dir or git_dir == "" then
    return true
  end
  local st = uv.fs_stat(git_dir .. "/reftable")
  return st ~= nil and st.type == "directory"
end

---Read current branch name from `.git/HEAD` without spawning git.
---Returns branch name, "(detached)", or nil if unreadable/reftable.
---@param worktree_git_dir string
---@return string|nil
function M.read_head_branch(worktree_git_dir)
  if not worktree_git_dir or worktree_git_dir == "" then
    return nil
  end
  local content = read_file(worktree_git_dir .. "/HEAD")
  if not content then
    return nil
  end
  content = vim.trim(content)
  if content == "ref: refs/heads/.invalid" then
    -- reftable stub HEAD
    return nil
  end
  local branch = content:match("^ref:%s*refs/heads/(.+)$")
  if branch then
    return branch
  end
  if content:match("^%x+$") then
    return "(detached)"
  end
  return nil
end

---Read stashes directly from `<git_dir>/logs/refs/stash`.
---Returns nil if reftable is enabled (caller should fall back to `git stash list`).
---@param git_dir string
---@return table[]|nil
function M.read_stashes(git_dir)
  if not git_dir or git_dir == "" or M.is_reftable(git_dir) then
    return nil
  end

  local data = read_file(git_dir .. "/logs/refs/stash")
  if not data or data == "" then
    return {}
  end

  local lines = {}
  for line in data:gmatch("[^\r\n]+") do
    lines[#lines + 1] = line
  end

  local items = {}
  local total = #lines
  for i = total, 1, -1 do
    local line = lines[i]
    local _, oid, msg = line:match("^(%x+) (%x+) [^\t]+\t(.*)$")
    if oid then
      local idx = total - i
      items[#items + 1] = {
        idx = idx,
        oid = oid,
        message = msg,
        name = string.format("stash@{%d}: %s", idx, msg),
      }
    end
  end

  return items
end

---Check if any tags exist in `refs/tags` or `packed-refs`.
---Returns `false` if provably zero tags, `true` if tags exist, or `nil` if uncertain (e.g. reftable).
---@param git_dir string
---@return boolean|nil
function M.has_any_tags(git_dir)
  if not git_dir or git_dir == "" or M.is_reftable(git_dir) then
    return nil
  end

  local tags_dir = git_dir .. "/refs/tags"
  local handle = uv.fs_scandir(tags_dir)
  if handle then
    local name = uv.fs_scandir_next(handle)
    if name ~= nil then
      return true
    end
  end

  local packed = read_file(git_dir .. "/packed-refs")
  if packed and packed:find(" refs/tags/", 1, true) then
    return true
  end

  return false
end

---@class LocalConfigSnapshot
---@field remotes string[]
---@field branch_push_remote table<string, string>
---@field branch_remote table<string, string>

---Parse simple `.git/config` directly for remote names and branch pushRemote/remote settings.
---Returns nil if `[include]` or `[includeIf ...]` is present so caller falls back to `git config`.
---@param git_dir string
---@return LocalConfigSnapshot|nil
function M.read_local_config(git_dir)
  if not git_dir or git_dir == "" then
    return nil
  end

  local data = read_file(git_dir .. "/config")
  if not data then
    return nil
  end

  -- Bail out to real git config if includes, line continuations, worktreeConfig,
  -- legacy [branch.name] / [remote.name] dot-subsection headers, or .git/branches exist.
  local lower = data:lower()
  if
    data:find("%[%s*[Ii][Nn][Cc][Ll][Uu][Dd][Ee]")
    or data:find("\\\r?\n")
    or lower:find("worktreeconfig", 1, true)
    or lower:find("%[branch%.")
    or lower:find("%[remote%.")
    or has_dir_entries(git_dir .. "/branches")
    or has_dir_entries(git_dir .. "/remotes")
  then
    return nil
  end

  local remotes = {}
  local seen_remote = {}
  local branch_push_remote = {}
  local branch_remote = {}

  local section_type = nil
  local section_sub = nil

  for line in data:gmatch("[^\r\n]+") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" and trimmed:sub(1, 1) ~= ";" then
      if trimmed:sub(1, 1) == "[" then
        -- Strip optional trailing inline comment after closing bracket
        local header = trimmed:match("^(%b[])")
        if header then
          local sec, sub = header:match('^%[([%w%-]+)%s+"(.+)"%]$')
          if sec then
            section_type = sec:lower()
            -- Unescape basic git config subsection escapes (\" and \\)
            section_sub = sub:gsub('\\([\\"])', "%1")
            if section_type == "remote" and not seen_remote[section_sub] then
              seen_remote[section_sub] = true
              remotes[#remotes + 1] = section_sub
            end
          else
            local plain = header:match("^%[([%w%-]+)%]$")
            section_type = plain and plain:lower() or nil
            section_sub = nil
          end
        end
      elseif section_type == "branch" and section_sub then
        local key, val = trimmed:match("^([%w%-]+)%s*=%s*(.-)%s*$")
        if key then
          -- Strip inline comment if unquoted
          if val:sub(1, 1) == '"' and val:sub(-1) == '"' then
            val = val:sub(2, -2):gsub('\\([\\"])', "%1")
          else
            val = val:match("^([^#;]*)"):match("^(.-)%s*$")
          end
          local lk = key:lower()
          if lk == "pushremote" then
            branch_push_remote[section_sub] = val
          elseif lk == "remote" then
            branch_remote[section_sub] = val
          end
        end
      end
    end
  end

  table.sort(remotes)

  return {
    remotes = remotes,
    branch_push_remote = branch_push_remote,
    branch_remote = branch_remote,
  }
end

---@param path string
---@return string
local function stat_sig(path)
  local st = uv.fs_stat(path)
  if not st then
    return "-"
  end
  return string.format("%d:%d:%d", st.size or 0, st.mtime and st.mtime.sec or 0, st.mtime and st.mtime.nsec or 0)
end

---@param dir string
---@param parts string[]
---@param limit integer
---@param count integer
---@return integer|nil
local function walk_refs_stat(dir, parts, limit, count)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return count
  end
  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    count = count + 1
    if count > limit then
      return nil
    end
    local full = dir .. "/" .. name
    if ftype == "directory" then
      count = walk_refs_stat(full, parts, limit, count)
      if not count then
        return nil
      end
    else
      parts[#parts + 1] = full .. "=" .. stat_sig(full)
    end
  end
  return count
end

---Compute a fast synchronous fingerprint of all git refs, HEAD, packed-refs, and config.
---Returns nil if reftable is enabled or there are too many loose refs (> 256).
---@param git_dir string
---@param worktree_git_dir string
---@param worktree_root? string
---@return string|nil
function M.refs_fingerprint(git_dir, worktree_git_dir, worktree_root)
  if not git_dir or git_dir == "" or M.is_reftable(git_dir) then
    return nil
  end

  local head_content = read_file(worktree_git_dir .. "/HEAD") or ""
  local parts = {
    "H=" .. vim.trim(head_content),
    "P=" .. stat_sig(git_dir .. "/packed-refs"),
    "C=" .. stat_sig(git_dir .. "/config"),
  }

  local count = walk_refs_stat(git_dir .. "/refs", parts, 256, 0)
  if not count then
    return nil
  end

  -- Also include shallow / replace / grafted / mailmap state if present
  parts[#parts + 1] = "SH=" .. stat_sig(git_dir .. "/shallow")
  parts[#parts + 1] = "GR=" .. stat_sig(git_dir .. "/info/grafts")
  if worktree_root and worktree_root ~= "" then
    parts[#parts + 1] = "MM=" .. stat_sig(worktree_root .. "/.mailmap")
  end

  return table.concat(parts, "|")
end

---Resolve a full ref name (e.g. "refs/remotes/origin/master") to its 40/64-char hex OID without spawning git.
---Returns nil if reftable, symbolic ref, or not found.
---@param git_dir string
---@param full_ref string
---@return string|nil
function M.read_ref_oid(git_dir, full_ref)
  if not git_dir or git_dir == "" or not full_ref or full_ref == "" or M.is_reftable(git_dir) then
    return nil
  end

  local loose = read_file(git_dir .. "/" .. full_ref)
  if loose then
    local oid = vim.trim(loose)
    if oid:match("^%x+$") then
      return oid
    end
    return nil
  end

  local packed = read_file(git_dir .. "/packed-refs")
  if packed then
    local needle = " " .. full_ref
    local pos = 1
    while true do
      local idx = packed:find(needle, pos, true)
      if not idx then
        break
      end
      local after = idx + #needle
      local next_b = packed:byte(after)
      if next_b == nil or next_b == 10 or next_b == 13 then
        -- Find start of line
        local line_start = idx
        while line_start > 1 and packed:byte(line_start - 1) ~= 10 do
          line_start = line_start - 1
        end
        local oid = packed:sub(line_start, idx - 1)
        if oid:match("^%x+$") then
          return oid
        end
      end
      pos = after
    end
  end

  return nil
end

---@param git_dir string
---@return string
function M.stash_fingerprint(git_dir)
  return stat_sig(git_dir .. "/logs/refs/stash")
end

---@param git_dir string
---@return string
function M.config_fingerprint(git_dir)
  return stat_sig(git_dir .. "/config")
    .. "|"
    .. stat_sig(git_dir .. "/remotes")
    .. "|"
    .. stat_sig(git_dir .. "/branches")
end

---Check if repo has any submodules configured in `.gitmodules`.
---Returns `false` if `.gitmodules` does not exist; `nil` if `.gitmodules` exists (caller runs git).
---@param worktree_root string
---@return boolean|nil
function M.has_gitmodules(worktree_root)
  if not worktree_root or worktree_root == "" then
    return nil
  end
  local st = uv.fs_stat(worktree_root .. "/.gitmodules")
  return st ~= nil
end

return M
