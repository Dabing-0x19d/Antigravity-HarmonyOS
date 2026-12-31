import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { AppStorageV2, KeyboardAvoidMode, window } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import agyNative from 'libentry.so';
import { WINDOW_ENV_KEY, WindowEnvState } from '../common/WindowEnvState';

const DOMAIN = 0x0000;
const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | undefined = undefined;
  private envState: WindowEnvState = new WindowEnvState();
  private lastSystemBarThemeKey: string = '';

  private readonly onAvoidAreaChangeCallback = (data: window.AvoidAreaOptions): void => {
    this.syncAvoidAreas();
    if (data.type === window.AvoidAreaType.TYPE_KEYBOARD) {
      const uiCtx = this.getUiContextSafe();
      if (uiCtx !== undefined) {
        this.envState.keyboardHeightVp = uiCtx.px2vp(data.area.bottomRect.height);
      }
    }
  };

  private readonly onWindowSizeChangeCallback = (size: window.Size): void => {
    const uiCtx = this.getUiContextSafe();
    if (uiCtx !== undefined) {
      this.envState.updateSize(uiCtx.px2vp(size.width), uiCtx.px2vp(size.height));
      this.syncAvoidAreas();
      this.syncFreeformDecor();
    }
  };

  private readonly onWindowStatusDidChangeCallback = (status: window.WindowStatusType): void => {
    this.envState.windowStatus = status;
    this.syncFreeformDecor();
    this.syncAvoidAreas();
  };

  private readonly onTitleButtonRectChangeCallback = (rect: window.TitleButtonRect): void => {
    // TitleButtonRect 原生单位即为 vp，勿再次 px2vp
    this.envState.titleButtonRightVp = Math.max(0, rect.width + rect.right);
    this.envState.titleButtonHeightVp = rect.height > 0 ? rect.height : 40;
  };

  private readonly onAnimationReduceChangeCallback = (enabled: boolean): void => {
    this.envState.isAnimationReduced = enabled;
  };

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.envState.isDarkMode =
      this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    this.envState.is2in1OrDesktop =
      deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet';

    try {
      this.envState.isAnimationReduced = accessibility.isAnimationReduceEnabledSync();
      accessibility.onAnimationReduceStateChange(this.onAnimationReduceChangeCallback);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Animation reduce listener skipped: %{public}s', JSON.stringify(err));
    }

    // Follow system color mode by default (aligned with ShuYo); user can override in Settings tab
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (_e) {
      // ignore
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const dark = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    this.envState.isDarkMode = dark;
    this.applySystemBarStyle(dark);
    this.syncFreeformDecor();
  }

  onForeground(): void {
    this.envState.isForeground = true;
    this.syncAvoidAreas();
  }

  onBackground(): void {
    this.envState.isForeground = false;
  }

  onDestroy(): void {
    try {
      agyNative.stopAllRuntimes();
    } catch (_e) {
      // ignore
    }
    try {
      accessibility.offAnimationReduceStateChange(this.onAnimationReduceChangeCallback);
    } catch (_e) {
      // ignore
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load content: %{public}s', JSON.stringify(err));
        return;
      }
      this.setupWindowImmersion(windowStage);
    });
  }

  onWindowStageDestroy(): void {
    this.cleanupWindowListeners();
  }

  private getUiContextSafe() {
    try {
      return this.mainWindow?.getUIContext();
    } catch (_e) {
      return undefined;
    }
  }

  private setupWindowImmersion(windowStage: window.WindowStage): void {
    windowStage.getMainWindow().then((win: window.Window) => {
      this.mainWindow = win;
      const connected = AppStorageV2.connect(
        WindowEnvState,
        WINDOW_ENV_KEY,
        () => this.envState
      ) as WindowEnvState;
      this.envState = connected;
      this.envState.isDarkMode =
        this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      this.envState.is2in1OrDesktop =
        deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet';

      try {
        // NONE: keep HdsTabs anchored at bottom behind the keyboard; chat WebView pads by env.keyboardHeightVp
        win.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setKeyboardAvoidMode failed: %{public}s', JSON.stringify(e));
      }

      win.setWindowLayoutFullScreen(true).then(() => {
        this.applySystemBarStyle(this.envState.isDarkMode);
        this.syncWindowMetrics();
        this.syncAvoidAreas();
        this.syncFreeformDecor();
        this.registerWindowListeners(win);
      }).catch((e: BusinessError) => {
        hilog.error(DOMAIN, TAG, 'setWindowLayoutFullScreen failed: %{public}s', JSON.stringify(e));
        this.applySystemBarStyle(this.envState.isDarkMode);
        this.syncWindowMetrics();
        this.syncAvoidAreas();
        this.registerWindowListeners(win);
      });
    }).catch((e: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'getMainWindow failed: %{public}s', JSON.stringify(e));
    });
  }

  private applySystemBarStyle(isDark: boolean): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    const key = isDark ? 'dark' : 'light';
    if (this.lastSystemBarThemeKey === key) {
      return;
    }
    this.lastSystemBarThemeKey = key;
    try {
      win.setWindowBackgroundColor(isDark ? '#0B0C0E' : '#F5F7FA');
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: isDark ? '#F2F4F8' : '#182431',
        navigationBarContentColor: isDark ? '#F2F4F8' : '#182431',
        isStatusBarLightIcon: isDark,
        isNavigationBarLightIcon: isDark
      }).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'setWindowSystemBarProperties failed: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applySystemBarStyle exception: %{public}s', JSON.stringify(e));
    }
  }

  private syncFreeformDecor(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    const shouldHideDecor = this.envState.is2in1OrDesktop &&
      (this.envState.windowStatus === window.WindowStatusType.FLOATING ||
        this.envState.windowStatus === window.WindowStatusType.MAXIMIZE);
    try {
      win.setWindowDecorVisible(!shouldHideDecor);
      this.envState.isFreeformDecorHidden = shouldHideDecor;
    } catch (_e) {
      this.envState.isFreeformDecorHidden = false;
    }
  }

  private syncWindowMetrics(): void {
    const win = this.mainWindow;
    const uiCtx = this.getUiContextSafe();
    if (!win || !uiCtx) {
      return;
    }
    try {
      const props = win.getWindowProperties();
      this.envState.updateSize(
        uiCtx.px2vp(props.windowRect.width),
        uiCtx.px2vp(props.windowRect.height)
      );
    } catch (_e) {
      // ignore
    }
  }

  private syncAvoidAreas(): void {
    const win = this.mainWindow;
    const uiCtx = this.getUiContextSafe();
    if (!win || !uiCtx) {
      return;
    }
    try {
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cut = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);

      const topPx = Math.max(sys.topRect.height, cut.topRect.height);
      const bottomPx = Math.max(sys.bottomRect.height, nav.bottomRect.height);
      const leftPx = Math.max(sys.leftRect.width, cut.leftRect.width);
      const rightPx = Math.max(sys.rightRect.width, cut.rightRect.width);

      this.envState.statusBarHeightVp = uiCtx.px2vp(sys.topRect.height);
      this.envState.navIndicatorHeightVp = uiCtx.px2vp(nav.bottomRect.height);
      this.envState.topInsetVp = uiCtx.px2vp(topPx);
      this.envState.bottomInsetVp = uiCtx.px2vp(bottomPx);
      this.envState.leftInsetVp = uiCtx.px2vp(leftPx);
      this.envState.rightInsetVp = uiCtx.px2vp(rightPx);
    } catch (_e) {
      // ignore
    }
  }

  private registerWindowListeners(win: window.Window): void {
    try { win.on('avoidAreaChange', this.onAvoidAreaChangeCallback); } catch (_e) {}
    try { win.on('windowSizeChange', this.onWindowSizeChangeCallback); } catch (_e) {}
    try { win.on('windowStatusDidChange', this.onWindowStatusDidChangeCallback); } catch (_e) {}
    try { win.on('windowTitleButtonRectChange', this.onTitleButtonRectChangeCallback); } catch (_e) {}
  }

  private cleanupWindowListeners(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    try { win.off('avoidAreaChange', this.onAvoidAreaChangeCallback); } catch (_e) {}
    try { win.off('windowSizeChange', this.onWindowSizeChangeCallback); } catch (_e) {}
    try { win.off('windowStatusDidChange', this.onWindowStatusDidChangeCallback); } catch (_e) {}
    try { win.off('windowTitleButtonRectChange', this.onTitleButtonRectChangeCallback); } catch (_e) {}
    this.mainWindow = undefined;
  }
}
