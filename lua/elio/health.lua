local M = {}

function M.check()
  vim.health.start('elio.nvim')
  local binary = require('elio').binary

  local nvim = vim.version()
  local current = ('%d.%d.%d'):format(nvim.major, nvim.minor, nvim.patch)
  if vim.fn.has('nvim-0.11') == 1 then
    vim.health.ok('Neovim ' .. current)
  else
    vim.health.error('Neovim 0.11.0+ required (found ' .. current .. ')')
  end

  if vim.fn.executable(binary) ~= 1 then
    vim.health.error('elio executable not found: ' .. binary, 'Set require("elio").setup({ binary = ... }) or add it to PATH')
    return
  end

  local output = vim.trim(vim.fn.system({ binary, '--version' }))
  if vim.v.shell_error ~= 0 then
    vim.health.error('elio --version failed: ' .. output)
    return
  end
  local version = vim.version.parse(output)
  if not version then
    vim.health.error('Unrecognized elio version: ' .. output)
  elseif vim.version.ge(version, { 1, 9, 0 }) then
    vim.health.ok('elio ' .. tostring(version))
  else
    vim.health.error('elio 1.9.0+ required (found ' .. tostring(version) .. ')')
  end

  local ipc = require('elio').has_ipc()
  if ipc then
    vim.health.ok('elio IPC coordination supported')
  elseif ipc == false then
    vim.health.warn('elio IPC unavailable; chooser only (no buffer or LSP file-operation sync)')
  else
    vim.health.error('elio --help failed; cannot determine IPC support')
  end
end

return M
