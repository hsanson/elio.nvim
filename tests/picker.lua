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

-- A real terminal job exercises the chooser-file contract without requiring a TUI driver.
local executable = root .. '/elio'
vim.fn.writefile({
  '#!/bin/sh',
  'if [ "$1" = --version ]; then echo 1.9.0; exit 0; fi',
  'if [ "$1" = --help ]; then echo "--origin-id <ID>"; echo "elio ipc"; exit 0; fi',
  'if [ "$1" = ipc ]; then',
  '  [ "$ELIO_TEST_IPC_FAIL" = 1 ] && exit 2',
  '  IFS= read -r hello',
  '  printf "start\\n" >> "$ELIO_TEST_IPC_LOG"',
  '  printf \'%s\\n\' \'{"version":1,"type":"ready","connection_id":"test","capabilities":["events","preflight"],"reconciliation_required":false}\'',
  '  while IFS= read -r ignored; do :; done',
  '  printf "stop\\n" >> "$ELIO_TEST_IPC_LOG"',
  '  exit 0',
  'fi',
  '[ "$1" = "--origin-id" ] && [ -n "$2" ] && [ "$3" = "--chooser-file" ] || exit 2',
  'printf "%s" "$5" > "$ELIO_TEST_START"',
  '[ "$ELIO_TEST_CANCEL" = 1 ] && exit 1',
  '[ "$ELIO_TEST_WAIT" = 1 ] && IFS= read -r ignored',
  'cat "$ELIO_TEST_LIST" > "$4"',
}, executable)
vim.fn.setfperm(executable, 'rwxr-xr-x')
local configured = root .. '/configured elio'
vim.fn.writefile({
  '#!/bin/sh',
  'echo "$1" >> "$ELIO_TEST_CONFIG_LOG"',
  'exec ' .. vim.fn.shellescape(executable) .. ' "$@"',
}, configured)
vim.fn.setfperm(configured, 'rwxr-xr-x')
local basic = root .. '/basic elio'
vim.fn.writefile({
  '#!/bin/sh',
  'if [ "$1" = --help ]; then',
  '  [ "$ELIO_TEST_HELP_FAIL" = 1 ] && exit 2',
  '  echo "--chooser-file <FILE>"',
  '  [ "$ELIO_TEST_PARTIAL" = 1 ] && echo "elio ipc"',
  '  exit 0',
  'fi',
  'if [ "$1" = --version ]; then echo 1.9.0; exit 0; fi',
  'printf "%s\\n" "$1" >> "$ELIO_TEST_BASIC_LOG"',
  '[ "$1" = --chooser-file ] && [ "$#" -eq 3 ] || exit 2',
  '[ "$ELIO_TEST_CANCEL" = 1 ] && exit 1',
  'cat "$ELIO_TEST_LIST" > "$2"',
}, basic)
vim.fn.setfperm(basic, 'rwxr-xr-x')
vim.env.PATH = root .. ':' .. vim.env.PATH
vim.env.ELIO_TEST_LIST = root .. '/selected'
vim.env.ELIO_TEST_START = root .. '/start'
vim.env.ELIO_TEST_IPC_LOG = root .. '/ipc-log'
vim.fn.writefile({}, vim.env.ELIO_TEST_IPC_LOG)
vim.env.ELIO_TEST_CONFIG_LOG = root .. '/configured-log'
vim.env.ELIO_TEST_BASIC_LOG = root .. '/basic-log'
vim.fn.writefile({}, vim.env.ELIO_TEST_BASIC_LOG)

local function choose(mode, paths, cancel, start)
  vim.fn.writefile(paths, vim.env.ELIO_TEST_LIST)
  vim.env.ELIO_TEST_CANCEL = cancel and '1' or '0'
  local original_defer, drain = vim.defer_fn
  if cancel then
    vim.defer_fn = function(callback, delay)
      if delay == 250 then drain = callback; return end
      return original_defer(callback, delay)
    end
  end
  local job = assert(elio.open(mode, start or directory))
  local term = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  if cancel then
    assert(vim.wait(1000, function() return drain ~= nil end, 10), 'terminal exit was not observed')
    assert(vim.wait(1000, function() return not vim.api.nvim_win_is_valid(win) end, 10),
      'cancelled terminal remained visible until IPC drain')
    assert(not vim.api.nvim_buf_is_valid(term), 'exited terminal buffer remained visible')
    vim.defer_fn = original_defer
    drain()
  end
  assert(vim.wait(3000, function()
    local records = vim.fn.readfile(vim.env.ELIO_TEST_IPC_LOG)
    return not vim.api.nvim_buf_is_valid(term) and records[#records] == 'stop'
  end, 10), 'elio session did not finish: ' .. job)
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
elio.setup({ binary = executable })
vim.env.ELIO_TEST_IPC_FAIL = '1'
notified = nil
vim.notify = function(message) notified = message end
assert(elio.open('edit', directory) == nil, 'failed advertised IPC launched chooser')
vim.notify = notify
vim.env.ELIO_TEST_IPC_FAIL = nil
assert(notified and notified:find('IPC helper did not become ready', 1, true),
  'advertised IPC failure did not stop the chooser')
elio.setup({ binary = configured, open_for_directories = true })
vim.fn.writefile({ first }, vim.env.ELIO_TEST_LIST)
vim.env.ELIO_TEST_CANCEL = '0'
vim.cmd.edit(directory)
local term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(term) and vim.api.nvim_buf_get_name(0) == first
end, 10), 'directory chooser did not finish')
local health_ok, health_error, health_warn = vim.health.ok, vim.health.error, vim.health.warn
local health_results = {}
vim.health.ok = function(message) health_results[#health_results + 1] = message end
vim.health.error = function(message) health_results[#health_results + 1] = 'error: ' .. message end
vim.health.warn = function(message) health_results[#health_results + 1] = 'warn: ' .. message end
require('elio.health').check()
assert(health_results[#health_results - 1] == 'elio 1.9.0', 'health did not check the configured binary')
assert(health_results[#health_results] == 'elio IPC coordination supported', 'health missed IPC support')
assert(vim.deep_equal(vim.fn.readfile(vim.env.ELIO_TEST_CONFIG_LOG),
  { '--help', 'ipc', '--origin-id', '--version', '--help' }),
  'IPC, chooser, help, or health bypassed the configured binary')

elio.setup({ binary = basic })
vim.fn.writefile({ second }, vim.env.ELIO_TEST_LIST)
local basic_job = assert(elio.open('edit', directory))
local basic_term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(basic_term) and vim.api.nvim_buf_get_name(0) == second
end, 10), 'chooser-only elio did not open the selected file: ' .. basic_job)
assert(vim.deep_equal(vim.fn.readfile(vim.env.ELIO_TEST_BASIC_LOG), { '--chooser-file' }),
  'chooser-only elio started IPC or received --origin-id')
health_results = {}
require('elio.health').check()
assert(health_results[#health_results]:find('warn: elio IPC unavailable', 1, true),
  'health did not warn about chooser-only mode')

vim.env.ELIO_TEST_PARTIAL = '1' -- the helper alone is not enough without --origin-id
vim.fn.writefile({ first }, vim.env.ELIO_TEST_LIST)
basic_job = assert(elio.open('edit', directory))
basic_term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(basic_term) and vim.api.nvim_buf_get_name(0) == first
end, 10), 'partial IPC support did not fall back: ' .. basic_job)
assert(vim.deep_equal(vim.fn.readfile(vim.env.ELIO_TEST_BASIC_LOG),
  { '--chooser-file', '--chooser-file' }), 'partial IPC support attempted coordination')
vim.env.ELIO_TEST_PARTIAL = nil
vim.env.ELIO_TEST_CANCEL = '1'
local before_cancel = vim.api.nvim_buf_get_name(0)
basic_job = assert(elio.open('edit', directory))
basic_term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function()
  return not vim.api.nvim_buf_is_valid(basic_term) and vim.api.nvim_buf_get_name(0) == before_cancel
end, 10), 'chooser-only cancellation did not return to the current buffer: ' .. basic_job)
vim.env.ELIO_TEST_CANCEL = '0'
assert(vim.deep_equal(vim.fn.readfile(vim.env.ELIO_TEST_BASIC_LOG),
  { '--chooser-file', '--chooser-file', '--chooser-file' }), 'chooser-only cancellation attempted IPC')

vim.env.ELIO_TEST_HELP_FAIL = '1'
notified = nil
vim.notify = function(message) notified = message end
assert(elio.open('edit', directory) == nil, 'failed help probe launched chooser')
vim.notify = notify
assert(notified and notified:find('could not check --help', 1, true), 'failed help probe did not report an error')
health_results = {}
require('elio.health').check()
assert(health_results[#health_results]:find('error: elio --help failed', 1, true),
  'health did not report failed capability inspection')
vim.env.ELIO_TEST_HELP_FAIL = nil
vim.health.ok, vim.health.error, vim.health.warn = health_ok, health_error, health_warn

assert(vim.wait(1000, function()
  local starts, stops = 0, 0
  for _, record in ipairs(vim.fn.readfile(vim.env.ELIO_TEST_IPC_LOG)) do
    if record == 'start' then starts = starts + 1 end
    if record == 'stop' then stops = stops + 1 end
  end
  return starts == 7 and stops == 7
end, 10), 'IPC helpers leaked or launched more than once per chooser')

vim.fn.delete(root, 'rf')
print('elio picker checks passed')
