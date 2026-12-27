<div align="center">

<img src="src/logo.png" alt="iro logo" width="220">

# iro

**Instant · Riced · Operator**

*A modeless terminal editor that looks good, stays out of your way and never loses your work.*

![Status](https://img.shields.io/badge/status-early%20alpha-orange)
[![CI](https://github.com/mantantis/iro/actions/workflows/ci.yml/badge.svg)](https://github.com/mantantis/iro/actions/workflows/ci.yml)
![Zig](https://img.shields.io/badge/Zig-0.17-f7a41d?logo=zig&logoColor=white)
![Lua](https://img.shields.io/badge/config-Lua%205.4-2c2d72?logo=lua&logoColor=white)
![Platform](https://img.shields.io/badge/platform-Linux-informational?logo=linux&logoColor=white)
![Made on Arch](https://img.shields.io/badge/made%20on-Arch-1793D1?logo=archlinux&logoColor=white)
![Best in kitty](https://img.shields.io/badge/best%20in-kitty-informational)
![License](https://img.shields.io/badge/license-GPL--3.0--or--later-blue)

</div>

<p align="center">
  <img src="assets/demo.gif" alt="iro demo: start screen, fuzzy file search, Blade mode with Config Guard, automatic Forge shift, live themes and About screen" width="880">
</p>

> **Early alpha.** iro is young, moves fast and is used daily on exactly one Arch
> laptop so far. It has a test suite, but no track record yet. For configs that
> can lock you out of your own machine, keep your old editor within reach until
> iro has earned your trust.

## What is iro?

iro is a terminal editor for people who want **micro's simplicity** with the
**comfort of a modern GUI editor**, and who care how their terminal looks.

You open a file and type. There are no modes to learn and no plugin manager to
feed. Ctrl+S saves, Ctrl+Q quits, the mouse just works, and everything else is
one keystroke or one menu away.

*The name:* **色** (*iro*) is Japanese for “color, style”, a fitting word for a riced editor.

### What iro is not

iro is not trying to replace Neovim, Helix or Emacs. If you live inside a
carefully tuned modal setup with forty plugins, keep it. You have earned it.
iro aims at the space between *“nano, but I'm sad”* and *“I'm configuring my
editor instead of using it.”* (Though if your fingers refuse to unlearn `hjkl`,
`dd` and `:wq`, flip `vim_mode = true` in Settings — modal muscle memory without
the forty-plugin tax.)

## Why iro?

### ⚙️ Two gears, same keys

Most editing is one of two jobs, so iro has two gears:

| | Gear | Motto | What you get |
|---|---|---|---|
| ✂️ | **Blade** | *Get in. Cut. Get out.* | **Config edit mode: simple and fast.** Just the text, nothing running in the background. Perfect for a quick fix to `hyprland.lua` or `/etc/fstab`. |
| ⚒️ | **Forge** | *Heat up. Hammer. Ship it.* | File tree, minimap, git gutter, search across files and their contents. For actually writing code. |

iro **picks the gear for you**: open a file and you land in Blade, open a folder
(or nothing at all) and you land in Forge. Ask for the file tree, a second tab,
split view, file or project search while in Blade and iro shifts up to Forge on its own.
Alt+G switches at any time, and the keys never change between gears.

### 🎨 Riced by default, quiet when it matters

- **Follows your wallpaper.** iro reads the terminal's own palette, so when your
  wallpaper tool recolors the terminal, iro recolors with it. Live.
- **16 built-in themes** if you prefer a fixed look, including two retro ones
  (green phosphor and amber CRT), plus your own custom themes in `init.lua`.
- Cursor line, git gutter, indent guides, bracket pairs, live hex color previews,
  a **Braille minimap**, smooth little animations and Nerd Font icons.
- **kitty native.** Logo on the start screen, every key combo. Other terminals get
  the plain cut.
- **Idle means idle.** No redraws, no busy loops, just a wallpaper sync every
  ten seconds.
- Everything can be switched off individually. Tasteful is the point, not a
  fairground.

### 🛟 Paranoid about your data

- **Config Guard:** before saving known system and dotfile configs (`fstab`,
  `sudoers`, `sshd_config`, `systemd` units, shell scripts, JSON/JSONC and Lua),
  iro checks the draft with the matching tool (`findmnt --verify`, `visudo -cf`,
  `sshd -t`, `systemd-analyze verify`, `bash -n`/`sh -n`, built-in JSON and Lua 5.4
  syntax parser) and warns before writing broken syntax. Hyprland configs are
  also checked with `hyprctl configerrors` once Hyprland has reloaded them after
  saving.
- **Atomic saves:** write to a temporary file, sync, then rename. A crash mid-save
  leaves the old file intact. Permissions, owner and group, ACLs and symlinks
  survive. Hard-linked files are written in place, so their links hold.
- **Crash recovery:** unsaved work, even in tabs without a file name, is backed
  up within two seconds and offered back after a crash or a closed terminal.
  Backups of secrets stay in RAM and are gone after logout.
- **Earlier versions:** before every save, the old state goes into a local history,
  the last 20 per file. Alt+R brings one back. Secrets get no copies.
- **Changed on disk?** Come back to iro and untouched tabs are already up to date.
  With unsaved work, iro warns you and lets you pick: overwrite, or load the disk
  version.
- **Open twice?** The second iro only reads along, so neither overwrites the other.
  No stale-lock nagging after a crash.
- **Not UTF-8?** Latin-1 and Windows-1252 text files still open read-only with a
  warning, so legacy configs and logs stay readable; Ctrl+S converts and saves as
  UTF-8 after confirming (or F12 saves a UTF-8 copy). True binary files stay
  closed, and files above 256 MB are deliberately refused.
- “Save as” never silently replaces an existing file.

### 🔒 Secure by design

- **Trojan Source detection:** invisible characters that flip the reading
  direction or hide text are shown as red markers.
- Control characters in file names and contents never reach your terminal raw.
- The Lua config runs **on a leash**: it can compute and read environment
  variables, but cannot start programs, touch files or load code. It is only ever
  read from iro's own config folder, never from a project you just cloned.
- Always built in Zig's safe mode, with runtime checks left on.

### ⚡ Small and fast

- **About 2 MB** stripped binary, logo included. Runtime dependencies: libc and Lua.
- **Under 5 MB of RAM** with a 4,000-line source file open.
- **File search across ~350,000 files in 40–75 ms** (warm cache), indexed in the
  background on all cores, with typo tolerance. `hyprlnad` still finds `hyprland.lua`.

### 🔋 Batteries included, no plugins

iro deliberately has **no plugin system and no extensions**. What it does, it does
out of the box, and it all ships, gets tested and breaks together. The upside:
nothing to install, nothing to update, no config archaeology after a year away.

## Features at a glance

- **Editing:** word-wise undo/redo, find and replace (including POSIX-ERE regex
  with `Alt+R` and `\1…\9` backreferences), word completion, soft wrap, toggle
  comment, indent/outdent, duplicate and move lines, multiple tabs, split view.
- **Optional Vim mode** (`vim_mode = true` or Esc → Settings): modeless by default,
  modal on demand — Normal, Insert and Visual (`v`/`V`) modes with `hjkl`,
  word/line/file motions, counts, `dd`/`yy`/`p`, `>>`/`<<`, text objects (`ciw`,
  `di"`, `ci(`), `/` search and `:wq`.
- **Navigation:** clickable file tree with create/rename/trash, command palette with
  fuzzy search, project-aware file search (Ctrl+O, press again for your whole
  home), project-wide text search with live results (Alt+F, honors `.gitignore`,
  sees unsaved text, regex with Alt+R), folder jumps via zoxide, git hunk jumps (Alt+N / Alt+P), per-file cursor
  position memory (`+LINE` always wins).
- **Syntax colors for 29 languages,** from Shell, Hyprland and kitty configs to
  Zig, Rust, C/C++, Python, Go, JS/TS, Lua, Nix and Markdown.
- **Point-and-click settings page** (Esc → Settings) with live theme preview, or
  plain Lua in `init.lua` if you prefer text.
- **Built-in help** (Alt+H) and a hint bar that shows the keys that matter right now.
- **English and German UI,** following your system language.

## Installation

### Pre-built binaries (Linux, zero dependencies)

Static `x86_64` and `aarch64` Linux binaries (musl + embedded Lua 5.4, no runtime
dependencies) are attached to every [GitHub Release](https://github.com/mantantis/iro/releases/latest),
along with `SHA256SUMS` and GitHub build provenance attestations:

```sh
VERSION=v0.5.0
curl -LO "https://github.com/mantantis/iro/releases/download/$VERSION/iro-$VERSION-x86_64-linux-musl.tar.gz"
curl -LO "https://github.com/mantantis/iro/releases/download/$VERSION/SHA256SUMS"
sha256sum --ignore-missing -c SHA256SUMS
tar -xzf "iro-$VERSION-x86_64-linux-musl.tar.gz"
install -Dm755 "iro-$VERSION-x86_64-linux-musl/iro" ~/.local/bin/iro
```

For ARM64, replace `x86_64-linux-musl` with `aarch64-linux-musl`. You can also
verify the build provenance with `gh attestation verify iro-$VERSION-x86_64-linux-musl.tar.gz -R mantantis/iro`.

### Building from source

You need **Zig 0.17.x** (pinned on purpose) and **Lua 5.4**.

```sh
git clone https://github.com/mantantis/iro.git
cd iro
zig build --prefix ~/.local    # installs ~/.local/bin/iro
```

On Arch there is also a `PKGBUILD`: `makepkg -si`.

Optional at runtime: `wl-clipboard` (Wayland clipboard), `glib2` (trash),
`zoxide` (Alt+Z), `git` (git gutter), a Nerd Font (icons).

For root-owned system configs, use `SUDO_EDITOR=iro sudoedit /etc/fstab` instead
of `sudo iro` — your config and theme stay intact and iro never runs as root.

iro works as `$EDITOR` for other tools: `iro +42 file` and `iro +42,7 file` open
at a line (and column), like nano and vim, so `less` (key `v`) lands right there.
`iro src/main.zig:42:7` takes a location straight from a compiler error or `rg` output.
`journalctl -b | iro -` reads a pipe into an unnamed tab that counts as unsaved
(with automatic syntax detection for diffs, JSON, YAML, shebangs and systemd
units); its crash backup stays in RAM, in case the pipe carried a secret.
`iro -v file` (or `--view`) opens read-only without taking a file lock, for
safely inspecting configs.

## Keys

| Key | Action |
|---|---|
| Ctrl+S / F12 | save / save as |
| Alt+R | earlier versions of this file |
| Ctrl+O / Ctrl+P / Alt+Z | find file / command palette / folder from zoxide |
| Ctrl+B | file tree (inside: Backspace up, N new file, O new folder, F2 rename, Del trash) |
| Ctrl+F / F3 / Ctrl+R | find / find next / find and replace (`Alt+R` toggles regex `.*` with `\1…\9`) |
| Alt+F | find in project (`Alt+R` toggles regex) |
| Ctrl+G / Alt+B | go to line / jump to matching bracket |
| Alt+N / Alt+P | jump to next / previous git change |
| Ctrl+K / Ctrl+D | toggle comment / duplicate line |
| Alt+Up / Alt+Down | move line |
| Ctrl+Z / Ctrl+Y | undo / redo |
| Ctrl+Space | complete word |
| Alt+G | switch gear: Blade ⇄ Forge |
| Alt+W / Alt+V | soft wrap / split view |
| Ctrl+N / Ctrl+W / Alt+1…9 | new tab / close tab / jump to tab |
| Esc / F10 | main menu |
| Alt+H | help: every key and symbol explained |
| F9 | about iro (watch it decrypt itself) |

Every key can be remapped.

## Configuration

```lua
-- ~/.config/iro/init.lua
gear = "auto"               -- "blade", "forge" or "auto"
theme = "terminal"          -- follow the terminal palette, or e.g. "nord", "phosphor"
tab_width = 4
minimap = true
-- vim_mode = true          -- optional Normal / Insert / Visual keys
keys = { tree = "Ctrl+E", replace = "Ctrl+H" }
colors = { accent = "#00E5FF" }
```

No `init.lua` yet? Ctrl+P → “Open settings file (init.lua)” creates a commented one.
Changes apply on save.

## Roadmap

- **Config Guard v2:** automatic dead-man's switch that rolls a risky system
  config back if you don't confirm it in time, plus atomic sudo saving.
- **A more comfortable Forge:** jump back and forth, and more of what you need to code all day without leaving the terminal.

**What's new:** see [CHANGELOG.md](CHANGELOG.md).

## Building and testing

```sh
zig build                      # build zig-out/bin/iro
zig build test                 # unit tests
zig build && tests/e2e.sh      # end-to-end run in tmux (~4 minutes)
```

Want to help? See [CONTRIBUTING.md](CONTRIBUTING.md).

## Credits

Idea & design: **Mausmann**. Built with Claude Code & Antigravity.
Terminal rendering by [libvaxis](https://github.com/rockorager/libvaxis).

<p align="center">
  <a href="https://ko-fi.com/mausmann" title="Buy me a coffee on Ko-fi"><img src="assets/kofi.webp" alt="MAUSMANN: a rat with a turquoise mohawk on an old screen. This program is free. Its author runs on coffee. Proceed with coffee? [Y/n]" width="360"></a>
</p>

## License

`Copyright (C) 2026 Mausmann` · [GNU GPL v3.0 or later](LICENSE), with additional
terms under section 7 (see [`NOTICE.md`](NOTICE.md)).

Free as in freedom: read it, bend it, share it. Forks get their own name, keep
the credits and tip their hat to the original: “Based on iro by Mausmann”.
