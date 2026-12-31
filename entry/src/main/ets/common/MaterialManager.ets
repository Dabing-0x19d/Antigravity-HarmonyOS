import { LengthMetrics, uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  BlurStrategy,
  hdsEffect,
  hdsMaterial,
  ScrollEffectType,
  SystemMaterialParams,
  TitleBarStyleOptions
} from '@kit.UIDesignKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0010;
const TAG = 'MaterialManager';

export enum MaterialPresetMode {
  ADAPTIVE = 'adaptive',
  EXQUISITE = 'exquisite',
  GENTLE = 'gentle',
  OFF = 'off'
}

/**
 * 统一管理 HDS 组件材质（hdsMaterial）、HDS 点光源（hdsEffect）与 ArkUI 26 系统沉浸材质（uiMaterial）。
 * 完整对齐 ShuYo-HarmonyOS 架构。
 */
export class MaterialManager {
  private static initialized: boolean = false;
  private static arkUiSupported: boolean = false;
  private static hdsImmersiveSupported: boolean = false;
  private static globalLevelLabel: string = '';
  private static lightEffectCache: Map<string, VisualEffect> = new Map<string, VisualEffect>();

  static initialize(): void {
    if (MaterialManager.initialized) {
      return;
    }
    MaterialManager.initialized = true;

    try {
      const types: Array<hdsMaterial.MaterialType> = hdsMaterial.getSystemMaterialTypes();
      MaterialManager.hdsImmersiveSupported =
        types.indexOf(hdsMaterial.MaterialType.IMMERSIVE) >= 0;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'HDS material probe fallback: %{public}s', JSON.stringify(err));
      MaterialManager.hdsImmersiveSupported = false;
    }

    try {
      if (deviceInfo.apiAvailable('26.0.0')) {
        MaterialManager.arkUiSupported = uiMaterial.isImmersiveMaterialSupported();
        const level: uiMaterial.MaterialLevel = uiMaterial.getGlobalMaterialLevel();
        if (level === uiMaterial.MaterialLevel.EXQUISITE) {
          MaterialManager.globalLevelLabel = '精致光感';
        } else if (level === uiMaterial.MaterialLevel.GENTLE) {
          MaterialManager.globalLevelLabel = '柔和光感';
        } else {
          MaterialManager.globalLevelLabel = '流畅材质';
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'ArkUI uiMaterial probe fallback: %{public}s', JSON.stringify(err));
      MaterialManager.arkUiSupported = false;
    }
  }

  static getDeviceMaterialCapabilityText(): string {
    MaterialManager.initialize();
    const hdsText = MaterialManager.hdsImmersiveSupported ? 'HDS 光感已开启' : 'HDS 自适应';
    const arkText = MaterialManager.arkUiSupported
      ? (MaterialManager.globalLevelLabel.length > 0 ? MaterialManager.globalLevelLabel : 'API 26 沉浸材质')
      : '基础材质';
    return `${hdsText} · ${arkText}`;
  }

  static hdsEffectParams(mode: MaterialPresetMode): SystemMaterialParams {
    MaterialManager.initialize();
    if (mode === MaterialPresetMode.OFF) {
      return {
        materialType: hdsMaterial.MaterialType.NONE,
        materialLevel: hdsMaterial.MaterialLevel.SMOOTH
      };
    }
    if (mode === MaterialPresetMode.ADAPTIVE) {
      return {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
      };
    }
    if (!MaterialManager.hdsImmersiveSupported) {
      return {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: hdsMaterial.MaterialLevel.SMOOTH
      };
    }
    return {
      materialType: hdsMaterial.MaterialType.IMMERSIVE,
      materialLevel: mode === MaterialPresetMode.EXQUISITE
        ? hdsMaterial.MaterialLevel.EXQUISITE
        : hdsMaterial.MaterialLevel.GENTLE
    };
  }

  static hdsTitleBarStyle(mode: MaterialPresetMode): TitleBarStyleOptions {
    return {
      blurStrategy: BlurStrategy.ENABLE,
      scrollEffectOpts: {
        enableScrollEffect: true,
        scrollEffectType: ScrollEffectType.GRADIENT_BLUR,
        blurEffectiveStartOffset: LengthMetrics.vp(0),
        blurEffectiveEndOffset: LengthMetrics.vp(20)
      },
      systemMaterialEffect: MaterialManager.hdsEffectParams(mode),
      originalStyle: {
        backgroundStyle: { backgroundColor: 'transparent' },
        contentStyle: {
          titleStyle: {
            mainTitleColor: $r('app.color.titlebar_font_primary'),
            subTitleColor: $r('app.color.titlebar_font_secondary')
          },
          menuStyle: {
            backgroundColor: $r('app.color.titlebar_comp_bg_tertiary'),
            iconColor: $r('app.color.titlebar_icon_primary'),
            textColor: $r('app.color.titlebar_font_primary')
          },
          backIconStyle: {
            backgroundColor: $r('app.color.titlebar_comp_bg_tertiary'),
            iconColor: $r('app.color.titlebar_icon_primary'),
            textColor: $r('app.color.titlebar_font_primary')
          }
        }
      },
      scrollEffectStyle: {
        backgroundStyle: { backgroundColor: 'transparent' },
        contentStyle: {
          titleStyle: {
            mainTitleColor: $r('app.color.titlebar_font_primary'),
            subTitleColor: $r('app.color.titlebar_font_secondary')
          },
          menuStyle: {
            backgroundColor: $r('app.color.titlebar_comp_bg_tertiary'),
            iconColor: $r('app.color.titlebar_icon_primary'),
            textColor: $r('app.color.titlebar_font_primary')
          },
          backIconStyle: {
            backgroundColor: $r('app.color.titlebar_comp_bg_tertiary'),
            iconColor: $r('app.color.titlebar_icon_primary'),
            textColor: $r('app.color.titlebar_font_primary')
          }
        }
      }
    };
  }

  static pointLightSourceEffect(
    enabled: boolean,
    bright: boolean,
    colorHex: string
  ): VisualEffect | undefined {
    if (!enabled) {
      return undefined;
    }
    const clean = colorHex.startsWith('#') ? colorHex : `#${colorHex}`;
    const key = `pl_${bright ? 'b' : 's'}_${clean}`;
    const cached = MaterialManager.lightEffectCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    try {
      const effect: VisualEffect = new hdsEffect.HdsEffectBuilder()
        .pointLight({
          sourceType: bright
            ? hdsEffect.PointLightSourceType.BRIGHT
            : hdsEffect.PointLightSourceType.SOFT,
          illuminatedType: hdsEffect.PointLightIlluminatedType.BORDER_CONTENT,
          options: {
            color: clean,
            intensity: bright ? 1.8 : 1.1,
            height: bright ? 180 : 130,
            bloom: bright ? 0.65 : 0.35
          }
        })
        .buildEffect();
      MaterialManager.lightEffectCache.set(key, effect);
      return effect;
    } catch (_e) {
      return undefined;
    }
  }
}
