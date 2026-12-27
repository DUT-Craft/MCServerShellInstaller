#!/bin/sh
# MCServerInstaller — keep stdin attached to the terminal for interactive use.
set -eu
command -v python3 >/dev/null || { echo '请先安装 Python 3.8+' >&2; exit 1; }
exec python3 -X utf8 -u -c "$(cat <<'PY'
import sys
if sys.version_info < (3, 8):
    sys.exit("请使用 Python 3.8 或更高版本。")

import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import time
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, urlopen
import xml.etree.ElementTree as ET
import zipfile

SCRIPT = Path(sys.argv[1]).resolve()
BASE = SCRIPT.parent
MANIFEST = "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
FABRIC = "https://meta.fabricmc.net/v2/versions"
NEO_ORIGIN = "https://maven.neoforged.net/releases"
FORGE_ORIGIN = "https://maven.minecraftforge.net"
MAVEN_FALLBACK = "https://maven.creeperhost.net"
UA = "MCServerInstaller/1.0 (interactive Linux server installer)"
JVM = "user_jvm_args.txt"
PROPS = "server.properties"

# 在此添加询问项。按书写顺序提问，只处理服务端实际生成的键。
PROPERTY_PROMPTS = {
    "server-port": (1, 65535),
    "allow-flight": bool,
    "online-mode": bool,
    "enforce-secure-profile": bool,
    "white-list": bool,
    # "max-players": (1, 1000),
    "motd": str,
    # "difficulty": ["peaceful", "easy", "normal", "hard"],
}


def ask(label, default=""):
    suffix = f" [{default}]" if default else ""
    return input(label + suffix + " > ").strip() or default


def yes(label, default=False):
    while True:
        value = ask(label + (" (Y/n)" if default else " (y/N)")).lower()
        if not value:
            return default
        if value in ("y", "yes", "true", "1", "是"):
            return True
        if value in ("n", "no", "false", "0", "否"):
            return False
        print("请输入 y 或 n。")


def fetch(url, dest=None, digest=None, size=None, ua=UA, timeout=45, attempts=3):
    """Stream to a temporary file, promote only verified downloads."""
    if not url.startswith("https://"):
        raise ValueError(f"拒绝非 HTTPS 下载地址 {url}")
    if dest:
        print(f"下载 {dest.name} …")
        tmp = dest.with_name(dest.name + ".part")
    for attempt in range(attempts):
        try:
            with urlopen(Request(url, headers={"User-Agent": ua}), timeout=timeout) as response:
                if not response.geturl().startswith("https://"):
                    raise ValueError("下载地址重定向到了非 HTTPS 站点")
                if not dest:
                    data = response.read()
                    if digest and hashlib.new(digest[0], data).hexdigest() != digest[1]:
                        raise ValueError("元数据校验失败")
                    return data
                check = hashlib.new(digest[0]) if digest else None
                with tmp.open("wb") as out:
                    for block in iter(lambda: response.read(1024 * 1024), b""):
                        out.write(block)
                        if check:
                            check.update(block)
                if size is not None and tmp.stat().st_size != size:
                    raise ValueError("文件大小不匹配")
                if check and check.hexdigest() != digest[1].lower():
                    raise ValueError(f"{digest[0]} 校验失败")
                if dest.suffix == ".jar" and not zipfile.is_zipfile(tmp):
                    raise ValueError("下载内容不是有效的 JAR")
                tmp.replace(dest)
                return
        except (OSError, http.client.HTTPException, ValueError) as exc:
            if dest:
                tmp.unlink(missing_ok=True)
            if isinstance(exc, ValueError):
                raise ValueError(f"{url} 校验失败，{exc}") from exc
            if attempt == attempts - 1 or (isinstance(exc, HTTPError) and exc.code in (400, 401, 403, 404)):
                raise RuntimeError(f"{url} 请求失败，{exc}") from exc
            print(f"{urlsplit(url).hostname} 请求失败，重试 {attempt + 1}/{attempts - 1} …")
            time.sleep(2 ** attempt)


def api(url, **kwargs):
    return json.loads(fetch(url, **kwargs))


def choose_server():
    print("正在读取 Mojang 版本列表 …")
    versions = {}
    for entry in api(MANIFEST)["versions"]:
        mc = entry["id"]
        if entry["type"] == "release" and re.fullmatch(r"\d+\.\d+(?:\.\d+)?", mc):
            if tuple(map(int, mc.split("."))) >= (1, 17):
                versions[mc] = entry
    print("近期正式版", "  ".join(list(versions)[:12]))
    while True:
        mc = ask("MC 版本（输入完整版本号，输入 ? 列出全部）", next(iter(versions)))
        if mc == "?":
            print("  ".join(versions))
        elif mc in versions:
            break
        else:
            print("请填写 1.17 及以上的正式版版本号。")
    types = ["vanilla", "forge", "fabric", "neoforge", "paper"]
    print("  ".join(f"{i}. {name}" for i, name in enumerate(types, 1)))
    while True:
        name = ask("服务端类型（编号或英文名）", "vanilla").lower()
        if name in types:
            break
        if name in ("1", "2", "3", "4", "5"):
            name = types[int(name) - 1]
            break
    entry = versions[mc]
    meta = api(entry["url"], digest=("sha1", entry["sha1"]))
    return mc, name, meta["javaVersion"]["majorVersion"], meta["downloads"]["server"]


def paper_build(mc):
    contact = os.getenv("MCSI_CONTACT", "").strip()
    while not re.fullmatch(r"(?:https?://\S+|[^\s@]+@[^\s@]+\.\S+)", contact) or not contact.isascii():
        contact = ask("Paper 下载服务要求在请求头中附上联系网址或邮箱")
    ua = f"MCServerInstaller/1.0 ({contact})"
    builds = api(f"https://fill.papermc.io/v3/projects/paper/versions/{mc}/builds", ua=ua)
    builds = [b for b in builds if "server:default" in b["downloads"]]
    stable = [b for b in builds if b["channel"] == "STABLE"]
    if not builds or (not stable and not yes("没有稳定构建，使用最新测试构建？")):
        raise ValueError(f"没有选定适用于 {mc} 的 Paper 构建")
    build = max(stable or builds, key=lambda b: b["id"])
    print(f"Paper #{build['id']} ({build['channel']})")
    return build["downloads"]["server:default"], ua


class Maven:
    def __init__(self, kind):
        self.origin = NEO_ORIGIN if kind == "neoforge" else FORGE_ORIGIN
        self.base = (os.getenv(f"MCSI_{kind.upper()}_MAVEN") or self.origin).rstrip("/")

    def get(self, path, *args):
        if self.base == self.origin:
            try:
                return fetch(self.origin + "/" + path, *args, attempts=1, timeout=12)
            except RuntimeError as exc:
                if self.base == self.origin:
                    print(f"{exc}\n自动切换 Maven 镜像 {MAVEN_FALLBACK}")
                    self.base = MAVEN_FALLBACK
        return fetch(self.base + "/" + path, *args)


def neo_path(mc, repo):
    major, minor, patch = (list(map(int, mc.split("."))) + [0])[:3]
    if (major, minor, patch) < (1, 20, 1):
        raise ValueError("NeoForge 需要 MC 1.20.1 或更高版本")
    artifact = "forge" if mc == "1.20.1" else "neoforge"
    prefix = f"{minor}.{patch}." if major == 1 else f"{major}.{minor}.{patch}."
    if mc == "1.20.1":
        prefix = "1.20.1-47.1."
    base = "net/neoforged/" + artifact
    root = ET.fromstring(repo.get(base + "/maven-metadata.xml"))
    versions = (node.text for node in root.findall("versioning/versions/version"))
    candidates = [v for v in versions
                  if v and v.startswith(prefix) and re.fullmatch(r"\d+(?:-beta)?", v[len(prefix):])]
    stable = [v for v in candidates if not v.endswith("-beta")]
    if not candidates or (not stable and not yes("没有稳定版 NeoForge，使用最新 Beta？")):
        raise ValueError(f"没有选定适用于 {mc} 的 NeoForge")
    version = max(stable or candidates, key=lambda v: int(v[len(prefix):].split("-")[0]))
    return f"{base}/{version}/{artifact}-{version}-installer.jar"


def forge_path(mc, repo):
    base = "net/minecraftforge/forge"
    try:
        promos = api("https://files.minecraftforge.net/net/minecraftforge/forge/promotions_slim.json",
                     timeout=12, attempts=1)["promos"]
        version = promos.get(mc + "-recommended") or promos.get(mc + "-latest")
    except RuntimeError:
        print("Forge 推荐列表不可用，改用 Maven 版本列表。")
        root = ET.fromstring(repo.get(base + "/maven-metadata.xml"))
        versions = [node.text[len(mc) + 1:] for node in root.findall("versioning/versions/version")
                    if node.text and re.fullmatch(re.escape(mc) + r"-\d+(?:\.\d+)+", node.text)]
        version = max(versions, key=lambda s: tuple(map(int, s.split("."))), default=None)
    if not version:
        raise ValueError(f"Forge 暂无适用于 {mc} 的推荐版或最新版")
    return f"{base}/{mc}-{version}/forge-{mc}-{version}-installer.jar"


def run_java(folder, command, logfile, timeout):
    print(f"执行 {shlex.join(command)}\n日志写入 {folder / logfile}")
    with (folder / logfile).open("wb") as log:
        result = subprocess.run(command, cwd=folder, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
    if result.returncode:
        print("\n".join((folder / logfile).read_text(errors="replace").splitlines()[-12:]))
        raise RuntimeError(f"Java 退出码为 {result.returncode}，请检查 {folder / logfile}")


def cache_libraries(folder, repo):
    # NeoForge's installer can still use hard-coded Maven URLs with --mirror.
    from concurrent.futures import ThreadPoolExecutor
    artifacts = {}
    with zipfile.ZipFile(folder / "installer.jar") as archive:
        for name in ("install_profile.json", "version.json"):
            for lib in json.loads(archive.read(name))["libraries"]:
                artifact = lib.get("downloads", {}).get("artifact", {})
                if artifact.get("url", "").startswith(repo.origin + "/"):
                    artifacts[artifact["path"]] = artifact

    def download(path):
        if Path(path).is_absolute() or ".." in Path(path).parts:
            raise ValueError(f"无效依赖路径 {path}")
        dest = folder / "libraries" / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        item = artifacts[path]
        repo.get(path, dest, ("sha1", item["sha1"]), item["size"])

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(download, artifacts))


def install(folder, mc, kind, vanilla, java):
    if kind in ("vanilla", "fabric"):
        if kind == "fabric":
            loaders = api(f"{FABRIC}/loader/{mc}")
            loader = next((x["loader"]["version"] for x in loaders if x["loader"]["stable"]), None)
            installer = next((x["version"] for x in api(FABRIC + "/installer") if x["stable"]), None)
            if not loader or not installer:
                raise ValueError(f"未找到适用于 {mc} 的稳定版 Fabric")
            print(f"Fabric Loader {loader}，Installer {installer}")
            fetch(f"{FABRIC}/loader/{mc}/{loader}/{installer}/server/jar", folder / "fabric-server.jar")
        fetch(vanilla["url"], folder / "server.jar", ("sha1", vanilla["sha1"]), vanilla["size"])
        return ["-jar", "fabric-server.jar" if kind == "fabric" else "server.jar"]
    if kind == "paper":
        build, ua = paper_build(mc)
        fetch(build["url"], folder / "paper.jar", ("sha256", build["checksums"]["sha256"]), build["size"], ua)
        return ["-jar", "paper.jar"]

    repo = Maven(kind)
    path = neo_path(mc, repo) if kind == "neoforge" else forge_path(mc, repo)
    print(path.rsplit("/", 1)[1])
    checksum = repo.get(path + ".sha1").decode().split()[0]
    repo.get(path, folder / "installer.jar", ("sha1", checksum))
    cache_libraries(folder, repo)
    run_java(folder, [java, "-jar", "installer.jar", "--installServer"], "install.log", 1800)
    files = list(folder.glob("libraries/net/*/*/*/unix_args.txt"))
    if len(files) != 1:
        raise RuntimeError("未找到唯一的 unix_args.txt，请检查 install.log 和 run.sh")
    return ["@" + files[0].relative_to(folder).as_posix()]


def template(required):
    source = next((p for p in (BASE / n for n in ("start.sh.template", "start.sh", "run.sh"))
                   if p.is_file() and p.resolve() != SCRIPT), None)
    line = "java @user_jvm_args.txt {SERVERJAR} nogui"
    if source:
        print(f"导入启动模板 {source.name}")
        line = source.read_text(encoding="utf-8-sig").replace("\\\n", " ")
        commands = [s.strip() for s in line.splitlines() if s.strip() and not s.lstrip().startswith("#")]
        if len(commands) != 1:
            raise ValueError("启动模板应只有一条 Java 命令，详见 README.md")
        line = commands[0].replace("{$SERVERJAR}", "{SERVERJAR}").replace("{$VERSION}", "{VERSION}")
    if "{VERSION}" in line:
        version = ask("模板中的 VERSION（Java 主版本）", str(required))
        if not version.isdecimal():
            raise ValueError("VERSION 必须是数字")
        line = line.replace("{VERSION}", version)
    words = shlex.split(line)
    env = []
    if words[:1] == ["exec"]:
        words.pop(0)
    if words[:1] == ["env"]:
        words.pop(0)
    while words and re.match(r"^[A-Za-z_]\w*=", words[0]):
        env.append(words.pop(0))
    if not words or words.count("{SERVERJAR}") != 1 or Path(words[0]).name != "java":
        raise ValueError("模板需要一条 java 命令，且包含一个独立的 {SERVERJAR}")
    if words[-1:] == ["$@"]:
        words.pop()
    pos = words.index("{SERVERJAR}")
    if words[pos - 1] == "-jar":
        words.pop(pos - 1)
        pos -= 1
    if "@" + JVM not in words[:pos]:
        words.insert(pos, "@" + JVM)
    java = words[0]
    if java == "java":
        java = os.getenv("MCSI_JAVA") or java
    print(f"MC 元数据指定 Java {required}。")
    while True:
        if shutil.which(java):
            result = subprocess.run([java, "-version"], capture_output=True, text=True, timeout=15)
            match = re.search(r'version "(?:1\.)?(\d+)', result.stderr + result.stdout)
            if result.returncode == 0 and match:
                major = int(match[1])
                if major == required or (major > required and yes(f"检测到 Java {major}，高于指定版本，仍要使用？")):
                    break
        java = ask("请提供可用的 Java 可执行文件完整路径（留空取消）")
        if not java:
            raise ValueError("没有可用的 Java")
    words[0] = str(Path(java).resolve()) if "/" in java else java
    return env, words


def authlib(words):
    agents = sorted(p for p in BASE.glob("authlib-injector*.jar") if p.is_file())
    pattern = re.compile(r"-javaagent:(?:\./)?(authlib-injector[^/=]*\.jar|\{AUTHLIB\})(=.*)?$")
    found = [(i, pattern.fullmatch(w)) for i, w in enumerate(words) if pattern.fullmatch(w)]
    if len(found) > 1:
        raise ValueError("模板中只能指定一个 authlib-injector")
    if not agents:
        if found:
            raise ValueError("模板需要 authlib-injector，请将对应的 JAR 放到 install.sh 旁边")
        return None
    preferred = found[0][1][1] if found else ""
    jar = next((p for p in agents if p.name == preferred), None)
    if not jar and len(agents) > 1:
        for i, path in enumerate(agents, 1):
            print(f"{i}. {path.name}")
        while True:
            choice = ask("选择 authlib-injector 编号")
            if choice.isdecimal() and 1 <= int(choice) <= len(agents):
                jar = agents[int(choice) - 1]
                break
    jar = jar or agents[0]
    print(f"将复制 {jar.name}")
    if found:
        index, match = found[0]
        words[index] = "-javaagent:" + jar.name + (match[2] or "")
    else:
        while True:
            address = ask("authlib-injector 的 Yggdrasil API 地址（留空仅复制）")
            if not address:
                break
            if re.fullmatch(r"https?://[^\s]+", address) and urlsplit(address).hostname:
                words.insert(1, f"-javaagent:{jar.name}={address}")
                break
            print("请输入完整的 http 或 https 地址。")
    return jar


def write_start(folder, env, words, target):
    pos = words.index("{SERVERJAR}")
    command = (["env"] + env if env else []) + words[:pos] + target + words[pos + 1:]
    start = folder / "start.sh"
    start.write_text('#!/bin/sh\nset -eu\ncd -- "$(dirname -- "$0")"\nexec '
                     + shlex.join(command) + ' "$@"\n')
    start.chmod(0o755)


def import_files(folder, agent):
    directories = ("config", "mods", "world")
    for name in (PROPS, JVM, *directories):
        source = BASE / name
        if source.exists():
            print(f"导入 {name}")
            if name in directories:
                shutil.copytree(source, folder / name, dirs_exist_ok=True)
            else:
                shutil.copyfile(source, folder / name)
        elif name == JVM:
            (folder / JVM).write_text("-Xms2G\n-Xmx2G\n")
    if agent:
        shutil.copy2(agent, folder / agent.name)


def property_lines(data):
    # Latin-1 maps each byte to one character. Keep imported bytes and CRLF intact.
    lines = []
    continued = False
    for raw in data.splitlines(keepends=True):
        line = raw.decode("latin1")
        if continued:
            lines[-1] += line
        else:
            lines.append(line)
            if line.lstrip().startswith(("#", "!")):
                continue
        line = line.rstrip("\r\n")
        continued = (len(line) - len(line.rstrip("\\"))) % 2 == 1
    return lines


def property_values(lines, key):
    pattern = re.compile(r"^[ \t\f]*" + re.escape(key) + r"(?:[ \t\f]*[=:][ \t\f]*|[ \t\f]+)(.*)$")
    for i, line in enumerate(lines):
        logical = re.sub(r"\\(?:\r\n?|\n)[ \t\f]*", "", line.rstrip("\r\n"))
        match = pattern.match(logical)
        if match:
            yield i, match[1].strip()


def property_input(key, old, rule):
    hint = ""
    if isinstance(rule, list):
        hint = " (" + "/".join(rule) + ")"
    elif isinstance(rule, tuple):
        hint = f" ({rule[0]}–{rule[1]})"
    while True:
        value = ask(f"{key}{hint} [{old}]")
        if not value:
            return None
        if rule is bool:
            if value.lower() in ("true", "yes", "y", "1"):
                return "true"
            if value.lower() in ("false", "no", "n", "0"):
                return "false"
            print("请输入 true 或 false。")
        elif isinstance(rule, tuple):
            if re.fullmatch(r"-?[0-9]{1,18}", value) and rule[0] <= int(value) <= rule[1]:
                return str(int(value))
            print("请输入范围内的整数。")
        elif isinstance(rule, list):
            for option in rule:
                if option.lower() == value.lower():
                    return option
            print("请从列出的选项中选择。")
        elif rule is str:
            # Java Properties accepts UTF-16 code units in Unicode escapes.
            units = value.replace("\\", "\\\\").encode("utf-16-be")
            codes = (int.from_bytes(units[i:i+2], "big") for i in range(0, len(units), 2))
            return "".join(chr(n) if 32 <= n <= 126 else f"\\u{n:04X}" for n in codes)
        else:
            raise ValueError(f"未知的配置类型 {key}，请检查 PROPERTY_PROMPTS")


def configure(path, generated):
    lines = property_lines(path.read_bytes())
    if yes("是否修改 server.properties 的常用选项？"):
        print("布尔值可填 true/false 或 y/n。直接回车保留原值。")
        for key, rule in PROPERTY_PROMPTS.items():
            defaults = list(property_values(generated, key))
            if not defaults:
                print(f"当前服务端未生成 {key}，跳过。")
                continue
            matches = list(property_values(lines, key))
            old = matches[-1][1] if matches else "未设置，默认 " + defaults[-1][1]
            value = property_input(key, old, rule)
            if value is None:
                continue
            if matches:
                for i, _ in matches:
                    ending = lines[i][len(lines[i].rstrip("\r\n")):]
                    lines[i] = f"{key}={value}{ending}"
            else:
                if lines and not lines[-1].endswith(("\r", "\n")):
                    lines[-1] += "\n"
                lines.append(f"{key}={value}\n")
        path.write_bytes("".join(lines).encode("latin1"))
    online = list(property_values(lines, "online-mode"))
    if online and online[-1][1].lower() == "false":
        print("警告：online-mode=false，务必限制直连并正确配置代理认证。")


def installed_mods(directory):
    ids = set()
    for jar in directory.glob("*.jar"):
        try:
            with zipfile.ZipFile(jar) as archive:
                if "fabric.mod.json" in archive.namelist():
                    meta = json.loads(archive.read("fabric.mod.json"))
                    ids.add(meta["id"])
        except (OSError, KeyError, ValueError, zipfile.BadZipFile):
            print(f"无法识别模组 {jar.name}，请手动检查。")
    return ids


def modrinth(directory, mc, slug):
    params = urlencode({"loaders": '["fabric"]', "game_versions": json.dumps([mc])})
    versions = api(f"https://api.modrinth.com/v2/project/{slug}/version?{params}")
    versions = [v for v in versions if mc in v["game_versions"] and "fabric" in v["loaders"]
                and any(f["filename"].endswith(".jar") for f in v["files"])]
    releases = [v for v in versions if v["version_type"] == "release"]
    if not versions or (not releases and not yes(f"{slug} 只有预发布版本，继续？")):
        print(f"未选择适配 {mc} 的 {slug}，跳过。")
        return False
    chosen = max(releases or versions, key=lambda v: v["date_published"])
    files = [f for f in chosen["files"] if f["filename"].endswith(".jar")]
    item = next((f for f in files if f["primary"]), files[0])
    filename = item["filename"]
    if Path(filename).name != filename or (directory / filename).exists():
        raise ValueError(f"拒绝写入 {filename}，请检查 mods 目录")
    fetch(item["url"], directory / filename, ("sha512", item["hashes"]["sha512"]), item["size"])
    return True


def fabric_mods(folder, mc):
    directory = folder / "mods"
    directory.mkdir(exist_ok=True)
    ids = installed_mods(directory)
    have_api = "fabric-api" in ids or "fabric" in ids
    have_proxy = "fabricproxy-lite" in ids
    if have_api:
        print("已有 Fabric API，沿用本地版本。")
    if have_proxy:
        print("已有 FabricProxy-Lite，沿用本地版本。")
    add_api = not have_api and yes("从 Modrinth 下载 Fabric API？")
    add_proxy = not have_proxy and yes("从 Modrinth 下载 FabricProxy-Lite（需要 Fabric API）？")
    if (add_proxy or have_proxy) and not (have_api or add_api):
        add_api = yes("是否补装依赖 Fabric API？如果跳过，将不下载 FabricProxy-Lite。", True)
    try:
        if add_api:
            have_api = modrinth(directory, mc, "fabric-api")
        if add_proxy and have_api:
            have_proxy = modrinth(directory, mc, "fabricproxy-lite")
    except (RuntimeError, OSError, ValueError, KeyError) as error:
        print(f"可选模组下载失败，请手动检查 mods 目录。{error}")
    if have_proxy:
        print("请在开放服务前核对 FabricProxy-Lite 和 Velocity 的转发密钥及防火墙。")
    if (have_proxy or add_proxy) and not have_api:
        print("缺少 Fabric API，请先补齐依赖。")


def main():
    print("MCServerInstaller | 输入版本后按回车，方括号中为默认值。")
    mc, kind, required, vanilla = choose_server()
    env, words = template(required)
    agent = authlib(words)
    name = f"{kind}-{mc}"
    folder = BASE / name
    count = 1
    while folder.exists() or folder.is_symlink():
        count += 1
        folder = BASE / f"{name}-{count}"
    print(f"目标目录 {folder}")
    print("继续安装将写入 eula=true，表示你同意 Minecraft EULA。")
    print("https://www.minecraft.net/eula")
    if not yes("同意并开始安装？"):
        return
    folder.mkdir()
    target = install(folder, mc, kind, vanilla, words[0])
    (folder / "eula.txt").write_text("eula=true\n")
    print("首次启动，仅生成配置 …")
    run_java(folder, [words[0], *target, "--initSettings", "nogui"], "init.log", 900)
    if not (folder / PROPS).is_file() or not (folder / PROPS).stat().st_size:
        raise RuntimeError(f"未生成 {PROPS}，请查看 {folder / 'init.log'}")
    generated = property_lines((folder / PROPS).read_bytes())
    import_files(folder, agent)
    write_start(folder, env, words, target)
    configure(folder / PROPS, generated)
    if (BASE / "world").is_dir():
        levels = list(property_values(property_lines((folder / PROPS).read_bytes()), "level-name"))
        if levels and levels[-1][1] != "world":
            print("已复制 world/，但 level-name 未设为 world。请在开服前核对存档目录名。")
    if kind == "fabric":
        fabric_mods(folder, mc)
    print(f"\n安装完成。启动命令\n  {shlex.quote(str(folder / 'start.sh'))}")


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit("\n已取消，保留已创建的文件。")
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, IndexError,
            ET.ParseError, subprocess.SubprocessError) as exc:
        sys.exit(f"\n安装未完成，已保留现场。原因：{exc}")
PY
)" "$0"
