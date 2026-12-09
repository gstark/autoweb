#pragma once

// Objective-C++ only: the CEF side of the public bridge classes, for AWClient and the .mm files.
#import "CEFBridge.h"

#include "include/cef_browser.h"
#include "include/cef_request_context.h"

@interface AWProfile ()
- (CefRefPtr<CefRequestContext>)context;
@end

@interface AWBrowserView ()
// AWClient calls these on the UI thread when the browser whose view is a subview of this one is created, and when
// that browser starts to close.
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser;
@end
