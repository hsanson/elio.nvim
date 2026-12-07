if vim.g.loaded_elio_nvim then return end
vim.g.loaded_elio_nvim = true

-- Install before LSP clients initialize; already-running clients need a restart.
local make_capabilities = vim.lsp.protocol.make_client_capabilities
vim.lsp.protocol.make_client_capabilities = function(...)
  local capabilities = make_capabilities(...)
  if require('elio').has_ipc() ~= true then return capabilities end
  local operations = capabilities.workspace.fileOperations or {}
  capabilities.workspace.fileOperations = operations
  operations.dynamicRegistration = true
  operations.didRename = true
  operations.didDelete = true
  operations.willRename = true
  operations.willDelete = true
  return capabilities
end

vim.api.nvim_create_user_command('Elio', function(opts)
  require('elio').open(opts.args ~= '' and opts.args or 'edit')
end, {
  nargs = '?',
  complete = function() return { 'edit', 'split', 'vsplit', 'tab', 'quickfix' } end,
  desc = 'Open elio file chooser',
})
