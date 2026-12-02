local M = {}
local uv = vim.uv
local jobs_view = require("patchfork.jobs_view")
local jobs = {}
local timer
local frame = 0

local config = {
  instructions = "Make the requested edit directly in this folder. Keep it focused on the request and leave changes uncommitted.",
}

local adapters = {
  codex = function(id, _, workspace)
    local argv = {
      "codex",
      "exec",
      "--cd",
      workspace.root,
      "--sandbox",
      "workspace-write",
      "-c",
      'approval_policy="never"',
      "fork",
    }
    if not workspace.git then
      table.insert(argv, "--skip-git-repo-check")
    end
    return vim.list_extend(argv, { id, "-" })
  end,
  claude = function(id, prompt)
    return { "claude", "-p", "--permission-mode", "acceptEdits", "--resume", id, "--fork-session", prompt }
  end,
}

function M.setup(opts)
  if opts and opts.instructions then
    config.instructions = opts.instructions
  end
end

local function notify(message, level)
  vim.notify(message, level, { title = "Patchfork" })
end

local function run(argv, opts, done)
  local ok, err = pcall(vim.system, argv, vim.tbl_extend("force", { text = true }, opts), function(result)
    vim.schedule(function()
      done(result)
    end)
  end)
  if not ok then
    vim.schedule(function()
      done({ code = 1, stderr = tostring(err) })
    end)
  end
end

local function workspace_for_buffer()
  local name = vim.api.nvim_buf_get_name(0)
  local cwd = vim.fn.getcwd()
  cwd = uv.fs_realpath(cwd) or cwd
  local path
  if name ~= "" and vim.bo.buftype == "" then
    path = uv.fs_realpath(name) or name
  end
  local directory = path and vim.fs.dirname(path) or cwd
  local root, git_dir
  if vim.fn.executable("git") == 1 and uv.fs_stat(directory) then
    local ok, result = pcall(function()
      return vim.system({ "git", "rev-parse", "--show-toplevel", "--absolute-git-dir" }, {
        cwd = directory,
        text = true,
      }):wait()
    end)
    if ok and result.code == 0 then
      root, git_dir = unpack(vim.split(result.stdout, "\n", { trimempty = true }))
      root = uv.fs_realpath(root) or root
    end
  end
  root = root or (path and vim.fs.relpath(cwd, path) and cwd) or directory
  local metadata = git_dir or vim.fs.joinpath(vim.fn.stdpath("state"), "patchfork", vim.fn.sha256(root))
  return {
    root = root,
    git = git_dir ~= nil,
    metadata = metadata,
    binding = vim.fs.joinpath(metadata, "patchfork-session.json"),
    lock = vim.fs.joinpath(metadata, "patchfork.lock"),
  }
end

local function valid_session(session)
  return type(session) == "table"
    and adapters[session.harness] ~= nil
    and type(session.id) == "string"
    and session.id ~= ""
    and not session.id:match("^%-")
    and not session.id:match("%c")
end

local function read_binding(workspace)
  local ok, session = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(workspace.binding), "\n"))
  end)
  if ok and valid_session(session) then
    return session
  end
end

local function bind(workspace, harness, id)
  local session = { harness = harness, id = vim.trim(id or "") }
  if not valid_session(session) then
    notify("Usage: :PatchforkLink <codex|claude> <session ID or name>", vim.log.levels.ERROR)
    return
  end
  if not workspace.git then
    local ok, err = pcall(vim.fn.mkdir, workspace.metadata, "p", 448)
    if not ok then
      notify("Could not create Patchfork state directory. " .. tostring(err), vim.log.levels.ERROR)
      return
    end
  end
  local contents = vim.json.encode(session) .. "\n"
  local fd, path = uv.fs_mkstemp(workspace.binding .. ".XXXXXX")
  if not fd then
    notify("Could not save session link. " .. tostring(path), vim.log.levels.ERROR)
    return
  end
  local written, err = uv.fs_write(fd, contents, 0)
  local closed, close_err = uv.fs_close(fd)
  local saved
  if written == #contents and closed then
    saved, err = uv.fs_rename(path, workspace.binding)
  end
  if not saved then
    uv.fs_unlink(path)
    notify("Could not save session link. " .. tostring(err or close_err or "Incomplete write"), vim.log.levels.ERROR)
    return
  end
  notify(("Saved %s session link for %q."):format(harness, session.id))
end

function M.link(args)
  local workspace = workspace_for_buffer()
  if #args > 0 then
    bind(workspace, args[1], table.concat(args, " ", 2))
    return
  end
  vim.ui.select({ "codex", "claude" }, { prompt = "Link an agent session" }, function(harness)
    if harness then
      vim.ui.input({ prompt = "Session ID or name: " }, function(id)
        if id then
          vim.schedule(function()
            vim.cmd.redraw()
            bind(workspace, harness, id)
          end)
        end
      end)
    end
  end)
end

local function buffer_path(workspace, buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name ~= "" and vim.bo[buf].buftype == "" then
    return vim.fs.relpath(workspace.root, uv.fs_realpath(name) or name)
  end
end

local function workspace_buffers(workspace)
  return vim.tbl_filter(function(buf)
    return vim.api.nvim_buf_is_loaded(buf) and buffer_path(workspace, buf) ~= nil
  end, vim.api.nvim_list_bufs())
end

local function reload_buffers(workspace)
  for _, buf in ipairs(workspace_buffers(workspace)) do
    if not vim.bo[buf].modified then
      local autoread = vim.bo[buf].autoread
      vim.bo[buf].autoread = true
      pcall(vim.cmd.checktime, { args = { tostring(buf) } })
      if vim.api.nvim_buf_is_valid(buf) then
        vim.bo[buf].autoread = autoread
      end
    end
  end
end

local function read_target(filename)
  local stat, err, code = uv.fs_stat(filename)
  if not stat then
    if code == "ENOENT" then
      return ""
    end
    return nil, err
  end
  if stat.type ~= "file" then
    return nil, "Target is not a regular file."
  end
  local file, open_err = io.open(filename, "rb")
  if not file then
    return nil, open_err
  end
  local contents, read_err = file:read("*a")
  file:close()
  return contents, read_err
end

local function workspace_has_unsaved_buffers(workspace)
  for _, buf in ipairs(workspace_buffers(workspace)) do
    if vim.bo[buf].modified then
      return true
    end
  end
  return false
end

local function remove_job(job)
  jobs_view.clear(job)
  for index, pending in ipairs(jobs) do
    if pending == job then
      table.remove(jobs, index)
      break
    end
  end
  if #jobs == 0 and timer then
    timer:stop()
    timer:close()
    timer = nil
  end
  jobs_view.render(jobs, frame)
end

local function execute(job)
  local workspace, session, path = job.workspace, job.session, job.path
  local function finish()
    reload_buffers(workspace)
    local removed, err = uv.fs_rmdir(workspace.lock)
    if not removed then
      notify("Could not release the workspace lock. " .. tostring(err), vim.log.levels.ERROR)
    end
    remove_job(job)
  end

  reload_buffers(workspace)
  local filename = vim.fs.joinpath(workspace.root, path)
  local contents, read_error = read_target(filename)
  if not contents then
    notify("Could not read " .. path .. ". " .. tostring(read_error), vim.log.levels.ERROR)
    vim.schedule(finish)
    return
  end
  local first, last = jobs_view.range(job)
  local saved_lines = vim.split(contents:gsub("\r\n", "\n"), "\n", { plain = true })
  first = math.min(first, #saved_lines)
  last = math.max(first, math.min(last, #saved_lines))
  local target = job.is_range and ("lines %d–%d"):format(first, last) or ("line %d"):format(first)
  local selected = vim.list_slice(saved_lines, first, last)
  if job.selection and not vim.deep_equal(selected, job.selection.lines) then
    notify("The highlighted lines changed before this edit started. Select the code again.", vim.log.levels.WARN)
    vim.schedule(finish)
    return
  end

  local parts = {
    job.instructions,
    "Apply the edit without running tests, lint, or other verification commands.",
    ("Target file: %s (%s)"):format(path, target),
  }
  local c_family = job.filetype == "c" or job.filetype == "cpp"
  if c_family then
    parts[#parts + 1] = "When the request calls for a function prototype, put it above main() in the same file and in "
      .. "the correct scope. Use the existing prototype section above main(), or place it immediately before main() "
      .. "if there is no such section. Keep the function definition at the requested location. If the file has no "
      .. "main(), follow its declaration conventions. Follow any placement the user explicitly requests."
  end
  if job.selection then
    selected = job.selection.text
    parts[#parts + 1] = job.selection.location .. " Keep the edit within the highlighted text."
  elseif job.is_range then
    parts[#parts + 1] = "Keep the edit within the selected lines."
  end
  if job.is_range and c_family then
    parts[#parts] = parts[#parts] .. " A requested prototype may go outside the selection to follow the placement rule above."
  end
  local prompt = table.concat(vim.list_extend(parts, {
    "Selected text:\n" .. table.concat(selected, "\n"),
    "Request:\n" .. job.request,
  }), "\n\n")

  local argv = adapters[session.harness](session.id, prompt, workspace)
  local stdin = session.harness == "codex" and prompt or nil
  run(argv, { cwd = workspace.root, stdin = stdin }, function(agent)
    finish()
    if agent.code ~= 0 or (agent.signal or 0) ~= 0 then
      local details = vim.trim(agent.stderr or "")
      if details == "" then
        details = vim.trim(agent.stdout or "")
      end
      local message = ("%s edit failed for %s (exit %d)."):format(session.harness, path, agent.code)
      local reason = details:match("[^\r\n]+$")
      if reason then
        message = message .. " " .. reason
      end
      notify(message, vim.log.levels.ERROR)
    end
  end)
end

local function dispatch()
  local seen = {}
  for _, job in ipairs(vim.list_slice(jobs)) do
    local workspace = job.workspace
    if not job.running and not seen[workspace.lock] then
      if workspace_has_unsaved_buffers(workspace) then
        job.waiting = "Waiting for save"
      else
        local locked, err, code = uv.fs_mkdir(workspace.lock, 448)
        if locked then
          job.running = true
          execute(job)
        elseif code == "EEXIST" then
          job.waiting = "Queued (lock)"
        else
          notify("Could not lock the workspace. " .. tostring(err), vim.log.levels.ERROR)
          remove_job(job)
        end
      end
    end
    seen[workspace.lock] = true
  end
  frame = frame + 1
  jobs_view.render(jobs, frame)
end

local function enqueue(job)
  if vim.fn.executable(job.session.harness) ~= 1 then
    notify(job.session.harness .. " is not on PATH.", vim.log.levels.ERROR)
    return
  end
  if workspace_has_unsaved_buffers(job.workspace) then
    notify("Save modified workspace buffers before starting Patchfork.", vim.log.levels.ERROR)
    return
  end
  jobs_view.track(job)
  table.insert(jobs, job)
  if not timer then
    timer = uv.new_timer()
    timer:start(100, 100, vim.schedule_wrap(dispatch))
  end
  dispatch()
end

local function prompt_window(session, submit)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local width = math.max(1, math.min(62, vim.o.columns - 4))
  local height = math.max(1, math.min(5, vim.o.lines - 4))
  local row = #jobs > 0 and math.min(#jobs + 4, math.max(1, vim.o.lines - height - 3)) or 1
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    anchor = "NE",
    row = row,
    col = vim.o.columns - 1,
    width = width,
    height = height,
    border = "rounded",
    title = " " .. session.harness .. " · " .. session.id .. " ",
    footer = width > 37 and " Ctrl-S or Esc then Enter to run " or " Ctrl-S to run ",
    zindex = 55,
  })
  local function run_prompt()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if text ~= "" then
      vim.cmd.stopinsert()
      vim.api.nvim_win_close(win, true)
      submit(text)
    end
  end
  vim.keymap.set({ "n", "i" }, "<C-s>", run_prompt, { buffer = buf })
  vim.keymap.set("n", "<CR>", run_prompt, { buffer = buf })
  vim.keymap.set("n", "q", function()
    vim.api.nvim_win_close(win, true)
  end, { buffer = buf })
  vim.cmd.startinsert()
end

function M.edit(first, last, is_range, selection)
  local workspace = workspace_for_buffer()
  local session = read_binding(workspace)
  if not session then
    notify("Link a session with :PatchforkLink first.", vim.log.levels.ERROR)
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  local path = buffer_path(workspace, buf)
  if not path then
    notify("Open a file before starting an edit.", vim.log.levels.ERROR)
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local filetype = vim.bo[buf].filetype
  if filetype == "" then
    filetype = vim.filetype.match({ filename = path })
  end
  prompt_window(session, function(request)
    if not vim.api.nvim_buf_is_loaded(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      notify("The selected buffer changed. Open the prompt again.", vim.log.levels.ERROR)
      return
    end
    enqueue({
      workspace = workspace,
      session = session,
      buf = buf,
      path = path,
      filetype = filetype,
      first = first,
      last = last,
      is_range = is_range,
      selection = selection,
      request = request,
      instructions = config.instructions,
    })
  end)
end

function M.visual()
  local mode = vim.fn.mode()
  local anchor, cursor = vim.fn.getpos("v"), vim.fn.getpos(".")
  local opts = { type = mode }
  local region = vim.fn.getregionpos(anchor, cursor, opts)
  if #region == 0 then
    return
  end
  local start_pos, end_pos = region[1][1], region[#region][2]
  local first, last = start_pos[2], end_pos[2]
  local selection
  if mode ~= "V" then
    local location
    if mode == "v" then
      location = ("The highlight runs from byte column %d on the first line to byte column %d on the last line.")
        :format(start_pos[3], end_pos[3])
    else
      local left, right = vim.fn.virtcol("v"), vim.fn.virtcol(".")
      location = ("Visual block with endpoints at screen columns %d and %d."):format(left, right)
    end
    selection = {
      lines = vim.api.nvim_buf_get_lines(0, first - 1, last, false),
      text = vim.fn.getregion(anchor, cursor, opts),
      location = location,
    }
  end
  vim.cmd.normal({ bang = true, args = { "\27" } })
  M.edit(first, last, true, selection)
end

return M
