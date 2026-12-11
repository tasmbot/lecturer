// Isolated end-to-end harness: only updates the disposable test app, never Lecturer.
#import <AppKit/AppKit.h>
#import <Sparkle/Sparkle.h>

static NSURL *resultURL;
static void finish(NSString *message, int status) {
    [message writeToURL:resultURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
    exit(status);
}

@interface TestDriver : NSObject <SPUUserDriver>
@end
@implementation TestDriver
- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)request reply:(void (^)(SUUpdatePermissionResponse *))reply {
    finish(@"unexpected permission prompt", 2);
}
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancel {}
- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)item state:(SPUUserUpdateState *)state reply:(void (^)(SPUUserUpdateChoice))reply { reply(SPUUserUpdateChoiceInstall); }
- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)data {}
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error {}
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))ack { finish(error.description, 2); }
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))ack { finish(error.description, 2); }
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancel {}
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length {}
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length {}
- (void)showDownloadDidStartExtractingUpdate {}
- (void)showExtractionReceivedProgress:(double)progress {}
- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply { reply(SPUUserUpdateChoiceInstall); }
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry {}
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))ack { ack(); }
- (void)dismissUpdateInstallation {}
@end

@interface TestApp : NSObject <NSApplicationDelegate>
@property (strong) SPUUpdater *updater;
@end
@implementation TestApp
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSBundle *bundle = NSBundle.mainBundle;
    if ([[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"2"]) {
        finish(@"updated:2", 0);
    }
    self.updater = [[SPUUpdater alloc] initWithHostBundle:bundle applicationBundle:bundle userDriver:[TestDriver new] delegate:nil];
    NSError *error = nil;
    if (![self.updater startUpdater:&error]) { finish(error.description, 2); }
    [self.updater checkForUpdates];
}
@end

int main(void) {
    @autoreleasepool {
        resultURL = [[NSBundle.mainBundle.bundleURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"result.txt"];
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        TestApp *controller = [TestApp new];
        application.delegate = controller;
        [application run];
    }
    return 0;
}
