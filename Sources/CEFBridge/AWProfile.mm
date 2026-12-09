#import "AWBridgePrivate.h"

#include <atomic>
#include <cstdio>
#include <optional>
#include <string>

#include "include/cef_request_context_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_values.h"

namespace {

// nullopt means direct.
using ProxyServer = std::optional<std::string>;

bool ApplyProxy(CefRefPtr<CefRequestContext> context, const ProxyServer& server, std::string& error) {
  if (!context->CanSetPreference("proxy")) {
    error = "CEF does not allow the proxy preference to change";
    return false;
  }
  CefRefPtr<CefDictionaryValue> config = CefDictionaryValue::Create();
  if (server) {
    config->SetString("mode", "fixed_servers");
    config->SetString("server", *server);
  } else {
    config->SetString("mode", "direct");
  }
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(config);
  CefString cefError;
  if (!context->SetPreference("proxy", value, cefError)) {
    error = cefError.empty() ? "CEF refused the proxy preference" : cefError.ToString();
    return false;
  }
  return true;
}

class CancelRequests : public CefResourceRequestHandler {
 public:
  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefFrame> frame,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback> callback) override {
    return RV_CANCEL;
  }

 private:
  IMPLEMENT_REFCOUNTING(CancelRequests);
};

// CEF initializes every new context (on disk or in memory) after CreateContext returns, and SetPreference fails
// until then. A proxy set before then waits here and is applied before the context loads anything.
class ProfileHandler : public CefRequestContextHandler {
 public:
  void OnRequestContextInitialized(CefRefPtr<CefRequestContext> context) override {
    initialized = true;
    if (!pending) {
      return;
    }
    std::string error;
    if (!ApplyProxy(context, *pending, error)) {
      std::fprintf(stderr, "autoweb: proxy-error %s\n", error.c_str());
      // setProxyServer already returned YES, so nobody else hears of this failure. Going direct would send the
      // profile's traffic around the proxy that was asked for; it loads nothing until a proxy is set again.
      if (*pending) {
        std::fprintf(stderr, "autoweb: the profile blocks every request until its proxy is set again\n");
        blocked = true;
      }
    }
    pending.reset();
  }

  // CEF calls this on its IO thread.
  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(CefRefPtr<CefBrowser> browser,
                                                                 CefRefPtr<CefFrame> frame,
                                                                 CefRefPtr<CefRequest> request,
                                                                 bool is_navigation,
                                                                 bool is_download,
                                                                 const CefString& request_initiator,
                                                                 bool& disable_default_handling) override {
    return blocked ? new CancelRequests() : nullptr;
  }

  bool initialized = false;
  std::optional<ProxyServer> pending;
  std::atomic<bool> blocked = false;

 private:
  IMPLEMENT_REFCOUNTING(ProfileHandler);
};

// Returns the server in the form Chrome's proxy rules take (scheme://host:port), or nullopt with a message.
ProxyServer NormalizedProxyServer(NSString* server, std::string& error) {
  NSURLComponents* url = [NSURLComponents componentsWithString:server];
  NSString* scheme = url.scheme.lowercaseString;
  // Chrome's socks5:// already resolves hostnames through the proxy, so normalize socks5h:// to socks5://.
  if ([scheme isEqualToString:@"socks5h"]) {
    scheme = @"socks5";
  }
  NSSet* schemes = [NSSet setWithArray:@[ @"http", @"https", @"socks4", @"socks5" ]];
  if (!url || ![schemes containsObject:scheme ?: @""] || url.host.length == 0 || !url.port) {
    error = "the proxy must look like http://host:port, https://host:port, socks4://host:port, socks5://host:port or "
            "socks5h://host:port";
    return std::nullopt;
  }
  if (url.user || url.password || !(url.path.length == 0 || [url.path isEqualToString:@"/"]) || url.query ||
      url.fragment) {
    error = "a proxy is only scheme://host:port, with no credentials, path or query";
    return std::nullopt;
  }
  NSString* host = [url.host containsString:@":"] ? [NSString stringWithFormat:@"[%@]", url.host] : url.host;
  return std::string([NSString stringWithFormat:@"%@://%@:%@", scheme, host, url.port].UTF8String);
}

}  // namespace

@implementation AWProfile {
  CefRefPtr<CefRequestContext> _context;
  CefRefPtr<ProfileHandler> _handler;
}

- (instancetype)initWithCachePath:(NSString*)cachePath {
  self = [super init];
  if (self) {
    CefRequestContextSettings settings;
    if (cachePath) {
      CefString(&settings.cache_path) = cachePath.UTF8String;
    }
    _handler = new ProfileHandler();
    _context = CefRequestContext::CreateContext(settings, _handler);
  }
  return self;
}

+ (instancetype)persistentProfileWithCachePath:(NSString*)cachePath {
  return [[self alloc] initWithCachePath:cachePath];
}

+ (instancetype)ephemeralProfile {
  return [[self alloc] initWithCachePath:nil];
}

- (CefRefPtr<CefRequestContext>)context {
  return _context;
}

- (BOOL)setProxyServer:(NSString*)server error:(NSString**)error {
  std::string message;
  ProxyServer normalized;
  if (server) {
    normalized = NormalizedProxyServer(server, message);
    if (!normalized) {
      if (error) *error = @(message.c_str());
      return NO;
    }
  }
  if (!_handler->initialized) {
    std::fprintf(stderr, "autoweb: proxy waits for the request context to initialize\n");
    _handler->pending = normalized;
    return YES;
  }
  if (!ApplyProxy(_context, normalized, message)) {
    if (error) *error = @(message.c_str());
    return NO;
  }
  _handler->blocked = false;
  return YES;
}

@end
