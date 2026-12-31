// @ref LLP 0006#program-start -- No code can link Foundation, because it takes about a third of the start time of a program
//
// HTTP requests with NSURLSession for `fetch` (HTTPClient.swift).
#include "AppleFrameworks.h"

#if defined(__APPLE__)
#include "ChamoisApple.h"
#import <objc/runtime.h>
#import <stdlib.h>

/* The blocks of one request. */
@interface ChHttpHandlers : NSObject {
@public
    void (^onResponse)(const ChHttpResponse *);
    void (^onData)(const uint8_t *, size_t);
    void (^onEnd)(const char *);
}
@end

@implementation ChHttpHandlers
@end

static void ch_http_report(NSURLResponse *response, void (^visit)(const ChHttpResponse *)) {
    ChHttpResponse result = { 0, response.URL.absoluteString.UTF8String, NULL, 0 };
    if (![response isKindOfClass:CH_CLASS(NSHTTPURLResponse)]) {
        visit(&result);
        return;
    }
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    NSDictionary *fields = http.allHeaderFields;
    const char **headers = malloc((fields.count * 2 + 1) * sizeof(char *));
    if (!headers) abort();
    size_t count = 0;
    for (id name in fields) {
        const char *key = [name description].UTF8String;
        const char *value = [[fields objectForKey:name] description].UTF8String;
        if (!key || !value) continue;
        headers[count * 2] = key;
        headers[count * 2 + 1] = value;
        count++;
    }
    result.status = (int32_t)http.statusCode;
    result.headers = headers;
    result.headerCount = count;
    visit(&result);
    free(headers);
}

static void ch_http_give(NSData *data, void (^visit)(const uint8_t *, size_t)) {
    // The data of a response can have many parts.
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
        (void)stop;
        if (range.length > 0) visit(bytes, range.length);
    }];
}

/* The delegate of the shared session. The handlers of a request are an associated object of its task. */
@interface ChHttpDelegate : NSObject <NSURLSessionDataDelegate>
@end

static const char ch_handlers_key;

static ChHttpHandlers *ch_handlers(NSURLSessionTask *task) { return objc_getAssociatedObject(task, &ch_handlers_key); }

@implementation ChHttpDelegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    @autoreleasepool { ch_http_report(response, ch_handlers(task)->onResponse); }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    @autoreleasepool { ch_http_give(data, ch_handlers(task)->onData); }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    @autoreleasepool {
        ch_handlers(task)->onEnd(error ? error.localizedDescription.UTF8String : NULL);
        // The blocks can keep the task.
        objc_setAssociatedObject(task, &ch_handlers_key, nil, OBJC_ASSOCIATION_RETAIN);
    }
}
@end

static void ch_http_make_session(void *context) {
    @autoreleasepool {
        NSURLSessionConfiguration *configuration = [CH_CLASS(NSURLSessionConfiguration) defaultSessionConfiguration];
        *(void **)context = (__bridge_retained void *)[CH_CLASS(NSURLSession) sessionWithConfiguration:configuration
                                                                                              delegate:[[ChHttpDelegate alloc] init]
                                                                                         delegateQueue:nil];
    }
}

void *ch_http_start(void *session, const ChHttpRequest *request, void (^onResponse)(const ChHttpResponse *response),
                    void (^onData)(const uint8_t *bytes, size_t length), void (^onEnd)(const char *error)) {
    @autoreleasepool {
        NSURL *url = [CH_CLASS(NSURL) URLWithString:ch_apple_string(request->url)];
        if (!url) return NULL;
        NSMutableURLRequest *message = [CH_CLASS(NSMutableURLRequest) requestWithURL:url];
        message.HTTPMethod = ch_apple_string(request->method);
        for (size_t i = 0; i < request->headerCount; i++) {
            [message setValue:ch_apple_string(request->headers[i * 2 + 1]) forHTTPHeaderField:ch_apple_string(request->headers[i * 2])];
        }
        if (request->hasBody) message.HTTPBody = [CH_CLASS(NSData) dataWithBytes:request->body length:request->bodyLength];
        if (session) {
            NSURLSessionDataTask *task = [(__bridge NSURLSession *)session dataTaskWithRequest:message
                                                                             completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                if (error) {
                    onEnd(error.localizedDescription.UTF8String);
                    return;
                }
                ch_http_report(response, onResponse);
                if (data) ch_http_give(data, onData);
                onEnd(NULL);
            }];
            [task resume];
            return (__bridge_retained void *)task;
        }
        static dispatch_once_t once;
        static void *shared;
        dispatch_once_f(&once, &shared, ch_http_make_session);
        NSURLSessionDataTask *task = [(__bridge NSURLSession *)shared dataTaskWithRequest:message];
        ChHttpHandlers *handlers = [[ChHttpHandlers alloc] init];
        handlers->onResponse = onResponse;
        handlers->onData = onData;
        handlers->onEnd = onEnd;
        objc_setAssociatedObject(task, &ch_handlers_key, handlers, OBJC_ASSOCIATION_RETAIN);
        [task resume];
        return (__bridge_retained void *)task;
    }
}

void ch_http_cancel(void *task) { [(__bridge NSURLSessionTask *)task cancel]; }

#endif
