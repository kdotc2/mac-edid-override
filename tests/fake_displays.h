// Replaces the display functions with simulated displays, so tests never touch real ones.
// Include it before edid_override.m. Display N exists while the file $FAKE_DISPLAYS/N.factory does:
//   N.factory   EDID of the monitor
//   N.override  active override
//   N.stubborn  if present, the display ignores overrides
//   N.locked    if present, the display keeps its override when it is cleared
//   N.corrupt   if present, clearing leaves a readback that is not an EDID
//   N.unreadable if present, the display can't be read
//   calls       log of "set N" and "clear N"
#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <unistd.h>

static NSString *fakePath(int display, NSString *kind) {
    return [NSString stringWithFormat:@"%s/%d.%@", getenv("FAKE_DISPLAYS"), display, kind];
}

static BOOL fakeExists(int display, NSString *kind) {
    return [[NSFileManager defaultManager] fileExistsAtPath:fakePath(display, kind)];
}

static int g_fakeNext = 0;

static kern_return_t fakeGetServices(CFDictionaryRef matching, io_iterator_t *iter) {
    CFRelease(matching);
    g_fakeNext = 0;
    *iter = 0;
    return 0;
}

static io_service_t fakeNext(void) {
    while (++g_fakeNext < 10) {
        if (fakeExists(g_fakeNext, @"factory")) return g_fakeNext;
    }
    return 0;
}

static kern_return_t fakeProperties(CFMutableDictionaryRef *props) {
    *props = (CFMutableDictionaryRef)CFBridgingRetain([@{@"Location": @"External"} mutableCopy]);
    return 0;
}

static CFTypeRef fakeCreate(CFAllocatorRef allocator, io_service_t service) {
    int display = service;
    return CFNumberCreate(NULL, kCFNumberIntType, &display);
}

static IOReturn fakeCopyEDID(CFTypeRef service, CFDataRef *edid) {
    int display = [(__bridge NSNumber *)service intValue];
    if (fakeExists(display, @"unreadable")) {
        *edid = NULL;
        return 0;
    }
    NSString *kind = fakeExists(display, @"override") ? @"override" : @"factory";
    NSData *data = [NSData dataWithContentsOfFile:fakePath(display, kind)];
    *edid = data ? CFDataCreate(NULL, data.bytes, data.length) : NULL;
    return 0;
}

static IOReturn fakeSetEDID(CFTypeRef service, uint32_t mode, CFDataRef edid) {
    int display = [(__bridge NSNumber *)service intValue];
    FILE *calls = fopen([NSString stringWithFormat:@"%s/calls", getenv("FAKE_DISPLAYS")].UTF8String, "a");
    fprintf(calls, "%s %d\n", mode ? "set" : "clear", display);
    fclose(calls);
    if (mode == 0) {
        if (fakeExists(display, @"corrupt")) {
            // Reads back as 128 zero bytes, which is not an EDID
            [[NSMutableData dataWithLength:128] writeToFile:fakePath(display, @"override") atomically:YES];
        } else if (!fakeExists(display, @"locked")) {
            unlink(fakePath(display, @"override").UTF8String);
        }
    } else if (!fakeExists(display, @"stubborn")) {
        [(__bridge NSData *)edid writeToFile:fakePath(display, @"override") atomically:YES];
    }
    return 0;
}

static void *fakeSymbol(const char *name) {
    if (strcmp(name, "IOAVServiceCreateWithService") == 0) return fakeCreate;
    if (strcmp(name, "IOAVServiceCopyEDID") == 0) return fakeCopyEDID;
    if (strcmp(name, "IOAVServiceSetVirtualEDIDMode") == 0) return fakeSetEDID;
    return NULL;
}

#define IOServiceGetMatchingServices(port, matching, iter) fakeGetServices(matching, iter)
#define IOIteratorNext(iter) fakeNext()
#define IORegistryEntryCreateCFProperties(service, props, allocator, options) fakeProperties(props)
#define IORegistryEntryCopyPath(service, plane) CFStringCreateWithFormat(NULL, NULL, CFSTR("port%d"), (int)(service))
#define IOObjectRelease(object) ((void)(object))
#define dlsym(handle, name) fakeSymbol(name)
#define usleep(microseconds) ((void)0)
