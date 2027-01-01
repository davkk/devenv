vim.cmd.detach { bang = true }

vim.g.mapleader = " "
vim.g.maplocalleader = " "

vim.g.loaded_netrwPlugin = 1
vim.g.loaded_netrw = 1
vim.o.laststatus = 1
vim.o.shiftwidth = 4
vim.o.tabstop = 4
vim.o.splitright = true
vim.o.splitbelow = true
vim.o.splitkeep = "topline"
vim.o.expandtab = true
vim.o.smartcase = true
vim.o.ignorecase = true
vim.o.clipboard = "unnamedplus"
vim.o.undofile = true
vim.o.swapfile = false
vim.o.list = true
vim.o.completeopt = "menuone,noinsert,fuzzy"
vim.o.winborder = "solid"
vim.o.pumheight = 10
vim.o.wildmode = "noselect"
vim.o.wildoptions = "pum,tagfile,fuzzy"
vim.o.guicursor = ""
vim.o.diffopt = vim.o.diffopt .. ",algorithm:histogram,linematch:60,hiddenoff,iwhite"
vim.o.grepprg = "rg --vimgrep --smart-case --hidden --glob=!.git"

function FindFunc(cmdarg)
    local find_cmd = ("%s --files"):format(vim.o.grepprg)
    local fnames = vim.fn.systemlist(find_cmd)
    return #cmdarg == 0 and fnames or vim.fn.matchfuzzy(fnames, cmdarg)
end
vim.o.findfunc = "v:lua.FindFunc"

vim.keymap.set("n", "-", "<Plug>(nvim-dir-up)")
vim.keymap.set("n", "<leader>u", function()
    vim.cmd.packadd "nvim.undotree"
    vim.cmd.Undotree()
end)
vim.keymap.set("n", "<leader>t", function()
    vim.system({ "tagsync" }, { text = true }, function(obj)
        if obj.code ~= 0 then
            return vim.schedule(function() vim.notify("tagsync: " .. obj.stderr, vim.log.levels.ERROR) end)
        end
        vim.schedule(function() vim.notify("tagsync: done!", vim.log.levels.INFO) end)
    end)
end)
vim.keymap.set("n", "<leader>gd", function()
    local f = vim.api.nvim_buf_get_name(0)
    if not f or f == "" then return end
    vim.ui.input({ prompt = "diff: ", default = "HEAD" }, function(rev)
        if not rev or rev == "" then return end
        local r = vim.system(
            { "git", "show", rev .. ":./" .. vim.fs.basename(f) },
            { text = true, cwd = vim.fs.dirname(f) }
        )
        r = r:wait()
        if r.code ~= 0 then return vim.notify(r.stderr, vim.log.levels.ERROR) end
        vim.cmd.diffthis()
        vim.cmd "leftabove vnew"
        vim.bo.buftype, vim.bo.bufhidden = "nofile", "wipe"
        vim.bo.filetype = vim.filetype.match { filename = f } or ""
        vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(r.stdout, "\n", { trimempty = true }))
        vim.cmd.diffthis()
        vim.cmd.wincmd "p"
    end)
end)

vim.api.nvim_set_hl(0, "Normal", { bg = "none", ctermbg = "none", update = true })
vim.api.nvim_set_hl(0, "DiffAdd", { fg = "none", ctermfg = "none", update = true })
vim.api.nvim_set_hl(0, "DiffText", { fg = "none", ctermfg = "none", update = true })
vim.api.nvim_set_hl(0, "DiffChange", { fg = "none", ctermfg = "none", update = true })
vim.api.nvim_set_hl(0, "QuickFixLine", { link = "Pmenu" })
require("vim._core.ui2").enable()

vim.pack.add {
    { src = "https://github.com/nvim-treesitter/nvim-treesitter", version = "main" },
    "https://github.com/nvim-treesitter/nvim-treesitter-context",
}
require("nvim-treesitter").install { "lua", "cpp", "python", "go", "zig", "ocaml", "bash", "html" }
vim.api.nvim_create_autocmd("FileType", { callback = function() pcall(vim.treesitter.start) end })

vim.g.coterie = {
    opencode = {
        cmd = { "opencode", "acp" },
        client_meta = { ["opencode/child-session-updates"] = true },
        session_list_filter = function(session)
            local meta = session._meta
            return not (type(meta) == "table" and meta["opencode/child-session"] ~= nil)
        end,
        rewind = function(ctx, finish)
            local function call(op, args, data, cb)
                local argv = { ctx.cmd[1], "api", "--standalone", op, "--param", "sessionID=" .. ctx.session_id }
                vim.list_extend(argv, args or {})
                if data then vim.list_extend(argv, { "--data", vim.json.encode(data) }) end
                vim.system(
                    argv,
                    { cwd = ctx.cwd, text = true, timeout = 15000 },
                    vim.schedule_wrap(function(result)
                        if result.code ~= 0 then
                            local stderr = vim.trim(result.stderr or "")
                            return cb(stderr ~= "" and stderr or "could not update agent history")
                        end
                        local out = vim.trim(result.stdout or "")
                        if out == "" or out == "null" then return cb(nil, nil) end
                        local ok, decoded = pcall(vim.json.decode, out)
                        if not ok or type(decoded) ~= "table" then return cb "invalid agent response" end
                        cb(nil, decoded)
                    end)
                )
            end

            local messages = {}
            local function page(cursor)
                local args = { "--param", "type=user", "--param", "limit=200" }
                if type(cursor) == "string" and cursor ~= "" then
                    vim.list_extend(args, { "--param", "cursor=" .. cursor })
                else
                    vim.list_extend(args, { "--param", "order=asc" })
                end
                call("session.message.list", args, nil, function(err, res)
                    if err then return finish(err) end
                    if type(res) ~= "table" or type(res.data) ~= "table" then return finish "invalid agent response" end
                    vim.list_extend(messages, res.data)
                    local next_cursor = type(res.cursor) == "table" and res.cursor.next or nil
                    if type(next_cursor) == "string" and next_cursor ~= "" then return page(next_cursor) end
                    local boundary, match_err = ctx.match_history(messages)
                    if match_err then return finish(match_err) end
                    call("session.revert.stage", nil, { messageID = boundary, files = false }, function(stage_err)
                        if stage_err then return finish(stage_err) end
                        call("session.revert.commit", nil, nil, function(commit_err)
                            if not commit_err then return finish() end
                            call("session.revert.clear", nil, nil, function() finish(commit_err) end)
                        end)
                    end)
                end)
            end
            page()
        end,
    },
    cursor = {
        cmd = { "agent", "acp" },
        client_meta = { parameterizedModelPicker = true, subagents = vim.empty_dict() },
        subagent_tool_call_id = { "_meta", "cursor", "toolCallId" },
    },
    claude = { "npx", "-y", "@agentclientprotocol/claude-agent-acp" },
    codex = {
        cmd = { "npx", "-y", "@agentclientprotocol/codex-acp" },
        protocol_version = 2,
    },
    pi = { "npx", "-y", "pi-acp@0.0.36" },
}

vim.g.quickfill = {
    url = "http://localhost:8012",
    model = "sweep-next-edit-1.5b.q8_0.v2",
    chunk_lines = 32,
    max_extra_chunks = 6,
    n_suffix = 32,
    n_prefix = 16,
    max_lsp_completion_items = 10,
    fresh_on_trigger_char = false,
}
vim.keymap.set("i", "<C-q>", "<Plug>(quickfill-accept)")
vim.keymap.set("i", "<C-a>", "<Plug>(quickfill-accept-replace)")
vim.keymap.set("i", "<C-l>", "<Plug>(quickfill-accept-word)")
vim.keymap.set("i", "<C-space>", "<Plug>(quickfill-trigger)")
