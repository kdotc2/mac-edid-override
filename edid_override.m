// edid_override.m - Inject a custom EDID to unlock high refresh rates on Apple Silicon Macs
// Build: clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit -framework AppKit -o edid_override edid_override.m
//
// Run with --help for usage
//
@import Foundation;
@import CoreGraphics;
@import AppKit;
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

typedef CFTypeRef IOAVServiceRef;
typedef IOAVServiceRef (*CreateFunc)(CFAllocatorRef, io_service_t);
typedef IOReturn (*SetVEDIDFunc)(IOAVServiceRef, uint32_t, CFDataRef);
typedef IOReturn (*CopyEDIDFunc)(IOAVServiceRef, CFDataRef *);

static void *g_iokit = NULL;
static NSString *g_edidPath = nil; // Explicit EDID file, nil to use the installed ones

// Retry limit, by display location (the port's path in the IOKit registry, so identical monitors stay separate)
static NSMutableDictionary *g_attempts = nil;    // Injections since the EDID was last seen active
static NSMutableDictionary *g_lastAttempt = nil; // Date of the last injection

static NSString *launchAgentPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/com.edid-override.plist"];
}

static NSString *installDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".config/edid-override"];
}

static NSString *installedBinaryPath(void) {
    return [installDir() stringByAppendingPathComponent:@"edid_override"];
}

static NSString *installedEDIDPath(NSString *monitorID) {
    NSString *fileName = [monitorID stringByAppendingPathExtension:@"bin"];
    return [[installDir() stringByAppendingPathComponent:@"edids"] stringByAppendingPathComponent:fileName];
}

static NSString *currentExecutablePath(void) {
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    if (size == 0) {
        return nil;
    }

    char *buffer = malloc(size);
    if (!buffer) {
        return nil;
    }

    NSString *result = nil;
    if (_NSGetExecutablePath(buffer, &size) == 0) {
        result = [[[NSFileManager defaultManager] stringWithFileSystemRepresentation:buffer length:strlen(buffer)] stringByResolvingSymlinksInPath];
    }
    free(buffer);
    return result;
}

static BOOL isInstalledBinaryInvocation(void) {
    NSString *exePath = currentExecutablePath();
    if (!exePath) {
        return NO;
    }
    return [exePath isEqualToString:[installedBinaryPath() stringByResolvingSymlinksInPath]];
}

static NSString *launchAgentPlistContent(void) {
    return [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "    <key>Label</key>\n"
        "    <string>com.edid-override</string>\n"
        "    <key>ProgramArguments</key>\n"
        "    <array>\n"
        "        <string>%@</string>\n"
        "        <string>--daemon</string>\n"
        "    </array>\n"
        "    <key>RunAtLoad</key>\n"
        "    <true/>\n"
        "    <key>KeepAlive</key>\n"
        "    <true/>\n"
        "    <key>StandardOutPath</key>\n"
        "    <string>/tmp/edid-override.log</string>\n"
        "    <key>StandardErrorPath</key>\n"
        "    <string>/tmp/edid-override.log</string>\n"
        "</dict>\n"
        "</plist>\n", installedBinaryPath()];
}

static int ensureLaunchAgentEnabled(void) {
    NSString *binaryPath = installedBinaryPath();
    NSString *plistPath = launchAgentPath();
    NSString *plistContent = launchAgentPlistContent();
    NSFileManager *fm = [NSFileManager defaultManager];

    if (![fm fileExistsAtPath:binaryPath]) {
        fprintf(stderr, "edid_override not found at %s\n", binaryPath.UTF8String);
        fprintf(stderr, "Run install.sh first to compile and install.\n");
        return 1;
    }

    NSString *existing = [NSString stringWithContentsOfFile:plistPath encoding:NSUTF8StringEncoding error:nil];
    if (![existing isEqualToString:plistContent]) {
        NSString *launchAgentsDir = [plistPath stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:launchAgentsDir
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];

        NSError *writeError = nil;
        [plistContent writeToFile:plistPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
        if (writeError) {
            fprintf(stderr, "Failed to write LaunchAgent: %s\n", writeError.localizedDescription.UTF8String);
            return 1;
        }
    }

    if (system("launchctl list com.edid-override >/dev/null 2>&1") != 0) {
        NSString *loadCmd = [NSString stringWithFormat:@"launchctl load '%@'", plistPath];
        if (system(loadCmd.UTF8String) != 0) {
            fprintf(stderr, "Failed to load LaunchAgent.\n");
            return 1;
        }
        printf("LaunchAgent installed and loaded.\n");
        printf("EDID override daemon will start automatically.\n");
    }

    return 0;
}

// Returns the byte that makes the sum of all bytes 0, so it is 0 for data that includes its checksum
static uint8_t checksum(const uint8_t *bytes, int count) {
    uint8_t sum = 0;
    for (int i = 0; i < count; i++) {
        sum += bytes[i];
    }
    return -sum;
}

// Returns nil if the data is missing or not an intact EDID
static NSData *intactEDID(NSData *edid) {
    static const uint8_t header[8] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    if (edid.length == 0 || edid.length % 128 != 0) {
        return nil;
    }
    const uint8_t *bytes = edid.bytes;
    if (memcmp(bytes, header, sizeof(header)) != 0) {
        return nil;
    }
    for (NSUInteger offset = 0; offset < edid.length; offset += 128) {
        if (checksum(bytes + offset, 128) != 0) {
            return nil;
        }
    }
    // Longer than declared is fine: some HDMI 2.1 EDIDs declare fewer extension blocks than they have
    if (edid.length < 128 * (1 + (NSUInteger)bytes[126])) {
        return nil;
    }
    return edid;
}

// Returns nil if the file can't be read or is not an intact EDID
static NSData *readEDIDFile(NSString *path) {
    return intactEDID([NSData dataWithContentsOfFile:path]);
}

// EDID bytes 8-11 hold the manufacturer and product code, e.g. "10AC0843" for a Dell U4025QW
static NSString *monitorIDFromEDID(NSData *edid) {
    if (edid.length < 12) {
        return nil;
    }
    const uint8_t *bytes = edid.bytes;
    return [NSString stringWithFormat:@"%02X%02X%02X%02X", bytes[8], bytes[9], bytes[10], bytes[11]];
}

// Returns the EDID to apply to a monitor, or nil if there is none for it
static NSData *edidForMonitor(NSString *monitorID) {
    if (!monitorID) {
        return nil;
    }
    NSString *path = g_edidPath ? g_edidPath : installedEDIDPath(monitorID);
    NSData *edid = readEDIDFile(path);
    // Never apply an EDID made for another model
    if (![monitorIDFromEDID(edid) isEqualToString:monitorID]) {
        return nil;
    }
    return edid;
}

// Also adds the location of each service to locations, unless it is nil
static CFArrayRef copyExternalAVServices(NSMutableArray *locations) {
    CreateFunc pCreate = dlsym(g_iokit, "IOAVServiceCreateWithService");
    CFMutableArrayRef services = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    io_iterator_t iter;
    IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter);
    io_service_t s;
    while ((s = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFMutableDictionaryRef props = NULL;
        IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0);
        if (props) {
            CFStringRef loc = CFDictionaryGetValue(props, CFSTR("Location"));
            if (loc && CFStringCompare(loc, CFSTR("External"), 0) == kCFCompareEqualTo) {
                IOAVServiceRef avSvc = pCreate(kCFAllocatorDefault, s);
                if (avSvc) {
                    CFArrayAppendValue(services, avSvc);
                    CFRelease(avSvc);
                    CFStringRef path = IORegistryEntryCopyPath(s, kIOServicePlane);
                    [locations addObject:path ? (__bridge NSString *)path : @"unknown"];
                    if (path) CFRelease(path);
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(iter);
    return services;
}

static NSData *currentEDID(IOAVServiceRef avSvc) {
    CopyEDIDFunc copyEDID = dlsym(g_iokit, "IOAVServiceCopyEDID");
    CFDataRef edid = NULL;
    copyEDID(avSvc, &edid);
    if (!edid) {
        return nil;
    }
    return (__bridge NSData *)CFAutorelease(edid);
}

static int injectEDID(IOAVServiceRef avSvc, NSData *edid) {
    SetVEDIDFunc setVEDID = dlsym(g_iokit, "IOAVServiceSetVirtualEDIDMode");

    // Reset any existing override first
    setVEDID(avSvc, 0, NULL);
    usleep(500000);

    // Inject
    CFDataRef edidCF = CFDataCreate(kCFAllocatorDefault, edid.bytes, edid.length);
    IOReturn r = setVEDID(avSvc, 1, edidCF);
    CFRelease(edidCF);
    if (r != 0) {
        fprintf(stderr, "Injection failed: 0x%x\n", r);
        return 1;
    }
    printf("EDID injected successfully.\n");

    // Verify
    if ([currentEDID(avSvc) isEqualToData:edid]) {
        printf("Verified: EDID matches.\n");
    } else {
        printf("Warning: EDID readback doesn't match.\n");
    }
    return 0;
}

// A display that never takes its EDID would flicker on every attempt, so after 3 in a row wait 10 minutes
static BOOL isPaused(NSString *location) {
    return [g_attempts[location] intValue] >= 3 && -[g_lastAttempt[location] timeIntervalSinceNow] < 600;
}

static void clearAttempts(NSString *location) {
    [g_attempts removeObjectForKey:location];
    [g_lastAttempt removeObjectForKey:location];
}

// Gives displays that were unplugged a fresh start. An injection can make a display disappear for a
// moment, so one that is missing right after an attempt doesn't count as unplugged
static void clearDisconnected(NSArray *connected) {
    for (NSString *location in g_attempts.allKeys) {
        if (![connected containsObject:location] && -[g_lastAttempt[location] timeIntervalSinceNow] > 5) {
            clearAttempts(location);
        }
    }
}

// Applies the matching EDID to every external display that has one
static int applyOverrides(void) {
    if (g_edidPath && !readEDIDFile(g_edidPath)) {
        fprintf(stderr, "Not a valid EDID file: %s\n", g_edidPath.UTF8String);
        return 1;
    }

    int matched = 0;
    int failed = 0;
    NSMutableArray *locations = [NSMutableArray array];
    CFArrayRef services = copyExternalAVServices(locations);
    clearDisconnected(locations);
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        IOAVServiceRef avSvc = CFArrayGetValueAtIndex(services, i);
        NSData *current = currentEDID(avSvc);
        NSString *monitorID = monitorIDFromEDID(current);
        if (!monitorID) {
            fprintf(stderr, "Cannot read EDID of external display %ld, skipping.\n", (long)i);
            continue;
        }

        NSData *edid = edidForMonitor(monitorID);
        if (!edid) {
            printf("Monitor %s: no EDID for this model, skipping.\n", monitorID.UTF8String);
            continue;
        }

        matched++;
        if ([current isEqualToData:edid]) {
            printf("Monitor %s: EDID already active, skipping.\n", monitorID.UTF8String);
            clearAttempts(locations[i]);
            continue;
        }
        if (isPaused(locations[i])) {
            continue;
        }
        int attempt = [g_attempts[locations[i]] intValue] + 1;
        g_attempts[locations[i]] = @(attempt);
        g_lastAttempt[locations[i]] = [NSDate date];
        printf("Monitor %s: injecting %lu byte EDID...\n", monitorID.UTF8String, (unsigned long)edid.length);
        if (injectEDID(avSvc, edid) != 0) {
            failed = 1;
        }
        if (attempt >= 3) {
            printf("Monitor %s: attempt %d in a row, waiting 10 minutes before the next one.\n", monitorID.UTF8String, attempt);
        }
    }
    CFRelease(services);

    if (matched == 0) {
        fprintf(stderr, "No connected display matches.\n");
        // Fine for installed EDIDs: their monitors may be connected later
        return g_edidPath ? 1 : 0;
    }
    return failed;
}

// Silent check for the daemon's timer, so it only logs when there is something to do
static BOOL isOverrideMissing(void) {
    BOOL missing = NO;
    NSMutableArray *locations = [NSMutableArray array];
    CFArrayRef services = copyExternalAVServices(locations);
    clearDisconnected(locations);
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *current = currentEDID(CFArrayGetValueAtIndex(services, i));
        NSData *edid = edidForMonitor(monitorIDFromEDID(current));
        if (!edid) {
            continue;
        }
        if ([current isEqualToData:edid]) {
            clearAttempts(locations[i]);
        } else if (!isPaused(locations[i])) {
            missing = YES;
        }
    }
    CFRelease(services);
    return missing;
}

static int doReset(void) {
    // Stop the daemon first so it doesn't re-inject the EDID
    NSString *plistPath = launchAgentPath();
    int stopped = 0;
    if ([[NSFileManager defaultManager] fileExistsAtPath:plistPath]) {
        printf("Stopping EDID override daemon...\n");
        NSString *cmd = [NSString stringWithFormat:@"launchctl unload '%@' 2>/dev/null", plistPath];
        system(cmd.UTF8String);
        stopped = 1;
        usleep(500000);
    }

    CFArrayRef services = copyExternalAVServices(nil);
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    // Clear every display: an override applied from a file has no installed EDID to match
    printf("Warning: this clears the EDID override of all external displays, also if another tool set it.\n");
    SetVEDIDFunc setVEDID = dlsym(g_iokit, "IOAVServiceSetVirtualEDIDMode");
    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        IOReturn r = setVEDID(CFArrayGetValueAtIndex(services, i), 0, NULL);
        if (r != 0) {
            fprintf(stderr, "Reset failed: 0x%x\n", r);
            failed = 1;
        }
    }
    CFRelease(services);
    if (failed) {
        return 1;
    }

    printf("Virtual EDID override cleared.\n");
    if (stopped) {
        printf("To re-enable, run: %s/edid_override\n", installDir().UTF8String);
    }
    return 0;
}

// Clears the override on displays where exactly this EDID is active, and waits for their own EDID to come back
static int doClear(NSString *path) {
    NSData *edid = [NSData dataWithContentsOfFile:path];
    if (!edid) {
        fprintf(stderr, "Cannot read EDID file: %s\n", path.UTF8String);
        return 1;
    }

    SetVEDIDFunc setVEDID = dlsym(g_iokit, "IOAVServiceSetVirtualEDIDMode");
    int failed = 0;
    CFArrayRef services = copyExternalAVServices(nil);
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        IOAVServiceRef avSvc = CFArrayGetValueAtIndex(services, i);
        NSData *before = currentEDID(avSvc);
        // An unreadable display could still have the override, so it can't be skipped
        if (!before) {
            fprintf(stderr, "Cannot read the EDID of an external display, so the override can't be verified.\n");
            failed = 1;
            continue;
        }
        if (![before isEqualToData:edid]) {
            continue;
        }
        IOReturn r = setVEDID(avSvc, 0, NULL);
        if (r != 0) {
            fprintf(stderr, "Reset failed: 0x%x\n", r);
            failed = 1;
            continue;
        }

        NSData *current = nil;
        for (int wait = 0; wait < 10; wait++) {
            usleep(500000);
            current = currentEDID(avSvc);
            if (intactEDID(current) && ![current isEqualToData:edid]) {
                break;
            }
        }
        // The readback must be a complete EDID, with a monitor ID, that is not the old override
        if (!intactEDID(current) || [current isEqualToData:edid]) {
            fprintf(stderr, "Override still active after clearing, or unreadable. Replug the monitor and try again.\n");
            failed = 1;
            continue;
        }
        printf("Override cleared, this display is monitor %s.\n", monitorIDFromEDID(current).UTF8String);
    }
    CFRelease(services);
    return failed;
}

static int doEnable(void) {
    if (ensureLaunchAgentEnabled() != 0) {
        return 1;
    }
    return applyOverrides();
}

// Finds an 18-byte descriptor in the EDID by tag, or returns NULL
static const uint8_t *descriptorFromEDID(NSData *edid, uint8_t tag) {
    const uint8_t *bytes = edid.bytes;
    for (int offset = 54; offset <= 108; offset += 18) {
        const uint8_t *field = bytes + offset;
        if (field[0] == 0 && field[1] == 0 && field[2] == 0 && field[3] == tag) {
            return field;
        }
    }
    return NULL;
}

// Reads a text field from the EDID: tag 0xFC is the monitor name, 0xFF the serial number
static NSString *textFromEDID(NSData *edid, uint8_t tag) {
    const uint8_t *field = descriptorFromEDID(edid, tag);
    if (!field) {
        return @"unknown";
    }

    // Up to 13 characters, ended by a newline if shorter
    char text[14] = {0};
    for (int i = 0; i < 13 && field[5 + i] != '\n'; i++) {
        text[i] = field[5 + i];
    }
    NSString *result = [NSString stringWithCString:text encoding:NSUTF8StringEncoding];
    if (!result) {
        result = [NSString stringWithCString:text encoding:NSISOLatin1StringEncoding];
    }
    return [result stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

// Decodes the 3-letter manufacturer code, e.g. "DEL" for Dell
static NSString *manufacturerFromEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    int code = bytes[8] << 8 | bytes[9];
    char first = '@' + (code >> 10 & 31);
    char second = '@' + (code >> 5 & 31);
    char third = '@' + (code & 31);
    return [NSString stringWithFormat:@"%c%c%c", first, second, third];
}

static NSString *buildDateFromEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    int week = bytes[16];
    int year = 1990 + bytes[17];
    if (week >= 1 && week <= 54) {
        return [NSString stringWithFormat:@"week %d, %d", week, year];
    }
    return [NSString stringWithFormat:@"%d", year];
}

// Returns the active display this EDID belongs to, or kCGNullDirectDisplay
static CGDirectDisplayID displayForEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    uint32_t vendor = bytes[8] << 8 | bytes[9];
    uint32_t model = bytes[10] | bytes[11] << 8;
    uint32_t serial = bytes[12] | bytes[13] << 8 | bytes[14] << 16 | (uint32_t)bytes[15] << 24;

    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    CGGetActiveDisplayList(16, displays, &count);
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        if (CGDisplayVendorNumber(d) == vendor && CGDisplayModelNumber(d) == model && CGDisplaySerialNumber(d) == serial) {
            return d;
        }
    }
    return kCGNullDirectDisplay;
}

static void printDisplayMode(CGDirectDisplayID display) {
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
    if (!current) {
        printf("  Current mode:   unknown\n");
        return;
    }
    size_t width = CGDisplayModeGetWidth(current);
    size_t height = CGDisplayModeGetHeight(current);
    size_t pixelWidth = CGDisplayModeGetPixelWidth(current);
    printf("  Current mode:   %zux%zu%s @ %.0f Hz\n", width, height,
           pixelWidth > width ? " HiDPI" : "", CGDisplayModeGetRefreshRate(current));
    CGDisplayModeRelease(current);

    // HiDPI modes are only listed with this option
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options);
    if (!modes) {
        return;
    }
    NSMutableSet *rates = [NSMutableSet set];
    for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (CGDisplayModeGetWidth(mode) == width && CGDisplayModeGetHeight(mode) == height &&
            CGDisplayModeGetPixelWidth(mode) == pixelWidth) {
            [rates addObject:@(lround(CGDisplayModeGetRefreshRate(mode)))];
        }
    }
    CFRelease(modes);
    NSArray *sorted = [rates.allObjects sortedArrayUsingSelector:@selector(compare:)];
    printf("  Rates offered:  %s Hz at this size\n", [sorted componentsJoinedByString:@", "].UTF8String);
}

static int doStatus(void) {
    CFArrayRef services = copyExternalAVServices(nil);
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *current = currentEDID(CFArrayGetValueAtIndex(services, i));
        if (current.length < 128) {
            fprintf(stderr, "External display %ld: cannot read EDID\n", (long)i + 1);
            failed = 1;
            continue;
        }

        NSString *monitorID = monitorIDFromEDID(current);
        NSData *installed = edidForMonitor(monitorID);
        const char *status = "none installed for this monitor";
        if (installed && [current isEqualToData:installed]) {
            status = "ACTIVE";
        } else if (installed) {
            status = "installed but not active";
        }

        printf("External display %ld: %s\n", (long)i + 1, textFromEDID(current, 0xFC).UTF8String);
        printf("  Monitor ID:     %s\n", monitorID.UTF8String);
        printf("  Manufacturer:   %s\n", manufacturerFromEDID(current).UTF8String);
        printf("  Serial number:  %s\n", textFromEDID(current, 0xFF).UTF8String);
        printf("  Built:          %s\n", buildDateFromEDID(current).UTF8String);
        CGDirectDisplayID display = displayForEDID(current);
        if (display != kCGNullDirectDisplay) {
            printDisplayMode(display);
        }
        printf("  EDID size:      %lu bytes\n", (unsigned long)current.length);
        printf("  Custom EDID:    %s\n", status);
        if (installed) {
            printf("  Custom file:    %s\n", installedEDIDPath(monitorID).UTF8String);
        }
    }
    CFRelease(services);
    return failed;
}

// Saves the EDID of every external display to edids/private/ next to this program
static int doDump(void) {
    CFArrayRef services = copyExternalAVServices(nil);
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    NSString *dir = [[currentExecutablePath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"edids/private"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *edid = currentEDID(CFArrayGetValueAtIndex(services, i));
        if (edid.length < 128) {
            fprintf(stderr, "External display %ld: cannot read EDID\n", (long)i + 1);
            failed = 1;
            continue;
        }

        NSString *name = textFromEDID(edid, 0xFC);
        if ([edid isEqualToData:edidForMonitor(monitorIDFromEDID(edid))]) {
            fprintf(stderr, "%s: custom EDID is active, run --reset first to dump the factory one\n", name.UTF8String);
            failed = 1;
            continue;
        }

        NSString *lowercase = name.lowercaseString;
        NSString *slug = [lowercase stringByReplacingOccurrencesOfString:@"[^\\p{L}\\p{N}]+"
                                                              withString:@"-"
                                                                 options:NSRegularExpressionSearch
                                                                   range:NSMakeRange(0, lowercase.length)];
        NSString *path = [NSString stringWithFormat:@"%@/%@-edid-dump.bin", dir, slug];
        NSError *error = nil;
        if ([edid writeToFile:path options:NSDataWritingWithoutOverwriting error:&error]) {
            printf("%s: saved %s\n", name.UTF8String, path.UTF8String);
            printf("  Warning: this is not the factory EDID if an older version or another tool set an override.\n");
            printf("  To be sure, run --reset before --dump.\n");
        } else {
            fprintf(stderr, "%s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
            failed = 1;
        }
    }
    CFRelease(services);
    return failed;
}

static int doPrintID(NSString *path) {
    NSData *edid = readEDIDFile(path);
    if (!edid) {
        fprintf(stderr, "Not a valid EDID file: %s\n", path.UTF8String);
        return 1;
    }
    printf("%s\n", monitorIDFromEDID(edid).UTF8String);
    return 0;
}

// Reads a display limit of this Mac, or returns INFINITY if macOS doesn't report it
static double macPixelLimit(CFStringRef name) {
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    CFTypeRef value = IORegistryEntrySearchCFProperty(root, kIOServicePlane, name, kCFAllocatorDefault, kIORegistryIterateRecursively);
    IOObjectRelease(root);
    if (!value) {
        return INFINITY;
    }
    double limit = [(__bridge NSNumber *)value doubleValue];
    CFRelease(value);
    return limit;
}

// Returns the highest refresh rate the monitor reports, or INFINITY if it doesn't
static double monitorMaxRefreshRate(NSData *edid) {
    const uint8_t *range = descriptorFromEDID(edid, 0xFD);
    if (!range) {
        return INFINITY;
    }
    return range[6] + (range[4] & 2 ? 255 : 0);
}

static void putUInt16(uint8_t *out, int value) {
    out[0] = value & 0xFF;
    out[1] = value >> 8;
}

// Writes a 20-byte DisplayID Type I timing with standard CVT reduced blanking, and returns its pixel clock in Hz
static double writeTiming(uint8_t *out, int width, int height, double hz) {
    // CVT-RB: 160 pixels of horizontal blanking, and at least 460 us of vertical blanking
    int hBlank = 160;
    double lineTime = (1e6 / hz - 460) / height;
    int vBlank = MAX((int)(460 / lineTime) + 1, 19);
    double clockMHz = (width + hBlank) * (double)(height + vBlank) * hz / 1e6;
    int clock = (int)(clockMHz * 4) * 25; // Units of 10 kHz, in steps of 0.25 MHz

    // The position in this table is the DisplayID aspect ratio code, 8 means undefined
    static const int ratios[8][2] = {{1, 1}, {5, 4}, {4, 3}, {15, 9}, {16, 9}, {16, 10}, {64, 27}, {256, 135}};
    int ratio = 0;
    while (ratio < 8 && width * ratios[ratio][1] != height * ratios[ratio][0]) {
        ratio++;
    }

    // All values are stored minus 1
    putUInt16(out, (clock - 1) & 0xFFFF);
    out[2] = (clock - 1) >> 16;
    out[3] = ratio;
    putUInt16(out + 4, width - 1);
    putUInt16(out + 6, hBlank - 1);
    putUInt16(out + 8, (48 - 1) | 0x8000); // Horizontal front porch, positive sync
    putUInt16(out + 10, 32 - 1);           // Horizontal sync width
    putUInt16(out + 12, height - 1);
    putUInt16(out + 14, vBlank - 1);
    putUInt16(out + 16, 3 - 1);            // Vertical front porch, negative sync
    putUInt16(out + 18, 10 - 1);           // Vertical sync width
    return clock * 1e4;
}

// Adds a data block to the EDID's DisplayID extension block, which is created if there is none.
// Returns nil, or the reason why it can't
static NSString *addToDisplayID(NSMutableData *edid, const uint8_t *data, int size) {
    uint8_t *bytes = edid.mutableBytes;
    NSUInteger offset = 0;
    for (NSUInteger i = 128; i < edid.length; i += 128) {
        if (bytes[i] != 0x70) {
            continue;
        }
        if (offset != 0) {
            return @"it has more than one DisplayID block";
        }
        offset = i;
    }

    if (offset == 0) {
        if (edid.length != 128 * (1 + (NSUInteger)bytes[126])) {
            return @"it has more extension blocks than it declares";
        }
        static const uint8_t emptyBlock[128] = {0x70, 0x12, 0x00, 0x03, 0x00}; // DisplayID 1.2
        offset = edid.length;
        bytes[126]++;
        bytes[127] = checksum(bytes, 127);
        [edid appendBytes:emptyBlock length:sizeof(emptyBlock)];
        bytes = edid.mutableBytes;
    }

    uint8_t *block = bytes + offset;
    if (block[1] >> 4 != 1) {
        return @"its DisplayID block is not version 1";
    }

    // Data blocks have a 3-byte header and start at byte 5. An empty one marks the end
    // The section's checksum byte sits at 5 + block[2] and must stay inside this block
    int end = 5 + block[2];
    if (end > 126) {
        return @"its DisplayID block is damaged";
    }
    int position = 5;
    while (position + 3 <= end && (block[position] != 0 || block[position + 2] != 0)) {
        position += 3 + block[position + 2];
    }
    if (position > end) {
        return @"its DisplayID block is damaged";
    }
    if (position + size > 126) {
        int room = MAX((126 - position - 3) / 20, 0);
        return [NSString stringWithFormat:@"its DisplayID block only has room for %d more modes", room];
    }

    memcpy(block + position, data, size);
    block[2] = MAX(block[2], position + size - 5);
    block[5 + block[2]] = checksum(block + 1, 4 + block[2]);
    block[127] = checksum(block, 127);
    return nil;
}

// Creates a copy of an EDID file with extra modes
static int doAddModes(NSString *path, int modeCount, const char *modes[]) {
    NSData *edid = readEDIDFile(path);
    if (!edid) {
        fprintf(stderr, "Not a valid EDID file: %s\n", path.UTF8String);
        return 1;
    }
    if (modeCount > 5) {
        fprintf(stderr, "At most 5 modes fit in an EDID block.\n");
        return 1;
    }

    // DisplayID data block with a list of Type I timings
    uint8_t timings[3 + 5 * 20] = {0x03, 0x01, 20 * modeCount};
    NSMutableString *suffix = [NSMutableString string];
    for (int i = 0; i < modeCount; i++) {
        int width, height;
        double hz;
        char extra;
        if (sscanf(modes[i], "%dx%d@%lf%c", &width, &height, &hz, &extra) != 3 ||
            width < 640 || width > 16384 || height < 480 || height > 16384 || !(hz >= 20 && hz <= 500)) {
            fprintf(stderr, "Invalid mode: %s (expected WIDTHxHEIGHT@HZ, like 5120x2160@110)\n", modes[i]);
            return 1;
        }

        double clock = writeTiming(timings + 3 + 20 * i, width, height, hz);
        if (clock > 0x1000000 * 1e4) {
            fprintf(stderr, "Mode too large: %s (its pixel clock doesn't fit in an EDID)\n", modes[i]);
            return 1;
        }
        [suffix appendFormat:@"-%.0fhz", hz];
        printf("%s: pixel clock %.2f MHz\n", modes[i], clock / 1e6);
        if (clock > macPixelLimit(CFSTR("MaxTotalPixelRate")) ||
            width * (double)height * hz > macPixelLimit(CFSTR("MaxActivePixelRate"))) {
            printf("  Warning: over the limit of this Mac, macOS will probably not offer it\n");
        }
        if (hz > monitorMaxRefreshRate(edid)) {
            printf("  Warning: the monitor reports a maximum of %.0f Hz, it may show a black screen\n", monitorMaxRefreshRate(edid));
        }
    }

    NSMutableData *custom = [NSMutableData dataWithData:edid];
    NSString *problem = addToDisplayID(custom, timings, 3 + 20 * modeCount);
    if (problem) {
        fprintf(stderr, "Cannot add modes to this EDID: %s\n", problem.UTF8String);
        return 1;
    }

    NSString *output = [NSString stringWithFormat:@"%@%@.bin", path.stringByDeletingPathExtension, suffix];
    NSError *error = nil;
    if (![custom writeToFile:output options:NSDataWritingWithoutOverwriting error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    printf("Created %s\n", output.UTF8String);
    printf("Install it with: ./install.sh %s '%s'\n", monitorIDFromEDID(edid).UTF8String, output.UTF8String);
    return 0;
}

// Callback for display reconfiguration events (wake, plug, etc.)
static void displayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *context) {
    // Try re-injection on any meaningful display change
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return; // Wait for the end of reconfiguration
    }

    // Stagger retries: try at 1s, 3s, and 5s after the event
    // The display may not be ready immediately, especially in clamshell mode
    int delays[] = {1, 3, 5};
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}

// Objective-C helper for NSWorkspace wake notifications
@interface WakeObserver : NSObject
@end

@implementation WakeObserver
- (void)onWake:(NSNotification *)note {
    printf("[%s] System wake detected, re-injecting EDID...\n",
           [NSDate.now descriptionWithLocale:nil].UTF8String);
    [g_attempts removeAllObjects];
    [g_lastAttempt removeAllObjects];
    // Stagger retries after wake — display may take a moment to be ready
    int delays[] = {1, 3, 5, 8};
    for (int i = 0; i < 4; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}

- (void)onDisplayWake:(NSNotification *)note {
    printf("[%s] Screens wake detected, re-injecting EDID...\n",
           [NSDate.now descriptionWithLocale:nil].UTF8String);
    int delays[] = {1, 3, 5};
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}
@end

static int doDaemon(void) {
    // Write each line to the log file right away
    setvbuf(stdout, NULL, _IOLBF, 0);
    printf("Starting EDID override daemon...\n");

    // Initial injection
    applyOverrides();

    // Register for display change notifications
    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, NULL);

    // Register for system wake notifications (works in clamshell mode)
    WakeObserver *observer = [[WakeObserver alloc] init];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:observer
        selector:@selector(onWake:)
        name:NSWorkspaceDidWakeNotification
        object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:observer
        selector:@selector(onDisplayWake:)
        name:NSWorkspaceScreensDidWakeNotification
        object:nil];

    printf("Watching for display changes and system wake...\n");

    // Safety net: check every 5 seconds
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            if (isOverrideMissing()) {
                printf("[%s] EDID mismatch detected, re-injecting...\n",
                       [NSDate.now descriptionWithLocale:nil].UTF8String);
                applyOverrides();
            }
        }
    });
    dispatch_resume(timer);

    // Run the main loop forever
    [[NSRunLoop mainRunLoop] run];
    return 0;
}

static void printUsage(FILE *out) {
    fprintf(out,
        "Usage: edid_override [COMMAND]\n"
        "\n"
        "  (no command)              Apply the installed EDIDs, and start the daemon if installed\n"
        "  FILE                      Apply an EDID file once, to the monitor model it was made for\n"
        "  --status                  Show ID, name, mode and EDID status of each external display\n"
        "  --dump                    Save the EDID of each external display to edids/private/\n"
        "  --add-modes FILE MODE...  Create a custom EDID from FILE with extra modes, like 5120x2160@110\n"
        "  --id FILE                 Print the monitor ID of an EDID file\n"
        "  --enable                  Start the daemon and apply the installed EDIDs\n"
        "  --reset                   Stop the daemon and clear the override on all external displays\n"
        "  --clear FILE              Clear the override only on displays where this EDID is active\n"
        "  --daemon                  Keep running, and re-apply on display wake or reconnect\n"
        "  --help                    Show this help\n"
        "\n"
        "Installed EDIDs are looked up by monitor ID: ~/.config/edid-override/edids/<MONITOR_ID>.bin\n");
}

static NSString *pathFromArgument(const char *argument) {
    return [[NSString stringWithUTF8String:argument] stringByExpandingTildeInPath];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        g_attempts = [NSMutableDictionary dictionary];
        g_lastAttempt = [NSMutableDictionary dictionary];

        if (argc > 1) {
            if (strcmp(argv[1], "--help") == 0) {
                printUsage(stdout);
                return 0;
            }
            if (strcmp(argv[1], "--reset") == 0) return doReset();
            if (strcmp(argv[1], "--enable") == 0) return doEnable();
            if (strcmp(argv[1], "--status") == 0) return doStatus();
            if (strcmp(argv[1], "--dump") == 0) return doDump();
            if (strcmp(argv[1], "--id") == 0 && argc == 3) return doPrintID(pathFromArgument(argv[2]));
            if (strcmp(argv[1], "--clear") == 0 && argc == 3) return doClear(pathFromArgument(argv[2]));
            if (strcmp(argv[1], "--add-modes") == 0 && argc > 3) {
                return doAddModes(pathFromArgument(argv[2]), argc - 3, argv + 3);
            }
            if (strcmp(argv[1], "--daemon") == 0) {
                if (argc > 2) {
                    g_edidPath = pathFromArgument(argv[2]);
                }
                return doDaemon();
            }
            if (strncmp(argv[1], "--", 2) == 0) {
                fprintf(stderr, "Unknown command or missing argument: %s\n\n", argv[1]);
                printUsage(stderr);
                return 1;
            }
            g_edidPath = pathFromArgument(argv[1]);
            return applyOverrides();
        }

        if (isInstalledBinaryInvocation()) {
            return doEnable();
        }
        return applyOverrides();
    }
}
