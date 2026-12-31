// @ref LLP 0006#program-start -- No code can link Foundation, because it takes about a third of the start time of a program
#include "AppleFrameworks.h"

#if defined(__APPLE__)
#include "ChamoisApple.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <stdlib.h>

static void ch_apple_load(void *context) {
    (void)context;
    // CommonCrypto and libdispatch are in libSystem, which each process has.
    dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/Frameworks/Network.framework/Network", RTLD_LAZY | RTLD_GLOBAL);
}

static void ch_apple_load_once(void) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, ch_apple_load);
}

Class ch_apple_class(const char *name) {
    ch_apple_load_once();
    Class found = objc_getClass(name);
    if (!found) {
        fprintf(stderr, "chamois: the class %s does not exist\n", name);
        abort();
    }
    return found;
}

void *ch_apple_symbol(const char *name) {
    ch_apple_load_once();
    void *found = dlsym(RTLD_DEFAULT, name);
    if (!found) {
        fprintf(stderr, "chamois: the symbol %s does not exist\n", name);
        abort();
    }
    return found;
}

NSString *ch_apple_string_with_length(const char *text, size_t length) {
    NSString *string = [[CH_CLASS(NSString) alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    return string ? string : [CH_CLASS(NSString) string];
}

NSString *ch_apple_string(const char *text) { return ch_apple_string_with_length(text ? text : "", text ? strlen(text) : 0); }

void ch_apple_release(void *object) {
    if (object) (void)(__bridge_transfer id)object;
}

#endif
