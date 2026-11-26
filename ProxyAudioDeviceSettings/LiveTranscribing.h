#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Name of the Swift class (LiveTranscriber.swift) that implements LiveTranscribing. It's looked up at runtime so
// Objective-C code (and the clang-built tests) don't depend on the generated Swift header.
static NSString *const LiveTranscriberClassName = @"LiveTranscriber";

// On-device speech-to-text for a live audio stream, backed by Apple's SpeechAnalyzer. All handlers are called on
// the main thread.
@protocol LiveTranscribing <NSObject>
+ (BOOL)isAvailable;
// BCP-47 identifiers of the languages the system can transcribe, and the one that best matches the user's language.
+ (void)fetchSupportedLocalesWithCompletion:(void (^)(NSArray<NSString *> *localeIdentifiers,
                                                      NSString *_Nullable preferredIdentifier))completion;

- (instancetype)initWithLocaleIdentifier:(NSString *)localeIdentifier;

// A finished piece of text; startTime is seconds since the first appended buffer.
@property(nonatomic, copy, nullable) void (^segmentHandler)(NSString *text, NSTimeInterval startTime);
// Provisional text for the audio after the last segment; replaced by later updates, empty when cleared.
@property(nonatomic, copy, nullable) void (^volatileHandler)(NSString *text);
// Progress such as language model downloads; an empty string once transcription is running.
@property(nonatomic, copy, nullable) void (^statusHandler)(NSString *status);
@property(nonatomic, copy, nullable) void (^failureHandler)(NSError *error);

- (void)start;
// Safe to call from the audio thread. Buffers are queued while the language model is prepared.
- (void)appendBuffer:(AVAudioPCMBuffer *)buffer;
// Stops accepting audio, finalizes the remaining text and then calls completion.
- (void)finishWithCompletion:(nullable void (^)(void))completion;
@end

NS_ASSUME_NONNULL_END
