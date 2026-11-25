#import "av_video.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>

// Keep one pending surface. Encoding runs on Sunshine's capture thread, so a
// slow encoder cannot build a FIFO of stale desktop frames on the output queue.
@interface MDFrameSource : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, readonly) NSCondition *condition;
@property(nonatomic) CMSampleBufferRef pending;
@property(nonatomic) BOOL stopped;
@end

@implementation MDFrameSource
- (instancetype)init {
  if ((self = [super init])) _condition = [NSCondition new];
  return self;
}

- (void)dealloc {
  if (_pending) CFRelease(_pending);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  [_condition lock];
  _stopped = YES;
  [_condition signal];
  [_condition unlock];
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
  if (!CMSampleBufferGetImageBuffer(sample)) return;
  NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, NO);
  NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
  if (!status || status.integerValue != SCFrameStatusComplete) return;
  [_condition lock];
  if (_pending) CFRelease(_pending);
  _pending = (CMSampleBufferRef)CFRetain(sample);
  [_condition signal];
  [_condition unlock];
}
@end

bool captureScreenKit(AVVideo *video, FrameCallbackBlock callback) {
  if (@available(macOS 14.0, *)) {
    // Preserve the existing 10-bit color path for HDR sessions.
    if (video.pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) return false;
    dispatch_semaphore_t listed = dispatch_semaphore_create(0);
    __block SCDisplay *display = nil;
    CGDirectDisplayID displayID = video.displayID;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
      completionHandler:^(SCShareableContent *content, NSError *error) {
        for (SCDisplay *candidate in content.displays) {
          if (candidate.displayID == displayID) { display = candidate; break; }
        }
        dispatch_semaphore_signal(listed);
      }];
    if (dispatch_semaphore_wait(listed, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) || !display) return false;
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = video.frameWidth;
    config.height = video.frameHeight;
    config.minimumFrameInterval = video.minFrameDuration;
    config.pixelFormat = video.pixelFormat;
    config.preservesAspectRatio = YES;
    config.showsCursor = YES;
    config.queueDepth = 5;
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    MDFrameSource *source = [MDFrameSource new];
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:source];
    dispatch_queue_attr_t priority = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_t queue = dispatch_queue_create("meetdesk.screen.frames", priority);
    if (![stream addStreamOutput:source type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:NULL]) return false;
    [stream startCaptureWithCompletionHandler:^(NSError *error) {
      if (error) [source stream:stream didStopWithError:error];
    }];
    bool finished = false;
    bool received = false;
    NSDate *firstFrameDeadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while (!finished) {
      @autoreleasepool {
        [source.condition lock];
        if (!source.pending && !source.stopped)
          [source.condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        CMSampleBufferRef sample = source.pending;
        source.pending = NULL;
        BOOL stopped = source.stopped;
        [source.condition unlock];
        if (sample) {
          received = true;
          finished = !callback(sample);
          CFRelease(sample);
        } else if (stopped || (!received && firstFrameDeadline.timeIntervalSinceNow <= 0)) {
          break;
        } else if (received) {
          finished = !callback(NULL); // Poll for shutdown or a display switch while idle.
        }
      }
    }
    [stream stopCaptureWithCompletionHandler:nil];
    return finished;
  }
  return false;
}
