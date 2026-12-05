# src/ —— 目录形态占位，暂不搬家

本项目的可执行产物必须留在**仓库根目录**，这是生产约定，不是历史包袱：

- `/usr/local/bin/catmihy2` 是从 `main` 分支拉取 `hy2-panel-b.sh` 的一行包装脚本，
  路径写死在面板 `create_shortcut()` 里；
- `hy2-panel-b.sh` 是**单文件面板**，被下载后直接 `bash` 执行（`bash <(curl ...)`），
  没有 `source` 同目录其它文件的能力；
- systemd 单元、`/etc/hysteria/<name>.yaml`、`/root/catmi/hy2` 产物路径同样写死，
  大规模挪动会同时打断存量机器上的快捷方式与服务。

因此这里只放说明，不复制、不移动任何脚本。后续若要拆分模块，应先把
`hy2-panel-b.sh` 的下载入口改成 `install.sh`（落地到固定目录），再谈目录结构；
在那之前"为了对齐别的项目"而搬文件，会直接破坏生产机的已安装形态。
