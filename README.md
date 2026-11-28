<img src="docs/icon.png" width="128" alt="Rope app icon">

# Rope

<img src="docs/screenshot.png" alt="Rope showing local and remote files side by side after uploading two sample files to a test server">

## Overview

Rope is a native macOS app for moving files between your Mac and an SSH server. It shows the two file lists side by side and uses the OpenSSH tools that come with macOS.

- **This Mac** shows your local files. Drag items in from Finder or browse to a folder.
- **Server** shows remote files over SFTP. Add a host from your SSH config or enter an SSH command.
- **Send with Rope** lets you pick a destination server and folder directly from Finder.

The name comes from Alfred Hitchcock’s *Rope* (1948).

## Quick start

1. Download the macOS ZIP from the [latest release](https://github.com/ginjae/rope/releases/latest), unzip it, and move **Rope.app** to Applications.
2. Open the app. The release uses an ad-hoc signature. If macOS blocks the first launch, follow [Apple’s instructions](https://support.apple.com/en-us/102445).
3. Click **Add Server**. Choose **SSH Config** to select a named host from `~/.ssh/config`, or choose **SSH Command** and enter a connection like `ssh -p 2222 -i ~/.ssh/id_ed25519 user@host`.
4. Give the server a name and connect. Drag files between the panes or use **Upload** and **Download**.

Requires macOS 14 or later on Apple Silicon or Intel. The server needs SSH with an SFTP subsystem.

## How it works

### Browsing and moving files

Double-click a folder or press **Return** to open it. Click a folder in the path bar to go back to it. Double-click the path bar or press **⇧⌘G** to type a path. Each pane’s filter searches the open folder.

| Drag | Drop on | Result |
| --- | --- | --- |
| Items on this Mac or in Finder | The server pane | Upload |
| Items on the server | The Mac pane | Download |
| Items in either pane | A folder in the same pane | Move into that folder |
| Items in either pane | A folder in the path bar | Transfer or move into that folder |

A folder row or a path-bar folder sets the destination. Dropping into the list itself uses the open folder. Mac files can also be dragged out to Finder. To download server files, drop them in the Mac pane.

Right-click to create a folder, rename an item, or delete it. The Mac pane moves items to the Trash. On the server, deletion is permanent and asks for confirmation, and deleting a symbolic link leaves its target in place. Moving within a pane preserves existing items if names collide.

| Shortcut | Action |
| --- | --- |
| ⌘↓ / ⌘↑ / ⇧⌘H | Open / enclosing folder / home |
| ⇧⌘N | New folder |
| ⌘U / ⇧⌘U | Upload selected / choose files to upload |
| ⌘D / ⇧⌘D | Download selected / choose where to download |
| ⌘R / ⇧⌘. | Refresh / toggle hidden files |

### Finder Quick Send

Select files in Finder and choose **Services → Send with Rope** from the context menu. Pick a saved server, browse from its home directory or enter a path, and click **Send Here**. Quick Send uses an existing folder and keeps your choice when you retry.

### Connections and privacy

Rope reads named hosts and their **Include** files through your SSH configuration. The app stores server profiles in `~/Library/Application Support/Rope/servers.json`. A profile linked to your SSH config stores the alias, so changes to host, user, port, key, or jump host take effect the next time you connect.

The system SSH client handles keys, agent access, and host verification. Rope passes password and passphrase prompts to the SSH process without storing the answers. The app has no telemetry or update service. Its network activity comes from the SSH connections you start, including behavior configured in OpenSSH.

### Transfers

Rope copies files via `scp` over SFTP. It reuses the SSH connection and copies up to three files in parallel by default. Change the limit under **Settings → Parallel Transfers**. Progress shows completed files and active workers.

Each file is staged beside its destination before being renamed into place. If a transfer fails or is cancelled, retry can skip files that finished and starts unfinished files from the beginning. If files already exist, choose **Skip Existing** or **Replace & Merge**. Both choices keep other files in matching destination folders. Rope preserves symbolic links and copies regular-file timestamps and modes. Remote atomic replacement requires the server’s `posix-rename` SFTP extension.

## Troubleshooting

- **Send with Rope is missing in Finder.** Put Rope in Applications, open **Rope → Settings → Refresh Finder Service**, then check **System Settings → Keyboard → Keyboard Shortcuts → Services**.
- **The connection dropped.** Click **Try Again** to reconnect and reopen the folder you were in.
- **A folder is missing from the list.** Clear the filter or toggle hidden files with **⇧⌘.**.

## Build from source

Requires Swift 6 or later, available with Xcode or its Command Line Tools.

```bash
./scripts/bundle.sh                             # → build/Rope.app
./scripts/bundle.sh --arch arm64 --arch x86_64    # Apple Silicon and Intel
./scripts/bundle.sh --install                   # also replaces the installed app
./scripts/test.sh
ROPE_RUN_SSH_TESTS=1 ./scripts/test.sh
```

The opt-in integration tests use a disposable SFTP-only server on localhost. Run `python3 scripts/ui-fixture.py` for a disposable server with sample files for manual UI checks. Use `ROPE_STATE_DIRECTORY=/path/to/temporary/state` to isolate app preferences.

## License

The project is available under the [MIT License](LICENSE).
