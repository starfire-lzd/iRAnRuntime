// SPDX-License-Identifier: GPL-3.0-or-later
// In-process endpoint for CPTemplateProviding and CPBaseTemplateProviding.
// Method and reply types follow the local CarPlay protocol metadata. The
// client owns templates, control identifiers and callbacks.
#import <CarPlay/CarPlay.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "vehicle-navigation.h"

extern void (*iosruntime_vehicle_log)(const char *, const char *);
@interface CPInterfaceController (VehicleClient)
@property(nonatomic,retain) id connection;
@property(nonatomic,retain) id templateProvider;
@property(nonatomic,copy) NSSet *templateProviderSupportedSelectors;
- (void)templateWillAppearWithIdentifier:(NSUUID *)key animated:(BOOL)animated;
- (void)templateDidAppearWithIdentifier:(NSUUID *)key animated:(BOOL)animated;
- (void)templateWillDisappearWithIdentifier:(NSUUID *)key animated:(BOOL)animated;
- (void)templateDidDisappearWithIdentifier:(NSUUID *)key animated:(BOOL)animated;
- (void)templateIdentifierDidPop:(NSUUID *)key;
- (void)templateIdentifierDidDismiss:(NSUUID *)key;
@end
@interface CPTemplate (VehicleClient)
@property(nonatomic,readonly) NSUUID *identifier;
- (void)handleActionForControlIdentifier:(NSUUID *)identifier;
@end
@interface CPListTemplate (VehicleClient)
- (void)listTemplateWithIdentifier:(NSUUID *)templateID
   didSelectListItemWithIdentifier:(NSUUID *)itemID completionHandler:(void (^)(void))completion;
@end
@interface CPListItem (VehicleClient)
- (NSUUID *)identifier;
@end
@interface CPAlertAction (VehicleClient)
- (NSUUID *)identifier;
@end
@interface CPTemplate (VehicleModal)
- (void)handleAlertActionForIdentifier:(NSUUID *)identifier;
@end
@protocol IOSVehicleActions
@property(nonatomic,readonly) NSArray<CPAlertAction *> *actions;
@end
@interface CPMapTemplate (VehicleClient)
- (void)clientNavigationAlertWillAppear:(CPNavigationAlert *)alert;
- (void)clientNavigationAlertDidAppear:(CPNavigationAlert *)alert;
- (void)clientNavigationAlertWillDisappear:(CPNavigationAlert *)alert context:(NSUInteger)context;
- (void)clientNavigationAlertDidDisappear:(CPNavigationAlert *)alert context:(NSUInteger)context;
- (void)clientPanViewDidAppear;
- (void)clientPanViewWillDisappear;
- (void)clientPanViewDidDisappear;
@end
@interface CPSearchTemplate (VehicleClient)
- (void)searchTemplateWithIdentifier:(NSUUID *)key updateSearchResultsForSearchText:(NSString *)query
                   completionResults:(void (^)(NSArray *))completion;
- (void)searchTemplateWithIdentifier:(NSUUID *)key selectedResultWithIdentifier:(NSUUID *)item
                   completionHandler:(void (^)(void))completion;
- (void)searchTemplateSearchButtonPressedWithIdentifier:(NSUUID *)key;
@end
@protocol IOSVehicleControl
@property(nonatomic,readonly) NSUUID *identifier;
@property(nonatomic,readonly) UIImage *image;
@property(nonatomic,readonly,getter=isEnabled) BOOL enabled;
@end

@interface IOSVehicleButton : UIButton
@property(nonatomic,retain) NSUUID *controlIdentifier;
@property(nonatomic,retain) id controlItem;
@end
@implementation IOSVehicleButton
- (void)dealloc { [_controlIdentifier release]; [_controlItem release]; [super dealloc]; }
@end

@interface IOSVehicleControls : UIView
@property(nonatomic) BOOL mapVisible;
@end
@implementation IOSVehicleControls
// Unoccupied space is the application's interactive map.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  UIView *hit=[super hitTest:point withEvent:event];
  return hit==self && self.mapVisible ? nil : hit;
}
@end

@class IOSVehicleTemplates;

@interface IOSVehicleTemplates : NSObject <UITextFieldDelegate,IOSVehiclePresentation>
@property(nonatomic,weak) CPInterfaceController *controller;
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic,retain) NSMutableArray<CPTemplate *> *stack;
@property(nonatomic,retain) IOSVehicleControls *controls;
@property(nonatomic) BOOL updatePending;
@property(nonatomic) BOOL multiStop;
@property(nonatomic) BOOL autoHidesBar;
@property(nonatomic) BOOL hidesButtons;
@property(nonatomic) BOOL panVisible;
@property(nonatomic) NSInteger estimateStyle;
@property(nonatomic,retain) UIColor *guidanceColor;
@property(nonatomic,retain) CPBarButton *backButton;
@property(nonatomic,weak) UIScrollView *rows;
@property(nonatomic,weak) UITextField *searchField;
@property(nonatomic,copy) NSArray *results;
@property(nonatomic,copy) NSString *query;
@property(nonatomic,retain) CPNavigationAlert *alert;
@property(nonatomic,retain) CPTemplate *modal;
@property(nonatomic,retain) NSTimer *alertTimer;
@property(nonatomic,weak) CPMapTemplate *map;
@property(nonatomic,retain) IOSVehicleNavigation *navigation;
- (void)refresh;
@end

static IOSVehicleTemplates *gVehicleTemplatesHost = nil;
static void IOSProbeListTemplate(void);
@implementation IOSVehicleTemplates
- (instancetype)init {
  if ((self=[super init])) _stack=[NSMutableArray new];
  return self;
}
- (void)dealloc {
  [_controls removeFromSuperview]; [_controls release];
  [_navigation release];
  [_stack release]; [_guidanceColor release]; [_backButton release];
  [_results release]; [_query release];
  [_alert release]; [_modal release]; [_alertTimer invalidate]; [_alertTimer release];
  [super dealloc];
}
- (id)synchronousRemoteObjectProxyWithErrorHandler:(void (^)(NSError *))handler { return self; }
- (void)invalidate {
  [self.alertTimer invalidate];
  self.alertTimer=nil;
  self.alert=nil;
  self.modal=nil;
  self.navigation=nil;
  self.map=nil;
  [self.controls removeFromSuperview];
  self.controls=nil;
  self.controller=nil;
  [self.stack removeAllObjects];
}
- (void)getTemplatesWithReply:(void (^)(NSArray *))reply {
  reply([self.stack valueForKey:@"identifier"]);
}
- (void)getTopTemplateWithReply:(void (^)(NSUUID *))reply { reply(self.stack.lastObject.identifier); }
- (void)getPresentedTemplateWithReply:(void (^)(NSUUID *))reply { reply(self.modal.identifier); }
- (void)containsTemplate:(CPTemplate *)item reply:(void (^)(BOOL))reply {
  reply([self.stack containsObject:item]);
}
- (void)pressed:(IOSVehicleButton *)button {
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("action",object_getClassName(self.stack.lastObject));
  [self.stack.lastObject handleActionForControlIdentifier:button.controlIdentifier];
}
- (void)dismissAlert:(CPNavigationAlertDismissalContext)reason {
  if (!self.alert) return;
  CPNavigationAlert *alert=[[self.alert retain] autorelease];
  [self.alertTimer invalidate];
  self.alertTimer=nil;
  [self.map clientNavigationAlertWillDisappear:alert context:reason];
  self.alert=nil;
  [self refresh];
  [self.map clientNavigationAlertDidDisappear:alert context:reason];
}
- (void)alertExpired:(NSTimer *)timer {
  if (timer==self.alertTimer) [self dismissAlert:CPNavigationAlertDismissalContextTimeout];
}
- (void)alertPressed:(IOSVehicleButton *)button {
  [self.map handleActionForControlIdentifier:button.controlIdentifier];
  [self dismissAlert:CPNavigationAlertDismissalContextUserDismissed];
}
- (void)present:(CPTemplate *)item animated:(BOOL)animated reply:(void (^)(void))reply {
  self.modal=item;
  dispatch_async(dispatch_get_main_queue(),^{
    if (self.modal==item) {
      [self.controller templateWillAppearWithIdentifier:item.identifier animated:animated];
      [self drawControls];
      [self.controller templateDidAppearWithIdentifier:item.identifier animated:animated];
    }
    if (reply) reply();
  });
}
- (void)presentAlertTemplate:(CPAlertTemplate *)item withProxyDelegate:(id)delegate
          animated:(NSNumber *)animated reply:(void (^)(void))reply {
  [self present:item animated:animated.boolValue reply:reply];
}
- (void)presentActionSheetTemplate:(CPActionSheetTemplate *)item withProxyDelegate:(id)delegate
          animated:(NSNumber *)animated reply:(void (^)(void))reply {
  [self present:item animated:animated.boolValue reply:reply];
}
- (void)dismissTemplateAnimated:(NSNumber *)animated reply:(void (^)(void))reply {
  CPTemplate *item=self.modal;
  if (item) {
    NSUUID *key=[[item.identifier retain] autorelease];
    [self.controller templateWillDisappearWithIdentifier:key animated:animated.boolValue];
    self.modal=nil;
    [self refresh];
    [self.controller templateDidDisappearWithIdentifier:key animated:animated.boolValue];
    [self.controller templateIdentifierDidDismiss:key];
  }
  if (reply) reply();
}
- (void)modalPressed:(IOSVehicleButton *)sender {
  CPTemplate *item=[[self.modal retain] autorelease];
  [item handleAlertActionForIdentifier:sender.controlIdentifier];
  if (self.modal==item) [self dismissTemplateAnimated:@YES reply:nil];
}
- (void)updateNavigationAlert:(CPNavigationAlert *)alert {
  [self.alertTimer invalidate];
  self.alertTimer=nil;
  self.alert=alert;
  if (alert.duration>0)
    self.alertTimer=[NSTimer scheduledTimerWithTimeInterval:alert.duration target:self
                      selector:@selector(alertExpired:) userInfo:nil repeats:NO];
  [self refresh];
}
- (void)showNavigationAlert:(CPNavigationAlert *)alert animated:(BOOL)animated {
  [self dismissAlert:CPNavigationAlertDismissalContextSystemDismissed];
  [self.map clientNavigationAlertWillAppear:alert];
  [self updateNavigationAlert:alert];
  [self.map clientNavigationAlertDidAppear:alert];
}
- (void)dismissNavigationAlertAnimated:(BOOL)animated completion:(void (^)(BOOL))reply {
  BOOL visible=self.alert!=nil;
  [self dismissAlert:CPNavigationAlertDismissalContextSystemDismissed];
  if (reply) reply(visible);
}
- (void)back {
  [self.searchField resignFirstResponder];
  [self.controller popTemplateAnimated:YES completion:nil];
}
- (void)selectedRow:(IOSVehicleButton *)sender {
  CPListTemplate *list=(CPListTemplate *)self.stack.lastObject;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("select",object_getClassName(list));
  sender.enabled=NO;
  if ([list isKindOfClass:NSClassFromString(@"CPSearchTemplate")]) {
    [self.searchField resignFirstResponder];
    [(CPSearchTemplate *)list searchTemplateWithIdentifier:list.identifier
        selectedResultWithIdentifier:sender.controlIdentifier completionHandler:^{ sender.enabled=YES; }];
    return;
  }
  id item=sender.controlItem;
  SEL handlerSelector=NSSelectorFromString(@"handler");
  if (item && [item respondsToSelector:handlerSelector]) {
    id handler=((id (*)(id,SEL))objc_msgSend)(item,handlerSelector);
    if (handler) {
      void (^block)(id,dispatch_block_t)=handler;
      sender.enabled=NO;
      block(item, ^{ sender.enabled=YES; });
      return;
    }
  }
  [list listTemplateWithIdentifier:list.identifier didSelectListItemWithIdentifier:sender.controlIdentifier
       completionHandler:^{ sender.enabled=YES; }];
}
- (void)label:(NSString *)text frame:(CGRect)frame size:(CGFloat)size bold:(BOOL)bold inView:(UIView *)view {
  if (!text.length) return;
  UILabel *label=[[UILabel alloc] initWithFrame:frame];
  label.text=text;
  label.font=bold?[UIFont boldSystemFontOfSize:size]:[UIFont systemFontOfSize:size];
  label.textColor=[UIColor colorWithWhite:bold?1.0:0.72 alpha:1];
  label.textAlignment=view==self.controls?NSTextAlignmentCenter:NSTextAlignmentLeft;
  label.userInteractionEnabled=NO;
  [view addSubview:label];
  [label release];
}
- (void)listRows:(CPListTemplate *)list {
  CGSize size=self.controls.bounds.size;
  self.controls.backgroundColor=[UIColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1];
  [self label:list.title frame:CGRectMake(145,8,size.width-290,46) size:21 bold:YES inView:self.controls];
  UIScrollView *rows=[[UIScrollView alloc] initWithFrame:CGRectMake(12,62,size.width-24,size.height-68)];
  CGFloat width=rows.bounds.size.width;
  CGFloat y=0;
  NSArray *sections=list?list.sections:@[self.results ?: @[]];
  for (CPListSection *section in sections) {
    if (list && section.header.length) {
      [self label:section.header frame:CGRectMake(12,y,width-24,32) size:15 bold:NO inView:rows];
      y+=33;
    }
    for (id entry in (list?section.items:(NSArray *)section)) {
      CPListItem *item=entry;
      if (![item respondsToSelector:@selector(identifier)]) continue;
      NSString *detail=[item respondsToSelector:@selector(detailText)]?item.detailText:nil;
      UIImage *image=[item respondsToSelector:@selector(image)]?item.image:nil;
      IOSVehicleButton *row=[[IOSVehicleButton alloc] initWithFrame:CGRectMake(0,y,width,56)];
      row.controlIdentifier=item.identifier;
      row.controlItem=item;
      row.enabled=item.enabled;
      row.alpha=item.enabled?1:0.55;
      row.backgroundColor=[UIColor colorWithWhite:0.17 alpha:1];
      row.layer.cornerRadius=9;
      row.layer.masksToBounds=YES;
      CGFloat x=16;
      if (image) {
        UIImageView *icon=[[UIImageView alloc] initWithImage:image];
        icon.frame=CGRectMake(x,12,32,32);
        icon.contentMode=UIViewContentModeScaleAspectFit;
        icon.userInteractionEnabled=NO;
        [row addSubview:icon];
        [icon release];
        x+=46;
      }
      [self label:item.text frame:CGRectMake(x,detail.length?4:0,width-x-36,detail.length?26:56)
          size:18 bold:YES inView:row];
      [self label:detail frame:CGRectMake(x,30,width-x-36,20) size:14 bold:NO inView:row];
      if ([item respondsToSelector:@selector(accessoryType)] && item.accessoryType==CPListItemAccessoryTypeDisclosureIndicator)
        [self label:@"›" frame:CGRectMake(width-28,0,24,56) size:26 bold:NO inView:row];
      [row addTarget:self action:@selector(selectedRow:) forControlEvents:UIControlEventTouchUpInside];
      [rows addSubview:row];
      [row release];
      y+=61;
    }
  }
  rows.contentSize=CGSizeMake(width,y);
  [self.rows removeFromSuperview];
  self.rows=rows;
  [self.controls addSubview:rows];
  [rows release];
  if (list && !list.itemCount) {
    [self label:list.emptyViewTitleVariants.firstObject frame:CGRectMake(24,size.height/2-25,size.width-48,30)
         size:19 bold:YES inView:self.controls];
    [self label:list.emptyViewSubtitleVariants.firstObject frame:CGRectMake(24,size.height/2+8,size.width-48,30)
         size:15 bold:NO inView:self.controls];
  }
  if (iosruntime_vehicle_log) {
    NSString *stats=[NSString stringWithFormat:@"sections=%lu items=%lu",(unsigned long)sections.count,
                      (unsigned long)(list?list.itemCount:self.results.count)];
    iosruntime_vehicle_log(list?"list":"search results",stats.UTF8String);
  }
}
- (void)modalCard {
  BOOL sheet=[self.modal isKindOfClass:NSClassFromString(@"CPActionSheetTemplate")];
  NSString *title=sheet ? [(CPActionSheetTemplate *)self.modal title] :
                          [(CPAlertTemplate *)self.modal titleVariants].firstObject;
  NSString *message=sheet?[(CPActionSheetTemplate *)self.modal message]:nil;
  NSArray *actions=[(id<IOSVehicleActions>)self.modal actions];
  UIView *backdrop=[[UIView alloc] initWithFrame:self.controls.bounds];
  backdrop.backgroundColor=[UIColor colorWithWhite:0 alpha:0.68];
  CGFloat width=MIN(430,backdrop.bounds.size.width-24);
  CGFloat height=MIN(backdrop.bounds.size.height-16,64+actions.count*52+(message.length?26:0));
  UIView *card=[[UIView alloc] initWithFrame:CGRectMake((backdrop.bounds.size.width-width)/2,
      (backdrop.bounds.size.height-height)/2,width,height)];
  card.backgroundColor=[UIColor colorWithWhite:0.12 alpha:1];
  card.layer.cornerRadius=16;
  card.layer.masksToBounds=YES;
  [self label:title frame:CGRectMake(18,10,width-36,34) size:20 bold:YES inView:card];
  [self label:message frame:CGRectMake(18,44,width-36,24) size:15 bold:NO inView:card];
  CGFloat y=message.length?78:52;
  CGFloat step=(height-8-y)/MAX(1,actions.count);
  for (CPAlertAction *action in actions) {
    IOSVehicleButton *button=[[IOSVehicleButton alloc] initWithFrame:CGRectMake(10,y,width-20,step-5)];
    button.controlIdentifier=action.identifier;
    button.backgroundColor=[UIColor colorWithWhite:0.25 alpha:1];
    button.layer.cornerRadius=9;
    [button setTitle:action.title forState:UIControlStateNormal];
    [button setTitleColor:action.style==CPAlertActionStyleDestructive?UIColor.redColor:UIColor.whiteColor
                 forState:UIControlStateNormal];
    [button addTarget:self action:@selector(modalPressed:) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:button];
    [button release];
    y+=step;
  }
  [backdrop addSubview:card];
  [self.controls addSubview:backdrop];
  [card release];
  [backdrop release];
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("alert",object_getClassName(self.modal));
}
- (void)alertCard {
  CPNavigationAlert *alert=self.alert;
  CGFloat width=self.controls.bounds.size.width-92;
  UIView *card=[[UIView alloc] initWithFrame:CGRectMake(12,self.controls.bounds.size.height-105,width,93)];
  card.backgroundColor=[UIColor colorWithWhite:0.09 alpha:0.96];
  card.layer.cornerRadius=14;
  card.layer.masksToBounds=YES;
  NSArray *actions=[(id<IOSVehicleActions>)alert actions];
  CGFloat textWidth=width-128;
  [self label:alert.titleVariants.firstObject frame:CGRectMake(16,10,textWidth,34) size:19 bold:YES inView:card];
  [self label:alert.subtitleVariants.firstObject frame:CGRectMake(16,44,textWidth,33) size:16 bold:NO inView:card];
  CGFloat h=82/MAX(1,actions.count), y=6;
  for (CPAlertAction *action in actions) {
    IOSVehicleButton *button=[[IOSVehicleButton alloc] initWithFrame:CGRectMake(width-102,y,96,h-3)];
    button.controlIdentifier=action.identifier;
    button.backgroundColor=[UIColor colorWithRed:0.1 green:0.38 blue:0.8 alpha:1];
    button.layer.cornerRadius=9;
    [button setTitle:action.title forState:UIControlStateNormal];
    [button addTarget:self action:@selector(alertPressed:) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:button];
    [button release];
    y+=h;
  }
  [self.controls addSubview:card];
  [card release];
}
- (void)queryChanged:(UITextField *)field {
  CPSearchTemplate *search=(CPSearchTemplate *)self.stack.lastObject;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("search delegate",object_getClassName(search.delegate));
  NSString *query=[[field.text ?: @"" copy] autorelease];
  self.query=query;
  [search searchTemplateWithIdentifier:search.identifier updateSearchResultsForSearchText:query
       completionResults:^(NSArray *items) {
    dispatch_async(dispatch_get_main_queue(),^{
      if (self.stack.lastObject!=search || ![self.query isEqual:query]) return;
      self.results=items;
      [self listRows:nil];
    });
  }];
}
- (BOOL)textFieldShouldReturn:(UITextField *)field {
  CPSearchTemplate *search=(CPSearchTemplate *)self.stack.lastObject;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("search submit",object_getClassName(search.delegate));
  [field resignFirstResponder];
  [search searchTemplateSearchButtonPressedWithIdentifier:search.identifier];
  return NO;
}
- (void)searchBox {
  UITextField *field=[[UITextField alloc] initWithFrame:CGRectMake(68,10,self.controls.bounds.size.width-80,43)];
  field.textColor=UIColor.whiteColor;
  field.backgroundColor=[UIColor colorWithWhite:0.22 alpha:1];
  field.layer.cornerRadius=10;
  field.layer.masksToBounds=YES;
  field.font=[UIFont systemFontOfSize:19];
  field.text=self.query;
  field.placeholder=@"搜索";
  field.returnKeyType=UIReturnKeySearch;
  field.delegate=self;
  [field addTarget:self action:@selector(queryChanged:) forControlEvents:UIControlEventEditingChanged];
  self.searchField=field;
  [self.controls addSubview:field];
  [field release];
}
- (void)addControl:(id<IOSVehicleControl>)item title:(NSString *)title frame:(CGRect)frame {
  IOSVehicleButton *button=[[IOSVehicleButton alloc] initWithFrame:frame];
  button.controlIdentifier=item.identifier;
  button.enabled=item.enabled;
  button.backgroundColor=[(id)item isKindOfClass:NSClassFromString(@"CPMapButton")] && item.image ?
      UIColor.clearColor : [UIColor colorWithWhite:0.11 alpha:0.88];
  button.layer.cornerRadius=10;
  button.layer.masksToBounds=YES;
  button.tintColor=UIColor.whiteColor;
  if (item.image) {
    [button setImage:item.image forState:UIControlStateNormal];
    button.imageView.contentMode=UIViewContentModeScaleAspectFit;
  } else if (title.length) {
    button.titleLabel.font=[UIFont boldSystemFontOfSize:16];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:button.tintColor forState:UIControlStateNormal];
  }
  [button addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
  [self.controls addSubview:button];
  [button release];
}
- (void)bar:(NSArray<CPBarButton *> *)buttons trailing:(BOOL)trailing {
  CGFloat x=trailing?self.controls.bounds.size.width-12:(self.stack.count>1?65:12);
  for (CPBarButton *button in (trailing ? buttons.reverseObjectEnumerator : (id)buttons)) {
    CGFloat width=button.image ? 46 : MAX(54,MIN(130,button.title.length*18+20));
    if (trailing) x-=width;
    [self addControl:(id)button title:button.title frame:CGRectMake(x,10,width,43)];
    x+=trailing?-7:width+7;
  }
}
- (void)drawControls {
  UIWindow *window=self.window;
  if (!window || !self.controller) return;
  [self.controls removeFromSuperview];
  self.controls=[[[IOSVehicleControls alloc] initWithFrame:window.bounds] autorelease];
  self.controls.backgroundColor=UIColor.clearColor;
  CPTemplate *item=self.stack.lastObject;
  BOOL search=[item isKindOfClass:NSClassFromString(@"CPSearchTemplate")];
  BOOL hasBars=[item isKindOfClass:NSClassFromString(@"CPListTemplate")] ||
               [item isKindOfClass:NSClassFromString(@"CPMapTemplate")];
  self.controls.mapVisible=[item isKindOfClass:NSClassFromString(@"CPMapTemplate")];
  if (search) {
    [self listRows:nil];
    [self searchBox];
  }
  if ([item isKindOfClass:NSClassFromString(@"CPListTemplate")]) [self listRows:(CPListTemplate *)item];
  if (self.stack.count>1) {
    UIButton *back=[[UIButton alloc] initWithFrame:CGRectMake(12,10,46,43)];
    back.backgroundColor=[UIColor colorWithWhite:0.23 alpha:1];
    back.layer.cornerRadius=10;
    back.layer.masksToBounds=YES;
    back.titleLabel.font=[UIFont boldSystemFontOfSize:29];
    [back setTitle:@"‹" forState:UIControlStateNormal];
    [back setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [back addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [self.controls addSubview:back];
    [back release];
  }
  if (hasBars) {
    [self bar:[(CPMapTemplate *)item leadingNavigationBarButtons] trailing:NO];
    [self bar:[(CPMapTemplate *)item trailingNavigationBarButtons] trailing:YES];
  }
  if ([item respondsToSelector:@selector(mapButtons)]) {
    CGFloat y=65;
    for (CPMapButton *button in [(CPMapTemplate *)item mapButtons]) {
      if (button.hidden) continue;
      [self addControl:(id)button title:nil frame:CGRectMake(window.bounds.size.width-58,y,46,46)];
      y+=53;
    }
  }
  if (self.controls.mapVisible && !self.panVisible) {
    if (self.alert) [self alertCard];
    else [self.navigation drawInView:self.controls guidanceColor:self.guidanceColor];
  }
  if (self.modal) [self modalCard];
  [window addSubview:self.controls];
  if (search && !self.modal) [self.searchField becomeFirstResponder];
  if (iosruntime_vehicle_log) {
    NSUInteger buttons=0, leading=0, trailing=0;
    if ([item respondsToSelector:@selector(mapButtons)]) buttons=[(CPMapTemplate *)item mapButtons].count;
    if (hasBars) {
      leading=[(CPMapTemplate *)item leadingNavigationBarButtons].count;
      trailing=[(CPMapTemplate *)item trailingNavigationBarButtons].count;
    }
    NSString *description=[NSString stringWithFormat:@"%@ depth=%lu leading=%lu trailing=%lu map=%lu",
       NSStringFromClass(item.class),(unsigned long)self.stack.count,(unsigned long)leading,
       (unsigned long)trailing,(unsigned long)buttons];
    iosruntime_vehicle_log("template",description.UTF8String);
  }
}
- (void)refresh {
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("refresh.enter", _updatePending ? "pending" : "now");
  if (_updatePending) return;
  _updatePending=YES;
  dispatch_async(dispatch_get_main_queue(),^{
    self.updatePending=NO;
    [self drawControls];
  });
}
- (void)push:(CPTemplate *)item animated:(BOOL)animated reply:(void (^)(id))reply {
  // The controller adds the template to its map after the provider call
  // returns. Deliver lifecycle events and the reply on the next main turn.
  CPTemplate *previous=self.stack.lastObject;
  if (self.controller.rootTemplate==item) [self.stack removeAllObjects];
  [self.stack addObject:item];
  dispatch_async(dispatch_get_main_queue(),^{
    CPInterfaceController *controller=self.controller;
    if (!controller) return;
    if (previous) [controller templateWillDisappearWithIdentifier:previous.identifier animated:animated];
    [controller templateWillAppearWithIdentifier:item.identifier animated:animated];
    reply(self);
    [self refresh];
    if (previous) [controller templateDidDisappearWithIdentifier:previous.identifier animated:animated];
    [controller templateDidAppearWithIdentifier:item.identifier animated:animated];
  });
}
- (void)attachMap:(CPMapTemplate *)item {
  if (item==self.map) return;
  self.map=item;
  self.navigation=[[[IOSVehicleNavigation alloc] init] autorelease];
  self.navigation.map=item;
  self.navigation.presenter=self;
}
- (void)setRootTemplate:(CPTemplate *)item animated:(NSNumber *)animated reply:(void (^)(id))reply {
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.enter", object_getClassName(item));
  if ([item isKindOfClass:NSClassFromString(@"CPMapTemplate")]) [self attachMap:(id)item];
  static BOOL listProbeScheduled=NO;
  if (!listProbeScheduled && getenv("RUNTIME_CARPLAY_TEMPLATE_LIST_PROBE") &&
      [item isKindOfClass:NSClassFromString(@"CPMapTemplate")]) {
    listProbeScheduled=YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(3.0*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
      IOSProbeListTemplate();
    });
  }
  [self.stack removeAllObjects];
  [self.stack addObject:item];
  dispatch_async(dispatch_get_main_queue(),^{
    CPInterfaceController *controller=self.controller;
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.async", controller ? "has-controller" : "no-controller");
    if (!controller) return;
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.step", "will");
    [controller templateWillAppearWithIdentifier:item.identifier animated:animated.boolValue];
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.step", "reply");
    reply(nil);
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.step", "refresh");
    [self refresh];
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.step", "did");
    [controller templateDidAppearWithIdentifier:item.identifier animated:animated.boolValue];
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("setRootTemplate.step", "done");
  });
}
- (void)pushMapTemplate:(CPMapTemplate *)item withProxyDelegate:(id)delegate animated:(NSNumber *)animated
      presentationStyle:(NSUInteger)style reply:(void (^)(id))reply {
  [self attachMap:item];
  [self push:item animated:animated.boolValue reply:reply];
}
- (void)pushListTemplate:(CPListTemplate *)item withProxyDelegate:(id)delegate animated:(NSNumber *)animated
       presentationStyle:(NSUInteger)style reply:(void (^)(id))reply {
  [self push:item animated:animated.boolValue reply:reply];
}
- (void)pushSearchTemplate:(CPSearchTemplate *)item withProxyDelegate:(id)delegate animated:(NSNumber *)animated
         presentationStyle:(NSUInteger)style reply:(void (^)(id))reply {
  self.results=nil;
  self.query=nil;
  [self push:item animated:animated.boolValue reply:reply];
}
- (void)reloadTemplate:(CPListTemplate *)item { [self refresh]; }
- (void)reloadItems:(NSArray *)items { [self refresh]; }
- (void)popToIndex:(NSUInteger)index animated:(BOOL)animated reply:(void (^)(BOOL))reply {
  if (index>=self.stack.count || index+1==self.stack.count) { reply(NO); return; }
  NSRange range=NSMakeRange(index+1,self.stack.count-index-1);
  NSArray *removed=[self.stack subarrayWithRange:range];
  [self.stack removeObjectsInRange:range];
  CPTemplate *top=self.stack.lastObject, *old=removed.lastObject;
  dispatch_async(dispatch_get_main_queue(),^{
    CPInterfaceController *controller=self.controller;
    if (!controller) return;
    [controller templateWillDisappearWithIdentifier:old.identifier animated:animated];
    [controller templateWillAppearWithIdentifier:top.identifier animated:animated];
    [self refresh];
    [controller templateDidDisappearWithIdentifier:old.identifier animated:animated];
    for (CPTemplate *item in removed.reverseObjectEnumerator)
      [controller templateIdentifierDidPop:item.identifier];
    [controller templateDidAppearWithIdentifier:top.identifier animated:animated];
    reply(YES);
  });
}
- (void)popTemplateAnimated:(NSNumber *)animated reply:(void (^)(BOOL))reply {
  [self popToIndex:self.stack.count-2 animated:animated.boolValue reply:reply];
}
- (void)popToRootTemplateAnimated:(NSNumber *)animated reply:(void (^)(BOOL))reply {
  [self popToIndex:0 animated:animated.boolValue reply:reply];
}
- (void)popToTemplate:(CPTemplate *)item animated:(NSNumber *)animated reply:(void (^)(BOOL))reply {
  [self popToIndex:[self.stack indexOfObject:item] animated:animated.boolValue reply:reply];
}
- (void)requestBannerProviderWithReply:(void (^)(id))reply { reply(nil); }
- (void)requestNavigationProviderForMapTemplate:(CPMapTemplate *)item withReply:(void (^)(id))reply {
  [self attachMap:item];
  reply(self.navigation);
}
- (void)setHostTripPreviews:(NSArray *)trips textConfiguration:(CPTripPreviewTextConfiguration *)text
    previewOnlyRouteChoices:(BOOL)routes selectedIndex:(NSUInteger)index {
  [self.navigation setHostTripPreviews:trips textConfiguration:text previewOnlyRouteChoices:routes selectedIndex:index];
}
- (void)hostUpdateTravelEstimates:(CPTravelEstimates *)estimates forTripIdentifier:(NSUUID *)identifier {
  [self.navigation hostUpdateTravelEstimates:estimates forTripIdentifier:identifier];
}
- (void)setLeadingNavigationBarButtons:(NSArray *)buttons { [self refresh]; }
- (void)setTrailingNavigationBarButtons:(NSArray *)buttons { [self refresh]; }
- (void)hostSetMapButtons:(NSArray *)buttons { [self refresh]; }
- (void)hostSetSupportsMultiStopRouting:(BOOL)flag { self.multiStop=flag; }
- (void)setHostAutoHidesNavigationBar:(BOOL)flag { self.autoHidesBar=flag; [self refresh]; }
- (void)setHostHidesButtonsWithNavigationBar:(BOOL)flag { self.hidesButtons=flag; [self refresh]; }
- (void)setHostGuidanceBackgroundColor:(UIColor *)color { self.guidanceColor=color; [self refresh]; }
- (void)setHostTripEstimateStyle:(NSInteger)style { self.estimateStyle=style; }
- (void)setHostBackButton:(CPBarButton *)button { self.backButton=button; [self refresh]; }
- (void)hostPanInterfaceVisible:(void (^)(BOOL))reply { reply(self.panVisible); }
- (void)hostSetPanInterfaceVisible:(BOOL)visible animated:(BOOL)animated {
  if (self.panVisible==visible) return;
  if (!visible) [self.map clientPanViewWillDisappear];
  self.panVisible=visible;
  [self refresh];
  if (visible) [self.map clientPanViewDidAppear];
  else [self.map clientPanViewDidDisappear];
}
- (void)setControl:(NSUUID *)key enabled:(BOOL)value { [self refresh]; }
- (void)setMapButton:(NSUUID *)key hidden:(BOOL)value { [self refresh]; }
- (void)hostSetMapButton:(NSUUID *)key imageSet:(id)images { [self refresh]; }
- (void)setBarButton:(NSUUID *)key image:(UIImage *)image { [self refresh]; }
- (void)setBarButton:(NSUUID *)key title:(NSString *)title { [self refresh]; }
@end


static void IOSProbeListTemplate(void) {
  CPListItem *a=[[CPListItem alloc] initWithText:@"测试地点 A" detailText:@"CarPlay 列表行" image:nil
      accessoryImage:nil accessoryType:CPListItemAccessoryTypeDisclosureIndicator];
  void (^onA)(id,dispatch_block_t)=^(id selected,dispatch_block_t done){
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("probe.select", "itemA");
    if (done) done();
  };
  ((void (*)(id,SEL,id))objc_msgSend)(a,NSSelectorFromString(@"setHandler:"),onA);
  CPListItem *b=[[CPListItem alloc] initWithText:@"测试地点 B" detailText:@"第二行" image:nil
      accessoryImage:nil accessoryType:CPListItemAccessoryTypeDisclosureIndicator];
  void (^onB)(id,dispatch_block_t)=^(id selected,dispatch_block_t done){
    if (iosruntime_vehicle_log) iosruntime_vehicle_log("probe.select", "itemB");
    if (done) done();
  };
  ((void (*)(id,SEL,id))objc_msgSend)(b,NSSelectorFromString(@"setHandler:"),onB);
  CPListSection *section=[[CPListSection alloc] initWithItems:@[a,b]];
  CPListTemplate *list=[[CPListTemplate alloc] initWithTitle:@"测试列表" sections:@[section]];
  if (iosruntime_vehicle_log)
    iosruntime_vehicle_log("probe.list", [NSString stringWithFormat:@"sections=%lu items=%lu",
        (unsigned long)list.sections.count,(unsigned long)list.itemCount].UTF8String);
  [gVehicleTemplatesHost pushListTemplate:list withProxyDelegate:nil animated:@NO presentationStyle:0 reply:^(id error){}];
  [a release]; [b release]; [section release]; [list release];
}


void iosruntime_templates_refresh(void) { [gVehicleTemplatesHost refresh]; }
void iosruntime_connect_templates(CPInterfaceController *controller, UIWindow *window) {
  if (!controller || controller.templateProvider) return;
  IOSVehicleTemplates *host=[[IOSVehicleTemplates alloc] init];
  gVehicleTemplatesHost = [host retain];
  host.controller=controller;
  host.window=window;
  controller.connection=host;
  controller.templateProvider=host;
  controller.templateProviderSupportedSelectors=[NSSet setWithObjects:
     @"setRootTemplate:animated:reply:",
     @"pushMapTemplate:withProxyDelegate:animated:presentationStyle:reply:",
     @"pushListTemplate:withProxyDelegate:animated:presentationStyle:reply:",
     @"pushSearchTemplate:withProxyDelegate:animated:presentationStyle:reply:",
     @"presentAlertTemplate:withProxyDelegate:animated:reply:",
     @"presentActionSheetTemplate:withProxyDelegate:animated:reply:",
     @"requestNavigationProviderForMapTemplate:withReply:",nil];
  [host release];
}
