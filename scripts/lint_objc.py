#!/usr/bin/env python3
"""
Workbench ObjC 静态检查（零依赖，CI 可直接跑）

只查「真会咬人」的几类，不做风格警察：

  E1 同一文件内重复实现同一选择器      → 编译报错 / 行为被后者覆盖
  E2 字符串用 == 比较                  → 概率性失效，极难复现
  E3 头文件声明但全仓无实现            → unrecognized selector 崩溃
  W1 block 强捕获 self 赋给属性        → 循环引用 / 控制器不释放
  W2 方法体超过阈值                    → 难维护、难测试
  W3 error:NULL 吞错                   → 失败无现场
  W4 硬编码开发者路径                  → 真机上必然失败
  E4 pipe 的 fd 数组未初始化就 close    → 关掉无关 fd（socket/文件），随机故障
  W5 重复创建 NSTimer 未先 invalidate   → 旧定时器继续跑，泄漏 + 重复刷新

用法：
    python3 scripts/lint_objc.py [--top 10] [--strict]

退出码：有 E 级问题时为 1（--strict 时 W 级也算失败），否则 0。
"""
import argparse
import collections
import glob
import io
import os
import re
import sys

APP = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'App')

SELECTOR = re.compile(r'^\s*([+-])\s*\(([^)]*)\)\s*([A-Za-z_][A-Za-z0-9_]*)', re.M)
ERROR_NULL = re.compile(r'error:\s*NULL')
# 未带初始化的 2 元 fd 数组：pipe() 自己失败时内容未定义，close() 会误关别的 fd
# 支持 `int pfd[2];` 与 `int pfd[2], efd[2];` 两种写法
FD_STMT = re.compile(r'\bint\s+([^;{}()]+);')
FD_ITEM = re.compile(r'^\s*([A-Za-z_]\w*)\s*\[\s*2\s*\]\s*$')
TIMER_ASSIGN = re.compile(r'self\.([A-Za-z_]\w*)\s*=\s*\[\s*NSTimer\b')
HARDCODED = re.compile(r'"(/(?:Users|root|home)/[^"]*)"')
STRING_CMP = re.compile(r'(?<![=!<>+\-*/&|^])\b(?:[A-Za-z_]\w*(?:\.\w+)*)\s*==\s*"[^"]*"')
STRING_CMP2 = re.compile(r'"[^"]*"\s*==\s*[A-Za-z_]\w*')


def read(path):
    with io.open(path, encoding='utf-8', errors='replace') as fh:
        return fh.read()


def strip_noise(text):
    """去掉注释与字符串字面量，避免误报（保留换行以维持行号）。"""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == '/' and i + 1 < n and text[i + 1] == '/':
            j = text.find('\n', i)
            i = n if j < 0 else j
        elif c == '/' and i + 1 < n and text[i + 1] == '*':
            j = text.find('*/', i + 2)
            seg = text[i:(n if j < 0 else j + 2)]
            out.append('\n' * seg.count('\n'))
            i = n if j < 0 else j + 2
        elif c == '"':
            out.append('""')
            i += 1
            while i < n:
                if text[i] == '\\':
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
        else:
            out.append(c)
            i += 1
    return ''.join(out)



def full_selector(code, pos):
    """从方法名起始位置读取完整选择器。

    签名形如 `- (T)a:(X)x b:(Y)y {`：
    去掉括号里的类型后按 `:` 切段，第 2 段起每段的**最后一个标识符**才是下一个 keyword，
    最后一段只有参数名。按第一段统计会把 -tableView（getter）和
    -tableView:numberOfRowsInSection: 误判成重复，这是最常见的假阳性。
    """
    m = re.match(r'([A-Za-z_]\w*)', code[pos:])
    if not m:
        return None
    base = m.group(1)
    i = pos + m.end()
    # 头文件里是 `- (void)foo:(id)x;`，实现里是 `... {`：取更近的那个作为签名结束
    brace = code.find('{', i)
    semi = code.find(';', i)
    if semi >= 0 and (brace < 0 or semi < brace):
        stop = semi
    else:
        stop = brace if brace >= 0 else len(code)
    sig = code[i:stop]
    if ':' not in sig:
        return base
    sig = re.sub(r'\([^)]*\)', ' ', sig)          # 去掉类型
    segs = sig.split(':')
    kws = []
    for seg in segs[1:-1]:                        # 最后一段没有后续 keyword
        words = re.findall(r'[A-Za-z_]\w*', seg)
        if words:
            kws.append(words[-1])
    if len(kws) != len(segs) - 2:
        return base + ':' * (len(segs) - 1)       # 解析不稳时退化为「名字+冒号数」
    return base + ':' + ''.join(k + ':' for k in kws)


def method_spans(code):
    """返回 [(name, start_line, end_line)]，按大括号配平估算。"""
    spans = []
    for m in re.finditer(r'^[+-]\s*\([^)]*\)', code, re.M):
        start = code.count('\n', 0, m.start()) + 1
        i = code.find('{', m.end())
        if i < 0:
            continue
        depth, j = 0, i
        while j < len(code):
            if code[j] == '{':
                depth += 1
            elif code[j] == '}':
                depth -= 1
                if depth == 0:
                    break
            j += 1
        spans.append((code.count('\n', 0, m.end()) + 1, start))
    return spans


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--top', type=int, default=10)
    ap.add_argument('--strict', action='store_true')
    ap.add_argument('--method-limit', type=int, default=150)
    args = ap.parse_args()

    sources = sorted(glob.glob(os.path.join(APP, '**', '*.m'), recursive=True)
                     + glob.glob(os.path.join(APP, '**', '*.inc'), recursive=True))
    headers = sorted(glob.glob(os.path.join(APP, '**', '*.h'), recursive=True))

    errors = []
    warns = collections.defaultdict(list)

    # E1 重复实现 / E2 字符串比较 / W1 block 捕获 self / W4 硬编码路径
    sel_index = collections.Counter()
    impl_body = []
    for path in sources:
        raw = read(path)
        code = strip_noise(raw)
        impl_body.append(code)
        # 按 @implementation 块分别统计：一个 .m 里放多个类时，
        # 各自实现 -viewDidLoad 是正常的，不算重复。
        for m in re.finditer(r'@implementation\s+([A-Za-z_]\w*)', code):
            start = m.end()
            end = code.find('@end', start)
            if end < 0:
                end = len(code)
            block = code[start:end]
            names = [full_selector(block, x.start(3)) for x in SELECTOR.finditer(block)]
            names = [n for n in names if n]
            for n in [k for k, c in collections.Counter(names).items() if c > 1]:
                errors.append(('E1', path, '%s 内重复实现 -%s' % (m.group(1), n)))
        for rx, label in ((STRING_CMP, 'NSString 用 == 比较'), (STRING_CMP2, 'NSString 用 == 比较')):
            for m in rx.finditer(raw):
                line = raw.count('\n', 0, m.start()) + 1
                errors.append(('E2', path, '第 %d 行 %s' % (line, label)))
        for m in re.finditer(r'self\.\w+\s*=\s*\^', code):
            # 只检查等号右边的 block 体；赋值左边本身含 self.，不能算捕获
            body_start = code.find('^', m.start())
            body_end = code.find('};', body_start)
            body = code[body_start:(body_end if body_end > 0 else body_start + 3000)]
            if '__weak' in body or 'weakSelf' in body:
                continue
            if re.search(r'\[self\s', body) or re.search(r'(?<![\w.])self\.', body):
                line = code.count('\n', 0, m.start()) + 1
                warns['W1'].append('%s:%d block 强捕获 self 赋给属性' % (os.path.basename(path), line))
        # E4：未初始化的 fd 数组 + pipe() + close(x[0])
        for stmt in FD_STMT.finditer(code):
            declared = []
            for item in stmt.group(1).split(','):
                if '=' in item:
                    continue                      # 有初始化就不算
                mm = FD_ITEM.match(item)
                if mm:
                    declared.append(mm.group(1))
            for var in declared:
                if not re.search(r'pipe\(\s*%s\s*\)' % var, code):
                    continue
                if not re.search(r'close\(\s*%s\s*\[\s*0\s*\]' % var, code):
                    continue
                line = code.count('\n', 0, stmt.start()) + 1
                errors.append(('E4', path,
                               '第 %d 行 %s[2] 未初始化，pipe 失败后 close 会误关其它 fd' % (line, var)))
        # W5：重复创建 NSTimer 之前没有 invalidate（同一行或前两行）
        src_lines = raw.splitlines()
        for m in TIMER_ASSIGN.finditer(raw):
            line_no = raw.count('\n', 0, m.start())
            window = '\n'.join(src_lines[max(0, line_no - 2):line_no + 1])
            if 'invalidate' in window:
                continue
            warns['W5'].append('%s:%d self.%s 重复创建未 invalidate'
                               % (os.path.basename(path), line_no + 1, m.group(1)))
        for m in HARDCODED.finditer(raw):
            line = raw.count('\n', 0, m.start()) + 1
            warns['W4'].append('%s:%d %s' % (os.path.basename(path), line, m.group(1)))
        cnt = len(ERROR_NULL.findall(code))
        if cnt:
            warns['W3'].append('%s: %d 处 error:NULL' % (os.path.basename(path), cnt))

    # E3 声明但无实现（把 .inc 也算作实现来源）
    all_code = '\n'.join(impl_body)
    missing = []
    impl_selectors = set()
    for code in impl_body:
        for mm in SELECTOR.finditer(code):
            sel = full_selector(code, mm.start(3))
            if sel:
                impl_selectors.add(sel)
    for h in headers:
        hraw = read(h)
        htxt = strip_noise(hraw)
        # 外部 SDK 声明（如 iOS 26 的 BGContinuedProcessingTask）：不是本项目实现
        if 'lint:external' in hraw:
            continue
        # @protocol 里的方法是契约，不需要实现
        proto_ranges = [(mm.start(), (htxt.find('@end', mm.end()) or len(htxt)))
                        for mm in re.finditer(r'@protocol\b', htxt)]
        for mm in SELECTOR.finditer(htxt):
            if any(a < mm.start() < b for a, b in proto_ranges):
                continue
            name = full_selector(htxt, mm.start(3))
            if not name or name in ('init', 'dealloc', 'description', 'class', 'alloc', 'new', 'copy'):
                continue
            if name not in impl_selectors:
                missing.append('%s: -%s' % (os.path.basename(h), name))
    for item in missing:
        errors.append(('E3', item, '声明无实现'))

    # W2 超长方法
    for path in sources:
        code = strip_noise(read(path))
        for line, start in method_spans(code):
            if line - start > args.method_limit:
                warns['W2'].append('%s:%d 方法 %d 行' % (os.path.basename(path), start, line - start))

    # 输出
    print('=' * 58)
    print('Workbench ObjC 检查：%d 个源文件 / %d 个头文件' % (len(sources), len(headers)))
    print('=' * 58)
    if errors:
        print('\n[E] 必须修（%d）' % len(errors))
        for lvl, where, msg in errors[:args.top * 2]:
            print('  %s  %-38s %s' % (lvl, os.path.basename(str(where))[:38], msg))
    for key, title in (('W1', 'block 强捕获 self'), ('W2', '超长方法'),
                       ('W3', 'error:NULL 吞错'), ('W4', '硬编码开发者路径'),
                       ('W5', '重复创建 NSTimer')):
        items = warns.get(key, [])
        if not items:
            continue
        print('\n[%s] %s（%d）' % (key, title, len(items)))
        for it in items[:args.top]:
            print('  ' + it)
        if len(items) > args.top:
            print('  … 其余 %d 条' % (len(items) - args.top))

    if not errors and not warns:
        print('\n干净。')
    print()
    hard = [e for e in errors if e[0] in ('E1', 'E2', 'E3', 'E4')]
    if hard:
        print('结论：%d 个错误级问题' % len(hard))
        return 1
    if args.strict and warns:
        print('结论：--strict 下存在 %d 条警告' % sum(len(v) for v in warns.values()))
        return 1
    print('结论：无错误级问题')
    return 0


if __name__ == '__main__':
    sys.exit(main())
