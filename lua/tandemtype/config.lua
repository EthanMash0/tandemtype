---@class tandemtype.config
local M = {}

---@type tandemtype.options
M.defaults = {
	name = vim.env.USER or 'Guest',
	bind = '127.0.0.1:0',
}

---@type tandemtype.options
M.options = vim.deepcopy(M.defaults)

---
---@param opts tandemtype.options?
function M.setup(opts)
	M.options = vim.tbl_extend('force', M.options, opts or {})
	require('tandemtype.daemon').setup(M.options)
end

return M
