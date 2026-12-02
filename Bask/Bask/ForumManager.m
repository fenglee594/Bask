#import "ForumManager.h"
#import <StoreKit/StoreKit.h>

typedef NS_ENUM(NSInteger, TransactionState) {
    TransactionStateIdle,
    TransactionStateFetchingProduct,
    TransactionStateProcessing,
    TransactionStateCompleted,
    TransactionStateFailed
};

@interface ForumManager () <SKPaymentTransactionObserver, SKProductsRequestDelegate>

@property (nonatomic, strong) NSDictionary *activeTransactionDetails;
@property (nonatomic, strong) NSMutableDictionary *pendingTransactions;
@property (nonatomic, assign) TransactionState currentState;
@property (nonatomic, strong) SKProductsRequest *activeRequest;

@end

@implementation ForumManager

static ForumManager *sharedInstance = nil;

+ (ForumManager *)sharedInstance {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[self alloc] init];
    });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self setupInitialState];
        [self loadPendingTransactions];
    }
    return self;
}

- (void)setupInitialState {
    self.currentState = TransactionStateIdle;
    self.pendingTransactions = [NSMutableDictionary dictionary];
    [[SKPaymentQueue defaultQueue] addTransactionObserver:self];
}

- (void)loadPendingTransactions {
    NSString *storagePath = [self storageFilePath];
    NSData *storedData = [NSData dataWithContentsOfFile:storagePath];
    
    if (storedData) {
        NSDictionary *loadedData = [NSJSONSerialization JSONObjectWithData:storedData
                                                                     options:NSJSONReadingMutableContainers
                                                                       error:nil];
        [self.pendingTransactions addEntriesFromDictionary:loadedData ?: @{}];
    }
}

- (NSString *)storageFilePath {
    NSString *documentsDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                   NSUserDomainMask,
                                                                   YES) firstObject];
    return [documentsDir stringByAppendingPathComponent:@"TransactionState.json"];
}

- (void)savePendingTransactions {
    if (self.pendingTransactions.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:[self storageFilePath] error:nil];
        return;
    }
    
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.pendingTransactions
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    
    if (data) {
        [data writeToFile:[self storageFilePath] atomically:YES];
    }
}

- (void)startTransactionWithDetails:(NSDictionary *)details {
    self.activeTransactionDetails = details;
    self.currentState = TransactionStateFetchingProduct;
    
    [self persistActiveTransaction];
    
    NSString *productID = details[@"product_id"];
    if (!productID || ![SKPaymentQueue canMakePayments]) {
        [self handleTransactionFailureWithError:[NSError errorWithDomain:@"TransactionError"
                                                                     code:1001
                                                                 userInfo:@{NSLocalizedDescriptionKey: @"Transaction not supported"}]];
        return;
    }
    
    NSSet *productIdentifiers = [NSSet setWithObject:productID];
    self.activeRequest = [[SKProductsRequest alloc] initWithProductIdentifiers:productIdentifiers];
    self.activeRequest.delegate = self;
    [self.activeRequest start];
}

- (void)persistActiveTransaction {
    if (self.activeTransactionDetails) {
        [[NSUserDefaults standardUserDefaults] setObject:self.activeTransactionDetails
                                                forKey:@"ActiveTransaction"];
    }
}

- (void)clearActiveTransaction {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ActiveTransaction"];
    self.activeTransactionDetails = nil;
}

- (void)handleTransactionSuccessWithResult:(NSDictionary *)result {
    self.currentState = TransactionStateCompleted;
    [self clearActiveTransaction];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.transactionResultHandler) {
            self.transactionResultHandler(YES, result, nil);
        }
    });
}

- (void)handleTransactionFailureWithError:(NSError *)error {
    self.currentState = TransactionStateFailed;
    [self clearActiveTransaction];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.transactionResultHandler) {
            self.transactionResultHandler(NO, self.activeTransactionDetails, error);
        }
    });
}

#pragma mark - SKProductsRequestDelegate

- (void)productsRequest:(SKProductsRequest *)request didReceiveResponse:(SKProductsResponse *)response {
    self.activeRequest = nil;
    
    NSString *targetProductID = self.activeTransactionDetails[@"product_id"];
    SKProduct *foundProduct = nil;
    
    for (SKProduct *product in response.products) {
        if ([product.productIdentifier isEqualToString:targetProductID]) {
            foundProduct = product;
            break;
        }
    }
    
    if (foundProduct) {
        self.currentState = TransactionStateProcessing;
        SKMutablePayment *payment = [SKMutablePayment paymentWithProduct:foundProduct];
        [[SKPaymentQueue defaultQueue] addPayment:payment];
    } else {
        [self handleTransactionFailureWithError:[NSError errorWithDomain:@"TransactionError"
                                                                     code:1002
                                                                 userInfo:@{NSLocalizedDescriptionKey: @"Product not found"}]];
    }
}

- (void)request:(SKRequest *)request didFailWithError:(NSError *)error {
    if (request == self.activeRequest) {
        self.activeRequest = nil;
        [self handleTransactionFailureWithError:error];
    }
}

#pragma mark - SKPaymentTransactionObserver

- (void)paymentQueue:(SKPaymentQueue *)queue updatedTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
    for (SKPaymentTransaction *transaction in transactions) {
        switch (transaction.transactionState) {
            case SKPaymentTransactionStatePurchased:
            case SKPaymentTransactionStateRestored:
                [self processCompletedTransaction:transaction];
                break;
                
            case SKPaymentTransactionStateFailed:
                [self processFailedTransaction:transaction];
                break;
                
            default:
                break;
        }
    }
}

- (void)processCompletedTransaction:(SKPaymentTransaction *)transaction {
    NSMutableDictionary *transactionDetails = [NSMutableDictionary dictionary];
    [transactionDetails addEntriesFromDictionary:self.activeTransactionDetails ?:
                      [[NSUserDefaults standardUserDefaults] objectForKey:@"ActiveTransaction"] ?: @{}];
    
    transactionDetails[@"transaction_id"] = transaction.transactionIdentifier ?: @"";
    
    NSURL *receiptURL = [[NSBundle mainBundle] appStoreReceiptURL];
    NSData *receiptData = [NSData dataWithContentsOfURL:receiptURL];
    if (receiptData) {
        transactionDetails[@"receipt_data"] = [receiptData base64EncodedStringWithOptions:NSDataBase64EncodingEndLineWithLineFeed];
    }
    
    [self handleTransactionSuccessWithResult:[transactionDetails copy]];
    [[SKPaymentQueue defaultQueue] finishTransaction:transaction];
}

- (void)processFailedTransaction:(SKPaymentTransaction *)transaction {
    NSError *error = transaction.error;
    [self handleTransactionFailureWithError:error];
    if (error.code != SKErrorPaymentCancelled) {
        [self handleTransactionFailureWithError:error];
    } else {
        [self clearActiveTransaction];
    }
    [[SKPaymentQueue defaultQueue] finishTransaction:transaction];
}

@end
