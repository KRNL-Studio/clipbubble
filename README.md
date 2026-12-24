<p align="center">
  <img src="Assets/clipbubble-app-icon.png" width="128" alt="ClipBubble icon">
</p>

<h1 align="center">ClipBubble</h1>

<p align="center">
  <b>Find the copy you need. Share only what you mean to.</b><br>
  Clipboard history for Mac, Windows, Linux and iPhone, with a screenshot editor on Mac and iPhone.
</p>

<p align="center">
  <a href="https://github.com/KRNL-Studio/clipbubble/releases/latest">Download</a> ·
  <a href="https://clipbubble.krnl.studio">Website</a> ·
  <a href="#mcp-for-ai-agents">MCP</a> ·
  <a href="#redact-a-screenshot">Redaction</a> ·
  <a href="#floating-tile">Floating tile</a>
</p>

<p align="center">
  <img src="Assets/press/history.png" width="930" alt="ClipBubble on Mac with a searchable list and a Redact action on a screenshot">
</p>

## What it does

- **Open the floating tile.** Drag the square tile to a corner, hover to preview the last three clips, or click to search history. Turn on **Hide tile until needed** on Mac or Windows to show it only when you copy or use your shortcut.
- **Find a clip.** Search text, images, files, screenshots and downloads. On Mac, search also finds a screenshot by the text in it, read on your Mac by Apple's Vision. Switch between the list and grid on Mac. On iPhone, use Recent for a list or Library for a grid grouped by day.
- **Prepare a screenshot on Mac or iPhone.** Open **Redact** to pick individual words, faces or images. Draw over anything else. **Polish** puts a painted background behind it in the screenshot’s own colors, and adds arrows, steps, text, a highlighter and a magnifier. On Mac, <kbd>⌘E</kbd> copies a styled PNG immediately, using Clean if the starting style is None. Choose **Edit** or press <kbd>⇧⌘E</kbd> to change the image before copying.
- **Open the full window.** Use Finder, Spotlight, the Dock or the panel’s settings button. ClipBubble runs in the background at login.
- **You choose what shows up.** Settings → **Capture** has a switch for each kind. Off means it isn't saved and is hidden everywhere, your agents included.
- **Undo a delete.** On Mac, press <kbd>⌘Z</kbd> or click **Undo** within five seconds to bring a clip back.
- **Drag straight into a chat.** On Mac, hover over the floating tile and drag a screenshot from Recent into WhatsApp or another app. You can also drag from Quick Search, History or the screenshot card. The source file stays in place.
- **Paste an earlier copy.** Press <kbd>⌃⌥V</kbd> anywhere, type to search and press <kbd>↩</kbd> to paste into the app you were in. Option-click copies a single image as pixels for <kbd>⌘V</kbd>. For the original file, right-click and choose **Copy as File**. Groups of files stay together.
- **Built-in MCP server.** Claude Code, Codex, Cursor and Claude Desktop can read your clipboard history (and actually see the images), put things on your clipboard, and change the tile artwork.
- **Local history.** Clips stay in a SQLite database on each device. ClipBubble skips copies marked as secret and removes history after seven days. On a computer, deleted text is also wiped from the database file. Files delivered to `Downloads/ClipBubble` stay there until you delete them. See the [privacy policy](PRIVACY.md) for sync, update and license checks.

## Desktop plans and iPhone

| | Free desktop | ClipBubble Pro | iPhone |
| --- | --- | --- | --- |
| Searchable history | 24 hours | 7 days | 7 days |
| Linked devices | 1 | Unlimited | Unlimited |
| Price | Free | $5 USD once | Free |

Install ClipBubble 2.1.0 or later to activate a key in **Settings → ClipBubble Pro**. [Buy Pro on the ClipBubble website](https://clipbubble.krnl.studio/#pricing) through Dodo Payments, then paste the key from your receipt into Settings on each Mac, Windows PC or Linux computer. One key works on all your computers. Activation requires internet access. Once activated, you can use Pro offline.

The iPhone companion includes local history, receiving and sending clips, the share extension, the keyboard, and the full screenshot editor. It never asks for a purchase or license key. Each linked computer follows its own desktop plan.

## Install

**Download:** grab `ClipBubble.dmg` from [Releases](https://github.com/KRNL-Studio/clipbubble/releases/latest), open it, and drag `ClipBubble.app` to Applications. It's signed and notarized by Apple, so it opens like any other app.

**Or build from source** (needs the Xcode command line tools):

```bash
git clone https://github.com/KRNL-Studio/clipbubble && cd clipbubble && ./build.sh
```

`build.sh` compiles the app, installs it to `~/Applications` and launches it. Requires macOS 14 or later.

**Updates:** ClipBubble checks GitHub for a new version every few hours. When there is one, a dot appears on ⚙, and **Settings → General → Update** (on a Mac, in the ClipBubble window) installs it and reopens the app. `ClipBubble --update` does the same from a terminal.

**Permissions:** the **Capture** and **Screenshots** pages of the ClipBubble window show each one live, with a switch and a **Fix** button that opens the right page in System Settings:
- **Screenshots:** ClipBubble watches the folder from your macOS screenshot setting (⌘⇧5 → Options → Save to), and notices when you change it. You can also pick a different folder.
- **Recent downloads:** your Downloads folder.
- **Auto-paste:** needs Accessibility access. Without it (or with it switched off), picking an item just copies it.

## Windows

The Windows version lives in [`Windows/`](Windows). It's a separate C# app with the same panel, tile, history database and MCP tools. It needs Windows 10 22H2 or Windows 11 and nothing else. It runs on the .NET Framework that ships with Windows, as one 360 KB `ClipBubble.exe`.

**Download:** grab `ClipBubble.exe` from [Releases](https://github.com/KRNL-Studio/clipbubble/releases/latest), put it in `%LOCALAPPDATA%\Programs\ClipBubble` and run it. Anywhere works on its own, but other devices look for it there. It isn't signed, so the first launch shows SmartScreen: click **More info** → **Run anyway**. After that it updates itself from **Settings → General → Update**.

**Or build from source** (needs the [.NET SDK](https://dotnet.microsoft.com/download)):

```powershell
git clone https://github.com/KRNL-Studio/clipbubble; cd clipbubble
powershell -ExecutionPolicy Bypass -File Windows\build.ps1
```

Windows blocks unsigned scripts by default, which is why the command allows this one. `build.ps1` builds the app, installs it to `%LOCALAPPDATA%\Programs\ClipBubble` and launches it. To run the tests, run `dotnet build Windows\Tests\ClipBubble.Tests.csproj -c Release`, then `Windows\Tests\bin\Release\net48\ClipBubble.Tests.exe`.

What's different on Windows:
- <kbd>Ctrl</kbd><kbd>Shift</kbd><kbd>Space</kbd> opens the panel. You can change it in Settings. In the panel, <kbd>Ctrl</kbd> replaces <kbd>⌘</kbd> and <kbd>Alt</kbd> replaces <kbd>⌥</kbd>, and <kbd>Ctrl</kbd><kbd>Delete</kbd> deletes, because <kbd>Ctrl</kbd><kbd>⌫</kbd> deletes a word in the search box.
- <kbd>Ctrl</kbd><kbd>Alt</kbd><kbd>B</kbd> shows or hides the tile with **Hide tile until needed** on. You can change that in Settings too.
- Screenshots come from `Pictures\Screenshots`, where <kbd>Win</kbd><kbd>PrtScn</kbd> and Snipping Tool save them, or from a folder you pick.
- There's no iPhone filter, because Windows has no Universal Clipboard.
- Auto-paste needs no permission. Apps running as administrator only get a copy, because Windows blocks typing into them.
- Copies marked as secret by password managers (`ExcludeClipboardContentFromMonitorProcessing`) are never stored.
- History lives in `%LOCALAPPDATA%\ClipBubble`.
- Sync over SSH uses the OpenSSH client built into Windows. For other machines to link to this PC, turn on the OpenSSH Server feature and keep `ClipBubble.exe` in `%LOCALAPPDATA%\Programs\ClipBubble`, where `build.ps1` puts it. **Link iPhone…** in Settings turns the server on for you.

For MCP, use the path of your `ClipBubble.exe`, or copy the setup prompt from Settings:

```powershell
claude mcp add --scope user clipbubble -- "$env:LOCALAPPDATA\Programs\ClipBubble\ClipBubble.exe" --mcp
```

## Linux

The Linux version lives in [`Linux/`](Linux). It's a Python app with the same history database, sync and MCP tools, plus a small GNOME Shell extension that watches copies, shows the tile and pastes. It needs Python 3.8 or later. The panel and tile need GNOME 48 to 51 with GTK 4, so Ubuntu 25.04 or Fedora 42 or later. On an older desktop, or none, it still syncs and serves MCP. <kbd>Ctrl</kbd><kbd>Alt</kbd><kbd>V</kbd> opens the panel.

**Download:** grab `ClipBubble-Linux.tar.gz` from [Releases](https://github.com/KRNL-Studio/clipbubble/releases/latest), then run:

```bash
tar xzf ClipBubble-Linux.tar.gz && ClipBubble-Linux/install.sh
```

`install.sh` installs ClipBubble for your user in `~/.local` and starts it at login. Run it again to update. Log out and back in once so GNOME loads the extension.

On headless Linux, run `clipbubble --license activate` and enter the key at the hidden prompt. Use `clipbubble --license status`, `clipbubble --license check`, or `clipbubble --license deactivate` to manage this computer. The running service picks up changes automatically.

## Sync between computers

On Mac, open **Devices** and choose **Link** next to a nearby computer. Compare the codes on both screens and approve the connection. You can also use SSH under **Advanced**.

**To link over SSH**, open **Devices → Advanced → Link iPhone (SSH)…** on Mac or the SSH settings on Windows. Below the QR code it shows an address and a short code. On the other computer, choose **Add a computer…** in the same place and enter them. On Linux, run `clipbubble --link ADDRESS CODE` instead. Before anything syncs, it shows who answered, the user it connects as, and that computer's identity, and nothing syncs until you start it.
- It uses ClipBubble's own key, `~/.ssh/clipbubble_ed25519`, and sends only its public half. On the other computer, that key can run ClipBubble and nothing else.
- It pins the other computer's identity in ClipBubble's own `known_hosts`, and never edits `~/.ssh/config`. Hosts already in `~/.ssh/config` show up too, with a switch each.
- If a link fails, Settings says at which step: the name doesn't resolve, SSH is off there, its identity is new or changed, the login was refused (naming the user and host it tried), or ClipBubble isn't installed or running there. Each comes with the button that fixes it, such as **Check identity…** or **Link again…**.
- `ClipBubble --status` (`clipbubble --status` on Linux) prints each link's state, version and last connection, and nothing from your history. A Mac app's binary is at `~/Applications/ClipBubble.app/Contents/MacOS/ClipBubble`.

## iPhone

The iPhone app lives in [`iOS/`](iOS). It shows the history from your computers, takes anything you share to it, and adds a keyboard that types from your history in any app. It syncs with a Mac, a Windows PC or a Linux computer on your Wi-Fi, so it gives you a Universal Clipboard with computers Apple's doesn't reach.

**Link a computer** from **Settings → Link a computer**. Select a nearby computer on the same Wi-Fi and confirm the code. On Mac you can also use **Devices → Show QR Code** and the scanner on your iPhone. To use SSH instead, choose **Devices → Advanced → Link iPhone (SSH)…** on Mac or the SSH option on Windows. On Linux without a desktop, run `clipbubble --pair` and scan the code it prints. For SSH, the iPhone sends its key over your Wi-Fi, and the computer lets that key run ClipBubble and nothing else.
- On Windows, the first SSH link asks to turn on OpenSSH Server, which the iPhone connects to. Installing it can take a few minutes.
- On Linux, the SSH server must be running (`sudo apt install openssh-server` on Ubuntu). If your firewall is on, let the iPhone through once with `sudo ufw allow 22,47821,47822/tcp`.
- The iPhone syncs while ClipBubble or its keyboard is open, because iOS doesn't let apps keep a connection in the background.

**Install:** the app isn't on the App Store yet. To try it now, install [XcodeGen](https://github.com/yonaskolb/XcodeGen), run `xcodegen generate` in `iOS/`, open `ClipBubble.xcodeproj` in Xcode and run it on your iPhone.

## Existing SSH hosts

The advanced SSH settings list the hosts in your `~/.ssh/config`, with a switch for each. Turn one on, and your history and new copies go both ways over SSH, using your own keys and nothing else in between. Something you copy on one computer lands on the clipboard of the others. Files up to 25 MB come over on their own, and bigger ones wait for you to press Get. ClipBubble has to be installed on both sides, and Settings can set it up on a Linux host for you.

## Keys

| Key | Action |
| --- | --- |
| <kbd>⌃⌥V</kbd> | Open or close the panel from anywhere |
| <kbd>⌃⌥B</kbd> | Show or hide the tile, with **Hide tile until needed** on. Change it in Settings. |
| <kbd>↑</kbd> <kbd>↓</kbd> | Move the selection |
| <kbd>↩</kbd> | Paste into the app you were in |
| <kbd>⌥↩</kbd> | Copy only |
| <kbd>⌘1</kbd>–<kbd>⌘9</kbd> | Paste one of the first nine items |
| <kbd>⌘Y</kbd> | Full-size preview |
| <kbd>⌘⌫</kbd> | Delete from history |
| <kbd>⌘Z</kbd> | Undo a delete, for five seconds (Mac) |
| <kbd>⌘E</kbd> | Polish and copy the selected image or screenshot (Mac) |
| <kbd>⇧⌘E</kbd> or <kbd>⌥</kbd>-click the Polish button | Edit the original in Polish (Mac) |
| <kbd>⇧⌘X</kbd> | Open the selected screenshot in Redact (Mac) |
| <kbd>Tab</kbd> or <kbd>⇧Tab</kbd> | Move between filters |
| <kbd>⌘/</kbd> | Show or hide keyboard shortcuts on Mac |
| <kbd>Esc</kbd> | Dismiss shortcuts or the preview, clear search, or close the panel |

In the Polish editor: <kbd>V</kbd> select, <kbd>C</kbd> crop, <kbd>A</kbd> arrow, <kbd>L</kbd> line, <kbd>R</kbd> box, <kbd>O</kbd> ellipse, <kbd>P</kbd> pen, <kbd>K</kbd> highlighter, <kbd>T</kbd> text, <kbd>N</kbd> numbered step, <kbd>M</kbd> measure, <kbd>Z</kbd> magnifier, <kbd>H</kbd> spotlight, <kbd>X</kbd> click to redact, <kbd>B</kbd> draw a cover. Hold <kbd>⇧</kbd> for straight lines and squares. <kbd>S</kbd> rearranges a painted background. <kbd>⌘C</kbd> copies, <kbd>↩</kbd> copies and closes, <kbd>⌘S</kbd> saves a copy, <kbd>⇧⌘R</kbd> hides sensitive info, <kbd>⇧⌘C</kbd> copies the text in the image, <kbd>⌘Z</kbd> undoes, and pinch or <kbd>⌘+</kbd>/<kbd>⌘−</kbd> zoom.

## Redact a screenshot

<img src="Assets/press/redact.png" width="930" alt="The editor outlines the picture, name, email and booking code on a sample pass">

1. On Mac, choose **Redact** on the screenshot card or in History. On iPhone, tap the crossed eye beside an image in Recent.
2. In **Items**, click or tap a detected line, face or picture. Choose **Words** for one word or **Images** for visuals. Drag across multiple targets, or use **Draw** to mark any area. Detection runs on the device and can miss things.
3. Tap a target again to reveal it. Use **Edit** on Mac or **Select** on iPhone to move, resize, restyle or delete a cover. Undo restores the previous step.
4. Choose **Ink**, **Paper**, **Match** or **Hatch** for private details. Each replaces the pixels underneath. Match uses one flat surrounding color. Blur and Pixelate can leave details readable. Use **Replace effects with ink** to change all of them at once.
5. Review the entire image, then copy, share or save the flattened PNG. **The original remains in history** and can still sync to linked devices. Share the edited copy. Editing does not recall originals already shared or synced.

**Find sensitive details** adds automatic covers. You can remove those covers separately from the ones you drew. **Copy visible text** skips covered areas.

## Floating tile

<p>
  <img src="Assets/press/tile.png" width="88" alt="The square ClipBubble tile">
  <img src="Assets/press/panel.png" width="360" alt="The quick panel with nine clips and keyboard shortcuts">
  <img src="Assets/press/peek.png" width="245" alt="Hover preview of the last three clips">
</p>

On Mac, open **Appearance** for the theme, hover preview, unread count and custom tile artwork. Use **Choose image** to import your own square image. Earlier built-in designs fall back to the ClipBubble mark. Existing custom files stay in `~/Library/Application Support/ClipBubble/mascots/`. The MCP tool names stay compatible with earlier versions.

## MCP for AI agents

The app binary doubles as a stdio MCP server. The easiest way to connect an agent: open the ClipBubble window → **AI Agents** → **Copy setup prompt** (on Windows, ⚙ → **AI agents (MCP)**), and paste it into Claude Code, Codex, Cursor or any other agent. It registers ClipBubble itself, using the exact path of your copy of the app, and checks that it works.

The prompt verifies setup by listing tools. Once connected, an agent can read original screenshots and other items in your history, including clips from linked devices. To share a single edited image, send the exported PNG directly.

To register it by hand, adjust the path if the app is in `/Applications` and run the command below.

```bash
claude mcp add --scope user clipbubble -- ~/Applications/ClipBubble.app/Contents/MacOS/ClipBubble --mcp
```

For Codex it's `codex mcp add clipbubble -- <same path> --mcp`. For Claude Desktop, Cursor or Windsurf, add `"clipbubble": { "command": "<same path>", "args": ["--mcp"] }` under `mcpServers`.

| Tool | What it does |
| --- | --- |
| `clipboard_history` | Recent items, filterable by kind, source (`iPhone`, `Screenshot`, `Downloads`, an app name), search text and time |
| `clipboard_get` | One item in full, including the image itself so the model can see it |
| `clipboard_set` | Put text or a history item on your clipboard |
| `mascot_list` / `mascot_set` | List and choose tile designs |
| `mascot_add` / `mascot_remove` | Manage custom artwork using a color, emoji, image files or inline SVG |

Try asking your agent *“What was the error I copied an hour ago?”*

## How it works

- `Sources/Capture.swift` checks the clipboard about eight times a second while you're typing or clicking, and once or twice a second when you're not. It notes the app and time of a copy at once, then waits for the clipboard to settle before reading it, so paste-through tools like Wispr Flow (which paste and then restore your clipboard) aren't disturbed and don't clutter history. A quick second copy never replaces the first. Copies marked as concealed or transient by password managers are never stored.
- `Sources/Store.swift` keeps everything in `~/Library/Application Support/ClipBubble/clips.sqlite` (WAL mode, so the MCP server can read while the app writes). Deleted rows are overwritten, not just unlinked, and the write-ahead log is emptied after a delete. Copied images are stored as PNGs next to it.
- `Sources/PictureText.swift` reads the text in pictures in a short-lived helper process, so the app itself stays small. It rests in Low Power Mode or when the Mac is hot. Turn it off in **Settings → Capture**.
- `Sources/UI.swift` uses non-activating windows for the tile, quick panel and hover preview, so your app keeps focus and ↩ can paste into it.
- `Sources/MCP.swift` is a small JSON-RPC server over stdio, with no SDK.
- `Sources/ClipMark.swift` draws the Press paperclip, with a solid cut for small icons and halftone dots for larger sizes. Run the command in `Tools/Icons.swift` to regenerate the platform artwork. `Sources/Mascot.swift` loads custom designs.
- `./Tools/review.sh` renders the Mac screens with sample data in an isolated directory. The PNGs land in `.build/review/`. Use `./Tools/review.sh panel redact` for the two views or `./Tools/review.sh exports` to compare the original pass with four flattened PNGs.

## Engineering specs

- [New-Mac SSH sync onboarding and diagnostics](docs/specs/MIGRATION-RELIABILITY-2026-11-12.md)

## License

[MIT](LICENSE). Made by [KRNL](https://krnl.studio).
