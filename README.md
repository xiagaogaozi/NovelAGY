# NovelAGY — Antigravity 手机小说创作与阅读插件

**NovelAGY** 是一款专为 **Google Antigravity** 打造的原生侧边栏插件 + iOS 伴侣阅读/创作 App：

- **零第三方 API Key**：直接驱动本机已登录的 Antigravity（`agy acp`），同步你的全部模型、工具调用与子代理能力。
- **息屏后台续写**：手机只负责下发指令和阅读，手机息屏或关闭后，电脑端 Antigravity 仍会完整生成并保存正文。
- **沉浸式 iOS 双面体验**：Antigravity 2.0 同款深/浅色中性灰对话页（右滑拉出项目与对话抽屉、左滑切回小说阅读器、草稿持久化、子代理悬浮胶囊、附件/ZIP 自动解压）+ 仿真翻页阅读器（划词改稿、书签、全文检索与全局替换、自动同步电脑端新章节）。
- **插件内一键更新**：在 Antigravity 插件面板直接点「检查更新」即可拉取最新插件与服务端代码，不影响你的本地小说。

---

## 一、前置要求

1. 电脑端已安装并登录 **Antigravity**（确保终端可直接执行 `agy --version`）。
2. 已安装 **Git** 与 **Python 3.10+**。
3. iPhone 与电脑处于同一局域网（同一 Wi-Fi）。

---

## 二、安装为 Antigravity 插件

### Windows（PowerShell）

```powershell
git clone https://github.com/xiagaogaozi/NovelAGY.git "$HOME\.gemini\config\plugins\novel-agy"
pip install -r "$HOME\.gemini\config\plugins\novel-agy\server\requirements.txt"
```

### macOS / Linux

```bash
git clone https://github.com/xiagaogaozi/NovelAGY.git ~/.gemini/config/plugins/novel-agy
pip3 install -r ~/.gemini/config/plugins/novel-agy/server/requirements.txt
```

### 启用插件并显示二维码

1. 打开 **Antigravity** 桌面客户端，进入左侧 **Plugins（插件）** 页面。
2. 找到 **NovelAGY 手机连接** 并启用。
3. 打开 **NovelAGY** 侧边栏面板，打开右上角开关，等待 1~2 秒即可看到局域网配对二维码。

---

## 三、安装 iPhone 客户端并扫码配对

1. 前往本仓库的 **[Releases](https://github.com/xiagaogaozi/NovelAGY/releases)** 页面，下载最新版附带的 `NovelAGY-unsigned.ipa`。
2. 使用任意自签/侧载工具将 IPA 安装到 iPhone（例如 **爱思助手 / AltStore / SideStore / Sideloadly / TrollStore**）。
   - 如使用爱思助手免费 Apple ID 签名，需信任开发者证书并在手机开启「开发者模式」。
3. 打开 iPhone 上的 **NovelAGY**，扫描 Antigravity 插件面板中的二维码即可自动配对并同步模型与小说目录。

---

## 四、使用技巧与手势

- **AGY 对话页**：
  - **从左向右滑**：拉出「项目与对话」抽屉（可新建/切换/删除小说与对话、切换日夜模式、开启防杀后台保活）。
  - **从右向左滑**：直接切换到小说阅读界面。
  - **附件 / ZIP**：点输入框左下角 `+` 可上传图片、设定文件或 ZIP 压缩包（服务端自动解压并交给 AGY 读取）。
- **小说阅读页**：
  - **点击屏幕中间**：呼出顶部与底部控制栏（切日夜模式、搜全文与全局替换、章节/书签目录、排版设置、切回 AGY）。
  - **下滑**：快速为当前页添加或取消书签。
  - **长按选中正文**：可直接「手动修改」或「发给 AGY 重写」（自动带入上下文跳回当前老对话）。

---

## 五、更新插件与小说存储目录

- **插件一键更新**：在 Antigravity 的 NovelAGY 面板底部点击 **「检查更新」**，即可自动拉取仓库最新更新（如更新了核心脚本，在 Plugins 页面重开一次开关即可生效）。若 iOS App 有新版本，请前往 [Releases](https://github.com/xiagaogaozi/NovelAGY/releases) 下载新版 IPA 覆盖安装。
- **小说存放位置**：插件默认读取插件根目录下的 `novels/` 文件夹（即 `~/.gemini/config/plugins/novel-agy/novels/`），每个子文件夹代表一本小说：
  ```text
  novels/
  └── 你的书名/
      ├── 正文/                # 各章节 .txt 文件
      ├── 参考书籍与设定/      # 设定集、角色卡、大纲等
      └── 参考文风/            # 文风参考样本
  ```
  > `novels/` 内的所有本地小说文件与配对 Token 均已被 `.gitignore` 严格忽略，更新插件时绝不会被覆盖或上传。
