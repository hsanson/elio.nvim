if vim.g.loaded_elio_nvim then return end
vim.g.loaded_elio_nvim = true

vim.api.nvim_create_user_command('Elio', function(opts)
  require('elio').open(opts.args ~= '' and opts.args or 'edit')
end, {
  nargs = '?',
  complete = function() return { 'edit', 'split', 'vsplit', 'tab', 'quickfix' } end,
  desc = 'Open elio file chooser',
})
