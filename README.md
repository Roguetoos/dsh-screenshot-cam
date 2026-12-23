# dsh-screenshot-cam（截图相机）

给 DeepSeek Harness（DSH）用的 Windows 截图插件。

## 交互

1. 输入框左侧工具行多出一个「截图」按钮（带取景框图标）。
2. 点击「截图」进入**截图模式**：在按钮上方弹出一个悬浮的**小相机**。
   - 小相机是独立的 Windows 原生置顶小窗（无边框、不抢焦点），**可以按住拖到桌面任意位置**，包括拖出 DSH 窗口之外；
   - 松手后位置会记住（下次打开仍在该处）；拖动不会误触发截图，**轻点**小相机才截。
3. 轻点小相机：
   - 小相机先隐藏自己，再隐藏 DSH 主窗口；
   - 调起 **Windows 原生截图工具**（等效 Win + Shift + S 的全屏框选），自由拖选任意区域，或按 Esc / 右键取消；
   - 框选完成后，截图保存为 PNG 到缓存，随即**清空系统剪贴板**（不留底）；
   - 恢复并前置 DSH 窗口，**小相机重新出现**（还在刚才的位置）；
   - 图片像手动 Ctrl+V 一样直接进入**当前工作区、当前会话**的输入框附件栏，等待你发送。
4. 截完一张后小相机还在：再点一次相机就能接着截下一张（想截几张截几张，但**每张都要亲手点一次**；一次点击只截一张，不会连拍）。
5. **悬停**在小相机上约 2 秒：左侧会滑出一个红色「**停止截图**」胶囊按钮；把鼠标移上去点一下，即退出截图模式并关闭小相机（输入框按钮恢复为「截图」）。鼠标移开约 0.9 秒红色按钮自动收起。
6. 也可以直接点输入框上已变成「停止截图」的按钮来结束模式。
7. 若截图时回复还在流式输出，图片会暂存并重试插入，直到输入框接收。中途切走工作区再切回来，也会插回原来那个会话的输入框（最多等待约 90 秒）。
8. 兜底：点了相机但页面已关闭 / 没人接收请求时，约 6 秒后小相机会自动收回并重新出现；DSH 退出时小相机也会自动关闭。

## 缓存与运行状态

- 截图位置：`~/.dsh/screenshot-cache/<session>/shot-<时间>-<随机>.png`（遵循 `DSH_HOME` 环境变量）。
- 清理规则：**按数量**。每次成功截图后统计缓存里的 PNG，超过 100 张就删除最旧的若干张，保留最新的 100 张。
- 小相机运行状态：`~/.dsh/screenshot-cam/run/`（`outdir.txt` 目标工作区、`trigger`/`done` 截图握手、`stop` 结束标志、`widget.pid`、`pos.txt` 位置）。
- 系统剪贴板不保留截图（保存后立即清空）。

## 安装到 DSH Desktop

先克隆仓库（路径可自定，下面以 `D:/plugins/dsh-screenshot-cam` 为例）：

```bash
git clone https://github.com/Roguetoos/dsh-screenshot-cam.git D:/plugins/dsh-screenshot-cam
```

桌面端的 `desktop` profile 不走 CLI 插件管理，按本地 link 方式挂载：

1. 在 `~/.dsh/profiles/desktop/package.json` 的 `dependencies` 加入：
   ```json
   "dsh-screenshot-cam": "link:D:/plugins/dsh-screenshot-cam"
   ```
2. 在 `dsh.profile.bundles` 数组加入 `"dsh-screenshot-cam"`。
3. 在 `~/.dsh/profiles/desktop/node_modules/` 建链接 `dsh-screenshot-cam -> D:/plugins/dsh-screenshot-cam`。
4. **完全退出 DSH（含托盘）后重新启动**。

## 兼容性与限制

- 仅 Windows（依赖 Windows 11 的 `ms-screenclip:` 与截图工具；Windows 10 未实测）。
- 需要系统自带的「截图工具」（Snipping Tool）。
- 框选界面是 Windows 原生的，不支持自定义标注、窗口吸附、滚动长截图。
- 截图期间 DSH 主窗口与小相机都会隐藏，结束后恢复；若触发时 DSH 已最小化/隐藏，则保持原状。
- 同一时刻只允许一张截图：小相机在截图过程中隐藏，且一次只接收一个请求；取消 / 超时后恢复等待。
- 不支持连拍：每张都需要点一次小相机。
- 小相机是独立进程，DSH 完全退出时会随之关闭。

## 目录

```
index.js          Host 半区：注册 /api/dsh-screenshot-cam.{start,next,stop}，启动小相机、长轮询转交 PNG、清缓存
client.js         浏览器半区：截图模式状态机、输入框按钮、长轮询取图、合成粘贴插入附件
lib/cache.js      缓存路径与按数量清理
scripts/widget.ps1  原生悬浮小相机（WinForms 分层窗口：拖动、悬停展开红色「停止截图」、触发截图）
scripts/snip.ps1    Windows 截图脚本（隐藏/触发/抓剪贴板/清剪贴板/恢复窗口）
locale/           插件管理器里显示的名称与描述
tests/            node --test（缓存清理 + ps1 语法/ASCII 检查）
```
