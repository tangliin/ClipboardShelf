# 拾贴 · ClipboardShelf

拾贴是一个免费的 macOS 菜单栏剪贴板工具。复制过的文字和网页链接会保存在本机，默认保留 30 天。下次需要某段文字时，按 **⌃⇧V（Control + Shift + V）**，输入记得的几个字就能找回来。

## 安装

1. 下载 `ClipboardShelf-1.1-universal.dmg`，适用于运行 macOS 14 或更新版本的 Apple 芯片和 Intel Mac。[前往 Releases 下载](https://github.com/tangliin/ClipboardShelf/releases/latest)
2. 双击打开磁盘映像，把「拾贴」拖入「应用程序」，然后推出安装磁盘。
3. 从「应用程序」打开「拾贴」。如果系统询问是否允许访问其他应用复制的内容，允许后即可开始记录。

1.1 版使用本地临时签名，未经 Apple Developer ID 签名和公证。首次打开下载的版本时，macOS 可能提示无法验证开发者。你可以查看 Apple 对该提示的说明，也可以按下文从源码构建。[Apple 支持：在 Mac 上安全地打开 App](https://support.apple.com/zh-cn/102445)

## 找回一段文字

先在任意应用中复制一段文字，再按 **⌃⇧V** 或点击菜单栏的拾贴图标。输入关键词，用 **↑ / ↓** 选择结果，按 **回车** 或双击记录即可将它放回剪贴板。回到原应用后按 **⌘V** 粘贴。

- **更改快捷键**　在历史面板点击「更改快捷键」，按住 ⌘、⌃ 或 ⌥ 再按另一个键，也可以加上 ⇧。按 Esc 取消，点「恢复默认」可切回 ⌃⇧V。
- **调整保留时间**　在面板底部输入 1 至 3650 天，点击「应用」。缩短期限并确认后，早于新期限的条目会立即清除。也可以用「删除所选」移除一条记录。
- **暂停记录**　右键点击菜单栏图标，选择「暂停记录」。选择「继续记录」后，拾贴会从下一次复制开始保存。

## 数据与隐私

文字和链接以明文保存在当前用户的 SQLite 数据库 `~/Library/Application Support/ClipboardShelf/history.sqlite` 中。拾贴在本机搜索和清理记录，没有云同步。使用快捷键和手动粘贴均无需授予辅助功能或输入监控权限。

拾贴跳过图片、文件，以及来源应用标记为保密、临时或自动生成的内容。普通文本中的密码、验证码仍可能进入历史。复制这类内容前，可以在菜单栏暂停记录。

## 从源码构建

在 macOS 上安装带 Swift 编译器和 macOS SDK 的 Xcode 或 Xcode Command Line Tools。进入仓库根目录后运行所需命令。

| 命令 | 结果 |
| --- | --- |
| `bash ./build.sh` | 生成 `build/拾贴.app`，可直接打开 |
| `bash ./test.sh` | 运行剪贴板读取、历史存储和快捷键测试 |
| `bash ./package.sh` | 生成通用安装包 `build/ClipboardShelf-1.1-universal.dmg` |

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
