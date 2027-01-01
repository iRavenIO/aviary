# Update or remove Aviary

Aviary has no updater and no uninstaller. This page gives the steps by hand. They need no administrator
password if you installed Aviary yourself. Type the commands in Terminal, one block at a time.

- [What Aviary keeps on your Mac](#what-aviary-keeps-on-your-mac)
- [Update](#update)
- [Go back to an older version](#go-back-to-an-older-version)
- [Remove the app and keep your work](#remove-the-app-and-keep-your-work)
- [Remove everything](#remove-everything)

## What Aviary keeps on your Mac

| What | Where |
|---|---|
| The app | `/Applications/Aviary.app` |
| Your work: runs, changes, sealed logs, images, saved memory, browser data | `~/Library/Application Support/Aviary Preview` |
| Settings, the `aviary` command, the service's log | `~/.aviary-preview` |
| Sign-ins, credentials, browser logins, and the keys and marks that seal the logs | Your login keychain, in items whose service name starts with `com.iraven.aviary.` |
| The commands for the terminal, such as `aviary` and `claude` (only if you added them) | `~/.aviary/bin`, and the lines between `# >>> aviary >>>` and `# <<< aviary <<<` in `~/.zshrc`, `~/.bash_profile` or `~/.config/fish/config.fish` |
| The connection for Claude Desktop (only if you turned it on) | `~/.aviary/ssh/config`, and three marked lines at the top of `~/.ssh/config` |
| Preferences of the app | `~/Library/Preferences/com.iraven.aviary.plist` |

The released app uses the folders with "Preview" in their names. That is correct.

Aviary has a background service. It runs only while the app is open and leaves nothing in
`~/Library/LaunchAgents`.

## Update

1. Finish or stop your runs and wait for an image build to end. `aviary ps` lists the active runs.
   Quitting ends every run. A run marked to keep running comes back when Aviary opens again. An image
   build is cancelled and has to start again.
2. Quit Aviary: click its icon in the menu bar, then **Quit Aviary**. Closing the window is not enough.
3. If you may want to go back later, [make a copy first](#go-back-to-an-older-version).
4. Open the new disk image, drag Aviary to Applications and choose **Replace**.
5. Open Aviary from Applications.

Your runs, logs, images, settings, sign-ins and terminal commands stay. After an update the next run waits
until Aviary has built a new image. That takes 10 to 40 minutes, or longer on a slow network. Open Aviary once after an
update and let the build end before you need a run.

## Go back to an older version

An older Aviary does not open a database that a newer one has changed. It says that the database was made by a
newer Aviary, and changes nothing. To be able to go back, copy both folders **before** the update, with
Aviary quit:

```sh
cp -Rcp "$HOME/Library/Application Support/Aviary Preview" "$HOME/Library/Application Support/Aviary Preview before update"
cp -Rcp "$HOME/.aviary-preview" "$HOME/.aviary-preview-before-update"
```

The copy takes almost no space at first. If a copy with that name is already there, use another name.

To go back, quit Aviary, put the older app in Applications, then put the copies in place:

```sh
mv "$HOME/Library/Application Support/Aviary Preview" "$HOME/Library/Application Support/Aviary Preview newer"
mv "$HOME/.aviary-preview" "$HOME/.aviary-preview-newer"
mv "$HOME/Library/Application Support/Aviary Preview before update" "$HOME/Library/Application Support/Aviary Preview"
mv "$HOME/.aviary-preview-before-update" "$HOME/.aviary-preview"
```

What you did after the copy is then only in the folders named "newer". Aviary also notices that the log is
older than the last one it sealed. Open Settings, Data and choose **Go on from this log**. macOS asks for an
administrator's password, unless the lock in the sidebar is open.

## Remove the app and keep your work

1. In Aviary, open Settings and turn off **Open at login** if it is on.
2. Take away the terminal commands and the connection for Claude Desktop. The first line shows what would go,
   the second removes it:

   ```sh
   "$HOME/.aviary-preview/bin/aviary" shims remove
   "$HOME/.aviary-preview/bin/aviary" shims remove --yes
   ```

   A file of your own in `~/.aviary/bin` stays.
3. Finish or stop your runs, then quit Aviary: its icon in the menu bar, **Quit Aviary**.
4. Check that the background service has ended. This must print nothing:

   ```sh
   launchctl list | grep 'com\.iraven\.aviary\.preview\.'
   ```

   If it prints a line, log out of your Mac and in again.
5. Drag Aviary from Applications to the Trash.

Your work, settings and keychain items stay. Install Aviary again to go on with them. The setup window puts the
terminal commands back.

To take away one credential only, and nothing else, use `aviary credential list` and
`aviary credential remove <slot>` while Aviary is open.

## Remove everything

**This cannot be undone.** Every run, every change you have not applied, every sealed log, every image and all
saved memory are gone for good. So are the keys that seal the logs. Files in your own project folders stay.

### 1. Save what you need, with Aviary open

- Apply the changes you want to keep, in the Review of each run.
- Write the log of a run to a file. `aviary verify` names every run:

  ```sh
  aviary verify
  aviary run export <run> --output "$HOME/Desktop/<run>.log"
  ```

  The file holds the log and its public keys. It does not hold the changed files or the image.
- Print the memory you want to keep, one file at a time, in the project's folder: `aviary memory list`, then
  `aviary memory show <path> --agent <id>`.

### 2. Remove the app

If you are signed in to a server, choose **Sign out** in Settings. Then do all the steps of
[Remove the app and keep your work](#remove-the-app-and-keep-your-work). Do not go on while the check in its
step 4 prints a line.

### 3. Delete the two folders

Finished images are locked, so a plain delete fails with "Operation not permitted". The first two lines unlock
them:

```sh
chflags -R nouchg "$HOME/Library/Application Support/Aviary Preview"
chmod -R u+w "$HOME/Library/Application Support/Aviary Preview"
rm -rf "$HOME/Library/Application Support/Aviary Preview"
rm -rf "$HOME/.aviary-preview"
```

If you made copies before an update, delete them the same way, by their own names.

`~/.aviary` is now empty or gone. This line removes it only when it is empty. "No such file or directory" means that
it is gone already:

```sh
rmdir "$HOME/.aviary"
```

### 4. Delete the keychain items

List them first. Every name must start with `com.iraven.aviary.`:

```sh
security dump-keychain | sed -n 's/^ *"svce"<blob>="\(com\.iraven\.aviary\.[^"]*\)"$/\1/p' | sort -u
```

The command reads names only, no secret. This one deletes exactly the items of that list:

```sh
security dump-keychain | sed -n 's/^ *"svce"<blob>="\(com\.iraven\.aviary\.[^"]*\)"$/\1/p' | sort -u |
while IFS= read -r name; do
  while security delete-generic-password -s "$name" >/dev/null 2>&1; do :; done
done
```

Run the list again. It must print nothing. The item `Claude Code-credentials` belongs to Claude Code, not to
Aviary. Leave it.

### 5. Delete the preferences

The last four are folders that macOS makes for some apps. It is no fault if they are not there:

```sh
defaults delete com.iraven.aviary
rm -f "$HOME/Library/Preferences/com.iraven.aviary.plist"
rm -rf "$HOME/Library/Caches/com.iraven.aviary"
rm -rf "$HOME/Library/HTTPStorages/com.iraven.aviary"
rm -rf "$HOME/Library/WebKit/com.iraven.aviary"
rm -rf "$HOME/Library/Saved Application State/com.iraven.aviary.savedState"
```

### 6. What only you can know

- A line for command completion, if you added one to your shell's startup file. It names `.aviary-preview`.
- A `Host` block that you copied from `aviary ssh-config` into `~/.ssh/config`.
- The SSH connection `aviary` that you added in Claude Desktop. Delete it there.
- A folder `.aviary` inside a project. It holds that project's settings and may be in its Git history.
- `/Library/Application Support/Aviary`. Only an administrator puts files there. Ask before you remove it.
- If you built Aviary from source: the link `~/.local/bin/aviary`. Delete it with `rm "$HOME/.local/bin/aviary"`.

## If the app is already in the Trash

The command of step 2 no longer works then. Put Aviary back from the Trash, or install it again, and follow the
steps. To do it by hand, delete these and nothing else:

- in your shell's startup file, the lines from `# >>> aviary >>>` to `# <<< aviary <<<`;
- in `~/.ssh/config`, the three lines from `# BEGIN Aviary (added by aviary desktop enable)` to `# END Aviary`;
- the files `~/.aviary/ssh/config` and, in `~/.aviary/bin`, those whose second line names `aviary`.
