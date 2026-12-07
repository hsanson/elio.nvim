# elio.nvim

A Lua integration for [elio](https://github.com/elio-fm/elio) in Neovim. Requires Neovim 0.11+ and elio 1.9.0+ with `--chooser-file`. The executable is found on `PATH` by default. Coordination additionally requires `elio ipc` and `--origin-id`.

Install this repository with any Neovim package manager, then run `:Elio`. It opens elio at the current file (or the current working directory when the buffer is unnamed or unavailable) in a floating terminal. Elio's `--chooser-file` supplies the selected paths.

When elio advertises `elio ipc` and `--origin-id`, the plugin subscribes to its completed file operations. Rename and move retarget matching loaded buffers without changing their contents; trash and delete leave buffers open with an `[elio: backing path missing]` marker. Modified buffers are never written or discarded. Ambiguous aliases, name collisions, and missed events are warned about instead of guessed. If IPC is unavailable, the chooser still opens files, but buffer and LSP file-operation sync are disabled. If IPC is advertised but fails to become ready, `:Elio` does not start.

After a confirmed rename or move, a renamed buffer temporarily uses Neovim's `acwrite` mode so a normal `:write` can save it without E13. No write occurs during synchronization. The first save checks that the destination has not changed, then restores the usual buffer type. If the destination changed, saving refuses to overwrite it.

The plugin advertises LSP rename/delete file-operation capabilities only when the configured elio supports coordination. Load `plugin/elio.lua` before starting language servers; restart clients that were already running. Servers receive `willRenameFiles`/`willDeleteFiles` before elio mutates a path and `didRenameFiles`/`didDeleteFiles` only for verified successes. Directory operations use the top-level folder URI. Modified buffers block deletes, and destination buffer collisions block renames. There is no second confirmation or force-through after a veto.

Text-only LSP workspace edits are applied before elio proceeds and restored if it aborts or fails, provided no one has edited those buffers since. If a buffer changed meanwhile, the plugin preserves it and warns instead of overwriting work. Resource edits, edits requiring confirmation, and edits for multi-item proposals are vetoed because they cannot be rolled back safely after a partial result. An uncertain outcome leaves the edits in place and warns; inspect the buffers before saving.

Run `:checkhealth elio` to check the Neovim and elio versions and whether IPC coordination is available. Unsupported binaries produce a warning and use chooser-only mode; failure to inspect help or start an advertised IPC helper prevents `:Elio` from opening.

| In elio | Action |
| --- | --- |
| `Enter` | Open the selected file in the current window |
| `Ctrl-V` | Open it in a vertical split |
| `Ctrl-X` | Open it in a horizontal split |
| `Ctrl-T` | Open it in a new tab |
| `Ctrl-Q` | Send the selection to quickfix |
| `Space`, then `Enter` | Mark files and send multiple selections to quickfix |
| `q` | Cancel |

The Ctrl shortcuts are Neovim terminal-buffer mappings: use them from elio's browsing view. Selecting multiple paths always opens quickfix, regardless of the chosen shortcut. Directory and unavailable paths are skipped. Elio's chooser protocol cannot unambiguously represent filenames containing newlines.

You can also choose the opening mode before starting elio: `:Elio split`, `:Elio vsplit`, `:Elio tab`, or `:Elio quickfix`. In Lua, call `require('elio').open('edit', '/path/to/start')` for an explicit starting file or directory. No global keymaps are installed; bind `:Elio` yourself if desired.

To use a local elio build, configure its executable before opening `:Elio`:

```lua
require('elio').setup({ binary = '/path/to/elio/target/debug/elio' })
```

This path is used for the capability check, IPC helper (when available), chooser, and `:checkhealth elio`. Combine `binary` and `open_for_directories` in one `setup` call if you replace netrw.

To opt in to replacing netrw when opening directories, call this **early** in your `init.lua`, before netrw loads:

```lua
require('elio').setup({ open_for_directories = true })
```

Without that option, netrw is untouched. On cancellation after opening a directory, the directory buffer remains; choose another buffer or reopen elio.
