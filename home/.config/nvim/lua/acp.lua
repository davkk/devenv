local M = {}
local uv = vim.uv or vim.loop

local state = {
    job = nil,
    buf = nil,
    host_win = nil,
    input_start = nil,
    input_end = nil,
    card_mark = nil,
    image_geometry = nil,
    cmd = nil,
    cmd_label = "opencode acp",
    cwd = nil,
    status = "idle",
    session_id = nil,
    session_title = nil,
    agent_info = nil,
    blocks = {},
    messages = {},
    tools = {},
    pending = {},
    next_id = 0,
    prompt_queue = {},
    prompt_in_flight = false,
    render_pending = false,
    stderr = {},
    attachments = {},
    agent_capabilities = nil,
    image_lines = {},
    image_cards = {},
    drawn_images = {},
    preview = nil,
    img_supported = nil,
    pending_rows = {},
    content_count = nil,
    image_refresh_pending = false,
    activity = nil,
    activity_timer = nil,
    activity_frame = 0,
    turn_seq = 0,
    plan_block = nil,
    config_options = {},
    modes = nil,
}

local IMAGE_MIME_ORDER = { "image/png", "image/jpeg", "image/webp", "image/gif" }

local NS_RULE = vim.api.nvim_create_namespace("acp_rule")
local NS_INPUT = vim.api.nvim_create_namespace("acp_input")
local NS_TOOL = vim.api.nvim_create_namespace("acp_tool")
local NS_CARD = vim.api.nvim_create_namespace("acp_card")
local NS_STATUS = vim.api.nvim_create_namespace("acp_status")
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local ensure_buffer
local set_buffer_lines
local submit_prompt
local update_input_decorations
local focus_prompt
local close_preview
local refresh_inline_images
local schedule_inline_refresh

local function json_text(v)
    local ok, s = pcall(vim.json.encode, v)
    if ok then return s end
    return vim.inspect(v)
end

local function stop_activity_timer()
    if state.activity_timer then
        state.activity_timer:stop()
        state.activity_timer:close()
        state.activity_timer = nil
    end
end

local function set_activity(kind)
    if state.activity == kind then return end
    state.activity = kind
    if kind then
        state.activity_frame = 0
        if not state.activity_timer then
            local uv = vim.uv or vim.loop
            state.activity_timer = uv.new_timer()
            state.activity_timer:start(250, 250, vim.schedule_wrap(function()
                if not state.activity then
                    stop_activity_timer()
                    return
                end
                state.activity_frame = state.activity_frame + 1
                M.schedule_render()
            end))
        end
    else
        stop_activity_timer()
    end
    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
end

local function touch_working()
    if state.activity then set_activity("working") end
end

local function format_size(n)
    if n >= 1024 * 1024 then return ("%.1f MB"):format(n / (1024 * 1024)) end
    if n >= 1024 then return ("%.1f KB"):format(n / 1024) end
    return tostring(n) .. " B"
end

local function run_capture(cmd)
    local ok, proc = pcall(vim.system, cmd, { text = false })
    if not ok or not proc then return nil end
    local ok2, res = pcall(function() return proc:wait() end)
    if not ok2 or not res or res.code ~= 0 then return nil end
    return res.stdout
end

local function clipboard_image()
    local types = run_capture({ "wl-paste", "--list-types" })
    if types then
        local available = {}
        for line in tostring(types):gmatch("[^\r\n]+") do
            available[line:match("^%s*(.-)%s*$")] = true
        end
        for _, mime in ipairs(IMAGE_MIME_ORDER) do
            if available[mime] then
                local data = run_capture({ "wl-paste", "--no-newline", "--type", mime })
                if data and #data > 0 then return mime, data end
            end
        end
    end
    local data = run_capture({ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" })
    if data and #data > 0 then return "image/png", data end
    return nil
end

local function png_dimensions(raw)
    if type(raw) ~= "string" or #raw < 24 then return nil end
    if raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
    local function u32(pos)
        local a, b, c, d = raw:byte(pos, pos + 3)
        if not a then return nil end
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    local w, h = u32(17), u32(21)
    if not w or not h or w == 0 or h == 0 then return nil end
    return w, h
end

local function preview_cells(att, max_w, max_h)
    local raw = att.raw or (att.data and vim.base64.decode(att.data))
    if not raw then return nil end
    local w, h = png_dimensions(raw)
    if not w or not h then return nil end
    return max_w, max_h
end

local function agent_preview_cells(att, max_w, max_h)
    local raw = att.raw or (att.data and vim.base64.decode(att.data))
    if not raw then return nil end
    local w, h = png_dimensions(raw)
    if not w or not h then return nil end
    local cw, ch
    if max_h * 2 * (w / h) > max_w then
        cw = max_w
        ch = math.max(1, math.floor(cw * (h / w) / 2 + 0.5))
    else
        ch = max_h
        cw = math.max(1, math.floor(ch * 2 * (w / h) + 0.5))
    end
    ch = math.max(1, math.min(ch, max_h))
    cw = math.max(1, math.min(cw, max_w))
    return cw, ch
end

local thumbnail_raw
local function display_raw(att)
    if att.thumbnail then return thumbnail_raw(att) end
    return att.raw or (att.data and vim.base64.decode(att.data))
end

thumbnail_raw = function(att)
    if att._thumb_raw then return att._thumb_raw end
    local raw = att.raw or (att.data and vim.base64.decode(att.data))
    if not raw then return nil end
    if att.mime == "image/png" and vim.fn.executable("magick") == 1 then
        local ok, res = pcall(function()
            return vim.system({
                "magick", "png:-", "-gravity", "center",
                "-resize", "200x160^", "-extent", "200x160", "png:-",
            }, { stdin = raw, text = false }):wait()
        end)
        if ok and res and res.code == 0 and res.stdout and #res.stdout > 0 then
            att._thumb_raw = res.stdout
            return att._thumb_raw
        end
    end
    att._thumb_raw = raw
    return raw
end

local function card_lines(att, cw, ch)
    local label = (" image · %s "):format(format_size(att.bytes or #(att.raw or "")))
    local label_w = vim.fn.strdisplaywidth(label)
    if label_w > cw then
        label = " image "
        label_w = vim.fn.strdisplaywidth(label)
    end
    if label_w > cw then
        label = ""
        label_w = 0
    end
    local top = "┌" .. label .. string.rep("─", cw - label_w) .. "┐"
    local mid = "│" .. string.rep(" ", cw) .. "│"
    local bot = "└" .. string.rep("─", cw) .. "┘"
    local out = { top }
    for _ = 1, ch do out[#out + 1] = mid end
    out[#out + 1] = bot
    return out
end

local function drop_pending_image(att)
    if att and att._img_id then
        pcall(vim.ui.img.del, att._img_id)
        att._img_id = nil
    end
end

local function reset_inline_images()
    for att in pairs(state.drawn_images or {}) do drop_pending_image(att) end
    state.drawn_images = {}
    state.image_geometry = nil
end

local function clear_pending_images(list)
    for _, att in ipairs(list or {}) do drop_pending_image(att) end
end

local function clear_all_images()
    clear_pending_images(state.attachments)
    for _, block in ipairs(state.blocks or {}) do
        if block.attachments then clear_pending_images(block.attachments) end
        for _, seg in ipairs(block.segments or {}) do
            if seg.type == "image" and seg.att then drop_pending_image(seg.att) end
        end
    end
end

local function pending_row_at_line(line)
    for _, row in ipairs(state.pending_rows or {}) do
        if row.card then
            if line >= row.top and line <= row.top + row.height + 1 then return row end
        elseif line == row.top then
            return row
        end
    end
end

local function pending_attachment_at_line(line)
    local row = pending_row_at_line(line)
    return row and row.att or nil
end

local function card_row_under_cursor(rows)
    local cur = vim.api.nvim_win_get_cursor(0)
    local line = cur[1]
    local cell = vim.fn.virtcol(".") - 1
    for _, row in ipairs(rows or {}) do
        if row.card then
            local x = row.x or 0
            if line >= row.top and line <= row.top + row.height + 1
                and cell >= x and cell <= x + row.width + 1 then
                return row
            end
        elseif line == row.top then
            return row
        end
    end
end

local function composer_top_line()
    return (state.input_start or 0) + 1
end

local function input_lines_end(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    local finish = state.input_end or count
    if finish < (state.input_start or 0) + 1 or finish > count then finish = count end
    return finish
end

local function update_modifiable()
    local buf = state.buf
    if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(win) ~= buf then return end
    local mode = vim.api.nvim_get_mode().mode
    if mode:sub(1, 1) == "i" or mode:sub(1, 1) == "R" then
        vim.bo[buf].modifiable = true
        return
    end
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local finish = input_lines_end(buf)
    vim.bo[buf].modifiable = line >= composer_top_line() and line <= finish
end

local function sync_composer_regions(buf)
    if not buf or not vim.api.nvim_buf_is_valid(buf) or not state.input_start then return end
    local count = vim.api.nvim_buf_line_count(buf)
    local new_end = count
    if state.card_mark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(buf, NS_CARD, state.card_mark, {})
        if pos and pos[1] then new_end = pos[1] end
    end
    if new_end <= state.input_start then
        set_buffer_lines(buf, state.input_start, state.input_start, { "" })
        new_end = state.input_start + 1
    end
    if new_end ~= state.input_end then
        local delta = new_end - (state.input_end or new_end)
        for _, row in ipairs(state.pending_rows or {}) do
            row.top = row.top + delta
            row.line = row.line + delta
        end
        state.input_end = new_end
        if refresh_inline_images then refresh_inline_images() end
    else
        state.input_end = new_end
    end
end

local function remove_attachment(att)
    for i, a in ipairs(state.attachments) do
        if a == att then
            table.remove(state.attachments, i)
            drop_pending_image(att)
            return true
        end
    end
    return false
end

local function clip(text, max_lines, max_chars)
    if not text then return "" end
    local lines = vim.split(text, "\n", { plain = true })
    local clipped = false
    if #lines > max_lines then
        lines = vim.list_slice(lines, 1, max_lines)
        clipped = true
    end
    local s = table.concat(lines, "\n")
    if #s > max_chars then
        s = s:sub(1, max_chars)
        clipped = true
    end
    if clipped then s = s .. "\n... (truncated)" end
    return s
end

local function send_raw(msg)
    if not state.job then return false end
    local ok, encoded = pcall(vim.json.encode, msg)
    if not ok then return false end
    return vim.fn.chansend(state.job, encoded .. "\n") > 0
end

local function request(method, params, on_result)
    state.next_id = state.next_id + 1
    local id = state.next_id
    if on_result then state.pending[id] = on_result end
    send_raw({ jsonrpc = "2.0", id = id, method = method, params = params })
    return id
end

local function notify(method, params)
    send_raw({ jsonrpc = "2.0", method = method, params = params })
end

local function add_system(text)
    local last = state.blocks[#state.blocks]
    if last and last.kind == "system" and last.text == text then return end
    table.insert(state.blocks, { kind = "system", text = text })
    M.schedule_render()
end

local function flatten_config_options(option)
    local out = {}
    for _, item in ipairs(type(option.options) == "table" and option.options or {}) do
        if type(item) == "table" then
            if item.group and type(item.options) == "table" then
                for _, sub in ipairs(item.options) do out[#out + 1] = sub end
            elseif item.value ~= nil then
                out[#out + 1] = item
            end
        end
    end
    return out
end

local function find_config_option(category, id)
    for _, opt in ipairs(state.config_options or {}) do
        if (category and opt.category == category) or (id and opt.id == id) then return opt end
    end
end

local function model_option()
    return find_config_option("model", "model")
end

local function model_label()
    local opt = model_option()
    if not opt then return nil end
    for _, item in ipairs(flatten_config_options(opt)) do
        if item.value == opt.currentValue then return tostring(item.name or item.value) end
    end
    if opt.currentValue ~= nil then return tostring(opt.currentValue) end
    return nil
end

local function chunk_text(content)
    if type(content) ~= "table" then return "" end
    if content.type == "text" then return content.text or "" end
    if content.type == "image" then return "[image]" end
    if content.type == "resource_link" then
        return "[resource " .. tostring(content.name or content.uri or "") .. "]"
    end
    if content.type == "resource" and type(content.resource) == "table" then
        return content.resource.text or ("[resource " .. tostring(content.resource.uri or "") .. "]")
    end
    return ""
end

local function message_text(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return "" end
    if content.type then return chunk_text(content) end
    local parts = {}
    for _, item in ipairs(content) do
        table.insert(parts, chunk_text(item))
    end
    return table.concat(parts, "")
end

local function message_block(role, message_id)
    local id = message_id and tostring(message_id) or ("default:" .. role)
    local key = role .. ":" .. id
    local block = state.messages[key]
    if not block then
        block = { kind = role, text = "", segments = {} }
        state.messages[key] = block
        table.insert(state.blocks, block)
    end
    return block
end

local function make_image_attachment(content)
    if type(content) ~= "table" or content.type ~= "image" or not content.data then return nil end
    local raw = vim.base64.decode(content.data)
    return {
        mime = content.mimeType or "image/png",
        raw = raw,
        data = content.data,
        bytes = #raw,
        thumbnail = false,
    }
end

local function append_agent_content(block, content)
    block.segments = block.segments or {}
    if type(content) == "string" then
        content = { { type = "text", text = content } }
    end
    local items = {}
    if type(content) == "table" then
        if content.type or content.text then
            items = { content }
        else
            items = content
        end
    end
    for _, item in ipairs(items) do
        if type(item) == "table" and item.type == "image" then
            local att = make_image_attachment(item)
            if att then
                block.segments[#block.segments + 1] = { type = "image", att = att }
            end
        else
            local text = chunk_text(item)
            if text ~= "" then
                block.text = block.text .. text
                local last = block.segments[#block.segments]
                if last and last.type == "text" then
                    last.text = last.text .. text
                else
                    block.segments[#block.segments + 1] = { type = "text", text = text }
                end
            end
        end
    end
end

local function apply_tool(update)
    local id = update.toolCallId
    if not id then return end
    local block = state.tools[id]
    if not block then
        block = { kind = "tool", id = id }
        state.tools[id] = block
        table.insert(state.blocks, block)
    end
    for _, key in ipairs({ "title", "name", "status", "rawInput", "rawOutput", "content", "locations" }) do
        local value = update[key]
        if value ~= nil then
            if value == vim.NIL then
                block[key] = nil
            else
                block[key] = value
            end
        end
    end
    if update.kind ~= nil then
        block.tool_kind = update.kind == vim.NIL and nil or update.kind
    end
    M.schedule_render()
end

local function one_line(text, max_chars)
    if text == nil then return "" end
    text = tostring(text):gsub("%s+", " ")
    text = text:match("^%s*(.-)%s*$")
    if #text > max_chars then
        text = text:sub(1, max_chars - 3) .. "..."
    end
    return text
end

local function scalar_text(value)
    if type(value) == "string" or type(value) == "number" then return tostring(value) end
    if type(value) == "table" then
        if #value > 0 then
            local parts = {}
            for _, item in ipairs(value) do
                local text = scalar_text(item)
                if text then table.insert(parts, text) end
            end
            if #parts > 0 then return table.concat(parts, " ") end
        end
    end
    return nil
end

local function first_field(tbl, keys)
    for _, key in ipairs(keys) do
        local text = scalar_text(tbl[key])
        if text and text ~= "" then return text end
    end
    return nil
end

local function tool_detail(block)
    local raw = type(block.rawInput) == "table" and block.rawInput or {}
    local output = type(block.rawOutput) == "table" and block.rawOutput or {}
    local meta = type(output.metadata) == "table" and output.metadata or {}
    local kind = block.tool_kind
    local name = block.name and tostring(block.name):lower() or ""
    local title = block.title and tostring(block.title):lower() or ""
    local detail
    if name == "skill" or kind == "skill" or title:match("^skill[%s:·%-]") then
        local skill_name = first_field(meta, { "name" }) or first_field(raw, { "name", "id", "skill" })
        local skill_id = first_field(raw, { "id" })
        detail = skill_name
        if detail and skill_id and skill_id ~= detail then
            detail = detail .. " (" .. skill_id .. ")"
        elseif not detail then
            detail = skill_id
        end
    elseif name == "subagent" or name == "task" or kind == "think" then
        local agent = first_field(raw, { "agent", "subagent_type", "type" })
        local desc = first_field(raw, { "description", "prompt" })
        if agent and desc then
            detail = agent .. ": " .. desc
        else
            detail = agent or desc
        end
    elseif name == "question" then
        local questions = type(raw.questions) == "table" and raw.questions or {}
        local first = type(questions[1]) == "table" and questions[1] or {}
        detail = first_field(first, { "header", "question" })
    elseif name == "todowrite" or name == "todo" then
        local todos = type(raw.todos) == "table" and raw.todos or {}
        if #todos > 0 then
            detail = #todos .. (#todos == 1 and " todo" or " todos")
        end
    elseif kind == "execute" or kind == "shell" then
        detail = first_field(raw, { "command", "cmd" })
    elseif kind == "read" or kind == "edit" or kind == "write" or kind == "delete" or kind == "move" then
        detail = first_field(raw, { "filePath", "file_path", "filepath", "path" })
        if detail == nil and type(block.locations) == "table" and type(block.locations[1]) == "table" then
            detail = scalar_text(block.locations[1].path)
        end
    elseif kind == "search" then
        local query = first_field(raw, { "query", "pattern" })
        local path = first_field(raw, { "path" })
        if query and path then
            detail = query .. " in " .. path
        else
            detail = query or path
        end
    elseif kind == "fetch" then
        detail = first_field(raw, { "url" })
    end
    if not detail then
        detail = first_field(raw, {
            "id",
            "name",
            "description",
            "title",
            "path",
            "filePath",
            "file_path",
            "filepath",
            "url",
            "query",
            "pattern",
            "command",
            "cmd",
            "action",
            "agent",
        })
    end
    if not detail and type(block.rawInput) == "string" and block.rawInput ~= "" then
        detail = block.rawInput
    end
    if not detail and type(block.rawInput) == "table" and next(block.rawInput) then
        detail = json_text(block.rawInput)
    end
    if type(detail) ~= "string" and type(detail) ~= "number" then return nil end
    detail = one_line(detail, 160)
    if detail == "" or detail == "{}" then return nil end
    return detail
end

local function output_detail(block)
    local kind = block.tool_kind
    local name = block.name and tostring(block.name):lower() or ""
    local title = block.title and tostring(block.title):lower() or ""
    if kind == "read" or name == "read" or title:match("^read[%s:·%-]") then return nil end
    local out = block.rawOutput
    if out == nil then return nil end
    local text
    if type(out) == "string" then
        text = out
    elseif type(out) == "table" then
        text = first_field(out, {
            "output",
            "stdout",
            "text",
            "content",
            "result",
            "message",
            "stderr",
            "aggregated_output",
            "formatted_output",
            "summary",
        })
        if not text then
            local keys = vim.tbl_keys(out)
            if #keys == 1 and (keys[1] == "metadata" or keys[1] == "truncated") then return nil end
            text = json_text(out)
        end
    else
        text = tostring(out)
    end
    text = one_line(text, 240)
    if text == "" or text == "{}" then return nil end
    return text
end

local function tool_line(block)
    local title = one_line(block.title or block.name or block.tool_kind or block.id or "tool", 120)
    local detail = tool_detail(block)
    if detail and title:find(detail, 1, true) then detail = nil end
    local line = title
    if detail then line = line .. " · " .. detail end
    line = line .. " [" .. one_line(block.status or "pending", 40) .. "]"
    line = one_line(line, 260):gsub("%-%-", "- -")
    local out = "<!-- " .. line .. " -->"
    local output = output_detail(block)
    if output then
        out = out .. "\n<!-- output: " .. output:gsub("%-%-", "- -") .. " -->"
    end
    return out
end

local function quote_text(text)
    local lines = vim.split(tostring(text or ""), "\n", { plain = true })
    for i, line in ipairs(lines) do
        lines[i] = line == "" and ">" or ("> " .. line)
    end
    return table.concat(lines, "\n")
end

local function handle_update(params)
    local update = params and params.update
    if type(update) ~= "table" then return end
    local kind = update.sessionUpdate

    if kind == "agent_message_chunk" then
        touch_working()
        local block = message_block("agent", update.messageId)
        append_agent_content(block, update.content)
        M.schedule_render()
    elseif kind == "agent_message" then
        touch_working()
        local block = message_block("agent", update.messageId)
        block.text = ""
        block.segments = {}
        append_agent_content(block, update.content)
        M.schedule_render()
    elseif kind == "plan" then
        touch_working()
        local entries = update.entries or {}
        local lines = {}
        for _, entry in ipairs(entries) do
            local box = entry.status == "completed" and "[x]"
                or (entry.status == "in_progress" and "[~]" or "[ ]")
            lines[#lines + 1] = "- " .. box .. " " .. tostring(entry.content or "")
        end
        if not state.plan_block then
            state.plan_block = { kind = "plan", text = "" }
            table.insert(state.blocks, state.plan_block)
        end
        state.plan_block.text = table.concat(lines, "\n")
        M.schedule_render()
    elseif kind == "tool_call" or kind == "tool_call_update" then
        touch_working()
        apply_tool(update)
    elseif kind == "tool_call_content_chunk" then
        local id = update.toolCallId
        local block = id and state.tools[id]
        if block then
            block.content = block.content or {}
            table.insert(block.content, update.content)
            M.schedule_render()
        end
    elseif kind == "session_info_update" then
        state.session_title = update.title
        M.schedule_render()
    elseif kind == "config_option_update" then
        if type(update.configOptions) == "table" then
            state.config_options = update.configOptions
            M.schedule_render()
        end
    end
end

local function handle_server_request(msg)
    if msg.method == "session/request_permission" then
        local params = msg.params or {}
        if type(params.toolCall) == "table" then apply_tool(params.toolCall) end
        local choice
        for _, option in ipairs(params.options or {}) do
            if option.kind == "allow_once" then
                choice = option.optionId
                break
            end
        end
        if not choice then
            for _, option in ipairs(params.options or {}) do
                if option.kind == "allow_always" then
                    choice = option.optionId
                    break
                end
            end
        end
        if not choice and params.options and params.options[1] then
            choice = params.options[1].optionId
        end
        local outcome = choice and { outcome = "selected", optionId = choice } or { outcome = "cancelled" }
        send_raw({ jsonrpc = "2.0", id = msg.id, result = { outcome = outcome } })
        return
    end
    send_raw({
        jsonrpc = "2.0",
        id = msg.id,
        error = { code = -32601, message = "client does not support " .. tostring(msg.method) },
    })
end

local function handle_line(line)
    local ok, msg = pcall(vim.json.decode, line)
    if not ok or type(msg) ~= "table" then return end
    if msg.method and msg.id ~= nil then
        handle_server_request(msg)
    elseif msg.method then
        if msg.method == "session/update" then
            handle_update(msg.params)
        end
    elseif msg.id ~= nil then
        local callback = state.pending[msg.id]
        state.pending[msg.id] = nil
        if callback then callback(msg.error, msg.result) end
    end
end

local function make_reader(on_line)
    local partial = { "" }
    return function(data)
        if #data == 1 and data[1] == "" then return end
        partial[#partial] = partial[#partial] .. (data[1] or "")
        for i = 2, #data do partial[#partial + 1] = data[i] end
        while #partial > 1 do
            local line = table.remove(partial, 1)
            if line ~= "" then on_line(line) end
        end
    end
end

local function host_window()
    local buf = state.buf
    if not buf or not vim.api.nvim_buf_is_valid(buf) then return nil end
    local wins = vim.fn.win_findbuf(buf)
    if state.host_win and vim.api.nvim_win_is_valid(state.host_win) then
        for _, win in ipairs(wins) do
            if win == state.host_win then return win end
        end
    end
    if wins[1] then
        state.host_win = wins[1]
        return wins[1]
    end
    return nil
end

local function cursor_in_input(win)
    if not state.input_start then return false end
    win = win or vim.api.nvim_get_current_win()
    return vim.api.nvim_win_get_cursor(win)[1] >= composer_top_line()
end

local function clamp_insert_cursor()
    local buf = state.buf
    if not buf or not vim.api.nvim_buf_is_valid(buf) or not state.input_start then return end
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(win) ~= buf then return end
    local cur = vim.api.nvim_win_get_cursor(win)
    local first = composer_top_line()
    if cur[1] < first then
        pcall(vim.api.nvim_win_set_cursor, win, { first, cur[2] })
    end
end

update_input_decorations = function()
    local buf = state.buf
    if not buf or not vim.api.nvim_buf_is_valid(buf) or not state.input_start then return end
    if state.input_start >= vim.api.nvim_buf_line_count(buf) then return end
    pcall(vim.api.nvim_buf_clear_namespace, buf, NS_INPUT, 0, -1)
    local lines = vim.api.nvim_buf_get_lines(buf, state.input_start, input_lines_end(buf), false)
    local chunks = {}
    if #lines == 1 and lines[1] == "" then
        table.insert(chunks, { "Message…", "AcpHint" })
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, NS_INPUT, state.input_start, 0, {
        virt_text = chunks,
        virt_text_pos = "inline",
        priority = 200,
    })
end

set_buffer_lines = function(buf, first, last, lines)
    local was = vim.bo[buf].modifiable
    if not was then vim.bo[buf].modifiable = true end
    local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first, last, false, lines)
    if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modifiable = was end
    if not ok then error(err) end
end

submit_prompt = function()
    local buf = state.buf
    if not buf or not vim.api.nvim_buf_is_valid(buf) or not state.input_start then return end
    local finish = input_lines_end(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, state.input_start, finish, false)
    local text = table.concat(lines, "\n"):gsub("%s+$", "")
    if not text:match("%S") and #state.attachments == 0 then return end
    local attachments = state.attachments
    if not M.ask(text, attachments) then return end
    clear_pending_images(attachments)
    state.attachments = {}
    set_buffer_lines(buf, state.input_start, finish, { "" })
    state.input_end = state.input_start + 1
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        pcall(vim.api.nvim_win_set_cursor, win, { state.input_start + 1, 0 })
    end
    update_input_decorations()
    M.schedule_render()
end

ensure_buffer = function()
    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then return state.buf end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    vim.bo[buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, buf, "acp://" .. state.cmd_label)
    local opts = { buffer = buf, nowait = true, silent = true }
    vim.keymap.set("n", "<CR>", function()
        if cursor_in_input() then
            submit_prompt()
        else
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "n", false)
        end
    end, vim.tbl_extend("force", opts, { desc = "acp: send message" }))
    vim.keymap.set("i", "<CR>", function() submit_prompt() end, vim.tbl_extend("force", opts, { desc = "acp: send message" }))
    vim.keymap.set({ "n", "i" }, "<C-v>", function() M.paste_image() end, vim.tbl_extend("force", opts, { desc = "acp: paste clipboard image" }))
    vim.keymap.set("n", "K", function() M.preview_under_cursor() end, vim.tbl_extend("force", opts, { desc = "acp: preview image" }))
    vim.keymap.set("n", "x", function()
        local row = card_row_under_cursor(state.pending_rows)
        if row then
            remove_attachment(row.att)
            update_input_decorations()
            M.schedule_render()
        else
            vim.api.nvim_feedkeys("x", "n", false)
        end
    end, vim.tbl_extend("force", opts, { desc = "acp: remove image under cursor" }))
    vim.keymap.set("n", "dd", function()
        local row = card_row_under_cursor(state.pending_rows)
        if row then
            remove_attachment(row.att)
            update_input_decorations()
            M.schedule_render()
        else
            vim.api.nvim_feedkeys("dd", "n", false)
        end
    end, vim.tbl_extend("force", opts, { desc = "acp: remove image under cursor" }))
    vim.keymap.set({ "n", "i" }, "<C-c>", function()
        if state.prompt_in_flight then M.cancel() end
        if vim.fn.mode(1):match("^[iR]") then vim.cmd("stopinsert") end
    end, vim.tbl_extend("force", opts, { desc = "acp: interrupt turn" }))
    local function input_cursor()
        if not state.input_start then return nil end
        local cur = vim.api.nvim_win_get_cursor(0)
        if cur[1] < state.input_start + 1 then return nil end
        if cur[1] > input_lines_end(buf) then return nil end
        return cur
    end
    local function composer_cursor()
        if not state.input_start then return nil end
        local cur = vim.api.nvim_win_get_cursor(0)
        if cur[1] < composer_top_line() then return nil end
        return cur
    end
    local function get_line(row)
        return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    end
    local function set_cursor(line, col)
        pcall(vim.api.nvim_win_set_cursor, 0, { line, col })
    end
    local function enter_insert(key)
        local cur = input_cursor()
        if not cur then
            focus_prompt()
            return
        end
        local line = get_line(cur[1] - 1)
        if key == "i" then
            set_cursor(cur[1], cur[2])
            vim.bo[buf].modifiable = true
            vim.cmd("startinsert")
        elseif key == "a" then
            if cur[2] + 1 < #line then
                set_cursor(cur[1], cur[2] + 1)
                vim.bo[buf].modifiable = true
                vim.cmd("startinsert")
            else
                set_cursor(cur[1], math.max(0, #line - 1))
                vim.bo[buf].modifiable = true
                vim.cmd("startinsert!")
            end
        elseif key == "I" then
            local pos = line:find("%S")
            set_cursor(cur[1], pos and (pos - 1) or 0)
            vim.bo[buf].modifiable = true
            vim.cmd("startinsert")
        elseif key == "A" then
            set_cursor(cur[1], math.max(0, #line - 1))
            vim.bo[buf].modifiable = true
            vim.cmd("startinsert!")
        end
    end
    for _, key in ipairs({ "i", "a", "I", "A" }) do
        vim.keymap.set("n", key, function() enter_insert(key) end, vim.tbl_extend("force", opts, { desc = "acp: edit input" }))
    end
    local function delete_text(row1, col1, row2, col2)
        local was = vim.bo[buf].modifiable
        if not was then vim.bo[buf].modifiable = true end
        local ok, err = pcall(vim.api.nvim_buf_set_text, buf, row1, col1, row2, col2, {})
        if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modifiable = was end
        if not ok then error(err) end
    end
    local function prev_char_start(line, col)
        if col <= 0 then return 0 end
        local i = col - 1
        while i > 0 do
            local b = line:byte(i + 1)
            if not b or b < 0x80 or b >= 0xC0 then break end
            i = i - 1
        end
        return i
    end
    local function next_char_end(line, col)
        local i = col + 2
        while i <= #line do
            local b = line:byte(i)
            if not b or b < 0x80 or b >= 0xC0 then break end
            i = i + 1
        end
        return i - 1
    end
    local function backspace()
        local row_here = card_row_under_cursor(state.pending_rows)
        if row_here then
            remove_attachment(row_here.att)
            update_input_decorations()
            M.schedule_render()
            return
        end
        local cur = input_cursor()
        if not cur then return end
        local row = cur[1] - 1
        local col = cur[2]
        if col > 0 then
            local start = prev_char_start(get_line(row), col)
            delete_text(row, start, row, col)
            set_cursor(cur[1], start)
        elseif cur[1] == state.input_start + 1 and #state.attachments > 0 then
            local removed = table.remove(state.attachments)
            drop_pending_image(removed)
            update_input_decorations()
            M.schedule_render()
        elseif cur[1] > state.input_start + 1 then
            local prev_row = row - 1
            local prev = get_line(prev_row)
            delete_text(prev_row, #prev, row, 0)
            set_cursor(cur[1] - 1, #prev)
        end
    end
    for _, key in ipairs({ "<BS>", "<C-H>" }) do
        vim.keymap.set("i", key, backspace, vim.tbl_extend("force", opts, { desc = "acp: delete before cursor in input" }))
    end
    vim.keymap.set("i", "<C-W>", function()
        local cur = input_cursor()
        if not cur or cur[2] == 0 then return end
        local before = get_line(cur[1] - 1):sub(1, cur[2])
        local keep = vim.fn.substitute(before, [[\s*\k\+\s*$]], "", "")
        if keep == before then keep = (before:gsub("%s+$", "")) end
        if #keep < #before then
            delete_text(cur[1] - 1, #keep, cur[1] - 1, cur[2])
            set_cursor(cur[1], #keep)
        end
    end, vim.tbl_extend("force", opts, { desc = "acp: delete word in input" }))
    vim.keymap.set("i", "<C-U>", function()
        local cur = input_cursor()
        if not cur or cur[2] == 0 then return end
        delete_text(cur[1] - 1, 0, cur[1] - 1, cur[2])
        set_cursor(cur[1], 0)
    end, vim.tbl_extend("force", opts, { desc = "acp: clear input line" }))
    vim.keymap.set("i", "<Del>", function()
        local cur = input_cursor()
        if not cur then return end
        local row = cur[1] - 1
        local line = get_line(row)
        if cur[2] < #line then
            delete_text(row, cur[2], row, next_char_end(line, cur[2]))
        elseif cur[1] < vim.api.nvim_buf_line_count(buf) then
            delete_text(row, #line, row + 1, 0)
        end
    end, vim.tbl_extend("force", opts, { desc = "acp: delete after cursor in input" }))
    vim.keymap.set("i", "<Up>", function()
        local cur = composer_cursor()
        if not cur or cur[1] <= composer_top_line() then return end
        local target = cur[1] - 1
        set_cursor(target, pending_attachment_at_line(target) and 0 or math.min(cur[2], #get_line(target - 1)))
    end, vim.tbl_extend("force", opts, { desc = "acp: move within composer" }))
    vim.keymap.set("i", "<Down>", function()
        local cur = composer_cursor()
        if not cur or cur[1] >= vim.api.nvim_buf_line_count(buf) then return end
        local target = cur[1] + 1
        set_cursor(target, pending_attachment_at_line(target) and 0 or math.min(cur[2], #get_line(target - 1)))
    end, vim.tbl_extend("force", opts, { desc = "acp: move within composer" }))
    for _, key in ipairs({ "<PageUp>", "<PageDown>" }) do
        vim.keymap.set("i", key, function() end, vim.tbl_extend("force", opts, { desc = "acp: keep input below transcript" }))
    end
    state.buf = buf
    state.input_start = 0
    state.input_end = 1
    return buf
end

focus_prompt = function()
    local buf = ensure_buffer()
    local win = host_window()
    if not win then
        if vim.api.nvim_get_current_buf() == buf then
            win = vim.api.nvim_get_current_win()
        else
            return
        end
    end
    vim.api.nvim_set_current_win(win)
    local line_count = vim.api.nvim_buf_line_count(buf)
    local first = (state.input_start or 0) + 1
    local last = input_lines_end(buf)
    local target = math.max(first, math.min(last, line_count))
    local text = vim.api.nvim_buf_get_lines(buf, target - 1, target, false)[1] or ""
    vim.api.nvim_win_set_cursor(win, { target, #text })
    if vim.fn.mode() ~= "i" then
        vim.bo[buf].modifiable = true
        vim.cmd("startinsert!")
    end
end

local function show_buffer()
    local buf = ensure_buffer()
    local wins = vim.fn.win_findbuf(buf)
    if wins[1] then
        state.host_win = wins[1]
        vim.wo[wins[1]].wrap = true
        return wins[1]
    end
    if #vim.api.nvim_list_uis() == 0 then return nil end
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.wo[win].wrap = true
    state.host_win = win
    return win
end

local function rule_width()
    local win = host_window()
    if win then
        local ok, info = pcall(vim.fn.getwininfo, win)
        if ok and info and info[1] then
            return math.max(1, (info[1].width or 0) - (info[1].textoff or 0))
        end
        return math.max(1, vim.api.nvim_win_get_width(win))
    end
    return 40
end

refresh_inline_images = function()
    local rows = {}
    for _, row in ipairs(state.pending_rows or {}) do
        if row.card then rows[#rows + 1] = row end
    end
    for _, row in ipairs(state.image_cards or {}) do
        rows[#rows + 1] = row
    end
    local active = {}
    for _, row in ipairs(rows) do active[row.att] = row end
    for att in pairs(state.drawn_images or {}) do
        if not active[att] then drop_pending_image(att) end
    end
    state.drawn_images = active
    if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
        for _, row in ipairs(rows) do drop_pending_image(row.att) end
        return
    end
    local win = nil
    for _, w in ipairs(vim.fn.win_findbuf(state.buf)) do
        if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_tabpage(w) == vim.api.nvim_get_current_tabpage() then
            win = w
            break
        end
    end
    if not win then
        for _, row in ipairs(rows) do drop_pending_image(row.att) end
        return
    end
    local w0, wlast = vim.api.nvim_win_call(win, function() return vim.fn.line("w0"), vim.fn.line("w$") end)
    local info = vim.fn.getwininfo(win)[1] or {}
    local avail = math.max(1, (info.width or vim.api.nvim_win_get_width(win)) - (info.textoff or 0))
    local wpos = vim.api.nvim_win_get_position(win)
    local geom = table.concat({
        win,
        info.width or 0,
        info.height or vim.api.nvim_win_get_height(win),
        info.textoff or 0,
        wpos[1] or 0,
        wpos[2] or 0,
        vim.o.columns,
        vim.o.lines,
    }, ":")
    if state.image_geometry ~= geom then
        for att in pairs(state.drawn_images or {}) do drop_pending_image(att) end
        state.drawn_images = active
        state.image_geometry = geom
    end
    local retry = false
    for _, row in ipairs(rows) do
        local att = row.att
        local raw = display_raw(att)
        local sp = nil
        local ch = row.height
        local cw = row.width or 0
        local in_view = raw and row.line >= w0 and row.line <= wlast
        if in_view then
            local pos = vim.fn.screenpos(win, row.line, 1)
            if pos and pos.row and pos.row > 0 then
                sp = { row = pos.row, col = pos.col + (row.x or 0) + 1 }
                ch = math.min(ch, wlast - row.line + 1)
            else
                retry = true
            end
        end
        if not in_view then
            drop_pending_image(att)
        elseif sp and ch >= 1 and cw >= 1 then
            cw = math.min(cw, math.max(1, avail - 2))
            local opts = {
                row = sp.row,
                col = sp.col,
                width = cw,
                height = ch,
                zindex = -1,
            }
            if att._img_id then
                local ok = pcall(vim.ui.img.set, att._img_id, opts)
                if not ok then drop_pending_image(att) end
            else
                local ok, id = pcall(vim.ui.img.set, raw, opts)
                if ok then att._img_id = id end
            end
        end
    end
    if retry then schedule_inline_refresh() end
end

schedule_inline_refresh = function()
    if state.image_refresh_pending then return end
    state.image_refresh_pending = true
    vim.defer_fn(function()
        state.image_refresh_pending = false
        refresh_inline_images()
    end, 30)
end

local function layout_card_group(cards, max_total_w, gap)
    local rows = {}
    local row = nil
    local x = 0
    for _, card in ipairs(cards) do
        local outer = card.cw + 2
        if not row or (x > 0 and x + gap + outer > max_total_w) then
            if row then rows[#rows + 1] = row end
            row = { cards = {} }
            x = 0
        end
        card.x = x
        row.cards[#row.cards + 1] = card
        x = x + outer + gap
    end
    if row then rows[#rows + 1] = row end
    local lines = {}
    local entries = {}
    local offset = 0
    for ri, r in ipairs(rows) do
        local row_h = 0
        for _, c in ipairs(r.cards) do
            c.lines = card_lines(c.att, c.cw, c.ch)
            if c.ch > row_h then row_h = c.ch end
        end
        for idx = 0, row_h + 1 do
            local segs = {}
            for _, c in ipairs(r.cards) do
                if idx <= c.ch + 1 then
                    segs[#segs + 1] = c.lines[idx + 1]
                else
                    segs[#segs + 1] = string.rep(" ", c.cw + 2)
                end
            end
            lines[#lines + 1] = table.concat(segs, string.rep(" ", gap))
        end
        for _, c in ipairs(r.cards) do
            entries[#entries + 1] = {
                att = c.att,
                width = c.cw,
                height = c.ch,
                offset = offset,
                x = c.x,
            }
        end
        offset = offset + row_h + 2
    end
    return table.concat(lines, "\n"), entries
end

local function separator_parts(width)
    local activity = state.activity
    if not activity then return string.rep("─", width), nil end
    local label = activity == "thinking" and "thinking" or "working"
    local dots = ({ "   ", ".  ", ".. ", "...", " ..", "  ." })[(state.activity_frame % 6) + 1]
    local text = " " .. label .. dots .. " "
    if #text + 2 > width then text = " " .. label .. " " end
    if #text + 2 > width then return string.rep("─", width), nil end
    local left = math.floor((width - #text) / 2)
    local right = width - left - #text
    local line = string.rep("─", left) .. text .. string.rep("─", right)
    return line, { start_byte = left * 3, end_byte = left * 3 + #text }
end

local function render_lines()
    local parts = {}
    local card_parts = {}
    local max_total_w = math.max(8, math.min(72, rule_width() - 2))
    local max_card_w, max_card_h = 5, 2
    local agent_card_w = math.max(5, math.min(28, max_total_w - 2))
    local agent_card_h = 10
    local status = state.status
    table.insert(parts, ("# ACP · %s · %s"):format(state.cmd_label, status))
    local meta = {}
    if state.session_id then table.insert(meta, "session: " .. state.session_id) end
    if state.agent_info then
        local info = state.agent_info
        local name = info.name or "agent"
        if info.version then name = name .. " " .. info.version end
        table.insert(meta, name)
    end
    if state.session_title then table.insert(meta, "title: " .. tostring(state.session_title)) end
    local model = model_label()
    if model then table.insert(meta, "model: " .. model) end
    if #meta > 0 then table.insert(parts, table.concat(meta, " · ")) end

    local prev_tool = false
    for _, block in ipairs(state.blocks) do
        if block.kind == "user" then
            local text = block.text or ""
            local cards = {}
            local fallback = {}
            for _, att in ipairs(block.attachments or {}) do
                local cw, ch = preview_cells(att, max_card_w, max_card_h)
                if cw and ch then
                    cards[#cards + 1] = { att = att, cw = cw, ch = ch }
                else
                    table.insert(fallback, "[Image]")
                end
            end
            if #fallback > 0 then
                text = (text ~= "" and (text .. "\n") or "") .. table.concat(fallback, "\n")
            end
            local text_part = nil
            if text ~= "" or #fallback > 0 or #cards == 0 then
                text_part = quote_text(clip(text, 200, 20000))
            end
            local card_text, entries = nil, nil
            if #cards > 0 then
                card_text, entries = layout_card_group(cards, max_total_w, 0)
            end
            local combined = text_part or ""
            local offset_shift = 0
            if card_text then
                if text_part then
                    offset_shift = select(2, text_part:gsub("\n", "")) + 1
                    combined = text_part .. "\n" .. card_text
                else
                    combined = card_text
                end
            end
            if combined ~= "" then
                table.insert(parts, combined)
                if entries then
                    for _, c in ipairs(entries) do c.offset = c.offset + offset_shift end
                    card_parts[#parts] = { cards = entries }
                end
            end
            prev_tool = false
        elseif block.kind == "agent" then
            local rendered = false
            local pending_cards = {}
            local function flush_cards()
                if #pending_cards == 0 then return end
                local card_text, entries = layout_card_group(pending_cards, max_total_w, 0)
                table.insert(parts, card_text)
                card_parts[#parts] = { cards = entries }
                pending_cards = {}
                rendered = true
            end
            for _, seg in ipairs(block.segments or {}) do
                if seg.type == "image" then
                    local cw, ch = agent_preview_cells(seg.att, agent_card_w, agent_card_h)
                    if cw and ch then
                        pending_cards[#pending_cards + 1] = { att = seg.att, cw = cw, ch = ch }
                    else
                        flush_cards()
                        table.insert(parts, "[Image]")
                        rendered = true
                    end
                elseif seg.text and seg.text ~= "" then
                    flush_cards()
                    table.insert(parts, seg.text)
                    rendered = true
                end
            end
            flush_cards()
            if not rendered then
                table.insert(parts, block.text ~= "" and block.text or "…")
            end
            prev_tool = false
        elseif block.kind == "plan" then
            if block.text ~= "" then
                table.insert(parts, block.text)
            end
            prev_tool = false
        elseif block.kind == "system" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            text = text:gsub("%-%-", "- -")
            table.insert(parts, "<!-- " .. text .. " -->")
            prev_tool = false
        elseif block.kind == "tool" then
            local line = tool_line(block)
            if prev_tool then
                parts[#parts] = parts[#parts] .. "\n" .. line
            else
                table.insert(parts, line)
            end
            prev_tool = true
        end
    end
    local lines = vim.split(table.concat(parts, "\n\n"), "\n", { plain = true })
    local content_count = #lines
    local image_cards = {}
    local line_no = 1
    for i, part in ipairs(parts) do
        local n = select(2, part:gsub("\n", "")) + 1
        if card_parts[i] then
            for _, c in ipairs(card_parts[i].cards) do
                local top = line_no + c.offset
                image_cards[#image_cards + 1] = {
                    att = c.att,
                    width = c.width,
                    height = c.height,
                    top = top,
                    line = top + 1,
                    x = c.x or 0,
                    card = true,
                }
            end
        end
        line_no = line_no + n + 1
    end
    table.insert(lines, "")
    local rule_line, rule_label = separator_parts(rule_width())
    table.insert(lines, rule_line)
    local pending_lines = {}
    local pending_entries = {}
    local pending_cards = {}
    local pending_fallback = {}
    for _, att in ipairs(state.attachments or {}) do
        local cw, ch = preview_cells(att, max_card_w, max_card_h)
        if cw and ch then
            pending_cards[#pending_cards + 1] = { att = att, cw = cw, ch = ch }
        else
            pending_fallback[#pending_fallback + 1] = att
        end
    end
    if #pending_cards > 0 then
        local card_text, entries = layout_card_group(pending_cards, max_total_w, 0)
        for _, line in ipairs(vim.split(card_text, "\n", { plain = true })) do
            table.insert(pending_lines, line)
        end
        for _, c in ipairs(entries) do
            pending_entries[#pending_entries + 1] = {
                att = c.att,
                width = c.width,
                height = c.height,
                offset = c.offset,
                x = c.x or 0,
                card = true,
            }
        end
    end
    for _, att in ipairs(pending_fallback) do
        pending_lines[#pending_lines + 1] = "[Image]"
        pending_entries[#pending_entries + 1] = {
            att = att,
            width = 0,
            height = 0,
            offset = #pending_lines - 1,
            x = 0,
            card = false,
        }
    end
    return lines, content_count, image_cards, pending_lines, pending_entries, rule_label
end

function M.render()
    if close_preview then close_preview() end
    local buf = ensure_buffer()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local old_count = vim.api.nvim_buf_line_count(buf)
    local old_input_start = state.input_start
    if not old_input_start or old_input_start < 0 or old_input_start > old_count - 1 then
        old_input_start = math.max(0, old_count - 1)
        state.input_start = old_input_start
    end
    local old_input_end = old_count
    if state.card_mark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(buf, NS_CARD, state.card_mark, {})
        if pos and pos[1] then old_input_end = pos[1] end
    end
    if old_input_end < old_input_start + 1 or old_input_end > old_count then
        old_input_end = old_count
    end
    local prev_input_end = state.input_end or old_input_end
    local card_delta = old_input_end - prev_input_end
    local old_pending_rows = state.pending_rows or {}
    local function old_pending_row_at_line(line)
        local rel = line - card_delta
        for _, row in ipairs(old_pending_rows) do
            if row.card then
                if rel >= row.top and rel <= row.top + row.height + 1 then return row end
            elseif rel == row.top then
                return row
            end
        end
    end
    local n_input = old_input_end - old_input_start
    if n_input < 1 then n_input = 1 end

    local lines, content_count, image_cards, pending_lines, pending_entries, rule_label = render_lines()
    state.image_cards = image_cards
    local old_content = state.content_count or math.max(0, old_input_start - 2)
    state.content_count = content_count
    local wins = vim.fn.win_findbuf(buf)
    local cursors = {}
    local follow = true
    for _, win in ipairs(wins) do
        local cur = vim.api.nvim_win_get_cursor(win)
        local in_input = cur[1] >= old_input_start + 1 and cur[1] <= old_input_end
        local att_row = not in_input and old_pending_row_at_line(cur[1]) or nil
        cursors[win] = {
            line = cur[1],
            col = cur[2],
            in_input = in_input,
            rel = cur[1] - (old_input_start + 1),
            att = att_row and att_row.att or nil,
            att_offset = att_row and (cur[1] - card_delta - att_row.top) or 0,
        }
        if not in_input and not att_row and cur[1] < old_content then follow = false end
    end

    set_buffer_lines(buf, 0, old_input_start, lines)
    local new_input_start = #lines
    local new_input_end = new_input_start + n_input
    state.input_start = new_input_start
    state.input_end = new_input_end
    set_buffer_lines(buf, new_input_end, -1, pending_lines)
    local pending_rows = {}
    for _, entry in ipairs(pending_entries) do
        local top = new_input_end + entry.offset + 1
        pending_rows[#pending_rows + 1] = {
            att = entry.att,
            top = top,
            line = top + (entry.card and 1 or 0),
            width = entry.width,
            height = entry.height,
            x = entry.x or 0,
            card = entry.card,
        }
    end
    state.pending_rows = pending_rows
    pcall(vim.api.nvim_buf_del_extmark, buf, NS_CARD, state.card_mark or -1)
    state.card_mark = nil
    if #pending_lines > 0 then
        local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, NS_CARD, new_input_end, 0, {})
        if ok then state.card_mark = id end
    end
    local new_count = vim.api.nvim_buf_line_count(buf)
    for _, win in ipairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            local info = cursors[win]
            local target_att = nil
            if info.att then
                for _, row in ipairs(pending_rows) do
                    if row.att == info.att then
                        target_att = row
                        break
                    end
                end
            end
            local target_line, target_col
            if info.att then
                if target_att then
                    local max_offset = target_att.height + (target_att.card and 1 or 0)
                    target_line = target_att.top + math.min(info.att_offset, max_offset)
                else
                    target_line = math.max(new_input_start + 1, math.min(info.line, new_count))
                end
                target_col = info.col
            elseif info.in_input then
                target_line = new_input_start + 1 + info.rel
                target_line = math.max(new_input_start + 1, math.min(target_line, new_input_end))
                target_col = info.col
            elseif follow then
                target_line = math.min(content_count, new_count)
                target_col = 0
            end
            if target_line then
                local text = vim.api.nvim_buf_get_lines(buf, target_line - 1, target_line, false)[1] or ""
                pcall(vim.api.nvim_win_set_cursor, win, { target_line, math.min(target_col or 0, #text) })
            end
        end
    end
    pcall(vim.api.nvim_buf_clear_namespace, buf, NS_RULE, 0, -1)
    if #lines > 0 then
        local rule_idx = #lines - 1
        pcall(vim.api.nvim_buf_set_extmark, buf, NS_RULE, rule_idx, 0, { line_hl_group = "AcpRule" })
        if rule_label then
            pcall(vim.api.nvim_buf_set_extmark, buf, NS_RULE, rule_idx, rule_label.start_byte, {
                end_col = rule_label.end_byte,
                hl_group = "AcpActivity",
                priority = 250,
            })
        end
    end
    pcall(vim.api.nvim_buf_clear_namespace, buf, NS_TOOL, 0, -1)
    for i, line in ipairs(lines) do
        if line:match("^<!%-%-") and line:match("%-%->$") then
            pcall(vim.api.nvim_buf_set_extmark, buf, NS_TOOL, i - 1, 0, {
                end_col = #line,
                hl_group = "Comment",
                priority = 200,
            })
        end
    end
    update_input_decorations()
    refresh_inline_images()
    schedule_inline_refresh()
    update_modifiable()
end

function M.schedule_render()
    if state.render_pending then return end
    state.render_pending = true
    vim.defer_fn(function()
        state.render_pending = false
        M.render()
    end, 30)
end

close_preview = function()
    local p = state.preview
    if not p then return end
    state.preview = nil
    if p.img_id then pcall(vim.ui.img.del, p.img_id) end
    local cur = vim.api.nvim_get_current_win()
    if p.win and vim.api.nvim_win_is_valid(p.win) then
        pcall(vim.api.nvim_win_close, p.win, true)
    end
    if p.buf and vim.api.nvim_buf_is_valid(p.buf) then
        pcall(vim.api.nvim_buf_delete, p.buf, { force = true })
    end
    if cur == p.win and p.source_win and vim.api.nvim_win_is_valid(p.source_win) then
        pcall(vim.api.nvim_set_current_win, p.source_win)
    end
end

function M.preview_under_cursor()
    if state.preview then
        close_preview()
        return true
    end
    local row = card_row_under_cursor(state.pending_rows) or card_row_under_cursor(state.image_cards)
    if not row then return false end
    local att = row.att
    if att.mime ~= "image/png" then
        add_system("image preview supports PNG only (" .. tostring(att.mime) .. ")")
        return false
    end
    if state.img_supported == nil then
        local ok, supported = pcall(vim.ui.img._supported, { timeout = 500 })
        state.img_supported = ok and supported or false
    end
    if not state.img_supported then
        add_system("terminal does not support image preview")
        return false
    end
    local raw = att.raw or vim.base64.decode(att.data)
    local w, h = png_dimensions(raw)
    if not w or not h then
        add_system("image preview: invalid PNG")
        return false
    end
    local max_w, max_h = 60, 16
    local cw, ch
    if max_h * 2 * (w / h) > max_w then
        cw = max_w
        ch = math.max(1, math.floor(cw * (h / w) / 2 + 0.5))
    else
        ch = max_h
        cw = math.max(1, math.floor(ch * 2 * (w / h) + 0.5))
    end
    ch = math.max(1, math.min(ch, max_h))
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    local rows = {}
    for i = 1, ch do rows[i] = "" end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, rows)
    local total_w, total_h = cw + 2, ch + 2
    local src_win = vim.api.nvim_get_current_win()
    local wpos = vim.api.nvim_win_get_position(src_win)
    local cursor_row0 = wpos[1] + vim.fn.winline() - 1
    local cursor_col0 = wpos[2] + vim.fn.wincol() - 1
    local row = cursor_row0 - total_h
    if row < 0 then row = cursor_row0 + 1 end
    row = math.max(0, math.min(row, math.max(0, vim.o.lines - total_h)))
    local col = math.max(0, math.min(cursor_col0, math.max(0, vim.o.columns - total_w)))
    local win = vim.api.nvim_open_win(buf, false, {
        relative = "editor",
        row = row,
        col = col,
        width = cw,
        height = ch,
        border = "single",
        title = " image ",
        style = "minimal",
        zindex = 60,
    })
    local sp = vim.fn.screenpos(win, 1, 1)
    local img_row, img_col
    if sp and sp.row and sp.row > 0 then
        img_row, img_col = sp.row, sp.col
    else
        img_row, img_col = row + 2, col + 2
    end
    local ok, img_id = pcall(vim.ui.img.set, raw, {
        row = img_row,
        col = img_col,
        width = cw,
        height = ch,
        zindex = 50,
    })
    if not ok then
        pcall(vim.api.nvim_win_close, win, true)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        add_system("image preview failed: " .. tostring(img_id))
        return false
    end
    state.preview = {
        win = win,
        buf = buf,
        img_id = img_id,
        source_win = src_win,
    }
    local popts = { buffer = buf, nowait = true, silent = true }
    vim.keymap.set("n", "q", function() close_preview() end, popts)
    vim.keymap.set("n", "<Esc>", function() close_preview() end, popts)
    vim.keymap.set("n", "K", function() close_preview() end, popts)
    return true
end

local function flush_prompts()
    if state.status ~= "ready" or state.prompt_in_flight then return end
    if #state.prompt_queue == 0 then return end
    local item = table.remove(state.prompt_queue, 1)
    local text = type(item) == "table" and item.text or item
    local attachments = type(item) == "table" and item.attachments or nil
    state.prompt_in_flight = true
    state.status = "busy"
    state.turn_seq = state.turn_seq + 1
    state.messages = {}
    state.tools = {}
    state.plan_block = nil
    set_activity("thinking")
    table.insert(state.blocks, { kind = "user", text = text, attachments = attachments })
    M.schedule_render()
    local prompt = {}
    if text ~= "" then table.insert(prompt, { type = "text", text = text }) end
    for _, att in ipairs(attachments or {}) do
        table.insert(prompt, { type = "image", mimeType = att.mime, data = att.data })
    end
    request("session/prompt", {
        sessionId = state.session_id,
        prompt = prompt,
    }, function(err, result)
        state.prompt_in_flight = false
        state.status = "ready"
        set_activity(nil)
        if err then
            add_system("prompt error: " .. json_text(err))
        elseif result and result.stopReason and result.stopReason ~= "end_turn" then
            add_system("turn ended: " .. tostring(result.stopReason))
        end
        M.schedule_render()
        flush_prompts()
    end)
end

function M.start(opts)
    opts = opts or {}
    if state.job then return true end
    local cmd = opts.cmd or vim.g.acp_cmd or { "opencode", "acp" }
    if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
    state.cmd = cmd
    state.cmd_label = table.concat(cmd, " ")
    state.cwd = opts.cwd or vim.fn.getcwd()
    state.status = "starting"
    set_activity(nil)
    state.turn_seq = 0
    state.plan_block = nil
    state.session_id = nil
    state.session_title = nil
    state.agent_info = nil
    state.agent_capabilities = nil
    clear_all_images()
    state.config_options = {}
    state.modes = nil
    state.attachments = {}
    state.pending_rows = {}
    state.image_cards = {}
    state.drawn_images = {}
    state.content_count = nil
    state.blocks = {}
    state.messages = {}
    state.tools = {}
    state.pending = {}
    state.next_id = 0
    state.prompt_queue = {}
    state.prompt_in_flight = false
    state.stderr = {}

    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        pcall(vim.api.nvim_buf_set_name, state.buf, "acp://" .. state.cmd_label)
        set_buffer_lines(state.buf, 0, -1, { "" })
        state.input_start = 0
        state.input_end = 1
        state.card_mark = nil
        pcall(vim.api.nvim_buf_clear_namespace, state.buf, NS_RULE, 0, -1)
        pcall(vim.api.nvim_buf_clear_namespace, state.buf, NS_INPUT, 0, -1)
        pcall(vim.api.nvim_buf_clear_namespace, state.buf, NS_TOOL, 0, -1)
        pcall(vim.api.nvim_buf_clear_namespace, state.buf, NS_CARD, 0, -1)
        pcall(vim.api.nvim_buf_clear_namespace, state.buf, NS_STATUS, 0, -1)
    end
    if opts.show ~= false then
        if show_buffer() then
            M.render()
            if opts.focus then focus_prompt() end
        end
    end
    M.schedule_render()

    local on_line = make_reader(handle_line)
    local on_err = make_reader(function(line)
        table.insert(state.stderr, line)
        if #state.stderr > 100 then table.remove(state.stderr, 1) end
    end)
    local job = vim.fn.jobstart(cmd, {
        cwd = state.cwd,
        stdout_buffered = false,
        stderr_buffered = false,
        on_stdout = function(_, data) on_line(data) end,
        on_stderr = function(_, data) on_err(data) end,
        on_exit = function(jid, code)
            if state.job ~= jid then return end
            state.job = nil
            state.status = "dead"
            set_activity(nil)
            state.prompt_in_flight = false
            state.pending = {}
            if code ~= 0 then
                local detail = #state.stderr > 0 and (": " .. table.concat(state.stderr, "\n")) or ""
                add_system("agent exited with code " .. tostring(code) .. detail)
            end
            M.schedule_render()
        end,
    })
    if job <= 0 then
        state.status = "error"
        add_system("cannot start: " .. state.cmd_label)
        return false
    end
    state.job = job

    request("initialize", {
        protocolVersion = 1,
        clientCapabilities = vim.empty_dict(),
        clientInfo = { name = "nvim-acp", version = "0.1" },
    }, function(err, result)
        if err then
            state.status = "error"
            add_system("initialize error: " .. json_text(err))
            return
        end
        state.agent_info = result and result.agentInfo or nil
        state.agent_capabilities = result and result.agentCapabilities or nil
        request("session/new", {
            cwd = state.cwd,
            mcpServers = {},
        }, function(err2, result2)
            if err2 then
                state.status = "error"
                add_system("session/new error: " .. json_text(err2))
                return
            end
            state.session_id = result2 and result2.sessionId
            state.config_options = (result2 and result2.configOptions) or {}
            state.modes = result2 and result2.modes or nil
            state.status = "ready"
            M.schedule_render()
            flush_prompts()
        end)
    end)
    return true
end

function M.attach_image_data(mime, data)
    if not mime or not data or data == "" then
        add_system("empty image")
        return false
    end
    local caps = state.agent_capabilities
    if caps and not (caps.promptCapabilities and caps.promptCapabilities.image) then
        add_system("agent does not support image prompts")
        return false
    end
    table.insert(state.attachments, {
        mime = mime,
        raw = data,
        data = vim.base64.encode(data),
        bytes = #data,
        thumbnail = true,
    })
    update_input_decorations()
    M.schedule_render()
    return true
end

function M.paste_image()
    local mime, data = clipboard_image()
    if not mime then
        add_system("no image in clipboard")
        return false
    end
    return M.attach_image_data(mime, data)
end

function M.clear_attachments()
    clear_pending_images(state.attachments)
    state.attachments = {}
    update_input_decorations()
    M.schedule_render()
    return true
end

function M.attach_image_file(path)
    if not path or path == "" then return M.paste_image() end
    local ext = tostring(path):lower():match("%.([^./]+)$")
    local mimes = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", webp = "image/webp", gif = "image/gif" }
    local mime = ext and mimes[ext]
    if not mime then
        add_system("unsupported image type: " .. tostring(path))
        return false
    end
    local f = io.open(path, "rb")
    if not f then
        add_system("cannot read image: " .. tostring(path))
        return false
    end
    local data = f:read("*a") or ""
    f:close()
    return M.attach_image_data(mime, data)
end

function M.set_config_option(config_id, value)
    if not state.job or not state.session_id then
        add_system("no active session")
        return false
    end
    request("session/set_config_option", {
        sessionId = state.session_id,
        configId = config_id,
        value = value,
    }, function(err, result)
        if err then
            add_system("set_config_option error: " .. json_text(err))
            return
        end
        if result and type(result.configOptions) == "table" then
            state.config_options = result.configOptions
        end
        M.schedule_render()
    end)
    return true
end

function M.set_model(model)
    local opt = model_option()
    if not opt then
        add_system("agent does not advertise a model option")
        return false
    end
    local choices = flatten_config_options(opt)
    if not model or model == "" then
        vim.ui.select(choices, {
            prompt = "Model",
            format_item = function(item)
                local name = tostring(item.name or item.value)
                if item.description and item.description ~= "" then
                    name = name .. " — " .. tostring(item.description)
                end
                if item.value == opt.currentValue then name = name .. " (current)" end
                return name
            end,
        }, function(item)
            if item then M.set_config_option(opt.id, item.value) end
        end)
        return true
    end
    for _, item in ipairs(choices) do
        if item.value == model or item.name == model then
            return M.set_config_option(opt.id, item.value)
        end
    end
    add_system("unknown model: " .. tostring(model) .. " (use :AcpModel to pick)")
    return false
end

function M.ask(text, attachments)
    local has_images = attachments and #attachments > 0
    if (not text or text == "") and not has_images then return false end
    text = text or ""
    if not state.job and not M.start() then return false end
    table.insert(state.prompt_queue, { text = text, attachments = attachments })
    flush_prompts()
    return true
end

function M.prompt(text)
    return M.ask(text)
end

function M.cancel()
    if state.job and state.session_id then
        notify("session/cancel", { sessionId = state.session_id })
    end
end

function M.stop()
    local job = state.job
    state.job = nil
    if job then pcall(vim.fn.jobstop, job) end
    state.status = "dead"
    set_activity(nil)
    state.pending = {}
    state.prompt_in_flight = false
    M.schedule_render()
end

function M.buffer()
    return state.buf
end

function M.info()
    return {
        status = state.status,
        session_id = state.session_id,
        agent = state.agent_info,
        busy = state.prompt_in_flight,
        buf = state.buf,
    }
end

function M.setup()
    local group = vim.api.nvim_create_augroup("acp", { clear = true })
    vim.api.nvim_set_hl(0, "AcpRule", { link = "NonText", default = true })
    vim.api.nvim_set_hl(0, "AcpHint", { link = "Comment", default = true })
    vim.api.nvim_set_hl(0, "AcpAttachment", { link = "Title", default = true })
    vim.api.nvim_set_hl(0, "AcpActivity", { link = "Comment", default = true })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = group,
        callback = function()
            reset_inline_images()
            if host_window() then
                M.schedule_render()
                schedule_inline_refresh()
            end
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        callback = function(ev)
            if state.host_win == tonumber(ev.match) then state.host_win = nil end
        end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
        group = group,
        callback = function(ev)
            if state.buf == ev.buf then
                stop_activity_timer()
                state.activity = nil
                state.buf = nil
                state.host_win = nil
                state.input_start = nil
                state.input_end = nil
                state.card_mark = nil
            end
        end,
    })
    vim.api.nvim_create_autocmd("InsertEnter", {
        group = group,
        callback = function()
            local buf = vim.api.nvim_get_current_buf()
            if buf == state.buf then vim.bo[buf].modifiable = true end
        end,
    })
    vim.api.nvim_create_autocmd("InsertLeave", {
        group = group,
        callback = function()
            local buf = vim.api.nvim_get_current_buf()
            if buf == state.buf then update_modifiable() end
        end,
    })
    vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinEnter" }, {
        group = group,
        callback = function()
            if vim.api.nvim_get_current_buf() == state.buf then update_modifiable() end
        end,
    })
    vim.api.nvim_create_autocmd("CursorMovedI", {
        group = group,
        callback = function()
            if vim.api.nvim_get_current_buf() == state.buf then clamp_insert_cursor() end
        end,
    })
    vim.api.nvim_create_autocmd("InsertCharPre", {
        group = group,
        callback = function()
            if vim.api.nvim_get_current_buf() ~= state.buf or not state.input_start then return end
            local win = vim.api.nvim_get_current_win()
            local cur = vim.api.nvim_win_get_cursor(win)
            local last = input_lines_end(state.buf)
            if cur[1] < state.input_start + 1 or cur[1] > last then
                local text = vim.api.nvim_buf_get_lines(state.buf, last - 1, last, false)[1] or ""
                vim.api.nvim_win_set_cursor(win, { last, #text })
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
        group = group,
        callback = function()
            if vim.api.nvim_get_current_buf() == state.buf then
                sync_composer_regions(state.buf)
                update_input_decorations()
            end
        end,
    })
    vim.api.nvim_create_autocmd("CursorMoved", {
        group = group,
        callback = function()
            if vim.api.nvim_get_current_buf() == state.buf then
                update_modifiable()
                if state.preview then close_preview() end
                if #(state.pending_rows or {}) > 0 or #(state.image_cards or {}) > 0 then
                    refresh_inline_images()
                end
            end
        end,
    })
    vim.api.nvim_create_autocmd("WinScrolled", {
        group = group,
        callback = function()
            if #(state.pending_rows or {}) > 0 or #(state.image_cards or {}) > 0 then
                refresh_inline_images()
            end
        end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
        group = group,
        callback = function(ev)
            if state.preview and (ev.buf == state.buf or ev.buf == state.preview.buf) then close_preview() end
            if ev.buf == state.buf then
                clear_all_images()
                state.pending_rows = {}
                state.image_cards = {}
                state.drawn_images = {}
            end
        end,
    })
    vim.api.nvim_create_user_command("AcpStart", function(args)
        local cmd = args.args ~= "" and vim.fn.split(args.args) or nil
        M.start({ cmd = cmd, focus = true })
    end, { nargs = "*" })
    vim.api.nvim_create_user_command("AcpAsk", function(args)
        M.ask(args.args)
    end, { nargs = "+" })
    vim.api.nvim_create_user_command("AcpPasteImage", function(args)
        if args.args ~= "" then
            M.attach_image_file(vim.fn.expand(args.args))
        else
            M.paste_image()
        end
    end, { nargs = "?" })
    vim.api.nvim_create_user_command("AcpClearImages", function()
        M.clear_attachments()
    end, {})
    vim.api.nvim_create_user_command("AcpPreviewImage", function()
        M.preview_under_cursor()
    end, {})
    vim.api.nvim_create_user_command("AcpModel", function(args)
        M.set_model(args.args ~= "" and args.args or nil)
    end, {
        nargs = "?",
        complete = function(arglead)
            local opt = model_option()
            if not opt then return {} end
            local out = {}
            for _, item in ipairs(flatten_config_options(opt)) do
                local value = tostring(item.value or "")
                if value:sub(1, #arglead) == arglead then out[#out + 1] = value end
            end
            return out
        end,
    })

    vim.api.nvim_create_user_command("AcpCancel", function()
        M.cancel()
    end, {})
    vim.api.nvim_create_user_command("AcpStop", function()
        M.stop()
    end, {})
end

return M
