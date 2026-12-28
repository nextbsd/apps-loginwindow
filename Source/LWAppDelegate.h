/*
 * Copyright (c) 2026, Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import <AppKit/AppKit.h>

#import "LWLoginView.h"

@class LWSession;

@interface LWAppDelegate : NSObject <LWPanelDelegate>
{
	LWWindow	*window;
	LWBackgroundView *background;
	LWPanelView	*panel;
	LWSession	*session;
	int		 kq;		/* signals, the control socket, the
					   session's processes */
	NSTimer		*recordTimer;	/* a record rewrite is due */
	int		 control;	/* LW_CONTROL_SOCKET, listening */
	const char	*afterSession;	/* shutdown(8) flag once it ends */
	/* >console: the text login that has the screen */
	void		*consoleWS;	/* ws_connection_t that released it */
	pid_t		 consolePid;	/* its getty, then login(1) */
	BOOL		 consoleUp;
}
@end
