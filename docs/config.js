// Z录相机 下载页配置文件 —— 每次发新版或上线链接时，只需修改这里即可！
window.ZCAM_CONFIG = {
  version: "1.0.0",
  releaseDate: "2026-12-27",
  macDmgSize: "1.1 MB",

  // 1. GitHub 仓库地址
  githubRepo: "https://github.com/f6cft288g9-wq/ZCam",

  // 2. Mac 版 .dmg 下载直链（发布 GitHub Release 后，releases/latest/download/... 会自动指向最新版）
  macDirectUrl: "https://github.com/f6cft288g9-wq/ZCam/releases/latest/download/ZCam-v1.0.0-universal.dmg",

  // 3. 国内高速镜像链接（选填：蓝奏云 / 123云盘 / 夸克网盘 / Gitee Releases，留空则自动隐藏此按钮）
  macMirrorUrl: "",
  macMirrorLabel: "国内网盘高速下载",

  // 4. iPhone TestFlight 公开邀请链接（过审后填入，例如 https://testflight.apple.com/join/xxxxxxxx；留空则显示即将开放）
  testflightUrl: "",

  // 5. B 站主页或介绍视频链接（选填，留空则隐藏）
  bilibiliUrl: ""
};
