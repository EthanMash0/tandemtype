local api = vim.api
local root, dir = vim.env.TANDEMTYPE_ROOT, vim.env.TANDEMTYPE_TEST_DIR
vim.opt.rtp:prepend(root)
vim.cmd.runtime('plugin/tandemtype.lua')
local c = require('tandemtype')
local host = arg[1] == 'host'
local role = arg[1]
c.setup({ cmd = root .. '/target/' .. vim.env.TANDEMTYPE_PROFILE .. '/tandemtype', name = role })
local function wait(label, test)
    assert(vim.wait(5000, test, 10), role .. ' timed out waiting for ' .. label .. ' (' .. c.status() .. ')')
end
local function signal(name, data)
    vim.fn.writefile({ data or 'ok' }, dir .. '/' .. name .. '.tmp')
    vim.fn.rename(dir .. '/' .. name .. '.tmp', dir .. '/' .. name)
end
local function await(name)
    wait(name, function() return vim.fn.filereadable(dir .. '/' .. name) == 1 end)
    return vim.fn.readfile(dir .. '/' .. name)[1]
end
local function text(buf)
    return table.concat(api.nvim_buf_get_lines(buf or 0, 0, -1, true), '\n')
end
local initial = 'hello 🦀\nnext line'
-- Use a local clipboard provider to exercise the user commands without
-- reading or replacing the developer's clipboard.
local function copy(lines)
    signal('invite', lines[1])
end
local function paste()
    local value = await('invite')
    return { { value }, 'v' }
end
vim.g.clipboard = {
    name = 'tandemtype-test', cache_enabled = 0,
    copy = { ['+'] = copy, ['*'] = copy },
    paste = { ['+'] = paste, ['*'] = paste },
}
if host then
    api.nvim_buf_set_name(0, dir .. '/demo.txt')
    api.nvim_buf_set_lines(0,0,-1,false,{'hello 🦀', 'next line'})
    vim.cmd.TandemHost()
    wait('invite', c.invite)
    assert(c.invite():match('^%d%d%d%d%d%d$'))
    if vim.env.TANDEMTYPE_LOCAL then
        signal('invite', c.invite())
    else
        vim.cmd('TandemInvite!')
        assert(await('invite') == c.invite(true))
    end
else
    local invite = await('invite')
    if vim.env.TANDEMTYPE_LOCAL then
        vim.cmd('TandemJoin ' .. invite)
    elseif vim.env.TANDEMTYPE_PROMPT then
        vim.schedule(function()
            api.nvim_paste(invite, true, -1)
            api.nvim_feedkeys(vim.keycode('<CR>'), 'n', false)
        end)
        vim.cmd('TandemJoin')
    else
        vim.cmd('TandemJoin!')
    end
    wait('shared file', function() return text() == initial end)
end
wait('peer', function() return c.status():find('With') end)
local buf = api.nvim_get_current_buf()
if host then
    await('ready')
    api.nvim_buf_set_text(buf, 0, 6, 0, 6, { 'big ' })
    wait('guest edit',function() return text() == 'hello big 🦀\nnext line!' end)
    signal('edited')
else
    assert(api.nvim_buf_get_name(buf) == '')
    signal('ready')
    wait('host edit', function() return text() == 'hello big 🦀\nnext line' end)
    api.nvim_buf_set_text(buf, 1, 9, 1, 9, { '!' })
    await('edited')
end

local function barrier(name)
    signal(name .. role)
    await(name .. (host and 'guest' or 'host'))
end

local function synced()
    wait('synced',function() return not c.status():find('syncing') end)
end

-- Force the first incoming patch to become stale by typing locally
-- before acknowledging it. Both editors must converge after the retry.
local function race(name, host_edit, guest_edit, expected)
    if host then
        local handle = c._event
        c._event = function(channel, event)
            if event[1] == 'patch' then
                c._event = handle
                host_edit()
            end
            handle(channel, event)
        end
        signal(name)
    else
        await(name)
        guest_edit()
    end
    wait(expected, function() return text() == expected end)
    synced()
    barrier(name .. '-ok')
end

race('simultaneous', function()
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'H' })
end, function()
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'G' })
end, 'HGhello big 🦀\nnext line!')

-- Two bursts of byte events before either editor returns to the event loop.
for _ = 1, 75 do
    api.nvim_buf_set_text(buf,0,0,0,0,{host and 'A' or 'B'})
end
synced()
barrier('burst')
local prefix = text():match('^(.-)HGhello')
assert(prefix and #prefix == 150 and #prefix:gsub('A','') == 75, text())
signal(role .. '-text', prefix)
assert(await((host and 'guest' or 'host') .. '-text') == prefix)

-- A line diff that consumes the common prefix would put X too early.
if host then
    api.nvim_buf_set_lines(buf, 0, -1, true, { 'aaa' })
    synced()
end
race('repeated', function()
    vim.cmd('normal! 0ia')
end, function()
    assert(text() == 'aaa', text())
    api.nvim_buf_set_text(buf, 0, 1, 0, 1, { 'X' })
end, 'aaXaa')

-- A single batch has two separate insertions around a peer replacement.
if host then
    api.nvim_buf_set_lines(buf, 0, -1, true, { 'βββ' })
    synced()
end
race('multibyte', function()
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'β' })
    api.nvim_buf_set_text(buf, 0, 8, 0, 8, { 'β' })
end, function()
    assert(text() == 'βββ', text())
    api.nvim_buf_set_text(buf, 0, 2, 0, 4, { '🦀' })
end, 'ββ🦀ββ')

-- Verify line deletions, insertion at EOF, multiline replacement, and
-- a cursor drawn in a hidden buffer while a panel has focus.
if host then
    vim.cmd('normal! ggdG')
    synced()
    signal('empty')
    await('typed')
    assert(text() == 'αβ 🦀\nhello', text())
    vim.bo[buf].undolevels = vim.bo[buf].undolevels
    vim.cmd('normal! ggJ')
    synced()
    signal('joined')
    await('joined-ok')
    vim.cmd('silent undo')
    synced()
    signal('undone')
    await('undone-ok')
    vim.cmd('silent redo')
    synced()
    signal('redone')
    await('redone-ok')
    api.nvim_buf_set_lines(buf, 0, -1, true, { 'a', 'b', 'z' })
    api.nvim_buf_set_lines(buf, 2, 3, true, {})
    api.nvim_buf_set_lines(buf, 2, 2, true, { 'tail' })
    api.nvim_buf_set_text(buf, 0, 0, 1, 1, { 'a🦀b', 'other' })
    synced()
    signal('lines')
    await('panel')
    api.nvim_win_set_cursor(0, {1, 1})
    vim.cmd('normal! v')
    api.nvim_exec_autocmds('CursorMoved', {})
    await('cursor')
    vim.cmd('normal! '..vim.keycode('<Esc>'))
    api.nvim_win_set_cursor(0, {2, 3})
    api.nvim_exec_autocmds('CursorMoved', {})
    await('follow')
    vim.cmd('write')
    assert(vim.deep_equal(vim.fn.readfile(dir .. '/demo.txt'), {'a🦀b','other','tail'}))
    vim.cmd('enew')
    api.nvim_buf_set_name(0, dir .. '/another.lua')
    api.nvim_buf_set_lines(0, 0, -1, true, {'second'})
    vim.cmd.TandemShare()
    wait('second file edit', function() return text() == 'second!' end)
    assert(text(buf) == 'a🦀b\nother\ntail')
    signal('done')
    wait('hosting again', c.invite)
    assert(c.status() == 'Waiting for guest')
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'waiting ' })
    api.nvim_buf_set_text(0, 0, 7, 0, 7, { ' again' })
    signal('new-invite', c.invite())
    wait('second guest edit', function() return text() == 'second! again?' end)
    assert(text(buf) == 'waiting a🦀b\nother\ntail')
    c.leave()
    vim.wait(100)
else
    await('empty')
    assert(text() == '', text())
    vim.cmd('normal! iαβ 🦀')
    vim.cmd('normal! ohello')
    synced()
    signal('typed')
    await('joined')
    assert(text() == 'αβ 🦀 hello', text())
    signal('joined-ok')
    await('undone')
    assert(text() == 'αβ 🦀\nhello', text())
    signal('undone-ok')
    await('redone')
    assert(text() == 'αβ 🦀 hello', text())
    signal('redone-ok')
    await('lines')
    assert(text() == 'a🦀b\nother\ntail', text())
    local panel
    if vim.env.TANDEMTYPE_PANELS then
        vim.opt.rtp:prepend(vim.env.TANDEMTYPE_PANELS)
        vim.cmd.cd(dir)
        local panels = require('nvim-panels')
        panels.setup({ trash_path = dir .. '/trash', layout = { bottom = { hidden = true } } })
        panels.open()
        local tree = require('nvim-panels.filetree').get_state()
        panel = tree.get_buffer()
        api.nvim_set_current_win(tree.get_window())
    else
        panel = api.nvim_create_buf(false,true)
        api.nvim_buf_set_lines(panel,0,-1,true,{'a much longer unrelated line'})
        api.nvim_set_current_buf(panel)
    end
    signal('panel')
    local ns = api.nvim_get_namespaces().tandemtype
    wait('cursor and selection', function()
        local marks = api.nvim_buf_get_extmarks(buf,ns,0,-1,{details=true})
        if #marks ~= 2 then return false end
        for _, mark in ipairs(marks) do
            assert(mark[2] == 0 and mark[3] == 1 and mark[4].end_col == 5, vim.inspect(mark))
        end
        return true
    end)
    assert(#api.nvim_buf_get_extmarks(panel,ns,0,-1,{}) == 0)
    assert(api.nvim_get_current_buf() == panel)
    c.jump()
    assert(api.nvim_get_current_buf() == buf)
    assert(api.nvim_win_get_cursor(0)[2] == 1)
    c.follow()
    signal('cursor')
    wait('following', function()
        return vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 3 })
    end)
    c.follow()
    signal('follow')
    local second
    wait('second file', function()
        for _, b in ipairs(api.nvim_list_bufs()) do
            if vim.b[b].tandemtype_label == 'another.lua' then second = b end
        end
        return second ~= nil
    end)
    assert(api.nvim_get_current_buf() == buf)
    assert(api.nvim_buf_get_name(second) == '' and vim.bo[second].filetype == 'lua')
    api.nvim_buf_set_text(second,0,6,0,6,{'!'})
    await('done')
    synced()
    c.leave()
    assert(#api.nvim_buf_get_extmarks(buf,ns,0,-1,{}) == 0)
    local invitation = await('new-invite')
    c.join(invitation)
    wait('fresh shared snapshot', function() return text() == 'waiting a🦀b\nother\ntail' end)
    assert(api.nvim_get_current_buf() ~= buf and text(buf) == 'a🦀b\nother\ntail')
    local next_buf
    wait('fresh second snapshot', function()
        for _, b in ipairs(api.nvim_list_bufs()) do
            if b ~= second and vim.b[b].tandemtype_label == 'another.lua' then next_buf = b end
        end
        return next_buf ~= nil
    end)
    assert(text(next_buf) == 'second! again')
    api.nvim_buf_set_text(next_buf, 0, 13, 0, 13, { '?' })
    wait('host ended session', function() return c.status() == 'Offline' end)
end
print(role .. ' OK')
