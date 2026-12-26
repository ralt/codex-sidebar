> [!WARNING]
> **This edition is entirely AI-generated.** The changes to the upstream package
> and this guide were written by AI. Review the code and test it in a disposable
> project before giving Codex access to important files.

# Codex Sidebar for Emacs

Keep a project open in Emacs while Codex works in a neighboring window.
Resume a conversation from yesterday, fork it to try a different approach,
or copy part of a reply into your buffer without leaving the editor.

The sidebar, tabs, search, and response reader are Emacs interfaces. The
composer is the real Codex CLI running in vterm or Ghostel. It uses your
existing Codex login and saved history. You can use plain Emacs throughout.
Doom, Evil, Projectile, and a separate API key are all optional.

[Download the package](https://github.com/larrasket/codex-sidebar/releases/latest/download/codex-sidebar.el) · [Install](#install) · [First session](#your-first-session) · [Keyboard guide](#plain-emacs-keys) · [SSH](#ssh-hosts) · [Doom](#doom-emacs-and-ghostel)

## What it feels like

Imagine you're reviewing a migration while another thread runs tests.
Here's a sketch of the two panes.

```text
  12 threads       1 working  1 waiting  │  ← →   ▸ 1  Migration   ×    2  Tests  ×
  + New thread                        n  │
    Search threads                    /  │  › Compare the two migration plans.
    Sort by priority                  s  │
                                         │  • Both plans preserve the old table.
  ▾ Needs your input                  1  │    The second lets us roll back sooner.
    ? Migration             Needs input  │
                                         │  • Queued follow-up inputs
  ▾ Recents                           3  │    ? 1 question
    ? Migration             Needs input  │      ⇧← to answer
    ● Tests                     Working  │
    ◆ Release notes                  4m  │  › Ask Codex to do anything
```

A question stays visible even if the thread's project is folded. Open the
thread, press **Shift-Tab** at the answer hint, and choose a response. You
can keep reading other threads while it works. A filled diamond marks an
unread result. **Ctrl+Tab** takes you to the oldest one.

## Install

1. Use **Emacs 29.1 or newer** on a system with a POSIX shell and Unix
   sockets. Install the [Codex CLI](https://github.com/openai/codex) and
   sign in. Check that `M-: (executable-find "codex") RET` shows its path.
   If necessary, set `codex-sidebar-executable` to the absolute path.
2. To open interactive conversations, install
   [vterm](https://github.com/akermu/emacs-libvterm) or
   [Ghostel](https://github.com/dakra/ghostel) and its native module.
   Open a regular terminal with `M-x vterm` or `M-x ghostel` once to
   finish its setup. Browsing history needs neither terminal package.
3. Download [codex-sidebar.el](https://github.com/larrasket/codex-sidebar/releases/latest/download/codex-sidebar.el).
   Run `M-x package-install-file RET` and select the downloaded file.
4. Run **`M-x codex-sidebar-open`**. No init-file changes are required.
   The first connection starts the local Codex app-server daemon if needed.

To track the source repository instead, run `M-x package-vc-install RET`
and enter `https://github.com/larrasket/codex-sidebar.git`. The source
checkout also includes the optional [macOS helpers](#notifications).

The package prefers vterm when both backends are available. When only
Ghostel is installed, it selects Ghostel. To choose explicitly and add
two global shortcuts of your own, put this in your init file.

```elisp
(setq codex-sidebar-terminal-backend 'ghostel) ; or 'vterm
(keymap-global-set "C-c s" #'codex-sidebar-toggle)
(keymap-global-set "C-c f" #'codex-sidebar-search)
```

## Your first session

1. **Pick a conversation.** Press `/` in the sidebar and type part of a
   title, project directory, or connected SSH host. Press `RET` to resume
   it or `C-g` to cancel. To start fresh, press `n` and choose a project
   or **Open folder…**. Inside a project, `n` uses that project.
2. **Work in parallel.** Type into the CLI normally. Use `C-c C-s` to
   move to the sidebar, then open another thread. Each live thread has
   its own tab and draft. Use `C-c [` and `C-c ]` to switch tabs.
3. **Read and copy.** In a thread, press `C-c r` to read the latest visible
   reply in a temporary Org buffer. For an earlier message, use `C-c C-p`
   or `C-c C-n` to highlight it first. Search with `C-s`, mark with
   `C-SPC`, and copy with `M-w`. Press `w` with no selection to copy the
   response, then `q` to return to the live thread.
4. **Try a different approach.** Press `F` on a saved thread in the
   sidebar or `C-c C-b` in a thread. Give the fork a title or press
   `RET` to accept a suggestion such as **Fork 1 — Migration**. The
   new tab has its own saved title and history. Both threads still work
   in the **same directory**. Forking a conversation does not isolate files.
5. **Come back later.** Press `C-c w` to close a terminal or `q` in the
   sidebar to hide it. Saved conversations stay available. Send or save
   any unsent draft before closing its terminal.

Codex can give a fork created elsewhere the same title as its source.
For identical titles on the same host, the sidebar numbers later copies
with `#2`, `#3`, and so on, in creation order. This also works when
the CLI omits fork ancestry. These labels appear at the start of narrow
tabs and do not rewrite saved titles. Press `e` to save your own title.

## Plain Emacs keys

`C-` means Control and `M-` means Meta, usually Alt or Option. Press the
keys in sequence. These bindings are local to Codex buffers. The **Codex**
menu changes with the current panel. Use `C-c ?` for the guide at any time.

| Where | Keys | Action |
|---|---|---|
| Any panel | `C-c C-s` | Move between the sidebar and the original panel |
| Any panel | `C-c /` | Find a thread with Emacs completion |
| Sidebar | `C-n` / `C-p`, or ↓ / ↑ | Move by selectable row, skipping gaps |
| Sidebar | ← / → | Go to the parent or fold, expand or enter |
| Sidebar | `RET` / `TAB` | Open the selected row or toggle its group |
| Sidebar | `n` / `F` / `e` | Start a thread, fork, or rename |
| Sidebar or reader | `SPC` / `DEL` | Page down or up |
| Any panel | `C-v` / `M-v` | Page down or up |
| Thread | `C-c C-p` / `C-c C-n` | Highlight previous or next message |
| Thread | `C-c r` | Read the highlighted message or latest visible reply |
| Thread | `C-c C-o` / `C-c C-f` | Open a link or attach a local file |
| Reader | `C-SPC`, move, `M-w` | Copy a region with regular Emacs commands |
| Reader | `w` / `q` | Copy the region or full response, or return |

Use `M-x codex-sidebar-search` from an ordinary editor buffer to go straight
to a conversation. The picker works with standard completion, Vertico, and
Orderless. A prefix argument includes full thread IDs.

## Compatibility

The CLI must support `app-server daemon`, `app-server proxy`, and
`--remote unix://`. This version was tested with Codex CLI 0.180.0 and
Ghostel 0.69.0. The app-server API is experimental. Browsing uses
`thread/list`, forks use `thread/fork` and `thread/name/set`, and pinning
uses the thread section API. The optional `project/list` method supplies
Codex's project order.

The reader uses built-in Org. Install Pandoc with `--sandbox` support for
Markdown conversion. Without it, the reader keeps the original text.
The package reads saved message text on demand. It stores sidebar
preferences locally and leaves conversation history on the Codex host.

## Working in a thread

Click a tab above the terminal to switch between running threads. The active
tab has a ▸ marker. Hover over a short title for the full title and directory.
Tabs stay in opening order across projects. The arrows at the left retrace
your visits within this window. Going back and selecting another tab starts
a new path. Closed tabs are skipped. Closing a terminal keeps saved history
in the sidebar. Unsent text can be lost when you close a terminal.

| Keys in a thread | Action |
|---|---|
| `M-k` | Find and open a conversation in this panel |
| Click a file link, `C-c C-o` or Evil normal `gf` | Open a file beside the thread. Away from a link, the keyboard commands offer a link picker |
| `C-/` or `←` at the empty prompt with “← for agents” | Focus the Emacs sidebar |
| `F3` | Search the current Emacs buffer with incremental search |
| `Shift-Tab` | Open queued questions when the footer says `⇧← to answer`. Otherwise send Shift-Tab |
| `Shift-Left` | Open the same question picker at that prompt. Otherwise keep the usual Shift-Left binding |
| `F18` or mapped `Caps Lock` | Focus the sidebar on this thread, revealing it if needed |
| `Tab` or `C-c Tab` | Forward Tab to the Codex CLI for completion |
| `C-[` / `C-]` or `M-[` / `M-]` | Previous / next thread in tab order, in Evil normal or insert state |
| `C-c ←` / `C-c →` or click ← / → | Back / forward through visited tabs |
| `C-c w` or click × | Close a terminal tab |
| `C-c !` | Go to the most recent notifying tab |
| `Ctrl+Tab` | Open the oldest unread thread |
| `C-c 1` through `C-c 9` | Jump to a numbered thread |
| `C-c ]` / `C-c [` | Next / previous thread, wrapping at the ends |
| `gt` / `gT` in Evil normal state | Next / previous thread |
| `M-↑` / `M-↓` | Previous / next message |
| `C-t`, `C-c r` or Evil normal `gr` | Move the cursor into the highlighted message or latest visible reply |
| `Esc` after a message jump in Evil | Open the highlighted prompt, reply or progress message in the reader |
| `v` / `V` in Evil normal state | Select characters / lines in the response |
| `j` / `k` in Evil normal state | Scroll down / up by line, including counts such as `5k` |
| `C-b` / `C-f` in Evil normal state | Page up / down |
| `gg` / `G` in Evil normal state | First message / follow the latest output |
| `C-c ↑` / `C-c ↓` | Jump straight to the latest reply / bottom |
| `C-y` / `C-e` in Evil normal or insert state | Scroll one line toward older / newer messages |
| `C-u` / `C-d` in Evil normal or insert state | Scroll half a window toward older / newer messages |
| `C-c C-v` | Paste an image or files copied in Finder |
| `C-c C-f` | Pick a local image or file by name |

Direct `C-[` requires graphical Emacs with Evil's Escape decoding active
(`evil-intercept-esc` set to `always` before Evil starts, as in Doom).
Use `C-c [` on text terminals.

On a Mac with Command mapped to Meta, press `⌘↑` repeatedly to move
back through replies and prompts. Press `⌘↓` to move forward. One more
`⌘↓` after the last message returns to the live prompt. The first line
of the selected message is highlighted even when several messages fit on
the same screen. The jump follows the CLI's left-margin `›` and `•`
markers, skipping the pinned prompt, indented list bullets and the draft.

While Codex is replying, enter Evil normal state and press `k` to read
earlier lines, or `gg` to see the beginning of the thread. Scrolling up
pauses automatic following while the reply continues. Press `G` to resume
following and `i` to type. With the Ghostel setup above, Escape enters
normal state without interrupting the turn.

In insert state, `j` and `k` type normally except immediately after a
message jump. During a jump they scroll until you use a non-scrolling
command. Press `C-c ↓` to return directly to the live prompt.

These keys apply only in Codex terminals. They scroll the full-screen
CLI's own transcript or, with `--no-alt-screen`, Emacs history.

### Caps Lock on macOS

`F18` switches between the current terminal or Org reader and the sidebar.
The reader keeps its position. Shift-Tab retains its usual Org behavior there.

If you already use a keyboard remapper, map Caps Lock to F18 for Emacs.
Otherwise, the optional helper below uses Apple's
[keyboard remapping API](https://developer.apple.com/library/archive/technotes/tn2450/).
Build it with the Xcode command line tools from the checkout.

```sh
mkdir -p "$HOME/.local/bin"
xcrun clang -fobjc-arc -O2 -framework AppKit -framework IOKit \
  macos/CapsLock.m -o "$HOME/.local/bin/codex-sidebar-caps-lock"
```

```elisp
(setq codex-sidebar-caps-lock-program
      (expand-file-name "~/.local/bin/codex-sidebar-caps-lock"))
(codex-sidebar-caps-lock-mode 1)
```

The helper temporarily adds a keyboard mapping while a Codex panel has
focus. It leaves existing Caps Lock mappings alone and restores the key
when focus leaves Codex or the editor exits. It receives only the focus
state from Emacs. Use `M-x codex-sidebar-caps-lock-mode` to disable it.

### Opening files in Emacs

Click a file link in the terminal or the Org reader to visit it in another
Emacs window. A line or column suffix such as `#L20C4` or `:20:4` moves point
to that location. Directories open in Dired. Web links use Emacs's
`browse-url` setting. Dragging selects text without following the link.

From the prompt, `C-c C-o` opens a single detected target directly or offers
completion when several are available. When the CLI shows a label without
its URL, clicking the label checks the last 12 turns for a unique matching
link. For an older, wrapped or ambiguous label, open its response in the
Org reader with `M-↑` and `C-c r`, then use `C-c C-o` on the link.

Relative paths start in the thread's project. SSH threads open files over
TRAMP using the configured SSH destination. Opening a remote file can
establish a separate SSH connection. Link text cannot select a new host.

New terminals use `--disable tui_workspace` to keep the CLI's workspace
panels closed. This applies only to terminals launched by this package.
Set `codex-sidebar-cli-workspace` to `t` for a client without this feature.
Existing terminals pick up the Emacs bindings on reload and keep their
original launch options. The CLI still handles input, questions and approvals.

### Copying from a response

Drag with the left mouse button in a Codex terminal or the Org reader.
Releasing the button copies the selected text to the Emacs kill ring
and, with clipboard integration enabled, the system clipboard. A plain
click or empty drag leaves the clipboard alone. For keyboard selection in plain Emacs, open the reader with
`C-c r` and use `C-SPC`, then `M-w`. If the saved text arrives while a
region is active, the reader keeps your selection and the visible excerpt.

#### Reading with Evil

Press `C-c r` from the composer, or `gr` in normal state. To choose an earlier
message, press `⌘↑` until it is highlighted and then `Esc`. The cursor lands
on the message text. Move with regular Evil motions, search with `/`, or
use `yiw` to copy a word. Press `v` to select characters or `V` to select
lines, extend the selection, then press `y`. For example, `V j y` copies two
lines. The yank omits the terminal colors and two-column message margin.

From the reader, `⌘↑` and `⌘↓` highlight the adjacent message back in
the terminal. Press `Esc` to open that message. If you press the arrows
several times quickly, the reader waits for the last jump to finish.
Press `i` to return to your draft or `q` to return to the selected row.

The reader opens immediately in Org mode with the visible rows. As soon
as the saved message arrives, it fills the same buffer and preserves your
selection. Pandoc runs locally, even for SSH threads, and converts Markdown
headings, links, lists, tables and code blocks into Org syntax. Use `TAB`
on a heading to fold or expand it.

Use `C-d` / `C-u` for half pages and `C-f` / `C-b` for full pages, including
in visual state. Yanking copies Org text, including hidden link targets
and emphasis markers. `gg V G y` copies the entire message.

The reader pages through `thread/turns/list` on the thread's own server.
It also checks `thread/items/list` for intermediate messages in the
matching turn, including completed turns. If the server is offline or
the text cannot be matched to saved history, the reader keeps the visible
excerpt. The buffer is temporary and does not follow streaming updates.

### Attachments

Use the attachment shortcuts at the Codex prompt. On macOS, `C-c C-v` uses
the system pasteboard to identify Finder file URLs or a clipboard image.
For a screenshot, it forwards the CLI's image-paste shortcut. For image
files, look for an image marker in the draft. Other files appear as quoted
local paths that Codex can read subject to its permissions. Check the draft
before pressing Enter. Ordinary text uses your usual paste command.

## Choosing a project

Press `P` for Codex projects, folders from history, projects known to
built-in project.el, and Projectile folders when Projectile is loaded. Select **Open folder…** for any other local directory.
An explicitly added folder stays in Emacs. Browsing never creates, renames or
reorders projects in the Codex app. Project membership follows the server's
assignment when available and otherwise uses the closest enclosing project
folder. Existing threads always resume in their original working directory.

## SSH hosts

Add one entry per destination. The name is a display label. Use an OpenSSH
alias or a `user@host` destination. Leave ports, identities and jump hosts
in your SSH configuration. Store personal settings outside shared dotfiles.

```elisp
(setq codex-sidebar-remotes
      '(("Build" :host "build-box" :directory "/srv/work")
        ("Lab" :host "dev@lab.example.org" :directory "/home/dev/src"
         :executable "/opt/codex/bin/codex")))
```

- First verify the host and sign in to Codex on it. The remote shell must
  support POSIX command quoting. Set `:executable` if the noninteractive
  shell cannot find `codex`. Use the same remote account and `CODEX_HOME`
  as the other Codex client.
- The host needs a running Codex daemon with `app-server proxy`. To start a
  stopped daemon, run `codex app-server daemon start` on that host. Use a
  compatible local Codex CLI that supports `--remote unix://PATH`.
- Under **Remote**, press Enter on a host to connect or reconnect. Tab folds
  rows without connecting. Press `x` to disconnect the metadata channel.
  Open terminals keep their own SSH channels. A disconnected host retains
  its last list in memory. Reconnect before changing its threads.
- Each host shows its own unarchived history, with pinned threads first.
  Search includes the host label. Enter resumes a thread in its saved directory.
  Press `n` on a host to start in its configured directory or on a thread to
  use that thread's directory. Remote directories stay out of local Projectile.
- New and resumed tabs run the Codex interface locally. Typing and scrolling
  through loaded history stay responsive even on a slow connection. The
  remote daemon manages the thread and runs commands in the remote project.
  Each tab connects through a private Unix socket in Emacs. The sidebar and
  tabs on the same host profile reuse one authenticated OpenSSH connection,
  which expires 30 seconds after the last channel closes.
- To run the interface on the host, add `:ui remote` to its profile. Emacs
  also uses this mode when it lacks Unix socket support. The remote CLI
  must then support `--remote unix://`. Changes apply when a tab opens.
  Save any unsent draft before closing and reopening an existing tab.
- Emacs starts OpenSSH in batch mode with strict host checking and disables
  agent and port forwarding. The sidebar disables its file and clipboard
  attachment commands for remote tabs and omits local CLI options.
- See `*Codex SSH NAME log*` for diagnostics. An idle, folded host needs no
  periodic history checks unless it has an open tab.

## Sidebar keys

These bindings are local to the sidebar. With Evil enabled, the sidebar
uses motion state and leaves your leader keys available.

| Key | Action |
|---|---|
| Enter / click | Open a thread, toggle a group or activate the selected action |
| TAB | Fold or expand a section or project, or activate Show more / Show less |
| F18 or mapped Caps Lock | Return to the originating panel without closing the sidebar |
| Ctrl+Tab | Open the oldest unread thread, including folded groups |
| F | Fork the selected thread into a new named tab |
| n | Start in the highlighted project, or choose one from elsewhere |
| P | Choose a project or open a local folder |
| s | Toggle priority and recent order |
| ↓ / ↑ or `j` / `k` (Evil) | Next / previous selectable row, skipping separators and help |
| `C-e` / `C-y` (Evil) | Scroll down / up one line |
| `C-d` / `C-u` (Evil) | Move down / up half a page |
| Page Down / Page Up or `C-f` / `C-b` (Evil) | Move down / up a page with two rows of overlap |
| `}` / `{` | Jump to the next / previous section, even when folded |
| `h` / `l` (Evil) | Go to parent or fold / expand or open |
| Home / End or `gg` / `G` (Evil) | First / last selectable row |
| `gr` (Evil) or `g` (plain Emacs) | Refresh history / reconnect after an error |
| / | Search saved threads using Emacs completion |
| p | Pin or unpin in the server's Pinned section |
| e or r | Edit thread title |
| d or a | Archive with confirmation after closing its terminal and finishing any active turn |
| u | Restore the last thread archived in this Emacs session |
| x | Disconnect remote metadata |
| ! | Jump to the most recent notifying tab |
| ? | Show sidebar keys |
| q | Hide sidebar |

Scroll over the sidebar with the wheel or trackpad while typing in another
window. With Emacs's usual `mouse-wheel-follow-mouse` setting, the sidebar
keeps its place across refreshes without taking focus.

Recents starts with 12 threads by default. Click **Show more** or press
Enter on that row to browse the remaining loaded threads in place. Point
lands on the first newly revealed thread. Use `}` to jump straight to
Projects, or **Show less** to return to the shorter list.

`Ctrl+Tab` searches loaded history, including connected SSH hosts and
folded sections. It skips the current thread and unavailable sessions.
It also counts replies that finished in a background tab, even with
notifications off. Visiting a tab clears its local unread marker. The
shortcut does not send a separate mark-as-read request to Codex.

Background replies are ordered by the first unseen completion. For saved
threads the sidebar uses the first unread turn's completion time when
available, falling back to thread recency when Codex supplies only an ID.

Priority puts requests for input or approval and errors first, then unread
results, working threads and idle threads. Newer activity wins within each group.
Recent order uses time alone. The sidebar remembers sorting and folds.

**Needs your input** groups questions and approvals above Pinned, including
threads in folded projects and SSH hosts. Select a row and press Enter to
open it. If you scroll past the group, click **↑ Needs your input** at the
top of the sidebar to jump back. Incoming questions leave your place alone.

| Mark | Meaning |
|---|---|
| `?` | Question waiting for your answer |
| `!` | Approval or error needing attention |
| `◆` | Unread result or a background reply awaiting a visit |
| `●` | Active work, with the thread's configured model if available |
| `○` | Idle thread with a running Emacs terminal |
| `·` | Other saved thread |

Hover over a title for the full name, working directory, model and status.
The model comes from thread metadata and can differ from the model serving
a particular turn. Normal Codex permissions, approvals, model settings, and
authentication remain in the terminal. Exiting Codex automatically kills its
terminal buffer. Closing a terminal preserves history.
Empty tabs stay visible while their terminal is running and disappear when it
closes. Codex indexes/persists a new
conversation after its first user message. No prompt is sent by New Thread itself.

If Codex is waiting for a folder trust decision, the project can show a
pending new thread. Reopen that row to review the CLI prompt before starting
another thread in the same directory.

The sidebar responds to status notifications and checks for activity in
other clients every five seconds while visible. Refresh manually with `gr`
in Evil or `g` in plain Emacs. The default history limit is 500 threads.

## Local usage and pace

Both mode lines compare **local** Codex usage with spreading 100% evenly
across the current allowance window. The sidebar shows how much more
you can use by local midnight at an even pace from now until reset.

```text
60% used 50% ideal +5.7% today 3d 12h
```

If the allowance resets before midnight, the sidebar shows the remaining
percentage instead. The thread mode line keeps the difference from ideal
in percentage points.

```text
60% used  50% ideal  10pp over  3d 12h left
```

Here, half of a seven-day window has elapsed. Usage is 10 percentage
points above the ideal for this moment. The thread mode line rounds to whole
percentages and shows `over`, `under` or `on pace`. With less than a day
left, the countdown switches to hours and minutes.

Hover for the cumulative target by local midnight and the amount you
could use **from now** if you spread the remaining allowance evenly.
For example, with 40% left over 3½ days, that works out to about 11.4%
of the full allowance per day, or 5.7% more today if it's noon.
When two windows apply, the mode line compares the longer window with
its ideal and marks the next reset with ↻. Hover for both windows.
If Codex omits the duration or reset, the mode line skips the estimate.

The sidebar reads `account/rateLimits/read` from the local Codex server and
listens for usage changes. It checks again every five minutes or at the next
reset while polling is active. Use `gr` in Evil or `g` in plain Emacs to
refresh manually. SSH tabs show the same local usage. Remote usage is never
requested or displayed. Terminal mode lines use Emacs's `mode-line-misc-info`
segment, which is included in Doom's main modeline.

## Notifications

Set `(setq codex-sidebar-notify-function #'codex-sidebar-notify)` to receive
alerts for completed turns, questions, approval requests and errors in open
tabs. The sidebar watches status flags, explicit requests and structured
questions, including questions that let work continue while you decide.
For questions sent only to the CLI, it checks the queued question count on
the existing refresh interval (five seconds by default). With Ghostel's
alternate screen this works even when the tab is hidden. Repeated checks
of the same queue stay quiet. Open the thread and press `Shift-Tab` when
the footer offers `⇧← to answer`.

Closing the sidebar keeps monitoring running terminals. The alert never
includes the question text. Questions in ordinary prose arrive as part of
the completed reply.
Press `!` in the sidebar or `C-c !` in a terminal to return to the last tab
that notified you, even if the tab number has changed.

Alerts use the Emacs echo area and, on macOS, Notification Center. By default
the banner shows the event and tab number. To include a project or host label
and the saved thread title, enable `codex-sidebar-notification-details`.
The notifier never substitutes the first message for a missing title.
A completion includes elapsed time when Emacs observed the start of the turn.

On macOS, click a banner or choose **Open conversation** to focus that
conversation in Emacs. The native helper uses a private pipe to the running
Emacs instance. Each link identifies the thread and its SSH profile even
after tab reordering or a newer notification. If the tab has closed, Emacs
can resume it from loaded history while the host is connected. Clicking
never submits a reply or grants approval.

For clickable banners, a dedicated icon and per-app sound settings, run
`./macos/install-notifier.sh` from this checkout on macOS 11 or later
with the Xcode command line tools. The installer leaves existing apps
untouched. To upgrade the old AppleScript sender, move it out of
`~/Applications` before installing. Then add the following settings.

```elisp
(setq codex-sidebar-notification-app
      (expand-file-name "~/Applications/Codex Sidebar.app")
      codex-sidebar-notification-details t
      codex-sidebar-notification-sounds
      '((completed . "Glass") (approval . "Ping") (input . "Tink") (error . "Basso")))
```

Use `M-x codex-sidebar-preview-notification` from a Codex tab to test a link.
Allow notifications and sounds for **Codex Sidebar** in macOS if prompted.
The old applet and the `osascript` fallback provide display-only alerts.
The native app bundles the four sounds above from your Mac. Additional
sounds can be installed in `~/Library/Sounds`. Omit events from the sound
list to silence them, or set the list to nil. Focus and system settings
still apply.

## Configuration

- `codex-sidebar-terminal-backend` selects `vterm` or `ghostel` for new
  terminals. Changing it keeps live threads on their existing backend.
- `codex-sidebar-terminal-hook` runs once per terminal, after setting
  `codex-sidebar-thread-id` and `codex-sidebar-project-root`. Terminal
  escape sequences that invoke Emacs commands or set the clipboard are
  disabled locally in Codex buffers.
- `codex-sidebar-executable`: CLI name or absolute executable path.
- `codex-sidebar-cli-arguments`: extra arguments for local terminals.
- `codex-sidebar-remote-endpoint`: local shared server endpoint (default `unix://`).
- `codex-sidebar-width`: sidebar columns (default 42).
- `codex-sidebar-history-limit` and `codex-sidebar-recent-count`: history size.
- `codex-sidebar-project-chat-count` sets the number of threads shown before
  **Show more** in each project. The default is six.
- `codex-sidebar-refresh-interval` sets the interval for visible history checks.
  Set it to zero to disable periodic checks.
- `codex-sidebar-request-timeout`: metadata RPC deadline.
- `codex-sidebar-project-open-hook`: functions called with the thread directory
  after opening a thread. When Projectile is loaded, the default hook
  registers local Git roots. Set it to `nil` to disable registration.
- `codex-sidebar-state-file`: project/group state, defaulting to
  `~/.emacs.d/codex-sidebar-state.eld`. It does not contain transcripts or tokens.
- `codex-sidebar-server-arguments`: metadata server invocation, if your CLI
  requires a different transport setup.

Servers without a project catalog fall back to local folders from history.
SSH profiles have their own history in the Remote section.
Deleted project directories cannot be resumed until restored. Use OpenSSH profiles for remote projects. Use the same `CODEX_HOME` environment in the app-server
and terminal to see the same saved threads.

Errors appear in the sidebar. Server stderr is available in
`*Codex sidebar server log*`. Requests are asynchronous and have deadlines.
The last successful thread list remains visible on error.

## Doom Emacs and Ghostel

[Ghostel](https://github.com/dakra/ghostel) runs Codex in a terminal powered
by Ghostty's `libghostty-vt`. It launches the program directly with separate
arguments. Add these declarations to `packages.el` for a Doom installation with Evil.

```elisp
(package! codex-sidebar
  :recipe (:host github :repo "larrasket/codex-sidebar" :files ("codex-sidebar.el")))
(package! ghostel)
(package! evil-ghostel)
```

Add the following to `config.el`, then run `doom sync` and restart Emacs.
If you already enable `evil-ghostel-mode`, keep your existing hook.

```elisp
(use-package! evil-ghostel
  :after (ghostel evil)
  :hook (ghostel-mode . evil-ghostel-mode))

(use-package! codex-sidebar
  :commands (codex-sidebar-toggle codex-sidebar-open codex-sidebar-search)
  :init
  (map! :leader
        :desc "Codex threads"     "o C" #'codex-sidebar-toggle
        :desc "Find Codex thread" "o /" #'codex-sidebar-search)
  :config
  (setq codex-sidebar-terminal-backend 'ghostel
        codex-sidebar-state-file (expand-file-name "codex-sidebar-state.eld" doom-data-dir)))
```

Use `SPC o C` to focus the sidebar or hide it when focused. From a thread
it selects that thread. Press `M-k` (`⌘K` on Macs with Command mapped to Meta)
in the sidebar, a terminal or the Org reader. Use `SPC o /` from any project.
Use the [plain Emacs keys](#plain-emacs-keys) if you run Doom without Evil.

In a Ghostel terminal, `evil-ghostel` controls Escape. By default, full-screen
terminal applications can receive Escape directly. For Escape to enter normal
state in Codex only, add this hook. Press `i` to resume typing. `C-c C-r`
toggles routing in the current terminal.

```elisp
(add-hook 'codex-sidebar-terminal-hook
          (lambda ()
            (when (and (derived-mode-p 'ghostel-mode)
                       (bound-and-true-p evil-ghostel-mode))
              (evil-ghostel-toggle-send-escape 3))))
```

No Doom or Evil package is required to use Ghostel. In plain Emacs, set
`(setq codex-sidebar-terminal-backend 'ghostel)` before opening a thread.

## Development

```sh
make check
```

This byte-compiles with warnings as errors and runs the ERT regression
suite. The tests use temporary directories and send no prompts to a model.
Optional integration tests need vterm and Ghostel with native modules,
Evil, evil-ghostel, Projectile, Pandoc, and the Codex CLI. Tests skip
integrations that are unavailable.

## Acknowledgments

This project builds on [Florian Margaine’s original codex-sidebar](https://github.com/ralt/codex-sidebar).
The GitHub release contains an independently installable Emacs package.
