#ifndef CHAMOIS_APPLE_FRAMEWORKS_H
#define CHAMOIS_APPLE_FRAMEWORKS_H

/* Access to frameworks that the program loads at their first use (LLP 0006#program-start). The Objective-C files that
 * include this header must not refer to a class, a function, or a constant of a framework by its name, and must not have
 * string literals (@"..."), because each of them links the framework. Use these macros:
 *
 *   CH_CLASS(NSLocale)                  the class, for [CH_CLASS(NSLocale) currentLocale]
 *   CH_SYMBOL(nw_connection_create)     a function, for CH_SYMBOL(nw_connection_create)(endpoint, parameters)
 *   CH_CONSTANT(kSecImportItemIdentity) the value of an exported variable
 */
#if defined(__APPLE__)
#import <Foundation/Foundation.h>

/* Loads Foundation, Security, and Network at the first call, and looks for a class or a symbol. The process ends when it
 * does not exist: all names in the source files are in the SDK. */
Class ch_apple_class(const char *name);
void *ch_apple_symbol(const char *name);

#define CH_CLASS(name) ({ static Class found; if (!found) found = ch_apple_class(#name); (Class)found; })
#define CH_SYMBOL(name) ({ static void *found; if (!found) found = ch_apple_symbol(#name); (__typeof__(&name))found; })
#define CH_CONSTANT(name) (*(__typeof__(&name))ch_apple_symbol(#name))

/* For a variable whose object owns memory that a C function returned (dispatch_data_create_map, nw_endpoint_get_hostname).
 * ARC does not know about this memory, and frees the object after its last use, which can be before the last use of the memory.
 * `(void)object` is not a use. Methods such as UTF8String do not need it. */
#define CH_KEEP __attribute__((objc_precise_lifetime))

/* The string for UTF-8 text, or an empty string for text that is not valid. */
NSString *ch_apple_string(const char *text);
NSString *ch_apple_string_with_length(const char *text, size_t length);

#endif
#endif
