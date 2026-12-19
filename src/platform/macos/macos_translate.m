/*
 * macos_translate.m
 *
 * Keychain storage for the translation API key and OpenAI-compatible
 * chat-completions requests for the screenshot translation feature.
 */

#import "macos_platform.h"
#import <ImageIO/ImageIO.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kTranslateService = @"io.github.mrtangluyao.sniplite-next.translate";
static NSString *const kTranslateAccount = @"api-key";
static NSString *const kTranslateDeeplAccount = @"api-key-deepl";

static NSData *cached_keys[2];
static bool keys_loaded[2];

static int translate_provider(void) {
    return snip_core_translate_provider() == 1 ? 1 : 0;
}

static NSMutableDictionary *key_query(int provider) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kTranslateService,
        (__bridge id)kSecAttrAccount: provider ? kTranslateDeeplAccount : kTranslateAccount,
    } mutableCopy];
}

static NSData *keychain_key(void) {
    int provider = translate_provider();
    if (keys_loaded[provider]) return cached_keys[provider];
    NSMutableDictionary *query = key_query(provider);
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef item = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &item);
    keys_loaded[provider] = YES;
    if (status != errSecSuccess || !item) {
        cached_keys[provider] = nil;
        return nil;
    }
    cached_keys[provider] = CFBridgingRelease(item);
    return cached_keys[provider];
}

bool macos_translate_has_key(void) {
    NSData *key = keychain_key();
    return key.length > 0;
}

bool macos_translate_save_key(const char *text_utf8, size_t len) {
    int provider = translate_provider();
    NSData *data = text_utf8 && len ? [NSData dataWithBytes:text_utf8 length:len] : nil;
    NSMutableDictionary *query = key_query(provider);
    SecItemDelete((__bridge CFDictionaryRef)query);
    if (!data.length) {
        cached_keys[provider] = nil;
        keys_loaded[provider] = YES;
        snip_core_set_translate_key_state(false);
        return YES;
    }
    query[(__bridge id)kSecValueData] = data;
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    if (status != errSecSuccess) return NO;
    cached_keys[provider] = data;
    keys_loaded[provider] = YES;
    snip_core_set_translate_key_state(true);
    return YES;
}

static NSString *trimmed(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

bool macos_translate_request(void *ctx,
                             const char *url_utf8,
                             size_t url_len,
                             const char *body_utf8,
                             size_t body_len,
                             const char *api_key_utf8,
                             size_t api_key_len,
                             snip_translate_callback_t callback,
                             void *user_data) {
    (void)ctx;
    if (!callback || !url_utf8 || !body_utf8) return false;
    NSString *url_text = trimmed([[NSString alloc] initWithBytes:url_utf8 length:url_len encoding:NSUTF8StringEncoding]);
    NSURL *url = url_text.length ? [NSURL URLWithString:url_text] : nil;
    if (!url || !url.host.length ||
        !([url.scheme.lowercaseString isEqualToString:@"http"] || [url.scheme.lowercaseString isEqualToString:@"https"]))
        return false;
    NSData *body = [NSData dataWithBytes:body_utf8 length:body_len];
    NSString *key = nil;
    if (api_key_utf8 && api_key_len > 0) {
        key = [[NSString alloc] initWithBytes:api_key_utf8 length:api_key_len encoding:NSUTF8StringEncoding];
    } else {
        NSData *stored = keychain_key();
        if (stored.length > 0) key = [[NSString alloc] initWithData:stored encoding:NSUTF8StringEncoding];
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 60.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (key.length > 0) {
        NSString *scheme = translate_provider() ? @"DeepL-Auth-Key " : @"Bearer ";
        [request setValue:[scheme stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    }
    request.HTTPBody = body;

    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSData *reply = data ?: NSData.data;
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *failure = nil;
        bool ok = NO;
        if (error) {
            failure = error.localizedDescription ?: @"network error";
        } else if (status < 200 || status >= 300) {
            NSString *detail = [[NSString alloc] initWithData:reply encoding:NSUTF8StringEncoding];
            id parsed = nil;
            if (reply.length) parsed = [NSJSONSerialization JSONObjectWithData:reply options:0 error:NULL];
            if ([parsed isKindOfClass:NSDictionary.class]) {
                id err = parsed[@"error"];
                if ([err isKindOfClass:NSDictionary.class] && [err[@"message"] isKindOfClass:NSString.class])
                    detail = err[@"message"];
                else if ([err isKindOfClass:NSString.class]) detail = err;
                else if ([parsed[@"message"] isKindOfClass:NSString.class]) detail = parsed[@"message"];
            }
            detail = detail ?: @"";
            if (detail.length > 120) detail = [detail substringToIndex:120];
            failure = [NSString stringWithFormat:@"HTTP %ld%@%@", (long)status, detail.length ? @" " : @"", detail];
        } else {
            ok = YES;
        }
        NSData *err_data = failure.length ? [failure dataUsingEncoding:NSUTF8StringEncoding] : NSData.data;
        /* Reply and error are borrowed only for this callback. */
        dispatch_async(dispatch_get_main_queue(), ^{
            callback(ok,
                     reply.length ? (const char *)reply.bytes : "",
                     reply.length,
                     err_data.length ? (const char *)err_data.bytes : "",
                     err_data.length,
                     user_data);
        });
    }];
    [task resume];
    return true;
}

static unsigned translate_test_generation;

static void translate_test_callback(bool ok,
                                    const char *response,
                                    size_t response_len,
                                    const char *error,
                                    size_t error_len,
                                    void *user_data) {
    (void)response;
    (void)response_len;
    unsigned *token = user_data;
    bool current = token && *token == translate_test_generation;
    free(token);
    if (!current) return;
    if (ok) {
        macos_notice(macos_label("Connection OK"));
        return;
    }
    NSString *detail = error_len ? [[NSString alloc] initWithBytes:error length:error_len encoding:NSUTF8StringEncoding] : nil;
    if (detail.length) {
        macos_notice([NSString stringWithFormat:@"%@ — %@", macos_label("Connection failed. Check the translation settings."), detail]);
    } else {
        macos_notice(macos_label("Connection failed. Check the translation settings."));
    }
}

void macos_translate_test(void) {
    BOOL deepl = translate_provider() == 1;
    NSString *base = trimmed([NSString stringWithUTF8String:snip_core_translate_base_url()] ?: @"");
    NSString *model = trimmed([NSString stringWithUTF8String:snip_core_translate_model()] ?: @"");
    if (!base.length || (!deepl && !model.length)) {
        macos_notice(macos_label("Connection failed. Check the translation settings."));
        return;
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:base];
    if (!components || !components.host.length ||
        !([components.scheme.lowercaseString isEqualToString:@"http"] || [components.scheme.lowercaseString isEqualToString:@"https"])) {
        macos_notice(macos_label("Invalid API URL"));
        return;
    }
    if (!deepl) {
        NSString *path = components.path ?: @"";
        if (![path hasSuffix:@"/chat/completions"]) {
            while ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
            components.path = [path stringByAppendingString:@"/chat/completions"];
        }
    }
    NSURL *url = components.URL;
    if (!url) {
        macos_notice(macos_label("Invalid API URL"));
        return;
    }
    NSDictionary *payload = nil;
    if (deepl) {
        NSString *target = [NSString stringWithUTF8String:snip_core_translate_deepl_target()] ?: @"EN-US";
        payload = @{
            @"text": @[@"Hello"],
            @"target_lang": target,
            @"split_sentences": @"0",
        };
    } else {
        NSString *target = [NSString stringWithUTF8String:snip_core_translate_target_prompt()] ?: @"English";
        NSString *system = @"You are a translation engine. Reply with JSON only: {\"translations\":[\"...\"]}";
        NSString *user = [NSString stringWithFormat:@"Target language: %@\nLines:\n[\"Hello\"]", target];
        payload = @{
            @"model": model,
            @"temperature": @0,
            @"messages": @[
                @{ @"role": @"system", @"content": system },
                @{ @"role": @"user", @"content": user },
            ],
        };
    }
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
    if (!body) {
        macos_notice(macos_label("Connection failed. Check the translation settings."));
        return;
    }
    unsigned generation = ++translate_test_generation;
    macos_notice(macos_label("Testing connection…"));
    unsigned *token = malloc(sizeof(unsigned));
    if (!token) return;
    *token = generation;
    const char *url_utf8 = url.absoluteString.UTF8String;
    if (!macos_translate_request(NULL, url_utf8, strlen(url_utf8), body.bytes, body.length, "", 0,
                                 translate_test_callback, token)) {
        free(token);
        macos_notice(macos_label("Invalid API URL"));
    }
}

static CGImageRef vision_scaled_image(CGImageRef source, int32_t max_side) {
    size_t width = CGImageGetWidth(source);
    size_t height = CGImageGetHeight(source);
    if (width == 0 || height == 0) return NULL;
    if (max_side <= 0 || (width <= (size_t)max_side && height <= (size_t)max_side)) {
        CGImageRetain(source);
        return source;
    }
    double factor = (double)max_side / (double)(width > height ? width : height);
    size_t out_w = (size_t)MAX(1.0, floor((double)width * factor + 0.5));
    size_t out_h = (size_t)MAX(1.0, floor((double)height * factor + 0.5));
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, out_w, out_h, 8, out_w * 4, space,
        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)out_w, (CGFloat)out_h));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)out_w, (CGFloat)out_h), source);
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

char *macos_translate_image_base64(void *ctx,
                                   const uint32_t *px,
                                   int32_t w,
                                   int32_t h,
                                   int32_t stride,
                                   int32_t max_side,
                                   size_t *out_len) {
    (void)ctx;
    if (out_len) *out_len = 0;
    if (!px || w <= 0 || h <= 0 || stride < w) return NULL;
    CGImageRef source = macos_create_cgimage_from_bgra(px, w, h, stride);
    if (!source) return NULL;
    CGImageRef image = vision_scaled_image(source, max_side);
    CGImageRelease(source);
    if (!image) return NULL;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    bool ok = false;
    if (dest) {
        NSDictionary *options = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.72 };
        CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)options);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CGImageRelease(image);
    if (!ok || !data.length) return NULL;
    NSString *encoded = [data base64EncodedStringWithOptions:0];
    if (!encoded.length) return NULL;
    size_t length = encoded.length;
    char *buffer = malloc(length + 1);
    if (!buffer) return NULL;
    memcpy(buffer, encoded.UTF8String, length);
    buffer[length] = 0;
    if (out_len) *out_len = length;
    return buffer;
}

void macos_translate_image_free(void *ctx, char *data) {
    (void)ctx;
    free(data);
}
