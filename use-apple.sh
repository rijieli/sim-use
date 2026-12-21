#!/bin/bash
# use-apple — a single file that lets agents drive iOS simulators. It builds the embedded XCUITest server (Objective-C
# below) into a runner without an Xcode project and runs it on a simulator. Real devices are not supported.
# Needs only Xcode.
#
#   ./use-apple.sh [udid|booted] [port]  udid defaults to the only booted simulator, port to 8100
#   ./use-apple.sh list                  list available simulators
#   ./use-apple.sh clean [udid|booted]   stop the simulator's server, uninstall the runner and delete its build
#
# One server per simulator: when it already has one, the script prints its port and exits instead of reinstalling.
# Run several simulators at once on different ports; a port already in use is refused.
#
# The runner is only a fixed core; every route is JavaScript in the ROUTES block below, which is pushed to the running
# server on start and again whenever this file is saved with that block changed. Routes change without a rebuild.
set -euo pipefail

list_simulators() {
  xcrun simctl list devices available | grep -E '\([0-9A-F-]{36}\)' || echo "  (none)"
}

if [[ ${1:-} == list ]]; then
  list_simulators
  exit 0
fi

CLEAN=
[[ ${1:-} == clean ]] && { CLEAN=1; shift; }
if [[ -z ${1:-} || ${1:-} == booted ]]; then
  BOOTED=($(xcrun simctl list devices booted | sed -n 's/.*(\([0-9A-F-]\{36\}\)) (Booted).*/\1/p'))
  if (( ${#BOOTED[@]} != 1 )); then
    echo "usage: use-apple.sh [udid|booted] [port] | use-apple.sh list | use-apple.sh clean [udid|booted]" >&2
    echo "Expected 1 booted simulator (found ${#BOOTED[@]}). Available simulators:" >&2
    list_simulators >&2
    exit 1
  fi
  UDID=${BOOTED[0]}
else
  UDID=$1
  if ! xcrun simctl list devices | grep -q "($UDID)"; then
    echo "Simulator $UDID not found (real devices are not supported). Available simulators:" >&2
    list_simulators >&2
    exit 1
  fi
fi
PORT=${2:-8100}
BUNDLE_ID=${WDA_BUNDLE_ID:-com.example.useapple}
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
OUT=${TMPDIR:-/tmp}/wdalite-$UDID

# One server per simulator: when this simulator already has one, from any session, point at it instead of reinstalling.
RUNNING=$(for pid in $(pgrep -f "Devices/$UDID/.*WDALite-Runner.app/XCTRunner"); do
  lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN -Fn | sed -n 's/^n.*:\([0-9]*\)$/\1/p'
done | head -1) || true
if [[ -n $CLEAN ]]; then
  [[ -n $RUNNING ]] && curl -s -m 5 -X POST "localhost:$RUNNING/quit" >/dev/null || true
  for _ in {1..30}; do pgrep -f "xcodebuild test-without-building -xctestrun $OUT/" >/dev/null || break; sleep 1; done
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  rm -rf "$OUT"
  echo "WDALite removed from $UDID"
  exit 0
fi
if [[ -n $RUNNING ]] && curl -s -m 2 "localhost:$RUNNING/status" >/dev/null; then
  echo "WDALite already running on $UDID -> try: curl localhost:$RUNNING/status"
  exit 0
fi
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null; then
  echo "Port $PORT is in use; pick another: use-apple.sh $UDID <port>" >&2
  exit 1
fi

# Boot if shut down and wait until the simulator finishes booting.
xcrun simctl bootstatus "$UDID" -b >/dev/null

SDK=iphonesimulator
TARGET=$(uname -m)-apple-ios17.0-simulator
PLAT=$(xcrun --sdk $SDK --show-sdk-platform-path)/Developer
APP=$OUT/WDALite-Runner.app
XCT=$APP/PlugIns/WDALite.xctest

rm -rf "$OUT" && mkdir -p "$OUT"
cat > "$OUT/WDALite.m" <<'OBJC'
// WDALite — a single-file XCUITest automation server for iOS Simulator whose routes are JavaScript, loaded at runtime.
// HTTP/JSON directly on port $WDA_PORT (default 8100, bound to 0.0.0.0).
//
// Native routes:
//   GET  /status                 -> {ready, device:{udid, name, model, os, build, screen, scale}, routes}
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
    if (scaleVal.isNumber && scaleVal.toDouble > 0) {
      UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
      fmt.scale = scaleVal.toDouble;
      fmt.opaque = YES;
      image = [[[UIGraphicsImageRenderer alloc] initWithSize:image.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [image drawInRect:(CGRect){CGPointZero, image.size}];
      }];
    }
    return [UIImageJPEGRepresentation(image, quality) base64EncodedStringWithOptions:0];
  };
  ctx[@"crop"] = ^UIImage *(UIImage *image, NSArray<NSNumber *> *r) {
    CGFloat s = image.scale * image.size.width / UIScreen.mainScreen.bounds.size.width;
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

static void Respond(int fd, NSInteger status, id obj)
{
  NSData *body = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
  NSMutableData *out = [[NSString stringWithFormat:
    @"HTTP/1.1 %ld X\r\nContent-Type: application/json\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
    (long)status, (unsigned long)body.length] dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
  [out appendData:body];
  for (size_t sent = 0; sent < out.length;) {
    ssize_t n = send(fd, (const char *)out.bytes + sent, out.length - sent, 0);
    if (n <= 0) break;
    sent += (size_t)n;
  }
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
  dispatch_sync(dispatch_get_main_queue(), ^{
    if ([route isEqual:@"GET /status"]) {
      NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
      NSCAssert(env[@"SIMULATOR_UDID"] && env[@"SIMULATOR_DEVICE_NAME"] && env[@"SIMULATOR_MODEL_IDENTIFIER"]
        && env[@"SIMULATOR_RUNTIME_VERSION"] && env[@"SIMULATOR_RUNTIME_BUILD_VERSION"], @"Missing SIMULATOR_* environment");
      CGRect bounds = UIScreen.mainScreen.bounds;
      result = @{@"value": @{
        @"ready": @YES,
        @"device": @{
          @"udid": env[@"SIMULATOR_UDID"],
          @"name": env[@"SIMULATOR_DEVICE_NAME"],
          @"model": env[@"SIMULATOR_MODEL_IDENTIFIER"],
          @"os": env[@"SIMULATOR_RUNTIME_VERSION"],
          @"build": env[@"SIMULATOR_RUNTIME_BUILD_VERSION"],
          @"screen": @[@((NSInteger)bounds.size.width), @((NSInteger)bounds.size.height)],
          @"scale": @(UIScreen.mainScreen.scale),
        },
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
      id body = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
      value = [fn callWithArguments:@[[body isKindOfClass:NSDictionary.class] ? body : @{}]];
    }
    if (ctx.exception) {
      JSValue *e = ctx.exception;
      ctx.exception = nil;
      status = e[@"status"].isNumber ? e[@"status"].toInt32 : 500;
      result = @{@"error": (e[@"message"].isString ? e[@"message"] : e).toString};
      return;
    }
    id v = Unbox(value) ?: @{};
    result = @{@"value": [NSJSONSerialization isValidJSONObject:@[v]] ? v : [v description]};
  });
  Respond(fd, status, result);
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
OBJC

# The routes, never run by bash: the watcher below reads this block from the file itself, so saving it live-reloads them.
: <<'ROUTES'
// Each "METHOD /path" maps a JSON body to the response's value; the native globals send, jpeg, crop, tapAsync and log
// are documented at the top of the server code above. All geometry is in points.
//
// An element is located by one of {id} (accessibility identifier), {label}, {contains} (case-insensitive substring of
// label or value) or {predicate} (NSPredicate format), with optional {index} (0-based, default firstMatch).
// Elements are described everywhere as {type, label?, id?, value?, placeholder?, selected?, disabled?, rect:[x,y,w,h]}.
// A target is a located element or a point {x, y}. Locating waits up to `timeout` seconds (default 5).
//
//   GET  /ui                                          -> {app, screen:[w,h], elements:[element], alert?:[element]}
//   GET  /screenshot                                  -> {jpeg}  base64, 1x points (matches /ui coordinates)
//   POST /screenshot {element | rect?, quality?, scale?}
//                                                     -> {jpeg}  element, rect:[x,y,w,h], or full screen;
//                                                        quality 0–1 (default 0.8), scale in px/pt (default 1; 0 = native)
//   POST /app        {bundleId}                       -> {app}   attach to and activate an app; stays attached across reloads
//   POST /launch     {bundleId, args?, env?}          -> {app}   launch fresh and attach
//   POST /terminate  {bundleId}
//   POST /open       {url}                            open a URL or deep link
//   POST /wait       {element, gone?}                 -> element & {hittable} once it exists, or null once gone; 408 on timeout
//   POST /tap        {target, double?, duration?}     a duration in seconds holds the press (long press)
//   POST /swipe      {from, to, velocity?}            from/to are targets; a flick at velocity points/s, default 1500
//   POST /scroll     {direction, in?, until?, max?}   -> element & {hittable} | null   direction "up"|"down"|"left"|"right"
//   POST /type       {text?, element?, clear?}        taps element (if given), optionally clears it, then types text
//   POST /alert      {label? | index?, timeout?}      tap a button on an active system alert (default index 0)
//   GET  /clipboard                                   -> {text}
//   POST /clipboard  {text}                           set the simulator pasteboard
//   POST /orientation {value}                         "portrait" | "portraitUpsideDown" | "landscapeLeft" | "landscapeRight"
//   POST /home

const fail = (status, message) => { throw Object.assign(new Error(message), { status }); };
const App = id => send(send('XCUIApplication', 'alloc'), 'initWithBundleIdentifier:', id);
const device = () => send('XCUIDevice', 'sharedDevice');
const screen = () => send(send(send('XCUIScreen', 'mainScreen'), 'screenshot'), 'image');
const defaults = send('NSUserDefaults', 'standardUserDefaults');
const HOME = 'com.apple.springboard';

// The attached app is kept in the runner's defaults, so pushing new routes does not detach it.
let app = App(send(defaults, 'stringForKey:', 'use-apple.app') ?? HOME);
function attach(bundleId) {
  app = App(bundleId);
  send(defaults, 'setObject:forKey:', bundleId, 'use-apple.app');
  return app;
}

const LOCATORS = ['id', 'label', 'contains', 'predicate'];

function query(b) {
  const keys = LOCATORS.filter(k => b[k] != null);
  if (keys.length !== 1) fail(400, `Locate an element with one of {${LOCATORS.join(', ')}}`);
  const k = keys[0];
  const predicate = k === 'predicate'
    ? send('NSPredicate', 'predicateWithFormat:argumentArray:', b.predicate, [])
    : k === 'contains'
      ? send('NSPredicate', 'predicateWithFormat:argumentArray:', 'label CONTAINS[cd] %@ OR value CONTAINS[cd] %@',
             [b.contains, b.contains])
      : send('NSPredicate', 'predicateWithFormat:argumentArray:', k === 'id' ? 'identifier == %@' : 'label == %@',
             [b[k]]);
  const matches = send(send(app, 'descendantsMatchingType:', 0), 'matchingPredicate:', predicate);
  return b.index != null ? send(matches, 'elementBoundByIndex:', b.index) : send(matches, 'firstMatch');
}

function find(b) {
  const e = query(b);
  if (!send(e, 'waitForExistenceWithTimeout:', b.timeout ?? 5)) fail(404, `No element ${JSON.stringify(b)}`);
  return e;
}

// A point or an element's center, as an XCUICoordinate.
function at(t) {
  if (t?.x != null) return send(send(app, 'coordinateWithNormalizedOffset:', [0, 0]), 'coordinateWithOffset:', [t.x, t.y]);
  return send(find(t ?? {}), 'coordinateWithNormalizedOffset:', [0.5, 0.5]);
}

// XCUIElementType, in enum order.
const TYPES = ['Any', 'Other', 'Application', 'Group', 'Window', 'Sheet', 'Drawer', 'Alert', 'Dialog', 'Button',
  'RadioButton', 'RadioGroup', 'CheckBox', 'DisclosureTriangle', 'PopUpButton', 'ComboBox', 'MenuButton', 'ToolbarButton',
  'Popover', 'Keyboard', 'Key', 'NavigationBar', 'TabBar', 'TabGroup', 'Toolbar', 'StatusBar', 'Table', 'TableRow',
  'TableColumn', 'Outline', 'OutlineRow', 'Browser', 'CollectionView', 'Slider', 'PageIndicator', 'ProgressIndicator',
  'ActivityIndicator', 'SegmentedControl', 'Picker', 'PickerWheel', 'Switch', 'Toggle', 'Link', 'Image', 'Icon',
  'SearchField', 'ScrollView', 'ScrollBar', 'StaticText', 'TextField', 'SecureTextField', 'DatePicker', 'TextView', 'Menu',
  'MenuItem', 'MenuBar', 'MenuBarItem', 'Map', 'WebView', 'IncrementArrow', 'DecrementArrow', 'Timeline',
  'RatingIndicator', 'ValueIndicator', 'SplitGroup', 'Splitter', 'RelevanceIndicator', 'ColorWell', 'HelpTag', 'Matte',
  'DockItem', 'Ruler', 'RulerMarker', 'Grid', 'LevelIndicator', 'Cell', 'LayoutArea', 'LayoutItem', 'Handle', 'Stepper',
  'Tab', 'TouchBar', 'StatusItem'];
const CONTROLS = new Set(['Button', 'Switch', 'Toggle', 'TextField', 'SecureTextField', 'SearchField', 'TextView',
  'Slider', 'Link', 'Key', 'Icon', 'Cell', 'SegmentedControl']);
const CONTAINERS = new Set(['Application', 'Window', 'Group', 'Table', 'CollectionView', 'ScrollView', 'Toolbar',
  'NavigationBar', 'TabBar', 'Keyboard']);

// Flattens the snapshot to on-screen controls and text. Containers are walked but not listed, a labelled control
// stands for its subtree (its row text and chevrons add nothing), and unlabelled images (SF Symbol names) are dropped.
// An element or snapshot as an element description, its rect clipped to [X, Y, W, H]; null when clipped away.
function describe(s, [X, Y, W, H]) {
  const raw = send(s, 'elementType'), type = TYPES[raw] ?? raw;
  const label = send(s, 'label') ?? '', id = send(s, 'identifier') ?? '';
  let value = send(s, 'value');
  value = value == null || String(value) === label ? '' : String(value);
  const [x, y, w, h] = send(s, 'frame');
  const l = Math.max(x, X), t = Math.max(y, Y), r = Math.min(x + w, X + W), b = Math.min(y + h, Y + H);
  if (r <= l || b <= t) return null;
  const e = { type };
  if (label) e.label = label;
  if (id && id !== label) e.id = id;
  if (value) e.value = value;
  else if (send(s, 'placeholderValue')) e.placeholder = send(s, 'placeholderValue');
  if (send(s, 'isSelected')) e.selected = true;
  if (!send(s, 'isEnabled')) e.disabled = true;
  e.rect = [l, t, r - l, b - t].map(Math.round);
  return e;
}

// A live element's description with whether a tap would reach it; off-screen elements keep their unclipped rect.
function located(e) {
  return { ...(describe(e, send(app, 'frame')) ?? describe(e, [-Infinity, -Infinity, Infinity, Infinity])),
           hittable: !!send(e, 'isHittable') };
}

function collect(s, screen, out) {
  const e = describe(s, screen), children = send(s, 'children') ?? [];
  const text = e && (e.label || e.value || (e.id && e.type !== 'Image'));
  const control = CONTROLS.has(e?.type);
  const listed = e && !CONTAINERS.has(e.type)
    && (control ? text || !children.length : text && (e.type !== 'Other' || !children.length));
  if (listed) out.push(e);
  if (listed && control && e.label) return;
  for (const child of children) collect(child, screen, out);
}

var routes = {
  'GET /ui'() {
    // An app sent to the background stays attached; meanwhile the screen is read from the home screen.
    const shown = send(app, 'state') === 4 ? app : App(HOME);  // 4: XCUIApplicationStateRunningForeground
    const root = send(shown, 'snapshotWithError:', null) ?? fail(500, 'Cannot snapshot ' + send(shown, 'bundleID'));
    const frame = send(root, 'frame'), elements = [], seen = new Set();
    collect(root, frame, elements);
    const out = {
      app: send(shown, 'bundleID'),
      screen: [Math.round(frame[2]), Math.round(frame[3])],
      elements: elements.filter(e => !seen.has(JSON.stringify(e)) && seen.add(JSON.stringify(e))),
    };
    // Surface system alerts (permission prompts, etc.) hosted by SpringBoard so agents don't get stuck blind.
    if (send(shown, 'bundleID') !== HOME) {
      const sbAlert = send(send(App(HOME), 'alerts'), 'firstMatch');
      if (send(sbAlert, 'exists')) {
        const snap = send(sbAlert, 'snapshotWithError:', null);
        if (snap) {
          const alertEls = [];
          collect(snap, frame, alertEls);
          if (alertEls.length) out.alert = alertEls;
        }
      }
    }
    return out;
  },
  'GET /screenshot'() {
    return { jpeg: jpeg(screen(), 0.8, 1) };
  },
  'POST /screenshot'(b) {
    const q = b.quality ?? 0.8, s = b.scale ?? 1;
    if (b.rect) {
      if (b.rect.length !== 4) fail(400, 'rect is [x, y, w, h]');
      return { jpeg: jpeg(crop(screen(), b.rect), q, s) };
    }
    const img = LOCATORS.some(k => b[k] != null) ? send(send(find(b), 'screenshot'), 'image') : screen();
    return { jpeg: jpeg(img, q, s) };
  },
  'POST /app'(b) {
    send(attach(b.bundleId), 'activate');
    return { app: b.bundleId };
  },
  'POST /launch'(b) {
    attach(b.bundleId);
    send(app, 'setLaunchArguments:', b.args ?? []);
    send(app, 'setLaunchEnvironment:', b.env ?? {});
    send(app, 'launch');
    return { app: b.bundleId };
  },
  'POST /terminate'(b) {
    send(App(b.bundleId), 'terminate');
  },
  'POST /open'(b) {
    const url = b.url ? send('NSURL', 'URLWithString:', b.url) : null;
    if (!url) fail(400, 'Provide a valid {url}');
    send(app, 'openURL:', url);
  },
  'POST /wait'(b) {
    const e = query(b);
    if (b.gone) {
      if (!send(e, 'waitForNonExistenceWithTimeout:', b.timeout ?? 5)) fail(408, `Still there: ${JSON.stringify(b)}`);
      return null;
    }
    if (!send(e, 'waitForExistenceWithTimeout:', b.timeout ?? 5)) fail(408, `Never appeared: ${JSON.stringify(b)}`);
    return located(e);
  },
  'POST /tap'(b) {
    if (b.double && b.duration != null) fail(400, 'Tap with one of double or duration');
    const point = at(b);
    b.duration != null ? send(point, 'pressForDuration:', b.duration) : send(point, b.double ? 'doubleTap' : 'tap');
  },
  'POST /swipe'(b) {
    send(at(b.from), 'pressForDuration:thenDragToCoordinate:withVelocity:thenHoldForDuration:', 0, at(b.to),
         b.velocity ?? 1500, 0);
  },
  'POST /scroll'(b) {
    const swipe = { down: 'swipeUp', up: 'swipeDown', right: 'swipeLeft', left: 'swipeRight' }[b.direction]
      ?? fail(400, 'direction is one of up, down, left, right');
    const view = b.in ? find(b.in) : app;
    if (!b.until) return send(view, swipe), null;
    const goal = query(b.until);
    for (let i = 0; i < (b.max ?? 10); i++) {
      if (send(goal, 'exists') && send(goal, 'isHittable')) return located(goal);
      send(view, swipe);
    }
    if (send(goal, 'exists') && send(goal, 'isHittable')) return located(goal);
    fail(404, `Not reached by scrolling ${b.direction}: ${JSON.stringify(b.until)}`);
  },
  'POST /type'(b) {
    const target = LOCATORS.some(k => b[k] != null) ? find(b) : app;
    if (target !== app) send(target, 'tap');
    if (b.clear) {
      const val = send(target, 'value');
      const ph = send(target, 'placeholderValue');
      if (typeof val === 'string' && val.length && val !== ph) send(target, 'typeText:', '\u0008'.repeat(val.length));
    }
    if (b.text) send(target, 'typeText:', b.text);
  },
  'POST /alert'(b) {
    const alert = send(send(App(HOME), 'alerts'), 'firstMatch');
    if (!send(alert, 'waitForExistenceWithTimeout:', b.timeout ?? 5)) fail(404, 'No system alert');
    const btns = send(alert, 'buttons');
    const btn = b.label != null
      ? send(btns, 'objectForKeyedSubscript:', b.label)
      : send(btns, 'elementBoundByIndex:', b.index ?? 0);
    if (!send(btn, 'exists')) fail(404, `No alert button ${JSON.stringify(b)}`);
    send(btn, 'tap');
  },
  'GET /clipboard'() {
    return { text: send(send('UIPasteboard', 'generalPasteboard'), 'string') ?? '' };
  },
  'POST /clipboard'(b) {
    send(send('UIPasteboard', 'generalPasteboard'), 'setString:', b.text ?? '');
  },
  'POST /orientation'(b) {
    const map = { portrait: 1, portraitUpsideDown: 2, landscapeLeft: 3, landscapeRight: 4 };
    const value = typeof b.value === 'string' ? map[b.value] : b.value;
    if (!value) fail(400, `value is one of ${Object.keys(map).join(', ')}`);
    send(device(), 'setOrientation:', value);
  },
  'POST /home'() {
    send(device(), 'pressButton:', 1);  // 1: XCUIDeviceButtonHome
    attach(HOME);
  },
};
ROUTES

cp -R "$PLAT/Library/Xcode/Agents/XCTRunner.app" "$APP"
mkdir -p "$XCT"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" -c "Set :CFBundleExecutable XCTRunner" \
  -c "Set :CFBundleName WDALite-Runner" -c "Add :CFBundleDisplayName string Use $(printf '\xef\xa3\xbf')" "$APP/Info.plist"
# The template is fat (arm64 + arm64e); an arm64e host process cannot load the arm64 test bundle.
lipo "$APP/XCTRunner" -thin "${TARGET%%-*}" -output "$APP/XCTRunner"

xcrun --sdk $SDK clang -fobjc-arc -fmodules -bundle -target "$TARGET" \
  -F"$PLAT/Library/Frameworks" -F"$PLAT/Library/PrivateFrameworks" -framework XCTest -framework XCUIAutomation \
  -framework JavaScriptCore \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks -Xlinker -rpath -Xlinker @loader_path/../../Frameworks \
  -o "$XCT/WDALite" "$OUT/WDALite.m"
cat > "$XCT/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID.xctest</string>
  <key>CFBundleExecutable</key><string>WDALite</string>
  <key>CFBundleName</key><string>WDALite</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
  <key>DTPlatformName</key><string>$SDK</string>
  <key>MinimumOSVersion</key><string>17.0</string>
  <key>XCTContainsUITests</key><true/>
</dict></plist>
EOF

chmod -R u+rwX,go+rX "$APP"
codesign -f -s - "$XCT"
codesign -f -s - "$APP"

# xcodebuild cannot parse 5-digit runtime builds such as 24A94232 (invalidDigitCount) and then never injects the test
# frameworks, so the runner dies in dyld. Point dyld at the platform's test runtime, as xcodebuild would.
cat > "$OUT/WDALite.xctestrun" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>WDALite</key><dict>
    <key>TestHostPath</key><string>__TESTROOT__/WDALite-Runner.app</string>
    <key>TestHostBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>TestBundlePath</key><string>__TESTHOST__/PlugIns/WDALite.xctest</string>
    <key>IsUITestBundle</key><true/>
    <key>IsXCTRunnerHostedTestBundle</key><true/>
    <key>UseUITargetAppProvidedByTests</key><true/>
    <key>TestingEnvironmentVariables</key><dict>
      <key>WDA_PORT</key><string>$PORT</string>
    </dict>
    <key>EnvironmentVariables</key><dict>
      <key>DYLD_FRAMEWORK_PATH</key><string>$PLAT/Library/Frameworks:$PLAT/Library/PrivateFrameworks</string>
      <key>DYLD_LIBRARY_PATH</key><string>$PLAT/usr/lib</string>
    </dict>
  </dict>
</dict></plist>
EOF

# Braced so bash parses the rest before running it: bash reads a script as it goes, and this file is edited live.
{
  # Push the routes once the server answers, then again whenever a save changes them (a push resets their state).
  (
    until curl -s -m 1 "localhost:$PORT/status" >/dev/null; do sleep 1; done
    LOADED=
    while sleep 1; do
      SRC=$(awk '/^ROUTES$/ { f = 0 } f; /^: <<.ROUTES.$/ { f = 1 }' "$SELF" 2>/dev/null) || continue
      [[ -z $SRC || $SRC == "$LOADED" ]] && continue  # atomic saves briefly empty the file
      echo "routes -> $(curl -s --data-binary "$SRC" "localhost:$PORT/routes")"
      LOADED=$SRC
    done
  ) &
  trap 'kill $(jobs -p) 2>/dev/null' EXIT
  echo "WDALite on $UDID -> try: curl localhost:$PORT/status"
  xcodebuild test-without-building -xctestrun "$OUT/WDALite.xctestrun" -destination "id=$UDID"
  exit
}
