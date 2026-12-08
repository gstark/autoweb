#import "CEFBridge.h"

#include "AWClient.h"

#include "include/cef_application_mac.h"

@interface AWApplication () <CefAppProtocol> {
  BOOL _handlingSendEvent;
}
@end

@implementation AWApplication

- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}

// Chromium checks this flag to tell events that AppKit dispatches from events that it posts itself.
- (void)sendEvent:(NSEvent *)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}

// AppKit's terminate: exits the process at once, before CEF can close its browsers and shut down. Closing the
// browsers instead lets the message loop return to main, which calls CefShutdown.
- (void)terminate:(id)sender {
  AWClient::Shared()->CloseAllBrowsers();
}

@end
