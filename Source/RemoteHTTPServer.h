// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

// A deliberately small HTTP/1.1 server for the phone remote: GET and POST, short bodies,
// keep-alive, nothing else. It knows nothing about the app. Everything it does happens on the
// queue it is given, which must be serial and must not be the main queue, so that no amount
// of network traffic is ever work for the main thread.

@class RemoteHTTPServer;

@interface RemoteHTTPRequest : NSObject
@property (nonatomic, readonly) NSString *method;   // "GET" or "POST"
@property (nonatomic, readonly) NSString *path;     // without the query
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *headers;  // names in lower case
@property (nonatomic, readonly) NSData *body;
@end


// Answers a request. Safe to call from any thread; only the first call counts.
typedef void (^RemoteHTTPResponder)(NSInteger status, NSDictionary<NSString *, NSString *> *headers, NSData *body);


typedef NS_ENUM(NSInteger, RemoteHTTPServerState) {
    RemoteHTTPServerStateStopped,
    RemoteHTTPServerStateStarting,
    RemoteHTTPServerStateListening,
    RemoteHTTPServerStateFailed
};


// Both methods are called on the server's queue.
@protocol RemoteHTTPServerDelegate <NSObject>

- (void) remoteHTTPServer: (RemoteHTTPServer *) server
            handleRequest: (RemoteHTTPRequest *) request
                responder: (RemoteHTTPResponder) responder;

- (void) remoteHTTPServer: (RemoteHTTPServer *) server
           didChangeState: (RemoteHTTPServerState) state
              errorString: (NSString *) errorString;

@end


@interface RemoteHTTPServer : NSObject

- (instancetype) initWithQueue:(dispatch_queue_t)queue;

@property (atomic, weak) id<RemoteHTTPServerDelegate> delegate;

// Callable from any thread. Starting again replaces the previous listener.
- (void) startOnPort:(uint16_t)port;
- (void) stop;

@end
