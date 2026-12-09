#import "AWBridgePrivate.h"

#include <cstdio>
#include <unordered_map>

#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_registration.h"

#include "AWClient.h"

namespace {

using DevToolsCompletion = void (^)(BOOL ok, NSString* resultJSON);

NSString* UTF8JSONStringOrEmptyObject(const void* data, size_t size) {
  if (data && size > 0) {
    NSString* parsed = [[NSString alloc] initWithBytes:data length:size encoding:NSUTF8StringEncoding];
    if (parsed) {
      return parsed;
    }
  }
  return @"{}";
}

class AWDevToolsObserver : public CefDevToolsMessageObserver {
 public:
  explicit AWDevToolsObserver(AWBrowserView* owner) : owner_(owner) {}

  int NextMessageID() {
    int id = next_message_id_++;
    if (next_message_id_ <= 0) {
      next_message_id_ = 1;
    }
    return id;
  }

  void AddPending(int message_id, DevToolsCompletion completion) {
    pending_[message_id] = [completion copy];
  }

  void RemovePending(int message_id) {
    pending_.erase(message_id);
  }

  void FailAll(NSString* error_json) {
    auto callbacks = std::move(pending_);
    pending_.clear();
    for (auto& [_, cb] : callbacks) {
      if (cb) {
        cb(NO, error_json);
      }
    }
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void* result,
                              size_t result_size) override {
    auto it = pending_.find(message_id);
    if (it == pending_.end()) {
      return;
    }
    DevToolsCompletion completion = it->second;
    pending_.erase(it);
    NSString* json = UTF8JSONStringOrEmptyObject(result, result_size);
    if (completion) {
      completion(success ? YES : NO, json);
    }
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString& method,
                       const void* params,
                       size_t params_size) override {
    AWBrowserView* view = owner_;
    id<AWBrowserViewDelegate> delegate = view.delegate;
    if (!view || !delegate ||
        ![delegate respondsToSelector:@selector(browserView:didReceiveDevToolsEvent:paramsJSON:)]) {
      return;
    }
    std::string methodUTF8 = method.ToString();
    NSString* methodStr = methodUTF8.empty() ? @"" : @(methodUTF8.c_str());
    NSString* paramsJSON = UTF8JSONStringOrEmptyObject(params, params_size);
    [delegate browserView:view didReceiveDevToolsEvent:methodStr paramsJSON:paramsJSON];
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
    FailAll(@"{\"error\":\"devtools agent detached\"}");
    AWBrowserView* view = owner_;
    id<AWBrowserViewDelegate> delegate = view.delegate;
    if (view && delegate && [delegate respondsToSelector:@selector(browserViewDidDetachDevTools:)]) {
      [delegate browserViewDidDetachDevTools:view];
    }
  }

 private:
  __weak AWBrowserView* owner_;
  int next_message_id_ = 1;
  std::unordered_map<int, DevToolsCompletion> pending_;

  IMPLEMENT_REFCOUNTING(AWDevToolsObserver);
};

}  // namespace

// Page visibility for a windowed Alloy browser follows its NSView: Chromium's view reports hidden or visible when
// it or an ancestor is hidden or unhidden. CefBrowserHost::WasHidden does nothing here (it is for windowless
// browsers only), so this class hides and unhides views instead.
@implementation AWBrowserView {
  CefRefPtr<CefBrowser> _browser;
  CefRefPtr<AWDevToolsObserver> _devToolsObserver;
  CefRefPtr<CefRegistration> _devToolsRegistration;
  BOOL _active;
  NSInteger _browserIdentifier;
  BOOL _closed;
  NSString* _currentURL;
  NSString* _title;
  BOOL _canGoBack;
  BOOL _canGoForward;
  BOOL _isLoading;
  BOOL _desiredAudioMuted;
}

- (void)commonInit {
  self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  _currentURL = @"";
  _title = @"";
}

- (instancetype)initWithFrame:(NSRect)frame url:(NSString*)url profile:(AWProfile*)profile {
  self = [super initWithFrame:frame];
  if (!self) {
    return nil;
  }
  [self commonInit];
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

- (instancetype)initForPopupWithFrame:(NSRect)frame {
  self = [super initWithFrame:frame];
  if (!self) {
    return nil;
  }
  [self commonInit];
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

- (NSInteger)browserIdentifier {
  return _browserIdentifier;
}

- (BOOL)isAttached {
  return _browser != nullptr;
}

- (BOOL)isClosed {
  return _closed;
}

- (NSString*)currentURL {
  if (_currentURL.length == 0 && _browser && _browser->GetMainFrame()) {
    std::string url = _browser->GetMainFrame()->GetURL().ToString();
    if (!url.empty()) {
      return @(url.c_str());
    }
  }
  return _currentURL;
}

- (NSString*)title {
  return _title;
}

- (BOOL)canGoBack {
  return _canGoBack;
}

- (BOOL)canGoForward {
  return _canGoForward;
}

- (BOOL)isLoading {
  return _isLoading;
}

- (void)loadURL:(NSString*)url {
  if (!_browser || !url) {
    return;
  }
  CefRefPtr<CefFrame> mainFrame = _browser->GetMainFrame();
  if (mainFrame) {
    mainFrame->LoadURL(url.UTF8String);
  }
}

- (void)goBack {
  if (_browser && _browser->CanGoBack()) {
    _browser->GoBack();
  }
}

- (void)goForward {
  if (_browser && _browser->CanGoForward()) {
    _browser->GoForward();
  }
}

- (void)reloadIgnoringCache:(BOOL)ignoreCache {
  if (!_browser) {
    return;
  }
  if (ignoreCache) {
    _browser->ReloadIgnoreCache();
  } else {
    _browser->Reload();
  }
}

- (void)stopLoad {
  if (_browser) {
    _browser->StopLoad();
  }
}

- (void)findText:(NSString*)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext {
  if (!_browser || !_browser->GetHost() || !text) {
    return;
  }
  _browser->GetHost()->Find(text.UTF8String, forward ? true : false, matchCase ? true : false,
                            findNext ? true : false);
}

- (void)stopFindingClearSelection:(BOOL)clearSelection {
  if (_browser && _browser->GetHost()) {
    _browser->GetHost()->StopFinding(clearSelection ? true : false);
  }
}

- (double)zoomLevel {
  if (_browser && _browser->GetHost()) {
    return _browser->GetHost()->GetZoomLevel();
  }
  return 0.0;
}

- (void)setZoomLevel:(double)zoomLevel {
  if (_browser && _browser->GetHost()) {
    _browser->GetHost()->SetZoomLevel(zoomLevel);
  }
}

- (BOOL)isAudioMuted {
  if (_browser && _browser->GetHost()) {
    return _browser->GetHost()->IsAudioMuted() ? YES : NO;
  }
  return _desiredAudioMuted;
}

- (void)setAudioMuted:(BOOL)audioMuted {
  _desiredAudioMuted = audioMuted;
  if (_browser && _browser->GetHost()) {
    _browser->GetHost()->SetAudioMuted(audioMuted ? true : false);
  }
}

- (void)closeBrowserForce:(BOOL)force {
  if (_browser && _browser->GetHost()) {
    _browser->GetHost()->CloseBrowser(force ? true : false);
  }
}

- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser {
  _browser = browser;
  _browserIdentifier = static_cast<NSInteger>(browser->GetIdentifier());
  // CEF sizes the child view once from the bounds in CefWindowInfo. Without this mask it keeps that size when the
  // window resizes.
  NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  self.hidden = !_active;
  if (_desiredAudioMuted) {
    browser->GetHost()->SetAudioMuted(true);
  }
}

- (void)detachBrowser {
  if (_devToolsObserver) {
    _devToolsObserver->FailAll(@"{\"error\":\"browser detached\"}");
  }
  _devToolsRegistration = nullptr;
  _devToolsObserver = nullptr;
  _browser = nullptr;
}

- (void)handleWillClose {
  if (_closed) {
    return;
  }
  [self detachBrowser];
  _closed = YES;
  id<AWBrowserViewDelegate> delegate = self.delegate;
  if (delegate && [delegate respondsToSelector:@selector(browserViewWillClose:)]) {
    [delegate browserViewWillClose:self];
  }
}

- (void)updateTitle:(NSString*)title {
  _title = [title copy] ?: @"";
}

- (void)updateURL:(NSString*)url {
  _currentURL = [url copy] ?: @"";
}

- (void)updateLoadingState:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward {
  _isLoading = isLoading;
  _canGoBack = canGoBack;
  _canGoForward = canGoForward;
}

- (void)ensureDevToolsObserver {
  if (!_browser || _devToolsObserver) {
    return;
  }
  _devToolsObserver = new AWDevToolsObserver(self);
  _devToolsRegistration = _browser->GetHost()->AddDevToolsMessageObserver(_devToolsObserver);
}

- (void)executeDevToolsMethod:(NSString*)method
                   paramsJSON:(nullable NSString*)json
                   completion:(void (^)(BOOL ok, NSString* resultJSON))completion {
  if (!_browser) {
    completion(NO, @"{\"error\":\"browser not attached\"}");
    return;
  }

  CefRefPtr<CefDictionaryValue> params;
  if (json && json.length > 0) {
    CefString parseError;
    CefRefPtr<CefValue> parsed = CefParseJSONAndReturnError(json.UTF8String, JSON_PARSER_RFC, parseError);
    if (!parsed || parsed->GetType() != VTYPE_DICTIONARY) {
      completion(NO, @"{\"error\":\"params must be a JSON object\"}");
      return;
    }
    params = parsed->GetDictionary();
  }

  [self ensureDevToolsObserver];

  // Register the pending callback before calling ExecuteDevToolsMethod: CEF delivers synchronous replies
  // (e.g. Page.getNavigationHistory, Fetch.enable) before ExecuteDevToolsMethod returns.
  int messageID = _devToolsObserver->NextMessageID();
  _devToolsObserver->AddPending(messageID, completion);
  int sentID = _browser->GetHost()->ExecuteDevToolsMethod(messageID, method.UTF8String, params);
  if (sentID == 0) {
    _devToolsObserver->RemovePending(messageID);
    completion(NO, @"{\"error\":\"ExecuteDevToolsMethod failed\"}");
    return;
  }
}

@end
