local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local plugin_root = vim.fs.dirname(vim.fs.dirname(script))
local nested = vim.env.PATCHFORK_TEST_CHILD == "1"
local fixture = nested and vim.env.PATCHFORK_TEST_DIR or vim.fn.tempname()
local repo = fixture .. "/repo"
local folder = fixture .. "/folder"
local messages = {}

vim.notify = function(message)
  table.insert(messages, message)
end

local function submit(request)
  local prompt = vim.api.nvim_get_current_buf()
  local config = vim.api.nvim_win_get_config(0)
  assert(config.anchor == "NE" and config.focusable)
  vim.api.nvim_buf_set_lines(prompt, 0, -1, false, { request })
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(prompt, "n")) do
    if mapping.lhs:upper() == "<C-S>" then
      mapping.callback()
      return
    end
  end
  error("Prompt did not open")
end

local function open_visual(keys)
  vim.cmd.normal({ bang = true, args = { keys } })
  local mapping = vim.api.nvim_replace_termcodes("<Plug>(PatchforkEdit)", true, false, true)
  vim.api.nvim_feedkeys(mapping, "mx", false)
end

local function queue_contents()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local config = vim.api.nvim_win_get_config(win)
    if config.relative == "editor" and config.anchor == "NE" and not config.focusable then
      return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n")
    end
  end
  return ""
end

local function wait_for_idle()
  assert(vim.wait(3000, function() return queue_contents() == "" end), queue_contents())
  assert(#vim.api.nvim_list_wins() == 1, "A completed job opened an extra window")
end

local function spinner_text(buf)
  local namespace = vim.api.nvim_get_namespaces()["patchfork.jobs"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, { details = true })) do
    if mark[4].virt_text then
      assert(mark[4].virt_text_pos == "inline" and mark[4].sign_text)
      return mark[4].virt_text[1][1], mark[2]
    end
  end
end

local function git(...)
  local result = vim.system({ "git", "-C", repo, ... }, { text = true }):wait()
  assert(result.code == 0, result.stderr)
end

local function set_up_fixture()
  vim.fn.mkdir(repo, "p")
  vim.fn.mkdir(folder, "p")
  vim.fn.mkdir(fixture .. "/bin", "p")
  vim.fn.writefile({ "before", "second" }, repo .. "/example.txt")
  vim.fn.writefile({ "untracked before", "second" }, repo .. "/test.cpp")
  vim.fn.writefile({ "plain before", "second" }, folder .. "/example.txt")
  git("init", "-q")
  git("add", "example.txt")
  git("-c", "user.name=Patchfork", "-c", "user.email=patchfork@example.test", "commit", "-qm", "baseline")
  local shims = {
    codex = [[
#!/bin/sh
set -eu
printf '%s\n' "$@" > "$PATCHFORK_TEST_DIR/argv"
cat > "$PATCHFORK_TEST_DIR/prompt"
while test -e "$PATCHFORK_TEST_DIR/gate"; do sleep 0.05; done
if test -e "$PATCHFORK_TEST_DIR/fail"; then
  echo 'fixture agent failed' >&2
  exit 7
fi
if grep -q 'first untracked edit' "$PATCHFORK_TEST_DIR/prompt"; then
  printf 'untracked after\nsecond\n' > test.cpp
  exit 0
fi
if grep -q 'second untracked edit' "$PATCHFORK_TEST_DIR/prompt"; then
  printf 'untracked after both\nsecond\n' > test.cpp
  exit 0
fi
printf 'after codex\nsecond\n' > example.txt
]],
    claude = [[
#!/bin/sh
set -eu
printf '%s\n' "$@" > "$PATCHFORK_TEST_DIR/argv"
printf 'after claude\nsecond\n' > example.txt
]],
  }
  for name, contents in pairs(shims) do
    local path = fixture .. "/bin/" .. name
    vim.fn.writefile(vim.split(vim.trim(contents), "\n"), path)
    assert(vim.uv.fs_chmod(path, 448))
  end
  vim.env.PATH = fixture .. "/bin:" .. vim.env.PATH
  vim.env.PATCHFORK_TEST_DIR = fixture
  vim.env.XDG_STATE_HOME = fixture .. "/state"
end

local function assert_lock_blocks_child()
  local child = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", script }, {
    env = { PATCHFORK_TEST_CHILD = "1" },
    text = true,
  }):wait(3000)
  assert(child.code == 0, child.stderr)
end

local function verify()
  if not nested then
    set_up_fixture()
  end
  vim.opt.runtimepath:prepend(plugin_root)
  vim.cmd.runtime("plugin/patchfork.lua")
  if nested then
    vim.cmd.edit("example.txt")
    vim.cmd.PatchforkEdit()
    submit("wait for the other process")
    assert(queue_contents():find("Queued (lock)", 1, true), queue_contents())
    assert(not spinner_text(vim.api.nvim_get_current_buf()))
    return
  end

  vim.cmd.cd(repo)
  vim.cmd.edit("example.txt")
  local source = vim.api.nvim_get_current_buf()
  require("patchfork").setup({ check = { "touch", fixture .. "/unexpected-check" } })
  vim.cmd.PatchforkLink({ "codex", "parent thread" })
  local notifications = #messages
  vim.fn.writefile({}, fixture .. "/gate")
  open_visual("ggVj")
  submit("make the edit")
  assert(vim.wait(3000, function()
    return vim.fn.filereadable(fixture .. "/prompt") == 1
  end), vim.inspect(messages))
  assert_lock_blocks_child()
  vim.fn.delete(fixture .. "/gate")

  wait_for_idle()
  assert(#messages == notifications, vim.inspect(messages))
  assert(vim.api.nvim_buf_get_lines(source, 0, 1, false)[1] == "after codex")
  local argv = vim.fn.readfile(fixture .. "/argv")
  assert(argv[#argv - 1] == "parent thread" and argv[#argv] == "-", vim.inspect(argv))
  assert(not vim.list_contains(argv, "--skip-git-repo-check"))
  local prompt = table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n")
  assert(prompt:find("example.txt (lines 1–2)", 1, true) and prompt:find("before\nsecond", 1, true))
  assert(prompt:find("without running tests, lint, or other verification commands", 1, true))
  assert(not prompt:find("function prototype", 1, true))
  assert(not vim.uv.fs_stat(fixture .. "/unexpected-check"))

  vim.fn.writefile({}, fixture .. "/fail")
  vim.cmd.PatchforkEdit()
  submit("test error handling")
  wait_for_idle()
  assert(messages[#messages]:find("exit 7", 1, true) and messages[#messages]:find("fixture agent failed", 1, true))
  assert(not vim.uv.fs_stat(".git/patchfork.lock"))
  vim.cmd.PatchforkLink({ "claude", "parent-claude" })
  vim.cmd.PatchforkEdit()
  submit("test the Claude adapter")
  wait_for_idle()
  assert(vim.api.nvim_buf_get_lines(source, 0, 1, false)[1] == "after claude")
  argv = vim.fn.readfile(fixture .. "/argv")
  assert(argv[1] == "-p" and argv[3] == "acceptEdits" and argv[4] == "--resume")
  assert(argv[5] == "parent-claude" and argv[6] == "--fork-session")
  assert(not vim.uv.fs_stat(".git/patchfork.lock"))

  vim.api.nvim_set_current_buf(source)
  vim.api.nvim_buf_set_lines(source, 0, 1, false, { "unsaved" })
  vim.cmd.PatchforkEdit()
  submit("test dirty buffer handling")
  assert(messages[#messages]:find("Save modified", 1, true), vim.inspect(messages))
  assert(vim.fn.readfile("example.txt")[1] == "after claude")

  vim.fn.delete(fixture .. "/fail")
  vim.fn.delete(fixture .. "/prompt")
  vim.cmd.edit({ bang = true })
  git("restore", "--", "example.txt")
  vim.cmd.edit("test.cpp")
  local untracked = vim.api.nvim_get_current_buf()
  local select, input = vim.ui.select, vim.ui.input
  vim.ui.select = function(_, _, callback) callback("codex") end
  vim.ui.input = function(_, callback) callback("untracked-session") end
  vim.cmd.PatchforkLink()
  vim.ui.select, vim.ui.input = select, input
  assert(not messages[#messages]:find("untracked%-session"))
  assert(vim.wait(3000, function() return messages[#messages]:find("untracked%-session") end))

  vim.fn.writefile({}, fixture .. "/gate")
  vim.cmd.PatchforkEdit()
  submit("first untracked edit")
  assert(vim.wait(3000, function()
    return vim.fn.filereadable(fixture .. "/prompt") == 1
  end), vim.inspect(messages))
  vim.cmd.PatchforkEdit()
  submit("second untracked edit")
  local queue = queue_contents()
  assert(queue:find("Running", 1, true) and queue:find("Queued", 1, true), queue)
  assert(queue:find("first untracked edit", 1, true) and queue:find("second untracked edit", 1, true), queue)
  local symbol, row = spinner_text(untracked)
  assert(symbol and row == 0)
  assert(vim.wait(3000, function() return spinner_text(untracked) ~= symbol end))
  assert(vim.fn.readfile("test.cpp")[1] == "untracked before")
  vim.fn.delete(fixture .. "/gate")
  wait_for_idle()
  assert(vim.api.nvim_buf_get_lines(untracked, 0, 1, false)[1] == "untracked after both")
  prompt = table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n")
  assert(prompt:find("Selected text:\nuntracked after\n", 1, true), prompt)
  assert(queue_contents() == "" and not spinner_text(untracked))

  vim.fn.writefile({ "int main() { return 0; }", "int helper() { return 1; }" }, "test.cpp")
  vim.cmd.checktime()
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  open_visual("V")
  submit("add a prototype for this function")
  wait_for_idle()
  prompt = table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n")
  assert(prompt:find("put it above main() in the same file", 1, true), prompt)
  assert(prompt:find("A requested prototype may go outside the selection", 1, true), prompt)
  assert(prompt:find("Selected text:\nint helper() { return 1; }", 1, true), prompt)

  vim.fn.writefile({ "left abc right", "left xyz right" }, "selection.txt")
  vim.cmd.edit("selection.txt")
  vim.api.nvim_win_set_cursor(0, { 1, 5 })
  open_visual("v2l")
  submit("edit the highlighted characters")
  wait_for_idle()
  prompt = table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n")
  assert(prompt:find("byte column 6 on the first line to byte column 8", 1, true), prompt)
  assert(prompt:find("Selected text:\nabc\n\nRequest:", 1, true), prompt)

  vim.api.nvim_win_set_cursor(0, { 1, 5 })
  open_visual("\022j2l")
  submit("edit the highlighted block")
  wait_for_idle()
  prompt = table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n")
  assert(prompt:find("Visual block with endpoints at screen columns 6 and 8", 1, true), prompt)
  assert(prompt:find("Selected text:\nabc\nxyz\n\nRequest:", 1, true), prompt)

  assert(vim.uv.fs_mkdir(".git/patchfork.lock", 448))
  vim.api.nvim_win_set_cursor(0, { 1, 5 })
  open_visual("v2l")
  submit("edit after the selection changes")
  assert(queue_contents():find("Queued (lock)", 1, true), queue_contents())
  vim.fn.writefile({ "left def right", "left xyz right" }, "selection.txt")
  assert(vim.uv.fs_rmdir(".git/patchfork.lock"))
  wait_for_idle()
  assert(messages[#messages]:find("The highlighted lines changed", 1, true), vim.inspect(messages))
  assert(table.concat(vim.fn.readfile(fixture .. "/prompt"), "\n") == prompt)

  vim.fn.delete(fixture .. "/prompt")
  vim.cmd.cd(folder)
  vim.cmd.edit(vim.fs.joinpath(folder, "example.txt"))
  vim.cmd.PatchforkLink({ "codex", "plain-session" })
  vim.fn.writefile({}, fixture .. "/gate")
  vim.cmd.PatchforkEdit()
  submit("edit outside a Git repository")
  assert(vim.wait(3000, function()
    return vim.fn.filereadable(fixture .. "/prompt") == 1
  end), vim.inspect(messages))
  assert_lock_blocks_child()
  vim.fn.delete(fixture .. "/gate")
  wait_for_idle()
  assert(vim.api.nvim_get_current_line() == "after codex")
  argv = vim.fn.readfile(fixture .. "/argv")
  assert(argv[#argv - 2] == "--skip-git-repo-check" and argv[#argv - 1] == "plain-session")
  assert(not vim.uv.fs_stat(vim.fs.joinpath(vim.fn.stdpath("state"), "patchfork",
    vim.fn.sha256(vim.uv.fs_realpath(folder)), "patchfork.lock")))
  assert(not vim.uv.fs_stat(".git"))

  vim.env.PATH = fixture .. "/bin"
  assert(vim.fn.executable("git") == 0)
  vim.cmd.PatchforkLink({ "claude", "plain-claude" })
  vim.cmd.PatchforkEdit()
  submit("edit without Git available")
  wait_for_idle()
  assert(vim.api.nvim_get_current_line() == "after claude")
end

local ok, err = xpcall(verify, debug.traceback)
if not nested then
  vim.cmd.cd(plugin_root)
  vim.fn.delete(fixture, "rf")
end
if not ok then
  io.stderr:write(err .. "\n")
  vim.cmd("cquit 1")
end
if not nested then
  print("Patchfork smoke passed")
end
