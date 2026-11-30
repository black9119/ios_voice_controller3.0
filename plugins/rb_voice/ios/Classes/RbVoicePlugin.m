#import "RbVoicePlugin.h"

#import "rb_wsola.h"

#import <AVFoundation/AVFoundation.h>
#import <Flutter/Flutter.h>

@implementation RbVoicePlugin {
  FlutterMethodChannel *_channel;
  AVAudioEngine *_engine;
  rb_wsola *_shifter;
  BOOL _running;
  double _pitch;
  int16_t *_in16;
  int16_t *_out16;
  int _cap;
  int _sampleRate;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"rb_voice"
                                  binaryMessenger:[registrar messenger]];
  RbVoicePlugin *instance = [[RbVoicePlugin alloc] init];
  instance->_channel = channel;
  instance->_pitch = 8.0;
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"enable"]) {
    NSNumber *pitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    BOOL ok = [self startEngine];
    result(@(ok ? _sampleRate : 0));
  } else if ([call.method isEqualToString:@"setPitch"]) {
    NSNumber *pitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    if (_shifter) {
      rb_wsola_set_pitch(_shifter, (float)_pitch);
    }
    result(nil);
  } else if ([call.method isEqualToString:@"stop"]) {
    [self stopEngine];
    result(nil);
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (BOOL)startEngine {
  if (_running) return YES;

  NSError *err = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  [session setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeVoiceChat
                options:AVAudioSessionCategoryOptionAllowBluetooth
                  error:&err];
  [session setPreferredSampleRate:48000.0 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  [session setActive:YES error:&err];

  _engine = [[AVAudioEngine alloc] init];
  if (!_engine) return NO;

  AVAudioInputNode *input = [_engine inputNode];
  AVAudioFormat *fmt = [input inputFormatForBus:0];
  if (!fmt || fmt.channelCount == 0 || fmt.sampleRate <= 0) {
    _engine = nil;
    return NO;
  }

  if (_shifter) {
    rb_wsola_destroy(_shifter);
  }
  _sampleRate = (int)fmt.sampleRate;
  _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
  if (!_shifter) {
    _engine = nil;
    return NO;
  }

  _cap = 4096;
  _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));

  __weak RbVoicePlugin *weakSelf = self;
  [input installTapOnBus:0
               bufferSize:480
                   format:fmt
                    block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    @autoreleasepool {
      RbVoicePlugin *strong = weakSelf;
      if (!strong || !strong->_running) return;
      [strong handleBuffer:buffer];
    }
  }];

  [_engine prepare];
  _running = YES;
  [_engine startAndReturnError:&err];
  if (err) {
    [input removeTapOnBus:0];
    _engine = nil;
    _running = NO;
    if (_shifter) {
      rb_wsola_destroy(_shifter);
      _shifter = NULL;
    }
    return NO;
  }
  return YES;
}

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
  if (!_shifter) return;
  int frames = (int)buffer.frameLength;
  if (frames <= 0) return;
  if (!buffer.floatChannelData) return;
  const float *src = buffer.floatChannelData[0];

  if (frames > _cap) {
    int newCap = frames * 2;
    int16_t *a = (int16_t *)realloc(_in16, (size_t)newCap * sizeof(int16_t));
    int16_t *b = (int16_t *)realloc(_out16, (size_t)newCap * sizeof(int16_t));
    if (!a || !b) return;
    _in16 = a;
    _out16 = b;
    _cap = newCap;
  }

  for (int i = 0; i < frames; i++) {
    float v = src[i];
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    _in16[i] = (int16_t)(v * 32767.0f);
  }

  int outFrames = rb_wsola_process(_shifter, _in16, frames, _out16);
  if (outFrames <= 0) return;

  NSData *payload = [NSData dataWithBytes:_out16
                                   length:(NSUInteger)outFrames * sizeof(int16_t)];
  dispatch_async(dispatch_get_main_queue(), ^{
    FlutterMethodChannel *ch = self->_channel;
    if (ch) {
      [ch invokeMethod:@"pcm" arguments:payload];
    }
  });
}

- (void)stopEngine {
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_in16) {
    free(_in16);
    _in16 = NULL;
  }
  if (_out16) {
    free(_out16);
    _out16 = NULL;
  }
  _cap = 0;
  _running = NO;
}

- (void)dealloc {
  [self stopEngine];
}

@end
