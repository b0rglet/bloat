#import "DuoLayoutProbe.h"

@interface DuoLayoutProbe ()
@property(nonatomic, copy) NSDictionary *lastLayout;
@property(nonatomic, copy) NSString *hingeStatus;
@end

#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
NSString *DuoPhysicalBarEdge(UIVerticalBarEdge preference, UIUserInterfaceLayoutDirection direction) {
  BOOL rtl = direction == UIUserInterfaceLayoutDirectionRightToLeft;
  switch (preference) {
    case UIVerticalBarEdgeLeading: return rtl ? @"right" : @"left";
    case UIVerticalBarEdgeTrailing: return rtl ? @"left" : @"right";
    default: return @"bottom";
  }
}

static NSArray *Frames(UIView *view, UIViewReservedRegionKind *kind) API_AVAILABLE(ios(27.1)) {
  NSMutableArray *frames = [NSMutableArray array];
  for (UIViewReservedRegion *region in [view reservedRegionsOfKind:kind]) {
    CGRect rect = region.frame;
    [frames addObject:@[@(rect.origin.x), @(rect.origin.y),
                        @(rect.size.width), @(rect.size.height)]];
  }
  return frames;
}
#endif

@implementation DuoLayoutProbe

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
  if (self) {
    if (@available(iOS 27.1, *)) {
      __weak DuoLayoutProbe *weakSelf = self;
      [self addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
        DuoLayoutProbe *probe = weakSelf;
        NSString *status = @"unknown";
        switch (update.hinge.status) {
          case UIHingeStatusClosed: status = @"closed"; break;
          case UIHingeStatusPartiallyOpen: status = @"partiallyOpen"; break;
          case UIHingeStatusFullyOpen: status = @"fullyOpen"; break;
          default: break;
        }
        if (![status isEqual:probe.hingeStatus]) {
          probe.hingeStatus = status;
          [probe setNeedsUpdateConstraints];
        }
      }]];
      [self registerForTraitChanges:UITraitCollection.systemTraitsAffectingVerticalBarEdge
                        withHandler:^(DuoLayoutProbe *view, UITraitCollection *previous) {
        [view setNeedsUpdateConstraints];
      }];
    }
  }
#endif
  return self;
}

- (void)publishLayout {
  if (!self.sink) return;
  NSArray *divisions = @[];
  NSArray *occlusions = @[];
  NSString *edge = @"bottom";
  BOOL supported = NO;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
  if (@available(iOS 27.1, *)) {
    supported = YES;
    divisions = Frames(self, UIViewReservedRegionKind.divisionRegionKind);
    occlusions = Frames(self, UIViewReservedRegionKind.occlusionRegionKind);
    edge = DuoPhysicalBarEdge(self.traitCollection.verticalBarEdge, self.effectiveUserInterfaceLayoutDirection);
  }
#endif
  NSDictionary *layout = @{
    @"width": @(self.bounds.size.width), @"height": @(self.bounds.size.height),
    @"supported": @(supported), @"barEdge": edge,
    @"hingeStatus": self.hingeStatus ?: @"unknown",
    @"occlusions": occlusions, @"divisions": divisions
  };
  if (![layout isEqual:self.lastLayout]) {
    self.lastLayout = layout;
    self.sink(layout);
  }
}

- (void)updateConstraints {
  // UIKit tracks reserved regions and traits read in this method. A fold or
  // camera change can invalidate constraints even when the bounds stay fixed.
  [self publishLayout];
  [super updateConstraints];
}

- (void)layoutSubviews {
  [super layoutSubviews];
  [self publishLayout];
}
@end
