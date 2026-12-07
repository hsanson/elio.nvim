vim.opt.runtimepath:prepend(vim.fn.getcwd())
local lsp = require('elio.lsp')
local original_get_clients = vim.lsp.get_clients
local original_detach = vim.lsp.buf_detach_client
local original_attach = vim.lsp.buf_attach_client
local original_factory = vim.lsp.protocol.make_client_capabilities
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local supported = root .. '/elio-ipc'
vim.fn.writefile({ '#!/bin/sh', 'printf "elio ipc\\n--origin-id\\n"' }, supported)
vim.fn.setfperm(supported, 'rwxr-xr-x')
local basic = root .. '/elio-basic'
vim.fn.writefile({ '#!/bin/sh', 'printf "  --chooser-file <FILE>\\n"' }, basic)
vim.fn.setfperm(basic, 'rwxr-xr-x')
local old = root .. '/source a.lua'
local new = root .. '/destination b.lua'
local calls = {}
local clients = {}

local function client(id, options, registrations)
  return {
    id = id,
    server_capabilities = { workspace = { fileOperations = options or {} } },
    registrations = registrations or {},
    notify = function(_, method, params)
      calls[#calls + 1] = { id = id, method = method, params = params }
    end,
  }
end

local function check_ids(method, source, destination, subtree, expected)
  local ids = {}
  for _, match in ipairs(lsp.clients(method, source, destination, subtree)) do
    ids[#ids + 1] = match.id
  end
  assert(vim.deep_equal(ids, expected), vim.inspect({ got = ids, expected = expected }))
end

local ok, err = xpcall(function()
  -- Neovim 0.11 does not include fileOperations in its default capabilities.
  vim.lsp.protocol.make_client_capabilities = function(...)
    local capabilities = original_factory(...)
    capabilities.workspace.fileOperations = nil
    return capabilities
  end
  require('elio').setup({ binary = supported })
  vim.cmd.runtime('plugin/elio.lua')
  local operations = vim.lsp.protocol.make_client_capabilities().workspace.fileOperations
  for _, key in ipairs({ 'dynamicRegistration', 'didRename', 'didDelete', 'willRename', 'willDelete' }) do
    assert(operations[key] == true, 'capability not advertised: ' .. key)
  end
  require('elio').setup({ binary = basic })
  assert(vim.lsp.protocol.make_client_capabilities().workspace.fileOperations == nil,
    'chooser-only binary advertised LSP file operations')
  require('elio').setup({ binary = supported })

  local rename = 'workspace/didRenameFiles'
  local delete = 'workspace/didDeleteFiles'
  local file_filter = { filters = { { scheme = 'file', pattern = { glob = '**/*.lua', matches = 'file' } } } }
  local folder_filter = { filters = { { pattern = { glob = '**/src', matches = 'folder' } } } }
  clients = {
    client(9, { didRename = file_filter, didDelete = file_filter }),
    client(2, { didRename = { filters = { { pattern = { glob = '**/DESTINATION B.LUA', options = { ignoreCase = true } } } } } }),
    client(3, { didRename = { filters = { { scheme = 'untitled', pattern = { glob = '**/*.lua' } } } } }),
    client(4, { didRename = folder_filter }),
    client(5, { didRename = { filters = { { pattern = { glob = '**/*.rs' } } } } }),
    client(6, {}),
    client(7, {}, { [rename] = { { method = rename, registerOptions = file_filter } } }),
    client(8, {}, { workspace = { { method = rename, registerOptions = folder_filter } } }),
  }
  vim.lsp.get_clients = function() return { clients[1], clients[2], clients[3], clients[4], clients[5], clients[6], clients[7], clients[8], clients[1] } end
  check_ids(rename, old, new, false, { 2, 7, 9 })
  check_ids(delete, old, nil, false, { 9 })
  check_ids(delete, root .. '/other.rs', new, false, {})
  check_ids(rename, root .. '/src', root .. '/elsewhere', true, { 4, 8 })
  check_ids(rename, old, new, true, { 2 })

  lsp.notify({ kind = 'move', subtree = false }, old, new)
  assert(#calls == 3)
  for _, call in ipairs(calls) do
    assert(call.method == rename)
    assert(vim.deep_equal(call.params, { files = { { oldUri = vim.uri_from_fname(old), newUri = vim.uri_from_fname(new) } } }))
  end
  assert(vim.deep_equal(vim.tbl_map(function(call) return call.id end, calls), { 2, 7, 9 }))
  calls = {}
  lsp.notify({ kind = 'trash', subtree = false }, old)
  assert(#calls == 1 and calls[1].id == 9 and calls[1].method == delete)
  assert(vim.deep_equal(calls[1].params, { files = { { uri = vim.uri_from_fname(old) } } }))
  calls = {}
  lsp.notify({ kind = 'rename', subtree = true }, root .. '/src', root .. '/dst')
  assert(vim.deep_equal(vim.tbl_map(function(call) return call.id end, calls), { 4, 8 }))
  assert(vim.deep_equal(calls[1].params, { files = { { oldUri = vim.uri_from_fname(root .. '/src'), newUri = vim.uri_from_fname(root .. '/dst') } } }))
  calls = {}
  lsp.notify({ kind = 'failed' }, old, new)
  assert(#calls == 0)

  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, old)
  local other = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(other, root .. '/collision')
  local lifecycle = {}
  vim.lsp.get_clients = function(filter)
    assert(filter and filter.bufnr == buf and filter._uninitialized)
    return { { id = 11 }, { id = 12 } }
  end
  vim.lsp.buf_detach_client = function(b, id)
    lifecycle[#lifecycle + 1] = { 'close', id, vim.uri_from_bufnr(b) }
  end
  vim.lsp.buf_attach_client = function(b, id)
    lifecycle[#lifecycle + 1] = { 'open', id, vim.uri_from_bufnr(b) }
  end
  local renamed, rename_err = lsp.rename_buffer(buf, new)
  assert(renamed, rename_err)
  assert(vim.deep_equal(lifecycle, {
    { 'close', 11, vim.uri_from_fname(old) }, { 'close', 12, vim.uri_from_fname(old) },
    { 'open', 11, vim.uri_from_fname(new) }, { 'open', 12, vim.uri_from_fname(new) },
  }))
  lifecycle = {}
  local failed = lsp.rename_buffer(buf, vim.api.nvim_buf_get_name(other))
  assert(not failed and vim.api.nvim_buf_get_name(buf) == new)
  assert(vim.deep_equal(lifecycle, {
    { 'close', 11, vim.uri_from_fname(new) }, { 'close', 12, vim.uri_from_fname(new) },
    { 'open', 11, vim.uri_from_fname(new) }, { 'open', 12, vim.uri_from_fname(new) },
  }))
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.api.nvim_buf_delete(other, { force = true })
  vim.fn.delete(root, 'rf')
end, debug.traceback)

vim.lsp.get_clients = original_get_clients
vim.lsp.buf_detach_client = original_detach
vim.lsp.buf_attach_client = original_attach
vim.lsp.protocol.make_client_capabilities = original_factory
if not ok then error(err) end
print('elio LSP operation checks passed')
