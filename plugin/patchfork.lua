vim.api.nvim_create_user_command("PatchforkLink", function(args)
  require("patchfork").link(args.fargs)
end, { nargs = "*", desc = "Link Patchfork to an existing agent session" })

vim.api.nvim_create_user_command("PatchforkEdit", function(args)
  require("patchfork").edit(args.line1, args.line2, args.range == 2)
end, { range = true, desc = "Send an edit to a fork of the linked session" })

vim.keymap.set("n", "<Plug>(PatchforkEdit)", "<Cmd>PatchforkEdit<CR>", { silent = true })
vim.keymap.set("x", "<Plug>(PatchforkEdit)", function()
  require("patchfork").visual()
end, { silent = true })
