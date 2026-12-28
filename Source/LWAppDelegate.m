/*
 * Copyright (c) 2026, Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * loginwindow's controller: shows the panel, authenticates, starts the
 * session, waits for it to end, and shows the panel again.
 */

#include <sys/event.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/un.h>

#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <syslog.h>
#include <unistd.h>
#include <math.h>

#import "LWAppDelegate.h"
#import "LWAuth.h"
#import "LWSession.h"

#include <WindowServer/WSClient.h>

#define LW_SYSTEM_VERSION \
	@"/System/Library/CoreServices/SystemVersion.plist"
#define LW_DEFAULT_VERSION	@"NextBSD 27.0.0"
#define LW_SYSTEM_GNUSTEP_CONF	"/System/Library/Preferences/GNUstep.conf"
#define LW_SESSION_CONFIG_DIR	LW_RUN_DIR "/GNUstep"
#define LW_SESSION_BACKEND	@"libgnustep-nextbsd"
/* NextBSD's automatic-login rule (nextbsd-userland#608). */
#define LW_AUTOLOGIN_USER	"/usr/libexec/nextbsd/autologin-user"
/* The short name of whoever logged in last, one line; see prefilled_user(). */
#define LW_LAST_USER		"/var/db/loginwindow.lastuser"

/*
 * The session's way to ask for what only loginwindow (root) can do: one
 * line, "logout", "restart" or "shutdown", on a stream socket. The
 * logged-in user (getpeereid) and root may ask; the answer is "ok" or
 * "denied". Logging out ends the session; restarting and shutting down
 * end it first, then run shutdown(8), as the panel's buttons do.
 */
#define LW_CONTROL_SOCKET	LW_RUN_DIR "/control"

/*
 * Nothing here ticks (nextbsd/nextbsd#1120). One kqueue, watched by the run
 * loop, tells loginwindow everything it waits for, as dispatch sources tell
 * a Mac's loginwindow: SIGTERM/SIGINT/SIGHUP (launchd stopping the job),
 * SIGCHLD, a caller on the control socket, and the session's processes --
 * the leader's exit, and every fork and exit below it (NOTE_TRACK), which
 * is when the session record changes.
 */
static volatile sig_atomic_t quitSignal = 0;

/*
 * /dev/console belongs to whoever is at the screen, as on macOS
 * (crw--w--w- user staff), so `stat -f %Su /dev/console` names the console
 * user, as SCDynamicStore's State:/Users/ConsoleUser does. root's, 0600,
 * while the login window is up.
 */
#define LW_CONSOLE_DEVICE	"/dev/console"

static void
console_owner(uid_t uid, gid_t gid, mode_t mode)
{
	if (chown(LW_CONSOLE_DEVICE, uid, gid) < 0)
		syslog(LOG_WARNING, "chown %s: %m", LW_CONSOLE_DEVICE);
	if (chmod(LW_CONSOLE_DEVICE, mode) < 0)
		syslog(LOG_WARNING, "chmod %s: %m", LW_CONSOLE_DEVICE);
}

static void
console_give(uid_t uid)
{
	struct passwd *pw = getpwuid(uid);

	console_owner(uid, pw != NULL ? pw->pw_gid : 0, 0622);
}

static void
console_take_back(void)
{
	console_owner(0, 0, 0600);
}

/*
 * >console, as on macOS (nextbsd/nextbsd#1125): the user name ">console"
 * with no password gives the screen to a text login on the console. The
 * panel goes, WindowServer gives the screen to the kernel console
 * (WS_MSG_CONSOLE: it drops DRM master), and launchd runs a one-shot
 * getty on /dev/console from the job in loginwindow's bundle. The getty,
 * then the login(1) it becomes, is followed with EVFILT_PROC; when it
 * exits the job is unloaded, WindowServer takes the screen back and the
 * panel comes again. With a serial console there is no screen console
 * to give it to (the serial getty is there already): refused.
 */
#define LW_CONSOLE_NAME		@">console"
#define LW_CONSOLE_JOB		"org.nextbsd.loginwindow.console"
#define LW_LAUNCHCTL		"/bin/launchctl"

/*
 * Is a kern.console string's console the screen? The string is
 * "active,.../available,...", and /dev/console is the first active one
 * (the head of the kernel's console list). Only that one counts: with a
 * UART first (boot_multicons, a serial-primary ConOut) /dev/console is
 * the serial line, where org.nextbsd.getty runs a login already, even
 * when a vt(4) terminal is active too.
 */
static BOOL
console_list_is_screen(const char *list)
{
	size_t n = strcspn(list, ",/");

	return (n > 4 && strncmp(list, "ttyv", 4) == 0);
}

/* Is the console the screen: is /dev/console a vt(4) terminal? */
static BOOL
console_is_screen(void)
{
	char buf[256];
	size_t len = sizeof(buf) - 1;

	if (sysctlbyname("kern.console", buf, &len, NULL, 0) < 0)
		return (NO);
	buf[len] = '\0';
	return (console_list_is_screen(buf));
}

/*
 * launchctl with these arguments; its standard output into out (if not
 * NULL). Returns its exit status, -1 if it didn't run.
 */
static int
launchctl(const char *const argv[], char *out, size_t outlen)
{
	int fds[2] = { -1, -1 }, status;
	size_t got = 0;
	ssize_t n;
	pid_t pid;

	if (out != NULL && pipe(fds) < 0)
		return (-1);
	pid = fork();
	if (pid == 0) {
		int null = open("/dev/null", O_RDWR);

		dup2(null, 0);
		dup2(out != NULL ? fds[1] : null, 1);
		execv(LW_LAUNCHCTL, (char *const *)argv);
		_exit(127);
	}
	if (out != NULL) {
		close(fds[1]);
		while (pid > 0 && got < outlen - 1 &&
		    (n = read(fds[0], out + got, outlen - 1 - got)) > 0)
			got += (size_t)n;
		out[got] = '\0';
		close(fds[0]);
	}
	if (pid < 0)
		return (-1);
	while (waitpid(pid, &status, 0) < 0)
		if (errno != EINTR)
			return (-1);
	return (WIFEXITED(status) ? WEXITSTATUS(status) : -1);
}

/* The console job's pid, from launchctl list's "PID" = N; or 0. */
static pid_t
console_job_pid(void)
{
	const char *argv[] = { "launchctl", "list", LW_CONSOLE_JOB, NULL };
	char out[2048], *p;

	if (launchctl(argv, out, sizeof(out)) != 0)
		return (0);
	if ((p = strstr(out, "\"PID\" = ")) == NULL)
		return (0);
	return ((pid_t)strtol(p + 8, NULL, 10));
}

static NSString *
console_job_plist(void)
{
	return ([[NSBundle mainBundle] pathForResource:
	    @LW_CONSOLE_JOB ofType: @"plist"]);
}

/* The signals stay caught, so they don't kill loginwindow before the
   kqueue reports them; the kqueue is what acts on them. */
static void
on_signal(int sig)
{
	quitSignal = sig;
}

static NSArray *
watched_modes(void)
{
	return ([NSArray arrayWithObjects: NSDefaultRunLoopMode,
	    NSEventTrackingRunLoopMode, NSModalPanelRunLoopMode, nil]);
}

/* "NextBSD 27.0.0" from SystemVersion.plist, or the fallback. */
static NSString *
system_version(void)
{
	NSDictionary *d;
	NSString *name, *version;

	d = [NSDictionary dictionaryWithContentsOfFile: LW_SYSTEM_VERSION];
	name = [d objectForKey: @"ProductName"];
	version = [d objectForKey: @"ProductUserVisibleVersion"];
	if (version == nil)
		version = [d objectForKey: @"ProductVersion"];
	if (name == nil || version == nil)
		return (LW_DEFAULT_VERSION);
	return ([NSString stringWithFormat: @"%@ %@", name, version]);
}

/*
 * The GNUstep configuration for session processes.
 *
 * libs-base reads its configuration file from $GNUSTEP_CONFIG_FILE when
 * that is set, and merges GlobalDefaults.plist from the same directory
 * into the GSConfigDomain defaults domain. So the session gets a copy of
 * the system GNUstep.conf (all paths unchanged) next to a
 * GlobalDefaults.plist that adds GSBackend = libgnustep-nextbsd and, unless
 * the system's GlobalDefaults says otherwise, GSSuppressAppIcon = YES: as
 * on NeXTSTEP with a Dock, apps show no app icon of their own, and their
 * miniwindows still go to the bottom of the screen. Nothing is written to
 * the user's own defaults. GSConfigDomain comes after NSGlobalDomain, so
 * a value the user set themselves still wins (the session script handles
 * that case for GSBackend).
 *
 * Returns the path for GNUSTEP_CONFIG_FILE, or nil.
 */
static NSString *
prepare_session_config(void)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *src, *srcDir, *dir, *conf, *globals, *link;
	NSMutableDictionary *defs;
	NSData *data;
	const char *env = getenv("GNUSTEP_CONFIG_FILE");

	src = [NSString stringWithUTF8String:
	    env != NULL && env[0] == '/' ? env : LW_SYSTEM_GNUSTEP_CONF];
	srcDir = [src stringByDeletingLastPathComponent];
	dir = @LW_SESSION_CONFIG_DIR;
	conf = [dir stringByAppendingPathComponent: @"GNUstep.conf"];
	globals = [dir stringByAppendingPathComponent: @"GlobalDefaults.plist"];
	link = [dir stringByAppendingPathComponent: @"GlobalDefaults"];

	if ((mkdir(LW_RUN_DIR, 0755) < 0 && errno != EEXIST) ||
	    (mkdir(LW_SESSION_CONFIG_DIR, 0755) < 0 && errno != EEXIST)) {
		syslog(LOG_ERR, "mkdir %s: %m", LW_SESSION_CONFIG_DIR);
		return (nil);
	}
	chmod(LW_RUN_DIR, 0755);
	chmod(LW_SESSION_CONFIG_DIR, 0755);

	data = [NSData dataWithContentsOfFile: src];
	if (data == nil)
		data = [NSData data];	/* libs-base then uses built-in paths */
	if (![data writeToFile: conf atomically: YES]) {
		syslog(LOG_ERR, "can't write %s", [conf UTF8String]);
		return (nil);
	}
	chmod([conf fileSystemRepresentation], 0644);

	defs = [NSMutableDictionary dictionaryWithContentsOfFile:
	    [srcDir stringByAppendingPathComponent: @"GlobalDefaults.plist"]];
	if (defs == nil)
		defs = [NSMutableDictionary dictionary];
	[defs setObject: LW_SESSION_BACKEND forKey: @"GSBackend"];
	if ([defs objectForKey: @"GSSuppressAppIcon"] == nil)
		[defs setObject: @"YES" forKey: @"GSSuppressAppIcon"];
	if (![defs writeToFile: globals atomically: YES]) {
		syslog(LOG_ERR, "can't write %s", [globals UTF8String]);
		return (nil);
	}
	chmod([globals fileSystemRepresentation], 0644);

	/* The system's GlobalDefaults folder, if it has one, still applies. */
	unlink([link fileSystemRepresentation]);
	if ([fm fileExistsAtPath:
	    [srcDir stringByAppendingPathComponent: @"GlobalDefaults"]])
		symlink([[srcDir stringByAppendingPathComponent:
		    @"GlobalDefaults"] fileSystemRepresentation],
		    [link fileSystemRepresentation]);
	return (conf);
}

/*
 * The account to log in without showing the panel, or NULL.
 *
 * autologin-user decides, the same rule the text console uses: exactly
 * one account, named admin, with no password, on a machine that isn't
 * joined to a directory. It answers once per boot, shared with getty, so
 * a logout, or loginwindow restarting, shows the panel. If it isn't
 * installed (a NextBSD build without #608) the shell prints nothing.
 */
static char *
autologin_user_says(const char *command)
{
	char line[256];
	FILE *fp;
	size_t len;

	fp = popen(command, "r");
	if (fp == NULL)
		return (NULL);
	if (fgets(line, sizeof(line), fp) == NULL)
		line[0] = '\0';
	pclose(fp);
	len = strcspn(line, "\n");
	line[len] = '\0';
	return (len > 0 ? strdup(line) : NULL);
}

static char *
automatic_login_user(void)
{
	return (autologin_user_says(LW_AUTOLOGIN_USER " -g 2>/dev/null"));
}

/* Remember who logged in, for the next panel. */
static void
record_last_user(const char *name)
{
	FILE *fp;

	fp = fopen(LW_LAST_USER ".new", "w");
	if (fp == NULL) {
		syslog(LOG_WARNING, "%s.new: %m", LW_LAST_USER);
		return;
	}
	fprintf(fp, "%s\n", name);
	if (fclose(fp) != 0 || rename(LW_LAST_USER ".new", LW_LAST_USER) != 0)
		syslog(LOG_WARNING, "%s: %m", LW_LAST_USER);
}

/*
 * The name to show in the panel's Name field, or NULL to leave it empty
 * (nextbsd/nextbsd#858).
 *
 * Whoever logged in last, automatically or from the panel, while that
 * account still exists: logging in as somebody else changes it. On a
 * machine nobody has logged in to yet, autologin-user -p names the admin
 * account while it has no password and the machine isn't joined to a
 * directory; an autologin-user without -p prints nothing.
 */
static char *
prefilled_user(void)
{
	char line[256];
	FILE *fp;
	size_t len;

	fp = fopen(LW_LAST_USER, "r");
	if (fp != NULL) {
		if (fgets(line, sizeof(line), fp) == NULL)
			line[0] = '\0';
		fclose(fp);
		len = strcspn(line, "\n");
		line[len] = '\0';
		if (len > 0 && getpwnam(line) != NULL)
			return (strdup(line));
	}
	return (autologin_user_says(LW_AUTOLOGIN_USER " -p 2>/dev/null"));
}

static void
run_shutdown(const char *how)
{
	pid_t pid;

	syslog(LOG_NOTICE, "%s requested",
	    how[1] == 'r' ? "restart" : "shut down");
	pid = fork();
	if (pid == 0) {
		execl("/sbin/shutdown", "shutdown", how, "now", (char *)NULL);
		_exit(127);
	}
	if (pid < 0)
		syslog(LOG_ERR, "fork: %m");
}

@implementation LWAppDelegate

- (void) applicationDidFinishLaunching: (NSNotification *)n
{
	NSRect screen = [[NSScreen mainScreen] frame];
	NSRect pf;

	window = [[LWWindow alloc] initWithContentRect: screen
					     styleMask: NSBorderlessWindowMask
					       backing: NSBackingStoreBuffered
						 defer: NO];
	[window setLevel: NSScreenSaverWindowLevel];
	[window setBackgroundColor: [NSColor blackColor]];
	[window setReleasedWhenClosed: NO];
	[window setHidesOnDeactivate: NO];
	[window setDelegate: self];

	background = [[LWBackgroundView alloc] initWithFrame:
	    NSMakeRect(0, 0, NSWidth(screen), NSHeight(screen))];
	[background setFooter: system_version()];
	[window setContentView: background];

	pf = NSMakeRect(0, 0, LW_PANEL_WIDTH + 2, LW_PANEL_HEIGHT + 2);
	pf.origin.x = floor((NSWidth(screen) - NSWidth(pf)) / 2);
	pf.origin.y = floor((NSHeight(screen) - NSHeight(pf)) / 2);
	panel = [[LWPanelView alloc] initWithFrame: pf delegate: self];
	[background addSubview: panel];

	/* GNUstep doesn't send this one to the delegate by itself. */
	[[NSNotificationCenter defaultCenter] addObserver: self
	    selector: @selector(applicationDidChangeScreenParameters:)
	    name: NSApplicationDidChangeScreenParametersNotification
	    object: NSApp];

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	signal(SIGHUP, on_signal);
	/* whatever an earlier loginwindow left: nobody is logged in yet */
	console_take_back();
	control = [self openControl];
	[self watchEvents];

	if (![self logInAutomatically])
		[self showPanel];
}

/*
 * Logs the automatic-login account in, if there is one this boot. Goes
 * through PAM like the panel does, with an empty password, so pam_unix's
 * nullok decides as it does on the text console; nothing is bypassed.
 */
- (BOOL) logInAutomatically
{
	char *name, *canonical = NULL;
	pam_handle_t *pamh;

	name = automatic_login_user();
	if (name == NULL)
		return (NO);
	pamh = LWAuthOpen(name, "", &canonical);
	if (pamh == NULL) {
		syslog(LOG_NOTICE, "automatic login of %s failed", name);
		free(name);
		return (NO);
	}
	syslog(LOG_NOTICE, "%s logged in automatically", canonical);
	free(name);
	[self beginSessionForUser: canonical pam: pamh];
	free(canonical);
	return (YES);
}

/*
 * The window covers the whole main screen, not its usable area (that
 * can still be the last session's, short of the Dock's strip), with the
 * panel in the middle and the footer at the bottom. The window is made
 * once, at the size of the screen then: after the display's mode
 * changes it is made the new size, or a smaller screen showed the panel
 * off centre and cut off, the footer below the edge.
 */
- (void) fitToScreen
{
	NSScreen *main = [NSScreen mainScreen];
	NSRect sf = main ? [main frame] : NSMakeRect(0, 0, 1920, 1080);
	NSSize ps = [panel frame].size;

	[window setFrame: sf display: NO];
	[background setFrame: NSMakeRect(0, 0, NSWidth(sf), NSHeight(sf))];
	/* Its home: where -reset and the shake put it back. */
	[panel setHome: NSMakePoint(floor((NSWidth(sf) - ps.width) / 2),
	    floor((NSHeight(sf) - ps.height) / 2))];
	[background setNeedsDisplay: YES];
}

- (void) applicationDidChangeScreenParameters: (NSNotification *)n
{
	[self fitToScreen];
	if ([window isVisible])
		[window display];
}

- (void) showPanel
{
	[self fitToScreen];
	char *prefill = prefilled_user();

	[panel reset];
	if (prefill != NULL)
		[[panel nameField] setStringValue:
		    [NSString stringWithUTF8String: prefill]];
	[window makeKeyAndOrderFront: nil];
	[NSApp activateIgnoringOtherApps: YES];
	/* With the name filled in, Return in the Password field logs in. */
	[window makeFirstResponder: prefill != NULL ?
	    (id)[panel passwordField] : (id)[panel nameField]];
	free(prefill);
	[window display];
}

- (id) windowWillReturnFieldEditor: (NSWindow *)sender toObject: (id)client
{
	if (client == [panel nameField] || client == [panel passwordField])
		return ([panel fieldEditor]);
	return (nil);
}

- (NSApplicationTerminateReply) applicationShouldTerminate: (NSApplication *)a
{
	/* Only a signal (launchd stopping the job) ends loginwindow. */
	return (quitSignal != 0 ? NSTerminateNow : NSTerminateCancel);
}

- (void) watchEvents
{
	struct kevent ev[5];
	NSRunLoop *loop = [NSRunLoop currentRunLoop];
	NSArray *modes = watched_modes();
	NSUInteger i;
	int n = 0;

	if ((kq = kqueue()) < 0) {
		syslog(LOG_ERR, "kqueue: %m");
		exit(EXIT_FAILURE);
	}
	EV_SET(&ev[n++], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
	EV_SET(&ev[n++], SIGINT, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
	EV_SET(&ev[n++], SIGHUP, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
	EV_SET(&ev[n++], SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
	if (control >= 0)
		EV_SET(&ev[n++], control, EVFILT_READ, EV_ADD, 0, 0, NULL);
	if (kevent(kq, ev, n, NULL, 0, NULL) < 0) {
		syslog(LOG_ERR, "kevent: %m");
		exit(EXIT_FAILURE);
	}
	for (i = 0; i < [modes count]; i++)
		[loop addEvent: (void *)(intptr_t)kq type: ET_RDESC
		    watcher: (id<RunLoopEvents>)self
		    forMode: [modes objectAtIndex: i]];
	/* a signal that came before the kqueue */
	if (quitSignal != 0)
		[self quit: quitSignal];
}

/*
 * Follows a new session's processes: the leader's exit ends the session,
 * every fork and exit below it rewrites the record. Processes the leader
 * forked before this aren't followed themselves, but they are in the
 * record (LWSession finds members by reaper and session id), which is
 * written again shortly after the start for them.
 */
- (void) watchSession
{
	struct kevent ev;

	EV_SET(&ev, [session leader], EVFILT_PROC, EV_ADD,
	    NOTE_EXIT | NOTE_FORK | NOTE_TRACK, 0, NULL);
	if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0) {
		/* gone already (ESRCH): end it now */
		if ([session leaderHasExited])
			[self performSelector: @selector(sessionEnded)
			    withObject: nil afterDelay: 0];
		else
			syslog(LOG_ERR, "kevent session leader %d: %m",
			    (int)[session leader]);
	}
	[self scheduleRecord];
}

- (void) receivedEvent: (void *)data
		  type: (RunLoopEventType)type
		 extra: (void *)extra
	       forMode: (NSString *)mode
{
	struct timespec zero = { 0, 0 };
	struct kevent ev[16];
	BOOL children = NO, members = NO, leader = NO, console = NO;
	int i, n;

	while ((n = kevent(kq, NULL, 0, ev, 16, &zero)) > 0) {
		for (i = 0; i < n; i++) {
			switch (ev[i].filter) {
			case EVFILT_SIGNAL:
				if (ev[i].ident == SIGCHLD)
					children = YES;
				else
					[self quit: (int)ev[i].ident];
				break;
			case EVFILT_READ:
				[self serveControl];
				break;
			case EVFILT_PROC:
				if (consoleUp &&
				    (pid_t)ev[i].ident == consolePid &&
				    (ev[i].fflags & NOTE_EXIT)) {
					console = YES;
					break;
				}
				if (session != nil &&
				    (pid_t)ev[i].ident == [session leader] &&
				    (ev[i].fflags & NOTE_EXIT))
					leader = YES;
				else
					members = YES;
				break;
			}
		}
		if (n < 16)
			break;
	}
	if (children || leader) {
		[LWSession reapChildren];
		/* the leader's NOTE_EXIT, or its SIGCHLD if NOTE_TRACK
		   couldn't follow it */
		if (session != nil && [session leaderHasExited]) {
			[self sessionEnded];
			return;
		}
	}
	if (members)
		[self scheduleRecord];
	if (console)
		[self endConsole];
}

/* Launchd is stopping the job: end the session, then exit. */
- (void) quit: (int)sig
{
	syslog(LOG_NOTICE, "signal %d: ending the session and exiting", sig);
	if (consoleUp)
		[self finishConsole];
	if (session != nil) {
		[session end];
		[session release];
		session = nil;
		console_take_back();
	}
	exit(EXIT_SUCCESS);
}

/* The session's leader exited: the session is over. */
- (void) sessionEnded
{
	if (session == nil)
		return;
	[session end];
	[session release];
	session = nil;
	console_take_back();
	if (afterSession != NULL) {
		run_shutdown(afterSession);
		afterSession = NULL;
		return;
	}
	[self showPanel];
}

/* The members changed: rewrite the record once they settle (2 s). */
- (void) scheduleRecord
{
	if (session == nil || recordTimer != nil)
		return;
	recordTimer = [NSTimer scheduledTimerWithTimeInterval: 2.0
	    target: self selector: @selector(writeRecord:) userInfo: nil
	    repeats: NO];
}

- (void) writeRecord: (NSTimer *)t
{
	recordTimer = nil;
	if (session != nil && ![session updateRecord])
		/* the clock was stepped while it was written */
		recordTimer = [NSTimer scheduledTimerWithTimeInterval: 1.0
		    target: self selector: @selector(writeRecord:)
		    userInfo: nil repeats: NO];
}

/* LW_CONTROL_SOCKET, listening and non-blocking, open to everyone: the
   caller's uid decides (serveControl). */
- (int) openControl
{
	struct sockaddr_un sun;
	int s;

	(void)mkdir(LW_RUN_DIR, 0755);
	(void)unlink(LW_CONTROL_SOCKET);
	memset(&sun, 0, sizeof(sun));
	sun.sun_family = AF_UNIX;
	strlcpy(sun.sun_path, LW_CONTROL_SOCKET, sizeof(sun.sun_path));
	s = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (s < 0 || bind(s, (struct sockaddr *)&sun, sizeof(sun)) < 0 ||
	    chmod(LW_CONTROL_SOCKET, 0666) < 0 || listen(s, 4) < 0) {
		syslog(LOG_ERR, "%s: %m", LW_CONTROL_SOCKET);
		if (s >= 0)
			close(s);
		return (-1);
	}
	return (s);
}

/* Answers the requests waiting on the control socket. */
- (void) serveControl
{
	char line[32];
	const char *answer;
	uid_t uid;
	gid_t gid;
	ssize_t n;
	int c, i;

	while (control >= 0 &&
	    (c = accept4(control, NULL, NULL, SOCK_CLOEXEC)) >= 0) {
		answer = "denied\n";
		n = -1;
		/* A short wait for the line: the caller writes it at once. */
		for (i = 0; i < 20 && n < 0; i++) {
			n = recv(c, line, sizeof(line) - 1, MSG_DONTWAIT);
			if (n < 0 && errno == EAGAIN)
				usleep(10000);
			else
				break;
		}
		if (n > 0 && getpeereid(c, &uid, &gid) == 0 &&
		    (uid == 0 || (session != nil && uid == [session uid]))) {
			line[n] = '\0';
			line[strcspn(line, "\r\n")] = '\0';
			answer = [self controlRequest: line from: uid] ?
			    "ok\n" : "denied\n";
		}
		(void)send(c, answer, strlen(answer), MSG_NOSIGNAL);
		close(c);
	}
}

/* "logout", "restart" or "shutdown"; NO for anything else. */
- (BOOL) controlRequest: (const char *)what from: (uid_t)uid
{
	const char *how;

	if (strcmp(what, "logout") == 0)
		how = NULL;
	else if (strcmp(what, "restart") == 0)
		how = "-r";
	else if (strcmp(what, "shutdown") == 0)
		how = "-p";
	else
		return (NO);
	syslog(LOG_NOTICE, "%s asked by uid %u", what, (unsigned)uid);
	if (session == nil) {
		if (how != NULL)
			run_shutdown(how);
		return (YES);
	}
	afterSession = how;
	[session end];
	[session release];
	session = nil;
	console_take_back();
	if (afterSession != NULL) {
		run_shutdown(afterSession);
		afterSession = NULL;
	} else
		[self showPanel];
	return (YES);
}

- (void) startSession: (NSArray *)args
{
	NSString *user = [args objectAtIndex: 0];
	pam_handle_t *pamh = [[args objectAtIndex: 1] pointerValue];
	NSString *script, *conf;
	NSMutableDictionary *env = [NSMutableDictionary dictionary];
	int stopped;

	stopped = [LWSession cleanUpLeftovers];
	if (stopped > 0)
		syslog(LOG_NOTICE, "cleaned up %d leftover process(es)",
		    stopped);
	conf = prepare_session_config();
	if (conf != nil)
		[env setObject: conf forKey: @"GNUSTEP_CONFIG_FILE"];
	[env setObject: LW_SESSION_BACKEND forKey: @"LW_SESSION_BACKEND"];
	script = [[NSBundle mainBundle] pathForResource: @"session"
						 ofType: nil];
	[env setObject: [script stringByDeletingLastPathComponent]
		forKey: @"LW_RESOURCES"];
	session = [[LWSession startSessionForUser: user
					      pam: pamh
					   script: script
				      environment: env] retain];
	if (session == nil) {
		[self showPanel];
		[panel rejectPassword];
		return;
	}
	console_give([session uid]);
	[self watchSession];
}

- (void) panelLogIn: (id)sender
{
	NSString *name;
	char *password, *canonical = NULL;
	pam_handle_t *pamh;

	if (session != nil || consoleUp)
		return;
	name = [[[panel nameField] stringValue] stringByTrimmingCharactersInSet:
	    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ([name length] == 0) {
		[panel rejectPassword];
		return;
	}
	if ([name isEqualToString: LW_CONSOLE_NAME]) {
		[[panel passwordField] setStringValue: @""];
		[self beginConsole];
		return;
	}
	password = strdup([[[panel passwordField] stringValue] UTF8String]);
	[[panel passwordField] setStringValue: @""];
	pamh = password != NULL ? LWAuthOpen([name UTF8String], password,
	    &canonical) : NULL;
	if (password != NULL) {
		explicit_bzero(password, strlen(password));
		free(password);
	}
	if (pamh == NULL) {
		[panel rejectPassword];
		return;
	}
	syslog(LOG_NOTICE, "%s logged in", canonical);
	[self beginSessionForUser: canonical pam: pamh];
	free(canonical);
}

/*
 * Straight to the desktop: take the panel off the screen now and start
 * the session on the next pass of the run loop, after the backend has
 * sent the order-out to WindowServer.
 */
- (void) beginSessionForUser: (const char *)name pam: (pam_handle_t *)pamh
{
	record_last_user(name);
	[window orderOut: nil];
	[self performSelector: @selector(startSession:)
		   withObject: [NSArray arrayWithObjects:
		       [NSString stringWithUTF8String: name],
		       [NSValue valueWithPointer: pamh], nil]
		   afterDelay: 0];
}

/* ">console": the panel goes first, then the screen (startConsole). */
- (void) beginConsole
{
	if (!console_is_screen()) {
		syslog(LOG_NOTICE, ">console refused: the console is serial, "
		    "and its getty is there already");
		[panel rejectPassword];
		return;
	}
	consoleUp = YES;
	[window orderOut: nil];
	[self performSelector: @selector(startConsole) withObject: nil
	    afterDelay: 0];
}

/*
 * WindowServer gives the screen to the kernel console, then launchd runs
 * the one-shot getty, which is followed by EVFILT_PROC (endConsole).
 */
- (void) startConsole
{
	const char *load[] = { "launchctl", "load", NULL, NULL };
	ws_connection_t *c;
	struct kevent ev;
	NSString *plist = console_job_plist();

	c = ws_connect("loginwindow >console", WS_CONNECT_CONTROL);
	if (c == NULL || ws_console_release(c) != 0) {
		syslog(LOG_ERR, ">console: WindowServer kept the screen: %m");
		if (c != NULL)
			ws_disconnect(c);
		consoleUp = NO;
		[self showPanel];
		[panel rejectPassword];
		return;
	}
	consoleWS = c;
	syslog(LOG_NOTICE, ">console: the screen is the text console's");
	consolePid = 0;
	if (plist != nil) {
		load[2] = [plist fileSystemRepresentation];
		if (launchctl(load, NULL, 0) == 0)
			consolePid = console_job_pid();
	}
	if (consolePid <= 0) {
		syslog(LOG_ERR, ">console: launchd didn't start %s",
		    LW_CONSOLE_JOB);
		[self endConsole];
		return;
	}
	EV_SET(&ev, consolePid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT,
	    0, NULL);
	if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0) {
		/* gone already (ESRCH) */
		[self endConsole];
		return;
	}
	syslog(LOG_NOTICE, ">console: getty on /dev/console (pid %d)",
	    (int)consolePid);
}

/* The text login ended (or never started): the screen and panel back. */
- (void) endConsole
{
	if (!consoleUp)
		return;
	[self finishConsole];
	[self showPanel];
}

/* The job gone, /dev/console root's, the screen WindowServer's again. */
- (void) finishConsole
{
	const char *unload[] = { "launchctl", "unload", NULL, NULL };
	NSString *plist = console_job_plist();

	if (!consoleUp)
		return;
	if (plist != nil) {
		unload[2] = [plist fileSystemRepresentation];
		(void)launchctl(unload, NULL, 0);
	}
	consolePid = 0;
	console_take_back();
	if (consoleWS != NULL) {
		if (ws_console_acquire(consoleWS) != 0)
			syslog(LOG_ERR, ">console: WindowServer didn't take "
			    "the screen back: %m");
		ws_disconnect(consoleWS);
		consoleWS = NULL;
	}
	consoleUp = NO;
	syslog(LOG_NOTICE, ">console: back to the login window");
}

- (void) panelRestart: (id)sender
{
	run_shutdown("-r");
}

- (void) panelShutDown: (id)sender
{
	run_shutdown("-p");
}

@end
