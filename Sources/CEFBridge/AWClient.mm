#import <AppKit/AppKit.h>

#import "AWBridgePrivate.h"

#include "AWClient.h"

#include <cstdio>

#include "include/cef_app.h"

CefRefPtr<AWClient> AWClient::Shared() {
  static CefRefPtr<AWClient> client = new AWClient();
  return client;
}

void AWClient::CloseAllBrowsers() {
  if (closing_) {
    return;
  }
  closing_ = true;
  if (browsers_.empty()) {
    CefQuitMessageLoop();
    return;
  }
  // CloseBrowser(false) lets unload handlers run. DoClose then detaches each browser's view, leading to
  // OnBeforeClose.
  const auto browsers = browsers_;
  for (const auto& browser : browsers) {
    browser->GetHost()->CloseBrowser(false);
  }
}

bool AWClient::OnFileDialog(CefRefPtr<CefBrowser> browser,
                            FileDialogMode mode,
                            const CefString& title,
                            const CefString& default_file_path,
                            const std::vector<CefString>& accept_filters,
                            const std::vector<CefString>& accept_extensions,
                            const std::vector<CefString>& accept_descriptions,
                            CefRefPtr<CefFileDialogCallback> callback) {
  std::fprintf(stderr, "autoweb: file-dialog mode=%d\n", static_cast<int>(mode));
  // Never open a native file chooser sheet in the background; cancel until upload commands supply paths.
  callback->Cancel();
  return true;
}

bool AWClient::OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) {
  // Block navigation-driven focus requests so page loads never steal focus from the person's active app.
  // Allow FOCUS_SOURCE_SYSTEM so clicking directly into the Autoweb window still lets a person type.
  return source == FOCUS_SOURCE_NAVIGATION;
}

bool AWClient::OnJSDialog(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          JSDialogType dialog_type,
                          const CefString& message_text,
                          const CefString& default_prompt_text,
                          CefRefPtr<CefJSDialogCallback> callback,
                          bool& suppress_message) {
  const char* typeName = "unknown";
  switch (dialog_type) {
    case JSDIALOGTYPE_ALERT:
      typeName = "alert";
      break;
    case JSDIALOGTYPE_CONFIRM:
      typeName = "confirm";
      break;
    case JSDIALOGTYPE_PROMPT:
      typeName = "prompt";
      break;
    default:
      break;
  }
  std::fprintf(stderr, "autoweb: js-dialog type=%s message=%s\n", typeName, message_text.ToString().c_str());

  // Never show a native modal dialog; auto-dismiss until the CLI dialog commands exist.
  if (dialog_type == JSDIALOGTYPE_ALERT) {
    suppress_message = true;
    return false;
  }
  callback->Continue(false, CefString());
  return true;
}

bool AWClient::OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                                    const CefString& message_text,
                                    bool is_reload,
                                    CefRefPtr<CefJSDialogCallback> callback) {
  std::fprintf(stderr, "autoweb: js-dialog type=beforeunload\n");
  // Allow navigation/close to proceed without blocking on a native confirmation sheet.
  callback->Continue(true, CefString());
  return true;
}

// The browser's own view is a direct subview of the AWBrowserView that created it.
static AWBrowserView* OwnerView(NSView* browserView) {
  NSView* parent = browserView.superview;
  return [parent isKindOfClass:[AWBrowserView class]] ? (AWBrowserView*)parent : nil;
}

void AWClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browsers_.push_back(browser);
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  [OwnerView(view) attachBrowser:browser];
}

bool AWClient::DoClose(CefRefPtr<CefBrowser> browser) {
  // Returning false makes CEF send performClose: to the parent NSWindow, which would close every other browser's
  // window too. Returning true alone leaves the Alloy browser host alive and the quit hangs: CEF tears it down and
  // calls OnBeforeClose only after its NSView leaves the view hierarchy. Remove the view on the next turn of the
  // main queue so it does not re-enter CEF while DoClose is on the stack. The window stays open.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  dispatch_async(dispatch_get_main_queue(), ^{
    AWBrowserView* owner = OwnerView(view);
    [view removeFromSuperview];
    [owner detachBrowser];
  });
  return true;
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
  std::fprintf(stderr, "autoweb: load-end browser=%d status=%d url=%s\n", browser->GetIdentifier(), httpStatusCode,
               frame->GetURL().ToString().c_str());
}

void AWClient::OnLoadError(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           ErrorCode errorCode,
                           const CefString& errorText,
                           const CefString& failedUrl) {
  std::fprintf(stderr, "autoweb: load-error browser=%d code=%d url=%s text=%s\n", browser->GetIdentifier(),
               static_cast<int>(errorCode), failedUrl.ToString().c_str(), errorText.ToString().c_str());
}
