#pragma once

// Objective-C++ only: the CEF side of the public bridge classes, for AWClient and the .mm files.
#import "CEFBridge.h"

#include "include/cef_browser.h"
#include "include/cef_request_context.h"

@interface AWProfile ()
- (CefRefPtr<CefRequestContext>)context;
@end

@interface AWBrowserView ()
// AWClient calls these on the UI thread during the browser's lifecycle and state updates.
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser;
- (void)handleWillClose;
- (void)updateTitle:(NSString *)title;
- (void)updateURL:(NSString *)url;
- (void)updateLoadingState:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward;
@end
