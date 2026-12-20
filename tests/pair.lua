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

-- Freeze the first inbound patch until after a local keystroke. The
-- adapter must reject it as stale, and the daemon must retry the rebase.
if host then
    local handle = c._event
    c._event = function(channel, event)
        if event[1] == 'patch' then
            c._event = handle
            api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'H' })
        end
        handle(channel, event)
    end
    signal('race')
else
    await('race')
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { 'G' })
end
wait('rebased text', function() return text() == 'HGhello big 🦀\nnext line!' end)
synced()
barrier('rebased')

-- Two bursts with many unacknowledged local edits.
for _ = 1, 75 do
    api.nvim_buf_set_text(buf,0,0,0,0,{host and 'A' or 'B'})
end
synced()
barrier('burst')
local prefix = text():match('^(.-)HGhello')
assert(prefix and #prefix == 150 and #prefix:gsub('A','') == 75, text())
signal(role .. '-text', prefix)
assert(await((host and 'guest' or 'host') .. '-text') == prefix)

-- Verify line deletions, insertion at EOF, multiline replacement, and
-- a cursor drawn in a hidden buffer while a panel has focus.
if host then
    vim.cmd('normal! ggdG')
    synced()
    signal('empty')
    await('typed')
    assert(text() == 'αβ 🦀\nhello', text())
    vim.cmd('normal! ggJ')
    synced()
    signal('joined')
    await('joined-ok')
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
    api.nvim_buf_set_name(0, dir .. '/another.txt')
    api.nvim_buf_set_lines(0, 0, -1, true, {'second'})
    vim.cmd.TandemShare()
    wait('second file edit', function() return text() == 'second!' end)
    assert(text(buf) == 'a🦀b\nother\ntail')
    signal('done')
    wait('guest left',function() return c.status() == 'Offline' end)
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
            if vim.b[b].tandemtype_label == 'another.txt' then second = b end
        end
        return second ~= nil
    end)
    assert(api.nvim_get_current_buf() == buf)
    api.nvim_buf_set_text(second,0,6,0,6,{'!'})
    await('done')
    synced()
    c.leave()
    assert(#api.nvim_buf_get_extmarks(buf,ns,0,-1,{}) == 0)
    vim.wait(100)
end
print(role .. ' OK')
