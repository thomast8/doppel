#import <Cocoa/Cocoa.h>
#import <CoreServices/CoreServices.h>

// Tiny Launch Services helper used after installing a managed instance and
// after completing connector OAuth. Older Doppel builds let Electron claim
// codex:// merely by launching. The app.asar patch now claims it only for an
// active authorization, then uses this helper to return ownership to primary.

static void usage(void) {
    fprintf(stderr, "usage: doppel-url-handler {get <scheme>|set <scheme> <app-path> <bundle-id>|claude-link <url>|open-claude-link <pid> <url>}\n");
}

static NSString *handler_bundle_id(NSString *scheme) {
    NSURL *probe = [NSURL URLWithString:[NSString stringWithFormat:@"%@://doppel-handler-probe", scheme]];
    NSURL *applicationURL = [[NSWorkspace sharedWorkspace] URLForApplicationToOpenURL:probe];
    if (applicationURL == nil) return nil;
    return [NSBundle bundleWithURL:applicationURL].bundleIdentifier;
}

static BOOL matches(NSString *text, NSString *pattern) {
    return text != nil && [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

// Only links to existing resources belong here. Claude also handles sign-in,
// commands and prompts through its URL scheme, which use separate flows.
static NSString *claude_link(NSString *input) {
    if (!input.length) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithString:input];
    if (!parts || ![@[@"https", @"claude"] containsObject:parts.scheme.lowercaseString ?: @""] ||
        ![parts.host.lowercaseString isEqualToString:@"claude.ai"] ||
        parts.user || parts.password || parts.port || parts.fragment) return nil;

    NSString *path = parts.percentEncodedPath;
    NSString *uuid = @"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
    BOOL project = matches(path, @"^/(epitaxy|code)/project/chan_[A-Za-z0-9_-]{1,128}/?$");
    BOOL standard = matches(path, [NSString stringWithFormat:@"^/(chat|project)/%@/?$", uuid]);
    if (!project && !standard) return nil;
    if ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    // The Code desktop route preserves the thread query. Claude's web-shaped
    // /epitaxy deep link opens the same project but drops that query.
    if (project && [path hasPrefix:@"/epitaxy/"]) {
        path = [@"/code" stringByAppendingString:[path substringFromIndex:@"/epitaxy".length]];
    }
    parts.percentEncodedPath = path;

    NSMutableArray<NSURLQueryItem *> *queries = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSURLQueryItem *item in parts.queryItems) {
        BOOL thread = project && [item.name isEqualToString:@"thread"] &&
            matches(item.value, @"^cmsg_[A-Za-z0-9_-]{1,256}$");
        BOOL tab = project && [item.name isEqualToString:@"overviewTab"] &&
            [@[@"threads", @"context", @"library"] containsObject:item.value ?: @""];
        if ((thread || tab) && ![seen containsObject:item.name]) {
            if (thread) [queries addObject:item];
            [seen addObject:item.name];
        } else {
            return nil;
        }
    }
    parts.queryItems = queries.count ? queries : nil;
    parts.scheme = @"claude";
    parts.host = @"claude.ai";
    return parts.string;
}

static int open_claude_link(NSString *pidText, NSString *link) {
    NSInteger pid = pidText.integerValue;
    if (pid <= 0 || pid > INT_MAX || ![pidText isEqualToString:[NSString stringWithFormat:@"%ld", (long)pid]]) {
        fprintf(stderr, "doppel-url-handler: invalid Claude process ID\n");
        return 64;
    }
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
    NSURL *official = [NSURL fileURLWithPath:@"/Applications/Claude.app" isDirectory:YES];
    if (!app || app.terminated ||
        ![app.bundleIdentifier isEqualToString:@"com.anthropic.claudefordesktop"] ||
        ![app.bundleURL.URLByResolvingSymlinksInPath.path isEqualToString:official.URLByResolvingSymlinksInPath.path]) {
        fprintf(stderr, "doppel-url-handler: the selected official Claude window is no longer available\n");
        return 1;
    }

    NSAppleEventDescriptor *target = [NSAppleEventDescriptor descriptorWithProcessIdentifier:(pid_t)pid];
    NSAppleEventDescriptor *event = [NSAppleEventDescriptor appleEventWithEventClass:kInternetEventClass
        eventID:kAEGetURL targetDescriptor:target returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
    [event setParamDescriptor:[NSAppleEventDescriptor descriptorWithString:link] forKeyword:keyDirectObject];
    // Send the ordinary URL event to the verified PID. Launch Services would
    // choose one of the windows that share Claude's bundle identifier.
    OSStatus status = AESendMessage(event.aeDesc, NULL,
        kAENoReply | kAENeverInteract | kAEDoNotPromptForUserConsent, 120);
    if (status != noErr) {
        fprintf(stderr, "doppel-url-handler: macOS could not deliver the link to that Claude window (%d)\n", (int)status);
        return 1;
    }
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            usage();
            return 64;
        }
        NSString *operation = [NSString stringWithUTF8String:argv[1]];
        NSString *scheme = [NSString stringWithUTF8String:argv[2]];
        if (scheme.length == 0) {
            usage();
            return 64;
        }

        if (([operation isEqualToString:@"claude-link"] && argc == 3) ||
            ([operation isEqualToString:@"open-claude-link"] && argc == 4)) {
            NSString *link = claude_link([NSString stringWithUTF8String:argv[argc - 1]]);
            if (link == nil) {
                fprintf(stderr, "doppel-url-handler: paste a Claude project, thread or chat link\n");
                return 64;
            }
            if (argc == 4) return open_claude_link(scheme, link);
            printf("%s\n", link.UTF8String);
            return 0;
        }

        if ([operation isEqualToString:@"get"] && argc == 3) {
            NSString *handler = handler_bundle_id(scheme);
            if (handler == nil) return 1;
            printf("%s\n", handler.UTF8String);
            return 0;
        }

        if ([operation isEqualToString:@"set"] && argc == 5) {
            NSString *applicationPath = [NSString stringWithUTF8String:argv[3]];
            NSString *bundleID = [NSString stringWithUTF8String:argv[4]];
            NSURL *applicationURL = [NSURL fileURLWithPath:applicationPath isDirectory:YES];
            NSString *actualBundleID = [NSBundle bundleWithURL:applicationURL].bundleIdentifier;
            if (bundleID.length == 0 || ![actualBundleID isEqualToString:bundleID]) {
                fprintf(stderr, "doppel-url-handler: the application path does not have the expected bundle ID\n");
                return 1;
            }

            __block BOOL finished = NO;
            __block NSError *setError = nil;
            [[NSWorkspace sharedWorkspace]
                setDefaultApplicationAtURL:applicationURL
                toOpenURLsWithScheme:scheme
                completionHandler:^(NSError *error) {
                    setError = error;
                    finished = YES;
                }];

            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10.0];
            while (!finished && deadline.timeIntervalSinceNow > 0) {
                [[NSRunLoop currentRunLoop]
                    runMode:NSDefaultRunLoopMode
                    beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
            if (!finished) {
                fprintf(stderr, "doppel-url-handler: timed out waiting for Launch Services\n");
                return 1;
            }
            if (setError != nil) {
                fprintf(stderr, "doppel-url-handler: %s\n", setError.localizedDescription.UTF8String);
                return 1;
            }

            NSString *handler = handler_bundle_id(scheme);
            if (![handler isEqualToString:bundleID]) {
                fprintf(stderr, "doppel-url-handler: Launch Services did not retain the requested handler\n");
                return 1;
            }
            return 0;
        }

        if ([operation isEqualToString:@"set"] && argc != 5) {
            usage();
            return 64;
        }

        usage();
        return 64;
    }
}
