#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `body`. An Objective-C exception it raises is caught and returned;
/// nil when there was none.
NSException *_Nullable SCCatchException(void (NS_NOESCAPE ^body)(void));

NS_ASSUME_NONNULL_END
