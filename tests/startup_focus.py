"""Exercise `nvim .` with an actual TUI and a long-running elio job."""

import fcntl
import json
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import tempfile
import termios
import time

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    bin_dir = root / 'bin'
    bin_dir.mkdir()
    elio = bin_dir / 'elio'
    elio.write_text(
        '#!/bin/sh\n'
        'if [ "$1" = --help ]; then echo "elio ipc"; echo "--origin-id <ID>"; exit 0; fi\n'
        'if [ \"$1\" = ipc ]; then\n'
        '  IFS= read -r hello\n'
        "  echo '{\"version\":1,\"type\":\"ready\",\"connection_id\":\"test\",\"capabilities\":[\"events\",\"preflight\"],\"reconciliation_required\":false}'\n"
        '  while IFS= read -r ignored; do :; done\n'
        '  exit 0\n'
        'fi\n'
        '[ "$1" = --origin-id ] && [ -n "$2" ] && [ "$3" = --chooser-file ] || exit 2\n'
        'exec sleep 10\n'
    )
    elio.chmod(0o755)
    init = root / 'init.lua'
    init.write_text(
        'vim.opt.runtimepath:prepend(' + json.dumps(str(repo)) + ')\n'
        "require('elio').setup({ open_for_directories = true })\n"
    )
    socket = str(root / 'nvim.sock')
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 110, 0, 0))
    env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ['PATH'], TERM='xterm-256color')
    proc = subprocess.Popen(
        ['nvim', '--clean', '-u', str(init), '--listen', socket, '.'],
        cwd=root, stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True,
    )
    os.close(slave)
    expr = "get(nvim_win_get_config(0), 'relative', '') . '|' . &buftype . '|' . len(nvim_list_wins()) . '|' . len(nvim_list_uis())"
    state = ''
    try:
        deadline = time.monotonic() + 7
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                break
            if select.select([master], [], [], 0.1)[0]:
                try:
                    os.read(master, 65536)
                except OSError:
                    break
            if not os.path.exists(socket):
                continue
            result = subprocess.run(
                ['nvim', '--server', socket, '--remote-expr', expr],
                capture_output=True, text=True, timeout=2,
            )
            if result.returncode == 0:
                state = result.stdout.strip()
                if state.endswith('|2|1'):
                    time.sleep(0.2)  # Allow startup to finish restoring its original window.
                    state = subprocess.run(
                        ['nvim', '--server', socket, '--remote-expr', expr],
                        capture_output=True, text=True, timeout=2,
                    ).stdout.strip()
                    break
        assert state == 'editor|terminal|2|1', f'focus is not in elio: {state!r}'
        print('nvim . focuses the elio float')
    finally:
        try:
            os.write(master, b'\x1c\x0e:qa!\r')
        except OSError:
            pass
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=2)
        os.close(master)
