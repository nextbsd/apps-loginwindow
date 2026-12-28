# apps-loginwindow

loginwindow for NextBSD: the graphical login on the NextBSD [WindowServer](https://github.com/nextbsd/apps-windowserver).

It shows one login panel on a black screen, checks the name and password with PAM, and starts the user's desktop session. When the session ends it cleans up and shows the panel again.

This is a proof of concept.

![The login panel: the NextBSD cube, "NextBSD" and "The BSD of the 21st century." in a black header, Name and Password fields, Restart, Shut Down and Log In buttons, and "NextBSD 27.0.0" at the bottom of a black screen](docs/loginwindow-headless.png)

Captured from a headless WindowServer with `wsctl snapshot`.

## What it is

- A GNUstep app, `loginwindow.app`, that runs as root. It is a client of WindowServer through the GNUstep `nextbsd` backend.
- A LaunchDaemon, `org.nextbsd.loginwindow`. Its plist is installed inside the app; enabling the graphical login copies it to `/System/Library/LaunchDaemons`.
- A PAM service, `/etc/pam.d/loginwindow`.

The panel is drawn by loginwindow itself to the NextBSD Desktop Theme design. It doesn't use the GNUstep theme, because it runs as root and should look the same on every machine. The text is Inter.

## Building and installing

On NextBSD, with the GNUstep core libraries, the `nextbsd` backend and WindowServer installed:

```sh
. /System/Library/Makefiles/GNUstep.sh
gmake
gmake install        # as root; DESTDIR=... works
```

| What | Where |
|---|---|
| App | `/System/Library/CoreServices/loginwindow.app` |
| LaunchDaemon plist | `/System/Library/CoreServices/loginwindow.app/Resources/org.nextbsd.loginwindow.plist` |
| PAM service | `/etc/pam.d/loginwindow`, only if there isn't one yet |

## Trying it

From a text console (not from X), as root:

```sh
/usr/libexec/WindowServer/ws-session start
/System/Library/CoreServices/loginwindow.app/loginwindow
```

Or let launchd run it, the way it will at boot:

```sh
/usr/libexec/WindowServer/ws-session start
launchctl load -F /System/Library/CoreServices/loginwindow.app/Resources/org.nextbsd.loginwindow.plist
```

`launchctl unload` on the same file stops it. That also ends a session that is running. `ws-session stop` gives the console back.

To try it without a display, start a private headless server and point loginwindow at it with `WS_SERVICE_NAME`. See the [WindowServer README](https://github.com/nextbsd/apps-windowserver#trying-it-without-a-display).

## Logging in

Type the name, then Tab and the password, then Return or click Log In. An account without a password logs in with an empty one, as on the text console. A wrong password shakes the panel and clears the password.

Restart and Shut Down ask once more in the panel itself: the first click changes the button to "Confirm Restart" or "Confirm Shut Down", and a second click within five seconds runs `/sbin/shutdown -r now` or `/sbin/shutdown -p now`.

### The text console (`>console`)

As on macOS, the name `>console` (no password) gives the screen to a text login on the console. The panel goes, WindowServer gives the screen to the kernel console (it drops DRM master), and launchd runs a one-shot getty on `/dev/console` from `Resources/org.nextbsd.loginwindow.console.plist`. loginwindow follows that getty, and the login(1) it becomes, with `EVFILT_PROC`. When it exits, loginwindow unloads the job, WindowServer takes the screen back and the panel comes again. If loginwindow is stopped meanwhile, the job goes and the screen comes back too. With a serial console (`kern.console` lists no `ttyv`), `>console` is refused, since the serial getty is there already.

`/dev/console` belongs to whoever is at the screen, as on macOS. It is the user's, with their primary group and mode 0622, during a session, and root's, 0600, at the login window. So `stat -f %Su /dev/console` names the console user.

### PAM

loginwindow uses its own service, `loginwindow`. It is NextBSD's `login` stack without two lines:

- `pam_self` would let anyone log in as root without a password, because loginwindow itself runs as root.
- `pam_launchd` is left out because launchd Aqua sessions don't work on NextBSD yet (nextbsd-userland#372).

## Sessions

After a good login, loginwindow hides the panel and starts the session straight away, with no animation:

1. It forks a child that calls `setsid()`, so the session gets its own session id, and `setusercontext(LOGIN_SETALL)`, which sets the groups, uid, resource limits, umask, `PATH` and the login class environment. It sets `HOME`, `USER`, `LOGNAME` and `SHELL`, adds the PAM environment, and changes to the home folder.
2. The child runs `Resources/session` with `/bin/sh`. The script sources `GNUstep.sh` and starts `gdnc --no-fork` and `gpbs --no-fork`, so both stay in the session. It runs `wsctl settings reload`, which sends the user's WindowServer settings (`~/Library/Preferences/org.nextbsd.WindowServer.plist`: keyboard layouts, key repeat, pointer and touchpad) to WindowServer, on top of the system's for this session. WindowServer can't read users' files itself, and it drops these values again when the session's record goes away, so the login panel has the system's settings, except for the keyboard: it keeps the last user's layouts, so a password is typed on the layout its owner uses (nextbsd/nextbsd#886). Then the script starts the session apps.
3. The apps are listed in `~/Library/LoginWindow/SessionApps` if that file exists, or else in the app's `Resources/SessionApps`, which lists Dock (the Dock, `Dock.app` from nextbsd/apps-dock) and Workspace. Workspace draws the desktop background itself. An app that isn't installed is skipped. `Dock.app` and `DockWM.app` (the Dock's old name) each start whichever of the two is installed, `Dock.app` first, so an older list or an older Dock still starts the Dock once. They are looked for in `~/Applications`, `/System/Library/CoreServices` (where the `NextBSD-desktop` package installs Workspace and the Dock), `/System/Applications`, `/Local/Applications` and `/Network/Applications`, in that order, so a copy in `~/Applications` still comes first. The last app runs in the foreground. When it quits, the session ends, like `.xinitrc` under X today.

The session's output goes to `~/Library/Logs/LoginWindowSession.log`.

### Choosing the WindowServer backend

Session apps must use `libgnustep-nextbsd` without loginwindow changing the user's own defaults, and with unmodified GNUstep libraries. Passing `-GSBackend` on the command line isn't an option, because Terminal runs its arguments as a shell command.

libs-base reads its configuration file from `GNUSTEP_CONFIG_FILE` when that is set. It also merges `GlobalDefaults.plist` from the same folder into the `GSConfigDomain` defaults. So, for every login, loginwindow writes `/var/run/loginwindow/GNUstep/`:

- `GNUstep.conf`, a copy of the system `/System/Library/Preferences/GNUstep.conf`, so all paths stay the same
- `GlobalDefaults.plist`, the system one (if any) plus `GSBackend = libgnustep-nextbsd`

It then sets `GNUSTEP_CONFIG_FILE` to that `GNUstep.conf` for the session. Nothing is written to the user's defaults.

`GSConfigDomain` comes after the user's `NSGlobalDomain`. If a user has set `GSBackend` there themselves, to another backend, that would still win. Only in that case does the session script save the old value in `~/Library/Preferences/.loginwindow-GSBackend`, switch it to `libgnustep-nextbsd` for the session, and put it back when the session ends. If a session doesn't end cleanly, the next login puts it back first.

loginwindow selects the backend for itself in code. Before AppKit loads a backend, it puts `GSBackend`, the default fonts and the plain GNUstep theme in its own argument domain, so root's defaults can't change them.

### Ending a session

loginwindow waits for the session leader (the script) to exit. It then stops every process in the session: `SIGTERM`, up to three seconds for them to quit, then `SIGKILL` for anything left. Then it closes the PAM session and shows the panel again, cleared.

A process belongs to the session if it is in the session's Unix session (the session id) or descends from the session leader. loginwindow makes itself a reaper with `procctl(2)`, so processes that daemonize or call `setsid()` are still found. Other processes of the same user, such as SSH logins, are never touched.

### Leftovers

loginwindow keeps a record of each running session in `/var/run/loginwindow/<uid>.session`: the boot (`kern.boot_id`), the user, uid, session id and every member pid with its start time. It updates the record every two seconds. If loginwindow crashes or is killed, launchd starts it again. Before the next session starts, the new loginwindow stops whatever the old records name and removes them. The start times guard against reused pids, and the boot against records left from an earlier boot.

Start times are measured from boot, not read off the wall clock. The kernel reports a process's start as `kern.boottime` plus the time since boot, and stepping the clock (ntpd does, about a minute after boot) moves `kern.boottime`. Compared as wall-clock times, the session leader would look like a different process after a step and its session would be ended.

## Fonts and artwork

Inter Regular, SemiBold and Bold are in `Resources/Fonts`. loginwindow adds that folder to fontconfig as application fonts at startup, so it doesn't depend on fonts installed system-wide (root has none on the arm64 test VM). Nothing is added to the system's fonts.

The cube comes from `NextBSD.png` in [nextbsd-theme](https://github.com/nextbsd/nextbsd-theme), cropped to the cube and scaled for the 84 px header box.

## Booting to loginwindow

[nextbsd-gnustep](https://github.com/pkgdemon/nextbsd-gnustep)'s `enable-loginwindow.sh` makes the machine boot to the login panel: it enables WindowServer's LaunchDaemon and copies this plist into `/System/Library/LaunchDaemons` and loads it. `disable-loginwindow.sh` undoes both. loginwindow sends WindowServer one hello and waits for the answer. launchd holds WindowServer's Mach service from boot, so the hello queues until WindowServer checks in; there is no retry loop. loginwindow exits only if no job declares the service or WindowServer dies holding the hello, and launchd then starts it again.

An installed `org.nextbsd.loginwindow.plist` tells NextBSD a graphical login owns the console: `org.nextbsd.getty` stays off `ttyv0`, and console automatic login and the banner stand down. That needs nextbsd-userland#606; until it's in your NextBSD build, getty only steps aside for Gershwin's loginwindow.

### Automatic login

When loginwindow starts it asks `/usr/libexec/nextbsd/autologin-user -g`, the same rule the text console uses: exactly one account, named admin, with no password, on a machine not joined to a directory. If it names an account, loginwindow logs it in through PAM with an empty password (so `nullok` decides, as on the console) and goes straight to the desktop without showing the panel.

It happens once per boot. autologin-user records the boot it answered for, shared with getty, so logging out, or loginwindow restarting, shows the panel. Setting a password or adding a second account turns it off. This needs nextbsd-userland#608; without it, loginwindow always shows the panel.

## License

BSD 2-Clause. See [LICENSE](LICENSE).

- Inter is under the SIL Open Font License 1.1. Its license is in [Resources/Fonts/OFL.txt](Resources/Fonts/OFL.txt). The fonts are the unmodified Inter 4.1 files from [rsms/inter](https://github.com/rsms/inter), as bundled in nextbsd-theme.
- The cube artwork comes from [nextbsd-theme](https://github.com/nextbsd/nextbsd-theme), which is BSD 2-Clause by the same author.
