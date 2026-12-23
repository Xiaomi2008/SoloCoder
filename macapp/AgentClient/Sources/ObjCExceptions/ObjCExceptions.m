#import "ObjCExceptions.h"

NSException *_Nullable SCCatchException(void (NS_NOESCAPE ^body)(void)) {
    @try {
        body();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}
