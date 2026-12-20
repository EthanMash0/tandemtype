local M = {}

local buffer = require('tandemtype.buffer')
local config = require('tandemtype.config')
local daemon = require('tandemtype.daemon')
local presence = require('tandemtype.presence')
local state = require('tandemtype.state')
local utils = require('tandemtype.utils')

local unpack = unpack or table.unpack

M.setup = config.setup
M.binary = daemon.binary

function M.build()
	daemon.ensure(nil, true)
end

local function connected(session, event)
	session.peer = event[2]
	session.invite = nil
	session.code = nil
	session.insert_cursor = event[3] == true

	if session.host then
		local path = vim.api.nvim_buf_get_name(session.first)
		assert(path == session.path, 'Original buffer changed while waiting')

		if #session.docs == 0 then
			buffer.share(session, session.first)
		else
			for id, doc in ipairs(session.docs) do
				buffer.snapshot(session, doc.buf, id)
			end
			buffer.cursor(session)
		end
	end

	utils.notify('Connected to ' .. session.peer)
end

local function update_cursor(session, event)
	local doc = session.docs[event[2]]
	if event[3] ~= doc.generation then return end

	local point = event[4]
	presence.draw(session, doc.buf, point, event[5], event[6] == true)

	if session.follow ~= vim.api.nvim_get_current_win() then return end
	if vim.api.nvim_get_mode().mode ~= 'n' then return end

	local ok = pcall(function()
		if vim.api.nvim_get_current_buf() ~= doc.buf then
			vim.api.nvim_win_set_buf(session.follow, doc.buf)
		end
		presence.move(session, session.follow, point)
	end)

	if not ok then
		session.follow = nil
		presence.restore_virtualedit(session)
	end
end

local function disconnected(session, left)
	local warning = utils.pending(session)
	presence.clear(session)
	presence.restore_virtualedit(session)

	session.peer = nil
	session.follow = nil
	session.insert_cursor = nil

	for _, doc in ipairs(session.docs) do
		doc.batch = nil
		doc.generation = 0
		doc.synced = 0
	end

	-- Fence off notifications still in flight from the previous peer.
	utils.send(session, { 'resume' })

	local reason = left and 'Peer left' or 'Peer disconnected'
	if warning then
		reason = reason .. '. Some edits were unconfirmed. Your buffers are intact'
	end
	local level = warning and vim.log.levels.WARN or nil
	utils.notify(reason .. '. Still hosting.', level)
end

local function handle(session, event)
	local kind = event[1]

	if kind == 'invite' then
		session.invite = event[2]
		if type(event[3]) == 'string' then
			session.code = event[3]
			utils.notify('Join locally with :TandemJoin ' .. session.code)
		else
			local msg = 'Waiting for a peer. :TandemInvite! copies the invitation, '
				.. ':TandemInvite displays it.'
			utils.notify(msg)
		end
	elseif kind == 'connected' then
		connected(session, event)
	elseif kind == 'open' then
		buffer.open(session, unpack(event, 2))
	elseif kind == 'patch' then
		buffer.patch(session, unpack(event, 2))
	elseif kind == 'synced' then
		session.docs[event[2]].synced = event[3]
	elseif kind == 'cursor' then
		update_cursor(session, event)
	elseif kind == 'away' then
		presence.clear(session)
		presence.restore_virtualedit(session)
	elseif kind == 'disconnected' and session.host then
		disconnected(session, event[2])
	elseif kind == 'left' then
		utils.finish(session, 'Peer left')
	elseif kind == 'error' then
		utils.finish(session, event[2], true)
	end
end

---
---@param channel integer
---@param event any[]
function M._event(channel, event)
	local session = state.active
	if not session or session.invalid then return end
	if session.channel ~= channel then return end

	local ok, err = pcall(handle, session, event)
	if not ok then utils.abort(session, tostring(err)) end
end

local function setup_autocmds(session)
	local group = vim.api.nvim_create_augroup('TandemSession', { clear = true })

	local events = { 'CursorMoved', 'CursorMovedI', 'BufEnter', 'ModeChanged' }
	vim.api.nvim_create_autocmd(events, {
		group = group,
		callback = function()
			presence.refresh_caret(session)
			buffer.cursor(session)
		end,
	})

	vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave', 'InsertEnter' }, {
		group = group,
		callback = function(args)
			if args.event ~= 'BufLeave' then session.follow = nil end
			presence.restore_virtualedit(session)
		end,
	})

	vim.api.nvim_create_autocmd('CursorMoved', {
		group = group,
		callback = function()
			if not session.virtualedit or session.follow then return end
			if vim.fn.col('.') ~= vim.fn.col('$') then
				presence.restore_virtualedit(session)
			end
		end,
	})

	presence.colors()
	vim.api.nvim_create_autocmd('ColorScheme', {
		group = group,
		callback = presence.colors,
	})

	return group
end

local function launch(host, arg, buf)
	local cmd = M.binary()
	local err_str = 'Run :TandemBuild or set setup({cmd=...})'
	assert(vim.fn.executable(cmd) == 1, err_str)

	local session = {
		host = host,
		docs = {},
		buffers = {},
	}
	if host then
		session.first = buf
		session.path = vim.api.nvim_buf_get_name(buf)
	end

	session.channel = vim.fn.jobstart({ cmd, 'nvim' }, {
		rpc = true,
		on_exit = function(_, code)
			vim.schedule(function()
				utils.finish(session, 'Daemon exited (' .. code .. ')', true)
			end)
		end,
	})
	assert(session.channel > 0, 'Failed to start tandemtype')
	state.active = session

	session.group = setup_autocmds(session)
	local action = host and 'host' or 'join'
	utils.send(session, { action, session.channel, config.options.name, arg })
end

local function start(host, arg)
	assert(vim.fn.has('nvim-0.13') == 1, 'Requires Neovim 0.13+')
	local err_str = 'Use :TandemLeave before starting another session'
	assert(not state.active and not state.starting, err_str)

	local buf = vim.api.nvim_get_current_buf()
	if host then
		assert(buffer.eligible(buf), 'Choose a named, editable text buffer')
	end

	-- Remember the chosen buffer even if the user changes windows while
	-- Cargo is working. Never share a renamed or unloaded buffer.
	local request = { path = vim.api.nvim_buf_get_name(buf) }
	state.starting = request

	daemon.ensure(function(ok)
		if state.starting ~= request then return end
		state.starting = nil
		if not ok then return end

		local valid = not host or (buffer.eligible(buf)
			and vim.api.nvim_buf_get_name(buf) == request.path)

		if not valid then
			err_str = 'Original buffer changed while waiting for the daemon'
			utils.notify(err_str, vim.log.levels.WARN)
			return
		end

		launch(host, arg, buf)
	end)
end

---
---@param address string?
function M.host(address)
	start(true, address and address ~= '' and address or config.options.bind)
end

---
---@param full boolean?
---@return string?
function M.invite(full)
	local session = state.active
	if not session then return end
	if not full and session.code then return session.code end
	return session.invite
end

---
---@param invitation string?
function M.join(invitation)
	if not invitation then
		invitation = vim.fn.inputsecret('TandemType code or invitation: ')
	end

	if invitation ~= '' then start(false, vim.trim(invitation)) end
end

function M.leave()
	state.starting = nil
	local session = state.active
	if not session then return end

	for _, doc in ipairs(session.docs) do
		buffer.flush(session, doc)
	end

	utils.send(session, { 'leave' })
	utils.finish(session, 'Left session')
end

function M.share()
	local session = state.active
	assert(session and session.host and session.peer, 'Connect as host first')

	buffer.share(session, vim.api.nvim_get_current_buf())
end

function M.files()
	local session = state.active
	assert(session and session.peer, 'No connected peer')

	vim.ui.select(session.docs, {
		prompt = 'Shared buffers',
		format_item = function(doc)
			return ('%d  %s'):format(doc.id, doc.label)
		end,
	}, function(doc)
		if doc and session == state.active then
			buffer.display(doc.buf)
		end
	end)
end

function M.jump()
	local session = state.active
	local point = session and presence.position(session)
	assert(point and #point == 2, 'Peer is outside the shared buffers')
	buffer.display(session.remote)
	presence.move(session, vim.api.nvim_get_current_win(), point)
end

function M.follow()
	local session = assert(state.active, 'No session')
	if session.follow then
		session.follow = nil
		presence.restore_virtualedit(session)
		utils.notify('Stopped following')
	else
		M.jump()
		session.follow = vim.api.nvim_get_current_win()
		utils.notify('Following ' .. session.peer)
	end
end

---
---@return string
function M.status()
	local session = state.active
	if not session then
		local status = daemon.status()
		if status then
			local queued = state.starting and ' • session queued' or ''
			return 'Daemon ' .. status .. queued
		end

		if daemon.error then
			return 'Daemon unavailable • :checkhealth tandemtype'
		end
		return 'Offline'
	end

	if not session.peer then
		return session.host and 'Waiting for guest' or 'Connecting'
	end

	local doc = session.buffers[vim.api.nvim_get_current_buf()]
	local label = doc and (' • ' .. doc.label) or ''
	local action = session.follow and 'Following' or 'With'
	local sync = utils.pending(session) and 'syncing' or 'connected'

	return ('%s %s • %s%s'):format(action, session.peer, sync, label)
end

return M
