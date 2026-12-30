<div align="center">

# LCWallpaperAddOn

把 LiveContainer 的主屏，变成你喜欢的样子

[![Release](https://img.shields.io/github/v/release/phyasiko/LCWallpaperAddOn?style=flat-square&label=release&color=0A84FF)](https://github.com/phyasiko/LCWallpaperAddOn/releases/latest)
![Platform](https://img.shields.io/badge/iOS-15.0%2B-black?style=flat-square&logo=apple&logoColor=white)
![Arch](https://img.shields.io/badge/arch-arm64-555555?style=flat-square)
![Host](https://img.shields.io/badge/LiveContainer-nightly-34C759?style=flat-square)
[![Downloads](https://img.shields.io/github/downloads/phyasiko/LCWallpaperAddOn/total?style=flat-square&label=downloads&color=8E8E93)](https://github.com/phyasiko/LCWallpaperAddOn/releases)

</div>

> 只放一个文件进去，不动 LiveContainer 本体，就能给 Apps 主屏换上一张属于你自己的壁纸。
> 模糊、变暗随手调，好看，而且不抢戏、不添乱。

## 为什么你会喜欢它

**主屏终于像自己的主屏了。** 选一张喜欢的照片，它就安安静静地铺在图标后面：不跟着滚动乱跑、不盖住图标、不抢文字的清晰度。顺手把主屏滚动条和底部「共多少个 App」也藏掉，界面一下就干净了。

**所见即所得，不用猜。** 设置入口就在 `设置 → 外观` 底部，和系统等设置长在一起，不在「插件管理」里多占一行。选图、模糊、变暗都在这一页，预览里是什么样，回到主屏就是什么样。

**模糊拉到顶，是真的够糊；拉回零，是真的没损失。** 100% 按苹果系统毛玻璃的常用强度标定，浓稠、柔和、能压住再花的壁纸；0% 时底层原图一像素没动地露出来，反复来回调也不会把画质越调越糊。变暗也是一滑就到，跟手又线性。

**怎么猛拉都不卡。** 来回横扫滑块时，它只专心算你最终停下的那一档，不排队、不堆活、不发热拖慢主屏；换图、旋转屏幕、iPad 分屏也都稳。

**干净、克制、讲分寸。** 用系统自带的方式选图，不用给相册权限；不修改 LiveContainer 源码，不新建额外项目；所有图片和设置都只留在应用自己的沙盒里，关掉开关就能恢复原样。

## 这一路，是怎么磨出来的

从 V0.1.0 到 V1.3.x，历经三十多次自动构建、多轮针对真机反馈的定向回炉和反复对抗式排查。每一个「看着不对劲」的小地方，都没放过：

| 你可能会遇到的问题 | 我们怎么处理的 |
| --- | --- |
| 拖动图标落地时闪出一块黑方框 | 追到根因并修掉，真机确认不再出现 |
| 模糊只滑了 1%，主屏却一下全糊 | 主屏与预览改用同一套结果，从此完全一致 |
| 预览小框和真实主屏长宽对不上 | 按实际主屏窗口比例贴合，旋转、分屏都跟着变 |
| 滑块疯狂左右拉，卡、掉帧、预览跟不上 | 改成只追最新一档，公共工序提前做好，狂扫也不积压 |
| 100% 模糊不够浓，像没生效 | 重新按屏幕尺寸标定强度，对标苹果系统毛玻璃手感 |
| 调完模糊怕原图被糊坏 | 原图始终垫在最底层，模糊只是盖上去的一层，0% 立即还原 |
| 换图或内存紧张时的残留、错乱 | 逐轮排查并加上失效清理，旧结果不会盖回新壁纸 |

一句话：**不是「能跑就行」，而是把每个用起来别扭的细节一路打磨到顺手。**

## 三步装好

1. 从 [Releases](https://github.com/phyasiko/LCWallpaperAddOn/releases/latest) 下载最新的 `LCWallpaperAddOn.dylib`
2. 放进 LiveContainer 的 `Documents/Tweaks/UIAddOns/` 目录
3. 重启 LiveContainer，打开 `设置 → 外观`，在底部进入「主屏幕壁纸」

## 怎么用

| 操作 | 效果 |
| --- | --- |
| 启用主屏幕壁纸 | 总开关，关掉立刻回到原样 |
| 选择 / 更换壁纸 | 从系统相册挑图，无需相册权限 |
| 移除壁纸 | 删掉已选图片并关闭开关 |
| 模糊 / 变暗 | 0–100% 无级调节，预览和主屏同步更新 |

## 兼容性

| 项目 | 要求 |
| --- | --- |
| 系统 | iOS 15.0 及以上 |
| 架构 | arm64 |
| 宿主 | LiveContainer nightly（原生网格 Apps 主屏） |
| 安装方式 | UI AddOn 模块（`Documents/Tweaks/UIAddOns/`） |

## 放心用

- 不改 LiveContainer 本体，不建第三个项目，卸载只需删掉那个 dylib
- 不需要相册权限，图片和偏好都保存在 LiveContainer 应用沙盒内
- 关闭或移除后，主屏滚动条与 App 计数也会恢复原状

<details>
<summary>技术说明与版本记录</summary>

- 偏好键：`LCWallpaper.enabled`、`LCWallpaper.blur`、`LCWallpaper.darken`
- 壁纸文件：`Application Support/LCWallpaper/wallpaper.jpg`
- 产物：`dist/LCWallpaperAddOn.dylib`（arm64、iOS 15+、ad-hoc 签名），由 GitHub Actions 在 macOS Intel runner 上交叉编译并校验架构、签名与 `SHA256SUMS.txt`
- 版本维护在 `VERSION`（`MAJOR.MINOR.PATCH`），每次成功构建自动 +0.0.1，并以 `LCWallpaperAddOn-V<VERSION>` 发布独立 Release

| 版本 | 说明 |
| --- | --- |
| **LCWallpaperAddOn-V1.3.1** | 100% 模糊按系统毛玻璃手感重新标定，README 改版 |
| LCWallpaperAddOn-V1.3.0 | 公共基底缓存与单任务合并调度，狂拖更跟手且低开销 |
| LCWallpaperAddOn-V1.2 | 主屏与预览统一连续模糊，修复主屏模糊满档问题 |
| LCWallpaperAddOn-V0.1.0 ~ V1.0.1 | 历史版本，仅作留存 |

本地构建：`bash scripts/build.sh`

注意：产物为 ad-hoc 签名，分发到其他设备前请按需重签；模块依赖 LiveContainer 的主屏实现，宿主大幅改动后可能需要适配。

</details>
