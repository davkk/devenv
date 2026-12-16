local function command(name, run, opts)
    vim.api.nvim_create_user_command(name, function(args)
        run(require("acp"), args.args)
    end, opts or {})
end

local function complete(method)
    return function(arglead)
        local acp = package.loaded.acp
        return acp and acp[method](arglead) or {}
    end
end

command("AcpStart", function(acp, args)
    acp.open({ cmd = args ~= "" and vim.fn.split(args) or nil, focus = true })
end, { nargs = "*" })

command("AcpResume", function(acp, args)
    local id = vim.trim(args)
    acp.resume(id ~= "" and id or nil)
end, { nargs = "?", complete = complete("complete_session") })

command("AcpAsk", function(acp, args)
    acp.ask(args)
end, { nargs = "+" })

command("AcpPasteImage", function(acp, args)
    if args ~= "" then
        acp.attach_image_file(vim.fn.expand(args))
    else
        acp.paste_image()
    end
end, { nargs = "?" })

command("AcpModel", function(acp, args)
    acp.set_model(args ~= "" and args or nil)
end, { nargs = "?", complete = complete("complete_model") })

command("AcpReasoning", function(acp, args)
    acp.set_reasoning(args ~= "" and args or nil)
end, { nargs = "?", complete = complete("complete_reasoning") })

for name, method in pairs({
    AcpClearImages = "clear_attachments",
    AcpPreviewImage = "preview_under_cursor",
    AcpCancel = "cancel",
    AcpStop = "stop",
}) do
    command(name, function(acp) acp[method]() end)
end
