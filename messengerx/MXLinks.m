// Messenger X: open Facebook reels, posts and videos in Facebook X.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// When you tap Facebook content, Messenger asks iOS to open it in the Facebook app with a
// signed link (fb-www-link-secure://...) that only Meta's own Facebook can verify, so a
// sideloaded Facebook lands on its Home tab instead. This hands Facebook the plain address
// instead, as fb://facewebmodal/f?href=<address>, a form Facebook opens directly.
#import <UIKit/UIKit.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "MXTweak.h"

static IMP MXOrigOpenURL;

static NSString *MXQueryValue(NSURL *url, NSString *name) {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name caseInsensitiveCompare:name] == NSOrderedSame && item.value.length) return item.value;
    }
    return nil;
}

static BOOL MXIsFacebookHost(NSString *host) {
    host = host.lowercaseString;
    if (!host.length) return NO;
    for (NSString *domain in @[ @"facebook.com", @"fb.com", @"fb.watch", @"fb.me" ]) {
        if ([host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]]) return YES;
    }
    return NO;
}

/// Pages Facebook X should open; account, login and help pages stay where Messenger sends them.
static BOOL MXIsFacebookContent(NSURL *web) {
    if (!MXIsFacebookHost(web.host)) return NO;
    NSString *path = web.path.lowercaseString ?: @"";
    for (NSString *skip in @[ @"/login", @"/dialog", @"/oauth", @"/v2", @"/v1", @"/checkpoint", @"/recover",
                              @"/help", @"/privacy", @"/policies", @"/legal", @"/settings", @"/business", @"/ads" ]) {
        if ([path hasPrefix:skip]) return NO;
    }
    return YES;
}

/// The web address inside a link Messenger meant for the Facebook app, or nil.
static NSURL *MXWebAddress(NSURL *url, BOOL universalLinksOnly) {
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    BOOL forFacebookApp = [scheme isEqualToString:@"fb-www-link-secure"] || [scheme isEqualToString:@"fb-www-link"] ||
                          [scheme isEqualToString:@"fb"];
    BOOL web = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];

    // App Links data carries the address the link points to: al_applink_data={"target_url": ...}.
    NSString *appLinkData = (forFacebookApp || web) ? MXQueryValue(url, @"al_applink_data") : nil;
    if (appLinkData) {
        id json = [NSJSONSerialization JSONObjectWithData:[appLinkData dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        id target = [json isKindOfClass:NSDictionary.class] ? json[@"target_url"] : nil;
        NSURL *targetURL = [target isKindOfClass:NSString.class] ? [NSURL URLWithString:target] : nil;
        if (targetURL && MXIsFacebookHost(targetURL.host)) return targetURL;
    }
    // fb-www-link-secure://www.facebook.com/reel/<id>/ is the https address under another scheme.
    if (([scheme isEqualToString:@"fb-www-link-secure"] || [scheme isEqualToString:@"fb-www-link"]) && MXIsFacebookHost(url.host)) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        components.scheme = @"https";
        return components.URL;
    }
    // A web address Messenger wanted opened only in the Facebook app.
    if (web && universalLinksOnly && MXIsFacebookHost(url.host)) return url;
    return nil;
}

/// For the log: the link's shape, with numbers and query values left out.
static NSString *MXShape(NSURL *url) {
    NSString *path = url.path ?: @"";
    NSRegularExpression *digits = [NSRegularExpression regularExpressionWithPattern:@"[0-9]{3,}" options:0 error:nil];
    path = [digits stringByReplacingMatchesInString:path options:0 range:NSMakeRange(0, path.length) withTemplate:@"#"];
    NSMutableArray *names = [NSMutableArray array];
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        [names addObject:item.name];
    }
    return [NSString stringWithFormat:@"%@://%@%@%@", url.scheme, url.host ?: @"", path,
            names.count ? [NSString stringWithFormat:@" (%@)", [names componentsJoinedByString:@", "]] : @""];
}

NSURL *MXFacebookXLink(NSURL *url, BOOL universalLinksOnly) {
    NSURL *web = MXWebAddress(url, universalLinksOnly);
    if (!web || !MXIsFacebookContent(web)) return nil;
    NSMutableCharacterSet *allowed = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
    [allowed removeCharactersInString:@"&=+?#/:;,@"];
    NSString *href = [web.absoluteString stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    return href ? [NSURL URLWithString:[@"fb://facewebmodal/f?href=" stringByAppendingString:href]] : nil;
}

static void MXOpenURL(UIApplication *self, SEL _cmd, NSURL *url, NSDictionary *options, void (^completion)(BOOL)) {
    if ([url isKindOfClass:NSURL.class] && FLSettingBool(MXSettingOpenLinks, YES)) {
        BOOL universalOnly = [options[UIApplicationOpenURLOptionUniversalLinksOnly] boolValue];
        NSURL *routed = MXFacebookXLink(url, universalOnly);
        if (routed) {
            NSMutableDictionary *newOptions = [options mutableCopy] ?: [NSMutableDictionary dictionary];
            [newOptions removeObjectForKey:UIApplicationOpenURLOptionUniversalLinksOnly];
            FLLog(@"links: %@ -> Facebook X (%@)", MXShape(url), MXShape([NSURL URLWithString:MXQueryValue(routed, @"href")]));
            ((void (*)(id, SEL, NSURL *, NSDictionary *, id))MXOrigOpenURL)(self, _cmd, routed, newOptions, ^(BOOL opened) {
                if (!opened) FLLog(@"links: iOS couldn't open Facebook X");
                if (completion) completion(opened);
            });
            return;
        }
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme hasPrefix:@"fb"]) FLLog(@"links: left alone %@", MXShape(url));
    }
    ((void (*)(id, SEL, NSURL *, NSDictionary *, id))MXOrigOpenURL)(self, _cmd, url, options, completion);
}

void MXLinksStart(void) {
    // Messenger's own UIApplication subclass overrides this method; every open goes through it.
    if (!FLHookMethod(@"MSGApplication", @selector(openURL:options:completionHandler:), (IMP)MXOpenURL, &MXOrigOpenURL)) {
        FLHookInstanceMethod(UIApplication.class, @selector(openURL:options:completionHandler:), (IMP)MXOpenURL, &MXOrigOpenURL);
    }
}
