## DeepSleep v1.16.1 - Beta

### 本次更新中做出了下列优化：

- plist 键解释扩充到 124 条，覆盖 launchd、Info.plist 与常用 UTI

### 本次更新中添加了下列功能：

- 菜单栏新增「打开 Hermes Web Dashboard」，每次点击都会定位 hermes 并执行 webapp 命令
- 菜单栏新增「创建 Hermes Web 快捷方式」，在 ~/Applications 放一个 Hermes Web.app
- plist 编辑支持改顶层键名，值不变

### 本次更新中修复了下列问题：

- 多语言检查把自带双语解释的键误判为漏译
- 菜单栏文案没走多语言表，检查脚本会报多余条目

### 本次更新中添加了下列功能：

- 工具箱新增「Hermes Web 面板」工具：自动定位 hermes 并执行 webapp 打开工作台，可一键创建 ~/Applications 下的快捷方式
