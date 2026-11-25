/**
 * @file src/platform/macos/av_video.m
 * @brief Definitions for video capture on macOS.
 */
// local includes
#import "av_video.h"

@implementation AVVideo {
  CGSize _nativeSize;
}

- (id)initWithDisplay:(CGDirectDisplayID)displayID frameRate:(int)frameRate {
  self = [super init];

  CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);
  if (!mode) {
    [self release];
    return nil;
  }

  self.displayID = displayID;
  self.pixelFormat = kCVPixelFormatType_32BGRA;
  self.frameWidth = (int) CGDisplayModeGetPixelWidth(mode);
  self.frameHeight = (int) CGDisplayModeGetPixelHeight(mode);
  _nativeSize = CGSizeMake(self.frameWidth, self.frameHeight);
  self.minFrameDuration = CMTimeMake(1, frameRate);
  CFRelease(mode);
  return self;
}

- (void)dealloc {
  [self.session stopRunning];
  [self.session release];
  [self.videoOutputs release];
  [self.captureCallbacks release];
  [self.captureSignals release];
  [super dealloc];
}

- (void)setFrameWidth:(int)frameWidth frameHeight:(int)frameHeight {
  self.frameWidth = frameWidth;
  self.frameHeight = frameHeight;
}

- (dispatch_semaphore_t)capture:(FrameCallbackBlock)frameCallback {
  @synchronized(self) {
    if (!self.session) {
      AVCaptureSession *session = [[AVCaptureSession alloc] init];
      AVCaptureScreenInput *input = [[AVCaptureScreenInput alloc] initWithDisplayID:self.displayID];
      input.minFrameDuration = self.minFrameDuration;
      if (!input || ![session canAddInput:input]) {
        [input release];
        [session release];
        return nil;
      }
      [session addInput:input];
      [input release];
      self.session = session;
      self.videoOutputs = [[NSMapTable alloc] init];
      self.captureCallbacks = [[NSMapTable alloc] init];
      self.captureSignals = [[NSMapTable alloc] init];
    }
  }
  @synchronized(self.session) {
    AVCaptureVideoDataOutput *videoOutput = [[AVCaptureVideoDataOutput alloc] init];

    AVCaptureScreenInput *input = (AVCaptureScreenInput *)self.session.inputs.firstObject;
    // Reduce the input surface at capture time. The output still enforces the
    // negotiated dimensions and aspect ratio, including letterbox padding.
    input.scaleFactor = MIN(1.0, MIN(self.frameWidth / _nativeSize.width,
                                     self.frameHeight / _nativeSize.height));
    videoOutput.alwaysDiscardsLateVideoFrames = YES;
    [videoOutput setVideoSettings:@{
      (NSString *) kCVPixelBufferPixelFormatTypeKey: [NSNumber numberWithUnsignedInt:self.pixelFormat],
      (NSString *) kCVPixelBufferWidthKey: [NSNumber numberWithInt:self.frameWidth],
      (NSString *) kCVPixelBufferHeightKey: [NSNumber numberWithInt:self.frameHeight],
      (NSString *) AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
    }];

    dispatch_queue_attr_t qos = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_t recordingQueue = dispatch_queue_create("videoCaptureQueue", qos);
    [videoOutput setSampleBufferDelegate:self queue:recordingQueue];
    dispatch_release(recordingQueue);

    if ([self.session canAddOutput:videoOutput]) {
      [self.session addOutput:videoOutput];
    } else {
      [videoOutput release];
      return nil;
    }

    AVCaptureConnection *videoConnection = [videoOutput connectionWithMediaType:AVMediaTypeVideo];
    dispatch_semaphore_t signal = dispatch_semaphore_create(0);

    @synchronized(self) {
      [self.videoOutputs setObject:videoOutput forKey:videoConnection];
      [self.captureCallbacks setObject:[[frameCallback copy] autorelease] forKey:videoConnection];
      [self.captureSignals setObject:signal forKey:videoConnection];
    }
    [videoOutput release];

    [self.session startRunning];

    return signal;
  }
}

- (void)captureOutput:(AVCaptureOutput *)captureOutput
  didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection *)connection {
  FrameCallbackBlock callback;
  @synchronized(self) {
    callback = [self.captureCallbacks objectForKey:connection];
  }

  if (callback != nil) {
    if (!callback(sampleBuffer)) {
      @synchronized(self) {
        [self.captureCallbacks removeObjectForKey:connection];
        // stopRunning can wait for the delegate queue to drain.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          AVCaptureVideoDataOutput *output;
          dispatch_semaphore_t signal;
          @synchronized(self) {
            output = [[self.videoOutputs objectForKey:connection] retain];
            signal = [self.captureSignals objectForKey:connection];
            [self.videoOutputs removeObjectForKey:connection];
            [self.captureSignals removeObjectForKey:connection];
          }
          @synchronized(self.session) {
            [self.session removeOutput:output];
            if (!self.session.outputs.count) [self.session stopRunning];
          }
          [output release];
          dispatch_semaphore_signal(signal);
        });
      }
    }
  }
}

@end
