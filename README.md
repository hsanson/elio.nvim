# elio.nvim

A Lua integration for [elio](https://github.com/elio-fm/elio) in Neovim. Requires Neovim 0.11+ and elio 1.9.0+ with `--chooser-file`. The executable is found on `PATH` by default.

Install this repository with any Neovim package manager, then run `:Elio`. It opens elio at the current file (or the current working directory when the buffer is unnamed or unavailable) in a floating terminal. Elio's `--chooser-file` supplies the selected paths.

On every exit, including cancellation, the plugin runs `:checktime` to detect changes to loaded files. If files that were loaded and present before the session have disappeared, it reports their paths in one warning. Modified buffers remain untouched. It does not retarget buffers after renames or coordinate LSP file operations.

Run `:checkhealth elio` to check the Neovim and elio versions.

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

This path is used for the chooser and `:checkhealth elio`. Combine `binary` and `open_for_directories` in one `setup` call if you replace netrw.

To opt in to replacing netrw when opening directories, call this **early** in your `init.lua`, before netrw loads:

```lua
require('elio').setup({ open_for_directories = true })
```

Without that option, netrw is untouched. On cancellation after opening a directory, the directory buffer remains; choose another buffer or reopen elio.
