local autoload = require("conjure.nfnl.module").autoload
local client = autoload("conjure.client")
local config = autoload("conjure.config")
local core = autoload("conjure.nfnl.core")
local log = autoload("conjure.log")
local mapping = autoload("conjure.mapping")
local net = autoload("conjure.net")
local text = autoload("conjure.text")
local ts = autoload("conjure.tree-sitter")
local extract = autoload("conjure.extract")
local cmpl = autoload("conjure.client.common-lisp.completions")
local util = autoload("conjure.util")

local M = {}

M["buf-suffix"] = ".lisp"
M["comment-prefix"] = "; "
M["form-node?"] = ts["node-surrounded-by-form-pair-chars?"]
M["comment-node?"] = function(node)
    if not node then
        return false
    end
    local ok, txt = pcall(vim.treesitter.get_node_text, node, 0)
    return ok and txt and txt:match("^%(%s*comment[%s%)]") ~= nil
end

config.merge({
    client = {
        common_lisp = {
            swank = {
                connection = {
                    default_host = "127.0.0.1",
                    default_port = "4005",
                },
                enable_completions = true,
                auto_start = true,
            },
        },
    },
})

if config["get-in"]({ "mapping", "enable_defaults" }) then
    config.merge({
        client = {
            common_lisp = {
                swank = {
                    mapping = {
                        connect = "cc",
                        disconnect = "cd",
                        interrupt = "ci",
                        load_system = "sl",
                        macroexpand = "mx",
                    },
                },
            },
        },
    })
end

local state = client["new-state"](function()
    return {
        conn = nil,
        ["eval-id"] = 0,
        pending = {},
        ["swank-job"] = nil,
    }
end)

M.context = function()
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local lines = vim.api.nvim_buf_get_lines(0, 0, line, false)
    for i = #lines, 1, -1 do
        local l = lines[i]
        local pkg = l:match("%(%s*in%-package%s+(.-)[%s){]")
            or l:match("%(%s*defpackage%s+(.-)[%s){]")
            or l:match("%(%s*[%w%-_]*:?define%-package%s+(.-)[%s){]")
        if pkg and pkg ~= "" then
            return pkg
        end
    end
    return nil
end

local function escape_lisp_string(s)
    return s:gsub("\\", "\\\\"):gsub('"', '\\"')
end

local function encode_swank(msg)
    local payload = msg .. "\n"
    return string.format("%06x", #payload) .. payload
end

-- Minimal recursive-descent S-expression parser for Swank wire messages.
local function parse_sexp(src, pos)
    local n = #src
    local function skip_ws(i)
        while i <= n do
            local c = src:sub(i, i)
            if c:match("%s") then
                i = i + 1
            elseif c == ";" then
                local nl = src:find("\n", i, true)
                i = nl and (nl + 1) or (n + 1)
            else
                break
            end
        end
        return i
    end

    local function read_val(i)
        i = skip_ws(i)
        if i > n then
            return nil, i
        end
        local c = src:sub(i, i)
        if c == "(" then
            local list = {}
            i = skip_ws(i + 1)
            while i <= n and src:sub(i, i) ~= ")" do
                if src:sub(i, i) == "." and (i + 1 <= n) and src:sub(i + 1, i + 1):match("[%s(]") then
                    i = i + 1
                else
                    local v
                    v, i = read_val(i)
                    table.insert(list, v)
                end
                i = skip_ws(i)
            end
            if i <= n and src:sub(i, i) == ")" then
                i = i + 1
            end
            return list, i
        elseif c == '"' then
            local buf = {}
            i = i + 1
            while i <= n do
                local ch = src:sub(i, i)
                if ch == "\\" and i + 1 <= n then
                    table.insert(buf, src:sub(i + 1, i + 1))
                    i = i + 2
                elseif ch == '"' then
                    i = i + 1
                    break
                else
                    table.insert(buf, ch)
                    i = i + 1
                end
            end
            return table.concat(buf), i
        else
            local start = i
            while i <= n and not src:sub(i, i):match("[%s()\"']") do
                i = i + 1
            end
            local tok = src:sub(start, i - 1)
            local num = tonumber(tok)
            if num ~= nil and tok:match("^[+-]?%d+$") then
                return num, i
            end
            return tok, i
        end
    end

    local val, next_i = read_val(pos or 1)
    return val, next_i
end

local function is_list(v)
    return type(v) == "table"
end

local function is_nil(v)
    return v == nil or v == "nil" or (is_list(v) and #v == 0)
end

local function display_conn_status(status)
    local conn = state("conn")
    if conn then
        log.append({ ("; " .. conn.host .. ":" .. conn.port .. " (" .. status .. ")") }, { ["break?"] = true })
    else
        log.append({ ("; (" .. status .. ")") }, { ["break?"] = true })
    end
end

local function display_stdout(msg)
    if msg and msg ~= "" then
        log.append(text["prefixed-lines"](msg, M["comment-prefix"]))
    end
end

local LISP_INIT = [[
(progn
  (setf swank::*pre-reply-hook*
        (remove-if (lambda (fn)
                     (member fn '(swank::sync-features-to-emacs
                                  swank::sync-indentation-to-emacs)))
                   swank::*pre-reply-hook*))
  (defun swank::conjure-eval (code &optional pkg-name)
    (block wrapped
      (let* ((out (make-string-output-stream))
             (hook (lambda (c next)
                     (declare (ignore next))
                     (format out "~&ERROR (~A): ~A~%" (type-of c) c)
                     (sb-debug:print-backtrace :stream out :count 20)
                     (return-from wrapped
                       (list (get-output-stream-string out) ""))))
             (*debugger-hook* hook)
             (sb-ext:*invoke-debugger-hook* hook)
             (*standard-output* out)
             (*error-output* out)
             (*trace-output* out)
             (target-pkg
               (when (and pkg-name (plusp (length pkg-name)))
                 (or (find-package (string-upcase pkg-name))
                     (let ((sym (ignore-errors
                                  (let ((*package* (find-package :keyword)))
                                    (read-from-string pkg-name)))))
                       (when (or (symbolp sym) (stringp sym))
                         (find-package sym))))))
             (*package*
               (or target-pkg
                   (progn
                     (when (and pkg-name (plusp (length pkg-name)))
                       (format out "~&;; Package ~A not found; evaluating in CL-USER~%" pkg-name))
                     (find-package :cl-user)))))
        (let ((eof '#:eof)
              (vals nil)
              (had-form nil))
          (with-input-from-string (in code)
            (loop for form = (read in nil eof)
                  until (eq form eof)
                  do (setf had-form t
                           vals (multiple-value-list (eval form)))))
          (list (get-output-stream-string out)
                (if (and had-form vals)
                    (format nil "~{~S~^~%~}" vals)
                    "")))))))
]]

local function next_eval_id()
    local id = (state("eval-id") or 0) + 1
    core.assoc(state(), "eval-id", id)
    return id
end

local function write_packet(conn, raw_sexp, cb)
    local id = next_eval_id()
    if cb then
        state("pending")[id] = cb
    end
    local frame = string.format("(:emacs-rex %s \"CL-USER\" t %d)", raw_sexp, id)
    conn.sock:write(encode_swank(frame))
    return id
end

local function send_rex(raw_sexp, cb)
    local conn = state("conn")
    if not conn then
        log.append({ "; No connection" })
        return nil
    end
    if not conn.ready then
        table.insert(conn.early_queue, { raw_sexp = raw_sexp, cb = cb })
        return nil
    end
    return write_packet(conn, raw_sexp, cb)
end

M.disconnect = function()
    local conn = state("conn")
    if not conn then
        return
    end
    display_conn_status("disconnected")
    conn.destroy()
    core.assoc(state(), "conn", nil)
    core.assoc(state(), "pending", {})
end

local function handle_swank_packet(conn, packet_str)
    local msg = parse_sexp(packet_str, 1)
    if not is_list(msg) then
        return
    end
    local kind = msg[1]
    if kind == ":return" then
        local payload = msg[2]
        local id = msg[3]
        local cb = id and state("pending")[id] or nil
        if id then
            state("pending")[id] = nil
        end
        if cb then
            cb(payload)
        end
    elseif kind == ":write-string" then
        display_stdout(msg[2])
    elseif kind == ":debug-condition" or kind == ":background-message" then
        if type(msg[2]) == "string" then
            display_stdout(msg[2])
        elseif type(msg[3]) == "string" then
            display_stdout(msg[3])
        end
    end
end

local function start_swank_server(host, port, on_ready)
    if state("swank-job") and vim.fn.jobwait({ state("swank-job") }, 0)[1] == -1 then
        return
    end
    local connected = false
    local job = vim.fn.jobstart({
        "sbcl",
        "--noinform",
        "--disable-debugger",
        "--eval", "(ql:quickload :swank :silent t)",
        "--eval", string.format('(format t "CONJURE-SWANK-PORT=~A~%%" (swank:create-server :port %d :dont-close t))', tonumber(port)),
        "--eval", "(finish-output)",
    }, {
        detach = false,
        on_stdout = function(_, data)
            if connected or not data then
                return
            end
            for _, line in ipairs(data) do
                if line:match("CONJURE%-SWANK%-PORT=") then
                    connected = true
                    vim.schedule(on_ready)
                    return
                end
            end
        end,
    })
    core.assoc(state(), "swank-job", job)
end

M.connect = function(opts)
    opts = opts or {}
    local host = opts.host or config["get-in"]({ "client", "common_lisp", "swank", "connection", "default_host" })
    local port = opts.port or config["get-in"]({ "client", "common_lisp", "swank", "connection", "default_port" })

    if state("conn") then
        M.disconnect()
    end

    local buf = ""
    local conn
    conn = net.connect({
        host = host,
        port = tonumber(port),
        cb = client["schedule-wrap"](function(err)
            if err then
                if opts["auto-start?"] and err:match("ECONNREFUSED")
                    and config["get-in"]({ "client", "common_lisp", "swank", "auto_start" }) then
                    core.assoc(state(), "conn", nil)
                    start_swank_server(host, port, function()
                        M.connect({ host = host, port = port })
                    end)
                    return
                end
                display_conn_status(err)
                M.disconnect()
                return
            end

            conn.sock:read_start(client["schedule-wrap"](function(read_err, chunk)
                if read_err or not chunk then
                    if read_err then
                        display_conn_status(read_err)
                    end
                    M.disconnect()
                    return
                end
                buf = buf .. chunk
                while #buf >= 6 do
                    local len = tonumber(buf:sub(1, 6), 16)
                    if not len then
                        buf = ""
                        break
                    end
                    if #buf < 6 + len then
                        break
                    end
                    local pkt = buf:sub(7, 6 + len)
                    buf = buf:sub(7 + len)
                    handle_swank_packet(conn, pkt)
                end
            end))

            local init_form = string.format('(swank:eval-and-grab-output "%s")', escape_lisp_string(LISP_INIT))
            write_packet(conn, init_form, function()
                conn.ready = true
                if not opts["silent?"] then
                    display_conn_status("connected")
                end
                local q = conn.early_queue
                conn.early_queue = {}
                for _, item in ipairs(q) do
                    write_packet(conn, item.raw_sexp, item.cb)
                end
            end)
        end),
    })
    conn.ready = false
    conn.early_queue = {}
    core.assoc(state(), "conn", conn)
end

local function ensure_conn()
    if not state("conn") then
        M.connect({ ["silent?"] = true, ["auto-start?"] = true })
    end
end

local function handle_eval_reply(payload, opts)
    if not is_list(payload) then
        return
    end
    if payload[1] == ":ok" and is_list(payload[2]) then
        local stdout = payload[2][1]
        local result = payload[2][2]
        if type(stdout) == "string" then
            display_stdout(stdout)
        end
        if type(result) == "string" and result ~= "" then
            if opts["on-result"] then
                opts["on-result"](result)
            end
            if not opts["passive?"] then
                log.append(text["split-lines"](result))
            end
        elseif (not stdout or stdout == "") and not opts["passive?"] then
            log.append({ "; No value" })
        end
    elseif payload[1] == ":abort" then
        local msg = type(payload[2]) == "string" and payload[2] or "aborted"
        display_stdout("ERROR: " .. msg)
    end
end

M["eval-str"] = function(opts)
    ensure_conn()
    if not opts.code or opts.code == "" then
        return
    end
    local ctx = (opts.context and opts.context ~= "") and opts.context or "CL-USER"
    local raw = string.format(
        '(swank::conjure-eval "%s" "%s")',
        escape_lisp_string(opts.code),
        escape_lisp_string(ctx)
    )
    send_rex(raw, function(payload)
        handle_eval_reply(payload, opts)
    end)
end

M["eval-file"] = function(opts)
    ensure_conn()
    local escaped = escape_lisp_string(opts["file-path"] or "")
    return M["eval-str"](core.assoc(opts, "code", string.format('(load #p"%s")', escaped)))
end

M["doc-str"] = function(opts)
    ensure_conn()
    return M["eval-str"](core.update(opts, "code", function(sym)
        return "(describe '" .. sym .. ")"
    end))
end

local function jump_to_location(file, position)
    vim.cmd.edit(vim.fn.fnameescape(file))
    if type(position) == "number" and position > 0 then
        local line = vim.fn.byte2line(position)
        if line and line > 0 then
            local line_start = vim.fn.line2byte(line)
            local col = math.max(0, position - line_start)
            vim.api.nvim_win_set_cursor(0, { line, col })
            vim.cmd("normal! zz")
        end
    end
end

local function parse_location_entry(entry)
    if not is_list(entry) or #entry < 2 then
        return nil
    end
    local dspec = type(entry[1]) == "string" and entry[1] or "definition"
    local loc = entry[2]
    if not is_list(loc) or loc[1] ~= ":location" then
        return nil
    end
    local file, pos
    for i = 2, #loc do
        local field = loc[i]
        if is_list(field) then
            if field[1] == ":file" and type(field[2]) == "string" then
                file = field[2]
            elseif field[1] == ":position" and type(field[2]) == "number" then
                pos = field[2]
            end
        end
    end
    if file then
        return { dspec = dspec, file = file, position = pos }
    end
    return nil
end

M["def-str"] = function(opts)
    ensure_conn()
    if not opts.code or opts.code == "" then
        return
    end
    local ctx = (opts.context and opts.context ~= "") and opts.context or "CL-USER"
    local form = string.format(
        '(let ((swank::*buffer-package* (or (find-package (let ((*package* (find-package :keyword))) (ignore-errors (read-from-string "%s")))) (find-package :cl-user))) (swank::*buffer-readtable* *readtable*)) (swank:find-definitions-for-emacs "%s"))',
        escape_lisp_string(ctx),
        escape_lisp_string(opts.code)
    )
    send_rex(form, function(payload)
        if not is_list(payload) or payload[1] ~= ":ok" then
            log.append({ "; Could not look up definition for " .. opts.code })
            return
        end
        local defs = {}
        if is_list(payload[2]) then
            for _, entry in ipairs(payload[2]) do
                local loc = parse_location_entry(entry)
                if loc then
                    table.insert(defs, loc)
                end
            end
        end
        if #defs == 0 then
            log.append({ "; No definition found for " .. opts.code })
        elseif #defs == 1 then
            jump_to_location(defs[1].file, defs[1].position)
        else
            vim.ui.select(defs, {
                prompt = "Go to definition:",
                format_item = function(item)
                    return item.dspec .. "  (" .. vim.fn.fnamemodify(item.file, ":~:.") .. ")"
                end,
            }, function(choice)
                if choice then
                    jump_to_location(choice.file, choice.position)
                end
            end)
        end
    end)
end

M.completions = function(opts)
    local prefix = opts.prefix or ""
    local static = {}
    if config["get-in"]({ "client", "common_lisp", "swank", "enable_completions" }) then
        static = cmpl["get-static-completions"](prefix)
    end
    if not state("conn") or not state("conn").ready then
        return opts.cb(static)
    end
    local ctx = (opts.context and opts.context ~= "") and opts.context or "CL-USER"
    local form = string.format(
        '(swank:simple-completions "%s" "%s")',
        escape_lisp_string(prefix),
        escape_lisp_string(ctx)
    )
    send_rex(form, function(payload)
        local dynamic = {}
        if is_list(payload) and payload[1] == ":ok" and is_list(payload[2]) and is_list(payload[2][1]) then
            for _, item in ipairs(payload[2][1]) do
                if type(item) == "string" then
                    table.insert(dynamic, item)
                end
            end
        end
        opts.cb(util["ordered-distinct"](core.concat(static, dynamic)))
    end)
end

M.interrupt = function()
    local conn = state("conn")
    if not conn then
        log.append({ "; No connection" })
        return
    end
    conn.sock:write(encode_swank("(:emacs-interrupt t)"))
    log.append({ "; Sent interrupt to Swank" })
end

M["load-system"] = function(buf, name)
    local path = vim.api.nvim_buf_get_name(buf)
    local dir = (path ~= "" and vim.fs.dirname(path)) or vim.fn.getcwd()
    local asd = vim.fs.find(function(f)
        return f:match("%.asd$") ~= nil
    end, { upward = true, path = dir })[1]

    local default_sys = asd and vim.fn.fnamemodify(asd, ":t:r") or ""
    local function eval_load(sys)
        if not sys or sys == "" then
            return
        end
        local sys_name = sys:gsub("^:", "")
        local code
        if asd then
            code = string.format(
                '(progn (unless (asdf:find-system :%s nil) (pushnew #p"%s/" asdf:*central-registry* :test #\'equal)) (ql:quickload :%s))',
                sys_name,
                escape_lisp_string(vim.fs.dirname(asd)),
                sys_name
            )
        else
            code = string.format("(ql:quickload :%s)", sys_name)
        end
        require("conjure.eval")["eval-str"]({
            code = code,
            context = "CL-USER",
            origin = "load-system",
        })
    end

    if name and name ~= "" then
        eval_load(name)
    else
        vim.ui.input({ prompt = "Load ASDF system: ", default = default_sys }, eval_load)
    end
end

M.macroexpand = function()
    local form = extract.form({})
    if not form or not form.content then
        return
    end
    local ctx = M.context() or "CL-USER"
    local code = string.format("(pprint (macroexpand-1 '%s))", form.content)
    require("conjure.eval")["eval-str"]({
        code = code,
        context = ctx,
        origin = "macroexpand",
    })
end

M["on-filetype"] = function()
    local buf = vim.api.nvim_get_current_buf()
    local function map_cfg(k)
        return config["get-in"]({ "client", "common_lisp", "swank", "mapping", k })
    end

    mapping.buf("CommonLispConnect", map_cfg("connect"), function()
        M.connect({})
    end, { desc = "Connect to a Swank REPL" })

    mapping.buf("CommonLispDisconnect", map_cfg("disconnect"), M.disconnect, {
        desc = "Disconnect from the Swank REPL",
    })

    mapping.buf("CommonLispInterrupt", map_cfg("interrupt"), M.interrupt, {
        desc = "Interrupt the current Swank evaluation",
    })

    mapping.buf("CommonLispMacroexpand", map_cfg("macroexpand"), M.macroexpand, {
        desc = "Macroexpand-1 the current form",
    })

    mapping.buf("LoadSystem", map_cfg("load_system"), function(opts)
        M["load-system"](buf, opts and opts.args or nil)
    end, {
        desc = "Quickload nearest ASDF system",
        ["command-opts"] = { nargs = "?" },
    })
end

M["on-load"] = function()
    if config["get-in"]({ "client", "common_lisp", "swank", "enable_completions" }) then
        cmpl["get-static-completions"]()
    end
    M.connect({ ["auto-start?"] = true })
end

M["on-exit"] = function()
    M.disconnect()
    local job = state("swank-job")
    if job and vim.fn.jobwait({ job }, 0)[1] == -1 then
        vim.fn.jobstop(job)
    end
end

return M
