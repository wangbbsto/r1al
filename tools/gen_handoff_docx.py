import os
from docx import Document
from docx.shared import Pt, Cm, RGBColor
from docx.enum.text import WD_ALIGN_PARAGRAPH, WD_LINE_SPACING
from docx.enum.table import WD_TABLE_ALIGNMENT, WD_ALIGN_VERTICAL
from docx.oxml.ns import qn
from docx.oxml import OxmlElement

OUT = '/home/user/Doubao/chats/38458210052663554/tsl模块_产物/tsl模块_2.0.1_Mac打包交接.docx'

HEI = '黑体'
SONG = '宋体'
LATIN = 'Times New Roman'
MONO = 'Consolas'


def set_font(run, cn, latin, size, bold=False):
    run.font.name = latin
    run.font.size = Pt(size)
    run.bold = bold
    run.font.color.rgb = RGBColor(0, 0, 0)
    rpr = run._element.get_or_add_rPr()
    rfonts = rpr.find(qn('w:rFonts'))
    if rfonts is None:
        rfonts = OxmlElement('w:rFonts')
        rpr.append(rfonts)
    rfonts.set(qn('w:ascii'), latin)
    rfonts.set(qn('w:hAnsi'), latin)
    rfonts.set(qn('w:eastAsia'), cn)


def shade(el, color):
    pr = el.get_or_add_tcPr() if el.tag.endswith('}tc') else el.get_or_add_pPr()
    shd = OxmlElement('w:shd')
    shd.set(qn('w:val'), 'clear')
    shd.set(qn('w:color'), 'auto')
    shd.set(qn('w:fill'), color)
    pr.append(shd)


doc = Document()

# 页面：A4，四边 2.5cm
sec = doc.sections[0]
sec.page_width = Cm(21.0)
sec.page_height = Cm(29.7)
sec.top_margin = Cm(2.5)
sec.bottom_margin = Cm(2.5)
sec.left_margin = Cm(2.5)
sec.right_margin = Cm(2.5)

# Normal 样式
normal = doc.styles['Normal']
normal.font.name = LATIN
normal.font.size = Pt(12)
normal.element.rPr.rFonts.set(qn('w:eastAsia'), SONG)
pf = normal.paragraph_format
pf.line_spacing_rule = WD_LINE_SPACING.ONE_POINT_FIVE
pf.space_before = Pt(0)
pf.space_after = Pt(0)
pf.first_line_indent = Pt(24)  # 2 字符（12pt * 2）

# 字号/段距预设
HEAD = {
    1: (16, 14, 6),
    2: (14, 11, 5),
    3: (12, 9, 4),
}


def title(text):
    p = doc.add_paragraph()
    p.alignment = WD_ALIGN_PARAGRAPH.CENTER
    p.paragraph_format.space_after = Pt(18)
    p.paragraph_format.first_line_indent = Pt(0)
    r = p.add_run(text)
    set_font(r, HEI, LATIN, 18, True)


def subtitle(text):
    p = doc.add_paragraph()
    p.alignment = WD_ALIGN_PARAGRAPH.CENTER
    p.paragraph_format.space_after = Pt(12)
    p.paragraph_format.first_line_indent = Pt(0)
    r = p.add_run(text)
    set_font(r, '楷体', LATIN, 12, False)


def heading(text, level):
    size, before, after = HEAD[level]
    p = doc.add_paragraph(style='Heading %d' % level)
    p.paragraph_format.space_before = Pt(before)
    p.paragraph_format.space_after = Pt(after)
    p.paragraph_format.first_line_indent = Pt(0)
    p.paragraph_format.line_spacing_rule = WD_LINE_SPACING.SINGLE
    p.paragraph_format.keep_with_next = True
    r = p.add_run(text)
    set_font(r, HEI, LATIN, size, True)


def body(text):
    p = doc.add_paragraph()
    p.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY
    r = p.add_run(text)
    set_font(r, SONG, LATIN, 12)
    return p


def bullet(text):
    p = doc.add_paragraph(style='List Bullet')
    p.paragraph_format.first_line_indent = Pt(0)
    p.paragraph_format.left_indent = Pt(24)
    p.paragraph_format.line_spacing_rule = WD_LINE_SPACING.ONE_POINT_FIVE
    r = p.add_run(text)
    set_font(r, SONG, LATIN, 12)
    return p


def code(lines):
    """代码块：浅灰底、无缩进、Consolas"""
    for i, ln in enumerate(lines):
        p = doc.add_paragraph()
        p.paragraph_format.first_line_indent = Pt(0)
        p.paragraph_format.left_indent = Cm(0.4)
        p.paragraph_format.right_indent = Cm(0.4)
        p.paragraph_format.line_spacing_rule = WD_LINE_SPACING.SINGLE
        p.paragraph_format.space_before = Pt(6) if i == 0 else Pt(0)
        p.paragraph_format.space_after = Pt(6) if i == len(lines) - 1 else Pt(0)
        shade(p._p, 'F4F5F7')
        r = p.add_run(ln if ln else ' ')
        set_font(r, SONG, MONO, 10)


def set_cell(cell, text, bold=False, align=WD_ALIGN_PARAGRAPH.LEFT):
    cell.vertical_alignment = WD_ALIGN_VERTICAL.CENTER
    p = cell.paragraphs[0]
    p.alignment = align
    p.paragraph_format.first_line_indent = Pt(0)
    p.paragraph_format.left_indent = Pt(0)
    p.paragraph_format.right_indent = Pt(0)
    p.paragraph_format.line_spacing_rule = WD_LINE_SPACING.SINGLE
    p.paragraph_format.space_before = Pt(2)
    p.paragraph_format.space_after = Pt(2)
    r = p.add_run(text)
    set_font(r, SONG, LATIN, 10.5, bold)


def table(headers, rows, widths=None):
    t = doc.add_table(rows=1, cols=len(headers))
    t.style = 'Table Grid'
    t.alignment = WD_TABLE_ALIGNMENT.CENTER
    t.autofit = False
    tblPr = t._tbl.tblPr
    layout = OxmlElement('w:tblLayout')
    layout.set(qn('w:type'), 'fixed')
    tblPr.append(layout)

    hdr = t.rows[0]
    trPr = hdr._tr.get_or_add_trPr()
    for tag in ('w:tblHeader', 'w:cantSplit'):
        e = OxmlElement(tag)
        e.set(qn('w:val'), 'true')
        trPr.append(e)
    for i, h in enumerate(headers):
        set_cell(hdr.cells[i], h, True, WD_ALIGN_PARAGRAPH.CENTER)
        shade(hdr.cells[i]._tc, 'F2F2F2')

    for row in rows:
        r = t.add_row()
        trPr = r._tr.get_or_add_trPr()
        e = OxmlElement('w:cantSplit')
        e.set(qn('w:val'), 'true')
        trPr.append(e)
        for i, v in enumerate(row):
            al = WD_ALIGN_PARAGRAPH.CENTER if i == 0 else WD_ALIGN_PARAGRAPH.LEFT
            set_cell(r.cells[i], v, False, al)

    if widths:
        for row in t.rows:
            for i, w in enumerate(widths):
                row.cells[i].width = Cm(w)
    return t


def gap(pt=6):
    p = doc.add_paragraph()
    p.paragraph_format.space_after = Pt(0)
    p.paragraph_format.space_before = Pt(0)
    p.paragraph_format.line_spacing_rule = WD_LINE_SPACING.SINGLE
    r = p.add_run('')
    r.font.size = Pt(pt)


# ============ 正文 ============
title('tsl模块 2.0.1 macOS 打包交接单')
subtitle('用于在 Mac 端新会话复现 unsigned IPA 构建 · 定稿提交 fc49078')

body('本单只服务一件事：在 macOS 上把 tsl模块 的 iOS 未签名安装包构建出来。代码已经定稿，'
     '不需要改任何业务代码，也不需要调整包名和版本号。整份文档按“先对身份、再装环境、'
     '然后拉码、构建、校验、交付”的顺序组织，照着执行即可。')

heading('1 任务与适用范围', 1)
body('在 macOS 上构建 tsl模块 的 iOS 包（unsigned IPA），产物命名 tsl模块_2.0.1.ipa。'
     '本次不涉及 R1al 完整版，也不涉及 Tsl控制，两者在其他会话维护。')
body('交接范围限定为：环境装配、代码拉取、构建打包、身份校验、产物回传。'
     '构建过程只允许使用仓库内已有的构建脚本和 Flutter 标准命令，不引入额外的工程改动。')

heading('2 身份口径', 1)
body('下表每一项都必须逐条对上，任何一项不符都说明取错了代码或改错了配置，应停下核对而不是继续构建。')
table(
    ['项目', '取值'],
    [
        ['代码仓库', 'wangbbsto/r1al（私有仓库）'],
        ['分支', 'tsl-module（不是 main）'],
        ['定稿提交', 'fc49078'],
        ['版本号', '2.0.1（pubspec.yaml 中为 2.0.1+3，versionCode 3）'],
        ['Bundle ID', 'com.tslmodule'],
        ['显示名', 'Tsl模块（大写 T）'],
        ['产物名', 'tsl模块_2.0.1.ipa'],
        ['最低系统', 'iOS 15.0'],
        ['工程根目录', '仓库内的 Tsl模块/ 目录'],
    ],
    widths=[4.0, 12.0],
)
gap(6)
body('仓库 main 分支放的是 R1al 完整版，其 pubspec 包名为 real_tsl，与本项目无关。'
     '误用 main 分支会得到完全不同的一套应用，且推送时可能破坏完整版工程。')

heading('3 环境准备', 1)
body('以下步骤每台 Mac 只需执行一次。版本要求以 Flutter 3.47.x 为准，'
     '与本项目 Android 端构建使用的版本保持一致，避免 SDK 差异带来的编译问题。')
code([
    'sudo xcode-select -s /Applications/Xcode.app/Contents/Developer',
    'sudo xcodebuild -license accept',
    'sudo xcodebuild -runFirstLaunch',
    '',
    'brew install cocoapods',
    'brew install --cask flutter',
    'flutter doctor -v    # 确认 Xcode 与 CocoaPods 两栏均为勾选状态',
])
body('flutter doctor 中若 Xcode 或 CocoaPods 一栏未通过，先解决该栏问题再往下走。'
     'Xcode 需要占用约 40GB 磁盘空间，磁盘余量不足时构建会在链接阶段失败。')

heading('4 拉取代码', 1)
body('仓库为私有，克隆时需要携带访问令牌。令牌只在本机终端粘贴，不写入任何文件，也不在对话中回显。')
code([
    'git clone -b tsl-module https://x-access-token:<PAT>@github.com/wangbbsto/r1al.git r1al-tsl',
    'cd r1al-tsl',
    'git remote set-url origin https://github.com/wangbbsto/r1al.git',
    'git log --oneline -1     # 必须输出 fc49078',
    'cd Tsl模块',
])
body('克隆完成后立刻执行第二行的 set-url，把令牌从本地仓库配置里摘掉，'
     '否则令牌会以明文留在 .git/config 中。提交号若不是 fc49078，说明拉到的不是定稿，需重新核对分支。')

heading('5 构建打包', 1)
body('工程自带一键脚本，正常情况只跑这一条即可。')
code(['./tools/build_ipa_mac.sh'])
body('脚本依次完成：pub get、pod install、flutter build ios 不签名构建、组装 Payload 目录、'
     '用 plutil 把 Bundle ID、显示名和版本号写回 Info.plist、压缩成 ipa、打印校验字段。'
     '首次执行需要下载 CocoaPods 依赖，约 10 至 20 分钟；之后每次 3 至 5 分钟。')
body('脚本不可用或需要逐步确认时，可用下列等价命令手工执行，效果一致。')
code([
    'flutter pub get',
    'cd ios && pod install && cd ..',
    'flutter build ios --release --no-codesign --dart-define=APP_VER=2.0.1',
    'mkdir -p Payload && cp -R build/ios/iphoneos/Runner.app Payload/',
    'plutil -replace CFBundleIdentifier -string com.tslmodule Payload/Runner.app/Info.plist',
    'plutil -replace CFBundleDisplayName -string Tsl模块 Payload/Runner.app/Info.plist',
    'plutil -replace CFBundleShortVersionString -string 2.0.1 Payload/Runner.app/Info.plist',
    'zip -qry dist/tsl模块_2.0.1.ipa Payload && rm -rf Payload',
])

heading('6 身份校验', 1)
body('构建完成后必须校验下列字段，四项全部符合才算产物有效。')
code([
    'plutil -p build/ios/iphoneos/Runner.app/Info.plist | \\',
    '  grep -E "CFBundleIdentifier|CFBundleDisplayName|CFBundleShortVersionString|MinimumOSVersion"',
])
body('校验输出应逐行匹配下表。任一项不符，说明 plutil 写回未生效或构建取错版本，需要重做而不是直接交付。')
table(
    ['字段', '期望值'],
    [
        ['CFBundleIdentifier', 'com.tslmodule'],
        ['CFBundleDisplayName', 'Tsl模块'],
        ['CFBundleShortVersionString', '2.0.1'],
        ['MinimumOSVersion', '15.0'],
    ],
    widths=[7.0, 9.0],
)
gap(6)
body('另外确认压缩包内应用目录名为 Runner.app，ipa 体积在 8 至 10MB 之间。')

heading('7 交付与回传', 1)
body('把 dist/tsl模块_2.0.1.ipa 回传到原会话，由原会话与已构建的 tsl模块_2.0.1.apk 一并交付归档。'
     '文件名保持 tsl模块_2.0.1.ipa，不要改成带包名或带“控制”字样的名称。')
body('该 IPA 为未签名包，装机前需经 AltStore、Sideloadly 或自有开发者证书重签，'
     '这一步不改变包内身份字段，但会影响有效期与可安装设备范围。')

heading('8 禁区', 1)
body('以下行为会破坏工程或产生错误产物，交接过程中一律不做。')
bullet('不修改 applicationId、Bundle ID、显示名和版本号。')
bullet('不在 main 分支上构建或推送，main 属于 R1al 完整版。')
bullet('不通过 GitHub Actions 出包：该仓库的 macOS 分钟已被账单限制，任务会在未启动阶段直接失败。')
bullet('不使用 2.0.0 的旧 IPA 充当本次产物。')
bullet('不修改 android/gradle.properties 中的 shrink=false，该项只影响 Android 构建。')

heading('9 已知问题与处理', 1)
table(
    ['现象', '处理方式'],
    [
        ['pod install 报 CDN 超时', '先执行 pod repo update 再重试；网络受限时临时切换镜像源'],
        ['报 Signing for "Runner" requires a development team', '确认构建命令带 --no-codesign'],
        ['找不到产物路径', 'flutter build ios 输出在 build/ios/iphoneos/Runner.app；'
                          'flutter build ipa 输出的是 xcarchive，路径不同'],
        ['flutter doctor 报 Xcode 未配置', '重新执行 xcode-select 与 xcodebuild -runFirstLaunch'],
        ['ipa 装不上真机', '未签名包需 AltStore、Sideloadly 或自有证书重签后再安装'],
    ],
    widths=[7.0, 9.0],
)

heading('10 参考记录', 1)
body('当前已完成的 Android 侧成果供对照：tsl模块_2.0.1.apk 体积 58.8MB，'
     '包名 com.tslmodule，versionCode 3，versionName 2.0.1，应用标签 Tsl模块；'
     '静态分析零问题，单元与界面测试共 86 项全部通过。iOS 产物完成后应与上述版本口径一致。')

os.makedirs(os.path.dirname(OUT), exist_ok=True)
doc.save(OUT)
print('saved', OUT, os.path.getsize(OUT))
