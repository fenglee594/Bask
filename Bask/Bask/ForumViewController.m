#import "ForumViewController.h"
#import <WebKit/WebKit.h>
#import "ForumManager.h"
#import <AppTrackingTransparency/AppTrackingTransparency.h>

@interface ForumViewController () <WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler>

@property (nonatomic, strong) WKWebView *forumWebView;

@end

@implementation ForumViewController

- (void)viewIsAppearing:(BOOL)animated {
    [super viewIsAppearing:animated];
    if (self.forumWebView) {
        return;
    }

    NSURL *indexURL = [NSBundle.mainBundle URLForResource:@"index" withExtension:@"html" subdirectory:@"webres/bask"];
    if (!indexURL) {
        NSLog(@"Missing bundled forum resource: webres/bask/index.html");
        return;
    }

    WKUserContentController *userContentController = [[WKUserContentController alloc] init];
    [userContentController addScriptMessageHandler:self name:@"sendWebMessage"];

    UIEdgeInsets insets = self.view.safeAreaInsets;
    NSString *scriptSource = [NSString stringWithFormat:@"window.statusBarHeight = %@; window.bottomHeight = %@;",
                              @(insets.top), @(insets.bottom)];
    WKUserScript *userScript = [[WKUserScript alloc] initWithSource:scriptSource
                                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                forMainFrameOnly:NO];
    [userContentController addUserScript:userScript];

    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.userContentController = userContentController;
    configuration.allowsInlineMediaPlayback = YES;
    configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    [configuration.preferences setValue:@YES forKey:@"allowFileAccessFromFileURLs"];

    self.forumWebView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:configuration];
    self.forumWebView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.forumWebView.allowsBackForwardNavigationGestures = NO;
    self.forumWebView.UIDelegate = self;
    self.forumWebView.navigationDelegate = self;
    self.forumWebView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.forumWebView];
    [self.forumWebView loadFileURL:indexURL allowingReadAccessToURL:indexURL.URLByDeletingLastPathComponent];

    NSString *trackingUsageDescription = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSUserTrackingUsageDescription"];
    if (trackingUsageDescription.length > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self requestTrackingAuthorization:^(int status) {
                // 处理追踪授权状态
            }];
        });
    }
}

- (void)requestTrackingAuthorization:(void(^)(int))completion {
    if (@available(iOS 14, *)) {
        [ATTrackingManager requestTrackingAuthorizationWithCompletionHandler:^(ATTrackingManagerAuthorizationStatus status) {
            switch (status) {
                case ATTrackingManagerAuthorizationStatusAuthorized:
                    completion(1);
                    break;
                case ATTrackingManagerAuthorizationStatusDenied:
                    completion(2);
                    break;
                case ATTrackingManagerAuthorizationStatusRestricted:
                    completion(4);
                    break;
                case ATTrackingManagerAuthorizationStatusNotDetermined:
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [self requestTrackingAuthorization:completion];
                    });
                    break;
            }
        }];
    } else {
        completion(1);
    }
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage*)message {
    if (![message.name isEqualToString:@"sendWebMessage"]) {
        return;
    }
    
    NSData *data = [message.body dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) {
        return;
    }
    
    NSDictionary *info = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL];
    NSString *actionName = [NSString stringWithFormat:@"%@", info[@"action_name"]];
    
    if ([actionName isEqualToString:@"pay_action"]) {
        // 处理支付请求
        [[ForumManager sharedInstance] startTransactionWithDetails:info];
    } else if ([actionName isEqualToString:@"webView_load_finished"]) {
        // 处理WebView加载完成
        [ForumManager sharedInstance].transactionResultHandler = ^(BOOL success, NSDictionary * _Nullable productInfo, NSError * _Nullable error) {
            [self handlePaymentResult:success productInfo:productInfo error:error];
        };
    }
}

- (void)handlePaymentResult:(BOOL)success productInfo:(NSDictionary *)productInfo error:(NSError *)error {
    NSDictionary *responseInfo;
    
    if (success) {
        responseInfo = @{
            @"action_name": @"pay_action",
            @"data": @{
                @"code": @"pay_success",
                @"order_id": productInfo[@"order_id"] ?: @"",
                @"transaction_id": productInfo[@"transaction_id"] ?: @"",
                @"receipt_data": productInfo[@"receipt_data"] ?: @"",
                @"price": productInfo[@"price"] ?: @(0),
                @"originalPrice": productInfo[@"originalPrice"] ?: @(0),
            }
        };
    } else {
        responseInfo = @{
            @"action_name": @"pay_action",
            @"data": @{
                @"code": @"pay_failed",
                @"order_id": productInfo[@"order_id"] ?: @"",
                @"error_message": error.localizedDescription ?: @"",
                @"error_code": @(error.code),
            }
        };
    }
    
    NSData *data = [NSJSONSerialization dataWithJSONObject:responseInfo options:NSJSONWritingFragmentsAllowed error:NULL];
    if (data) {
        NSString *javaScript = [NSString stringWithFormat:@"sendClientMessage('%@')", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.forumWebView evaluateJavaScript:javaScript completionHandler:nil];
        });
    }
}

@end
