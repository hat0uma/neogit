local fs_fast = require("neogit.lib.git.fs_fast")
local ansi = require("neogit.lib.ansi")
local git = require("neogit.lib.git")
local Repo = require("neogit.lib.git.repository")

local temp_dirs_to_cleanup = {}
local empty_global_cfg = vim.fs.normalize(vim.uv.os_tmpdir()) .. "/neogit-empty-gitconfig"
if not vim.uv.fs_stat(empty_global_cfg) then
  vim.fn.writefile({}, empty_global_cfg)
end
local ISOLATED_GIT_ENV = {
  GIT_CONFIG_GLOBAL = empty_global_cfg,
  GIT_CONFIG_NOSYSTEM = "1",
}

local function track_temp_dir(dir)
  temp_dirs_to_cleanup[#temp_dirs_to_cleanup + 1] = dir
  return dir
end

local function make_temp_repo(prefix)
  local base = vim.fs.normalize(vim.uv.os_tmpdir())
  local dir = track_temp_dir(string.format("%s/%s-%d-%d", base, prefix, vim.uv.hrtime(), math.random(10000, 99999)))
  assert(vim.fn.mkdir(dir, "p") == 1)

  local function run_git(...)
    local res = vim.system({ "git", "-C", dir, ... }, { text = true, env = ISOLATED_GIT_ENV }):wait()
    assert(res.code == 0, "git failed: " .. table.concat({ ... }, " ") .. "\n" .. (res.stderr or ""))
    return vim.trim(res.stdout or "")
  end

  run_git("init", "--initial-branch", "master")
  run_git("config", "user.email", "test@example.com")
  run_git("config", "user.name", "Test User")
  vim.fn.writefile({ "line 1", "line 2", "line 3" }, dir .. "/file1.txt")
  vim.fn.writefile({ "alpha", "beta", "gamma" }, dir .. "/file2.txt")
  run_git("add", ".")
  run_git("commit", "-m", "initial commit")

  return dir, run_git
end

describe("performance fast paths parity and correctness", function()
  local orig_cwd = vim.uv.cwd()

  after_each(function()
    pcall(Repo.instance, orig_cwd, { skip_refresh = true })
    for i = #temp_dirs_to_cleanup, 1, -1 do
      pcall(vim.fn.delete, temp_dirs_to_cleanup[i], "rf")
      temp_dirs_to_cleanup[i] = nil
    end
  end)
  describe("fs_fast.discover", function()
    it("matches git rev-parse for normal repo and subdirectory", function()
      local dir = make_temp_repo("neogit-discover")
      local sub = dir .. "/nested/sub"
      vim.fn.mkdir(sub, "p")

      local d_root = fs_fast.discover(dir, "git")
      local d_sub = fs_fast.discover(sub, "git")

      assert.True(d_root.is_inside_worktree)
      assert.True(d_sub.is_inside_worktree)
      assert.are.equal(vim.fs.normalize(d_root.worktree_root), vim.fs.normalize(d_sub.worktree_root))
      assert.are.equal(vim.fs.normalize(d_root.git_dir), vim.fs.normalize(d_sub.git_dir))
      assert.are.equal(vim.fs.normalize(d_root.worktree_git_dir), vim.fs.normalize(d_sub.worktree_git_dir))

      vim.fn.delete(dir, "rf")
    end)

    it("detects linked worktrees with separate worktree_git_dir and common git_dir", function()
      local dir, run_git = make_temp_repo("neogit-wt-main")
      local wt_dir = dir .. "-wt"
      run_git("worktree", "add", "-b", "wt-branch", wt_dir)

      local d_main = fs_fast.discover(dir, "git")
      local d_wt = fs_fast.discover(wt_dir, "git")

      assert.True(d_wt.is_inside_worktree)
      assert.are.equal(vim.fs.normalize(d_main.git_dir), vim.fs.normalize(d_wt.git_dir))
      assert.are_not.equal(vim.fs.normalize(d_wt.worktree_git_dir), vim.fs.normalize(d_wt.git_dir))
      assert.are.equal("wt-branch", fs_fast.read_head_branch(d_wt.worktree_git_dir))

      run_git("worktree", "remove", "--force", wt_dir)
      vim.fn.delete(dir, "rf")
    end)

    it("returns is_inside_worktree = false for non-git directory", function()
      local base = vim.fs.normalize(vim.uv.os_tmpdir())
      local dir = string.format("%s/neogit-nongit-%d", base, vim.uv.hrtime())
      vim.fn.mkdir(dir, "p")

      local d = fs_fast.discover(dir, "git")
      assert.False(d.is_inside_worktree)
      assert.are.equal("", d.worktree_root)

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("fs_fast.read_stashes", function()
    it("matches git stash list and rev-parse OIDs exactly", function()
      local dir, run_git = make_temp_repo("neogit-stashes")
      local d = fs_fast.discover(dir, "git")

      assert.are.same({}, fs_fast.read_stashes(d.git_dir))

      vim.fn.writefile({ "line 1", "changed 1", "line 3" }, dir .. "/file1.txt")
      run_git("stash", "push", "-m", "first stash")
      vim.fn.writefile({ "line 1", "changed 2", "line 3" }, dir .. "/file1.txt")
      run_git("stash", "push", "-m", "second stash")

      local stashes = fs_fast.read_stashes(d.git_dir)
      assert.are.equal(2, #stashes)
      assert.are.equal(0, stashes[1].idx)
      assert.are.equal(1, stashes[2].idx)
      assert.are.equal(run_git("rev-parse", "stash@{0}"), stashes[1].oid)
      assert.are.equal(run_git("rev-parse", "stash@{1}"), stashes[2].oid)

      local git_list = vim.split(run_git("stash", "list"), "\r?\n")
      assert.are.equal(git_list[1], stashes[1].name)
      assert.are.equal(git_list[2], stashes[2].name)

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("fs_fast.read_local_config", function()
    it("parses remotes and branch pushRemote/remote without includes", function()
      local dir, run_git = make_temp_repo("neogit-lcfg")
      run_git("remote", "add", "origin", "https://example.com/repo.git")
      run_git("remote", "add", "upstream", "https://example.com/up.git")
      run_git("config", "branch.master.remote", "origin")
      run_git("config", "branch.master.pushRemote", "upstream")

      local d = fs_fast.discover(dir, "git")
      local lcfg = fs_fast.read_local_config(d.git_dir)
      assert.is_not_nil(lcfg)
      assert.are.same({ "origin", "upstream" }, lcfg.remotes)
      assert.are.equal("origin", lcfg.branch_remote["master"])
      assert.are.equal("upstream", lcfg.branch_push_remote["master"])

      vim.fn.delete(dir, "rf")
    end)

    it("bails out (returns nil) when include directive is present", function()
      local dir = make_temp_repo("neogit-lcfg-inc")
      local d = fs_fast.discover(dir, "git")
      vim.fn.writefile({ "[include]", "  path = extra.gitconfig" }, d.git_dir .. "/config", "a")

      assert.is_nil(fs_fast.read_local_config(d.git_dir))

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("fs_fast.refs_fingerprint & read_ref_oid", function()
    it("invalidates immediately on new commit or tag", function()
      local dir, run_git = make_temp_repo("neogit-fp")
      local d = fs_fast.discover(dir, "git")

      local fp1 = fs_fast.refs_fingerprint(d.git_dir, d.worktree_git_dir)
      assert.is_string(fp1)
      assert.are.equal(run_git("rev-parse", "HEAD"), fs_fast.read_ref_oid(d.git_dir, "refs/heads/master"))
      assert.False(fs_fast.has_any_tags(d.git_dir))

      vim.fn.writefile({ "line 1", "edited", "line 3" }, dir .. "/file1.txt")
      run_git("add", "file1.txt")
      run_git("commit", "-m", "second commit")

      local fp2 = fs_fast.refs_fingerprint(d.git_dir, d.worktree_git_dir)
      assert.are_not.equal(fp1, fp2)
      assert.are.equal(run_git("rev-parse", "HEAD"), fs_fast.read_ref_oid(d.git_dir, "refs/heads/master"))

      run_git("tag", "v1.0.0")
      assert.True(fs_fast.has_any_tags(d.git_dir))
      local fp3 = fs_fast.refs_fingerprint(d.git_dir, d.worktree_git_dir)
      assert.are_not.equal(fp2, fp3)

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("ansi.parse", function()
    it("coalesces adjacent same-color runs and preserves OID", function()
      local line = "\27[31m|\27[m \27[32m/\27[m * \30deadbeef\0"
      local parsed = ansi.parse(line, { recolor = false })
      assert.are.same({
        { text = "|", color = "Red", oid = "deadbeef" },
        { text = " ", color = "Gray", oid = "deadbeef" },
        { text = "/", color = "Green", oid = "deadbeef" },
        { text = " *", color = "Gray", oid = "deadbeef" },
      }, parsed)
    end)

    it("recolors when recolor = true", function()
      local line = "\27[31m|\27[m\27[32m/\27[m \30abc123\0"
      local parsed = ansi.parse(line, { recolor = true })
      assert.are.same({
        { text = "|/", color = "Purple", oid = "abc123" },
      }, parsed)
    end)
  end)

  describe("diff stats and section batching", function()
    it("computes exact additions and deletions when raw_stats is nil", function()
      local raw_diff = {
        "diff --git a/foo.txt b/foo.txt",
        "index 1111111..2222222 100644",
        "--- a/foo.txt",
        "+++ b/foo.txt",
        "@@ -1,3 +1,4 @@",
        " line 1",
        "-line 2",
        "+line 2 modified",
        "+line 2.5 added",
        " line 3",
      }
      local parsed = git.diff.parse(raw_diff, nil)
      assert.are.same({ additions = 2, deletions = 1 }, parsed.stats)
      assert.are.equal("foo.txt", parsed.file)
      assert.are.equal(1, #parsed.hunks)
    end)
  end)

  describe("regression coverage for fast-path review findings", function()
    it("LogViewBuffer cursor lookups work on commit header and detail lines", function()
      local LogViewBuffer = require("neogit.buffers.log_view")
      local commits = {
        {
          oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          abbreviated_commit = "aaaaaaa",
          graph = { { text = "*", color = "Red", oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } },
          ref_name = "HEAD -> master",
          rel_date = "1 year",
          author_name = "Alice",
          author_email = "alice@example.com",
          author_date = "2026-01-01",
          committer_name = "Alice",
          committer_email = "alice@example.com",
          committer_date = "2026-01-01",
          subject = "first subject",
          body = "body line",
        },
        {
          oid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          abbreviated_commit = "bbbbbbb",
          graph = { { text = "*", color = "Blue", oid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } },
          ref_name = "",
          rel_date = "2 days",
          author_name = "Bob",
          author_email = "bob@example.com",
          author_date = "2025-12-30",
          committer_name = "Bob",
          committer_email = "bob@example.com",
          committer_date = "2025-12-30",
          subject = "second subject",
          body = "",
        },
      }

      local lvb = LogViewBuffer.new(
        commits,
        { graph = true, color = true, decorate = true },
        nil,
        function() return {} end,
        "Commits in master",
        { "origin" }
      )
      lvb:open()

      -- Line 2 is first commit header, line 3 is first detail line (Author:)
      lvb.buffer:move_cursor(2)
      assert.are.equal("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", lvb.buffer.ui:get_commit_under_cursor())

      lvb.buffer:move_cursor(3)
      assert.are.equal("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", lvb.buffer.ui:get_commit_under_cursor())

      -- Verify fold exists on commit
      lvb.buffer:move_cursor(2)
      local fold = lvb.buffer.ui:get_fold_under_cursor()
      assert.is_not_nil(fold)
      assert.are.equal("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", fold.options.oid)

      lvb:close()
    end)

    it("git.config.get_matching returns all matching local keys via NUL-compatible output", function()
      local dir, run_git = make_temp_repo("neogit-cfg-match")
      run_git("config", "neogit.testone", "alpha")
      run_git("config", "neogit.testtwo", "beta")

      Repo.instance(dir, { skip_refresh = true })

      local matches = git.config.get_matching("^neogit%.test")
      assert.is_not_nil(matches["neogit.testone"])
      assert.is_not_nil(matches["neogit.testtwo"])
      assert.are.equal("alpha", matches["neogit.testone"].value)
      assert.are.equal("beta", matches["neogit.testtwo"].value)

      vim.fn.delete(dir, "rf")
    end)

    it("preserves CR bytes in CRLF file diffs identically to jobstart", function()
      local dir, run_git = make_temp_repo("neogit-crlf")
      run_git("config", "core.autocrlf", "false")
      local crlf_path = dir .. "/crlf.txt"
      local fd = assert(vim.uv.fs_open(crlf_path, "w", 438))
      vim.uv.fs_write(fd, "one\r\ntwo\r\nthree\r\n", 0)
      vim.uv.fs_close(fd)
      run_git("add", "crlf.txt")
      run_git("commit", "-m", "add crlf file")

      local fd2 = assert(vim.uv.fs_open(crlf_path, "w", 438))
      vim.uv.fs_write(fd2, "one\r\ntwo-edited\r\nthree\r\n", 0)
      vim.uv.fs_close(fd2)

      Repo.instance(dir, { skip_refresh = true })

      local res_raw = git.cli.diff.no_ext_diff.files("crlf.txt").call { hidden = true, remove_ansi = false }
      local found_cr = false
      for _, line in ipairs(res_raw.stdout) do
        if line:find("two%-edited") and line:find("\r", 1, true) then
          found_cr = true
          break
        end
      end
      assert.True(found_cr)

      local res_clean = git.cli.diff.no_ext_diff.files("crlf.txt").call { hidden = true, remove_ansi = true }
      local found_clean = false
      for _, line in ipairs(res_clean.stdout) do
        if line == "+two-edited" then
          found_clean = true
          break
        end
      end
      assert.True(found_clean)

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("CommitView combined show parser, cache, and lazy diff highlights", function()
    it("matches legacy git show + stat across normal, merge, empty, tag, and filtered commits", function()
      local CommitViewBuffer = require("neogit.buffers.commit_view")
      local overview_parser = require("neogit.buffers.commit_view.parsing")
      local dir, run_git = make_temp_repo("neogit-cv-parity")

      -- Normal commit with indented `---` in message, edit + add
      vim.fn.writefile({ "line 1", "line 2 edited", "line 3" }, dir .. "/file1.txt")
      vim.fn.writefile({ "new file content" }, dir .. "/added.txt")
      run_git("add", "file1.txt", "added.txt")
      run_git("commit", "-m", "normal commit\n\n---\nbody after dashes")
      local normal_oid = run_git("rev-parse", "HEAD")

      -- Annotated tag pointing to normal_oid
      run_git("tag", "-a", "v1.0-test", "-m", "tag message", normal_oid)

      -- Empty commit (no file changes)
      run_git("commit", "--allow-empty", "-m", "empty commit")
      local empty_oid = run_git("rev-parse", "HEAD")

      -- Empty-message commit WITH file changes (must still preserve overview summary & files!)
      vim.fn.writefile({ "empty msg change" }, dir .. "/file2.txt")
      run_git("add", "file2.txt")
      run_git("commit", "--allow-empty-message", "-m", "")
      local empty_msg_oid = run_git("rev-parse", "HEAD")

      -- Merge commit
      run_git("checkout", "-b", "side")
      vim.fn.writefile({ "side" }, dir .. "/side.txt")
      run_git("add", "side.txt")
      run_git("commit", "-m", "side commit")
      run_git("checkout", "master")
      run_git("merge", "--no-ff", "side", "-m", "merge side")
      local merge_oid = run_git("rev-parse", "HEAD")

      Repo.instance(dir, { skip_refresh = true })

      -- 1. Normal commit parity vs legacy parse
      local cv_normal = CommitViewBuffer.new(normal_oid)
      local legacy_info = git.log.parse(git.cli.show.format("fuller").args(normal_oid).call({ hidden = true, trim = false }).stdout)[1]
      local legacy_overview = overview_parser.parse_commit_overview(
        git.cli.show.stat.oneline.args(normal_oid).call({ hidden = true }).stdout
      )

      assert.are.equal(legacy_info.oid, cv_normal.commit_info.oid)
      assert.are.equal(legacy_info.author_name, cv_normal.commit_info.author_name)
      assert.are.same(legacy_info.description, cv_normal.commit_info.description)
      assert.are.equal(#legacy_info.diffs, #cv_normal.commit_info.diffs)
      assert.are.equal(legacy_overview.summary, cv_normal.commit_overview.summary)
      assert.are.equal(#legacy_overview.files, #cv_normal.commit_overview.files)

      -- 2. item_filter must NOT mutate cached commit_info.diffs or commit_overview.files
      local cv_filtered = CommitViewBuffer.new(normal_oid, { "file1.txt" })
      cv_filtered:open("replace")
      cv_filtered:close()
      local cv_unfiltered = CommitViewBuffer.new(normal_oid)
      assert.are.equal(2, #cv_unfiltered.commit_info.diffs)
      assert.are.equal(2, #cv_unfiltered.commit_overview.files)

      -- 3. Annotated tag works cleanly
      local cv_tag = CommitViewBuffer.new("v1.0-test")
      assert.are.equal(normal_oid, cv_tag.commit_info.oid)
      assert.are.equal(2, #cv_tag.commit_info.diffs)

      -- 4. Empty commit works cleanly
      local cv_empty = CommitViewBuffer.new(empty_oid)
      assert.are.equal(empty_oid, cv_empty.commit_info.oid)
      assert.are.equal(0, #cv_empty.commit_info.diffs)
      assert.are.equal(0, #cv_empty.commit_overview.files)

      -- 4b. Empty-message commit WITH file changes preserves full overview and diffs
      local cv_empty_msg = CommitViewBuffer.new(empty_msg_oid)
      assert.are.equal(empty_msg_oid, cv_empty_msg.commit_info.oid)
      assert.are.equal(1, #cv_empty_msg.commit_info.diffs)
      assert.are.equal(1, #cv_empty_msg.commit_overview.files)
      assert.is_truthy(cv_empty_msg.commit_overview.summary:find("1 file changed", 1, true))

      -- 5. Merge commit parses Merge header and stat overview
      local cv_merge = CommitViewBuffer.new(merge_oid)
      assert.are.equal(merge_oid, cv_merge.commit_info.oid)
      assert.is_not_nil(cv_merge.commit_info.merge)
      assert.are.equal(1, #cv_merge.commit_overview.files)

      -- 6. Open, inspect jumpable hunk components, and update() to another commit
      cv_normal:open("replace")
      local found_hunk = false
      local total_lines = #cv_normal.buffer:get_lines(0, -1)
      for l = 1, total_lines do
        local c = cv_normal.buffer.ui:get_component_on_line(l, function(comp)
          return comp.options.hunk ~= nil
        end)
        if c then
          found_hunk = true
          break
        end
      end
      assert.True(found_hunk)

      cv_normal:update(merge_oid)
      assert.are.equal(merge_oid, cv_normal.commit_info.oid)
      cv_normal:close()

      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("git.config snapshot cache and git.branch.exists fast path", function()
    it("matches git config across scopes, mixed-case subsections, multi-values, and invalidates on edits", function()
      local dir, run_git = make_temp_repo("neogit-cfg-cache")
      run_git("config", "branch.MyMixedBranch.pushRemote", "upstream")
      run_git("config", "--add", "neogit.multi", "v1")
      run_git("config", "--add", "neogit.multi", "v2")

      Repo.instance(dir, { skip_refresh = true })

      assert.are.equal("upstream", git.config.get_local("branch.MyMixedBranch.pushRemote").value)
      assert.are.equal("upstream", git.config.get("branch.MyMixedBranch.pushRemote").value)
      assert.are.equal("local", git.config.get("branch.MyMixedBranch.pushRemote").scope)
      assert.are.same({ "v1", "v2" }, git.config.get_all_values("neogit.multi"))

      -- Mutating returned array from get_all_values must not corrupt cache
      local vals = git.config.get_all_values("neogit.multi")
      vals[1] = "mutated"
      assert.are.same({ "v1", "v2" }, git.config.get_all_values("neogit.multi"))

      -- set / unset invalidate immediately
      git.config.set("neogit.dyn", "hello")
      assert.are.equal("hello", git.config.get("neogit.dyn").value)
      git.config.unset("neogit.dyn")
      assert.False(git.config.get("neogit.dyn"):is_set())

      -- External git config write invalidates via file stat fingerprint
      run_git("config", "neogit.external", "changed")
      assert.are.equal("changed", git.config.get("neogit.external").value)

      -- branch.exists fast path (loose + packed + missing + revision suffixes)
      assert.True(git.branch.exists("master"))
      assert.False(git.branch.exists("does-not-exist"))
      assert.True(git.branch.exists("master@{0}"))
      assert.True(git.branch.exists("master^{commit}"))
      run_git("pack-refs", "--all")
      assert.True(git.branch.exists("master"))
      assert.False(git.branch.exists("does-not-exist"))

      -- Linked worktrees with extensions.worktreeConfig must NOT share cached config
      run_git("config", "extensions.worktreeConfig", "true")
      local wt_dir = dir .. "-wtcfg"
      run_git("worktree", "add", "-b", "wtcfg-branch", wt_dir)
      run_git("config", "--worktree", "neogit.wtval", "MAIN")
      vim.system({ "git", "-C", wt_dir, "config", "--worktree", "neogit.wtval", "LINKED" }, { text = true }):wait()

      Repo.instance(dir, { skip_refresh = true })
      assert.are.equal("MAIN", git.config.get("neogit.wtval").value)
      Repo.instance(wt_dir, { skip_refresh = true })
      assert.are.equal("LINKED", git.config.get("neogit.wtval").value)

      run_git("worktree", "remove", "--force", wt_dir)
      vim.fn.delete(dir, "rf")
    end)
  end)

  describe("mutual review regression coverage (Round 1 fixes)", function()
    it("fs_fast.discover falls back cleanly for bare repos, rejects broken gitfiles, and handles nested junctions", function()
      local base = vim.fs.normalize(vim.uv.os_tmpdir())

      -- S2a: Bare repo populates git_dir instead of returning empty
      local bare = track_temp_dir(string.format("%s/neogit-bare-%d", base, vim.uv.hrtime()))
      vim.fn.mkdir(bare, "p")
      local br = vim.system({ "git", "-C", bare, "init", "--bare" }, { text = true, env = ISOLATED_GIT_ENV }):wait()
      assert.are.equal(0, br.code)
      local dbare = fs_fast.discover(bare, "git")
      assert.False(dbare.is_inside_worktree)
      assert.are_not.equal("", dbare.git_dir)

      -- S2b: Broken gitfile does not report is_inside_worktree = true
      local broken = track_temp_dir(string.format("%s/neogit-broken-gf-%d", base, vim.uv.hrtime()))
      vim.fn.mkdir(broken, "p")
      vim.fn.writefile({ "gitdir: ./does-not-exist" }, broken .. "/.git")
      local dbroken = fs_fast.discover(broken, "git")
      assert.False(dbroken.is_inside_worktree)

      -- S1: Directory junction/symlink inside Repo A pointing to Repo B resolves to Repo B (matching git rev-parse)
      local repoA = make_temp_repo("neogit-sym-a")
      local repoB = make_temp_repo("neogit-sym-b")
      local link_path = repoA .. "/link_to_b"
      local ok_link = vim.uv.fs_symlink(repoB, link_path, { dir = true, junction = true })
      if ok_link then
        local d_link = fs_fast.discover(link_path, "git")
        local git_top = vim.trim(
          vim.system({ "git", "-C", link_path, "rev-parse", "--show-toplevel" }, { text = true }):wait().stdout or ""
        )
        assert.True(d_link.is_inside_worktree)
        assert.are.equal(vim.fs.normalize(git_top):lower(), vim.fs.normalize(d_link.worktree_root):lower())
        vim.uv.fs_rmdir(link_path)
      end
    end)

    it("CommitView passes --no-show-signature when verify_commit=false even with log.showSignature=true", function()
      local CommitViewBuffer = require("neogit.buffers.commit_view")
      local config = require("neogit.config")
      local dir, run_git = make_temp_repo("neogit-nosig")
      run_git("config", "log.showSignature", "true")
      Repo.instance(dir, { skip_refresh = true })

      local orig_verify = config.values.commit_view.verify_commit
      config.values.commit_view.verify_commit = false
      local ok, cv = pcall(CommitViewBuffer.new, "HEAD")
      config.values.commit_view.verify_commit = orig_verify

      assert.True(ok)
      assert.is_not_nil(cv.commit_info)
      assert.are.equal(run_git("rev-parse", "HEAD"), cv.commit_info.oid)
    end)

    it("git.config bypasses unified snapshot under GIT_CONFIG env override", function()
      local dir, run_git = make_temp_repo("neogit-envcfg")
      run_git("config", "neogit.onlylocal", "from_repo")
      local alt_cfg = track_temp_dir(dir .. "-altcfg")
      vim.fn.mkdir(alt_cfg, "p")
      local alt_file = alt_cfg .. "/custom.gitconfig"
      vim.fn.writefile({ "[neogit]", "\tonlylocal = from_env" }, alt_file)

      Repo.instance(dir, { skip_refresh = true })
      assert.are.equal("from_repo", git.config.get("neogit.onlylocal").value)

      local prev_env = vim.env.GIT_CONFIG
      vim.env.GIT_CONFIG = alt_file
      local env_val = git.config.get("neogit.onlylocal").value
      local loc_val = git.config.get_local("neogit.onlylocal").value
      vim.env.GIT_CONFIG = prev_env

      assert.are.equal("from_env", env_val)
      -- Real `git config --local` rejects combining --local with GIT_CONFIG (exit 129 -> empty value)
      assert.are.equal("", loc_val)
    end)

    it("Buffer lazy line/diff highlights paint newly visible lines when scrolling", function()
      local Buffer = require("neogit.lib.buffer")
      local Ui = require("neogit.lib.ui")
      local rows = {}
      for i = 1, 400 do
        rows[i] = Ui.text("+added line " .. i, { line_hl = "NeogitDiffAdd" })
      end
      local buf = Buffer.create {
        name = "NeogitLazyScrollTest",
        kind = "replace",
        render = function()
          return { Ui.col(rows) }
        end,
      }
      -- Before scrolling to line 400, line 399 (0-based) is not painted yet; after _paint_lazy_highlights(380, 399), it must be painted!
      local ns = buf.namespaces.default
      local before_marks = vim.api.nvim_buf_get_extmarks(buf.handle, ns, { 399, 0 }, { 399, -1 }, {})
      assert.are.equal(0, #before_marks)

      buf:_paint_lazy_highlights(380, 399)
      local after_marks = vim.api.nvim_buf_get_extmarks(buf.handle, ns, { 399, 0 }, { 399, -1 }, {})
      assert.True(#after_marks >= 1)
      buf:close()
    end)

    it("failed git status preserves last known good repo state, clears _meta_cache, and invokes callbacks", function()
      local dir = make_temp_repo("neogit-status-fail")
      vim.fn.writefile({ "line 1", "dirty edit", "line 3" }, dir .. "/file1.txt")

      local repo = Repo.instance(dir, { skip_refresh = true })
      local done1 = false
      repo:dispatch_refresh {
        source = "test1",
        callback = function()
          done1 = true
        end,
      }
      assert.True(vim.wait(5000, function() return done1 end, 5))
      assert.are.equal(1, #repo.state.unstaged.items)
      assert.is_not_nil(repo._meta_cache)

      -- Corrupt .git/index so `git status` exits non-zero
      local idx_path = repo.worktree_git_dir .. "/index"
      local fd = assert(vim.uv.fs_open(idx_path, "w", 438))
      vim.uv.fs_write(fd, "CORRUPT_INDEX_DATA", 0)
      vim.uv.fs_close(fd)

      local done2 = false
      repo:dispatch_refresh {
        source = "test2",
        callback = function()
          done2 = true
        end,
      }
      assert.True(vim.wait(5000, function() return done2 end, 5))
      -- Last good state must be preserved (not wiped empty) and _meta_cache invalidated
      assert.are.equal(1, #repo.state.unstaged.items)
      assert.is_nil(repo._meta_cache)
    end)
  end)
end)
