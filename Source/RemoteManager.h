// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

extern NSString * const RemoteManagerDidUpdateNotification;

// Connects the phone remote to the app. It owns the switch that turns the remote on, the key
// and the link a phone opens, and it is the RemoteControlHost: the only place where a request
// from a phone reaches the Player or the set list.
//
// Off, which is how it starts, it does nothing at all: no socket, no timer, no listener on
// the Player. Everything here is for the main thread.

@interface RemoteManager : NSObject

+ (instancetype) sharedInstance;

@property (nonatomic, getter=isEnabled) BOOL enabled;

@property (nonatomic, readonly, getter=isListening) BOOL listening;
@property (nonatomic, readonly, getter=isUnlocked) BOOL unlocked;
@property (nonatomic, readonly) NSString *errorString;
@property (nonatomic, readonly) NSDate *lastContactDate;
@property (nonatomic, readonly) NSInteger port;

// What a phone opens, one for each address this Mac has on a local network, most likely
// first. Empty when it is on no network. The key is part of the link.
@property (nonatomic, readonly) NSArray<NSString *> *linkStrings;

// Makes a new key. Links handed out before stop working.
- (void) resetKey;

@end
