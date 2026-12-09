#pragma once

#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

#import "CEFBridge.h"

#include "include/cef_client.h"

// CEF needs exactly one answer per dialog or auth callback, and a delegate may answer late, twice, or never.
template <typename Callback>
class OneShotCallback {
 public:
  explicit OneShotCallback(CefRefPtr<Callback> callback) : callback_(std::move(callback)) {}

  // The callback the first time, then nullptr. Completions may run off the UI thread, so this locks.
  CefRefPtr<Callback> Take() {
    std::lock_guard<std::mutex> lock(mu_);
    return std::move(callback_);
  }

  bool Answered() {
    std::lock_guard<std::mutex> lock(mu_);
    return !callback_;
  }

 private:
  std::mutex mu_;
  CefRefPtr<Callback> callback_;
};

// One client serves every browser. It keeps the open browsers so that terminate: can close them and the message
// loop can quit after the last one is gone. Every member is touched only on the UI thread, which is the main thread.
class AWClient : public CefClient,
                 public CefDialogHandler,
                 public CefDisplayHandler,
                 public CefDownloadHandler,
                 public CefFindHandler,
                 public CefFocusHandler,
                 public CefInputHandler,
                 public CefJSDialogHandler,
                 public CefLifeSpanHandler,
                 public CefLoadHandler,
                 public CefRequestHandler {
 public:
  static CefRefPtr<AWClient> Shared();
  // Drops every browser and view reference and the shared client. Call it right before CefShutdown, so no CEF
  // reference is released after CEF is gone.
  static void Shutdown();

  // Asks every browser to close. The message loop quits in OnBeforeClose of the last one.
  void CloseAllBrowsers();

  // Holds a view whose browser CreateBrowser has posted, until OnAfterCreated. Swift may drop the view first (an
  // unload right after a load); CEF still needs it to host the browser and close it.
  void TrackPendingView(AWBrowserView* view);
  void UntrackPendingView(AWBrowserView* view);

  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefInputHandler> GetInputHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  // CefDialogHandler
  bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                    FileDialogMode mode,
                    const CefString& title,
                    const CefString& default_file_path,
                    const std::vector<CefString>& accept_filters,
                    const std::vector<CefString>& accept_extensions,
                    const std::vector<CefString>& accept_descriptions,
                    CefRefPtr<CefFileDialogCallback> callback) override;

  // CefDisplayHandler
  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) override;
  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override;

  // CefDownloadHandler
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> download_item,
                        const CefString& suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override;
  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override;

  // CefFindHandler
  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int identifier,
                    int count,
                    const CefRect& selectionRect,
                    int activeMatchOrdinal,
                    bool finalUpdate) override;

  // CefFocusHandler
  bool OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) override;

  // CefInputHandler
  bool OnKeyboardEvent(CefRefPtr<CefBrowser> browser,
                       const CefKeyboardInputEvent& event,
                       const CefInputEventContext& context) override;

  // CefJSDialogHandler
  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString& origin_url,
                  JSDialogType dialog_type,
                  const CefString& message_text,
                  const CefString& default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override;
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override;
  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override;

  // CefLifeSpanHandler
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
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
                     bool* no_javascript_access) override;
  void OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) override;
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
  bool DoClose(CefRefPtr<CefBrowser> browser) override;
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

  // CefLoadHandler
  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override;
  void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) override;
  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override;
  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override;

  // CefRequestHandler
  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          bool isProxy,
                          const CefString& host,
                          int port,
                          const CefString& realm,
                          const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override;

 private:
  struct PendingJSDialog {
    PendingJSDialog(CefRefPtr<CefJSDialogCallback> callback, bool cancel_accept)
        : callback(std::move(callback)), cancel_accept(cancel_accept) {}
    OneShotCallback<CefJSDialogCallback> callback;
    // What a dialog cancelled by a reset or a close answers: true lets a beforeunload close proceed.
    const bool cancel_accept;
  };

  AWBrowserView* LookupView(int browser_id);
  bool DispatchJSDialog(CefRefPtr<CefBrowser> browser,
                        AWJSDialogType type,
                        NSString* origin_url,
                        NSString* message,
                        NSString* default_prompt,
                        CefRefPtr<CefJSDialogCallback> callback,
                        bool cancel_accept);
  void CancelPendingJSDialogs(int browser_id);

  std::list<CefRefPtr<CefBrowser>> browsers_;
  bool closing_ = false;

  // Strong: a view lives until CEF's OnBeforeClose for its browser, whatever Swift drops before then.
  std::unordered_map<int, AWBrowserView*> views_;
  std::vector<AWBrowserView*> pending_views_;
  // Popup host views by (opener browser id, popup id), until OnAfterCreated or OnBeforePopupAborted.
  std::map<std::pair<int, int>, AWBrowserView*> pending_popups_;

  std::unordered_map<int, std::vector<std::shared_ptr<PendingJSDialog>>> pending_js_dialogs_;

  IMPLEMENT_REFCOUNTING(AWClient);
};
