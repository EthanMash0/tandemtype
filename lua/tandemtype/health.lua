local M = {}

function M.check()
    vim.health.start('TandemType')
    if vim.fn.has('nvim-0.13') == 1 then
        vim.health.ok('Neovim ' .. tostring(vim.version()))
    else
        vim.health.error('Requires Neovim 0.13 or later')
    end
    local daemon = require('tandemtype.daemon')
    local cmd, expected = daemon.binary(), daemon.version()
    if daemon.status() then
        vim.health.info('Daemon ' .. expected .. ' • ' .. daemon.status())
        return
    end
    if daemon.error then vim.health.error(daemon.error, { 'Retry with :TandemBuild' }) end
    if vim.fn.executable(cmd) == 1 then
        local ok, result = pcall(function()
            return vim.system({ cmd, '--version' }, { text = true }):wait(3000)
        end)
        local version = ok and (result.stdout or ''):match('^tandemtype (%S+)')
        if not version or result.code ~= 0 then
            vim.health.error('Could not verify the daemon version', { 'Run :TandemBuild or check setup({cmd=...})' })
        elseif version ~= expected then
            vim.health.warn('Found daemon ' .. version .. ', expected ' .. expected, {
                'Run :TandemBuild or update your custom executable',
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
