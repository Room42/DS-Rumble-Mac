#import <Foundation/Foundation.h>
#import <string.h>

// Newline-delimited messages over inherited pipes, without protected files.
static const NSUInteger DSGuardFrameLimit = 65536;
static NSString *const DSGuardReportPrefix = @"DS_SAVE_GUARD ";

static inline NSDictionary *DSGuardDecode(NSData *data) {
    if (!data.length) return nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static inline NSData *DSGuardEncode(NSDictionary *value, NSString *prefix) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (!json) return nil;
    NSMutableData *frame = [NSMutableData data];
    if (prefix) [frame appendData:[prefix dataUsingEncoding:NSUTF8StringEncoding]];
    [frame appendData:json];
    [frame appendBytes:"\n" length:1];
    return frame;
}

static inline NSData *DSGuardTakeLine(NSMutableData *buffer) {
    if (!buffer.length) return nil;
    const char *begin = buffer.bytes;
    const char *end = memchr(begin, '\n', buffer.length);
    if (!end) return nil;
    NSUInteger length = (NSUInteger)(end - begin);
    NSData *line = [buffer subdataWithRange:NSMakeRange(0, length)];
    [buffer replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
    return line;
}
