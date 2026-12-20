if vim.g.loaded_tandemtype then return end
vim.g.loaded_tandemtype = true

local tandemtype = require('tandemtype')
local constants = require('tandemtype.constants')
local daemon = require('tandemtype.daemon')

local function invite(args)
	local invitation = tandemtype.invite(args.bang)
	assert(invitation, 'No pending invitation')

	if not args.bang then
		vim.api.nvim_echo({ { invitation } }, false, {})
		return
	end

	local err_str = 'No clipboard provider. '
		.. 'Use :TandemInvite to display the invitation.'

	assert(vim.fn.has('clipboard') == 1, err_str)
	assert(vim.fn.setreg('+', invitation) == 0, 'Could not copy invitation')

	vim.notify('TandemType • Private invitation copied')
end

local function join(args)
	local code = args.args

	if code ~= '' then
		local valid = #code == constants.LOCAL_CODE_LEN and not code:find('%D')
		local err_str = 'Only six-digit local codes go here. '
			.. 'Use :TandemJoin for private invitations.'

		assert(valid and not args.bang, err_str)
		return tandemtype.join(code)
	end

	if not args.bang then return tandemtype.join() end

	local err_str = 'No clipboard provider. Use :TandemJoin to paste manually.'
	assert(vim.fn.has('clipboard') == 1, err_str)

	local invitation = vim.fn.getreg('+')
	assert(vim.trim(invitation) ~= '', 'Clipboard is empty')

	tandemtype.join(invitation)
end

local function command(name, callback, opts)
	vim.api.nvim_create_user_command(name, function(args)
		local ok, err = pcall(callback, args)
		if not ok then
			vim.notify(tostring(err), vim.log.levels.ERROR)
		end
	end, opts or {})
end

command('TandemBuild', tandemtype.build)

command('TandemHost', function(args)
	tandemtype.host(args.args)
end, { nargs = '?' })

command('TandemInvite', invite, { bang = true })
command('TandemJoin', join, { bang = true, nargs = '?' })

command('TandemLeave', tandemtype.leave)
command('TandemShare', tandemtype.share)
command('TandemFiles', tandemtype.files)
command('TandemJump', tandemtype.jump)
command('TandemFollow', tandemtype.follow)

command('TandemStatus', function()
	print(tandemtype.status())
end)

-- Let plugin managers finish setup() before checking the daemon.
vim.schedule(daemon.ensure)

vim.api.nvim_create_autocmd('PackChanged', {
	pattern = 'tandemtype',
	callback = function(args)
		if args.data.kind == 'update' then
			vim.schedule(daemon.ensure)
		end
	end,
})
