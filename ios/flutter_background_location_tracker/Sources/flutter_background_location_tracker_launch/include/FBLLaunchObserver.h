#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Continues a route when iOS starts the app again in the background.
///
/// iOS does that for an app without a window, and then no Flutter engine and
/// no plugin exists yet. Only Objective-C can run code at launch without a
/// line in the host app, which is why this class is not written in Swift.
@interface FBLLaunchObserver : NSObject

/// Whether the class was loaded with the app and waits for the end of launch.
/// The plugin reads it, which also keeps a linker from dropping the class.
@property(class, nonatomic, readonly) BOOL isObserving;

@end

NS_ASSUME_NONNULL_END
