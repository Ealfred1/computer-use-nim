// Menu bar app around the server. It starts the server on 127.0.0.1 only, so the macOS
// permissions belong to this app, and any MCP client on this Mac can connect to it.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Security/Security.h>

static NSString *const URL = @"http://127.0.0.1:8765/mcp";

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property NSStatusItem *item;
@property NSTask *server;
@property NSString *token;
@property int restarts;
@end

@implementation App

- (NSString *)loadToken {
  NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/computer-use-nim"];
  NSString *path = [dir stringByAppendingPathComponent:@"token"];
  NSString *saved = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
  if (saved.length >= 32) return saved;
  uint8_t bytes[32];
  if (SecRandomCopyBytes(kSecRandomDefault, sizeof bytes, bytes) != errSecSuccess) abort();
  NSMutableString *token = [NSMutableString string];
  for (int i = 0; i < 32; i++) [token appendFormat:@"%02x", bytes[i]];
  NSFileManager *files = NSFileManager.defaultManager;
  [files createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions : @0700} error:nil];
  [files createFileAtPath:path contents:[token dataUsingEncoding:NSUTF8StringEncoding]
               attributes:@{NSFilePosixPermissions : @0600}];
  return token;
}

- (NSString *)logPath {
  return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/ComputerUse.log"];
}

- (void)startServer {
  if (self.restarts == 0)  // keep what a crashed server said
    [NSFileManager.defaultManager createFileAtPath:[self logPath] contents:nil attributes:@{NSFilePosixPermissions : @0600}];
  NSTask *task = [NSTask new];
  task.executableURL = [NSBundle.mainBundle URLForAuxiliaryExecutable:@"computer_use_mcp"];
  task.arguments = @[ @"--transport", @"http", @"--host", @"127.0.0.1", @"--port", @"8765",
                      @"--token-env", @"CU_APP_TOKEN", @"--shot-mode", @"auto", @"--default-privacy" ];
  NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
  env[@"CU_APP_TOKEN"] = self.token;  // not on the command line, where others could read it
  task.environment = env;
  task.currentDirectoryURL = [NSURL fileURLWithPath:NSHomeDirectory()];
  NSFileHandle *log = [NSFileHandle fileHandleForWritingAtPath:[self logPath]];
  [log seekToEndOfFile];
  task.standardOutput = log;
  task.standardError = log;
  // If the server dies on its own, start it again rather than leaving every client cut off.
  __weak typeof(self) app = self;
  task.terminationHandler = ^(NSTask *ended) {
    if (ended.terminationReason == NSTaskTerminationReasonExit && ended.terminationStatus == 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      typeof(self) alive = app;
      if (alive && alive.server == ended && alive.restarts++ < 5) [alive startServer];
    });
  };
  NSError *error = nil;
  if (![task launchAndReturnError:&error]) NSLog(@"server did not start: %@", error);
  self.server = task;
}

- (void)add:(NSMenu *)menu title:(NSString *)title action:(SEL)action value:(id)value {
  NSMenuItem *entry = [menu addItemWithTitle:title action:action keyEquivalent:@""];
  entry.target = self;
  entry.representedObject = value;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
  [menu removeAllItems];
  [self add:menu title:self.server.isRunning ? @"Running, on this Mac only" : @"Stopped (see the log)" action:nil value:nil];
  [menu addItem:NSMenuItem.separatorItem];
  NSArray *permissions = @[
    @[ @"Screen recording", @(CGPreflightScreenCaptureAccess()), @"Privacy_ScreenCapture" ],
    @[ @"Accessibility", @(AXIsProcessTrusted()), @"Privacy_Accessibility" ],
    @[ @"Input monitoring", @(CGPreflightListenEventAccess()), @"Privacy_ListenEvent" ]
  ];
  for (NSArray *p in permissions)
    [self add:menu title:[NSString stringWithFormat:@"%@: %@", p[0], [p[1] boolValue] ? @"allowed" : @"allow…"]
       action:@selector(openSettings:) value:p[2]];
  [self add:menu title:@"Restart after allowing" action:@selector(restart:) value:nil];
  [menu addItem:NSMenuItem.separatorItem];
  [self add:menu title:@"Copy Claude Code setup command" action:@selector(copyText:)
      value:[NSString stringWithFormat:@"claude mcp add --scope user --transport http mac-control %@ --header \"Authorization: Bearer %@\"",
                                       URL, self.token]];
  [self add:menu title:@"Copy settings for other AI apps" action:@selector(copyText:)
      value:[NSString stringWithFormat:@"{\n  \"mcpServers\": {\n    \"mac-control\": {\n      \"url\": \"%@\",\n      \"headers\": { \"Authorization\": \"Bearer %@\" }\n    }\n  }\n}", URL, self.token]];
  [self add:menu title:@"Show log" action:@selector(showLog:) value:nil];
  [menu addItem:NSMenuItem.separatorItem];
  [self add:menu title:@"Stop the agent: Ctrl Option Shift Esc, or shake the mouse" action:nil value:nil];
  [self add:menu title:@"Allow it again: Ctrl Option Shift R" action:nil value:nil];
  [menu addItem:NSMenuItem.separatorItem];
  [self add:menu title:@"Quit" action:@selector(quit:) value:nil];
}

- (void)openSettings:(NSMenuItem *)sender {
  NSString *pane = sender.representedObject;
  if ([pane isEqual:@"Privacy_ScreenCapture"]) CGRequestScreenCaptureAccess();
  [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:
      [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane]]];
}

- (void)copyText:(NSMenuItem *)sender {
  [NSPasteboard.generalPasteboard clearContents];
  [NSPasteboard.generalPasteboard setString:sender.representedObject forType:NSPasteboardTypeString];
}

- (void)showLog:(id)sender {
  [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[self logPath]]];
}

- (void)restart:(id)sender {
  NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
  config.createsNewApplicationInstance = YES;
  [self stopServer];
  [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:config
      completionHandler:^(NSRunningApplication *app, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
      }];
}

- (void)stopServer {
  if (self.server.isRunning) {
    self.server.terminationHandler = nil;  // stopped on purpose
    [self.server terminate];
    [self.server waitUntilExit];
  }
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }

- (void)applicationDidFinishLaunching:(NSNotification *)note {
  self.token = [self loadToken];
  self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
  self.item.button.image = [NSImage imageWithSystemSymbolName:@"cursorarrow.rays" accessibilityDescription:@"Computer Use"];
  NSMenu *menu = [NSMenu new];
  menu.delegate = self;
  self.item.menu = menu;
  [self startServer];
}

// Opening the app again shows its menu.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
  [self.item.button performClick:nil];
  return NO;
}

- (void)applicationWillTerminate:(NSNotification *)note { [self stopServer]; }

@end

int main(void) {
  @autoreleasepool {
    NSApplication *app = NSApplication.sharedApplication;
    App *delegate = [App new];
    app.delegate = delegate;
    signal(SIGTERM, SIG_IGN);  // quit properly, so the server is not left running
    dispatch_source_t term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(term, ^{ [NSApp terminate:nil]; });
    dispatch_resume(term);
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [app run];
  }
  return 0;
}
