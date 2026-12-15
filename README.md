# opentelemetry-docs

Documentation for Alauda Container Platform Application Observability

## Documentation Dependencies

- Ensure that [Node.js](https://nodejs.org/en/) and [npm](https://www.npmjs.com/) are installed locally
- Use `yarn` to install dependencies

```bash
$ yarn install
```

- It's recommended to use [Visual Studio Code](https://code.visualstudio.com/) editor and install the [MDX](https://marketplace.visualstudio.com/items?itemName=unifiedjs.vscode-mdx) extension for document writing

## Documentation Quick Start

- `yarn dev`: Start the local development server, file modifications will update in real-time. (**Note:** Left navigation bar related modifications require restarting the service)
- `yarn build`: Build production environment code, static files will be generated in the `dist` directory after build completion
- `yarn serve`: Preview the built static files locally

## OTel 版本更新

### OTel 版本号更新

当 Alauda Container Platform Application Observability 发布新版本时，使用 `hack/update-otel-version.sh` 批量更新 `./docs/en/` 下所有 `.mdx` 文档中出现的旧版本号。脚本同时适用于 Operator 版本与 Collector 版本。

#### 用法

```bash
./hack/update-otel-version.sh [选项] <旧版本> <新版本>
```

选项：

| 选项              | 说明                                               |
| ----------------- | -------------------------------------------------- |
| `-n`, `--dry-run` | 只列出将要发生的替换（含文件名与行号），不写入文件 |
| `-h`, `--help`    | 显示帮助                                           |

版本号格式为 `X.Y.Z`，可带后缀，例如 `0.165.0`、`0.157.0-r1`、`0.165.0-rc.2`。

脚本按完整版本号做边界匹配，因此 Operator 版本与 Collector 版本可以独立更新，互不干扰：用 `0.165.0` 替换时不会命中 `0.165.0-rc.2`，用 `0.157.0` 替换时也不会命中 `0.157.0-r1`。

以下历史版本记录不会被替换：

- 兼容矩阵（`about/release-notes/compatibility-support-matrix.mdx`）与升级路径（`upgrading/index.mdx`）的表格行。新版本的行需要手工添加。
- 各版本的发布说明（`about/release-notes/v*.mdx`）。

#### 操作步骤

1. 确认文档中现有的版本号和新版本号。以 v2.1 → v2.2 为例：Operator 安装包版本 `0.157.0-r1` → `0.165.0-rc.2`，Operator 版本 `0.157.0` → `0.165.0`，Collector 版本 `0.158.0` → `0.165.0`。
2. 在仓库根目录先预览要改哪些地方：

   ```bash
   ./hack/update-otel-version.sh --dry-run 0.157.0-r1 0.165.0-rc.2
   ```

3. 确认无误后依次执行替换。带后缀的版本先替换：

   ```bash
   # Operator 安装包版本（CSV 名称、startingCSV 等）
   ./hack/update-otel-version.sh 0.157.0-r1 0.165.0-rc.2
   # Operator 版本
   ./hack/update-otel-version.sh 0.157.0 0.165.0
   # Collector 版本
   ./hack/update-otel-version.sh 0.158.0 0.165.0
   ```

   正式版发布后，把 rc 版本换成正式版本。Collector 镜像的 rc 编号与 Operator 不同，需要单独替换：

   ```bash
   # Operator
   ./hack/update-otel-version.sh 0.165.0-rc.2 <Operator 正式版本>
   # Collector 镜像（升级文档示例输出）
   ./hack/update-otel-version.sh 0.165.0-rc.1 <Collector 正式版本>
   ```

   脚本会自动查找 `./docs/en/` 下所有包含旧版本号的 `.mdx` 文件，并将其中的旧版本号全部替换为新版本号；运行结束后会输出被修改的文件列表。

   上游 GitHub 链接固定指向正式版本的 tag，不用 `main`。替换版本号时会一并更新，更新后确认链接可访问：

   - `apis/kubernetes_apis/opentelemetry-operator.mdx`：Operator 版本 tag（如 `blob/v0.165.0/`）。
   - `configuration/collector/*.mdx`：Collector 版本 tag，`opentelemetry-collector` 与 `opentelemetry-collector-contrib` 同号。组件版本以 `alauda-opentelemetry-collector` 仓库的 `manifest.yaml` 为准；个别组件是 `v1.x` 模块版本（如 `k8sattributesprocessor v1.4.0`），与同批发布的 `v0.x` tag 是同一提交，仍用 `v0.x` tag。

   Operator 与 Collector 旧版本号相同（如都是 `0.165.0`）而新版本号不同时，先执行的 Operator 替换会把 Collector 链接一起改掉，需手工改回 Collector 版本。

4. 使用 `git diff` 检查改动是否符合预期：

   ```bash
   git diff docs/en/
   ```

5. 发布新的小版本时，先完成上面的替换，再手写新版本的发布说明，并按新版本改写升级文档（`upgrading/upgrading-opentelemetry.mdx`）。顺序反过来的话，新写的“从旧版本升级”中的旧版本号会被脚本一并替换掉。
6. 本地运行 `yarn dev` 预览相关页面，确认渲染无异常。
7. 确认无误后提交改动并发起 PR。

> 提示：若想新增其它需要随版本一起更新的文件类型或目录，可直接编辑 `hack/update-otel-version.sh` 中的 `grep -r --include='*.mdx'` 与 `DOCS_DIR` 配置。

### Java 自动插桩镜像版本更新

使用 `hack/update-java-autoinstrumentation-version.sh` 批量更新 `./docs/en/` 下所有 `.mdx` 文档中的 `autoinstrumentation-java` 镜像版本。脚本支持官方 GHCR 镜像以及自建或镜像仓库地址。

```bash
./hack/update-java-autoinstrumentation-version.sh <旧版本> <新版本>
```

版本号格式为 `X.Y.Z`，可带上游镜像的 revision 后缀，例如 `2.34.0-1`。例如，将镜像版本从 `2.30.0` 更新为 `2.34.0-1`：

```bash
./hack/update-java-autoinstrumentation-version.sh 2.30.0 2.34.0-1
```

`configuration/instrumentation/correlating-logs-with-traces.mdx` 中的上游链接固定指向 tag，不用 `main`，脚本不会更新，需手工修改并确认可访问：

- Java（`opentelemetry-java-instrumentation`）：文档中 Java agent 镜像版本对应的 tag，如镜像 `2.34.0-1` 对应 `blob/v2.34.0/`。
- Node.js（`opentelemetry-js-contrib`）：Operator `versions.txt` 中 `autoinstrumentation-nodejs` 版本对应的元包 tag，如 `0.83.1-2` 对应 `tree/auto-instrumentations-node-v0.83.1/`。

### OTel 新版本内容同步更新

让 AI 读取当前版本到新版本更新的内容：

- https://github.com/open-telemetry/opentelemetry-operator/releases
- https://github.com/open-telemetry/opentelemetry-collector/releases
- https://github.com/open-telemetry/opentelemetry-collector-contrib/releases

然后分析当前文档是否有需要同步更新的部分，review 后执行更新。

### sites.yaml 更新

更新 [sites.yaml](./sites.yaml) 中的最新外链站点。
