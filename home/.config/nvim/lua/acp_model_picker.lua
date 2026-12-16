local M = {}
local ns = vim.api.nvim_create_namespace("acp_model_picker")

function M.match(choices, query)
    if query == "" then return choices end
    local entries = vim.tbl_map(function(choice)
        local id = tostring(choice.value)
        local name = tostring(choice.name or id)
        return { choice = choice, text = name == id and id or (name .. " " .. id) }
    end, choices)
    return vim.tbl_map(function(entry) return entry.choice end, vim.fn.matchfuzzy(entries, query, { key = "text" }))
end

function M.open(choices, opts, on_choice)
    local api = vim.api
    local width = math.max(1, math.min(80, vim.o.columns - 4))
    local rows = math.max(1, math.min(#choices, 10, vim.o.lines - vim.o.cmdheight - 5))
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    local win = api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = rows + 1,
        row = math.max(0, math.floor((vim.o.lines - rows - 3) / 3)),
        col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
        style = "minimal",
        border = "rounded",
        title = " " .. opts.prompt .. " ",
        footer = " ↑/↓ move · Enter select · Esc cancel ",
    })
    vim.wo[win].wrap = false
    vim.wo[win].scrolloff = 0

    local query, matches, selected, first
    local function refresh(step)
        local input = api.nvim_buf_get_lines(buf, 0, -1, false)
        local text = vim.trim(table.concat(input, " "))
        if text ~= query then
            query, matches, selected, first = text, M.match(choices, text), 1, 1
        end
        if step and #matches > 0 then selected = (selected - 1 + step) % #matches + 1 end
        first = math.min(math.max(first, selected - rows + 1), selected)

        local lines = {}
        for i = first, math.min(first + rows - 1, #matches) do
            local label = opts.format_item(matches[i]):gsub("%s+", " ")
            local prefix = i == selected and "› " or "  "
            lines[#lines + 1] = { { prefix .. label, i == selected and "PmenuSel" or "NormalFloat" } }
        end
        if #lines == 0 then lines[1] = { { "  No matching models", "Comment" } } end
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        api.nvim_buf_set_extmark(buf, ns, #input - 1, 0, { virt_lines = lines })
    end

    local function close()
        vim.cmd.stopinsert()
        api.nvim_win_close(win, true)
    end
    local function map(lhs, rhs)
        vim.keymap.set({ "n", "i" }, lhs, rhs, { buffer = buf, nowait = true })
    end
    for _, key in ipairs({ "<Down>", "<C-n>" }) do map(key, function() refresh(1) end) end
    for _, key in ipairs({ "<Up>", "<C-p>" }) do map(key, function() refresh(-1) end) end
    map("<Esc>", close)
    map("<C-c>", close)
    map("<CR>", function()
        refresh()
        local choice = matches[selected]
        if not choice then return end
        close()
        on_choice(choice)
    end)
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
        buffer = buf,
        callback = function() refresh() end,
    })
    api.nvim_create_autocmd("BufLeave", {
        buffer = buf,
        once = true,
        callback = function()
            vim.schedule(function()
                if api.nvim_win_is_valid(win) then api.nvim_win_close(win, true) end
            end)
        end,
    })

    refresh()
    vim.cmd.startinsert()
end

return M
