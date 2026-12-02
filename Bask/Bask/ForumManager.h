#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ForumManager : NSObject

@property (nonatomic, copy) void(^transactionResultHandler)(BOOL success, NSDictionary * _Nullable result, NSError * _Nullable error);

+ (ForumManager *)sharedInstance;
- (void)startTransactionWithDetails:(NSDictionary *)details;

@end

NS_ASSUME_NONNULL_END
