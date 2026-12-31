import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MaterialPresetMode } from '../common/MaterialManager';

const DOMAIN = 0x0000;
const TAG = 'AppSettings';
const PREFS_NAME = 'agy_app_settings';

export interface AppSettingsData {
  takeoverEnabled: boolean;
  fontScale: number;
  materialPreset: MaterialPresetMode;
  colorModeChoice: number; // 0: system, 1: dark, 2: light
  nodeKeepAlive: boolean;  // false: lazy on-demand (saves ~120MB RAM), true: always-on
}

export class AppSettingsService {
  static defaultSettings(): AppSettingsData {
    return {
      takeoverEnabled: true,
      fontScale: 100,
      materialPreset: MaterialPresetMode.ADAPTIVE,
      colorModeChoice: 0,
      nodeKeepAlive: false
    };
  }

  static async load(context: common.UIAbilityContext): Promise<AppSettingsData> {
    const def = AppSettingsService.defaultSettings();
    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      const takeover = (await store.get('takeoverEnabled', def.takeoverEnabled)) as boolean;
      const fontScale = (await store.get('fontScale', def.fontScale)) as number;
      const matStr = (await store.get('materialPreset', def.materialPreset)) as string;
      const colorMode = (await store.get('colorModeChoice', def.colorModeChoice)) as number;
      const nodeKeepAlive = (await store.get('nodeKeepAlive', def.nodeKeepAlive)) as boolean;

      let preset: MaterialPresetMode = MaterialPresetMode.ADAPTIVE;
      if (matStr === MaterialPresetMode.EXQUISITE) {
        preset = MaterialPresetMode.EXQUISITE;
      } else if (matStr === MaterialPresetMode.GENTLE) {
        preset = MaterialPresetMode.GENTLE;
      } else if (matStr === MaterialPresetMode.OFF) {
        preset = MaterialPresetMode.OFF;
      }

      return {
        takeoverEnabled: !!takeover,
        fontScale: (fontScale >= 85 && fontScale <= 140) ? fontScale : 100,
        materialPreset: preset,
        colorModeChoice: (colorMode >= 0 && colorMode <= 2) ? colorMode : 0,
        nodeKeepAlive: !!nodeKeepAlive
      };
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'load settings failed: %{public}s', JSON.stringify(e));
      return def;
    }
  }

  static async save(context: common.UIAbilityContext, data: AppSettingsData): Promise<void> {
    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      await store.put('takeoverEnabled', data.takeoverEnabled);
      await store.put('fontScale', data.fontScale);
      await store.put('materialPreset', data.materialPreset as string);
      await store.put('colorModeChoice', data.colorModeChoice);
      await store.put('nodeKeepAlive', data.nodeKeepAlive);
      await store.flush();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'save settings failed: %{public}s', JSON.stringify(e));
    }
  }
}
