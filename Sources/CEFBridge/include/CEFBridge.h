// Pure Objective-C so Swift can import it. The CEF C++ types stay in the .mm files.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@class AWBrowserView;

typedef NS_ENUM(NSInteger, AWJSDialogType) {
  AWJSDialogTypeAlert = 0,
  AWJSDialogTypeConfirm = 1,
  AWJSDialogTypePrompt = 2,
  AWJSDialogTypeBeforeUnload = 3,
};

typedef void (^AWJSDialogCompletion)(BOOL accept, NSString *_Nullable promptInput);
typedef void (^AWFileDialogCompletion)(NSArray<NSString *> *_Nullable filePaths);
typedef void (^AWAuthCompletion)(NSString *_Nullable username, NSString *_Nullable password);

// CEF requires the shared NSApplication to implement CefAppProtocol. Create it with AWApplication.shared before
// any other AppKit call.
@interface AWApplication : NSApplication
@end

@interface AWCEFRuntime : NSObject

// Loads the CEF framework and initializes CEF. Returns NO if either step fails.
// Pass remoteDebuggingPort 0 to keep raw CDP disabled. A port above 0 listens on 127.0.0.1 only.
// unpackedExtensionPath: comma-separated unpacked extension directories that Chrome loads at startup, or nil.
+ (BOOL)startWithRootCachePath:(NSString *)path
           remoteDebuggingPort:(int)port
         unpackedExtensionPath:(nullable NSString *)extensionPath
    NS_SWIFT_NAME(start(rootCachePath:remoteDebuggingPort:unpackedExtensionPath:));

// Runs until shutdown closes all browsers.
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

@property(nonatomic, readonly) BOOL isPersistent;
@property(nonatomic, readonly, nullable, copy) NSString *cachePath;
@property(nonatomic, readonly, nullable, copy) NSString *currentProxyServer;

// server: a proxy URL such as http://127.0.0.1:8080, socks5://127.0.0.1:1080 or socks5h://127.0.0.1:1080; nil means
// direct. Returns NO with a message when the URL is not a proxy URL or CEF refuses the preference.
- (BOOL)setProxyServer:(nullable NSString *)server error:(NSString *_Nullable *_Nullable)error;

@end

// All delegate callbacks are invoked on the main (UI) thread.
@protocol AWBrowserViewDelegate <NSObject>
@optional

// Lifecycle
- (void)browserViewDidAttach:(AWBrowserView *)view;
- (void)browserViewWillClose:(AWBrowserView *)view;

// Popups: return a freshly allocated popup view (initForPopupWithFrame:) to host the popup, or nil to cancel it.
- (nullable AWBrowserView *)browserView:(AWBrowserView *)view
                  createPopupViewForURL:(NSString *)targetURL
                            userGesture:(BOOL)userGesture;

// Load events (main frame only, except loadingStateDidChange)
- (void)browserView:(AWBrowserView *)view didStartLoadingURL:(NSString *)url;
- (void)browserView:(AWBrowserView *)view didFinishLoadingURL:(NSString *)url httpStatusCode:(NSInteger)statusCode;
- (void)browserView:(AWBrowserView *)view
    didFailLoadingURL:(NSString *)url
            errorCode:(NSInteger)errorCode
            errorText:(NSString *)errorText;
- (void)browserView:(AWBrowserView *)view
    loadingStateDidChange:(BOOL)isLoading
                canGoBack:(BOOL)canGoBack
             canGoForward:(BOOL)canGoForward;

// Display & console
- (void)browserView:(AWBrowserView *)view didChangeTitle:(NSString *)title;
- (void)browserView:(AWBrowserView *)view didChangeURL:(NSString *)url;
- (void)browserView:(AWBrowserView *)view
    didLogConsoleMessage:(NSString *)message
                   level:(NSInteger)level
                  source:(NSString *)source
                    line:(NSInteger)line;

// JS dialogs: return YES if the delegate will invoke completion; return NO for safe non-activating auto-dismiss.
- (BOOL)browserView:(AWBrowserView *)view
    handleJSDialogOfType:(AWJSDialogType)type
               originURL:(NSString *)originURL
                 message:(NSString *)message
           defaultPrompt:(NSString *)defaultPrompt
              completion:(AWJSDialogCompletion)completion;

// File dialogs: return YES if the delegate will invoke completion; return NO to cancel.
- (BOOL)browserView:(AWBrowserView *)view
    handleFileDialogMode:(NSInteger)mode
                   title:(NSString *)title
           acceptFilters:(NSArray<NSString *> *)filters
              completion:(AWFileDialogCompletion)completion;

// Downloads: return a full destination file path to accept without a Save panel, or nil/empty to cancel.
- (nullable NSString *)browserView:(AWBrowserView *)view
        destinationPathForDownloadID:(uint32_t)downloadID
                                 url:(NSString *)url
                       suggestedName:(NSString *)suggestedName
                            mimeType:(NSString *)mimeType
                          totalBytes:(int64_t)totalBytes;
- (void)browserView:(AWBrowserView *)view
    downloadDidUpdate:(uint32_t)downloadID
             fullPath:(NSString *)fullPath
        receivedBytes:(int64_t)receivedBytes
           totalBytes:(int64_t)totalBytes
           isComplete:(BOOL)isComplete
           isCanceled:(BOOL)isCanceled;

// HTTP/proxy authentication: return YES if the delegate will invoke completion; return NO to cancel.
- (BOOL)browserView:(AWBrowserView *)view
    handleAuthForHost:(NSString *)host
                 port:(NSInteger)port
                realm:(NSString *)realm
               scheme:(NSString *)scheme
              isProxy:(BOOL)isProxy
           completion:(AWAuthCompletion)completion;

// DevTools events
- (void)browserView:(AWBrowserView *)view
    didReceiveDevToolsEvent:(NSString *)method
                 paramsJSON:(NSString *)paramsJSON;
- (void)browserViewDidDetachDevTools:(AWBrowserView *)view;

// Find in page
- (void)browserView:(AWBrowserView *)view
    didUpdateFindCount:(NSInteger)count
    activeMatchOrdinal:(NSInteger)activeMatchOrdinal
           finalUpdate:(BOOL)finalUpdate;

@end

// A view that holds one browser, which fills it and follows its size.
@interface AWBrowserView : NSView

// profile nil means CEF's global context. The view starts inactive: it hides as soon as CEF creates its browser.
- (instancetype)initWithFrame:(NSRect)frame url:(NSString *)url profile:(nullable AWProfile *)profile;
// Creates an empty host view for CEF's OnBeforePopup to attach a popup browser into without calling CreateBrowser.
- (instancetype)initForPopupWithFrame:(NSRect)frame;

- (instancetype)initWithFrame:(NSRect)frame NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property(nonatomic, weak, nullable) id<AWBrowserViewDelegate> delegate;

// Shows or hides the view. Chromium follows the view, so a hidden page reports document.visibilityState 'hidden'.
// It never changes the key window, the first responder or the active app.
@property(nonatomic, getter=isActive) BOOL active;

@property(nonatomic, readonly) NSInteger browserIdentifier;
@property(nonatomic, readonly) BOOL isAttached;
@property(nonatomic, readonly) BOOL isClosed;
@property(nonatomic, readonly, copy) NSString *currentURL;
@property(nonatomic, readonly, copy) NSString *title;
@property(nonatomic, readonly) BOOL canGoBack;
@property(nonatomic, readonly) BOOL canGoForward;
@property(nonatomic, readonly) BOOL isLoading;

// Navigation
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reloadIgnoringCache:(BOOL)ignoreCache;
- (void)stopLoad;

// Find in page
- (void)findText:(NSString *)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext;
- (void)stopFindingClearSelection:(BOOL)clearSelection;

// Zoom and audio
@property(nonatomic) double zoomLevel;
@property(nonatomic, getter=isAudioMuted) BOOL audioMuted;

// Closes only this browser without quitting the message loop.
- (void)closeBrowserForce:(BOOL)force;

// Registers the in-process DevTools message observer early so CDP events are delivered before the first method call.
- (void)ensureDevToolsObserver;

// Sends one DevTools protocol method through CEF's in-process DevTools agent without opening a remote port.
// completion runs on the UI thread with ok and the compact UTF-8 JSON result (or error object).
- (void)executeDevToolsMethod:(NSString *)method
                   paramsJSON:(nullable NSString *)json
                   completion:(void (^)(BOOL ok, NSString *resultJSON))completion;

@end

NS_ASSUME_NONNULL_END
