local api = vim.api
local presence = require('tandemtype.presence')
local M = {}
local active
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
local options = { name = vim.env.USER or 'Guest', bind = '127.0.0.1:0' }

function M.setup(opts)
    options = vim.tbl_extend('force', options, opts or {})
end

function M.binary()
    if options.cmd then return options.cmd end
    for _, build in ipairs({ 'release', 'debug' }) do
        local path = vim.fs.joinpath(root, 'target', build, 'tandemtype')
        if vim.fn.executable(path) == 1 then return path end
    end
    return 'tandemtype'
end

local function notify(msg, level)
    vim.notify('TandemType • ' .. msg, level or vim.log.levels.INFO)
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

local function cursor(s)
    if s.timer then return end
    s.timer = true
    vim.defer_fn(function()
        s.timer = false
        if active ~= s or not s.peer then return end
        local doc = s.buffers[api.nvim_get_current_buf()]
        if doc then
            send(s, presence.local_cursor(doc))
        else
            send(s, { 'away' })
        end
    end, 25)
end

local function attach(s, buf, id, label)
    local doc = { buf = buf, id = id, label = label, generation = 0, synced = 0 }
    s.docs[id], s.buffers[buf] = doc, doc
    local function invalidated()
        if active == s then
            s.invalid = true
            vim.schedule(function() abort(s, 'Shared buffer unloaded or reloaded') end)
        end
    end
    assert(api.nvim_buf_attach(buf, false, {
        on_lines = function(_, b, _, first, last, new_last)
            if active ~= s then return true end
            if s.invalid or doc.applying then return end
            local lines = api.nvim_buf_get_lines(b, first, new_last, true)
            doc.generation = doc.generation + 1
            send(s, { 'lines', id, first, last, lines })
            cursor(s)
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

local function share(s, buf)
    assert(eligible(buf), 'Choose a named, editable text buffer')
    assert(not s.buffers[buf], 'Already sharing this buffer')
    local id = #s.docs + 1
    assert(id <= 16, 'Session is limited to 16 documents')
    local label = vim.fs.basename(api.nvim_buf_get_name(buf))
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n')
    assert(#text <= 2 * 1024 * 1024 and not text:find('%z'), 'Expected a UTF-8 file up to 2 MiB')
    attach(s, buf, id, label)
    send(s, { 'share', id, label, text })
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

local function open(s, id, label, text)
    -- Peer-provided labels are display data only. Never resolve a path
    -- or overwrite an existing buffer, even when filenames match.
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
    if vim.tbl_count(s.docs) == 1 then display(buf) end
    notify('Shared ' .. label .. '  (:TandemFiles)')
end

local function patch(s, id, generation, edits)
    local doc = s.docs[id]
    -- The editor may have changed since Rust computed the patch. Request
    -- a rebase, leaving the user's keystrokes intact.
    local current = generation == doc.generation
    if current then
        doc.applying = true
        for _, edit in ipairs(edits) do
            local a, b, text = unpack(edit)
            api.nvim_buf_set_text(doc.buf, a[1], a[2], b[1], b[2], vim.split(text, '\n', { plain = true }))
        end
        doc.applying = false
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
        if s.host then
            assert(api.nvim_buf_get_name(s.first) == s.path, 'Original buffer changed while waiting')
            share(s, s.first)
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
            presence.draw(s, doc.buf, event[4], event[5])
            if s.follow and s.follow == api.nvim_get_current_win() and api.nvim_get_mode().mode == 'n' then
                local ok = pcall(function()
                    if api.nvim_get_current_buf() ~= doc.buf then
                        api.nvim_win_set_buf(s.follow, doc.buf)
                    end
                    api.nvim_win_set_cursor(s.follow, { event[4][1] + 1, event[4][2] })
                end)
                if not ok then s.follow = nil end
            end
        end
    elseif kind == 'away' then
        presence.clear(s)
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

local function start(host, arg)
    assert(vim.fn.has('nvim-0.13') == 1, 'Requires Neovim 0.13+')
    assert(not active, 'Use :TandemLeave before starting another session')
    local buf = api.nvim_get_current_buf()
    if host then assert(eligible(buf), 'Choose a named, editable text buffer') end
    local cmd = M.binary()
    assert(vim.fn.executable(cmd) == 1, 'Build tandemtype with cargo build --release or set setup({cmd=...})')
    local s = { host = host, first = buf, path = api.nvim_buf_get_name(buf), docs = {}, buffers = {} }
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
        group = s.group, callback = function() cursor(s) end,
    })
    api.nvim_create_autocmd({ 'WinLeave', 'InsertEnter' }, {
        group = s.group, callback = function() s.follow = nil end,
    })
    presence.colors()
    api.nvim_create_autocmd('ColorScheme', { group = s.group, callback = presence.colors })
    send(s, { host and 'host' or 'join', s.channel, options.name, arg })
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
    local s = active
    if not s then return end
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
    api.nvim_win_set_cursor(0, { point[1] + 1, point[2] })
end

function M.follow()
    local s = assert(active, 'No session')
    if s.follow then
        s.follow = nil
        notify('Stopped following')
    else
        M.jump()
        s.follow = api.nvim_get_current_win()
        notify('Following ' .. s.peer)
    end
end

function M.status()
    local s = active
    if not s then return 'Offline' end
    if not s.peer then return s.host and 'Waiting for guest' or 'Connecting' end
    local doc = s.buffers[api.nvim_get_current_buf()]
    return ('%s %s • %s%s'):format(s.follow and 'Following' or 'With', s.peer, pending(s) and 'syncing' or 'connected',
        doc and (' • ' .. doc.label) or '')
end

return M
