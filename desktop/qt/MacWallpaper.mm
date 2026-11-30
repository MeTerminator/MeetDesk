#include "Wallpaper.h"

#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>

QByteArray desktopWallpaperPreview()
{
    @autoreleasepool {
        NSScreen *screen = NSScreen.screens.firstObject;
        if (!screen) return {};
        NSURL *url = [NSWorkspace.sharedWorkspace desktopImageURLForScreen:screen];
        if (!url.isFileURL) return {};
        // Recent macOS versions return DefaultDesktop.heic for aerial wallpapers.
        if ([url.lastPathComponent isEqualToString:@"DefaultDesktop.heic"]) {
            NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/com.apple.wallpaper"];
            NSDictionary *store = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"Store/Index.plist"]];
            NSDictionary *settings = store[@"AllSpacesAndDisplays"];
            NSArray *choices = (settings[@"Desktop"] ?: settings[@"Linked"])[@"Content"][@"Choices"];
            NSDictionary *choice = choices.firstObject;
            NSData *config = choice[@"Configuration"];
            if ([choice[@"Provider"] isEqual:@"com.apple.wallpaper.choice.aerials"] && [config isKindOfClass:NSData.class]) {
                NSDictionary *values = [NSPropertyListSerialization propertyListWithData:config options:0 format:nil error:nil];
                NSString *asset = values[@"assetID"];
                if ([asset isKindOfClass:NSString.class] && [[NSUUID alloc] initWithUUIDString:asset]) {
                    NSString *path = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"aerials/thumbnails/%@.png", asset]];
                    if ([NSFileManager.defaultManager fileExistsAtPath:path]) url = [NSURL fileURLWithPath:path];
                }
            }
        }
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        if (!source) return {};
        NSDictionary *options = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                   (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                                   (id)kCGImageSourceThumbnailMaxPixelSize: @640 };
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (!image) return {};
        NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
        CGImageRelease(image);
        for (NSNumber *quality in @[@0.72, @0.45, @0.25]) {
            NSData *jpeg = [bitmap representationUsingType:NSBitmapImageFileTypeJPEG
                                                properties:@{NSImageCompressionFactor: quality}];
            if (jpeg.length && jpeg.length <= 72 * 1024) return QByteArray::fromNSData(jpeg);
        }
        return {};
    }
}
