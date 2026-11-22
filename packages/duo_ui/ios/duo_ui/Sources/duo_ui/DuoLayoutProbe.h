#import <UIKit/UIKit.h>

#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
NSString *_Nonnull DuoPhysicalBarEdge(UIVerticalBarEdge preference,
                                     UIUserInterfaceLayoutDirection direction) API_AVAILABLE(ios(27.1));
#endif

@interface DuoLayoutProbe : UIView
@property(nonatomic, copy, nullable) void (^sink)(NSDictionary *_Nonnull layout);
- (void)publishLayout;
@end
