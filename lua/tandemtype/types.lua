---@meta

-------------------------------------------------------------------------------
-- Aliases                                                                   --
-------------------------------------------------------------------------------

--- Zero-based row and UTF-8 byte column
---@alias tandemtype.point [integer, integer]
---@alias tandemtype.edit [tandemtype.point, tandemtype.point, string]

-------------------------------------------------------------------------------
-- Config                                                                    --
-------------------------------------------------------------------------------

---@class tandemtype.options
---@field name? string
---@field bind? string
---@field cmd? string
---@field auto_build? boolean

-------------------------------------------------------------------------------
-- State                                                                     --
-------------------------------------------------------------------------------

---@class tandemtype.batch
---@field first integer
---@field last integer
---@field inline boolean
---@field spans [integer, integer, integer][] Offset, removed, added

---@class tandemtype.document
---@field id integer
---@field buf integer
---@field label string
---@field path? string
---@field size integer
---@field generation integer
---@field synced integer
---@field applying? boolean
---@field batch? tandemtype.batch

---@class tandemtype.virtualedit
---@field win integer
---@field buf integer
---@field previous string
---@field applied string

---@class tandemtype.session
---@field host boolean
---@field docs tandemtype.document[]
---@field buffers table<integer, tandemtype.document>
---@field channel integer
---@field group integer
---@field first? integer
---@field path? string
---@field peer? string
---@field invite? string
---@field code? string
---@field invalid? boolean
---@field timer? uv.uv_timer_t
---@field insert_cursor? boolean
---@field inserting? boolean
---@field follow? integer
---@field remote? integer
---@field mark? integer
---@field caret? integer
---@field virtualedit? tandemtype.virtualedit
