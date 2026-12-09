#import <AppKit/AppKit.h>

#import "AWBridgePrivate.h"

#include "AWClient.h"

#include <algorithm>
#include <cstdio>

#include "include/cef_app.h"

namespace {

CefRefPtr<AWClient> shared_client;

// The browser's own view is a direct subview of the AWBrowserView that created it.
AWBrowserView* OwnerView(NSView* browserView) {
  NSView* parent = browserView.superview;
  return [parent isKindOfClass:[AWBrowserView class]] ? (AWBrowserView*)parent : nil;
}

}  // namespace

CefRefPtr<AWClient> AWClient::Shared() {
  if (!shared_client) {
    shared_client = new AWClient();
  }
  return shared_client;
}

void AWClient::Shutdown() {
  if (!shared_client) {
    return;
  }
  CefRefPtr<AWClient> client = shared_client;
  shared_client = nullptr;
  client->browsers_.clear();
  client->views_.clear();
  client->pending_views_.clear();
  client->pending_popups_.clear();
  client->pending_js_dialogs_.clear();
}

void AWClient::TrackPendingView(AWBrowserView* view) {
  pending_views_.push_back(view);
}

void AWClient::UntrackPendingView(AWBrowserView* view) {
  pending_views_.erase(std::remove(pending_views_.begin(), pending_views_.end(), view), pending_views_.end());
}

AWBrowserView* AWClient::LookupView(int browser_id) {
  auto it = views_.find(browser_id);
  return it == views_.end() ? nil : it->second;
}

void AWClient::CancelPendingJSDialogs(int browser_id) {
  auto it = pending_js_dialogs_.find(browser_id);
  if (it == pending_js_dialogs_.end()) {
    return;
  }
  auto pending = std::move(it->second);
  pending_js_dialogs_.erase(it);
  for (const auto& dialog : pending) {
    if (auto callback = dialog->callback.Take()) {
      callback->Continue(dialog->cancel_accept, CefString());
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
  if (owner && [delegate respondsToSelector:@selector(browserView:handleFileDialogMode:title:acceptFilters:completion:)]) {
    NSMutableArray<NSString*>* filters = [NSMutableArray arrayWithCapacity:accept_filters.size()];
    for (const auto& filter : accept_filters) {
      [filters addObject:NSStringFromCef(filter)];
    }
    auto pending = std::make_shared<OneShotCallback<CefFileDialogCallback>>(callback);
    AWFileDialogCompletion completion = ^(NSArray<NSString*>* _Nullable filePaths) {
      CefRefPtr<CefFileDialogCallback> cb = pending->Take();
      if (!cb) {
        return;
      }
      if (filePaths.count == 0) {
        cb->Cancel();
        return;
      }
      std::vector<CefString> paths;
      paths.reserve(filePaths.count);
      for (NSString* path in filePaths) {
        paths.emplace_back(path.UTF8String);
      }
      cb->Continue(paths);
    };
    if ([delegate browserView:owner
            handleFileDialogMode:static_cast<NSInteger>(mode)
                           title:NSStringFromCef(title)
                   acceptFilters:filters
                      completion:completion]) {
      return true;
    }
    // The delegate declined; cancel unless it already answered.
    if (auto cb = pending->Take()) {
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
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && [delegate respondsToSelector:@selector(browserView:didChangeURL:)]) {
    [delegate browserView:owner didChangeURL:NSStringFromCef(url)];
  }
}

void AWClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && [delegate respondsToSelector:@selector(browserView:didChangeTitle:)]) {
    [delegate browserView:owner didChangeTitle:NSStringFromCef(title)];
  }
}

bool AWClient::OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefDownloadItem> download_item,
                                const CefString& suggested_name,
                                CefRefPtr<CefBeforeDownloadCallback> callback) {
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner &&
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
  if (owner &&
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
  if (owner && [delegate respondsToSelector:@selector(browserView:didUpdateFindCount:activeMatchOrdinal:finalUpdate:)]) {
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

bool AWClient::OnKeyboardEvent(CefRefPtr<CefBrowser> browser,
                               const CefKeyboardInputEvent& event,
                               const CefInputEventContext& context) {
  // A key the page leaves alone goes on to the menu bar and the window, as if typed there: an agent's Meta+w would
  // close the person's tab, Meta+q quit, and Escape beep. Only a person's key may go on. CDP's Input.dispatchKeyEvent
  // arrives with a synthetic NSEvent that has no window and a zero timestamp (measured on CEF 158), and a person
  // types only into the active app's visible tab.
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  NSEvent* osEvent = (__bridge NSEvent*)context.os_event;
  bool fromPerson = osEvent && osEvent.timestamp > 0 && osEvent.window && osEvent.window == owner.window &&
                    NSApp.isActive && owner.isActive;
  return !fromPerson;
}

bool AWClient::DispatchJSDialog(CefRefPtr<CefBrowser> browser,
                                AWJSDialogType type,
                                NSString* origin_url,
                                NSString* message,
                                NSString* default_prompt,
                                CefRefPtr<CefJSDialogCallback> callback,
                                bool cancel_accept) {
  int browserID = browser->GetIdentifier();
  AWBrowserView* owner = LookupView(browserID);
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (!owner ||
      ![delegate respondsToSelector:@selector(browserView:
                                        handleJSDialogOfType:originURL:message:defaultPrompt:completion:)]) {
    return false;
  }
  auto pending = std::make_shared<PendingJSDialog>(callback, cancel_accept);
  AWJSDialogCompletion completion = ^(BOOL accept, NSString* _Nullable promptInput) {
    if (auto cb = pending->callback.Take()) {
      cb->Continue(accept ? true : false, promptInput ? CefString(promptInput.UTF8String) : CefString());
    }
  };
  if (![delegate browserView:owner
          handleJSDialogOfType:type
                     originURL:origin_url
                       message:message
                 defaultPrompt:default_prompt
                    completion:completion]) {
    // Declined: the caller answers with its safe default, unless the delegate already answered.
    return !pending->callback.Take();
  }
  // Answered dialogs leave the list here instead of in the completion, which may run off the UI thread.
  auto& dialogs = pending_js_dialogs_[browserID];
  std::erase_if(dialogs, [](const auto& dialog) { return dialog->callback.Answered(); });
  dialogs.push_back(pending);
  return true;
}

bool AWClient::OnJSDialog(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          JSDialogType dialog_type,
                          const CefString& message_text,
                          const CefString& default_prompt_text,
                          CefRefPtr<CefJSDialogCallback> callback,
                          bool& suppress_message) {
  AWJSDialogType type = AWJSDialogTypeAlert;
  const char* typeName = "alert";
  if (dialog_type == JSDIALOGTYPE_CONFIRM) {
    type = AWJSDialogTypeConfirm;
    typeName = "confirm";
  } else if (dialog_type == JSDIALOGTYPE_PROMPT) {
    type = AWJSDialogTypePrompt;
    typeName = "prompt";
  }
  std::fprintf(stderr, "autoweb: js-dialog type=%s message=%s\n", typeName, message_text.ToString().c_str());
  if (DispatchJSDialog(browser, type, NSStringFromCef(origin_url), NSStringFromCef(message_text),
                       NSStringFromCef(default_prompt_text), callback, false)) {
    return true;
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
  CefRefPtr<CefFrame> mainFrame = browser->GetMainFrame();
  NSString* originURL = mainFrame ? NSStringFromCef(mainFrame->GetURL()) : @"";
  if (DispatchJSDialog(browser, AWJSDialogTypeBeforeUnload, originURL, NSStringFromCef(message_text), @"", callback,
                       true)) {
    return true;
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
  if (!owner || ![delegate respondsToSelector:@selector(browserView:createPopupViewForURL:userGesture:)]) {
    // Cancel unmanaged popups so background/ad popups never spawn OS windows or steal focus.
    return true;
  }

  AWBrowserView* popupView = [delegate browserView:owner
                             createPopupViewForURL:NSStringFromCef(target_url)
                                       userGesture:(user_gesture ? YES : NO)];
  if (!popupView) {
    return true;
  }
  pending_popups_[{browser->GetIdentifier(), popup_id}] = popupView;

  NSRect bounds = popupView.bounds;
  int width = bounds.size.width > 0 ? static_cast<int>(bounds.size.width) : 800;
  int height = bounds.size.height > 0 ? static_cast<int>(bounds.size.height) : 600;
  windowInfo.SetAsChild((__bridge CefWindowHandle)popupView, CefRect(0, 0, width, height));
  // Child browsers must use Alloy style in CEF 158.
  windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  client = AWClient::Shared();
  return false;
}

void AWClient::OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) {
  auto it = pending_popups_.find({browser->GetIdentifier(), popup_id});
  if (it == pending_popups_.end()) {
    return;
  }
  AWBrowserView* popupView = it->second;
  pending_popups_.erase(it);
  std::fprintf(stderr, "autoweb: popup-aborted opener=%d popup=%d\n", browser->GetIdentifier(), popup_id);
  // The delegate already made a tab for the popup; closing the view lets that tab finish closing.
  [popupView removeFromSuperview];
  [popupView handleWillClose];
}

void AWClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browsers_.push_back(browser);
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  AWBrowserView* owner = OwnerView(view);
  if (!owner) {
    return;
  }
  UntrackPendingView(owner);
  std::erase_if(pending_popups_, [owner](const auto& entry) { return entry.second == owner; });
  views_[browser->GetIdentifier()] = owner;
  [owner attachBrowser:browser];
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
  browsers_.remove_if([&](const CefRefPtr<CefBrowser>& b) { return b->IsSame(browser); });
  [owner handleWillClose];
  views_.erase(browserID);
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
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && [delegate respondsToSelector:@selector(browserView:loadingStateDidChange:canGoBack:canGoForward:)]) {
    [delegate browserView:owner
        loadingStateDidChange:(isLoading ? YES : NO)
                    canGoBack:(canGoBack ? YES : NO)
                 canGoForward:(canGoForward ? YES : NO)];
  }
}

void AWClient::OnLoadStart(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           TransitionType transition_type) {
  if (!frame || !frame->IsMain()) {
    return;
  }
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && [delegate respondsToSelector:@selector(browserView:didStartLoadingURL:)]) {
    [delegate browserView:owner didStartLoadingURL:NSStringFromCef(frame->GetURL())];
  }
}

void AWClient::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) {
  if (!frame || !frame->IsMain()) {
    return;
  }
  std::fprintf(stderr, "autoweb: load-end browser=%d status=%d url=%s\n", browser->GetIdentifier(), httpStatusCode,
               frame->GetURL().ToString().c_str());
  AWBrowserView* owner = LookupView(browser->GetIdentifier());
  id<AWBrowserViewDelegate> delegate = owner.delegate;
  if (owner && [delegate respondsToSelector:@selector(browserView:didFinishLoadingURL:httpStatusCode:)]) {
    [delegate browserView:owner didFinishLoadingURL:NSStringFromCef(frame->GetURL()) httpStatusCode:httpStatusCode];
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
  if (owner && [delegate respondsToSelector:@selector(browserView:didFailLoadingURL:errorCode:errorText:)]) {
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
  // CEF calls this on its IO thread, and views_ belongs to the UI thread: look the view up there.
  int browserID = browser->GetIdentifier();
  NSString* hostString = NSStringFromCef(host);
  NSString* realmString = NSStringFromCef(realm);
  NSString* schemeString = NSStringFromCef(scheme);
  CefRefPtr<AWClient> client(this);
  dispatch_async(dispatch_get_main_queue(), ^{
    AWBrowserView* owner = client->LookupView(browserID);
    id<AWBrowserViewDelegate> delegate = owner.delegate;
    if (!owner ||
        ![delegate respondsToSelector:@selector(browserView:handleAuthForHost:port:realm:scheme:isProxy:completion:)]) {
      callback->Cancel();
      return;
    }
    auto pending = std::make_shared<OneShotCallback<CefAuthCallback>>(callback);
    AWAuthCompletion completion = ^(NSString* _Nullable username, NSString* _Nullable password) {
      CefRefPtr<CefAuthCallback> cb = pending->Take();
      if (!cb) {
        return;
      }
      if (username) {
        cb->Continue(username.UTF8String, password ? password.UTF8String : "");
      } else {
        cb->Cancel();
      }
    };
    if (![delegate browserView:owner
             handleAuthForHost:hostString
                          port:port
                         realm:realmString
                        scheme:schemeString
                       isProxy:(isProxy ? YES : NO)
                    completion:completion]) {
      if (auto cb = pending->Take()) {
        cb->Cancel();
      }
    }
  });
  // Always return true so Chromium never pops a native authentication sheet.
  return true;
}
