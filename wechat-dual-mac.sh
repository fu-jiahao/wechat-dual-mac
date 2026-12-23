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


def occupied(n):
    key = identifier(n)
    reserved = [app(n), HOME/'Applications'/app(n).name, *containers(n),
                LIB/'Preferences'/(key+'.plist'), LIB/'Caches'/key,
                LIB/'Group Containers'/('5A4RE8SF68.'+key)]
    reserved.extend((LIB/'Containers').glob(key+'.*'))
    return [p for p in dict.fromkeys(reserved) if exists(p)]


def available(n):
    return not occupied(n)


def data_numbers():
    # 只看目录名，不遍历聊天文件。严格匹配，微信 2 和微信 20 互不影响。
    keys = set()
    for folder, prefix, suffix in [
        ('Containers', BASE_ID, r'(?:\..+)?'),
        ('Group Containers', 'group.'+BASE_ID, ''),
        ('Group Containers', '5A4RE8SF68.'+BASE_ID, ''),
        ('Preferences', BASE_ID, r'\.plist'),
        ('Caches', BASE_ID, ''),
    ]:
        for path in (LIB/folder).glob(prefix+'*'):
            match = re.fullmatch(re.escape(prefix)+r'([1-9][0-9]*)'+suffix,path.name)
            if match and int(match[1]) >= 2:
                keys.add(int(match[1]))
    return sorted(keys)


def remaining(n):
    return [p for p in occupied(n) if p not in containers(n) and p != app(n)]


def show_result(n):
    if available(n):
        print(f'{title(n)} 的编号已释放。')
    elif exists(app(n)):
        print(f'{title(n)} 应用仍在，编号不变。')
    else:
        print(f'{title(n)} 的编号仍被保留，请查看以下位置。')
        for path in occupied(n):
            print('  ',path)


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
    require(not active(n, processes()), f'请先选 6 退出{title(n)}，或切到该微信按 ⌘Q 后再试')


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


def restore_state(n):
    idle(n)
    require(not exists(app(n)) and not remaining(n),f'{title(n)} 有同名应用或其他占用，请按 p 查看')
    data = data_targets(n)
    require(containers(n)[0] in data, f'{title(n)} 缺少主数据目录，无法重建。请按 p 查看')
    runtime_check(app(n), n, processes())
    return [(path,path.stat().st_ino) for path in data]


def create(numbers,restore=False):
    if not numbers:
        print('已达到目标数量，保留现有应用。')
        return
    print('非官方分身可能导致账号受限，通知和部分功能可能有差异。')
    build = inspect_app(app(0),0)['CFBundleVersion']
    if build != '270692':
        print(f'构建号 {build} 未实测，请先核对兼容性。')
    old = {}
    if restore:
        old = {n:restore_state(n) for n in numbers}
        print('只重新安装应用，沿用保留的数据目录。聊天能否恢复取决于微信，请先备份。')
    confirm(('重建 ' if restore else '创建 ')+', '.join(map(title,numbers)))
    for n in numbers:
        with tempfile.TemporaryDirectory(dir=APPS,prefix='.wechat-dual-mac-') as d:
            path = prepare(n,Path(d))
            if restore:
                require(old[n]==restore_state(n), '原数据目录已变化，已停止重建')
            else:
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
    moved = []
    try:
        for n,path,identity in selection:
            require(n >= 2, '禁止移除主微信')
            idle(n)
            if path == app(n):
                inspect_app(path,n)
            else:
                require(path in data_targets(n),'数据目录已变化')
            require(os.path.samestat(identity,path.lstat()), '目标已变化，请重新选择')
            stamp = str(time.time_ns())
            name = f'{path.stem}-{stamp}.app' if path.suffix == '.app' else f'{path.name}-{stamp}'
            dst = folder/name
            move(path,dst)
            moved.append((n,path,dst))
    except (Exception, KeyboardInterrupt):
        for n,path,dst in reversed(moved):
            try:
                move(dst,path)
                print(f'已撤回本次移动  {path}')
            except OSError:
                print(f'无法自动还原。请保留废纸篓中的 {dst} ，原位置为 {path}')
        raise
    for n,path,dst in moved:
        print(f'已移入废纸篓  {dst}')


def remove(numbers):
    if not numbers:
        print('没有分身应用。')
        return
    entries = []
    for n in numbers:
        require(n >= 2,'不能移除原版')
        idle(n)
        inspect_app(app(n),n)
        entries.append((n,app(n),app(n).lstat()))
    confirm('只移除应用，保留本地数据和已有数据占用的编号  '+', '.join(map(title,numbers)))
    trash(entries)
    for n in numbers:
        show_result(n)
    if any(not available(n) for n in numbers):
        print('按 9 可保留数据重建，按 c 可选择清理剩余数据。')


def clean(numbers,include_app=False):
    selection = []
    for n in numbers:
        require(n >= 2 and not exists(HOME/'Applications'/app(n).name),'请先核对同名应用')
        idle(n)
        if exists(app(n)):
            inspect_app(app(n),n)
            if include_app:
                selection.append((n,app(n),app(n).lstat()))
        targets = data_targets(n)
        selection.extend((n,p,p.lstat()) for p in targets)
        for extra in remaining(n):
            print(f'未确认归属，不会移动，仍会占用编号  {extra}')
    if not selection:
        print('未发现可清理的分身数据。')
        return
    for n,path,_ in selection:
        print(f'  {title(n)}  {path}')
    names = '、'.join(title(n) for n in numbers)
    print(f'将移入废纸篓  {names} 的本地聊天记录、文件和设置。请先备份。')
    if include_app:
        print('所选分身应用也将一起移走。')
    elif any(exists(app(n)) for n in numbers):
        print('应用保留。再次启动时微信会重新创建数据目录，编号不变。')
    confirm('只处理上方列出的目标，不清空废纸篓','CLEAN '+' '.join(map(str,numbers)))
    trash(selection)
    for n in numbers:
        show_result(n)
    if 0 in installed():
        print(f'下一个全新分身将使用 {title(plan()[0])}。其他分身不会改名。')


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


def row(n,slots,paths,selectable=True):
    if n in slots:
        state = '运行中' if active(n,paths) else '已退出'
    else:
        state = '应用已移除 · 仅剩数据' if not exists(app(n)) else '应用异常，请先核对'
    if n:
        count = sum(exists(p) for p in containers(n))
        if count:
            state += f' · {count} 个数据目录'
        if remaining(n):
            state += ' · 其他占用，按 p 查看'
    if selectable:
        return f'  [{n}]  {title(n)}    {state}'
    if n in slots:
        info = inspect_app(app(n),n)
        state += f" · {info.get('CFBundleShortVersionString','')} ({info.get('CFBundleVersion','')})"
    return f'  {title(n)}    {state}'


def status():
    paths = processes()
    slots = installed()
    saved = set(data_numbers())
    for n in sorted(set(slots).union(saved)):
        print(row(n,slots,paths,False))
    if 0 not in slots:
        print('未找到主微信。请检查 /Applications/WeChat.app')
    if saved-set(slots):
        print('  有保留数据。按 9 查看重建选项，按 c 查看清理选项。')


def select_rows(label, candidates, multiple=True, allow_all=False):
    if not candidates:
        print(f'{label} · 暂无可选项目')
        raise Cancelled()
    print(f'\n{label}')
    slots, paths = installed(), processes()
    for n in candidates:
        print(row(n,slots,paths))
    example = candidates[0]
    if len(candidates)>1 and multiple:
        print(f'  多选示例  {example} {candidates[1]}')
    if allow_all:
        print('  输入 all 选择以上全部' + ('，包括主微信' if 0 in candidates else ''))
    tokens = input(f'输入方括号里的数字，例如 {example}。直接回车返回 > ').replace('，',' ').replace(',',' ').split()
    if not tokens:
        raise Cancelled()
    if allow_all and tokens == ['all']:
        return list(candidates)
    selected = list(dict.fromkeys(number(t,0 in candidates) for t in tokens))
    require((multiple or len(selected)==1) and all(n in candidates for n in selected),
            '请按上方列表选择，不能填写操作菜单的数字。')
    return selected


def add_one():
    fresh = plan()[0]
    saved = [n for n in data_numbers() if not exists(app(n))]
    options = []
    for n in saved:
        if exists(containers(n)[0]) and not remaining(n):
            options.append(n)
        else:
            print(f'{title(n)} 仍有其他文件占用。按 p 查看，无法直接重建。')
    if options:
        print('\n发现已移除应用的旧分身，原数据仍在。')
        for n in options:
            print(f'  [{n}]  重建 {title(n)}，保留原数据')
        print(f'  [{fresh}]  新建 {title(fresh)}，不使用旧数据')
        choice = input('输入要使用的微信编号，直接回车返回 > ').strip()
        if not choice:
            raise Cancelled()
        chosen = number(choice)
        require(chosen in options+[fresh], '请选择上方列出的微信编号')
    else:
        chosen = fresh
    create([chosen],restore=chosen!=fresh)
    launch([chosen])


def manager_file():
    return HOME/'Downloads'/'双开微信.command'


def install_manager(source):
    dest = manager_file()
    dest.parent.mkdir(mode=0o700,exist_ok=True)
    require(not dest.parent.is_symlink() and dest.parent.resolve()==HOME.resolve()/'Downloads',
            '下载目录为链接，已停止安装。请先核对目录。')
    content = source.read_bytes()
    if exists(dest):
        require(not dest.is_symlink() and dest.is_file() and dest.stat().st_nlink==1
                and dest.stat().st_size==len(content) and dest.read_bytes()==content,
                f'已保留同名文件 {dest}。请先核对并移走旧文件，再运行命令。')
        require(os.access(dest,os.X_OK), f'同名文件不能执行，请先移走它再重试  {dest}')
        print('已安装相同版本，直接打开现有工具。')
    else:
        with tempfile.TemporaryDirectory(dir=dest.parent,prefix='.wechat-dual-install-') as d:
            pending = Path(d)/dest.name
            pending.write_bytes(content)
            pending.chmod(0o700)
            move(pending,dest)
        print('安装完成。下次从「下载」双击打开，无需再运行网页命令。')
    return dest


def uninstall_manager():
    path = manager_file()
    require(Path(sys.argv[1]).absolute()==path and path.is_file() and not path.is_symlink()
            and path.resolve()==HOME.resolve()/'Downloads'/path.name and path.stat().st_nlink==1,
            '请从「下载」双击 双开微信.command，再选 u。其他位置的脚本请自行移到废纸篓。')
    identity = path.lstat()
    folder = HOME/'.Trash'
    require(folder.is_dir() and not folder.is_symlink(),'无法访问废纸篓，请在访达中手动移除工具。')
    print(f'只将以下工具移到废纸篓  {path}')
    confirm('微信应用、分身和聊天数据全部保留，确认卸载管理工具吗？')
    require(os.path.samestat(identity,path.lstat()) and identity.st_mtime_ns==path.lstat().st_mtime_ns,
            '文件已变化，停止卸载。')
    move(path,folder/f'双开微信-{time.time_ns()}.command')
    print('已卸载管理工具。所有微信应用和数据都已保留。')


def show_locations():
    print('\n文件位置 · 当前 Mac 用户')
    print('  当前脚本  ',Path(sys.argv[1]).absolute())
    print('  用户主目录',HOME)
    print('  网页命令的安装位置  ',manager_file())
    print('  按 f 可在访达中选中正在使用的管理工具。')
    print('  废纸篓    ',HOME/'.Trash')
    print('  只显示位置，不要手动删除聊天数据库。')
    ids = sorted(set(installed()).union(data_numbers()))
    if not ids:
        return
    n = select_rows('查看哪个微信的位置？',ids,multiple=False)[0]
    root = LIB/'Containers'/identifier(n)
    locations = [('应用程序',app(n)),('聊天文件',root/'Data/Documents/xwechat_files'),
                 ('数据目录',root),('应用缓存',root/'Data/Library/Caches')]
    if n:
        locations.extend(zip(('文件扩展','分享扩展','共享目录'),containers(n)[1:]))
        locations.extend(('其他占用',p) for p in remaining(n))
    print(f'\n{title(n)} · 默认位置')
    choices = {}
    for label,path in locations:
        present = exists(path) and not path.is_symlink()
        if present:
            choices[str(len(choices)+1)] = path
        mark = f'[{len(choices)}]' if present else '[-]'
        print(f'  {mark}  {label}  {path}' + ('' if present else '（不存在或为链接）'))
    if choices:
        key = input('输入位置前的数字，在访达中显示。直接回车返回 > ').strip()
        if key:
            require(key in choices,'请选择存在的位置')
            run('open','-R',choices[key])


def manage_data():
    ids = data_numbers()
    if not ids:
        print('没有发现分身数据。主微信不会列入清理范围。')
        return
    print('\n清理会移走本地聊天记录。只清缓存请用微信自带的存储管理。')
    numbers = select_rows('要处理哪个分身的数据？',ids)
    for n in numbers:
        idle(n)
    include_app = False
    if any(exists(app(n)) for n in numbers):
        print('  [1]  只清数据，保留应用和编号')
        print('  [2]  同时移走应用和数据，释放编号')
        how = input('选择清理方式，直接回车返回 > ').strip()
        if not how:
            raise Cancelled()
        require(how in ('1','2'),'请选择 1 或 2')
        include_app = how=='2'
    else:
        print('应用已移除。清理完成后会检查编号能否复用。')
    clean(numbers,include_app)


def cli(argv):
    parser = argparse.ArgumentParser(prog='wechat-dual-mac.sh',description='双开微信 · 微信分身管理 · macOS')
    parser.add_argument('--version', action='version', version='双开微信 1.2.0')
    sub = parser.add_subparsers(dest='action',required=True)
    sub.add_parser('install',help='将管理工具安装到下载文件夹并打开菜单')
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
    if action == 'install':
        dest = install_manager(Path(sys.argv[1]))
        sys.argv[1] = str(dest)
        menu(dest.parent)
    elif action == 'status':
        status()
    elif action == 'check':
        n = plan()[0]
        with tempfile.TemporaryDirectory() as d:
            prepare(n,Path(d))
        print(f'微信 {n} 临时构建、签名和隔离检查通过，未安装、未启动。')
    elif action == 'create':
        require(2 <= args.total <= 20,'总数请输入 2 到 20')
        numbers = plan(args.total)
        if numbers:
            for n in data_numbers():
                if n < max(numbers) and not exists(app(n)):
                    print(f'{title(n)} 保留了数据，批量新增会跳过它。按 9 可单独重建。')
        create(numbers)
    elif action == 'add':
        add_one()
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
        print('\n双开微信   ·   macOS                         v1.2.0')
        print(f'  工具位置  {Path(sys.argv[1]).absolute()}')
        print('─'*46)
        status()
        print("""
  常用操作
    9   新增或重建微信
    5   打开已有微信
    6   退出运行中的微信
    p   查看微信应用和聊天文件位置
    f   在访达中显示管理工具

  分身管理
    1   刷新状态
    2   按总数批量新增
    7   更换分身图标
    v   检查分身和更新设置

  移除与清理
    3   移除指定应用 · 保留数据
    4   移除全部分身应用 · 保留数据
    c   清理分身数据 · 包含聊天记录

    u   卸载管理工具 · 保留微信和聊天数据

    8   退出工具 · 微信继续运行
""")
        choice = input('选择 > ').strip().lower()
        if choice in ('8','q'):
            return
        if choice in ('','1'):
            continue
        try:
            if choice == '2':
                total = input('想要几个微信？含主微信，例如填 3 表示主微信和两个分身 > ').strip()
                if total:
                    cli(['create',total])
            elif choice in ('4','9','v'):
                cli({'4':['remove','all'],'9':['add'],'v':['verify','all']}[choice])
            elif choice == 'c':
                manage_data()
            elif choice == 'u':
                uninstall_manager()
                return
            elif choice == 'f':
                run('open','-R',Path(sys.argv[1]).absolute())
            elif choice == 'p':
                show_locations()
            elif choice in ('3','5','6','7'):
                action,label = {'3':('remove','只移除应用，保留数据'),
                                '5':('open','打开哪个微信？'),
                                '6':('stop','退出哪个微信？'),
                                '7':('icon','更换哪个分身的图标？')}[choice]
                slots = installed()
                if choice in ('3','7'):
                    slots = [n for n in slots if n]
                if choice == '6':
                    paths = processes()
                    slots = [n for n in slots if active(n,paths)]
                ids = select_rows(label,slots,allow_all=True)
                args = [action]
                if choice == '7':
                    icons = sorted((folder/'icon').rglob('*.icns')) if folder != HOME/'Downloads' else []
                    for i,path in enumerate(icons,1):
                        print(f'  [{i}]  {path.name}')
                    item = input('输入图标序号或 .icns 路径 > ').strip()
                    if not item:
                        continue
                    if item.isdecimal():
                        require(1 <= int(item) <= len(icons),'图标序号无效')
                        item = str(icons[int(item)-1])
                    args.append(item)
                cli(args+list(map(str,ids)))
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
