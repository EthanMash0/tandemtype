if vim.g.loaded_live_file_collaborator then return end
vim.g.loaded_live_file_collaborator = true

local function command(name, callback, opts)
    vim.api.nvim_create_user_command('Collab' .. name, function(args)
        local ok, err = pcall(callback, require('collab'), args)
        if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
    end, opts or {})
end

command('Host', function(c, args) c.host(args.args) end, { nargs = '?' })
command('Invite', function(c, args)
    local invitation = assert(c.invite(args.bang), 'No pending invitation')
    if args.bang then
        assert(vim.fn.has('clipboard') == 1, 'No clipboard provider. Use :CollabInvite to display the invitation.')
        assert(vim.fn.setreg('+', invitation) == 0, 'Could not copy invitation')
        vim.notify('Collab • Private invitation copied')
    else
        vim.api.nvim_echo({ { invitation } }, false, {})
    end
end, { bang = true })
command('Join', function(c, args)
    if args.args ~= '' then
        assert(not args.bang and args.args:match('^%d%d%d%d%d%d$'),
            'Only six-digit local codes go here. Use :CollabJoin for private invitations.')
        c.join(args.args)
    elseif args.bang then
        assert(vim.fn.has('clipboard') == 1, 'No clipboard provider. Use :CollabJoin to paste manually.')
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
