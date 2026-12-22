// WDALite — a single-file XCUITest automation server for iOS Simulator whose routes are JavaScript, loaded at runtime.
// HTTP/JSON directly on port $WDA_PORT (default 8100, bound to 0.0.0.0).
//
// Native routes:
//   GET  /status                 -> {ready, device:{udid, name, model, os, build, screen, scale, hinge?}, routes}
//   GET  /screenshot.jpg         -> raw image/jpeg, 1x points (matches /ui coordinates)
//   POST /routes  <js source>    -> replace all routes: runs the source in a fresh context and serves its global `routes`,
//                                   {"METHOD /path": function(body) -> value}; a source that throws leaves the old ones
//   POST /eval    <js source>    -> the value of the source, evaluated in the routes' context
//   POST /quit                   -> stop the server and end the session
// Any other route calls routes[route] with the JSON body and answers {value}, or {error} with the thrown status
// (an Error's `status`, else 500).
//
// JavaScript globals:
//   send(target, selector, ...args)    sends an Objective-C message. target is an object or a class name; objects and
//                                      selectors are passed as strings, numbers and BOOLs as numbers, structs as flat arrays
//                                      of doubles (CGPoint, CGVector, CGRect…), pointers only as null. Foundation results
//                                      arrive as JS values; other objects as opaque handles to send to again.
//   jpeg(image, quality, scale?) -> base64   crop(image, [x, y, w, h]) -> image in points   tapAsync(x, y, hold)   log(...)

#import <JavaScriptCore/JavaScriptCore.h>
#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#import <objc/message.h>
#import <netinet/in.h>
#import <sys/socket.h>

@interface WDALite : XCTestCase
@end

static JSContext *gJS;
static volatile BOOL gQuit;

static id Unbox(JSValue *v)
{
  return v.isNull || v.isUndefined ? nil : v.toObject;
}

static const char *Unqualified(const char *type)
{
  while (*type && strchr("rnNoORVA", *type)) type++;
  return type;
}

// One message through NSInvocation, marshalling by the method's type encodings.
static id Send(id target, NSString *name, NSArray<JSValue *> *args)
{
  SEL sel = NSSelectorFromString(name);
  NSMethodSignature *sig = [target methodSignatureForSelector:sel];
  if (!sig) {
    @throw [NSException exceptionWithName:@"400" reason:[NSString stringWithFormat:@"%@ does not respond to %@", target, name]
                                 userInfo:nil];
  }
  if (sig.numberOfArguments - 2 != args.count) {
    @throw [NSException exceptionWithName:@"400" reason:[NSString stringWithFormat:@"%@ takes %lu arguments", name,
                                                         (unsigned long)sig.numberOfArguments - 2] userInfo:nil];
  }
  NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
  [inv retainArguments];
  inv.target = target;
  inv.selector = sel;
  for (NSUInteger i = 0; i < args.count; i++) {
    const char *type = Unqualified([sig getArgumentTypeAtIndex:i + 2]);
    NSUInteger size;
    NSGetSizeAndAlignment(type, &size, NULL);
    double buf[8] = {0};
    NSCAssert(size <= sizeof buf, @"argument %lu of %@ is too large", (unsigned long)i, name);
    JSValue *a = args[i];
    switch (*type) {
      case '@': case '#': { __unsafe_unretained id o = Unbox(a); memcpy(buf, &o, sizeof o); break; }
      case ':': { SEL s = NSSelectorFromString(a.toString); memcpy(buf, &s, sizeof s); break; }
      case '^': case '*': NSCAssert(a.isNull || a.isUndefined, @"pointer arguments of %@ must be null", name); break;
      case 'f': *(float *)buf = (float)a.toDouble; break;
      case 'd': *buf = a.toDouble; break;
      case '{': {
        NSArray<NSNumber *> *n = a.toArray;
        NSCAssert(n.count * sizeof(double) == size, @"argument %lu of %@ needs %lu numbers", (unsigned long)i, name,
                 (unsigned long)(size / sizeof(double)));
        for (NSUInteger j = 0; j < n.count; j++) buf[j] = n[j].doubleValue;
        break;
      }
      default: { long long v = a.toNumber.longLongValue; memcpy(buf, &v, size); break; }  // integers, BOOL; little-endian
    }
    [inv setArgument:buf atIndex:i + 2];
  }
  // Cocoa method families: init consumes its receiver, and alloc/new/copy/mutableCopy/init return +1.
  NSString *family = [name stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"_"]];
  NSRange word = [family rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet.invertedSet];
  family = word.location == NSNotFound ? family : [family substringToIndex:word.location];
  BOOL owned = [@[@"alloc", @"new", @"copy", @"init"] containsObject:family]
    || ([family isEqual:@"mutable"] && [[name stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"_"]]
                                        hasPrefix:@"mutableCopy"]);
  if ([family isEqual:@"init"]) CFBridgingRetain(target);
  [inv invoke];

  const char *type = Unqualified(sig.methodReturnType);
  if (*type == 'v') return nil;
  double buf[8] = {0};
  NSCAssert(sig.methodReturnLength <= sizeof buf, @"the result of %@ is too large", name);
  [inv getReturnValue:buf];
  switch (*type) {
    case '@': case '#': {
      void *o;
      memcpy(&o, buf, sizeof o);
      return owned ? (__bridge_transfer id)o : (__bridge id)o;
    }
    case ':': return NSStringFromSelector(*(SEL *)buf);
    case '*': return *(char **)buf ? @(*(char **)buf) : nil;
    case '^': return @((uintptr_t)*(void **)buf);
    case 'B': return @(*(bool *)buf);
    case 'c': return @(*(char *)buf);
    case 'C': return @(*(unsigned char *)buf);
    case 's': return @(*(short *)buf);
    case 'S': return @(*(unsigned short *)buf);
    case 'i': return @(*(int *)buf);
    case 'I': return @(*(unsigned *)buf);
    case 'l': case 'q': return @(*(long long *)buf);
    case 'L': case 'Q': return @(*(unsigned long long *)buf);
    case 'f': return @(*(float *)buf);
    case 'd': return @(*buf);
    case '{': {
      NSMutableArray<NSNumber *> *n = [NSMutableArray array];
      for (NSUInteger j = 0; j < sig.methodReturnLength / sizeof(double); j++) [n addObject:@(buf[j])];
      return n;
    }
  }
  @throw [NSException exceptionWithName:@"400" reason:[NSString stringWithFormat:@"%@ returns unsupported %s", name, type]
                               userInfo:nil];
}

// Native errors become JS exceptions carrying the HTTP status, so routes can catch them or let them answer.
static void Raise(NSInteger status, NSString *message)
{
  JSContext *ctx = JSContext.currentContext;
  JSValue *error = [JSValue valueWithNewErrorFromMessage:message inContext:ctx];
  error[@"status"] = @(status);
  ctx.exception = error;
}

static NSData *RenderJPEG(UIImage *image, double quality, double scale)
{
  if (scale > 0) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.scale = scale;
    fmt.opaque = YES;
    image = [[[UIGraphicsImageRenderer alloc] initWithSize:image.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *c) {
      [image drawInRect:(CGRect){CGPointZero, image.size}];
    }];
  }
  return UIImageJPEGRepresentation(image, quality);
}

static JSContext *NewContext(void)
{
  JSContext *ctx = [JSContext new];
  ctx[@"send"] = ^id {
    NSArray<JSValue *> *a = JSContext.currentArguments;
    @try {
      if (a.count < 2) @throw [NSException exceptionWithName:@"400" reason:@"send(target, selector, ...args)" userInfo:nil];
      id target = a[0].isString ? NSClassFromString(a[0].toString) : Unbox(a[0]);
      if (!target) {
        @throw [NSException exceptionWithName:@"400" reason:[NSString stringWithFormat:@"No target for %@", a[1].toString]
                                     userInfo:nil];
      }
      return Send(target, a[1].toString, [a subarrayWithRange:NSMakeRange(2, a.count - 2)]);
    } @catch (NSException *e) {
      Raise(e.name.integerValue ?: 500, e.reason ?: e.name);
      return nil;
    }
  };
  ctx[@"jpeg"] = ^NSString *(UIImage *image, double quality, JSValue *scaleVal) {
    return [RenderJPEG(image, quality, scaleVal.isNumber ? scaleVal.toDouble : 0) base64EncodedStringWithOptions:0];
  };
  ctx[@"crop"] = ^UIImage *(UIImage *image, NSArray<NSNumber *> *r) {
    CGFloat s = image.scale;
    CGImageRef crop = r.count == 4 ? CGImageCreateWithImageInRect(image.CGImage, CGRectMake(r[0].doubleValue * s,
      r[1].doubleValue * s, r[2].doubleValue * s, r[3].doubleValue * s)) : NULL;
    if (!crop) return Raise(400, @"rect is outside the screen"), nil;
    UIImage *cropped = [UIImage imageWithCGImage:crop scale:s orientation:UIImageOrientationUp];
    CGImageRelease(crop);
    return cropped;
  };
  ctx[@"log"] = ^{
    NSLog(@"WDALite: %@", [JSContext.currentArguments componentsJoinedByString:@" "]);
  };
  // One touch at a screen point, held for `hold` seconds, started without waiting for it to finish: bursts timed by the
  // caller keep exact gaps. The synthesizer requires a completion block, which `send` cannot pass (a nil one crashes).
  ctx[@"tapAsync"] = ^(double x, double y, double hold) {
    id record = ((id (*)(id, SEL, NSString *, long long))objc_msgSend)([NSClassFromString(@"XCSynthesizedEventRecord") alloc],
      NSSelectorFromString(@"initWithName:interfaceOrientation:"), @"tapAsync", UIInterfaceOrientationPortrait);
    id path = ((id (*)(id, SEL, CGPoint, double))objc_msgSend)([NSClassFromString(@"XCPointerEventPath") alloc],
      NSSelectorFromString(@"initForTouchAtPoint:offset:"), CGPointMake(x, y), 0);
    ((void (*)(id, SEL, double))objc_msgSend)(path, NSSelectorFromString(@"liftUpAtOffset:"), hold);
    ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
    id synthesizer = ((id (*)(id, SEL))objc_msgSend)(XCUIDevice.sharedDevice, NSSelectorFromString(@"eventSynthesizer"));
    ((void (*)(id, SEL, id, void (^)(BOOL, NSError *)))objc_msgSend)(synthesizer,
      NSSelectorFromString(@"synthesizeEvent:completion:"), record, ^(BOOL ok, NSError *error) {});
  };
  return ctx;
}

static void RespondData(int fd, NSInteger status, NSString *contentType, NSData *body)
{
  NSMutableData *out = [[NSString stringWithFormat:
    @"HTTP/1.1 %ld X\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
    (long)status, contentType, (unsigned long)body.length] dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
  [out appendData:body];
  for (size_t sent = 0; sent < out.length;) {
    ssize_t n = send(fd, (const char *)out.bytes + sent, out.length - sent, 0);
    if (n <= 0) break;
    sent += (size_t)n;
  }
}

static void Respond(int fd, NSInteger status, id obj)
{
  RespondData(fd, status, @"application/json", [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil]);
}

static void Serve(int fd)
{
  NSMutableData *buf = [NSMutableData data];
  NSRange end = NSMakeRange(NSNotFound, 0);
  NSUInteger need = NSUIntegerMax;
  char tmp[65536];
  for (ssize_t n; buf.length < need && (n = recv(fd, tmp, sizeof tmp, 0)) > 0;) {
    [buf appendBytes:tmp length:(NSUInteger)n];
    if (end.location != NSNotFound) continue;
    end = [buf rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, buf.length)];
    if (end.location == NSNotFound) continue;
    NSString *head = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, end.location)] encoding:NSUTF8StringEncoding];
    NSRange cl = [head rangeOfString:@"content-length:\\s*\\d+" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch];
    need = NSMaxRange(end) + (cl.location == NSNotFound ? 0
      : (NSUInteger)[[head substringWithRange:cl] componentsSeparatedByString:@":"][1].integerValue);
  }
  if (end.location == NSNotFound) return;

  NSArray<NSString *> *lines = [[[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, end.location)]
                                                      encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\r\n"];
  NSArray<NSString *> *request = [lines.firstObject componentsSeparatedByString:@" "];
  if (request.count < 2) return Respond(fd, 400, @{@"error": @"bad request"});
  NSData *raw = [buf subdataWithRange:NSMakeRange(NSMaxRange(end), buf.length - NSMaxRange(end))];
  NSString *route = [NSString stringWithFormat:@"%@ %@", request[0], [request[1] componentsSeparatedByString:@"?"][0]];

  __block NSInteger status = 200;
  __block id result;
  __block NSData *rawJPEG;
  dispatch_sync(dispatch_get_main_queue(), ^{
    if ([route isEqual:@"GET /screenshot.jpg"]) {
      rawJPEG = RenderJPEG(XCUIScreen.mainScreen.screenshot.image, 0.8, 1);
      return;
    }
    if ([route isEqual:@"GET /status"]) {
      NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
      NSCAssert(env[@"SIMULATOR_UDID"] && env[@"SIMULATOR_DEVICE_NAME"] && env[@"SIMULATOR_MODEL_IDENTIFIER"]
        && env[@"SIMULATOR_RUNTIME_VERSION"] && env[@"SIMULATOR_RUNTIME_BUILD_VERSION"], @"Missing SIMULATOR_* environment");
      CGRect bounds = UIScreen.mainScreen.bounds;
      NSMutableDictionary *dev = @{
        @"udid": env[@"SIMULATOR_UDID"],
        @"name": env[@"SIMULATOR_DEVICE_NAME"],
        @"model": env[@"SIMULATOR_MODEL_IDENTIFIER"],
        @"os": env[@"SIMULATOR_RUNTIME_VERSION"],
        @"build": env[@"SIMULATOR_RUNTIME_BUILD_VERSION"],
        @"screen": @[@((NSInteger)bounds.size.width), @((NSInteger)bounds.size.height)],
        @"scale": @(UIScreen.mainScreen.scale),
      }.mutableCopy;
      if ([XCUIDevice.sharedDevice respondsToSelector:NSSelectorFromString(@"hinge")]) {
        id hinge = [XCUIDevice.sharedDevice valueForKey:@"hinge"];
        if (hinge) dev[@"hinge"] = [hinge valueForKey:@"angle"];
      }
      result = @{@"value": @{
        @"ready": @YES,
        @"device": dev,
        @"routes": [gJS evaluateScript:@"Object.keys(globalThis.routes ?? {})"].toArray,
      }};
      return;
    }
    if ([route isEqual:@"POST /quit"]) {
      result = @{@"value": @{}};
      return;
    }
    NSString *source = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"";
    JSContext *ctx = gJS;
    JSValue *value;
    if ([route isEqual:@"POST /routes"]) {
      ctx = NewContext();
      [ctx evaluateScript:source];
      value = ctx.exception ? nil : [ctx evaluateScript:@"Object.keys(routes)"];
      if (!ctx.exception) gJS = ctx;
    } else if ([route isEqual:@"POST /eval"]) {
      value = [ctx evaluateScript:source];
    } else {
      JSValue *fn = ctx[@"routes"][route];
      if (!fn.isObject) {
        status = 404;
        result = @{@"error": [@"Unknown route " stringByAppendingString:route]};
        return;
      }
      id body = @{};
      if (raw.length) {
        NSError *err = nil;
        body = [NSJSONSerialization JSONObjectWithData:raw options:0 error:&err];
        if (err || ![body isKindOfClass:NSDictionary.class]) {
          status = 400;
          result = @{@"error": err ? [NSString stringWithFormat:@"Invalid JSON: %@", err.localizedDescription] : @"JSON body must be an object"};
          return;
        }
      }
      value = [fn callWithArguments:@[body]];
    }
    if (ctx.exception) {
      JSValue *e = ctx.exception;
      ctx.exception = nil;
      status = e[@"status"].isNumber ? e[@"status"].toInt32 : 500;
      NSMutableDictionary *err = [@{@"error": (e[@"message"].isString ? e[@"message"] : e).toString} mutableCopy];
      for (NSString *k in @[@"ui", @"completed", @"failed"]) {
        id v = Unbox(e[k]);
        if (v && [NSJSONSerialization isValidJSONObject:@[v]]) err[k] = v;
      }
      result = err;
      return;
    }
    id v = Unbox(value) ?: @{};
    result = @{@"value": [NSJSONSerialization isValidJSONObject:@[v]] ? v : [v description]};
  });
  if (rawJPEG) {
    RespondData(fd, 200, @"image/jpeg", rawJPEG);
  } else {
    Respond(fd, status, result);
  }
  if ([route isEqual:@"POST /quit"]) gQuit = YES;
}

@implementation WDALite

- (void)testServe
{
  self.continueAfterFailure = YES;
  uint16_t port = (uint16_t)[NSProcessInfo.processInfo.environment[@"WDA_PORT"] ?: @"8100" intValue];
  gJS = NewContext();

  int s = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_ANY)};
  NSAssert(bind(s, (struct sockaddr *)&addr, sizeof addr) == 0 && listen(s, 16) == 0, @"Cannot listen on %d", port);
  NSLog(@"WDALite listening on port %d", port);

  [NSThread detachNewThreadWithBlock:^{
    signal(SIGPIPE, SIG_IGN);
    for (int c; (c = accept(s, NULL, NULL)) >= 0; close(c)) Serve(c);
  }];

  while (!gQuit) [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:1]];
  close(s);
}

@end
