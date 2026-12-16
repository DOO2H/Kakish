#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface MPRootListController : PSListController
- (void)openDownloadsManager;
- (void)updateEnginesNow;
- (void)testDaemonConnection;
- (void)resetAllSettings;
@end
