#import "CEFBridge.h"

#include <crt_externs.h>

#include "AWClient.h"

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/wrapper/cef_library_loader.h"

// The framework must stay loaded until after CefShutdown.
static CefScopedLibraryLoader* libraryLoader;

namespace {

class AWApp : public CefApp {
 public:
  void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override {
    // Chrome style reads "Chromium Safe Storage" from the login keychain to encrypt cookies. That item belongs to
    // other Chromium apps, so macOS shows a SecurityAgent access dialog and the first load waits on it. The mock
    // keychain keeps CEF out of the login keychain. An empty process_type is the browser process.
    if (process_type.empty()) {
      command_line->AppendSwitch("use-mock-keychain");
    }
  }

 private:
  IMPLEMENT_REFCOUNTING(AWApp);
};

}  // namespace

@implementation AWCEFRuntime

+ (BOOL)startWithRootCachePath:(NSString *)path remoteDebuggingPort:(int)port {
  libraryLoader = new CefScopedLibraryLoader();
  if (!libraryLoader->LoadInMain()) {
    return NO;
  }
  // Swift owns main, so the process argv comes from the C runtime.
  CefMainArgs mainArgs(*_NSGetArgc(), *_NSGetArgv());

  CefSettings settings;
  // Spike only: the sandbox needs the helpers to link cef_sandbox and run CefScopedSandboxContext first.
  settings.no_sandbox = true;
  CefString(&settings.root_cache_path) = path.UTF8String;
  CefString(&settings.log_file) = [path stringByAppendingPathComponent:@"cef.log"].UTF8String;
  settings.log_severity = LOGSEVERITY_WARNING;
  if (port > 0) {
    settings.remote_debugging_port = port;
  }
  CefRefPtr<CefApp> app = new AWApp();
  return CefInitialize(mainArgs, settings, app, nullptr) ? YES : NO;
}

+ (void)runMessageLoop {
  CefRunMessageLoop();
}

+ (void)shutdown {
  CefShutdown();
  delete libraryLoader;
  libraryLoader = nullptr;
}

+ (void)createBrowserInView:(NSView *)parent url:(NSString *)url {
  NSSize size = parent.bounds.size;
  CefWindowInfo windowInfo;
  windowInfo.SetAsChild((__bridge CefWindowHandle)parent,
                        CefRect(0, 0, static_cast<int>(size.width), static_cast<int>(size.height)));
  // CEF 158 refuses Chrome style for a browser with a parent_view ("Chrome style is not supported for this
  // browser", browser_host_create.cc:249) and falls back to Alloy. Asking for Alloy states that and skips the error.
  windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings browserSettings;
  if (!CefBrowserHost::CreateBrowser(windowInfo, AWClient::Shared(), url.UTF8String, browserSettings, nullptr,
                                     nullptr)) {
    std::fprintf(stderr, "autoweb: CreateBrowser failed url=%s\n", url.UTF8String);
  }
}

@end
