#pragma once

#include <list>

#include "include/cef_client.h"

// One client serves every browser. It keeps the open browsers so that terminate: can close them and the message
// loop can quit after the last one is gone.
class AWClient : public CefClient, public CefLifeSpanHandler, public CefLoadHandler {
 public:
  static CefRefPtr<AWClient> Shared();

  // Asks every browser to close. The message loop quits in OnBeforeClose of the last one.
  void CloseAllBrowsers();

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override;
  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override;

 private:
  std::list<CefRefPtr<CefBrowser>> browsers_;
  bool closing_ = false;

  IMPLEMENT_REFCOUNTING(AWClient);
};
