// Unit tests, run by tests/run.sh with fake_displays.h included first.
// Usage: test_edid_override WORK_DIR DELL_EDID   (also writes the EDIDs that run.sh needs to WORK_DIR)
#define main appMain
#include "../edid_override.m"
#undef main

static int g_failedTests = 0;
static NSString *g_work = nil;

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); g_failedTests++; } \
} while (0)

static NSString *workFile(NSString *name) {
    return [g_work stringByAppendingPathComponent:name];
}

static void fixChecksums(NSMutableData *edid) {
    uint8_t *bytes = edid.mutableBytes;
    for (NSUInteger i = 0; i < edid.length; i += 128) {
        bytes[i + 127] = checksum(bytes + i, 127);
    }
}

// Copy of an EDID with another product code and serial number, which makes it another monitor
static NSData *makeMonitor(NSData *base, uint8_t product, uint8_t serial) {
    NSMutableData *edid = [NSMutableData dataWithData:base];
    uint8_t *bytes = edid.mutableBytes;
    bytes[10] = product;
    bytes[12] = serial;
    fixChecksums(edid);
    return edid;
}

static int countCalls(NSString *call) {
    NSString *log = [NSString stringWithContentsOfFile:workFile(@"calls") encoding:NSUTF8StringEncoding error:nil];
    int count = 0;
    for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
        if ([line isEqualToString:call]) count++;
    }
    return count;
}

static void removeDisplay(int display) {
    unlink(fakePath(display, @"factory").UTF8String);
    unlink(fakePath(display, @"override").UTF8String);
}

static void pretendLastAttemptWas(int secondsAgo) {
    for (NSString *location in g_lastAttempt.allKeys) {
        g_lastAttempt[location] = [NSDate dateWithTimeIntervalSinceNow:-secondsAgo];
    }
}

static void testRetries(NSData *custom, NSData *factory) {
    // Two identical monitors, the second one never takes its EDID
    [factory writeToFile:fakePath(1, @"factory") atomically:YES];
    [factory writeToFile:fakePath(2, @"factory") atomically:YES];
    [custom writeToFile:fakePath(2, @"stubborn") atomically:YES];
    [custom writeToFile:workFile(@"custom.bin") atomically:YES];
    g_edidPath = workFile(@"custom.bin");

    for (int i = 0; i < 8; i++) applyOverrides();
    CHECK(countCalls(@"set 1") == 1);
    CHECK(countCalls(@"set 2") == 3);
    CHECK(!isOverrideMissing());

    // One more attempt after 10 minutes
    pretendLastAttemptWas(601);
    CHECK(isOverrideMissing());
    for (int i = 0; i < 3; i++) applyOverrides();
    CHECK(countCalls(@"set 2") == 4);

    // Missing right after an attempt can be caused by the injection itself
    removeDisplay(2);
    applyOverrides();
    [factory writeToFile:fakePath(2, @"factory") atomically:YES];
    applyOverrides();
    CHECK(countCalls(@"set 2") == 4);

    // Unplugged and plugged in again
    pretendLastAttemptWas(6);
    removeDisplay(2);
    CHECK(!isOverrideMissing());
    [factory writeToFile:fakePath(2, @"factory") atomically:YES];
    for (int i = 0; i < 5; i++) applyOverrides();
    CHECK(countCalls(@"set 2") == 7);

    // Mac wakes up
    [[[WakeObserver alloc] init] onWake:nil];
    for (int i = 0; i < 5; i++) applyOverrides();
    CHECK(countCalls(@"set 2") == 10);
    CHECK(countCalls(@"set 1") == 1);

    unlink(fakePath(2, @"stubborn").UTF8String);
    removeDisplay(1);
    removeDisplay(2);
    g_edidPath = nil;
}

static BOOL isAccepted(NSData *edid) {
    [edid writeToFile:workFile(@"check.bin") atomically:YES];
    return readEDIDFile(workFile(@"check.bin")) != nil;
}

static void testValidation(NSData *dell) {
    CHECK(isAccepted(dell));
    CHECK(!isAccepted([NSData data]));
    CHECK(!isAccepted([dell subdataWithRange:NSMakeRange(0, 100)]));
    // Every block is intact, but declared extension blocks are missing
    CHECK(!isAccepted([dell subdataWithRange:NSMakeRange(0, 128)]));
    CHECK(!isAccepted([dell subdataWithRange:NSMakeRange(0, 256)]));

    NSMutableData *declaresLess = [NSMutableData dataWithData:dell];
    ((uint8_t *)declaresLess.mutableBytes)[126] = 1;
    fixChecksums(declaresLess);
    CHECK(isAccepted(declaresLess));

    NSMutableData *corrupt = [NSMutableData dataWithData:dell];
    ((uint8_t *)corrupt.mutableBytes)[200] ^= 1;
    CHECK(!isAccepted(corrupt));
}

// Returns the EDID that --add-modes creates, or nil if it refuses
static NSData *addModes(NSData *edid, NSArray *modes) {
    const char *arguments[10];
    for (NSUInteger i = 0; i < modes.count; i++) arguments[i] = [modes[i] UTF8String];
    [[NSFileManager defaultManager] removeItemAtPath:workFile(@"modes") error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:workFile(@"modes") withIntermediateDirectories:YES attributes:nil error:nil];
    [edid writeToFile:workFile(@"modes/in.bin") atomically:YES];
    int result = doAddModes(workFile(@"modes/in.bin"), (int)modes.count, arguments);
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:workFile(@"modes") error:nil]) {
        if (![name isEqualToString:@"in.bin"]) {
            CHECK(result == 0);
            return readEDIDFile([workFile(@"modes") stringByAppendingPathComponent:name]);
        }
    }
    CHECK(result != 0);
    return nil;
}

static void testAddModes(NSData *dell, NSData *factory) {
    // The modes go in the existing DisplayID block, with the same timing as the included Dell EDID
    NSData *result = addModes(factory, @[@"5120x2160@100", @"5120x2160@110"]);
    CHECK(result.length == 384);
    CHECK([[result subdataWithRange:NSMakeRange(384 - 22, 20)] isEqualToData:[dell subdataWithRange:NSMakeRange(384 - 25, 20)]]);
    CHECK(addModes(factory, @[@"5120x2160@90", @"5120x2160@100", @"5120x2160@110"]) == nil);
    CHECK(addModes(dell, @[@"5120x2160@90"]) == nil);

    // Without a DisplayID block, one is added
    NSMutableData *noDisplayID = [NSMutableData dataWithData:[factory subdataWithRange:NSMakeRange(0, 256)]];
    ((uint8_t *)noDisplayID.mutableBytes)[126] = 1;
    fixChecksums(noDisplayID);
    result = addModes(noDisplayID, @[@"3840x2160@60", @"3840x2160@75", @"3840x2160@90", @"3840x2160@100", @"3840x2160@120"]);
    CHECK(result.length == 384);
    CHECK(((const uint8_t *)result.bytes)[126] == 2);

    // Two DisplayID blocks, or DisplayID version 2
    NSMutableData *two = [NSMutableData dataWithData:factory];
    [two appendData:[factory subdataWithRange:NSMakeRange(256, 128)]];
    ((uint8_t *)two.mutableBytes)[126] = 3;
    fixChecksums(two);
    CHECK(addModes(two, @[@"5120x2160@100"]) == nil);
    NSMutableData *version2 = [NSMutableData dataWithData:factory];
    ((uint8_t *)version2.mutableBytes)[257] = 0x20;
    fixChecksums(version2);
    CHECK(addModes(version2, @[@"5120x2160@100"]) == nil);

    // A section length that runs past its block is refused, also when the file ends there
    NSMutableData *badLength = [NSMutableData dataWithData:factory];
    ((uint8_t *)badLength.mutableBytes)[256 + 2] = 0xFF;
    fixChecksums(badLength);
    CHECK(addModes(badLength, @[@"5120x2160@100"]) == nil);
    NSMutableData *walkPastEnd = [NSMutableData dataWithData:[factory subdataWithRange:NSMakeRange(0, 256)]];
    uint8_t *tail = (uint8_t *)walkPastEnd.mutableBytes;
    ((uint8_t *)walkPastEnd.mutableBytes)[126] = 1;
    tail[128] = 0x70; tail[129] = 0x12; tail[130] = 0xFF;
    memset(tail + 131, 0x21, 125);
    fixChecksums(walkPastEnd);
    CHECK(addModes(walkPastEnd, @[@"5120x2160@100"]) == nil);

    // Pixel clock over 24 bits
    CHECK(addModes(noDisplayID, @[@"16384x16384@500"]) == nil);
    CHECK(addModes(noDisplayID, @[@"16384x8192@500"]) != nil);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_work = @(argv[1]);
        setenv("FAKE_DISPLAYS", argv[1], 1);
        g_attempts = [NSMutableDictionary dictionary];
        g_lastAttempt = [NSMutableDictionary dictionary];

        // The included Dell EDID without its two extra modes is what the monitor reports by itself
        NSData *dell = [NSData dataWithContentsOfFile:@(argv[2])];
        NSMutableData *factory = [NSMutableData dataWithData:dell];
        uint8_t *block = (uint8_t *)factory.mutableBytes + 256;
        block[0x16] = 60;
        memset(block + 0x53, 0, 40);
        block[0x7E] = checksum(block + 1, 0x7D);
        fixChecksums(factory);

        testRetries(dell, factory);
        testValidation(dell);
        testAddModes(dell, factory);

        [factory writeToFile:workFile(@"dell.edid") atomically:YES];
        [makeMonitor(factory, 0x99, 1) writeToFile:workFile(@"other.edid") atomically:YES];
        [makeMonitor(dell, 0x99, 1) writeToFile:workFile(@"other-custom.edid") atomically:YES];
        return g_failedTests ? 1 : 0;
    }
}
