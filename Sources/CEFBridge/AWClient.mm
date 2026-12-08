#import <AppKit/AppKit.h>

#include "AWClient.h"

#include <cstdio>

#include "include/cef_app.h"

CefRefPtr<AWClient> AWClient::Shared() {
  static CefRefPtr<AWClient> client = new AWClient();
  return client;
}

void AWClient::CloseAllBrowsers() {
  if (browsers_.empty()) {
    CefQuitMessageLoop();
    return;
  }
  if (closing_) {
    return;
  }
  closing_ = true;
  // CloseBrowser(false) lets unload handlers run. DoClose then sends performClose: to the window, which tears down
  // the browser view and leads to OnBeforeClose.
  for (const auto& browser : browsers_) {
    browser->GetHost()->CloseBrowser(false);
  }
}

void AWClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browsers_.push_back(browser);
  // CEF sizes the child view once from the bounds in CefWindowInfo. Without this mask it keeps that size when the
  // window resizes.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
}

void AWClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
  browsers_.remove_if([&](const CefRefPtr<CefBrowser>& b) { return b->IsSame(browser); });
  if (browsers_.empty()) {
    CefQuitMessageLoop();
  }
}

void AWClient::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) {
  if (!frame->IsMain()) {
    return;
  }
  std::fprintf(stderr, "autoweb: load-end status=%d url=%s\n", httpStatusCode, frame->GetURL().ToString().c_str());
}

void AWClient::OnLoadError(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           ErrorCode errorCode,
                           const CefString& errorText,
                           const CefString& failedUrl) {
  std::fprintf(stderr, "autoweb: load-error code=%d url=%s text=%s\n", static_cast<int>(errorCode),
               failedUrl.ToString().c_str(), errorText.ToString().c_str());
}
