fx_version 'cerulean'
games { 'gta5', 'rdr3' }
rdr3_warning 'I acknowledge that this is a prerelease build of RedM, and I am aware my resources *will* become incompatible once RedM ships.'
lua54 'yes'

name 'claude_bridge'
description 'Local bridge for the cfx-dev-mcp MCP server: status, console logs, ensure/restart, game context (FiveM and RedM).'
version '0.7.0'

server_script 'server.lua'
client_script 'client.lua'
