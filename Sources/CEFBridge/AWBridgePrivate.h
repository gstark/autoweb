#pragma once

// Objective-C++ only: the CEF side of the public bridge classes, for AWClient and the .mm files.
#import "CEFBridge.h"

#include "include/cef_browser.h"
#include "include/cef_request_context.h"

// Builds the NSString from CefString's UTF-16 units directly. A UTF-8 round trip returns nil for a lone surrogate
// (a page's document.title = "\uD800"), and nil crashes Swift where the bridge promises a non-null String.
inline NSString* NSStringFromCef(const CefString& value) {
  if (value.empty()) {
    return @"";
  }
  NSString* string = [[NSString alloc] initWithBytes:value.c_str()
                                              length:value.length() * sizeof(CefString::char_type)
                                            encoding:NSUTF16LittleEndianStringEncoding];
  return string ?: @"";
}

@interface AWProfile ()
- (CefRefPtr<CefRequestContext>)context;
@end

@interface AWBrowserView ()
// AWClient calls these on the UI thread during the browser's lifecycle.
// attachBrowser: tells the delegate, unless a close was asked for first: then it closes the browser instead.
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser;
- (void)handleWillClose;
@end
