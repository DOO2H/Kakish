#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface MPRootListController : PSListController
- (void)updateEnginesNow;
- (void)testDaemonConnection;
- (void)resetAllSettings;
@end
