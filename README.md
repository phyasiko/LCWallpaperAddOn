<div align="center">

# LCWallpaperAddOn

为 LiveContainer 主屏幕提供原生质感的固定壁纸

[![Release](https://img.shields.io/github/v/release/phyasiko/LCWallpaperAddOn?style=flat-square&label=release&color=0A84FF)](https://github.com/phyasiko/LCWallpaperAddOn/releases/latest)
![Platform](https://img.shields.io/badge/iOS-15.0%2B-black?style=flat-square&logo=apple&logoColor=white)
![Arch](https://img.shields.io/badge/arch-arm64-555555?style=flat-square)
![Host](https://img.shields.io/badge/LiveContainer-nightly-34C759?style=flat-square)
[![Downloads](https://img.shields.io/github/downloads/phyasiko/LCWallpaperAddOn/total?style=flat-square&label=downloads&color=8E8E93)](https://github.com/phyasiko/LCWallpaperAddOn/releases)

</div>

## 简介

LCWallpaperAddOn 是一个 LiveContainer 模块（dylib），为 Apps 主屏幕添加一张固定的背景壁纸，并提供模糊、变暗两项连续可调效果，让图标与文字在任意壁纸上保持清晰可读。

## 核心优势

- **原生观感**：壁纸挂在网格容器背景层，固定于图标下方，滚动时不跟随位移，与系统主屏背景的观感一致；自动隐藏主屏滚动条与底部 App 计数，界面保持干净。
- **唯一入口**：设置项注入 `设置 → 外观` 区块，沿用系统列表样式，不在「插件管理」重复出现。
- **所见即所得**：模糊与变暗支持 0–100% 连续调节，预览与主屏显示同一结果；模糊强度按屏幕尺寸标定，100% 达到系统毛玻璃观感，拉回 0% 完整恢复原图画质。
- **细节到位**：修复图标拖拽落位时的黑色方框，适配屏幕旋转与 iPad 分屏；换图或内存紧张时自动清理缓存。
- **轻量无感**：使用系统 PHPicker 选图，无需相册权限；图片与偏好独立存储，不改动宿主源码。

## 安装

1. 从 [Releases](https://github.com/phyasiko/LCWallpaperAddOn/releases/latest) 下载 `LCWallpaperAddOn.dylib`
2. 放入 LiveContainer 的 `Documents/Tweaks/UIAddOns/` 目录
3. 重启 LiveContainer
4. 打开 `设置 → 外观`，在底部进入「主屏幕壁纸」

## 使用

| 功能 | 说明 |
| --- | --- |
| 启用主屏幕壁纸 | 总开关，关闭后恢复系统默认背景 |
| 选择 / 更换壁纸 | 从系统相册选图（PHPicker，无需相册权限） |
| 移除壁纸 | 删除已选图片并关闭开关 |
| 模糊 / 变暗 | 0–100% 连续调节，实时预览并作用于主屏 |

<details>
<summary>数据与配置</summary>

- 偏好存储（`NSUserDefaults`）：`LCWallpaper.enabled`、`LCWallpaper.blur`、`LCWallpaper.darken`
- 壁纸文件：`Application Support/LCWallpaper/wallpaper.jpg`
- 所有数据保存在应用沙盒内

</details>

## 兼容性

| 项目 | 要求 |
| --- | --- |
| 系统 | iOS 15.0 及以上 |
| 架构 | arm64 |
| 宿主 | LiveContainer nightly（原生网格 Apps 主屏） |
| 安装形态 | UI AddOn 模块（`Documents/Tweaks/UIAddOns/`） |

## 构建

由 GitHub Actions 在 macOS runner 上执行，产物随 Release 发布：

```bash
bash scripts/build.sh
```

产物为 `dist/LCWallpaperAddOn.dylib`（arm64，iOS 15+，ad-hoc 签名）。版本号维护在 `VERSION`（`MAJOR.MINOR.PATCH`，每次构建自动 +0.0.1），CI 以 `LCWallpaperAddOn-V<VERSION>` 命名独立 Release 并回写下一版本号。

CI 为单作业 Intel runner（默认 `macos-26-intel` 交叉编译固定输出 arm64；需要旧 Xcode 时在 Actions 手动 `Run workflow` 改选 `macos-15-intel`），并校验架构、ad-hoc 签名、`SHA256SUMS.txt` 与安装标记。

## 版本

| 版本 | 说明 |
| --- | --- |
| **LCWallpaperAddOn-V1.5.2** | 四边改用镜像延拓使边缘模糊与中心一致，高清大图按像素预算缩放并降半精度中间格式，拖动更跟手 |
| LCWallpaperAddOn-V1.5.1 | 修复模糊图像边缘透明问题，消除顶部模糊减弱与露出原图的现象 |
| LCWallpaperAddOn-V1.5.0 | 启动时自动预热模糊缓存，降低金字塔内存占用并优化轻量模糊渲染 |
| LCWallpaperAddOn-V1.3.3 | 缓存降采样金字塔并提前预热，首次拖动与连续调节更跟手 |
| LCWallpaperAddOn-V1.3.2 | 大半径高斯改为分级渲染，高模糊档位保持稳定速度 |
| LCWallpaperAddOn-V1.3.1 | 模糊强度按屏幕尺寸标定，100% 对齐系统毛玻璃观感 |
| LCWallpaperAddOn-V1.3.0 | 公共基底缓存与单任务合并调度，连续调节更跟手 |
| LCWallpaperAddOn-V1.2.0 | 主屏与预览统一连续模糊，修复主屏模糊满档问题 |
| LCWallpaperAddOn-V0.1.0 ~ V1.0.1 | 历史版本，仅作留存 |

## 注意

- 产物为 ad-hoc 签名，分发到其他设备前请按需重签。
- 模块依赖 LiveContainer 的主屏实现，宿主大幅改动后可能需要适配。
