//
//  FLEXingAIExporter.m
//  FlexPatch — 无依赖 ZIP（STORE）写入器
//

#import "FLEXingAIExporter.h"

static void FLEXingAppend16(NSMutableData *data, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)value, (uint8_t)(value >> 8)};
    [data appendBytes:bytes length:2];
}

static void FLEXingAppend32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[4] = {(uint8_t)value, (uint8_t)(value >> 8), (uint8_t)(value >> 16), (uint8_t)(value >> 24)};
    [data appendBytes:bytes length:4];
}

static uint32_t FLEXingCRC32(NSData *data) {
    uint32_t crc = 0xffffffffU;
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++) {
            uint32_t mask = (uint32_t)-(int32_t)(crc & 1U);
            crc = (crc >> 1) ^ (0xedb88320U & mask);
        }
    }
    return ~crc;
}

static void FLEXingDOSDateTime(uint16_t *date, uint16_t *time) {
    NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    NSDateComponents *c = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                          NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
                                         fromDate:[NSDate date]];
    *date = (uint16_t)(((c.year - 1980) << 9) | (c.month << 5) | c.day);
    *time = (uint16_t)((c.hour << 11) | (c.minute << 5) | (c.second / 2));
}

@implementation FLEXingAIExporter

+ (BOOL)writeZipToPath:(NSString *)path files:(NSDictionary<NSString *, NSData *> *)files error:(NSError **)error {
    if (path.length == 0 || files.count == 0) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIExporter" code:1 userInfo:@{NSLocalizedDescriptionKey: @"ZIP 路径或文件清单为空"}];
        return NO;
    }

    NSArray<NSString *> *names = [[files allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableData *output = [NSMutableData data];
    NSMutableArray *centralEntries = [NSMutableArray arrayWithCapacity:names.count];
    uint16_t dosDate = 0, dosTime = 0;
    FLEXingDOSDateTime(&dosDate, &dosTime);

    for (NSString *name in names) {
        NSData *content = files[name];
        if (![content isKindOfClass:NSData.class]) content = [NSData data];
        NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
        if (!nameData || nameData.length > 0xffff || content.length > 0xffffffffU) {
            if (error) *error = [NSError errorWithDomain:@"FLEXingAIExporter" code:2 userInfo:@{NSLocalizedDescriptionKey: @"ZIP 文件名或文件长度超出限制"}];
            return NO;
        }
        uint32_t offset = (uint32_t)output.length;
        uint32_t crc = FLEXingCRC32(content);

        FLEXingAppend32(output, 0x04034b50);
        FLEXingAppend16(output, 20);                 // version needed
        FLEXingAppend16(output, 0x0800);             // UTF-8 filename
        FLEXingAppend16(output, 0);                  // STORE
        FLEXingAppend16(output, dosTime);
        FLEXingAppend16(output, dosDate);
        FLEXingAppend32(output, crc);
        FLEXingAppend32(output, (uint32_t)content.length);
        FLEXingAppend32(output, (uint32_t)content.length);
        FLEXingAppend16(output, (uint16_t)nameData.length);
        FLEXingAppend16(output, 0);
        [output appendData:nameData];
        [output appendData:content];
        [centralEntries addObject:@{@"name": nameData, @"crc": @(crc), @"size": @(content.length), @"offset": @(offset)}];
    }

    uint32_t centralOffset = (uint32_t)output.length;
    for (NSDictionary *entry in centralEntries) {
        NSData *nameData = entry[@"name"];
        uint32_t size = [entry[@"size"] unsignedIntValue];
        FLEXingAppend32(output, 0x02014b50);
        FLEXingAppend16(output, 20);                 // made by
        FLEXingAppend16(output, 20);                 // version needed
        FLEXingAppend16(output, 0x0800);
        FLEXingAppend16(output, 0);
        FLEXingAppend16(output, dosTime);
        FLEXingAppend16(output, dosDate);
        FLEXingAppend32(output, [entry[@"crc"] unsignedIntValue]);
        FLEXingAppend32(output, size);
        FLEXingAppend32(output, size);
        FLEXingAppend16(output, (uint16_t)nameData.length);
        FLEXingAppend16(output, 0);
        FLEXingAppend16(output, 0);
        FLEXingAppend16(output, 0);
        FLEXingAppend16(output, 0);
        FLEXingAppend32(output, 0);
        FLEXingAppend32(output, [entry[@"offset"] unsignedIntValue]);
        [output appendData:nameData];
    }
    uint32_t centralSize = (uint32_t)output.length - centralOffset;
    FLEXingAppend32(output, 0x06054b50);
    FLEXingAppend16(output, 0);
    FLEXingAppend16(output, 0);
    FLEXingAppend16(output, (uint16_t)centralEntries.count);
    FLEXingAppend16(output, (uint16_t)centralEntries.count);
    FLEXingAppend32(output, centralSize);
    FLEXingAppend32(output, centralOffset);
    FLEXingAppend16(output, 0);

    NSString *directory = path.stringByDeletingLastPathComponent;
    if (directory.length > 0 && ![NSFileManager.defaultManager fileExistsAtPath:directory]) {
        [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![output writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    return YES;
}

@end
