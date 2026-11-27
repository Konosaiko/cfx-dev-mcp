fx_version 'cerulean'
game 'rdr3'
rdr3_warning 'I acknowledge that this is a prerelease build of RedM, and I am aware my resources *will* become incompatible once RedM ships.'
lua54 'yes'

name 'claude_bridge'
description 'Pont local entre Claude Code (MCP redm-local) et le serveur : statut, logs console, ensure/restart.'
version '0.1.0'

server_only 'yes'
server_script 'server.lua'
