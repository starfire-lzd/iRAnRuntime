// SPDX-License-Identifier: GPL-3.0-or-later
#import <CarPlay/CarPlay.h>

@protocol IOSVehiclePresentation
- (void)refresh;
- (void)label:(NSString *)text frame:(CGRect)frame size:(CGFloat)size bold:(BOOL)bold inView:(UIView *)view;
@end

// The map template and its navigation provider share the same preview.
@interface IOSVehicleNavigation : NSObject
@property(nonatomic,weak) CPMapTemplate *map;
@property(nonatomic,weak) id<IOSVehiclePresentation> presenter;
- (void)setHostTripPreviews:(NSArray<CPTrip *> *)trips textConfiguration:(CPTripPreviewTextConfiguration *)text
    previewOnlyRouteChoices:(BOOL)routes selectedIndex:(NSUInteger)index;
- (void)hostUpdateTravelEstimates:(CPTravelEstimates *)estimates forTripIdentifier:(NSUUID *)identifier;
- (void)drawInView:(UIView *)view guidanceColor:(UIColor *)color;
@end
