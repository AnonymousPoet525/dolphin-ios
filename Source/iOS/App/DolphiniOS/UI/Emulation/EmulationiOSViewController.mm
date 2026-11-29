// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "EmulationiOSViewController.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import <cerrno>
#import <cstring>
#import <memory>

#import "Common/IOFile.h"
#import "Common/Logging/Log.h"

#import "Core/ConfigManager.h"
#import "Core/Config/iOSSettings.h"
#import "Core/Config/MainSettings.h"
#import "Core/Config/WiimoteSettings.h"
#import "Core/HW/GCPad.h"
#import "Core/HW/SI/SI_Device.h"
#import "Core/HW/Wiimote.h"
#import "Core/HW/WiimoteEmu/WiimoteEmu.h"
#import "Core/IOS/USB/Emulated/Skylanders/Skylander.h"
#import "Core/IOS/USB/Emulated/Skylanders/SkylanderFileLoader.h"
#import "Core/IOS/USB/Emulated/Skylanders/SkylanderFigure.h"
#import "Core/State.h"
#import "Core/System.h"

#import "InputCommon/InputConfig.h"

#import "VideoCommon/Present.h"

#import "EmulationCoordinator.h"
#import "FoundationStringUtil.h"
#import "HostNotifications.h"
#import "HostQueue.h"
#import "LocalizationUtil.h"
#import "VirtualMFiControllerManager.h"

typedef NS_ENUM(NSInteger, DOLEmulationVisibleTouchPad) {
  DOLEmulationVisibleTouchPadNone,
  DOLEmulationVisibleTouchPadGameCube,
  DOLEmulationVisibleTouchPadWiimote,
  DOLEmulationVisibleTouchPadSidewaysWiimote,
  DOLEmulationVisibleTouchPadClassic
};

@interface EmulationiOSViewController ()

@end

@implementation EmulationiOSViewController {
  DOLEmulationVisibleTouchPad _visibleTouchPad;
  int _stateSlot;

  // Portal slot -> security-scoped URL of the figure in that slot. The figure keeps its file open
  // (the game writes progress back to it), so access is held until the figure is removed.
  NSMutableDictionary<NSNumber*, NSURL*>* _skylanderScopedURLs;
  // Portal slot -> display name of the figure in that slot.
  NSMutableDictionary<NSNumber*, NSString*>* _skylanderNames;
  // Set on the main queue when emulation ends, so a load still in flight is discarded.
  BOOL _skylanderEmulationEnded;
}

- (void)dealloc {
  if (_skylanderNames.count > 0) {
    // Save and close any figures still on the portal and release their file access.
    [self removeAllSkylanders];
  }
}

- (void)viewDidLoad {
  [super viewDidLoad];

  _skylanderScopedURLs = [[NSMutableDictionary alloc] init];
  _skylanderNames = [[NSMutableDictionary alloc] init];

  for (int i = 0; i < [self.touchPads count]; i++) {
    TCView* padView = self.touchPads[i];

    if (i + 1 == DOLEmulationVisibleTouchPadGameCube) {
      padView.port = 0;
    } else {
      // Wii pads are mapped to touchscreen device 4
      padView.port = 4;
    }
  }

  if (@available(iOS 15.0, *)) {
    // Stupidity - iOS 15 now uses the scrollEdgeAppearance when the UINavigationBar is off screen.
    // https://developer.apple.com/forums/thread/682420
    UINavigationBar* bar = self.navigationController.navigationBar;
    bar.scrollEdgeAppearance = bar.standardAppearance;

    VirtualMFiControllerManager* virtualMfi = [VirtualMFiControllerManager shared];
    if (virtualMfi.shouldConnectController) {
      [virtualMfi connectControllerToView:self.view];
    }
  }

  _stateSlot = Config::GetBase(Config::MAIN_SELECTED_STATE_SLOT);
  
  // On iPadOS 26, the pull down button in the upper left can be blocked by window controls.
  if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
    self.pullDownLeftConstraint.active = false;
    self.pullDownCenterConstraint.active = true;
  }
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];

  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(receiveTitleChangedNotificationiOS) name:DOLHostTitleChangedNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(receiveRequestRenderWindowSizeNotificationiOS) name:DOLHostRequestRenderWindowSizeNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(receiveEmulationEndNotificationiOS) name:DOLEmulationDidEndNotification object:nil];
}

- (void)viewDidDisappear:(BOOL)animated {
  [super viewDidDisappear:animated];

  [[NSNotificationCenter defaultCenter] removeObserver:self name:DOLHostTitleChangedNotification object:nil];
  [[NSNotificationCenter defaultCenter] removeObserver:self name:DOLHostRequestRenderWindowSizeNotification object:nil];
  [[NSNotificationCenter defaultCenter] removeObserver:self name:DOLEmulationDidEndNotification object:nil];
}

- (void)recreateMenu {
  NSMutableArray<UIMenuElement*>* controllerActions = [[NSMutableArray alloc] init];

  NSMutableArray<UIMenuElement*>* visibleControllerActions = [[NSMutableArray alloc] init];

  bool wiimoteTouchPadAttached = [self isWiimoteTouchPadAttached] && Core::System::GetInstance().IsWii();
  bool gamecubeTouchPadAttached = [self isGameCubeTouchPadAttached];

  if (wiimoteTouchPadAttached) {
    UIAction* wiimoteAction = [UIAction actionWithTitle:DOLCoreLocalizedString(@"Wii Remote") image:nil identifier:nil handler:^(UIAction*) {
      [self updateVisibleTouchPadToWii];
      [self recreateMenu];

      [self.navigationController setNavigationBarHidden:true animated:true];
    }];

    if (_visibleTouchPad == DOLEmulationVisibleTouchPadWiimote ||
        _visibleTouchPad == DOLEmulationVisibleTouchPadSidewaysWiimote ||
        _visibleTouchPad == DOLEmulationVisibleTouchPadClassic) {
      wiimoteAction.state = UIMenuElementStateOn;
    } else {
      wiimoteAction.state = UIMenuElementStateOff;
    }

    [visibleControllerActions addObject:wiimoteAction];
  }

  if (gamecubeTouchPadAttached) {
    UIAction* gamecubeAction = [UIAction actionWithTitle:DOLCoreLocalizedString(@"GameCube Controller") image:nil identifier:nil handler:^(UIAction*) {
      [self updateVisibleTouchPadToGameCube];
      [self recreateMenu];

      [self.navigationController setNavigationBarHidden:true animated:true];
    }];

    if (_visibleTouchPad == DOLEmulationVisibleTouchPadGameCube) {
      gamecubeAction.state = UIMenuElementStateOn;
    } else {
      gamecubeAction.state = UIMenuElementStateOff;
    }

    [visibleControllerActions addObject:gamecubeAction];
  }

  if (wiimoteTouchPadAttached || gamecubeTouchPadAttached) {
    UIAction* noneAction = [UIAction actionWithTitle:DOLCoreLocalizedString(@"Hide") image:nil identifier:nil handler:^(UIAction*) {
      [self updateVisibleTouchPadWithType:DOLEmulationVisibleTouchPadNone];
      [self recreateMenu];

      [self.navigationController setNavigationBarHidden:true animated:true];
    }];

    if (_visibleTouchPad == DOLEmulationVisibleTouchPadNone) {
      noneAction.state = UIMenuElementStateOn;
    } else {
      noneAction.state = UIMenuElementStateOff;
    }

    [visibleControllerActions addObject:noneAction];
  }

  UIMenu* visibleControllerMenu = [UIMenu menuWithTitle:@"Touch Controller" image:[UIImage systemImageNamed:@"gamecontroller"] identifier:nil options:0 children:visibleControllerActions];
  [controllerActions addObject:visibleControllerMenu];

  if (wiimoteTouchPadAttached) {
    TCWiiTouchIRMode irMode = (TCWiiTouchIRMode)Config::Get(Config::MAIN_TOUCH_PAD_IR_MODE);

    UIMenu* menu = [UIMenu menuWithTitle:@"Touch IR Pointer" image:[UIImage systemImageNamed:@"hand.point.up.left"] identifier:nil options:0 children:@[
      [UIAction actionWithTitle:@"Disabled" image:nil identifier:nil handler:^(UIAction*) {
        Config::SetBaseOrCurrent(Config::MAIN_TOUCH_PAD_IR_MODE, TCWiiTouchIRModeNone);

        [self updatePointerValuesOnWiiTouchPads];
        [self recreateMenu];

        [self.navigationController setNavigationBarHidden:true animated:true];
      }],
      [UIAction actionWithTitle:@"Follow" image:nil identifier:nil handler:^(UIAction*) {
        Config::SetBaseOrCurrent(Config::MAIN_TOUCH_PAD_IR_MODE, TCWiiTouchIRModeFollow);

        [self updatePointerValuesOnWiiTouchPads];
        [self recreateMenu];

        [self.navigationController setNavigationBarHidden:true animated:true];
      }],
      [UIAction actionWithTitle:@"Drag" image:nil identifier:nil handler:^(UIAction*) {
        Config::SetBaseOrCurrent(Config::MAIN_TOUCH_PAD_IR_MODE, TCWiiTouchIRModeDrag);

        [self updatePointerValuesOnWiiTouchPads];
        [self recreateMenu];

        [self.navigationController setNavigationBarHidden:true animated:true];
      }]
    ]];

    UIAction* selectedAction = (UIAction*)menu.children[(int)irMode];
    selectedAction.state = UIMenuElementStateOn;

    [controllerActions addObject:menu];
  }

  NSMutableArray<UIMenuElement*>* stateSlotActions = [[NSMutableArray alloc] init];

  for (int i = 1; i <= State::NUM_STATES; i++) {
    [stateSlotActions addObject:[UIAction actionWithTitle:[NSString stringWithFormat:@"Slot %d", i] image:nil identifier:nil handler:^(UIAction* action) {
      self->_stateSlot = i;
      Config::SetBase(Config::MAIN_SELECTED_STATE_SLOT, i);

      [self recreateMenu];
    }]];
  }

  UIAction* selectedSlotElement = (UIAction*)[stateSlotActions objectAtIndex:Config::GetBase(Config::MAIN_SELECTED_STATE_SLOT) - 1];
  selectedSlotElement.state = UIMenuElementStateOn;
  
  NSMutableArray<UIMenuElement*>* menuItems = [[NSMutableArray alloc] init];
  [menuItems addObject:[UIMenu menuWithTitle:DOLCoreLocalizedString(@"Controllers") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:controllerActions]];
  [menuItems addObject:[UIMenu menuWithTitle:DOLCoreLocalizedString(@"Save State") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[
    [UIMenu menuWithTitle:DOLCoreLocalizedString(@"Select State Slot") image:nil identifier:nil options:0 children:stateSlotActions],
    [UIAction actionWithTitle:DOLCoreLocalizedString(@"Load State") image:[UIImage systemImageNamed:@"tray.and.arrow.down"] identifier:nil handler:^(UIAction*) {
      DOLHostQueueRunAsync(^{
        State::Load(Core::System::GetInstance(), self->_stateSlot);
      });

      [self.navigationController setNavigationBarHidden:true animated:true];
    }],
    [UIAction actionWithTitle:DOLCoreLocalizedString(@"Save State") image:[UIImage systemImageNamed:@"tray.and.arrow.up"] identifier:nil handler:^(UIAction*) {
      DOLHostQueueRunAsync(^{
        State::Save(Core::System::GetInstance(), self->_stateSlot);
      });

      [self.navigationController setNavigationBarHidden:true animated:true];
    }]
  ]]];
  
  if ([self emulateSkylanderPortal] && Core::System::GetInstance().IsWii()) {
    [menuItems addObject:[UIMenu menuWithTitle:DOLCoreLocalizedString(@"Tools") image:nil identifier:nil options:UIMenuOptionsDisplayInline
                 children:@[
        [UIAction actionWithTitle:DOLCoreLocalizedString(@"Skylanders Portal") image:[UIImage systemImageNamed:@"externalDrive"] identifier:nil handler:^(UIAction*) {
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Skylanders Manager"
                                       message:nil
                                       preferredStyle:UIAlertControllerStyleAlert];
        UIAlertAction* loadAction = [UIAlertAction actionWithTitle:@"Load" style:UIAlertActionStyleDefault
                                                       handler:^(UIAlertAction* action) {
            [self presentSkylanderPicker];
        }];
        UIAlertAction* clearAction = [UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDefault
                                                       handler:^(UIAlertAction* action) {
            [self presentSkylanderClearMenu];
        }];
        UIAlertAction* clearAllAction = [UIAlertAction actionWithTitle:@"Clear All" style:UIAlertActionStyleDefault
                                                       handler:^(UIAlertAction* action) {
            NSArray<NSString*>* failedNames = [self removeAllSkylanders];
            if (failedNames.count > 0) {
              [self showSkylanderSaveFailureForNames:failedNames];
            }
        }];
        [alert addAction:loadAction];
        [alert addAction:clearAction];
        [alert addAction:clearAllAction];
        [alert addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }]
    ]]];
  }

  self.navigationItem.leftBarButtonItem.menu = [UIMenu menuWithChildren:menuItems];
}

- (void)viewDidLayoutSubviews {
  if (g_presenter) {
    g_presenter->ResizeSurface();
  }

  [[TCDeviceMotion shared] statusBarOrientationChanged];

  [self updatePointerValuesOnWiiTouchPads];
}

- (BOOL)prefersHomeIndicatorAutoHidden {
  return true;
}

- (void)receiveTitleChangedNotificationiOS {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (Core::System::GetInstance().IsWii()) {
      [self updateVisibleTouchPadToWii];
    } else {
      [self updateVisibleTouchPadToGameCube];
    }

    [self recreateMenu];
  });
}

- (void)receiveRequestRenderWindowSizeNotificationiOS {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (Core::System::GetInstance().IsWii()) {
      [self updatePointerValuesOnWiiTouchPads];
    }
  });
}

- (bool)isWiimoteTouchPadAttached {
  if (Config::Get(Config::GetInfoForWiimoteSource(0)) != WiimoteSource::Emulated) {
    // Nothing is plugged in to this port.
    return false;
  }

  const auto wiimote = static_cast<WiimoteEmu::Wiimote*>(Wiimote::GetConfig()->GetController(0));

  if (wiimote->GetDefaultDevice().source != "iOS") {
    // A real controller is mapped to this port.
    return false;
  }

  return true;
}

- (bool)emulateSkylanderPortal {
  return Config::Get(Config::MAIN_EMULATE_SKYLANDER_PORTAL);
}

- (bool)isGameCubeTouchPadAttached {
  if (Config::Get(Config::GetInfoForSIDevice(0)) == SerialInterface::SIDEVICE_NONE) {
    // Nothing is plugged in to this port.
    return false;
  }

  const auto device = Pad::GetConfig()->GetController(0);

  if (device->GetDefaultDevice().source != "iOS") {
    // A real controller is mapped to this port.
    return false;
  }

  return true;
}

- (void)updateVisibleTouchPadToWii {
  if (![self isWiimoteTouchPadAttached]) {
    // Fallback to GameCube in case port 1 is bound to the touchscreen.
    [self updateVisibleTouchPadToGameCube];

    return;
  }

  DOLEmulationVisibleTouchPad targetTouchPad;

  const auto wiimote = static_cast<WiimoteEmu::Wiimote*>(Wiimote::GetConfig()->GetController(0));

  if (wiimote->GetActiveExtensionNumber() == WiimoteEmu::ExtensionNumber::CLASSIC) {
    targetTouchPad = DOLEmulationVisibleTouchPadClassic;
  } else if (wiimote->IsSideways()) {
    targetTouchPad = DOLEmulationVisibleTouchPadSidewaysWiimote;
  } else {
    targetTouchPad = DOLEmulationVisibleTouchPadWiimote;
  }

  [self updateVisibleTouchPadWithType:targetTouchPad];

  [self updatePointerValuesOnWiiTouchPads];
}

- (void)updateVisibleTouchPadToGameCube {
  if (![self isGameCubeTouchPadAttached]) {
    return;
  }

  [self updateVisibleTouchPadWithType:DOLEmulationVisibleTouchPadGameCube];
}

- (void)updateVisibleTouchPadWithType:(DOLEmulationVisibleTouchPad)touchPad {
  if (_visibleTouchPad == touchPad) {
    return;
  }

  TCDeviceMotion* motion = [TCDeviceMotion shared];

  if (touchPad == DOLEmulationVisibleTouchPadWiimote || touchPad == DOLEmulationVisibleTouchPadSidewaysWiimote || touchPad == DOLEmulationVisibleTouchPadClassic) {
    [motion setMotionEnabled:true];
    [motion setPort:4]; // Touchscreen device 4 is used for the Wiimote
  } else {
    [motion setMotionEnabled:false];
  }

  NSInteger targetIdx = touchPad - 1;

  for (int i = 0; i < [self.touchPads count]; i++) {
    TCView* padView = self.touchPads[i];
    padView.userInteractionEnabled = i == targetIdx;
  }

  const float targetOpacity = Config::Get(Config::MAIN_TOUCH_PAD_OPACITY);

  [UIView animateWithDuration:0.5f animations:^{
    for (int i = 0; i < [self.touchPads count]; i++) {
      TCView* padView = self.touchPads[i];
      padView.alpha = i == targetIdx ? targetOpacity : 0.0f;
    }
  }];

  _visibleTouchPad = touchPad;
}

- (void)updatePointerValuesOnWiiTouchPads {
  if (!g_presenter) {
    return;
  }

  TCWiiTouchIRMode irMode = TCWiiTouchIRModeNone;

  if ([self isWiimoteTouchPadAttached]) {
    irMode = (TCWiiTouchIRMode)Config::Get(Config::MAIN_TOUCH_PAD_IR_MODE);

    ControllerEmu::ControlGroup* group = Wiimote::GetWiimoteGroup(0, WiimoteEmu::WiimoteGroup::IMUPoint);
    group->enabled.SetValue(irMode == TCWiiTouchIRModeNone);
  }

  for (int i = 0; i < [self.touchPads count]; i++) {
    TCView* padView = self.touchPads[i];

    if ([padView isKindOfClass:[TCWiiPad class]]) {
      TCWiiPad* wiiPadView = (TCWiiPad*)padView;

      [wiiPadView setTouchIRMode:irMode];
      [wiiPadView resetPointer];
      [wiiPadView recalculatePointerValuesWithNew_rect:self.rendererView.bounds game_aspect:g_presenter->CalculateDrawAspectRatio()];
    }
  }
}

- (IBAction)pullDownPressed:(id)sender {
  [self updateNavigationBar:false];
}

- (void)receiveEmulationEndNotificationiOS {
  if (@available(iOS 15.0, *)) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [[VirtualMFiControllerManager shared] disconnectController];
    });
  }

  [[TCDeviceMotion shared] setMotionEnabled:false];

  dispatch_async(dispatch_get_main_queue(), ^{
    self->_skylanderEmulationEnded = YES;

    // Save and close figures, and release the security-scoped access held for them.
    if (self->_skylanderNames.count > 0) {
      [self removeAllSkylanders];
    }
  });
}

#pragma mark - Skylanders Portal

- (void)presentSkylanderPicker {
  NSMutableArray<UTType*>* types = [[NSMutableArray alloc] init];

  UTType* exportedType = [UTType exportedTypeWithIdentifier:@"me.oatmealdome.dolphinios.skylander-dumps"];
  if (exportedType != nil) {
    [types addObject:exportedType];
  }

  // Also add the system's type for each extension the desktop builds accept. If another installed
  // app declares one of these extensions, the files get that app's type and the picker would grey
  // them out if only our own type were listed.
  for (NSString* extension in @[ @"sky", @"bin", @"dmp", @"dump" ]) {
    UTType* type = [UTType typeWithFilenameExtension:extension conformingToType:UTTypeData];
    if (type != nil && ![types containsObject:type]) {
      [types addObject:type];
    }
  }

  // Opens the document in place (not as a copy) so that the game's changes to the figure are saved
  // back to the user's file. URLs from outside the app container are therefore security-scoped.
  UIDocumentPickerViewController* pickerController = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types];
  pickerController.delegate = self;
  pickerController.modalPresentationStyle = UIModalPresentationPageSheet;
  pickerController.allowsMultipleSelection = false;

  [self presentViewController:pickerController animated:true completion:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller {
  INFO_LOG_FMT(IOS_USB, "Skylander load: file selection cancelled");
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
  NSURL* url = urls.firstObject;
  if (url == nil || !url.isFileURL) {
    ERROR_LOG_FMT(IOS_USB, "Skylander load: file picker returned no usable file URL");
    [self showSkylanderErrorWithTitle:@"Failed to Open Skylander File!" message:@"No file was selected."];
    return;
  }

  [self loadSkylanderFromURL:url];
}

- (void)loadSkylanderFromURL:(NSURL*)url {
  // Only the file name is logged, not the full path.
  NSString* fileName = url.lastPathComponent ?: @"";
  const std::string logName = FoundationToCppString(fileName);

  INFO_LOG_FMT(IOS_USB, "Skylander load: selected \"{}\"", logName);

  // Files outside DolphiniOS's container (On My iPhone, Downloads, iCloud Drive, other apps) can only
  // be opened while access to the security-scoped URL is held. This returns NO for URLs that do not
  // need it, such as files already inside DolphiniOS's Documents folder; that is not an error.
  const BOOL scoped = [url startAccessingSecurityScopedResource];
  INFO_LOG_FMT(IOS_USB, "Skylander load: security-scoped access {}",
               scoped ? "granted" : "not required for this URL");

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    auto result = std::make_shared<IOS::HLE::USB::SkylanderFileOpenResult>();

    // A coordinated read makes a file provider (e.g. iCloud Drive) download the file first if only a
    // placeholder is on the device. It can block, so it runs off the main thread.
    __block bool opened = false;
    NSError* coordinatorError = nil;
    NSFileCoordinator* coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateReadingItemAtURL:url options:0 error:&coordinatorError byAccessor:^(NSURL* readURL) {
      *result = IOS::HLE::USB::OpenSkylanderFile(std::string(readURL.fileSystemRepresentation));
      opened = true;
    }];

    if (!opened) {
      WARN_LOG_FMT(IOS_USB, "Skylander load: file coordination failed ({} {}), opening directly",
                   FoundationToCppString(coordinatorError.domain ?: @"unknown"),
                   static_cast<long>(coordinatorError.code));
      *result = IOS::HLE::USB::OpenSkylanderFile(std::string(url.fileSystemRepresentation));
    }

    dispatch_async(dispatch_get_main_queue(), ^{
      [self finishLoadingSkylander:result url:url scoped:scoped fileName:fileName];
    });
  });
}

- (void)finishLoadingSkylander:(std::shared_ptr<IOS::HLE::USB::SkylanderFileOpenResult>)result url:(NSURL*)url scoped:(BOOL)scoped fileName:(NSString*)fileName {
  using IOS::HLE::USB::SkylanderFileStatus;

  const std::string logName = FoundationToCppString(fileName);

  if (_skylanderEmulationEnded) {
    // Emulation stopped while the file was being opened (e.g. during an iCloud download). The
    // end-of-emulation cleanup has already run, so don't put the figure on the portal.
    result->file.Close();
    if (scoped) {
      [url stopAccessingSecurityScopedResource];
    }

    INFO_LOG_FMT(IOS_USB, "Skylander load: \"{}\" discarded because emulation has ended", logName);
    return;
  }

  if (result->status != SkylanderFileStatus::Success) {
    if (scoped) {
      [url stopAccessingSecurityScopedResource];
    }

    const int error = result->error_code;
    ERROR_LOG_FMT(IOS_USB, "Skylander load: \"{}\": {} (errno {}: {}, size {})", logName,
                  IOS::HLE::USB::SkylanderFileStatusToString(result->status), error,
                  error != 0 ? std::strerror(error) : "none", result->file_size);

    NSString* title;
    NSString* message;

    switch (result->status) {
    case SkylanderFileStatus::OpenFailed:
      title = @"Failed to Open Skylander File!";
      if (error == EPERM || error == EACCES) {
        message = [NSString stringWithFormat:@"DolphiniOS does not have permission to open \"%@\". Try selecting it again from the Files picker.", fileName];
      } else if (error == ENOENT) {
        message = [NSString stringWithFormat:@"\"%@\" could not be found. It may have been moved, deleted, or not downloaded to this device.", fileName];
      } else {
        message = [NSString stringWithFormat:@"\"%@\" could not be opened (%s).", fileName, error != 0 ? std::strerror(error) : "unknown error"];
      }
      break;
    case SkylanderFileStatus::TooSmall:
      title = @"Failed to Read Skylander File!";
      message = [NSString stringWithFormat:@"\"%@\" is %llu bytes, but a Skylander figure dump is at least %u bytes. The file may be incomplete or is not a Skylander dump.", fileName, static_cast<unsigned long long>(result->file_size), static_cast<unsigned>(IOS::HLE::USB::FIGURE_SIZE)];
      break;
    case SkylanderFileStatus::ReadFailed:
    default:
      title = @"Failed to Read Skylander File!";
      message = [NSString stringWithFormat:@"An error occurred while reading \"%@\".", fileName];
      break;
    }

    [self showSkylanderErrorWithTitle:title message:message];
    return;
  }

  INFO_LOG_FMT(IOS_USB, "Skylander load: read {} bytes from \"{}\"{}", result->file_size, logName,
               result->read_only ? " (read-only)" : "");

  auto& portal = Core::System::GetInstance().GetSkylanderPortal();
  const std::pair<u16, u16> ids = portal.CalculateIDs(result->data);

  NSString* displayName = fileName;
  const auto it = IOS::HLE::USB::list_skylanders.find(ids);
  if (it != IOS::HLE::USB::list_skylanders.end()) {
    displayName = CToFoundationString(it->second.name);
  } else {
    WARN_LOG_FMT(IOS_USB, "Skylander load: unknown figure id {:#06x} variant {:#06x}; loading anyway",
                 ids.first, ids.second);
  }

  const u8 portalSlot = portal.LoadSkylander(std::make_unique<IOS::HLE::USB::SkylanderFigure>(std::move(result->file)));
  if (portalSlot == 0xFF) {
    // LoadSkylander destroyed the figure, which closed its file.
    if (scoped) {
      [url stopAccessingSecurityScopedResource];
    }

    ERROR_LOG_FMT(IOS_USB, "Skylander load: portal has no free slot for \"{}\"", logName);
    [self showSkylanderErrorWithTitle:@"Failed to Load Skylander File!"
                              message:[NSString stringWithFormat:@"The portal is full (%u figures). Clear a Skylander and try again.", static_cast<unsigned>(MAX_SKYLANDERS)]];
    return;
  }

  NSNumber* key = @(portalSlot);

  // A slot is only reused after its previous figure was removed; release anything still held for it.
  [self releaseSkylanderAccessForSlot:key];
  if (scoped) {
    _skylanderScopedURLs[key] = url;
  }
  _skylanderNames[key] = displayName;

  INFO_LOG_FMT(IOS_USB, "Skylander load: \"{}\" ({}) placed in portal slot {}", logName,
               FoundationToCppString(displayName), portalSlot);

  if (result->read_only) {
    [self showSkylanderErrorWithTitle:@"Skylander Loaded Read-Only"
                              message:[NSString stringWithFormat:@"\"%@\" is in a location DolphiniOS cannot write to, so progress for this Skylander will not be saved.", fileName]];
  }
}

- (void)presentSkylanderClearMenu {
  if (_skylanderNames.count == 0) {
    [self showSkylanderErrorWithTitle:@"No Skylanders Loaded" message:@"There are no Skylanders on the portal."];
    return;
  }

  UIAlertController* clearAlert = [UIAlertController alertControllerWithTitle:@"Clear Skylander"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];

  NSArray<NSNumber*>* slots = [_skylanderNames.allKeys sortedArrayUsingSelector:@selector(compare:)];
  for (NSNumber* slot in slots) {
    NSString* title = [NSString stringWithFormat:@"%@ (slot %u)", _skylanderNames[slot], slot.unsignedIntValue + 1];
    [clearAlert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
      [self removeSkylanderInSlot:slot];
    }]];
  }

  [clearAlert addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];

  [self presentViewController:clearAlert animated:true completion:nil];
}

- (void)removeSkylanderInSlot:(NSNumber*)slot {
  // Saves the figure back to its file and closes it before access is released.
  auto& portal = Core::System::GetInstance().GetSkylanderPortal();
  const bool removed = portal.RemoveSkylander(slot.unsignedCharValue);
  const bool saveFailed = portal.DidLastSaveFail(slot.unsignedCharValue);
  INFO_LOG_FMT(IOS_USB, "Skylander: cleared portal slot {} ({}{})", slot.unsignedIntValue,
               removed ? "removed" : "was not ready", saveFailed ? ", save failed" : "");

  NSString* name = _skylanderNames[slot];

  [self releaseSkylanderAccessForSlot:slot];
  [_skylanderNames removeObjectForKey:slot];

  if (saveFailed) {
    [self showSkylanderSaveFailureForNames:@[ name ?: @"The Skylander" ]];
  }
}

// Returns the names of figures whose progress could not be saved to their files.
- (NSArray<NSString*>*)removeAllSkylanders {
  NSMutableArray<NSString*>* failedNames = [[NSMutableArray alloc] init];

  auto& portal = Core::System::GetInstance().GetSkylanderPortal();
  for (u8 i = 0; i < MAX_SKYLANDERS; i++) {
    // Saves and closes the figure in the slot, if there is one.
    portal.RemoveSkylander(i);

    NSString* name = _skylanderNames[@(i)];
    if (name != nil && portal.DidLastSaveFail(i)) {
      [failedNames addObject:name];
    }
  }

  for (NSURL* url in _skylanderScopedURLs.allValues) {
    [url stopAccessingSecurityScopedResource];
  }

  [_skylanderScopedURLs removeAllObjects];
  [_skylanderNames removeAllObjects];

  INFO_LOG_FMT(IOS_USB, "Skylander: cleared all portal slots ({} could not be saved)",
               static_cast<unsigned long>(failedNames.count));

  return failedNames;
}

- (void)showSkylanderSaveFailureForNames:(NSArray<NSString*>*)names {
  [self showSkylanderErrorWithTitle:@"Skylander Progress Not Saved"
                            message:[NSString stringWithFormat:@"Progress for %@ could not be saved to its file. Changes made since it was last saved are lost.", [names componentsJoinedByString:@", "]]];
}

- (void)releaseSkylanderAccessForSlot:(NSNumber*)slot {
  NSURL* url = _skylanderScopedURLs[slot];
  if (url != nil) {
    [url stopAccessingSecurityScopedResource];
    [_skylanderScopedURLs removeObjectForKey:slot];
  }
}

- (void)showSkylanderErrorWithTitle:(NSString*)title message:(NSString*)message {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"OK") style:UIAlertActionStyleDefault handler:nil]];

  // Present above anything already on screen (e.g. another alert).
  UIViewController* presenter = self;
  while (presenter.presentedViewController != nil && !presenter.presentedViewController.isBeingDismissed) {
    presenter = presenter.presentedViewController;
  }

  [presenter presentViewController:alert animated:true completion:nil];
}

@end
