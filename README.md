# rex-to-nvim

A tiny macOS app that opens code and text files in Neovim inside Rex.
Double-click a `.rs` file in Finder and it opens in Neovim: in the Neovim you
already have running for that git repository if there is one, otherwise in a new
Rex session at the repository root.

![The app icon and some of its file icons](assets/readme/preview.png)

The app shows up in Finder as **Neovim**. It handles ~220 code file types, plain
text, and files without an extension, gives each one an icon, and never stays
running: it has no Dock icon and no windows, hands each file off to Rex, and
quits.

rex-to-nvim is not affiliated with the Neovim project.

## Requirements

- An Apple Silicon Mac running macOS 13 or later
- Rex with its app and local server running (control API revision 31 or later)
- [Neovim](https://neovim.io), on the `PATH` of your login shell

## Install

[Download Neovim.app 0.1.3 for Apple
Silicon](https://github.com/amadeus/rex-to-nvim/raw/refs/heads/main/Neovim-0.1.3-macOS-arm64.zip),
unzip it, and drag **Neovim** into **Applications**.

To build from source, install the Xcode Command Line Tools (`xcode-select
--install`), then run:

```sh
git clone https://github.com/amadeus/rex-to-nvim
cd rex-to-nvim
make install
```

This builds `Neovim.app` and installs it to `/Applications` (set `INSTALL_DIR=…`
to change that). `make uninstall` removes it and unregisters its file types.

## Using it

**File types only this app knows** (`.rs`, `.go`, `.vue`, `.astro`, …) open in
it as soon as it's installed: it declares those types itself.

**File types other apps also handle** (`.ts`, `.json`, `.md`, `.swift`, `.svg`,
`.txt`, …) stay with their current app. The app only lists itself as an
alternative, so it appears in **Open With** but doesn't take them over. To
switch one, select a file of that type in Finder, then **Get Info → Open with:
  Neovim → Change All…**

**Plain text and files without an extension** work the same way:
- **Get Info → Change All** on a `.txt` file makes Neovim the default for
  everything macOS identifies as plain text, including `.text` and `README`.
  Types with their own default, like `.csv` in Numbers, keep it.
- Doing it on a dotfile like `.zshrc` makes Neovim the default for every file
  macOS can't type: dotfiles, files without an extension, and files with an
  extension it doesn't know. Binary ones among them are passed on to the next
  app that can open them (TextEdit, usually), or shown in Finder.

Opening **Neovim** on its own starts Neovim in a new Rex session in your home
directory.

## What happens when you open a file

1. The working directory is the root of the file's git repository, or the file's
   own folder if it isn't in one.
2. If the file is in a git repository and a Rex pane is already running Neovim
   in that repository, the file opens there (`:tab drop`, which switches to it
   if it's already open), and Rex switches to that pane. A Neovim at the
   repository root is preferred over one in a subfolder.
3. Otherwise it creates a Rex session in the working directory and types `nvim
   -p <files>` into its shell, so quitting Neovim leaves you at a prompt instead
   of closing the session.
4. The launcher asks Rex to show the session and brings Rex to the front. It
   selects the target tab and checks the pane a quarter-second later. If the Rex
   client hasn't reported a fresh display size, the launcher retries the switch
   once.

Several files from the same repository opened at once go to one Neovim, as tabs.
The launcher opens one local connection per open request and closes it after
forwarding. It leaves no helper running.

## Configuration

Optional, in `~/.config/rex-to-nvim/config.json`:

```json
{
  "command": ["nvim", "-p", "{files}"],
  "reuseNvim": true
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `command` | `["nvim", "-p", "{files}"]` | What a new session runs. `{files}` expands to every opened path, `{file}` to the first. Opening the app on its own omits the file arguments. |
| `cwd` | `"gitRoot"` | `"gitRoot"`, or `"parent"` to always use the file's folder. |
| `keepShell` | `true` | Run the command from a shell. `false` runs it directly, so quitting it ends the session. |
| `reuseNvim` | `true` | Open files from a git repository in a Neovim already running in it. |
| `openCommand` | `"tab drop"` | The Ex command a reused Neovim opens each file with, e.g. `"drop"` or `"edit"`. |
| `client` | `"auto"` | Which Rex app to switch to the session: `"auto"` (this Mac), `"none"`, or a client label or ID from `rex client ls`. |
| `rexSocket` | `~/Library/Application Support/rex/server.sock` | Path to a custom local Rex server's Unix socket. |

The launcher speaks the Rex control API directly. The old `rex` executable
setting is ignored. You only need `rexSocket` if your server uses a custom path.
The server chooses the highest mutually supported revision from 31 through 75.
If there is no overlap, the launcher logs the failure and quits without
opening files or switching panes.

## Privacy

To find a running Neovim, the app reads the working directory and environment of
your own `nvim` processes. It only uses `REX_BLOCK`,
`XDG_RUNTIME_DIR` and `TMPDIR` from the environment, and stores nothing. The
log, `~/Library/Logs/rex-to-nvim.log`, records which files were opened where.
It's capped at 1 MB, plus one previous file.

## Troubleshooting

- **Nothing happens when I open a file.** Check
  `~/Library/Logs/rex-to-nvim.log`; the app never shows errors on screen.
- **Files don't open in my running Neovim.** It has to be the foreground program
  of a Rex pane, started from that pane's shell, with its working directory
  inside the file's repository.
- **Old icons in Finder.** macOS caches icons aggressively. Run `killall
  iconservicesagent Finder`, or log out and back in.
- **Neovim is listed for `.ts` and `.mts` videos.** macOS identifies those
  extensions as MPEG-2 video, so claiming TypeScript claims them too. It doesn't
  become their default unless you make it.

## Which file types it claims

The code extensions in `data/extensions.txt`, plus the whole types in
`data/content-types.txt`: plain text, and generic data for files without an
extension. Edit either file and run `make install` to change what's claimed.

Each extension maps to the type macOS already uses for it, or the app declares
one if macOS doesn't know it. The build refuses extensions macOS maps to a
catch-all type like plain text; those belong in `content-types.txt`, where it's
clear the whole type is being claimed.

Names, glyphs and colors come from
[nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons), snapshotted
in `data/devicons.json`. To refresh it from your installed plugin:

```sh
make devicons   # or: make devicons DEVICONS=/path/to/nvim-web-devicons
```

## Development

Run `make test` to check API negotiation, session creation, and pane selection
without a running Rex server.

```
Sources/main.swift          the app: receives open events, finds Neovims, talks to the Rex control API
tools/gen-plist.swift       extensions.txt + content-types.txt + devicons.json → Info.plist
tools/gen-icons.swift       types.json → AppIcon.icns + one .icns per file type
tools/export-devicons.lua   nvim-web-devicons → data/devicons.json
data/                       extensions.txt and content-types.txt (what to claim), devicons snapshot
assets/fonts/               Symbols Nerd Font, for the document icon glyphs
```

`APP_NAME`, `BUNDLE_ID` and `INSTALL_DIR` can be overridden on the `make`
command line. [AGENTS.md](AGENTS.md) has notes on testing and on the macOS
quirks this project works around.

### Build a notarized release

With a Developer ID Application certificate and its private key in your
keychain, save your Apple notarization credentials once:

```sh
xcrun notarytool store-credentials rex-to-nvim
```

Run `make release` to build, sign, notarize, and staple the app. The target
extracts the final zip and verifies its signature, stapled ticket, and
Gatekeeper assessment before writing `Neovim-<version>-macOS-arm64.zip` in the
repository root. Once the new zip is in place, it removes previous `X.Y.Z`
release zips for the same app and platform. Set `VERSION` in the Makefile to
change both the version shown in Finder's Get Info window and the zip filename.
You can override it for one build with `make release VERSION=0.2.0`. Update the
download link above and commit the archive with its source.

To reuse an existing Keychain profile, pass `NOTARY_PROFILE=<profile>`. If you
have multiple Developer ID Application certificates, pass
`SIGN_IDENTITY="<certificate name or SHA-1 hash>"`.

## License

MIT; see [LICENSE](LICENSE). Bundled and derived third-party works (the Neovim
logo, nvim-web-devicons, Symbols Nerd Font) are covered in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
