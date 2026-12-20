-- Manage the release binary in this plugin checkout. A normal startup
-- reads only local metadata and the saved verification result.
local uv = vim.uv
local M = {}
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
local target = vim.fs.joinpath(root, 'target')
local release = vim.fs.joinpath(target, 'release', 'tandemtype')
local stamp = vim.fs.joinpath(target, '.tandemtype-verified')
local lock = vim.fs.joinpath(target, '.tandemtype-building')
local opts = {}
local running, callback, locked

local function notify(msg, level)
    vim.notify('TandemType • ' .. msg, level or vim.log.levels.INFO)
end

function M.setup(options)
    opts = options
    if opts.cmd or opts.auto_build == false then M.error = nil end
end

function M.binary()
    if opts.cmd then return opts.cmd end
    if opts.auto_build == false and vim.fn.executable(release) == 0 then
        local debug = vim.fs.joinpath(target, 'debug', 'tandemtype')
        return vim.fn.executable(debug) == 1 and debug or 'tandemtype'
    end
    return release
end

function M.version()
    local package_section = false
    for _, line in ipairs(vim.fn.readfile(vim.fs.joinpath(root, 'Cargo.toml'))) do
        if line:match('^%s*%[') then package_section = line:match('^%s*%[package%]') end
        if package_section then
            local version = line:match('^%s*version%s*=%s*"([^"]+)"')
            if version then return version end
        end
    end
    error('Missing package version in Cargo.toml')
end

local function identity(path)
    local st = uv.fs_stat(path)
    if not st then return '-' end
    return table.concat({ st.ino, st.size, st.mtime.sec, st.mtime.nsec }, ':'), st.mtime
end

local function inputs(binary_time)
    local files = { 'Cargo.toml', 'Cargo.lock', 'build.rs' }
    for name, kind in vim.fs.dir(vim.fs.joinpath(root, 'src'), { depth = math.huge }) do
        if kind == 'file' and name:match('%.rs$') then files[#files + 1] = 'src/' .. name end
    end
    table.sort(files)
    local newer = false
    for i, name in ipairs(files) do
        local id, time = identity(vim.fs.joinpath(root, name))
        files[i] = name .. ':' .. id
        if time and binary_time and (time.sec > binary_time.sec
            or (time.sec == binary_time.sec and time.nsec > binary_time.nsec)) then
            newer = true
        end
    end
    return vim.fn.sha256(table.concat(files, '\n')), newer
end

local function finish(err)
    if locked then
        uv.fs_unlink(lock)
        locked = nil
    end
    local done, built = callback, running == 'building'
    running, callback = nil, nil
    M.error = err
    if err then
        notify(err .. '\nRetry with :TandemBuild or check :checkhealth tandemtype.', vim.log.levels.ERROR)
    elseif built then
        notify('Daemon ready')
    end
    if done then
        local ok, why = pcall(done, not err)
        if not ok then notify(tostring(why), vim.log.levels.ERROR) end
    end
end

-- vim.system can fail either at spawn time or asynchronously.
local function guarded(fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then finish(tostring(err)) end
    end
end

-- Only one editor starts Cargo.
local function acquire()
    local created, mkdir_err, mkdir_code = uv.fs_mkdir(target, 493)
    if not created and mkdir_code ~= 'EEXIST' then error(mkdir_err) end
    local fd, err, code = uv.fs_open(lock, 'wx', 384)
    if fd then
        locked = true
        local written, why = uv.fs_write(fd, tostring(uv.os_getpid()), 0)
        uv.fs_close(fd)
        assert(written, why)
        return true
    end
    if code ~= 'EEXIST' then error(err) end
    return false
end

local check
-- Poll only the lock while waiting. Recover it if its owner quit.
local function wait_for_builder()
    local stat = uv.fs_stat(lock)
    if stat then
        local ok, lines = pcall(vim.fn.readfile, lock)
        local pid = ok and tonumber(lines[1])
        local stale = os.time() - stat.mtime.sec > 5
        if pid and pid > 0 then
            local _, _, why = uv.kill(pid, 0)
            stale = why == 'ESRCH'
        end
        if stale then
            local removed, err, code = uv.fs_unlink(lock)
            if not removed and code ~= 'ENOENT' then error(err) end
        else
            running = 'waiting'
            vim.defer_fn(guarded(wait_for_builder), 250)
            return
        end
    end
    running = 'checking'
    check(false)
end

local function build(key, version, binary, force)
    if not locked and not acquire() then return wait_for_builder() end
    -- Another editor may have finished between our initial check and
    -- acquiring the lock. Check its result before starting another build.
    if not force and (identity(release) ~= binary or inputs() ~= key) then
        return check(false)
    end
    assert(vim.fn.executable('cargo') == 1, 'Install Rust and Cargo to build TandemType')
    running = 'building'
    notify('Building daemon ' .. version .. ' in the background…')
    vim.system({ 'cargo', 'build', '--release', '--locked', '--bin', 'tandemtype', '--target-dir', target },
        { cwd = root, text = true }, vim.schedule_wrap(guarded(function(result)
            if inputs() ~= key then return check(true) end
            if result.code ~= 0 then
                return finish('Build failed\n' .. vim.trim(result.stderr or ''):sub(-1600))
            end
            check(false, true)
        end)))
end

check = function(force, built)
    local binary, binary_time = identity(release)
    local key, newer = inputs(binary_time)
    local version = M.version()
    local present = binary ~= '-' and vim.fn.executable(release) == 1
    local saved = vim.fn.filereadable(stamp) == 1 and vim.fn.readfile(stamp) or {}
    if not force and not built and present and saved[1] == key and saved[2] == binary and saved[3] == version then
        return finish()
    end
    if not locked and uv.fs_stat(lock) then return wait_for_builder() end
    -- An untracked build may predate changes within the same version.
    if not built and (force or not present or saved[2] == binary or newer) then
        return build(key, version, binary, force)
    end
    if not present then return finish('Cargo did not produce ' .. release) end

    -- Adopt an existing, manually compiled release without running Cargo.
    local function verified(result)
        if inputs() ~= key then return check(true) end
        if identity(release) ~= binary then return check(false) end
        if not result or result.code ~= 0 or vim.trim(result.stdout or '') ~= 'tandemtype ' .. version then
            if built then return finish('Built daemon did not report version ' .. version) end
            return build(key, version, binary, false)
        end
        -- A read-only installation can still use a verified binary.
        local tmp = stamp .. '.' .. uv.os_getpid()
        local ok, rc = pcall(vim.fn.writefile, { key, binary, version }, tmp)
        if ok and rc == 0 and not uv.fs_rename(tmp, stamp) then uv.fs_unlink(tmp) end
        finish()
    end
    local ok = pcall(vim.system, { release, '--version' }, { text = true, timeout = 3000 },
        vim.schedule_wrap(guarded(verified)))
    if not ok then verified(nil) end
end

function M.status()
    return running
end

function M.ensure(done, force)
    if not force and (opts.cmd or opts.auto_build == false) then
        if done then done(true) end
        return
    end
    if done then callback = done end
    if running then
        if force then notify('Daemon check or build already in progress') end
        return
    end
    M.error = nil
    running = 'checking'
    guarded(check)(force)
end

return M
