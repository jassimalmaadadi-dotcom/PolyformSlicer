#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
typedef void (^StudioProgressBlock)(NSInteger percent, NSString *message);
typedef void (^StudioCompletionBlock)(NSDictionary<NSString *, id> *result);

// Owns one engine on one serial worker. No C++ types, exceptions, global paths
// or blocking worker waits escape into Swift. Call submit from the main actor.
@interface StudioBridge : NSObject
- (instancetype)initWithResources:(NSString *)resources workspace:(NSString *)workspace;
- (BOOL)submit:(NSDictionary<NSString *, id> *)request
      progress:(StudioProgressBlock)progress
    completion:(StudioCompletionBlock)completion;
// May be called on any thread. Only an admitted operation is affected.
// Running slicing is interruptible; import/save/profile operations finish atomically.
- (void)cancel;
@property(nonatomic, readonly) BOOL busy;
@end
NS_ASSUME_NONNULL_END
