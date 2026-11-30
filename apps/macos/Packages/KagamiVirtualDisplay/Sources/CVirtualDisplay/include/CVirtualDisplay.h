#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Envoltorio sobre la API privada CGVirtualDisplay. La declaracion de las
// clases privadas vive en el .m; Swift solo ve esta clase.
@interface KGVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;

// YES si el runtime tiene las clases privadas (puede dejar de ocurrir en
// futuras versiones de macOS).
+ (BOOL)isSupported;

// Con hiDPI, width/height son el tamano logico y el backing es 2x.
- (nullable instancetype)initWithName:(NSString *)name
                                width:(NSUInteger)width
                               height:(NSUInteger)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                                error:(NSError **)error;

- (BOOL)applyWidth:(NSUInteger)width
            height:(NSUInteger)height
       refreshRate:(double)refreshRate
             hiDPI:(BOOL)hiDPI
             error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
