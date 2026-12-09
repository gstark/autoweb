#import "CEFBridge.h"

#include <crt_externs.h>

#include <string>

#include "AWClient.h"

#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

// The framework must stay loaded until after CefShutdown.
static CefScopedLibraryLoader* libraryLoader;

namespace {

class AWApp : public CefApp {
 public:
  AWApp(std::string extension_path, bool remote_debugging)
      : extension_path_(std::move(extension_path)), remote_debugging_(remote_debugging) {}

  void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override {
    // Chrome style reads "Chromium Safe Storage" from the login keychain to encrypt cookies. That item belongs to
    // other Chromium apps, so macOS shows a SecurityAgent access dialog and the first load waits on it. The mock
    // keychain keeps CEF out of the login keychain. An empty process_type is the browser process.
    if (process_type.empty()) {
      command_line->AppendSwitch("use-mock-keychain");
      DisableFeature(command_line, "HttpsFirstBalancedModeAutoEnable");
      // Chrome's autoplay policy is one switch for the whole browser, but `autoplay` is a per-workspace setting.
      // The browser allows every page to play, and a document script blocks play() in workspaces with autoplay off.
      command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
      // Chrome binds its debugging server to 127.0.0.1 already; this keeps it there if that default ever changes.
      if (remote_debugging_) {
        command_line->AppendSwitchWithValue("remote-debugging-address", "127.0.0.1");
      }
      if (!extension_path_.empty()) {
        command_line->AppendSwitchWithValue("load-extension", extension_path_);
      }
    }
  }

 private:
  // Chrome turns on balanced HTTPS-First Mode by itself. That mode loads an http:// URL as https:// and is meant to
  // fall back to http:// when https fails, but in an Alloy-style browser the fallback never comes: the load fails
  // with ERR_BLOCKED_BY_CLIENT, so an HTTP-only site never opens and an http:// load through a proxy becomes a
  // CONNECT. Without the mode, http:// loads as asked; HSTS still upgrades the sites that require https. Setting
  // https_upgrades.policy.upgrades_enabled or https_first_mode_incognito_enabled to false does not stop it.
  static void DisableFeature(CefRefPtr<CefCommandLine> command_line, const std::string& feature) {
    std::string features = command_line->GetSwitchValue("disable-features");
    command_line->AppendSwitchWithValue("disable-features", features.empty() ? feature : features + "," + feature);
  }

  const std::string extension_path_;
  const bool remote_debugging_;

  IMPLEMENT_REFCOUNTING(AWApp);
};

}  // namespace

@implementation AWCEFRuntime

+ (BOOL)startWithRootCachePath:(NSString *)path
           remoteDebuggingPort:(int)port
         unpackedExtensionPath:(NSString *)extensionPath {
  libraryLoader = new CefScopedLibraryLoader();
  if (!libraryLoader->LoadInMain()) {
    delete libraryLoader;
    libraryLoader = nullptr;
    return NO;
  }
  // Swift owns main, so the process argv comes from the C runtime.
  CefMainArgs mainArgs(*_NSGetArgc(), *_NSGetArgv());

  CefSettings settings;
  CefString(&settings.root_cache_path) = path.UTF8String;
  CefString(&settings.log_file) = [path stringByAppendingPathComponent:@"cef.log"].UTF8String;
  settings.log_severity = LOGSEVERITY_WARNING;
  if (port > 0) {
    settings.remote_debugging_port = port;
  }
  CefRefPtr<CefApp> app =
      new AWApp(extensionPath ? std::string(extensionPath.UTF8String) : std::string(), port > 0);
  if (!CefInitialize(mainArgs, settings, app, nullptr)) {
    delete libraryLoader;
    libraryLoader = nullptr;
    return NO;
  }
  return YES;
}

+ (void)runMessageLoop {
  CefRunMessageLoop();
}

+ (void)shutdown {
  // The client's browser and view references must go while CEF is still up.
  AWClient::Shutdown();
  CefShutdown();
  delete libraryLoader;
  libraryLoader = nullptr;
}

@end
