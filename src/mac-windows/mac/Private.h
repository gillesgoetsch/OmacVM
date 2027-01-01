// The parts of Apple's private CoreSimulator classes that Simulator.swift calls.
// Protocols only: nothing is linked, and the classes are found at run time, so the
// helper also builds on a Mac without Xcode. Selectors as on Xcode 27.3. Everything on
// the other side is a proxy into another process and can turn nil when the device
// shuts down.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@protocol MWSimServiceContextClass <NSObject>
- (nullable id)sharedServiceContextForDeveloperDir:(NSString *_Nonnull)dir error:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimServiceContext <NSObject>
- (nullable id)defaultDeviceSetWithError:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimDeviceSet <NSObject>
@property (nonatomic, readonly, nullable) NSArray *devices;
@end

@protocol MWSimDeviceType <NSObject>
@property (nonatomic, readonly) float mainScreenScale;
@end

@protocol MWSimDevice <NSObject>
@property (nonatomic, readonly, nullable) NSUUID *UDID;
@property (nonatomic, readonly, nullable) NSString *name;
@property (nonatomic, readonly, nullable) NSString *stateString;
@property (nonatomic, readonly, nullable) id deviceType;
@property (nonatomic, readonly, nullable) id io;
- (BOOL)darwinNotificationGetState:(uint64_t *_Nonnull)state name:(NSString *_Nonnull)name error:(NSError *_Nullable *_Nullable)error;
- (BOOL)darwinNotificationSetState:(uint64_t)state name:(NSString *_Nonnull)name error:(NSError *_Nullable *_Nullable)error;
- (mach_port_t)lookup:(NSString *_Nonnull)service error:(NSError *_Nullable *_Nullable)error;
- (BOOL)setHardwareKeyboardEnabled:(BOOL)enabled keyboardType:(unsigned char)type error:(NSError *_Nullable *_Nullable)error;
@end

@protocol MWSimDeviceIO <NSObject>
@property (nonatomic, readonly, nullable) NSArray *ioPorts;
@end

@protocol MWSimDeviceIOPort <NSObject>
@property (nonatomic, readonly, nullable) id descriptor;
@end

@protocol MWSimScreenProperties <NSObject>
@property (nonatomic, readonly) unsigned int uiOrientation;
@property (nonatomic, readonly) unsigned int screenID;
@end

@protocol MWSimDescriptor <NSObject>
@property (nonatomic, readonly, nullable) id state;
@property (nonatomic, readonly, nullable) id screenProperties;
@property (nonatomic, readonly) CGSize displaySize;
@property (nonatomic, readonly, nullable) id framebufferSurface;
- (void)registerScreenCallbacksWithUUID:(NSUUID *_Nonnull)uuid
                          callbackQueue:(dispatch_queue_t _Nonnull)queue
                          frameCallback:(void (^_Nonnull)(void))frame
                surfacesChangedCallback:(void (^_Nonnull)(id _Nullable, id _Nullable))surfaces
              propertiesChangedCallback:(void (^_Nonnull)(id _Nullable))properties;
@end

@protocol MWSimDisplayState <NSObject>
// 0 is a screen of the device, 1 a port for an external display.
@property (nonatomic, readonly) unsigned short displayClass;
@end

@protocol MWSimHIDClient <NSObject>
- (void)sendWithMessage:(void *_Nonnull)message
           freeWhenDone:(BOOL)freeWhenDone
        completionQueue:(dispatch_queue_t _Nullable)queue
             completion:(void (^_Nonnull)(NSError *_Nullable))completion;
@end