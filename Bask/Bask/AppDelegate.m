//
//  AppDelegate.m
//  Bask
//
//  Created by MY on 12/2/26.
//

#import "AppDelegate.h"
#import "ForumViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[ForumViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end
