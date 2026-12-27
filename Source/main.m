/*
 * Copyright (c) 2026, Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * loginwindow: the graphical login for the NextBSD WindowServer.
 *
 * Before AppKit loads a backend, main() waits until WindowServer
 * answers (one hello that launchd queues until it does), makes the bundled Inter fonts visible to fontconfig, and
 * pins the defaults loginwindow depends on (the nextbsd backend, no
 * theme, no app icon) in the argument domain, so root's own defaults
 * can't change them.
 */

#include <sys/types.h>

#include <fontconfig/fontconfig.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <syslog.h>
#include <unistd.h>

#include <WindowServer/WSClient.h>

#import <AppKit/AppKit.h>

#import "LWAppDelegate.h"
#import "LWSession.h"

/* The GNUstep backend bundle that talks to WindowServer. */
#define LW_BACKEND	@"libgnustep-nextbsd"

/*
 * Waits for WindowServer the XNU way: one hello to the service, whose
 * port launchd holds from boot (MachServices in WindowServer's plist).
 * The hello queues there until WindowServer has found its display and
 * checked in, and WS_CONNECT_WAIT awaits the reply with no timeout, so
 * there is no probe loop and no backoff. It fails only if no job
 * declares the service (WindowServer isn't enabled) or WindowServer dies
 * holding the hello; launchd (KeepAlive) then starts loginwindow again.
 */
static BOOL
wait_for_window_server(void)
{
	ws_connection_t *c;

	c = ws_connect("loginwindow", WS_CONNECT_CONTROL | WS_CONNECT_WAIT);
	if (c == NULL) {
		syslog(LOG_ERR, "WindowServer (%s): %m",
		    getenv("WS_SERVICE_NAME") ? getenv("WS_SERVICE_NAME")
		    : "org.nextbsd.windowserver");
		return (NO);
	}
	ws_disconnect(c);
	return (YES);
}

/* Adds the app's Fonts folder to fontconfig as application fonts. */
static void
add_bundled_fonts(void)
{
	NSString *dir;

	dir = [[NSBundle mainBundle] pathForResource: @"Fonts" ofType: nil];
	if (dir == nil ||
	    !FcConfigAppFontAddDir(NULL,
	    (const FcChar8 *)[dir fileSystemRepresentation]))
		syslog(LOG_WARNING, "couldn't add the bundled fonts in %s",
		    dir ? [dir fileSystemRepresentation] : "Resources/Fonts");
}

/*
 * Puts the defaults loginwindow relies on into the argument domain,
 * which comes before every persistent domain. Only this process is
 * affected; nothing is written to root's defaults.
 */
static void
pin_defaults(void)
{
	NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
	NSMutableDictionary *args;

	args = [[[defs volatileDomainForName: NSArgumentDomain]
	    mutableCopy] autorelease];
	if (args == nil)
		args = [NSMutableDictionary dictionary];
	[args setObject: LW_BACKEND forKey: @"GSBackend"];
	[args setObject: @"GNUstep" forKey: @"GSTheme"];
	[args setObject: @"YES" forKey: @"GSSuppressAppIcon"];
	/* Root has no fonts but the bundled Inter. */
	[args setObject: @"Inter-Regular" forKey: @"NSFont"];
	[args setObject: @"Inter-Bold" forKey: @"NSBoldFont"];
	[args setObject: @"Inter-Regular" forKey: @"NSUserFont"];
	[args setObject: @"Inter-Regular" forKey: @"NSUserFixedPitchFont"];
	[args setObject: @"NSNextStepInterfaceStyle"
		 forKey: @"NSMenuInterfaceStyle"];
	[defs removeVolatileDomainForName: NSArgumentDomain];
	[defs setVolatileDomain: args forName: NSArgumentDomain];
}

int
main(int argc, const char **argv)
{
	NSAutoreleasePool *pool;
	LWAppDelegate *delegate;

	openlog("loginwindow", LOG_PID | LOG_PERROR, LOG_AUTH);
	if (geteuid() != 0) {
		syslog(LOG_ERR, "loginwindow must run as root");
		return (EXIT_FAILURE);
	}
	signal(SIGPIPE, SIG_IGN);

	/* Before anything forks, so session processes stay ours. */
	[LWSession becomeReaper];

	if (!wait_for_window_server())
		return (EXIT_FAILURE);

	pool = [NSAutoreleasePool new];
	add_bundled_fonts();
	pin_defaults();

	[NSApplication sharedApplication];
	delegate = [LWAppDelegate new];
	[NSApp setDelegate: delegate];
	[NSApp run];
	[pool release];
	return (EXIT_SUCCESS);
}
