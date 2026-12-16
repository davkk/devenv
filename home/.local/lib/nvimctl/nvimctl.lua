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

local function caller_window(pids, from)
    local function winof(b)
        local ws = b and vim.fn.win_findbuf(b)
        return (ws and ws[1]) or 0
    end
    local w = winof(find(from))
    if w > 0 then return w end
    local terms = terminals()
    for p in tostring(pids or ""):gmatch("%d+") do
        for _, tm in ipairs(terms) do
            if tm.jp == tonumber(p) then
                w = winof(tm.b)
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

local function tab_of(b)
    for _, w in ipairs(vim.fn.win_findbuf(b)) do return vim.api.nvim_win_get_tabpage(w) end
    local t = vim.b[b].nvimctl_tab
    if t and vim.api.nvim_tabpage_is_valid(t) then return t end
end

local function trimmed_lines(buf)
    local lines = {}
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        line = line:gsub("%s+$", "")
        if line ~= "" or (#lines > 0 and lines[#lines] ~= "") then lines[#lines + 1] = line end
    end
    while #lines > 0 and lines[#lines] == "" do table.remove(lines) end
    return lines
end

local function cmd_exe(argv)
    local i = vim.fn.fnamemodify(argv[1] or "", ":t") == "env" and 2 or 1
    while i <= #argv and argv[i]:find("=", 1, true) do i = i + 1 end
    return vim.fn.fnamemodify(argv[i] or argv[1] or "", ":t")
end

local function redraw()
    pcall(vim.cmd, "redrawstatus")
end

local function new_turn(from)
    return { phase = "busy", since = os.time(), id = tostring(uv.hrtime()), from = from }
end

local function start_turn(buf)
    local turn = vim.b[buf].nvimctl_turn
    if not turn then
        turn = new_turn()
    elseif turn.phase == "done" or turn.finishing then
        turn = new_turn(turn.from)
    end
    turn.started = true
    vim.b[buf].nvimctl_turn = turn
    redraw()
end

local function finish_turn(buf, source)
    local turn = vim.b[buf].nvimctl_turn
    if not turn or turn.phase ~= "busy" or turn.finishing or (source ~= "hook" and source ~= "quiet" and not turn.started) then return end
    local id = turn.id
    turn.finishing = true
    vim.b[buf].nvimctl_turn = turn

    local timer, settled = nil, false
    local function stop_timer()
        if timer then
            timer:stop()
            timer:close()
            timer = nil
        end
    end
    local function commit()
        stop_timer()
        settled = true
        if not vim.api.nvim_buf_is_valid(buf) then return end
        local cur = vim.b[buf].nvimctl_turn
        if cur and cur.phase == "busy" and cur.id == id then
            vim.b[buf].nvimctl_turn = { phase = "done", source = source, from = cur.from }
            redraw()
        end
    end
    local deadline = uv.now() + 800
    local function bump()
        local rem = deadline - uv.now()
        if rem <= 0 then commit(); return end
        stop_timer()
        timer = uv.new_timer()
        timer:start(math.min(180, rem), 0, vim.schedule_wrap(commit))
    end
    vim.api.nvim_buf_attach(buf, false, {
        on_lines = function()
            if settled then return true end
            bump()
        end,
    })
    bump()
end

function M.done(a)
    local b = find(a[1])
    if b then finish_turn(b, "hook") end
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
    local has_root_status = false
    local has_signal = false
    local last_change = uv.now()
    local quiet_turn = nil
    vim.api.nvim_buf_attach(buf, false, { on_lines = function() last_change = uv.now() end })
    local quiet = uv.new_timer()
    quiet:start(250, 250, vim.schedule_wrap(function()
        if not vim.api.nvim_buf_is_valid(buf) then
            if not quiet:is_closing() then quiet:stop(); quiet:close() end
            return
        end
        if has_signal then return end
        local turn = vim.b[buf].nvimctl_turn
        if not turn or turn.phase ~= "busy" or turn.finishing then return end
        if turn.id ~= quiet_turn then
            quiet_turn = turn.id
            last_change = uv.now()
            return
        end
        if uv.now() - last_change >= 1500 then finish_turn(buf, "quiet") end
    end))
    vim.api.nvim_create_autocmd("TermRequest", { group = group, buffer = buf, callback = function(ev)
        local seq = type(ev.data) == "table" and ev.data.sequence or ""
        local status = seq:match("^\27%]7501;(.*)$")
        if status == "?" then
            vim.api.nvim_chan_send(vim.bo[buf].channel,
                "\27]7501;?:states=idle,working,done,blocked,error" .. (ev.data.terminator or "\27\\"))
            return
        end
        if status then
            local state
            for field in status:gmatch("[^:]+") do
                local key, value = field:match("^%s*([a-z]+)%s*=%s*(.-)%s*$")
                if key == "id" then
                    has_signal = true -- Child status does not describe the worker's turn.
                    return
                end
                if key == "state" then state = value end
            end
            if state == "working" then
                has_root_status = true
                has_signal = true
                start_turn(buf)
            elseif state == "blocked" then
                has_root_status = true
                has_signal = true
            elseif state == "done" or state == "error" or state == "idle" then
                has_root_status = true
                has_signal = true
                finish_turn(buf, "osc")
            elseif state == "clear" then
                has_root_status = false
                has_signal = true
            end
            return
        end
        local progress = seq:match("^\27%]9;4;")
        if progress then has_signal = true end
        if has_root_status then return end
        local p = seq:match("^\27%]9;4;(%d)")
        if p == "0" then finish_turn(buf, "osc")
        elseif p then start_turn(buf) end
    end })
    vim.api.nvim_create_autocmd("WinClosed", { group = group, buffer = buf, callback = function()
        vim.schedule(function()
            if vim.api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end)
    end })
    vim.api.nvim_create_autocmd("BufDelete", { group = group, buffer = buf, callback = function()
        if not quiet:is_closing() then quiet:stop(); quiet:close() end
        pcall(vim.api.nvim_del_augroup_by_name, "nvimctl_" .. buf)
    end })
end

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

local function bottom_window(tab, anchor)
    local col = vim.api.nvim_win_get_position(anchor)[2]
    local best, bestrow = 0, -1
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local cfg = vim.api.nvim_win_get_config(w)
        if cfg.relative == "" then
            local pos = vim.api.nvim_win_get_position(w)
            if pos[2] == col and pos[1] > bestrow then best, bestrow = w, pos[1] end
        end
    end
    return best
end

function M.spawn(a)
    local cwd, pids, from, name = a[1], a[2], a[3], a[4]
    local max = tonumber(a[5]) or 6
    local requested_anchor = tonumber(a[6])
    local argv = vim.list_slice(a, 7)
    if #argv == 0 then error("spawn needs a command", 0) end

    local want = cmd_exe(argv)
    local old = find(name)
    if job_of(old) then
        local running = tostring(vim.b[old].nvimctl or "?")
        if running == want then return "already running" end
        error("worker '" .. name .. "' is already running '" .. running .. "' (not '" .. want .. "'); pick another name or stop '" .. name .. "'", 0)
    end
    local count = live_count()
    if count >= max then
        error(("%d agents already running (NVIMCTL_MAX=%d); reuse one or stop one"):format(count, max), 0)
    end

    local reuse = old and vim.fn.win_findbuf(old)[1] or nil
    local anchor = requested_anchor or caller_window(pids, from)
    if anchor <= 0 or not vim.api.nvim_win_is_valid(anchor) then anchor = vim.api.nvim_get_current_win() end
    local tab = vim.api.nvim_win_get_tabpage(anchor)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.b[buf].nvimctl = want
    vim.b[buf].nvimctl_name = name
    vim.b[buf].nvimctl_cwd = cwd

    local win
    if reuse and vim.api.nvim_win_is_valid(reuse) then
        win = reuse
        tab = vim.api.nvim_win_get_tabpage(reuse)
        vim.api.nvim_win_set_buf(win, buf)
    else
        local target, dir = rightmost_window(tab), "right"
        if (from or "") ~= "" then
            target, dir = bottom_window(tab, anchor), "below"
        end
        if target == 0 then target = anchor end
        local ok, w = pcall(vim.api.nvim_open_win, buf, false, { split = dir, win = target })
        if not ok then
            vim.api.nvim_buf_delete(buf, { force = true })
            error("cannot open worker split: " .. tostring(w), 0)
        end
        win = w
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
            if vim.api.nvim_buf_is_valid(buf) then
                vim.b[buf].nvimctl_exit = code
                redraw()
            end
        end,
    }
    local function start() return vim.fn.jobstart(argv, opts) end
    local ok, job = pcall(vim.api.nvim_win_call, win, start)
    if not ok or not job or job <= 0 then
        if reuse and vim.api.nvim_win_is_valid(reuse) then vim.api.nvim_win_set_buf(reuse, old) end
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        error("cannot start: " .. table.concat(argv, " "), 0)
    end
    if old then pcall(vim.api.nvim_buf_delete, old, { force = true }) end
    pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 })
    return tostring(buf)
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
    local name, mode, payload = a[1], a[2], a[3] or ""
    local from = (a[4] and a[4] ~= "") and a[4] or nil
    local buf = find(name)
    local job = buf and job_of(buf)
    if not job then
        error("worker '" .. tostring(name) .. "' is not running; start it with: nvimctl spawn " .. tostring(name) .. " -- <harness command>, for example -- claude --model sonnet --permission-mode auto", 0)
    end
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
    local active_busy = turn and turn.phase == "busy" and not turn.finishing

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
    if not active_busy then
        vim.b[buf].nvimctl_turn = new_turn(from)
        redraw()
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
    local limit = tonumber(arg) or 20
    if limit > 0 and #lines > limit then
        local slice = vim.list_slice(lines, #lines - limit + 1)
        table.insert(slice, 1, ("(... showing last %d of %d lines; pass --all for full scrollback)"):format(limit, #lines))
        return table.concat(slice, "\n")
    end
    return table.concat(lines, "\n")
end

function M.stop(a)
    local buf = worker(a[1])
    local job = job_of(buf)
    if job then
        pcall(vim.fn.jobstop, job)
        pcall(vim.fn.jobwait, { job }, 1000)
    end
    if vim.api.nvim_buf_is_valid(buf) then
        vim.b[buf].nvimctl_turn = nil
        vim.b[buf].nvimctl_exit_seen = true
        redraw()
    end
    return "stopped"
end

function M.close(a)
    local buf = worker(a[1])
    local job = job_of(buf)
    if job then
        pcall(vim.fn.jobstop, job)
        pcall(vim.fn.jobwait, { job }, 1000)
    end
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    return "closed"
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

function M.pending(a)
    local me = a[1] or ""
    local names = {}
    for name, b in pairs(named_buffers()) do
        local status = turn_status(b)
        local turn = vim.b[b].nvimctl_turn
        local owner = (turn and turn.from) or ""
        if owner == me and (status == "busy" or status == "done" or (status == "dead" and not vim.b[b].nvimctl_exit_seen)) then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return table.concat(names, "\n")
end

function M.collect(a)
    local bufs = {}
    for i, name in ipairs(a) do
        local b = find(name)
        if not b then return "missing\n" .. tostring(name) end
        bufs[i] = { name = name, b = b }
    end
    local busy = false
    for _, item in ipairs(bufs) do
        local status = turn_status(item.b)
        if status == "done" then
            local text = M.read({ item.name, "20" })
            vim.b[item.b].nvimctl_turn = nil
            redraw()
            return "done\n" .. text
        elseif status == "dead" and (#bufs == 1 or not vim.b[item.b].nvimctl_exit_seen) then
            vim.b[item.b].nvimctl_exit_seen = true
            return "exit\nexit " .. tostring(vim.b[item.b].nvimctl_exit or 1) .. "\n" .. M.read({ item.name, "15" })
        elseif status == "busy" then
            busy = true
        end
    end
    return busy and "busy" or "free"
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
