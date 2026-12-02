# 筝序 · Kiteclef

朱砂红风筝的折面指向右上方，牵线在左下回折为谱号。独立标志用于导航栏和品牌露出，暖雾白底的主图标用于启动入口。首轮审图可打开两张原尺寸样张，按 100% 显示查看细节。[浅色底](preview_sheet_light.png) · [深色底](preview_sheet_dark.png)

## 现代扁平通透版（T053）

界面与官网统一改用明亮通透的扁平矢量资产，取代偏暗的 3D 拟物渲染图。源文件位于 [flat](flat/)，由 `apps/web/tools/gen_flat_art.py` 生成，几何与桌面端 `apps/client/lib/ui/flat_art.dart`、移动端 `apps/mobile/lib/shell/flat_art.dart` 的绘制完全一致。

| 用途 | 文件 |
| --- | --- |
| 品牌标志（四面风筝 + 谱号牵线） | [mark.svg](flat/mark.svg) |
| 登录 / 官网主视觉 | [login_hero.svg](flat/login_hero.svg) |
| 设备封面 | [macOS](flat/cover_macos.svg) · [Windows](flat/cover_windows.svg) · [Linux](flat/cover_linux.svg) · [Android](flat/cover_android.svg) · [默认](flat/cover_default.svg) |

色板：画布 `#F7F8FA`、面板 `#FFFFFF`、描边 `#E4E7EC`、正文 `#0F172A`、次要文字 `#475467`、朱砂主色 `#D63F2A`（白底对比 4.56∶1）。官网静态资源仍以同名 `mark.png`、`login_hero.jpg`、`cover_*.jpg` 发布（控制面暂未声明 SVG MIME），由上述 SVG 栅格化而来：

```sh
python3 apps/web/tools/gen_flat_art.py assets/brand/flat
rsvg-convert -w 128 -h 128 assets/brand/flat/mark.svg -o apps/web/public/assets/mark.png
rsvg-convert -w 1600 -h 1000 assets/brand/flat/login_hero.svg -o /tmp/login_hero.png   # 再转 JPEG q90
```

以下为上一版（拟物渲染）资产，保留作 App 图标与历史参考。

## 资产入口

| 用途 | 文件 | 格式 |
| --- | --- | --- |
| 主 AppIcon | [kiteclef_app_icon_1024.png](icon/kiteclef_app_icon_1024.png) | 1024 × 1024，RGB，不透明方形，四角留给系统裁切 |
| 独立品牌标志 | [kiteclef_logo_mark_alpha.png](icon/kiteclef_logo_mark_alpha.png) | 1024 × 1024，RGBA，主体占画布高度约 89% |
| 平台设备封面 | [macOS](covers/cover_macos.png) · [Windows](covers/cover_windows.png) · [Linux](covers/cover_linux.png) | 1600 × 1000，16∶10，无文字。左侧留出标题位置 |
| 登录主视觉 | [login_hero.png](login_hero.png) | 1600 × 1000，16∶10，双屏与朱砂色牵线 |
| 设备列表空状态 | [empty_devices_alpha.png](ui_icons/empty_devices_alpha.png) | 768 × 576，RGBA |

### 导航与状态

九枚图标统一使用 64 单位正视网格。石墨金属提供轮廓，冷银与靛蓝区分构件，朱砂色标出动作。交付文件为 **256 × 256 RGBA**。建议按原色显示，图标默认为透明底。

| 我的设备 | 远程协助 | 文件传输 |
| --- | --- | --- |
| [nav_devices.png](ui_icons/nav_devices.png) | [nav_assist.png](ui_icons/nav_assist.png) | [nav_transfer.png](ui_icons/nav_transfer.png) |
| **多标签终端** | **双向端口映射** | **手柄与 USB 外设** |
| [nav_terminal.png](ui_icons/nav_terminal.png) | [nav_tunnel.png](ui_icons/nav_tunnel.png) | [nav_peripherals.png](ui_icons/nav_peripherals.png) |
| **游戏与键位** | **系统设置** | **安全权限** |
| [nav_gaming.png](ui_icons/nav_gaming.png) | [nav_settings.png](ui_icons/nav_settings.png) | [badge_security.png](ui_icons/badge_security.png) |

## 四端接入

| 平台 | 交付 | 项目内对应位置 |
| --- | --- | --- |
| macOS | [7 个 PNG 与尺寸清单](exports/macos/Contents.json)，像素边长为 16、32、64、128、256、512、1024。Dock 版已加圆角与外部透明留白 | `exports/macos/` 内的文件对应 `apps/client/macos/Runner/Assets.xcassets/AppIcon.appiconset/` |
| Windows | [kiteclef.ico](exports/windows/kiteclef.ico)，同一容器中有 16、32、48、256 px 四个独立图层 | 对应 `apps/client/windows/runner/resources/app_icon.ico`，集成时使用工程里的文件名 |
| iOS / iPadOS | [15 个 PNG 与尺寸清单](exports/ios/Contents.json)，覆盖工程现有的 19 个 iPhone、iPad、营销图槽位。每个文件都是不透明 RGB | `exports/ios/` 内的文件对应 `apps/mobile/ios/Runner/Assets.xcassets/AppIcon.appiconset/` |
| Android | 五档 `mipmap-*` 目录中的 `ic_launcher.png` 依次为 48、72、96、144、192 px。另含五档透明前景、自适应图标描述及雾白底色资源 | `exports/android/` 内目录与 `apps/mobile/android/app/src/main/res/` 同构。Android 8.0+ 使用[自适应图标](exports/android/mipmap-anydpi-v26/ic_launcher.xml)和[底色](exports/android/values/kiteclef_colors.xml) |

iOS 主图使用方形满版底板，由系统施加遮罩。Android 自适应层采用 108 dp 画布；五档前景中，Alpha ≥ 8 的最外像素距中心均小于 33 dp。[Apple 图标设计指南](https://developer.apple.com/design/human-interface-guidelines/app-icons/) · [Android 自适应图标规范](https://developer.android.com/develop/ui/compose/system/icon_design_adaptive)

## 生成与质检

主标、主图标、三张封面、登录图和空状态插画使用内置 ImageGen 生成。九枚功能符号采用同一套几何构形手工绘制，先高分辨率栅格化，再用 Pillow 的 Lanczos 滤镜采样。四端启动图标由主图批量导出，Android 自适应前景使用独立标志。样张逐项并排展示 128、32、24 px，并附各平台封面和登录图。

2026 年 12 月 2 日核验了全部 50 个 PNG。独立标志、九枚 UI 图标和空状态插画共 11 个透明文件均为 RGBA，四角和整圈外缘全透明，内部同时含有不透明像素与抗锯齿像素。Windows ICO 已分别解码四个图层；两个 Apple 清单的每个槽位都已核对文件名和实际尺寸。两张样张已在浅灰白与深炭黑底上目检。当前验收对象为资产文件及合成样张。

在本目录运行以下片段可复查透明通道与 ICO 图层。需要 Python 3 和 Pillow。

```python
from pathlib import Path
from PIL import Image

targets = set(Path(".").rglob("*_alpha.png")) | set(Path("ui_icons").glob("*.png"))
assert len(targets) == 11
for path in sorted(targets):
    with Image.open(path) as im:
        assert im.mode == "RGBA", path
        alpha = im.getchannel("A")
        left, top, right, bottom = alpha.getbbox()
        assert 0 < left < right < im.width and 0 < top < bottom < im.height, path
        assert alpha.getextrema() == (0, 255) and sum(alpha.histogram()[1:255]), path
        print(path, im.size)

with Image.open("exports/windows/kiteclef.ico") as ico:
    expected = {(16, 16), (32, 32), (48, 48), (256, 256)}
    assert ico.ico.sizes() == expected
    for size in expected:
        assert ico.ico.getimage(size).size == size
```

<details>
<summary>ImageGen 生成提示词</summary>

**独立标志**

Use case: logo-brand. One production-ready transparent symbol for a premium independent remote desktop app Kiteclef. Center ONE very bold, highly distilled kite and string glyph on true transparent alpha. Its silhouette is an off-axis four-point quadrilateral Chinese paper kite in midsail, top tip towards 1 o'clock, four asymmetrical diamond facets, two vermilion #D84B3E and #E05245 printed lacquer facets, darker brick, restrained pale amber glint on a small facet. Short lower tail STARTS precisely at the bottom tip then loops left into a single generous abstract clef curve with a rising terminal; solid vermilion ribbon with confident thick taper (not a thin wire), one half crossover. 2D identity design, clean architectural geometry, a recognizable strong contour at 24 pixels, editorial precision, upper sail is about two thirds the symbol height; avoid fine ornament, gradients acceptable only as very subtle pigment on facets, mostly flat vector-like fills. No tile, shadow, text, paper texture, loose bits, transparent clear margins all around, square 1:1 canvas.

**主图标（输入为独立标志）**

Use case: compositing. Build a production 1:1 raster App Store home-screen master using the input transparent full-silhouette Kiteclef mark as the single identity. Exactly preserve the asymmetric vermilion kite shape, its angle, red ribbon clef tail and amber facet. Fit entire mark into about 73% canvas height, with generous and optically centered breathing space. New background only: fill the ENTIRE square to all four exterior edges in a premium warm fog-white finely frosted mineral glass with an extremely subtle cool-silver grazing sheen toward the lower right edge. Soft overhead light and just a whisper of contact shadow underneath the mark can suggest an inlaid art object, not deep 3D. Render high-end restrained desktop app icon, beautifully calm, luminous. Do NOT draw an inset rounded square, outer border, frame, surrounding box, device, vignette, type or checkerboard. Opaque full-bleed square; iOS will apply the corner mask. The entire panel has one seamless continuous background exactly to its edges. Do not change the mark or add objects.

**macos 封面**

Use case: stylized-concept. 16:10 horizontal high-end macOS wallpaper, full bleed edge to edge, color study in vast luminous dusk rose, vermilion-to-peach, plum and violet, glancing cool silver light. One sweeping diaphanous silk membrane turns over in the upper-right as a sculptural continuous curl of reflected rose and apricot, cropped edges and asymmetric airy spatial depth. Keep left half softly graded and low contrast as room for overlaid UI labels, tactile frosted color only, one decisive broad arc. Gallery quality digital material study, fine smooth continuous tonal variation. No letters, icon, logo, landscape or literal mountain. Bright richly colored atmosphere.

**windows 封面**

Use case: stylized-concept. Original 16:10 horizontal full-bleed wallpaper for a premium Windows device card, luxurious luminous arctic glass. A pair of broad satin cyan and ultramarine curved fins overlap diagonally like two aligned screens on the right, refracted bright turquoise rims, dark periwinkle and indigo in the depths, left half is a tranquil mid-blue gradient with little detail for overlay UI. Optical studio photograph of an abstract continuous glass sculpture, minimal, airy, elegant not busy, no operating system logo, no letters, no recognizable stock wallpaper, no checkerboard, absolutely edge to edge.

**linux 封面**

Use case: stylized-concept. 16:10 landscape abstract full-bleed art wallpaper for a premium Linux desktop. A luminous warm amber and pale lime caustic travels through wide translucent folds of jade, teal and forest green silk at the lower right, a few enormous articulated sheets, sweeping off both edges, movement is horizontal. Matte velvety surfaces, disciplined warm accent, quiet atelier light, premium industrial design campaign imagery. The upper left is a rich subdued sage-to-teal gradient suitable for UI labels. No typography, logos, UI, penguin, literal mountains or tiny shapes.

**登录主视觉**

Use case: product-mockup. Ultra-wide 16:10 high-end editorial product still life hero for Kiteclef, an Eastern minimalist premium remote desktop app. Two distinct floating extremely thin rectangular display panels in elegant three-quarter view, one nearby lower-left of center, another slightly higher on the right, minimal graphite frame, restrained screen content ONLY soft luminous silver and blue-gray matte silk. A SINGLE clearly visible, warm vermilion physical silk filament leaves a distinct point on the near screen, loops once through silent air like a music clef, and touches a point on the far screen. At the midpoint the filament carries a tiny red folded four-facet paper kite. Warm eggshell studio cyclorama, angled long soft shadows, ample breathing room, fine design magazine tactile art direction, lit by quiet late afternoon sun. Floating art object, no tiny UI, text, typography, laptops, keyboard, brand logos, blue holography, people or gaming motifs. Frame both objects fully within the central 72 percent of the canvas allowing safe cropping.

**设备空状态**

Use case: illustration-story. A single elegant empty-state spot illustration for a premium East Asian minimalist remote-desktop device list, true transparent alpha background. A small folded muted-vermilion paper kite resting lightly on the top right edge of a single unlit silver-line and graphite-framed desktop display, a single loose silk string coiling on one side. Front view with a minimal hint of depth, screen interior very pale cool grey frosted glass, broad open negative space, monotone silver, restrained #D84B3E accent only, selectively drawn graphite ink edges, quiet and welcoming. One object group centrally framed with clear margins, 4:3 landscape composition, fully isolated, solid enough to read on white and dark UI. No pedestal, cast shadow, ground plane, text, numbers, tile, checkerboard or canvas filling background.

</details>
