vim.opt.runtimepath:prepend(vim.fn.getcwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local executable = root .. '/elio'
vim.fn.writefile({
  '#!/bin/sh',
  'printf "%s" "$ELIO_HEALTH_VERSION"',
  'if [ "$ELIO_HEALTH_FAIL" = 1 ]; then exit 2; fi',
}, executable)
vim.fn.setfperm(executable, 'rwxr-xr-x')
local old_path = vim.env.PATH
vim.env.PATH = root

local function report()
  vim.cmd('checkhealth elio')
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  vim.cmd('bwipeout!')
  return text
end

local ok, err = pcall(function()
  vim.env.ELIO_HEALTH_VERSION = 'elio 1.9.0'
  local healthy = report()
  assert(healthy:find('Neovim ' .. vim.version().major, 1, true), healthy)
  assert(healthy:find('OK elio 1.9.0', 1, true), healthy)

  vim.env.ELIO_HEALTH_VERSION = 'elio 1.8.9'
  local outdated = report()
  assert(outdated:find('elio 1.9.0+ required', 1, true), outdated)

  vim.env.ELIO_HEALTH_VERSION = 'elio 1.9.0-rc1'
  assert(report():find('elio 1.9.0+ required', 1, true))

  vim.env.ELIO_HEALTH_VERSION = 'unknown version'
  assert(report():find('Unrecognized elio version', 1, true))

  vim.env.ELIO_HEALTH_FAIL = '1'
  assert(report():find('elio --version failed', 1, true))
  vim.env.ELIO_HEALTH_FAIL = '0'

  vim.fn.setfperm(executable, 'rw-r--r--')
  assert(report():find('elio executable not found in PATH', 1, true))
end)
vim.env.PATH = old_path
vim.fn.delete(root, 'rf')
if not ok then error(err) end
print('elio health checks passed')
