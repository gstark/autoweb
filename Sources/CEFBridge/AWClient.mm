#import <AppKit/AppKit.h>

#import "AWBridgePrivate.h"

#include "AWClient.h"

#include <algorithm>
#include <cstdio>

#include "include/cef_app.h"

namespace {

struct PendingFileDialog {
  std::mutex mu;
  CefRefPtr<CefFileDialogCallback> callback;
  bool resolved = false;
};

struct PendingAuth {
  std::mutex mu;
  CefRefPtr<CefAuthCallback> callback;
  bool resolved = false;
};

NSString* NSStringFromCef(const CefString& value) {
  std::string utf8 = value.ToString();
  return utf8.empty() ? @"" : @(utf8.c_str());
}

// The browser's own view is a direct subview of the AWBrowserView that created it.
AWBrowserView* OwnerView(NSView* browserView) {
  NSView* parent = browserView.superview;
  return [parent isKindOfClass:[AWBrowserView class]] ? (AWBrowserView*)parent : nil;
}

}  // namespace

CefRefPtr<AWClient> AWClient::Shared() {
  static CefRefPtr<AWClient> client = new AWClient();
  return client;
}

void AWClient::RegisterView(int browser_id, AWBrowserView* view) {
  std::lock_guard<std::mutex> lock(views_mu_);
  views_[browser_id] = WeakViewBox{view};
}

void AWClient::UnregisterView(int browser_id) {
  std::lock_guard<std::mutex> lock(views_mu_);
  views_.erase(browser_id);
}

AWBrowserView* AWClient::LookupView(int browser_id) {
  std::lock_guard<std::mutex> lock(views_mu_);
  auto it = views_.find(browser_id);
  if (it == views_.end()) {
    return nil;
  }
  return it->second.view;
}

void AWClient::TrackPendingJSDialog(int browser_id, const std::shared_ptr<PendingJSDialog>& dialog) {
  std::lock_guard<std::mutex> lock(dialogs_mu_);
  pending_js_dialogs_[browser_id].push_back(dialog);
}

void AWClient::UntrackPendingJSDialog(int browser_id, const std::shared_ptr<PendingJSDialog>& dialog) {
  std::lock_guard<std::mutex> lock(dialogs_mu_);
  auto it = pending_js_dialogs_.find(browser_id);
  if (it == pending_js_dialogs_.end()) {
    return;
  }
  auto& vec = it->second;
  vec.erase(std::remove(vec.begin(), vec.end(), dialog), vec.end());
  if (vec.empty()) {
    pending_js_dialogs_.erase(it);
  }
}

void AWClient::CancelPendingJSDialogs(int browser_id) {
  std::vector<std::shared_ptr<PendingJSDialog>> pending;
  {
    std::lock_guard<std::mutex> lock(dialogs_mu_);
    auto it = pending_js_dialogs_.find(browser_id);
    if (it == pending_js_dialogs_.end()) {
      return;
    }
    pending = std::move(it->second);
    pending_js_dialogs_.erase(it);
  }
  for (const auto& entry : pending) {
    CefRefPtr<CefJSDialogCallback> cb;
    bool accept = false;
    {
      std::lock_guard<std::mutex> lock(entry->mu);
      if (entry->resolved) {
        continue;
      }
      entry->resolved = true;
      cb = std::move(entry->callback);
      accept = entry->cancel_accept;
    }
    if (cb) {
      cb->Continue(accept, CefString());
    }
  }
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

  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:handleFileDialogMode:title:acceptFilters:completion:)]) {
    NSMutableArray<NSString*>* filters = [NSMutableArray arrayWithCapacity:accept_filters.size()];
    for (const auto& filter : accept_filters) {
      [filters addObject:NSStringFromCef(filter)];
    }

    auto state = std::make_shared<PendingFileDialog>();
    state->callback = callback;

    AWFileDialogCompletion completion = ^(NSArray<NSString*>* _Nullable filePaths) {
      CefRefPtr<CefFileDialogCallback> cb;
      {
        std::lock_guard<std::mutex> lock(state->mu);
        if (state->resolved) {
          return;
        }
        state->resolved = true;
        cb = std::move(state->callback);
      }
      if (!cb) {
        return;
      }
      if (filePaths.count > 0) {
        std::vector<CefString> paths;
        paths.reserve(filePaths.count);
        for (NSString* path in filePaths) {
          paths.emplace_back(path.UTF8String);
        }
        cb->Continue(paths);
      } else {
        cb->Cancel();
      }
    };

    BOOL handled = [delegate browserView:owner
                    handleFileDialogMode:static_cast<NSInteger>(mode)
                                   title:NSStringFromCef(title)
                           acceptFilters:filters
                              completion:completion];
    if (handled) {
      return true;
    }

    // Fall back to canceling if the delegate declined without invoking completion.
    CefRefPtr<CefFileDialogCallback> cb;
    {
      std::lock_guard<std::mutex> lock(state->mu);
      if (!state->resolved) {
        state->resolved = true;
        cb = std::move(state->callback);
      }
    }
    if (cb) {
      cb->Cancel();
    }
    return true;
  }

  // Never open a native file chooser sheet in the background.
  callback->Cancel();
  return true;
}

void AWClient::OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) {
  if (!frame || !frame->IsMain()) {
    return;
  }
  NSString* urlString = NSStringFromCef(url);
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  [owner updateURL:urlString];
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate && [delegate respondsToSelector:@selector(browserView:didChangeURL:)]) {
    [delegate browserView:owner didChangeURL:urlString];
  }
}

void AWClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) {
  NSString* titleString = NSStringFromCef(title);
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  [owner updateTitle:titleString];
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate && [delegate respondsToSelector:@selector(browserView:didChangeTitle:)]) {
    [delegate browserView:owner didChangeTitle:titleString];
  }
}

bool AWClient::OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                                cef_log_severity_t level,
                                const CefString& message,
                                const CefString& source,
                                int line) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:didLogConsoleMessage:level:source:line:)]) {
    [delegate browserView:owner
        didLogConsoleMessage:NSStringFromCef(message)
                       level:static_cast<NSInteger>(level)
                      source:NSStringFromCef(source)
                        line:static_cast<NSInteger>(line)];
  }
  return false;
}

bool AWClient::OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefDownloadItem> download_item,
                                const CefString& suggested_name,
                                CefRefPtr<CefBeforeDownloadCallback> callback) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:
                                       destinationPathForDownloadID:url:suggestedName:mimeType:totalBytes:)]) {
    NSString* destination = [delegate browserView:owner
                     destinationPathForDownloadID:download_item->GetId()
                                              url:NSStringFromCef(download_item->GetURL())
                                    suggestedName:NSStringFromCef(suggested_name)
                                         mimeType:NSStringFromCef(download_item->GetMimeType())
                                       totalBytes:download_item->GetTotalBytes()];
    if (destination.length > 0) {
      // Never pass show_dialog = true so Chromium never opens a native Save panel.
      callback->Continue(destination.UTF8String, false);
      return true;
    }
  }
  // Returning true without executing callback cancels the download in both Alloy and Chrome styles without
  // showing a native Save panel.
  return true;
}

void AWClient::OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                                 CefRefPtr<CefDownloadItem> download_item,
                                 CefRefPtr<CefDownloadItemCallback> callback) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:
                                       downloadDidUpdate:fullPath:receivedBytes:totalBytes:isComplete:isCanceled:)]) {
    [delegate browserView:owner
        downloadDidUpdate:download_item->GetId()
                 fullPath:NSStringFromCef(download_item->GetFullPath())
            receivedBytes:download_item->GetReceivedBytes()
               totalBytes:download_item->GetTotalBytes()
               isComplete:(download_item->IsComplete() ? YES : NO)
               isCanceled:(download_item->IsCanceled() ? YES : NO)];
  }
}

void AWClient::OnFindResult(CefRefPtr<CefBrowser> browser,
                            int identifier,
                            int count,
                            const CefRect& selectionRect,
                            int activeMatchOrdinal,
                            bool finalUpdate) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:didUpdateFindCount:activeMatchOrdinal:finalUpdate:)]) {
    [delegate browserView:owner
        didUpdateFindCount:static_cast<NSInteger>(count)
        activeMatchOrdinal:static_cast<NSInteger>(activeMatchOrdinal)
               finalUpdate:(finalUpdate ? YES : NO)];
  }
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
  AWJSDialogType awType = AWJSDialogTypeAlert;
  switch (dialog_type) {
    case JSDIALOGTYPE_ALERT:
      typeName = "alert";
      awType = AWJSDialogTypeAlert;
      break;
    case JSDIALOGTYPE_CONFIRM:
      typeName = "confirm";
      awType = AWJSDialogTypeConfirm;
      break;
    case JSDIALOGTYPE_PROMPT:
      typeName = "prompt";
      awType = AWJSDialogTypePrompt;
      break;
    default:
      break;
  }
  std::fprintf(stderr, "autoweb: js-dialog type=%s message=%s\n", typeName, message_text.ToString().c_str());

  int browserID = browser->GetIdentifier();
  AWBrowserView* owner = LookupView(browserID);
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:
                                       handleJSDialogOfType:originURL:message:defaultPrompt:completion:)]) {
    auto state = std::make_shared<PendingJSDialog>();
    state->callback = callback;
    state->cancel_accept = false;
    TrackPendingJSDialog(browserID, state);

    CefRefPtr<AWClient> selfClient(this);
    AWJSDialogCompletion completion = ^(BOOL accept, NSString* _Nullable promptInput) {
      CefRefPtr<CefJSDialogCallback> cb;
      {
        std::lock_guard<std::mutex> lock(state->mu);
        if (state->resolved) {
          return;
        }
        state->resolved = true;
        cb = std::move(state->callback);
      }
      selfClient->UntrackPendingJSDialog(browserID, state);
      if (cb) {
        cb->Continue(accept ? true : false, promptInput ? CefString(promptInput.UTF8String) : CefString());
      }
    };

    BOOL handled = [delegate browserView:owner
                    handleJSDialogOfType:awType
                               originURL:NSStringFromCef(origin_url)
                                 message:NSStringFromCef(message_text)
                           defaultPrompt:NSStringFromCef(default_prompt_text)
                              completion:completion];
    if (handled) {
      return true;
    }

    UntrackPendingJSDialog(browserID, state);
    bool alreadyResolved = false;
    {
      std::lock_guard<std::mutex> lock(state->mu);
      alreadyResolved = state->resolved;
      state->resolved = true;
      state->callback = nullptr;
    }
    if (alreadyResolved) {
      return true;
    }
  }

  // Never show a native modal dialog; auto-dismiss safely when unhandled.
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

  int browserID = browser->GetIdentifier();
  AWBrowserView* owner = LookupView(browserID);
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:
                                       handleJSDialogOfType:originURL:message:defaultPrompt:completion:)]) {
    auto state = std::make_shared<PendingJSDialog>();
    state->callback = callback;
    state->cancel_accept = true;
    TrackPendingJSDialog(browserID, state);

    CefRefPtr<AWClient> selfClient(this);
    AWJSDialogCompletion completion = ^(BOOL accept, NSString* _Nullable promptInput) {
      CefRefPtr<CefJSDialogCallback> cb;
      {
        std::lock_guard<std::mutex> lock(state->mu);
        if (state->resolved) {
          return;
        }
        state->resolved = true;
        cb = std::move(state->callback);
      }
      selfClient->UntrackPendingJSDialog(browserID, state);
      if (cb) {
        cb->Continue(accept ? true : false, promptInput ? CefString(promptInput.UTF8String) : CefString());
      }
    };

    NSString* originURL = owner.currentURL ?: @"";
    BOOL handled = [delegate browserView:owner
                    handleJSDialogOfType:AWJSDialogTypeBeforeUnload
                               originURL:originURL
                                 message:NSStringFromCef(message_text)
                           defaultPrompt:@""
                              completion:completion];
    if (handled) {
      return true;
    }

    UntrackPendingJSDialog(browserID, state);
    bool alreadyResolved = false;
    {
      std::lock_guard<std::mutex> lock(state->mu);
      alreadyResolved = state->resolved;
      state->resolved = true;
      state->callback = nullptr;
    }
    if (alreadyResolved) {
      return true;
    }
  }

  // Allow navigation/close to proceed without blocking on a native confirmation sheet.
  callback->Continue(true, CefString());
  return true;
}

void AWClient::OnResetDialogState(CefRefPtr<CefBrowser> browser) {
  CancelPendingJSDialogs(browser->GetIdentifier());
}

bool AWClient::OnBeforePopup(CefRefPtr<CefBrowser> browser,
                             CefRefPtr<CefFrame> frame,
                             int popup_id,
                             const CefString& target_url,
                             const CefString& target_frame_name,
                             WindowOpenDisposition target_disposition,
                             bool user_gesture,
                             const CefPopupFeatures& popupFeatures,
                             CefWindowInfo& windowInfo,
                             CefRefPtr<CefClient>& client,
                             CefBrowserSettings& settings,
                             CefRefPtr<CefDictionaryValue>& extra_info,
                             bool* no_javascript_access) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (!owner || !delegate ||
      ![delegate respondsToSelector:@selector(browserView:createPopupViewForURL:userGesture:)]) {
    // Cancel unmanaged popups so background/ad popups never spawn OS windows or steal focus.
    return true;
  }

  AWBrowserView* popupView = [delegate browserView:owner
                             createPopupViewForURL:NSStringFromCef(target_url)
                                       userGesture:(user_gesture ? YES : NO)];
  if (!popupView) {
    return true;
  }

  NSRect bounds = popupView.bounds;
  int width = bounds.size.width > 0 ? static_cast<int>(bounds.size.width) : 800;
  int height = bounds.size.height > 0 ? static_cast<int>(bounds.size.height) : 600;
  windowInfo.SetAsChild((__bridge CefWindowHandle)popupView, CefRect(0, 0, width, height));
  // Child browsers must use Alloy style in CEF 158.
  windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  client = AWClient::Shared();
  return false;
}

void AWClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browsers_.push_back(browser);
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  AWBrowserView* owner = OwnerView(view);
  if (owner) {
    RegisterView(browser->GetIdentifier(), owner);
    [owner attachBrowser:browser];
    id<AWBrowserViewDelegate> delegate = owner.delegate;
    if (delegate && [delegate respondsToSelector:@selector(browserViewDidAttach:)]) {
      [delegate browserViewDidAttach:owner];
    }
  }
}

bool AWClient::DoClose(CefRefPtr<CefBrowser> browser) {
  // Returning false makes CEF send performClose: to the parent NSWindow, which would close every other browser's
  // window too. Returning true alone leaves the Alloy browser host alive and the quit hangs: CEF tears it down and
  // calls OnBeforeClose only after its NSView leaves the view hierarchy. Remove the view on the next turn of the
  // main queue so it does not re-enter CEF while DoClose is on the stack. The window stays open.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  AWBrowserView* owner = LookupView(browser->GetIdentifier()) ?: OwnerView(view);
  dispatch_async(dispatch_get_main_queue(), ^{
    [view removeFromSuperview];
    [owner detachBrowser];
  });
  return true;
}

void AWClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
  int browserID = browser->GetIdentifier();
  CancelPendingJSDialogs(browserID);
  AWBrowserView* owner = LookupView(browserID);
  UnregisterView(browserID);
  browsers_.remove_if([&](const CefRefPtr<CefBrowser>& b) { return b->IsSame(browser); });
  [owner handleWillClose];
  // Only quit the message loop during application shutdown, not when closing an individual tab.
  if (closing_ && browsers_.empty()) {
    CefQuitMessageLoop();
  }
}

void AWClient::OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                                    bool isLoading,
                                    bool canGoBack,
                                    bool canGoForward) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  BOOL loading = isLoading ? YES : NO;
  BOOL back = canGoBack ? YES : NO;
  BOOL forward = canGoForward ? YES : NO;
  [owner updateLoadingState:loading canGoBack:back canGoForward:forward];
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:loadingStateDidChange:canGoBack:canGoForward:)]) {
    [delegate browserView:owner loadingStateDidChange:loading canGoBack:back canGoForward:forward];
  }
}

void AWClient::OnLoadStart(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           TransitionType transition_type) {
  if (!frame || !frame->IsMain()) {
    return;
  }
  NSString* urlString = NSStringFromCef(frame->GetURL());
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  [owner updateURL:urlString];
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate && [delegate respondsToSelector:@selector(browserView:didStartLoadingURL:)]) {
    [delegate browserView:owner didStartLoadingURL:urlString];
  }
}

void AWClient::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) {
  if (!frame || !frame->IsMain()) {
    return;
  }
  std::fprintf(stderr, "autoweb: load-end browser=%d status=%d url=%s\n", browser->GetIdentifier(), httpStatusCode,
               frame->GetURL().ToString().c_str());
  NSString* urlString = NSStringFromCef(frame->GetURL());
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  [owner updateURL:urlString];
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate && [delegate respondsToSelector:@selector(browserView:didFinishLoadingURL:httpStatusCode:)]) {
    [delegate browserView:owner didFinishLoadingURL:urlString httpStatusCode:httpStatusCode];
  }
}

void AWClient::OnLoadError(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           ErrorCode errorCode,
                           const CefString& errorText,
                           const CefString& failedUrl) {
  std::fprintf(stderr, "autoweb: load-error browser=%d code=%d url=%s text=%s\n", browser->GetIdentifier(),
               static_cast<int>(errorCode), failedUrl.ToString().c_str(), errorText.ToString().c_str());
  if (!frame || !frame->IsMain()) {
    return;
  }
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && delegate &&
      [delegate respondsToSelector:@selector(browserView:didFailLoadingURL:errorCode:errorText:)]) {
    [delegate browserView:owner
        didFailLoadingURL:NSStringFromCef(failedUrl)
                errorCode:static_cast<NSInteger>(errorCode)
                errorText:NSStringFromCef(errorText)];
  }
}

bool AWClient::GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                                  const CefString& origin_url,
                                  bool isProxy,
                                  const CefString& host,
                                  int port,
                                  const CefString& realm,
                                  const CefString& scheme,
                                  CefRefPtr<CefAuthCallback> callback) {
  // GetAuthCredentials runs on CEF's IO thread; look up the view under lock and dispatch delegate calls to main.
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  if (!owner) {
    callback->Cancel();
    return true;
  }

  NSString* hostStr = NSStringFromCef(host);
  NSInteger portVal = static_cast<NSInteger>(port);
  NSString* realmStr = NSStringFromCef(realm);
  NSString* schemeStr = NSStringFromCef(scheme);
  BOOL isProxyVal = isProxy ? YES : NO;

  dispatch_async(dispatch_get_main_queue(), ^{
    id<AWBrowserViewDelegate> delegate = owner.delegate;
    if (!delegate ||
        ![delegate respondsToSelector:@selector(browserView:handleAuthForHost:port:realm:scheme:isProxy:completion:)]) {
      callback->Cancel();
      return;
    }

    auto state = std::make_shared<PendingAuth>();
    state->callback = callback;

    AWAuthCompletion completion = ^(NSString* _Nullable username, NSString* _Nullable password) {
      CefRefPtr<CefAuthCallback> cb;
      {
        std::lock_guard<std::mutex> lock(state->mu);
        if (state->resolved) {
          return;
        }
        state->resolved = true;
        cb = std::move(state->callback);
      }
      if (!cb) {
        return;
      }
      if (username != nil) {
        cb->Continue(username.UTF8String, password ? password.UTF8String : "");
      } else {
        cb->Cancel();
      }
    };

    BOOL handled = [delegate browserView:owner
                       handleAuthForHost:hostStr
                                    port:portVal
                                   realm:realmStr
                                  scheme:schemeStr
                                 isProxy:isProxyVal
                              completion:completion];
    if (!handled) {
      CefRefPtr<CefAuthCallback> cb;
      {
        std::lock_guard<std::mutex> lock(state->mu);
        if (!state->resolved) {
          state->resolved = true;
          cb = std::move(state->callback);
        }
      }
      if (cb) {
        cb->Cancel();
      }
    }
  });

  // Always return true so Chromium never pops a native authentication sheet.
  return true;
}
