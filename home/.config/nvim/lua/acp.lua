local clipboard_image = require("acp_clipboard").read
local rewind = require("acp_rewind")
local model_picker = require("acp_model_picker")

local function normalize_cwd(path)
    if not path or path == "" then return vim.fn.getcwd() end
    local abs = vim.fn.fnamemodify(path, ":p")
    if #abs > 1 then abs = abs:gsub("/+$", "") end
    return abs
end

local function new_session(on_wipe, on_sessions)
    local M = {}
    local uv = vim.uv or vim.loop

    local state = {
        job = nil,
        buf = nil,
        host_win = nil,
        composer_mark = nil,
        card_mark = nil,
        image_geometry = nil,
        cmd = nil,
        cwd = nil,
        status = "idle",
        session_id = nil,
        session_title = nil,
        agent_info = nil,
        blocks = {},
        tools = {},
        pending = {},
        next_id = 0,
        prompt_queue = {},
        queue_rows = {},
        queue_start = nil,
        queue_edit = nil,
        undo_floor = 0,
        render_undo = {},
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
        transcript = {},
        user_rows = {},
        tool_rows = {},
        edit_target = nil,
        rewind_pending = nil,
        image_refresh_pending = false,
        activity = nil,
        activity_timer = nil,
        activity_frame = 0,
        turn_seq = 0,
        plan_block = nil,
        config_options = {},
        slash_items = {},
        config_seq = 0,
        modes = nil,
        loading = false,
    }

    local NS_RULE = vim.api.nvim_create_namespace("acp_rule")
    local NS_INPUT = vim.api.nvim_create_namespace("acp_input")
    local NS_QUEUE = vim.api.nvim_create_namespace("acp_queue")
    local NS_USER = vim.api.nvim_create_namespace("acp_user")
    local NS_REGION = vim.api.nvim_create_namespace("acp_region")
    local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

    local ensure_buffer
    local submit_prompt
    local update_input_decorations
    local focus_prompt
    local close_preview
    local refresh_inline_images
    local schedule_inline_refresh
    local setup_buffer_events
    local sync_rule
    local flush_prompts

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
                state.activity_timer:start(120, 120, vim.schedule_wrap(function()
                    if not state.activity then
                        stop_activity_timer()
                        return
                    end
                    state.activity_frame = state.activity_frame + 1
                    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
                end))
            end
        else
            stop_activity_timer()
        end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
    end

    local function touch_working()
        if state.activity and not state.loading then set_activity("working") end
    end

    local function format_size(n)
        if n >= 1024 * 1024 then return ("%.1f MB"):format(n / (1024 * 1024)) end
        if n >= 1024 then return ("%.1f KB"):format(n / 1024) end
        return tostring(n) .. " B"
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

    local function cover_png(raw, tw, th)
        local w, h = png_dimensions(raw)
        if not w or not h then return nil end
        local wider = w * th > h * tw
        local crop_w = wider and math.max(1, math.min(w, math.floor(h * tw / th + 0.5))) or w
        local crop_h = wider and h or math.max(1, math.min(h, math.floor(w * th / tw + 0.5)))
        if crop_w == w and crop_h == h and w <= tw and h <= th then
            return raw
        end
        local im = vim.fn.executable("magick") == 1 and "magick"
            or (vim.fn.executable("convert") == 1 and "convert")
        if im then
            local size = ("%dx%d"):format(tw, th)
            local ok, res = pcall(function()
                return vim.system({
                    im, "png:-", "-gravity", "center",
                    "-resize", size .. "^", "-extent", size, "png:-",
                }, { stdin = raw, text = false }):wait()
            end)
            if ok and res and res.code == 0 and res.stdout and png_dimensions(res.stdout) then
                return res.stdout
            end
        end
        if vim.fn.executable("sips") == 1 then
            local tmp_in = vim.fn.tempname() .. ".png"
            local tmp_out = vim.fn.tempname() .. ".png"
            local ok, out = pcall(function()
                local f = assert(io.open(tmp_in, "wb"))
                f:write(raw)
                f:close()
                local function run(argv)
                    local res = vim.system(argv, { text = false }):wait()
                    return res and res.code == 0
                end
                local done
                if crop_w > tw or crop_h > th then
                    local flag = wider and "--resampleHeight" or "--resampleWidth"
                    local val = tostring(wider and th or tw)
                    done = run({ "sips", flag, val, tmp_in, "--out", tmp_out })
                        and run({ "sips", "-c", tostring(th), tostring(tw), tmp_out })
                else
                    done = run({ "sips", "-c", tostring(crop_h), tostring(crop_w), tmp_in, "--out", tmp_out })
                end
                if not done then return nil end
                local rf = assert(io.open(tmp_out, "rb"))
                local data = rf:read("*a")
                rf:close()
                return data
            end)
            pcall(os.remove, tmp_in)
            pcall(os.remove, tmp_out)
            if ok and type(out) == "string" and png_dimensions(out) then
                return out
            end
        end
        if vim.fn.executable("ffmpeg") == 1 then
            local ok, res = pcall(function()
                return vim.system({
                    "ffmpeg", "-v", "error", "-f", "png_pipe", "-i", "pipe:0",
                    "-vf", ("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d"):format(tw, th, tw, th),
                    "-f", "image2pipe", "-vcodec", "png", "pipe:1",
                }, { stdin = raw, text = false }):wait()
            end)
            if ok and res and res.code == 0 and res.stdout and png_dimensions(res.stdout) then
                return res.stdout
            end
        end
        return nil
    end

    local thumbnail_raw
    local function display_raw(att, cw, ch)
        if att.thumbnail then return thumbnail_raw(att, cw, ch) end
        return att.raw or (att.data and vim.base64.decode(att.data))
    end

    thumbnail_raw = function(att, cw, ch)
        local tw = math.max(1, cw or 5) * 40
        local th = math.max(1, ch or 2) * 80
        local key = tw .. "x" .. th
        att._thumbs = att._thumbs or {}
        if att._thumbs[key] then return att._thumbs[key] end
        local raw = att.raw or (att.data and vim.base64.decode(att.data))
        if not raw then return nil end
        local thumb = att.mime == "image/png" and cover_png(raw, tw, th) or nil
        att._thumbs[key] = thumb or raw
        return att._thumbs[key]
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
            att._img_key = nil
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

    local function card_row_under_cursor(rows, base)
        local cur = vim.api.nvim_win_get_cursor(0)
        local line = cur[1]
        local cell = vim.fn.virtcol(".") - 1
        for _, row in ipairs(rows or {}) do
            local top = base and base + row.offset + 1 or row.top
            if row.card then
                local x = row.x or 0
                if line >= top and line <= top + row.height + 1
                    and cell >= x and cell <= x + row.width + 1 then
                    return row
                end
            elseif line == top then
                return row
            end
        end
    end

    local function mark_composer(buf, row)
        state.composer_mark = vim.api.nvim_buf_set_extmark(buf, NS_REGION, row, 0, {
            id = state.composer_mark,
            right_gravity = false,
        })
    end

    local function draft_range(buf)
        local count = vim.api.nvim_buf_line_count(buf)
        local composer = vim.api.nvim_buf_get_extmark_by_id(buf, NS_REGION, state.composer_mark, {})
        local cards = state.card_mark and vim.api.nvim_buf_get_extmark_by_id(buf, NS_REGION, state.card_mark, {})
        local finish = cards and cards[1] or count
        -- Joining across the separator leaves the joined line in the transcript.
        local start = math.min(composer[1] + (composer[2] > 0 and 1 or 0), finish)
        return start, finish
    end

    local function set_lines(buf, first, last, lines)
        local modifiable = vim.bo[buf].modifiable
        if not modifiable then vim.bo[buf].modifiable = true end
        local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first, last, false, lines)
        if not modifiable then vim.bo[buf].modifiable = false end
        if not ok then error(err) end
    end

    local function draft_has_cursor(buf)
        local start, finish = draft_range(buf)
        local row = vim.api.nvim_win_get_cursor(0)[1]
        return row > start and row <= finish
    end

    local function sync_editability(buf)
        if vim.api.nvim_get_current_buf() == buf then
            vim.bo[buf].modifiable = not state.rewind_pending and draft_has_cursor(buf)
        end
    end

    local function ensure_draft(buf)
        local start, finish = draft_range(buf)
        if start == finish then
            set_lines(buf, start, start, { "" })
            mark_composer(buf, start)
            finish = start + 1
        end
        return start, finish
    end

    local function pending_card_under_cursor()
        local _, finish = draft_range(state.buf)
        return card_row_under_cursor(state.pending_rows, finish)
    end

    local function remove_attachment(att)
        if state.rewind_pending then return false end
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

    local function option_id(opt)
        return opt and (opt.id or opt.configId)
    end

    local function option_choices(opt)
        if not opt then return {} end
        if opt.type == "boolean" then
            return {
                { value = false, name = "off" },
                { value = true, name = "on" },
            }
        end
        return flatten_config_options(opt)
    end

    local function find_config_option(category, ids)
        local options = state.config_options or {}
        if category then
            for _, opt in ipairs(options) do
                if opt.category == category then return opt end
            end
        end
        if type(ids) == "string" then ids = { ids } end
        for _, id in ipairs(ids or {}) do
            for _, opt in ipairs(options) do
                if option_id(opt) == id then return opt end
            end
        end
    end

    local function option_label(opt)
        if not opt then return nil end
        for _, item in ipairs(option_choices(opt)) do
            if item.value == opt.currentValue then return tostring(item.name or item.value) end
        end
        if opt.currentValue ~= nil then return tostring(opt.currentValue) end
        return nil
    end

    local function model_option()
        return find_config_option("model", "model")
    end

    local function reasoning_option()
        local thinking_toggle
        for _, opt in ipairs(state.config_options or {}) do
            if opt.category == "thought_level" then
                if option_id(opt) ~= "thinking" then return opt end
                thinking_toggle = opt
            end
        end
        return thinking_toggle or find_config_option(nil, {
            "thought_level",
            "effort",
            "reasoning",
            "reasoning_effort",
            "variant",
        })
    end

    local function reasoning_label()
        return option_label(reasoning_option())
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

    local function message_block(role, message_id, new_message)
        local block = state.blocks[#state.blocks]
        if new_message or not block or block.kind ~= role or block.message_id ~= message_id
            or (block.closed and (message_id == nil or message_id == vim.NIL)) then
            block = { kind = role, message_id = message_id, text = "", segments = {} }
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

    local function content_items(content)
        if type(content) == "string" then
            return { { type = "text", text = content } }
        end
        if type(content) == "table" then
            if content.type or content.text then return { content } end
            return content
        end
        return {}
    end

    local function append_user_content(block, content)
        for _, item in ipairs(content_items(content)) do
            if type(item) == "table" and item.type == "image" then
                local att = make_image_attachment(item)
                if att then
                    att.thumbnail = true
                    block.attachments = block.attachments or {}
                    block.attachments[#block.attachments + 1] = att
                end
            else
                local text = chunk_text(item)
                if text ~= "" then block.text = block.text .. text end
            end
        end
    end

    local function append_agent_content(block, content)
        block.segments = block.segments or {}
        for _, item in ipairs(content_items(content)) do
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

    local function slash_completion_items(commands)
        local items = {}
        for _, command in ipairs(type(commands) == "table" and commands or {}) do
            if type(command) == "table" and (command.type == nil or command.type == "command")
                and type(command.name) == "string" and command.name:match("^[^/%s%c]+$") then
                local description = type(command.description) == "string" and command.description or ""
                local hint = type(command.input) == "table" and type(command.input.hint) == "string"
                    and command.input.hint or ""
                items[#items + 1] = {
                    word = "/" .. command.name,
                    menu = one_line(hint ~= "" and hint or description, 80),
                    info = description,
                }
            end
        end
        return items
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

    local function shell_tool_name(block)
        local name = tostring(block.name or ""):lower()
        local kind = block.tool_kind
        if name == "bash" or kind == "bash" then return "Bash" end
        if name == "shell" or kind == "shell" or kind == "execute" then return "Shell" end
    end

    local function set_cwd(path)
        state.cwd = normalize_cwd(path)
        state.root = vim.fs.root(state.cwd, ".git") or state.cwd
        state.root_prefix = vim.pesc(state.root:gsub("/$", "") .. "/")
    end

    local function display_path(path)
        if not path or not state.root or not (path:match("^/") or path:match("^%a:[/\\]")) then return path end
        return vim.fs.relpath(state.root, path) or path
    end

    local function display_title(title)
        if type(title) ~= "string" or not state.root_prefix then return title end
        -- An agent may put the path in prose rather than in a location field.
        return (title:gsub("()(" .. state.root_prefix .. "[^%s`\"']*)", function(pos, path)
            if pos == 1 or title:sub(pos - 1, pos - 1):match("[%s`\"'(%[=]") then return display_path(path) end
        end))
    end

    local function tool_detail(block, shell)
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
        elseif shell then
            detail = first_field(raw, { "command", "cmd" })
        elseif kind == "read" or kind == "edit" or kind == "write" or kind == "delete" or kind == "move" then
            detail = first_field(raw, { "filePath", "file_path", "filepath", "path" })
            if detail == nil and type(block.locations) == "table" and type(block.locations[1]) == "table" then
                detail = scalar_text(block.locations[1].path)
            end
            if not detail then
                for _, item in ipairs(type(block.content) == "table" and block.content or {}) do
                    if type(item) == "table" and item.type == "diff" and type(item.path) == "string" then
                        detail = item.path
                        break
                    end
                end
            end
            detail = display_path(detail)
        elseif kind == "search" then
            local query = first_field(raw, { "query", "pattern" })
            local path = display_path(first_field(raw, { "path" }))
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
            detail = display_title(detail)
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

    local diff_cache = setmetatable({}, { __mode = "k" })
    local function tool_diff(content)
        if type(content) ~= "table" or content.type ~= "diff" then return nil end
        if diff_cache[content] ~= nil then return diff_cache[content] or nil end
        local path, new = content.path, content.newText
        local added = content.oldText == nil or content.oldText == vim.NIL
        local old = added and "" or content.oldText
        diff_cache[content] = false
        if type(path) ~= "string" or type(old) ~= "string" or type(new) ~= "string" then return nil end
        local entry = { plus = 0, minus = 0 }
        if added or old ~= new then
            local diff = (vim.text and vim.text.diff) or vim.diff
            local ok, hunks = pcall(diff, old, new, { result_type = "unified", ctxlen = 3 })
            if not ok then return nil end
            for sign in hunks:gmatch("\n([+-])") do
                if sign == "+" then entry.plus = entry.plus + 1 else entry.minus = entry.minus + 1 end
            end
            path = display_path(path)
            if path:find("[%c]") then path = vim.json.encode(path) end
            entry.patch = "--- " .. (added and "/dev/null" or path) .. "\n+++ " .. path .. "\n" .. hunks
        end
        diff_cache[content] = entry
        return entry
    end

    local function tool_patch(block)
        local patches = {}
        for _, content in ipairs(type(block.content) == "table" and block.content or {}) do
            local entry = tool_diff(content)
            if entry and entry.patch then patches[#patches + 1] = entry.patch end
        end
        if #patches == 0 then return nil end
        return (table.concat(patches):gsub("\n$", ""))
    end

    local function tool_line(block)
        local shell = shell_tool_name(block)
        local title = one_line(display_title(block.title or shell or block.name or block.tool_kind or block.id or "tool"), 120)
        local lower = title:lower()
        if shell and not (lower:match("^shell%f[%W]") or lower:match("^bash%f[%W]")) then
            title = shell .. " · " .. title
        end
        local detail = tool_detail(block, shell)
        if detail and title:find(detail, 1, true) then detail = nil end
        local line = title
        if detail then line = line .. " · " .. detail end
        local plus, minus = nil, 0
        for _, content in ipairs(type(block.content) == "table" and block.content or {}) do
            local entry = tool_diff(content)
            if entry then plus, minus = (plus or 0) + entry.plus, minus + entry.minus end
        end
        local suffix = (plus and (" +%d -%d"):format(plus, minus) or "")
            .. " [" .. one_line(block.status or "pending", 40) .. "]"
        line = (one_line(line, 260 - #suffix) .. suffix):gsub("%-%-", "- -")
        return "<!-- " .. line .. " -->"
    end

    local function tool_at_cursor()
        return state.tool_rows[vim.api.nvim_win_get_cursor(0)[1]]
    end

    local function notification_body(text)
        if not text then return end
        text = text:gsub("^%s*<timestamp>[^<]*</timestamp>%s*", "", 1)
        local body, tail = text:match("^%s*<system_notification>(.-)</system_notification>(.*)$")
        if not body then return end
        tail = vim.trim(tail)
        local follow_up = "<user_query>Briefly inform the user about the task result"
            .. " and perform any follow-up actions (if needed).</user_query>"
        if tail ~= "" and tail ~= follow_up then return end
        return body
    end

    local function system_notification(block)
        if block.kind ~= "user" or block.local_prompt or #(block.attachments or {}) > 0 then return end
        local body = notification_body(block.text)
        if not body then return end
        local task = body:match("^%s*The following task has finished%.[^<]*<task>(.-)</task>%s*$")
        local fields = {}
        for line in vim.gsplit(task or "", "\n", { plain = true }) do
            local key, value = line:match("^([%w_]+):[ \t]*(.-)%s*$")
            if key then fields[key] = value end
        end
        if not fields.kind or not fields.kind:match("^[%w_%-]+$")
            or not fields.status or not fields.status:match("^[%w_%-]+$") then
            local summary = one_line(body, 180)
            return summary == "" and "System notification" or "System notification · " .. summary
        end
        local title = one_line(fields.title, 160)
        local label = ("Background %s finished (%s)"):format(fields.kind, fields.status)
        return title ~= "" and label .. " · " .. title or label
    end

    local function handle_update(params)
        local update = params and params.update
        if type(update) ~= "table" then return end
        if params.sessionId ~= state.session_id then return end
        local kind = update.sessionUpdate

        if kind == "user_message_chunk" then
            local last = state.blocks[#state.blocks]
            local anonymous = not update.messageId or update.messageId == vim.NIL
            local new_message = anonymous and last and last.kind == "user"
                and (system_notification(last) or notification_body(message_text(update.content)))
            if new_message or not last or last.kind ~= "user" or last.message_id ~= update.messageId then
                state.plan_block = nil
            end
            local block = message_block("user", update.messageId, new_message)
            append_user_content(block, update.content)
            M.schedule_render()
        elseif kind == "user_message" then
            state.plan_block = nil
            local block = message_block("user", update.messageId, not update.messageId or update.messageId == vim.NIL)
            block.text = ""
            block.attachments = nil
            append_user_content(block, update.content)
            M.schedule_render()
        elseif kind == "agent_message_chunk" then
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
        elseif kind == "agent_thought_chunk" then
            local tail = state.blocks[#state.blocks]
            if tail and tail.kind == "agent" then tail.closed = true end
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
        elseif kind == "available_commands_update" then
            if type(update.availableCommands) == "table" then
                state.slash_items = slash_completion_items(update.availableCommands)
            end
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

    update_input_decorations = function()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
        vim.api.nvim_buf_clear_namespace(buf, NS_INPUT, 0, -1)
        local start, finish = draft_range(buf)
        if finish == start + 1 and vim.api.nvim_buf_get_lines(buf, start, finish, false)[1] == "" then
            vim.api.nvim_buf_set_extmark(buf, NS_INPUT, start, 0, {
                virt_text = { { state.queue_edit and "Queued message…" or state.edit_target and "Replacement message…" or "Message…", "AcpHint" } },
                virt_text_pos = "inline",
                priority = 200,
            })
        end
    end

    local function undo_sequence(buf)
        return vim.api.nvim_buf_call(buf, vim.fn.undotree).seq_cur
    end

    local function replace_draft(lines, attachments)
        local buf = state.buf
        clear_pending_images(state.attachments)
        state.attachments = attachments or {}
        local start, finish = draft_range(buf)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        set_lines(buf, start, finish, lines)
        mark_composer(buf, start)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        state.undo_floor = undo_sequence(buf)
        state.render_undo = {}
        if vim.api.nvim_get_current_buf() == buf then
            vim.api.nvim_win_set_cursor(0, { start + 1, 0 })
        end
        update_input_decorations()
        M.schedule_render()
    end

    local function clear_draft()
        replace_draft({ "" })
    end

    local function draft_lines()
        local start, finish = draft_range(state.buf)
        return vim.api.nvim_buf_get_lines(state.buf, start, finish, false)
    end

    local function queued_at_cursor()
        return state.queue_rows[vim.api.nvim_win_get_cursor(0)[1]]
    end

    local function queue_index(item)
        for i, queued in ipairs(state.prompt_queue) do
            if queued == item then return i end
        end
    end

    local function edit_queued(item)
        if not queue_index(item) then return end
        if state.rewind_pending or state.edit_target or (state.queue_edit and state.queue_edit.item ~= item) then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return
        end
        if not state.queue_edit then
            state.queue_edit = { item = item, lines = draft_lines(), attachments = state.attachments }
            replace_draft(vim.split(item.text, "\n", { plain = true }), vim.list_slice(item.attachments or {}))
            M.render()
        end
        focus_prompt()
    end

    local function finish_queue_edit()
        local edit = state.queue_edit
        state.queue_edit = nil
        replace_draft(edit.lines, edit.attachments)
        flush_prompts()
        M.render()
    end

    local function recall_queued(item)
        local index = queue_index(item)
        if not index then return end
        local edit = state.queue_edit
        if state.rewind_pending or state.edit_target or (edit and edit.item ~= item) then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return
        end
        local draft = edit and edit.lines or draft_lines()
        local restored = edit and draft_lines() or vim.split(item.text, "\n", { plain = true })
        local attachments = vim.list_slice((edit and state.attachments or item.attachments) or {})
        vim.list_extend(attachments, edit and edit.attachments or state.attachments)
        if vim.deep_equal(restored, { "" }) then
            restored = draft
        elseif not vim.deep_equal(draft, { "" }) then
            restored[#restored + 1] = ""
            vim.list_extend(restored, draft)
        end
        table.remove(state.prompt_queue, index)
        state.queue_edit = nil
        replace_draft(restored, attachments)
        flush_prompts()
        M.render()
    end

    local function undo_draft()
        local buf = state.buf
        sync_editability(buf)
        local count = vim.v.count1
        local seq = undo_sequence(buf)
        while seq > state.undo_floor and count > 0 do
            local rendered = state.render_undo[seq]
            vim.cmd("silent undo")
            local previous = undo_sequence(buf)
            if previous == seq then break end
            seq = previous
            if not rendered then count = count - 1 end
        end
        M.render()
        if not draft_has_cursor(buf) then
            local start = draft_range(buf)
            vim.api.nvim_win_set_cursor(0, { start + 1, 0 })
            sync_editability(buf)
        end
    end

    local function can_undo_draft(buf)
        local seq = undo_sequence(buf)
        while state.render_undo[seq] do seq = state.render_undo[seq] end
        return seq > state.undo_floor
    end

    submit_prompt = function()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        local start, finish = draft_range(buf)
        local lines = vim.api.nvim_buf_get_lines(buf, start, finish, false)
        local text = table.concat(lines, "\n"):gsub("%s+$", "")
        if not text:match("%S") and #state.attachments == 0 then return end
        local attachments = state.attachments
        if state.queue_edit then
            local item = state.queue_edit.item
            item.text, item.attachments = text, attachments
            finish_queue_edit()
        elseif state.edit_target then
            M.rewind_from(state.edit_target, function()
                if M.ask(text, attachments) then clear_draft() end
            end)
        elseif M.ask(text, attachments) then
            clear_draft()
        end
    end

    local function user_turn_at_cursor()
        return state.user_rows[vim.api.nvim_win_get_cursor(0)[1]]
    end

    local function last_user_turn()
        for i = #state.blocks, 1, -1 do
            local block = state.blocks[i]
            if block.kind == "user" and not system_notification(block) then return block end
        end
    end

    ensure_buffer = function()
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then return state.buf end
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype = "nofile"
        vim.bo[buf].bufhidden = "hide"
        vim.bo[buf].swapfile = false
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].autocomplete = false
        local function slash_start()
            if not draft_has_cursor(buf) then return -3 end
            local col = vim.api.nvim_win_get_cursor(0)[2]
            local line = vim.api.nvim_get_current_line()
            if line:sub(col + 1, col + 1):match("%S") then return -3 end
            local before = line:sub(1, col)
            local start = before:match("^()/[^/%s]*$") or before:match("%s()/[^/%s]*$")
            return start and start - 1 or -3
        end
        vim.bo[buf].completefunc = function(findstart, base)
            if findstart == 1 then return slash_start() end
            local items = state.slash_items
            if base ~= "" then
                if vim.list_contains(vim.opt_local.completeopt:get(), "fuzzy") then
                    items = vim.fn.matchfuzzy(items, base, { key = "word", matchseq = 1 })
                else
                    items = vim.tbl_filter(function(item) return vim.startswith(item.word, base) end, items)
                end
            end
            return { words = items, refresh = "always" }
        end
        vim.api.nvim_buf_set_name(buf, ("acp://%d"):format(buf))
        local opts = { buffer = buf, nowait = true, silent = true }
        local expr = vim.tbl_extend("force", opts, { expr = true })
        vim.keymap.set("i", "<C-n>", function()
            -- User completion can replace the whole slash token, including punctuation.
            local start = vim.fn.complete_info({ "mode" }).mode == "" and slash_start() >= 0
            vim.api.nvim_feedkeys(vim.keycode(start and "<C-x><C-u>" or "<C-n>"), "in", false)
        end, vim.tbl_extend("force", opts, { desc = "acp: complete slash command or advance completion" }))
        local function in_draft() return draft_has_cursor(buf) end
        local function edit_at_cursor()
            local queued = queued_at_cursor()
            if queued then edit_queued(queued) else M.edit_turn(user_turn_at_cursor()) end
        end
        vim.api.nvim_buf_create_user_command(buf, "AcpEdit", edit_at_cursor, {})
        vim.api.nvim_buf_create_user_command(buf, "AcpRewind", function()
            local target = user_turn_at_cursor()
            if not target and in_draft() then target = last_user_turn() end
            M.rewind_from(target)
        end, {})
        vim.api.nvim_buf_create_user_command(buf, "AcpCancelEdit", function()
            if state.queue_edit then finish_queue_edit(); return end
            if not state.edit_target or state.rewind_pending then return end
            state.edit_target = nil
            clear_draft()
        end, {})
        vim.keymap.set("n", "<Plug>(acp-edit-turn)", edit_at_cursor, opts)
        vim.keymap.set("n", "i", function()
            sync_editability(buf)
            return (queued_at_cursor() or user_turn_at_cursor()) and "<Plug>(acp-edit-turn)" or "i"
        end, vim.tbl_extend("force", expr, { desc = "acp: edit a message or insert in draft" }))
        vim.keymap.set("n", "<Plug>(acp-recall-queued)", function() recall_queued(queued_at_cursor()) end, opts)
        vim.keymap.set("n", "u", function()
            if state.rewind_pending then return end
            local queued = queued_at_cursor()
            if queued then
                recall_queued(queued)
            elseif in_draft() then
                if can_undo_draft(buf) then
                    undo_draft()
                elseif not state.queue_edit and not state.edit_target and vim.deep_equal(draft_lines(), { "" })
                    and #state.attachments == 0 then
                    local last = state.prompt_queue[#state.prompt_queue]
                    if last then
                        recall_queued(last)
                    elseif state.status == "ready" and rewind.supported(state.cmd, state.agent_capabilities) then
                        local turn = last_user_turn()
                        if turn then M.rewind_from(turn) end
                    end
                end
            else
                local turn = user_turn_at_cursor()
                if turn then M.rewind_from(turn) end
            end
        end, vim.tbl_extend("force", opts, { desc = "acp: undo a draft edit, recall a queued message, or rewind a sent prompt" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-send)", submit_prompt, opts)
        vim.keymap.set("n", "<CR>", function()
            return in_draft() and "<Plug>(acp-send)" or "<CR>"
        end, vim.tbl_extend("force", expr, { desc = "acp: send draft or press Enter" }))
        vim.keymap.set("i", "<CR>", function()
            if vim.fn.pumvisible() == 1 then
                return vim.fn.complete_info({ "selected" }).selected < 0 and "<C-n><C-y>" or "<C-y>"
            end
            return in_draft() and "<Plug>(acp-send)" or "<CR>"
        end, vim.tbl_extend("force", expr, { desc = "acp: accept completion or send draft" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-image)", function() M.paste_image() end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-clipboard)", function() M.paste_clipboard() end, opts)
        vim.keymap.set({ "n", "i" }, "<C-v>", function()
            return in_draft() and "<Plug>(acp-paste-clipboard)" or "<C-v>"
        end, vim.tbl_extend("force", expr, { desc = "acp: paste clipboard text or image in draft" }))
        vim.keymap.set("n", "K", function() M.preview_under_cursor() end, vim.tbl_extend("force", opts, { desc = "acp: preview diff or image" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-remove-image)", function()
            local row = pending_card_under_cursor()
            if row and remove_attachment(row.att) then
                M.render()
            end
        end, opts)
        for _, key in ipairs({ "x", "dd" }) do
            vim.keymap.set("n", key, function()
                if key == "dd" and queued_at_cursor() then return "<Plug>(acp-recall-queued)" end
                return pending_card_under_cursor() and "<Plug>(acp-remove-image)" or key
            end, vim.tbl_extend("force", expr, { desc = "acp: remove pending image or delete" }))
        end
        vim.keymap.set({ "n", "i" }, "<C-c>", function()
            if state.prompt_in_flight then M.cancel() end
            if vim.fn.mode(1):match("^[iR]") then vim.cmd("stopinsert") end
        end, vim.tbl_extend("force", opts, { desc = "acp: interrupt turn" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning)", function() M.cycle_reasoning(1) end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning-prev)", function() M.cycle_reasoning(-1) end, opts)
        vim.keymap.set("n", "<Plug>(acp-pick-reasoning)", function() M.set_reasoning() end, opts)
        vim.keymap.set(
            { "n", "i" },
            "<C-t>",
            "<Plug>(acp-cycle-reasoning)",
            vim.tbl_extend("force", opts, { desc = "acp: cycle reasoning level" })
        )
        vim.keymap.set(
            "n",
            "<localleader>r",
            "<Plug>(acp-pick-reasoning)",
            vim.tbl_extend("force", opts, { desc = "acp: pick reasoning level" })
        )
        vim.keymap.set("i", "<Plug>(acp-remove-last-image)", function()
            local att = state.attachments[#state.attachments]
            if att and remove_attachment(att) then M.render() end
        end, opts)
        for _, key in ipairs({ "<BS>", "<C-H>", "<C-W>", "<C-U>" }) do
            vim.keymap.set("i", key, function()
                if pending_card_under_cursor() and (key == "<BS>" or key == "<C-H>") then
                    return "<Plug>(acp-remove-image)"
                end
                local start = draft_range(buf)
                local cur = vim.api.nvim_win_get_cursor(0)
                if cur[1] == start + 1 and cur[2] == 0 and in_draft() then
                    if #state.attachments > 0 and (key == "<BS>" or key == "<C-H>") then
                        return "<Plug>(acp-remove-last-image)"
                    end
                    return ""
                end
                return key
            end, expr)
        end
        state.buf = buf
        mark_composer(buf, 0)
        setup_buffer_events(buf)
        return buf
    end

    focus_prompt = function(insert)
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
        local _, target = ensure_draft(buf)
        local text = vim.api.nvim_buf_get_lines(buf, target - 1, target, false)[1] or ""
        vim.api.nvim_win_set_cursor(win, { target, #text })
        sync_editability(buf)
        if insert ~= false and vim.fn.mode() ~= "i" then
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
            local sp = nil
            local ch = row.height
            local cw = row.width or 0
            local in_view = row.line >= w0 and row.line <= wlast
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
                local key = att.thumbnail and (cw .. "x" .. ch) or ""
                if att._img_id and att._img_key ~= key then
                    drop_pending_image(att)
                end
                local raw = display_raw(att, cw, ch)
                if not raw then
                    drop_pending_image(att)
                else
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
                        if ok then
                            att._img_id = id
                            att._img_key = key
                        end
                    end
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

    local function separator_chunks(width)
        local active = state.status == "starting" or state.status == "loading"
            or state.status == "ready" or state.status == "busy"
        local queued = active and #state.prompt_queue or 0
        local edit = state.queue_edit and "editing queued message" or state.edit_target and "editing past message"
        local queue = queued > 0 and ("%d queued"):format(queued) or ""
        if vim.api.nvim_strwidth(queue) > width then queue = ("%dq"):format(queued) end
        if vim.api.nvim_strwidth(queue) > width then queue = "" end
        local qwidth = vim.api.nvim_strwidth(queue)

        local activity = ""
        if state.activity then
            local spinner = SPINNER[state.activity_frame % #SPINNER + 1]
            local available = queue == "" and width or width - qwidth - 3
            activity = spinner .. " " .. state.activity
            if vim.api.nvim_strwidth(activity) > available then
                activity = vim.api.nvim_strwidth(spinner) <= available and spinner or ""
            end
        end
        if queue ~= "" then activity = activity ~= "" and (activity .. " · " .. queue) or queue end

        local model = active and option_label(model_option()) or nil
        local reasoning = active and reasoning_label() or nil
        local right = ""
        local available = width - vim.api.nvim_strwidth(activity) - (activity ~= "" and 1 or 0)
        if edit then
            if vim.api.nvim_strwidth(edit) <= available then
                right = edit
            elseif available >= 4 then
                right = "edit"
            end
        end
        local function prepend_tag(tag)
            if tag and tag ~= "" then
                local candidate = right ~= "" and (tag .. " · " .. right) or tag
                if vim.api.nvim_strwidth(candidate) <= available then
                    right = candidate
                    return true
                end
            end
        end
        local both = model and model ~= "" and reasoning and reasoning ~= "" and (model .. " · " .. reasoning)
        if not (both and prepend_tag(both)) and not prepend_tag(model) then
            prepend_tag(reasoning)
        end

        local chunks = {}
        local rest = width - vim.api.nvim_strwidth(activity) - vim.api.nvim_strwidth(right)
        if activity ~= "" then
            if rest > 0 then activity, rest = activity .. " ", rest - 1 end
            chunks[#chunks + 1] = { activity, "AcpActivity" }
        end
        if right ~= "" and rest > 0 then right, rest = " " .. right, rest - 1 end
        if rest > 0 then chunks[#chunks + 1] = { string.rep("─", rest), "AcpRule" } end
        if right ~= "" then chunks[#chunks + 1] = { right, "AcpHint" } end
        return chunks
    end

    local function render_lines()
        local parts = {}
        local function add_part(key, text, cards, gap)
            parts[#parts + 1] = {
                key = key, text = text, cards = cards, gap = gap ~= false,
            }
        end
        local max_total_w = math.max(8, math.min(72, rule_width() - 2))
        local max_card_w, max_card_h = 5, 2
        local agent_card_w = math.max(5, math.min(28, max_total_w - 2))
        local agent_card_h = 10
        local harness = state.agent_info and state.agent_info.name
        if not harness or harness == "" then
            harness = state.cmd and state.cmd[1] and vim.fs.basename(state.cmd[1])
        end
        local heading = "# " .. (harness and (harness .. " · ") or "") .. (state.session_id or state.status)
        if state.session_title and state.session_title ~= "" then
            heading = heading .. " · " .. tostring(state.session_title):gsub("[%c]+", " ")
        end
        if state.session_id then heading = heading .. "\n\n" .. state.status end
        add_part("heading", heading, nil, false)

        local prev_tool = false
        for _, block in ipairs(state.blocks) do
            local notice = system_notification(block)
            if notice then
                add_part("notification", "<!-- " .. notice:gsub("%-%-", "- -") .. " -->")
                prev_tool = false
            elseif block.kind == "user" then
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
                    text_part = clip(text, 200, 20000)
                end
                local card_text, entries = nil, nil
                if #cards > 0 then
                    card_text, entries = layout_card_group(cards, max_total_w, 0)
                end
                local combined = text_part or ""
                if card_text then
                    if text_part then combined = combined .. "\n" end
                    local offset_shift = select(2, combined:gsub("\n", ""))
                    for _, c in ipairs(entries) do c.offset = c.offset + offset_shift end
                    combined = combined .. card_text
                end
                add_part(block, combined, entries)
                prev_tool = false
            elseif block.kind == "agent" then
                local pending_cards = {}
                local card_key
                local function flush_cards()
                    if #pending_cards == 0 then return end
                    local card_text, entries = layout_card_group(pending_cards, max_total_w, 0)
                    add_part(card_key, card_text, entries)
                    pending_cards = {}
                    card_key = nil
                end
                for _, seg in ipairs(block.segments or {}) do
                    if seg.type == "image" then
                        local cw, ch = agent_preview_cells(seg.att, agent_card_w, agent_card_h)
                        if cw and ch then
                            card_key = card_key or seg
                            pending_cards[#pending_cards + 1] = { att = seg.att, cw = cw, ch = ch }
                        else
                            flush_cards()
                            add_part(seg, "[Image]")
                        end
                    elseif seg.text and seg.text ~= "" then
                        flush_cards()
                        add_part(seg, seg.text)
                    end
                end
                flush_cards()
                prev_tool = false
            elseif block.kind == "plan" then
                if block.text ~= "" then
                    add_part(block, block.text)
                end
                prev_tool = false
            elseif block.kind == "system" then
                local text = tostring(block.text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
                if #text > 240 then text = text:sub(1, 237) .. "..." end
                text = text:gsub("%-%-", "- -")
                add_part(block, "<!-- " .. text .. " -->")
                prev_tool = false
            elseif block.kind == "tool" then
                local line = tool_line(block)
                add_part(block, line, nil, not prev_tool)
                prev_tool = true
            end
        end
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
        return parts, pending_lines, pending_entries
    end

    local function sync_image_rows(buf)
        local _, finish = draft_range(buf)
        for _, row in ipairs(state.pending_rows) do
            row.top = finish + row.offset + 1
            row.line = row.top + (row.card and 1 or 0)
        end
    end

    sync_rule = function(buf)
        vim.api.nvim_buf_clear_namespace(buf, NS_RULE, 0, -1)
        local start = state.queue_start or draft_range(buf)
        if start >= vim.api.nvim_buf_line_count(buf) then return end
        vim.api.nvim_buf_set_extmark(buf, NS_RULE, start, 0, {
            virt_lines = { {}, separator_chunks(rule_width()) },
            virt_lines_above = true,
        })
    end

    local function render_transcript(buf, parts, before_write)
        local lines, user_rows, tool_rows, image_cards = {}, {}, {}, {}
        for _, part in ipairs(parts) do
            if part.gap and #lines > 0 then lines[#lines + 1] = "" end
            local start = #lines
            vim.list_extend(lines, vim.split(part.text, "\n", { plain = true }))
            if type(part.key) == "table" and part.key.kind == "user" then
                for row = start + 1, #lines do user_rows[row] = part.key end
            elseif type(part.key) == "table" and part.key.kind == "tool" then
                tool_rows[start + 1] = part.key
            end
            for _, card in ipairs(part.cards or {}) do
                card.top = start + card.offset + 1
                card.line = card.top + 1
                card.card = true
                image_cards[#image_cards + 1] = card
            end
        end
        local queue_start = #lines
        local queue_rows = {}
        for _, item in ipairs(state.prompt_queue) do
            local start = #lines
            if item.text ~= "" then vim.list_extend(lines, vim.split(item.text, "\n", { plain = true })) end
            for _ in ipairs(item.attachments or {}) do lines[#lines + 1] = "[Image]" end
            for row = start + 1, #lines do queue_rows[row] = item end
        end
        local start = draft_range(buf)
        local old = vim.api.nvim_buf_get_lines(buf, 0, start, false)
        local prefix, suffix = 0, 0
        while prefix < #old and old[prefix + 1] == lines[prefix + 1] do prefix = prefix + 1 end
        while suffix < math.min(#old, #lines) - prefix and old[#old - suffix] == lines[#lines - suffix] do
            suffix = suffix + 1
        end
        if prefix ~= #old or prefix ~= #lines then
            before_write()
            local replacement = {}
            for i = prefix + 1, #lines - suffix do replacement[#replacement + 1] = lines[i] end
            set_lines(buf, prefix, #old - suffix, replacement)
            mark_composer(buf, #lines)
        end
        state.transcript = lines
        state.user_rows = user_rows
        state.tool_rows = tool_rows
        state.image_cards = image_cards
        state.queue_start = #state.prompt_queue > 0 and queue_start or nil
        state.queue_rows = queue_rows
        vim.api.nvim_buf_clear_namespace(buf, NS_USER, 0, -1)
        for row in pairs(user_rows) do
            vim.api.nvim_buf_set_extmark(buf, NS_USER, row - 1, 0, { line_hl_group = "AcpUser" })
        end
        vim.api.nvim_buf_clear_namespace(buf, NS_QUEUE, 0, -1)
        for row in pairs(queue_rows) do
            vim.api.nvim_buf_set_extmark(buf, NS_QUEUE, row - 1, 0, {
                end_row = row, end_col = 0, hl_group = "AcpHint", priority = 200,
            })
        end
    end

    function M.render()
        local buf = ensure_buffer()
        local parts, pending_lines, pending_entries = render_lines()
        local before_seq
        local function before_write()
            if before_seq then return end
            -- A render should not join the preceding user edit into its undo entry.
            vim.bo[buf].undolevels = vim.bo[buf].undolevels
            before_seq = undo_sequence(buf)
        end
        local start, finish = draft_range(buf)
        if start == finish then before_write() end
        ensure_draft(buf)
        render_transcript(buf, parts, before_write)
        local _, finish = draft_range(buf)
        local cards_changed = not vim.deep_equal(pending_lines, vim.api.nvim_buf_get_lines(buf, finish, -1, false))
        if cards_changed then
            before_write()
            set_lines(buf, finish, -1, pending_lines)
        end
        if #pending_lines > 0 and (cards_changed or not state.card_mark) then
            state.card_mark = vim.api.nvim_buf_set_extmark(buf, NS_REGION, finish, 0, { id = state.card_mark })
        elseif #pending_lines == 0 and state.card_mark then
            vim.api.nvim_buf_del_extmark(buf, NS_REGION, state.card_mark)
            state.card_mark = nil
        end
        state.pending_rows = pending_entries
        if before_seq then
            vim.bo[buf].undolevels = vim.bo[buf].undolevels
            local seq = undo_sequence(buf)
            if seq ~= before_seq then state.render_undo[seq] = before_seq end
        end
        sync_image_rows(buf)
        sync_rule(buf)
        sync_editability(buf)
        update_input_decorations()
        refresh_inline_images()
        schedule_inline_refresh()
    end

    function M.schedule_render()
        if state.render_pending then return end
        state.render_pending = true
        vim.defer_fn(function()
            state.render_pending = false
            if not state.buf or vim.api.nvim_buf_is_valid(state.buf) then M.render() end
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

    local function preview_diff(block)
        local patch = tool_patch(block)
        if not patch then return false end
        local lines = vim.split(patch, "\n", { plain = true })
        local longest = 0
        for _, line in ipairs(lines) do longest = math.max(longest, vim.fn.strdisplaywidth(line)) end
        local width = math.max(1, math.min(math.max(longest, 20), math.max(1, vim.o.columns - 4)))
        local height = math.max(1, math.min(#lines, math.max(1, vim.o.lines - 4)))
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype = "nofile"
        vim.bo[buf].bufhidden = "wipe"
        vim.bo[buf].swapfile = false
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].filetype = "diff"
        vim.bo[buf].modifiable = false
        local src_win = vim.api.nvim_get_current_win()
        local wpos = vim.api.nvim_win_get_position(src_win)
        local cursor_row0 = wpos[1] + vim.fn.winline() - 1
        local cursor_col0 = wpos[2] + vim.fn.wincol() - 1
        local total_w, total_h = width + 2, height + 2
        local row = cursor_row0 - total_h
        if row < 0 then row = cursor_row0 + 1 end
        row = math.max(0, math.min(row, math.max(0, vim.o.lines - total_h)))
        local col = math.max(0, math.min(cursor_col0, math.max(0, vim.o.columns - total_w)))
        local win = vim.api.nvim_open_win(buf, true, {
            relative = "editor",
            row = row,
            col = col,
            width = width,
            height = height,
            border = "single",
            title = " diff ",
            style = "minimal",
            zindex = 60,
        })
        vim.wo[win].wrap = false
        pcall(vim.treesitter.start, buf, "diff")
        state.preview = { win = win, buf = buf, source_win = src_win }
        local popts = { buffer = buf, nowait = true, silent = true }
        vim.keymap.set("n", "q", function() close_preview() end, popts)
        vim.keymap.set("n", "<Esc>", function() close_preview() end, popts)
        vim.keymap.set("n", "K", function() close_preview() end, popts)
        return true
    end

    function M.preview_under_cursor()
        if state.preview then
            close_preview()
            return true
        end
        if not state.buf or vim.api.nvim_get_current_buf() ~= state.buf then return false end
        local block = tool_at_cursor()
        if block and preview_diff(block) then return true end
        sync_image_rows(state.buf)
        local row = pending_card_under_cursor() or card_row_under_cursor(state.image_cards)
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

    flush_prompts = function()
        if state.status ~= "ready" or state.prompt_in_flight then return end
        if #state.prompt_queue == 0 then return end
        if state.queue_edit and state.queue_edit.item == state.prompt_queue[1] then return end
        local item = table.remove(state.prompt_queue, 1)
        local text = type(item) == "table" and item.text or item
        local attachments = type(item) == "table" and item.attachments or nil
        state.prompt_in_flight = true
        state.status = "busy"
        state.turn_seq = state.turn_seq + 1
        state.tools = {}
        state.plan_block = nil
        set_activity("thinking")
        table.insert(state.blocks, { kind = "user", text = text, attachments = attachments, local_prompt = true })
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
            local tail = state.blocks[#state.blocks]
            if tail and tail.kind == "agent" then tail.closed = true end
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

    local function session_mcp_servers()
        local acpctl = vim.fn.exepath("acpctl")
        local nvimctl = vim.fn.exepath("nvimctl")
        local python = vim.fn.exepath("python3")
        if acpctl == "" or nvimctl == "" or python == "" or vim.v.servername == "" then return {} end
        return { {
            name = "nvim_agent_ui",
            command = python,
            args = { acpctl, "mcp" },
            env = {
                { name = "NVIM", value = vim.v.servername },
                { name = "NVIMCTL", value = nvimctl },
                { name = "NVIMCTL_ANCHOR", value = tostring(host_window() or vim.api.nvim_get_current_win()) },
            },
        } }
    end

    local function can_rewind(target)
        if not target then
            vim.notify("ACP: place the cursor on a sent message", vim.log.levels.WARN)
        elseif not rewind.supported(state.cmd, state.agent_capabilities) then
            vim.notify("ACP: the connected agent does not support history rewrites", vim.log.levels.WARN)
        elseif state.rewind_pending then
            vim.notify("ACP: a rewind is already in progress", vim.log.levels.WARN)
        else
            return true
        end
        return false
    end

    function M.edit_turn(target)
        if not can_rewind(target) then return end
        if state.edit_target == target then focus_prompt(); return end
        local buf = state.buf
        local first, last = ensure_draft(buf)
        if state.edit_target or state.queue_edit or #state.attachments > 0
            or not vim.deep_equal(vim.api.nvim_buf_get_lines(buf, first, last, false), { "" }) then
            vim.notify("ACP: send or clear the current draft first", vim.log.levels.WARN)
            return
        end
        state.edit_target = target
        local attachments = {}
        for _, att in ipairs(target.attachments or {}) do
            local copy = vim.tbl_extend("force", {}, att)
            copy._img_id = nil
            attachments[#attachments + 1] = copy
        end
        replace_draft(vim.split(target.text, "\n", { plain = true }), attachments)
        M.render()
        focus_prompt()
    end

    function M.rewind_from(target, on_success)
        if not can_rewind(target) then return end
        if state.edit_target and not on_success then
            vim.notify("ACP: send the replacement or use :AcpCancelEdit first", vim.log.levels.WARN)
            return
        end
        if state.status ~= "ready" or state.prompt_in_flight or #state.prompt_queue > 0 then
            vim.notify("ACP: wait for the current turn and queue to finish before rewinding", vim.log.levels.WARN)
            return
        end
        local prompts, position, ordinal = {}, nil, nil
        for i, block in ipairs(state.blocks) do
            if block.kind == "user" then
                prompts[#prompts + 1] = block.text
                if block == target then position, ordinal = i, #prompts end
            end
        end
        if not position then return end
        local token = {}
        state.rewind_pending = token
        if vim.api.nvim_get_mode().mode:match("^[iR]") then vim.cmd("stopinsert") end
        sync_editability(state.buf)
        set_activity("rewinding")
        local function finish(err)
            state.rewind_pending = nil
            set_activity(nil)
            sync_editability(state.buf)
            if err then vim.notify("ACP: " .. err, vim.log.levels.WARN) end
        end
        rewind.fork(state.cmd, state.cwd, state.session_id, prompts, ordinal, function(info, err)
            if state.rewind_pending ~= token or not vim.api.nvim_buf_is_valid(state.buf) then return end
            if not info then finish(err); return end
            local request_id = request("session/resume", {
                sessionId = info.id,
                cwd = state.cwd,
                mcpServers = state.mcp_servers,
            }, function(resume_err, result)
                if state.rewind_pending ~= token or not vim.api.nvim_buf_is_valid(state.buf) then return end
                if resume_err then finish("could not resume the fork: " .. json_text(resume_err)); return end
                for i = #state.blocks, position, -1 do state.blocks[i] = nil end
                state.session_id = info.id
                state.session_title = type(info.title) == "string" and info.title or nil
                result = type(result) == "table" and result or {}
                state.config_options = result.configOptions or state.config_options
                state.slash_items = slash_completion_items(result.availableCommands)
                state.modes = result.modes or state.modes
                state.plan_block = nil
                state.tools = {}
                state.edit_target = nil
                finish()
                local undolevels = vim.bo[state.buf].undolevels
                vim.bo[state.buf].undolevels = -1
                if on_success then on_success() end
                M.render()
                vim.bo[state.buf].undolevels = undolevels
                state.undo_floor = undo_sequence(state.buf)
                state.render_undo = {}
            end)
            vim.defer_fn(function()
                if state.rewind_pending ~= token or not vim.api.nvim_buf_is_valid(state.buf) then return end
                state.pending[request_id] = nil
                finish("timed out resuming the fork")
            end, 15000)
        end)
    end

    function M.show(focus)
        if show_buffer() then
            M.render()
            if focus then focus_prompt() end
            return true
        end
        return false
    end

    function M.is_empty()
        return #state.blocks == 0 and not state.prompt_in_flight and #state.prompt_queue == 0
            and not state.loading and not state.rewind_pending
    end

    function M.list_sessions(on_done)
        if not state.job then
            if on_done then on_done(nil, "no active agent") end
            return false
        end
        local sc = state.agent_capabilities and state.agent_capabilities.sessionCapabilities
        if type(sc) ~= "table" or type(sc.list) ~= "table" then
            if on_done then on_done(nil, "agent does not support listing sessions") end
            return false
        end
        request("session/list", { cwd = state.cwd }, function(err, result)
            if err then
                if on_done then on_done(nil, "session/list error: " .. json_text(err)) end
                return
            end
            local raw = type(result) == "table" and type(result.sessions) == "table" and result.sessions or {}
            local items = {}
            for _, item in ipairs(raw) do
                local meta = type(item) == "table" and type(item._meta) == "table" and item._meta or nil
                if type(item) == "table" and type(item.sessionId) == "string" and not (meta and meta["opencode/child-session"]) then
                    items[#items + 1] = item
                end
            end
            if on_sessions then on_sessions(items) end
            if on_done then on_done(items) end
        end)
        return true
    end

    function M.attach_session(target, opts)
        opts = opts or {}
        if not state.job then
            vim.notify("ACP: no active agent", vim.log.levels.WARN)
            return false
        end
        if state.prompt_in_flight or #state.prompt_queue > 0 or state.rewind_pending or state.loading then
            vim.notify("ACP: wait for the current turn to finish before resuming", vim.log.levels.WARN)
            return false
        end
        local id = type(target) == "table" and target.sessionId or target
        if type(id) ~= "string" or id == "" then return false end
        local caps = state.agent_capabilities or {}
        local sc = type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities or {}
        local method = caps.loadSession and "session/load" or (type(sc.resume) == "table" and "session/resume" or nil)
        if not method then
            state.status = "error"
            add_system("agent does not support resuming sessions")
            vim.notify("ACP: agent does not support resuming sessions", vim.log.levels.WARN)
            return false
        end

        clear_all_images()
        state.blocks = {}
        state.tools = {}
        state.plan_block = nil
        state.config_options = {}
        state.slash_items = {}
        state.config_seq = 0
        state.modes = nil
        state.attachments = {}
        state.pending_rows = {}
        state.image_cards = {}
        state.drawn_images = {}
        state.transcript = {}
        state.user_rows = {}
        state.tool_rows = {}
        state.edit_target = nil
        state.queue_rows = {}
        state.queue_start = nil
        state.queue_edit = nil
        state.session_id = id
        state.session_title = type(target) == "table" and type(target.title) == "string" and target.title or nil
        if type(target) == "table" and type(target.cwd) == "string" and target.cwd ~= "" then
            set_cwd(target.cwd)
        end
        if not state.custom_mcp then state.mcp_servers = session_mcp_servers() end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            set_lines(state.buf, 0, -1, { "" })
            state.composer_mark = nil
            state.card_mark = nil
            for _, ns in ipairs({ NS_RULE, NS_INPUT, NS_REGION, NS_QUEUE, NS_USER }) do
                vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
            end
            mark_composer(state.buf, 0)
            state.undo_floor = undo_sequence(state.buf)
            state.render_undo = {}
        end
        state.status = "loading"
        state.loading = true
        set_activity("loading")
        M.schedule_render()

        request(method, {
            sessionId = id,
            cwd = state.cwd,
            mcpServers = state.mcp_servers,
        }, function(err, result)
            if state.session_id ~= id then return end
            state.loading = false
            set_activity(nil)
            if err then
                state.status = "error"
                state.session_id = nil
                add_system(method .. " error: " .. json_text(err))
                M.schedule_render()
                return
            end
            result = type(result) == "table" and result or {}
            if type(result.configOptions) == "table" then state.config_options = result.configOptions end
            if type(result.availableCommands) == "table" then
                state.slash_items = slash_completion_items(result.availableCommands)
            end
            if result.modes ~= nil then state.modes = result.modes end
            state.status = "ready"
            if method == "session/resume" and #state.blocks == 0 then
                add_system("resumed session (agent does not replay history)")
            end
            local buf = ensure_buffer()
            local undolevels = vim.bo[buf].undolevels
            vim.bo[buf].undolevels = -1
            M.render()
            vim.bo[buf].undolevels = undolevels
            state.undo_floor = undo_sequence(buf)
            state.render_undo = {}
            if opts.focus then focus_prompt(false) end
            flush_prompts()
        end)
        return true
    end

    function M.start(opts)
        opts = opts or {}
        if state.job then return true end
        local cmd = opts.cmd or vim.g.acp_cmd or { "opencode", "acp" }
        if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
        state.cmd = cmd
        set_cwd(opts.cwd)
        state.status = "starting"
        state.loading = false
        set_activity(nil)
        state.turn_seq = 0
        state.plan_block = nil
        state.session_id = nil
        state.session_title = nil
        state.agent_info = nil
        state.agent_capabilities = nil
        clear_all_images()
        state.config_options = {}
        state.slash_items = {}
        state.config_seq = 0
        state.modes = nil
        state.attachments = {}
        state.pending_rows = {}
        state.image_cards = {}
        state.drawn_images = {}
        state.transcript = {}
        state.user_rows = {}
        state.tool_rows = {}
        state.edit_target = nil
        state.rewind_pending = nil
        state.blocks = {}
        state.tools = {}
        state.pending = {}
        state.next_id = 0
        state.prompt_queue = {}
        state.queue_rows = {}
        state.queue_start = nil
        state.queue_edit = nil
        state.undo_floor = 0
        state.render_undo = {}
        state.prompt_in_flight = false
        state.stderr = {}

        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            set_lines(state.buf, 0, -1, { "" })
            state.composer_mark = nil
            state.card_mark = nil
            for _, ns in ipairs({ NS_RULE, NS_INPUT, NS_REGION, NS_QUEUE, NS_USER }) do
                vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
            end
            mark_composer(state.buf, 0)
            state.undo_floor = undo_sequence(state.buf)
        end
        if opts.show ~= false then
            if show_buffer() then
                M.render()
                if opts.focus then focus_prompt(false) end
            end
        end
        if not opts.on_init then M.schedule_render() end

        state.custom_mcp = opts.mcp_servers ~= nil
        local mcp_servers = opts.mcp_servers or session_mcp_servers()
        state.mcp_servers = mcp_servers
        local init_settled = false
        local function fail_init(msg)
            if init_settled then return end
            init_settled = true
            if opts.on_error then
                opts.on_error(msg)
            else
                add_system(msg)
            end
        end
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
                state.loading = false
                set_activity(nil)
                state.prompt_in_flight = false
                state.rewind_pending = nil
                state.pending = {}
                if code ~= 0 then
                    local detail = #state.stderr > 0 and (": " .. table.concat(state.stderr, "\n")) or ""
                    local msg = "agent exited with code " .. tostring(code) .. detail
                    if not init_settled and opts.on_error then
                        fail_init(msg)
                    else
                        add_system(msg)
                    end
                elseif not init_settled and opts.on_error then
                    fail_init("agent exited before initialization")
                end
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
            end,
        })
        if job <= 0 then
            state.status = "error"
            fail_init("could not start the ACP agent")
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
                fail_init("initialize error: " .. json_text(err))
                return
            end
            init_settled = true
            state.agent_info = result and result.agentInfo or nil
            state.agent_capabilities = result and result.agentCapabilities or nil
            if opts.on_init then
                opts.on_init()
                return
            end
            if opts.resume then
                M.attach_session(opts.resume, { focus = opts.focus })
                return
            end
            request("session/new", {
                cwd = state.cwd,
                mcpServers = mcp_servers,
            }, function(err2, result2)
                if err2 then
                    state.status = "error"
                    add_system("session/new error: " .. json_text(err2))
                    return
                end
                state.session_id = result2 and result2.sessionId
                state.config_options = (result2 and result2.configOptions) or {}
                state.slash_items = slash_completion_items(result2 and result2.availableCommands)
                state.modes = result2 and result2.modes or nil
                state.status = "ready"
                M.schedule_render()
                flush_prompts()
                M.list_sessions()
            end)
        end)
        return true
    end

    local function supports_images()
        local caps = state.agent_capabilities
        return not caps or (caps.promptCapabilities and caps.promptCapabilities.image)
    end

    function M.attach_image_data(mime, data)
        if state.rewind_pending then return false end
        if not mime or not data or data == "" then
            add_system("empty image")
            return false
        end
        if not supports_images() then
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

    function M.paste_clipboard()
        local buf = state.buf
        if state.rewind_pending or vim.api.nvim_get_current_buf() ~= buf or not draft_has_cursor(buf) then return end
        local mime, data = clipboard_image()
        if mime and supports_images() then return M.attach_image_data(mime, data) end
        local text = vim.fn.getreg("+")
        if text ~= "" then
            sync_editability(buf)
            return vim.api.nvim_paste(text, true, -1)
        end
        if mime then return M.attach_image_data(mime, data) end
    end

    function M.clear_attachments()
        if state.rewind_pending then return false end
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

    local function match_option_choice(choices, target)
        local needle = tostring(target)
        for _, item in ipairs(choices) do
            if tostring(item.value) == needle or (item.name ~= nil and tostring(item.name) == needle) then
                return item
            end
        end
        local lower = needle:lower()
        for _, item in ipairs(choices) do
            if tostring(item.value):lower() == lower or (item.name ~= nil and tostring(item.name):lower() == lower) then
                return item
            end
        end
    end

    local function select_config_option(opt, value, label, command, on_unknown, picker)
        local choices = option_choices(opt)
        if #choices == 0 then
            vim.notify("ACP: no choices available for " .. label, vim.log.levels.WARN)
            return false
        end
        local id = option_id(opt)
        if not value or value == "" then
            local job, session_id = state.job, state.session_id
            picker = picker or vim.ui.select
            picker(choices, {
                prompt = opt.name or label,
                format_item = function(item)
                    local name = tostring(item.name or item.value)
                    if item.description and item.description ~= "" then
                        name = name .. " — " .. tostring(item.description)
                    end
                    if item.value == opt.currentValue then name = name .. " (current)" end
                    return name
                end,
            }, function(item)
                if item and state.job == job and state.session_id == session_id then
                    M.set_config_option(id, item.value)
                end
            end)
            return true
        end
        local item = match_option_choice(choices, value)
        if item then return M.set_config_option(id, item.value) end
        local message = "unknown " .. label .. ": " .. tostring(value) .. " (use :" .. command .. " to pick)"
        if on_unknown then on_unknown(message) else vim.notify("ACP: " .. message, vim.log.levels.WARN) end
        return false
    end

    function M.set_config_option(config_id, value)
        if not state.job or not state.session_id then
            add_system("no active session")
            return false
        end
        local opt = find_config_option(nil, config_id)
        local prev_value = opt and opt.currentValue
        state.config_seq = state.config_seq + 1
        local seq = state.config_seq
        local session_id = state.session_id
        if opt then
            opt.currentValue = value
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
            M.schedule_render()
        end
        local params = {
            sessionId = session_id,
            configId = config_id,
            value = value,
        }
        if type(value) == "boolean" then params.type = "boolean" end
        request("session/set_config_option", params, function(err, result)
            if state.session_id ~= session_id then return end
            if err then
                if seq == state.config_seq and opt and opt.currentValue == value then
                    opt.currentValue = prev_value
                    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
                end
                add_system("set_config_option error: " .. json_text(err))
                M.schedule_render()
                return
            end
            if seq == state.config_seq and result and type(result.configOptions) == "table" then
                state.config_options = result.configOptions
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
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
        return select_config_option(opt, model, "model", "AcpModel", add_system, model_picker.open)
    end

    function M.set_reasoning(level)
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a reasoning option", vim.log.levels.WARN)
            return false
        end
        return select_config_option(opt, level, "reasoning level", "AcpReasoning")
    end

    function M.cycle_reasoning(step)
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a reasoning option", vim.log.levels.WARN)
            return false
        end
        local choices = option_choices(opt)
        if #choices < 2 then
            vim.notify("ACP: reasoning level cannot be changed", vim.log.levels.WARN)
            return false
        end
        step = step or 1
        local idx
        for i, item in ipairs(choices) do
            if item.value == opt.currentValue then
                idx = i
                break
            end
        end
        local next_idx = idx and (((idx - 1 + step) % #choices) + 1) or (step < 0 and #choices or 1)
        return M.set_config_option(option_id(opt), choices[next_idx].value)
    end

    function M.ask(text, attachments)
        if state.rewind_pending then return false end
        local has_images = attachments and #attachments > 0
        if (not text or text == "") and not has_images then return false end
        text = text or ""
        if not state.job and not M.start({ cmd = state.cmd, cwd = state.cwd }) then return false end
        table.insert(state.prompt_queue, { text = text, attachments = attachments })
        flush_prompts()
        if #state.prompt_queue > 0 then M.schedule_render() end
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
        state.loading = false
        set_activity(nil)
        state.pending = {}
        state.prompt_in_flight = false
        state.rewind_pending = nil
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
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

    setup_buffer_events = function(buf)
        local group = vim.api.nvim_create_augroup("acp_session_" .. buf, { clear = true })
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
            buffer = buf,
            callback = function()
                vim.schedule(function()
                    if vim.api.nvim_buf_is_valid(buf) then return end
                    M.stop()
                    close_preview()
                    clear_all_images()
                    vim.api.nvim_del_augroup_by_id(group)
                    on_wipe(M)
                end)
            end,
        })
        vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinEnter", "InsertLeave" }, {
            group = group,
            buffer = buf,
            callback = function() sync_editability(buf) end,
        })
        vim.api.nvim_create_autocmd("CursorMovedI", {
            group = group,
            buffer = buf,
            callback = function()
                if draft_has_cursor(buf) or state.rewind_pending then return end
                local start, finish = ensure_draft(buf)
                local row = math.max(start + 1, math.min(finish, vim.api.nvim_win_get_cursor(0)[1]))
                vim.api.nvim_win_set_cursor(0, { row, 0 })
            end,
        })
        vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
            group = group,
            buffer = buf,
            callback = function()
                ensure_draft(buf)
                local start = draft_range(buf)
                if not vim.deep_equal(state.transcript, vim.api.nvim_buf_get_lines(buf, 0, start, false)) then
                    M.render()
                    return
                end
                sync_rule(buf)
                sync_editability(buf)
                update_input_decorations()
                sync_image_rows(buf)
                refresh_inline_images()
            end,
        })
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = group,
            buffer = buf,
            callback = function()
                sync_editability(buf)
                if state.preview then close_preview() end
                if #(state.pending_rows or {}) > 0 or #(state.image_cards or {}) > 0 then
                    refresh_inline_images()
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
                if state.preview and ev.buf == state.preview.buf then close_preview() end
            end,
        })
    end

    local function complete_config_option(opt, arglead)
        if not opt then return {} end
        local out = {}
        local lead = (arglead or ""):lower()
        for _, item in ipairs(option_choices(opt)) do
            local value = tostring(item.value)
            if value:lower():sub(1, #lead) == lead then out[#out + 1] = value end
        end
        return out
    end

    function M.complete_model(arglead)
        local choices = model_picker.match(option_choices(model_option()), vim.trim(arglead or ""))
        return vim.tbl_map(function(item) return tostring(item.value) end, choices)
    end

    function M.complete_reasoning(arglead)
        return complete_config_option(reasoning_option(), arglead)
    end

    return M
end

local M = {}
local sessions = {}
local session_list_cache = {}
local last

local function session_at(buf)
    for _, session in ipairs(sessions) do
        if session.buffer() == buf then return session end
    end
end

local function make_session()
    return new_session(function(closed)
        for i, candidate in ipairs(sessions) do
            if candidate == closed then
                table.remove(sessions, i)
                break
            end
        end
        if last == closed then last = sessions[#sessions] end
    end, function(items)
        session_list_cache = items or {}
    end)
end

local function add_session()
    local session = make_session()
    sessions[#sessions + 1] = session
    return session
end

local function selected()
    last = session_at(vim.api.nvim_get_current_buf()) or last or add_session()
    return last
end

local function split_for_new_session(show)
    if show == false or #vim.api.nvim_list_uis() == 0 then return end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if session_at(vim.api.nvim_win_get_buf(win)) then
            if not pcall(vim.cmd, "belowright vsplit") then vim.cmd("tab split") end
            break
        end
    end
end

local function format_session_item(item, current_id)
    local title = type(item.title) == "string" and item.title:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    if title == "" then title = "(untitled)" end
    if #title > 60 then title = title:sub(1, 57) .. "..." end
    local id = tostring(item.sessionId or "")
    local short_id = #id > 12 and id:sub(1, 12) or id
    local when
    if type(item.updatedAt) == "string" then
        local y, mo, d, h, mi = item.updatedAt:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d)")
        if y then when = ("%s-%s-%s %s:%s"):format(y, mo, d, h, mi) end
    end
    local label = when and (when .. " · " .. title) or title
    label = label .. " (" .. short_id .. ")"
    if current_id and id == current_id then label = label .. " (current)" end
    return label
end

for _, method in ipairs({
    "start", "ask", "prompt", "cancel", "stop", "buffer", "info",
    "render", "schedule_render", "attach_image_data", "attach_image_file",
    "paste_image", "clear_attachments", "preview_under_cursor", "set_model",
    "set_reasoning", "cycle_reasoning", "set_config_option",
}) do
    M[method] = function(...) return selected()[method](...) end
end

function M.open(opts)
    opts = opts or {}
    split_for_new_session(opts.show)
    last = add_session()
    return last.start(opts)
end

function M.complete_session(arglead)
    local out = {}
    local lead = (arglead or ""):lower()
    for _, item in ipairs(session_list_cache) do
        local id = tostring(item.sessionId or "")
        if id ~= "" and id:lower():sub(1, #lead) == lead then out[#out + 1] = id end
    end
    return out
end

function M.resume(session_id, opts)
    opts = opts or {}
    local cur = session_at(vim.api.nvim_get_current_buf())

    local function attach_target(target, reuse_probe)
        local target_cwd = type(target) == "table" and target.cwd or opts.cwd
        if reuse_probe then
            split_for_new_session(opts.show)
            sessions[#sessions + 1] = reuse_probe
            last = reuse_probe
            if opts.show ~= false then reuse_probe.show(false) end
            return reuse_probe.attach_session(target, { focus = opts.focus ~= false })
        end
        if cur then
            local info = cur.info()
            if info.status == "ready" and cur.is_empty() then
                return cur.attach_session(target, { focus = opts.focus ~= false })
            elseif info.status == "dead" or info.status == "error" then
                return cur.start({
                    cmd = opts.cmd,
                    cwd = target_cwd,
                    resume = target,
                    show = opts.show,
                    focus = opts.focus ~= false,
                })
            end
        end
        return M.open({
            cmd = opts.cmd,
            cwd = target_cwd,
            resume = target,
            show = opts.show,
            focus = opts.focus ~= false,
        })
    end

    if session_id and session_id ~= "" then
        local target = { sessionId = session_id }
        for _, item in ipairs(session_list_cache) do
            if item.sessionId == session_id then
                target = item
                break
            end
        end
        return attach_target(target)
    end

    local function pick_from(items, reuse_probe)
        if not items or #items == 0 then
            if reuse_probe then reuse_probe.stop() end
            vim.notify("ACP: no resumable sessions found for this directory", vim.log.levels.INFO)
            return
        end
        local current_id = cur and cur.info().session_id or nil
        vim.ui.select(items, {
            prompt = "Resume ACP session",
            format_item = function(item) return format_session_item(item, current_id) end,
        }, function(chosen)
            if not chosen then
                if reuse_probe then reuse_probe.stop() end
                return
            end
            attach_target(chosen, reuse_probe)
        end)
    end

    local active = (cur and cur.info().status == "ready" and cur)
        or (last and last.info().status == "ready" and last)
    if active and not opts.cmd then
        return active.list_sessions(function(items, err)
            if err then
                vim.notify("ACP: " .. err, vim.log.levels.WARN)
                return
            end
            pick_from(items)
        end)
    end

    local probe = make_session()
    return probe.start({
        cmd = opts.cmd,
        cwd = opts.cwd,
        show = false,
        on_error = function(err)
            probe.stop()
            vim.notify("ACP: " .. err, vim.log.levels.WARN)
        end,
        on_init = function()
            probe.list_sessions(function(items, err)
                if err then
                    probe.stop()
                    vim.notify("ACP: " .. err, vim.log.levels.WARN)
                    return
                end
                pick_from(items, probe)
            end)
        end,
    })
end

for _, method in ipairs({ "complete_model", "complete_reasoning" }) do
    M[method] = function(arglead)
        local session = session_at(vim.api.nvim_get_current_buf()) or last
        return session and session[method](arglead) or {}
    end
end

vim.api.nvim_set_hl(0, "AcpRule", { link = "NonText", default = true })
vim.api.nvim_set_hl(0, "AcpHint", { link = "Comment", default = true })
vim.api.nvim_set_hl(0, "AcpUser", { link = "CursorLine", default = true })
vim.api.nvim_set_hl(0, "AcpAttachment", { link = "Title", default = true })
vim.api.nvim_set_hl(0, "AcpActivity", { link = "AcpRule", default = true })
vim.api.nvim_create_autocmd("BufEnter", {
    group = vim.api.nvim_create_augroup("acp_sessions", { clear = true }),
    callback = function(ev) last = session_at(ev.buf) or last end,
})

return M
