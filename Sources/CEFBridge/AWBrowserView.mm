#import "AWBridgePrivate.h"

#include <cstdio>
#include <unordered_map>

#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_registration.h"

#include "AWClient.h"

namespace {

using DevToolsCompletion = void (^)(BOOL ok, NSString* resultJSON);

class AWDevToolsObserver : public CefDevToolsMessageObserver {
 public:
  void AddPending(int message_id, DevToolsCompletion completion) {
    pending_[message_id] = [completion copy];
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
    NSString* json = @"{}";
    if (result && result_size > 0) {
      NSString* parsed = [[NSString alloc] initWithBytes:result length:result_size encoding:NSUTF8StringEncoding];
      if (parsed) {
        json = parsed;
      }
    }
    if (completion) {
      completion(success ? YES : NO, json);
    }
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
    FailAll(@"{\"error\":\"devtools agent detached\"}");
  }

 private:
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
  if (_devToolsObserver) {
    _devToolsObserver->FailAll(@"{\"error\":\"browser detached\"}");
  }
  _devToolsRegistration = nullptr;
  _devToolsObserver = nullptr;
  _browser = nullptr;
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

  if (!_devToolsObserver) {
    _devToolsObserver = new AWDevToolsObserver();
    _devToolsRegistration = _browser->GetHost()->AddDevToolsMessageObserver(_devToolsObserver);
  }

  int messageID = _browser->GetHost()->ExecuteDevToolsMethod(0, method.UTF8String, params);
  if (messageID == 0) {
    completion(NO, @"{\"error\":\"ExecuteDevToolsMethod failed\"}");
    return;
  }
  _devToolsObserver->AddPending(messageID, completion);
}

@end
