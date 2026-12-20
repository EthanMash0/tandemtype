local api = vim.api
local daemon = require('tandemtype.daemon')
local presence = require('tandemtype.presence')
local anchors = api.nvim_create_namespace('tandemtype.local_cursors')
local M = {}
local active, starting
local options = { name = vim.env.USER or 'Guest', bind = '127.0.0.1:0' }

function M.setup(opts)
    options = vim.tbl_extend('force', options, opts or {})
    daemon.setup(options)
end

M.binary = daemon.binary

local function notify(msg, level)
    vim.notify('TandemType • ' .. msg, level or vim.log.levels.INFO)
end

function M.build()
    daemon.ensure(nil, true)
end

local function pending(s)
    for _, doc in pairs(s.docs) do
        if doc.synced ~= doc.generation then return true end
    end
    return false
end

local function finish(s, reason, failed)
    if s ~= active then return end
    active = nil
    presence.clear(s)
    presence.restore_virtualedit(s)
    api.nvim_del_augroup_by_id(s.group)
    if pending(s) then
        reason = reason .. '. Some edits are unconfirmed. Keep your buffers.'
        failed = true
    end
    s.invite, s.code = nil, nil
    notify(reason, failed and vim.log.levels.WARN or nil)
end

local function abort(s, reason)
    if active ~= s then return end
    finish(s, reason, true)
    pcall(vim.fn.jobstop, s.channel)
end

local function send(s, args)
    local ok, err = pcall(vim.rpcnotify, s.channel, 'tandemtype', unpack(args))
    if not ok then vim.schedule(function() abort(s, tostring(err)) end) end
end

-- The offset past the last line depends on 'eol' and 'fixeol'. The
-- protocol shares only the visible text, with LF between lines.
local function size(buf)
    local last = api.nvim_buf_line_count(buf) - 1
    return api.nvim_buf_get_offset(buf, last) + #api.nvim_buf_get_lines(buf, last, -1, true)[1]
end

local function flush(s, doc)
    local batch = doc.batch
    if not batch or s.invalid then return end
    local buf = doc.buf
    local count = api.nvim_buf_line_count(buf)
    local length = size(buf)
    -- Ordinary typing can send just the inserted bytes. Avoid round-tripping
    -- the surrounding lines, especially in files with very long lines.
    if #batch.spans == 1 and batch.inline and batch.first < count then
        local at, removed, added = unpack(batch.spans[1])
        local col = at - api.nvim_buf_get_offset(buf, batch.first)
        if col >= 0 and doc.size - removed + added == length then
            local line = api.nvim_buf_get_lines(buf, batch.first, batch.first + 1, true)[1]
            if col + added <= #line then
                doc.batch, doc.size = nil, length
                send(s, { 'bytes', doc.id, at, removed, line:sub(col + 1, col + added) })
                return
            end
        end
    end
    -- Include adjacent separators when an operation adds or removes
    -- whole lines at the start or end of the buffer.
    local first = math.max(0, math.min(batch.first, count) - 1)
    local last = math.min(count, batch.last + 2)
    local start = api.nvim_buf_get_offset(buf, first)
    local text = table.concat(api.nvim_buf_get_lines(buf, first, last, true), '\n')
    local removed = doc.size - length + #text
    assert(removed >= 0 and start + removed <= doc.size, 'Inconsistent buffer byte range')
    doc.batch, doc.size = nil, length
    send(s, { 'bytes', doc.id, start, removed, text, batch.spans })
end

local function report_cursor(s)
    if active ~= s or not s.peer or s.invalid then return end
    local doc = s.buffers[api.nvim_get_current_buf()]
    if doc then
        flush(s, doc)
        send(s, presence.local_cursor(doc, s.insert_cursor))
    else
        send(s, { 'away' })
    end
end

local function cursor(s)
    if s.timer then return end
    s.timer = vim.defer_fn(function()
        s.timer = nil
        report_cursor(s)
    end, 25)
end

local function attach(s, buf, id, label)
    local doc = { buf = buf, id = id, label = label, generation = 0, synced = 0, size = size(buf) }
    s.docs[id], s.buffers[buf] = doc, doc
    local function invalidated()
        if active == s then
            s.invalid = true
            vim.schedule(function() abort(s, 'Shared buffer unloaded or reloaded') end)
        end
    end
    assert(api.nvim_buf_attach(buf, false, {
        on_bytes = function(_, _, _, row, _, start, old_rows, _, removed, new_rows, _, added)
            if active ~= s then return true end
            if s.invalid or doc.applying or not s.peer then return end
            -- Some commands (notably J) report the splice before changing
            -- the text. Capture exact byte ranges now, then read once the
            -- command has finished. Mark stale patches immediately.
            if not doc.batch then
                doc.generation = doc.generation + 1
                doc.batch = { first = row, last = row, inline = old_rows == 0 and new_rows == 0, spans = {} }
                vim.schedule(function()
                    if active ~= s or s.invalid or not s.peer then return end
                    local ok, err = pcall(flush, s, doc)
                    if not ok then return abort(s, tostring(err)) end
                    -- Send the insertion point alongside the edit instead
                    -- of waiting for the cursor movement timer.
                    if api.nvim_get_current_buf() == buf then report_cursor(s) end
                end)
            end
            local batch = doc.batch
            batch.first = math.min(batch.first, row)
            batch.last = math.max(batch.last + new_rows - old_rows, row + new_rows)
            table.insert(batch.spans, { start, removed, added })
        end,
        on_detach = invalidated,
        on_reload = invalidated,
    }), 'Could not track buffer')
    cursor(s)
end

local function eligible(buf)
    if not api.nvim_buf_is_loaded(buf) then return false end
    local bo = vim.bo[buf]
    return bo.buftype == '' and bo.modifiable and not bo.binary
        and api.nvim_buf_get_name(buf) ~= ''
end

local function snapshot(s, buf, id)
    assert(eligible(buf), 'Choose a named, editable text buffer')
    local path = api.nvim_buf_get_name(buf)
    local label = vim.fs.basename(path)
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n')
    assert(#text <= 2 * 1024 * 1024 and not text:find('%z'), 'Expected a UTF-8 file up to 2 MiB')
    local doc = s.docs[id]
    if doc then
        assert(path == doc.path, 'Shared buffer renamed while waiting')
        doc.size, doc.batch, doc.generation, doc.synced = #text, nil, 0, 0
    else
        attach(s, buf, id, label)
        s.docs[id].path = path
    end
    send(s, { 'share', id, label, text })
end

local function share(s, buf)
    assert(not s.buffers[buf], 'Already sharing this buffer')
    assert(#s.docs < 16, 'Session is limited to 16 documents')
    snapshot(s, buf, #s.docs + 1)
end

local function display(buf)
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
        api.nvim_set_current_win(win)
    elseif vim.bo.buftype ~= '' or vim.bo.modified then
        vim.cmd('split')
        api.nvim_win_set_buf(0, buf)
    else
        api.nvim_win_set_buf(0, buf)
    end
end

local function detect_filetype(buf, label)
    -- Give the guest's own detectors a basename and the actual buffer.
    -- Never name the buffer, trigger BufRead, or evaluate modelines.
    if label:find('[/\\:]') or label == '.' or label == '..' then return end
    api.nvim_buf_call(buf, function()
        if vim.bo[buf].filetype ~= '' then return end
        local ft, on_detect = vim.filetype.match({ filename = label, buf = buf })
        if ft then
            if on_detect then on_detect(buf) end
            vim.bo[buf].filetype = ft
        end
    end)
end

local function open(s, id, label, text)
    local buf = api.nvim_create_buf(true, false)
    local bo = vim.bo[buf]
    bo.swapfile, bo.undofile, bo.modeline = false, false, false
    bo.bufhidden = 'hide'
    vim.b[buf].tandemtype_label = label
    -- Undo should never roll back the initial snapshot to a vacant buffer.
    local undo = bo.undolevels
    bo.undolevels = -1
    api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(text, '\n', { plain = true }))
    bo.undolevels = undo
    attach(s, buf, id, label)
    local ok, err = pcall(detect_filetype, buf, label)
    if not ok then notify('Filetype detection failed: ' .. tostring(err), vim.log.levels.WARN) end
    if vim.tbl_count(s.docs) == 1 then display(buf) end
    notify('Shared ' .. label .. '  (:TandemFiles)')
end

-- Neovim can leave an Insert-mode cursor on the old row when text is
-- inserted exactly at its position. Track the original text in every
-- split, across the entire patch, without switching windows or modes.
local function apply_edits(buf, edits)
    local marks = {}
    for _, edit in ipairs(edits) do
        local a, b, text = unpack(edit)
        if a[1] ~= b[1] or text:find('\n', 1, true) then
            for _, win in ipairs(vim.fn.win_findbuf(buf)) do
                local pos = api.nvim_win_get_cursor(win)
                -- At a nonempty line's end, a peer opening the next line
                -- must not take our insertion point with it. Elsewhere
                -- follow the text on the right, including at column zero.
                local row, col = pos[1] - 1, pos[2]
                local at_end = col > 0 and col == #api.nvim_buf_get_lines(buf, row, row + 1, true)[1]
                marks[win] = api.nvim_buf_set_extmark(buf, anchors, row, col, { right_gravity = not at_end })
            end
            break
        end
    end
    for _, edit in ipairs(edits) do
        local a, b, text = unpack(edit)
        api.nvim_buf_set_text(buf, a[1], a[2], b[1], b[2], vim.split(text, '\n', { plain = true }))
    end
    for win, mark in pairs(marks) do
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
            local row, col = unpack(api.nvim_buf_get_extmark_by_id(buf, anchors, mark, {}))
            local pos = api.nvim_win_get_cursor(win)
            if row and (pos[1] ~= row + 1 or pos[2] ~= col) then
                api.nvim_win_set_cursor(win, { row + 1, col })
            end
        end
    end
end

local function patch(s, id, generation, edits)
    local doc = s.docs[id]
    flush(s, doc)
    -- The editor may have changed since Rust computed the patch. Request
    -- a rebase, leaving the user's keystrokes intact.
    local current = generation == doc.generation
    if current then
        doc.applying = true
        local ok, err = pcall(apply_edits, doc.buf, edits)
        doc.applying = false
        api.nvim_buf_clear_namespace(doc.buf, anchors, 0, -1)
        if not ok then error(err) end
        doc.size = size(doc.buf)
        presence.refresh_caret(s)
    end
    send(s, { 'applied', id, generation, current })
    if current then cursor(s) end
end

local function handle(s, event)
    local kind = event[1]
    if kind == 'invite' then
        s.invite = event[2]
        if type(event[3]) == 'string' then
            s.code = event[3]
            notify('Join locally with :TandemJoin ' .. s.code)
        else
            notify('Waiting for a peer. :TandemInvite! copies the invitation, :TandemInvite displays it.')
        end
    elseif kind == 'connected' then
        s.peer, s.invite, s.code = event[2], nil, nil
        s.insert_cursor = event[3] == true
        if s.host then
            assert(api.nvim_buf_get_name(s.first) == s.path, 'Original buffer changed while waiting')
            if #s.docs == 0 then
                share(s, s.first)
            else
                for id, doc in ipairs(s.docs) do snapshot(s, doc.buf, id) end
                cursor(s)
            end
        end
        notify('Connected to ' .. s.peer)
    elseif kind == 'open' then
        open(s, unpack(event, 2))
    elseif kind == 'patch' then
        patch(s, unpack(event, 2))
    elseif kind == 'synced' then
        s.docs[event[2]].synced = event[3]
    elseif kind == 'cursor' then
        local doc = s.docs[event[2]]
        if event[3] == doc.generation then
            presence.draw(s, doc.buf, event[4], event[5], event[6] == true)
            if s.follow and s.follow == api.nvim_get_current_win() and api.nvim_get_mode().mode == 'n' then
                local ok = pcall(function()
                    if api.nvim_get_current_buf() ~= doc.buf then
                        api.nvim_win_set_buf(s.follow, doc.buf)
                    end
                    presence.move(s, s.follow, event[4])
                end)
                if not ok then
                    s.follow = nil
                    presence.restore_virtualedit(s)
                end
            end
        end
    elseif kind == 'away' then
        presence.clear(s)
        presence.restore_virtualedit(s)
    elseif kind == 'disconnected' and s.host then
        local warning = pending(s)
        presence.clear(s)
        presence.restore_virtualedit(s)
        s.peer, s.follow, s.insert_cursor = nil, nil, nil
        for _, doc in ipairs(s.docs) do
            doc.batch, doc.generation, doc.synced = nil, 0, 0
        end
        -- Fence off notifications still in flight from the previous peer.
        send(s, { 'resume' })
        local reason = event[2] and 'Peer left' or 'Peer disconnected'
        if warning then reason = reason .. '. Some edits were unconfirmed. Your buffers are intact' end
        notify(reason .. '. Still hosting.', warning and vim.log.levels.WARN or nil)
    elseif kind == 'left' then
        finish(s, 'Peer left')
    elseif kind == 'error' then
        finish(s, event[2], true)
    end
end

function M._event(channel, event)
    local s = active
    if not s or s.channel ~= channel or s.invalid then return end
    local ok, err = pcall(handle, s, event)
    if not ok then abort(s, tostring(err)) end
end

local function launch(host, arg, buf)
    local cmd = M.binary()
    assert(vim.fn.executable(cmd) == 1, 'Run :TandemBuild or set setup({cmd=...})')
    local s = { host = host, docs = {}, buffers = {} }
    if host then s.first, s.path = buf, api.nvim_buf_get_name(buf) end
    s.channel = vim.fn.jobstart({ cmd, 'nvim' }, {
        rpc = true,
        on_exit = function(_, code)
            vim.schedule(function() finish(s, 'Daemon exited (' .. code .. ')', true) end)
        end,
    })
    assert(s.channel > 0, 'Failed to start tandemtype')
    active = s
    s.group = api.nvim_create_augroup('TandemSession', { clear = true })
    api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'BufEnter', 'ModeChanged' }, {
        group = s.group, callback = function()
            presence.refresh_caret(s)
            cursor(s)
        end,
    })
    api.nvim_create_autocmd({ 'BufLeave', 'WinLeave', 'InsertEnter' }, {
        group = s.group, callback = function(ev)
            if ev.event ~= 'BufLeave' then s.follow = nil end
            presence.restore_virtualedit(s)
        end,
    })
    api.nvim_create_autocmd('CursorMoved', {
        group = s.group, callback = function()
            if s.virtualedit and not s.follow and vim.fn.col('.') ~= vim.fn.col('$') then
                presence.restore_virtualedit(s)
            end
        end,
    })
    presence.colors()
    api.nvim_create_autocmd('ColorScheme', { group = s.group, callback = presence.colors })
    send(s, { host and 'host' or 'join', s.channel, options.name, arg })
end

local function start(host, arg)
    assert(vim.fn.has('nvim-0.13') == 1, 'Requires Neovim 0.13+')
    assert(not active and not starting, 'Use :TandemLeave before starting another session')
    local buf = api.nvim_get_current_buf()
    if host then assert(eligible(buf), 'Choose a named, editable text buffer') end
    -- Remember the chosen buffer even if the user changes windows while
    -- Cargo is working. Never share a renamed or unloaded buffer.
    local request = { path = api.nvim_buf_get_name(buf) }
    starting = request
    daemon.ensure(function(ok)
        if starting ~= request then return end
        starting = nil
        if not ok then return end
        if host and (not eligible(buf) or api.nvim_buf_get_name(buf) ~= request.path) then
            return notify('Original buffer changed while waiting for the daemon', vim.log.levels.WARN)
        end
        launch(host, arg, buf)
    end)
end

function M.host(address)
    start(true, address and address ~= '' and address or options.bind)
end

function M.invite(full)
    if active then return (not full and active.code) or active.invite end
end

function M.join(invitation)
    invitation = invitation or vim.fn.inputsecret('TandemType code or invitation: ')
    if invitation ~= '' then start(false, vim.trim(invitation)) end
end

function M.leave()
    starting = nil
    local s = active
    if not s then return end
    for _, doc in ipairs(s.docs) do flush(s, doc) end
    send(s, { 'leave' })
    finish(s, 'Left session')
end

function M.share()
    assert(active and active.host and active.peer, 'Connect as host first')
    share(active, api.nvim_get_current_buf())
end

function M.files()
    assert(active and active.peer, 'No connected peer')
    local s = active
    vim.ui.select(s.docs, {
        prompt = 'Shared buffers',
        format_item = function(doc) return ('%d  %s'):format(doc.id, doc.label) end,
    }, function(doc)
        if doc and s == active then display(doc.buf) end
    end)
end

function M.jump()
    local s = active
    local point = s and presence.position(s)
    assert(point and #point == 2, 'Peer is outside the shared buffers')
    display(s.remote)
    presence.move(s, api.nvim_get_current_win(), point)
end

function M.follow()
    local s = assert(active, 'No session')
    if s.follow then
        s.follow = nil
        presence.restore_virtualedit(s)
        notify('Stopped following')
    else
        M.jump()
        s.follow = api.nvim_get_current_win()
        notify('Following ' .. s.peer)
    end
end

function M.status()
    local s = active
    if not s and daemon.status() then
        return 'Daemon ' .. daemon.status() .. (starting and ' • session queued' or '')
    end
    if not s and daemon.error then return 'Daemon unavailable • :checkhealth tandemtype' end
    if not s then return 'Offline' end
    if not s.peer then return s.host and 'Waiting for guest' or 'Connecting' end
    local doc = s.buffers[api.nvim_get_current_buf()]
    return ('%s %s • %s%s'):format(s.follow and 'Following' or 'With', s.peer, pending(s) and 'syncing' or 'connected',
        doc and (' • ' .. doc.label) or '')
end

return M
