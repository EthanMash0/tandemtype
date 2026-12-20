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
        vim.health.ok('Daemon found at ' .. vim.fn.exepath(cmd))
    else
        vim.health.error('Daemon unavailable', {
            'Run cargo build --release --locked in the plugin directory',
            'Or set require("tandemtype").setup({cmd = "/path/to/tandemtype"})',
        })
    end
    if vim.fn.has('clipboard') == 0 then
        vim.health.info('Use :TandemInvite to show the invitation without a clipboard provider')
    end
end

return M
