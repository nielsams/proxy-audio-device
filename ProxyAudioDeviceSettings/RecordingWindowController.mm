#import "RecordingWindowController.h"
#import "AudioRecorder.h"
#import "LiveTranscribing.h"
#include <CoreAudio/CoreAudio.h>

static NSString *const LastRecordingSourceKey = @"RecordingLastSource";
static NSString *const TranscriptionEnabledKey = @"RecordingTranscriptionEnabled";
static NSString *const TranscriptionLocaleKey = @"RecordingTranscriptionLocale";
static NSString *const TranscriptExpandedKey = @"RecordingTranscriptExpanded";
static NSString *const TranscriptHeightKey = @"RecordingTranscriptHeight";

static const CGFloat WindowWidth = 560;
static const CGFloat ControlsHeight = 304;
static const CGFloat Margin = 20;
static const CGFloat TranscriptGap = 12;
static const CGFloat DefaultTranscriptHeight = 380;
static const CGFloat MinimumTranscriptHeight = 120;

static NSTextField *RecLabel(NSView *parent, NSString *text, NSRect frame, CGFloat fontSize) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:fontSize];
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [parent addSubview:label];
    return label;
}

@implementation RecordingWindowController {
    AudioRecorder *_recorder;
    NSArray<RecordingSource *> *_sources;
    NSPopUpButton *_sourcePopup;
    NSButton *_recordButton;
    NSButton *_stopButton;
    NSTextField *_elapsedLabel;
    NSLevelIndicator *_levelIndicator;
    NSTextField *_statusLabel;
    NSTextField *_folderLabel;
    NSButton *_showInFinderButton;
    NSButton *_disclosureButton;
    NSButton *_transcribeCheckbox;
    NSPopUpButton *_languagePopup;
    NSTextField *_transcriptionStatusLabel;
    NSScrollView *_transcriptScrollView;
    NSTextView *_transcriptView;
    NSUInteger _finalTranscriptLength;
    NSUInteger _transcriptGeneration;
    Class _transcriberClass;
    id<LiveTranscribing> _transcriber;
    NSFileHandle *_transcriptFile;
    NSURL *_transcriptURL;
    BOOL _transcriptionFailed;
    NSTimer *_meterTimer;
    NSURL *_lastRecordingURL;
    AudioObjectPropertyListenerBlock _devicesListener;
    id _defaultsObserver;
}

- (instancetype)init {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, WindowWidth, ControlsHeight + Margin)
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                              | NSWindowStyleMaskMiniaturizable
                                                              | NSWindowStyleMaskResizable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:YES];
    self = [super initWithWindow:window];
    if (!self)
        return nil;
    window.title = NSLocalizedString(@"Record & Transcribe - Proxy Audio Device", nil);
    window.releasedWhenClosed = NO;
    window.delegate = self;

    _recorder = [[AudioRecorder alloc] init];
    __weak RecordingWindowController *weakSelf = self;
    _recorder.failureHandler = ^(NSError *error) {
        [weakSelf recordingDidFail:error];
    };
    Class transcriberClass = NSClassFromString(LiveTranscriberClassName);
    if ([transcriberClass conformsToProtocol:@protocol(LiveTranscribing)] && [transcriberClass isAvailable])
        _transcriberClass = transcriberClass;

    [self buildInterface];
    [self setTranscriptExpanded:[[NSUserDefaults standardUserDefaults] boolForKey:TranscriptExpandedKey]];
    [window center];
    [self reloadSources];
    [self updateFolderLabel];
    [self loadLanguages];
    [self updateControls];

    _devicesListener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        [weakSelf reloadSources];
    };
    AudioObjectPropertyAddress devices = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &devices, dispatch_get_main_queue(), _devicesListener);
    _defaultsObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    [weakSelf updateFolderLabel];
                }];
    return self;
}

- (void)dealloc {
    AudioObjectPropertyAddress devices = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &devices, dispatch_get_main_queue(), _devicesListener);
    [[NSNotificationCenter defaultCenter] removeObserver:_defaultsObserver];
    [_meterTimer invalidate];
}

- (void)buildInterface {
    NSView *content = self.window.contentView;
    const CGFloat width = WindowWidth;
    // Recording and transcription controls stay pinned to the top; the transcript below takes the remaining space.
    NSView *top = [[NSView alloc] initWithFrame:NSMakeRect(0, NSHeight(content.bounds) - ControlsHeight, width,
                                                           ControlsHeight)];
    top.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:top];

    RecLabel(top, NSLocalizedString(@"Record", nil), NSMakeRect(20, 262, 300, 26), 20).font =
        [NSFont boldSystemFontOfSize:20];

    RecLabel(top, NSLocalizedString(@"Source:", nil), NSMakeRect(20, 227, 70, 20), 13).alignment =
        NSTextAlignmentRight;
    _sourcePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(96, 222, width - 116, 28) pullsDown:NO];
    _sourcePopup.target = self;
    _sourcePopup.action = @selector(sourceChanged:);
    _sourcePopup.autoresizingMask = NSViewWidthSizable;
    [top addSubview:_sourcePopup];

    // Record when idle; Pause/Resume while recording, with Stop next to it.
    _recordButton = [NSButton buttonWithTitle:NSLocalizedString(@"Record", nil) target:self
                                       action:@selector(recordOrPause:)];
    _recordButton.frame = NSMakeRect(92, 180, 110, 32);
    _recordButton.keyEquivalent = @" ";
    [top addSubview:_recordButton];
    _stopButton = [NSButton buttonWithTitle:NSLocalizedString(@"Stop", nil) target:self
                                     action:@selector(stopRecording:)];
    _stopButton.frame = NSMakeRect(204, 180, 110, 32);
    _stopButton.keyEquivalent = @".";
    _stopButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [top addSubview:_stopButton];

    _elapsedLabel = RecLabel(top, @"00:00:00", NSMakeRect(330, 186, 120, 22), 15);
    _elapsedLabel.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightRegular];

    RecLabel(top, NSLocalizedString(@"Level:", nil), NSMakeRect(20, 152, 70, 20), 13).alignment =
        NSTextAlignmentRight;
    _levelIndicator = [[NSLevelIndicator alloc] initWithFrame:NSMakeRect(98, 152, width - 120, 18)];
    _levelIndicator.levelIndicatorStyle = NSLevelIndicatorStyleContinuousCapacity;
    _levelIndicator.minValue = 0;
    _levelIndicator.maxValue = 60;
    _levelIndicator.warningValue = 54;
    _levelIndicator.criticalValue = 58;
    _levelIndicator.accessibilityLabel = NSLocalizedString(@"Input level", nil);
    _levelIndicator.autoresizingMask = NSViewWidthSizable;
    [top addSubview:_levelIndicator];

    _statusLabel = RecLabel(top, @"", NSMakeRect(98, 124, width - 120, 20), 12);
    _statusLabel.textColor = [NSColor secondaryLabelColor];
    _statusLabel.autoresizingMask = NSViewWidthSizable;

    RecLabel(top, NSLocalizedString(@"Save to:", nil), NSMakeRect(20, 96, 70, 20), 13).alignment =
        NSTextAlignmentRight;
    _folderLabel = RecLabel(top, @"", NSMakeRect(98, 96, width - 260, 20), 12);
    _folderLabel.autoresizingMask = NSViewWidthSizable;
    _showInFinderButton = [NSButton buttonWithTitle:NSLocalizedString(@"Show in Finder", nil) target:self
                                             action:@selector(showInFinder:)];
    _showInFinderButton.frame = NSMakeRect(width - 156, 89, 140, 32);
    _showInFinderButton.autoresizingMask = NSViewMinXMargin;
    [top addSubview:_showInFinderButton];

    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20, 74, width - 40, 1)];
    separator.boxType = NSBoxSeparator;
    separator.autoresizingMask = NSViewWidthSizable;
    [top addSubview:separator];

    _disclosureButton = [[NSButton alloc] initWithFrame:NSMakeRect(16, 40, 20, 20)];
    _disclosureButton.bezelStyle = NSBezelStyleDisclosure;
    [_disclosureButton setButtonType:NSButtonTypePushOnPushOff];
    _disclosureButton.title = @"";
    _disclosureButton.target = self;
    _disclosureButton.action = @selector(toggleTranscriptExpanded:);
    _disclosureButton.accessibilityLabel = NSLocalizedString(@"Show transcript", nil);
    [top addSubview:_disclosureButton];
    RecLabel(top, NSLocalizedString(@"Transcription", nil), NSMakeRect(38, 38, 200, 24), 17).font =
        [NSFont boldSystemFontOfSize:17];

    _transcribeCheckbox = [NSButton checkboxWithTitle:NSLocalizedString(@"Transcribe recording", nil) target:self
                                               action:@selector(toggleTranscription:)];
    [_transcribeCheckbox sizeToFit];
    _transcribeCheckbox.frame = NSMakeRect(width - 20 - NSWidth(_transcribeCheckbox.frame), 40,
                                           NSWidth(_transcribeCheckbox.frame), 22);
    _transcribeCheckbox.autoresizingMask = NSViewMinXMargin;
    _transcribeCheckbox.state = [[NSUserDefaults standardUserDefaults] boolForKey:TranscriptionEnabledKey]
                                    ? NSControlStateValueOn
                                    : NSControlStateValueOff;
    [top addSubview:_transcribeCheckbox];

    RecLabel(top, NSLocalizedString(@"Language:", nil), NSMakeRect(20, 6, 70, 20), 13).alignment =
        NSTextAlignmentRight;
    _languagePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(96, 1, 240, 28) pullsDown:NO];
    _languagePopup.target = self;
    _languagePopup.action = @selector(languageChanged:);
    [top addSubview:_languagePopup];
    _transcriptionStatusLabel = RecLabel(top, @"", NSMakeRect(346, 6, width - 366, 20), 12);
    _transcriptionStatusLabel.textColor = [NSColor secondaryLabelColor];
    _transcriptionStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _transcriptionStatusLabel.autoresizingMask = NSViewWidthSizable;

    _transcriptScrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(Margin, Margin, width - 2 * Margin,
                                                                           DefaultTranscriptHeight)];
    _transcriptScrollView.hasVerticalScroller = YES;
    _transcriptScrollView.borderType = NSBezelBorder;
    _transcriptScrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _transcriptView = [[NSTextView alloc] initWithFrame:_transcriptScrollView.contentView.bounds];
    _transcriptView.editable = NO;
    _transcriptView.selectable = YES;
    _transcriptView.autoresizingMask = NSViewWidthSizable;
    _transcriptView.textContainerInset = NSMakeSize(4, 6);
    _transcriptView.font = [NSFont systemFontOfSize:13];
    _transcriptView.accessibilityLabel = NSLocalizedString(@"Transcript", nil);
    _transcriptScrollView.documentView = _transcriptView;
    [content addSubview:_transcriptScrollView];
}

#pragma mark Transcript panel

- (BOOL)isTranscriptExpanded {
    return !_transcriptScrollView.hidden;
}

- (void)toggleTranscriptExpanded:(id)sender {
    BOOL expanded = _disclosureButton.state == NSControlStateValueOn;
    [[NSUserDefaults standardUserDefaults] setBool:expanded forKey:TranscriptExpandedKey];
    [self setTranscriptExpanded:expanded];
}

- (void)setTranscriptExpanded:(BOOL)expanded {
    NSWindow *window = self.window;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSRect content = [window contentRectForFrameRect:window.frame];
    if (!expanded && self.isTranscriptExpanded)
        [defaults setDouble:NSHeight(_transcriptScrollView.frame) forKey:TranscriptHeightKey];

    CGFloat collapsedHeight = ControlsHeight + Margin;
    CGFloat transcriptHeight = MAX(MinimumTranscriptHeight, [defaults doubleForKey:TranscriptHeightKey]
                                                                ?: DefaultTranscriptHeight);
    CGFloat height = expanded ? collapsedHeight + TranscriptGap + transcriptHeight : collapsedHeight;
    window.contentMinSize = NSMakeSize(WindowWidth,
                                       expanded ? collapsedHeight + TranscriptGap + MinimumTranscriptHeight
                                                : collapsedHeight);
    window.contentMaxSize = NSMakeSize(CGFLOAT_MAX, expanded ? CGFLOAT_MAX : collapsedHeight);
    _transcriptScrollView.hidden = !expanded;
    _disclosureButton.state = expanded ? NSControlStateValueOn : NSControlStateValueOff;

    // Keep the top edge in place while the window grows or shrinks.
    NSRect newContent = NSMakeRect(NSMinX(content), NSMaxY(content) - height, NSWidth(content), height);
    [window setFrame:[window frameRectForContentRect:newContent] display:YES animate:window.visible];
    if (expanded)
        _transcriptScrollView.frame = NSMakeRect(Margin, Margin, NSWidth(newContent) - 2 * Margin, transcriptHeight);
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    if (self.isTranscriptExpanded)
        [[NSUserDefaults standardUserDefaults] setDouble:NSHeight(_transcriptScrollView.frame)
                                                  forKey:TranscriptHeightKey];
}

- (void)clearTranscript {
    _transcriptGeneration++;
    _finalTranscriptLength = 0;
    _transcriptView.string = @"";
}

- (BOOL)transcriptIsScrolledToBottom {
    NSRect visible = _transcriptScrollView.contentView.documentVisibleRect;
    return NSMaxY(visible) >= NSHeight(_transcriptView.frame) - 4;
}

- (void)replaceProvisionalTranscriptWith:(NSString *)text final:(BOOL)final {
    BOOL follow = [self transcriptIsScrolledToBottom];
    NSTextStorage *storage = _transcriptView.textStorage;
    NSDictionary *attributes = @{
        NSFontAttributeName : [NSFont systemFontOfSize:13],
        NSForegroundColorAttributeName : final ? [NSColor labelColor] : [NSColor secondaryLabelColor],
    };
    NSRange provisional = NSMakeRange(_finalTranscriptLength, storage.length - _finalTranscriptLength);
    [storage replaceCharactersInRange:provisional
                 withAttributedString:[[NSAttributedString alloc] initWithString:text attributes:attributes]];
    if (final)
        _finalTranscriptLength += text.length;
    if (follow)
        [_transcriptView scrollRangeToVisible:NSMakeRange(storage.length, 0)];
}

#pragma mark Transcription

- (void)loadLanguages {
    [_languagePopup removeAllItems];
    if (!_transcriberClass) {
        [_languagePopup addItemWithTitle:NSLocalizedString(@"Unavailable", nil)];
        _languagePopup.enabled = NO;
        _transcribeCheckbox.enabled = NO;
        _transcriptionStatusLabel.stringValue = NSLocalizedString(@"Transcription isn't available on this Mac.", nil);
        return;
    }
    [_languagePopup addItemWithTitle:NSLocalizedString(@"Loading languages…", nil)];
    _languagePopup.enabled = NO;
    __weak RecordingWindowController *weakSelf = self;
    [_transcriberClass fetchSupportedLocalesWithCompletion:^(NSArray<NSString *> *identifiers, NSString *preferred) {
        [weakSelf showLanguages:identifiers preferred:preferred];
    }];
}

- (void)showLanguages:(NSArray<NSString *> *)identifiers preferred:(NSString *)preferred {
    NSLocale *displayLocale = [NSLocale currentLocale];
    NSMutableArray<NSDictionary *> *languages = [NSMutableArray array];
    for (NSString *identifier in identifiers) {
        NSString *name = [displayLocale localizedStringForLocaleIdentifier:identifier] ?: identifier;
        [languages addObject:@{@"id" : identifier, @"name" : name}];
    }
    [languages sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];

    NSString *selected = [[NSUserDefaults standardUserDefaults] stringForKey:TranscriptionLocaleKey] ?: preferred;
    [_languagePopup removeAllItems];
    NSInteger selectedIndex = 0;
    for (NSDictionary *language in languages) {
        NSMenuItem *item = [_languagePopup.menu addItemWithTitle:language[@"name"] action:NULL keyEquivalent:@""];
        item.representedObject = language[@"id"];
        if ([language[@"id"] isEqualToString:selected])
            selectedIndex = _languagePopup.numberOfItems - 1;
    }
    if (languages.count == 0)
        [_languagePopup addItemWithTitle:NSLocalizedString(@"No languages available", nil)];
    [_languagePopup selectItemAtIndex:selectedIndex];
    [self updateControls];
}

- (NSString *)selectedLocaleIdentifier {
    NSString *identifier = _languagePopup.selectedItem.representedObject;
    return identifier ?: [[NSUserDefaults standardUserDefaults] stringForKey:TranscriptionLocaleKey]
                             ?: [NSLocale currentLocale].localeIdentifier;
}

- (void)languageChanged:(id)sender {
    NSString *identifier = _languagePopup.selectedItem.representedObject;
    if (identifier)
        [[NSUserDefaults standardUserDefaults] setObject:identifier forKey:TranscriptionLocaleKey];
}

- (void)toggleTranscription:(id)sender {
    BOOL enabled = _transcribeCheckbox.state == NSControlStateValueOn;
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:TranscriptionEnabledKey];
    if (!_recorder.isRecording)
        return;
    if (enabled)
        [self startTranscription];
    else
        [self stopTranscription];
}

- (void)startTranscription {
    if (_transcriber || !_transcriberClass || !_recorder.isRecording || !_recorder.fileURL)
        return;
    NSURL *url = [RecordingSettings transcriptURLForRecordingURL:_recorder.fileURL];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:url.path])
        [fileManager createFileAtPath:url.path contents:nil attributes:nil];
    NSError *error = nil;
    NSFileHandle *file = [NSFileHandle fileHandleForWritingToURL:url error:&error];
    if (!file || ![file seekToEndReturningOffset:NULL error:&error]) {
        [self showTranscriptionError:error];
        return;
    }

    id<LiveTranscribing> transcriber = [[_transcriberClass alloc] initWithLocaleIdentifier:[self selectedLocaleIdentifier]];
    // Transcriber times count from when it was turned on; the file uses time since the recording started.
    NSTimeInterval offset = _recorder.duration;
    NSUInteger generation = _transcriptGeneration;
    __weak RecordingWindowController *weakSelf = self;
    __weak id<LiveTranscribing> weakTranscriber = transcriber;
    transcriber.segmentHandler = ^(NSString *text, NSTimeInterval startTime) {
        NSString *line = [RecordingSettings transcriptLineWithText:text startTime:offset + startTime];
        [file writeData:[line dataUsingEncoding:NSUTF8StringEncoding] error:NULL];
        [weakSelf transcriptionGeneration:generation addLine:line];
    };
    transcriber.volatileHandler = ^(NSString *text) {
        [weakSelf transcriptionGeneration:generation showProvisionalText:text];
    };
    transcriber.statusHandler = ^(NSString *status) {
        [weakSelf transcriber:weakTranscriber didReportStatus:status];
    };
    transcriber.failureHandler = ^(NSError *failure) {
        [weakSelf transcriber:weakTranscriber didFail:failure];
    };

    _transcriber = transcriber;
    _transcriptFile = file;
    _transcriptURL = url;
    _recorder.bufferObserver = ^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {
        (void)time;
        [transcriber appendBuffer:buffer];
    };
    [transcriber start];
    _transcriptionFailed = NO;
    _transcriptionStatusLabel.toolTip = nil;
    _transcriptionStatusLabel.textColor = [NSColor secondaryLabelColor];
    _transcriptionStatusLabel.stringValue = NSLocalizedString(@"Preparing transcription…", nil);
    [self updateControls];
}

- (void)stopTranscription {
    if (!_transcriber)
        return;
    _recorder.bufferObserver = nil;
    id<LiveTranscribing> transcriber = _transcriber;
    NSFileHandle *file = _transcriptFile;
    NSURL *url = _transcriptURL;
    _transcriber = nil;
    _transcriptFile = nil;
    _transcriptURL = nil;
    _transcriptionStatusLabel.stringValue = NSLocalizedString(@"Finishing transcription…", nil);
    __weak RecordingWindowController *weakSelf = self;
    [transcriber finishWithCompletion:^{
        [weakSelf transcriptionDidFinishWithFile:file url:url];
    }];
    [self updateControls];
}

- (void)transcriptionDidFinishWithFile:(NSFileHandle *)file url:(NSURL *)url {
    unsigned long long length = 0;
    [file seekToEndReturningOffset:&length error:NULL];
    [file closeAndReturnError:NULL];
    if (length == 0)
        [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
    if (_transcriber)
        return;  // A newer transcription owns the status label.
    if (_transcriptionFailed)
        return;  // Keep showing the failure.
    _transcriptionStatusLabel.stringValue =
        length > 0 ? [NSString stringWithFormat:NSLocalizedString(@"Saved %@", nil), url.lastPathComponent]
                   : NSLocalizedString(@"No speech was transcribed.", nil);
}

- (void)transcriptionGeneration:(NSUInteger)generation addLine:(NSString *)line {
    if (generation == _transcriptGeneration)
        [self replaceProvisionalTranscriptWith:line final:YES];
}

- (void)transcriptionGeneration:(NSUInteger)generation showProvisionalText:(NSString *)text {
    if (generation == _transcriptGeneration)
        [self replaceProvisionalTranscriptWith:text final:NO];
}

- (void)transcriber:(id<LiveTranscribing>)transcriber didReportStatus:(NSString *)status {
    if (transcriber != _transcriber)
        return;
    _transcriptionStatusLabel.textColor = [NSColor secondaryLabelColor];
    _transcriptionStatusLabel.stringValue =
        status.length > 0 ? status
                          : [NSString stringWithFormat:NSLocalizedString(@"Transcribing to %@", nil),
                                                       _transcriptURL.lastPathComponent];
}

- (void)transcriber:(id<LiveTranscribing>)transcriber didFail:(NSError *)error {
    if (transcriber != _transcriber)
        return;
    [self stopTranscription];
    [self showTranscriptionError:error];
}

- (void)showTranscriptionError:(NSError *)error {
    _transcriptionFailed = YES;
    _transcriptionStatusLabel.textColor = [NSColor systemRedColor];
    _transcriptionStatusLabel.stringValue = error.localizedDescription ?: NSLocalizedString(@"Transcription failed.", nil);
    _transcriptionStatusLabel.toolTip = _transcriptionStatusLabel.stringValue;
}

#pragma mark State

- (BOOL)isRecording {
    return _recorder.isRecording;
}

- (void)reloadSources {
    if (_recorder.isRecording)
        return;  // Keep the active source selected; refresh once the recording stops.
    NSString *selected = [self selectedSource].identifier
                             ?: [[NSUserDefaults standardUserDefaults] stringForKey:LastRecordingSourceKey];

    _sources = [AudioRecorder availableSources];
    [_sourcePopup removeAllItems];
    NSInteger selectedIndex = 0;
    BOOL addedSeparator = NO;
    for (NSUInteger i = 0; i < _sources.count; i++) {
        RecordingSource *source = _sources[i];
        if (source.kind == RecordingSourceKindMicrophone && i > 0 && !addedSeparator) {
            [_sourcePopup.menu addItem:[NSMenuItem separatorItem]];
            addedSeparator = YES;
        }
        // Added through the menu because NSPopUpButton collapses items with duplicate titles.
        NSMenuItem *item = [_sourcePopup.menu addItemWithTitle:source.name action:NULL keyEquivalent:@""];
        item.representedObject = source;
        if ([source.identifier isEqualToString:selected])
            selectedIndex = _sourcePopup.numberOfItems - 1;
    }
    if (_sources.count == 0) {
        [_sourcePopup addItemWithTitle:NSLocalizedString(@"No input sources available", nil)];
        _sourcePopup.lastItem.enabled = NO;
    }
    [_sourcePopup selectItemAtIndex:selectedIndex];
    [self updateControls];
}

- (RecordingSource *)selectedSource {
    id source = _sourcePopup.selectedItem.representedObject;
    return [source isKindOfClass:[RecordingSource class]] ? source : nil;
}

- (void)updateFolderLabel {
    NSURL *folder = [RecordingSettings recordingsDirectory];
    _folderLabel.stringValue = [folder.path stringByAbbreviatingWithTildeInPath];
    _folderLabel.toolTip = folder.path;
}

- (void)updateControls {
    BOOL recording = _recorder.isRecording;
    if (!recording)
        _recordButton.title = NSLocalizedString(@"Record", nil);
    else if (_recorder.isPaused)
        _recordButton.title = NSLocalizedString(@"Resume", nil);
    else
        _recordButton.title = NSLocalizedString(@"Pause", nil);
    _recordButton.enabled = recording || [self selectedSource] != nil;
    _stopButton.hidden = !recording;
    _sourcePopup.enabled = !recording;
    _languagePopup.enabled = _transcriberClass && !_transcriber && _languagePopup.selectedItem.representedObject;
    if (!recording) {
        _levelIndicator.doubleValue = 0;
        if (!_lastRecordingURL && _statusLabel.stringValue.length == 0 && [self selectedSource] == nil)
            _statusLabel.stringValue = NSLocalizedString(@"No input devices were found.", nil);
    }
}

- (void)updateMeter:(NSTimer *)timer {
    float peak = _recorder.peakLevel;
    double db = peak > 0 ? 20.0 * log10(peak) : -60.0;
    _levelIndicator.doubleValue = MAX(0.0, db + 60.0);
    NSInteger seconds = (NSInteger)_recorder.duration;
    _elapsedLabel.stringValue = [NSString stringWithFormat:@"%02ld:%02ld:%02ld", (long)(seconds / 3600),
                                                           (long)(seconds / 60 % 60), (long)(seconds % 60)];
}

#pragma mark Actions

- (void)sourceChanged:(id)sender {
    RecordingSource *source = [self selectedSource];
    if (source)
        [[NSUserDefaults standardUserDefaults] setObject:source.identifier forKey:LastRecordingSourceKey];
    [self updateControls];
}

- (void)recordOrPause:(id)sender {
    if (!_recorder.isRecording)
        [self promptForRecordingName];
    else if (_recorder.isPaused)
        [self resumeRecording];
    else
        [self pauseRecording];
}

- (void)stopRecording:(id)sender {
    [self stopRecording];
}

- (void)pauseRecording {
    [_recorder pause];
    _statusLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"Paused: %@", nil),
                                                          _recorder.fileURL.lastPathComponent];
    [self updateMeter:nil];
    [self updateControls];
}

- (void)resumeRecording {
    NSError *error = nil;
    if (![_recorder resumeAndReturnError:&error]) {
        [self presentError:error modalForWindow:self.window delegate:nil didPresentSelector:NULL contextInfo:NULL];
        return;
    }
    _statusLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"Recording to %@", nil),
                                                          _recorder.fileURL.lastPathComponent];
    [self updateControls];
}

- (NSString *)defaultRecordingName {
    RecordingSource *source = [self selectedSource];
    return [RecordingSettings fileNameForSourceName:source.name date:[NSDate date]].stringByDeletingPathExtension;
}

// Asks for the recording's name, prefilled with the default and selected so typing replaces it.
- (void)promptForRecordingName {
    if (![self selectedSource] || self.window.attachedSheet)
        return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Name this recording", nil);
    alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"It's saved in %@.", nil),
                                                       [[RecordingSettings recordingsDirectory].path
                                                           stringByAbbreviatingWithTildeInPath]];
    [alert addButtonWithTitle:NSLocalizedString(@"Record", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    NSTextField *field = [NSTextField textFieldWithString:[self defaultRecordingName]];
    field.frame = NSMakeRect(0, 0, 320, 24);
    field.lineBreakMode = NSLineBreakByTruncatingMiddle;
    field.accessibilityLabel = NSLocalizedString(@"Recording name", nil);
    alert.accessoryView = field;
    [alert layout];
    alert.window.initialFirstResponder = field;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn)
            return;
        NSString *fileName = [RecordingSettings fileNameForUserEnteredName:field.stringValue]
                                 ?: [[self defaultRecordingName] stringByAppendingPathExtension:@"m4a"];
        [self requestPermissionAndStartWithFileName:fileName];
    }];
}

- (void)requestPermissionAndStartWithFileName:(NSString *)fileName {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusAuthorized:
            [self startRecordingWithFileName:fileName];
            break;
        case AVAuthorizationStatusNotDetermined: {
            __weak RecordingWindowController *weakSelf = self;
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (granted)
                        [weakSelf startRecordingWithFileName:fileName];
                    else
                        [weakSelf showPermissionDenied];
                });
            }];
            break;
        }
        default:
            [self showPermissionDenied];
            break;
    }
}

- (void)showPermissionDenied {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Audio recording isn't allowed", nil);
    alert.informativeText = NSLocalizedString(
        @"Recording microphones and system audio needs microphone access. Allow Proxy Audio Device in System "
        @"Settings > Privacy & Security > Microphone.", nil);
    [alert addButtonWithTitle:NSLocalizedString(@"Open System Settings", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn)
            [[NSWorkspace sharedWorkspace]
                openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
    }];
}

- (void)startRecordingWithFileName:(NSString *)fileName {
    RecordingSource *source = [self selectedSource];
    if (!source || _recorder.isRecording)
        return;

    NSURL *folder = [RecordingSettings recordingsDirectory];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil
                                                        error:&error]) {
        [self presentError:error modalForWindow:self.window delegate:nil didPresentSelector:NULL contextInfo:NULL];
        return;
    }
    NSURL *url = [RecordingSettings availableRecordingURLInDirectory:folder fileName:fileName];
    if (![_recorder startRecordingSource:source toURL:url error:&error]) {
        [self presentError:error modalForWindow:self.window delegate:nil didPresentSelector:NULL contextInfo:NULL];
        return;
    }
    _lastRecordingURL = nil;
    _statusLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"Recording to %@", nil),
                                                          url.lastPathComponent];
    [self clearTranscript];
    if (_transcribeCheckbox.state == NSControlStateValueOn)
        [self startTranscription];
    _meterTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 target:self selector:@selector(updateMeter:)
                                                 userInfo:nil repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:_meterTimer forMode:NSRunLoopCommonModes];
    [self updateMeter:nil];
    [self updateControls];
}

- (void)stopRecording {
    if (!_recorder.isRecording)
        return;
    NSURL *url = _recorder.fileURL;
    [_recorder stop];
    [self recordingDidStopWithURL:url];
}

- (void)recordingDidStopWithURL:(NSURL *)url {
    [self stopTranscription];
    [_meterTimer invalidate];
    _meterTimer = nil;
    _lastRecordingURL = url;
    _statusLabel.stringValue = url ? [NSString stringWithFormat:NSLocalizedString(@"Saved %@", nil),
                                                                url.lastPathComponent]
                                   : @"";
    [self updateControls];
    [self reloadSources];
}

- (void)recordingDidFail:(NSError *)error {
    [self recordingDidStopWithURL:_recorder.fileURL];
    [self presentError:error modalForWindow:self.window delegate:nil didPresentSelector:NULL contextInfo:NULL];
}

- (void)showInFinder:(id)sender {
    if (_lastRecordingURL && [_lastRecordingURL checkResourceIsReachableAndReturnError:NULL]) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[_lastRecordingURL]];
        return;
    }
    NSURL *folder = [RecordingSettings recordingsDirectory];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil
                                                   error:NULL];
    [[NSWorkspace sharedWorkspace] openURL:folder];
}

#pragma mark NSWindowDelegate

- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (!_recorder.isRecording)
        return YES;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Stop recording?", nil);
    alert.informativeText = NSLocalizedString(@"Closing this window stops and saves the current recording.", nil);
    [alert addButtonWithTitle:NSLocalizedString(@"Stop and Close", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [alert beginSheetModalForWindow:sender completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) {
            [self stopRecording];
            [sender close];
        }
    }];
    return NO;
}

@end
