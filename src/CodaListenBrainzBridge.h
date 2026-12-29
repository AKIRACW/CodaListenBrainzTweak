#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Objective-C bridge consumed by the SwiftUI settings/stats screens.
@interface CodaLBManager : NSObject
+ (instancetype)shared NS_SWIFT_NAME(lbShared());
@property (nonatomic) BOOL isEnabled;
@property (nonatomic) BOOL playingNowEnabled;
@property (nonatomic) BOOL logEnabled;
@property (nonatomic) BOOL showFloatingButton;
@property (nonatomic) double thresholdPercent;
@property (nonatomic, copy, readonly) NSString *token;
@property (nonatomic, copy, readonly) NSString *userName;
@property (nonatomic, copy, readonly) NSString *statusText;
@property (nonatomic, copy, readonly) NSString *logsText;
- (void)clearLogs;
- (void)validateAndSaveToken:(NSString *)token completion:(void (^)(BOOL ok, NSString *message))completion;
- (void)settingsDidClose;
@end

NS_ASSUME_NONNULL_END