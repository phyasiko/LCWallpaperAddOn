# LCWallpaperAddOn

独立的 LiveContainer 主屏幕壁纸 **dylib 模块**（不是 IPA，也不依赖 `LCGridLayout-slim`），适配 LiveContainer nightly 已原生网格化的 Apps 主屏。

## 功能

- 通过 `UICollectionView.setDataSource:` 与 `layoutSubviews` 识别 `LCAppGrid` 的 `collection`，将 `LCWallpaperView` 安装为 `backgroundView`：铺满主屏、固定在图标下方、不随网格滚动，不影响其它 CollectionView
- 模糊 / 变暗可调，实时预览，保证图标与文字可读性
- 使用系统 `PHPicker` 选图，无需相册权限；图片与偏好保存在 App Support / UserDefaults
- **唯一设置入口**：注入到原生「设置 → 外观」区块（每行图标数附近），不向 `LCUITweakHelper` 注册第二个入口，不在「插件管理」重复出现
- 隐藏主屏垂直滚动条，并在本地化入口精确屏蔽「共多少个 App」文案，不影响其它提示文案
- 修复拖拽图标释放落位时短暂出现的黑色方框：在 `LCAppGrid` 的落位预览参数中将背景设为透明
- 中 / 繁 / 英文案

## 安装

将 CI 产出的 `LCWallpaperAddOn.dylib` 放到 LiveContainer 的：

```
Documents/Tweaks/UIAddOns/LCWallpaperAddOn.dylib
```

重启 LiveContainer，进入「设置 → 外观」，在底部即可看到「主屏幕壁纸」。

## 构建

GitHub Actions（macOS runner）运行 `scripts/build.sh`：

```bash
bash scripts/build.sh
```

产物 `dist/LCWallpaperAddOn.dylib`（arm64，iOS 15+，ad-hoc 签名）。
