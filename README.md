# Claude Code Config Backup

Backup of `~/.claude` user configuration. Backed up: 2026-06-22.

## What's Here

| Path | Contents |
|------|----------|
| `config/CLAUDE.md` | Global instructions for all projects |
| `config/settings.json.template` | Settings template (secrets redacted) |
| `config/settings.local.json` | Local permission overrides |
| `config/statusline.sh` | Status line shell script |
| `skills/` | 140 custom skill files |
| `agents/` | 33 custom agent definitions |
| `commands/` | 148 custom slash commands |
| `hooks/` | Hook configurations |
| `rules/` | Global rule files |
| `plans/` | Saved plan files |
| `plugins-meta/` | Plugin config files (no binaries) |
| `PLUGINS.md` | Full plugin list with reinstall commands |

## Restore Instructions

### 1. Fresh Claude Code install (if needed)
```bash
npm install -g @anthropic-ai/claude-code
```

### 2. Copy config files
```powershell
# On Windows PowerShell
$src = "path\to\this\repo"
$dest = "$env:USERPROFILE\.claude"

# Core config
Copy-Item "$src\config\CLAUDE.md" "$dest\" -Force
Copy-Item "$src\config\settings.local.json" "$dest\" -Force
Copy-Item "$src\config\statusline.sh" "$dest\" -Force

# Directories
foreach ($d in @("skills","agents","commands","hooks","rules","plans")) {
    Copy-Item "$src\$d" "$dest\$d" -Recurse -Force
}
```

### 3. Restore settings.json
- Copy `config/settings.json.template` to `~/.claude/settings.json`
- Replace `YOUR_FIGMA_API_KEY` with your real Figma API key
- Add any other API keys you use

### 4. Reinstall plugins
See `PLUGINS.md` for all install commands.

### 5. Re-login
```bash
claude login
```

## Security Notes

- `settings.json` (real file with secrets) is in `.gitignore` — never committed
- `.credentials.json` is in `.gitignore` — never committed
- `memory.db` is excluded (large binary, session-specific)
- If this repo is public, verify no secrets leaked: `git log --all -p | grep -i "sk-"` 
