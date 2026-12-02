local M = {}
local api = vim.api
local namespace = api.nvim_create_namespace("patchfork.jobs")
local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local panel, window

function M.track(job)
  job.mark = api.nvim_buf_set_extmark(job.buf, namespace, job.first - 1, 0, {
    end_row = job.last - 1,
    end_col = 0,
    right_gravity = false,
  })
end

function M.range(job)
  if api.nvim_buf_is_loaded(job.buf) then
    local mark = api.nvim_buf_get_extmark_by_id(job.buf, namespace, job.mark, { details = true })
    if #mark > 0 then
      return mark[1] + 1, mark[3].end_row + 1
    end
  end
  return job.first, job.last
end

function M.clear(job)
  if api.nvim_buf_is_valid(job.buf) then
    api.nvim_buf_del_extmark(job.buf, namespace, job.mark)
  end
end

function M.render(jobs, frame)
  if window and api.nvim_win_is_valid(window)
    and (#jobs == 0 or api.nvim_win_get_tabpage(window) ~= api.nvim_get_current_tabpage()) then
    api.nvim_win_close(window, true)
    window = nil
  end
  if #jobs == 0 then
    return
  end

  local symbol = spinner[frame % #spinner + 1]
  local lines = {}
  local limit = math.max(1, vim.o.lines - vim.o.cmdheight - 4)
  for index, job in ipairs(jobs) do
    local first, last = M.range(job)
    local state = job.running and (symbol .. " Running") or (job.waiting or "Queued")
    if index <= limit then
      lines[index] = ("%s  %s:%d  %s"):format(state, job.path, first, job.request:match("^[^\n]+") or "")
        :gsub("%c", " ")
    end
    if job.running and api.nvim_buf_is_loaded(job.buf) then
      api.nvim_buf_set_extmark(job.buf, namespace, first - 1, 0, {
        id = job.mark,
        end_row = last - 1,
        end_col = 0,
        right_gravity = false,
        strict = false,
        virt_text = { { symbol .. " Editing  ", "DiagnosticInfo" } },
        virt_text_pos = "inline",
        sign_text = symbol,
        sign_hl_group = "DiagnosticInfo",
      })
    end
  end
  if #jobs > limit then
    lines[limit] = ("%d more jobs"):format(#jobs - limit + 1)
  end

  if not panel or not api.nvim_buf_is_valid(panel) then
    panel = api.nvim_create_buf(false, true)
  end
  api.nvim_buf_set_lines(panel, 0, -1, false, lines)
  local width = 1
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  local config = {
    relative = "editor",
    anchor = "NE",
    row = 1,
    col = vim.o.columns - 1,
    width = math.max(1, math.min(math.max(16, width), 56, vim.o.columns - 2)),
    height = #lines,
    border = "rounded",
    title = (" Patchfork · %d "):format(#jobs),
    focusable = false,
    zindex = 45,
  }
  if window and api.nvim_win_is_valid(window) then
    api.nvim_win_set_config(window, config)
  else
    window = api.nvim_open_win(panel, false, config)
    vim.wo[window].wrap = false
  end
end

return M
