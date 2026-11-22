#import "DuoUiPlugin.h"
#import "DuoLayoutProbe.h"

@interface DuoUiPlugin () <FlutterStreamHandler>
@property(nonatomic, weak) NSObject<FlutterPluginRegistrar> *registrar;
@property(nonatomic, strong) DuoLayoutProbe *probe;
@end

@implementation DuoUiPlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  DuoUiPlugin *plugin = [[self alloc] init];
  plugin.registrar = registrar;
  FlutterEventChannel *channel = [FlutterEventChannel eventChannelWithName:@"duo_ui/layout"
                                                           binaryMessenger:registrar.messenger];
  [channel setStreamHandler:plugin];
  [registrar publish:plugin];
}

- (FlutterError *)onListenWithArguments:(id)arguments eventSink:(FlutterEventSink)sink {
  [self removeProbe];
  UIView *host = self.registrar.viewController.view;
  if (!host) {
    return [FlutterError errorWithCode:@"no_view" message:@"Flutter has no hosting iOS view." details:nil];
  }
  DuoLayoutProbe *probe = [[DuoLayoutProbe alloc] initWithFrame:host.bounds];
  probe.userInteractionEnabled = NO;
  probe.accessibilityElementsHidden = YES;
  probe.opaque = NO;
  probe.backgroundColor = UIColor.clearColor;
  probe.translatesAutoresizingMaskIntoConstraints = NO;
  [host addSubview:probe];
  [NSLayoutConstraint activateConstraints:@[
    [probe.topAnchor constraintEqualToAnchor:host.topAnchor],
    [probe.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    [probe.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
    [probe.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
  ]];
  self.probe = probe;
  probe.sink = sink;
  [probe setNeedsUpdateConstraints];
  [probe publishLayout];
  return nil;
}

- (void)removeProbe {
  self.probe.sink = nil;
  [self.probe removeFromSuperview];
  self.probe = nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
  [self removeProbe];
  return nil;
}

- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  [self removeProbe];
}
@end
