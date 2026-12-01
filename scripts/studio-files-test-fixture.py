#!/usr/bin/env python3
"""Install an independent, writable Apple Files destination on one test simulator."""
import argparse
from pathlib import Path
import platform
import plistlib
import subprocess


APP_ID = "org.polyform.StudioQAFiles"
APP_NAME = "Studio QA Files"
SOURCE = """
#import <UIKit/UIKit.h>

@interface StudioFilesFixture : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation StudioFilesFixture
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
}
@end

@interface StudioFilesFixtureApp : UIResponder <UIApplicationDelegate>
@end
@implementation StudioFilesFixtureApp
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(StudioFilesFixtureApp.class));
    }
}
"""


def provision(simulator, output):
    def run(*command):
        return subprocess.run(command, check=True, capture_output=True, text=True).stdout.strip()

    app = output / "StudioQAFiles.app"
    app.mkdir(parents=True, exist_ok=True)
    source = output / "StudioFilesFixture.m"
    source.write_text(SOURCE, encoding="utf-8")
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path")
    run("xcrun", "--sdk", "iphonesimulator", "clang", "-fobjc-arc", "-isysroot", sdk,
        "-target", f"{platform.machine()}-apple-ios26.0-simulator",
        "-framework", "UIKit", "-framework", "Foundation", str(source), "-o", str(app / "StudioQAFiles"))
    info = {
        "CFBundleIdentifier": APP_ID, "CFBundleExecutable": "StudioQAFiles",
        "CFBundleName": APP_NAME, "CFBundleDisplayName": APP_NAME,
        "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        "MinimumOSVersion": "26.0", "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
        "UIDeviceFamily": [2], "UIFileSharingEnabled": True, "LSSupportsOpeningDocumentsInPlace": True,
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UISceneConfigurations": {
            "UIWindowSceneSessionRoleApplication": [{
                "UISceneConfigurationName": "Fixture", "UISceneDelegateClassName": "StudioFilesFixture",
            }],
        }},
    }
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    run("codesign", "--force", "--sign", "-", str(app))
    run("xcrun", "simctl", "bootstatus", simulator, "-b")
    run("xcrun", "simctl", "install", simulator, str(app))
    container = Path(run("xcrun", "simctl", "get_app_container", simulator, APP_ID, "data"))
    documents = container / "Documents"
    documents.mkdir(exist_ok=True)
    (documents / "About these files.txt").write_text("Independent simulator Files destination.\n", encoding="utf-8")
    run("xcrun", "simctl", "launch", simulator, APP_ID)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("simulator")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    provision(args.simulator, args.output)
