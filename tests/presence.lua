-- Real input in embedded editors lets us inspect the guest while the host
-- stays in Insert mode. :normal! would leave Insert mode before returning.
local dir, root = vim.env.TANDEMTYPE_TEST_DIR, vim.env.TANDEMTYPE_ROOT
local function call(editor, code, ...)
    return vim.rpcrequest(editor, 'nvim_exec_lua', code, { ... })
end

local function start(role)
    local editor = vim.fn.jobstart({ vim.v.progpath, '--clean', '--headless', '--embed', '-n', '-i', 'NONE' }, {
        rpc = true, env = { XDG_STATE_HOME = dir .. '/' .. role },
    })
    assert(editor > 0)
    call(editor, [[
        local root, name = ...
        vim.opt.rtp:prepend(root)
        api = vim.api
        tandem = require('tandemtype')
        tandem.setup({ cmd = root .. '/target/' .. vim.env.TANDEMTYPE_PROFILE .. '/tandemtype', name = name })
    ]], root, role)
    return editor
end

local host, guest = start('host'), start('guest')
local function wait(label, check)
    assert(vim.wait(5000, check, 10), 'Timed out waiting for ' .. label)
end

local function keys(input)
    vim.rpcrequest(host, 'nvim_input', input)
end

local function expect_cursor(col, insert, following)
    wait('cursor at byte ' .. col, function()
        return call(guest, [[
            local col, insert, following = ...
            if following and api.nvim_win_get_cursor(0)[2] ~= col then return false end
            local ns = api.nvim_get_namespaces().tandemtype
            for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
                local opts = mark[4]
                if mark[2] == 0 and mark[3] == col then
                    if insert and opts.virt_text_pos == 'inline' and opts.virt_text[1][1] == '▏' then
                        return opts.hl_group == nil
                    elseif not insert and opts.hl_group == 'TandemCursor' then
                        return true
                    end
                end
            end
            return false
        ]], col, insert, following)
    end)
end

local function synced(editor)
    wait('acknowledged edits', function()
        return call(editor, [[return tandem.status():find('connected') ~= nil]])
    end)
end

local function check_anchors(writer, reader)
    call(writer, [[
        api.nvim_buf_set_lines(0, 0, -1, true, { 'top', 'target', 'β🦀tail', 'bottom' })
        api.nvim_win_set_cursor(0, { 1, 0 })
    ]])
    synced(writer)
    call(reader, [[
        api.nvim_win_set_cursor(0, { 3, #'β🦀' })
        other = api.nvim_get_current_win()
        vim.cmd('split')
        api.nvim_win_set_cursor(0, { 2, 0 })
    ]])
    vim.rpcrequest(reader, 'nvim_input', 'i')
    wait('reader entering insert mode', function() return call(reader, "return api.nvim_get_mode().mode == 'i'") end)
    local function change(code, target)
        call(writer, code)
        synced(writer)
        call(reader, [[
            local target = ...
            assert(api.nvim_get_mode().mode == 'i')
            local cursor = api.nvim_win_get_cursor(0)
            assert(vim.deep_equal(cursor, {target, 0}), vim.inspect(cursor))
            assert(api.nvim_get_current_line() == 'target')
            assert(vim.deep_equal(api.nvim_win_get_cursor(other), {target+1, #'β🦀'}))
            local ns = api.nvim_get_namespaces()['tandemtype.local_cursors']
            assert(#api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) == 0)
        ]], target)
    end
    -- Insert exactly at the start of the active line, then change rows
    -- above and below it while both windows keep their original text.
    change([[api.nvim_buf_set_lines(0, 1, 1, true, { 'one' })]], 3)
    change([[api.nvim_buf_set_lines(0, 0, 0, true, { 'two', 'three' })]], 5)
    change([[api.nvim_buf_set_lines(0, 6, 6, true, { 'below' })]], 5)
    change([[api.nvim_buf_set_lines(0, 0, 2, true, {})]], 3)
    change([[api.nvim_buf_set_lines(0, 1, 2, true, {})]], 2)
    change([[api.nvim_buf_set_lines(0, 0, -1, true, { 'top', '', '', 'target', 'β🦀tail', 'below', 'bottom' })]], 4)
    vim.rpcrequest(reader, 'nvim_input', 'X<Esc>')
    wait('typing on the original line', function()
        return call(writer, [[return api.nvim_buf_get_lines(0, 3, 4, true)[1] == 'Xtarget']])
    end)
    call(reader, 'api.nvim_win_close(other, false)')
    synced(reader)
    vim.rpcrequest(reader, 'nvim_input', 'A')
    wait('typing at line end', function() return call(reader, "return api.nvim_get_mode().mode == 'i'") end)
    call(writer, [[api.nvim_buf_set_text(0, 3, 7, 3, 7, { '', 'after' })]])
    synced(writer)
    call(reader, [[assert(vim.deep_equal(api.nvim_win_get_cursor(0), {4, 7}))]])
    vim.rpcrequest(reader, 'nvim_input', 'Z<Esc>')
    wait('typing before added line', function()
        return call(writer, [[return api.nvim_buf_get_lines(0, 3, 4, true)[1] == 'XtargetZ']])
    end)
    synced(reader)
end

local function check_screen(editor)
    call(editor, [[
        local presence = require('tandemtype.presence')
        local b = api.nvim_create_buf(false, true)
        local orig = api.nvim_get_current_buf()
        api.nvim_set_current_buf(b)
        local session = { peer = 'test' }
        for _, content in ipairs({ 'hello', 'β🦀', '', 'a b' }) do
            api.nvim_buf_set_lines(b, 0, -1, true, {content})
            for _, insert in ipairs({ true, false }) do
                presence.draw(session, b, { 0, #content }, vim.NIL, insert)
                vim.cmd('redraw!')
                local start = vim.fn.screenpos(0, 1, 1)
                local col = start.col + vim.fn.strdisplaywidth(content)
                local glyph = vim.fn.screenstring(start.row, col)
                assert(glyph == '▏', vim.inspect({content, insert, col, glyph}))
                presence.clear(session)
            end
        end
        api.nvim_set_current_buf(orig)
        api.nvim_buf_delete(b, {force=true})
    ]])
end

local function run()
    check_screen(host)
    check_screen(guest)
    call(host, [[
        api.nvim_buf_set_name(0, ...)
        api.nvim_buf_set_lines(0, 0, -1, true, { 'local x = "β"', '-- vim: set ft=sh:' })
        tandem.host()
    ]], dir .. '/sample.lua')
    wait('invite', function() return type(call(host, 'return tandem.invite()')) == 'string' end)
    call(guest, [[
        vim.go.virtualedit = 'block'
        tandem.join(...)
    ]], call(host, 'return tandem.invite()'))
    wait('guest buffer', function() return call(guest, 'return vim.b.tandemtype_label') == 'sample.lua' end)
    call(guest, [[
        assert(api.nvim_buf_get_name(0) == '')
        assert(not vim.bo.modeline and not vim.bo.swapfile and not vim.bo.undofile)
        assert(vim.bo.filetype == 'lua')
        assert(vim.treesitter.highlighter.active[api.nvim_get_current_buf()] or vim.bo.syntax == 'lua')
    ]])
    expect_cursor(0, false)
    call(guest, 'api.nvim_win_set_cursor(0, {1, 3})')
    keys('i')
    expect_cursor(0, true)
    keys('<Esc>6li')
    expect_cursor(6, true)
    call(guest, [[
        tandem.jump()
        assert(api.nvim_win_get_cursor(0)[2] == 6)
        local ns = api.nvim_get_namespaces().tandemtype
        local marks = api.nvim_buf_get_extmarks(0, ns, 0, -1, {details=true})
        assert(#marks == 1 and marks[1][4].virt_text_pos == 'eol')
        api.nvim_win_set_cursor(0, {1, 0})
        api.nvim_exec_autocmds('CursorMoved', {})
    ]])
    expect_cursor(6, true)
    keys('🦀')
    expect_cursor(10, true)
    keys('<Esc>')
    expect_cursor(6, false)
    keys('A')
    local last = #'local 🦀x = "β"'
    expect_cursor(last, true)
    call(guest, 'tandem.jump()')
    expect_cursor(last, true, true)
    call(guest, [[
        assert(vim.wo.virtualedit == 'block,onemore' and vim.go.virtualedit == 'block')
        tandem.follow()
    ]])
    keys('β🦀')
    expect_cursor(last + 6, true, true)
    keys('<Esc>')
    expect_cursor(last + 2, false, true)
    call(guest, 'assert(vim.wo[0][0].virtualedit == "" and vim.wo.virtualedit == "block")')
    keys('A')
    expect_cursor(last + 6, true, true)
    call(guest, [[
        tandem.follow()
        assert(vim.wo[0][0].virtualedit == '')
    ]])
    keys('<Esc>')
    check_anchors(host, guest)
    check_anchors(guest, host)
    local tcp = not vim.env.TANDEMTYPE_TEST_PIPE_DIR
    if tcp then
        keys('ggAbefore')
        wait('active host typing', function() return call(guest, [[return api.nvim_buf_get_lines(0, 0, 1, true)[1] == 'topbefore']]) end)
        vim.rpcnotify(guest, 'nvim_command', 'qa!')
        vim.fn.jobwait({guest}, 3000)
    else
        call(guest, 'tandem.leave()')
    end
    wait('host waiting again', function() return type(call(host, 'return tandem.invite()')) == 'string' end)
    if tcp then
        keys('during')
        wait('typing while waiting', function() return call(host, [[return api.nvim_get_current_line() == 'topbeforeduring']]) end)
        guest = start('guest')
        call(guest, 'tandem.join(...)', call(host, 'return tandem.invite()'))
        wait('new guest snapshot', function() return call(guest, [[return api.nvim_get_current_line() == 'topbeforeduring']]) end)
        keys('after<Esc>')
        wait('typing after rejoin', function() return call(guest, [[return api.nvim_get_current_line() == 'topbeforeduringafter']]) end)
        synced(host)
    end
    call(host, 'tandem.leave()')
end

local ok, err = pcall(run)
for _, job in ipairs({ host, guest }) do pcall(vim.fn.jobstop, job) end
assert(ok, err)
print('guest highlighting and insert cursor OK')
