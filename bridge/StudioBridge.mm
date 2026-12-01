#import "StudioBridge.h"
#include "Engine.hpp"
#include <exception>
#include <memory>
#include <mutex>

static NSDictionary *StudioFailure(NSString *message) {
    return @{ @"success": @NO, @"error": message ?: @"The operation could not be completed." };
}

@implementation StudioBridge {
    dispatch_queue_t _queue;
    std::mutex _mutex;
    std::shared_ptr<Studio::Engine> _engine;
    NSString *_resources;
    NSString *_workspace;
    bool _busy;
    bool _cancelRequested;
}
- (instancetype)initWithResources:(NSString *)resources workspace:(NSString *)workspace {
    if ((self = [super init])) {
        _resources = [resources copy];
        _workspace = [workspace copy];
        _queue = dispatch_queue_create("org.polyform.studio.core", DISPATCH_QUEUE_SERIAL);
        _busy = false;
        _cancelRequested = false;
    }
    return self;
}
- (BOOL)busy { std::lock_guard<std::mutex> lock(_mutex); return _busy; }
- (void)cancel {
    // Linearize signal delivery with admission. An old delayed cancellation
    // cannot cross the boundary into a newly accepted job.
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_busy) return;
    _cancelRequested = true;
    if (_engine) _engine->cancel();
}
- (BOOL)submit:(NSDictionary<NSString *,id> *)request progress:(StudioProgressBlock)progress completion:(StudioCompletionBlock)completion {
    { std::lock_guard<std::mutex> lock(_mutex); if (_busy) return NO;
      _busy = true; _cancelRequested = false;
      if (_engine) _engine->prepare_operation(); }
    NSError *error = nil;
    if (![NSJSONSerialization isValidJSONObject:request]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            { std::lock_guard<std::mutex> lock(self->_mutex); self->_busy = false; }
            completion(StudioFailure(@"Invalid operation data."));
        });
        return YES;
    }
    NSMutableDictionary *compactRequest = [request mutableCopy];
    if (compactRequest[@"binary_mesh"] == nil) compactRequest[@"binary_mesh"] = @YES;
    NSData *json = [NSJSONSerialization dataWithJSONObject:compactRequest options:0 error:&error];
    if (!json) {
        dispatch_async(dispatch_get_main_queue(), ^{
            { std::lock_guard<std::mutex> lock(self->_mutex); self->_busy = false; }
            completion(StudioFailure(error.localizedDescription));
        });
        return YES;
    }
    // NSData owns a snapshot: callers may change Swift state while work runs.
    dispatch_async(_queue, ^{
        NSDictionary *response;
        try {
            std::shared_ptr<Studio::Engine> engine;
            { std::lock_guard<std::mutex> lock(self->_mutex); engine = self->_engine; }
            if (!engine) {
                engine = std::make_shared<Studio::Engine>(self->_resources.UTF8String, self->_workspace.UTF8String);
                { std::lock_guard<std::mutex> lock(self->_mutex); self->_engine = engine; }
            }
            bool canceled;
            { std::lock_guard<std::mutex> lock(self->_mutex); canceled = self->_cancelRequested; }
            if (canceled) {
                response = @{ @"success": @NO, @"canceled": @YES, @"error": @"Operation canceled before it started." };
            } else {
                const std::string input(static_cast<const char *>(json.bytes), json.length);
                const std::string output = engine->execute(input, [progress](int percent, const std::string& value) {
                    NSString *message = [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding] ?: @"";
                    dispatch_async(dispatch_get_main_queue(), ^{ progress(percent, message); });
                });
                NSData *data = [NSData dataWithBytes:output.data() length:output.size()];
                NSError *decodeError = nil;
                id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:&decodeError];
                response = [decoded isKindOfClass:NSDictionary.class] ? decoded : StudioFailure(decodeError.localizedDescription ?: @"Invalid engine response.");
            }
        } catch (const std::exception& exception) {
            response = StudioFailure([NSString stringWithUTF8String:exception.what()]);
        } catch (...) {
            response = StudioFailure(@"An unexpected engine error occurred. Your previous saved project is retained.");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            { std::lock_guard<std::mutex> lock(self->_mutex); self->_busy = false; }
            completion(response);
        });
    });
    return YES;
}
@end
