<div align="center">

# Sable

**Rewrite selected text, review it with Vim keys, and copy or paste it back.**

<img src="assets/sable.png" alt="Sable — reusable text modes" width="760">

</div>

Sable is a macOS utility with reusable rewrite modes and global shortcuts.
ChatGPT, OpenRouter and OpenCode send text directly to their providers. Claude/Codex CLI
runtimes remain available as an explicit advanced option. Existing custom modes,
instructions, model settings and shortcuts are preserved.

## Build

Sable runs on macOS 13+. Building the app bundle requires full Xcode selected
as the active developer directory. The headless tests use the Swift toolchain.
CLI agents are needed only when you select the advanced CLI provider.

```sh
git clone https://github.com/shadowfax92/sable.git
cd sable
make build                 # creates ./Sable.app, preferring a local signing certificate
make CONFIG=debug build    # optional debug bundle
make test                  # headless tests
make install               # installs to /Applications; INSTALL_DIR overrides it
make run                   # build and launch when you are ready
```

Build and install share one signing policy. By default Sable uses a unique valid
**Developer ID Application** identity, or a unique **Apple Development** identity
if no Developer ID is available. Multiple valid identities of the preferred type
stop the build so you can choose explicitly. Find their fingerprints and names
with `security find-identity -v -p codesigning`, then use:

```sh
make build CODE_SIGN_IDENTITY='<certificate fingerprint or exact name>'
make install CODE_SIGN_IDENTITY='<same certificate fingerprint or exact name>'
make build CODE_SIGN_IDENTITY=-  # explicitly use ad-hoc signing for development
```

`CODE_SIGN_IDENTITY` can also be exported in your shell. With no suitable local
certificate, builds fall back to ad-hoc signing with a warning that macOS privacy
permissions may reset after a rebuild. A selected certificate's signing failure
stops the build; it never silently falls back. Local signing uses no network
timestamp. Install preserves and verifies the built signature through staging and
copying instead of signing again. This is local signing, not a notarized release.

## Connect a provider

Open Settings and choose **Continue with ChatGPT**. Sable opens your system
browser only when you request sign-in. Authorize Sable and enable ChatGPT plan
usage. Eligible Plus/Pro accounts can use their plan; availability also depends
on the selected account, workspace and policy. Identity-only sign-in does not
enable rewrites: use **Enable usage sharing** to grant plan permission.
See OpenAI's [current eligibility](https://developers.openai.com/siwc/quickstart) and [sign-in documentation](https://developers.openai.com/siwc/token-sharing-open-source/sign-in).

Successful Continue/Try again from a genuinely signed-out state selects ChatGPT
app-wide, unless you explicitly chose another provider while sign-in was pending.
Reconnect and permission renewal preserve your current provider and model.
Per-mode overrides and legacy
CLI settings remain intact. A canceled or failed replacement sign-in preserves
the previous verified connection. Reconnect from Settings if a session expires;
manage plan limits at [ChatGPT Settings → Usage](https://chatgpt.com/settings/usage).
Sable never reads another app's Codex/Claude credentials.

For **OpenRouter**, explicitly select OpenRouter in Settings and save your own
API key in its protected entry field. The key is stored separately from settings
at `~/.config/sable/openrouter-key` (0600, in a 0700 directory). Remove it from
Settings when no longer needed. Choose a text model by its OpenRouter model ID;
the default is `openai/gpt-4.1-mini`. OpenRouter uses your API credit. Failed
ChatGPT requests never switch to OpenRouter, a CLI, another model or another
billing path automatically.

For **OpenCode**, select OpenCode in Settings (or on one mode), save an API key
from your [OpenCode Console](https://opencode.ai) workspace, and choose a model.
Rewrites use OpenCode's hosted inference and are billed pay-as-you-go to that
workspace's balance. The key is stored at `~/.config/sable/opencode-key` (0600),
apart from settings and from the OpenRouter key; Sable never reads the OpenCode
CLI's own login. There is no automatic model: a run with none chosen stops before
any request. The menu lists the paid text models your key can use. Free-tier
models are left out because OpenCode serves them only inside its own client.

Sable asks before the first use of OpenCode, because versions from before
OpenCode support cannot read settings that name it or history that holds an
OpenCode run. If you go back to one, it starts with default settings and can
overwrite your modes. It also shows an empty history and records no new runs;
the history file stays intact unless you clear history there. Before OpenCode is
first saved, Sable keeps the last settings file those versions can read at
`~/.config/sable/settings.before-opencode.json`. If that copy cannot be written,
OpenCode is not selected and Sable says why.

### The model a rewrite uses

Each mode uses the app default in Settings unless you give it an override
under **Provider & model** in Modes. Settings lists each override
with its provider and model. Click **Use app default** beside a mode to make
it follow the default, including future changes.

For ChatGPT and OpenCode the model you chose is sent as stored: the model list
fills the menu and never blocks a rewrite, so a model the list omits is marked
"not listed" and still sent. OpenRouter is the exception. Its list is its whole
catalog, so Sable refuses a model that list omits before sending anything.
When a provider rejects a model, the failure names the model, says
whether it is set on the mode or in Settings, and **Choose model** opens that
place. History keeps each failure's HTTP status, provider code, request ID and
the model that was sent.

## Rewrite and review

1. Grant Accessibility in System Settings → Privacy & Security → Accessibility.
2. Select text in your source app.
3. Press **⌃⌥⌘Space**, choose a mode, and enter an instruction if it asks.
   Modes can also have their own direct shortcuts.
4. Review the completed result. Nothing is automatically copied in Review mode.
5. In Normal mode, **Enter copies the final edited output and closes**.
   **Cmd-Enter copies and attempts to paste into the captured source app**.

Paste-back checks the exact live source application and its frontmost PID before
posting Cmd-V. If activation, Accessibility, secure input or delivery prevents a
safe paste, the output stays on the clipboard and a **Copied only** notice tells
you to focus the destination and press Cmd-V yourself. Copy-only acceptance
returns focus without posting a paste key. Paste-back also leaves the result on
the clipboard.

Choose **Copy immediately** in Settings (or per mode) to skip review, copy the
completed result and dismiss safely. An instant direct mode shortcut uses a
non-key progress pill for this workflow. A new invocation cancels the previous
interaction; late results cannot overwrite the current output or close its panel.

Selection capture tries Accessibility first, then a temporary Cmd-C fallback.
The fallback restores the previous clipboard before review. A newer clipboard
ownership change is preserved; cancel/discard never restores over a copy you made
while editing. macOS does not expose a clipboard write's provenance. After
cancellation, Sable restores only a write already sampled before cancellation and
still at its recorded revision. It preserves ambiguous later writes, so a late
native fallback copy may remain on the clipboard. History keeps final accepted and discarded edits, and distinguishes
Review, Copied, Pasted, Discarded, Cancelled and Failed. An incomplete provider
stream is a failure and never becomes a successful result.

## Keyboard controls

| Context | Keys |
| --- | --- |
| Picker | arrows, Ctrl-J/K or Ctrl-N/P move; Enter picks; Esc closes |
| Normal movement | `h j k l`, `w b e`, `0 ^ $`, `gg G`; counts for supported motions; plain `j`/`k` follow wrapped display lines |
| Enter Insert | `i a I A o O` |
| Edit | `x`, `dd`, `dw`, `cw`, `ciw`, `d$` / `D` / `C` |
| Undo / redo | `u` / Ctrl-R in Normal/Visual; Cmd-Z / Cmd-Shift-Z in every mode |
| Visual / local register | `v` characters, `V` whole logical lines (`j`/`k` extend by line); `y`, `d`, `c`, `p` / `P`; `V` then `d` deletes the lines; Cmd-C copies the selection to the system clipboard |
| Search | `/` forward, `?` backward in a footer field; Enter or Cmd-Enter jumps (never copies or pastes), Esc cancels back to where you were, Backspace on an empty query cancels |
| Repeat search | `n` same direction, `N` reverse, both wrap; counts like `2n` work |
| Leave Insert | Esc, `jk` or `jj` within the chord window; slower typing remains literal |
| Leave Visual | Esc, or the same `v`/`V` again, returns to Normal |
| Accept | Outside search, Enter in Normal/Visual copies; Cmd-Enter accepts and pastes |
| Insert Enter | Inserts a newline |
| Discard | Clean Normal Esc; an edited buffer needs a second Esc within 1.5 seconds |

Esc clears a pending count/operator or an open search before discarding. Search is
literal (no regex) and case-insensitive unless the query has an uppercase letter.
The editor supports these basic Vim operations rather than a full Vim environment.
Mouse selection, native text input and IME, including in the search field, use the
native editor.

## Modes, settings and permissions

Modes define a name, instruction, icon, optional instruction prompt, optional
provider/model and result-handling overrides, and a direct shortcut. Open Modes,
History or Settings from the utility window; **Cmd-,** opens Settings.

Preferences live in `~/.config/sable/settings.json`; credentials never live there.
If Sable cannot read that file, it starts with defaults, says so in Settings and
first keeps the file as `settings.unreadable-<date>.json` beside it. If it cannot
keep that copy, it saves nothing over the file until the copy succeeds or you
move the file aside. A file you repair before Sable has saved over it is left
exactly as you repaired it: Sable saves nothing until you restart it, and the
restart loads the file.
A change that cannot be saved is undone on screen, and Sable says why; the
settings in the file stay in effect.
New installs select ChatGPT; existing installs keep their provider until an
explicit choice or successful Continue with ChatGPT. Review is the default for
both new and existing installs. The advanced CLI section preserves Claude/Codex
paths, working directory, timeout and per-mode CLI model aliases.

**Screenshots are optional and off by default.** Enable
`attachesScreenshotsForCLI` only for the advanced CLI path. Capture is deferred
until such a run starts. ChatGPT, OpenRouter and OpenCode are text-only and never take a
screenshot, even if that toggle is enabled. Screen Recording permission is needed
only for that optional CLI attachment; direct rewrites do not require it.
Accessibility is separate: it supports text selection and paste-back.

Moving once from an ad-hoc build to a certificate-backed build changes Sable's
identity. If Accessibility still shows an enabled but stale Sable entry, remove
it and re-add the newly installed Sable in System Settings → Privacy & Security →
Accessibility. Future updates signed with the same certificate-backed identity
should preserve authorization; ad-hoc rebuilds cannot promise that continuity.
See Apple's [code signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements).
Headless signing checks verify identity continuity, not live macOS privacy grants.
Live sign-in, authenticated inference and paste-back into your apps also require
an owner-run check after installation.
