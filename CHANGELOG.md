# Changelog

All notable changes to iro are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and iro uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Search across the whole project with `Alt+F` (or `Ctrl+Shift+F` where the terminal passes it on; `find_in_files` in `keys`, `:grep` in Vim mode). Matching lines appear while you type, including unsaved text in open tabs, and Enter jumps to the spot. Follows `.gitignore` in git repositories, supports regex with `Alt+R`, starts with the current selection and remembers the last search. Binary files and files over 16 MB are skipped.

## [0.5.0] - 2026-12-27

### Added
- Jump between git changes with `Alt+N` (next change) and `Alt+P` (previous change), wrapping cleanly across the file (`next_change` / `prev_change` in `keys`, also in the command palette).
- Per-file cursor position memory: iro remembers the last line and column of each opened file in `$XDG_STATE_HOME/iro/positions` (up to 200 entries, skipping `/var/tmp` and git commit templates) and returns there on reopen. Explicit `+LINE` / `file:LINE` targets always win, and `remember_position = false` disables it.
- Built-in Lua syntax validation in Config Guard: `.lua` files (including `hyprland.lua` and `init.lua`) and `#!/usr/bin/env lua` scripts are parsed with Lua 5.4 before saving — without executing any code — and warn with the line number on syntax errors.
- Automatic syntax detection for piped input (`iro -`): recognizes shebangs, diffs (`git diff` / `git show`), JSON, YAML, HTML/XML and systemd units (`systemctl cat`) from their content.
- Live selection counter in the status bar showing selected characters (and lines for multi-line selections).
- Jump to the matching bracket with `Alt+B` (`matching_bracket` / `gegenklammer` in `keys`, also in the command palette), works outside Vim mode too.
- Read-only view mode (`iro -v` / `--view`): opens files or piped input read-only without acquiring a file lock, so configs can be inspected safely.
- Regex find and replace (`Alt+R` in the find or replace prompt toggles POSIX Extended Regular Expressions, shown as a `.*` badge). Replacements expand capture groups `\1`..`\9` (plus `\0` for the whole match and `\\` for a literal backslash) for both single matches and "All", and invalid patterns report an error instead of crashing.
- Non-UTF-8 text files (Latin-1 / Windows-1252) now open read-only with a warning instead of being refused, so legacy configs and logs stay readable; Ctrl+S converts and saves them as UTF-8 after confirming (with the original kept in local history), and F12 saves a UTF-8 copy. True binary files (NUL bytes, UTF-16 BOMs or heavy control bytes) are still refused.

### Fixed
- Opening piped text together with a file (`command | iro - file`) no longer crashes.
- `+LINE` before `--` (`iro +42 -- -file`) now applies to the file that follows instead of being ignored.
- `iro --help` (`-h`) and `iro --version` now write to standard output instead of standard error, so piping them to `less` or `grep` works.

## [0.4.0] - 2026-12-13

### Added
- Read text from a pipe with `iro -` (`journalctl -b | iro -`). It opens as an unnamed tab that counts as unsaved, and `+LINE` works as with files. Its crash backup stays in RAM, as for secrets, since piped text may be one.
- Open a file at a line from the command line: `iro +42 file` and `iro +42,7 file` (as in nano and vim, used by `less` and other tools calling `$EDITOR`), and `iro file:42:7` for locations from compiler or `rg` output. A file whose name really ends in `:42` still opens as is, and `--` ends option parsing. Previously `+42` was opened as a new file of that name.
- Optional Vim modal editing mode (`vim_mode = true` in `init.lua`, on the settings page or in the command palette): Normal, Insert and Visual (`v`/`V`) modes with `hjkl`, word/line/file motions, counts, `dd`/`yy`/`cc`/`p`, `>>`/`<<`, text objects (`ciw`, `di"`, `ci(`), `/` search and `:w`/`:q`/`:wq` commands.
- Custom color schemes can now be defined via `themes = { my_theme = { base = "mohawk", accent = "#00FFAA", … } }` in `init.lua` and cycled directly on the settings page.
- Health check (`iro --health` and "Health check" in the command palette): reports `init.lua` status, terminal mode, optional helpers (`git`, `wl-paste`, `gio`, `zoxide`) and Config Guard validators.
- Settings locked by `init.lua` now show the line number where they are set (`init.lua:8`), and pressing `O` on the settings page opens `init.lua` right at that line.
- Hex color literals (`#RRGGBB`, `#RRGGBBAA`, `rgb(RRGGBB)`, `rgba(RRGGBBAA)`) are highlighted directly in their own color with automatic contrast (`color_preview = false` disables it).

### Fixed
- File tree (Ctrl+B): parent folders can now also be reached with the Left arrow at the top level or by moving Up onto the folder header and pressing Enter, and the Backspace hint now fits on 80-column terminals.
- The status bar now shortens its right side step by step on narrow terminals instead of hiding the cursor position.
- Saving a new file or using "Save as" now adds it to the recent-files list.
- Pressing `A` no longer cancels English confirmation prompts.

## [0.3.0] - 2026-11-27

First public release.

### Added
- Config Guard: validates known configs (`fstab`, `sudoers`, `sshd_config`,
  `systemd` units, shell scripts, JSON, and JSONC with comments as in VS Code
  settings, `tsconfig.json` or Waybar) before saving and checks Hyprland
  configs via `hyprctl configerrors` once Hyprland has reloaded them
  (`config_guard = false` disables it). Works for copies opened through
  `sudoedit` and `visudo` too.
- Toggle comment (Ctrl+K) in CSS and HTML wraps each line in `/* … */` or
  `<!-- … -->` and leaves lines alone that already contain a closing marker,
  since block comments cannot be nested.
- Automatic gear shifting: opening the file tree, a second tab, split view or
  file search in Blade shifts up to Forge (`auto_gear = false` disables it).
- Local history of earlier file versions: the last 20 per file, Alt+R brings one back.
- A file already open in another iro opens read-only and names that iro's PID,
  also when it is opened through a symlink.
- Files changed by another program reload when you return to iro, if the tab has
  no unsaved changes. Otherwise iro warns, and the overwrite question can load the
  file from disk instead.
- Closing the terminal window, logging out or `killall iro` (SIGHUP, SIGTERM)
  backs up unsaved changes at once and restores the terminal. The next start
  offers to recover them.

### Changed
- A file opened through a symlink keeps the link's name in the tab and title,
  wherever it was opened from. Lock and "already open" checks still treat link
  and target as one file.
- Command palette, file search, version history and word completion now share
  the same card styling (tinted background, title bar, accent selection marker
  and mouse hover) as the main menu and settings page.
- Saving keeps owner, group, mode, ACLs, hard links and symlinks intact, even a
  symlink to a file that does not exist yet.
- iro only wakes up when there is work to do.
- External helpers (`git`, `wl-paste`, `gio`, `zoxide`) time out after two
  seconds so a stuck clipboard or dead mount cannot freeze iro.

### Security
- Crash-recovery backups of secrets (keys, owner-only files, `sudoedit`
  copies) are kept in RAM (`$XDG_RUNTIME_DIR`) instead of on disk.
- Secret detection for history and backups ignores case (`.ENV`, `server.KEY`)
  and follows symlinks to the real file.
- The config sandbox no longer offers `print` and `string.dump`.
- Pattern matching in `init.lua` (`string.find`, `match`, `gmatch`, `gsub`) now
  counts toward the step limit.
- `init.lua` can no longer hang iro: metatables with `__gc` are refused, and a
  config that keeps catching the step limit with `pcall` is stopped.

[Unreleased]: https://github.com/mantantis/iro/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/mantantis/iro/releases/tag/v0.5.0
[0.4.0]: https://github.com/mantantis/iro/releases/tag/v0.4.0
[0.3.0]: https://github.com/mantantis/iro/releases/tag/v0.3.0
