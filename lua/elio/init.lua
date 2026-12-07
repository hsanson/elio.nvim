local M = {}
M.binary = 'elio'
local sync = require('elio.sync')
local active

local commands = { edit = 'edit', split = 'split', vsplit = 'vsplit', tab = 'tabedit' }
function M.has_ipc()
  local ok, help = pcall(vim.fn.system, { M.binary, '--help' })
  if not ok or vim.v.shell_error ~= 0 then return nil end
  return help:find('elio ipc', 1, true) ~= nil
    and help:find('--origin-id', 1, true) ~= nil
end

local function close_float(session)
  if vim.api.nvim_win_is_valid(session.win) then
    vim.api.nvim_win_close(session.win, true)
  end
  if vim.api.nvim_buf_is_valid(session.buf) then
    vim.api.nvim_buf_delete(session.buf, { force = true })
  end
end

local function finish(session, code)
  if session.ipc then sync.stop(session.ipc) end
  close_float(session)

  local ok, paths = pcall(vim.fn.readfile, session.output)
  os.remove(session.output)
  if code ~= 0 then -- elio uses a nonzero exit status for cancellation
    active = nil
    return
  end
  if not ok then
    vim.notify('elio: could not read chooser output', vim.log.levels.ERROR)
    active = nil
    return
  end

  local files = {}
  for _, path in ipairs(paths) do
    if vim.fn.filereadable(path) == 1 then
      files[#files + 1] = path
    end
  end
  if #files ~= #paths then
    vim.notify('elio: skipped directories or unavailable files', vim.log.levels.WARN)
  end
  if #files == 0 then active = nil; return end

  if vim.api.nvim_win_is_valid(session.origin) then
    vim.api.nvim_set_current_win(session.origin)
  end
  active = nil
  if #paths > 1 or session.mode == 'quickfix' then
    local items = {}
    for _, path in ipairs(files) do
      items[#items + 1] = { filename = path, lnum = 1 }
    end
    vim.fn.setqflist({}, 'r', { title = 'elio selection', items = items })
    vim.cmd.copen()
  else
    local ok_open, err = pcall(vim.cmd, commands[session.mode] .. ' ' .. vim.fn.fnameescape(files[1]))
    if not ok_open then vim.notify('elio: ' .. err, vim.log.levels.ERROR) end
  end
end

--- Open elio at the current file (or cwd), then edit the chosen file.
--- mode: edit, split, vsplit, tab, or quickfix. path: optional starting file/directory.
function M.open(mode, path)
  mode = mode or 'edit'
  if not commands[mode] and mode ~= 'quickfix' then
    vim.notify('elio: invalid open mode: ' .. tostring(mode), vim.log.levels.ERROR)
    return
  end
  if active then
    if vim.api.nvim_win_is_valid(active.win) then vim.api.nvim_set_current_win(active.win) end
    return active.job
  end
  local binary = M.binary
  if vim.fn.executable(binary) ~= 1 then
    vim.notify('elio executable not found: ' .. binary, vim.log.levels.ERROR)
    return
  end

  if path then
    path = vim.fn.fnamemodify(path, ':p')
    if vim.fn.filereadable(path) ~= 1 and vim.fn.isdirectory(path) ~= 1 then
      vim.notify('elio: path does not exist: ' .. path, vim.log.levels.ERROR)
      return
    end
  else
    local current = vim.api.nvim_buf_get_name(0)
    path = vim.fn.filereadable(current) == 1 and current or vim.fn.getcwd()
  end

  active = { win = vim.api.nvim_get_current_win() } -- reserve the session while checking support
  local has_ipc = M.has_ipc()
  if has_ipc == nil then
    active = nil
    vim.notify('elio: could not check --help for IPC support', vim.log.levels.ERROR)
    return
  end
  local ipc
  if has_ipc then
    ipc = sync.start(binary)
    if not ipc then
      active = nil
      vim.notify('elio: IPC helper did not become ready; elio not started', vim.log.levels.ERROR)
      return
    end
  end

  local width = math.max(1, math.floor(vim.o.columns * 0.9))
  local height = math.max(1, math.floor((vim.o.lines - 2) * 0.9))
  local buf = vim.api.nvim_create_buf(false, true)
  local origin = vim.api.nvim_get_current_win()
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.floor((vim.o.lines - 2 - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = 'minimal',
    border = 'rounded',
  })
  local session = { buf = buf, win = win, origin = origin, output = vim.fn.tempname(), mode = mode, ipc = ipc }
  active = session
  local args = { binary }
  if ipc then
    args[#args + 1] = '--origin-id'
    args[#args + 1] = ipc.origin_id
  end
  vim.list_extend(args, { '--chooser-file', session.output, path })
  local job = vim.fn.jobstart(args, {
    term = true,
    on_exit = function(_, code)
      if ipc then
        vim.schedule(function() close_float(session) end)
        vim.defer_fn(function() finish(session, code) end, 250) -- drain events published just before exit
      else
        vim.schedule(function() finish(session, code) end)
      end
    end,
  })
  if job <= 0 then
    finish(session, job)
    vim.notify('elio: failed to start', vim.log.levels.ERROR)
    return
  end
  session.job = job

  for key, target in pairs({ ['<C-v>'] = 'vsplit', ['<C-x>'] = 'split', ['<C-t>'] = 'tab', ['<C-q>'] = 'quickfix' }) do
    vim.keymap.set('t', key, function()
      session.mode = target
      vim.api.nvim_chan_send(job, '\r') -- elio's chooser confirms with Enter
    end, { buffer = buf, desc = 'Open elio selection in ' .. target })
  end
  vim.cmd.startinsert()
  return job
end

--- Call early in init.lua when replacing netrw for directories.
function M.setup(opts)
  opts = opts or {}
  if opts.binary ~= nil then
    assert(type(opts.binary) == 'string' and opts.binary ~= '', 'elio: binary must be a nonempty string')
    M.binary = opts.binary
  end
  local group = vim.api.nvim_create_augroup('elio', { clear = true })
  if not opts.open_for_directories then return end

  vim.g.loaded_netrw = 1
  vim.g.loaded_netrwPlugin = 1
  local ready = vim.v.vim_did_enter == 1
  local function open_directory(buf)
    if not ready or active then return end
    local path = vim.api.nvim_buf_get_name(buf)
    if path ~= '' and vim.fn.isdirectory(path) == 1 then M.open('edit', path) end
  end
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    callback = function(event) open_directory(event.buf) end,
  })
  if ready then
    vim.schedule(function() open_directory(vim.api.nvim_get_current_buf()) end)
  else
    vim.api.nvim_create_autocmd('UIEnter', {
      group = group,
      once = true,
      callback = function()
        ready = true
        vim.schedule(function() open_directory(vim.api.nvim_get_current_buf()) end)
      end,
    })
  end
end

return M
