#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, RecordingSourceKind) {
    RecordingSourceKindMicrophone,
    RecordingSourceKindSystemBeforeEqualizer,
    RecordingSourceKindSystemAfterEqualizer,
};

// Something that can be recorded: a microphone, or one of the proxy device's loopback channel pairs.
@interface RecordingSource : NSObject
@property(nonatomic, readonly) RecordingSourceKind kind;
@property(nonatomic, readonly, copy) NSString *deviceUID;
@property(nonatomic, readonly, copy) NSString *name;
// Zero-based first device input channel and the number of channels to record (1 or 2).
@property(nonatomic, readonly) NSUInteger firstChannel;
@property(nonatomic, readonly) NSUInteger channelCount;
@property(nonatomic, readonly, copy) NSString *identifier;
@end

@interface RecordingSettings : NSObject
+ (NSURL *)defaultRecordingsDirectory;
+ (NSURL *)recordingsDirectory;
+ (void)setRecordingsDirectory:(nullable NSURL *)directory;
+ (NSString *)fileNameForSourceName:(NSString *)sourceName date:(NSDate *)date;
// The M4A file name for a name the user typed (extension optional), or nil if nothing usable remains.
+ (nullable NSString *)fileNameForUserEnteredName:(NSString *)name;
// `fileName` in `directory`, numbered ("Name 2.m4a") if it or its transcript already exists.
+ (NSURL *)availableRecordingURLInDirectory:(NSURL *)directory fileName:(NSString *)fileName;
// The live transcript next to a recording: same folder and name, with a .txt extension.
+ (NSURL *)transcriptURLForRecordingURL:(NSURL *)recordingURL;
// One transcript file line, e.g. "[00:01:23] Hello everyone.\n".
+ (NSString *)transcriptLineWithText:(NSString *)text startTime:(NSTimeInterval)startTime;
@end

typedef void (^AudioRecorderBufferObserver)(AVAudioPCMBuffer *buffer, AVAudioTime *time);

@interface AudioRecorder : NSObject
// Sources for the devices currently known to Core Audio.
+ (NSArray<RecordingSource *> *)availableSources;
// Pure mapping used by availableSources. Each dictionary has @"uid", @"name" and @"inputChannels".
+ (NSArray<RecordingSource *> *)sourcesForDevices:(NSArray<NSDictionary *> *)devices;
// Copies the selected channels into a new buffer with `format` (non-interleaved float).
+ (nullable AVAudioPCMBuffer *)bufferBySelectingChannelsFrom:(AVAudioPCMBuffer *)buffer
                                                firstChannel:(NSUInteger)firstChannel
                                                      format:(AVAudioFormat *)format;
+ (float)peakOfBuffer:(AVAudioPCMBuffer *)buffer;

@property(nonatomic, readonly, getter=isRecording) BOOL recording;
// A paused recording is still recording: the file stays open and resume continues writing to it.
@property(nonatomic, readonly, getter=isPaused) BOOL paused;
@property(nonatomic, readonly, nullable) NSURL *fileURL;
// Linear peak (0...1) of the most recent audio, safe to read from the main thread.
@property(nonatomic, readonly) float peakLevel;
@property(nonatomic, readonly) NSTimeInterval duration;
// Called on the audio thread with each recorded buffer; the hook the transcriber will use.
@property(atomic, copy, nullable) AudioRecorderBufferObserver bufferObserver;
// Called on the main thread when recording stops because of an error.
@property(nonatomic, copy, nullable) void (^failureHandler)(NSError *error);

- (BOOL)startRecordingSource:(RecordingSource *)source toURL:(NSURL *)url error:(NSError **)error;
- (void)pause;
- (BOOL)resumeAndReturnError:(NSError **)error;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
