#import "../ProxyAudioDeviceSettings/AudioRecorder.h"
#include <cmath>
#include <iostream>
#include <stdexcept>

namespace {
void require(bool condition, const char *message) {
    if (!condition)
        throw std::runtime_error(message);
}
}

int main() {
    @autoreleasepool {
        try {
            NSArray *sources = [AudioRecorder sourcesForDevices:@[
                @{@"uid": @"BuiltInMic", @"name": @"MacBook Pro Microphone", @"inputChannels": @1},
                @{@"uid": @"ProxyAudioDevice_UID", @"name": @"Proxy Audio Device", @"inputChannels": @4},
                @{@"uid": @"Interface", @"name": @"USB Interface", @"inputChannels": @8},
            ]];
            require(sources.count == 4, "The proxy device must offer two system sources next to each microphone");
            RecordingSource *before = sources[0], *after = sources[1], *mic = sources[2], *interface = sources[3];
            require(before.kind == RecordingSourceKindSystemBeforeEqualizer && before.firstChannel == 0
                        && before.channelCount == 2,
                    "Pre-EQ system audio must use loopback channels 1-2");
            require(after.kind == RecordingSourceKindSystemAfterEqualizer && after.firstChannel == 2
                        && after.channelCount == 2,
                    "Post-EQ system audio must use loopback channels 3-4");
            require(mic.kind == RecordingSourceKindMicrophone && mic.channelCount == 1,
                    "A mono microphone must be recorded in mono");
            require(interface.channelCount == 2 && interface.firstChannel == 0,
                    "Multichannel interfaces must record their first stereo pair");
            require(![before.identifier isEqualToString:after.identifier],
                    "Both system sources need distinct identifiers");

            NSArray *oldDriver = [AudioRecorder sourcesForDevices:@[
                @{@"uid": @"ProxyAudioDevice_UID", @"name": @"Proxy Audio Device", @"inputChannels": @0},
            ]];
            require(oldDriver.count == 0, "A driver without loopback channels must not offer system audio");

            AVAudioFormat *stereo = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
            AVAudioChannelLayout *quadLayout =
                [AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_DiscreteInOrder | 4];
            AVAudioFormat *quadInterleaved = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                              sampleRate:48000 interleaved:YES
                                                                           channelLayout:quadLayout];
            AVAudioPCMBuffer *quad = [[AVAudioPCMBuffer alloc] initWithPCMFormat:quadInterleaved frameCapacity:3];
            quad.frameLength = 3;
            for (int frame = 0; frame < 3; frame++)
                for (int channel = 0; channel < 4; channel++)
                    quad.floatChannelData[0][frame * 4 + channel] = (channel + 1) * 0.1f + frame * 0.01f;
            AVAudioPCMBuffer *post = [AudioRecorder bufferBySelectingChannelsFrom:quad firstChannel:2 format:stereo];
            require(post.frameLength == 3 && std::fabs(post.floatChannelData[0][1] - 0.31f) < 1e-6
                        && std::fabs(post.floatChannelData[1][2] - 0.42f) < 1e-6,
                    "Interleaved channels 3-4 must become the stereo recording");
            require(std::fabs([AudioRecorder peakOfBuffer:post] - 0.42f) < 1e-6, "Peak must be the loudest sample");
            require([AudioRecorder bufferBySelectingChannelsFrom:quad firstChannel:3 format:stereo] == nil,
                    "Selecting past the last channel must fail");

            AVAudioFormat *quadPlanar = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000
                                                                           channelLayout:quadLayout];
            AVAudioPCMBuffer *planar = [[AVAudioPCMBuffer alloc] initWithPCMFormat:quadPlanar frameCapacity:2];
            planar.frameLength = 2;
            for (int channel = 0; channel < 4; channel++)
                for (int frame = 0; frame < 2; frame++)
                    planar.floatChannelData[channel][frame] = -(channel + 1) * 0.2f;
            AVAudioPCMBuffer *pre = [AudioRecorder bufferBySelectingChannelsFrom:planar firstChannel:0 format:stereo];
            require(std::fabs(pre.floatChannelData[0][0] + 0.2f) < 1e-6
                        && std::fabs(pre.floatChannelData[1][1] + 0.4f) < 1e-6,
                    "Non-interleaved channels 1-2 must become the stereo recording");
            require(std::fabs([AudioRecorder peakOfBuffer:pre] - 0.4f) < 1e-6, "Peak must ignore the sign");

            NSDateComponents *components = [[NSDateComponents alloc] init];
            components.year = 2026;
            components.month = 3;
            components.day = 4;
            components.hour = 5;
            components.minute = 6;
            components.second = 7;
            NSDate *date = [[NSCalendar currentCalendar] dateFromComponents:components];
            NSString *name = [RecordingSettings fileNameForSourceName:@"Mic: Left/Right" date:date];
            require([name isEqualToString:@"Recording 2026-03-04 at 05.06.07 - Mic- Left-Right.m4a"],
                    "File names must be dated, M4A, and free of path separators");

            NSURL *recording = [NSURL fileURLWithPath:@"/tmp/rec/Recording 2026-03-04 at 05.06.07 - Mic.m4a"];
            require([[RecordingSettings transcriptURLForRecordingURL:recording].path
                        isEqualToString:@"/tmp/rec/Recording 2026-03-04 at 05.06.07 - Mic.txt"],
                    "Transcripts must sit next to the recording with the same name");
            require([[RecordingSettings transcriptLineWithText:@"Hello." startTime:3723.9]
                        isEqualToString:@"[01:02:03] Hello.\n"],
                    "Transcript lines must start with an hh:mm:ss timestamp");
            require([[RecordingSettings transcriptLineWithText:@"Hi" startTime:-0.2] isEqualToString:@"[00:00:00] Hi\n"],
                    "Transcript timestamps must not go negative");

            require([[RecordingSettings fileNameForUserEnteredName:@"  Team sync: 3/4  "]
                        isEqualToString:@"Team sync- 3-4.m4a"],
                    "Typed names must be trimmed, made path-safe and saved as M4A");
            require([[RecordingSettings fileNameForUserEnteredName:@"Interview.M4A"] isEqualToString:@"Interview.m4a"]
                        && [[RecordingSettings fileNameForUserEnteredName:@".hidden"] isEqualToString:@"hidden.m4a"],
                    "Typed names must not double the extension or create hidden files");
            require([RecordingSettings fileNameForUserEnteredName:@" . "] == nil,
                    "Empty names must fall back to the default");
            NSURL *scratch = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                                        stringByAppendingPathComponent:[NSUUID UUID].UUIDString]];
            [[NSFileManager defaultManager] createDirectoryAtURL:scratch withIntermediateDirectories:YES attributes:nil
                                                           error:NULL];
            require([[RecordingSettings availableRecordingURLInDirectory:scratch fileName:@"Talk.m4a"].lastPathComponent
                        isEqualToString:@"Talk.m4a"],
                    "Unused names must be kept");
            [[NSData data] writeToURL:[scratch URLByAppendingPathComponent:@"Talk.m4a"] atomically:NO];
            [[NSData data] writeToURL:[scratch URLByAppendingPathComponent:@"Talk 2.txt"] atomically:NO];
            require([[RecordingSettings availableRecordingURLInDirectory:scratch fileName:@"Talk.m4a"].lastPathComponent
                        isEqualToString:@"Talk 3.m4a"],
                    "Existing recordings and transcripts must never be overwritten");
            [[NSFileManager defaultManager] removeItemAtURL:scratch error:NULL];

            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            id saved = [defaults objectForKey:@"RecordingsDirectory"];
            [RecordingSettings setRecordingsDirectory:nil];
            require([[RecordingSettings recordingsDirectory].path hasSuffix:@"/Documents/Recordings"],
                    "Recordings must default to ~/Documents/Recordings");
            [RecordingSettings setRecordingsDirectory:[NSURL fileURLWithPath:@"/tmp/proxy-recordings" isDirectory:YES]];
            require([[RecordingSettings recordingsDirectory].path isEqualToString:@"/tmp/proxy-recordings"],
                    "A chosen recordings folder must be remembered");
            if (saved)
                [defaults setObject:saved forKey:@"RecordingsDirectory"];
            else
                [defaults removeObjectForKey:@"RecordingsDirectory"];

            std::cout << "Recording tests passed\n";
            return 0;
        } catch (const std::exception &error) {
            std::cerr << "Recording test failed: " << error.what() << '\n';
            return 1;
        }
    }
}
