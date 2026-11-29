return {
    "Olical/conjure",
    init = function()
        -- `g:conjure#filetypes`
        vim.api.nvim_set_var("conjure#filetypes", { "clojure", "lisp", "fennel" })
        vim.api.nvim_set_var("conjure#filetype#lisp", "user.conjure_cl")
    end,
}
