#import "AudioRecorder.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <atomic>

// Must match kDevice_UID and kLoopbackChannelCount in proxyAudioDevice/ProxyAudioDevice.h.
static NSString *const ProxyDeviceUID = @"ProxyAudioDevice_UID";
static const NSUInteger ProxyLoopbackChannelCount = 4;
static NSString *const RecordingsDirectoryKey = @"RecordingsDirectory";
static NSString *const AudioRecorderErrorDomain = @"AudioRecorderErrorDomain";

static NSError *RecorderError(NSString *description) {
    return [NSError errorWithDomain:AudioRecorderErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

@implementation RecordingSource
- (instancetype)initWithKind:(RecordingSourceKind)kind uid:(NSString *)uid name:(NSString *)name
                firstChannel:(NSUInteger)firstChannel channelCount:(NSUInteger)channelCount {
    if ((self = [super init])) {
        _kind = kind;
        _deviceUID = [uid copy];
        _name = [name copy];
        _firstChannel = firstChannel;
        _channelCount = channelCount;
    }
    return self;
}
- (NSString *)identifier {
    return [NSString stringWithFormat:@"%@#%lu", self.deviceUID, (unsigned long)self.firstChannel];
}
@end

@implementation RecordingSettings
+ (NSURL *)defaultRecordingsDirectory {
    NSURL *documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                              inDomains:NSUserDomainMask].firstObject;
    return [documents URLByAppendingPathComponent:@"Recordings" isDirectory:YES];
}
+ (NSURL *)recordingsDirectory {
    NSString *path = [[NSUserDefaults standardUserDefaults] stringForKey:RecordingsDirectoryKey];
    return path.length ? [NSURL fileURLWithPath:path isDirectory:YES] : [self defaultRecordingsDirectory];
}
+ (void)setRecordingsDirectory:(NSURL *)directory {
    if (directory)
        [[NSUserDefaults standardUserDefaults] setObject:directory.path forKey:RecordingsDirectoryKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:RecordingsDirectoryKey];
}
+ (NSString *)fileNameForSourceName:(NSString *)sourceName date:(NSDate *)date {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
    NSCharacterSet *unsafe = [NSCharacterSet characterSetWithCharactersInString:@"/:\\"];
    NSString *safeName = [[sourceName componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@"-"];
    return [NSString stringWithFormat:@"Recording %@ - %@.m4a", [formatter stringFromDate:date], safeName];
}

+ (NSURL *)transcriptURLForRecordingURL:(NSURL *)recordingURL {
    return [[recordingURL URLByDeletingPathExtension] URLByAppendingPathExtension:@"txt"];
}

+ (NSString *)fileNameForUserEnteredName:(NSString *)name {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed.pathExtension caseInsensitiveCompare:@"m4a"] == NSOrderedSame)
        trimmed = trimmed.stringByDeletingPathExtension;
    NSCharacterSet *unsafe = [NSCharacterSet characterSetWithCharactersInString:@"/:\\"];
    NSString *safe = [[trimmed componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@"-"];
    // A leading dot would hide the file in Finder.
    safe = [safe stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@". "]];
    return safe.length > 0 ? [safe stringByAppendingPathExtension:@"m4a"] : nil;
}

+ (NSURL *)availableRecordingURLInDirectory:(NSURL *)directory fileName:(NSString *)fileName {
    NSString *base = fileName.stringByDeletingPathExtension;
    NSString *extension = fileName.pathExtension.length > 0 ? fileName.pathExtension : @"m4a";
    NSFileManager *manager = [NSFileManager defaultManager];
    for (NSUInteger number = 1;; number++) {
        NSString *name = number == 1 ? base : [NSString stringWithFormat:@"%@ %lu", base, (unsigned long)number];
        NSURL *url = [directory URLByAppendingPathComponent:[name stringByAppendingPathExtension:extension]];
        if (![manager fileExistsAtPath:url.path]
            && ![manager fileExistsAtPath:[self transcriptURLForRecordingURL:url].path])
            return url;
    }
}

+ (NSString *)transcriptLineWithText:(NSString *)text startTime:(NSTimeInterval)startTime {
    NSInteger seconds = (NSInteger)MAX(0.0, floor(startTime));
    return [NSString stringWithFormat:@"[%02ld:%02ld:%02ld] %@\n", (long)(seconds / 3600), (long)(seconds / 60 % 60),
                                      (long)(seconds % 60), text];
}
@end

@implementation AudioRecorder {
    AVAudioEngine *_engine;
    AVAudioFile *_file;
    AVAudioConverter *_converter;
    RecordingSource *_source;
    std::atomic<float> _peak;
    std::atomic<int64_t> _framesWritten;
    std::atomic<bool> _writeFailed;
    std::atomic<bool> _paused;
    double _sampleRate;
    double _hardwareSampleRate;
    AVAudioChannelCount _hardwareChannelCount;
    AudioStreamBasicDescription _streamFormat;
    id _configurationObserver;
}

#pragma mark Sources

static NSString *CopyDeviceString(AudioObjectID device, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &value) != noErr || !value)
        return nil;
    return (__bridge_transfer NSString *)value;
}

static UInt32 InputChannelCount(AudioObjectID device) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) != noErr || size == 0)
        return 0;
    AudioBufferList *list = (AudioBufferList *)malloc(size);
    UInt32 channels = 0;
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++)
            channels += list->mBuffers[i].mNumberChannels;
    }
    free(list);
    return channels;
}

static AudioObjectID DeviceForUID(NSString *uid) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    CFStringRef cfUID = (__bridge CFStringRef)uid;
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(cfUID), &cfUID, &size, &device) != noErr)
        return kAudioObjectUnknown;
    return device;
}

+ (NSArray<RecordingSource *> *)availableSources {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr)
        return @[];
    NSMutableData *ids = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, ids.mutableBytes) != noErr)
        return @[];

    NSMutableArray *devices = [NSMutableArray array];
    const AudioObjectID *list = (const AudioObjectID *)ids.bytes;
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
        UInt32 channels = InputChannelCount(list[i]);
        NSString *uid = CopyDeviceString(list[i], kAudioDevicePropertyDeviceUID);
        NSString *name = CopyDeviceString(list[i], kAudioObjectPropertyName);
        if (channels > 0 && uid && name)
            [devices addObject:@{@"uid": uid, @"name": name, @"inputChannels": @(channels)}];
    }
    return [self sourcesForDevices:devices];
}

+ (NSArray<RecordingSource *> *)sourcesForDevices:(NSArray<NSDictionary *> *)devices {
    NSMutableArray *system = [NSMutableArray array];
    NSMutableArray *microphones = [NSMutableArray array];
    for (NSDictionary *device in devices) {
        NSString *uid = device[@"uid"];
        NSUInteger channels = [device[@"inputChannels"] unsignedIntegerValue];
        if ([uid isEqualToString:ProxyDeviceUID]) {
            // Drivers older than the loopback feature have no input channels at all.
            if (channels >= ProxyLoopbackChannelCount) {
                [system addObject:[[RecordingSource alloc]
                                      initWithKind:RecordingSourceKindSystemBeforeEqualizer uid:uid
                                              name:NSLocalizedString(@"System audio (before equalizer)", nil)
                                      firstChannel:0 channelCount:2]];
                [system addObject:[[RecordingSource alloc]
                                      initWithKind:RecordingSourceKindSystemAfterEqualizer uid:uid
                                              name:NSLocalizedString(@"System audio (after equalizer)", nil)
                                      firstChannel:2 channelCount:2]];
            }
        } else if (channels > 0) {
            [microphones addObject:[[RecordingSource alloc] initWithKind:RecordingSourceKindMicrophone uid:uid
                                                                    name:device[@"name"] firstChannel:0
                                                            channelCount:MIN(channels, (NSUInteger)2)]];
        }
    }
    return [system arrayByAddingObjectsFromArray:microphones];
}

#pragma mark Buffers

+ (AVAudioPCMBuffer *)bufferBySelectingChannelsFrom:(AVAudioPCMBuffer *)buffer
                                       firstChannel:(NSUInteger)firstChannel
                                             format:(AVAudioFormat *)format {
    if (!buffer.floatChannelData || !format.isStandard
        || firstChannel + format.channelCount > buffer.format.channelCount)
        return nil;
    AVAudioPCMBuffer *selected = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:buffer.frameLength];
    selected.frameLength = buffer.frameLength;
    for (AVAudioChannelCount channel = 0; channel < format.channelCount; channel++) {
        if (buffer.format.isInterleaved) {
            const float *source = buffer.floatChannelData[0] + firstChannel + channel;
            const NSUInteger stride = buffer.stride;
            for (AVAudioFrameCount frame = 0; frame < buffer.frameLength; frame++)
                selected.floatChannelData[channel][frame] = source[frame * stride];
        } else {
            memcpy(selected.floatChannelData[channel], buffer.floatChannelData[firstChannel + channel],
                   buffer.frameLength * sizeof(float));
        }
    }
    return selected;
}

+ (float)peakOfBuffer:(AVAudioPCMBuffer *)buffer {
    float peak = 0;
    for (AVAudioChannelCount channel = 0; channel < buffer.format.channelCount; channel++)
        for (AVAudioFrameCount frame = 0; frame < buffer.frameLength; frame++)
            peak = fmaxf(peak, fabsf(buffer.floatChannelData[channel][frame]));
    return peak;
}

#pragma mark Recording

- (BOOL)isRecording {
    return _engine != nil;
}

- (BOOL)isPaused {
    return _engine != nil && _paused.load();
}

- (float)peakLevel {
    return _peak.load();
}

- (NSTimeInterval)duration {
    return _sampleRate > 0 ? _framesWritten.load() / _sampleRate : 0;
}

- (BOOL)startRecordingSource:(RecordingSource *)source toURL:(NSURL *)url error:(NSError **)error {
    if (_engine) {
        if (error)
            *error = RecorderError(NSLocalizedString(@"A recording is already in progress.", nil));
        return NO;
    }

    AudioObjectID device = DeviceForUID(source.deviceUID);
    if (device == kAudioObjectUnknown) {
        if (error)
            *error = RecorderError(NSLocalizedString(@"The selected input device is no longer available.", nil));
        return NO;
    }

    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    AVAudioInputNode *input = engine.inputNode;
    OSStatus status = AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice,
                                           kAudioUnitScope_Global, 0, &device, sizeof(device));
    if (status != noErr) {
        if (error)
            *error = RecorderError([NSString stringWithFormat:NSLocalizedString(
                                       @"Couldn't open the input device (error %d).", nil), (int)status]);
        return NO;
    }

    // After switching devices the node keeps the previous device's output format, so match the new device's
    // channel count and rate explicitly.
    AVAudioFormat *hardwareFormat = [input inputFormatForBus:0];
    AudioStreamBasicDescription streamFormat = {};
    streamFormat.mSampleRate = hardwareFormat.sampleRate;
    streamFormat.mFormatID = kAudioFormatLinearPCM;
    streamFormat.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    streamFormat.mBytesPerPacket = sizeof(Float32);
    streamFormat.mFramesPerPacket = 1;
    streamFormat.mBytesPerFrame = sizeof(Float32);
    streamFormat.mChannelsPerFrame = hardwareFormat.channelCount;
    streamFormat.mBitsPerChannel = 32;
    if (hardwareFormat.channelCount > 0 && hardwareFormat.sampleRate > 0)
        AudioUnitSetProperty(input.audioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                             &streamFormat, sizeof(streamFormat));
    AVAudioFormat *deviceFormat = [input outputFormatForBus:0];
    if (deviceFormat.sampleRate <= 0 || source.firstChannel + source.channelCount > deviceFormat.channelCount) {
        if (error)
            *error = RecorderError(NSLocalizedString(
                @"The input device doesn't provide the expected channels. If you recorded system audio, make sure "
                @"the latest Proxy Audio Device driver is installed.", nil));
        return NO;
    }

    // AAC encoders only accept up to 48 kHz; AVAudioFile converts the sample rate when writing.
    double fileRate = MIN(deviceFormat.sampleRate, 48000.0);
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @(fileRate),
        AVNumberOfChannelsKey: @(source.channelCount),
        AVEncoderBitRateKey: @(source.channelCount == 1 ? 128000 : 192000),
    };
    AVAudioFile *file = [[AVAudioFile alloc] initForWriting:url settings:settings
                                               commonFormat:AVAudioPCMFormatFloat32
                                                interleaved:NO error:error];
    if (!file)
        return NO;
    AVAudioFormat *recordFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:deviceFormat.sampleRate
                                                                                 channels:(AVAudioChannelCount)source.channelCount];
    AVAudioConverter *converter = nil;
    if (![file.processingFormat isEqual:recordFormat]) {
        converter = [[AVAudioConverter alloc] initFromFormat:recordFormat toFormat:file.processingFormat];
        if (!converter) {
            file = nil;
            [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
            if (error)
                *error = RecorderError(NSLocalizedString(@"The recording format isn't supported.", nil));
            return NO;
        }
    }

    _peak = 0;
    _framesWritten = 0;
    _writeFailed = false;
    _paused = false;
    _sampleRate = deviceFormat.sampleRate;

    __weak AudioRecorder *weakSelf = self;
    const NSUInteger firstChannel = source.firstChannel;
    [input installTapOnBus:0 bufferSize:4096 format:deviceFormat block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        AudioRecorder *recorder = weakSelf;
        if (!recorder)
            return;
        AVAudioPCMBuffer *selected = [AudioRecorder bufferBySelectingChannelsFrom:buffer firstChannel:firstChannel
                                                                           format:recordFormat];
        if (!selected)
            return;
        [recorder processBuffer:selected time:when file:file converter:converter];
    }];

    [engine prepare];
    if (![engine startAndReturnError:error]) {
        [input removeTapOnBus:0];
        [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
        return NO;
    }

    _engine = engine;
    _file = file;
    _converter = converter;
    _source = source;
    _fileURL = url;
    _hardwareSampleRate = hardwareFormat.sampleRate;
    _hardwareChannelCount = hardwareFormat.channelCount;
    _streamFormat = streamFormat;
    _configurationObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVAudioEngineConfigurationChangeNotification object:engine queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
                    [weakSelf handleConfigurationChange];
                }];
    return YES;
}

- (void)processBuffer:(AVAudioPCMBuffer *)buffer time:(AVAudioTime *)time file:(AVAudioFile *)file
           converter:(AVAudioConverter *)converter {
    // Buffers already in flight when pausing are dropped so nothing after the pause reaches the file.
    if (_paused)
        return;
    _peak = [AudioRecorder peakOfBuffer:buffer];
    if (_writeFailed)
        return;
    NSError *error = nil;
    AVAudioPCMBuffer *fileBuffer = buffer;
    if (converter) {
        double ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate;
        fileBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:converter.outputFormat
                                                   frameCapacity:(AVAudioFrameCount)ceil(buffer.frameLength * ratio) + 16];
        __block BOOL supplied = NO;
        AVAudioConverterOutputStatus status = [converter convertToBuffer:fileBuffer error:&error
            withInputFromBlock:^AVAudioBuffer *(__unused AVAudioPacketCount count, AVAudioConverterInputStatus *inputStatus) {
                if (supplied) {
                    *inputStatus = AVAudioConverterInputStatus_NoDataNow;
                    return nil;
                }
                supplied = YES;
                *inputStatus = AVAudioConverterInputStatus_HaveData;
                return buffer;
            }];
        if (status == AVAudioConverterOutputStatus_Error)
            fileBuffer = nil;
    }
    if (!fileBuffer || (fileBuffer.frameLength > 0 && ![file writeFromBuffer:fileBuffer error:&error])) {
        _writeFailed = true;
        __weak AudioRecorder *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf failWithError:error ?: RecorderError(NSLocalizedString(@"Writing the recording failed.", nil))];
        });
        return;
    }
    _framesWritten += buffer.frameLength;
    AudioRecorderBufferObserver observer = self.bufferObserver;
    if (observer)
        observer(buffer, time);
}

// The engine stops on every configuration change, including spurious ones right after starting. Resume when the
// device still has the same format; otherwise keep what was recorded and stop.
- (void)handleConfigurationChange {
    if (!_engine)
        return;
    AVAudioInputNode *input = _engine.inputNode;
    AVAudioFormat *hardware = [input inputFormatForBus:0];
    if (hardware.sampleRate == _hardwareSampleRate && hardware.channelCount == _hardwareChannelCount) {
        AudioUnitSetProperty(input.audioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                             &_streamFormat, sizeof(_streamFormat));
        if (_paused || _engine.isRunning || [_engine startAndReturnError:NULL])
            return;
    }
    [self failWithError:RecorderError(NSLocalizedString(
        @"The input device changed its configuration, so the recording was stopped and saved.", nil))];
}

- (void)failWithError:(NSError *)error {
    if (!_engine)
        return;
    [self stop];
    if (self.failureHandler)
        self.failureHandler(error);
}

- (void)pause {
    if (!_engine || _paused)
        return;
    _paused = true;
    [_engine pause];
    _peak = 0;
}

- (BOOL)resumeAndReturnError:(NSError **)error {
    if (!_engine || !_paused)
        return _engine != nil;
    // The device may have changed format while paused; resuming then would record garbled audio.
    AVAudioFormat *hardware = [_engine.inputNode inputFormatForBus:0];
    if (hardware.sampleRate != _hardwareSampleRate || hardware.channelCount != _hardwareChannelCount) {
        if (error)
            *error = RecorderError(NSLocalizedString(
                @"The input device changed its configuration while paused, so the recording can't continue. "
                @"Stop to save it and start a new recording.", nil));
        return NO;
    }
    AudioUnitSetProperty(_engine.inputNode.audioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                         &_streamFormat, sizeof(_streamFormat));
    _paused = false;
    if (![_engine startAndReturnError:error]) {
        _paused = true;
        return NO;
    }
    return YES;
}

- (void)stop {
    if (!_engine)
        return;
    [_engine stop];
    [_engine.inputNode removeTapOnBus:0];
    if (_configurationObserver)
        [[NSNotificationCenter defaultCenter] removeObserver:_configurationObserver];
    _configurationObserver = nil;
    _engine = nil;
    // Releasing the file finalizes the M4A container.
    _file = nil;
    _converter = nil;
    _source = nil;
    _peak = 0;
    _paused = false;
}

- (void)dealloc {
    [self stop];
}
@end
