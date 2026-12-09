#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface ClearClassLlamaBridge : NSObject
- (BOOL)loadModelAtPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error;
- (void)unload;
- (nullable NSString *)generate:(NSString *)prompt maxTokens:(NSInteger)maxTokens error:(NSError * _Nullable * _Nullable)error;
- (void)cancel;
@property(nonatomic, readonly) BOOL metalSupported;
@end
NS_ASSUME_NONNULL_END
