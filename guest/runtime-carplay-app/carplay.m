// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// CarPlay 24B156 CPInterfaceController scene/endpoint method signatures.
@interface NSObject (RuntimeCarPlayHost)
- (UIWindow *)carWindow;
- (void *)_endpoint;
@end
extern void RuntimeWindowLog(const char *);
extern void iosruntime_connect_templates(id controller,UIWindow *window);
static void recordTemplate(const char *event,const char *value) {
  NSString *line=[NSString stringWithFormat:@"AM1 CarPlay %s %s",event,value];
  RuntimeWindowLog(line.UTF8String);
}
void (*iosruntime_vehicle_log)(const char *,const char *)=recordTemplate;
@interface RuntimeCarPlayHostBinding : NSObject
@property(nonatomic,weak) id scene;
@end
@implementation RuntimeCarPlayHostBinding
@end
static char sceneKey;
__attribute__((visibility("default")))
int RuntimeInstallCarPlayHost(void) {
  static BOOL installed;
  if(installed)return 0;
  Class cls=NSClassFromString(@"CPInterfaceController");
  SEL sceneSelector=NSSelectorFromString(@"_sceneConnect:");
  SEL endpointSelector=NSSelectorFromString(@"_connectToListenerEndpoint:");
  Method sceneMethod=class_getInstanceMethod(cls,sceneSelector);
  Method endpointMethod=class_getInstanceMethod(cls,endpointSelector);
  if(!sceneMethod || !endpointMethod)return 1;
  IMP connectScene=method_getImplementation(sceneMethod);
  IMP connectEndpoint=method_getImplementation(endpointMethod);
  method_setImplementation(sceneMethod,imp_implementationWithBlock(^(id controller,id scene) {
    RuntimeCarPlayHostBinding *binding=[RuntimeCarPlayHostBinding new];
    binding.scene=scene;
    objc_setAssociatedObject(controller,&sceneKey,binding,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id,SEL,id))connectScene)(controller,sceneSelector,scene);
  }));
  method_setImplementation(endpointMethod,imp_implementationWithBlock(^(id controller,id endpoint) {
    if(endpoint && [endpoint _endpoint]) {
      ((void (*)(id,SEL,id))connectEndpoint)(controller,endpointSelector,endpoint);
      return;
    }
    RuntimeCarPlayHostBinding *binding=objc_getAssociatedObject(controller,&sceneKey);
    UIWindow *window=[binding.scene carWindow];
    if(!window) {
      RuntimeWindowLog("AM1 CarPlay template host missing car window");
      return;
    }
    iosruntime_connect_templates(controller,window);
    RuntimeWindowLog("AM1 CarPlay in-process template host connected");
  }));
  installed=YES;
  return 0;
}
