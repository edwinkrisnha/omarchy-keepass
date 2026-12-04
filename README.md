# KeePass

A bar widget for Omarchy that unlocks a KeePass (`.kdbx`) database, lets you browse and search its entries, and copies usernames, passwords, and TOTP codes to the clipboard. You can also add, edit, and delete entries and groups. It runs `keepassxc-cli` under the hood, so it works with the same databases as KeePassXC.

![The KeePass panel: a group tree with two same-named entries told apart by username, and an entry's details](preview.png)

## Requirements

- `keepassxc-cli`, from the `keepassxc` package (`omarchy pkg add keepassxc`)
- `python3` with PyGObject (`python-gobject`), used to parse the database export and to open the file chooser
- `xdg-desktop-portal` with a file chooser backend, such as `xdg-desktop-portal-gtk`; Omarchy ships both
- `wl-clipboard` and `notify-send`, which Omarchy ships
- Omarchy 4.5 or later

## Install

```sh
omarchy plugin add https://github.com/edwinkrisnha/omarchy-keepass.git --enable
```

For local development, symlink the checkout instead:

```sh
ln -s ~/source/omarchy/omarchy-keepass ~/.config/omarchy/plugins/edwin.keepass
omarchy-shell shell rescanPlugins
omarchy plugin enable edwin.keepass --section right
```

The shell's hot reload doesn't follow symlinks. After editing `BarWidget.qml`, run `omarchy restart shell`.

## Usage

Click the lock icon in the bar. If you haven't set a database in `shell.json`, click the path field (or press Enter on it) to choose your `.kdbx` file in the system file chooser. Then enter your master password and press Enter. The plugin remembers the last database you opened in `~/.local/state/omarchy-keepass/database`.

Once the database is unlocked, the icon shows an open lock with an accent dot.

With the search box empty, the panel shows your groups as a tree. If every entry is inside one top-level group, that group starts expanded. Each entry row shows its title and username, so entries that share a title (for example, several called "Email") are easy to tell apart.

Type to search instead: each word must match the title, username, URL, or group. Results are a flat list with title matches first, and each result shows its group.

| Key | Action |
|---|---|
| Click, Tab, or → on an entry | Open its details |
| Enter | Copy password, or open/close a group |
| Shift+Enter | Copy username |
| Ctrl+O | Open the URL (http/https only; other URLs are copied) |
| Up/Down, Ctrl+J/K, Ctrl+N/P, PgUp/PgDn | Move the selection |
| Right / Left | Expand a group or step into it / collapse it or go to its parent |
| Ctrl+L | Lock |
| Esc | Clear the search, then close |

The selected or hovered entry also shows buttons for these actions.

### Details

An entry's details show its username, password (hidden), TOTP, URL, custom attributes, attachment names, notes, and last-modified time, each with a copy button. Notes are selectable text. Protected custom attributes, such as a PIN, are hidden and can only be copied.

| Key | Action |
|---|---|
| Ctrl+R | Show or hide the password (it hides again after 30 seconds) |
| Enter / Shift+Enter | Copy password / username |
| Ctrl+O | Open URL |
| Up/Down | Scroll |
| Esc, ←, Backspace | Back to the list |

Press **E** or click the pencil to edit the entry.

### Adding and editing entries

Click **+** in the header to add an entry. It goes into the group of the selected row unless you choose another. In an entry's details, press **E** or click the pencil to edit its title, username, password, URL, and notes. In either form, the dice button generates a 24-character password and the eye shows it. Ctrl+S saves and Esc cancels. When editing, the password only changes if you type or generate a new one.

How a save works: `kp-helper` exports the database, applies the change to that entry (matched by UUID, so entries that share a title are fine), imports the result into a temporary database under `$XDG_RUNTIME_DIR`, and runs `keepassxc-cli merge` into your file. The plaintext export only goes through pipes, never to disk. The merge keeps the entry's previous version in its history, and leaves your database's encryption settings and everything else alone. Before each save, the previous file is copied to `<name>.old.kdbx`, the same name KeePassXC uses for its own backups. The copy is checked before it replaces the old backup, so a failed copy never leaves you without one. Writes from the panel (saves, edits, deletes) are serialized per database with a lock in `$XDG_RUNTIME_DIR`, held for the whole read-change-write. Several panels open at once (one per monitor), or saves in quick succession, can't discard each other's changes.

### Deleting entries

In an entry's details, press **Del** or click the trash button, then confirm. As in KeePassXC, the entry moves to the Recycle Bin, where you can restore it from KeePassXC.

The panel only deletes by moving to the Recycle Bin, with the same export-and-merge as a save, matched by UUID. Deleting any other way means rewriting the whole file by path (`keepassxc-cli rm`), and with no lock shared with KeePassXC, a save KeePassXC made at the same moment could be lost. So when a database has no Recycle Bin yet, the panel asks you to delete that item in KeePassXC once, which creates the Recycle Bin; after that, deleting works from the panel. If the Recycle Bin is turned off, every delete would be permanent, so those stay in KeePassXC. Deletes keep the same `<name>.old.kdbx` backup as saves. The delete only goes ahead if it still matches what you confirmed: if the database changed in between (for example, the Recycle Bin is gone), nothing is deleted and the panel asks you to confirm again.

### Groups

Hover over or select a group in the tree to get its buttons: new entry in this group, new group inside it, rename (**F2**), and delete (**Del** while the search box is empty). The header has a button for a new top-level group. Empty groups show in the tree too.

Group names can't contain `/` and can't repeat a sibling's name, because both would make group paths ambiguous. Renaming keeps everything inside the group. Deleting a group asks first, says how many entries it holds, and moves it with everything in it to the Recycle Bin. As with entries, this only works when the database has a Recycle Bin; otherwise the panel leaves the delete to KeePassXC. The top-level group can't be renamed or deleted.

If KeePassXC has the database open, it reloads the file after a save. If KeePassXC has unsaved changes, save them there first, or KeePassXC will ask you to merge.

Notes, custom attributes, and a revealed password load only when you open an entry. They're cleared when you go back, close the panel, or lock. The header has expand-all/collapse-all, reload, and lock buttons.

### Hotkey and IPC

```sh
omarchy-shell edwin.keepass toggle   # also: open, close, lock
```

To bind it, add a line like this to `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + SHIFT + K", "KeePass", "omarchy-shell edwin.keepass toggle")
```

## Configuration

Click the gear button in the panel header to change these settings. Changes save right away. Changing the default database while one is unlocked locks it first.

You can also set them yourself on the widget's entry in `~/.config/omarchy/shell.json`:

```json
{
  "id": "edwin.keepass",
  "database": "~/Documents/Passwords.kdbx",
  "keyFile": "~/Documents/Passwords.keyx",
  "autoLockMinutes": 10,
  "clipboardSeconds": 20,
  "closeOnCopy": true,
  "lockWithScreen": true
}
```

You can also set them from the command line, for example `omarchy bar set edwin.keepass database ~/Documents/Passwords.kdbx`.

| Key | Default | Meaning |
|---|---|---|
| `database` | last used | Path to the `.kdbx` file. When set, it pre-fills the path field. |
| `keyFile` | none | Key file, if the database uses one. If you leave the master password empty, the plugin unlocks with the key file alone. |
| `autoLockMinutes` | `10` | Minutes without activity before the database locks. Set `0` to turn auto-lock off. |
| `clipboardSeconds` | `20` | Seconds before a copied password or TOTP code is cleared. The clipboard is cleared only if it still holds that value. Set `0` to keep it. |
| `closeOnCopy` | `true` | Close the panel after you copy something or open a URL. |
| `lockWithScreen` | `true` | Lock the database when the screensaver starts or the screen locks (including before suspend). |

## Security notes

- While the database is unlocked, the shell process holds the master password in memory. Locking, auto-lock, or a failed reload clears it. Every action reopens the database with `keepassxc-cli`, which runs the key derivation function again. With strong KDF settings, each copy can take about a second.
- Secrets never go in process arguments or environment variables, which other processes can read through `/proc`. The panel writes the master password, and any new password you save, to the helper's stdin. The helper passes them on to `keepassxc-cli` and `kp-xml` only through pipes and file descriptors.
- When the database opens, `kp-helper` and `kp-xml` turn the XML export into entry metadata: UUID, title, username, URL, group, and whether the entry has TOTP. Passwords, notes, and TOTP seeds don't reach the shell then; notes and unprotected custom attributes load only for an entry whose details you open, and a password only when you reveal it. When you copy one, the helper exports the database again and takes just that field from the entry with that UUID. TOTP codes are computed locally from the entry's `otp` URI or legacy `TOTP Seed`/`TOTP Settings`, including Steam codes.
- Copied secrets are marked with `wl-copy --sensitive`. Omarchy's clipboard history and other managers that respect that hint don't record them.
- The widget displays all database text as plain text, and notification bodies are markup-escaped.
- The panel can't delete permanently (or in a database without a Recycle Bin), move entries or groups, empty or restore from the Recycle Bin, or edit custom attributes, TOTP settings, or attachments. Use KeePassXC for those.

## Limitations

- Field references are resolved only when you copy a field, and only in the `{REF:<field>@I:<uuid>}` form (by UUID), which is what KeePassXC creates. Only password and custom-field copies, which are auto-cleared, resolve password references. Copying a username, URL, or notes resolves other references but leaves a password reference as it is, so it can't put a password on the clipboard without the timer. References that search by title or other fields are copied as they are. The details view and the editor show notes and custom fields as stored, so a reference to another entry's password stays a reference and is never shown or saved as plain text.
- Entries in the Recycle Bin are hidden.
- YubiKey challenge-response isn't supported.
- Each monitor's bar has its own panel and its own lock state. `omarchy-shell edwin.keepass lock` locks all of them.

## Removal

```sh
omarchy plugin remove edwin.keepass
rm -rf ~/.local/state/omarchy-keepass
```
