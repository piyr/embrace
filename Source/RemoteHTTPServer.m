// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import "RemoteHTTPServer.h"

#import <Network/Network.h>
#import <time.h>

// Every limit here is a bound on what a client, well-behaved or not, can make this process
// hold on to. A phone needs one or two connections and a few hundred bytes per request.
//
static const NSUInteger     sMaxConnections           = 24;
static const NSUInteger     sMaxHeaderLength          = 8192;
static const NSUInteger     sMaxBodyLength            = 8192;
static const NSUInteger     sMaxRequestsPerConnection = 2000;

static const NSTimeInterval sIdleTimeout     = 20.0;  // an open connection sends nothing
static const NSTimeInterval sRequestTimeout  = 10.0;  // a request is started and not finished
static const NSTimeInterval sResponseTimeout = 10.0;  // the delegate never answers
static const NSTimeInterval sSweepInterval   = 5.0;


static CFTimeInterval sGetUptime(void)
{
    return (CFTimeInterval)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}


static NSString *sGetReason(NSInteger status)
{
    switch (status) {
    case 200: return @"OK";
    case 204: return @"No Content";
    case 400: return @"Bad Request";
    case 401: return @"Unauthorized";
    case 404: return @"Not Found";
    case 405: return @"Method Not Allowed";
    case 408: return @"Request Timeout";
    case 413: return @"Payload Too Large";
    case 431: return @"Request Header Fields Too Large";
    case 500: return @"Internal Server Error";
    case 503: return @"Service Unavailable";
    default:  return @"Status";
    }
}


static NSString *sGetStringForError(nw_error_t error)
{
    if (!error) return nil;

    NSError *cocoaError = CFBridgingRelease(nw_error_copy_cf_error(error));
    NSString *string = [cocoaError localizedDescription];

    return string ? string : @"Unknown error";
}


@interface RemoteHTTPRequest ()
@property (nonatomic) NSString *method;
@property (nonatomic) NSString *path;
@property (nonatomic) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic) NSData *body;
@property (nonatomic) BOOL wantsKeepAlive;
@end


@implementation RemoteHTTPRequest
@end


static NSDictionary<NSString *, NSString *> *sParseQuery(NSString *queryString)
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];

    for (NSString *pair in [queryString componentsSeparatedByString:@"&"]) {
        NSRange equals = [pair rangeOfString:@"="];
        if (equals.location == NSNotFound || equals.location == 0) continue;

        NSString *key   = [pair substringToIndex:equals.location];
        NSString *value = [pair substringFromIndex:NSMaxRange(equals)];

        [result setObject:value forKey:key];
        if ([result count] >= 16) break;
    }

    return result;
}


// Takes one request off the front of the buffer. Returns 0 when more bytes are needed, 200
// when *outRequest holds a request, and otherwise the status to refuse the connection with.
//
static NSInteger sParseRequest(NSMutableData *buffer, RemoteHTTPRequest **outRequest)
{
    const char *bytes  = [buffer bytes];
    NSUInteger  length = [buffer length];

    NSUInteger  searchLength = MIN(length, sMaxHeaderLength);
    const char *terminator   = searchLength ? memmem(bytes, searchLength, "\r\n\r\n", 4) : NULL;

    if (!terminator) {
        return (length >= sMaxHeaderLength) ? 431 : 0;
    }

    NSUInteger headLength = (NSUInteger)(terminator - bytes);

    // Latin-1 maps every byte to a character, so this cannot fail on hostile input.
    NSString *head = [[NSString alloc] initWithBytes:bytes length:headLength encoding:NSISOLatin1StringEncoding];
    if (!head) return 400;

    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *parts = [[lines firstObject] componentsSeparatedByString:@" "];
    if ([parts count] != 3) return 400;

    NSString *method  = [parts objectAtIndex:0];
    NSString *target  = [parts objectAtIndex:1];
    NSString *version = [parts objectAtIndex:2];

    BOOL isVersion11 = [version isEqualToString:@"HTTP/1.1"];
    if (!isVersion11 && ![version isEqualToString:@"HTTP/1.0"]) return 400;

    if (![target hasPrefix:@"/"]) return 400;
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"POST"]) return 405;

    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceCharacterSet];

    for (NSUInteger i = 1; i < [lines count]; i++) {
        NSString *line  = [lines objectAtIndex:i];
        NSRange   colon = [line rangeOfString:@":"];

        if (colon.location == NSNotFound || colon.location == 0) return 400;

        NSString *name  = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:NSMaxRange(colon)] stringByTrimmingCharactersInSet:whitespace];

        // A name with a space in it is how header smuggling starts; nothing we serve needs it.
        if ([name rangeOfCharacterFromSet:whitespace].location != NSNotFound) return 400;

        NSString *existing = [headers objectForKey:name];
        if (existing && [name isEqualToString:@"content-length"] && ![existing isEqualToString:value]) return 400;

        [headers setObject:value forKey:name];
    }

    if ([headers objectForKey:@"transfer-encoding"]) return 400;

    NSUInteger bodyLength = 0;
    NSString  *contentLength = [headers objectForKey:@"content-length"];

    if (contentLength) {
        NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];

        if (![contentLength length] || [contentLength length] > 6) return 400;
        if ([contentLength rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return 400;

        bodyLength = (NSUInteger)[contentLength integerValue];
        if (bodyLength > sMaxBodyLength) return 413;
    }

    NSUInteger consumed = headLength + 4 + bodyLength;
    if (length < consumed) return 0;

    RemoteHTTPRequest *request = [[RemoteHTTPRequest alloc] init];

    NSRange questionMark = [target rangeOfString:@"?"];
    if (questionMark.location == NSNotFound) {
        [request setPath:target];
        [request setQuery:[NSDictionary dictionary]];
    } else {
        [request setPath:[target substringToIndex:questionMark.location]];
        [request setQuery:sParseQuery([target substringFromIndex:NSMaxRange(questionMark)])];
    }

    NSString *connectionHeader = [[headers objectForKey:@"connection"] lowercaseString];
    BOOL      asksToClose      = connectionHeader && [connectionHeader containsString:@"close"];

    [request setMethod:method];
    [request setHeaders:headers];
    [request setBody:[buffer subdataWithRange:NSMakeRange(headLength + 4, bodyLength)]];
    [request setWantsKeepAlive:(isVersion11 && !asksToClose)];

    [buffer replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];

    *outRequest = request;

    return 200;
}


@interface RemoteHTTPConnection : NSObject
@property (nonatomic) nw_connection_t connection;
@property (nonatomic) NSMutableData *buffer;
@property (nonatomic) CFTimeInterval lastActivity;
@property (nonatomic) CFTimeInterval requestStart;   // when the first byte of an unfinished request arrived, else 0
@property (nonatomic) NSUInteger requestCount;
@property (nonatomic) BOOL receiving;
@property (nonatomic) BOOL awaitingResponse;
@property (nonatomic) BOOL peerFinished;
@property (nonatomic) BOOL closed;
@end


@implementation RemoteHTTPConnection
@end


@implementation RemoteHTTPServer {
    dispatch_queue_t  _queue;
    nw_listener_t     _listener;
    dispatch_source_t _sweepTimer;

    // Bumped whenever the listener is replaced or stopped, so that a callback from an old
    // listener can tell it is no longer wanted.
    NSUInteger _generation;

    NSMutableSet<RemoteHTTPConnection *> *_connections;

    RemoteHTTPServerState _state;
    NSString *_errorString;
}


- (instancetype) initWithQueue:(dispatch_queue_t)queue
{
    if ((self = [super init])) {
        _queue = queue;
        _connections = [NSMutableSet set];
    }

    return self;
}


#pragma mark - Listener

- (void) startOnPort:(uint16_t)port
{
    dispatch_async(_queue, ^{
        [self _stopListener];
        [self _startListenerOnPort:port];
    });
}


- (void) stop
{
    dispatch_async(_queue, ^{
        [self _stopListener];
        [self _setState:RemoteHTTPServerStateStopped errorString:nil];
    });
}


- (void) _startListenerOnPort:(uint16_t)port
{
    nw_parameters_t parameters = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);

    // Lets the app be relaunched straight away: the previous instance's port can otherwise
    // stay claimed for a while after it exits.
    nw_parameters_set_reuse_local_address(parameters, true);
    nw_parameters_set_include_peer_to_peer(parameters, false);

    char portString[8];
    snprintf(portString, sizeof(portString), "%u", (unsigned)port);

    nw_listener_t listener = nw_listener_create_with_port(portString, parameters);

    if (!listener) {
        [self _setState:RemoteHTTPServerStateFailed errorString:@"Could not create a listener"];
        return;
    }

    _listener = listener;

    NSUInteger generation = ++_generation;
    __weak RemoteHTTPServer *weakSelf = self;

    nw_listener_set_queue(listener, _queue);

    nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
        [weakSelf _listenerOfGeneration:generation didChangeState:state error:error];
    });

    nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
        [weakSelf _listenerOfGeneration:generation didAcceptConnection:connection];
    });

    [self _setState:RemoteHTTPServerStateStarting errorString:nil];

    nw_listener_start(listener);

    _sweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);

    dispatch_source_set_timer(_sweepTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sSweepInterval * NSEC_PER_SEC)),
        (uint64_t)(sSweepInterval * NSEC_PER_SEC),
        NSEC_PER_SEC);

    dispatch_source_set_event_handler(_sweepTimer, ^{
        [weakSelf _sweep];
    });

    dispatch_resume(_sweepTimer);
}


- (void) _stopListener
{
    _generation++;

    if (_sweepTimer) {
        dispatch_source_cancel(_sweepTimer);
        _sweepTimer = nil;
    }

    if (_listener) {
        nw_listener_cancel(_listener);
        _listener = nil;
    }

    for (RemoteHTTPConnection *connection in [_connections allObjects]) {
        [self _closeConnection:connection];
    }
}


- (void) _listenerOfGeneration:(NSUInteger)generation didChangeState:(nw_listener_state_t)state error:(nw_error_t)error
{
    if (generation != _generation) return;

    if (state == nw_listener_state_ready) {
        [self _setState:RemoteHTTPServerStateListening errorString:nil];

    } else if (state == nw_listener_state_failed) {
        NSString *errorString = sGetStringForError(error);

        [self _stopListener];
        [self _setState:RemoteHTTPServerStateFailed errorString:errorString];

    } else if (state == nw_listener_state_waiting) {
        // The listener stays alive and becomes ready by itself once whatever is in the way
        // (no network yet, usually) has gone, so this is reported without giving up.
        [self _setState:RemoteHTTPServerStateStarting errorString:sGetStringForError(error)];
    }
}


- (void) _setState:(RemoteHTTPServerState)state errorString:(NSString *)errorString
{
    BOOL sameError = (errorString == _errorString) || [errorString isEqualToString:_errorString];
    if (state == _state && sameError) return;

    _state = state;
    _errorString = errorString;

    [[self delegate] remoteHTTPServer:self didChangeState:state errorString:errorString];
}


#pragma mark - Connections

- (void) _listenerOfGeneration:(NSUInteger)generation didAcceptConnection:(nw_connection_t)nwConnection
{
    nw_connection_set_queue(nwConnection, _queue);

    if (generation != _generation || [_connections count] >= sMaxConnections) {
        nw_connection_cancel(nwConnection);
        return;
    }

    RemoteHTTPConnection *connection = [[RemoteHTTPConnection alloc] init];

    [connection setConnection:nwConnection];
    [connection setBuffer:[NSMutableData data]];
    [connection setLastActivity:sGetUptime()];

    [_connections addObject:connection];

    __weak RemoteHTTPServer     *weakSelf       = self;
    __weak RemoteHTTPConnection *weakConnection = connection;

    nw_connection_set_state_changed_handler(nwConnection, ^(nw_connection_state_t state, nw_error_t error) {
        RemoteHTTPConnection *strongConnection = weakConnection;
        if (!strongConnection) return;

        if (state == nw_connection_state_ready) {
            [weakSelf _receiveOnConnection:strongConnection];

        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            [weakSelf _closeConnection:strongConnection];
        }
    });

    nw_connection_start(nwConnection);
}


- (void) _closeConnection:(RemoteHTTPConnection *)connection
{
    if ([connection closed]) return;

    [connection setClosed:YES];
    nw_connection_cancel([connection connection]);

    [_connections removeObject:connection];
}


- (void) _sweep
{
    CFTimeInterval now = sGetUptime();

    for (RemoteHTTPConnection *connection in [_connections allObjects]) {
        CFTimeInterval quiet = now - [connection lastActivity];
        BOOL expired;

        if ([connection awaitingResponse]) {
            expired = quiet > sResponseTimeout;
        } else if ([connection requestStart]) {
            // Measured from the first byte, so a client cannot hold a connection open for
            // ever by sending one byte at a time.
            expired = (now - [connection requestStart]) > sRequestTimeout;
        } else {
            expired = quiet > sIdleTimeout;
        }

        if (expired) [self _closeConnection:connection];
    }
}


- (void) _receiveOnConnection:(RemoteHTTPConnection *)connection
{
    if ([connection closed] || [connection receiving]) return;

    [connection setReceiving:YES];

    __weak RemoteHTTPServer *weakSelf = self;

    nw_connection_receive([connection connection], 1, 16384, ^(dispatch_data_t content, nw_content_context_t context, bool isComplete, nw_error_t error) {
        BOOL peerFinished = isComplete && (!context || nw_content_context_get_is_final(context));
        [weakSelf _connection:connection didReceive:content peerFinished:peerFinished error:error];
    });
}


- (void) _connection: (RemoteHTTPConnection *) connection
          didReceive: (dispatch_data_t) content
        peerFinished: (BOOL) peerFinished
               error: (nw_error_t) error
{
    [connection setReceiving:NO];

    if ([connection closed]) return;

    if (content) {
        NSMutableData *buffer = [connection buffer];
        CFTimeInterval now = sGetUptime();

        if (![buffer length]) [connection setRequestStart:now];

        dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *bytes, size_t size) {
            [buffer appendBytes:bytes length:size];
            return true;
        });

        [connection setLastActivity:now];
    }

    if (error) {
        [self _closeConnection:connection];
        return;
    }

    if (peerFinished) [connection setPeerFinished:YES];

    [self _processConnection:connection];
}


- (void) _processConnection:(RemoteHTTPConnection *)connection
{
    if ([connection closed] || [connection awaitingResponse]) return;

    RemoteHTTPRequest *request = nil;
    NSInteger status = sParseRequest([connection buffer], &request);

    if (status == 0) {
        if ([connection peerFinished]) {
            [self _closeConnection:connection];
        } else {
            [self _receiveOnConnection:connection];
        }

        return;
    }

    [connection setAwaitingResponse:YES];
    [connection setRequestCount:([connection requestCount] + 1)];
    [connection setRequestStart:([[connection buffer] length] ? sGetUptime() : 0)];

    if (status != 200) {
        // The stream cannot be trusted past a request we could not parse.
        [self _connection:connection respondWithStatus:status headers:nil body:nil keepAlive:NO];
        return;
    }

    BOOL keepAlive = [request wantsKeepAlive] &&
                    ![connection peerFinished] &&
                     [connection requestCount] < sMaxRequestsPerConnection;

    __weak RemoteHTTPServer *weakSelf = self;
    dispatch_queue_t queue = _queue;

    RemoteHTTPResponder responder = ^(NSInteger responseStatus, NSDictionary<NSString *, NSString *> *headers, NSData *body) {
        dispatch_async(queue, ^{
            [weakSelf _connection:connection respondWithStatus:responseStatus headers:headers body:body keepAlive:keepAlive];
        });
    };

    id<RemoteHTTPServerDelegate> delegate = [self delegate];

    if (delegate) {
        [delegate remoteHTTPServer:self handleRequest:request responder:responder];
    } else {
        responder(503, nil, nil);
    }
}


- (void) _connection: (RemoteHTTPConnection *) connection
   respondWithStatus: (NSInteger) status
             headers: (NSDictionary<NSString *, NSString *> *) headers
                body: (NSData *) body
           keepAlive: (BOOL) keepAlive
{
    // awaitingResponse is what makes a second call to a responder harmless.
    if ([connection closed] || ![connection awaitingResponse]) return;

    NSMutableString *head = [NSMutableString string];

    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status, sGetReason(status)];

    NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
    BOOL hasCacheControl = NO;

    for (NSString *name in headers) {
        NSString *value = [headers objectForKey:name];

        if ([name  rangeOfCharacterFromSet:newlines].location != NSNotFound) continue;
        if ([value rangeOfCharacterFromSet:newlines].location != NSNotFound) continue;

        if ([name caseInsensitiveCompare:@"Cache-Control"] == NSOrderedSame) hasCacheControl = YES;

        [head appendFormat:@"%@: %@\r\n", name, value];
    }

    if (!hasCacheControl) [head appendString:@"Cache-Control: no-store\r\n"];

    [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)[body length]];
    [head appendString:@"X-Content-Type-Options: nosniff\r\n"];
    [head appendString:@"Referrer-Policy: no-referrer\r\n"];
    [head appendFormat:@"Connection: %@\r\n\r\n", keepAlive ? @"keep-alive" : @"close"];

    NSMutableData *data = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (body) [data appendData:body];

    dispatch_data_t content = dispatch_data_create([data bytes], [data length], _queue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);

    [connection setLastActivity:sGetUptime()];

    __weak RemoteHTTPServer *weakSelf = self;

    nw_content_context_t context = keepAlive ? NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT : NW_CONNECTION_FINAL_MESSAGE_CONTEXT;

    nw_connection_send([connection connection], content, context, true, ^(nw_error_t error) {
        [weakSelf _connection:connection didSendWithError:error keepAlive:keepAlive];
    });
}


- (void) _connection:(RemoteHTTPConnection *)connection didSendWithError:(nw_error_t)error keepAlive:(BOOL)keepAlive
{
    if ([connection closed]) return;

    [connection setAwaitingResponse:NO];

    if (error || !keepAlive) {
        [self _closeConnection:connection];
        return;
    }

    [connection setLastActivity:sGetUptime()];

    // Either picks up a request that arrived while we were answering, or starts the next read.
    [self _processConnection:connection];
}


@end
