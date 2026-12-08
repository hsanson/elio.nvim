vim.opt.runtimepath:prepend(vim.fn.getcwd())
local elio = require('elio')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local first = root .. '/first file.txt'
local second = root .. '/second.txt'
local directory = root .. '/directory'
vim.fn.mkdir(directory, 'p')
vim.fn.writefile({ 'first' }, first)
vim.fn.writefile({ 'second' }, second)

-- A real terminal job exercises the chooser-file contract without a TUI driver.
local executable = root .. '/elio'
vim.fn.writefile({
  '#!/bin/sh',
  'if [ "$1" = --version ]; then echo 1.9.0; exit 0; fi',
  '[ "$1" = --chooser-file ] && [ "$#" -eq 3 ] || exit 2',
  'printf "%s" "$3" > "$ELIO_TEST_START"',
  '[ -n "$ELIO_TEST_DELETE_A" ] && rm -f "$ELIO_TEST_DELETE_A" "$ELIO_TEST_DELETE_B"',
  '[ "$ELIO_TEST_WAIT" = 1 ] && IFS= read -r ignored',
  '[ "$ELIO_TEST_CANCEL" = 1 ] && exit 1',
  'cat "$ELIO_TEST_LIST" > "$2"',
}, executable)
vim.fn.setfperm(executable, 'rwxr-xr-x')
local configured = root .. '/configured elio'
vim.fn.writefile({
  '#!/bin/sh',
  'echo "$1" >> "$ELIO_TEST_CONFIG_LOG"',
  'exec ' .. vim.fn.shellescape(executable) .. ' "$@"',
}, configured)
vim.fn.setfperm(configured, 'rwxr-xr-x')
vim.env.PATH = root .. ':' .. vim.env.PATH
vim.env.ELIO_TEST_LIST = root .. '/selected'
vim.env.ELIO_TEST_START = root .. '/start'
vim.env.ELIO_TEST_CONFIG_LOG = root .. '/configured-log'

local function choose(mode, paths, cancel, start)
  vim.fn.writefile(paths, vim.env.ELIO_TEST_LIST)
  vim.env.ELIO_TEST_CANCEL = cancel and '1' or '0'
  local job = assert(elio.open(mode, start or directory))
  local term = vim.api.nvim_get_current_buf()
  assert(vim.wait(3000, function() return not vim.api.nvim_buf_is_valid(term) end, 10),
    'elio session did not finish: ' .. job)
end

vim.cmd.edit(first)
choose('edit', { second }, false, directory)
assert(vim.api.nvim_buf_get_name(0) == second)
assert(table.concat(vim.fn.readfile(vim.env.ELIO_TEST_START)) == vim.fn.fnamemodify(directory, ':p'))

local windows = #vim.api.nvim_list_wins()
choose('split', { first })
assert(#vim.api.nvim_list_wins() == windows + 1)
assert(vim.api.nvim_buf_get_name(0) == first)

local tabs = #vim.api.nvim_list_tabpages()
choose('tab', { second })
assert(#vim.api.nvim_list_tabpages() == tabs + 1)
assert(vim.api.nvim_buf_get_name(0) == second)

vim.env.ELIO_TEST_WAIT = '1'
vim.fn.writefile({ first }, vim.env.ELIO_TEST_LIST)
local before_shortcut = #vim.api.nvim_list_wins()
local shortcut_job = assert(elio.open('edit', directory))
local shortcut_term = vim.api.nvim_get_current_buf()
local shortcut = vim.fn.maparg('<C-v>', 't', false, true)
assert(type(shortcut.callback) == 'function', 'terminal shortcut missing')
shortcut.callback()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(shortcut_term) and #vim.api.nvim_list_wins() == before_shortcut + 1
end, 10), 'terminal shortcut did not finish: ' .. shortcut_job)
assert(vim.api.nvim_buf_get_name(0) == first)
vim.env.ELIO_TEST_WAIT = '0'

choose('edit', { first, second })
local entries = vim.fn.getqflist()
assert(#entries == 2 and vim.fn.bufname(entries[1].bufnr) == first and vim.fn.bufname(entries[2].bufnr) == second)
vim.cmd.cclose()

local previous = vim.api.nvim_buf_get_name(0)
choose('edit', { first }, true)
assert(vim.api.nvim_buf_get_name(0) == previous)

local notified
local notify = vim.notify
vim.notify = function(message) notified = message end
elio.setup({ binary = root .. '/missing elio' })
assert(elio.open('edit', directory) == nil, 'missing configured binary started elio')
vim.notify = notify
assert(notified and notified:find(root .. '/missing elio', 1, true), 'missing binary error omitted its path')

elio.setup({ binary = configured, open_for_directories = true })
vim.fn.writefile({ first }, vim.env.ELIO_TEST_LIST)
vim.env.ELIO_TEST_CANCEL = '0'
vim.cmd.edit(directory)
local term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(term) and vim.api.nvim_buf_get_name(0) == first
end, 10), 'directory chooser did not finish')
local health_ok, health_error = vim.health.ok, vim.health.error
local health_results = {}
vim.health.ok = function(message) health_results[#health_results + 1] = message end
vim.health.error = function(message) health_results[#health_results + 1] = 'error: ' .. message end
require('elio.health').check()
assert(health_results[#health_results] == 'elio 1.9.0', 'health did not check the configured binary')
assert(vim.deep_equal(vim.fn.readfile(vim.env.ELIO_TEST_CONFIG_LOG),
  { '--chooser-file', '--version' }), 'chooser or health bypassed the configured binary')
vim.health.ok, vim.health.error = health_ok, health_error

local missing_a = root .. '/missing a.txt'
local missing_b = root .. '/missing b.txt'
local new_file = root .. '/new file.txt'
vim.fn.writefile({ 'a' }, missing_a)
vim.fn.writefile({ 'b' }, missing_b)
local buf_a = vim.fn.bufadd(missing_a)
local buf_b = vim.fn.bufadd(missing_b)
vim.fn.bufload(buf_a)
vim.fn.bufload(buf_b)
vim.api.nvim_buf_set_lines(buf_a, 0, -1, false, { 'unsaved changes' })
local new_buf = vim.fn.bufadd(new_file)
vim.fn.bufload(new_buf)
assert(vim.fn.filereadable(new_file) == 0)
vim.env.ELIO_TEST_DELETE_A = missing_a
vim.env.ELIO_TEST_DELETE_B = missing_b
local warnings = {}
local checktime = vim.cmd.checktime
local checks = 0
vim.cmd.checktime = function(...)
  checks = checks + 1
  return checktime(...)
end
vim.notify = function(message, level)
  if level == vim.log.levels.WARN then warnings[#warnings + 1] = message end
end
choose('edit', { first }, true)
assert(checks == 1, ':checktime was not invoked on cancellation')
assert(#warnings == 1 and warnings[1]:find(missing_a, 1, true)
  and warnings[1]:find(missing_b, 1, true)
  and not warnings[1]:find(new_file, 1, true), 'missing files were not reported once')
assert(vim.api.nvim_buf_get_lines(buf_a, 0, -1, false)[1] == 'unsaved changes', 'modified buffer was overwritten')
assert(vim.api.nvim_buf_get_name(buf_a) == missing_a, 'buffer was retargeted')

local missing_success = root .. '/removed on success.txt'
vim.fn.writefile({ 'present' }, missing_success)
local success_buf = vim.fn.bufadd(missing_success)
vim.fn.bufload(success_buf)
vim.env.ELIO_TEST_DELETE_A = missing_success
vim.env.ELIO_TEST_DELETE_B = missing_success
warnings = {}
choose('edit', { second })
assert(checks == 2, ':checktime was not invoked on successful exit')
assert(#warnings == 1 and warnings[1]:find(missing_success, 1, true),
  'successful exit did not warn about the missing file')
assert(vim.api.nvim_buf_get_name(success_buf) == missing_success, 'missing buffer was retargeted')
vim.cmd.checktime = checktime
vim.notify = notify
vim.env.ELIO_TEST_DELETE_A = nil
vim.env.ELIO_TEST_DELETE_B = nil

vim.fn.delete(root, 'rf')
print('elio picker checks passed')
