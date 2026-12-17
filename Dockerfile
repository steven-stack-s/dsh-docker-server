# ============================================================================
# DSH (DeepSeek Harness) 基础镜像 —— 构建时锁版本 + 容器内升级方案
#
# 【设计】
#   - 构建时预装 dsh + pnpm 到镜像内 /opt/dsh-seed（非挂载路径，运行时不被卷遮蔽）
#   - 首次启动：entrypoint 把 seed 复制到挂载卷 /opt/dsh，立即就绪（无需联网、版本固定）
#   - 日常升级：docker exec dsh npm install -g @deepseek-ai/dsh@<新版本>
#                docker restart dsh
#   - 镜像只在 Node 版本 / 系统依赖 / 想更新基础 dsh 版本时重建。
#
# 【Node 版本要求】DSH 需要 Node >= 22.18（zstd / Promise.withResolvers /
#   stripTypeScriptTypes 等新 API），故用当前 LTS 的 node:24-slim。
#
# 【多 target 结构】拆成 base / runtime 两段：
#   - base：node:24-slim + apt 系统依赖 + 运行期 ENV + 救援工具 + entrypoint ——
#     全部与 DSH_VERSION【无关】，被 buildkit 缓存；配合 CI 的 gha scope=base 缓存，
#     跨 tag 不再重跑这些层。`docker build` 默认出的仍是含 dsh 的完整镜像，行为不变。
#   - runtime：仅追加 npm/pre:pnpm install @deepseek-ai/dsh@${DSH_VERSION} 这一层。
#     若需显式只构建 base：`docker build --target base ...`。
# ============================================================================

# syntax 声明让 BuildKit 支持 cache mount（#5 npm 下载缓存）。buildx 自带较新 buildkit，
# 但显式声明可让老 buildkit 也正确解析。
# syntax=docker/dockerfile:1.7

FROM node:24-slim AS base

# 可选 apt 镜像源（国内构建加速）：传 --build-arg APT_MIRROR=mirrors.aliyun.com 启用；
# 默认空即用 debian 官方源。对 Debian 12 (bookworm) 的 sources.list 类型自动适配。
ARG APT_MIRROR=

# DSH 运行依赖：git、ca-certificates（HTTPS）、tzdata（时区）、socat（端口转发）、openssh-client（容器内 ssh 出去）
# socat 用途（勿删）：dsh web 刻意只监听 127.0.0.1:3081
# （--host 0.0.0.0 被官方安全拒绝），socat 把外部 0.0.0.0:3080 转发到 127.0.0.1:3081。
RUN if [ -n "$APT_MIRROR" ]; then \
        if [ -f /etc/apt/sources.list.d/debian.sources ]; then \
            sed -i "s|deb.debian.org|${APT_MIRROR}|g; s|security.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources; \
        elif [ -f /etc/apt/sources.list ]; then \
            sed -i "s|deb.debian.org|${APT_MIRROR}|g; s|security.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list; \
        fi; \
    fi \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        git \
        ca-certificates \
        tzdata \
        socat \
        openssh-client \
    && rm -rf /var/lib/apt/lists/*

# npm 全局前缀改到 /opt/dsh：该目录整体挂载到宿主机卷，
# 避免挂载 /usr/local 遮蔽镜像内的 node/npm 命令
ENV NPM_CONFIG_PREFIX=/opt/dsh
ENV PATH=/opt/dsh/bin:$PATH

# 数据根目录：DSH 所有用户数据（会话/配置/插件/记忆库）
ENV DSH_HOME=/data/dsh

# 原生插件绑定缓存必须落在【可执行】文件系统上（真机故障修复 2026-09-17）。
# node-addon-native-custom-loader（node-addon-require-builtin 的加载器）会把 .node 绑定
# 复制到 $TMPDIR/node-addon-native-custom-loader-<uid>/native-cache/ 再 dlopen。Docker 的
# tmpfs（含本仓库 compose 的 /tmp）默认 noexec，dlopen 会以
#   "failed to map segment from shared object"
# 失败 → 绑定不可用 → dsh-app-boot 装不上 profile 解析 hook（loader.internal 为空）→
# 所有第三方插件 ERR_MODULE_NOT_FOUND → web profile 启动失败 → 自愈耗尽 → 进 lifeboat。
# 这里直接禁用该缓存，让绑定从 /opt/dsh（挂载卷，可执行）原路径加载：
# 既不依赖 /tmp 可执行，也不额外写盘。Dockerfile 层兜底 + compose 的 tmpfs exec 双保险。
# （如需保留缓存语义，可改用 NARB_NATIVE_CACHE_DIR 指向卷内可执行目录。）
ENV NARB_DISABLE_NATIVE_CACHE=1

# 临时文件根目录：从 tmpfs /tmp 迁到数据卷（真机故障修复 2026-09-20）。
# 【问题】compose 的 `read_only:true` 让 /tmp 只能用 tmpfs，而它是**内存硬上限** —— 本仓库
#   取 128m（compose 的 tmpfs 行）。dsh 做临时任务/验证测试时会写三类产物，全部走
#   os.tmpdir()（即 /tmp），单次大输出就能撞满 128m：
#     - dsh-spill-local      工具输出超预算后溢出（读大文件/大范围搜索的典型结果）
#     - dsh-subprocess-local 被托管命令的输出 spool（构建/测试输出动辄几十上百 MB）
#     - dsh-workspace-changes 工作区变更捕获
#   更糟的是三者的回收都很弱：spill-local 只在**启动时**扫一次、且默认只清 30 天前的
#   （cleanupPeriodDays 默认 30）；subprocess 的清理只在进程退出时 rmdirSync（非空目录删不掉，
#   代码自己注明 "retained ... until an external cleanup"）。于是产物只增不减。
# 【对策】TMPDIR 指向数据卷 —— os.tmpdir() 在 Node 里尊重 TMPDIR，三个模块会自动跟随，
#   不需要改上游一行代码；空间上限从"128m 内存"变成"宿主机磁盘"。回收交给 `rescue clean`
#   （见 librescue.sh 的 rescue_clean_tmp）：dsh 自身的清理时机不可靠，故由救援命令兜底。
# 【为何 /tmp 的 tmpfs 不能撤】原生插件绑定要 dlopen，需要 exec —— 撤掉 tmpfs 会让
#   read_only 下的 /tmp 不可写而直接起不来（真机教训见上一条 ENV 的注释）。TMPDIR 迁移后
#   /tmp 只剩少量系统级 mktemp，故 compose 的 128m 保持不动即可。
# 注意：目录不在这里创建 —— /data/dsh 是运行期挂载卷，镜像层里 mkdir 会被卷覆盖掉，
#   实际由 entrypoint 首启整备（属主 + 权限）负责建出来。
ENV TMPDIR=/data/dsh/tmp

# 时区（可用 .env 覆盖）
ENV TZ=Asia/Shanghai

# ============================================================================
# 非 root 运行用户（容器安全加固）
#
# 【运行模型】root 启动 → 首启初始化 → setpriv 降权
#   - 镜像**不设** `USER 1000`：entrypoint 仍需以 root 完成两类特权操作，
#        ① 首启把镜像内 /opt/dsh-seed 复制进宿主 bind mount 的 /opt/dsh（卷可能 root 属主）；
#        ② 把三个挂载卷（/opt/dsh、/data/dsh、/workspace）chown 给运行用户。
#   - 初始化完成后，entrypoint 用 `setpriv --reuid=1000 --regid=1000 --init-groups`
#     降权到 node 用户（uid 1000），再启动 socat / 监督循环 / dsh web。dsh 及全部子进程
#     （agent、npm/pnpm 升级、rescue 快照/自愈）都以 uid 1000 运行，非 root。
#   - 保留 docker exec 的 root 运维通道（升级、修复脚本），但容器常驻进程非 root。
# 【运行用户】直接复用 node:24-slim 镜像自带的 `node` 用户：uid=1000 gid=1000。
#   它天然契合"uid 1000:1000 = 多数 NAS/宿主首个非 root 用户"，对 bind mount 属主最友好；
#   且无需新建用户（node 镜像已自带）。entrypoint 用 setpriv 降权到 uid 1000 运行。
# 【USER_UID/USER_GID】纯**运行时**环境变量（compose 的 environment 注入），不是 build-arg：
#   镜像刻意不自建用户，而是直接复用 node:24-slim 自带的 `node` 用户（uid 1000 gid 1000），
#   由 entrypoint 在首启时把三个挂载卷 chown 到该 uid 再降权。
#   故这里**不再声明** ARG USER_UID/USER_GID —— 曾经声明过但从未被任何指令消费（死参数），
#   却让文档误以为"必须与构建参数一致"，属于误导。
#   覆盖方式：在 .env 里设 USER_UID/USER_GID（仅当宿主卷属主不是 1000 时才需要；
#   不设即 1000，与 node 用户一致）。注意该 uid 最好能在容器 /etc/passwd 里查到，
#   否则 entrypoint 会退化为"不带附加组"降权（见 entrypoint 第 ⑥ 步）。
# ============================================================================

WORKDIR /workspace
EXPOSE 3080

# 救援工具集（librescue + probe + 命令入口 + lifeboat 模板）
# Docker 的 COPY <src> 为目录时只复制其【内容】到目标、不保留目录本身；故先 mkdir 目标目录、
# 再以 <dir>/. 结尾复制，确保内容落在 /opt/dsh-rescue/lifeboat.tmpl/ 子目录（LIFEBOAT_TMPL 语义）。
# 注：HMR 关闭用的 launcher 叠加层（hmr-off.yml）已于 2026-09-30 移除，本项目不再干预 HMR。
COPY scripts/librescue.sh scripts/probe-ready.js scripts/diagnose.js scripts/report.js scripts/logtag.js scripts/logtee.js scripts/rescue-supervise.sh scripts/rescue scripts/vercmp.sh scripts/remote-setup.sh /opt/dsh-rescue/
RUN mkdir -p /opt/dsh-rescue/lifeboat.tmpl
COPY scripts/lifeboat.tmpl/. /opt/dsh-rescue/lifeboat.tmpl/
ENV LIFEBOAT_TMPL=/opt/dsh-rescue/lifeboat.tmpl
# 消除对【构建机 umask】的隐式依赖：COPY 保留源文件权限，而 umask 077 的构建环境会让这些资产
# 在镜像内变成 0600 root —— dsh/rescue 以 uid 1000 运行时根本读不到它们。
# （真机实测 2026-09-18：某资产落到 0600 后被调用方拒绝，加固静默失效；而本地单测全绿
#   —— git 只记录 644/755，正常 umask 下 checkout 出来恰好可读，问题只在 umask 收紧的构建机上出现。）
# 故统一放开读权限：+x 只给需要执行的那三个，其余（含今后新增的资产）一律 a+r。
# 注意：这些说明必须写在 RUN 之前 —— RUN 的续行里出现 # 会被 shell 当注释，吞掉其后的命令。
RUN sed -i 's/\r$//' /opt/dsh-rescue/librescue.sh /opt/dsh-rescue/probe-ready.js /opt/dsh-rescue/diagnose.js /opt/dsh-rescue/report.js /opt/dsh-rescue/logtag.js /opt/dsh-rescue/logtee.js /opt/dsh-rescue/rescue-supervise.sh /opt/dsh-rescue/rescue /opt/dsh-rescue/vercmp.sh /opt/dsh-rescue/remote-setup.sh /opt/dsh-rescue/lifeboat.tmpl/package.json /opt/dsh-rescue/lifeboat.tmpl/cordis.patch.yml \
    && chmod +x /opt/dsh-rescue/rescue /opt/dsh-rescue/probe-ready.js /opt/dsh-rescue/librescue.sh \
    && chmod a+r /opt/dsh-rescue/* /opt/dsh-rescue/lifeboat.tmpl/* \
    && ln -sf /opt/dsh-rescue/rescue /usr/local/bin/rescue

COPY scripts/entrypoint.sh /usr/local/bin/dsh-entrypoint
RUN chmod +x /usr/local/bin/dsh-entrypoint \
    && sed -i 's/\r$//' /usr/local/bin/dsh-entrypoint   # 兼容 Windows 开发的 CRLF 换行

ENTRYPOINT ["dsh-entrypoint"]

# 健康检查：探测 dsh 内部端口 3081（探测 socat 的 3080 会误报健康）。
# 与 rescue 同判据（都连 127.0.0.1:3081）；差异仅在放弃时限。start-period 仅 docker run 直用（不经 compose）时生效；
# 用 docker-compose 时其 healthcheck【覆盖】本值（compose 默认 start_period 300s，更宽松容首启冷启动+复制 seed）。
# 口径：rescue 探测窗口 RESCUE_START_TIMEOUT(默认 120s) 针对每轮 dsh 进程 readiness，须 < docker 放弃时限(300s)，
# 否则 rescue 会先于 docker 放弃而误回滚一个仍在正常冷启动的 dsh。构建时已预装 dsh，复制 seed 秒级。
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=5 \
  CMD node -e "require('net').connect(3081,'127.0.0.1').on('connect',()=>process.exit(0)).on('error',()=>process.exit(1))"

# ============================================================================
# runtime stage —— 唯一的"版本相关"层：预装 dsh + pnpm 到 /opt/dsh-seed
#
# base 里 apt/ENV/scripts/entrypoint 全部与 DSH_VERSION 无关，被 buildkit 缓存；
# runtime 仅追加这一层。换 DSH_VERSION 时只有本层重做（配合 CI 的 gha scope=base
# 缓存，base 层跨 tag 命中，不发版期间不重跑 apt ~31s）。
#
# `docker build`（无 --target）默认出 runtime = 完整含 dsh 镜像，行为与拆分前一致。
# ============================================================================

FROM base AS runtime

# 构建时锁定的 dsh / pnpm 版本。用 build-arg 覆盖即可换版本：--build-arg DSH_VERSION=1.2.3
#
# 【为什么不用 latest】npm 的 dist-tag 是发布者手动指定的别名，**不会自动前进**。
# 当前三个 tag 的实测指向（2026-12-17 核对 npm dist-tags）：
#   latest -> 0.3.0-rc.3
#   next   -> 0.3.0-rc.3
#   alpha  -> 0.3.0-alpha.1 （预览线；0.2.3 那条线只有 alpha、没有 rc）
# 本镜像本轮仍锁定 0.3.0-rc.2：本次只修复认证插件 seed 与 DSH 0.3.0 的 WebSocket
# 兼容问题（见下方 REMOTE_PLUGIN_VERSION），不夹带 DSH 本体升级；升级 DSH 需另做
# 一轮逐契约适配与真机核对。
# 注：0.2.3 数字段**只有 alpha**（0.2.3-alpha.1..4），从未发布 rc；上游直接跳到 0.3.0
#     并出了 rc.1 / rc.2。所以本次是**跨数字段**升级（0.2.2 → 0.3.0），不是同线小步。
# 用 latest 会带来两个真问题：
#   1) 与 docker-compose.yml 的默认值不一致 —— 不传 DSH_VERSION 时，
#      docker build 与 docker compose build 会产出不同 dsh 版本的镜像；
#   2) 默认值随 npm 上的 tag 变动而静默漂移，同一份 Dockerfile 在不同时间构建出不同版本。
# 故这里钉死一个显式版本；要升级就改这一处，或在 compose/.env 里传 DSH_VERSION 覆盖。
# 注意：rc/alpha 版本必须写全版本号 —— 别指望 latest 能解析到它们（本轮 latest 恰好就是
# rc.5，但那只是"这一段时间"的状态，下次上游前进后 latest 就会指向别处）。
#
# 【为什么是 0.3.0-rc.2】（本次是**跨数字段升级**：0.2.2 → 0.3.0，中间跨过整个 0.2.3）
#   上一轮锁的是 0.2.2-rc.5。上游随后走了这样一条线：
#     0.2.3-alpha.1..4（**从未发布 rc**） → 0.3.0-alpha.1 → 0.3.0-rc.1 → 0.3.0-rc.2
#   所以本轮不是同线小步，而是**跨数字段**的大升级：0.2.3 那条 alpha 线整个被跳过，
#   0.3.0 的 alpha.1 / rc.1 也一并包含进来（核对范围 = rc.5 → 0.3.0-rc.2 全量）。
#   · ✅ **0.3.0-rc.2 是上一轮发布时的 `latest`（也是 `next`，现已推进到 rc.3）** ——
#     本轮不跟随；锁定的仍是经过上轮完整核对与真机验证的 rc.2。
#   · **--public-url 仍在**：chunk 名与历次**完全相同**（public-url-D_dMK-yI.js），
#     parsePublicUrl 仍在 dsh-web-app 的 startup.js / index.js；真实启动实测打印带 token 的
#     地址。跟随新版**不会失去**本项目长期依赖的那项能力。
#   逐契约核对结论（完整分析见 docs/analysis/2026-12-16-dsh-0.3.0-rc.2-适配分析.md）：
#   · ✅ **无会话/设置数据换代**（这一点对跨数字段升级最关键）：SESSION_FORMAT_VERSION
#     两版**均为 4**、迁移包集合完全相同（catalog + v0-to-v1..v3-to-v4，无新增）
#     → 本次**无需备份会话**。与 0.1.6→0.1.7 那次的「V3→V4 单向迁移、必须备份」性质不同。
#     ⚠ 仍要留意存储实现换了：渲染里 `session` 条目从 dsh-session 换成了 dsh-session-store，
#     且新增 dsh-session-persistence-sqlite 等包；但默认持久化后端仍是 jsonl
#     （session-persistence-jsonl，root=dshHomePath('sessions')，与旧版同），故数据可读。
#   · hmr 条目**逐字节相同**；nodeLinker: hoisted 未变；CLI 透传计数 2（用 bin*.js 通配，
#     bin.js 自 rc.3 起已拆成哈希分块）；--dump-config 可用；--patch 叠加层语义未变
#     （对既有 settings 行实测生效）。settings 行仍在渲染中（行号 63 → 68，因上游新增条目）。
#   · ⚠ **RETIRED_BUNDLES 从 2 项扩到 4 项**（定义变成多行数组，旧的单行正则 grep 会匹配不到
#     —— 别误判成被删除）：新增 `dsh-personalized-recommendations` 与
#     `dsh-deepseek-chat-import`。本项目对 4 项**均零引用**（仅 CHANGELOG 文档提及），
#     故零影响。注意 `deepseek-chat-import` 虽被标为 retired bundle，但仍由 dsh-web-app 的
#     patch 装载为普通条目（两者不冲突：retired 只影响 profile 的 bundle 列表）。
#   · 包级 **+60 / −9**（338 → 389）。新增 60 个里**只有 31 个会真正装载**（在
#     dsh-base / dsh-web-app 的 bundle patch 里有 name: 条目），其余 29 个是可选/实验 bundle。
#     移除 9 个中**有 6 个曾被装载**，已逐个查替代关系（见下）。
#   · ⚠ **移除 6 个曾装载包，全部确认是重构/改名，不是能力丢失**：
#     - dsh-tool-executor-native → dsh-tool-registry-native（描述对照：Native tool execution
#       plugin → Native tool registry plugin）
#     - dsh-tool-executor-ptc → dsh-tool-registry-ptc（描述逐字相同）
#     - dsh-tool-office → dsh-tool-document（描述逐字相同："Model-facing Office tools..."）
#     - dsh-tool-working-directory → dsh-working-directory-context（读/改工作目录 → 运行时上下文）
#     - dsh-client-ui-settings-plugins → dsh-client-ui-slots / ui-primitives / ui-react
#       （设置面板插件页被 UI 基础库重构吞并）
#     - dsh-client-ui-settings-plugin-inventory → 同上（并入新 UI 基座）
#     另 3 个移除包（dsh-cua-bundle / dsh-personalized-recommendations / libreoffice-kit-wasm）
#     在 rc.5 **本来就没被装载**，故零影响。
#   · ✅ **渲染配置差异 270 行**（1287 → 1419 行，条目 **310 → 353**，新增 52 / 移除 9 / 净 +43）。
#     其中约 40 行**只是 YAML 引号风格变化**（上游把 `!!js '...'` 统一成 `!!js "..."`，
#     语义等价），其余是真实条目变化（含大量 UI/exec-host/session 新组件与 0.3.0 新功能）。
#     本项目对全部变化条目**引用数均为 0**。
#   · **GUI 认证行为与历次一致**（无新增变化）：裸访问 401、带 token 303 下发 cookie、
#     cookie 访问 200、未认证 API 403 —— 四项实测与 rc.5 完全相同。新增的
#     dsh-host-authentication-token / dsh-deepseek-auth / dsh-cli-account 等认证相关包
#     已装载但行为不改变既有的 token 门控（实测确认）。用户访问指引**不需要变更**。
#     健康检查仍不受影响（HEALTHCHECK 是 TCP 探测；probe-ready.js 的 L2 明确
#     "任何状态码都算 HTTP 栈就绪"，L4 四个失败标志都不匹配 401 正文）。
#   · ✅ **本项目核心耦合点（认证插件注入链路）已端到端实测**：profile bundles 加
#     @xgone/dsh-remote + cordis.patch.yml 写 `- id: remote` 覆盖 config，插件段与
#     alpha.4 / rc.2 / alpha.2 / rc.1 / rc.3 / rc.5 **七方逐字节一致**（8 行 / 163 字节）；
#     真实启动带 cookie 访问 200、未认证 API 仍在远端插件门控下 403。
#   ⚠ 注意 DSH_PUBLIC_URL_MIN_VERSION 是**能力起点**、与本 ARG 语义不同，**不跟着升**
#     （见 scripts/librescue.sh 的说明）。
ARG DSH_VERSION=0.3.0-rc.2
# pnpm 同样钉死：latest 会在不同时间解析到不同版本（实测 2026-09-22 为 12.5.1，
# 2026-12-17 为 12.29.0），与 DSH_VERSION 的漂移风险同理 —— 同一份 Dockerfile
# 不该构建出不同的 pnpm。要升级改这一处，或构建时传 --build-arg PNPM_VERSION=<版本>。
ARG PNPM_VERSION=12.29.0

# 默认安装的认证插件（@xgone/dsh-remote）版本。
# 【为什么要钉死】与 DSH_VERSION 同理：插件随上游发布漂移，同一份 Dockerfile
#   会在不同时间构建出不同插件版本。更要紧的是，本插件承担**默认访问控制**（见
#   README 的「默认账号」一节），它的行为变更直接影响已部署实例的登录口径。
# 【为什么是 0.4.5】DSH 0.3.0 的 webserver upgrade handler 新增第 4 个参数
#   `admission.peer`；0.3.5 的 wrapUpgrade 只接收/转发前 3 个参数，导致
#   `/api/remote.mux` 建连后立即被 `1001 peer left` 关闭，Web UI 一直卡在
#   加载/重连。0.4.5 转发 peer，并适配 0.3.0 的 fallback seat / resource 路由。
#   它同时提供 DSH 0.3 的「受信任主机」设置；现有 --trusted-host 启动参数仍有效。
# 要升级改这一处，或构建时传 --build-arg REMOTE_PLUGIN_VERSION=<版本>。
# 置空（--build-arg REMOTE_PLUGIN_VERSION=）可构建「不带该插件」的镜像：
#   entrypoint 检测不到镜像内的插件缓存时会跳过默认安装，回到内网直连模式。
ARG REMOTE_PLUGIN_VERSION=0.4.5
# 插件包名。单独抽成 ARG 便于换用 fork / 私有镜像源；entrypoint 侧靠
# /opt/dsh-remote-seed 的存在与否判断「镜像要不要默认装」，而不是靠包名。
ARG REMOTE_PLUGIN_NAME=@xgone/dsh-remote

# 预装 dsh + pnpm 到 /opt/dsh-seed（非挂载路径，运行时不被卷遮蔽）。
# entrypoint 在挂载卷 /opt/dsh 为空时，把 seed 整体复制过去 → 首次启动即就绪、离线可用、版本固定。
# 升级仍走 docker exec npm install -g @deepseek-ai/dsh@<新版本> 覆盖到 /opt/dsh。
# 用临时 NPM_CONFIG_PREFIX 覆盖上面的 ENV，让安装落进 seed 而非 /opt/dsh（/opt/dsh 留给运行时挂载）。
# --mount=type=cache,target=/root/.npm：把 npm 缓存挂到 /root/.npm（构建期 cache mount）。
#   ① 同一/相近 DSH_VERSION 重复构建时已下载的 tarball 命中缓存，缩短网络等待（基线实测 npm 层 ~106s，
#      下载占大头）；配合 CI 的 gha scope=base 缓存，跨发版也能复用其内容。
#   ② /root/.npm 被 cache mount 挂载覆盖，**其内容不写入镜像层**——所以这里【不做】 rm -rf /root/.npm：
#      镜像已天然不含 npm 缓存（原修剪目的由 cache mount 实现），在 RUN 里删反而因挂载忙报错。
# 失败重试一次：npm registry 的瞬时故障（超时 / 连接重置 / 5xx）不该让整条发布流水线红灯，
# 而 buildx 只回传最后一行错误 —— 重试既提高成功率，也让失败时日志里能看到两次尝试。
RUN --mount=type=cache,target=/root/.npm \
    NPM_CONFIG_PREFIX=/opt/dsh-seed \
    npm install -g @deepseek-ai/dsh@${DSH_VERSION} pnpm@${PNPM_VERSION} \
    || (echo '[seed] npm install failed (attempt 1); retrying once' && sleep 5 \
        && npm install -g @deepseek-ai/dsh@${DSH_VERSION} pnpm@${PNPM_VERSION})

# ============================================================================
# 默认认证插件（@xgone/dsh-remote）的**离线 seed**
#
# 【为什么预装而不是 container 内 `dsh plugin add`】
#   `dsh plugin --profile web add <包>` 走 pnpm 装进 profile 的 node_modules —— 需要联网。
#   而本项目的核心承诺是「首次启动即就绪、离线可用」（seed 机制就是为此存在）。首启再联网
#   装插件会让「拉不到 npm registry 的 NAS/内网」直接退化成无认证的裸奔部署，且首启耗时
#   从秒级变成分钟级（还要撞 RESCUE_START_TIMEOUT）。
#   故这里把插件**以 pnpm 可识别的形式**预置进镜像的独立目录 /opt/dsh-remote-seed，
#   由 entrypoint 首启复制进 profile 并登记到 manifest —— 全程离线。
#
# 【为什么装两份】profiles 有两类消费方，缺一不可：
#   ① profile 的 node_modules —— DSH 的 profile 插件解析锚点之一，插件本体由此被 import；
#   ② profile 的 pnpm 元数据（package.json/lockfile）—— `dsh plugin list/remove` 读它，
#      缺失会让插件在插件市场里"看起来没装"，用户无法用 CLI 正常卸载。
#   本步骤先在一个**临时 profile**里用真实的 pnpm 装一遍（产出带 lockfile 的完整树），
#   再把 node_modules 与 pnpm 元数据整体搬进 /opt/dsh-remote-seed。这样产物与
#   `dsh plugin add` 的结果同构，entrypoint 只需复制文件、无需联网。
#
# 【为什么用 pnpm 而非 npm】DSH 的 profile 用 pnpm 管理（profile 下自带
#   pnpm-workspace.yaml，nodeLinker: hoisted）。用 npm 装出的扁平树缺 pnpm 的 lockfile，
#   `dsh plugin` 后续操作会试图重新解析依赖（要么联网、要么报错），故必须同构。
#
# 【容器内首次启动的离线保证】entrypoint 直接复制这份 seed、无需联网。
# 若用户显式改包名/版本（REMOTE_PLUGIN_NAME / REMOTE_PLUGIN_VERSION），这里照装；
# 版本置空则整个 RUN 变成 no-op，镜像不带插件（entrypoint 自动回到无认证直连模式）。
#
# ⚠ 实现注意（勿把注释写回下面的 RUN 续行里）：RUN 的续行中 `#` 会被 shell 当注释，
#   吞掉其后的命令 —— 本仓库既有教训见上方 /opt/dsh-rescue 的同类注释，且
#   scripts/t/test-dockerfile-hygiene.sh 有专门的门禁（awk 状态机）盯着这一点。故所有说明写在 RUN 之上。
#
# 步骤：① 临时 profile 里用镜像内 pnpm 真装 → ② 搬运 node_modules + 三个元数据文件
#       → ③ 断言插件本体与 bundle 入口在位（静默装歪会让容器复制出一棵起不来的树，
#          而那时已进入启动流程、排查成本极高；构建期断言最便宜）
#       → ④ chmod -R a+rX 消除对构建机 umask 的隐式依赖（同 /opt/dsh-rescue 的既有教训）
#
# nodeLinker 必须与 DSH 自己写进 profile 的一致（dsh-app-boot 的 PROFILE_PNPM_WORKSPACE 是
# nodeLinker:hoisted）。用 pnpm 默认的 isolated 会装出 symlink -> .pnpm 的树，搬到 profile 后
# 一旦 .pnpm 结构有偏差就留下悬空链接（本项目在 .dsh-module-fallback 上已踩过同类事故）。
#
# 两个 cache mount：npm 用 /root/.npm，**pnpm 用 /root/.pnpm-store**。
# 实测（2026-09-29）：pnpm 的内容寻址存储默认落在 `$HOME/.local/share/pnpm/store`，
# 与 npm 的缓存目录**不是同一个**。只挂 /root/.npm 时，pnpm 的 store 会被写进镜像层
# （白占几十 MB，且下次构建无法复用）。显式用 --store-dir 指到 cache mount，两个目的都达成。
# 另注：pnpm 的 node_modules 是从 store **硬链接**出来的，store 与目标必须同一文件系统 ——
# cache mount 与 /tmp 都属构建容器内同一 FS，故成立。
#
# ⚠⚠ pnpm 必须用【绝对路径】调用（真机事故 2026-09-30，tag v0.6.0-dsh-0.2.0-rc.2 构建失败）：
#   上面那个 npm 层把 dsh 与 pnpm 一起装进了 **/opt/dsh-seed**（它用行内 NPM_CONFIG_PREFIX
#   覆盖了 ENV NPM_CONFIG_PREFIX=/opt/dsh），而 `ENV PATH=/opt/dsh/bin:$PATH` 指向的是
#   /opt/dsh —— 那是留给**运行时挂载卷**的路径，**不含 /opt/dsh-seed/bin**。
#   于是这里裸写 `pnpm` 直接 exit 127（command not found），构建在该层中断。
#   教训：本仓库对 seed 内可执行文件一律用绝对路径（entrypoint 的 /opt/dsh-seed/bin/dsh、
#   /opt/dsh-seed/bin/pnpm，rescue 的 /opt/dsh-seed/bin/dsh 都是这么写的）；
#   只有构建期的 `npm install` 能靠 NPM_CONFIG_PREFIX 行内覆盖生效，`pnpm` 没有这层间接性。
#   （不改全局 PATH 而用绝对路径：改 PATH 会波及后续所有层与运行期行为，副作用大得多。）
# ============================================================================
RUN --mount=type=cache,target=/root/.npm \
    --mount=type=cache,target=/root/.pnpm-store \
    set -eux; \
    if [ -z "$REMOTE_PLUGIN_VERSION" ]; then \
        echo '[seed] REMOTE_PLUGIN_VERSION empty -> building WITHOUT the default auth plugin'; \
        mkdir -p /opt/dsh-remote-seed; \
        exit 0; \
    fi; \
    staging=/opt/dsh-remote-seed; \
    tmp_profile=/tmp/remote-seed-profile; \
    pnpm_bin=/opt/dsh-seed/bin/pnpm; \
    if [ ! -x "$pnpm_bin" ]; then \
        echo "[seed] FATAL: $pnpm_bin is missing or not executable." >&2; \
        echo "[seed]   pnpm is installed by the previous RUN under NPM_CONFIG_PREFIX=/opt/dsh-seed," >&2; \
        echo "[seed]   which is NOT on PATH (PATH points at /opt/dsh, the runtime volume path)." >&2; \
        echo "[seed]   Check that PNPM_VERSION is non-empty and that the previous RUN succeeded." >&2; \
        ls -l /opt/dsh-seed/bin >&2 2>&1 || true; \
        exit 1; \
    fi; \
    rm -rf "$staging" "$tmp_profile"; \
    mkdir -p "$staging" "$tmp_profile"; \
    printf '{\n  "name": "dsh-remote-seed",\n  "private": true,\n  "dependencies": {}\n}\n' > "$tmp_profile/package.json"; \
    printf 'packages:\n  - .\n\nnodeLinker: hoisted\nautoInstallPeers: false\n' > "$tmp_profile/pnpm-workspace.yaml"; \
    cd "$tmp_profile"; \
    export NPM_CONFIG_CACHE=/root/.npm; \
    "$pnpm_bin" add --store-dir /root/.pnpm-store --ignore-scripts "$REMOTE_PLUGIN_NAME@$REMOTE_PLUGIN_VERSION" \
        || (echo '[seed] pnpm add for default plugin failed (attempt 1); retrying once' && sleep 5 \
            && "$pnpm_bin" add --store-dir /root/.pnpm-store --ignore-scripts "$REMOTE_PLUGIN_NAME@$REMOTE_PLUGIN_VERSION"); \
    cp -a "$tmp_profile/node_modules" "$staging/node_modules"; \
    cp -a "$tmp_profile/package.json" "$staging/package.json"; \
    for f in pnpm-lock.yaml pnpm-workspace.yaml; do \
        if [ -f "$tmp_profile/$f" ]; then cp -a "$tmp_profile/$f" "$staging/$f"; fi; \
    done; \
    test -f "$staging/node_modules/$REMOTE_PLUGIN_NAME/package.json"; \
    test -f "$staging/node_modules/$REMOTE_PLUGIN_NAME/cordis.patch.yml"; \
    node -e "const p=require('$staging/node_modules/$REMOTE_PLUGIN_NAME/package.json'); if(!p.dsh||!p.dsh.bundle||!p.dsh.bundle.patch) throw new Error('not a DSH bundle: '+p.name); console.log('[seed] default plugin', p.name+'@'+p.version, 'bundle patch:', p.dsh.bundle.patch)"; \
    chmod -R a+rX "$staging"; \
    rm -rf "$tmp_profile"; \
    echo '[seed] default auth plugin staged at /opt/dsh-remote-seed'
