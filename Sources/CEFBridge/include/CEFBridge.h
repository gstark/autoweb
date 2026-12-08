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
+ (BOOL)startWithRootCachePath:(NSString *)path
           remoteDebuggingPort:(int)port NS_SWIFT_NAME(start(rootCachePath:remoteDebuggingPort:));

// Runs until the last browser closes.
+ (void)runMessageLoop;

+ (void)shutdown;

// Creates a browser that fills parent and follows its size.
+ (void)createBrowserInView:(NSView *)parent url:(NSString *)url NS_SWIFT_NAME(createBrowser(in:url:));

@end

NS_ASSUME_NONNULL_END
