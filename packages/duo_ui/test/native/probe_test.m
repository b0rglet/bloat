#import "DuoLayoutProbe.h"

// UIKit owns region instances. Supply just their public frame in fixture queries.
@interface FrameFixture : NSObject
@property(nonatomic) CGRect frame;
@end
@implementation FrameFixture
@end

@interface PostureFixture : DuoLayoutProbe
@property(nonatomic) BOOL folded;
@property(nonatomic) BOOL cameraActive;
@end
@implementation PostureFixture
- (NSArray *)reservedRegionsOfKind:(UIViewReservedRegionKind *)kind {
  FrameFixture *region = [FrameFixture new];
  if ([kind isEqual:UIViewReservedRegionKind.divisionRegionKind]) {
    if (!self.folded) return @[];
    region.frame = CGRectMake(90, 0, 20, 300);
  } else {
    if (!self.cameraActive) return @[];
    region.frame = CGRectMake(-8, -6, 44, 30);
  }
  return @[region];
}
@end

int main(void) {
  @autoreleasepool {
    CGRect frame = CGRectMake(0, 0, 200, 300);
    NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    void (^record)(NSDictionary *) = ^(NSDictionary *layout) { [events addObject:layout]; };

    // Exercise the real public region query and bar trait on the host UIKit.
    DuoLayoutProbe *ordinary = [[DuoLayoutProbe alloc] initWithFrame:frame];
    ordinary.sink = record;
    [ordinary publishLayout];
    NSCAssert([events.lastObject[@"supported"] boolValue], @"Expected UIKit 27.1 or later");
    NSCAssert([events.lastObject[@"divisions"] count] == 0, @"Mac has no hinge");
    NSCAssert([events.lastObject[@"barEdge"] isEqual:@"bottom"], @"Default bar");
    NSCAssert([events.lastObject[@"hingeStatus"] isEqual:@"unknown"], @"No hinge on Mac");

    PostureFixture *fixture = [[PostureFixture alloc] initWithFrame:frame];
    fixture.sink = record;
    fixture.folded = YES;
    fixture.cameraActive = YES;
    [fixture setNeedsUpdateConstraints];
    [fixture updateConstraintsIfNeeded];
    NSArray *division = @[@[@90, @0, @20, @300]];
    NSArray *camera = @[@[@(-8), @(-6), @44, @30]];
    NSCAssert([events.lastObject[@"divisions"] isEqual:division], @"Fold frame");
    NSCAssert([events.lastObject[@"occlusions"] isEqual:camera], @"View-local camera frame");
    NSUInteger count = events.count;
    [fixture publishLayout];
    NSCAssert(events.count == count, @"Repeated layout should be silent");

    fixture.folded = NO;
    [fixture setNeedsUpdateConstraints];
    [fixture updateConstraintsIfNeeded];
    NSCAssert([events.lastObject[@"divisions"] count] == 0, @"Unfold at fixed bounds");
    NSCAssert([events.lastObject[@"occlusions"] isEqual:camera], @"Camera stays active while flat");
    fixture.cameraActive = NO;
    [fixture setNeedsUpdateConstraints];
    [fixture updateConstraintsIfNeeded];
    NSCAssert([events.lastObject[@"occlusions"] count] == 0, @"Camera deactivated at fixed bounds");
    fixture.sink = nil;
    count = events.count;
    fixture.folded = YES;
    [fixture publishLayout];
    NSCAssert(events.count == count, @"Detached observer should be silent");

    UIUserInterfaceLayoutDirection ltr = UIUserInterfaceLayoutDirectionLeftToRight;
    UIUserInterfaceLayoutDirection rtl = UIUserInterfaceLayoutDirectionRightToLeft;
    NSCAssert([DuoPhysicalBarEdge(UIVerticalBarEdgeTrailing, ltr) isEqual:@"right"], @"Trailing LTR");
    NSCAssert([DuoPhysicalBarEdge(UIVerticalBarEdgeTrailing, rtl) isEqual:@"left"], @"Trailing RTL");
    NSCAssert([DuoPhysicalBarEdge(UIVerticalBarEdgeLeading, rtl) isEqual:@"right"], @"Leading RTL");
    NSCAssert([DuoPhysicalBarEdge(UIVerticalBarEdgeLeading, ltr) isEqual:@"left"], @"Leading LTR");
  }
  return 0;
}
