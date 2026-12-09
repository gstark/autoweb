// Pure Objective-C so Swift can import it. The CEF C++ types stay in the .mm files.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// CEF requires the shared NSApplication to implement CefAppProtocol. Create it with AWApplication.shared before
// any other AppKit call.
@interface AWApplication : NSApplication
@end

@interface AWCEFRuntime : NSObject

// Loads the CEF framework and initializes CEF. Returns NO if either step fails.
// Pass remoteDebuggingPort 0 to keep raw CDP disabled.
// unpackedExtensionPath: an unpacked extension directory that Chrome loads at startup, or nil. Test builds only.
+ (BOOL)startWithRootCachePath:(NSString *)path
           remoteDebuggingPort:(int)port
         unpackedExtensionPath:(nullable NSString *)extensionPath
    NS_SWIFT_NAME(start(rootCachePath:remoteDebuggingPort:unpackedExtensionPath:));

// Runs until the last browser closes.
+ (void)runMessageLoop;

+ (void)shutdown;

@end

// One CEF request context: its own cookies, storage, cache and proxy. Browsers given the same AWProfile share them.
@interface AWProfile : NSObject

// cachePath must be a direct child of the runtime's root cache path: CEF rejects a path outside it, and Chrome's
// profile manager rejects one nested deeper.
+ (instancetype)persistentProfileWithCachePath:(NSString *)cachePath NS_SWIFT_NAME(persistent(cachePath:));
// Keeps everything in memory; nothing is written under the cache path.
+ (instancetype)ephemeralProfile NS_SWIFT_NAME(ephemeral());

- (instancetype)init NS_UNAVAILABLE;

// server: a proxy URL such as http://127.0.0.1:8080 or socks5://127.0.0.1:1080; nil means direct.
// Returns NO with a message when the URL is not a proxy URL or CEF refuses the preference.
- (BOOL)setProxyServer:(nullable NSString *)server error:(NSString *_Nullable *_Nullable)error;

@end

// A view that holds one browser, which fills it and follows its size.
@interface AWBrowserView : NSView

// profile nil means CEF's global context. The view starts inactive: it hides as soon as CEF creates its browser.
- (instancetype)initWithFrame:(NSRect)frame url:(NSString *)url profile:(nullable AWProfile *)profile;

- (instancetype)initWithFrame:(NSRect)frame NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

// Shows or hides the view. Chromium follows the view, so a hidden page reports document.visibilityState 'hidden'.
// It never changes the key window, the first responder or the active app.
@property(nonatomic, getter=isActive) BOOL active;

// Sends one DevTools protocol method through CEF's in-process DevTools agent without opening a remote port.
// completion runs on the UI thread with ok and the compact UTF-8 JSON result (or error object).
- (void)executeDevToolsMethod:(NSString *)method
                   paramsJSON:(nullable NSString *)json
                   completion:(void (^)(BOOL ok, NSString *resultJSON))completion;

@end

NS_ASSUME_NONNULL_END
