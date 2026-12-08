#import <AppKit/AppKit.h>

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
  // CloseBrowser(false) lets unload handlers run. DoClose then detaches the browser view and closes the window,
  // leading to OnBeforeClose.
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

void AWClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browsers_.push_back(browser);
  // CEF sizes the child view once from the bounds in CefWindowInfo. Without this mask it keeps that size when the
  // window resizes.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
}

bool AWClient::DoClose(CefRefPtr<CefBrowser> browser) {
  // Returning false makes CEF send performClose: to the parent NSWindow, which only hides it because main.swift
  // holds a strong reference to the window with isReleasedWhenClosed = false. Without removing the child NSView,
  // CEF never tears down the Alloy browser host or calls OnBeforeClose, so the message loop never exits.
  // Dispatch teardown to the next turn of the main queue so it does not re-enter CEF while DoClose is on the stack.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  dispatch_async(dispatch_get_main_queue(), ^{
    NSWindow* window = view.window;
    [view removeFromSuperview];
    [window close];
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
