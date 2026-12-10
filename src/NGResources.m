#import "Bridge.h"
#import <dlfcn.h>
#import <stdlib.h>
#import <unistd.h>

static char kNGResourceAnchor;
static NSString *const kNGDomain = @"com.ning.theseusswitch";

static NSString *NGPrefixFromBinaryPath(NSString *path);
static NSString *NGDynamicJBRootPath(const char *subpath);

static NSString *NGPrefixFromBinaryPath(NSString *path) {
    if (!path.length) return nil;
    for (NSString *suffix in @[@"/Library/MobileSubstrate/DynamicLibraries/TheseusSwitch.dylib",
                               @"/usr/lib/TweakInject/TheseusSwitch.dylib",
                               @"/Library/PreferenceBundles/TheseusSwitchPrefs.bundle/TheseusSwitchPrefs"]) {
        if ([path hasSuffix:suffix]) return [path substringToIndex:path.length - suffix.length];
    }
    for (NSString *marker in @[@"/Library/MobileSubstrate/DynamicLibraries/",
                               @"/usr/lib/TweakInject/",
                               @"/Library/PreferenceBundles/"]) {
        NSRange range = [path rangeOfString:marker];
        if (range.location != NSNotFound) {
            return [path substringToIndex:range.location];
        }
    }
    NSRange jbrootRange = [path rangeOfString:@"/.jbroot-"];
    if (jbrootRange.location != NSNotFound) {
        NSUInteger searchStart = NSMaxRange(jbrootRange);
        NSRange nextSlash = [path rangeOfString:@"/" options:0 range:NSMakeRange(searchStart, path.length - searchStart)];
        if (nextSlash.location != NSNotFound) {
            return [path substringToIndex:nextSlash.location];
        }
    }
    return nil;
}

static NSString *NGDynamicJBRootPath(const char *subpath) {
    typedef const char *(*NGJBRootFn)(const char *);
    static NGJBRootFn jbrootFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        jbrootFn = (NGJBRootFn)dlsym(RTLD_DEFAULT, "jbroot");
    });
    if (!jbrootFn || !subpath) return nil;
    const char *resolved = jbrootFn(subpath);
    return (resolved && resolved[0]) ? [NSString stringWithUTF8String:resolved] : nil;
}

NSString *NGInstallPrefixPath(void) {
    Dl_info info = {0};
    if (dladdr(&kNGResourceAnchor, &info) && info.dli_fname) {
        char resolved[PATH_MAX] = {0};
        if (realpath(info.dli_fname, resolved)) {
            NSString *prefix = NGPrefixFromBinaryPath([NSString stringWithUTF8String:resolved]);
            if (prefix) return prefix;
        }
        NSString *rawPrefix = NGPrefixFromBinaryPath([NSString stringWithUTF8String:info.dli_fname]);
        if (rawPrefix) return rawPrefix;
    }
    NSString *jb = NGDynamicJBRootPath("/");
    if (jb.length > 1 && [jb hasSuffix:@"/"]) jb = [jb substringToIndex:jb.length - 1];
    if (jb.length) return jb;
    if ([NSFileManager.defaultManager fileExistsAtPath:@"/var/jb"]) return @"/var/jb";
    return nil;
}

NSBundle *NGBundleResources(void) {
#ifdef NG_TESTING
    NSString *test = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"TheseusSwitchResources.bundle"];
    if ([NSFileManager.defaultManager fileExistsAtPath:test]) return [NSBundle bundleWithPath:test];
#endif
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *prefix = NGInstallPrefixPath();
    if (prefix.length) {
        [candidates addObject:[prefix stringByAppendingPathComponent:@"Library/Application Support/TheseusSwitch/TheseusSwitchResources.bundle"]];
    }
    NSString *jbBundle = NGDynamicJBRootPath("/Library/Application Support/TheseusSwitch/TheseusSwitchResources.bundle");
    if (jbBundle.length && ![candidates containsObject:jbBundle]) [candidates addObject:jbBundle];
    for (NSString *fallback in @[@"/var/jb/Library/Application Support/TheseusSwitch/TheseusSwitchResources.bundle",
                                 @"/Library/Application Support/TheseusSwitch/TheseusSwitchResources.bundle"]) {
        if (![candidates containsObject:fallback]) [candidates addObject:fallback];
    }
    for (NSString *path in candidates) {
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        if (bundle) return bundle;
    }
    return nil;
}

NSArray<NSString *> *NGPreferencePaths(void) {
#ifdef NG_TESTING
    NSString *testPath = NSProcessInfo.processInfo.environment[@"NG_TEST_PREFS"];
    if (!testPath.length) testPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"theseusswitch-test.plist"];
    return @[testPath];
#endif
    NSString *base = @"/var/mobile/Library/Preferences/com.ning.theseusswitch.plist";
    NSString *prefix = NGInstallPrefixPath();
    if (!prefix.length || [prefix isEqualToString:@"/var/jb"]) return @[base];
    NSString *redirected = [prefix stringByAppendingPathComponent:[base substringFromIndex:1]];
    return [base isEqualToString:redirected] ? @[base] : @[base, redirected];
}

NSDictionary *NGReadPreferences(void) {
    NSDictionary *current = @{}; NSDate *latest = nil;
    for (NSString *path in NGPreferencePaths()) {
        NSDictionary *data = [NSDictionary dictionaryWithContentsOfFile:path];
        NSDate *date = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
        if (data && (!latest || [date compare:latest] != NSOrderedAscending)) { current = data; latest = date; }
    }
    NSMutableDictionary *result = [current mutableCopy];
    for (NSString *key in @[@"enabledSwitch"]) {
        if (result[key]) continue;
        id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kNGDomain));
        if (value) result[key] = value;
    }
    return result;
}

BOOL NGStorePreference(NSString *key, id value) {
    if (![@[@"enabledSwitch"] containsObject:key] || ![value isKindOfClass:NSNumber.class]) return NO;
    NSMutableDictionary *data = [NGReadPreferences() mutableCopy]; data[key] = value;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kNGDomain);
    BOOL saved = CFPreferencesAppSynchronize((__bridge CFStringRef)kNGDomain);
    for (NSString *path in NGPreferencePaths()) saved = [data writeToFile:path atomically:YES] || saved;
    return saved;
}
