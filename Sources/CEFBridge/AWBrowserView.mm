#import "AWBridgePrivate.h"

#include <cstdio>

#include "AWClient.h"

// Page visibility for a windowed Alloy browser follows its NSView: Chromium's view reports hidden or visible when
// it or an ancestor is hidden or unhidden. CefBrowserHost::WasHidden does nothing here (it is for windowless
// browsers only), so this class hides and unhides views instead.
@implementation AWBrowserView {
  CefRefPtr<CefBrowser> _browser;
  BOOL _active;
}

- (instancetype)initWithFrame:(NSRect)frame url:(NSString*)url profile:(AWProfile*)profile {
  self = [super initWithFrame:frame];
  if (!self) {
    return nil;
  }
  self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  // Chromium ignores every hide until a page has been visible once, so a browser created inside a hidden view
  // would report 'visible' until its first show. This view stays unhidden until attachBrowser:, which runs when
  // CEF creates the browser, and hides it there if it is inactive. Until then the view is empty and draws nothing.

  CefWindowInfo windowInfo;
  windowInfo.SetAsChild((__bridge CefWindowHandle)self,
                        CefRect(0, 0, static_cast<int>(frame.size.width), static_cast<int>(frame.size.height)));
  // CEF 158 refuses Chrome style for a browser with a parent_view ("Chrome style is not supported for this
  // browser", browser_host_create.cc:249) and falls back to Alloy. Asking for Alloy states that and skips the error.
  windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings browserSettings;
  // CreateBrowser only posts the creation, so the caller can still add this view to its window first.
  if (!CefBrowserHost::CreateBrowser(windowInfo, AWClient::Shared(), url.UTF8String, browserSettings, nullptr,
                                     profile ? profile.context : nullptr)) {
    std::fprintf(stderr, "autoweb: CreateBrowser failed url=%s\n", url.UTF8String);
  }
  return self;
}

- (BOOL)isActive {
  return _active;
}

- (void)setActive:(BOOL)active {
  _active = active;
  if (_browser) {
    self.hidden = !active;
  }
}

- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser {
  _browser = browser;
  // CEF sizes the child view once from the bounds in CefWindowInfo. Without this mask it keeps that size when the
  // window resizes.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  self.hidden = !_active;
}

- (void)detachBrowser {
  _browser = nullptr;
}

@end
