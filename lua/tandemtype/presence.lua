local M = {}

local ns = vim.api.nvim_create_namespace('tandemtype')
local unpack = unpack or table.unpack

local highlights = {
	TandemCursor = 'Cursor',
	TandemInsert = 'DiagnosticInfo',
	TandemName = 'DiagnosticVirtualTextInfo',
	TandemSelection = 'Visual',
}

function M.colors()
	for name, link in pairs(highlights) do
		vim.api.nvim_set_hl(0, name, { default = true, link = link })
	end
end

local function line(buf, row)
	return vim.api.nvim_buf_get_lines(buf, row, row + 1, true)[1]
end

local function after_char(text, col)
	if col >= #text then return #text end
	return col + vim.str_utf_end(text, col + 1) + 1
end

-- Points in the adapter are always zero-based with UTF-8 byte columns.
---
---@param doc tandemtype.document
---@param insert_cursor boolean?
---@return any[]
function M.local_cursor(doc, insert_cursor)
	local pos = vim.api.nvim_win_get_cursor(0)
	local point = { pos[1] - 1, pos[2] }
	local selection = vim.NIL
	local mode = vim.api.nvim_get_mode().mode

	if mode == 'v' or mode == 'V' then
		local anchor = vim.fn.getpos('v')
		local first = { anchor[2] - 1, anchor[3] - 1 }
		local last = { point[1], point[2] }

		if first[1] > last[1] or (first[1] == last[1] and first[2] > last[2]) then
			first, last = last, first
		end

		local text = line(doc.buf, last[1])
		if mode == 'V' then
			first[2], last[2] = 0, #text
		elseif vim.o.selection ~= 'exclusive' then
			last[2] = after_char(text, last[2])
		end
		selection = { first, last }
	end

	local event = { 'cursor', doc.id, point, selection }
	if insert_cursor and mode:sub(1, 1) == 'i' then
		event[5] = true
	end

	return event
end

---
---@param session tandemtype.session
function M.clear(session)
	local buf = session.remote
	if buf and vim.api.nvim_buf_is_loaded(buf) then
		vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	end

	session.remote = nil
	session.mark = nil
	session.inserting = nil
	session.caret = nil
end

---
---@param session tandemtype.session
---@return integer[]?
function M.position(session)
	local buf = session.remote
	if not buf then return end
	return vim.api.nvim_buf_get_extmark_by_id(buf, ns, session.mark, {})
end

---
---@param session tandemtype.session
function M.refresh_caret(session)
	local buf = session.remote
	if not session.inserting then return end
	if not vim.api.nvim_buf_is_loaded(buf) then return end

	local row, col = unpack(M.position(session))
	if not row or row >= vim.api.nvim_buf_line_count(buf) then return end
	local pos = vim.api.nvim_win_get_cursor(0)

	-- Inline text would shift the local cursor one display cell right
	-- when both cursors occupy the same character. At EOL it doesn't.
	local same_buf = vim.api.nvim_get_current_buf() == buf
	local same_pos = pos[1] == row + 1 and pos[2] == col
	local overlap = same_buf and same_pos and col < #line(buf, row)

	if overlap and session.caret then
		vim.api.nvim_buf_del_extmark(buf, ns, session.caret)
		session.caret = nil
	elseif not overlap and not session.caret then
		session.caret = vim.api.nvim_buf_set_extmark(buf, ns, row, col, {
			virt_text = { { '▏', 'TandemInsert' } },
			virt_text_pos = 'inline',
			priority = 200,
		})
	end
end

---
---@param session tandemtype.session
---@param buf integer
---@param point tandemtype.point
---@param selection tandemtype.point[]|nil|userdata
---@param insert boolean?
function M.draw(session, buf, point, selection, insert)
	M.clear(session)
	session.remote = buf

	if selection and selection ~= vim.NIL then
		local first, last = unpack(selection)
		vim.api.nvim_buf_set_extmark(buf, ns, first[1], first[2], {
			end_row = last[1],
			end_col = last[2],
			hl_group = 'TandemSelection',
			priority = 150,
		})
	end

	local row, col = unpack(point)
	local text = line(buf, row)
	local opts = {
		virt_text = { { ' ' .. session.peer .. ' ', 'TandemName' } },
		virt_text_pos = 'eol',
		priority = 200,
	}

	-- Older daemons cannot signal Insert mode. A point past the last
	-- character still needs an inline caret. Neovim pads EOL virtual
	-- text by one cell, so reserve that placement for the name alone.
	if insert or col == #text then
		session.inserting = true
	else
		opts.end_col = after_char(text, col)
		opts.hl_group = 'TandemCursor'
	end

	session.mark = vim.api.nvim_buf_set_extmark(buf, ns, row, col, opts)
	M.refresh_caret(session)
end

-- A Normal-mode window normally clamps the cursor to the final character.
-- Temporarily allow the insertion point just past it for jump and follow.
---
---@param session tandemtype.session
function M.restore_virtualedit(session)
	local saved = session.virtualedit
	session.virtualedit = nil

	if not saved or not vim.api.nvim_win_is_valid(saved.win) then return end
	if vim.api.nvim_win_get_buf(saved.win) ~= saved.buf then return end

	local opts = vim.wo[saved.win][0]
	if opts.virtualedit == saved.applied then
		opts.virtualedit = saved.previous
	end
end

local function allow_onemore(session, win, buf)
	local value = vim.wo[win].virtualedit
	if value:find('onemore', 1, true) or value:find('all', 1, true) then
		return
	end

	local applied = 'onemore'
	if value ~= '' and value:lower() ~= 'none' then
		applied = value .. ',onemore'
	end

	session.virtualedit = {
		win = win,
		buf = buf,
		previous = vim.wo[win][0].virtualedit,
		applied = applied,
	}
	vim.wo[win][0].virtualedit = applied
end

---
---@param session tandemtype.session
---@param win integer
---@param point tandemtype.point
function M.move(session, win, point)
	local row, col = unpack(point)
	local buf = vim.api.nvim_win_get_buf(win)

	if col == 0 or col < #line(buf, row) then
		M.restore_virtualedit(session)
	elseif not session.virtualedit then
		allow_onemore(session, win, buf)
	end

	vim.api.nvim_win_set_cursor(win, { row + 1, col })
	M.refresh_caret(session)
end

return M
