local api = vim.api
local M = {}
local ns = api.nvim_create_namespace('tandemtype')

function M.colors()
    api.nvim_set_hl(0, 'TandemCursor', { default = true, link = 'Cursor' })
    api.nvim_set_hl(0, 'TandemInsert', { default = true, link = 'DiagnosticInfo' })
    api.nvim_set_hl(0, 'TandemName', { default = true, link = 'DiagnosticVirtualTextInfo' })
    api.nvim_set_hl(0, 'TandemSelection', { default = true, link = 'Visual' })
end

local function line(buf, row)
    return api.nvim_buf_get_lines(buf, row, row + 1, true)[1]
end

local function after_char(text, col)
    if col >= #text then return #text end
    return col + vim.str_utf_end(text, col + 1) + 1
end

-- Points in the adapter are always zero-based with UTF-8 byte columns.
function M.local_cursor(doc, insert_cursor)
    local pos = api.nvim_win_get_cursor(0)
    local point = { pos[1] - 1, pos[2] }
    local selection = vim.NIL
    local mode = api.nvim_get_mode().mode
    if mode == 'v' or mode == 'V' then
        local anchor = vim.fn.getpos('v')
        local first, last = { anchor[2] - 1, anchor[3] - 1 }, vim.deepcopy(point)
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
    if insert_cursor and mode:sub(1, 1) == 'i' then event[5] = true end
    return event
end

function M.clear(session)
    local buf = session.remote
    if buf and api.nvim_buf_is_loaded(buf) then
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
    session.remote, session.mark = nil, nil
    session.inserting, session.caret = nil, nil
end

function M.position(session)
    if not session.remote then return end
    return api.nvim_buf_get_extmark_by_id(session.remote, ns, session.mark, {})
end

function M.refresh_caret(session)
    local buf = session.remote
    if not session.inserting or not api.nvim_buf_is_loaded(buf) then return end
    local row, col = unpack(M.position(session))
    if not row or row >= api.nvim_buf_line_count(buf) then return end
    local pos = api.nvim_win_get_cursor(0)
    -- Inline text would shift the local cursor one display cell right
    -- when both cursors occupy the same character. At EOL it doesn't.
    local overlap = api.nvim_get_current_buf() == buf and pos[1] == row + 1
        and pos[2] == col and col < #line(buf, row)
    if overlap and session.caret then
        api.nvim_buf_del_extmark(buf, ns, session.caret)
        session.caret = nil
    elseif not overlap and not session.caret then
        session.caret = api.nvim_buf_set_extmark(buf, ns, row, col, {
            virt_text = { { '▏', 'TandemInsert' } },
            virt_text_pos = 'inline', priority = 200,
        })
    end
end

function M.draw(session, buf, point, selection, insert)
    M.clear(session)
    session.remote = buf
    if selection and selection ~= vim.NIL then
        local a, b = unpack(selection)
        api.nvim_buf_set_extmark(buf, ns, a[1], a[2], {
            end_row = b[1], end_col = b[2], hl_group = 'TandemSelection', priority = 150,
        })
    end
    local row, col = unpack(point)
    local text = line(buf, row)
    local opts = {
        virt_text = { { ' ' .. session.peer .. ' ', 'TandemName' } },
        virt_text_pos = 'eol', priority = 200,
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
    session.mark = api.nvim_buf_set_extmark(buf, ns, row, col, opts)
    M.refresh_caret(session)
end

-- A Normal-mode window normally clamps the cursor to the final character.
-- Temporarily allow the insertion point just past it for jump and follow.
function M.restore_virtualedit(session)
    local v = session.virtualedit
    session.virtualedit = nil
    if v and api.nvim_win_is_valid(v.win) and api.nvim_win_get_buf(v.win) == v.buf
        and vim.wo[v.win][0].virtualedit == v.applied then
        vim.wo[v.win][0].virtualedit = v.previous
    end
end

function M.move(session, win, point)
    local row, col = unpack(point)
    local buf = api.nvim_win_get_buf(win)
    if col == 0 or col < #line(buf, row) then
        M.restore_virtualedit(session)
    elseif not session.virtualedit then
        local value = vim.wo[win].virtualedit
        if not value:find('onemore', 1, true) and not value:find('all', 1, true) then
            local applied = (value == '' or value:lower() == 'none') and 'onemore' or value .. ',onemore'
            session.virtualedit = {
                win = win, buf = buf, previous = vim.wo[win][0].virtualedit, applied = applied,
            }
            vim.wo[win][0].virtualedit = applied
        end
    end
    api.nvim_win_set_cursor(win, { row + 1, col })
    M.refresh_caret(session)
end

return M
