vim.opt.runtimepath:prepend(vim.fn.getcwd())
local sync = require('elio.sync')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local helper = root .. '/elio'
vim.fn.writefile({
  '#!/usr/bin/env python3',
  'import json, os, sys, threading, time',
  'if sys.argv[1] == "--help": print("elio ipc\\n--origin-id <ID>"); sys.exit(0)',
  'if sys.argv[1] != "ipc":',
  '    assert sys.argv[1] == "--origin-id" and sys.argv[3] == "--chooser-file"',
  '    assert sys.argv[2] != os.environ.get("ELIO_PREVIOUS_ORIGIN")',
  '    open(sys.argv[4], "w").close()',
  '    os.rename(os.environ["ELIO_LATE_SOURCE"], os.environ["ELIO_LATE_DEST"])',
  '    with open(os.environ["ELIO_LATE_ORIGIN"], "w") as out: out.write(sys.argv[2])',
  '    sys.exit(0)',
  'assert json.loads(sys.stdin.readline())["capabilities"] == ["events", "preflight"]',
  'print(json.dumps(dict(version=1, type="ready", connection_id="test", capabilities=["events", "preflight"], reconciliation_required=True)), flush=True)',
  'if os.environ.get("ELIO_LATE_ORIGIN"):',
  '    def late_event():',
  '        while not os.path.exists(os.environ["ELIO_LATE_ORIGIN"]): time.sleep(0.01)',
  '        time.sleep(0.08)',
  '        with open(os.environ["ELIO_LATE_FRAME"]) as stream: frame = json.load(stream)',
  '        with open(os.environ["ELIO_LATE_ORIGIN"]) as stream: origin = stream.read()',
  '        frame["origin_id"] = origin',
  '        print(json.dumps(frame), flush=True)',
  '    threading.Thread(target=late_event, daemon=True).start()',
  'for line in sys.stdin:',
  '    message = json.loads(line)',
  '    if message["type"] == "inject":',
  '        print(json.dumps(message["frame"]), flush=True)',
  '    else:',
  '        with open(os.environ["ELIO_REPLY_LOG"], "a") as log: log.write(json.dumps(message) + "\\n")',
}, helper)
vim.fn.setfperm(helper, 'rwxr-xr-x')
local old_path = vim.env.PATH
vim.env.PATH = root .. ':' .. old_path
vim.env.ELIO_REPLY_LOG = root .. '/replies'
local warnings = {}
local notify = vim.notify
vim.notify = function(message) warnings[#warnings + 1] = message end

local function path(name)
  return root .. '/' .. name
end
local function make(name)
  local file = path(name)
  vim.fn.mkdir(vim.fn.fnamemodify(file, ':h'), 'p')
  vim.fn.writefile({ name }, file)
  return file
end
local function buffer(file)
  local buf = vim.fn.bufadd(file)
  vim.fn.bufload(buf)
  return buf
end
local function wire(file)
  return { encoding = 'unix_bytes', data = vim.base64.encode(file) }
end
local state
local function inject(frame)
  frame.version = 1
  vim.fn.chansend(state.job, vim.json.encode({ type = 'inject', frame = frame }) .. '\n')
end
local seq = 0
local function event(kind, source, destination, subtree, origin, operation)
  local own = not origin or origin == state.origin_id
  if own then seq = seq + 1 end
  local item = { kind = kind, source = wire(source), subtree = subtree or false }
  if destination then item.actual_destination = wire(destination) end
  inject({ type = 'verified_event', origin_id = origin or state.origin_id,
    operation_id = operation or 'op', event_id = 'event-' .. (own and seq or 1), sequence = own and seq or 1, item = item })
end
local function proposal(operation, targets)
  inject({ type = 'proposal', origin_id = state.origin_id, operation_id = operation,
    request_id = operation, deadline_ms = 2000, operation = 'rename', targets = targets })
  assert(vim.wait(1000, function()
    return vim.fn.filereadable(vim.env.ELIO_REPLY_LOG) == 1
      and table.concat(vim.fn.readfile(vim.env.ELIO_REPLY_LOG)):find(operation, 1, true) ~= nil
  end, 10), 'proposal reply missing: ' .. operation)
end
local function target(file, destination, subtree)
  return { source = wire(file), proposed_destination = wire(destination), subtree = subtree or false }
end
local function wait_for(predicate)
  assert(vim.wait(1000, predicate, 10), 'event was not applied')
end

local ok, err = xpcall(function()
  local single = make('single')
  local single_buf = buffer(single)
  vim.api.nvim_buf_set_lines(single_buf, 0, -1, false, { 'unsaved text' })
  local alias_source = make('alias-source')
  local hard_source = make('hard-source')
  local alias = path('alias')
  local hard = path('hard')
  assert(vim.uv.fs_symlink(alias_source, alias))
  assert(vim.uv.fs_link(hard_source, hard))
  local alias_buf, hard_buf = buffer(alias), buffer(hard)
  local hidden = make('old/sub/.hidden')
  local hidden_buf = buffer(hidden)
  local old_dir = path('old')
  local alias_dir = path('dir-alias')
  make('old/sub/aliased')
  assert(vim.uv.fs_symlink(old_dir, alias_dir))
  local dir_alias_buf = buffer(alias_dir .. '/sub/aliased')
  state = assert(sync.start(), 'IPC did not become ready')
  assert(state.origin_id:match('^elio%.nvim%-%x+$') and #state.origin_id == 42)

  local new_single = path('renamed')
  proposal('single', { target(single, new_single) })
  assert(vim.fn.rename(single, new_single) == 0)
  event('rename', single, new_single, false, nil, 'single')
  wait_for(function() return vim.api.nvim_buf_get_name(single_buf) == new_single end)
  assert(vim.bo[single_buf].modified and vim.api.nvim_buf_get_lines(single_buf, 0, -1, false)[1] == 'unsaved text')
  assert(vim.fn.readfile(new_single)[1] == 'single', 'rename wrote unsaved buffer before user save')
  vim.api.nvim_buf_call(single_buf, function() vim.cmd('write') end)
  assert(vim.fn.readfile(new_single)[1] == 'unsaved text' and not vim.bo[single_buf].modified
    and vim.bo[single_buf].buftype == '', 'normal save after rename failed')

  local new_alias = path('alias-renamed')
  proposal('alias', { target(alias_source, new_alias) })
  assert(vim.fn.rename(alias_source, new_alias) == 0)
  event('rename', alias_source, new_alias, false, nil, 'alias')
  wait_for(function() return vim.api.nvim_buf_get_name(alias_buf) == new_alias end)

  local new_hard = path('hard-renamed')
  proposal('hard', { target(hard_source, new_hard) })
  assert(vim.fn.rename(hard_source, new_hard) == 0)
  event('rename', hard_source, new_hard, false, nil, 'hard')
  wait_for(function() return state.sequence == seq end)
  assert(vim.api.nvim_buf_get_name(hard_buf) == hard, 'hard link was retargeted')

  local moved = path('moved')
  proposal('directory', { target(old_dir, moved, true) })
  assert(vim.fn.rename(old_dir, moved) == 0)
  event('move', old_dir, moved, true, nil, 'directory')
  wait_for(function() return vim.api.nvim_buf_get_name(hidden_buf) == moved .. '/sub/.hidden' end)
  wait_for(function() return vim.api.nvim_buf_get_name(dir_alias_buf) == moved .. '/sub/aliased' end)
  local renamed_dir = path('renamed-dir')
  proposal('directory-rename', { target(moved, renamed_dir, true) })
  assert(vim.fn.rename(moved, renamed_dir) == 0)
  event('rename', moved, renamed_dir, true, nil, 'directory-rename')
  wait_for(function() return vim.api.nvim_buf_get_name(hidden_buf) == renamed_dir .. '/sub/.hidden' end)
  moved = renamed_dir
  assert(vim.fn.readfile(renamed_dir .. '/sub/.hidden')[1] == 'old/sub/.hidden')
  vim.api.nvim_buf_call(hidden_buf, function() vim.cmd('write') end)
  assert(vim.bo[hidden_buf].buftype == '', 'normal save after two folder moves failed')

  local move_source = make('file-move')
  local move_buf = buffer(move_source)
  local move_dest = path('file-moved')
  assert(vim.fn.rename(move_source, move_dest) == 0)
  event('move', move_source, move_dest)
  wait_for(function() return vim.api.nvim_buf_get_name(move_buf) == move_dest end)
  local changed_source = make('changed-source')
  local changed_buf = buffer(changed_source)
  vim.api.nvim_buf_set_lines(changed_buf, 0, -1, false, { 'unsaved changes' })
  local changed_dest = path('changed-destination')
  assert(vim.fn.rename(changed_source, changed_dest) == 0)
  event('rename', changed_source, changed_dest)
  wait_for(function() return vim.api.nvim_buf_get_name(changed_buf) == changed_dest end)
  vim.fn.writefile({ 'external replacement with different size' }, changed_dest)
  local ok_write, write_err = pcall(vim.api.nvim_buf_call, changed_buf, function() vim.cmd('write') end)
  assert(not ok_write and tostring(write_err):find('destination changed since rename', 1, true),
    'normal save overwrote a changed destination')
  assert(vim.fn.readfile(changed_dest)[1] == 'external replacement with different size'
    and vim.bo[changed_buf].modified, 'failed save lost user or external changes')
  local deleted_after_rename = make('deleted-after-rename')
  local deleted_buf = buffer(deleted_after_rename)
  local deleted_destination = path('deleted-destination')
  assert(vim.fn.rename(deleted_after_rename, deleted_destination) == 0)
  event('move', deleted_after_rename, deleted_destination)
  wait_for(function() return vim.api.nvim_buf_get_name(deleted_buf) == deleted_destination end)
  assert(vim.fn.delete(deleted_destination) == 0)
  event('trash', deleted_destination)
  wait_for(function() return vim.b[deleted_buf].elio_missing == true end)
  assert(vim.bo[deleted_buf].buftype == '', 'deletion left the first-save hook installed')
  vim.api.nvim_buf_call(deleted_buf, function() vim.cmd('write') end)
  assert(vim.fn.readfile(deleted_destination)[1] == 'deleted-after-rename', 'normal write could not recreate the file')

  local collision_source = make('collision-source')
  local collision_target = make('collision-target')
  local source_buf, dest_buf = buffer(collision_source), buffer(collision_target)
  assert(vim.fn.rename(collision_source, collision_target) == 0)
  event('rename', collision_source, collision_target)
  wait_for(function() return #warnings > 0 end)
  assert(vim.api.nvim_buf_get_name(source_buf) == collision_source)
  assert(vim.api.nvim_buf_get_name(dest_buf) == collision_target)

  local first, second = make('batch-1'), make('batch-2')
  local first_buf, second_buf = buffer(first), buffer(second)
  local first_new = path('batch-1-new')
  proposal('partial', { target(first, first_new), target(second, path('batch-2-new')) })
  assert(vim.fn.rename(first, first_new) == 0)
  event('rename', first, first_new, false, nil, 'partial')
  inject({ type = 'terminal_outcome', origin_id = 'elio-4242-test', operation_id = 'partial',
    request_id = 'partial', status = 'partial' })
  wait_for(function() return vim.api.nvim_buf_get_name(first_buf) == first_new end)
  assert(vim.api.nvim_buf_get_name(second_buf) == second)
  inject({ type = 'terminal_outcome', origin_id = 'elio-4242-test', operation_id = 'cancelled',
    request_id = 'cancelled', status = 'aborted' })
  inject({ type = 'terminal_outcome', origin_id = 'elio-4242-test', operation_id = 'failed',
    request_id = 'failed', status = 'failed' })
  vim.wait(50)
  assert(vim.api.nvim_buf_get_name(second_buf) == second, 'failed or cancelled item changed a buffer')

  local unrelated = make('unrelated')
  local unrelated_buf = buffer(unrelated)
  local unrelated_new = path('unrelated-new')
  event('rename', unrelated, unrelated_new, false, state.origin_id .. '-other')
  vim.wait(50)
  assert(vim.api.nvim_buf_get_name(unrelated_buf) == unrelated)

  local trash = make('trash')
  local trash_buf = buffer(trash)
  local vanished = make('rescan-vanished')
  local vanished_buf = buffer(vanished)
  assert(vim.fn.delete(vanished) == 0)
  local before_rescan = #warnings
  inject({ type = 'reconciliation', reason = { kind = 'reconnected' }, roots = { wire(vanished) } })
  proposal('trash', { target(trash, path('trash-destination')) })
  assert(vim.b[vanished_buf].elio_missing == true, 'reconnected did not rescan loaded buffers')
  assert(#warnings == before_rescan, 'routine reconnection warned about uncertain operations')
  vim.api.nvim_buf_set_lines(trash_buf, 0, -1, false, { 'edited after preflight' })
  assert(vim.fn.delete(trash) == 0)
  event('trash', trash)
  wait_for(function() return vim.b[trash_buf].elio_missing == true end)
  assert(vim.bo[trash_buf].modified and vim.api.nvim_buf_get_lines(trash_buf, 0, -1, false)[1] == 'edited after preflight')
  local marks = vim.api.nvim_buf_get_extmarks(trash_buf, vim.api.nvim_create_namespace('elio_missing'), 0, -1, { details = true })
  assert(#marks == 1 and marks[1][4].virt_text[1][1]:find('missing', 1, true), 'missing marker not visible')

  assert(vim.fn.delete(moved, 'rf') == 0)
  event('permanent_delete', moved, nil, true)
  wait_for(function() return vim.b[hidden_buf].elio_missing == true end)
  local before = #warnings
  inject({ type = 'verified_event', origin_id = state.origin_id, operation_id = 'directory',
    event_id = 'event-' .. (seq - 1), sequence = seq - 1,
    item = { kind = 'move', source = wire(old_dir), actual_destination = wire(moved), subtree = true } })
  vim.wait(50)
  assert(#warnings == before, 'duplicate event applied')
  local uncertain = make('uncertain')
  local uncertain_buf = buffer(uncertain)
  assert(vim.fn.delete(uncertain) == 0)
  local before_uncertain = #warnings
  inject({ type = 'reconciliation', reason = { kind = 'uncertain_outcome',
    origin_id = state.origin_id, operation_id = 'uncertain' }, roots = { wire(uncertain) } })
  wait_for(function() return vim.b[uncertain_buf].elio_missing == true end)
  assert(#warnings > before_uncertain
    and warnings[#warnings]:find('operation state uncertain', 1, true), 'uncertain outcome did not warn')

  local reconnect = make('reconnect')
  local reconnect_buf = buffer(reconnect)
  assert(vim.fn.delete(reconnect) == 0)
  inject({ type = 'ready', reconciliation_required = true })
  wait_for(function() return vim.b[reconnect_buf].elio_missing == true end)

  sync.stop(state)

  vim.env.ELIO_PREVIOUS_ORIGIN = state.origin_id
  vim.env.ELIO_LATE_ORIGIN = path('late-origin')
  vim.env.ELIO_LATE_FRAME = path('late-frame')
  vim.env.ELIO_LATE_SOURCE = make('late-source')
  vim.env.ELIO_LATE_DEST = path('late-destination')
  local late_buf = buffer(vim.env.ELIO_LATE_SOURCE)
  vim.fn.writefile({ vim.json.encode({ version = 1, type = 'verified_event',
    operation_id = 'late', event_id = 'late-1', sequence = 1,
    item = { kind = 'rename', source = wire(vim.env.ELIO_LATE_SOURCE),
      actual_destination = wire(vim.env.ELIO_LATE_DEST), subtree = false } }) }, vim.env.ELIO_LATE_FRAME)
  local before_late_warnings = #warnings
  local terminal_job = assert(require('elio').open('edit', root))
  local terminal_buf = vim.api.nvim_get_current_buf()
  assert(vim.wait(2000, function() return not vim.api.nvim_buf_is_valid(terminal_buf) end, 10),
    'terminal did not finish: ' .. terminal_job)
  assert(vim.wait(2000, function() return vim.api.nvim_buf_get_name(late_buf) == vim.env.ELIO_LATE_DEST end, 10),
    'event emitted shortly before exit was lost')
  vim.wait(350) -- let the chooser's delayed IPC shutdown finish before leaving Neovim
  assert(#warnings == before_late_warnings, 'normal chooser shutdown emitted an IPC warning')
end, debug.traceback)
vim.notify = notify
vim.env.PATH = old_path
vim.fn.delete(root, 'rf')
if not ok then error(err) end
print('elio IPC buffer checks passed')
