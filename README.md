# MCServerInstaller

把 `install.sh` 单独放到 Linux 或 WSL 的目标目录，使用普通用户运行。需要 Python 3.8+、可联网的 Java 和系统 CA 证书。无需 pip、jq 或其他项目文件。

```sh
sh install.sh
```

输入 Minecraft 正式版版本号（从 1.17 起，输入 `?` 查看列表），再选原版、Forge、Fabric、NeoForge 或 Paper。脚本根据 Mojang 元数据检查 Java 主版本。没有合适的 Java 时，可以输入已安装的 Java 可执行文件绝对路径。脚本不安装 Java。

确认 Minecraft EULA 后，脚本在自身旁边新建目录，如 `fabric-1.21.1/`。重名时加 `-2`、`-3` 等后缀。首次运行用 `--initSettings` 生成当前版本的默认配置并退出，然后导入本地文件。安装完成后，使用输出的命令正式开服。

```sh
./fabric-1.21.1/start.sh
```

## 修改 server.properties 询问项

在 `install.sh` 开头搜索 `PROPERTY_PROMPTS`。把需要的行加在大括号内，或去掉内置示例前的 `#`。每行末尾保留逗号。

```python
PROPERTY_PROMPTS = {
    "server-port": (1, 65535),
    "allow-flight": bool,
    "online-mode": bool,
    "enforce-secure-profile": bool,
    "white-list": bool,
    "max-players": (1, 1000),
    "motd": str,
    "difficulty": ["peaceful", "easy", "normal", "hard"],
}
```

- `bool` 接受 true/false、y/n、yes/no、1/0。
- `(最小值, 最大值)` 限定整数，两端均可取。这里的 1000 是示例上限，可以自行调整。
- `str` 接受单行文本，保留大小写，中文等字符自动写成 Java Unicode 转义。
- 列表限定可选值。输入不区分大小写，写入使用列表中的拼写。

按配置顺序提问。回车保留原值。只询问首次生成的文件里存在的键，导入文件里多出的旧键也会保留。导入文件缺少支持的键时，明确输入值才会补写。关闭 `online-mode` 前请确认代理认证和防火墙已正确配置。

## 同级文件

以下项目均可选。只使用可信的模板、JVM 参数、模组和认证插件。

```text
install.sh
server.properties
user_jvm_args.txt
config/
mods/
world/
authlib-injector-1.2.8.jar
start.sh.template
```

配置和模组复制进新目录，保留源文件。找不到 `user_jvm_args.txt` 时默认写入 `-Xms2G` 和 `-Xmx2G`。请根据机器内存调整。初始化阶段不加载本地模组、代理、JVM 参数或模板环境变量，正式启动时生效。

将停服后的存档放在同级 `world/` 下（例如 `world/level.dat`）。安装时会递归复制到新服务器的 `world/`，保留源存档。若 `server.properties` 指定了其他 `level-name`，脚本会提醒你核对目录名，保留原配置。

### 启动模板

按 `start.sh.template`、`start.sh`、`run.sh` 的优先级寻找第一个文件。模板只放一条 Java 命令，可加注释、shebang、环境变量前缀和反斜杠续行。不要写 shell 变量展开、管道、重定向或多条命令。示例可直接用作 `start.sh.template`。

```sh
LANG=zh_CN.UTF8 /usr/lib/jvm/java-{VERSION}-openjdk-amd64/bin/java -javaagent:{AUTHLIB}=https://skin.mualliance.ltd/api/union/yggdrasil @user_jvm_args.txt {SERVERJAR} nogui
```

- `{VERSION}` 触发 Java 主版本询问。未提供模板时使用 PATH 中的 java，也可以设置 `MCSI_JAVA` 指定可执行文件。
- `{SERVERJAR}` 或 `{$SERVERJAR}` 占一个独立参数。原版、Fabric、Paper 替换为 `-jar 文件名`，Forge 和 NeoForge 自动使用 `@libraries/.../unix_args.txt`。
- `{AUTHLIB}` 也可以写成具体的 `authlib-injector-1.2.8.jar`。优先匹配同名文件，只有一个候选时自动替换，多个候选且未匹配时提示选择。模板指定了插件但未找到文件时会提前停止。
- 模板未指定认证插件但发现了 JAR 时，可输入 Yggdrasil API 地址，回车仅复制 JAR。脚本不会自动切换认证模式。

## 下载与排错

- Forge 优先推荐版，NeoForge 优先稳定版。Forge 和 NeoForge 的 Maven 请求失败时自动改用 `https://maven.creeperhost.net`，并预下载清单中对应仓库的依赖。若从镜像获取安装器及其校验值，需要信任该镜像。校验失败会停止。设置 `MCSI_FORGE_MAVEN` 或 `MCSI_NEOFORGE_MAVEN` 可固定其他可信 HTTPS Maven 根地址。这个回退不涵盖 Mojang、Fabric、Paper、Modrinth 和安装器在清单之外发起的请求。
- Fabric 使用稳定版 Loader，可分别选择 Fabric API 和 FabricProxy-Lite。Modrinth 按 MC 版本及 Fabric 平台筛选，优先正式版并校验 SHA-512。通过 `fabric.mod.json` 识别已导入的模组，保留本地版本。请自行确认已有模组与新环境兼容。使用 FabricProxy-Lite 时还需配置与 Velocity 一致的转发密钥。
- Paper 需要联系网址或邮箱，随下载请求的 User-Agent 发送。可用 `MCSI_CONTACT` 预设。
- 失败时保留安装目录。查看 `install.log`（Forge 或 NeoForge）和 `init.log`。若首次提示缺少 server.properties，随后显示 Initialized 且成功生成配置，属于正常初始化。
- 在项目目录执行 `python3 tests/test_installer.py` 可运行离线回归测试。
