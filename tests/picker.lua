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
  '[ "$1" = "--chooser-file" ] || exit 2',
  'printf "%s" "$3" > "$ELIO_TEST_START"',
  '[ "$ELIO_TEST_CANCEL" = 1 ] && exit 1',
  '[ "$ELIO_TEST_WAIT" = 1 ] && IFS= read -r ignored',
  'cat "$ELIO_TEST_LIST" > "$2"',
}, executable)
vim.fn.setfperm(executable, 'rwxr-xr-x')
vim.env.PATH = root .. ':' .. vim.env.PATH
vim.env.ELIO_TEST_LIST = root .. '/selected'
vim.env.ELIO_TEST_START = root .. '/start'

local function choose(mode, paths, cancel, start)
  vim.fn.writefile(paths, vim.env.ELIO_TEST_LIST)
  vim.env.ELIO_TEST_CANCEL = cancel and '1' or '0'
  local job = assert(elio.open(mode, start or directory))
  local term = vim.api.nvim_get_current_buf()
  assert(vim.wait(3000, function() return not vim.api.nvim_buf_is_valid(term) end, 10), 'elio did not exit: ' .. job)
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
assert(vim.wait(3000, function() return not vim.api.nvim_buf_is_valid(shortcut_term) end, 10), 'terminal shortcut did not exit: ' .. shortcut_job)
assert(#vim.api.nvim_list_wins() == before_shortcut + 1)
assert(vim.api.nvim_buf_get_name(0) == first)
vim.env.ELIO_TEST_WAIT = '0'

choose('edit', { first, second })
local entries = vim.fn.getqflist()
assert(#entries == 2 and vim.fn.bufname(entries[1].bufnr) == first and vim.fn.bufname(entries[2].bufnr) == second)
vim.cmd.cclose()

local previous = vim.api.nvim_buf_get_name(0)
choose('edit', { first }, true)
assert(vim.api.nvim_buf_get_name(0) == previous)

elio.setup({ open_for_directories = true })
vim.fn.writefile({ first }, vim.env.ELIO_TEST_LIST)
vim.env.ELIO_TEST_CANCEL = '0'
vim.cmd.edit(directory)
local term = vim.api.nvim_get_current_buf()
assert(vim.wait(3000, function() return not vim.api.nvim_buf_is_valid(term) end, 10), 'directory chooser did not exit')
assert(vim.api.nvim_buf_get_name(0) == first)

vim.fn.delete(root, 'rf')
print('elio picker checks passed')
