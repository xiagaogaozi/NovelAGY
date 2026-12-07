# NovelAGY — iOS 小说创作阅读器 + Antigravity 远程控制

在家庭局域网下，用 iPhone 扫码直连 Windows 电脑端 Antigravity：
- **AGY 对话界面**：一本小说即一个项目，支持新建/切换历史对话、发送图片/文件、折叠思考过程与工具调用状态。
- **Readingo 风格小说阅读器**：Antigravity 同款白天/黑夜双色调，原生仿真卷页、左右平移、上下滚动，长按选中段落可**直接手动修改回写 TXT**，或**附带修改意见发给 AGY 重写**。

## 1. 电脑端启动（Windows）

1. 确保本机已安装 Python 3.12+ 且 `agy`（Antigravity CLI）已完成登录。
2. 安装依赖（首次）：
   ```powershell
   cd D:\下载\写小说\NovelAGY\server
   python -m pip install -r requirements.txt
   ```
3. 双击 `server\start.bat`（或在终端运行 `python main.py`），终端会打印局域网连接二维码。
   > 若 Windows 防火墙弹窗询问 Python 联网权限，请勾选允许**专用网络（家庭 Wi-Fi）**访问。

## 2. iOS 云端编译与爱思助手安装

1. 将 `D:\下载\写小说\NovelAGY` 推送到你的 GitHub 仓库（可设为 Private 私有仓库）。
2. 打开仓库的 **Actions → Build Unsigned iOS IPA → Run workflow**。
3. 编译完成后下载产物 `NovelAGY-unsigned-ipa`，解压得到 `NovelAGY-unsigned.ipa`。
4. 连接 iPhone，使用**爱思助手 → 工具箱 → IPA 签名**，用自己的 Apple ID 签名并安装到手机。

## 3. 小说文件夹结构

默认扫描 `D:\下载\写小说\` 下的书籍目录（自动忽略 `NovelAGY` 等工具目录）：

```text
<小说名>/
├── 正文/                  # 章节 .txt（也兼容直接放在根目录的 .txt）
├── 参考书籍与设定/         # 参考书、同人设定、酒馆角色卡、世界观
└── 参考文风/               # 文风样本
```
