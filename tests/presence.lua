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

local function run()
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
        tandem.leave()
    ]])
    wait('host disconnect', function() return call(host, 'return tandem.status()') == 'Offline' end)
end

local ok, err = pcall(run)
for _, job in ipairs({ host, guest }) do vim.fn.jobstop(job) end
assert(ok, err)
print('guest highlighting and insert cursor OK')
