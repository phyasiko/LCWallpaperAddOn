# LCWallpaperAddOn

独立的 LiveContainer AddOn 模块，用于给 LiveContainer 3.8.x 的 Apps 网格主屏幕加上**原生观感的主屏幕壁纸**（固定在最底层、不随网格滚动）。

## 功能

- 壁纸铺满主屏幕并固定在图标网格下方（UICollectionView 背景透明，壁纸视图位于最底层）
- 模糊、变暗可调，保证图标与文字可读性
- 通过系统 Photos 选择器（PHPicker，无需相册权限）选取图片
- 设置入口注入到宿主「设置 → 外观」区块底部，作为一行原生的 SwiftUI 列表项（不是 AddOns 里的第二个入口）
- 不链接、不依赖 `LCGridLayout-slim`

## 安装

把编译出的 `LCWallpaperAddOn.dylib` 放到 LiveContainer 的：

```
Documents/Tweaks/UIAddOns/LCWallpaperAddOn.dylib
```

重启 LiveContainer，在「设置 → 外观」区块最下方即可看到「主屏幕壁纸」入口。

## 构建

CI（GitHub Actions macOS runner）运行 `scripts/build.sh`，需要完整 Xcode：

```bash
bash scripts/build.sh
```

产物位于 `dist/LCWallpaperAddOn.dylib`（arm64，iOS 15+）。
