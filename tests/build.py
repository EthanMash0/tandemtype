"""Exercise plugin startup in disposable checkouts, without compiling dependencies."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


# Track every external command launched by the plugin, including version
# probes. Keep the editor event loop running while asynchronous checks finish.
DRIVER = r"""
local root = vim.env.BUILD_TEST_ROOT
vim.opt.rtp:prepend(root)
local system = vim.system
vim.system = function(args, ...)
    vim.fn.writefile({args[1] == 'cargo' and 'cargo' or 'probe'}, root .. '/calls', 'a')
    return system(args, ...)
end
vim.cmd.runtime('plugin/tandemtype.lua')
local c = require('tandemtype')
local d = require('tandemtype.daemon')
local mode = vim.env.BUILD_TEST_MODE
if mode == 'cmd' then c.setup({cmd = 'custom-daemon'}) end
if mode == 'disabled' then c.setup({auto_build = false}) end
local function settle()
    local scheduled = false
    vim.schedule(function() scheduled = true end)
    assert(vim.wait(10000, function() return scheduled and not d.status() end, 5))
end
local launched
if mode == 'cancel' or mode == 'queue' or mode == 'rename' then
    vim.fn.jobstart = function(args)
        assert(args[1] == d.binary() and args[2] == 'nvim')
        launched = true
        return 7
    end
    vim.rpcnotify = function() end
    vim.api.nvim_buf_set_name(0, root .. '/sample')
    c.host()
    assert(c.status():find('queued') and not launched)
    if mode == 'cancel' then c.leave() end
    if mode == 'rename' then vim.api.nvim_buf_set_name(0, root .. '/other') end
end
settle()
if mode == 'queue' then
    assert(launched and c.status() == 'Waiting for guest')
    c.leave()
else
    assert(not launched)
end
if mode == 'update' then
    vim.fn.writefile({'// updated'}, root .. '/src/main.rs', 'a')
    vim.api.nvim_exec_autocmds('PackChanged', {pattern = root, data = {kind = 'update'}})
    settle()
elseif mode == 'manual' then
    vim.cmd.TandemBuild()
    settle()
end
if mode == 'fail' then
    assert(d.error and d.error:find('build test failure'))
else
    assert(not d.error, d.error)
    assert(c.status() == 'Offline')
end
"""


def test(root):
    for name in ['plugin', 'lua']:
        shutil.copytree(name, root / name)
    (root / 'src').mkdir()
    (root / 'src/main.rs').write_text('// initial')
    (root / 'Cargo.lock').write_text('test')
    (root / 'driver.lua').write_text(DRIVER)
    manifest = root / 'Cargo.toml'
    manifest.write_text('[package]\nversion = "0.2.0"\n')
    calls = root / 'calls'
    cargo = root / 'cargo'
    cargo.write_text("""#!/bin/sh
set -eu
test "$PWD" = "$BUILD_TEST_ROOT"
test "$1 $2 $3" = "build --release --locked"
sleep 0.1
if [ "$BUILD_TEST_MODE" = fail ]; then echo 'build test failure' >&2; exit 1; fi
mkdir -p target/release
version=$(cut -d '"' -f2 Cargo.toml | tail -1)
printf '#!/bin/sh\\necho "tandemtype %s"\\n' "$version" > target/release/tandemtype
chmod +x target/release/tandemtype
""")
    cargo.chmod(0o755)

    def run(expected, mode='default', count=1):
        calls.write_text('')
        env = dict(os.environ, BUILD_TEST_ROOT=str(root), BUILD_TEST_MODE=mode,
                   PATH=f"{root}:{os.environ['PATH']}", XDG_STATE_HOME=str(root),
                   XDG_RUNTIME_DIR=str(root), NVIM_LOG_FILE=str(root / 'log'))
        cmd = ['nvim', '--clean', '-n', '-i', 'NONE', '-l', str(root / 'driver.lua')]
        jobs = [subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True) for _ in range(count)]
        for job in jobs:
            output, _ = job.communicate(timeout=15)
            assert job.returncode == 0, (mode, output)
        actual = calls.read_text().splitlines()
        assert actual == expected, (mode, actual, expected)

    build = ['cargo', 'probe']
    run([], 'cmd')
    run([], 'disabled')
    run(build, count=3)
    run([])  # Warm startup has no subprocesses.
    (root / 'README.md').write_text('docs only')
    run([])
    run(build, 'update')
    run(build, 'manual')
    (root / 'target/.tandemtype-verified').unlink()
    run(['probe'])  # Adopt a prebuilt release.
    (root / 'target/.tandemtype-verified').unlink()
    (root / 'src/main.rs').write_text('// new code, same version')
    run(build, 'queue')
    (root / 'Cargo.lock').write_text('changed dependencies')
    run(build, 'rename')
    manifest.write_text('[package]\nversion = "0.3.0"\n')
    run(build)
    run([])
    binary = root / 'target/release/tandemtype'
    binary.write_text('#!/bin/sh\necho "tandemtype 0.1.0"\n')
    run(['probe', *build])
    binary.unlink()
    run(['cargo'], 'fail')
    assert not (root / 'target/.tandemtype-building').exists()
    (root / 'target/.tandemtype-building').write_text('99999999')
    run(build, 'cancel')
    run([])


with tempfile.TemporaryDirectory() as directory:
    test(Path(directory) / 'plugins with spaces' / 'tandemtype')
print('automatic daemon builds OK')
