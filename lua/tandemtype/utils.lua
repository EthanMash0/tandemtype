local M = {}

local presence = require('tandemtype.presence')
local state = require('tandemtype.state')

local unpack = unpack or table.unpack

---
---@param msg string
---@param level integer?
function M.notify(msg, level)
	vim.notify('TandemType • ' .. msg, level or vim.log.levels.INFO)
end

---
---@param session tandemtype.session
---@return boolean
function M.pending(session)
	for _, doc in pairs(session.docs) do
		if doc.synced ~= doc.generation then return true end
	end
	return false
end

---
---@param session tandemtype.session
---@param reason string
---@param failed boolean?
function M.finish(session, reason, failed)
	if session ~= state.active then return end

	state.active = nil
	presence.clear(session)
	presence.restore_virtualedit(session)
	vim.api.nvim_del_augroup_by_id(session.group)

	if M.pending(session) then
		reason = reason .. '. Some edits are unconfirmed. Keep your buffers.'
		failed = true
	end

	session.invite = nil
	session.code = nil
	M.notify(reason, failed and vim.log.levels.WARN or nil)
end

---
---@param session tandemtype.session
---@param reason string
function M.abort(session, reason)
	if state.active ~= session then return end
	M.finish(session, reason, true)
	pcall(vim.fn.jobstop, session.channel)
end

---
---@param session tandemtype.session
---@param args any[]
function M.send(session, args)
	local channel = session.channel
	local ok, err = pcall(vim.rpcnotify, channel, 'tandemtype', unpack(args))

	if not ok then
		vim.schedule(function()
			M.abort(session, tostring(err))
		end)
	end
end

return M
