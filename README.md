直接在安卓手机上启动 magpie 网页管理

先下载 [appine](https://github.com/mthli/appine/releases)

再执行命令
```sh
apk add curl
```
等待安装成功后执行命令
```sh
curl -fsSL https://github.com/creitions/magpie-for-mobile-serve/main/install.sh | sh
```
执行安装脚本（镜像源）
若显示 failure 则尝试使用

```sh
curl -fsSL https://raw.githubusercontent.com/creitions/magpie-for-mobile-serve/main/install.sh | sh
```

安装成功后使用 CTRL+d 退出

再次启动时直接输入 magpiea 并回车

直接在同一局域网的设备浏览器中输入启动时输出的网址，或者直接点开输出的链接
