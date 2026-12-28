# AGENTS.md

Notes for agents working on rex-to-nvim. Read README.md first for what the app
does and how it's configured; this file covers how it's built, how to test it,
and the traps found so far.

## What this is

A background-only macOS app (shown as **Neovim**, bundle ID `io.github.amadeus.rex-to-nvim`,
executable `rex-to-nvim`) that registers as a handler for the code file types
listed in `data/extensions.txt`, plus plain text and generic data (files
without an extension) from `data/content-types.txt`.
When macOS asks it to open files, it hands them to Rex and quits:

- File in a git repo with a Neovim already running there in some Rex pane →
  `:tab drop` the file into that Neovim over its RPC socket and focus the pane.
- Otherwise → create a session at the repo root (or the file's folder) with
  `nvim -p <files>` queued as initial shell input.

It never stays running, never shows a Dock icon (`LSUIElement`), and never
shows a dialog; failures are logged. Opening it on its own starts Neovim in a
new Rex session in the user's home directory.

## Layout

| Path | Role |
| --- | --- |
| `Sources/main.swift` | The whole app: AppKit delegate, config, git root lookup, Rex control API, Neovim discovery, forwarding. |
| `tools/gen-plist.swift` | Decides which extensions and whole types to claim and their UTIs. Writes `build/Info.plist` and `build/types.json`. |
| `tools/gen-icons.swift` | Renders `AppIcon.icns` and one `doc-*.icns` per type from `build/types.json`. Compiled with `swiftc`, not run as a script, for speed. |
| `tools/export-devicons.lua` | Refreshes `data/devicons.json` from nvim-web-devicons (`make devicons`). |
| `data/extensions.txt` | The allowlist of code extensions the app claims. Code only: no logs, data formats, media. |
| `data/content-types.txt` | Whole types claimed regardless of extension: `public.plain-text` and `public.data`. |
| `assets/fonts/` | Symbols Nerd Font (MIT) for document icon glyphs. |
| `assets/readme/preview.png` | README image, rendered from `build/icons`. Regenerate it if the icon design changes. |

## Build and install

Keep the Makefile's current `VERSION` throughout iteration and rebuild the
same versioned zip. Bump it only when the user asks.

Only the Xcode Command Line Tools are installed: no Xcode, no `xcodebuild`, no
asset catalogs. The app bundle is assembled by hand in the Makefile.

```sh
make install     # build/Neovim.app → /Applications/Neovim.app, then lsregister
make uninstall
make clean
```

The pipeline is: `gen-plist` (Info.plist + types.json) → `gen-icons` (icns) →
assemble → ad-hoc `codesign` → `ditto` to `/Applications` → unregister and delete the
`build/` copy → `lsregister -f` the installed copy.

Run `make test` for the control protocol tests in `Tests/RexAPI.swift`.
Verify forwarding by running the installed app (below).

## Testing changes

- Write `{"client": "none"}` to `~/.config/rex-to-nvim/config.json` to test
  without switching the Rex app to the new session. That matters when you
  are yourself running inside a Rex pane the user is watching. Delete the file
  afterwards; it doesn't exist by default.
- Trigger the app with `open -a /Applications/Neovim.app <files>`. It should
  exit within a second or two (`pgrep -x rex-to-nvim`).
- Every forward is logged to `~/Library/Logs/rex-to-nvim.log`, including the
  session or pane it used.
- Inspect results with `rex capture -s <session> -b <block> --trim` and
  `rex block call -s <session> -b <block> process`. Kill test sessions with
  `rex kill <session>` when done.
- Use a scratch git repo for tests. If a Neovim is running in this repo (for
  example one hosting you in a `:terminal`), opening files from this repo
  opens tabs in it.
- To see icons as Finder does, render `NSWorkspace.shared.icon(forFile:)` to
  a PNG.

## Traps found so far

**LaunchServices and UTIs**
- `.ts` is `public.mpeg-2-transport-stream` (and `.mts` AVCHD video) on macOS,
  not TypeScript, so claiming them also lists Neovim for those videos.
- Extensions macOS doesn't know get types declared by the app itself
  (`<bundle id>.ext.<ext>`). Once the app is installed, `UTType(filenameExtension:)`
  returns those declarations, so `gen-plist` must not mistake them for system
  types. It treats any identifier ending in `.ext.<ext>` as its own, under any
  bundle ID. Without this, alternate builds declared 0 types instead of 180.
- `lsregister -u` takes a moment to settle. A build run immediately after
  unregistering can still see old declarations.
- macOS auto-registers `build/Neovim.app`, and re-registers it right after
  `lsregister -u`. `make install` unregisters and then deletes it so only the
  installed copy handles files. Watch for stray copies elsewhere too (e.g. an
  old one in `~/Applications`): `lsregister -dump | grep 'path:.*Neovim.app'`.
- Claim strength (`LSHandlerRank`): `Owner` for types the app declares (no
  other app competes), `Alternate` for system types other apps handle. macOS
  prefers any app with a stronger claim over an `Alternate` one, so the app
  becomes the default for those only when the user does Get Info → Change All
  (observed: `.json`/`.md` went to Xcode). Don't raise it: with
  `Default`, macOS's automatic pick flipped `.ts`/`.json`/`.md` between apps
  on reinstalls.
- No setup dialog and no `setDefaultApplication`. An earlier version had one:
  macOS asked the user to confirm every type it changed, and making the app
  the default for `public.html` made it the default web browser (http, https
  too). The app still hands any non-file URL it receives to another app.
- Saved defaults live in `LSHandlers` in
  `~/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist`
  and survive the app dropping a type. From an agent's sandbox, default-app
  APIs report success but change nothing.
- Changing the bundle ID makes macOS treat the app as new. Avoid it.

- `public.data` is what macOS gives dotfiles (`.zshrc`), files without an
  extension, and unknown extensions (their `dyn.*` types conform to it).
  Binaries get it too, so when the app is the default for it, the app checks
  files typed `public.data`/`dyn.*` for a NUL byte in the first 8000 bytes
  (git's test) and hands binary ones to the next app that claims them, or
  reveals them in Finder. Claiming `public.data` also lists the app in Open
  With for nearly every file, as TextEdit is.
- Extensionless files aren't all `public.data`: macOS sniffs some (`README` is
  `public.plain-text`) and names others (`Makefile` is `public.make-source`).
  Executable scripts are `public.unix-executable`, which the app doesn't claim.

**Icons**
- macOS caches icons per app. Each build stamps `CFBundleVersion` with a
  timestamp, but that alone may not refresh them; the user may need
  `killall iconservicesagent Finder` (the agent's sandbox may block that).
- `CGContext.setShadow` offsets and blur are in device pixels, not affected by
  the transform, so `gen-icons` scales them by the output size.
- `CTLineGetImageBounds` is relative to the context's current text position,
  which drawing advances. Reset `textPosition` to `.zero` before measuring.

**Rex**
- Each forward opens one WebSocket to `/api/control` on the local Unix socket
  using `rex.control.v1`. Send the supported range in `hello` and check
  `welcome.api_revision` before forwarding. The server maximum may be higher.
- `session.create` takes a terminal layout. Use `initial_input` ending in `\r`
  to leave an interactive shell after exit. Quoting follows the login shell
  (fish quoting differs from POSIX). With `keepShell: false`, use `command`.
- Creating a session doesn't attach the connection. Attach once per session
  before pane requests and expect events interleaved with responses.
- `rex block ls --json` needs `-s SESSION`; iterate `rex ls --json` sessions.
- `rex block call -s S -b B process` → `.foreground` gives `name`, `pid`,
  `path` and `cwd` of the pane's foreground program.
- Several Rex apps can be connected (e.g. another Mac over Tailscale). Pick the
  `app` client over the unix transport whose pid matches the running
  `com.superlogical.rex` app.
- New sessions are left unnamed so Rex names them; don't add labels.

**Neovim**
- Neovim 0.10+ is two processes. Rex reports the UI process as a pane's
  foreground, but the RPC socket belongs to its child server process:
  `$TMPDIR/nvim.$USER/<random>/nvim.<child pid>.0`. Relate them by parent pid
  (`sysctl` `KERN_PROC_PID`); `pgrep -P` is unreliable from sandboxes. Sockets
  of exited Neovims linger, so check the pid is alive.
- Discovery starts from processes, not from Rex: every process whose binary
  (`proc_pidpath`) is named `nvim`, with its arguments and environment from
  `sysctl` `KERN_PROCARGS2`. Its socket is `--listen <path>` if given, else
  `nvim.<pid>.0` directly in `$XDG_RUNTIME_DIR` or under
  `$TMPDIR/nvim.$USER/<random>/` (checked using the process's own env). UI
  processes have no socket and drop out. The cwd (`proc_pidinfo`
  `PROC_PIDVNODEPATHINFO`, which follows `:cd`) is matched against the repo,
  and the inherited `REX_BLOCK` identifies the pane. For each matching
  candidate, `target.resolve` gives its current session and window IDs, even
  after its tab moves between sessions. Check the foreground PID with
  `com.superlogical.terminal.process` before using Neovim RPC.
- Files are opened via `luaeval('vim.schedule(…)')`, so `--remote-expr` returns
  before Neovim runs filetype plugins and LSP for them (up to ~190 ms). Errors
  inside Neovim after that aren't reported back.
- The GUI app has no PATH; use the server process's binary path for
  `nvim --server`. Calls have a 3s timeout and fall back to a new session.

**GUI app environment**
- The default socket is `~/Library/Application Support/rex/server.sock`.
  Use `rexSocket` to target an isolated test server. Finder doesn't need a
  CLI path. New terminals resolve `nvim` through the user's login shell.

## Conventions

- Swift in a single file per target, two-space indent, doc comments on types
  and non-obvious functions, comments that explain *why*.
- Keep the app forward-and-exit: no long-running work, no UI at all.
- Only code extensions in `data/extensions.txt`. Catch-all types (plain text,
  data) go in `data/content-types.txt`, never via an extension.
- Ask before changing the bundle ID or anything else that resets the user's
  file associations.
