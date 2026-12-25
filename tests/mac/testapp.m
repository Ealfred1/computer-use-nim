// A small window that records what really reached it, one JSON object per line.
// Mac counterpart of ../linux/testapp.py. Build: see run.sh.
#import <Cocoa/Cocoa.h>

static FILE *gLog;
static NSString *gSay;  // instruction for the person, read from "<log>.say"

static void rec(NSDictionary *e) {
  NSData *d = [NSJSONSerialization dataWithJSONObject:e options:0 error:nil];
  fprintf(gLog, "%.*s\n", (int)d.length, (const char *)d.bytes);
  fflush(gLog);
}

@interface Pad : NSView
@end
@implementation Pad
- (void)drawRect:(NSRect)r {
  [NSColor.blueColor setFill];
  NSRectFill(self.bounds);
  [[NSColor colorWithSRGBRed:1 green:0 blue:0 alpha:1] setFill];
  NSRectFill(NSMakeRect(40, 40, 60, 60));
  [gSay drawInRect:NSInsetRect(self.bounds, 16, 16) withAttributes:@{
    NSFontAttributeName : [NSFont systemFontOfSize:22], NSForegroundColorAttributeName : NSColor.whiteColor}];
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
// Screen position with the origin at the top left of the main display, as the server uses.
- (void)pointer:(NSString *)kind event:(NSEvent *)e button:(int)button {
  NSPoint p = [self.window convertPointToScreen:e.locationInWindow];
  double h = NSScreen.screens.firstObject.frame.size.height;
  rec(@{@"e" : kind, @"x" : @(llround(p.x)), @"y" : @(llround(h - p.y)), @"button" : @(button),
        @"clicks" : @([kind isEqual:@"motion"] ? 1 : e.clickCount)});
}
- (void)mouseDown:(NSEvent *)e { [self pointer:@"down" event:e button:1]; }
- (void)mouseUp:(NSEvent *)e { [self pointer:@"up" event:e button:1]; }
- (void)mouseDragged:(NSEvent *)e { [self pointer:@"motion" event:e button:0]; }
- (void)rightMouseDown:(NSEvent *)e { [self pointer:@"down" event:e button:3]; }
- (void)scrollWheel:(NSEvent *)e {
  if (e.scrollingDeltaY != 0) rec(@{@"e" : @"scroll", @"dir" : e.scrollingDeltaY > 0 ? @"up" : @"down"});
}
@end

@interface App : NSObject <NSApplicationDelegate, NSTextFieldDelegate, NSWindowDelegate>
@end
@implementation App
- (void)controlTextDidChange:(NSNotification *)n {
  rec(@{@"e" : @"text", @"v" : [(NSTextField *)n.object stringValue]});
}
- (void)press:(id)s { rec(@{@"e" : @"pressed"}); }
- (void)agree:(NSButton *)b { rec(@{@"e" : @"toggled", @"v" : b.state == NSControlStateValueOn ? @YES : @NO}); }
// The second window, for controls the main one lacks.
- (void)picked:(NSPopUpButton *)b { rec(@{@"e" : @"picked", @"v" : b.titleOfSelectedItem}); }
- (void)size:(NSButton *)b { rec(@{@"e" : @"size", @"v" : b.title}); }
- (void)ask:(NSButton *)b {
  NSAlert *a = [NSAlert new];
  a.messageText = @"CUTEST question";
  [a addButtonWithTitle:@"Keep"];
  [a addButtonWithTitle:@"Discard"];
  [a beginSheetModalForWindow:b.window completionHandler:^(NSModalResponse r) {
    rec(@{@"e" : @"answered", @"v" : r == NSAlertFirstButtonReturn ? @"Keep" : @"Discard"});
  }];
}
- (void)scrolled:(NSNotification *)n {
  rec(@{@"e" : @"scrolledTo", @"v" : @([(NSClipView *)n.object bounds].origin.y)});
}
- (void)openExtra {
  NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(700, 200, 420, 360)
      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
  w.title = @"CU Extra";
  w.releasedWhenClosed = NO;
  NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, 312, 200, 28) pullsDown:NO];
  [pop addItemsWithTitles:@[ @"Red", @"Green", @"Blue" ]];
  pop.accessibilityLabel = @"Colour";
  pop.target = self;
  pop.action = @selector(picked:);
  NSButton *small = [NSButton radioButtonWithTitle:@"Small" target:self action:@selector(size:)];
  small.frame = NSMakeRect(12, 276, 90, 24);
  small.state = NSControlStateValueOn;
  NSButton *large = [NSButton radioButtonWithTitle:@"Large" target:self action:@selector(size:)];
  large.frame = NSMakeRect(110, 276, 90, 24);
  NSButton *ask = [NSButton buttonWithTitle:@"Ask me" target:self action:@selector(ask:)];
  ask.frame = NSMakeRect(12, 236, 120, 30);
  NSScrollView *scroll = [NSTextView scrollableTextView];
  scroll.frame = NSMakeRect(12, 12, 396, 210);
  NSTextView *text = scroll.documentView;
  NSMutableString *lines = [NSMutableString string];
  for (int i = 1; i <= 80; i++) [lines appendFormat:@"line %d\n", i];
  text.string = lines;
  text.accessibilityLabel = @"Long text";
  scroll.contentView.postsBoundsChangedNotifications = YES;
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scrolled:)
      name:NSViewBoundsDidChangeNotification object:scroll.contentView];
  for (NSView *v in @[ pop, small, large, ask, scroll ]) [w.contentView addSubview:v];
  [w makeKeyAndOrderFront:nil];
}
- (void)windowWillClose:(NSNotification *)n {
  rec(@{@"e" : @"closed"});
  [NSApp terminate:nil];
}
@end

int main(int argc, char **argv) {
  @autoreleasepool {
    gLog = fopen(argc > 1 ? argv[1] : "/tmp/cu-app.log", "a");
    if (!gLog) return 1;
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
    App *app = [App new];
    NSApp.delegate = app;

    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [bar addItemWithTitle:@"" action:nil keyEquivalent:@""];
    appItem.submenu = [NSMenu new];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select all" action:@selector(selectAll:) keyEquivalent:@"a"];
    [bar addItemWithTitle:@"Edit" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = bar;

    NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 520, 420)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    win.title = @"CU Test App";
    win.releasedWhenClosed = NO;
    win.delegate = app;
    NSView *c = win.contentView;

    NSTextField *entry = [[NSTextField alloc] initWithFrame:NSMakeRect(12, 384, 496, 24)];
    entry.delegate = app;
    entry.accessibilityLabel = @"Message";
    NSSecureTextField *secret = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(12, 352, 496, 24)];
    secret.stringValue = @"hunter2-secret";
    secret.accessibilityLabel = @"Secret";
    NSButton *button = [NSButton buttonWithTitle:@"Press me" target:app action:@selector(press:)];
    button.frame = NSMakeRect(12, 312, 496, 30);
    NSButton *check = [NSButton checkboxWithTitle:@"Agree" target:app action:@selector(agree:)];
    check.frame = NSMakeRect(12, 280, 200, 24);
    Pad *pad = [[Pad alloc] initWithFrame:NSMakeRect(12, 12, 496, 256)];
    for (NSView *v in @[ entry, secret, button, check, pad ]) {
      v.autoresizingMask = NSViewMinYMargin;
      [c addSubview:v];
    }
    NSString *sayPath = [@(argc > 1 ? argv[1] : "/tmp/cu-app.log") stringByAppendingString:@".say"];
    [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *t) {
      NSString *now = [NSString stringWithContentsOfFile:sayPath encoding:NSUTF8StringEncoding error:nil];
      if (now != gSay && ![now isEqualToString:gSay]) {
        gSay = now;
        pad.needsDisplay = YES;
      }
    }];
    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (argc > 2 && strcmp(argv[2], "extra") == 0) [app openExtra];
    rec(@{@"e" : @"ready"});
    [NSApp run];
  }
}
