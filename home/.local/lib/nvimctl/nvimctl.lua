-- Worker terminals inside the host nvim. The bash CLI loads this file.
local M = {}
local uv = vim.uv or vim.loop

local function global_root()
    local r = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/nvimctl"
    vim.fn.mkdir(r, "p")
    return r
end

local function state_dir()
    local d = global_root() .. "/" .. vim.fn.fnamemodify(vim.v.servername, ":t")
    vim.fn.mkdir(d, "p")
    return d
end

local function sock_path(name) return global_root() .. "/" .. name .. ".sock" end

local function write_sock(name)
    if not vim.v.servername or vim.v.servername == "" then return end
    local f = io.open(sock_path(name), "w")
    if f then f:write(vim.v.servername .. "\n"); f:close() end
end

local function remove_sock(name)
    local p = sock_path(name)
    local f = io.open(p, "r")
    if not f then return end
    local c = f:read("*l")
    f:close()
    if c and vim.trim(c) == vim.v.servername then os.remove(p) end
end

local function marker(name, ext) return state_dir() .. "/" .. name .. "." .. ext end

local function find(name)
    if not name or name == "" then return nil end
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(b) and vim.b[b].nvimctl_name == name then return b end
    end
end

local function job_of(buf)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then return nil end
    local job = vim.b[buf].terminal_job_id
    if not job or job <= 0 then return nil end
    if vim.fn.jobwait({ job }, 0)[1] ~= -1 then return nil end
    return job
end

local function worker(name)
    return find(name) or error("no worker '" .. tostring(name) .. "'", 0)
end

local function terminals()
    local out = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].buftype == "terminal" then
            local t = vim.b[b].terminal_job_id
            if t then
                local ok, jp = pcall(vim.fn.jobpid, t)
                if ok and jp > 0 then out[#out + 1] = { b = b, jp = jp } end
            end
        end
    end
    return out
end

local function pid_set(pids)
    local set = {}
    for p in tostring(pids or ""):gmatch("%d+") do set[tonumber(p)] = true end
    return set
end

local function exe_of(pid)
    local ok, out = pcall(vim.fn.system, { "ps", "-o", "comm=", "-p", tostring(pid) })
    if not ok or not out then return nil end
    out = vim.trim(tostring(out))
    if out == "" then return nil end
    return vim.fn.fnamemodify(out, ":t")
end

-- Buffer of the terminal the caller runs in, shown or not.
local function caller_buffer(pids)
    local set = pid_set(pids)
    for _, tm in ipairs(terminals()) do
        if set[tm.jp] then return tm.b end
    end
end

-- Window of the caller's terminal: a shown terminal whose job pid is in the
-- caller's ancestry, else one whose ps command name matches the caller's exes.
local function caller_window(pids, exes)
    local terms = terminals()
    local function winof(b)
        local ws = vim.fn.win_findbuf(b)
        return (ws and ws[1]) or 0
    end
    for p in tostring(pids or ""):gmatch("%d+") do
        for _, tm in ipairs(terms) do
            if tm.jp == tonumber(p) then
                local w = winof(tm.b)
                if w > 0 then return w end
            end
        end
    end
    local eset = {}
    for e in tostring(exes or ""):gmatch("%S+") do eset[vim.fn.fnamemodify(e, ":t")] = true end
    for _, tm in ipairs(terms) do
        if not vim.b[tm.b].nvimctl_name then
            local e = exe_of(tm.jp)
            if e and eset[e] then
                local w = winof(tm.b)
                if w > 0 then return w end
            end
        end
    end
    return 0
end

local function live_count()
    local n = 0
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.b[b].nvimctl_name and job_of(b) then n = n + 1 end
    end
    return n
end

-- Tab of an agent: where it is shown, else where it was started.
local function tab_of(b)
    for _, w in ipairs(vim.fn.win_findbuf(b)) do return vim.api.nvim_win_get_tabpage(w) end
    local t = vim.b[b].nvimctl_tab
    if t and vim.api.nvim_tabpage_is_valid(t) then return t end
end

local function touch(name, ext)
    local f = io.open(marker(name, ext), "w")
    if f then f:close() end
end

local function finish_turn(name)
    os.remove(marker(name, "started"))
    if uv.fs_stat(marker(name, "done")) and uv.fs_stat(marker(name, "seen")) then return end
    os.remove(marker(name, "seen"))
    touch(name, "done")
end

-- OSC 7501 state (working/done/error/idle) and OSC 9;4 progress (3 = busy, 0 = idle) end the turn.
local function watch(buf, name)
    local group = vim.api.nvim_create_augroup("nvimctl_" .. buf, { clear = true })
    vim.api.nvim_create_autocmd("TermRequest", { group = group, buffer = buf, callback = function(ev)
        local seq = type(ev.data) == "table" and ev.data.sequence or ""
        local s = seq:match("^\27%]7501;state=(%w+)")
        local p = seq:match("^\27%]9;4;(%d)")
        if s == "working" then
            touch(name, "started")
        elseif (s == "done" or s == "error" or s == "idle") and uv.fs_stat(marker(name, "started")) then
            finish_turn(name)
        elseif p == "0" and uv.fs_stat(marker(name, "started")) then
            finish_turn(name)
        elseif p and p ~= "0" then
            touch(name, "started")
        end
    end })
    vim.api.nvim_create_autocmd("TermEnter", { group = group, buffer = buf, callback = function()
        if not uv.fs_stat(marker(name, "started")) and not uv.fs_stat(marker(name, "busy")) then return end
        finish_turn(name)
    end })
end

-- Rightmost window in a tab, matching the old `botright vnew` placement
-- without entering the new window.
local function rightmost_window(tab)
    local best, bestcol = 0, -1
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local cfg = vim.api.nvim_win_get_config(w)
        if cfg.relative == "" then
            local col = vim.api.nvim_win_get_position(w)[2]
            if col > bestcol then best, bestcol = w, col end
        end
    end
    return best
end

function M.spawn(a)
    local cwd, pids, exes, name = a[1], a[2], a[3], a[4]
    local layout, max, newtab = a[5], tonumber(a[6]) or 6, a[7] == "1"
    local argv = vim.list_slice(a, 8)
    if #argv == 0 then error("spawn needs a command", 0) end

    local old = find(name)
    if old then
        if job_of(old) then error("agent '" .. name .. "' is already running", 0) end
        pcall(vim.api.nvim_buf_delete, old, { force = true })
    end
    if live_count() >= max then
        error(("%d agents already running (NVIMCTL_MAX=%d); reuse one or stop one"):format(live_count(), max), 0)
    end

    local cbuf = caller_buffer(pids)
    local anchor = caller_window(pids, exes)
    if anchor <= 0 or not vim.api.nvim_win_is_valid(anchor) then anchor = vim.api.nvim_get_current_win() end
    local tab = vim.api.nvim_win_get_tabpage(anchor)
    for _, ext in ipairs({ "busy", "done", "exit", "from", "started", "seen" }) do os.remove(marker(name, ext)) end

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.b[buf].nvimctl = vim.fn.fnamemodify(argv[1], ":t")
    vim.b[buf].nvimctl_name = name
    vim.b[buf].nvimctl_cwd = cwd

    local win
    if newtab then
        local cur = vim.api.nvim_get_current_tabpage()
        local after = vim.api.nvim_tabpage_get_number(tab)
        local ok = pcall(vim.cmd, after .. "tabnew")
        if not ok then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            error("cannot open a new tab", 0)
        end
        tab, win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
        local scratch = vim.api.nvim_win_get_buf(win)
        vim.api.nvim_win_set_buf(win, buf)
        pcall(vim.api.nvim_buf_delete, scratch, { force = true })
        pcall(vim.api.nvim_set_current_tabpage, cur)
    elseif layout ~= "hidden" then
        local target = rightmost_window(tab)
        if target == 0 then target = anchor end
        local ok, w = pcall(vim.api.nvim_open_win, buf, false, { split = "right", win = target })
        if ok then win = w end
    end
    vim.b[buf].nvimctl_tab = tab
    watch(buf, name)

    local env = { NVIMCTL_NAME = name }
    if vim.v.servername ~= "" then env.NVIM = vim.v.servername end
    local opts = {
        term = true,
        cwd = cwd,
        env = env,
        on_exit = function(_, code)
            if find(name) ~= buf then return end
            local f = io.open(marker(name, "exit"), "w")
            if f then f:write(tostring(code)); f:close() end
            os.remove(marker(name, "busy"))
            remove_sock(name)
        end,
    }
    local function start() return vim.fn.jobstart(argv, opts) end
    local ok, job
    if win then
        ok, job = pcall(vim.api.nvim_win_call, win, start)
    else
        ok, job = pcall(vim.api.nvim_buf_call, buf, start)
    end
    if not ok or not job or job <= 0 then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        error("cannot start: " .. table.concat(argv, " "), 0)
    end
    write_sock(name)
    if win then pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 }) end
    return tostring(buf)
end

local function trimmed_lines(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    while #lines > 0 and lines[#lines]:match("^%s*$") do table.remove(lines) end
    return lines
end

function M.send(a)
    local job = job_of(worker(a[1])) or error("worker '" .. a[1] .. "' is not running", 0)
    local text = a[2] or ""
    if text ~= "" and vim.fn.chansend(job, text) <= 0 then
        error("worker '" .. a[1] .. "' is not accepting input", 0)
    end
    return ""
end

function M.send_task(a)
    local name, mode, payload, steer = a[1], a[2], a[3] or "", a[4] == "1"
    local buf = worker(name)
    local job = job_of(buf) or error("worker '" .. name .. "' is not running", 0)
    local text = payload
    if mode == "file" then
        local f = io.open(payload, "rb") or error("cannot read task file: " .. payload, 0)
        text = f:read("*a") or ""
        f:close()
    end
    text = text:gsub("[\r\n]+$", "")
    if text == "" then error("empty task", 0) end

    if not steer then
        os.remove(marker(name, "done"))
        os.remove(marker(name, "seen"))
        local snap = trimmed_lines(buf)
        if #snap > 200 then snap = vim.list_slice(snap, #snap - 199) end
        vim.b[buf].nvimctl_snap = snap
    end

    text = "\27[200~" .. text .. "\27[201~"

    local chunks = {}
    for i = 1, #text, 256 do
        chunks[#chunks + 1] = text:sub(i, i + 255)
    end

    local submitted = false
    local timer = nil
    local deadline = nil
    local function stop_timer()
        if timer then
            timer:stop()
            timer:close()
            timer = nil
        end
    end
    local function submit()
        stop_timer()
        submitted = true
        local j = job_of(buf)
        if j then pcall(vim.fn.chansend, j, "\r") end
    end
    -- Redraws keep calling on_lines, so a re-arm may bring the deadline forward
    -- but never push it back: a busy TUI would otherwise never get its Enter.
    local function schedule(ms)
        local want = vim.uv.now() + ms
        if deadline and deadline <= want then return end
        deadline = want
        stop_timer()
        timer = uv.new_timer()
        timer:start(ms, 0, vim.schedule_wrap(submit))
    end

    local function arm_submit()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        vim.api.nvim_buf_attach(buf, false, {
            on_lines = function()
                if submitted then return true end
                schedule(120)
            end,
        })
        schedule(600)
    end

    if #chunks == 1 then arm_submit() end
    if vim.fn.chansend(job, chunks[1]) <= 0 then
        submitted = true
        error("worker '" .. name .. "' is not accepting input", 0)
    end
    for i = 2, #chunks do
        local chunk = chunks[i]
        local is_last = (i == #chunks)
        vim.defer_fn(function()
            local j = job_of(buf)
            if not j then submitted = true; return end
            if is_last then arm_submit() end
            pcall(vim.fn.chansend, j, chunk)
        end, (i - 1) * 15)
    end
    return ""
end

function M.read(a)
    local lines = trimmed_lines(worker(a[1]))
    local arg = a[2]
    if arg == "all" then return table.concat(lines, "\n") end
    local limit = tonumber(arg) or 50
    if limit > 0 and #lines > limit then
        local slice = vim.list_slice(lines, #lines - limit + 1)
        table.insert(slice, 1, ("(... showing last %d of %d lines; pass --all for full scrollback)"):format(limit, #lines))
        return table.concat(slice, "\n")
    end
    return table.concat(lines, "\n")
end

function M.diff(a)
    local buf = worker(a[1])
    local limit = tonumber(a[2]) or 50
    local lines = trimmed_lines(buf)
    local snap = vim.b[buf].nvimctl_snap
    local start = 1
    if type(snap) == "table" and #snap > 0 then
        local anchor = snap[#snap]
        for i = #lines, 1, -1 do
            if lines[i] == anchor then
                local matched = true
                local check = math.min(3, #snap, i)
                for k = 1, check - 1 do
                    if lines[i - k] ~= snap[#snap - k] then matched = false; break end
                end
                if matched then start = i + 1; break end
            end
        end
    end
    local out = {}
    for i = start, #lines do
        if not lines[i]:match("^%s*$") then out[#out + 1] = lines[i] end
    end
    if #out == 0 then
        for i = math.max(1, #lines - limit + 1), #lines do
            if not lines[i]:match("^%s*$") then out[#out + 1] = lines[i] end
        end
    elseif limit > 0 and #out > limit then
        out = vim.list_slice(out, #out - limit + 1)
    end
    return table.concat(out, "\n")
end

function M.stop(a)
    remove_sock(a[1])
    os.remove(marker(a[1], "seen"))
    pcall(vim.api.nvim_buf_delete, worker(a[1]), { force = true })
    return "stopped"
end

function M.alive(a) return job_of(find(a[1])) and "1" or "0" end

function M.status(a)
    local b = find(a[1])
    if not b then return "missing" end
    if not job_of(b) then return "dead" end
    return "alive " .. tostring(vim.b[b].nvimctl or "?")
end

local function short_cwd(p)
    if not p or p == "" then return "" end
    local home = os.getenv("HOME")
    if home and home ~= "" and p:sub(1, #home) == home then
        return "~" .. p:sub(#home + 1)
    end
    return p
end

function M.list(a)
    local sdir, max = a[1] or state_dir(), tonumber(a[2]) or 6
    local named = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(b) then
            local name = vim.b[b].nvimctl_name
            if name then named[#named + 1] = { b = b, name = name } end
        end
    end
    table.sort(named, function(x, y) return x.name < y.name end)
    local out = {}
    if #named == 0 then
        out[#out + 1] = "no named agents"
    else
        for _, it in ipairs(named) do
            local b, n = it.b, it.name
            local state
            if not job_of(b) then state = "dead"
            elseif uv.fs_stat(sdir .. "/" .. n .. ".done") and not uv.fs_stat(sdir .. "/" .. n .. ".seen") then state = "done"
            elseif uv.fs_stat(sdir .. "/" .. n .. ".started") then state = "busy"
            elseif uv.fs_stat(sdir .. "/" .. n .. ".busy") and not uv.fs_stat(sdir .. "/" .. n .. ".done") then state = "busy"
            else state = "free" end
            local since = uv.fs_stat(sdir .. "/" .. n .. ".busy") or uv.fs_stat(sdir .. "/" .. n .. ".started")
            if since and since.mtime then
                local mins = math.floor((os.time() - since.mtime.sec) / 60)
                if mins > 0 then state = state .. (" %dm"):format(mins) end
            end
            local t = tab_of(b)
            local tnr = t and tostring(vim.api.nvim_tabpage_get_number(t)) or "-"
            local exe = tostring(vim.b[b].nvimctl or "?")
            local cwd = short_cwd(vim.b[b].nvimctl_cwd)
            out[#out + 1] = ("%-14s %-12s tab %-2s %-12s %s"):format(n, exe, tnr, state, cwd):gsub("%s+$", "")
        end
    end
    out[#out + 1] = ("all: %d/%s agents, %d slots free"):format(live_count(), max, math.max(max - live_count(), 0))
    return table.concat(out, "\n")
end

function M.cli(a)
    local cmd = table.remove(a, 1)
    local handler = M[cmd]
    if type(handler) ~= "function" or cmd == "cli" then return "nvimctl: unknown command " .. tostring(cmd) end
    local ok, res = pcall(handler, a)
    return ok and tostring(res) or ("nvimctl: " .. tostring(res))
end

return M
