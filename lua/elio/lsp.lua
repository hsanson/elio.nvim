local M = {}

local function matches(filter, source, destination, subtree)
  if filter.scheme and filter.scheme ~= 'file' then return false end
  local pattern = filter.pattern
  if not pattern or (pattern.matches and pattern.matches ~= (subtree and 'folder' or 'file')) then
    return false
  end
  local glob = pattern.glob
  if type(glob) ~= 'string' then return false end
  local ignore_case = pattern.options and pattern.options.ignoreCase
  if ignore_case then glob = glob:lower() end
  local ok, compiled = pcall(vim.glob.to_lpeg, glob)
  if not ok then return false end
  local function path_matches(path)
    return path and compiled:match(ignore_case and path:lower() or path) ~= nil
  end
  return path_matches(source) or path_matches(destination)
end

local function registered(options, source, destination, subtree)
  if type(options) ~= 'table' or type(options.filters) ~= 'table' then return false end
  for _, filter in ipairs(options.filters) do
    if matches(filter, source, destination, subtree) then return true end
  end
  return false
end

local function dynamic_matches(registrations, method, source, destination, subtree)
  for _, registration in ipairs(registrations or {}) do
    if registration.method == method
        and registered(registration.registerOptions, source, destination, subtree) then
      return true
    end
  end
  return false
end

--- Return each active client registered for this completed file operation once.
function M.clients(method, source, destination, subtree)
  local result, seen = {}, {}
  local capability = method == 'workspace/didRenameFiles' and 'didRename'
    or method == 'workspace/didDeleteFiles' and 'didDelete'
    or method == 'workspace/willRenameFiles' and 'willRename'
    or method == 'workspace/willDeleteFiles' and 'willDelete'
  if not capability then return result end
  if capability == 'didDelete' or capability == 'willDelete' then destination = nil end
  for _, client in ipairs(vim.lsp.get_clients()) do
    if not seen[client.id] then
      local operations = vim.tbl_get(client.server_capabilities, 'workspace', 'fileOperations')
      local registrations = client.registrations or {}
      local eligible = (operations and registered(operations[capability], source, destination, subtree))
        or dynamic_matches(registrations[method], method, source, destination, subtree)
        or dynamic_matches(registrations.workspace, method, source, destination, subtree)
      if eligible then
        seen[client.id] = true
        result[#result + 1] = client
      end
    end
  end
  table.sort(result, function(a, b) return a.id < b.id end)
  return result
end

--- Notify only after elio has reported a completed operation and buffers have been updated.
function M.notify(item, source, destination)
  local rename = item.kind == 'rename' or item.kind == 'move'
  local method = rename and 'workspace/didRenameFiles'
    or (item.kind == 'trash' or item.kind == 'permanent_delete') and 'workspace/didDeleteFiles'
  if not method then return end
  local old_uri = vim.uri_from_fname(source)
  local files = rename and { { oldUri = old_uri, newUri = vim.uri_from_fname(destination) } }
    or { { uri = old_uri } }
  for _, client in ipairs(M.clients(method, source, rename and destination or nil, item.subtree)) do
    client:notify(method, { files = files })
  end
end

local waiting_writes = {}

function M.clear_write(buf)
  local pending = waiting_writes[buf]
  if not pending then return end
  if pending.write then vim.api.nvim_del_autocmd(pending.write) end
  vim.api.nvim_del_autocmd(pending.wipe)
  waiting_writes[buf] = nil
  vim.b[buf].elio_write_pending = nil
  vim.bo[buf].buftype = ''
end

local function after_rename(buf, destination)
  local expected = vim.uv.fs_stat(destination)
  local pending = waiting_writes[buf]
  if not expected then M.clear_write(buf); return end
  if pending then pending.expected = expected; return end

  -- ponytail: acwrite until first save; remove when Neovim exposes a non-writing BF_NOTEDITED reset.
  pending = { expected = expected }
  waiting_writes[buf] = pending
  vim.b[buf].elio_write_pending = true
  vim.bo[buf].buftype = 'acwrite'

  local function on_write()
    local current = vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf))
    if not current then
      M.clear_write(buf)
      return vim.api.nvim_buf_call(buf, function() vim.cmd('write') end)
    end
    local original = pending.expected
    if current.dev ~= original.dev or current.ino ~= original.ino
        or current.size ~= original.size or current.mtime.sec ~= original.mtime.sec
        or current.mtime.nsec ~= original.mtime.nsec then
      error('elio: destination changed since rename; refusing to overwrite', 0)
    end
    vim.api.nvim_del_autocmd(pending.write)
    pending.write = nil
    vim.bo[buf].buftype = ''
    local ok, err = pcall(vim.api.nvim_buf_call, buf, function() vim.cmd('write!') end)
    if not ok then
      vim.bo[buf].buftype = 'acwrite'
      pending.write = vim.api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = on_write })
      error(err, 0)
    end
    M.clear_write(buf)
  end
  pending.write = vim.api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = on_write })
  pending.wipe = vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf, once = true, callback = function() waiting_writes[buf] = nil end,
  })
end

--- Close the old textDocument URI before changing the name; reopen under the new URI.
function M.rename_buffer(buf, destination)
  local previous_name = vim.api.nvim_buf_get_name(buf)
  local clients = vim.lsp.get_clients({ bufnr = buf, _uninitialized = true })
  for _, client in ipairs(clients) do
    vim.lsp.buf_detach_client(buf, client.id)
  end
  local ok, err = pcall(vim.api.nvim_buf_set_name, buf, destination)
  for _, client in ipairs(clients) do
    vim.lsp.buf_attach_client(buf, client.id)
  end
  if ok then
    local previous = vim.fn.bufnr(previous_name)
    if previous > 0 and previous ~= buf and not vim.api.nvim_buf_is_loaded(previous)
        and not vim.bo[previous].modified then
      vim.api.nvim_buf_delete(previous, {})
    end
    after_rename(buf, destination)
  end
  return ok, err
end

return M
