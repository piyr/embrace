// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import "Log.h"
#import "HugUtils.h"

static NSString *sLogFileDirectory = nil;

static NSFileHandle *sLogFileHandle = nil;
static NSDateFormatter *sLogFileDateFormatter = nil;


void EmbraceCleanupLogs(NSURL *directoryURL)
{
    NSArray *keys = @[
        NSURLCreationDateKey
    ];

    NSDirectoryEnumerationOptions options =
        NSDirectoryEnumerationSkipsSubdirectoryDescendants |
        NSDirectoryEnumerationSkipsPackageDescendants |
        NSDirectoryEnumerationSkipsHiddenFiles;
    
    __block NSError *error = nil;
    NSArray *contents = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:directoryURL includingPropertiesForKeys:keys options:options error:&error];

    NSMutableArray *logURLs = [[contents sortedArrayUsingComparator:^(id a, id b) {
        NSURL *aURL = (NSURL *)a;
        NSURL *bURL = (NSURL *)b;
        
        NSDate *aDate = nil;
        if (![aURL getResourceValue:&aDate forKey:NSURLCreationDateKey error:&error]) {
            return NSOrderedSame;
        }
        
        NSDate *bDate = nil;
        if (![bURL getResourceValue:&bDate forKey:NSURLCreationDateKey error:&error]) {
            return NSOrderedSame;
        }

        if (aDate && bDate) {
            return [aDate compare:bDate];
        } else {
            return NSOrderedSame;
        }
    }] mutableCopy];
    
    while ([logURLs count] > 30) {
        NSURL *logToRemove = [logURLs firstObject];
        if (logToRemove) [logURLs removeObjectAtIndex:0];

        [[NSFileManager defaultManager] removeItemAtURL:logToRemove error:&error];
    }
}


void EmbraceLogSetDirectory(NSString *path)
{
    if (sLogFileHandle) return;

    NSError *error = nil;

    [[NSFileManager defaultManager] createDirectoryAtURL:[NSURL fileURLWithPath:path] withIntermediateDirectories:YES attributes:nil error:&error];

    EmbraceCleanupLogs([NSURL fileURLWithPath:path isDirectory:YES]);
    sLogFileDirectory = [path copy];

    EmbraceLogReopenLogFile();
}


void EmbraceLogReopenLogFile()
{
    NSFileManager *manager = [NSFileManager defaultManager];

    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    [dateFormatter setDateFormat:@"yyyy'-'MM'-'dd 'at' HH'.'mm'.'ss'.log'"];

    NSString *filename = [dateFormatter stringFromDate:[NSDate date]];
    NSString *path     = [sLogFileDirectory stringByAppendingPathComponent:filename];

    if (![manager fileExistsAtPath:path]) {
        [manager createFileAtPath:path contents:[NSData data] attributes:nil];
    }
    
    [sLogFileHandle closeFile];
    
    sLogFileHandle = [NSFileHandle fileHandleForWritingAtPath:path];
    [sLogFileHandle seekToEndOfFile];
}


NSString *EmbraceLogGetDirectory(void)
{
    return sLogFileDirectory;
}


void EmbraceLog(NSString *category, NSString *format, ...)
{
    if (!sLogFileHandle) return;

    va_list v;

    va_start(v, format);

    // Dated, to the millisecond, and in the same form as "log show --style compact", so that
    // these lines and the system's can be read as one timeline. What goes wrong at a device
    // connection is over in a quarter of a second, and a log can span more than one day.
    //
    if (!sLogFileDateFormatter) {
        sLogFileDateFormatter = [[NSDateFormatter alloc] init];
        [sLogFileDateFormatter setLocale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
        [sLogFileDateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss.SSS"];
    }

    NSString *dateString = [sLogFileDateFormatter stringFromDate:[NSDate date]];
    NSString *contents = [[NSString alloc] initWithFormat:format arguments:v];

    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n", dateString, category, contents];
    [sLogFileHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    
#if DEBUG
    NSLog(@"%@", line);
#endif
    
    va_end(v);
}


void _EmbraceLogMethod(const char *f)
{
    _HugLogMethod(f);
}

