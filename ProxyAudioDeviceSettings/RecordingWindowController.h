#import <Cocoa/Cocoa.h>

@interface RecordingWindowController : NSWindowController <NSWindowDelegate>
@property(nonatomic, readonly, getter=isRecording) BOOL recording;
- (void)stopRecording;
@end
