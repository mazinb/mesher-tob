#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>

NS_ASSUME_NONNULL_BEGIN
// A failed graph is stopped and must be discarded. Only call HMStopMicrophone
// after a successful HMStartMicrophone.
FOUNDATION_EXPORT NSString * _Nullable HMStartMicrophone(AVAudioEngine *engine,
    SFSpeechAudioBufferRecognitionRequest *request);
FOUNDATION_EXPORT void HMStopMicrophone(AVAudioEngine *engine);
NS_ASSUME_NONNULL_END
