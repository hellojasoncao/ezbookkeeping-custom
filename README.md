# ezBookkeeping 前台静默刷新

基线为上游 v2.2.0。这个仓库保存新增文件、七个上游文件的差异和发布脚本。源码、依赖和构建产物留在临时工作树。

## 前端

- `overlay/src/lib/foregroundRefresh.ts` 在桌面组件激活和移动页面进入时登记当前页，离开时注销。合并隐藏、失焦返回和往返缓存恢复事件。首次打开沿用上游初始化。两次请求开始至少相隔 12 秒，在途事件只留一次尾随。
- 登录、解锁、联网且页面可见才取数。编辑页、输入、活动遮罩、排序、下拉和加载更多等阻塞期间保留待办。交易页采用回顶策略，移动端已加载多批时回顶后从首批重取，桌面保留页码和筛选。统计只标失效。普通失败静默结束，下次切回重试。
- `patches/foreground.patch` 仅改两端的 HomePage、accounts/ListPage、transactions/ListPage 和交易 store。普通查询也会递增代次，旧静默请求无法覆盖新查询。标签组失效方法未公开，公开的标签失效方法配合 loadAllTags 会重取组和标签。
- `overlay/src/lib/__tests__/foregroundRefresh.test.ts` 用 Vitest 假时钟验证节流、互斥和推迟补刷。
- 基础数据和概览复用上游 action，各请求独立写回。批次内部分成功可能先展示，开始取数后切用户或进入编辑的行为需真机复测。保留上游认证处理。部署后在线重开旧 PWA 标签页以加载新代码。

## 本地应用

从本仓根目录用 Bash 执行，假设旁边有只读的上游 v2.2.0 克隆。目标须为空，源目录勿含凭据或私有配置。保留无凭据的 Git 元数据供 Vite 读取提交号。上游 lint 会执行自动修正，只在副本运行。

```bash
set -euo pipefail
root=$PWD
work=$(mktemp -d)
git clone --no-local --no-checkout ../repo "$work"
git -C "$work" checkout --detach v2.2.0
cd "$work"
git apply --check "$root/patches/foreground.patch"
git apply "$root/patches/foreground.patch"
git diff --check
while read -r f; do
    [[ ! -e "$f" && ! -L "$f" ]] || exit 1
done < <(cd "$root/overlay" && find src -type f)
cp -a "$root/overlay/." .
docker build --platform linux/amd64 -f "$root/Dockerfile.overlay" \
  --build-arg UPSTREAM_VERSION=2.2.0 -t ezbk:local .
npm ci && npm run lint && npm run test && npm run build
```

如果本地浅克隆没有标签引用，可直接复制干净的 v2.2.0 工作树。Docker 上下文为已打补丁的上游根目录。B1 用 Node 构建前端并跑完整检查，运行层继承同版官方镜像，清空 public 再复制 dist，最终 UID/GID 为 1000。可传 BASE_IMAGE 指定同版摘要，NODE_IMAGE 覆盖构建镜像。勿用卷遮盖 public。

## GitHub Actions

将仓库放在有目标包写权限的账号下，启用 Issues。默认目标为 ghcr.io/hellojasoncao/ezbookkeeping。首次手动运行成功后将 GHCR 包设为 public，验证匿名读取再启用 NAS。已有包需要授予当前仓库 Actions 写权限。

在 Actions → ezbk sync and build → Run workflow 选含最新补丁的分支。ref 留空跟随稳定发布，或填 v2.2.0 形式的正式版本。同版重建勾选 force_build。仓库变量 EZBK_AUTO_SYNC 设为 true 后每六小时的第 15 分钟检查一次，手动运行不受开关限制。

1. `.github/workflows/sync-and-build.yml` 串行运行。`scripts/registry.sh` 通过 GHCR API 检查双版本标签与 latest。只接受明确的清单或仓库不存在响应。鉴权、网络、版本标签无法解析等错误中止。已有一致标签且无需修复 latest 时跳过。
2. 独立检出上游，检查新增文件冲突、补丁和路径，从上游 Dockerfile 提取 Node 镜像，解析同版底包摘要。Buildx 加载 linux/amd64 镜像到本机。四个 HTTP 路径均需返回 200，日志不得含致命错误。
3. 冒烟通过后才登录推送。先核对唯一候选清单的 SHA-256，再依次推送并核对带 v 和不带 v 的标签。目标不低于现有版本且 latest 未并发变化时，最后发布 latest。同版强制构建可替换 latest。应确保只有这一条流水线写入该包。
4. 失败时按 `[ezbk-sync] vX.Y.Z` 复用 open issue，未知版本用 detection。只附阶段、固定摘要、截断的冲突路径和运行链接。可选 Secret BARK_PUSH_URL 填完整设备地址，使用被动 POST 通知。修复后重新手动运行，确认成功后手动关闭工单。发布前失败不会写 latest。多标签写入不具事务性，最后一次推送若超时需先读回摘要核实。

## QNAP Container Station

脚本为 POSIX /bin/sh，适用 Intel x86_64、Docker Compose v2 和本机 SQLite。工作目录固定为 /share/Container/ezbookkeeping，使用 docker-compose.yml，默认服务 ezbookkeeping，其他名称可通过 SERVICE 指定。确认项目名与 Container Station 一致、服务只有一个实例、data/ezbookkeeping.db 是实际数据库、端口 18080 映射至 8080。执行用户需能控制 Docker、读写备份、保持文件属主和权限。

原 compose 的 image 可继续写 ghcr.io/hellojasoncao/ezbookkeeping:latest。脚本临时叠加 image.yml，以精确 amd64 摘要拉取并启动。更新前给运行镜像打 ezbookkeeping-rollback:previous，旧 latest 即使失去标签仍可离线恢复。脚本不修改原 compose。回滚后避免手工执行默认 compose up 或让其他自动更新器再次拉取问题版本。

将 scripts/qnap-auto-update.sh 放到工作目录，先手动执行。

```sh
cd /share/Container/ezbookkeeping
sh qnap-auto-update.sh --dry-run
sh qnap-auto-update.sh
tail -n 50 auto-update.log
```

有 curl 时依次选用 jq、Python（3 或 2.7）的 json 模块、awk 解析 GHCR 响应。没有 curl 时需要 Python 3。dry-run 仅使用临时锁及清单文件，不拉镜像、不改服务或持久状态。匿名解析最新索引及 amd64 子清单，对比运行镜像的 RepoDigests，必要时解析旧索引。相同则退出。没有可核对的仓库摘要时视为需要升级。

首次在隔离副本演练。正式更新前确保足够空间、异机备份，暂停其他写库进程并隔离用户流量。脚本不操作 Tunnel，也不备份配置或 storage。单机升级期间服务短暂停止。

- 运行日志在 auto-update.log，互斥目录为 .update.lock。异常断电后先确认没有任务运行并核实容器和数据库状态，再清理残锁。
- backup/auto-update/时间戳/state 保存旧 ID、RepoDigests 和目标。停机后复制主库及存在的 WAL、SHM、journal 并逐字节比对。对副本执行 PRAGMA integrity_check，优先使用 sqlite3 命令，其次使用 Python（3 或 2.7）的 sqlite3 模块。两者均不可用时仅检查复制结果和主库非空。备份或拉取失败重启原容器。升级成功后保留最近十份通过校验的快照。
- 120 秒窗口内连续三次检查镜像、running、零重启及本机 /server_settings.js 返回 200。失败则停新服务，把失败库及伴随文件移到 backup/quarantine/时间戳，恢复快照并以保留标签和 --pull never 重建、再次检查。回滚成功也返回非零。failed.digest 阻止重复尝试相同坏版本，确认修复后才手动清除。恢复失败时保持维护状态，检查日志与快照，禁止盲目重跑。
- HTTP 检查无法确认账本余额。开放写入前核实交易数、余额和迁移日志。恢复写入后发现问题应先另存新库，人工核对新增交易，避免直接覆盖。确认维护窗口和外部写入控制后，可用 QNAP 持久化计划任务按本地时间每日运行，例如 `30 4 * * * /bin/sh /share/Container/ezbookkeeping/qnap-auto-update.sh`。
