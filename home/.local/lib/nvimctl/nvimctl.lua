-- Worker terminals inside the host nvim. The bash CLI loads this file.
local M = {}
local uv = vim.uv or vim.loop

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

local function exe_of(pid)
    local ok, out = pcall(vim.fn.system, { "ps", "-o", "comm=", "-p", tostring(pid) })
    if not ok or not out then return nil end
    out = vim.trim(tostring(out))
    if out == "" then return nil end
    return vim.fn.fnamemodify(out, ":t")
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

local function new_turn(from)
    return { phase = "busy", since = os.time(), id = tostring(uv.hrtime()), from = from }
end

local function start_turn(buf)
    local turn = vim.b[buf].nvimctl_turn
    if not turn or turn.phase ~= "busy" then
        if turn then return end
        turn = new_turn()
    end
    turn.started = true
    vim.b[buf].nvimctl_turn = turn
end

local function finish_turn(buf, source)
    local turn = vim.b[buf].nvimctl_turn
    if not turn or turn.phase ~= "busy" or (source ~= "hook" and not turn.started) then return end
    vim.b[buf].nvimctl_turn = { phase = "done", source = source }
end

function M.done(a)
    local b = find(a[1])
    local turn = b and vim.b[b].nvimctl_turn
    if turn and turn.phase == "busy" then
        if turn.started and vim.b[b].nvimctl_cursor then
            -- Cursor normally sends its Ready title just after the stop hook.
            vim.defer_fn(function()
                local current = vim.api.nvim_buf_is_valid(b) and vim.b[b].nvimctl_turn
                if current and current.id == turn.id then finish_turn(b, "hook") end
            end, 1000)
        else
            finish_turn(b, "hook")
        end
    end
    return ""
end

local function watch(buf)
    local group = vim.api.nvim_create_augroup("nvimctl_" .. buf, { clear = true })
    vim.api.nvim_set_hl(0, "NvimctlWinBarFree", { default = true, link = "WinBar" })
    vim.api.nvim_set_hl(0, "NvimctlWinBarWorking", { default = true, fg = 0x8a8a8a })
    vim.api.nvim_set_hl(0, "NvimctlWinBarDone", { default = true, fg = 0x3fb950 })
    vim.api.nvim_set_hl(0, "NvimctlWinBarDead", { default = true, fg = 0xf85149 })
    local phase = [[get(get(b:, 'nvimctl_turn', {}), 'phase', 'free')]]
    local state = [[exists('b:nvimctl_exit') ? (b:nvimctl_exit ? 'Dead' : 'Free') : ]]
        .. [[get({'busy': 'Working', 'done': 'Done'}, ]] .. phase .. [[, 'Free')]]
    local bar = [[%{%'%#NvimctlWinBar' . (]] .. state .. [[) . '#'%}• %{b:nvimctl_name}]]
    local function show_bar()
        for _, w in ipairs(vim.fn.win_findbuf(buf)) do vim.wo[w][0].winbar = bar end
    end
    vim.api.nvim_create_autocmd("BufWinEnter", { group = group, buffer = buf, callback = show_bar })
    show_bar()
    vim.api.nvim_create_autocmd("TermRequest", { group = group, buffer = buf, callback = function(ev)
        local seq = type(ev.data) == "table" and ev.data.sequence or ""
        local s = seq:match("^\27%]7501;state=(%w+)")
        local p = seq:match("^\27%]9;4;(%d)")
        local title = vim.b[buf].nvimctl_cursor and seq:match("^\27%]0;(.*)")
        if title and title:match(" %- ⏳ Working [%.·]+$") then
            start_turn(buf)
        elseif title and vim.endswith(title, " - ✅ Ready") then
            finish_turn(buf, "cursor-title")
        elseif s == "working" or (p and p ~= "0") then
            start_turn(buf)
        elseif s == "done" or s == "error" or s == "idle" or p == "0" then
            finish_turn(buf, "osc")
        end
    end })
    vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = function()
        if _G._nvimctl_snaps then _G._nvimctl_snaps[buf] = nil end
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
    end
    local count = live_count()
    if count >= max then
        error(("%d agents already running (NVIMCTL_MAX=%d); reuse one or stop one"):format(count, max), 0)
    end

    local anchor = caller_window(pids, exes)
    if anchor <= 0 or not vim.api.nvim_win_is_valid(anchor) then anchor = vim.api.nvim_get_current_win() end
    local tab = vim.api.nvim_win_get_tabpage(anchor)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    local exe = vim.fn.fnamemodify(argv[1], ":t")
    vim.b[buf].nvimctl = exe
    vim.b[buf].nvimctl_cursor = exe == "cursor-agent" or exe == "agent"
    vim.b[buf].nvimctl_name = name
    vim.b[buf].nvimctl_cwd = cwd

    local win
    local reuse
    if old and not newtab and layout ~= "hidden" then
        for _, w in ipairs(vim.fn.win_findbuf(old)) do
            if vim.api.nvim_win_get_tabpage(w) == tab then reuse = w; break end
        end
    end
    if reuse then
        win = reuse
        vim.api.nvim_win_set_buf(win, buf)
    elseif newtab then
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
    watch(buf)

    local env = { NVIMCTL_NAME = name }
    if vim.v.servername ~= "" then env.NVIM = vim.v.servername end
    local opts = {
        term = true,
        cwd = cwd,
        env = env,
        on_exit = function(_, code)
            if vim.api.nvim_buf_is_valid(buf) then vim.b[buf].nvimctl_exit = code end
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
        if reuse and vim.api.nvim_win_is_valid(reuse) then vim.api.nvim_win_set_buf(reuse, old) end
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        error("cannot start: " .. table.concat(argv, " "), 0)
    end
    if old then vim.api.nvim_buf_delete(old, { force = true }) end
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
    local name, mode, payload, from = a[1], a[2], a[3] or "", a[4]
    local buf = worker(name)
    local job = job_of(buf) or error("worker '" .. name .. "' is not running", 0)
    if from == name then error("'" .. name .. "' is you; do the task yourself", 0) end
    local sender, visited = from, {}
    while sender and not visited[sender] do
        visited[sender] = true
        local b = find(sender)
        local turn = b and vim.b[b].nvimctl_turn
        if not turn or turn.phase ~= "busy" or not job_of(b) then break end
        sender = turn.from
        if sender == name then
            error("'" .. name .. "' is waiting on you; end your turn with your result instead", 0)
        end
    end
    local text = payload
    if mode == "file" then
        local f = io.open(payload, "rb") or error("cannot read task file: " .. payload, 0)
        text = f:read("*a") or ""
        f:close()
    end
    text = text:gsub("[\r\n]+$", "")
    if text == "" then error("empty task", 0) end

    local turn = vim.b[buf].nvimctl_turn
    local snap = (not turn or turn.phase ~= "busy") and trimmed_lines(buf)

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

    if vim.fn.chansend(job, chunks[1]) <= 0 then
        error("worker '" .. name .. "' is not accepting input", 0)
    end
    if snap then
        _G._nvimctl_snaps = _G._nvimctl_snaps or {}
        _G._nvimctl_snaps[buf] = snap
        vim.b[buf].nvimctl_turn = new_turn(from)
    end
    if #chunks == 1 then arm_submit() end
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
    local snap = _G._nvimctl_snaps and _G._nvimctl_snaps[buf]
    local start = 1
    if type(snap) == "table" and #snap > 0 then
        local p = 1
        while p <= #snap and p <= #lines and snap[p] == lines[p] do
            p = p + 1
        end
        if p > 1 then
            start = p
        else
            local check = math.min(3, #lines, #snap)
            if check > 0 then
                for k = 1, #snap - check do
                    local ok = true
                    for j = 1, check do
                        if snap[k + j] ~= lines[j] then ok = false; break end
                    end
                    if ok then
                        p = check + 1
                        while k + p <= #snap and p <= #lines and snap[k + p] == lines[p] do
                            p = p + 1
                        end
                        start = p
                        break
                    end
                end
            end
        end
    end
    local out = {}
    for i = start, #lines do
        if not lines[i]:match("^%s*$") then out[#out + 1] = lines[i] end
    end
    if #out == 0 then
        local n = limit > 0 and limit or 50
        for i = math.max(1, #lines - n + 1), #lines do
            if not lines[i]:match("^%s*$") then out[#out + 1] = lines[i] end
        end
    elseif limit > 0 and #out > limit then
        out = vim.list_slice(out, #out - limit + 1)
    end
    return table.concat(out, "\n")
end

function M.stop(a)
    vim.api.nvim_buf_delete(worker(a[1]), { force = true })
    return "stopped"
end

function M.close(a)
    local buf = worker(a[1])
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    return "closed"
end

function M.status(a)
    local b = find(a[1])
    if not b then return "missing" end
    if not job_of(b) then return "dead" end
    return "alive " .. tostring(vim.b[b].nvimctl or "?")
end

local function named_buffers()
    local named = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.b[b].nvimctl_name
        if name then named[name] = b end
    end
    return named
end

local function turn_status(b)
    local turn = vim.b[b].nvimctl_turn
    if turn and turn.phase == "done" then return "done" end
    if not job_of(b) then return "dead" end
    return turn and turn.phase or "free"
end

function M.names()
    return table.concat(vim.fn.sort(vim.tbl_keys(named_buffers())), "\n")
end

function M.pending()
    local names = {}
    for name, b in pairs(named_buffers()) do
        local status = turn_status(b)
        if status == "busy" or status == "done" or (status == "dead" and not vim.b[b].nvimctl_exit_seen) then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return table.concat(names, "\n")
end

function M.collect(a)
    local b = find(a[1])
    if not b then return "missing" end
    local status = turn_status(b)
    if status == "done" then
        local text = M.diff({ a[1], "0" })
        if text == "" then text = M.read({ a[1], "15" }) end
        vim.b[b].nvimctl_turn = nil
        if _G._nvimctl_snaps then _G._nvimctl_snaps[b] = nil end
        return "done\n" .. text
    end
    if status == "dead" then
        vim.b[b].nvimctl_exit_seen = true
        return "exit\nexit " .. tostring(vim.b[b].nvimctl_exit or 1) .. "\n" .. M.read({ a[1], "15" })
    end
    return status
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
    local max = tonumber(a[1]) or 6
    local named = named_buffers()
    local names = vim.tbl_keys(named)
    table.sort(names)
    local out = {}
    if #names == 0 then
        out[#out + 1] = "no named agents"
    else
        for _, n in ipairs(names) do
            local b = named[n]
            local state = job_of(b) and turn_status(b) or "dead"
            if state == "busy" then
                local mins = math.floor((os.time() - vim.b[b].nvimctl_turn.since) / 60)
                if mins > 0 then state = state .. (" %dm"):format(mins) end
            end
            local t = tab_of(b)
            local tnr = t and tostring(vim.api.nvim_tabpage_get_number(t)) or "-"
            local exe = tostring(vim.b[b].nvimctl or "?")
            local cwd = short_cwd(vim.b[b].nvimctl_cwd)
            out[#out + 1] = ("%-14s %-12s tab %-2s %-12s %s"):format(n, exe, tnr, state, cwd):gsub("%s+$", "")
        end
    end
    local count = live_count()
    out[#out + 1] = ("all: %d/%s agents, %d slots free"):format(count, max, math.max(max - count, 0))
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
