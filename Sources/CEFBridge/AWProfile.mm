#import "AWBridgePrivate.h"

#include <cstdio>
#include <optional>
#include <string>

#include "include/cef_request_context_handler.h"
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

// CEF initializes every new context (on disk or in memory) after CreateContext returns, and SetPreference fails
// until then. A proxy set before then waits here and is applied before the context loads anything.
class ProfileHandler : public CefRequestContextHandler {
 public:
  void OnRequestContextInitialized(CefRefPtr<CefRequestContext> context) override {
    initialized = true;
    if (pending) {
      std::string error;
      if (!ApplyProxy(context, *pending, error)) {
        std::fprintf(stderr, "autoweb: proxy-error %s\n", error.c_str());
      }
      pending.reset();
    }
  }

  bool initialized = false;
  std::optional<ProxyServer> pending;

 private:
  IMPLEMENT_REFCOUNTING(ProfileHandler);
};

// Returns the server in the form Chrome's proxy rules take (scheme://host:port), or nullopt with an error.
ProxyServer NormalizedProxyServer(NSString* server, NSString** error) {
  NSURLComponents* url = [NSURLComponents componentsWithString:server];
  NSString* scheme = url.scheme.lowercaseString;
  // Chrome's socks5:// already resolves hostnames through the proxy, so normalize socks5h:// to socks5://.
  if ([scheme isEqualToString:@"socks5h"]) {
    scheme = @"socks5";
  }
  NSSet* schemes = [NSSet setWithArray:@[ @"http", @"https", @"socks4", @"socks5" ]];
  if (!url || ![schemes containsObject:scheme ?: @""] || url.host.length == 0 || !url.port) {
    *error = @"the proxy must look like http://host:port, https://host:port, socks4://host:port, socks5://host:port "
             @"or socks5h://host:port";
    return std::nullopt;
  }
  if (url.user || url.password || !(url.path.length == 0 || [url.path isEqualToString:@"/"]) || url.query ||
      url.fragment) {
    *error = @"a proxy is only scheme://host:port, with no credentials, path or query";
    return std::nullopt;
  }
  NSString* host = [url.host containsString:@":"] ? [NSString stringWithFormat:@"[%@]", url.host] : url.host;
  return std::string([NSString stringWithFormat:@"%@://%@:%@", scheme, host, url.port].UTF8String);
}

}  // namespace

@implementation AWProfile {
  CefRefPtr<CefRequestContext> _context;
  CefRefPtr<ProfileHandler> _handler;
  NSString* _cachePath;
  NSString* _currentProxyServer;
}

- (instancetype)initWithCachePath:(NSString*)cachePath {
  self = [super init];
  if (self) {
    _cachePath = [cachePath copy];
    CefRequestContextSettings settings;
    if (_cachePath) {
      CefString(&settings.cache_path) = _cachePath.UTF8String;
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

- (BOOL)isPersistent {
  return _cachePath != nil;
}

- (NSString*)cachePath {
  return _cachePath;
}

- (NSString*)currentProxyServer {
  return _currentProxyServer;
}

- (CefRefPtr<CefRequestContext>)context {
  return _context;
}

- (BOOL)setProxyServer:(NSString*)server error:(NSString**)error {
  NSString* message = nil;
  ProxyServer normalized;
  if (server) {
    normalized = NormalizedProxyServer(server, &message);
    if (!normalized) {
      if (error) *error = message;
      return NO;
    }
  }
  if (!_handler->initialized) {
    std::fprintf(stderr, "autoweb: proxy waits for the request context to initialize\n");
    _handler->pending = normalized;
    _currentProxyServer = normalized ? @(normalized->c_str()) : nil;
    return YES;
  }
  std::string applyError;
  if (!ApplyProxy(_context, normalized, applyError)) {
    if (error) *error = @(applyError.c_str());
    return NO;
  }
  _currentProxyServer = normalized ? @(normalized->c_str()) : nil;
  return YES;
}

@end
