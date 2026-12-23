#!/bin/bash
# Single-file macOS CLI. The heredoc holds source only, fd 3 carries interactive input.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || [ ! -x /usr/bin/python3 ]; then
    echo "需要 macOS 命令行开发工具，请先运行 xcode-select --install" >&2
    exit 1
fi
exec /usr/bin/python3 -I -B - "$0" "$@" 3<&0 <<'PYTHON'
import argparse
import ctypes
import os
import plistlib
import re
import signal
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

APPS = Path('/Applications')
HOME = Path.home()
LIB = HOME / 'Library'
BASE_ID = 'com.tencent.xinWeChat'
OFFICIAL = '=anchor apple generic and identifier "com.tencent.xinWeChat" and certificate leaf[subject.OU] = "5A4RE8SF68"'
SPARKLE = Path('Contents/Frameworks/Sparkle.framework')
PARTS = ('Autoupdate', 'Updater.app', 'XPCServices')
INSTALLERS = {'autoupdate','updater.app','installer.xpc','downloader.xpc',
              'installerconnection.xpc','installerstatus.xpc','sparkle.framework'}
SPARKLE_BUILD = ('org.sparkle-project.Sparkle','2.6.4-1870-gf19e9091','2039.1')

FLAGS = ('SUEnableAutomaticChecks', 'SUAutomaticallyUpdate', 'SUAllowsAutomaticUpdates', 'SUSendProfileInfo')
EXTENSIONS = ('WeChatFileProviderExtension', 'WeChatMacShare')
ERRORS = (ValueError, OSError, RuntimeError, plistlib.InvalidFileException, KeyError)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        detail = result.stderr.decode(errors='replace').strip()[-500:]
        raise RuntimeError(f'{args[0]} 失败（{result.returncode}） {detail}')
    return result.stdout


def read(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)


def write(path, values):
    path.write_bytes(plistlib.dumps(values, fmt=plistlib.FMT_BINARY))


def exists(path):
    try:
        path.lstat()
        return True
    except FileNotFoundError:
        return False


def number(s, allow_main=False):
    if s == '0' and allow_main:
        return 0
    require(re.fullmatch('[1-9][0-9]*', s) and int(s) >= 2, f'无效分身编号 {s}')
    return int(s)


def app(n):
    return APPS / ('WeChat.app' if n == 0 else f'WeChat{n}.app')


def identifier(n):
    return BASE_ID + (str(n) if n else '')


def title(n):
    return f'微信 {n}' if n else '主微信'


def containers(n):
    require(n >= 2, '不能操作主微信数据')
    key = identifier(n)
    root = LIB / 'Containers'
    return [root/key, *(root/(key+'.'+ext) for ext in EXTENSIONS),
            LIB/'Group Containers'/('group.'+key)]


def available(n):
    key = identifier(n)
    reserved = [app(n), HOME/'Applications'/app(n).name, *containers(n),
                LIB/'Preferences'/(key+'.plist'), LIB/'Caches'/key,
                LIB/'Group Containers'/('5A4RE8SF68.'+key)]
    return not any(exists(p) for p in reserved) and not any((LIB/'Containers').glob(key+'.*'))


def inspect_app(path, n):
    require(path.is_dir() and not path.is_symlink(), f'应用不存在或是链接 {path}')
    info = read(path/'Contents/Info.plist')
    require(info.get('CFBundleIdentifier') == identifier(n) and info.get('CFBundleExecutable') == 'WeChat',
            f'应用身份不匹配 {path}')
    return info


def installed():
    result = []
    for path in APPS.iterdir():
        match = re.fullmatch(r'WeChat([1-9][0-9]*)?\.app', path.name)
        if match:
            n = int(match[1] or 0)
            if n == 1:
                continue
            try:
                inspect_app(path, n)
                result.append(n)
            except ERRORS as error:
                print(f'跳过 {path.name}（{error}）', file=sys.stderr)
    return sorted(result)


def processes():
    paths = run('ps', '-axww', '-o', 'comm=').decode(errors='replace').splitlines()
    return [p.strip() for p in paths if p.strip().startswith(str(APPS)+'/WeChat')]


def active(n, paths):
    return any(p.startswith(str(app(n))+'/') for p in paths)


def idle(n):
    require(not active(n, processes()), f'请先退出{title(n)}，再操作')


def plan(count=None):
    slots = installed()
    if count is None:
        count = len(slots)+1
    require(0 in slots, '未找到 /Applications/WeChat.app')
    todo = []
    n = 2
    while len(slots) + len(todo) < count:
        if available(n):
            todo.append(n)
        n += 1
    return todo


def rights(path):
    return plistlib.loads(run('codesign', '-d', '--entitlements', ':-', path))


def sign(path, ent, work):
    file = work / 'rights.plist'
    file.write_bytes(plistlib.dumps(ent))
    run('codesign', '--force', '--sign', '-', '--entitlements', file, path)


def verify_source(path):
    inspect_app(path, 0)
    run('codesign', '--verify', '--strict', '--deep', '-R', OFFICIAL, path)


def check_layout(framework, before):
    versions = framework/'Versions'
    require(framework.is_dir() and not framework.is_symlink()
            and not versions.is_symlink() and not (versions/'B').is_symlink()
            and {p.name for p in versions.iterdir()} == {'B','Current'}
            and (versions/'Current').is_symlink() and os.readlink(versions/'Current') == 'B',
            'Sparkle 目录与已验证的布局不同')
    root_names = {'Resources','Sparkle','Versions'}
    if before:
        root_names.update(PARTS)
    require({p.name for p in framework.iterdir()} == root_names, 'Sparkle 根目录存在未知组件')
    for name in ('Resources','Sparkle'):
        alias = framework/name
        require(alias.is_symlink() and os.readlink(alias) == 'Versions/Current/'+name
                and not (versions/'B'/name).is_symlink(), 'Sparkle 链接不符合预期')
    info = read(versions/'B/Resources/Info.plist')
    keys = ('CFBundleIdentifier','CFBundleShortVersionString','CFBundleVersion')
    require(tuple(info.get(k) for k in keys) == SPARKLE_BUILD,
            '尚未验证此 Sparkle 版本的更新行为，已停止操作')
    expected = {'Resources','Sparkle','_CodeSignature'}
    if before:
        expected.update(PARTS)
    require({p.name for p in (versions/'B').iterdir()} == expected,
            '更新组件不符合预期，请先核对版本')
    for name in PARTS:
        link = framework/name
        if before:
            require(link.is_symlink() and os.readlink(link) == 'Versions/Current/'+name
                    and not (versions/'B'/name).is_symlink(), f'组件路径异常 {name}')
        else:
            require(not exists(link), f'仍有更新入口 {name}')


def disable_updates(path):
    framework = path/SPARKLE
    check_layout(framework, True)
    service = framework/'Versions/B/XPCServices'
    require([p.name for p in service.iterdir()] == ['Installer.xpc'], '安装服务布局已变化')
    # 保留动态库与安装服务依赖声明。缺少安装器时 Sparkle 在初始化阶段停止。
    for name in PARTS:
        target = framework/'Versions/B'/name
        if target.is_dir():
            shutil.rmtree(target)
        else:
            target.unlink()
        (framework/name).unlink()
    run('codesign','--force','--sign','-',framework)


def extensions(path):
    found = sorted((path/'Contents/PlugIns').glob('*.appex'))
    require([p.stem for p in found] == list(EXTENSIONS), '扩展清单已变化')
    return found


def check_installers(path):
    for root, dirs, files in os.walk(path, onerror=raise_walk_error):
        for name in dirs + files:
            if name.lower() not in INSTALLERS:
                continue
            item = Path(root)/name
            if item != path/SPARKLE:
                raise ValueError(f'发现额外的更新组件 {item.relative_to(path)}')


def raise_walk_error(error):
    raise error


def runtime_check(path, n, paths):
    prefs = containers(n)[0]/'Data/Library/Preferences'/(identifier(n)+'.plist')
    if exists(prefs):
        require(not prefs.is_symlink() and prefs.resolve() == HOME.resolve()/prefs.relative_to(HOME),
                '偏好文件路径异常')
        user = read(prefs)
        require(not any(user.get(k) for k in FLAGS[:3]), '运行偏好已开启更新，请检查该分身')
        require(not user.get('SUFeedURL'), '检测到自定义更新地址')
        require('SULastCheckTime' not in user, '发现历史更新检查时间，请先核对分身来源和更新状态')
    for process in paths:
        if process.startswith(str(path)+'/'):
            require(not INSTALLERS.intersection(part.lower() for part in Path(process).parts),
                    '检测到更新进程')


def audit(path, n, live=False):
    require(n >= 2, '仅检查分身')
    info = inspect_app(path, n)
    run('codesign','--verify','--deep','--strict',path)
    check_layout(path/SPARKLE, False)
    check_installers(path)
    require(not info.get('SUFeedURL'), '检测到额外的更新地址')
    require(all(info.get(k) is False for k in FLAGS)
            and info.get('SUEnableInstallerLauncherService') is True, '更新配置不符合预期')
    group = 'group.'+identifier(n)
    require(info.get('TeamIdentifier') == 'group.' and 'CFBundleURLTypes' not in info,
            '分身组或链接接管配置异常')
    for part in [*extensions(path), path]:
        ent = rights(part)
        require(ent.get('com.apple.security.app-sandbox') is True
                and ent.get('com.apple.security.application-groups') == [group]
                and 'com.apple.security.temporary-exception.mach-lookup.global-name' not in ent,
                f'沙盒或服务权限异常 {part.name}')
        if part != path:
            data = read(part/'Contents/Info.plist')
            require(data['CFBundleIdentifier'] == identifier(n)+'.'+part.stem, '扩展标识冲突')
            doc = data.get('NSExtension',{}).get('NSExtensionFileProviderDocumentGroup')
            require(doc is None or doc == group, '文件共享组冲突')
    if live:
        runtime_check(path,n,processes())


def prepare(n, work):
    require(n >= 2, '禁止改动原版')
    path = work/app(n).name
    require(not exists(path), '临时位置已占用')
    inspect_app(app(0),0)
    run('cp','-cR',app(0),path)
    verify_source(path)
    # 不允许在副本之外改写文件。
    for link in path.rglob('*'):
        if link.is_symlink():
            require(not os.path.isabs(os.readlink(link)) and path.resolve() in link.resolve().parents,
                    f'外部链接 {link.name}')
    disable_updates(path)
    group = 'group.'+identifier(n)
    for part in [*extensions(path),path]:
        file = part/'Contents/Info.plist'
        cfg = read(file)
        suffix = '' if part == path else '.'+part.stem
        require(cfg['CFBundleIdentifier'] == BASE_ID+suffix, '原版应用标识已变化')
        cfg['CFBundleIdentifier'] = identifier(n)+suffix
        ent = rights(part)
        require(ent.get('com.apple.security.app-sandbox'), '未找到应用沙盒')
        ent['com.apple.security.application-groups'] = [group]
        ent.pop('com.apple.application-identifier',None)
        ent.pop('com.apple.security.temporary-exception.mach-lookup.global-name',None)
        if part == path:
            require(cfg.get('SUEnableInstallerLauncherService') is True,'安装服务已变化')
            cfg['TeamIdentifier'] = 'group.'
            cfg.pop('CFBundleURLTypes',None)
            cfg.update(dict.fromkeys(FLAGS,False))
            cfg['CFBundleName'] = cfg['CFBundleDisplayName'] = f'WeChat {n}'
            for loc in path.glob('Contents/Resources/*.lproj/InfoPlist.strings'):
                strings = plistlib.loads(run('plutil','-convert','xml1','-o','-',loc))
                label = '微信' if loc.parent.name.startswith('zh') else 'WeChat'
                strings['CFBundleName'] = strings['CFBundleDisplayName'] = f'{label} {n}'
                write(loc,strings)
        else:
            ext = cfg.get('NSExtension',{})
            if 'NSExtensionFileProviderDocumentGroup' in ext:
                ext['NSExtensionFileProviderDocumentGroup'] = group
        write(file,cfg)
        sign(part,ent,work)
    audit(path,n)
    return path


def move(source,dest,swap=False):
    # macOS renamex_np。默认拒绝覆盖，图标更换使用同卷原子交换。
    libc = ctypes.CDLL(None,use_errno=True)
    if libc.renamex_np(os.fsencode(source),os.fsencode(dest),2 if swap else 4):
        code = ctypes.get_errno()
        raise OSError(code,os.strerror(code),str(dest))


def create(numbers):
    if not numbers:
        print('已达到目标数量，保留现有应用。')
        return
    print('非官方分身可能导致账号受限，通知和部分功能可能有差异。')
    build = inspect_app(app(0),0)['CFBundleVersion']
    if build != '270692':
        print(f'构建号 {build} 未实测，请先核对兼容性。')
    confirm('创建 '+', '.join(map(title,numbers)))
    for n in numbers:
        with tempfile.TemporaryDirectory(dir=APPS,prefix='.wechat-dual-mac-') as d:
            path = prepare(n,Path(d))
            require(available(n), f'编号 {n} 已被占用')
            move(path,app(n))
            print(f'已创建 {app(n)}')


def choose(tokens,allow_main=False):
    slots = [n for n in installed() if n or allow_main]
    if tokens == ['all']:
        return slots
    selected = list(dict.fromkeys(number(t,allow_main) for t in tokens))
    require(selected and all(n in slots for n in selected),'请从现有实例中选择编号')
    return selected


def confirm(action,word='y'):
    answer = input(f'{action}。输入 {word} 确认，回车取消 > ').strip()
    if answer.lower() != word.lower():
        raise Cancelled()


class Cancelled(Exception):
    pass


def launch(numbers):
    for n in numbers:
        if n:
            audit(app(n),n,True)
        else:
            verify_source(app(n))
    for n in numbers:
        run('open',app(n))
        print(f'已请求打开{title(n)}')
    clones = [n for n in numbers if n]
    if clones:
        time.sleep(4)
        paths = processes()
        for n in clones:
            running = str(app(n)/'Contents/MacOS/WeChat') in paths
            require(running,f'{title(n)} 主进程尚未就绪，请查看系统提示并用 verify 复查')
            runtime_check(app(n),n,paths)
            print(f'{title(n)} 启动检查通过。')


def stop(numbers):
    paths = processes()
    busy = [n for n in numbers if active(n,paths)]
    if not busy:
        print('所选应用均未运行。')
        return
    confirm('正常退出 '+', '.join(map(title,busy)))
    script = """
    ObjC.import('AppKit')
    function run(argv) {
        const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[0])
        for (let i=0; i<apps.count; i++) {
            const a = apps.objectAtIndex(i)
            if (ObjC.unwrap(a.bundleURL.path) === argv[1]) a.terminate()
        }
    }"""
    for n in busy:
        run('osascript','-l','JavaScript','-e',script,identifier(n),app(n))
    for _ in range(16):
        time.sleep(0.5)
        paths = processes()
        if not any(active(n,paths) for n in busy):
            print('所选应用已退出。')
            return
    raise RuntimeError('仍有进程，请查看退出提示。未强制结束。')


def data_targets(n):
    targets = []
    for path in containers(n):
        if exists(path):
            require(not path.is_symlink() and path.is_dir()
                    and path.resolve() == HOME.resolve()/path.relative_to(HOME), f'目录异常 {path}')
            meta = path/'.com.apple.containermanagerd.metadata.plist'
            require(not meta.is_symlink() and read(meta).get('MCMMetadataIdentifier') == path.name,
                    f'容器归属不明 {path}')
            targets.append(path)
    return targets


def trash(selection):
    folder = HOME/'.Trash'
    require(folder.is_dir() and not folder.is_symlink(),'无法使用当前用户废纸篓')
    for n,path in selection:
        require(n >= 2, '禁止移除主微信')
        idle(n)
        if path == app(n):
            inspect_app(path,n)
        else:
            require(path in data_targets(n),'数据目录已变化')
        stamp = str(time.time_ns())
        name = f'{path.stem}-{stamp}.app' if path.suffix == '.app' else f'{path.name}-{stamp}'
        dst = folder/name
        move(path,dst)
        print(f'已移入废纸篓 {dst.name}')


def remove(numbers):
    if not numbers:
        print('没有分身应用。')
        return
    for n in numbers:
        require(n >= 2,'不能移除原版')
        idle(n)
        inspect_app(app(n),n)
    confirm('只将以下应用移入废纸篓，保留数据 '+', '.join(map(title,numbers)))
    trash([(n,app(n)) for n in numbers])
    print('如需另行清理本地记录，请用 clean 加编号。')


def clean(numbers):
    selection = []
    for n in numbers:
        require(n >= 2 and not exists(HOME/'Applications'/app(n).name),'请先核对同名应用')
        if exists(app(n)):
            inspect_app(app(n),n)
        idle(n)
        selection.extend((n,p) for p in data_targets(n))
    if not selection:
        print('未发现可清理的分身容器。')
        return
    for _,path in selection:
        print(path)
    confirm('这些目录包含本地聊天记录、文件和设置，请先备份。将全部移入废纸篓',
            'CLEAN '+' '.join(map(str,numbers)))
    trash(selection)


def validate_icon(icon):
    require(icon.suffix.lower() == '.icns' and icon.is_file(),'请选择 .icns 文件')
    require(b'format: icns' in run('sips','-g','format',icon),'无法识别图标格式')


def replace_icon(n,icon):
    idle(n)
    dest = app(n)
    audit(dest,n)
    before = dest.stat()
    with tempfile.TemporaryDirectory(dir=APPS,prefix='.wechat-dual-mac-') as d:
        work = Path(d)
        path = work/dest.name
        run('cp','-cR',dest,path)
        audit(path,n)
        file = path/'Contents/Info.plist'
        target = path/'Contents/Resources/LocalIcon.icns'
        for item in (file,target):
            require(item.resolve() == work.resolve()/item.relative_to(work)
                    and not item.is_symlink(),'图标或配置路径异常')
        ent = rights(path)
        cfg = read(file)
        cfg.pop('CFBundleIconName',None)
        cfg['CFBundleIconFile'] = target.name
        shutil.copyfile(icon,target)
        validate_icon(target)
        write(file,cfg)
        sign(path,ent,work)
        audit(path,n)
        idle(n)
        require(os.path.samestat(before,dest.stat()),'目标已变化')
        move(path,dest,swap=True)
        print(f'已替换{title(n)} 的图标，重新打开后查看。')


def status():
    paths = processes()
    slots = installed()
    for n in slots:
        info = inspect_app(app(n),n)
        state = '运行中' if active(n,paths) else '未运行'
        print(f'[{n}] {title(n):<8}  {state}  {info["CFBundleShortVersionString"]} ({info["CFBundleVersion"]})')
    print(f'共 {len(slots)} 个应用，运行中 {sum(active(n,paths) for n in slots)} 个。')


def cli(argv):
    parser = argparse.ArgumentParser(prog='wechat-dual-mac.sh',description='双开微信 · 微信分身管理 · macOS')
    parser.add_argument('--version', action='version', version='双开微信 1.0.0')
    sub = parser.add_subparsers(dest='action',required=True)
    sub.add_parser('status',help='显示编号和运行状态')
    sub.add_parser('check',help='临时构建并校验，不安装')
    sub.add_parser('add',help='新增一个分身并打开')
    sub.add_parser('create',help='补足总数，含原版，不启动').add_argument('total',type=int)
    for command,desc in [('open','打开'),('stop','正常退出'),('remove','移除应用并保留数据'),
                         ('clean','单独清理指定分身数据'),('icon','替换图标'),('verify','核验签名、沙盒和更新状态')]:
        cmd = sub.add_parser(command,help=desc)
        if command == 'icon':
            cmd.add_argument('file',type=Path)
        cmd.add_argument('ids',nargs='+',metavar='ID',help='分身从 2 起，多个用空格分隔')
    args = parser.parse_args(argv)
    action = args.action
    if action == 'status':
        status()
    elif action == 'check':
        n = plan()[0]
        with tempfile.TemporaryDirectory() as d:
            prepare(n,Path(d))
        print(f'微信 {n} 临时构建、签名和隔离检查通过，未安装、未启动。')
    elif action == 'create':
        require(2 <= args.total <= 20,'总数请输入 2 到 20')
        create(plan(args.total))
    elif action == 'add':
        numbers = plan()
        create(numbers)
        launch(numbers)
    elif action == 'clean':
        clean(list(dict.fromkeys(number(t) for t in args.ids)))
    else:
        numbers = choose(args.ids, action in ('open','stop'))
        if action == 'open':
            launch(numbers)
        elif action == 'stop':
            stop(numbers)
        elif action == 'remove':
            remove(numbers)
        elif action == 'icon':
            file = args.file.expanduser().absolute()
            validate_icon(file)
            require(numbers,'未找到分身')
            confirm(f'将 {file.name} 用于 '+', '.join(map(title,numbers)))
            for n in numbers:
                replace_icon(n,file)
        elif action == 'verify':
            require(numbers,'未找到分身')
            for n in numbers:
                audit(app(n),n,True)
                print(f'{title(n)} 通过签名、沙盒和更新屏蔽检查。')


def menu(folder):
    while True:
        print('\n双开微信  ·  微信分身管理  ·  macOS')
        status()
        print('1 查看状态    2 补足总数    3 移除指定分身    4 恢复单开')
        print('5 打开实例    6 退出实例    7 更换图标        8 退出工具')
        print('9 新增并打开  v 校验分身    c 清理指定分身数据')
        choice = input('选择 > ').strip().lower()
        if choice in ('8','q'):
            return
        if choice in ('','1'):
            continue
        try:
            if choice == '2':
                cli(['create',input('总数含原版（2–20）> ').strip()])
            elif choice in ('4','9','v'):
                cli({'4':['remove','all'],'9':['add'],'v':['verify','all']}[choice])
            elif choice in ('3','5','6','7','c'):
                args = [{'3':'remove','5':'open','6':'stop','7':'icon','c':'clean'}[choice]]
                if choice == '7':
                    icons = sorted((folder/'icon').rglob('*.icns'))
                    for i,path in enumerate(icons,1):
                        print(f'{i}  {path.name}')
                    item = input('输入图标序号或 .icns 路径 > ').strip()
                    if item.isdecimal():
                        require(1 <= int(item) <= len(icons),'图标序号无效')
                        item = str(icons[int(item)-1])
                    args.append(item)
                hint = '（0 主微信，all 含主微信）' if choice in ('5','6') else '（仅分身）'
                ids = input('编号用空格分隔'+hint+' > ').split()
                if ids:
                    cli(args+ids)
            else:
                print('请选择菜单中的操作。')
        except (Cancelled,SystemExit):
            print('已取消。')
        except ERRORS as error:
            print(f'未完成：{error}',file=sys.stderr)


def main():
    sys.stdin = os.fdopen(3,'r')
    # Allow temporary build directories to unwind on terminal close or termination.
    def interrupted(signum, frame):
        raise KeyboardInterrupt
    for sig in (signal.SIGHUP,signal.SIGTERM):
        signal.signal(sig,interrupted)
    require(os.geteuid() != 0,'请用当前 Mac 用户运行，不要使用 sudo')
    args = sys.argv[2:]
    if args:
        cli(['check'] if args == ['--check'] else args)
    else:
        menu(Path(sys.argv[1]).resolve().parent)


if __name__ == '__main__':
    try:
        main()
    except (Cancelled,EOFError,KeyboardInterrupt):
        sys.exit('已取消。')
    except ERRORS as error:
        sys.exit(f'未完成：{error}')
PYTHON
