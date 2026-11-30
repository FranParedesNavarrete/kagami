#import "CVirtualDisplay.h"

// Interfaces privadas de CoreGraphics (ingenieria inversa; mismas que usa
// DeskPad). Los simbolos los exporta CoreGraphics en tiempo de ejecucion.
@class CGVirtualDisplay;

@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
- (instancetype)init;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
- (instancetype)init;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

static NSString *const KGErrorDomain = @"KagamiVirtualDisplay";

// Densidad usada para derivar el tamano fisico; solo afecta al escalado
// que macOS propone por defecto, no a los pixeles.
static const double KGPixelsPerInch = 110.0;
static const double KGMillimetersPerInch = 25.4;

static NSError *KGMakeError(NSString *message) {
	return [NSError errorWithDomain:KGErrorDomain
	                           code:1
	                       userInfo:@{NSLocalizedDescriptionKey : message}];
}

static CGVirtualDisplaySettings *KGMakeSettings(NSUInteger width, NSUInteger height,
                                                double refreshRate, BOOL hiDPI) {
	CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
	settings.hiDPI = hiDPI ? 1 : 0;
	settings.modes = @[ [[CGVirtualDisplayMode alloc] initWithWidth:(unsigned int)width
	                                                         height:(unsigned int)height
	                                                    refreshRate:refreshRate] ];
	return settings;
}

@implementation KGVirtualDisplayHandle {
	// Mientras viva esta referencia, la pantalla existe; al liberarla
	// (dealloc) macOS la elimina.
	CGVirtualDisplay *_display;
}

+ (BOOL)isSupported {
	return NSClassFromString(@"CGVirtualDisplay") != nil
		&& NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
		&& NSClassFromString(@"CGVirtualDisplaySettings") != nil
		&& NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                                width:(NSUInteger)width
                               height:(NSUInteger)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                                error:(NSError **)error {
	self = [super init];
	if (!self) return nil;

	if (![KGVirtualDisplayHandle isSupported]) {
		if (error) *error = KGMakeError(@"CGVirtualDisplay no esta disponible en este macOS");
		return nil;
	}

	// El backing es 2x el tamano logico en hiDPI. Se reserva al menos 4K
	// para poder cambiar de modo despues sin recrear la pantalla.
	NSUInteger scale = hiDPI ? 2 : 1;
	NSUInteger maxWide = MAX(width * scale, (NSUInteger)3840);
	NSUInteger maxHigh = MAX(height * scale, (NSUInteger)2160);

	CGVirtualDisplayDescriptor *descriptor = [[CGVirtualDisplayDescriptor alloc] init];
	descriptor.name = name;
	descriptor.queue = dispatch_get_main_queue();
	descriptor.vendorID = 0x4B47;  // "KG"
	descriptor.productID = 0x0001;
	descriptor.serialNum = 0x0001;
	descriptor.maxPixelsWide = (unsigned int)maxWide;
	descriptor.maxPixelsHigh = (unsigned int)maxHigh;
	descriptor.sizeInMillimeters = CGSizeMake(
		(double)(width * scale) / KGPixelsPerInch * KGMillimetersPerInch,
		(double)(height * scale) / KGPixelsPerInch * KGMillimetersPerInch);
	descriptor.terminationHandler = ^(id _Nullable display, CGVirtualDisplay *_Nullable virtualDisplay) {
		NSLog(@"[KagamiVirtualDisplay] la pantalla virtual fue terminada por el sistema");
	};

	_display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
	if (!_display || _display.displayID == 0) {
		if (error) *error = KGMakeError(@"macOS rechazo crear la pantalla virtual");
		return nil;
	}

	if (![_display applySettings:KGMakeSettings(width, height, refreshRate, hiDPI)]) {
		if (error) *error = KGMakeError(@"macOS rechazo la configuracion de modo de la pantalla virtual");
		_display = nil;
		return nil;
	}
	return self;
}

- (CGDirectDisplayID)displayID {
	return _display.displayID;
}

- (BOOL)applyWidth:(NSUInteger)width
            height:(NSUInteger)height
       refreshRate:(double)refreshRate
             hiDPI:(BOOL)hiDPI
             error:(NSError **)error {
	if (![_display applySettings:KGMakeSettings(width, height, refreshRate, hiDPI)]) {
		if (error) *error = KGMakeError(@"macOS rechazo el nuevo modo");
		return NO;
	}
	return YES;
}

@end
