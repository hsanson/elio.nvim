local M = {}
local lsp = require('elio.lsp')
local ns = vim.api.nvim_create_namespace('elio_missing')

local function warn(message)
  vim.notify('elio: ' .. message, vim.log.levels.WARN)
end

local function native_path(value)
  if type(value) ~= 'table' or type(value.data) ~= 'string' then return nil end
  local ok, bytes = pcall(vim.base64.decode, value.data)
  if not ok or bytes:find('\0', 1, true) then return nil end
  if vim.fn.has('win32') == 1 then
    if value.encoding ~= 'windows_utf16le' or #bytes % 2 ~= 0 then return nil end
    local converted = vim.fn.iconv(bytes, 'utf-16le', 'utf-8')
    if vim.fn.iconv(converted, 'utf-8', 'utf-16le') ~= bytes then return nil end
    return converted
  end
  if value.encoding ~= 'unix_bytes' or bytes:sub(1, 1) ~= '/' then return nil end
  return bytes
end

local function file_buffers()
  local result = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local kind = vim.bo[buf].buftype
    if vim.api.nvim_buf_is_loaded(buf)
        and (kind == '' or (kind == 'acwrite' and vim.b[buf].elio_write_pending)) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= '' then result[#result + 1] = { buf = buf, name = name } end
    end
  end
  return result
end

local function snapshot(state)
  for _, entry in ipairs(file_buffers()) do
    local real = vim.uv.fs_realpath(entry.name)
    if real then state.aliases[entry.buf] = { name = entry.name, real = real } end
  end
end

local function within(name, source, subtree)
  if name == source then return '' end
  local separator = name:sub(#source + 1, #source + 1)
  if subtree and name:sub(1, #source) == source
      and (separator == '/' or separator == package.config:sub(1, 1)) then
    return name:sub(#source + 1)
  end
end

local function missing(buf)
  lsp.clear_write(buf)
  vim.b[buf].elio_missing = true
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
    virt_text = { { '[elio: backing path missing]', 'WarningMsg' } },
    virt_text_pos = 'eol',
  })
  if vim.bo[buf].modified then warn('modified buffer has no backing path: ' .. vim.api.nvim_buf_get_name(buf)) end
end

local function reconcile(state, roots)
  for _, entry in ipairs(file_buffers()) do
    local relevant = #roots == 0
    for _, root in ipairs(roots) do
      if within(entry.name, root, true) ~= nil then relevant = true end
    end
    if relevant then
      if not vim.uv.fs_stat(entry.name) then
        missing(entry.buf)
      elseif vim.b[entry.buf].elio_missing then
        vim.b[entry.buf].elio_missing = false
        vim.api.nvim_buf_clear_namespace(entry.buf, ns, 0, -1)
      end
    end
  end
  snapshot(state)
end

local function rollback(changes, later)
  for buf, saved in pairs(changes) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf)
        and (not later or vim.api.nvim_buf_get_changedtick(buf) == saved.tick) then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, saved.lines)
      vim.bo[buf].buflisted = saved.buflisted
      vim.bo[buf].modified = saved.modified
    else
      warn('pre-operation edits could not be rolled back; preserved ' .. saved.name)
    end
  end
end

local function preflight(state, message)
  local safe = { version = 1, type = 'preflight_reply',
    request_id = message.request_id, decision = 'safe' }
  local function refuse(target, decision, reason)
    return { version = 1, type = 'preflight_reply', request_id = message.request_id,
      decision = decision, path = target.source, reason = reason }
  end
  local rename = message.operation == 'rename' or message.operation == 'move'
  local delete = message.operation == 'trash' or message.operation == 'permanent_delete'
  local targets = message.targets or {}
  if not rename and not delete then return refuse(targets[1] or {}, 'unable_to_check', 'unknown operation') end

  local operations = {}
  local sources = {}
  for _, target in ipairs(targets) do
    local source = native_path(target.source)
    local destination = rename and native_path(target.proposed_destination) or nil
    if not source or (rename and not destination) then
      return refuse(target, 'unable_to_check', 'path cannot be inspected')
    end
    local stat = vim.uv.fs_lstat(source)
    if not stat then return refuse(target, 'unable_to_check', 'source cannot be inspected') end
    local real = stat.type ~= 'link' and vim.uv.fs_realpath(source) or nil
    if stat.type ~= 'link' and not real then
      return refuse(target, 'unable_to_check', 'source cannot be resolved')
    end
    if real then sources[source] = real end
    for _, entry in ipairs(file_buffers()) do
      local alias = state.aliases[entry.buf]
      local suffix = within(entry.name, source, target.subtree)
      if suffix == nil and alias and alias.name == entry.name and real then
        suffix = within(alias.real, real, target.subtree)
      end
      if suffix ~= nil then
        if delete and vim.bo[entry.buf].modified then
          return refuse(target, 'unsafe', 'unsaved buffer: ' .. entry.name)
        end
        if rename then
          local occupied = vim.fn.bufnr(destination .. suffix)
          if occupied > 0 and occupied ~= entry.buf then
            return refuse(target, 'unsafe', 'destination buffer already exists: ' .. destination .. suffix)
          end
        end
      end
    end
    operations[#operations + 1] = { target = target, source = source, destination = destination }
  end
  if message.origin_id ~= state.origin_id then return safe end
  state.sources[message.operation_id] = sources

  local method = rename and 'workspace/willRenameFiles' or 'workspace/willDeleteFiles'
  local requests, ordered = {}, {}
  for _, operation in ipairs(operations) do
    for _, client in ipairs(lsp.clients(method, operation.source, operation.destination, operation.target.subtree)) do
      local request = requests[client.id]
      if not request then
        request = { client = client, files = {} }
        requests[client.id] = request
        ordered[#ordered + 1] = request
      end
      local file = rename
        and { oldUri = vim.uri_from_fname(operation.source), newUri = vim.uri_from_fname(operation.destination) }
        or { uri = vim.uri_from_fname(operation.source) }
      request.files[#request.files + 1] = file
    end
  end

  local deadline = vim.uv.hrtime() / 1e6 + (message.deadline_ms or 0) - 100
  local edits, uris = {}, {}
  for _, request in ipairs(ordered) do
    local remaining = math.floor(deadline - vim.uv.hrtime() / 1e6)
    if remaining < 1 then
      return refuse(targets[1], 'unable_to_check', 'LSP preflight deadline expired')
    end
    local ok_request, response = pcall(request.client.request_sync, request.client,
      method, { files = request.files }, remaining)
    if not ok_request or not response or response.err then
      return refuse(targets[1], 'unable_to_check', 'LSP preflight failed or timed out')
    end
    local edit = response.result
    if edit and edit ~= vim.NIL then
      if type(edit) ~= 'table' then
        return refuse(targets[1], 'unable_to_check', 'invalid LSP workspace edit')
      end
      local documents = {}
      if edit.documentChanges and edit.changes then
        return refuse(targets[1], 'unable_to_check', 'invalid LSP workspace edit')
      end
      if edit.documentChanges then
        if type(edit.documentChanges) ~= 'table' then
          return refuse(targets[1], 'unable_to_check', 'invalid LSP workspace edit')
        end
        for _, change in ipairs(edit.documentChanges) do
          if change.kind or not change.textDocument or type(change.edits) ~= 'table' then
            return refuse(targets[1], 'unsafe', 'LSP resource edits cannot be rolled back')
          end
          documents[#documents + 1] = change.textDocument.uri
        end
      elseif edit.changes then
        if type(edit.changes) ~= 'table' then
          return refuse(targets[1], 'unable_to_check', 'invalid LSP workspace edit')
        end
        for uri in pairs(edit.changes) do documents[#documents + 1] = uri end
      end
      if edit.changeAnnotations and type(edit.changeAnnotations) ~= 'table' then
        return refuse(targets[1], 'unable_to_check', 'invalid LSP workspace edit')
      end
      for _, annotation in pairs(edit.changeAnnotations or {}) do
        if type(annotation) ~= 'table' or annotation.needsConfirmation then
          return refuse(targets[1], 'unsafe', 'LSP edit requires confirmation')
        end
      end
      -- ponytail: veto bulk edits; per-item inverses would be needed for partial outcomes.
      if #targets > 1 and #documents > 0 then
        return refuse(targets[1], 'unsafe', 'LSP edits for a partial batch cannot be rolled back safely')
      end
      for _, uri in ipairs(documents) do
        if type(uri) ~= 'string' or not uri:match('^file://') then
          return refuse(targets[1], 'unable_to_check', 'LSP edit path cannot be inspected')
        end
        local ok_path, path = pcall(vim.uri_to_fname, uri)
        if not ok_path or type(path) ~= 'string' or path == '' then
          return refuse(targets[1], 'unable_to_check', 'LSP edit path cannot be inspected')
        end
        if delete then
          for _, operation in ipairs(operations) do
            if within(path, operation.source, operation.target.subtree) ~= nil then
              return refuse(operation.target, 'unsafe', 'LSP edit targets a deleted path')
            end
          end
        end
        uris[uri] = true
      end
      edits[#edits + 1] = { client = request.client, edit = edit }
    end
  end

  local snapshots, buffers = {}, {}
  for uri in pairs(uris) do
    local ok_buf, buf = pcall(vim.uri_to_bufnr, uri)
    if not ok_buf then
      return refuse(targets[1], 'unable_to_check', 'LSP edit buffer cannot be inspected')
    end
    if not vim.api.nvim_buf_is_loaded(buf) then
      local ok_load = pcall(vim.fn.bufload, buf)
      if not ok_load then
        return refuse(targets[1], 'unable_to_check', 'LSP edit buffer cannot be inspected')
      end
    end
    if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= ''
        or not vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf)) then
      return refuse(targets[1], 'unable_to_check', 'LSP edit buffer cannot be inspected')
    end
    buffers[uri] = buf
    snapshots[buf] = { name = vim.api.nvim_buf_get_name(buf),
      lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false), modified = vim.bo[buf].modified,
      buflisted = vim.bo[buf].buflisted }
  end
  for _, entry in ipairs(edits) do
    for _, change in ipairs(entry.edit.documentChanges or {}) do
      local version = change.textDocument.version
      if version ~= vim.NIL and (type(version) ~= 'number' or version < 0
          or (vim.lsp.util.buf_versions[buffers[change.textDocument.uri]] or 0) > version) then
        return refuse(targets[1], 'unable_to_check', 'LSP edit refers to a stale document')
      end
    end
  end
  for _, entry in ipairs(edits) do
    local ok = pcall(vim.lsp.util.apply_workspace_edit, entry.edit, entry.client.offset_encoding)
    if not ok then
      rollback(snapshots, false)
      return refuse(targets[1], 'unsafe', 'LSP workspace edit could not be applied')
    end
  end
  if next(snapshots) then
    if vim.uv.hrtime() / 1e6 >= deadline then
      rollback(snapshots, false)
      return refuse(targets[1], 'unable_to_check', 'LSP preflight deadline expired')
    end
    for buf, saved in pairs(snapshots) do saved.tick = vim.api.nvim_buf_get_changedtick(buf) end
    state.edits[message.operation_id] = snapshots
  end
  return safe
end

local function verified(state, message)
  if message.origin_id ~= state.origin_id then return end
  if state.seen[message.event_id] then return end
  local sequence = message.sequence
  if type(sequence) ~= 'number' then return end
  if state.sequence and sequence <= state.sequence then return end
  if state.sequence and sequence > state.sequence + 1 then
    warn('missed elio events; checking loaded buffers')
    reconcile(state, {})
  end
  state.sequence = sequence
  state.seen[message.event_id] = true

  local item = message.item or {}
  local source = native_path(item.source)
  local destination = item.actual_destination and native_path(item.actual_destination)
  if not source or ((item.kind == 'rename' or item.kind == 'move') and not destination) then
    warn('cannot interpret completed operation path; buffers left unchanged')
    return
  end
  local source_real = (state.sources[message.operation_id] or {})[source]
  for _, entry in ipairs(file_buffers()) do
    local alias = state.aliases[entry.buf]
    local suffix = within(entry.name, source, item.subtree)
    if suffix == nil and alias and alias.name == entry.name then
      suffix = within(alias.real, source_real or source, item.subtree)
    end
    if suffix ~= nil then
      if item.kind == 'rename' or item.kind == 'move' then
        local target = destination .. suffix
        local occupied = vim.fn.bufnr(target)
        if occupied > 0 and occupied ~= entry.buf then
          warn('destination buffer already exists; kept ' .. entry.name)
        else
          local ok, err = lsp.rename_buffer(entry.buf, target)
          if ok then
            state.aliases[entry.buf] = { name = target, real = target }
            vim.b[entry.buf].elio_missing = false
            vim.api.nvim_buf_clear_namespace(entry.buf, ns, 0, -1)
          else
            warn('could not retarget ' .. entry.name .. ': ' .. err)
          end
        end
      elseif item.kind == 'trash' or item.kind == 'permanent_delete' then
        missing(entry.buf)
      end
    elseif not vim.uv.fs_stat(entry.name) and alias and alias.name == entry.name then
      -- A stale alias may point at the operation, but file identity alone is not proof.
      warn('unresolved missing alias; kept ' .. entry.name)
    end
  end
  lsp.notify(item, source, destination)
end

local function receive(state, message)
  if message.version ~= 1 then return warn('unsupported IPC version') end
  if message.type == 'ready' then
    if state.ready then reconcile(state, {}) else snapshot(state) end
    state.ready = true
  elseif message.type == 'proposal' then
    snapshot(state)
    local reply = preflight(state, message)
    vim.fn.chansend(state.job, vim.json.encode(reply) .. '\n')
  elseif message.type == 'verified_event' then
    verified(state, message)
  elseif message.type == 'terminal_outcome' then
    if message.origin_id ~= state.origin_id then return end
    local changes = state.edits[message.operation_id]
    state.edits[message.operation_id] = nil
    if changes then
      if message.status == 'aborted' or message.status == 'failed' then
        rollback(changes, true)
      elseif message.status ~= 'committed' then
        warn('operation outcome uncertain; pre-operation edits kept in buffers')
      end
    end
  elseif message.type == 'reconciliation' then
    local reason = message.reason or {}
    if reason.origin_id and reason.origin_id ~= state.origin_id then return end
    local roots = {}
    for _, encoded in ipairs(message.roots or {}) do
      local root = native_path(encoded)
      if not root then return warn('cannot interpret reconciliation path') end
      roots[#roots + 1] = root
    end
    if reason.kind == 'ready' then snapshot(state) else
      reconcile(state, roots)
      -- Elio also requests a rescan when a producer exits normally.
      if reason.kind ~= 'reconnected' then
        warn('operation state uncertain; checked loaded buffers')
      end
    end
  elseif message.type == 'error' then
    warn('IPC: ' .. tostring(message.message))
  end
end

function M.start(binary)
  local random, err = vim.uv.random(16)
  if not random then
    warn('could not create origin ID: ' .. tostring(err))
    return nil
  end
  local origin_id = 'elio.nvim-' .. random:gsub('.', function(byte) return ('%02x'):format(byte:byte()) end)
  local state = { origin_id = origin_id, ready = false, aliases = {}, sources = {},
    edits = {}, seen = {}, pending = '' }
  state.job = vim.fn.jobstart({ binary or 'elio', 'ipc' }, {
    on_stdout = function(_, data)
      state.pending = state.pending .. table.concat(data, '\n')
      while true do
        local line, rest = state.pending:match('^(.-)\n(.*)$')
        if not line then break end
        state.pending = rest
        local ok, message = pcall(vim.json.decode, line)
        if ok and type(message) == 'table' then receive(state, message) else warn('invalid IPC frame') end
      end
      if #state.pending > 1048576 then
        warn('oversized IPC frame')
        vim.fn.jobstop(state.job)
      end
    end,
    on_exit = function(_, code)
      state.exited = true
      if not state.closed then warn('IPC helper exited (' .. code .. ')') end
    end,
  })
  if state.job <= 0 then return nil end
  vim.fn.chansend(state.job, vim.json.encode({
    version = 1, type = 'hello', client_name = 'elio.nvim', capabilities = { 'events', 'preflight' },
  }) .. '\n')
  if not vim.wait(2000, function() return state.ready or state.exited end, 10) or not state.ready then
    state.closed = true
    if not state.exited then vim.fn.jobstop(state.job) end
    return nil
  end
  return state
end

function M.stop(state)
  if next(state.edits) then
    warn('operation outcome uncertain; pre-operation edits kept in buffers')
  end
  state.closed = true
  if not state.exited then vim.fn.chanclose(state.job, 'stdin') end
end

return M
