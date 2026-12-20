local M = {}

function M.check()
    vim.health.start('TandemType')
    if vim.fn.has('nvim-0.13') == 1 then
        vim.health.ok('Neovim ' .. tostring(vim.version()))
    else
        vim.health.error('Requires Neovim 0.13 or later')
    end
    local cmd = require('tandemtype').binary()
    if vim.fn.executable(cmd) == 1 then
        local result = vim.system({ cmd, '--version' }, { text = true }):wait(2000)
        local version = (result.stdout or ''):match('^tandemtype (%d+%.%d+%.%d+)')
        if result.code ~= 0 or not version then
            vim.health.error('Could not verify the daemon version', { 'Run :TandemBuild or check setup({cmd=...})' })
        elseif vim.version.lt(version, '0.2.0') then
            vim.health.warn('Daemon ' .. version .. ' predates persistent hosting', {
                'Run :TandemBuild and start a new session after the build finishes',
            })
        else
            vim.health.ok('Daemon ' .. version .. ' at ' .. vim.fn.exepath(cmd))
        end
    else
        vim.health.error('Daemon unavailable', {
            'Run :TandemBuild to compile the installed plugin',
            'Or set require("tandemtype").setup({cmd = "/path/to/tandemtype"})',
        })
    end
    if vim.fn.has('clipboard') == 0 then
        vim.health.info('Use :TandemInvite to show the invitation without a clipboard provider')
    end
end

return M
