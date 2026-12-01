-- Hammerspoon 配置入口
require("hs.ipc")                 -- 让终端里的 `hs` 命令能连进来
hs.autoLaunch(true)               -- 开机启动
hs.window.animationDuration = 0   -- 移动窗口不要动画

DisplayRoles = require("display_roles")
DisplayRoles.start()
