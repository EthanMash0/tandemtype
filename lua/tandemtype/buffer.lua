local M = {}

local presence = require('tandemtype.presence')
local state = require('tandemtype.state')
local utils = require('tandemtype.utils')

local anchors = vim.api.nvim_create_namespace('tandemtype.local_cursors')
local unpack = unpack or table.unpack

-- The offset past the last line depends on 'eol' and 'fixeol'. The
-- protocol shares only the visible text, with LF between lines.
local function size(buf)
	local last = vim.api.nvim_buf_line_count(buf) - 1
	local text = vim.api.nvim_buf_get_lines(buf, last, -1, true)[1]
	return vim.api.nvim_buf_get_offset(buf, last) + #text
end

-- Ordinary typing only needs the inserted bytes, even on very long lines.
local function inline_edit(doc, batch, count, length)
	if #batch.spans ~= 1 or not batch.inline or batch.first >= count then
		return
	end

	local start, removed, added = unpack(batch.spans[1])
	local col = start - vim.api.nvim_buf_get_offset(doc.buf, batch.first)
	if col < 0 or doc.size - removed + added ~= length then return end

	local row = batch.first
	local line = vim.api.nvim_buf_get_lines(doc.buf, row, row + 1, true)[1]
	if col + added > #line then return end

	return { 'bytes', doc.id, start, removed, line:sub(col + 1, col + added) }
end

local function line_edit(doc, batch, count, length)
	local buf = doc.buf
	-- Include adjacent separators when an operation adds or removes
	-- whole lines at the start or end of the buffer.
	local first = math.max(0, math.min(batch.first, count) - 1)
	local last = math.min(count, batch.last + 2)
	local start = vim.api.nvim_buf_get_offset(buf, first)
	local lines = vim.api.nvim_buf_get_lines(buf, first, last, true)
	local text = table.concat(lines, '\n')
	local removed = doc.size - length + #text

	local valid = removed >= 0 and start + removed <= doc.size
	assert(valid, 'Inconsistent buffer byte range')

	return { 'bytes', doc.id, start, removed, text, batch.spans }
end

---
---@param session tandemtype.session
---@param doc tandemtype.document
function M.flush(session, doc)
	local batch = doc.batch
	if not batch or session.invalid then return end

	local buf = doc.buf
	local count = vim.api.nvim_buf_line_count(buf)
	local length = size(buf)
	local edit = inline_edit(doc, batch, count, length)
		or line_edit(doc, batch, count, length)

	doc.batch = nil
	doc.size = length
	utils.send(session, edit)
end

local function connected(session)
	return state.active == session and session.peer and not session.invalid
end

local function report_cursor(session)
	if not connected(session) then return end

	local doc = session.buffers[vim.api.nvim_get_current_buf()]
	if doc then
		M.flush(session, doc)
		utils.send(session, presence.local_cursor(doc, session.insert_cursor))
	else
		utils.send(session, { 'away' })
	end
end

---
---@param session tandemtype.session
function M.cursor(session)
	if session.timer then return end

	session.timer = vim.defer_fn(function()
		session.timer = nil
		report_cursor(session)
	end, 25)
end

local function attach(session, buf, id, label)
	local doc = {
		buf = buf,
		id = id,
		label = label,
		generation = 0,
		synced = 0,
		size = size(buf),
	}

	session.docs[id] = doc
	session.buffers[buf] = doc

	local function invalidated()
		if state.active ~= session then return end

		session.invalid = true

		vim.schedule(function()
			utils.abort(session, 'Shared buffer unloaded or reloaded')
		end)
	end

	local function send_changes()
		if not connected(session) then return end

		local ok, err = pcall(M.flush, session, doc)
		if not ok then return utils.abort(session, tostring(err)) end

		-- Send the insertion point with the edit, ahead of the cursor timer.
		if vim.api.nvim_get_current_buf() == buf then
			report_cursor(session)
		end
	end

	local function on_bytes(
		_, _, _, row, _, start,
		old_rows, _, removed,
		new_rows, _, added
	)
		if state.active ~= session then return true end
		if session.invalid or doc.applying or not session.peer then return end

		-- Commands like J report the splice before changing the text.
		-- Mark stale patches now and read the buffer after the command.
		if not doc.batch then
			doc.generation = doc.generation + 1
			doc.batch = {
				first = row,
				last = row,
				inline = old_rows == 0 and new_rows == 0,
				spans = {},
			}
			vim.schedule(send_changes)
		end

		local batch = doc.batch
		batch.first = math.min(batch.first, row)
		batch.last = math.max(batch.last + new_rows - old_rows, row + new_rows)
		table.insert(batch.spans, { start, removed, added })
	end

	local attached = vim.api.nvim_buf_attach(buf, false, {
		on_bytes = on_bytes,
		on_detach = invalidated,
		on_reload = invalidated,
	})
	assert(attached, 'Could not track buffer')
	M.cursor(session)
end

---
---@param buf integer
---@return boolean
function M.eligible(buf)
	if not vim.api.nvim_buf_is_loaded(buf) then return false end

	local bo = vim.bo[buf]
	if bo.buftype ~= '' or not bo.modifiable or bo.binary then return false end
	return vim.api.nvim_buf_get_name(buf) ~= ''
end

---
---@param session tandemtype.session
---@param buf integer
---@param id integer
function M.snapshot(session, buf, id)
	assert(M.eligible(buf), 'Choose a named, editable text buffer')

	local path = vim.api.nvim_buf_get_name(buf)
	local label = vim.fs.basename(path)
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
	local text = table.concat(lines, '\n')

	local valid = #text <= 2 * 1024 * 1024 and not text:find('%z')
	assert(valid, 'Expected a UTF-8 file up to 2 MiB')

	local doc = session.docs[id]
	if doc then
		assert(path == doc.path, 'Shared buffer renamed while waiting')
		doc.size = #text
		doc.batch = nil
		doc.generation = 0
		doc.synced = 0
	else
		attach(session, buf, id, label)
		session.docs[id].path = path
	end

	utils.send(session, { 'share', id, label, text })
end

---
---@param session tandemtype.session
---@param buf integer
function M.share(session, buf)
	assert(not session.buffers[buf], 'Already sharing this buffer')
	assert(#session.docs < 16, 'Session is limited to 16 documents')
	M.snapshot(session, buf, #session.docs + 1)
end

---
---@param buf integer
function M.display(buf)
	local win = vim.fn.bufwinid(buf)
	if win ~= -1 then
		vim.api.nvim_set_current_win(win)
		return
	end

	if vim.bo.buftype ~= '' or vim.bo.modified then
		vim.cmd('split')
	end
	vim.api.nvim_win_set_buf(0, buf)
end

local function detect_filetype(buf, label)
	-- Give the guest's own detectors a basename and the actual buffer.
	-- Never name the buffer, trigger BufRead, or evaluate modelines.
	if label:find('[/\\:]') or label == '.' or label == '..' then return end

	vim.api.nvim_buf_call(buf, function()
		if vim.bo[buf].filetype ~= '' then return end
		local ft, on_detect = vim.filetype.match({ filename = label, buf = buf })
		if ft then
			if on_detect then on_detect(buf) end
			vim.bo[buf].filetype = ft
		end
	end)
end

---
---@param session tandemtype.session
---@param id integer
---@param label string
---@param text string
function M.open(session, id, label, text)
	local buf = vim.api.nvim_create_buf(true, false)
	local bo = vim.bo[buf]
	bo.swapfile = false
	bo.undofile = false
	bo.modeline = false
	bo.bufhidden = 'hide'
	vim.b[buf].tandemtype_label = label

	-- Undo should never roll back the initial snapshot to a vacant buffer.
	local undo = bo.undolevels
	bo.undolevels = -1
	local lines = vim.split(text, '\n', { plain = true })
	vim.api.nvim_buf_set_lines(buf, 0, -1, true, lines)
	bo.undolevels = undo

	attach(session, buf, id, label)

	local ok, err = pcall(detect_filetype, buf, label)
	if not ok then
		local err_str = 'Filetype detection failed: ' .. tostring(err)
		utils.notify(err_str, vim.log.levels.WARN)
	end

	if vim.tbl_count(session.docs) == 1 then M.display(buf) end
	utils.notify('Shared ' .. label .. '  (:TandemFiles)')
end

-- Neovim can leave an Insert-mode cursor on the old row when text is
-- inserted exactly at its position. Track the original text in every
-- split, across the entire patch, without switching windows or modes.
local function mark_cursors(buf)
	local marks = {}
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		local pos = vim.api.nvim_win_get_cursor(win)
		local row, col = pos[1] - 1, pos[2]

		-- At the end of a nonempty line, stay on this line when a peer
		-- opens the next one. Otherwise follow the text on the right.
		local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, true)[1]
		local at_end = col > 0 and col == #line
		marks[win] = vim.api.nvim_buf_set_extmark(buf, anchors, row, col, {
			right_gravity = not at_end,
		})
	end

	return marks
end

local function apply_edits(buf, edits)
	local marks = {}
	for _, edit in ipairs(edits) do
		local first, last, text = unpack(edit)
		if first[1] ~= last[1] or text:find('\n', 1, true) then
			marks = mark_cursors(buf)
			break
		end
	end

	for _, edit in ipairs(edits) do
		local first, last, text = unpack(edit)
		local lines = vim.split(text, '\n', { plain = true })
		vim.api.nvim_buf_set_text(buf, first[1], first[2], last[1], last[2], lines)
	end

	for win, mark in pairs(marks) do
		local valid = vim.api.nvim_win_is_valid(win)
		if valid and vim.api.nvim_win_get_buf(win) == buf then
			local point = vim.api.nvim_buf_get_extmark_by_id(buf, anchors, mark, {})
			local row, col = unpack(point)
			local pos = vim.api.nvim_win_get_cursor(win)
			if row and (pos[1] ~= row + 1 or pos[2] ~= col) then
				vim.api.nvim_win_set_cursor(win, { row + 1, col })
			end
		end
	end
end

---
---@param session tandemtype.session
---@param id integer
---@param generation integer
---@param edits tandemtype.edit[]
function M.patch(session, id, generation, edits)
	local doc = session.docs[id]
	M.flush(session, doc)

	-- The editor may have changed since Rust computed the patch. Request
	-- a rebase, leaving the user's keystrokes intact.
	local current = generation == doc.generation
	if current then
		doc.applying = true
		local ok, err = pcall(apply_edits, doc.buf, edits)
		doc.applying = false
		vim.api.nvim_buf_clear_namespace(doc.buf, anchors, 0, -1)
		if not ok then error(err) end

		doc.size = size(doc.buf)
		presence.refresh_caret(session)
	end

	utils.send(session, { 'applied', id, generation, current })
	if current then M.cursor(session) end
end

return M
