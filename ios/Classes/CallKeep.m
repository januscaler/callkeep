//
//  CallKeep.m
//  CallKeep
//
//  Copyright 2016-2019 The CallKeep Authors (see the AUTHORS file)
//  SPDX-License-Identifier: ISC, MIT
//
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

#import "CallKeep.h"

@implementation CallKeep {
  NSOperatingSystemVersion _version;
  bool _hasListeners;
  bool _setupComplete;
  NSMutableArray *_delayedEvents;
  NSMutableArray *_delayedPushPayloadEvents;
}

- (FlutterMethodChannel *)eventChannel {
  return objc_getAssociatedObject(self, _cmd);
}

- (void)setEventChannel:(FlutterMethodChannel *)eventChannel {
  objc_setAssociatedObject(self, @selector(eventChannel), eventChannel,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static CXProvider *sharedProvider;
static NSDictionary *settings;
static NSObject<CallKeepPushDelegate> *_delegate;
static PKPushRegistry *_voipRegistry;
static NSString *const kCallKeepAwaitPushApproval = @"CallKeepAwaitPushApproval";
static NSString *const kCallKeepPushApprovalTimeout = @"CallKeepPushApprovalTimeout";

static BOOL shouldAwaitPushApproval_get(void) {
  return [[NSUserDefaults standardUserDefaults] boolForKey:kCallKeepAwaitPushApproval];
}
static void shouldAwaitPushApproval_set(BOOL value) {
  [[NSUserDefaults standardUserDefaults] setBool:value forKey:kCallKeepAwaitPushApproval];
  [[NSUserDefaults standardUserDefaults] synchronize];
}
static NSTimeInterval pushApprovalTimeout_get(void) {
  NSTimeInterval t = [[NSUserDefaults standardUserDefaults] doubleForKey:kCallKeepPushApprovalTimeout];
  return t > 0 ? t : 2.0;
}
static void pushApprovalTimeout_set(NSTimeInterval value) {
  [[NSUserDefaults standardUserDefaults] setDouble:value forKey:kCallKeepPushApprovalTimeout];
  [[NSUserDefaults standardUserDefaults] synchronize];
}
static NSMutableDictionary<NSString *, NSDictionary *> *pendingPushCallMetadata;
static NSMutableDictionary<NSString *, id> *pendingPushCompletions;
static NSMutableDictionary<NSString *, dispatch_block_t> *pendingPushTimeouts;

- (instancetype)init {
#ifdef DEBUG
  NSLog(@"[CallKeep][init]");
#endif
  if (self = [super init]) {
    _delayedEvents = [NSMutableArray array];
    _delayedPushPayloadEvents = [NSMutableArray array];
    _setupComplete = false;
  }
  return self;
}

+ (id)allocWithZone:(NSZone *)zone {
  static CallKeep *sharedInstance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sharedInstance = [super allocWithZone:zone];
  });
  return sharedInstance;
}

- (void)dealloc {
#ifdef DEBUG
  NSLog(@"[CallKeep][dealloc]");
#endif
  [[NSNotificationCenter defaultCenter] removeObserver:self];

  if (self.callKeepProvider != nil) {
    [self.callKeepProvider invalidate];
  }
  sharedProvider = nil;
  pendingPushCallMetadata = nil;
  pendingPushCompletions = nil;
  pendingPushTimeouts = nil;
}

- (BOOL)handleMethodCall:(FlutterMethodCall *)call
                  result:(FlutterResult)result {
  NSString *method = call.method;
  NSDictionary *argsMap = call.arguments;
  if ([@"setup" isEqualToString:method]) {
    [self setup:argsMap[@"options"]];
    result(nil);
  } else if ([@"displayIncomingCall" isEqualToString:method]) {
    [self displayIncomingCall:argsMap[@"uuid"]
                       handle:argsMap[@"handle"]
                   handleType:argsMap[@"handleType"]
                     hasVideo:[argsMap[@"hasVideo"] boolValue]
                   callerName:argsMap[@"callerName"]
                      payload:argsMap[@"additionalData"]];
    result(nil);
  } else if ([@ "startCall" isEqualToString:method]) {
    [self startCall:argsMap[@"uuid"]
             handle:argsMap[@"handle"]
         callerName:argsMap[@"callerName"]
         handleType:argsMap[@"handleType"]
              video:[argsMap[@"hasVideo"] boolValue]];
    result(nil);
  } else if ([@"isCallActive" isEqualToString:method]) {
    result(@([self isCallActive:argsMap[@"uuid"]]));
  } else if ([@"activeCalls" isEqualToString:method]) {
    result([self activeCalls]);
  } else if ([@"answerIncomingCall" isEqualToString:method]) {
    [self answerIncomingCall:argsMap[@"uuid"]];
    result(nil);
  } else if ([@"endCall" isEqualToString:method]) {
    [self endCall:argsMap[@"uuid"]];
    result(nil);
  } else if ([@"endAllCalls" isEqualToString:method]) {
    [self endAllCalls];
    result(nil);
  } else if ([@ "setOnHold" isEqualToString:method]) {
    [self setOnHold:argsMap[@"uuid"] shouldHold:[argsMap[@"hold"] boolValue]];
    result(nil);
  } else if ([@ "reportEndCallWithUUID" isEqualToString:method]) {
    [self reportEndCallWithUUID:argsMap[@"uuid"]
                         reason:[argsMap[@"reason"] intValue]];
    result(nil);
  } else if ([@"setMutedCall" isEqualToString:method]) {
    [self setMutedCall:argsMap[@"uuid"] muted:[argsMap[@"muted"] boolValue]];
    result(nil);
  } else if ([@"setSpeaker" isEqualToString:method]) {
    [self setSpeaker:argsMap[@"uuid"] isOn:[argsMap[@"isOn"] boolValue]];
    result(nil);
  } else if ([@ "sendDTMF" isEqualToString:method]) {
    [self sendDTMF:argsMap[@"uuid"] dtmf:argsMap[@"key"]];
    result(nil);
  } else if ([@ "updateDisplay" isEqualToString:method]) {
    [self updateDisplay:argsMap[@"uuid"]
             callerName:argsMap[@"callerName"]
                    uri:argsMap[@"handle"]];
    result(nil);
  } else if ([@ "checkIfBusy" isEqualToString:method]) {
    [self checkIfBusyWithResult:result];
  } else if ([@ "checkSpeaker" isEqualToString:method]) {
    [self checkSpeakerResult:result];
  } else if ([@"reportConnectingOutgoingCallWithUUID" isEqualToString:method]) {
    [self reportConnectingOutgoingCallWithUUID:argsMap[@"uuid"]];
  } else if ([@"reportConnectedOutgoingCallWithUUID" isEqualToString:method]) {
    [self reportConnectedOutgoingCallWithUUID:argsMap[@"uuid"]];
  } else if ([@"reportUpdatedCall" isEqualToString:method]) {
    [self reportUpdatedCall:argsMap[@"uuid"]
          contactIdentifier:argsMap[@"callerName"]];
    result(nil);
  } else if ([@"configurePushKitIncomingCallHandling" isEqualToString:method]) {
    shouldAwaitPushApproval_set([argsMap[@"awaitApproval"] boolValue]);
    NSNumber *timeout = argsMap[@"timeout"];
    if (timeout != nil && [timeout respondsToSelector:@selector(doubleValue)]) {
      double providedTimeout = [timeout doubleValue];
      if (providedTimeout >= 0) {
        pushApprovalTimeout_set(providedTimeout);
      }
    }
    if (!shouldAwaitPushApproval_get() && [pendingPushCallMetadata count] > 0) {
      NSArray<NSString *> *pendingUUIDs = [pendingPushCallMetadata allKeys];
      for (NSString *uuid in pendingUUIDs) {
        [self resolvePendingPushCallWithUUID:uuid shouldDisplay:YES reason:@"config-disable"];
      }
    }
    // Now that the Dart interceptor handler is registered, flush any held
    // push payload events so the interceptor can process them.
    [self flushDelayedPushPayloadEvents];
    result(nil);
  } else if ([@"completePushKitIncomingCall" isEqualToString:method]) {
    NSString *uuid = argsMap[@"uuid"];
    if (uuid == nil || [uuid length] == 0) {
      result([FlutterError errorWithCode:@"MISSING_UUID"
                                 message:@"Missing uuid for completePushKitIncomingCall"
                                 details:nil]);
      return YES;
    }
    BOOL shouldDisplay = [argsMap[@"shouldDisplay"] boolValue];
    [self resolvePendingPushCallWithUUID:uuid
                           shouldDisplay:shouldDisplay
                                   reason:@"callback"];
    result(nil);
  } else {
    return NO;
  }
  return YES;
}

- (void)startObserving {
  _hasListeners = YES;
  if ([_delayedEvents count] > 0) {
    // Flush all delayed events EXCEPT CallKeepPushPayload events.
    // Push payload events must wait for configurePushKitIncomingCallHandling
    // so that the Dart interceptor handler is already registered when they arrive.
    NSMutableArray *nonPushEvents = [NSMutableArray array];
    if (_delayedPushPayloadEvents == nil) {
      _delayedPushPayloadEvents = [NSMutableArray array];
    }
    for (NSDictionary *event in _delayedEvents) {
      if ([event[@"name"] isEqualToString:CallKeepPushPayload]) {
        [_delayedPushPayloadEvents addObject:event];
      } else {
        [nonPushEvents addObject:event];
      }
    }
    [_delayedEvents removeAllObjects];
    for (NSDictionary *event in nonPushEvents) {
      [self sendEventWithName:event[@"name"] body:event[@"body"]];
    }
#ifdef DEBUG
    NSLog(@"[CallKeep][startObserving] flushed %lu non-push events, held %lu push payload events",
          (unsigned long)[nonPushEvents count],
          (unsigned long)[_delayedPushPayloadEvents count]);
#endif
  }
}

- (void)flushDelayedPushPayloadEvents {
  if (_delayedPushPayloadEvents == nil || [_delayedPushPayloadEvents count] == 0) {
    return;
  }
#ifdef DEBUG
  NSLog(@"[CallKeep][flushDelayedPushPayloadEvents] flushing %lu push payload events",
        (unsigned long)[_delayedPushPayloadEvents count]);
#endif
  NSArray *events = [_delayedPushPayloadEvents copy];
  [_delayedPushPayloadEvents removeAllObjects];
  for (NSDictionary *event in events) {
    [self sendEventWithName:event[@"name"] body:event[@"body"]];
  }
}

- (void)stopObserving {
  _hasListeners = FALSE;
}

- (void)sendEventWithName:(NSString *)name body:(id)body {
  if (!_hasListeners) {
    // Flutter Dart handler is not yet registered (cold start from PushKit).
    // Queue the event so it is replayed once startObserving is called.
    if (_delayedEvents == nil) {
      _delayedEvents = [NSMutableArray array];
    }
    [_delayedEvents addObject:@{@"name": name, @"body": body ?: @{}}];
#ifdef DEBUG
    NSLog(@"[CallKeep][sendEventWithName] queued event '%@' (_hasListeners=NO)", name);
#endif
    return;
  }
  [self.eventChannel invokeMethod:name arguments:body];
}

- (void)sendEventWithNameWrapper:(NSString *)name body:(NSDictionary *)body {
  [self sendEventWithName:name body:body];
  if (_delegate && [_delegate respondsToSelector:@selector(onCallEvent:
                                                          withCallData:)]) {
    [_delegate onCallEvent:name withCallData:body];
  }
}

+ (void)initCallKitProvider {
  if (settings == nil) {
    settings = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:@"CallKeepSettings"];
  }
  if (sharedProvider == nil) {
    sharedProvider = [[CXProvider alloc]
        initWithConfiguration:[CallKeep getProviderConfiguration:settings]];
  }
}

- (void)setup:(NSDictionary *)options {
#ifdef DEBUG
  NSLog(@"[CallKeep][setup] options = %@", options);
#endif
  _version = [[[NSProcessInfo alloc] init] operatingSystemVersion];
  self.callKeepCallController = [[CXCallController alloc] init];
  NSMutableDictionary *_settings =
      [[NSMutableDictionary alloc] initWithDictionary:options];
  NSEnumerator *enumerator = [options keyEnumerator];
  id key;
  while ((key = [enumerator nextObject])) {
    id tmp = [options objectForKey:key];
    if ([tmp isKindOfClass:[NSString class]] ||
        [tmp isKindOfClass:[NSNumber class]]) {
      _settings[key] = tmp;
    } else {
      _settings[key] = [tmp description];
    }
  }
  settings = _settings;
  // Store settings in NSUserDefault
  [[NSUserDefaults standardUserDefaults] setObject:settings
                                            forKey:@"CallKeepSettings"];
  [[NSUserDefaults standardUserDefaults] synchronize];

  [CallKeep initCallKitProvider];

  self.callKeepProvider = sharedProvider;
  [self.callKeepProvider setDelegate:self queue:nil];
  [self voipRegistration];

  _setupComplete = true;

  // Mark Dart as ready and flush any events that arrived before the engine was up.
  [self startObserving];
}

#pragma mark - PushKit

+ (void)setDelegate:(NSObject<CallKeepPushDelegate> *_Nullable)delegate {
  _delegate = delegate;
}

- (void)ensurePendingPushContainers {
  if (pendingPushCallMetadata == nil) {
    pendingPushCallMetadata = [NSMutableDictionary dictionary];
  }
  if (pendingPushCompletions == nil) {
    pendingPushCompletions = [NSMutableDictionary dictionary];
  }
  if (pendingPushTimeouts == nil) {
    pendingPushTimeouts = [NSMutableDictionary dictionary];
  }
}

- (void)storePendingPushCallWithUUID:(NSString *)uuid
                               handle:(NSString *)handle
                           handleType:(NSString *)handleType
                             hasVideo:(BOOL)hasVideo
                           callerName:(NSString *)callerName
                              payload:(NSDictionary *)payload
                            completion:(void (^)(void))completion {
  if (uuid == nil) {
    return;
  }
  [self ensurePendingPushContainers];
  NSMutableDictionary *metadata = [NSMutableDictionary dictionary];
  metadata[@"uuid"] = uuid;
  metadata[@"handle"] = handle ? handle : @"";
  metadata[@"handleType"] = handleType ? handleType : @"number";
  metadata[@"hasVideo"] = @(hasVideo);
  metadata[@"callerName"] = callerName ? callerName : @"";
  metadata[@"payload"] = payload ? payload : @{};
  pendingPushCallMetadata[[uuid lowercaseString]] = metadata;
  if (completion) {
    pendingPushCompletions[[uuid lowercaseString]] = [completion copy];
  }
  // Always schedule a safety timeout. Apple REQUIRES reportNewIncomingCall
  // within a few seconds of PushKit delivery, or the app is terminated.
  // Cap at 3 seconds regardless of what Dart configured, to stay safely within
  // Apple's deadline.
  static const NSTimeInterval kMaxSafetyTimeout = 3.0;
  static const NSTimeInterval kMinSafetyTimeout = 2.0;
  NSTimeInterval currentTimeout = pushApprovalTimeout_get();
  NSTimeInterval effectiveTimeout;
  if (currentTimeout > 0) {
    effectiveTimeout = MIN(currentTimeout, kMaxSafetyTimeout);
  } else {
    effectiveTimeout = kMinSafetyTimeout;
  }

  __weak typeof(self) weakSelf = self;
  dispatch_block_t timeoutBlock = dispatch_block_create(0, ^{
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (!strongSelf) {
      return;
    }
    [strongSelf resolvePendingPushCallWithUUID:uuid
                                 shouldDisplay:YES
                                         reason:@"timeout"];
  });
  pendingPushTimeouts[[uuid lowercaseString]] = timeoutBlock;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                               (int64_t)(effectiveTimeout * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), timeoutBlock);
}

- (void)resolvePendingPushCallWithUUID:(NSString *)uuid
                          shouldDisplay:(BOOL)shouldDisplay
                                  reason:(NSString *)reason {
  if (uuid == nil) {
    return;
  }
  NSString *lowercaseUUID = [uuid lowercaseString];
  NSDictionary *metadata = pendingPushCallMetadata[lowercaseUUID];
  void (^completion)(void) = pendingPushCompletions[lowercaseUUID];
  dispatch_block_t timeoutBlock = pendingPushTimeouts[lowercaseUUID];
  if (timeoutBlock) {
    [pendingPushTimeouts removeObjectForKey:lowercaseUUID];
    dispatch_block_cancel(timeoutBlock);
  }
  [pendingPushCallMetadata removeObjectForKey:lowercaseUUID];
  [pendingPushCompletions removeObjectForKey:lowercaseUUID];

#ifdef DEBUG
  NSLog(@"[CallKeep][resolvePendingPushCall] uuid = %@ shouldDisplay = %d reason = %@",
        lowercaseUUID, shouldDisplay, reason);
#endif

  if (!metadata) {
    // Metadata was already consumed (e.g., duplicate resolution) or the call
    // was reported directly on cold start without the pending mechanism.
    // If shouldDisplay is NO, end the already-reported call in CallKit.
    if (!shouldDisplay) {
#ifdef DEBUG
      NSLog(@"[CallKeep][resolvePendingPushCall] no pending metadata but shouldDisplay=NO – ending call %@", lowercaseUUID);
#endif
      [CallKeep endCallWithUUID:lowercaseUUID reason:2];
    }
    if (completion) {
      completion();
    }
    return;
  }

  NSString *originalUUID = metadata[@"uuid"] ?: lowercaseUUID;
  NSString *handle = metadata[@"handle"];
  NSString *handleType = metadata[@"handleType"];
  BOOL hasVideo = [metadata[@"hasVideo"] boolValue];
  NSString *callerName = metadata[@"callerName"];
  NSDictionary *payload = metadata[@"payload"];

  if (shouldDisplay) {
    [CallKeep reportNewIncomingCall:originalUUID
                             handle:handle
                         handleType:handleType
                           hasVideo:hasVideo
                         callerName:callerName
                        fromPushKit:YES
                            payload:payload
              withCompletionHandler:completion];
  } else {
    // Apple requires that every VoIP push MUST result in a call to
    // reportNewIncomingCallWithUUID: before the PushKit completion handler runs.
    // Failure to do so causes iOS to terminate the app (iOS 13+) and eventually
    // revoke the PushKit token. So we report-and-immediately-end the call.
    [CallKeep initCallKitProvider];
    NSUUID *callUUID = [[NSUUID alloc] initWithUUIDString:originalUUID];
    CXCallUpdate *callUpdate = [CallKeep createCallUpdate];
    callUpdate.remoteHandle = [[CXHandle alloc] initWithType:[CallKeep getHandleType:handleType] value:handle];
    callUpdate.hasVideo = hasVideo;
    callUpdate.localizedCallerName = callerName;

    [sharedProvider reportNewIncomingCallWithUUID:callUUID
                                           update:callUpdate
                                       completion:^(NSError * _Nullable error) {
      // Immediately end the call so the user never sees the incoming call UI.
      [sharedProvider reportCallWithUUID:callUUID
                             endedAtDate:[NSDate date]
                                  reason:CXCallEndedReasonRemoteEnded];

      CallKeep *callKeep = [CallKeep allocWithZone:nil];
      [callKeep sendEventWithNameWrapper:CallKeepDidDisplayIncomingCall
                                    body:@{
                                      @"error" : error && error.localizedDescription
                                          ? error.localizedDescription : @"",
                                      @"callUUID" : originalUUID,
                                      @"handle" : handle,
                                      @"name" : callerName ? callerName : @"",
                                      @"hasVideo" : @(hasVideo),
                                      @"fromPushKit" : @(YES),
                                      @"additionalData" : payload ? payload : @"",
                                    }];
      if (completion != nil) {
        completion();
      }
    }];
  }
}

- (void)voipRegistration {
  if (_voipRegistry != nil) {
    // Already registered (e.g. via early registration in registerWithRegistrar).
    // Just ensure the delegate is set to the current singleton.
    _voipRegistry.delegate = self;
    return;
  }
  _voipRegistry =
      [[PKPushRegistry alloc] initWithQueue:dispatch_get_main_queue()];
  _voipRegistry.delegate = self;
  _voipRegistry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
}

/// Called early during plugin registration (before Dart setup:) so that PushKit
/// pushes arriving on cold start are received immediately.  The CallKeep
/// singleton is used as the PKPushRegistry delegate.
+ (void)earlyVoipRegistration {
  if (_voipRegistry != nil) {
    return;
  }
  CallKeep *callKeep = [CallKeep allocWithZone:nil];

  // Ensure the CXProvider exists and the singleton is its delegate so that
  // CallKit actions (answer, end, etc.) are forwarded even before setup:.
  [CallKeep initCallKitProvider];
  if (sharedProvider != nil) {
    callKeep.callKeepProvider = sharedProvider;
    [sharedProvider setDelegate:callKeep queue:nil];
  }
  if (callKeep.callKeepCallController == nil) {
    callKeep.callKeepCallController = [[CXCallController alloc] init];
  }

  _voipRegistry =
      [[PKPushRegistry alloc] initWithQueue:dispatch_get_main_queue()];
  _voipRegistry.delegate = callKeep;
  _voipRegistry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
#ifdef DEBUG
  NSLog(@"[CallKeep][earlyVoipRegistration] PKPushRegistry created and delegate set");
#endif
}

- (void)pushRegistry:(PKPushRegistry *)registry
    didUpdatePushCredentials:(PKPushCredentials *)pushCredentials
                     forType:(PKPushType)type {
  const unsigned *tokenBytes = [pushCredentials.token bytes];
  NSString *hexToken =
      [NSString stringWithFormat:@"%08x%08x%08x%08x%08x%08x%08x%08x",
                                 ntohl(tokenBytes[0]), ntohl(tokenBytes[1]),
                                 ntohl(tokenBytes[2]), ntohl(tokenBytes[3]),
                                 ntohl(tokenBytes[4]), ntohl(tokenBytes[5]),
                                 ntohl(tokenBytes[6]), ntohl(tokenBytes[7])];

  NSLog(@"\n[VoIP Token]: %@\n\n", hexToken);

  [self sendEventWithNameWrapper:CallKeepPushKitToken
                            body:@{@"token" : hexToken}];
}

- (NSString *)createUUID {
  CFUUIDRef uuidObject = CFUUIDCreate(kCFAllocatorDefault);
  NSString *uuidStr = (NSString *)CFBridgingRelease(
      CFUUIDCreateString(kCFAllocatorDefault, uuidObject));
  CFRelease(uuidObject);
  return [uuidStr lowercaseString];
}

- (void)pushRegistry:(PKPushRegistry *)registry
    didReceiveIncomingPushWithPayload:(PKPushPayload *)payload
                              forType:(PKPushType)type
                withCompletionHandler:(nonnull void (^)(void))completion {
  // Process the received push
  NSLog(@"didReceiveIncomingPushWithPayload payload = %@", payload.type);
  /* payload example.
   {
   "uuid": "xxxxx-xxxxx-xxxxx-xxxxx",
   "caller_id": "+8618612345678",
   "caller_name": "hello",
   "caller_id_type": "number",
   "has_video": false,
   }
   */

  NSDictionary *dic = payload.dictionaryPayload;

  if (_delegate) {
    dic = [_delegate mapPushPayload:dic];
  }

  NSMutableDictionary *mutablePayload;
  if (dic && [dic isKindOfClass:[NSDictionary class]]) {
    mutablePayload = [dic mutableCopy];
  } else {
    mutablePayload = [NSMutableDictionary dictionary];
  }

  NSString *uuid = mutablePayload[@"uuid"];

  if (uuid == nil) {
    uuid = [self createUUID];
    mutablePayload[@"uuid"] = uuid;
  }

  NSString *callerId = mutablePayload[@"caller_id"];
  NSString *callerName = mutablePayload[@"caller_name"];
  BOOL hasVideo = [mutablePayload[@"has_video"] boolValue];
  NSString *callerIdType = mutablePayload[@"caller_id_type"];

  if (callerIdType == nil || ![callerIdType isKindOfClass:[NSString class]] ||
      [callerIdType length] == 0) {
    callerIdType = @"number";
    mutablePayload[@"caller_id_type"] = callerIdType;
  }

  mutablePayload[@"awaitingDisplayApproval"] = @(shouldAwaitPushApproval_get());
  mutablePayload[@"autoDisplayTimeout"] = @(pushApprovalTimeout_get());

  CallKeep *callKeep = [CallKeep allocWithZone:nil];
  [callKeep sendEventWithNameWrapper:CallKeepPushPayload body:mutablePayload];

  if (!mutablePayload || mutablePayload[@"aps"] != nil) {
    NSLog(@"Do not use the 'alert' format for push type %@.", payload.type);
    // Apple requires that every VoIP push MUST call reportNewIncomingCallWithUUID:
    // before the PushKit completion handler. Report-and-immediately-end to comply.
    [CallKeep initCallKitProvider];
    NSUUID *callUUID = [[NSUUID alloc] initWithUUIDString:uuid];
    CXCallUpdate *callUpdate = [CallKeep createCallUpdate];
    callUpdate.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:uuid];
    callUpdate.localizedCallerName = @"Unknown";

    [sharedProvider reportNewIncomingCallWithUUID:callUUID
                                           update:callUpdate
                                       completion:^(NSError * _Nullable error) {
      [sharedProvider reportCallWithUUID:callUUID
                             endedAtDate:[NSDate date]
                                  reason:CXCallEndedReasonFailed];
      if (completion != nil) {
        completion();
      }
    }];
    return;
  }

  NSLog(@"Got here %@.", [mutablePayload description]);

  // On cold start (setup: has not been called yet), we MUST report the call
  // immediately to CallKit.  Apple requires reportNewIncomingCall within a few
  // seconds of a PushKit push or the app is terminated.  The Dart-side
  // interceptor cannot run until the Flutter engine is fully initialized, so
  // we skip the interceptor and show the call.  If Dart later determines the
  // call is stale it can end it.
  if (!_setupComplete) {
#ifdef DEBUG
    NSLog(@"[CallKeep][push] cold start – reporting call immediately (setup not yet called)");
#endif
    [CallKeep reportNewIncomingCall:uuid
                             handle:callerId
                         handleType:callerIdType
                           hasVideo:hasVideo
                         callerName:callerName
                        fromPushKit:YES
                            payload:mutablePayload
              withCompletionHandler:completion];
    return;
  }

  if (!shouldAwaitPushApproval_get()) {
    [CallKeep reportNewIncomingCall:uuid
                             handle:callerId
                         handleType:callerIdType
                           hasVideo:hasVideo
                         callerName:callerName
                        fromPushKit:YES
                            payload:mutablePayload
              withCompletionHandler:completion];
    return;
  }

    [self storePendingPushCallWithUUID:uuid
                              handle:callerId
                          handleType:callerIdType
                            hasVideo:hasVideo
                          callerName:callerName
                             payload:mutablePayload
                           completion:completion];
}

- (void)pushRegistry:(PKPushRegistry *)registry
    didReceiveIncomingPushWithPayload:(PKPushPayload *)payload
                              forType:(NSString *)type {
  [self pushRegistry:registry
      didReceiveIncomingPushWithPayload:payload
                                forType:type
                  withCompletionHandler:^() {
                    NSLog(@"[CallKeep] received");
          
                  }];
}

- (void)checkIfBusyWithResult:(FlutterResult)result {
#ifdef DEBUG
  NSLog(@"[CallKeep][checkIfBusy]");
#endif
  result(@(self.callKeepCallController.callObserver.calls.count > 0));
}

- (void)checkSpeakerResult:(FlutterResult)result {
#ifdef DEBUG
  NSLog(@"[CallKeep][checkSpeaker]");
#endif
  NSString *output =
      [AVAudioSession sharedInstance].currentRoute.outputs.count > 0
          ? [AVAudioSession sharedInstance].currentRoute.outputs[0].portType
          : nil;
  result(@([output isEqualToString:@"Speaker"]));
}

#pragma mark - CXCallController call actions

// Display the incoming call to the user
- (void)displayIncomingCall:(NSString *)uuidString
                     handle:(NSString *)handle
                 handleType:(NSString *)handleType
                   hasVideo:(BOOL)hasVideo
                 callerName:(NSString *_Nullable)callerName
                    payload:(NSDictionary *_Nullable)payload {
  [CallKeep reportNewIncomingCall:uuidString
                           handle:handle
                       handleType:handleType
                         hasVideo:hasVideo
                       callerName:callerName
                      fromPushKit:NO
                          payload:payload
            withCompletionHandler:nil];
}

- (void)startCall:(NSString *)uuidString
           handle:(NSString *)handle
       callerName:(NSString *_Nullable)callerName
       handleType:(NSString *)handleType
            video:(BOOL)video {
#ifdef DEBUG
  NSLog(@"[CallKeep][startCall] uuidString = %@", uuidString);
#endif
  int _handleType = [CallKeep getHandleType:handleType];
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXHandle *callHandle = [[CXHandle alloc] initWithType:_handleType
                                                  value:handle];
  CXStartCallAction *startCallAction =
      [[CXStartCallAction alloc] initWithCallUUID:uuid handle:callHandle];
  [startCallAction setVideo:video];
  [startCallAction setContactIdentifier:callerName];

  CXTransaction *transaction =
      [[CXTransaction alloc] initWithAction:startCallAction];
  [self requestTransaction:transaction
       withSuccessListener:^(CXAction *action) {
         // CXStartCallAction
         if ([action isKindOfClass:[CXStartCallAction class]]) {
           CXStartCallAction *startCallAction = (CXStartCallAction *)action;
           CXCallUpdate *callUpdate = [CallKeep createCallUpdate];
           callUpdate.remoteHandle = startCallAction.handle;
           callUpdate.hasVideo = startCallAction.video;
           callUpdate.localizedCallerName = startCallAction.contactIdentifier;
           [sharedProvider reportCallWithUUID:startCallAction.callUUID
                                      updated:callUpdate];
         }
       }];
}

- (void)answerIncomingCall:(NSString *)uuidString {
#ifdef DEBUG
  NSLog(@"[CallKeep][answerIncomingCall] uuidString = %@", uuidString);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXAnswerCallAction *answerCallAction =
      [[CXAnswerCallAction alloc] initWithCallUUID:uuid];
  CXTransaction *transaction =
      [[CXTransaction alloc] initWithAction:answerCallAction];

  [self requestTransaction:transaction];
}

- (void)endCall:(NSString *)uuidString {
#ifdef DEBUG
  NSLog(@"[CallKeep][endCall] uuidString = %@", uuidString);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXEndCallAction *endCallAction =
      [[CXEndCallAction alloc] initWithCallUUID:uuid];
  CXTransaction *transaction =
      [[CXTransaction alloc] initWithAction:endCallAction];

  [self requestTransaction:transaction];
}

- (void)endAllCalls {
#ifdef DEBUG
  NSLog(@"[CallKeep][endAllCalls] calls = %@",
        self.callKeepCallController.callObserver.calls);
#endif
  for (CXCall *call in self.callKeepCallController.callObserver.calls) {
    CXEndCallAction *endCallAction =
        [[CXEndCallAction alloc] initWithCallUUID:call.UUID];
    CXTransaction *transaction =
        [[CXTransaction alloc] initWithAction:endCallAction];
    [self requestTransaction:transaction];
  }
}

- (NSArray *)activeCalls {
#ifdef DEBUG
  NSLog(@"[CallKeep][activeCalls]");
#endif
  CXCallObserver *callObserver = [[CXCallObserver alloc] init];

  NSMutableString *uuids = [NSMutableString string];

  for (CXCall *call in callObserver.calls) {
    NSLog(@"[CallKeep] activeCall %@ ", call.UUID);
    NSString *uuid = [call.UUID UUIDString];
    [uuids appendString:uuid];
  }

  return [NSArray arrayWithObject:uuids];
}

- (void)setOnHold:(NSString *)uuidString shouldHold:(BOOL)shouldHold {
#ifdef DEBUG
  NSLog(@"[CallKeep][setOnHold] uuidString = %@, shouldHold = %d", uuidString,
        shouldHold);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXSetHeldCallAction *setHeldCallAction =
      [[CXSetHeldCallAction alloc] initWithCallUUID:uuid onHold:shouldHold];
  CXTransaction *transaction = [[CXTransaction alloc] init];
  [transaction addAction:setHeldCallAction];

  [self requestTransaction:transaction];
}

- (void)reportConnectingOutgoingCallWithUUID:(NSString *)uuidString {
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  [self.callKeepProvider reportOutgoingCallWithUUID:uuid
                            startedConnectingAtDate:[NSDate date]];
}

- (void)reportConnectedOutgoingCallWithUUID:(NSString *)uuidString {
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  [self.callKeepProvider reportOutgoingCallWithUUID:uuid
                                    connectedAtDate:[NSDate date]];
}

- (void)reportEndCallWithUUID:(NSString *)uuidString reason:(int)reason {
  [CallKeep endCallWithUUID:uuidString reason:reason];
}

- (void)updateDisplay:(NSString *)uuidString
           callerName:(NSString *)callerName
                  uri:(NSString *)uri {
#ifdef DEBUG
  NSLog(@"[CallKeep][updateDisplay] uuidString = %@ displayName = %@ uri = %@",
        uuidString, callerName, uri);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber
                                                  value:uri];
  CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
  callUpdate.localizedCallerName = callerName;
  callUpdate.remoteHandle = callHandle;
  [self.callKeepProvider reportCallWithUUID:uuid updated:callUpdate];
}

- (void)setMutedCall:(NSString *)uuidString muted:(BOOL)muted {
#ifdef DEBUG
  NSLog(@"[CallKeep][setMutedCall] muted = %i", muted);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXSetMutedCallAction *setMutedAction =
      [[CXSetMutedCallAction alloc] initWithCallUUID:uuid muted:muted];
  CXTransaction *transaction = [[CXTransaction alloc] init];
  [transaction addAction:setMutedAction];
  [self requestTransaction:transaction];
}

- (void)setSpeaker:(NSString *)uuidString isOn:(BOOL)isOn {
#ifdef DEBUG
  NSLog(@"[CallKeep][setSpeaker] isOn = %i", isOn);
#endif

  NSError *error = nil;

  // Try RTCAudioSession first to keep WebRTC state in sync
  Class rtcAudioSessionClass = NSClassFromString(@"RTCAudioSession");
  if (rtcAudioSessionClass != nil) {
    id rtcSession = [rtcAudioSessionClass performSelector:@selector(sharedInstance)];
    if (rtcSession != nil) {
      [rtcSession performSelector:@selector(lockForConfiguration)];

      BOOL success = [rtcSession setCategory:AVAudioSessionCategoryPlayAndRecord
                                 withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                                       error:&error];
      if (!success) {
        NSLog(@"[CallKeep][Audio] RTCAudioSession failed to set category: %@", error);
        [rtcSession performSelector:@selector(unlockForConfiguration)];
        return;
      }

      // overrideOutputAudioPort is not on RTCAudioSession, use AVAudioSession
      AVAudioSession *avSession = [AVAudioSession sharedInstance];
      AVAudioSessionPortOverride override =
          isOn ? AVAudioSessionPortOverrideSpeaker : AVAudioSessionPortOverrideNone;
      success = [avSession overrideOutputAudioPort:override error:&error];
      if (!success) {
        NSLog(@"[CallKeep][Audio] Failed to override audio port: %@", error);
      }

      [rtcSession performSelector:@selector(unlockForConfiguration)];
      return;
    }
  }

  // Fallback: direct AVAudioSession
  AVAudioSession *session = [AVAudioSession sharedInstance];

  // Set audio session category for call use
  BOOL success = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                          withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                                error:&error];
  if (!success) {
    NSLog(@"[CallKeep][Audio] Failed to set category: %@", error);
    return;
  }

  // Activate audio session
  success = [session setActive:YES error:&error];
  if (!success) {
    NSLog(@"[CallKeep][Audio] Failed to activate session: %@", error);
    return;
  }

  // Route to speaker or earpiece
  AVAudioSessionPortOverride override =
      isOn ? AVAudioSessionPortOverrideSpeaker : AVAudioSessionPortOverrideNone;

  success = [session overrideOutputAudioPort:override error:&error];
  if (!success) {
    NSLog(@"[CallKeep][Audio] Failed to override audio port: %@", error);
  }
}

- (void)sendDTMF:(NSString *)uuidString dtmf:(NSString *)key {
#ifdef DEBUG
  NSLog(@"[CallKeep][sendDTMF] key = %@", key);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXPlayDTMFCallAction *dtmfAction = [[CXPlayDTMFCallAction alloc]
      initWithCallUUID:uuid
                digits:key
                  type:CXPlayDTMFCallActionTypeHardPause];
  CXTransaction *transaction = [[CXTransaction alloc] init];
  [transaction addAction:dtmfAction];

  [self requestTransaction:transaction];
}

- (BOOL)isCallActive:(NSString *)uuidString {
#ifdef DEBUG
  NSLog(@"[CallKeep][isCallActive] uuid = %@", uuidString);
#endif
  return [CallKeep isCallActive:uuidString];
}

- (void)requestTransaction:(CXTransaction *)transaction {
  [self requestTransaction:transaction withSuccessListener:nil];
}

- (void)requestTransaction:(CXTransaction *)transaction
       withSuccessListener:(void (^)(CXAction *))onSuccess {
#ifdef DEBUG
  NSLog(@"[CallKeep][requestTransaction] transaction = %@", transaction);
#endif
  if (self.callKeepCallController == nil) {
    self.callKeepCallController = [[CXCallController alloc] init];
  }
  [self.callKeepCallController
      requestTransaction:transaction
              completion:^(NSError *_Nullable error) {
                if (error != nil) {
                  NSLog(@"[CallKeep][requestTransaction] Error requesting "
                        @"transaction (%@): (%@)",
                        transaction.actions, error);
                } else {
                  NSLog(@"[CallKeep][requestTransaction] Requested transaction "
                        @"successfully");
                  if (onSuccess) {
                    onSuccess([transaction.actions firstObject]);
                  }
                }
              }];
}

+ (BOOL)isCallActive:(NSString *)uuidString {
  CXCallObserver *callObserver = [[CXCallObserver alloc] init];
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];

  for (CXCall *call in callObserver.calls) {
    NSLog(@"[CallKeep] isCallActive %@ %d ?", call.UUID,
          [call.UUID isEqual:uuid]);
    if ([call.UUID isEqual:[[NSUUID alloc] initWithUUIDString:uuidString]] &&
        !call.hasConnected) {
      return true;
    }
  }
  return false;
}

+ (void)endCallWithUUID:(NSString *)uuidString reason:(int)reason {
#ifdef DEBUG
  NSLog(@"[CallKeep][reportEndCallWithUUID] uuidString = %@ reason = %d",
        uuidString, reason);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXCallEndedReason reasonO;
  CXCallEndedReason *reasonE = nil;
  switch (reason) {
  case 1:
    reasonO = CXCallEndedReasonFailed;
    reasonE = &reasonO;
    break;
  case 2:
  case 6:
    reasonO = CXCallEndedReasonRemoteEnded;
    reasonE = &reasonO;
    break;
  case 3:
    reasonO = CXCallEndedReasonUnanswered;
    reasonE = &reasonO;
    break;
  case 4:
    reasonO = CXCallEndedReasonAnsweredElsewhere;
    reasonE = &reasonO;
    break;
  case 5:
    reasonO = CXCallEndedReasonDeclinedElsewhere;
    reasonE = &reasonO;
    break;
  default:
    break;
  }
  if (reasonE) {
    [sharedProvider reportCallWithUUID:uuid
                           endedAtDate:[NSDate date]
                                reason:*reasonE];
  }
}

+ (void)reportNewIncomingCall:(NSString *)uuidString
                       handle:(NSString *)handle
                   handleType:(NSString *)handleType
                     hasVideo:(BOOL)hasVideo
                   callerName:(NSString *_Nullable)callerName
                  fromPushKit:(BOOL)fromPushKit
                      payload:(NSDictionary *_Nullable)payload {
  [CallKeep reportNewIncomingCall:uuidString
                           handle:handle
                       handleType:handleType
                         hasVideo:hasVideo
                       callerName:callerName
                      fromPushKit:fromPushKit
                          payload:payload
            withCompletionHandler:nil];
}

+ (void)reportNewIncomingCall:(NSString *)uuidString
                       handle:(NSString *)handle
                   handleType:(NSString *)handleType
                     hasVideo:(BOOL)hasVideo
                   callerName:(NSString *_Nullable)callerName
                  fromPushKit:(BOOL)fromPushKit {
  [CallKeep reportNewIncomingCall:uuidString
                           handle:handle
                       handleType:handleType
                         hasVideo:hasVideo
                       callerName:callerName
                      fromPushKit:fromPushKit
                          payload:nil
            withCompletionHandler:nil];
}

+ (BOOL)isCallWithUUIDAlreadyReported:(NSString *)uuidString {
  CXCallObserver *callObserver = [[CXCallObserver alloc] init];
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  if (uuid == nil) {
    return NO;
  }
  for (CXCall *call in callObserver.calls) {
    if ([call.UUID isEqual:uuid]) {
      return YES;
    }
  }
  return NO;
}

+ (void)reportNewIncomingCall:(NSString *)uuidString
                       handle:(NSString *)handle
                   handleType:(NSString *)handleType
                     hasVideo:(BOOL)hasVideo
                   callerName:(NSString *_Nullable)callerName
                  fromPushKit:(BOOL)fromPushKit
                      payload:(NSDictionary *_Nullable)payload
        withCompletionHandler:(void (^_Nullable)(void))completion {
#ifdef DEBUG
  NSLog(@"[CallKeep][reportNewIncomingCall] uuidString = %@", uuidString);
#endif
  [CallKeep initCallKitProvider];

  // Check if a call with this UUID is already known to CallKit.
  // Reporting a duplicate UUID causes CXErrorCodeIncomingCallErrorCallUUIDAlreadyExists (error 2).
  if ([CallKeep isCallWithUUIDAlreadyReported:uuidString]) {
    NSLog(@"[CallKeep][reportNewIncomingCall] call with UUID %@ already exists in CallKit, skipping duplicate report", uuidString);
    CallKeep *callKeep = [CallKeep allocWithZone:nil];
    NSString *errorMessage = [NSString stringWithFormat:@"Call with UUID %@ already exists", uuidString];
    [callKeep sendEventWithNameWrapper:CallKeepDidDisplayIncomingCall
                                  body:@{
                                    @"error" : errorMessage,
                                    @"callUUID" : uuidString,
                                    @"handle" : handle,
                                    @"name" : callerName ? callerName : @"",
                                    @"hasVideo" : @(hasVideo),
                                    @"fromPushKit" : @(fromPushKit),
                                    @"additionalData" : payload ? payload : @"",
                                  }];
    if (completion != nil) {
      completion();
    }
    return;
  }

  int _handleType = [CallKeep getHandleType:handleType];
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];

  CXCallUpdate *callUpdate = [CallKeep createCallUpdate];
  callUpdate.remoteHandle = [[CXHandle alloc] initWithType:_handleType
                                                     value:handle];
  callUpdate.hasVideo = hasVideo;
  callUpdate.localizedCallerName = callerName;

  [sharedProvider
      reportNewIncomingCallWithUUID:uuid
                             update:callUpdate
                         completion:^(NSError *_Nullable error) {
                           CallKeep *callKeep = [CallKeep allocWithZone:nil];
                           [callKeep
                               sendEventWithNameWrapper:
                                   CallKeepDidDisplayIncomingCall
                                                   body:@{
                                                     @"error" : error &&
                                                             error
                                                                 .localizedDescription
                                                         ? error
                                                               .localizedDescription
                                                         : @"",
                                                     @"callUUID" : uuidString,
                                                     @"handle" : handle,
                                                     @"name" : callerName
                                                         ? callerName
                                                         : @"",
                                                     @"hasVideo" : @(hasVideo),
                                                     @"fromPushKit" :
                                                         @(fromPushKit),
                                                     @"additionalData" : payload
                                                         ? payload
                                                         : @"",
                                                   }];
                           if (error == nil) {
                             // Workaround per
                             // https://forums.developer.apple.com/message/169511
                             if ([callKeep lessThanIos10_2]) {
                               [callKeep configureAudioSession];
                             }
                           } else {
                             // When CallKit rejects the incoming call report (e.g. duplicate UUID,
                             // filtered by DND, etc.), end the call to prevent a ghost call.
                             NSLog(@"[CallKeep][reportNewIncomingCall] CallKit returned error for UUID %@: %@", uuidString, error);
                             [sharedProvider reportCallWithUUID:uuid
                                                    endedAtDate:[NSDate date]
                                                         reason:CXCallEndedReasonFailed];
                           }
                           if (completion != nil) {
                             completion();
                           }
                         }];
}

+ (CXCallUpdate *)createCallUpdate {
  CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
  callUpdate.supportsDTMF =
      settings[@"supportsDTMF"] ? [settings[@"supportsDTMF"] boolValue] : NO;
  callUpdate.supportsHolding = settings[@"supportsHolding"]
                                   ? [settings[@"supportsHolding"] boolValue]
                                   : NO;
  callUpdate.supportsGrouping = settings[@"supportsGrouping"]
                                    ? [settings[@"supportsGrouping"] boolValue]
                                    : NO;
  callUpdate.supportsUngrouping =
      settings[@"supportsUngrouping"]
          ? [settings[@"supportsUngrouping"] boolValue]
          : NO;

  return callUpdate;
}

// Update call contact info
// @deprecated
- (void)reportUpdatedCall:(NSString *)uuidString
        contactIdentifier:(NSString *)contactIdentifier {
#ifdef DEBUG
  NSLog(@"[CallKeep][reportUpdatedCall] contactIdentifier = %@",
        contactIdentifier);
#endif
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidString];
  CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
  callUpdate.localizedCallerName = contactIdentifier;

  [self.callKeepProvider reportCallWithUUID:uuid updated:callUpdate];
}

- (BOOL)lessThanIos10_2 {
  if (_version.majorVersion < 10) {
    return YES;
  } else if (_version.majorVersion > 10) {
    return NO;
  } else {
    return _version.minorVersion < 2;
  }
}

+ (int)getHandleType:(NSString *)handleType {
  int _handleType;
  if ([handleType isEqualToString:@"generic"]) {
    _handleType = CXHandleTypeGeneric;
  } else if ([handleType isEqualToString:@"number"]) {
    _handleType = CXHandleTypePhoneNumber;
  } else if ([handleType isEqualToString:@"email"]) {
    _handleType = CXHandleTypeEmailAddress;
  } else {
    _handleType = CXHandleTypeGeneric;
  }
  return _handleType;
}

+ (CXProviderConfiguration *)getProviderConfiguration:(NSDictionary *)settings {
#ifdef DEBUG
  NSLog(@"[CallKeep][getProviderConfiguration]");
#endif
  NSString *appName = @"Unknown App";
  if (settings != nil) {
    appName = settings[@"appName"];
  }
  CXProviderConfiguration *providerConfiguration;
  if (@available(iOS 14.0, *)) {
    // iOS 14+ reads CFBundleName automatically; initWithLocalizedName: is
    // deprecated.
    providerConfiguration = [[CXProviderConfiguration alloc] init];
  } else {
    providerConfiguration =
        [[CXProviderConfiguration alloc] initWithLocalizedName:appName];
  }
  providerConfiguration.supportsVideo = YES;
  providerConfiguration.maximumCallGroups = 3;
  providerConfiguration.maximumCallsPerCallGroup = 1;
  if (settings[@"handleType"]) {
    int _handleType = [CallKeep getHandleType:settings[@"handleType"]];
    providerConfiguration.supportedHandleTypes =
        [NSSet setWithObjects:[NSNumber numberWithInteger:_handleType], nil];
  } else {
    providerConfiguration.supportedHandleTypes = [NSSet
        setWithObjects:[NSNumber numberWithInteger:CXHandleTypePhoneNumber],
                       nil];
  }
  if (settings[@"supportsVideo"]) {
    providerConfiguration.supportsVideo =
        [settings[@"supportsVideo"] boolValue];
  }
  if (settings[@"maximumCallGroups"]) {
    providerConfiguration.maximumCallGroups =
        [settings[@"maximumCallGroups"] integerValue];
  }
  if (settings[@"maximumCallsPerCallGroup"]) {
    providerConfiguration.maximumCallsPerCallGroup =
        [settings[@"maximumCallsPerCallGroup"] integerValue];
  }
  if (settings[@"imageName"]) {
    providerConfiguration.iconTemplateImageData =
        UIImagePNGRepresentation([UIImage imageNamed:settings[@"imageName"]]);
  }
  if (settings[@"ringtoneSound"]) {
    providerConfiguration.ringtoneSound = settings[@"ringtoneSound"];
  }
  if (@available(iOS 11.0, *)) {
    if (settings[@"includesCallsInRecents"]) {
      providerConfiguration.includesCallsInRecents =
          [settings[@"includesCallsInRecents"] boolValue];
    }
  }
  return providerConfiguration;
}

- (void)configureAudioSession {
#ifdef DEBUG
  NSLog(@"[CallKeep][configureAudioSession] Activating audio session");
#endif

  // Try to configure via RTCAudioSession (WebRTC's proxy) so its internal
  // state stays in sync.  Falls back to AVAudioSession when WebRTC is not
  // linked (e.g. unit-test targets).
  Class rtcAudioSessionClass = NSClassFromString(@"RTCAudioSession");
  if (rtcAudioSessionClass != nil) {
    id rtcSession = [rtcAudioSessionClass performSelector:@selector(sharedInstance)];
    if (rtcSession != nil) {
      NSError *error = nil;
      [rtcSession performSelector:@selector(lockForConfiguration)];

      [rtcSession setCategory:AVAudioSessionCategoryPlayAndRecord
                  withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                        error:&error];
      if (error) {
        NSLog(@"[CallKeep][configureAudioSession] RTCAudioSession setCategory error: %@", error);
        error = nil;
      }

      [rtcSession setMode:AVAudioSessionModeVoiceChat error:&error];
      if (error) {
        NSLog(@"[CallKeep][configureAudioSession] RTCAudioSession setMode error: %@", error);
        error = nil;
      }

      // Preferred sample rate / buffer duration go on the underlying
      // AVAudioSession because RTCAudioSession does not expose them.
      AVAudioSession *avSession = [AVAudioSession sharedInstance];
      [avSession setPreferredSampleRate:44100.0 error:nil];
      [avSession setPreferredIOBufferDuration:.005 error:nil];

      [rtcSession performSelector:@selector(unlockForConfiguration)];

#ifdef DEBUG
      NSLog(@"[CallKeep][configureAudioSession] Configured via RTCAudioSession");
#endif
      return;
    }
  }

  // Fallback: configure AVAudioSession directly
  AVAudioSession *audioSession = [AVAudioSession sharedInstance];
  [audioSession setCategory:AVAudioSessionCategoryPlayAndRecord
                withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                      error:nil];

  [audioSession setMode:AVAudioSessionModeVoiceChat error:nil];

  double sampleRate = 44100.0;
  [audioSession setPreferredSampleRate:sampleRate error:nil];

  NSTimeInterval bufferDuration = .005;
  [audioSession setPreferredIOBufferDuration:bufferDuration error:nil];
  [audioSession setActive:TRUE error:nil];
}

+ (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options
    NS_AVAILABLE_IOS(9_0) {
#ifdef DEBUG
  NSLog(@"[CallKeep][application:openURL]");
#endif
  /*
   NSString *handle = [url startCallHandle];
   if (handle != nil && handle.length > 0 ){
   NSDictionary *userInfo = @{
   @"handle": handle,
   @"video": @NO
   };
   [[NSNotificationCenter defaultCenter]
   postNotificationName:CallKeepHandleStartCallNotification object:self
   userInfo:userInfo];
   return YES;
   }
   return NO;
   */
  return YES;
}

+ (BOOL)application:(UIApplication *)application
    continueUserActivity:(NSUserActivity *)userActivity
      restorationHandler:
          (void (^)(NSArray<id<UIUserActivityRestoring>>
                        *_Nonnull restorableObjects))restorationHandler {
#ifdef DEBUG
  NSLog(@"[CallKeep][application:continueUserActivity]");
#endif
  INInteraction *interaction = userActivity.interaction;
  INPerson *contact;
  NSString *handle;
  NSString *displayName;
  BOOL isAudioCall = NO;
  BOOL isVideoCall = NO;

  // iOS 13+ uses INStartCallIntent; older APIs are deprecated.
  if (@available(iOS 13, *)) {
    if ([interaction.intent isKindOfClass:[INStartCallIntent class]]) {
      INStartCallIntent *intent = (INStartCallIntent *)interaction.intent;
      isAudioCall = intent.callCapability == INCallCapabilityAudioCall;
      isVideoCall = intent.callCapability == INCallCapabilityVideoCall;
      contact = [intent.contacts firstObject];
    }
  } else {
    // Fallback for iOS < 13
    isAudioCall = [userActivity.activityType
        isEqualToString:INStartAudioCallIntentIdentifier];
    isVideoCall = [userActivity.activityType
        isEqualToString:INStartVideoCallIntentIdentifier];
    if (isAudioCall) {
      INStartAudioCallIntent *startAudioCallIntent =
          (INStartAudioCallIntent *)interaction.intent;
      contact = [startAudioCallIntent.contacts firstObject];
    } else if (isVideoCall) {
      INStartVideoCallIntent *startVideoCallIntent =
          (INStartVideoCallIntent *)interaction.intent;
      contact = [startVideoCallIntent.contacts firstObject];
    }
  }

  if (contact != nil) {
    handle = contact.personHandle.value;
    displayName = contact.displayName;
  }

  if (handle != nil && handle.length > 0) {
    NSDictionary *userInfo =
        @{@"handle" : handle, @"name" : displayName ? displayName : @"", @"video" : @(isVideoCall)};

    CallKeep *callKeep = [CallKeep allocWithZone:nil];
    [callKeep sendEventWithNameWrapper:CallKeepDidReceiveStartCallAction
                                  body:userInfo];
    return YES;
  }
  return NO;
}

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

#pragma mark - CXProviderDelegate

- (void)providerDidReset:(CXProvider *)provider {
#ifdef DEBUG
  NSLog(@"[CallKeep][providerDidReset]");
#endif
  // this means something big changed, so tell the JS. The JS should
  // probably respond by hanging up all calls.
  [self sendEventWithNameWrapper:CallKeepProviderReset body:@{}];
}

// Starting outgoing call
- (void)provider:(CXProvider *)provider
    performStartCallAction:(CXStartCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performStartCallAction]");
#endif
  // do this first, audio sessions are flakey
  [self configureAudioSession];
  // tell the JS to actually make the call
  [self sendEventWithNameWrapper:CallKeepDidReceiveStartCallAction
                            body:@{
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString],
                              @"handle" : action.handle.value
                            }];
  [action fulfill];
}

// Answering incoming call
- (void)provider:(CXProvider *)provider
    performAnswerCallAction:(CXAnswerCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performAnswerCallAction]");
#endif
  [self configureAudioSession];
  [self sendEventWithNameWrapper:CallKeepPerformAnswerCallAction
                            body:@{
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString]
                            }];
  [action fulfill];
}

// Ending incoming call
- (void)provider:(CXProvider *)provider
    performEndCallAction:(CXEndCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performEndCallAction]");
#endif
  [self sendEventWithNameWrapper:CallKeepPerformEndCallAction
                            body:@{
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString]
                            }];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider
    performSetHeldCallAction:(CXSetHeldCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performSetHeldCallAction]");
#endif

  [self sendEventWithNameWrapper:CallKeepDidToggleHoldAction
                            body:@{
                              @"hold" : @(action.onHold),
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString]
                            }];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider
    performPlayDTMFCallAction:(CXPlayDTMFCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performPlayDTMFCallAction]");
#endif
  [self sendEventWithNameWrapper:CallKeepPerformPlayDTMFCallAction
                            body:@{
                              @"digits" : action.digits,
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString]
                            }];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider
    performSetMutedCallAction:(CXSetMutedCallAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:performSetMutedCallAction]");
#endif

  [self sendEventWithNameWrapper:CallKeepDidPerformSetMutedCallAction
                            body:@{
                              @"muted" : @(action.muted),
                              @"callUUID" :
                                  [action.callUUID.UUIDString lowercaseString]
                            }];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider
    timedOutPerformingAction:(CXAction *)action {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:timedOutPerformingAction]");
#endif
  NSDictionary *body;
  if ([action isKindOfClass:[CXAnswerCallAction class]]) {
    CXAnswerCallAction *answerAction = ((CXAnswerCallAction *)action);
    body = @{
      @"callUUID" : [answerAction.callUUID.UUIDString lowercaseString],
      @"action" : CallKeepActionAnswer
    };
  } else if ([action isKindOfClass:[CXEndCallAction class]]) {
    CXEndCallAction *answerAction = ((CXEndCallAction *)action);
    body = @{
      @"callUUID" : [answerAction.callUUID.UUIDString lowercaseString],
      @"action" : CallKeepActionEnd
    };
  }

  if (body) {
    [self sendEventWithNameWrapper:CallKeepDidFailCallAction body:body];
  }
}

- (void)provider:(CXProvider *)provider
    didActivateAudioSession:(AVAudioSession *)audioSession {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:didActivateAudioSession]");
#endif
  // Notify RTCAudioSession that the audio session was activated by CallKit,
  // so its internal isActive flag and category/mode state stay in sync.
  Class rtcAudioSessionClass = NSClassFromString(@"RTCAudioSession");
  if (rtcAudioSessionClass != nil) {
    id rtcSession = [rtcAudioSessionClass performSelector:@selector(sharedInstance)];
    if (rtcSession != nil &&
        [rtcSession respondsToSelector:@selector(audioSessionDidActivate:)]) {
      [rtcSession performSelector:@selector(audioSessionDidActivate:) withObject:audioSession];
#ifdef DEBUG
      NSLog(@"[CallKeep][didActivateAudioSession] Notified RTCAudioSession");
#endif
    }
  }
  [self sendDefaultAudioInterruptionNotificationToStartAudioResource];
  [self configureAudioSession];
  [self sendEventWithNameWrapper:CallKeepDidActivateAudioSession body:@{}];
}

- (void)provider:(CXProvider *)provider
    didDeactivateAudioSession:(AVAudioSession *)audioSession {
#ifdef DEBUG
  NSLog(@"[CallKeep][CXProviderDelegate][provider:didDeactivateAudioSession]");
#endif
  // Notify RTCAudioSession that the audio session was deactivated by CallKit.
  Class rtcAudioSessionClass = NSClassFromString(@"RTCAudioSession");
  if (rtcAudioSessionClass != nil) {
    id rtcSession = [rtcAudioSessionClass performSelector:@selector(sharedInstance)];
    if (rtcSession != nil &&
        [rtcSession respondsToSelector:@selector(audioSessionDidDeactivate:)]) {
      [rtcSession performSelector:@selector(audioSessionDidDeactivate:) withObject:audioSession];
#ifdef DEBUG
      NSLog(@"[CallKeep][didDeactivateAudioSession] Notified RTCAudioSession");
#endif
    }
  }
  [self sendEventWithNameWrapper:CallKeepDidDeactivateAudioSession body:@{}];
}

- (void)sendDefaultAudioInterruptionNotificationToStartAudioResource {
  NSDictionary *userInfo = @{
    AVAudioSessionInterruptionTypeKey :
        [NSNumber numberWithInt:AVAudioSessionInterruptionTypeEnded],
    AVAudioSessionInterruptionOptionKey :
        [NSNumber numberWithInt:AVAudioSessionInterruptionOptionShouldResume]
  };
  [[NSNotificationCenter defaultCenter]
      postNotificationName:AVAudioSessionInterruptionNotification
                    object:nil
                  userInfo:userInfo];
}

@end
