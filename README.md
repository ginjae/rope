<img src="docs/icon.png" width="128" alt="Rope app icon">

# Rope

A small, native macOS app for moving files between your Mac and your SSH servers. The name comes from Alfred Hitchcock's *Rope*: one connection, two ends.

Rope starts with **no servers**. Add the connections you want, browse your local and remote files side by side, and upload or download without rebuilding SSH commands each time. The interface is in English.

## Getting started

Requires macOS 14 or later. This source build runs on the Mac's native architecture and is ad-hoc signed.

```sh
./scripts/bundle.sh
open build/Rope.app
```

Keep the app in a stable location, such as `/Applications`, for Finder integration. `./scripts/bundle.sh --install` builds the app and replaces the installed copy, or installs it in `/Applications`. The app requires no Python, Homebrew, or third-party Swift packages. Building requires Xcode or its Swift 6 command-line tools.

1. Click **Add Server**.
2. Choose **SSH Config** to select a named `Host` from `~/.ssh/config`, including its `Include` files. Or choose **SSH Command** and enter a connection such as `ssh -p 2222 -i ~/.ssh/id_ed25519 user@host`.
3. Give the server a display name and add it. Rope connects and opens its home directory (`~`).
4. Drag files between the two panes: **This Mac** on the left, the server on the right. Or select items and click **Upload** or **Download**.

Double-click a folder, or press **Return**, to open it. Click a folder in the path bar to go back to it; double-click the path bar, or press **⇧⌘G**, to type a path. Filter fields search the displayed folder. Right-click a saved server to connect, edit, or remove it.

## Drag and drop

| Drag | Drop on | Result |
| --- | --- | --- |
| Items on this Mac or in Finder | The server pane | Upload to the open folder |
| Items on the server | The Mac pane | Download to the open folder |
| Items in either pane | A folder in the same pane | Move into that folder |
| Items in either pane | A folder in the path bar | Transfer or move into that folder |

Dropping on a folder row targets that folder; dropping anywhere else in the list targets the open folder. Moves never replace an existing item: a name that is already taken stops the move, and a folder cannot move into itself. Moving between Mac folders on different volumes copies, as Finder does. Mac items can also be dragged out to Finder or other apps. Server items cannot be dropped in Finder; drop them in the Mac pane to download them.

## Managing files

Right-click items or empty space for the actions below, or use the File and Go menus. Shortcuts act on the list that has keyboard focus.

| Action | Shortcut | On this Mac | On the server |
| --- | --- | --- | --- |
| New Folder | ⇧⌘N | ✓ | ✓ |
| Rename… | — | ✓ | ✓ |
| Move To… (type a path such as `~/archive`) | — | | ✓ |
| Move to Trash / Delete… | ⌘⌫ | Trash, restorable from Finder | Permanent, after confirmation |
| Open / Enclosing Folder / Home | ⌘↓ / ⌘↑ / ⇧⌘H | ✓ | ✓ |
| Upload Selected / Upload Files… | ⌘U / ⇧⌘U | | |
| Download Selected / Download To… | ⌘D / ⇧⌘D | | |
| Refresh / Show Hidden Files | ⌘R / ⇧⌘. | ✓ | ✓ |

Server deletes include everything inside folders. Symbolic links are removed, never followed, so files they point to are kept. Removals and multi-item moves are pipelined over the browsing session's SFTP channel, so a large folder does not pay one network round trip per file. The Mac folder refreshes on its own when Finder or a download changes it. If the connection drops, **Try Again** reopens the folder you were in.

## Finder Quick Send

Select files or folders in Finder, then choose **right-click → Services → Send with Rope**. Pick one of your saved servers to browse from its **home directory (`~`)**. Open a folder to choose it, or enter a path, then click **Send Here**. The home and parent buttons help you navigate, and hidden folders can be shown. Typed paths are validated before sending. Choosing a different server starts again at that server's home.

Quick Send uses the chosen existing folder. It does not create a default destination directory or move the main app's browser. Retrying keeps the chosen destination.

The service is provided by the app itself; no Automator workflow or Finder Sync extension is installed. If the item is missing, open **Rope → Settings → Refresh Finder Service**, then check **System Settings → Keyboard → Keyboard Shortcuts → Services**. Opening files with Rope also opens Quick Send. Adding a first server does not upload any files by itself.

## Connections

Rope saves its own server list in `~/Library/Application Support/Rope/servers.json`. It reads your SSH config on demand and leaves it unchanged. A config-based server stores the alias, so subsequent changes to its host, user, key, port, or jump host take effect through OpenSSH.

Custom connections accept `ssh` optionally, then `-p`, `-i`, `-J`, `-l`, `-F`, `-o`, `-c`, `-4`, `-6`, `-A`, `-a`, `-C`, or verbose flags, followed by the destination. Quote paths containing spaces. Shell programs, remote commands, and port-forwarding commands are not accepted. Rope manages session and multiplexing options itself. Edit `~/.ssh/config` directly for additional OpenSSH configuration.

The system `/usr/bin/ssh` handles keys, your SSH agent, Keychain options in SSH config, and host-key verification. Passwords and key passphrases can be entered in a native SSH prompt and are passed directly to OpenSSH, without saving them in Rope. Unknown hosts use OpenSSH's normal confirmation; changed host keys are not silently accepted.

The remote server only needs SSH with an SFTP subsystem. Remote directory browsing and metadata operations use SFTP v3, without requiring Python, parsing `ls`, or running remote shell commands on filenames. Remote filenames must be UTF-8.

## Transfers and performance

Rope uses the Mac's **`/usr/bin/scp` over SFTP**, with **3 simultaneous files by default**. Set **Settings → Parallel Transfers → Simultaneous files** to a limit from 1 to 8. The server does not need a separate copy program installed.

- Folder selections are enumerated without following symbolic links, and their individual files enter the same bounded parallel queue. Small files inside a single folder can therefore transfer concurrently. Files with spaces, quotes, wildcards, backslashes, or newlines keep their literal names.
- SSH channels reuse a connection for up to 60 seconds. This reduces authentication and connection setup between browsing and transfers. Private control sockets live in `/tmp/rope-<uid>`.
- Each copied file is sent in full. Multiple files use concurrent scp processes; a single large file uses scp's existing SFTP request pipeline and is not split into parallel chunks. Throughput depends on the network, CPU, and storage.
- Compression is off by default to avoid extra CPU work on fast networks or already-compressed files. Enable it per server for slower links.
- Progress reports **completed files and active workers**. A file remains in progress until scp finishes; the app does not estimate a byte percentage from terminal output. Transfer jobs run one at a time, with parallel files inside each job.
- Each file is copied into a private `.rope-transfer-<UUID>` staging directory beside its destination. A completed file is renamed into place, so failed or cancelled transfers do not truncate an existing destination file. Temporary files are cleaned up on completion or cancellation when the server is reachable. Connection loss may leave hidden staging directories behind.
- **Retry restarts unfinished files from the beginning.** There is no partial-file resume or delta update. Files that completed before cancellation are kept and can be skipped on retry.
- Symbolic links are preserved with SFTP metadata operations rather than passed to recursive scp, which would follow them. Regular-file timestamps and modes are copied with scp's `-p`; directory timestamps, special devices, owners, ACLs, extended attributes, and hard-link relationships are not replicated.

If matching top-level items exist, Rope asks you to **Skip Existing** or **Replace & Merge**. Skipping keeps existing files while adding new files inside matching folders. Replacing copies matching files in full and merges directories, keeping other destination files. Skip mode also refuses to overwrite files that appeared after preflight. Existing symbolic links are not traversed as destination folders. Source paths that would map to the same destination are rejected. Source files are never removed.

Atomic replacement on a remote server uses the OpenSSH-compatible `posix-rename` SFTP extension. If a server cannot replace a file atomically, Rope keeps the existing file and reports an error instead of deleting it first.

Transfer history is kept for the current app session. Rope has no telemetry, update service, or application network requests other than the SSH connections you initiate. SSH configuration may itself configure proxy commands or other connection behavior.

## Development and verification

```sh
./scripts/test.sh
ROPE_RUN_SSH_TESTS=1 ./scripts/test.sh
./scripts/bundle.sh
```

The tests cover SSH parsing and config includes, preferences migration, empty initial state, SFTP browsing, file operations on both sides (create, rename, move, recursive delete without following links, pipelined batches), drag routing and pasteboard contents, folder sorting and filtering, scp argument mapping, concurrency limits, cancellation of all active workers, and literal filename handling. Browser tests run the real protocol against `/usr/libexec/sftp-server` in a temporary folder, without SSH or network access. The opt-in SSH tests start a disposable SFTP-only server on `127.0.0.1`, generate temporary keys, and verify uploads, downloads, folder merging, symbolic links, replacement, cancellation cleanup, and restarting a cancelled copy. Remote shell commands are disabled in that fixture. Tests do not connect to your saved servers. They need permission to run local processes; the opt-in tests also need localhost listening permission.

For manual UI checks, `python3 scripts/ui-fixture.py` creates a disposable local SSH server and prints its connection arguments. Add that connection in Rope and use only its sample files. The fixture includes nested and hidden destination folders for checking Quick Send navigation. Remove the test profile when finished, then enter `stop` in the fixture terminal. `ROPE_STATE_DIRECTORY=/path/to/temporary/state` can be used to isolate app preferences during development.

The project follows the existing `usage-overlay` and `vertigo` SwiftPM, native SwiftUI, and app-bundling conventions. `scripts/bundle.sh` creates `build/Rope.app`, converts the transparent 1024px `Resources/AppIcon.png` into a multi-resolution `.icns`, includes the native askpass helper, and verifies its ad-hoc signature. The original icon artwork is in `Resources/AppIcon-source.png`. No distribution certificate or notarization is configured.

Protocol and implementation references: [OpenSSH configuration](https://man.openbsd.org/ssh_config), [SFTP v3 protocol](https://www.ietf.org/archive/id/draft-ietf-secsh-filexfer-02.txt), [scp options](https://man.openbsd.org/scp.1), [Apple Services](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html).
