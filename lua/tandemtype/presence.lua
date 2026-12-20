local api = vim.api
local M = {}
local ns = api.nvim_create_namespace('tandemtype')

function M.colors()
    api.nvim_set_hl(0, 'TandemCursor', { default = true, link = 'Cursor' })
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
function M.local_cursor(doc)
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
    return { 'cursor', doc.id, point, selection }
end

function M.clear(session)
    local buf = session.remote
    if buf and api.nvim_buf_is_loaded(buf) then
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
    session.remote, session.mark = nil, nil
end

function M.draw(session, buf, point, selection)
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
    if col < #text then
        opts.end_col = after_char(text, col)
        opts.hl_group = 'TandemCursor'
    else
        table.insert(opts.virt_text, 1, { '▏', 'TandemCursor' })
    end
    session.mark = api.nvim_buf_set_extmark(buf, ns, row, col, opts)
end

function M.position(session)
    if not session.remote then return end
    return api.nvim_buf_get_extmark_by_id(session.remote, ns, session.mark, {})
end

return M
