local M = {}

local function executable(cmd)
    return cmd and cmd[1] and vim.fs.basename(cmd[1])
end

function M.supported(cmd, caps)
    if executable(cmd) ~= "opencode" or cmd[2] ~= "acp" then return false end
    local sessions = caps and caps.sessionCapabilities
    return type(sessions) == "table" and type(sessions.resume) == "table"
end

function M.fork(cmd, cwd, session, prompts, target, done)
    local function api(operation, args, callback)
        local failure = operation == "session.fork" and "could not fork the conversation" or "could not read agent history"
        local argv = { cmd[1], "api", "--standalone", operation, "--param", "sessionID=" .. session }
        vim.list_extend(argv, args)
        local ok = pcall(vim.system, argv, { cwd = cwd, text = true, timeout = 15000 }, vim.schedule_wrap(function(result)
            local decoded, response = pcall(vim.json.decode, result.stdout or "")
            if result.code ~= 0 or not decoded or type(response) ~= "table" or type(response.data) ~= "table" then
                done(nil, failure)
                return
            end
            callback(response.data)
        end))
        if not ok then done(nil, failure) end
    end

    local index, before = 0, nil
    local cursors = {}
    local function list(cursor)
        local args = { "--param", "type=user" }
        vim.list_extend(args, cursor and { "--param", "cursor=" .. cursor } or { "--param", "order=asc" })
        api("session.message.list", args, function(page)
            if not vim.islist(page.data) then
                done(nil, "invalid agent history")
                return
            end
            for _, message in ipairs(page.data) do
                index = index + 1
                if type(message) ~= "table" or message.type ~= "user" or type(message.id) ~= "string"
                    or type(message.text) ~= "string" or prompts[index] ~= message.text then
                    done(nil, "agent history no longer matches this transcript")
                    return
                end
                if index == target then before = message.id end
            end
            local next_cursor = type(page.cursor) == "table" and page.cursor.next
            if type(next_cursor) == "string" and next_cursor ~= "" then
                if cursors[next_cursor] then
                    done(nil, "agent history pagination did not advance")
                else
                    cursors[next_cursor] = true
                    list(next_cursor)
                end
                return
            end
            if not before or index ~= #prompts then
                done(nil, "agent history no longer matches this transcript")
                return
            end
            api("session.fork", { "--data", vim.json.encode({ before = before }) }, function(info)
                local fork = info.fork
                if type(info.id) ~= "string" or info.id == "" or info.id == session or type(fork) ~= "table"
                    or fork.sessionID ~= session
                    or not vim.deep_equal(fork.boundary, { type = "before", messageID = before }) then
                    done(nil, "the agent did not confirm the requested fork boundary")
                    return
                end
                done(info)
            end)
        end)
    end
    list()
end

return M
