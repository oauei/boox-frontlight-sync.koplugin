-- Luacheck configuration for KOReader Boox Frontlight Sync plugin (Lua 5.1 / LuaJIT)
std = "luajit"
max_line_length = false

globals = {
    "G_reader_settings",
}

unused_args = true
self = false
ignore = {
    "212/_.*",
    "213/_.*",
}
