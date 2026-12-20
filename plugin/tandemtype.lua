if vim.g.loaded_tandemtype then return end
vim.g.loaded_tandemtype = true

local function command(name, callback, opts)
    vim.api.nvim_create_user_command('Tandem' .. name, function(args)
        local ok, err = pcall(callback, require('tandemtype'), args)
        if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
    end, opts or {})
end

command('Build', function(c) c.build() end)
command('Host', function(c, args) c.host(args.args) end, { nargs = '?' })
command('Invite', function(c, args)
    local invitation = assert(c.invite(args.bang), 'No pending invitation')
    if args.bang then
        assert(vim.fn.has('clipboard') == 1, 'No clipboard provider. Use :TandemInvite to display the invitation.')
        assert(vim.fn.setreg('+', invitation) == 0, 'Could not copy invitation')
        vim.notify('TandemType • Private invitation copied')
    else
        vim.api.nvim_echo({ { invitation } }, false, {})
    end
end, { bang = true })
command('Join', function(c, args)
    if args.args ~= '' then
        assert(not args.bang and args.args:match('^%d%d%d%d%d%d$'),
            'Only six-digit local codes go here. Use :TandemJoin for private invitations.')
        c.join(args.args)
    elseif args.bang then
        assert(vim.fn.has('clipboard') == 1, 'No clipboard provider. Use :TandemJoin to paste manually.')
        local invitation = vim.fn.getreg('+')
        assert(vim.trim(invitation) ~= '', 'Clipboard is empty')
        c.join(invitation)
    else
        c.join()
    end
end, { bang = true, nargs = '?' })
command('Leave', function(c) c.leave() end)
command('Share', function(c) c.share() end)
command('Files', function(c) c.files() end)
command('Jump', function(c) c.jump() end)
command('Follow', function(c) c.follow() end)
command('Status', function(c) print(c.status()) end)

-- Let plugin managers finish setup() before deciding who owns the daemon.
local function check_daemon()
    require('tandemtype.daemon').ensure()
end
vim.schedule(check_daemon)
vim.api.nvim_create_autocmd('PackChanged', {
    pattern = 'tandemtype',
    callback = function(ev)
        if ev.data.kind == 'update' then vim.schedule(check_daemon) end
    end,
})
