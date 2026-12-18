#import "MicrophoneGuard.h"
#import <os/log.h>
#import <math.h>

static void Cleanup(AVAudioEngine *engine, BOOL installed) {
    @try { [engine stop]; }
    @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "Microphone stop exception: %{private}@", exception.reason);
    }
    if (installed) {
        @try { [engine.inputNode removeTapOnBus:0]; }
        @catch (NSException *exception) {
            os_log_error(OS_LOG_DEFAULT, "Microphone tap removal exception: %{private}@", exception.reason);
        }
    }
}

static BOOL ValidFormat(AVAudioFormat *format) {
    return isfinite(format.sampleRate) && format.sampleRate > 0 && format.channelCount > 0;
}

NSString * _Nullable HMStartMicrophone(AVAudioEngine *engine,
                                       SFSpeechAudioBufferRecognitionRequest *request) {
    BOOL installed = NO;
    @try {
        AVAudioInputNode *input = engine.inputNode;
        AVAudioFormat *hardware = [input inputFormatForBus:0];
        AVAudioFormat *output = [input outputFormatForBus:0];
        os_log_info(OS_LOG_DEFAULT, "Mic hardware rate=%{public}.0f channels=%{public}u; output rate=%{public}.0f channels=%{public}u",
                    hardware.sampleRate, (unsigned)hardware.channelCount,
                    output.sampleRate, (unsigned)output.channelCount);
        if (!ValidFormat(hardware) || !ValidFormat(output) ||
            hardware.sampleRate != output.sampleRate || hardware.channelCount != output.channelCount) {
            return @"The microphone is not ready. Check your audio connection and try again.";
        }

        // Keep the node's native format. A route can still change after validation,
        // so contain Objective-C exceptions here, before they reach Swift.
        __weak SFSpeechAudioBufferRecognitionRequest *weakRequest = request;
        [input installTapOnBus:0 bufferSize:1024 format:nil block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
            [weakRequest appendAudioPCMBuffer:buffer];
        }];
        installed = YES;
        [engine prepare];
        NSError *startError = nil;
        if (![engine startAndReturnError:&startError]) {
            os_log_error(OS_LOG_DEFAULT, "Microphone engine start failed: %{private}@", startError);
            Cleanup(engine, installed);
            return @"Couldn't start the microphone. Try again.";
        }
        return nil;
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "Microphone initialization exception: %{private}@", exception.reason);
        Cleanup(engine, installed);
        return @"The microphone could not be initialized. Check your audio connection and try again.";
    }
}

void HMStopMicrophone(AVAudioEngine *engine) {
    Cleanup(engine, YES);
}
