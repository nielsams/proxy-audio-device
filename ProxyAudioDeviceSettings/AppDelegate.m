#import "AppDelegate.h"
#import "AudioRecorder.h"
#import "EqualizerWindowController.h"
#import "RecordingWindowController.h"

@interface AppDelegate ()

@property (strong) IBOutlet NSWindow *window;
@property (strong) NSStatusItem *statusItem;
@property (strong) EqualizerWindowController *equalizerController;
@property (strong) RecordingWindowController *recordingController;
@property (strong) NSTextField *recordingsFolderField;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(18, 18)];
    [image lockFocus];
    [[NSColor blackColor] setFill];
    for (NSInteger bar = 0; bar < 3; ++bar) {
        NSRectFill(NSMakeRect(3 + bar * 5, 2, 2, 14));
        NSRectFill(NSMakeRect(1 + bar * 5, bar == 1 ? 5 : 10, 6, 3));
    }
    [image unlockFocus];
    [image setTemplate:YES];
    self.statusItem.button.image = image;
    self.statusItem.button.toolTip = NSLocalizedString(@"Proxy Audio Device", nil);
    self.statusItem.button.accessibilityLabel = NSLocalizedString(@"Proxy Audio Device", nil);

    NSMenu *menu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"Proxy Audio Device", nil)];
    NSMenuItem *equalizer = [menu addItemWithTitle:NSLocalizedString(@"Equalizer", nil)
                                         action:@selector(showEqualizer:) keyEquivalent:@""];
    equalizer.target = self;
    NSMenuItem *recorder = [menu addItemWithTitle:NSLocalizedString(@"Record & Transcribe", nil)
                                        action:@selector(showRecorder:) keyEquivalent:@""];
    recorder.target = self;
    NSMenuItem *settings = [menu addItemWithTitle:NSLocalizedString(@"Settings...", nil)
                                        action:@selector(showSettings:) keyEquivalent:@","];
    settings.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [menu addItemWithTitle:NSLocalizedString(@"Quit Proxy Audio Device", nil)
                                    action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    self.statusItem.menu = menu;
    [self addRecordingsFolderSetting];
    [self.window orderOut:nil];
}

// Adds a "Recordings folder" row below the routing settings defined in MainMenu.xib.
- (void)addRecordingsFolderSetting {
    NSView *content = self.window.contentView;
    if (!content)
        return;
    // The xib's controls are pinned to the top, so growing the window downward makes room.
    const CGFloat rowHeight = 40;
    NSRect frame = self.window.frame;
    frame.size.height += rowHeight;
    frame.origin.y -= rowHeight;
    [self.window setFrame:frame display:NO];

    NSTextField *label = [NSTextField labelWithString:NSLocalizedString(@"Recordings folder:", nil)];
    label.frame = NSMakeRect(18, 24, 132, 17);
    label.alignment = NSTextAlignmentRight;
    [content addSubview:label];

    NSTextField *path = [NSTextField labelWithString:@""];
    path.frame = NSMakeRect(155, 24, 240, 17);
    path.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:path];
    self.recordingsFolderField = path;

    NSButton *choose = [NSButton buttonWithTitle:NSLocalizedString(@"Choose...", nil) target:self
                                          action:@selector(chooseRecordingsFolder:)];
    choose.frame = NSMakeRect(399, 15, 100, 32);
    [content addSubview:choose];
    [self updateRecordingsFolderField];
}

- (void)updateRecordingsFolderField {
    NSURL *folder = [RecordingSettings recordingsDirectory];
    self.recordingsFolderField.stringValue = [folder.path stringByAbbreviatingWithTildeInPath];
    self.recordingsFolderField.toolTip = folder.path;
}

- (void)chooseRecordingsFolder:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.prompt = NSLocalizedString(@"Choose", nil);
    NSURL *current = [RecordingSettings recordingsDirectory];
    panel.directoryURL = [current checkResourceIsReachableAndReturnError:NULL] ? current
                                                                               : current.URLByDeletingLastPathComponent;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || !panel.URL)
            return;
        [RecordingSettings setRecordingsDirectory:panel.URL];
        [self updateRecordingsFolderField];
    }];
}

- (void)showRecorder:(id)sender {
    if (!self.recordingController)
        self.recordingController = [[RecordingWindowController alloc] init];
    [NSApp activateIgnoringOtherApps:YES];
    [self.recordingController showWindow:sender];
    [self.recordingController.window makeKeyAndOrderFront:sender];
}

- (void)showEqualizer:(id)sender {
    if (!self.equalizerController)
        self.equalizerController = [[EqualizerWindowController alloc] init];
    [NSApp activateIgnoringOtherApps:YES];
    [self.equalizerController showWindow:sender];
    [self.equalizerController.window makeKeyAndOrderFront:sender];
}

- (void)showSettings:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:sender];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.equalizerController flushSettings];
    [self.recordingController stopRecording];
    [[NSStatusBar systemStatusBar] removeStatusItem:self.statusItem];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
#pragma unused(sender)
    return NO;
}

@end
