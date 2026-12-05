/*
 * Copyright (c) 2026 RzdPai
 *
 * 弹出菜单的"光感"材质（照 qingye-reader 的做法，不自绘）。
 *
 * 来源核对（2026-10-31）：
 * `entry/src/main/ets/pages/Settings.ets` 的 14 处单选菜单用的都是 **`Select` 组件**，
 * 材质挂在 Select 的 menu 专属属性上；`ImmersiveMaterialRuntime.selectMenuModifier()` 负责按 API 版本降级：
 * - `menuOutline`（API 20+）：0.5vp 细描边；
 * - `menuSystemMaterial`（API 26+）：系统材质（真正的"光感"）；
 * - `menuBackgroundColor` + `menuBackgroundBlurStyle`：材质不可用时的厚模糊 + 面板底色。
 *
 * 我们这版 SDK 已确认具备：
 * `component/select.d.ts` → `menuBackgroundColor`(11+, :784) / `menuBackgroundBlurStyle`(11+, :816) /
 * `menuOutline(MenuOutlineOptions)`(20+, :1045) / `menuSystemMaterial(Optional<SystemUiMaterial>)`(26+, :1131)。
 *
 * 用法：
 * ```ts
 * Select(options)
 *   .attributeModifier(new RzdSelectMenuMaterial())
 * ```
 */

import { deviceInfo } from '@kit.BasicServicesKit';
import { immersiveMedium } from './ImmersiveMaterialV26';

/** Select 下拉菜单的光感材质（通过 attributeModifier 挂载）。 */
export class RzdSelectMenuMaterial implements AttributeModifier<SelectAttribute> {
  applyNormalAttribute(instance: SelectAttribute): void {
    // 选项：透明底、去分隔线、选中用主色浅底（与系统下拉菜单一致）
    instance.optionBgColor(Color.Transparent);
    instance.divider(null);
    // 选中项：用应用主题色（浅底 + 强调色文字），不用系统蓝
    instance.selectedOptionBgColor($r('app.color.menu_selected_surface'));
    instance.selectedOptionFontColor($r('app.color.icon_primary'));
    instance.optionFontColor($r('app.color.font_primary'));
    // 菜单底板：半透明面板色；均衡档用厚模糊，弱档关掉（贴系统观感）
    instance.menuBackgroundColor($r('app.color.menu_surface'));
    instance.menuBackgroundBlurStyle(BlurStyle.COMPONENT_THICK);
    // ★ 光感优先：Select 的下拉菜单支持系统沉浸材质（bindMenu 的 options 不支持）
    // ⚠️ 2026-12-05（上架测试 Mate 60 启动崩溃排查）：`menuSystemMaterial` 是 **API 26** 才有，
    //   低版本设备上调用会抛异常（而这段跑在 build 里 ⇒ 直接崩）⇒ 必须按版本判断。
    if (deviceInfo.sdkApiVersion >= 26) {
      instance.menuSystemMaterial(immersiveMedium());
    }
    // API 20+ 才支持菜单描边（本工程 compileSdk 已满足；低版本 SDK 会在运行时忽略）
    if (deviceInfo.sdkApiVersion >= 20) {
      instance.menuOutline({ width: 0.5, color: $r('app.color.menu_surface_border') });
    }
  }
}
