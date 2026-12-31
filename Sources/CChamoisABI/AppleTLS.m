// @ref LLP 0006#program-start -- No code can link Security or Network, because they load Foundation
//
// The functions of Network and Security that ChamoisTLSConnection and ChamoisTLSServer need (ChamoisTLS.swift).
#include "AppleFrameworks.h"

#if defined(__APPLE__)
#include "ChamoisApple.h"
#import <Network/Network.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <stdio.h>

static void ch_copy_text(char *out, size_t cap, const char *text) { snprintf(out, cap, "%s", text ? text : ""); }

/* The text of an error, valid until the autorelease pool ends. */
static const char *ch_error_text(CFErrorRef error) {
    if (!error) return "";
    return [(__bridge NSError *)error localizedDescription].UTF8String;
}

static void ch_with_error(nw_error_t error, void (^body)(ChNwError error)) {
    @autoreleasepool {
        ChNwError result = { CH_NW_ERROR_NONE, 0, "" };
        if (!error) { body(result); return; }
        switch (CH_SYMBOL(nw_error_get_error_domain)(error)) {
        case nw_error_domain_posix: result.domain = CH_NW_ERROR_POSIX; break;
        case nw_error_domain_dns: result.domain = CH_NW_ERROR_DNS; break;
        case nw_error_domain_tls: result.domain = CH_NW_ERROR_TLS; break;
        default: result.domain = CH_NW_ERROR_OTHER; break;
        }
        result.code = CH_SYMBOL(nw_error_get_error_code)(error);
        CFErrorRef cfError = CH_SYMBOL(nw_error_copy_cf_error)(error);
        result.message = ch_error_text(cfError);
        body(result);
        if (cfError) CH_SYMBOL(CFRelease)(cfError);
    }
}

static NSArray *ch_certificates(const ChBytes *certificates, size_t count) {
    NSMutableArray *result = [CH_CLASS(NSMutableArray) array];
    for (size_t i = 0; i < count; i++) {
        NSData *data = [CH_CLASS(NSData) dataWithBytes:certificates[i].bytes length:certificates[i].length];
        SecCertificateRef certificate = CH_SYMBOL(SecCertificateCreateWithData)(NULL, (__bridge CFDataRef)data);
        if (certificate) [result addObject:(__bridge_transfer id)certificate];
    }
    return result;
}

void *ch_nw_identity_import(ChBytes pkcs12, const char *password, const ChBytes *certificates, size_t certificateCount, int32_t *outStatus) {
    @autoreleasepool {
        NSMutableDictionary *options = [CH_CLASS(NSMutableDictionary) dictionary];
        [options setObject:ch_apple_string(password) forKey:(__bridge id)CH_CONSTANT(kSecImportExportPassphrase)];
        if (@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)) {
            [options setObject:[CH_CLASS(NSNumber) numberWithBool:YES] forKey:(__bridge id)CH_CONSTANT(kSecImportToMemoryOnly)];
        }
        CFArrayRef items = NULL;
        NSData *data = [CH_CLASS(NSData) dataWithBytes:pkcs12.bytes length:pkcs12.length];
        *outStatus = CH_SYMBOL(SecPKCS12Import)((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options, &items);
        NSArray *list = (__bridge_transfer NSArray *)items;
        if (*outStatus != errSecSuccess || list.count == 0) return NULL;
        id identity = [[list objectAtIndex:0] objectForKey:(__bridge id)CH_CONSTANT(kSecImportItemIdentity)];
        if (!identity) return NULL;
        NSArray *chain = ch_certificates(certificates, certificateCount);
        sec_identity_t result = chain.count == 0
            ? CH_SYMBOL(sec_identity_create)((__bridge SecIdentityRef)identity)
            : CH_SYMBOL(sec_identity_create_with_certificates)((__bridge SecIdentityRef)identity, (__bridge CFArrayRef)chain);
        return (__bridge_retained void *)result;
    }
}

/* The parts of a certificate chain that JavaScript code can read, and the result of the check. */
static void ch_verify(sec_trust_t secTrust, NSArray *anchors, int32_t rejectsUnauthorized, ChNwVerified verified, sec_protocol_verify_complete_t complete) {
    @autoreleasepool {
        SecTrustRef trust = CH_SYMBOL(sec_trust_copy_ref)(secTrust);
        NSString *subject = nil, *issuer = nil;
        NSArray *chain = (__bridge_transfer NSArray *)CH_SYMBOL(SecTrustCopyCertificateChain)(trust);
        if (chain.count > 0) {
            subject = (__bridge_transfer NSString *)CH_SYMBOL(SecCertificateCopySubjectSummary)((__bridge SecCertificateRef)[chain objectAtIndex:0]);
            issuer = chain.count > 1
                ? (__bridge_transfer NSString *)CH_SYMBOL(SecCertificateCopySubjectSummary)((__bridge SecCertificateRef)[chain objectAtIndex:1])
                : subject;
        }
        if (anchors.count > 0) {
            CH_SYMBOL(SecTrustSetAnchorCertificates)(trust, (__bridge CFArrayRef)anchors);
            CH_SYMBOL(SecTrustSetAnchorCertificatesOnly)(trust, true);
        }
        CFErrorRef error = NULL;
        const bool authorized = CH_SYMBOL(SecTrustEvaluateWithError)(trust, &error);
        verified(authorized, authorized ? NULL : error ? ch_error_text(error) : "CERT_UNTRUSTED", subject.UTF8String, issuer.UTF8String);
        if (error) CH_SYMBOL(CFRelease)(error);
        CH_SYMBOL(CFRelease)(trust);
        complete(authorized || !rejectsUnauthorized);
    }
}

static nw_parameters_t ch_parameters(const ChNwTlsOptions *options, dispatch_queue_t verifyQueue, ChNwVerified verified) {
    const char *serverName = options->serverName;
    const char *const *alpn = options->alpn;
    sec_identity_t identity = (__bridge sec_identity_t)options->identity;
    const int32_t requiresPeer = options->requiresPeerCertificate, rejects = options->rejectsUnauthorized;
    NSArray *anchors = ch_certificates(options->caCertificates, options->caCertificateCount);
    nw_parameters_configure_protocol_block_t tls = ^(nw_protocol_options_t protocol) {
        sec_protocol_options_t security = CH_SYMBOL(nw_tls_copy_sec_protocol_options)(protocol);
        if (serverName) CH_SYMBOL(sec_protocol_options_set_tls_server_name)(security, serverName);
        for (size_t i = 0; alpn && alpn[i]; i++) CH_SYMBOL(sec_protocol_options_add_tls_application_protocol)(security, alpn[i]);
        if (identity) CH_SYMBOL(sec_protocol_options_set_local_identity)(security, identity);
        if (requiresPeer) CH_SYMBOL(sec_protocol_options_set_peer_authentication_required)(security, rejects != 0);
        if (verified) {
            CH_SYMBOL(sec_protocol_options_set_verify_block)(security, ^(sec_protocol_metadata_t metadata, sec_trust_t trust, sec_protocol_verify_complete_t complete) {
                (void)metadata;
                ch_verify(trust, anchors, rejects, verified, complete);
            }, verifyQueue);
        }
    };
    nw_parameters_configure_protocol_block_t tcp = ^(nw_protocol_options_t protocol) {
        CH_SYMBOL(nw_tcp_options_set_no_delay)(protocol, true);
    };
    return CH_SYMBOL(nw_parameters_create_secure_tcp)(tls, tcp);
}

static nw_endpoint_t ch_endpoint(const char *host, uint16_t port) {
    char text[8];
    snprintf(text, sizeof(text), "%u", (unsigned)port);
    return CH_SYMBOL(nw_endpoint_create_host)(host, text);
}

void *ch_nw_connection_create(const ChNwTlsOptions *options, const char *queueLabel, ChNwVerified verified) {
    @autoreleasepool {
        dispatch_queue_t queue = dispatch_queue_create(queueLabel, DISPATCH_QUEUE_SERIAL);
        nw_parameters_t parameters = ch_parameters(options, queue, verified);
        nw_connection_t connection = CH_SYMBOL(nw_connection_create)(ch_endpoint(options->host, options->port), parameters);
        return (__bridge_retained void *)connection;
    }
}

void ch_nw_connection_start(void *handle, const char *queueLabel, void (^onState)(int32_t state, ChNwError error)) {
    nw_connection_t connection = (__bridge nw_connection_t)handle;
    CH_SYMBOL(nw_connection_set_queue)(connection, dispatch_queue_create(queueLabel, DISPATCH_QUEUE_SERIAL));
    CH_SYMBOL(nw_connection_set_state_changed_handler)(connection, ^(nw_connection_state_t state, nw_error_t error) {
        int32_t result = 0;
        switch (state) {
        case nw_connection_state_waiting: result = CH_NW_STATE_WAITING; break;
        case nw_connection_state_ready: result = CH_NW_STATE_READY; break;
        case nw_connection_state_failed: result = CH_NW_STATE_FAILED; break;
        case nw_connection_state_cancelled: result = CH_NW_STATE_CANCELLED; break;
        default: return;
        }
        ch_with_error(error, ^(ChNwError value) { onState(result, value); });
    });
    CH_SYMBOL(nw_connection_start)(connection);
}

/// `isLast` is true at the end of the stream.
void ch_nw_connection_receive(void *handle, uint32_t maximum, void (^onBytes)(const uint8_t *bytes, size_t length, int32_t isLast, ChNwError error)) {
    nw_connection_t connection = (__bridge nw_connection_t)handle;
    CH_SYMBOL(nw_connection_receive)(connection, 1, maximum, ^(dispatch_data_t content, nw_content_context_t context, bool isComplete, nw_error_t error) {
        const void *bytes = NULL;
        size_t length = 0;
        // `whole` owns the bytes. Data with more than one part is a new copy.
        CH_KEEP dispatch_data_t whole = content ? dispatch_data_create_map(content, &bytes, &length) : nil;
        ch_with_error(error, ^(ChNwError value) { onBytes((const uint8_t *)bytes, length, isComplete, value); });
    });
}

void ch_nw_connection_send(void *handle, const uint8_t *bytes, size_t length, int32_t isLast, void (^onSent)(ChNwError error)) {
    nw_connection_t connection = (__bridge nw_connection_t)handle;
    dispatch_data_t content = length > 0 ? dispatch_data_create(bytes, length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT) : nil;
    nw_content_context_t context = isLast ? CH_CONSTANT(_nw_content_context_final_send) : CH_CONSTANT(_nw_content_context_default_message);
    CH_SYMBOL(nw_connection_send)(connection, content, context, isLast != 0, ^(nw_error_t error) { ch_with_error(error, onSent); });
}

static void ch_address(nw_endpoint_t source, ChTcpAddrInfo *out) {
    CH_KEEP nw_endpoint_t endpoint = source;
    memset(out, 0, sizeof(*out));
    out->family = 4;
    if (!endpoint) return;
    out->port = CH_SYMBOL(nw_endpoint_get_port)(endpoint);
    if (CH_SYMBOL(nw_endpoint_get_type)(endpoint) == nw_endpoint_type_address) {
        const struct sockaddr *address = CH_SYMBOL(nw_endpoint_get_address)(endpoint);
        if (address->sa_family == AF_INET6) {
            out->family = 6;
            inet_ntop(AF_INET6, &((const struct sockaddr_in6 *)address)->sin6_addr, out->address, sizeof(out->address));
        } else if (address->sa_family == AF_INET) {
            inet_ntop(AF_INET, &((const struct sockaddr_in *)address)->sin_addr, out->address, sizeof(out->address));
        }
        return;
    }
    ch_copy_text(out->address, sizeof(out->address), CH_SYMBOL(nw_endpoint_get_hostname)(endpoint));
    if (strchr(out->address, ':')) out->family = 6;
}

void ch_nw_connection_info(void *handle, ChTlsConnInfo *info, ChTcpAddrInfo *local, ChTcpAddrInfo *peer) {
    @autoreleasepool {
        nw_connection_t connection = (__bridge nw_connection_t)handle;
        memset(info, 0, sizeof(*info));
        const char *protocol = "TLSv1.2";
        nw_protocol_metadata_t metadata = CH_SYMBOL(nw_connection_copy_protocol_metadata)(connection, CH_SYMBOL(nw_protocol_copy_tls_definition)());
        if (metadata) {
            CH_KEEP sec_protocol_metadata_t security = CH_SYMBOL(nw_tls_copy_sec_protocol_metadata)(metadata);
            switch ((int)CH_SYMBOL(sec_protocol_metadata_get_negotiated_tls_protocol_version)(security)) {
            case 0x0304: protocol = "TLSv1.3"; break;
            case 0x0302: protocol = "TLSv1.1"; break;
            case 0x0301: protocol = "TLSv1"; break;
            default: break;
            }
            ch_copy_text(info->alpn, sizeof(info->alpn), CH_SYMBOL(sec_protocol_metadata_get_negotiated_protocol)(security));
        }
        ch_copy_text(info->protocol, sizeof(info->protocol), protocol);
        nw_path_t path = CH_SYMBOL(nw_connection_copy_current_path)(connection);
        ch_address(path ? CH_SYMBOL(nw_path_copy_effective_local_endpoint)(path) : nil, local);
        ch_address(path ? CH_SYMBOL(nw_path_copy_effective_remote_endpoint)(path) : nil, peer);
    }
}

void ch_nw_connection_cancel(void *connection) { CH_SYMBOL(nw_connection_cancel)((__bridge nw_connection_t)connection); }

void *ch_nw_listener_create(const ChNwTlsOptions *options) {
    @autoreleasepool {
        nw_parameters_t parameters = ch_parameters(options, nil, nil);
        CH_SYMBOL(nw_parameters_set_reuse_local_address)(parameters, true);
        nw_listener_t listener;
        if (options->host) {
            CH_SYMBOL(nw_parameters_set_local_endpoint)(parameters, ch_endpoint(options->host, options->port));
            listener = CH_SYMBOL(nw_listener_create)(parameters);
        } else {
            char port[8];
            snprintf(port, sizeof(port), "%u", (unsigned)options->port);
            listener = CH_SYMBOL(nw_listener_create_with_port)(port, parameters);
        }
        return (__bridge_retained void *)listener;
    }
}

void ch_nw_listener_start(void *handle, const char *queueLabel, void (^onState)(int32_t state, uint16_t port, ChNwError error),
                          void (^onConnection)(void *connection)) {
    nw_listener_t listener = (__bridge nw_listener_t)handle;
    CH_SYMBOL(nw_listener_set_queue)(listener, dispatch_queue_create(queueLabel, DISPATCH_QUEUE_SERIAL));
    __weak nw_listener_t weakListener = listener;
    CH_SYMBOL(nw_listener_set_state_changed_handler)(listener, ^(nw_listener_state_t state, nw_error_t error) {
        int32_t result = 0;
        uint16_t port = 0;
        switch (state) {
        case nw_listener_state_ready: {
            result = CH_NW_STATE_READY;
            nw_listener_t ready = weakListener;
            if (ready) port = CH_SYMBOL(nw_listener_get_port)(ready);
            break;
        }
        case nw_listener_state_failed: result = CH_NW_STATE_FAILED; break;
        case nw_listener_state_cancelled: result = CH_NW_STATE_CANCELLED; break;
        default: return;
        }
        ch_with_error(error, ^(ChNwError value) { onState(result, port, value); });
    });
    CH_SYMBOL(nw_listener_set_new_connection_handler)(listener, ^(nw_connection_t connection) {
        onConnection((__bridge_retained void *)connection);
    });
    CH_SYMBOL(nw_listener_start)(listener);
}

void ch_nw_listener_cancel(void *listener) { CH_SYMBOL(nw_listener_cancel)((__bridge nw_listener_t)listener); }

#endif
