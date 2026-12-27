#import "FBLLaunchObserver.h"

#import <UIKit/UIKit.h>

static BOOL observing = NO;

@implementation FBLLaunchObserver

+ (void)load {
  observing = YES;
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(applicationDidFinishLaunching)
                                               name:UIApplicationDidFinishLaunchingNotification
                                             object:nil];
}

+ (BOOL)isObserving {
  return observing;
}

+ (void)applicationDidFinishLaunching {
  // LaunchRecovery.swift. The Swift code depends on this class, so it can only
  // be reached by name.
  Class recovery = NSClassFromString(@"FBLLaunchRecovery");
  SEL finished = NSSelectorFromString(@"applicationDidFinishLaunching");
  if ([recovery respondsToSelector:finished]) {
    ((void (*)(id, SEL))[recovery methodForSelector:finished])(recovery, finished);
  }
}

@end
