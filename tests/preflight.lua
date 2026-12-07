vim.opt.runtimepath:prepend(vim.fn.getcwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local helper = root .. '/elio'
vim.fn.writefile({
  '#!/usr/bin/env python3',
  'import json, sys',
  'assert sys.argv[1] == "ipc"',
  'assert json.loads(sys.stdin.readline())["capabilities"] == ["events", "preflight"]',
  'print(json.dumps(dict(version=1, type="ready")), flush=True)',
  'for line in sys.stdin:',
  '    frame = json.loads(line)',
  '    if frame["type"] == "inject": print(json.dumps(frame["frame"]), flush=True)',
  '    else:',
  '        with open("' .. root .. '/replies", "a") as out: out.write(json.dumps(frame) + "\\n")',
}, helper)
vim.fn.setfperm(helper, 'rwxr-xr-x')
local old_path = vim.env.PATH
local supported = true
vim.env.PATH = root .. ':' .. old_path
local warnings = {}
local old_notify = vim.notify
vim.notify = function(message) warnings[#warnings + 1] = message end
local calls, notices, result = {}, {}, nil
local client = { id = 104, offset_encoding = 'utf-16' }
function client:request_sync(method, params, timeout)
  assert(timeout > 0 and (method == 'workspace/willRenameFiles' or method == 'workspace/willDeleteFiles'))
  for _, file in ipairs(params.files) do
    assert(vim.uv.fs_lstat(vim.uri_to_fname(file.oldUri or file.uri)), 'will* ran after filesystem mutation')
  end
  calls[#calls + 1] = { method = method, files = params.files }
  return result
end
local rename_buffer = require('elio.lsp').rename_buffer
package.loaded['elio.lsp'] = {
  clients = function() return supported and { client } or {} end,
  notify = function(item, source, destination)
    notices[#notices + 1] = { kind = item.kind, source = source, destination = destination }
  end,
  rename_buffer = rename_buffer,
}
local sync = require('elio.sync')
local function path(name) return root .. '/' .. name end
local function wire(name) return { encoding = 'unix_bytes', data = vim.base64.encode(name) } end
local function make(name, lines)
  local namepath = path(name)
  vim.fn.mkdir(vim.fn.fnamemodify(namepath, ':h'), 'p')
  vim.fn.writefile(lines or { name }, namepath)
  return namepath
end
local function buffer(name)
  local buf = vim.fn.bufadd(name)
  vim.fn.bufload(buf)
  return buf
end
local state
local function inject(frame)
  frame.version = 1
  vim.fn.chansend(state.job, vim.json.encode({ type = 'inject', frame = frame }) .. '\n')
end
local seq = 0
local function proposal(id, kind, targets)
  local previous = vim.fn.filereadable(path('replies')) == 1 and #vim.fn.readfile(path('replies')) or 0
  inject({ type = 'proposal', origin_id = state.origin_id, operation_id = id, request_id = id,
    deadline_ms = 2000, operation = kind, targets = targets })
  assert(vim.wait(1000, function()
    return vim.fn.filereadable(path('replies')) == 1 and #vim.fn.readfile(path('replies')) > previous
  end, 10), 'preflight reply missing: ' .. id)
  local reply = vim.json.decode(vim.fn.readfile(path('replies'))[#vim.fn.readfile(path('replies'))])
  assert(reply.request_id == id)
  return reply
end
local function target(source, destination, subtree)
  return { source = wire(source), proposed_destination = destination and wire(destination) or vim.NIL,
    subtree = subtree or false }
end
local function event(kind, source, destination, subtree, operation)
  seq = seq + 1
  inject({ type = 'verified_event', origin_id = state.origin_id, operation_id = operation,
    event_id = 'event-' .. seq, sequence = seq,
    item = { kind = kind, source = wire(source), actual_destination = destination and wire(destination) or nil,
      subtree = subtree or false } })
  assert(vim.wait(1000, function() return state.sequence == seq end, 10))
end
local function edit(uri)
  return { changes = { [uri] = { { range = {
    start = { line = 0, character = 3 }, ['end'] = { line = 0, character = 6 },
  }, newText = 'new' } } } }
end

local ok, err = xpcall(function()
  state = assert(sync.start(), 'IPC did not become ready')
  local source = make('source')
  local source_buf = buffer(source)
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, { 'unsaved source' })
  local dest = path('dest')
  local reference = make('reference', { '🦊 old' })
  local refbuf = buffer(reference)
  result = { result = edit(vim.uri_from_fname(reference)) }
  assert(proposal('rename', 'rename', { target(source, dest) }).decision == 'safe')
  assert(vim.api.nvim_buf_get_lines(refbuf, 0, -1, false)[1] == '🦊 new', 'preflight edit/encoding was not applied')
  assert(vim.fn.filereadable(source) == 1 and vim.fn.filereadable(dest) == 0, 'edit followed mutation')
  assert(vim.fn.rename(source, dest) == 0)
  event('rename', source, dest, false, 'rename')
  assert(vim.api.nvim_buf_get_name(source_buf) == dest and vim.bo[source_buf].modified)
  assert(#notices == 1 and notices[1].destination == dest, 'didRename did not follow confirmed buffer update')
  inject({ type = 'terminal_outcome', origin_id = state.origin_id, operation_id = 'rename', status = 'committed' })

  local abort_source = make('abort-source')
  local abort_ref = make('abort-ref', { '🦊 old' })
  local abort_buf = buffer(abort_ref)
  vim.api.nvim_buf_set_lines(abort_buf, 0, -1, false, { '🦊 old and unsaved' })
  result = { result = edit(vim.uri_from_fname(abort_ref)) }
  assert(proposal('abort', 'rename', { target(abort_source, path('abort-dest')) }).decision == 'safe')
  assert(vim.api.nvim_buf_get_lines(abort_buf, 0, -1, false)[1] == '🦊 new and unsaved')
  inject({ type = 'terminal_outcome', origin_id = state.origin_id, operation_id = 'abort', status = 'aborted' })
  assert(vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(abort_buf, 0, -1, false)[1] == '🦊 old and unsaved'
  end, 10), 'aborted operation left unrelated LSP edits')
  assert(vim.bo[abort_buf].modified and #notices == 1, 'rollback lost user edits or sent did*')

  local failure = make('failed-source')
  local failure_buf = buffer(failure)
  vim.api.nvim_buf_set_lines(failure_buf, 0, -1, false, { 'unsaved target' })
  result = { result = edit(vim.uri_from_fname(abort_ref)) }
  assert(proposal('failure', 'move', { target(failure, path('failed-dest')) }).decision == 'safe')
  assert(vim.api.nvim_buf_get_lines(abort_buf, 0, -1, false)[1] == '🦊 new and unsaved')
  inject({ type = 'terminal_outcome', origin_id = state.origin_id, operation_id = 'failure', status = 'failed' })
  assert(vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(abort_buf, 0, -1, false)[1] == '🦊 old and unsaved'
  end, 10))
  assert(vim.bo[failure_buf].modified and vim.api.nvim_buf_get_name(failure_buf) == failure and #notices == 1)
  local concurrent = make('concurrent-source')
  result = { result = edit(vim.uri_from_fname(abort_ref)) }
  assert(proposal('concurrent', 'rename', { target(concurrent, path('concurrent-dest')) }).decision == 'safe')
  vim.api.nvim_buf_set_lines(abort_buf, 0, -1, false, { 'user changed this after preflight' })
  inject({ type = 'terminal_outcome', origin_id = state.origin_id, operation_id = 'concurrent', status = 'failed' })
  assert(vim.wait(1000, function() return state.edits.concurrent == nil end, 10))
  assert(vim.api.nvim_buf_get_lines(abort_buf, 0, -1, false)[1] == 'user changed this after preflight'
    and warnings[#warnings]:find('could not be rolled back', 1, true),
    'failed operation overwrote a newer buffer edit')

  local dirty = make('dirty-delete')
  local dirty_buf = buffer(dirty)
  vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { 'must keep' })
  local before = #calls
  assert(proposal('dirty', 'trash', { target(dirty) }).decision == 'unsafe')
  assert(proposal('dirty-override', 'permanent_delete', { target(dirty) }).decision == 'unsafe')
  local alias_source = make('alias-source')
  local alias = path('alias')
  assert(vim.uv.fs_symlink(alias_source, alias))
  local alias_buf = buffer(alias)
  vim.bo[alias_buf].modified = true
  assert(proposal('alias-delete', 'trash', { target(alias_source) }).decision == 'unsafe',
    'modified symlink alias was not detected')
  assert(#calls == before and vim.fn.filereadable(dirty) == 1, 'dirty delete reached LSP or filesystem')

  local collision = make('collision')
  local occupied = make('occupied')
  buffer(collision)
  buffer(occupied)
  assert(proposal('collision', 'rename', { target(collision, occupied) }).decision == 'unsafe')
  result = nil
  supported = false
  local unsupported_calls = #calls
  assert(proposal('unsupported', 'rename', { target(collision, path('unsupported')) }).decision == 'safe')
  assert(#calls == unsupported_calls, 'unsupported LSP received a will* request')
  supported = true
  assert(proposal('timeout', 'rename', { target(collision, path('timeout')) }).decision == 'unable_to_check')
  result = { err = { message = 'server failed' } }
  assert(proposal('error', 'rename', { target(collision, path('error')) }).decision == 'unable_to_check')
  result = { result = { documentChanges = { { kind = 'delete', uri = vim.uri_from_fname(reference) } } } }
  assert(proposal('resource', 'rename', { target(collision, path('resource')) }).decision == 'unsafe')
  assert(vim.fn.filereadable(reference) == 1, 'LSP resource edit changed the filesystem')
  vim.lsp.util.buf_versions[refbuf] = 10
  local uri = vim.uri_from_fname(reference)
  result = { result = { documentChanges = { { textDocument = { uri = uri, version = 9 },
    edits = edit(uri).changes[uri] } } } }
  assert(proposal('stale', 'rename', { target(collision, path('stale')) }).decision == 'unable_to_check')
  vim.lsp.util.buf_versions[refbuf] = nil

  local first, second = make('batch-first'), make('batch-second')
  result = { result = edit(vim.uri_from_fname(reference)) }
  assert(proposal('bulk-edit', 'rename', {
    target(first, path('bulk-first')), target(second, path('bulk-second')),
  }).decision == 'unsafe')
  assert(vim.api.nvim_buf_get_lines(refbuf, 0, -1, false)[1] == '🦊 new', 'bulk edit changed unrelated reference')
  result = { result = vim.NIL }
  assert(proposal('partial', 'rename', {
    target(first, path('first-done')), target(second, path('second-done')),
  }).decision == 'safe')
  assert(#calls > 0 and #calls[#calls].files == 2, 'bulk preflight omitted a target')
  assert(vim.fn.rename(first, path('first-done')) == 0)
  event('rename', first, path('first-done'), false, 'partial')
  inject({ type = 'terminal_outcome', origin_id = state.origin_id, operation_id = 'partial', status = 'partial' })
  assert(#notices == 2 and notices[2].source == first and vim.fn.filereadable(second) == 1,
    'partial failure notified an unconfirmed item')

  local folder = make('folder/sub/file')
  local folder_buf = buffer(folder)
  vim.bo[folder_buf].modified = true
  assert(proposal('folder-delete', 'trash', { target(path('folder'), nil, true) }).decision == 'unsafe',
    'modified descendant did not veto folder deletion')
  vim.bo[folder_buf].modified = false
  local old_dir, new_dir = path('folder'), path('folder-moved')
  result = { result = vim.NIL }
  assert(proposal('folder', 'move', { target(old_dir, new_dir, true) }).decision == 'safe')
  assert(#calls[#calls].files == 1 and calls[#calls].files[1].oldUri == vim.uri_from_fname(old_dir))
  assert(vim.fn.rename(old_dir, new_dir) == 0)
  event('move', old_dir, new_dir, true, 'folder')
  assert(vim.api.nvim_buf_get_name(folder_buf) == new_dir .. '/sub/file')
  assert(#notices == 3 and notices[3].source == old_dir and notices[3].destination == new_dir)

  local return_source = make('roundtrip/source')
  vim.fn.mkdir(path('roundtrip/other'), 'p')
  local return_destination = path('roundtrip/other/source')
  local return_buf = buffer(return_source)
  vim.api.nvim_buf_call(return_buf, function() vim.cmd('write') end)
  result = { result = vim.NIL }
  assert(proposal('outbound', 'move', { target(return_source, return_destination) }).decision == 'safe')
  assert(vim.fn.rename(return_source, return_destination) == 0)
  event('move', return_source, return_destination, false, 'outbound')
  assert(vim.api.nvim_buf_get_name(return_buf) == return_destination)
  local return_reply = proposal('return', 'move', { target(return_destination, return_source) })
  assert(return_reply.decision == 'safe', return_reply.reason)
  assert(vim.fn.rename(return_destination, return_source) == 0)
  event('move', return_destination, return_source, false, 'return')
  assert(vim.api.nvim_buf_get_name(return_buf) == return_source
    and not vim.bo[return_buf].modified and vim.fn.readfile(return_source)[1] == 'roundtrip/source')
  sync.stop(state)
end, debug.traceback)
vim.notify = old_notify
vim.env.PATH = old_path
vim.fn.delete(root, 'rf')
if not ok then error(err) end
print('elio LSP preflight checks passed')
